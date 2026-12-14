import ImageIO
import PDFKit
import UIKit
import UniformTypeIdentifiers

nonisolated struct PDFCleanupProfile: Codable, Sendable, Equatable {
    var invertDarkBackground: Bool
    var isCleanDigital: Bool
    var gridWidth: Int?
    var gridHeight: Int?
    var backgroundGrid: [UInt8]?
    var scannedRegions: [PDFScannedRegion]? = nil
}

nonisolated struct ImportedPDFPage: Sendable {
    let size: CGSize
    let pngData: Data
    let pageIndex: Int
    let cleanupProfile: PDFCleanupProfile
}

nonisolated struct ImportedPDFDocument: Sendable {
    let pdfData: Data
    let pages: [ImportedPDFPage]
}

nonisolated enum PDFImportError: LocalizedError {
    case unreadable
    case locked
    case empty
    case processingFailed

    var errorDescription: String? {
        switch self {
        case .unreadable: "The selected file couldn’t be opened as a PDF."
        case .locked: "Password-protected PDFs aren’t supported yet."
        case .empty: "This PDF doesn’t have any pages."
        case .processingFailed: "Pages couldn’t be rendered from this PDF."
        }
    }
}

nonisolated enum PDFImporter {
    private static let minNaturalWidth: CGFloat = 920
    private static let maxNaturalWidth: CGFloat = 1040
    private static let normalizedWidth: CGFloat = 980
    private static let maxRenderedDimension: CGFloat = 4608
    private static let maxRenderedPixels: CGFloat = 19_000_000

    static func importPDF(
        at url: URL,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> ImportedPDFDocument {
        try await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }

            let pdfData = try Data(contentsOf: url, options: .mappedIfSafe)
            guard let document = PDFDocument(data: pdfData) else {
                throw PDFImportError.unreadable
            }
            if document.isLocked {
                throw PDFImportError.locked
            }
            let count = document.pageCount
            guard count > 0 else {
                throw PDFImportError.empty
            }

            var rawPages: [(pageIndex: Int, page: PDFPage, rawBounds: CGRect, displayRect: CGRect)] = []
            rawPages.reserveCapacity(count)
            for index in 0..<count {
                guard let page = document.page(at: index) else { continue }
                let rawBounds = page.bounds(for: .cropBox)
                let displayRect = rawBounds.applying(page.transform(for: .cropBox)).standardized
                if displayRect.width.isFinite, displayRect.height.isFinite, displayRect.width > 1, displayRect.height > 1 {
                    rawPages.append((index, page, rawBounds, displayRect))
                }
            }
            guard !rawPages.isEmpty else {
                throw PDFImportError.empty
            }

            let widths = rawPages.map(\.displayRect.width).sorted()
            let medianWidth = widths[widths.count / 2]
            let displayScale: CGFloat = (minNaturalWidth...maxNaturalWidth).contains(medianWidth)
                ? 1
                : normalizedWidth / medianWidth

            var pages: [ImportedPDFPage] = []
            pages.reserveCapacity(rawPages.count)

            for (index, item) in rawPages.enumerated() {
                try Task.checkCancellation()
                let targetSize = CGSize(
                    width: max(item.displayRect.width * displayScale, 120),
                    height: max(item.displayRect.height * displayScale, 120)
                )
                guard let processed = renderAndProcessPage(item.page, displayRect: item.displayRect) else {
                    throw PDFImportError.processingFailed
                }
                pages.append(
                    ImportedPDFPage(
                        size: targetSize,
                        pngData: processed.pngData,
                        pageIndex: item.pageIndex,
                        cleanupProfile: processed.profile
                    )
                )
                progress?(index + 1, rawPages.count)
            }

            guard !pages.isEmpty else {
                throw PDFImportError.empty
            }
            return ImportedPDFDocument(pdfData: pdfData, pages: pages)
        }.value
    }

    static func decodeInkMask(from pngData: Data) -> CGImage? {
        guard let provider = CGDataProvider(data: pngData as CFData),
              let sourceImage = CGImage(
                  pngDataProviderSource: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        let grayImage: CGImage
        if sourceImage.bitsPerComponent == 8,
           sourceImage.bitsPerPixel == 8,
           sourceImage.colorSpace?.model == .monochrome {
            grayImage = sourceImage
        } else {
            let width = sourceImage.width
            let height = sourceImage.height
            guard width > 0, height > 0,
                  let context = CGContext(
                      data: nil,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return nil
            }
            context.draw(sourceImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let converted = context.makeImage() else { return nil }
            grayImage = converted
        }

        guard let maskProvider = grayImage.dataProvider else { return nil }
        let decode: [CGFloat] = [1, 0]
        return CGImage(
            maskWidth: grayImage.width,
            height: grayImage.height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: grayImage.bytesPerRow,
            provider: maskProvider,
            decode: decode,
            shouldInterpolate: true
        )
    }

    @MainActor
    static func extractCutout(
        from page: CanvasPDFPage,
        lassoWorldPoints: [CGPoint],
        pdfData: Data? = nil
    ) -> (cutout: CanvasPDFPage, erasedPage: CanvasPDFPage)? {
        guard lassoWorldPoints.count >= 3,
              page.frame.width > 0, page.frame.height > 0,
              let decoded = decodeGrayscaleBitmap(from: page.pngData) else {
            return nil
        }

        let width = decoded.width
        let height = decoded.height
        var pageBytes = decoded.bytes
        let turns = page.rotation & 3

        var normalizedPoly: [CGPoint] = []
        normalizedPoly.reserveCapacity(lassoWorldPoints.count)
        let lassoPixels: [CGPoint] = lassoWorldPoints.map { pt in
            let uv = worldPointToNormalizedUV(pt, in: page)
            normalizedPoly.append(uv)
            return CGPoint(x: uv.x * CGFloat(width), y: uv.y * CGFloat(height))
        }

        var rawBounds = CGRect.null
        for pt in lassoPixels {
            rawBounds = rawBounds.union(CGRect(origin: pt, size: .zero))
        }
        let minPX = max(0, Int(floor(rawBounds.minX)) - 1)
        let maxPX = min(width - 1, Int(ceil(rawBounds.maxX)) + 1)
        let minPY = max(0, Int(floor(rawBounds.minY)) - 1)
        let maxPY = min(height - 1, Int(ceil(rawBounds.maxY)) + 1)
        let cropW = maxPX - minPX + 1
        let cropH = maxPY - minPY + 1
        guard cropW > 0, cropH > 0 else { return nil }

        var maskBytes = [UInt8](repeating: 0, count: cropW * cropH)
        let renderedMask = maskBytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: cropW,
                      height: cropH,
                      bitsPerComponent: 8,
                      bytesPerRow: cropW,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            // Flip so row 0 of maskBytes corresponds to minPY (top of pageBytes).
            ctx.translateBy(x: 0, y: CGFloat(cropH))
            ctx.scaleBy(x: 1, y: -1)
            ctx.setShouldAntialias(false)
            ctx.beginPath()
            let first = lassoPixels[0]
            ctx.move(to: CGPoint(x: first.x - CGFloat(minPX), y: first.y - CGFloat(minPY)))
            for pt in lassoPixels.dropFirst() {
                ctx.addLine(to: CGPoint(x: pt.x - CGFloat(minPX), y: pt.y - CGFloat(minPY)))
            }
            ctx.closePath()
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fillPath()
            return true
        }
        guard renderedMask else { return nil }

        var selectedScratch = [UInt8](repeating: 0, count: width * height)
        var coreSeeds: [Int] = []
        var weakCoreSeeds: [Int] = []
        var fringeSeeds: [Int] = []
        coreSeeds.reserveCapacity(max(cropW * cropH / 8, 256))
        for ly in 0..<cropH {
            let py = minPY + ly
            let srcRow = py * width
            let localRow = ly * cropW
            for lx in 0..<cropW {
                guard maskBytes[localRow + lx] > 0 else { continue }
                let idx = srcRow + minPX + lx
                let val = pageBytes[idx]
                if val >= primaryCoreThreshold {
                    coreSeeds.append(idx)
                } else if val >= fallbackCoreThreshold {
                    weakCoreSeeds.append(idx)
                } else if val > 0 {
                    fringeSeeds.append(idx)
                }
            }
        }

        let resolved = resolveCoreSeeds(
            bytes: pageBytes,
            width: width,
            height: height,
            primarySeeds: coreSeeds,
            weakSeeds: weakCoreSeeds
        )

        guard let extracted = extractConnectedObject(
            in: &pageBytes,
            selectedScratch: &selectedScratch,
            width: width,
            height: height,
            coreSeeds: resolved.seeds,
            fringeSeeds: resolved.extraFringe + fringeSeeds,
            coreThreshold: resolved.threshold
        ) else {
            return nil
        }

        let trimmedBytes = extracted.bytes
        let trimW = extracted.width
        let trimH = extracted.height
        let u0 = CGFloat(extracted.trimMinX) / CGFloat(width)
        let u1 = CGFloat(extracted.trimMaxX + 1) / CGFloat(width)
        let v0 = CGFloat(extracted.trimMinY) / CGFloat(height)
        let v1 = CGFloat(extracted.trimMaxY + 1) / CGFloat(height)

        guard let cutoutPNG = encodeGrayscalePNG(bytes: trimmedBytes, width: trimW, height: trimH),
              let erasedPNG = encodeGrayscalePNG(bytes: pageBytes, width: width, height: height) else {
            return nil
        }

        let cutoutFrame = normalizedUVRectToWorldFrame(CGRect(x: u0, y: v0, width: u1 - u0, height: v1 - v0), on: page)

        let localUV = CGRect(x: u0, y: v0, width: u1 - u0, height: v1 - v0)
        let childSourceUV: CGRect?
        if page.isCutout {
            if let parentUV = page.sourceUVRect {
                childSourceUV = CGRect(
                    x: parentUV.minX + localUV.minX * parentUV.width,
                    y: parentUV.minY + localUV.minY * parentUV.height,
                    width: localUV.width * parentUV.width,
                    height: localUV.height * parentUV.height
                )
            } else {
                childSourceUV = nil
            }
        } else {
            childSourceUV = page.sourcePageIndex != nil ? localUV : nil
        }

        let resolvedDocID = page.sourceDocumentID ?? (page.sourcePageIndex != nil ? page.documentID : nil)
        var finalCutoutPNG = cutoutPNG
        if let sourceUV = childSourceUV,
           let pageIndex = page.sourcePageIndex,
           let profile = page.cleanupProfile,
           let pdfData,
           let pdfDoc = PDFDocument(data: pdfData),
           let pdfPage = pdfDoc.page(at: pageIndex) {
            let maxSideScale = 2400.0 / CGFloat(max(trimW, trimH))
            let pixelBudgetScale = sqrt(3_500_000.0 / CGFloat(max(trimW * trimH, 1)))
            let hiScale = min(4.5, min(maxSideScale, pixelBudgetScale))
            if hiScale > 1.15 {
                let hiW = max(trimW, Int((CGFloat(trimW) * hiScale).rounded()))
                let hiH = max(trimH, Int((CGFloat(trimH) * hiScale).rounded()))
                if var hiAlpha = renderDetailTile(
                    page: pdfPage,
                    uvRect: sourceUV,
                    pixelSize: (width: hiW, height: hiH),
                    profile: profile,
                    erasedPolygons: [],
                    erasedCutouts: []
                ) {
                    applySilhouetteMask(
                        maskBytes: trimmedBytes,
                        maskWidth: trimW,
                        maskHeight: trimH,
                        maskUVRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                        tileWidth: hiW,
                        tileHeight: hiH,
                        to: &hiAlpha
                    )
                    if let encodedHi = encodeGrayscalePNG(bytes: hiAlpha, width: hiW, height: hiH) {
                        finalCutoutPNG = encodedHi
                    }
                }
            }
        }

        let erasedCutout = PDFErasedCutout(
            uvRect: localUV,
            maskPNGData: cutoutPNG
        )

        let cutoutPage = CanvasPDFPage(
            documentID: UUID(),
            frame: cutoutFrame,
            rotation: page.rotation,
            isCutout: true,
            color: page.color,
            pngData: finalCutoutPNG,
            sourceDocumentID: childSourceUV != nil ? resolvedDocID : nil,
            sourcePageIndex: childSourceUV != nil ? page.sourcePageIndex : nil,
            cleanupProfile: childSourceUV != nil ? page.cleanupProfile : nil,
            sourceUVRect: childSourceUV
        )
        let erasedPage = CanvasPDFPage(
            id: page.id,
            documentID: page.documentID,
            frame: page.frame,
            rotation: page.rotation,
            isCutout: page.isCutout,
            color: page.color,
            pngData: erasedPNG,
            sourceDocumentID: page.sourceDocumentID,
            sourcePageIndex: page.sourcePageIndex,
            cleanupProfile: page.cleanupProfile,
            erasedPolygons: page.erasedPolygons + [normalizedPoly],
            erasedCutouts: page.erasedCutouts + [erasedCutout],
            sourceUVRect: page.sourceUVRect
        )
        _ = turns
        return (cutoutPage, erasedPage)
    }

    @MainActor
    private static var decodedBitmapCache: [(key: ObjectIdentifier, bytes: [UInt8], width: Int, height: Int)] = []

    @MainActor
    private static func cachedOrDecodeGrayscaleBitmap(for page: CanvasPDFPage) -> (bytes: [UInt8], width: Int, height: Int)? {
        let key = ObjectIdentifier(page.storage)
        if let hitIndex = decodedBitmapCache.firstIndex(where: { $0.key == key }) {
            let entry = decodedBitmapCache.remove(at: hitIndex)
            decodedBitmapCache.append(entry)
            return (entry.bytes, entry.width, entry.height)
        }
        guard let decoded = decodeGrayscaleBitmap(from: page.pngData) else { return nil }
        storeDecodedBitmap(key: key, bytes: decoded.bytes, width: decoded.width, height: decoded.height)
        return decoded
    }

    @MainActor
    private static func storeDecodedBitmap(key: ObjectIdentifier, bytes: [UInt8], width: Int, height: Int) {
        decodedBitmapCache.removeAll { $0.key == key }
        decodedBitmapCache.append((key: key, bytes: bytes, width: width, height: height))
        if decodedBitmapCache.count > 4 {
            decodedBitmapCache.removeFirst(decodedBitmapCache.count - 4)
        }
    }

    struct LivePDFErasePatch {
        let pageID: UUID
        let sourceStorageKey: ObjectIdentifier
        let width: Int
        let height: Int
        let dirtyMinX: Int
        let dirtyMinY: Int
        let dirtyWidth: Int
        let dirtyHeight: Int
        let cutout: PDFErasedCutout
    }

    @MainActor
    final class PDFObjectEraseBuffer {
        let sourcePage: CanvasPDFPage
        let width: Int
        let height: Int
        private(set) var bytes: [UInt8]
        private var selectedScratch: [UInt8]
        private var pendingCutouts: [PDFErasedCutout] = []
        private(set) var didModify = false
        private(set) var isCompletelyEmpty = false

        init?(page: CanvasPDFPage) {
            guard page.frame.width > 0, page.frame.height > 0,
                  let decoded = PDFImporter.cachedOrDecodeGrayscaleBitmap(for: page) else {
                return nil
            }
            self.sourcePage = page
            self.width = decoded.width
            self.height = decoded.height
            self.bytes = decoded.bytes
            self.selectedScratch = [UInt8](repeating: 0, count: decoded.width * decoded.height)
        }

        func eraseCapsule(from start: CGPoint, to end: CGPoint, radius: CGFloat) -> LivePDFErasePatch? {
            guard !isCompletelyEmpty else { return nil }
            let uv0 = PDFImporter.worldPointToNormalizedUV(start, in: sourcePage)
            let uv1 = PDFImporter.worldPointToNormalizedUV(end, in: sourcePage)
            let p0 = CGPoint(x: uv0.x * CGFloat(width), y: uv0.y * CGFloat(height))
            let p1 = CGPoint(x: uv1.x * CGFloat(width), y: uv1.y * CGFloat(height))

            let pxPerWorldX = CGFloat(width) / max((sourcePage.rotation & 1) == 0 ? sourcePage.frame.width : sourcePage.frame.height, 1)
            let radiusPx = max(radius * pxPerWorldX, 2)
            let radSq = radiusPx * radiusPx

            let minPX = max(0, Int(floor(min(p0.x, p1.x) - radiusPx)))
            let maxPX = min(width - 1, Int(ceil(max(p0.x, p1.x) + radiusPx)))
            let minPY = max(0, Int(floor(min(p0.y, p1.y) - radiusPx)))
            let maxPY = min(height - 1, Int(ceil(max(p0.y, p1.y) + radiusPx)))
            guard maxPX >= minPX, maxPY >= minPY else { return nil }

            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let lenSq = dx * dx + dy * dy

            var coreSeeds: [Int] = []
            var weakCoreSeeds: [Int] = []
            var fringeSeeds: [Int] = []
            for py in minPY...maxPY {
                let fy = CGFloat(py) + 0.5
                let row = py * width
                for px in minPX...maxPX {
                    let val = bytes[row + px]
                    guard val > 0 else { continue }
                    let fx = CGFloat(px) + 0.5
                    let proj = lenSq > 1e-6
                        ? max(0, min(1, ((fx - p0.x) * dx + (fy - p0.y) * dy) / lenSq))
                        : 0
                    let cx = p0.x + dx * proj - fx
                    let cy = p0.y + dy * proj - fy
                    if cx * cx + cy * cy <= radSq {
                        let idx = row + px
                        if val >= PDFImporter.primaryCoreThreshold {
                            coreSeeds.append(idx)
                        } else if val >= PDFImporter.fallbackCoreThreshold {
                            weakCoreSeeds.append(idx)
                        } else {
                            fringeSeeds.append(idx)
                        }
                    }
                }
            }
            guard !coreSeeds.isEmpty || !weakCoreSeeds.isEmpty || !fringeSeeds.isEmpty else { return nil }

            let resolved = PDFImporter.resolveCoreSeeds(
                bytes: bytes,
                width: width,
                height: height,
                primarySeeds: coreSeeds,
                weakSeeds: weakCoreSeeds
            )

            guard let extracted = PDFImporter.extractConnectedObject(
                in: &bytes,
                selectedScratch: &selectedScratch,
                width: width,
                height: height,
                coreSeeds: resolved.seeds,
                fringeSeeds: resolved.extraFringe + fringeSeeds,
                coreThreshold: resolved.threshold
            ), let objectPNG = PDFImporter.encodeGrayscalePNG(
                bytes: extracted.bytes,
                width: extracted.width,
                height: extracted.height
            ) else {
                return nil
            }

            didModify = true
            let u0 = CGFloat(extracted.trimMinX) / CGFloat(width)
            let u1 = CGFloat(extracted.trimMaxX + 1) / CGFloat(width)
            let v0 = CGFloat(extracted.trimMinY) / CGFloat(height)
            let v1 = CGFloat(extracted.trimMaxY + 1) / CGFloat(height)
            let localUV = CGRect(x: u0, y: v0, width: u1 - u0, height: v1 - v0)
            let cutout = PDFErasedCutout(uvRect: localUV, maskPNGData: objectPNG)
            pendingCutouts.append(cutout)

            if sourcePage.isCutout {
                isCompletelyEmpty = !bytes.contains(where: { $0 > 8 })
            }

            return LivePDFErasePatch(
                pageID: sourcePage.id,
                sourceStorageKey: ObjectIdentifier(sourcePage.storage),
                width: width,
                height: height,
                dirtyMinX: extracted.trimMinX,
                dirtyMinY: extracted.trimMinY,
                dirtyWidth: extracted.width,
                dirtyHeight: extracted.height,
                cutout: cutout
            )
        }

        func finalizeErasedPage() -> CanvasPDFPage? {
            guard didModify,
                  let pngData = PDFImporter.encodeGrayscalePNG(bytes: bytes, width: width, height: height) else {
                return nil
            }
            let finalized = CanvasPDFPage(
                id: sourcePage.id,
                documentID: sourcePage.documentID,
                frame: sourcePage.frame,
                rotation: sourcePage.rotation,
                isCutout: sourcePage.isCutout,
                color: sourcePage.color,
                pngData: pngData,
                sourceDocumentID: sourcePage.sourceDocumentID,
                sourcePageIndex: sourcePage.sourcePageIndex,
                cleanupProfile: sourcePage.cleanupProfile,
                erasedPolygons: sourcePage.erasedPolygons,
                erasedCutouts: sourcePage.erasedCutouts + pendingCutouts,
                sourceUVRect: sourcePage.sourceUVRect
            )
            PDFImporter.storeDecodedBitmap(key: ObjectIdentifier(finalized.storage), bytes: bytes, width: width, height: height)
            return finalized
        }
    }

    private static func worldPointToNormalizedUV(_ pt: CGPoint, in page: CanvasPDFPage) -> CGPoint {
        let bx = (pt.x - page.frame.minX) / page.frame.width
        let by = (pt.y - page.frame.minY) / page.frame.height
        let turns = page.rotation & 3
        let (ux, uy): (CGFloat, CGFloat) = switch turns {
        case 1: (by, 1 - bx)
        case 2: (1 - bx, 1 - by)
        case 3: (1 - by, bx)
        default: (bx, by)
        }
        return CGPoint(x: ux, y: uy)
    }

    private static func normalizedUVRectToWorldFrame(_ uv: CGRect, on page: CanvasPDFPage) -> CGRect {
        let turns = page.rotation & 3
        func worldCorner(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            let (bx, by): (CGFloat, CGFloat) = switch turns {
            case 1: (1 - v, u)
            case 2: (1 - u, 1 - v)
            case 3: (v, 1 - u)
            default: (u, v)
            }
            return CGPoint(
                x: page.frame.minX + bx * page.frame.width,
                y: page.frame.minY + by * page.frame.height
            )
        }
        let wc0 = worldCorner(uv.minX, uv.minY)
        let wc1 = worldCorner(uv.maxX, uv.maxY)
        return CGRect(
            x: min(wc0.x, wc1.x),
            y: min(wc0.y, wc1.y),
            width: max(abs(wc1.x - wc0.x), 4),
            height: max(abs(wc1.y - wc0.y), 4)
        )
    }

    private static let primaryCoreThreshold: UInt8 = 92
    private static let fallbackCoreThreshold: UInt8 = 28

    /// Shared seed resolution for both Lasso and Eraser: prefers high-opacity core seeds (92+)
    /// so AA/scan bridges do not merge adjacent symbols, promoting nearby 92+ edges when only
    /// anti-aliased ink edges were hit, and falling back to 28+ only for genuinely light graphics.
    private static func resolveCoreSeeds(
        bytes: [UInt8],
        width: Int,
        height: Int,
        primarySeeds: [Int],
        weakSeeds: [Int]
    ) -> (seeds: [Int], extraFringe: [Int], threshold: UInt8) {
        if !primarySeeds.isEmpty {
            return (primarySeeds, weakSeeds, primaryCoreThreshold)
        }
        guard !weakSeeds.isEmpty else {
            return ([], [], primaryCoreThreshold)
        }
        var promotedSet = Set<Int>()
        for idx in weakSeeds {
            let px = idx % width
            let py = idx / width
            let y0 = max(0, py - 2)
            let y1 = min(height - 1, py + 2)
            let x0 = max(0, px - 2)
            let x1 = min(width - 1, px + 2)
            for ny in y0...y1 {
                let row = ny * width
                for nx in x0...x1 {
                    let ni = row + nx
                    if bytes[ni] >= primaryCoreThreshold {
                        promotedSet.insert(ni)
                    }
                }
            }
        }
        if !promotedSet.isEmpty {
            return (Array(promotedSet), weakSeeds, primaryCoreThreshold)
        }
        return (weakSeeds, [], fallbackCoreThreshold)
    }

    private static func extractConnectedObject(
        in pageBytes: inout [UInt8],
        selectedScratch: inout [UInt8],
        width: Int,
        height: Int,
        coreSeeds: [Int],
        fringeSeeds: [Int] = [],
        coreThreshold: UInt8 = primaryCoreThreshold
    ) -> (bytes: [UInt8], trimMinX: Int, trimMaxX: Int, trimMinY: Int, trimMaxY: Int, width: Int, height: Int)? {
        guard !coreSeeds.isEmpty || !fringeSeeds.isEmpty else { return nil }

        var queue: [Int] = []
        queue.reserveCapacity(max(coreSeeds.count, 256))
        var touched: [Int] = []
        touched.reserveCapacity(max(coreSeeds.count + fringeSeeds.count, 256))
        defer {
            for idx in touched {
                selectedScratch[idx] = 0
            }
        }

        var inkMinX = width
        var inkMaxX = -1
        var inkMinY = height
        var inkMaxY = -1

        @inline(__always)
        func markPixel(_ idx: Int, _ px: Int, _ py: Int, level: UInt8) {
            let val = pageBytes[idx]
            if selectedScratch[idx] == 0 {
                touched.append(idx)
            }
            if selectedScratch[idx] < level {
                selectedScratch[idx] = level
            }
            if val > 0 {
                if px < inkMinX { inkMinX = px }
                if px > inkMaxX { inkMaxX = px }
                if py < inkMinY { inkMinY = py }
                if py > inkMaxY { inkMaxY = py }
            }
        }

        for idx in coreSeeds where pageBytes[idx] >= coreThreshold {
            if selectedScratch[idx] < 2 {
                let px = idx % width
                let py = idx / width
                markPixel(idx, px, py, level: 2)
                queue.append(idx)
            }
        }
        for idx in fringeSeeds where pageBytes[idx] > 0 {
            if selectedScratch[idx] == 0 {
                let px = idx % width
                let py = idx / width
                markPixel(idx, px, py, level: 1)
            }
        }

        // Stage 1: 4-connected core component traversal so diagonally-kissing symbols stay separate.
        let maxComponentPixels = 2_000_000
        var head = 0
        while head < queue.count {
            let idx = queue[head]
            head += 1
            let px = idx % width
            let py = idx / width
            if px > 0 {
                let nIdx = idx - 1
                if selectedScratch[nIdx] < 2, pageBytes[nIdx] >= coreThreshold, queue.count < maxComponentPixels {
                    markPixel(nIdx, px - 1, py, level: 2)
                    queue.append(nIdx)
                }
            }
            if px + 1 < width {
                let nIdx = idx + 1
                if selectedScratch[nIdx] < 2, pageBytes[nIdx] >= coreThreshold, queue.count < maxComponentPixels {
                    markPixel(nIdx, px + 1, py, level: 2)
                    queue.append(nIdx)
                }
            }
            if py > 0 {
                let nIdx = idx - width
                if selectedScratch[nIdx] < 2, pageBytes[nIdx] >= coreThreshold, queue.count < maxComponentPixels {
                    markPixel(nIdx, px, py - 1, level: 2)
                    queue.append(nIdx)
                }
            }
            if py + 1 < height {
                let nIdx = idx + width
                if selectedScratch[nIdx] < 2, pageBytes[nIdx] >= coreThreshold, queue.count < maxComponentPixels {
                    markPixel(nIdx, px, py + 1, level: 2)
                    queue.append(nIdx)
                }
            }
        }

        // Stage 2: multi-ring AA/scan halo cleanup around selected core, stopping before unselected core pixels.
        var frontier = queue
        var nextFrontier: [Int] = []
        for _ in 0..<4 {
            nextFrontier.removeAll(keepingCapacity: true)
            for idx in frontier {
                let px = idx % width
                let py = idx / width
                let y0 = max(0, py - 1)
                let y1 = min(height - 1, py + 1)
                let x0 = max(0, px - 1)
                let x1 = min(width - 1, px + 1)
                for ny in y0...y1 {
                    let rowBase = ny * width
                    for nx in x0...x1 {
                        let nIdx = rowBase + nx
                        guard selectedScratch[nIdx] == 0 else { continue }
                        let val = pageBytes[nIdx]
                        guard val > 0, val < coreThreshold else { continue }
                        let touchesOtherCore =
                            (nx > 0 && selectedScratch[nIdx - 1] == 0 && pageBytes[nIdx - 1] >= coreThreshold)
                            || (nx + 1 < width && selectedScratch[nIdx + 1] == 0 && pageBytes[nIdx + 1] >= coreThreshold)
                            || (ny > 0 && selectedScratch[nIdx - width] == 0 && pageBytes[nIdx - width] >= coreThreshold)
                            || (ny + 1 < height && selectedScratch[nIdx + width] == 0 && pageBytes[nIdx + width] >= coreThreshold)
                        if !touchesOtherCore {
                            markPixel(nIdx, nx, ny, level: 1)
                            nextFrontier.append(nIdx)
                        }
                    }
                }
            }
            if nextFrontier.isEmpty { break }
            frontier = nextFrontier
        }

        guard inkMaxX >= inkMinX, inkMaxY >= inkMinY else { return nil }

        let trimMinX = max(0, inkMinX - 1)
        let trimMaxX = min(width - 1, inkMaxX + 1)
        let trimMinY = max(0, inkMinY - 1)
        let trimMaxY = min(height - 1, inkMaxY + 1)
        let trimW = trimMaxX - trimMinX + 1
        let trimH = trimMaxY - trimMinY + 1

        var trimmedBytes = [UInt8](repeating: 0, count: trimW * trimH)
        for ty in 0..<trimH {
            let py = trimMinY + ty
            let srcRow = py * width
            let dstRow = ty * trimW
            for tx in 0..<trimW {
                let px = trimMinX + tx
                let idx = srcRow + px
                if selectedScratch[idx] > 0 {
                    let val = pageBytes[idx]
                    trimmedBytes[dstRow + tx] = val
                    pageBytes[idx] = 0
                }
            }
        }

        return (trimmedBytes, trimMinX, trimMaxX, trimMinY, trimMaxY, trimW, trimH)
    }

    private static func decodeGrayscaleBitmap(from pngData: Data) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard let provider = CGDataProvider(data: pngData as CFData),
              let sourceImage = CGImage(
                  pngDataProviderSource: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }
        let width = sourceImage.width
        let height = sourceImage.height
        guard width > 0, height > 0 else { return nil }

        if sourceImage.bitsPerComponent == 8,
           sourceImage.bitsPerPixel == 8,
           sourceImage.colorSpace?.model == .monochrome,
           let cfData = sourceImage.dataProvider?.data,
           let ptr = CFDataGetBytePtr(cfData),
           CFDataGetLength(cfData) >= sourceImage.bytesPerRow * height {
            var out = [UInt8](repeating: 0, count: width * height)
            let bpr = sourceImage.bytesPerRow
            for y in 0..<height {
                let srcOffset = y * bpr
                let dstOffset = y * width
                for x in 0..<width {
                    out[dstOffset + x] = ptr[srcOffset + x]
                }
            }
            return (out, width, height)
        }

        var out = [UInt8](repeating: 0, count: width * height)
        let ok = out.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.draw(sourceImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? (out, width, height) : nil
    }

    private static func renderPDFSubRect(
        _ page: PDFPage,
        subRect: CGRect,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        guard width > 0, height > 0, subRect.width > 0.0001, subRect.height > 0.0001 else {
            return nil
        }
        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 255, count: bytesPerRow * height)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered: Bool = rgba.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: srgb,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .high
            context.scaleBy(
                x: CGFloat(width) / subRect.width,
                y: CGFloat(height) / subRect.height
            )
            context.translateBy(x: -subRect.minX, y: -subRect.minY)
            page.draw(with: .cropBox, to: context)
            return true
        }
        return rendered ? rgba : nil
    }

    private static func extractInkAlpha(
        rgba: [UInt8],
        width: Int,
        height: Int,
        uvRect: CGRect,
        profile: PDFCleanupProfile
    ) -> [UInt8] {
        let pixelCount = width * height
        var alphaOutput = [UInt8](repeating: 0, count: pixelCount)
        let whitePoint: Float = profile.isCleanDigital ? 0.94 : 0.87
        let blackPoint: Float = profile.isCleanDigital ? 0.30 : 0.42
        let range = whitePoint - blackPoint
        let invert = profile.invertDarkBackground
        let bgW = profile.gridWidth ?? 0
        let bgH = profile.gridHeight ?? 0
        let bgGrid = profile.backgroundGrid
        let hasGrid = !profile.isCleanDigital && bgW > 0 && bgH > 0 && (bgGrid?.count ?? 0) >= bgW * bgH

        for y in 0..<height {
            let v = Float(uvRect.minY) + (Float(y) + 0.5) / Float(height) * Float(uvRect.height)
            let fy = hasGrid ? max(0, min(Float(bgH - 1), v * Float(bgH) - 0.5)) : 0
            let y0 = Int(fy)
            let y1 = hasGrid ? min(bgH - 1, y0 + 1) : 0
            let ty = fy - Float(y0)
            let row0 = y0 * bgW
            let row1 = y1 * bgW
            let rowBase = y * width

            for x in 0..<width {
                let offset = (rowBase + x) * 4
                let r = Float(rgba[offset])
                let g = Float(rgba[offset + 1])
                let b = Float(rgba[offset + 2])
                let luminance = 0.299 * r + 0.587 * g + 0.114 * b
                let darkestChannel = min(r, min(g, b))
                var intensity = 0.6 * luminance + 0.4 * darkestChannel
                if invert {
                    intensity = 255 - intensity
                }

                let localBG: Float
                if hasGrid, let bgGrid {
                    let u = Float(uvRect.minX) + (Float(x) + 0.5) / Float(width) * Float(uvRect.width)
                    let fx = max(0, min(Float(bgW - 1), u * Float(bgW) - 0.5))
                    let x0 = Int(fx)
                    let x1 = min(bgW - 1, x0 + 1)
                    let tx = fx - Float(x0)
                    let top = Float(bgGrid[row0 + x0]) + (Float(bgGrid[row0 + x1]) - Float(bgGrid[row0 + x0])) * tx
                    let bot = Float(bgGrid[row1 + x0]) + (Float(bgGrid[row1 + x1]) - Float(bgGrid[row1 + x0])) * tx
                    localBG = max(top + (bot - top) * ty, 1)
                } else {
                    localBG = 255
                }

                let ratio = min(1.0, intensity / localBG)
                if ratio >= whitePoint {
                    alphaOutput[rowBase + x] = 0
                } else if ratio <= blackPoint {
                    alphaOutput[rowBase + x] = 255
                } else {
                    let t = (whitePoint - ratio) / range
                    let smooth = t * t * (3 - 2 * t)
                    alphaOutput[rowBase + x] = UInt8((smooth * 255).rounded())
                }
            }
        }
        return alphaOutput
    }

    static func renderAndProcessPage(_ page: PDFPage, displayRect: CGRect) -> (pngData: Data, profile: PDFCleanupProfile)? {
        let maxSideScale = maxRenderedDimension / max(displayRect.width, displayRect.height)
        let pixelBudgetScale = sqrt(maxRenderedPixels / (displayRect.width * displayRect.height))
        let dstScale = max(min(maxSideScale, pixelBudgetScale), 0.25)

        let dstW = max(1, Int((displayRect.width * dstScale).rounded()))
        let dstH = max(1, Int((displayRect.height * dstScale).rounded()))
        let scanDetection = PDFScanDetector.detect(on: page, displayRect: displayRect)

        // Full-page scan: analyze & clean at native scan DPI, then upscale on Metal GPU BEFORE import!
        if scanDetection.isFullScannedPage, let region = scanDetection.regions.first {
            let nativeScale = max(min(CGFloat(region.sourceDPI) / 72.0, dstScale), 0.25)
            let srcW = max(1, Int((displayRect.width * nativeScale).rounded()))
            let srcH = max(1, Int((displayRect.height * nativeScale).rounded()))
            if let rgbaSrc = renderPDFSubRect(page, subRect: displayRect, width: srcW, height: srcH),
               let analyzed = analyzeBitmap(rgbaBytes: rgbaSrc, width: srcW, height: srcH) {
                var profile = analyzed.profile
                profile.scannedRegions = scanDetection.regions
                let finalAlpha: [UInt8]
                if (dstW > Int(Double(srcW) * 1.08) || dstH > Int(Double(srcH) * 1.08)),
                   let upscaled = PDFScanUpscaler.shared.upscaleInkMask(
                       bytes: analyzed.alpha,
                       srcWidth: srcW,
                       srcHeight: srcH,
                       dstWidth: dstW,
                       dstHeight: dstH
                   ) {
                    finalAlpha = upscaled
                } else {
                    finalAlpha = analyzed.alpha
                }
                let finalW = finalAlpha.count == dstW * dstH ? dstW : srcW
                let finalH = finalAlpha.count == dstW * dstH ? dstH : srcH
                guard let pngData = encodeGrayscalePNG(bytes: finalAlpha, width: finalW, height: finalH) else {
                    return nil
                }
                return (pngData, profile)
            }
        }

        guard let rgba = renderPDFSubRect(page, subRect: displayRect, width: dstW, height: dstH),
              var processed = analyzeBitmap(rgbaBytes: rgba, width: dstW, height: dstH) else {
            return nil
        }

        if !scanDetection.regions.isEmpty {
            processed.profile.scannedRegions = scanDetection.regions
            var combinedAlpha = processed.alpha
            for region in scanDetection.regions {
                applyScannedUpscaleToRegion(
                    page: page,
                    displayRect: displayRect,
                    pageUVRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                    targetAlpha: &combinedAlpha,
                    targetSize: (dstW, dstH),
                    region: region,
                    profile: processed.profile
                )
            }
            guard let pngData = encodeGrayscalePNG(bytes: combinedAlpha, width: dstW, height: dstH) else {
                return nil
            }
            return (pngData, processed.profile)
        }

        guard let pngData = encodeGrayscalePNG(bytes: processed.alpha, width: dstW, height: dstH) else {
            return nil
        }
        return (pngData, processed.profile)
    }

    static func renderDetailTile(
        page: PDFPage,
        uvRect: CGRect,
        pixelSize: (width: Int, height: Int),
        profile: PDFCleanupProfile,
        erasedPolygons: [[CGPoint]],
        erasedCutouts: [PDFErasedCutout] = [],
        silhouetteMask: (pngData: Data, uvRect: CGRect)? = nil
    ) -> [UInt8]? {
        let width = pixelSize.width
        let height = pixelSize.height
        guard width > 0, height > 0,
              uvRect.width > 0.0001, uvRect.height > 0.0001 else {
            return nil
        }

        let displayRect = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).standardized
        guard displayRect.width.isFinite, displayRect.height.isFinite,
              displayRect.width > 1, displayRect.height > 1 else {
            return nil
        }

        // Fast path for full scanned pages (or zoomed regions fully inside a pure scanned block):
        // render at source scan DPI with a small UV border and run GPU directional upscaling cleanly.
        if let regions = profile.scannedRegions,
           let covering = regions.first(where: {
               !$0.hasOverlappingVectors && $0.uvRect.insetBy(dx: -0.001, dy: -0.001).contains(uvRect)
           }) {
            let subWPt = uvRect.width * displayRect.width
            let subHPt = uvRect.height * displayRect.height
            let targetDPI = Double(width) / (Double(subWPt) / 72.0)
            if targetDPI > covering.sourceDPI * 1.12 {
                let srcScale = CGFloat(covering.sourceDPI / 72.0)
                let marginPt = 8.0 / max(srcScale, 0.25)
                let padU = marginPt / displayRect.width
                let padV = marginPt / displayRect.height
                let minU = max(0, uvRect.minX - padU)
                let maxU = min(1, uvRect.maxX + padU)
                let minV = max(0, uvRect.minY - padV)
                let maxV = min(1, uvRect.maxY + padV)
                let paddedUV = CGRect(x: minU, y: minV, width: maxU - minU, height: maxV - minV)

                let paddedSub = CGRect(
                    x: displayRect.minX + paddedUV.minX * displayRect.width,
                    y: displayRect.minY + (1.0 - paddedUV.maxY) * displayRect.height,
                    width: paddedUV.width * displayRect.width,
                    height: paddedUV.height * displayRect.height
                )
                let srcW = max(2, Int((paddedSub.width * srcScale).rounded()))
                let srcH = max(2, Int((paddedSub.height * srcScale).rounded()))
                let paddedDstW = max(width, Int((Double(width) * paddedUV.width / uvRect.width).rounded()))
                let paddedDstH = max(height, Int((Double(height) * paddedUV.height / uvRect.height).rounded()))

                if paddedDstW > srcW || paddedDstH > srcH,
                   let rgbaSrc = renderPDFSubRect(page, subRect: paddedSub, width: srcW, height: srcH) {
                    let srcAlpha = extractInkAlpha(rgba: rgbaSrc, width: srcW, height: srcH, uvRect: paddedUV, profile: profile)
                    if let upscaled = PDFScanUpscaler.shared.upscaleInkMask(
                        bytes: srcAlpha,
                        srcWidth: srcW,
                        srcHeight: srcH,
                        dstWidth: paddedDstW,
                        dstHeight: paddedDstH
                    ) {
                        var cropped = [UInt8](repeating: 0, count: width * height)
                        let offX = max(0, min(paddedDstW - width, Int(((uvRect.minX - paddedUV.minX) / paddedUV.width * CGFloat(paddedDstW)).rounded())))
                        let offY = max(0, min(paddedDstH - height, Int(((uvRect.minY - paddedUV.minY) / paddedUV.height * CGFloat(paddedDstH)).rounded())))
                        for y in 0..<height {
                            let srcRow = (offY + y) * paddedDstW + offX
                            let dstRow = y * width
                            cropped[dstRow..<(dstRow + width)] = upscaled[srcRow..<(srcRow + width)]
                        }
                        if !erasedPolygons.isEmpty {
                            applyErasedPolygons(erasedPolygons, uvRect: uvRect, width: width, height: height, to: &cropped)
                        }
                        if !erasedCutouts.isEmpty {
                            applyErasedCutouts(erasedCutouts, uvRect: uvRect, width: width, height: height, to: &cropped)
                        }
                        if let silhouetteMask,
                           let decoded = decodeGrayscaleBitmap(from: silhouetteMask.pngData) {
                            applySilhouetteMask(
                                maskBytes: decoded.bytes,
                                maskWidth: decoded.width,
                                maskHeight: decoded.height,
                                maskUVRect: silhouetteMask.uvRect,
                                tileWidth: width,
                                tileHeight: height,
                                to: &cropped
                            )
                        }
                        return cropped
                    }
                }
            }
            _ = subHPt
        }

        let subRect = CGRect(
            x: displayRect.minX + uvRect.minX * displayRect.width,
            y: displayRect.minY + (1.0 - uvRect.maxY) * displayRect.height,
            width: uvRect.width * displayRect.width,
            height: uvRect.height * displayRect.height
        )
        guard let rgba = renderPDFSubRect(page, subRect: subRect, width: width, height: height) else {
            return nil
        }

        var alphaOutput = extractInkAlpha(rgba: rgba, width: width, height: height, uvRect: uvRect, profile: profile)
        if let regions = profile.scannedRegions, !regions.isEmpty {
            for region in regions where region.uvRect.intersects(uvRect) {
                applyScannedUpscaleToRegion(
                    page: page,
                    displayRect: displayRect,
                    pageUVRect: uvRect,
                    targetAlpha: &alphaOutput,
                    targetSize: (width, height),
                    region: region,
                    profile: profile
                )
            }
        }

        if !erasedPolygons.isEmpty {
            applyErasedPolygons(erasedPolygons, uvRect: uvRect, width: width, height: height, to: &alphaOutput)
        }
        if !erasedCutouts.isEmpty {
            applyErasedCutouts(erasedCutouts, uvRect: uvRect, width: width, height: height, to: &alphaOutput)
        }
        if let silhouetteMask,
           let decoded = decodeGrayscaleBitmap(from: silhouetteMask.pngData) {
            applySilhouetteMask(
                maskBytes: decoded.bytes,
                maskWidth: decoded.width,
                maskHeight: decoded.height,
                maskUVRect: silhouetteMask.uvRect,
                tileWidth: width,
                tileHeight: height,
                to: &alphaOutput
            )
        }

        return alphaOutput
    }

    private static func applyScannedUpscaleToRegion(
        page: PDFPage,
        displayRect: CGRect,
        pageUVRect: CGRect,
        targetAlpha: inout [UInt8],
        targetSize: (width: Int, height: Int),
        region: PDFScannedRegion,
        profile: PDFCleanupProfile
    ) {
        let overlap = region.uvRect.intersection(pageUVRect)
        guard !overlap.isNull, overlap.width > 0.0005, overlap.height > 0.0005 else { return }

        let targetW = targetSize.width
        let targetH = targetSize.height
        let targetDPI = (Double(targetW) / Double(pageUVRect.width)) / (Double(displayRect.width) / 72.0)
        let upscaleFactor = Float(targetDPI / max(region.sourceDPI, 72.0))
        guard upscaleFactor > 1.10 else { return }

        let dx0 = max(0, Int(floor((overlap.minX - pageUVRect.minX) / pageUVRect.width * CGFloat(targetW))))
        let dx1 = min(targetW, Int(ceil((overlap.maxX - pageUVRect.minX) / pageUVRect.width * CGFloat(targetW))))
        let dy0 = max(0, Int(floor((overlap.minY - pageUVRect.minY) / pageUVRect.height * CGFloat(targetH))))
        let dy1 = min(targetH, Int(ceil((overlap.maxY - pageUVRect.minY) / pageUVRect.height * CGFloat(targetH))))
        let subDstW = dx1 - dx0
        let subDstH = dy1 - dy0
        guard subDstW >= 8, subDstH >= 8 else { return }

        let marginDst = 8
        let px0 = max(0, dx0 - marginDst)
        let px1 = min(targetW, dx1 + marginDst)
        let py0 = max(0, dy0 - marginDst)
        let py1 = min(targetH, dy1 + marginDst)
        let paddedDstW = px1 - px0
        let paddedDstH = py1 - py0

        let enhancedCrop: [UInt8]?
        if !region.hasOverlappingVectors {
            let paddedUV = CGRect(
                x: pageUVRect.minX + CGFloat(px0) / CGFloat(targetW) * pageUVRect.width,
                y: pageUVRect.minY + CGFloat(py0) / CGFloat(targetH) * pageUVRect.height,
                width: CGFloat(paddedDstW) / CGFloat(targetW) * pageUVRect.width,
                height: CGFloat(paddedDstH) / CGFloat(targetH) * pageUVRect.height
            )
            let subWorld = CGRect(
                x: displayRect.minX + paddedUV.minX * displayRect.width,
                y: displayRect.minY + (1.0 - paddedUV.maxY) * displayRect.height,
                width: paddedUV.width * displayRect.width,
                height: paddedUV.height * displayRect.height
            )
            let srcScale = CGFloat(region.sourceDPI / 72.0)
            let srcW = max(4, Int((subWorld.width * srcScale).rounded()))
            let srcH = max(4, Int((subWorld.height * srcScale).rounded()))
            if paddedDstW > Int(Double(srcW) * 1.08),
               let rgbaSrc = renderPDFSubRect(page, subRect: subWorld, width: srcW, height: srcH) {
                let srcAlpha = extractInkAlpha(rgba: rgbaSrc, width: srcW, height: srcH, uvRect: paddedUV, profile: profile)
                enhancedCrop = PDFScanUpscaler.shared.upscaleInkMask(
                    bytes: srcAlpha,
                    srcWidth: srcW,
                    srcHeight: srcH,
                    dstWidth: paddedDstW,
                    dstHeight: paddedDstH
                )
            } else {
                enhancedCrop = nil
            }
        } else {
            var cropBytes = [UInt8](repeating: 0, count: paddedDstW * paddedDstH)
            for y in 0..<paddedDstH {
                let srcRow = (py0 + y) * targetW + px0
                let dstRow = y * paddedDstW
                cropBytes[dstRow..<(dstRow + paddedDstW)] = targetAlpha[srcRow..<(srcRow + paddedDstW)]
            }
            enhancedCrop = PDFScanUpscaler.shared.polishInkMaskAtCurrentScale(
                bytes: cropBytes,
                width: paddedDstW,
                height: paddedDstH,
                effectiveScale: min(upscaleFactor, 4.0)
            )
        }

        guard let enhancedCrop, enhancedCrop.count == paddedDstW * paddedDstH else { return }
        for y in dy0..<dy1 {
            let cy = y - py0
            let dstRow = y * targetW
            let cropRow = cy * paddedDstW
            for x in dx0..<dx1 {
                let cx = x - px0
                targetAlpha[dstRow + x] = enhancedCrop[cropRow + cx]
            }
        }
    }

    private static func applyErasedPolygons(
        _ polygons: [[CGPoint]],
        uvRect: CGRect,
        width: Int,
        height: Int,
        to alphaOutput: inout [UInt8]
    ) {
        let relevant = polygons.filter { poly in
            guard poly.count >= 3 else { return false }
            var minX = CGFloat.greatestFiniteMagnitude
            var maxX = -CGFloat.greatestFiniteMagnitude
            var minY = CGFloat.greatestFiniteMagnitude
            var maxY = -CGFloat.greatestFiniteMagnitude
            for pt in poly {
                if pt.x < minX { minX = pt.x }
                if pt.x > maxX { maxX = pt.x }
                if pt.y < minY { minY = pt.y }
                if pt.y > maxY { maxY = pt.y }
            }
            let box = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            return box.intersects(uvRect)
        }
        guard !relevant.isEmpty else { return }

        var eraseMask = [UInt8](repeating: 0, count: width * height)
        let ok = eraseMask.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.setShouldAntialias(false)
            ctx.setFillColor(gray: 1, alpha: 1)
            for poly in relevant {
                ctx.beginPath()
                let first = poly[0]
                ctx.move(to: CGPoint(
                    x: (first.x - uvRect.minX) / uvRect.width * CGFloat(width),
                    y: (first.y - uvRect.minY) / uvRect.height * CGFloat(height)
                ))
                for pt in poly.dropFirst() {
                    ctx.addLine(to: CGPoint(
                        x: (pt.x - uvRect.minX) / uvRect.width * CGFloat(width),
                        y: (pt.y - uvRect.minY) / uvRect.height * CGFloat(height)
                    ))
                }
                ctx.closePath()
                ctx.fillPath()
            }
            return true
        }
        guard ok else { return }
        for idx in 0..<alphaOutput.count where eraseMask[idx] > 0 {
            let cut = Int(eraseMask[idx])
            alphaOutput[idx] = UInt8((Int(alphaOutput[idx]) * (255 - cut) + 127) / 255)
        }
    }

    private static func applySilhouetteMask(
        maskBytes: [UInt8],
        maskWidth: Int,
        maskHeight: Int,
        maskUVRect: CGRect,
        tileWidth: Int,
        tileHeight: Int,
        to alphaOutput: inout [UInt8]
    ) {
        guard maskWidth > 0, maskHeight > 0, tileWidth > 0, tileHeight > 0,
              maskBytes.count >= maskWidth * maskHeight,
              maskUVRect.width > 0.0001, maskUVRect.height > 0.0001 else {
            return
        }
        for y in 0..<tileHeight {
            let v = maskUVRect.minY + (CGFloat(y) + 0.5) / CGFloat(tileHeight) * maskUVRect.height
            let myCenter = Int(floor(v * CGFloat(maskHeight)))
            let my0 = max(0, myCenter - 2)
            let my1 = min(maskHeight - 1, myCenter + 2)
            let dstRow = y * tileWidth
            if my0 > my1 {
                for x in 0..<tileWidth { alphaOutput[dstRow + x] = 0 }
                continue
            }
            for x in 0..<tileWidth {
                let u = maskUVRect.minX + (CGFloat(x) + 0.5) / CGFloat(tileWidth) * maskUVRect.width
                let mxCenter = Int(floor(u * CGFloat(maskWidth)))
                let mx0 = max(0, mxCenter - 2)
                let mx1 = min(maskWidth - 1, mxCenter + 2)
                if mx0 > mx1 {
                    alphaOutput[dstRow + x] = 0
                    continue
                }
                var peak: UInt8 = 0
                for my in my0...my1 {
                    let mRow = my * maskWidth
                    for mx in mx0...mx1 {
                        let val = maskBytes[mRow + mx]
                        if val > peak { peak = val }
                    }
                }
                if peak < 2 {
                    alphaOutput[dstRow + x] = 0
                }
            }
        }
    }

    static func applyErasedCutouts(
        _ cutouts: [PDFErasedCutout],
        uvRect: CGRect,
        width: Int,
        height: Int,
        to alphaOutput: inout [UInt8]
    ) {
        for cutout in cutouts {
            guard cutout.uvRect.width > 0.00001, cutout.uvRect.height > 0.00001,
                  let decoded = decodeGrayscaleBitmap(from: cutout.maskPNGData),
                  decoded.width > 0, decoded.height > 0 else {
                continue
            }

            let mw = decoded.width
            let mh = decoded.height
            let maskBytes = decoded.bytes
            let expandedCutoutUV = cutout.uvRect.insetBy(dx: -1.0 / CGFloat(mw), dy: -1.0 / CGFloat(mh))
            let overlap = expandedCutoutUV.intersection(uvRect)
            guard !overlap.isNull, !overlap.isEmpty else {
                continue
            }

            let x0 = max(0, Int(floor((overlap.minX - uvRect.minX) / uvRect.width * CGFloat(width))))
            let x1 = min(width - 1, Int(ceil((overlap.maxX - uvRect.minX) / uvRect.width * CGFloat(width))))
            let y0 = max(0, Int(floor((overlap.minY - uvRect.minY) / uvRect.height * CGFloat(height))))
            let y1 = min(height - 1, Int(ceil((overlap.maxY - uvRect.minY) / uvRect.height * CGFloat(height))))
            guard x1 >= x0, y1 >= y0 else { continue }

            for y in y0...y1 {
                let v = uvRect.minY + (CGFloat(y) + 0.5) / CGFloat(height) * uvRect.height
                let myCenter = Int(floor((v - cutout.uvRect.minY) / cutout.uvRect.height * CGFloat(mh)))
                let my0 = max(0, myCenter - 1)
                let my1 = min(mh - 1, myCenter + 1)
                guard my0 <= my1 else { continue }
                let dstRow = y * width

                for x in x0...x1 {
                    let u = uvRect.minX + (CGFloat(x) + 0.5) / CGFloat(width) * uvRect.width
                    let mxCenter = Int(floor((u - cutout.uvRect.minX) / cutout.uvRect.width * CGFloat(mw)))
                    let mx0 = max(0, mxCenter - 1)
                    let mx1 = min(mw - 1, mxCenter + 1)
                    guard mx0 <= mx1 else { continue }

                    var peak: UInt8 = 0
                    for my in my0...my1 {
                        let mRow = my * mw
                        for mx in mx0...mx1 {
                            let val = maskBytes[mRow + mx]
                            if val > peak { peak = val }
                        }
                    }
                    if peak >= 1 {
                        alphaOutput[dstRow + x] = 0
                    }
                }
            }
        }
    }

    static func processBitmap(rgbaBytes: [UInt8], width: Int, height: Int) -> (pngData: Data, profile: PDFCleanupProfile)? {
        guard let result = analyzeBitmap(rgbaBytes: rgbaBytes, width: width, height: height),
              let pngData = encodeGrayscalePNG(bytes: result.alpha, width: width, height: height) else {
            return nil
        }
        return (pngData, result.profile)
    }

    private static func analyzeBitmap(rgbaBytes: [UInt8], width: Int, height: Int) -> (alpha: [UInt8], profile: PDFCleanupProfile)? {
        let pixelCount = width * height
        guard pixelCount > 0, rgbaBytes.count >= pixelCount * 4 else { return nil }

        var intensity = [Float](repeating: 0, count: pixelCount)
        var histogram = [Int](repeating: 0, count: 256)
        var sampleCount = 0
        let sampleStride = max(1, pixelCount / 4096)

        for index in 0..<pixelCount {
            let offset = index * 4
            let r = Float(rgbaBytes[offset])
            let g = Float(rgbaBytes[offset + 1])
            let b = Float(rgbaBytes[offset + 2])
            let luminance = 0.299 * r + 0.587 * g + 0.114 * b
            let darkestChannel = min(r, min(g, b))
            let combined = 0.6 * luminance + 0.4 * darkestChannel
            intensity[index] = combined
            if index % sampleStride == 0 {
                let bucket = min(max(Int(combined.rounded()), 0), 255)
                histogram[bucket] += 1
                sampleCount += 1
            }
        }

        // If a page has light text on a dark background, invert intensity before background cleanup.
        var darkSamples = 0
        for bucket in 0..<105 {
            darkSamples += histogram[bucket]
        }
        let shouldInvert = sampleCount > 0 && Double(darkSamples) / Double(sampleCount) > 0.60
        if shouldInvert {
            for index in 0..<pixelCount {
                intensity[index] = 255 - intensity[index]
            }
        }

        let block = max(8, max(width, height) / 225)
        let gridW = max(1, (width + block - 1) / block)
        let gridH = max(1, (height + block - 1) / block)
        let gridCount = gridW * gridH
        var coarse = [Float](repeating: 0, count: gridCount)

        for gy in 0..<gridH {
            let yStart = gy * block
            let yEnd = min(height, yStart + block)
            for gx in 0..<gridW {
                let xStart = gx * block
                let xEnd = min(width, xStart + block)
                var cellMax: Float = 0
                for y in yStart..<yEnd {
                    let rowBase = y * width
                    for x in xStart..<xEnd {
                        let val = intensity[rowBase + x]
                        if val > cellMax {
                            cellMax = val
                        }
                    }
                }
                coarse[gy * gridW + gx] = cellMax
            }
        }

        // Dilate local max across ~56 px neighborhood so bold strokes and tables don't darken background.
        let maxRadius = 3
        var temp = coarse
        for gy in 0..<gridH {
            let rowBase = gy * gridW
            for gx in 0..<gridW {
                var best: Float = 0
                let xMin = max(0, gx - maxRadius)
                let xMax = min(gridW - 1, gx + maxRadius)
                for nx in xMin...xMax {
                    let val = coarse[rowBase + nx]
                    if val > best { best = val }
                }
                temp[rowBase + gx] = best
            }
        }
        for gy in 0..<gridH {
            let yMin = max(0, gy - maxRadius)
            let yMax = min(gridH - 1, gy + maxRadius)
            for gx in 0..<gridW {
                var best: Float = 0
                for ny in yMin...yMax {
                    let val = temp[ny * gridW + gx]
                    if val > best { best = val }
                }
                coarse[gy * gridW + gx] = best
            }
        }

        // Smooth the coarse illumination field so shadow removal has no block seams.
        let blurRadius = 2
        for _ in 0..<2 {
            for gy in 0..<gridH {
                let rowBase = gy * gridW
                for gx in 0..<gridW {
                    let xMin = max(0, gx - blurRadius)
                    let xMax = min(gridW - 1, gx + blurRadius)
                    var sum: Float = 0
                    for nx in xMin...xMax {
                        sum += coarse[rowBase + nx]
                    }
                    temp[rowBase + gx] = sum / Float(xMax - xMin + 1)
                }
            }
            for gy in 0..<gridH {
                let yMin = max(0, gy - blurRadius)
                let yMax = min(gridH - 1, gy + blurRadius)
                for gx in 0..<gridW {
                    var sum: Float = 0
                    for ny in yMin...yMax {
                        sum += temp[ny * gridW + gx]
                    }
                    coarse[gy * gridW + gx] = sum / Float(yMax - yMin + 1)
                }
            }
        }

        var sortedCoarse = coarse
        for index in 0..<gridCount {
            coarse[index] = max(coarse[index], 96)
        }
        sortedCoarse.sort()
        let tenthPercentileBG = sortedCoarse[max(0, gridCount / 10)]
        let isCleanDigitalPage = tenthPercentileBG >= 245

        let whitePoint: Float = isCleanDigitalPage ? 0.94 : 0.87
        let blackPoint: Float = isCleanDigitalPage ? 0.30 : 0.42
        let range = whitePoint - blackPoint

        var alphaOutput = [UInt8](repeating: 0, count: pixelCount)
        let halfBlock = Float(block) * 0.5
        let invBlock = 1.0 / Float(block)

        for y in 0..<height {
            let fy = max(0, min(Float(gridH - 1), (Float(y) + 0.5 - halfBlock) * invBlock))
            let y0 = Int(fy)
            let y1 = min(gridH - 1, y0 + 1)
            let ty = fy - Float(y0)
            let row0 = y0 * gridW
            let row1 = y1 * gridW
            let outRow = y * width

            for x in 0..<width {
                let fx = max(0, min(Float(gridW - 1), (Float(x) + 0.5 - halfBlock) * invBlock))
                let x0 = Int(fx)
                let x1 = min(gridW - 1, x0 + 1)
                let tx = fx - Float(x0)

                let top = coarse[row0 + x0] + (coarse[row0 + x1] - coarse[row0 + x0]) * tx
                let bottom = coarse[row1 + x0] + (coarse[row1 + x1] - coarse[row1 + x0]) * tx
                let localBG = max(top + (bottom - top) * ty, 1)

                let ratio = min(1.0, intensity[outRow + x] / localBG)
                if ratio >= whitePoint {
                    alphaOutput[outRow + x] = 0
                } else if ratio <= blackPoint {
                    alphaOutput[outRow + x] = 255
                } else {
                    let t = (whitePoint - ratio) / range
                    let smooth = t * t * (3 - 2 * t)
                    alphaOutput[outRow + x] = UInt8((smooth * 255).rounded())
                }
            }
        }

        let profile: PDFCleanupProfile
        if isCleanDigitalPage {
            profile = PDFCleanupProfile(
                invertDarkBackground: shouldInvert,
                isCleanDigital: true,
                gridWidth: nil,
                gridHeight: nil,
                backgroundGrid: nil
            )
        } else {
            let bgW = min(gridW, 32)
            let bgH = min(gridH, 32)
            var bgGrid = [UInt8](repeating: 255, count: bgW * bgH)
            for by in 0..<bgH {
                let sy = (Float(by) + 0.5) / Float(bgH) * Float(gridH) - 0.5
                let y0 = max(0, min(gridH - 1, Int(floor(sy))))
                let y1 = min(gridH - 1, y0 + 1)
                let ty = max(0, min(1, sy - Float(y0)))
                for bx in 0..<bgW {
                    let sx = (Float(bx) + 0.5) / Float(bgW) * Float(gridW) - 0.5
                    let x0 = max(0, min(gridW - 1, Int(floor(sx))))
                    let x1 = min(gridW - 1, x0 + 1)
                    let tx = max(0, min(1, sx - Float(x0)))
                    let top = coarse[y0 * gridW + x0] + (coarse[y0 * gridW + x1] - coarse[y0 * gridW + x0]) * tx
                    let bot = coarse[y1 * gridW + x0] + (coarse[y1 * gridW + x1] - coarse[y1 * gridW + x0]) * tx
                    let val = top + (bot - top) * ty
                    bgGrid[by * bgW + bx] = UInt8(min(255, max(96, Int(val.rounded()))))
                }
            }
            profile = PDFCleanupProfile(
                invertDarkBackground: shouldInvert,
                isCleanDigital: false,
                gridWidth: bgW,
                gridHeight: bgH,
                backgroundGrid: bgGrid
            )
        }
        return (alphaOutput, profile)
    }

    private static func encodeGrayscalePNG(bytes: [UInt8], width: Int, height: Int) -> Data? {
        let cfData = Data(bytes) as CFData
        guard let provider = CGDataProvider(data: cfData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: width,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }
}
