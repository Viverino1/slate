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

nonisolated struct ImportedPDFColorObject: Sendable {
    let frame: CGRect
    let pngData: Data
}

nonisolated struct ImportedPDFPage: Sendable {
    let size: CGSize
    let pngData: Data
    let pageIndex: Int
    let cleanupProfile: PDFCleanupProfile
    let colorObjects: [ImportedPDFColorObject]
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
    // 12pt text has about 9.25pt of visible ink height. At 2.3 canvas units per PDF point
    // it fills about 21.3 units, roughly 75% of the 28pt canvas grid box.
    static let canvasScale: CGFloat = 2.3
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

            var pages: [ImportedPDFPage] = []
            pages.reserveCapacity(rawPages.count)

            for (index, item) in rawPages.enumerated() {
                try Task.checkCancellation()
                let targetSize = CGSize(
                    width: max(item.displayRect.width * Self.canvasScale, 120),
                    height: max(item.displayRect.height * Self.canvasScale, 120)
                )
                guard let processed = renderAndProcessPage(item.page, displayRect: item.displayRect, pageSize: targetSize) else {
                    throw PDFImportError.processingFailed
                }
                pages.append(
                    ImportedPDFPage(
                        size: targetSize,
                        pngData: processed.pngData,
                        pageIndex: item.pageIndex,
                        cleanupProfile: processed.profile,
                        colorObjects: processed.colorObjects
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
    static func extractTappedElement(
        from page: CanvasPDFPage,
        at point: CGPoint,
        tolerance: CGFloat,
        sourcePDF: Data?
    ) -> (cutout: CanvasPDFPage, erasedPage: CanvasPDFPage?)? {
        guard page.frame.contains(point), page.frame.width > 0, page.frame.height > 0,
              let decoded = cachedOrDecodeGrayscaleBitmap(for: page) else { return nil }

        let uv = worldPointToNormalizedUV(point, in: page)
        let swapsAxes = !page.rotation.isMultiple(of: 2)
        let pixelScaleX = CGFloat(decoded.width) / (swapsAxes ? page.frame.height : page.frame.width)
        let pixelScaleY = CGFloat(decoded.height) / (swapsAxes ? page.frame.width : page.frame.height)
        let center = CGPoint(x: uv.x * CGFloat(decoded.width), y: uv.y * CGFloat(decoded.height))
        let radiusX = max(tolerance * pixelScaleX, 1)
        let radiusY = max(tolerance * pixelScaleY, 1)
        let minX = max(0, Int(floor(center.x - radiusX)))
        let maxX = min(decoded.width - 1, Int(ceil(center.x + radiusX)))
        let minY = max(0, Int(floor(center.y - radiusY)))
        let maxY = min(decoded.height - 1, Int(ceil(center.y + radiusY)))
        guard minX <= maxX, minY <= maxY else { return nil }

        var nearestInk: (index: Int, distance: CGFloat)?
        var nearestCore: (index: Int, distance: CGFloat)?
        for y in minY...maxY {
            let dy = (CGFloat(y) + 0.5 - center.y) / radiusY
            for x in minX...maxX {
                let index = y * decoded.width + x
                let strength = decoded.bytes[index]
                guard strength >= lightInkThreshold else { continue }
                let dx = (CGFloat(x) + 0.5 - center.x) / radiusX
                let distance = dx * dx + dy * dy
                guard distance <= 1 else { continue }
                if distance < (nearestInk?.distance ?? .infinity) {
                    nearestInk = (index, distance)
                }
                if strength >= coreThreshold, distance < (nearestCore?.distance ?? .infinity) {
                    nearestCore = (index, distance)
                }
            }
        }
        guard let seed = nearestInk?.index else { return nil }

        // Previously lifted PDF content is already a single editable object.
        if page.isCutout { return (page, nil) }

        let hitUV = CGPoint(x: (CGFloat(seed % decoded.width) + 0.5) / CGFloat(decoded.width),
                            y: (CGFloat(seed / decoded.width) + 0.5) / CGFloat(decoded.height))
        if let sourcePDF, let wordBounds = sourceWordBounds(at: hitUV, on: page, pdfData: sourcePDF),
           let word = extractCutout(from: page, lassoWorldPoints: [
                CGPoint(x: wordBounds.minX, y: wordBounds.minY),
                CGPoint(x: wordBounds.maxX, y: wordBounds.minY),
                CGPoint(x: wordBounds.maxX, y: wordBounds.maxY),
                CGPoint(x: wordBounds.minX, y: wordBounds.maxY)
           ]) {
            return word
        }

        var bytes = decoded.bytes
        var scratch = [UInt8](repeating: 0, count: bytes.count)
        // The nearest pixel can be on the soft edge of a stronger mark.
        let element = extractConnectedInk(in: &bytes, scratch: &scratch,
                                          width: decoded.width, height: decoded.height,
                                          seeds: [seed], captureCutout: true)
            ?? nearestCore.flatMap {
                extractConnectedInk(in: &bytes, scratch: &scratch,
                                    width: decoded.width, height: decoded.height,
                                    seeds: [$0.index], captureCutout: true)
            }
        guard let element else { return nil }
        return makeCutout(from: page, extracted: element, remainingBytes: bytes,
                          width: decoded.width, height: decoded.height)
    }

    @MainActor
    private static func sourceWordBounds(at uv: CGPoint, on page: CanvasPDFPage, pdfData: Data) -> CGRect? {
        guard let index = page.sourcePageIndex, let document = PDFDocument(data: pdfData),
              (0..<document.pageCount).contains(index), let source = document.page(at: index) else { return nil }

        let transform = source.transform(for: .cropBox)
        let displayRect = source.bounds(for: .cropBox).applying(transform).standardized
        let sourceUV = page.sourceUVRect ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        guard !displayRect.isEmpty, !sourceUV.isEmpty else { return nil }

        let displayPoint = CGPoint(
            x: displayRect.minX + (sourceUV.minX + uv.x * sourceUV.width) * displayRect.width,
            y: displayRect.maxY - (sourceUV.minY + uv.y * sourceUV.height) * displayRect.height
        )
        guard let selection = source.selectionForWord(at: displayPoint.applying(transform.inverted())),
              let text = selection.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let word = selection.bounds(for: source).applying(transform).standardized
        let wordUV = CGRect(
            x: ((word.minX - displayRect.minX) / displayRect.width - sourceUV.minX) / sourceUV.width,
            y: ((displayRect.maxY - word.maxY) / displayRect.height - sourceUV.minY) / sourceUV.height,
            width: word.width / displayRect.width / sourceUV.width,
            height: word.height / displayRect.height / sourceUV.height
        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !wordUV.isEmpty, wordUV.contains(uv) else { return nil }
        return normalizedUVRectToWorldFrame(wordUV, on: page)
    }

    @MainActor
    static func extractCutout(
        from page: CanvasPDFPage,
        lassoWorldPoints: [CGPoint]
    ) -> (cutout: CanvasPDFPage, erasedPage: CanvasPDFPage?)? {
        guard lassoWorldPoints.count >= 3,
              page.frame.width > 0, page.frame.height > 0,
              let decoded = cachedOrDecodeGrayscaleBitmap(for: page) else {
            return nil
        }

        let width = decoded.width
        let height = decoded.height
        var pageBytes = decoded.bytes
        let lassoPixels: [CGPoint] = lassoWorldPoints.map { pt in
            let uv = worldPointToNormalizedUV(pt, in: page)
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
        var seeds: [Int] = []
        for ly in 0..<cropH {
            let row = (minPY + ly) * width + minPX
            for lx in 0..<cropW where maskBytes[ly * cropW + lx] != 0 && pageBytes[row + lx] > 0 {
                seeds.append(row + lx)
            }
        }

        guard let extracted = extractConnectedInk(
            in: &pageBytes,
            scratch: &selectedScratch,
            width: width,
            height: height,
            seeds: seeds,
            minimumCoverageDivisor: 3,
            captureCutout: true
        ) else {
            return nil
        }
        return makeCutout(from: page, extracted: extracted, remainingBytes: pageBytes, width: width, height: height)
    }

    @MainActor
    private static func makeCutout(
        from page: CanvasPDFPage,
        extracted: ExtractedInk,
        remainingBytes: [UInt8],
        width: Int,
        height: Int
    ) -> (cutout: CanvasPDFPage, erasedPage: CanvasPDFPage?)? {
        if page.isCutout, !remainingBytes.contains(where: { $0 > 0 }) {
            return (page, nil)
        }

        guard let cutoutPNG = encodeGrayscalePNG(bytes: extracted.bytes, width: extracted.width, height: extracted.height) else {
            return nil
        }

        let localUV = extracted.uvRect(pageWidth: width, pageHeight: height)
        let cutoutPage = CanvasPDFPage(
            frame: normalizedUVRectToWorldFrame(localUV, on: page),
            rotation: page.rotation,
            isCutout: true,
            color: page.color,
            pngData: cutoutPNG,
            workbookPart: page.workbookPart
        )
        guard let erasedPage = makeErasedPage(page, bytes: remainingBytes, width: width, height: height, editedRegions: [localUV]) else {
            return nil
        }
        return (cutoutPage, erasedPage)
    }

    @MainActor
    private static func makeErasedPage(
        _ page: CanvasPDFPage,
        bytes: [UInt8],
        width: Int,
        height: Int,
        editedRegions: [CGRect]
    ) -> CanvasPDFPage? {
        var frame = page.frame
        var remainingBytes = bytes
        var remainingWidth = width
        var remainingHeight = height

        if page.isCutout {
            var minX = width
            var minY = height
            var maxX = -1
            var maxY = -1
            for index in bytes.indices where bytes[index] > 0 {
                minX = min(minX, index % width)
                minY = min(minY, index / width)
                maxX = max(maxX, index % width)
                maxY = max(maxY, index / width)
            }
            guard maxX >= minX, maxY >= minY else { return nil }
            remainingWidth = maxX - minX + 1
            remainingHeight = maxY - minY + 1
            if remainingWidth != width || remainingHeight != height {
                remainingBytes = []
                remainingBytes.reserveCapacity(remainingWidth * remainingHeight)
                for y in minY...maxY {
                    let start = y * width + minX
                    remainingBytes.append(contentsOf: bytes[start..<(start + remainingWidth)])
                }
                let uvRect = CGRect(
                    x: CGFloat(minX) / CGFloat(width),
                    y: CGFloat(minY) / CGFloat(height),
                    width: CGFloat(remainingWidth) / CGFloat(width),
                    height: CGFloat(remainingHeight) / CGFloat(height)
                )
                frame = normalizedUVRectToWorldFrame(uvRect, on: page)
            }
        }

        guard let png = encodeGrayscalePNG(bytes: remainingBytes, width: remainingWidth, height: remainingHeight) else {
            return nil
        }
        let erasedPage = CanvasPDFPage(
            id: page.id,
            documentID: page.documentID,
            frame: frame,
            rotation: page.rotation,
            isCutout: page.isCutout,
            color: page.color,
            pngData: png,
            sourceDocumentID: page.isCutout ? nil : page.sourceDocumentID,
            sourcePageIndex: page.isCutout ? nil : page.sourcePageIndex,
            cleanupProfile: page.isCutout ? nil : page.cleanupProfile,
            erasedPolygons: page.isCutout ? [] : page.erasedPolygons,
            erasedCutouts: page.isCutout ? [] : page.erasedCutouts,
            erasedInkRegions: page.isCutout ? [] : page.erasedInkRegions + editedRegions,
            sourceUVRect: page.isCutout ? nil : page.sourceUVRect,
            workbookPart: page.workbookPart
        )
        storeDecodedBitmap(storage: erasedPage.storage, bytes: remainingBytes, width: remainingWidth, height: remainingHeight)
        return erasedPage
    }

    @MainActor
    private static var decodedBitmapCache: [(storage: CanvasPDFPage.MaskStorage, bytes: [UInt8], width: Int, height: Int)] = []

    @MainActor
    private static func cachedOrDecodeGrayscaleBitmap(for page: CanvasPDFPage) -> (bytes: [UInt8], width: Int, height: Int)? {
        if let hitIndex = decodedBitmapCache.firstIndex(where: { $0.storage === page.storage }) {
            let entry = decodedBitmapCache.remove(at: hitIndex)
            decodedBitmapCache.append(entry)
            return (entry.bytes, entry.width, entry.height)
        }
        guard let decoded = decodeGrayscaleBitmap(from: page.pngData) else { return nil }
        storeDecodedBitmap(storage: page.storage, bytes: decoded.bytes, width: decoded.width, height: decoded.height)
        return decoded
    }

    @MainActor
    private static func storeDecodedBitmap(storage: CanvasPDFPage.MaskStorage, bytes: [UInt8], width: Int, height: Int) {
        decodedBitmapCache.removeAll { $0.storage === storage }
        decodedBitmapCache.append((storage: storage, bytes: bytes, width: width, height: height))
        if decodedBitmapCache.count > 4 {
            decodedBitmapCache.removeFirst(decodedBitmapCache.count - 4)
        }
    }

    struct LivePDFErasePatch {
        let pageID: UUID
        let width: Int
        let height: Int
        var dirtyRect: CGRect
    }

    @MainActor
    final class PDFObjectEraseBuffer {
        let sourcePage: CanvasPDFPage
        let width: Int
        let height: Int
        private(set) var bytes: [UInt8]
        private lazy var selectedScratch = [UInt8](repeating: 0, count: width * height)
        private var editedRegions: [CGRect] = []
        private(set) var didModify = false
        var isCompletelyEmpty: Bool { sourcePage.isCutout && !bytes.contains(where: { $0 > 0 }) }

        init?(page: CanvasPDFPage) {
            guard page.frame.width > 0, page.frame.height > 0,
                  let decoded = PDFImporter.cachedOrDecodeGrayscaleBitmap(for: page) else {
                return nil
            }
            self.sourcePage = page
            self.width = decoded.width
            self.height = decoded.height
            self.bytes = decoded.bytes
        }

        func eraseCapsule(from start: CGPoint, to end: CGPoint, radius: CGFloat, mode: EraserMode = .object) -> LivePDFErasePatch? {
            let uv0 = PDFImporter.worldPointToNormalizedUV(start, in: sourcePage)
            let uv1 = PDFImporter.worldPointToNormalizedUV(end, in: sourcePage)
            let p0 = CGPoint(x: uv0.x * CGFloat(width), y: uv0.y * CGFloat(height))
            let p1 = CGPoint(x: uv1.x * CGFloat(width), y: uv1.y * CGFloat(height))

            let swapsAxes = (sourcePage.rotation & 1) != 0
            let pxPerWorldX = CGFloat(width) / (swapsAxes ? sourcePage.frame.height : sourcePage.frame.width)
            let pxPerWorldY = CGFloat(height) / (swapsAxes ? sourcePage.frame.width : sourcePage.frame.height)
            let radiusX = max(radius * pxPerWorldX, 0.5)
            let radiusY = max(radius * pxPerWorldY, 0.5)

            let minPX = max(0, Int(floor(min(p0.x, p1.x) - radiusX)))
            let maxPX = min(width - 1, Int(ceil(max(p0.x, p1.x) + radiusX)))
            let minPY = max(0, Int(floor(min(p0.y, p1.y) - radiusY)))
            let maxPY = min(height - 1, Int(ceil(max(p0.y, p1.y) + radiusY)))
            guard maxPX >= minPX, maxPY >= minPY else { return nil }

            let dx = (p1.x - p0.x) / radiusX
            let dy = (p1.y - p0.y) / radiusY
            let lenSq = dx * dx + dy * dy

            var seeds: [Int] = []
            for py in minPY...maxPY {
                let y = (CGFloat(py) + 0.5 - p0.y) / radiusY
                for px in minPX...maxPX where bytes[py * width + px] > 0 {
                    let x = (CGFloat(px) + 0.5 - p0.x) / radiusX
                    let projection = lenSq > 1e-6 ? max(0, min(1, (x * dx + y * dy) / lenSq)) : 0
                    let distanceX = x - dx * projection
                    let distanceY = y - dy * projection
                    if distanceX * distanceX + distanceY * distanceY <= 1 {
                        seeds.append(py * width + px)
                    }
                }
            }

            guard !seeds.isEmpty else { return nil }
            let dirtyRect: CGRect
            if mode == .precision {
                for index in seeds { bytes[index] = 0 }
                dirtyRect = CGRect(x: minPX, y: minPY, width: maxPX - minPX + 1, height: maxPY - minPY + 1)
            } else {
                guard let extracted = PDFImporter.extractConnectedInk(
                    in: &bytes,
                    scratch: &selectedScratch,
                    width: width,
                    height: height,
                    seeds: seeds
                ) else {
                    return nil
                }
                dirtyRect = CGRect(x: extracted.trimMinX, y: extracted.trimMinY, width: extracted.width, height: extracted.height)
            }

            didModify = true
            if !sourcePage.isCutout {
                editedRegions.append(CGRect(
                    x: dirtyRect.minX / CGFloat(width), y: dirtyRect.minY / CGFloat(height),
                    width: dirtyRect.width / CGFloat(width), height: dirtyRect.height / CGFloat(height)
                ))
            }
            return LivePDFErasePatch(pageID: sourcePage.id, width: width, height: height, dirtyRect: dirtyRect)
        }

        func finalizeErasedPage() -> CanvasPDFPage? {
            guard didModify else { return nil }
            return PDFImporter.makeErasedPage(sourcePage, bytes: bytes, width: width, height: height, editedRegions: editedRegions)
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
            width: abs(wc1.x - wc0.x),
            height: abs(wc1.y - wc0.y)
        )
    }

    private struct ExtractedInk {
        let bytes: [UInt8]
        let trimMinX: Int
        let trimMinY: Int
        let width: Int
        let height: Int

        func uvRect(pageWidth: Int, pageHeight: Int) -> CGRect {
            CGRect(
                x: CGFloat(trimMinX) / CGFloat(pageWidth),
                y: CGFloat(trimMinY) / CGFloat(pageHeight),
                width: CGFloat(width) / CGFloat(pageWidth),
                height: CGFloat(height) / CGFloat(pageHeight)
            )
        }
    }

    private static let coreThreshold: UInt8 = 128
    private static let lightInkThreshold: UInt8 = 28

    private static func extractConnectedInk(
        in pageBytes: inout [UInt8],
        scratch: inout [UInt8],
        width: Int,
        height: Int,
        seeds: [Int],
        minimumCoverageDivisor: Int? = nil,
        captureCutout: Bool = false
    ) -> ExtractedInk? {
        guard !seeds.isEmpty else { return nil }
        let seedMark: UInt8 = 1
        let visitedMark: UInt8 = 2
        let selectedMark: UInt8 = 3
        var touched = seeds
        for seed in seeds { scratch[seed] = seedMark }
        defer {
            for index in touched { scratch[index] = 0 }
        }

        var component: [Int] = []
        var selected: [Int] = []
        for threshold in [coreThreshold, lightInkThreshold] {
            for seed in seeds where scratch[seed] == seedMark && pageBytes[seed] >= threshold {
                component.removeAll(keepingCapacity: true)
                component.append(seed)
                scratch[seed] = visitedMark
                var head = 0
                var hitCount = 1
                var touchesStrongInk = false
                while head < component.count {
                    let index = component[head]
                    head += 1
                    let x = index % width
                    let y = index / width
                    func visit(_ neighbor: Int) {
                        let value = pageBytes[neighbor]
                        guard value >= threshold else { return }
                        if threshold == lightInkThreshold && value >= coreThreshold {
                            touchesStrongInk = true
                            return
                        }
                        let mark = scratch[neighbor]
                        guard mark < visitedMark else { return }
                        scratch[neighbor] = visitedMark
                        component.append(neighbor)
                        if mark == seedMark {
                            hitCount += 1
                        } else {
                            touched.append(neighbor)
                        }
                    }
                    if x > 0 { visit(index - 1) }
                    if x + 1 < width { visit(index + 1) }
                    if y > 0 { visit(index - width) }
                    if y + 1 < height { visit(index + width) }
                }
                let hasCoverage = minimumCoverageDivisor.map { hitCount * $0 >= component.count } ?? true
                if hasCoverage && !touchesStrongInk {
                    for index in component { scratch[index] = selectedMark }
                    selected.append(contentsOf: component)
                }
            }
        }

        // Follow soft edges close to selected ink while protecting other marks.
        var haloStart = 0
        for _ in 0..<4 {
            let haloEnd = selected.count
            guard haloStart < haloEnd else { break }
            for offset in haloStart..<haloEnd {
                let index = selected[offset]
                let x = index % width
                let y = index / width
                for ny in max(0, y - 1)...min(height - 1, y + 1) {
                    for nx in max(0, x - 1)...min(width - 1, x + 1) {
                        let neighbor = ny * width + nx
                        guard pageBytes[neighbor] > 0, pageBytes[neighbor] < coreThreshold,
                              scratch[neighbor] < selectedMark else { continue }
                        func touchesRetainedCore(_ adjacent: Int) -> Bool {
                            pageBytes[adjacent] >= coreThreshold && scratch[adjacent] != selectedMark
                        }
                        guard !(nx > 0 && touchesRetainedCore(neighbor - 1)),
                              !(nx + 1 < width && touchesRetainedCore(neighbor + 1)),
                              !(ny > 0 && touchesRetainedCore(neighbor - width)),
                              !(ny + 1 < height && touchesRetainedCore(neighbor + width)) else { continue }
                        if scratch[neighbor] == 0 { touched.append(neighbor) }
                        scratch[neighbor] = selectedMark
                        selected.append(neighbor)
                    }
                }
            }
            haloStart = haloEnd
        }

        if minimumCoverageDivisor == nil {
            // A sweep can also clean up faint pixels that have no selectable core.
            selected.append(contentsOf: seeds.filter { scratch[$0] != selectedMark && pageBytes[$0] < lightInkThreshold })
        }
        guard !selected.isEmpty else { return nil }

        var minX = width - 1
        var minY = height - 1
        var maxX = 0
        var maxY = 0
        for index in selected {
            let x = index % width
            let y = index / width
            minX = min(x, minX)
            minY = min(y, minY)
            maxX = max(x, maxX)
            maxY = max(y, maxY)
        }
        let cropWidth = maxX - minX + 1
        let cropHeight = maxY - minY + 1
        var cutout: [UInt8] = []
        if captureCutout {
            cutout = [UInt8](repeating: 0, count: cropWidth * cropHeight)
            for index in selected {
                let x = index % width - minX
                let y = index / width - minY
                cutout[y * cropWidth + x] = pageBytes[index]
            }
        }
        for index in selected { pageBytes[index] = 0 }
        return ExtractedInk(bytes: cutout, trimMinX: minX, trimMinY: minY, width: cropWidth, height: cropHeight)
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

    static func renderPDFSubRect(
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

    static func renderAndProcessPage(
        _ page: PDFPage,
        displayRect: CGRect,
        pageSize: CGSize
    ) -> (pngData: Data, profile: PDFCleanupProfile, colorObjects: [ImportedPDFColorObject])? {
        let maxSideScale = maxRenderedDimension / max(displayRect.width, displayRect.height)
        let pixelBudgetScale = sqrt(maxRenderedPixels / (displayRect.width * displayRect.height))
        let dstScale = max(min(maxSideScale, pixelBudgetScale), 0.25)

        let dstW = max(1, Int((displayRect.width * dstScale).rounded()))
        let dstH = max(1, Int((displayRect.height * dstScale).rounded()))
        let scanDetection = PDFScanDetector.detect(on: page, displayRect: displayRect)
        let colorAnalysis = analyzeColorObjects(
            page: page,
            displayRect: displayRect,
            pageSize: pageSize,
            scanDetection: scanDetection
        )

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
                var maskedAlpha = finalAlpha
                maskColorRegions(&maskedAlpha, width: finalW, height: finalH, uvRegions: colorAnalysis.uvRegions)
                guard let pngData = encodeGrayscalePNG(bytes: maskedAlpha, width: finalW, height: finalH) else {
                    return nil
                }
                return (pngData, profile, colorAnalysis.objects)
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
            maskColorRegions(&combinedAlpha, width: dstW, height: dstH, uvRegions: colorAnalysis.uvRegions)
            guard let pngData = encodeGrayscalePNG(bytes: combinedAlpha, width: dstW, height: dstH) else {
                return nil
            }
            return (pngData, processed.profile, colorAnalysis.objects)
        }

        maskColorRegions(&processed.alpha, width: dstW, height: dstH, uvRegions: colorAnalysis.uvRegions)
        guard let pngData = encodeGrayscalePNG(bytes: processed.alpha, width: dstW, height: dstH) else {
            return nil
        }
        return (pngData, processed.profile, colorAnalysis.objects)
    }

    private struct ColorAnalysis {
        let objects: [ImportedPDFColorObject]
        let uvRegions: [CGRect]
    }

    private static let colorRenderDimension: CGFloat = 2300

    private static func analyzeColorObjects(
        page: PDFPage,
        displayRect: CGRect,
        pageSize: CGSize,
        scanDetection: PDFScanDetectionResult
    ) -> ColorAnalysis {
        let scale = colorRenderDimension / max(displayRect.width, displayRect.height)
        let width = max(1, Int(ceil(displayRect.width * scale)))
        let height = max(1, Int(ceil(displayRect.height * scale)))
        guard let rgba = renderPDFSubRect(page, subRect: displayRect, width: width, height: height),
              let source = rgbaImage(rgba, width: width, height: height) else {
            return ColorAnalysis(objects: [], uvRegions: [])
        }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let pageArea = CGFloat(width * height)
        let fullPage = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).standardized
        let textBoxes = textLineBoxes(on: page, displayRect: displayRect, width: width, height: height)
        var boxes = detectColoredDiagramBoxes(rgba: rgba, width: width, height: height, textBoxes: textBoxes)

        // Preserve embedded raster images (diagrams, charts, pictures) in their original colors.
        for region in scanDetection.regions where !region.isFullPage && region.uvRect.width * region.uvRect.height < 0.65 {
            let uv = region.uvRect
            let relativeX = (fullPage.minX + uv.minX * fullPage.width - displayRect.minX) / max(displayRect.width, 1)
            let relativeY = (displayRect.maxY - fullPage.maxY + uv.minY * fullPage.height) / max(displayRect.height, 1)
            let box = CGRect(
                x: relativeX * CGFloat(width),
                y: relativeY * CGFloat(height),
                width: uv.width * fullPage.width / max(displayRect.width, 1) * CGFloat(width),
                height: uv.height * fullPage.height / max(displayRect.height, 1) * CGFloat(height)
            ).integral.insetBy(dx: -4, dy: -4).intersection(bounds)
            if box.width >= 24, box.height >= 24, box.width * box.height >= pageArea * 0.001 {
                boxes.append(box)
            }
        }
        boxes = mergeBoxes(boxes, margin: 4)

        var objects: [ImportedPDFColorObject] = []
        var uvRegions: [CGRect] = []
        for box in boxes {
            let clipped = box.intersection(bounds)
            let pixelRect = CGRect(
                x: floor(clipped.minX),
                y: floor(clipped.minY),
                width: ceil(clipped.maxX) - floor(clipped.minX),
                height: ceil(clipped.maxY) - floor(clipped.minY)
            ).intersection(bounds)
            guard pixelRect.width >= 8, pixelRect.height >= 8,
                  let crop = source.cropping(to: pixelRect),
                  let png = encodeRGBPNG(crop) else { continue }
            let uv = CGRect(
                x: pixelRect.minX / CGFloat(width),
                y: pixelRect.minY / CGFloat(height),
                width: pixelRect.width / CGFloat(width),
                height: pixelRect.height / CGFloat(height)
            )
            let frame = CGRect(
                x: uv.minX * pageSize.width,
                y: uv.minY * pageSize.height,
                width: uv.width * pageSize.width,
                height: uv.height * pageSize.height
            )
            objects.append(ImportedPDFColorObject(frame: frame, pngData: png))
            uvRegions.append(uv)
        }
        return ColorAnalysis(objects: objects, uvRegions: uvRegions)
    }

    private static func detectColoredDiagramBoxes(
        rgba: [UInt8],
        width: Int,
        height: Int,
        textBoxes: [CGRect]
    ) -> [CGRect] {
        let step = max(width, height) < 600 ? 1 : 2
        let gridW = (width + step - 1) / step
        let gridH = (height + step - 1) / step
        guard gridW > 0, gridH > 0 else { return [] }
        var marked = [Bool](repeating: false, count: gridW * gridH)
        var coloredCells = 0
        for gy in 0..<gridH {
            let y = min(height - 1, gy * step + step / 2)
            let row = y * width
            for gx in 0..<gridW {
                let x = min(width - 1, gx * step + step / 2)
                let offset = (row + x) * 4
                let r = Int(rgba[offset])
                let g = Int(rgba[offset + 1])
                let b = Int(rgba[offset + 2])
                let brightest = max(r, max(g, b))
                let darkest = min(r, min(g, b))
                if brightest >= 24, brightest - darkest >= 26 {
                    marked[gy * gridW + gx] = true
                    coloredCells += 1
                }
            }
        }
        guard coloredCells >= 80 else { return [] }

        var visited = [Bool](repeating: false, count: gridW * gridH)
        var components: [(box: CGRect, cells: Int)] = []
        for gy in 0..<gridH {
            for gx in 0..<gridW {
                let start = gy * gridW + gx
                guard marked[start], !visited[start] else { continue }
                visited[start] = true
                var queue = [start]
                var head = 0
                var minX = gx, maxX = gx, minY = gy, maxY = gy
                while head < queue.count {
                    let current = queue[head]
                    head += 1
                    let cx = current % gridW
                    let cy = current / gridW
                    minX = min(minX, cx); maxX = max(maxX, cx)
                    minY = min(minY, cy); maxY = max(maxY, cy)
                    for dy in -1...1 {
                        let ny = cy + dy
                        guard ny >= 0, ny < gridH else { continue }
                        for dx in -1...1 {
                            let nx = cx + dx
                            guard nx >= 0, nx < gridW else { continue }
                            let neighbor = ny * gridW + nx
                            if marked[neighbor], !visited[neighbor] {
                                visited[neighbor] = true
                                queue.append(neighbor)
                            }
                        }
                    }
                }
                let box = CGRect(
                    x: CGFloat(minX * step),
                    y: CGFloat(minY * step),
                    width: CGFloat((maxX - minX + 1) * step),
                    height: CGFloat((maxY - minY + 1) * step)
                )
                components.append((box: box, cells: queue.count))
            }
        }

        let margin = CGFloat(max(width, height)) * 0.015
        let merged = mergeBoxesWithWeights(components, margin: margin)
        let pageArea = CGFloat(width * height)
        let minWidth = max(28, CGFloat(width) * 0.035)
        let minHeight = max(28, CGFloat(height) * 0.022)
        var result: [CGRect] = []
        for item in merged {
            let box = item.box
            let area = box.width * box.height
            guard box.width >= minWidth,
                  box.height >= minHeight,
                  area >= pageArea * 0.0008,
                  area <= pageArea * 0.72,
                  box.height >= box.width * 0.045 else { continue }
            let sampledColorArea = CGFloat(item.cells * step * step)
            guard sampledColorArea >= 300, sampledColorArea >= area * 0.025 else { continue }
            var textCoverage: CGFloat = 0
            let expanded = box.insetBy(dx: -2, dy: -2)
            for line in textBoxes {
                let intersection = expanded.intersection(line.insetBy(dx: -1, dy: -1))
                if !intersection.isNull, !intersection.isEmpty {
                    textCoverage += intersection.width * intersection.height
                }
            }
            guard textCoverage < area * 0.55 else { continue }
            result.append(box.insetBy(dx: -2, dy: -2).integral)
        }
        return result
    }

    private static func mergeBoxes(_ boxes: [CGRect], margin: CGFloat) -> [CGRect] {
        var result = boxes
        var changed = true
        while changed {
            changed = false
            outer: for i in 0..<result.count {
                for j in (i + 1)..<result.count {
                    if result[i].insetBy(dx: -margin, dy: -margin).intersects(result[j].insetBy(dx: -margin, dy: -margin)) {
                        result[i] = result[i].union(result[j])
                        result.remove(at: j)
                        changed = true
                        break outer
                    }
                }
            }
        }
        return result
    }

    private static func mergeBoxesWithWeights(
        _ components: [(box: CGRect, cells: Int)],
        margin: CGFloat
    ) -> [(box: CGRect, cells: Int)] {
        var result = components
        var changed = true
        while changed {
            changed = false
            outer: for i in 0..<result.count {
                for j in (i + 1)..<result.count {
                    if result[i].box.insetBy(dx: -margin, dy: -margin).intersects(result[j].box.insetBy(dx: -margin, dy: -margin)) {
                        result[i] = (box: result[i].box.union(result[j].box), cells: result[i].cells + result[j].cells)
                        result.remove(at: j)
                        changed = true
                        break outer
                    }
                }
            }
        }
        return result
    }

    private static func textLineBoxes(
        on page: PDFPage,
        displayRect: CGRect,
        width: Int,
        height: Int
    ) -> [CGRect] {
        let crop = page.bounds(for: .cropBox)
        let lines = page.selection(for: crop)?.selectionsByLine() ?? []
        var result: [CGRect] = []
        for line in lines {
            let rect = line.bounds(for: page)
            guard rect.width > 0, rect.height > 0 else { continue }
            let display = rect.applying(page.transform(for: .cropBox)).standardized
            let relative = CGRect(
                x: (display.minX - displayRect.minX) / max(displayRect.width, 1) * CGFloat(width),
                y: (displayRect.maxY - display.maxY) / max(displayRect.height, 1) * CGFloat(height),
                width: display.width / max(displayRect.width, 1) * CGFloat(width),
                height: display.height / max(displayRect.height, 1) * CGFloat(height)
            )
            guard relative.width > 1, relative.height > 1 else { continue }
            result.append(relative)
        }
        return result
    }

    private static func maskColorRegions(
        _ alpha: inout [UInt8],
        width: Int,
        height: Int,
        uvRegions: [CGRect]
    ) {
        guard width > 0, height > 0, alpha.count == width * height, !uvRegions.isEmpty else { return }
        for region in uvRegions {
            let x0 = max(0, Int(floor(region.minX * CGFloat(width))) - 1)
            let x1 = min(width, Int(ceil(region.maxX * CGFloat(width))) + 1)
            let y0 = max(0, Int(floor(region.minY * CGFloat(height))) - 1)
            let y1 = min(height, Int(ceil(region.maxY * CGFloat(height))) + 1)
            guard x1 > x0, y1 > y0 else { continue }
            for y in y0..<y1 {
                let row = y * width
                for x in x0..<x1 {
                    alpha[row + x] = 0
                }
            }
        }
    }

    private static func rgbaImage(_ rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func encodeRGBPNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(encoder, image, nil)
        return CGImageDestinationFinalize(encoder) ? data as Data : nil
    }

    static func renderDetailTile(
        page: PDFPage,
        uvRect: CGRect,
        pixelSize: (width: Int, height: Int),
        profile: PDFCleanupProfile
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
