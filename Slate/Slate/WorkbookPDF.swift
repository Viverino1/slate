import Foundation
import ImageIO
import UniformTypeIdentifiers
import PDFKit
import Vision

nonisolated struct WorkbookRegion: Codable, Sendable {
    var page: Int
    var box: CGRect
}

nonisolated struct WorkbookObject: Codable, Sendable {
    var frame: CGRect
    var png: Data
    var originalColor: Bool
    var part: Int
}

nonisolated struct WorkbookExcerpt: Codable, Sendable {
    var title: String
    var text: String
    var regions: [WorkbookRegion]? = nil
    var objects: [WorkbookObject]? = nil
}

nonisolated struct WorkbookProblem: Codable, Sendable {
    var question: WorkbookExcerpt
    var solution: WorkbookExcerpt?
    var partCount: Int? = nil
    var headerBottomY: CGFloat? = nil
}

nonisolated struct WorkbookData: Codable, Sendable {
    var problems: [WorkbookProblem]
    var drawings: [Int: DrawingSnapshot] = [:]
    var current = 0
    var currentParts: [Int: Int]?
    var answerOptions: [WorkbookExcerpt]?
    var layoutVersion: Int?
    // Kept only to migrate workbook files made before elements were preloaded.
    var worksheet: Data? = nil
    var answerKey: Data? = nil
}

nonisolated struct WorkbookQuestionLayout: Sendable {
    var header: [WorkbookRegion]
    var parts: [[WorkbookRegion]]
}

nonisolated struct WorkbookPlacedRegion: Sendable {
    var region: WorkbookRegion
    var frame: CGRect
}

