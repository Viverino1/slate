import Foundation
import ImageIO
import UniformTypeIdentifiers
import PDFKit
import Vision

nonisolated struct WorkbookRegion: Codable, Sendable {
    var page: Int
    var box: CGRect
}

nonisolated struct WorkbookExcerpt: Codable, Sendable {
    var title: String
    var text: String
    var regions: [WorkbookRegion]
}

nonisolated struct WorkbookProblem: Codable, Sendable {
    var question: WorkbookExcerpt
    var solution: WorkbookExcerpt?
}

nonisolated struct WorkbookData: Codable, Sendable {
    var worksheet: Data
    var answerKey: Data
    var problems: [WorkbookProblem]
    var drawings: [Int: DrawingSnapshot] = [:]
    var current = 0
    var currentParts: [Int: Int]?
    var revealedParts: [Int: Int]?
    var importedParts: [Int: Int]?
    var answerOptions: [WorkbookExcerpt]?
}

nonisolated struct WorkbookImportedObject: Sendable {
    var frame: CGRect
    var png: Data
    var originalColor: Bool
}

nonisolated enum WorkbookPDF {
    enum ImportError: LocalizedError {
        case unreadable
        var errorDescription: String? { "A PDF is empty, locked, or could not be read." }
    }

    private struct Line {
        var text: String
        var box: CGRect
    }

    private struct Heading {
        var number: String
        var title: String
        var page: Int
        var top: CGFloat
    }

    private static let named = try! NSRegularExpression(pattern: #"(?im)^[\t ]*((?:example|problem|exercise|question)\s+(\d{1,4}(?:\.\d{1,4})?))\b"#)
    private static let numbered = try! NSRegularExpression(pattern: #"(?m)^[\t ]*((\d{1,4}(?:\.\d{1,4})?)[.)])\s+"#)

    static func load(worksheet: URL, answerKey: URL,
                     progress: @Sendable (String, Int, Int) -> Void = { _, _, _ in }) throws -> WorkbookData {
        let questionData = try read(worksheet)
        let answerData = try read(answerKey)
        let questions = try scan(questionData) { progress("Problem set", $0, $1) }
        let answers = try scan(answerData) { progress("Answer key", $0, $1) }
        let positional = questions.byPage && answers.byPage && questions.items.count == answers.items.count
        let counts = Dictionary(grouping: questions.items, by: \.number).mapValues(\.count)
        var keys = Dictionary(grouping: answers.items, by: \.number)
        let matchedLabels = Set(keys.keys.filter { keys[$0]?.count == counts[$0] })
        let problems = questions.items.enumerated().map { index, item in
            var match: WorkbookExcerpt?
            if positional {
                match = answers.items[index].excerpt
            } else if !questions.byPage, !answers.byPage, matchedLabels.contains(item.number),
                      let entries = keys[item.number], !entries.isEmpty {
                match = entries.first?.excerpt
                keys[item.number] = Array(entries.dropFirst())
            }
            return WorkbookProblem(question: item.excerpt, solution: match)
        }
        return WorkbookData(worksheet: questionData, answerKey: answerData, problems: problems,
                            answerOptions: answers.items.map(\.excerpt))
    }

    private static func read(_ url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    private static func scan(_ data: Data, progress: (Int, Int) -> Void) throws
        -> (items: [(number: String, excerpt: WorkbookExcerpt)], byPage: Bool) {
        guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else {
            throw ImportError.unreadable
        }
        var pages: [[Line]] = []
        var boxes: [CGRect] = []
        var explicit: [Heading] = []
        var numeric: [Heading] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            progress(index + 1, document.pageCount)
            guard let page = document.page(at: index) else { throw ImportError.unreadable }
            let box = page.bounds(for: .cropBox)
            let embedded = page.string ?? ""
            let embeddedLines = page.selection(for: box)?.selectionsByLine().compactMap { selection -> Line? in
                guard let text = selection.string else { return nil }
                return Line(text: text, box: selection.bounds(for: page))
            } ?? []
            let lines: [Line]
            if embedded.trimmingCharacters(in: .whitespacesAndNewlines).count >= 24 {
                lines = embeddedLines
                explicit += headings(named, text: embedded, pageIndex: index) { page.selection(for: $0)?.bounds(for: page) }
                numeric += headings(numbered, text: embedded, pageIndex: index) { page.selection(for: $0)?.bounds(for: page) }
            } else if let image = render(page, region: box, longestSide: 2200) {
                lines = try recognize(image).map {
                    let frame = $0.box
                    return Line(text: $0.text, box: CGRect(x: box.minX + frame.minX * box.width, y: box.minY + frame.minY * box.height,
                                                          width: frame.width * box.width, height: frame.height * box.height))
                }
                for line in lines {
                    explicit += headings(named, text: line.text, pageIndex: index) { _ in line.box }
                    if line.box.minX < box.minX + box.width * 0.24 {
                        numeric += headings(numbered, text: line.text, pageIndex: index) { _ in line.box }
                    }
                }
            } else {
                lines = []
            }
            pages.append(lines.sorted { $0.box.midY > $1.box.midY })
            boxes.append(box)
        }
        let byPage = explicit.isEmpty && numeric.isEmpty
        let starts = byPage
            ? boxes.indices.map { Heading(number: String($0 + 1), title: "Problem \($0 + 1)", page: $0, top: boxes[$0].maxY) }
            : (explicit.isEmpty ? numeric : explicit).sorted {
                $0.page == $1.page ? $0.top > $1.top : $0.page < $1.page
            }
        return (starts.enumerated().map { index, start in
            let next = index + 1 < starts.count ? starts[index + 1] : nil
            let lastPage = next.map { heading in
                let box = boxes[heading.page]
                let startsNearTop = heading.top >= box.maxY - box.height * 0.08
                return heading.page > start.page && startsNearTop ? heading.page - 1 : heading.page
            } ?? boxes.count - 1
            var regions: [WorkbookRegion] = []
            var text: [String] = []
            if start.page <= lastPage {
                for page in start.page...lastPage {
                    let box = boxes[page]
                    let top = page == start.page ? min(box.maxY, start.top + 5) : box.maxY
                    let bottom = next.flatMap { $0.page == page ? max(box.minY, $0.top + 5) : nil } ?? box.minY
                    guard top > bottom + 3 else { continue }
                    let region = CGRect(x: box.minX, y: bottom, width: box.width, height: top - bottom)
                    regions.append(WorkbookRegion(page: page, box: region))
                    text += pages[page].filter { region.contains(CGPoint(x: $0.box.midX, y: $0.box.midY)) }.map(\.text)
                }
            }
            return (start.number, WorkbookExcerpt(title: start.title, text: text.joined(separator: "\n"), regions: regions))
        }, byPage)
    }

    private static func headings(_ expression: NSRegularExpression, text: String, pageIndex: Int,
                                 bounds: (NSRange) -> CGRect?) -> [Heading] {
        let string = text as NSString
        return expression.matches(in: text, range: NSRange(location: 0, length: string.length)).compactMap { match in
            guard let frame = bounds(match.range(at: 1)), !frame.isEmpty else { return nil }
            return Heading(number: string.substring(with: match.range(at: 2)),
                           title: string.substring(with: match.range(at: 1)), page: pageIndex, top: frame.maxY)
        }
    }

    static func parts(_ excerpt: WorkbookExcerpt, in pdf: Data) -> [[WorkbookRegion]] {
        guard let document = PDFDocument(data: pdf) else { return [excerpt.regions] }
        let labels = try! NSRegularExpression(pattern: #"(?m)^[ \t]*(?:\(([a-z])\)|([a-z])[.)])[ \t]+"#)
        var breaks: [(region: Int, y: CGFloat)] = []
        var expected: UInt8 = 97
        for (index, region) in excerpt.regions.enumerated() {
            guard let page = document.page(at: region.page) else { continue }
            let string = (page.string ?? "") as NSString
            var candidates: [(UInt8, CGFloat)] = []
            for match in labels.matches(in: string as String, range: NSRange(location: 0, length: string.length)) {
                let label = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
                guard let letter = string.substring(with: label).utf8.first,
                      let box = page.selection(for: label)?.bounds(for: page),
                      region.box.contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
                candidates.append((letter, box.maxY))
            }
            if candidates.isEmpty, string.length < 24,
               let image = render(page, region: region.box, longestSide: 1800),
               let lines = try? recognize(image) {
                for line in lines {
                    let text = line.text as NSString
                    guard let match = labels.firstMatch(in: line.text, range: NSRange(location: 0, length: text.length)) else { continue }
                    let label = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
                    if let letter = text.substring(with: label).utf8.first {
                        candidates.append((letter, region.box.minY + line.box.maxY * region.box.height))
                    }
                }
            }
            for (letter, y) in candidates.sorted(by: { $0.1 > $1.1 }) where letter == expected {
                if expected > 97 { breaks.append((index, y + 4)) }
                expected += 1
            }
        }
        var result: [[WorkbookRegion]] = []
        var current: [WorkbookRegion] = []
        for (index, region) in excerpt.regions.enumerated() {
            var top = region.box.maxY
            for cut in breaks where cut.region == index {
                let y = min(top, max(region.box.minY, cut.y))
                if top > y {
                    current.append(WorkbookRegion(page: region.page, box: CGRect(x: region.box.minX, y: y, width: region.box.width, height: top - y)))
                }
                if !current.isEmpty { result.append(current) }
                current = []
                top = y
            }
            if top > region.box.minY {
                current.append(WorkbookRegion(page: region.page, box: CGRect(x: region.box.minX, y: region.box.minY, width: region.box.width, height: top - region.box.minY)))
            }
        }
        if !current.isEmpty { result.append(current) }
        return result.isEmpty ? [excerpt.regions] : result
    }

    static func objects(in document: PDFDocument, region: WorkbookRegion, frame: CGRect) throws -> [WorkbookImportedObject] {
        guard let page = document.page(at: region.page) else { throw PDFImportError.processingFailed }
        let transform = page.transform(for: .cropBox)
        let source = region.box
        let display = source.applying(transform).standardized
        guard !display.isEmpty else { throw PDFImportError.processingFailed }
        let scale = 1800 / max(display.width, display.height)
        let width = max(1, Int(ceil(display.width * scale)))
        let height = max(1, Int(ceil(display.height * scale)))
        guard var pixels = PDFImporter.renderPDFSubRect(page, subRect: display, width: width, height: height),
              let provider = CGDataProvider(data: Data(pixels) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let original = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                     bytesPerRow: width * 4, space: colorSpace,
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw PDFImportError.processingFailed
        }

        let embedded = page.selection(for: source)?.selectionsByLine().map { $0.bounds(for: page) } ?? []
        let textBoxes: [CGRect]
        if !embedded.isEmpty {
            textBoxes = embedded.map {
                let line = $0.applying(transform).standardized
                return CGRect(x: (line.minX - display.minX) / display.width * CGFloat(width),
                              y: (display.maxY - line.maxY) / display.height * CGFloat(height),
                              width: line.width / display.width * CGFloat(width),
                              height: line.height / display.height * CGFloat(height)).insetBy(dx: -4, dy: -3)
            }
        } else {
            textBoxes = ((try? recognize(original)) ?? []).map {
                CGRect(x: $0.box.minX * CGFloat(width), y: (1 - $0.box.maxY) * CGFloat(height),
                       width: $0.box.width * CGFloat(width), height: $0.box.height * CGFloat(height)).insetBy(dx: -4, dy: -3)
            }
        }

        // Raster and vector art remain original pixels. Ignore recognized text when
        // grouping nearby non-text marks into a single illustration.
        var bands: [CGRect] = []
        var active = CGRect.null
        var lastRow = -100
        for y in stride(from: 0, to: height, by: 2) {
            let exclusions = textBoxes.filter { CGFloat(y) >= $0.minY && CGFloat(y) < $0.maxY }
            var left = width
            var right = 0
            for x in stride(from: 0, to: width, by: 2) {
                let offset = (y * width + x) * 4
                guard min(pixels[offset], pixels[offset + 1], pixels[offset + 2]) < 213,
                      !exclusions.contains(where: { CGFloat(x) >= $0.minX && CGFloat(x) < $0.maxX }) else { continue }
                left = min(left, x)
                right = max(right, x)
            }
            guard right > left else { continue }
            if y - lastRow > 26, !active.isNull {
                bands.append(active)
                active = .null
            }
            active = active.union(CGRect(x: left, y: y, width: right - left + 2, height: 2))
            lastRow = y
        }
        if !active.isNull { bands.append(active) }

        let fullPage = page.bounds(for: .cropBox).applying(transform).standardized
        let embeddedImages = PDFScanDetector.detect(on: page, displayRect: fullPage).regions
            .filter { !$0.isFullPage && $0.uvRect.width * $0.uvRect.height < 0.65 }
            .map { image in
                let uv = image.uvRect
                return CGRect(x: (fullPage.minX + uv.minX * fullPage.width - display.minX) / display.width * CGFloat(width),
                              y: (display.maxY - fullPage.maxY + uv.minY * fullPage.height) / display.height * CGFloat(height),
                              width: uv.width * fullPage.width / display.width * CGFloat(width),
                              height: uv.height * fullPage.height / display.height * CGFloat(height))
            }
        let pixelBoxes = embeddedImages + bands.filter { band in
            band.width >= 45 && band.height >= 32 && !embeddedImages.contains { $0.insetBy(dx: -8, dy: -8).intersects(band) }
        }
        var diagrams: [WorkbookImportedObject] = []
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        for band in pixelBoxes {
            let box = band.insetBy(dx: -5, dy: -5).integral.intersection(bounds)
            guard !box.isEmpty, let crop = original.cropping(to: box),
                  let png = originalPNG(crop) else { continue }
            diagrams.append(WorkbookImportedObject(
                frame: CGRect(x: frame.minX + box.minX / CGFloat(width) * frame.width,
                              y: frame.minY + box.minY / CGFloat(height) * frame.height,
                              width: box.width / CGFloat(width) * frame.width,
                              height: box.height / CGFloat(height) * frame.height),
                png: png, originalColor: true
            ))
            for y in Int(box.minY)..<Int(box.maxY) {
                let start = (y * width + Int(box.minX)) * 4
                let end = (y * width + Int(box.maxX)) * 4
                for index in start..<end { pixels[index] = 255 }
            }
        }
        guard let text = PDFImporter.processBitmap(rgbaBytes: pixels, width: width, height: height) else {
            throw PDFImportError.processingFailed
        }
        return [WorkbookImportedObject(frame: frame, png: text.pngData, originalColor: false)] + diagrams
    }

    private static func originalPNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(encoder, image, nil)
        return CGImageDestinationFinalize(encoder) ? data as Data : nil
    }

    private static func recognize(_ image: CGImage) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap {
            guard let text = $0.topCandidates(1).first?.string else { return nil }
            return Line(text: text, box: $0.boundingBox)
        }
    }

    static func image(_ data: Data, region: WorkbookRegion, longestSide: CGFloat = 1550) -> CGImage? {
        guard let document = PDFDocument(data: data), let page = document.page(at: region.page) else { return nil }
        return withExtendedLifetime(document) { render(page, region: region.box, longestSide: longestSide) }
    }

    private static func render(_ page: PDFPage, region: CGRect, longestSide: CGFloat) -> CGImage? {
        guard !region.isEmpty, region.width.isFinite, region.height.isFinite else { return nil }
        let scale = longestSide / max(region.width, region.height)
        let width = max(1, Int(ceil(region.width * scale)))
        let height = max(1, Int(ceil(region.height * scale)))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -region.minX, y: -region.minY)
        page.draw(with: .cropBox, to: context)
        return context.makeImage()
    }
}
