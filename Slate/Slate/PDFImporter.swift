import ImageIO
import PDFKit
import UIKit
import UniformTypeIdentifiers

nonisolated struct ImportedPDFPage: Sendable {
    let size: CGSize
    let pngData: Data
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
    private static let maxRenderedDimension: CGFloat = 3600
    private static let maxRenderedPixels: CGFloat = 12_800_000

    static func importPDF(
        at url: URL,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> [ImportedPDFPage] {
        try await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }

            guard let document = PDFDocument(url: url) else {
                throw PDFImportError.unreadable
            }
            if document.isLocked {
                throw PDFImportError.locked
            }
            let count = document.pageCount
            guard count > 0 else {
                throw PDFImportError.empty
            }

            var rawPages: [(page: PDFPage, rawBounds: CGRect, displayRect: CGRect)] = []
            rawPages.reserveCapacity(count)
            for index in 0..<count {
                guard let page = document.page(at: index) else { continue }
                let rawBounds = page.bounds(for: .cropBox)
                let displayRect = rawBounds.applying(page.transform(for: .cropBox)).standardized
                if displayRect.width.isFinite, displayRect.height.isFinite, displayRect.width > 1, displayRect.height > 1 {
                    rawPages.append((page, rawBounds, displayRect))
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
                guard let pngData = renderAndProcessPage(item.page, displayRect: item.displayRect) else {
                    throw PDFImportError.processingFailed
                }
                pages.append(ImportedPDFPage(size: targetSize, pngData: pngData))
                progress?(index + 1, rawPages.count)
            }

            guard !pages.isEmpty else {
                throw PDFImportError.empty
            }
            return pages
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
        lassoWorldPoints: [CGPoint]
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

        let lassoPixels: [CGPoint] = lassoWorldPoints.map { pt in
            let bx = (pt.x - page.frame.minX) / page.frame.width
            let by = (pt.y - page.frame.minY) / page.frame.height
            let (ux, uy): (CGFloat, CGFloat) = switch turns {
            case 1: (by, 1 - bx)
            case 2: (1 - bx, 1 - by)
            case 3: (1 - by, bx)
            default: (bx, by)
            }
            return CGPoint(x: ux * CGFloat(width), y: uy * CGFloat(height))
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

        var cropBytes = [UInt8](repeating: 0, count: cropW * cropH)
        var inkMinX = cropW
        var inkMaxX = -1
        var inkMinY = cropH
        var inkMaxY = -1

        for ly in 0..<cropH {
            let py = minPY + ly
            let srcRow = py * width
            let localRow = ly * cropW
            for lx in 0..<cropW {
                let m = Int(maskBytes[localRow + lx])
                guard m > 0 else { continue }
                let px = minPX + lx
                let src = Int(pageBytes[srcRow + px])
                let cut = UInt8((src * m + 127) / 255)
                cropBytes[localRow + lx] = cut
                if cut > 8 {
                    if lx < inkMinX { inkMinX = lx }
                    if lx > inkMaxX { inkMaxX = lx }
                    if ly < inkMinY { inkMinY = ly }
                    if ly > inkMaxY { inkMaxY = ly }
                }
                pageBytes[srcRow + px] = UInt8((src * (255 - m) + 127) / 255)
            }
        }

        guard inkMaxX >= inkMinX, inkMaxY >= inkMinY else { return nil }

        let trimMinX = max(0, inkMinX - 1)
        let trimMaxX = min(cropW - 1, inkMaxX + 1)
        let trimMinY = max(0, inkMinY - 1)
        let trimMaxY = min(cropH - 1, inkMaxY + 1)
        let trimW = trimMaxX - trimMinX + 1
        let trimH = trimMaxY - trimMinY + 1

        var trimmedBytes = [UInt8](repeating: 0, count: trimW * trimH)
        for ty in 0..<trimH {
            let srcStart = (trimMinY + ty) * cropW + trimMinX
            let dstStart = ty * trimW
            trimmedBytes[dstStart..<(dstStart + trimW)] = cropBytes[srcStart..<(srcStart + trimW)]
        }

        guard let cutoutPNG = encodeGrayscalePNG(bytes: trimmedBytes, width: trimW, height: trimH),
              let erasedPNG = encodeGrayscalePNG(bytes: pageBytes, width: width, height: height) else {
            return nil
        }

        let u0 = CGFloat(minPX + trimMinX) / CGFloat(width)
        let u1 = CGFloat(minPX + trimMaxX + 1) / CGFloat(width)
        let v0 = CGFloat(minPY + trimMinY) / CGFloat(height)
        let v1 = CGFloat(minPY + trimMaxY + 1) / CGFloat(height)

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

        let wc0 = worldCorner(u0, v0)
        let wc1 = worldCorner(u1, v1)
        let cutoutFrame = CGRect(
            x: min(wc0.x, wc1.x),
            y: min(wc0.y, wc1.y),
            width: max(abs(wc1.x - wc0.x), 4),
            height: max(abs(wc1.y - wc0.y), 4)
        )

        let cutoutPage = CanvasPDFPage(
            documentID: UUID(),
            frame: cutoutFrame,
            rotation: page.rotation,
            isCutout: true,
            color: page.color,
            pngData: cutoutPNG
        )
        let erasedPage = CanvasPDFPage(
            id: page.id,
            documentID: page.documentID,
            frame: page.frame,
            rotation: page.rotation,
            isCutout: page.isCutout,
            color: page.color,
            pngData: erasedPNG
        )
        return (cutoutPage, erasedPage)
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

    static func renderAndProcessPage(_ page: PDFPage, displayRect: CGRect) -> Data? {
        let maxSideScale = maxRenderedDimension / max(displayRect.width, displayRect.height)
        let pixelBudgetScale = sqrt(maxRenderedPixels / (displayRect.width * displayRect.height))
        let renderScale = max(min(maxSideScale, pixelBudgetScale), 0.25)

        let width = max(1, Int((displayRect.width * renderScale).rounded()))
        let height = max(1, Int((displayRect.height * renderScale).rounded()))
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
                x: CGFloat(width) / displayRect.width,
                y: CGFloat(height) / displayRect.height
            )
            context.translateBy(x: -displayRect.minX, y: -displayRect.minY)
            page.draw(with: .cropBox, to: context)
            return true
        }
        guard rendered else { return nil }

        return processBitmap(rgbaBytes: rgba, width: width, height: height)
    }

    static func processBitmap(rgbaBytes: [UInt8], width: Int, height: Int) -> Data? {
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
        if sampleCount > 0, Double(darkSamples) / Double(sampleCount) > 0.60 {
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

        return encodeGrayscalePNG(bytes: alphaOutput, width: width, height: height)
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