nonisolated struct WorkbookPlan: Sendable {
    static let originX: CGFloat = 20
    static let startY: CGFloat = 96
    static let gap: CGFloat = 8
    static let headerTag = -1

    var header: [WorkbookPlacedRegion]
    var parts: [[WorkbookPlacedRegion]]
    var headerBottomY: CGFloat?
    var partTopY: CGFloat

    static func make(header: [WorkbookRegion], parts: [[WorkbookRegion]]) -> WorkbookPlan {
        let scale = PDFImporter.canvasScale
        var y = startY
        var headerItems: [WorkbookPlacedRegion] = []
        for region in header {
            let width = max(region.box.width * scale, 1)
            let height = max(region.box.height * scale, 1)
            headerItems.append(WorkbookPlacedRegion(
                region: region,
                frame: CGRect(x: originX, y: y, width: width, height: height)
            ))
            y += height + gap
        }
        let headerBottomY = header.isEmpty ? nil : y - gap
        let partTopY = header.isEmpty ? startY : y
        var partItems: [[WorkbookPlacedRegion]] = []
        for part in parts {
            var partY = partTopY
            var items: [WorkbookPlacedRegion] = []
            for region in part {
                let width = max(region.box.width * scale, 1)
                let height = max(region.box.height * scale, 1)
                items.append(WorkbookPlacedRegion(
                    region: region,
                    frame: CGRect(x: originX, y: partY, width: width, height: height)
                ))
                partY += height + gap
            }
            partItems.append(items)
        }
        return WorkbookPlan(header: headerItems, parts: partItems, headerBottomY: headerBottomY, partTopY: partTopY)
    }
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
        guard let questionDocument = PDFDocument(data: questionData),
              let answerDocument = PDFDocument(data: answerData) else {
            throw ImportError.unreadable
        }
        let questions = try scan(questionData) { progress("Problem set", $0, $1) }
        let answers = try scan(answerData) { progress("Answer key", $0, $1) }

        var preloadedAnswers: [WorkbookExcerpt] = []
        for (index, item) in answers.items.enumerated() {
            try Task.checkCancellation()
            progress("Answer key objects", index + 1, answers.items.count)
            var excerpt = item.excerpt
            excerpt.objects = try excerptObjects(regions: excerpt.regions ?? [], in: answerDocument)
            excerpt.regions = nil
            preloadedAnswers.append(excerpt)
        }

        let positional = questions.byPage && answers.byPage && questions.items.count == answers.items.count
        let counts = Dictionary(grouping: questions.items, by: \.number).mapValues(\.count)
        var keys = Dictionary(grouping: preloadedAnswers.indices, by: { answers.items[$0].number })
        let matchedLabels = Set(keys.keys.filter { keys[$0]?.count == counts[$0] })
        var problems: [WorkbookProblem] = questions.items.enumerated().map { index, item in
            var match: WorkbookExcerpt?
            if positional, preloadedAnswers.indices.contains(index) {
                match = preloadedAnswers[index]
            } else if !questions.byPage, !answers.byPage, matchedLabels.contains(item.number),
                      let entries = keys[item.number], let first = entries.first {
                match = preloadedAnswers[first]
                keys[item.number] = Array(entries.dropFirst())
            }
            return WorkbookProblem(question: item.excerpt, solution: match)
        }

        var drawings: [Int: DrawingSnapshot] = [:]
        for index in problems.indices {
            try Task.checkCancellation()
            progress("Problem objects", index + 1, problems.count)
            let layout = parts(problems[index].question, in: questionDocument)
            let plan = WorkbookPlan.make(header: layout.header, parts: layout.parts)
            let pages = try encodedQuestionPages(plan: plan, in: questionDocument)
            problems[index].partCount = max(1, plan.parts.count)
            problems[index].headerBottomY = plan.headerBottomY
            problems[index].question.regions = nil
            drawings[index] = DrawingSnapshot(pdfPages: pages)
        }

        return WorkbookData(problems: problems, drawings: drawings, current: 0, currentParts: nil,
                            answerOptions: preloadedAnswers, layoutVersion: 3, worksheet: nil, answerKey: nil)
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

    private struct LabelCandidate {
        var letter: UInt8
        var top: CGFloat
        var bottom: CGFloat
        var x: CGFloat
        var atLineStart: Bool
    }

    private static func isAtLineStart(_ string: NSString, tokenStart: Int) -> Bool {
        guard tokenStart > 0 else { return true }
        let newline = string.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: tokenStart))
        let lineStart = newline.location == NSNotFound ? 0 : NSMaxRange(newline)
        let prefix = string.substring(with: NSRange(location: lineStart, length: tokenStart - lineStart))
        return prefix.trimmingCharacters(in: .whitespaces).isEmpty
    }

    static func parts(_ excerpt: WorkbookExcerpt, in document: PDFDocument) -> WorkbookQuestionLayout {
        let regions = excerpt.regions ?? []
        let labels = try! NSRegularExpression(pattern: #"(?m)(?:^[ \t]*|(?<=[.:;!?])[ \t]+)(?:\(([a-z])\)|([a-z])[.)])[ \t]+"#)
        var breaks: [(region: Int, y: CGFloat)] = []
        var expected: UInt8 = 97
        for (index, region) in regions.enumerated() {
            guard let page = document.page(at: region.page) else { continue }
            let string = (page.string ?? "") as NSString
            var candidates: [LabelCandidate] = []
            if string.length >= 24 {
                for match in labels.matches(in: string as String, range: NSRange(location: 0, length: string.length)) {
                    let parenthesized = match.range(at: 1).location != NSNotFound
                    let label = parenthesized ? match.range(at: 1) : match.range(at: 2)
                    let tokenStart = parenthesized ? label.location - 1 : label.location
                    guard let letter = string.substring(with: label).utf8.first,
                          let box = page.selection(for: label)?.bounds(for: page),
                          region.box.contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
                    candidates.append(LabelCandidate(
                        letter: letter, top: box.maxY, bottom: box.minY, x: box.minX,
                        atLineStart: isAtLineStart(string, tokenStart: tokenStart)
                    ))
                }
            }
            if candidates.isEmpty, string.length < 24,
               let image = render(page, region: region.box, longestSide: 1800),
               let lines = try? recognize(image) {
                for line in lines {
                    let text = line.text as NSString
                    guard let match = labels.firstMatch(in: line.text, range: NSRange(location: 0, length: text.length)) else { continue }
                    let parenthesized = match.range(at: 1).location != NSNotFound
                    let label = parenthesized ? match.range(at: 1) : match.range(at: 2)
                    let tokenStart = parenthesized ? label.location - 1 : label.location
                    guard let letter = text.substring(with: label).utf8.first else { continue }
                    let prefix = text.substring(to: tokenStart)
                    candidates.append(LabelCandidate(
                        letter: letter,
                        top: region.box.minY + line.box.maxY * region.box.height,
                        bottom: region.box.minY + line.box.minY * region.box.height,
                        x: region.box.minX + line.box.minX * region.box.width,
                        atLineStart: prefix.trimmingCharacters(in: .whitespaces).isEmpty
                    ))
                }
            }
            candidates.sort { abs($0.top - $1.top) > 1 ? $0.top > $1.top : $0.x < $1.x }
            for candidate in candidates where candidate.letter == expected {
                let cutY = expected == 97 && !candidate.atLineStart ? candidate.bottom - 2 : candidate.top + 4
                breaks.append((index, cutY))
                expected += 1
            }
        }
        guard !breaks.isEmpty else {
            return WorkbookQuestionLayout(header: [], parts: [regions])
        }
        var segments: [[WorkbookRegion]] = [[]]
        var breakIndex = 0
        for (index, region) in regions.enumerated() {
            var top = region.box.maxY
            while breakIndex < breaks.count, breaks[breakIndex].region == index {
                let cutY = min(top, max(region.box.minY, breaks[breakIndex].y))
                if top > cutY {
                    segments[segments.count - 1].append(WorkbookRegion(page: region.page, box: CGRect(x: region.box.minX, y: cutY, width: region.box.width, height: top - cutY)))
                }
                segments.append([])
                breakIndex += 1
                top = cutY
            }
            if top > region.box.minY {
                segments[segments.count - 1].append(WorkbookRegion(page: region.page, box: CGRect(x: region.box.minX, y: region.box.minY, width: region.box.width, height: top - region.box.minY)))
            }
        }
        let header = segments[0]
        let parts = Array(segments.dropFirst())
        return WorkbookQuestionLayout(header: header, parts: parts.isEmpty ? [regions] : parts)
    }

    static func excerptObjects(regions: [WorkbookRegion], in document: PDFDocument) throws -> [WorkbookObject] {
        guard !regions.isEmpty else { return [] }
        let plan = WorkbookPlan.make(header: regions, parts: [])
        var result: [WorkbookObject] = []
        for item in plan.header {
            try Task.checkCancellation()
            let rendered = try objects(in: document, region: item.region, frame: item.frame)
            result += rendered.map {
                WorkbookObject(frame: $0.frame, png: $0.png, originalColor: $0.originalColor, part: WorkbookPlan.headerTag)
            }
        }
        return result
    }

    static func encodedQuestionPages(plan: WorkbookPlan, in document: PDFDocument) throws -> [EncodedPDFPage] {
        var pages: [EncodedPDFPage] = []
        func append(_ items: [WorkbookPlacedRegion], part: Int) throws {
            for item in items {
                try Task.checkCancellation()
                let rendered = try objects(in: document, region: item.region, frame: item.frame)
                for object in rendered {
                    pages.append(EncodedPDFPage(
                        id: UUID(),
                        documentID: UUID(),
                        frame: object.frame,
                        rotation: nil,
                        isCutout: object.originalColor ? true : nil,
                        color: nil,
                        pngData: object.png,
                        sourceDocumentID: nil,
                        sourcePageIndex: nil,
                        cleanupProfile: nil,
                        erasedPolygons: nil,
                        erasedCutouts: nil,
                        erasedInkRegions: nil,
                        sourceUVRect: nil,
                        originalColor: object.originalColor ? true : nil,
                        workbookPart: part
                    ))
                }
            }
        }
        try append(plan.header, part: WorkbookPlan.headerTag)
        for (part, items) in plan.parts.enumerated() {
            try append(items, part: part)
        }
        return pages
    }

    static func objects(in document: PDFDocument, region: WorkbookRegion, frame: CGRect) throws -> [WorkbookImportedObject] {
        guard let page = document.page(at: region.page) else { throw PDFImportError.processingFailed }
        let transform = page.transform(for: .cropBox)
        let source = region.box
        let display = source.applying(transform).standardized
        guard !display.isEmpty else { throw PDFImportError.processingFailed }
        let renderLongestSide: CGFloat = 2800
        let pixelThresholdScale = renderLongestSide / 1800
        let scale = renderLongestSide / max(display.width, display.height)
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
                              height: line.height / display.height * CGFloat(height)).insetBy(dx: -4 * pixelThresholdScale, dy: -3 * pixelThresholdScale)
            }
        } else {
            textBoxes = ((try? recognize(original)) ?? []).map {
                CGRect(x: $0.box.minX * CGFloat(width), y: (1 - $0.box.maxY) * CGFloat(height),
                       width: $0.box.width * CGFloat(width), height: $0.box.height * CGFloat(height)).insetBy(dx: -4 * pixelThresholdScale, dy: -3 * pixelThresholdScale)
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
                let r = Int(pixels[offset])
                let g = Int(pixels[offset + 1])
                let b = Int(pixels[offset + 2])
                let darkest = min(r, min(g, b))
                let colorfulness = max(r, max(g, b)) - darkest
                guard (darkest < 213 || colorfulness > 22),
                      !exclusions.contains(where: { CGFloat(x) >= $0.minX && CGFloat(x) < $0.maxX }) else { continue }
                left = min(left, x)
                right = max(right, x)
            }
            guard right > left else { continue }
            if y - lastRow > Int(26 * pixelThresholdScale), !active.isNull {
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
            band.width >= 45 * pixelThresholdScale && band.height >= 32 * pixelThresholdScale
                && !embeddedImages.contains { $0.insetBy(dx: -8 * pixelThresholdScale, dy: -8 * pixelThresholdScale).intersects(band) }
        }
        var diagrams: [WorkbookImportedObject] = []
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        for band in pixelBoxes {
            let box = band.insetBy(dx: -5 * pixelThresholdScale, dy: -5 * pixelThresholdScale).integral.intersection(bounds)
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
