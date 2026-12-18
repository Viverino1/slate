import Foundation
import ImageIO
import UniformTypeIdentifiers
import PDFKit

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
    var answerKeyOpen: Bool? = nil
    var answerOptions: [WorkbookExcerpt]?
    var layoutVersion: Int?
    // Kept only to migrate workbook files made before elements were preloaded.
    var worksheet: Data? = nil
    var answerKey: Data? = nil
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

nonisolated extension WorkbookPDF {
    static func load(_ first: URL, _ second: URL,
                     progress: @Sendable (String, Int, Int) -> Void) throws -> (title: String, workbook: WorkbookData) {
        let firstData = try read(first)
        try Task.checkCancellation()
        let secondData = try read(second)
        guard firstData != secondData else { throw ImportError.duplicateFiles }

        let firstTitle = first.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
        let secondTitle = second.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
        let firstScan = try scan(firstData) { progress("Reading PDF 1 of 2", $0, $1) }
        guard let firstDocument = PDFDocument(data: firstData),
              let secondDocument = PDFDocument(data: secondData), !secondDocument.isLocked else {
            throw ImportError.unreadable
        }
        let secondScan: Scan
        if try sharesLayout(firstDocument, secondDocument) {
            secondScan = firstScan
        } else {
            secondScan = try scan(secondData) { progress("Reading PDF 2 of 2", $0, $1) }
        }
        let difference = answerScore(for: firstScan, filename: firstTitle) - answerScore(for: secondScan, filename: secondTitle)
        guard abs(difference) >= 2 else { throw ImportError.unclearRoles }

        let firstIsAnswer = difference > 0
        let (questionDocument, answerDocument) = firstIsAnswer ? (secondDocument, firstDocument) : (firstDocument, secondDocument)
        let (questions, answers) = firstIsAnswer ? (secondScan, firstScan) : (firstScan, secondScan)
        var preloadedAnswers: [WorkbookExcerpt] = []
        for (index, item) in answers.items.enumerated() {
            try Task.checkCancellation()
            progress("Preparing solutions", index + 1, answers.items.count)
            var excerpt = item.excerpt
            excerpt.objects = try excerptObjects(regions: excerpt.regions ?? [], in: answerDocument)
            excerpt.regions = nil
            preloadedAnswers.append(excerpt)
        }

        let positional = (questions.byPage || answers.byPage) && questions.items.count == answers.items.count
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
            progress("Building workbook", index + 1, problems.count)
            let layout = parts(problems[index].question, in: questionDocument,
                               recognizedPages: questions.recognizedPages)
            let plan = WorkbookPlan.make(header: layout.header, parts: layout.parts)
            let pages = try encodedQuestionPages(plan: plan, in: questionDocument)
            problems[index].partCount = max(1, plan.parts.count)
            problems[index].headerBottomY = plan.headerBottomY
            problems[index].question.regions = nil
            drawings[index] = DrawingSnapshot(pdfPages: pages)
        }

        return (firstIsAnswer ? secondTitle : firstTitle,
                WorkbookData(problems: problems, drawings: drawings, layoutVersion: 3))
    }

    private static func answerScore(for scan: Scan, filename: String) -> Double {
        let answerLabel = #"\b(?:solutions?|sols?|answers?|keys?|mark(?:ing)?[ -]?scheme|correction|corrigés?)\b"#
        let questionLabel = #"\b(?:problem[ -]?sets?|psets?|worksheets?|questions?|assignments?|exercises?|homework|hw|practice|quiz(?:zes)?|exams?)\b"#
        let name = filename.replacingOccurrences(of: #"(?<=[a-z])(?=[A-Z])|(?<=[A-Za-z])(?=[0-9])"#, with: " ", options: .regularExpression)
        let filenameScore = matches(answerLabel, in: name) ? 7.0 : (matches(questionLabel, in: name) ? -4.0 : 0)
        let opening = scan.openingLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let answerHeading = #"^(?:(?:worked|official|model)\s+)?(?:solutions?|answers?|answer\s*key|mark(?:ing)?\s*scheme)\s*(?:$|[:–—-]|\d|(?:to|for)\b)|\b(?:solutions?|answer\s*key|mark(?:ing)?\s*scheme)\s*$"#
        let questionHeading = #"^(?:(?:practice|sample)\s+)?(?:problem\s*set|worksheet|questions?|exercises?|homework|assignment)\s*(?:$|[:–—-]|\d)"#
        let headingsScore = opening.contains { $0.count <= 90 && matches(answerHeading, in: $0) } ? 9.0
            : (opening.contains { $0.count <= 90 && matches(questionHeading, in: $0) } ? -3.0 : 0)

        let worked = #"\b(?:therefore|hence|thus|substitut(?:e|ing)|we (?:get|obtain|find|have)|the (?:correct |final )?answer is)\b|(?m)^\s*(?:solution|answer)\s*[:.–—]"#
        let prompt = #"\?|(?m)^\s*(?:(?:\d+[.)]|\([a-z]\))\s*)?(?:calculate|determine|explain|find|show that|prove|compute|evaluate|describe|identify|which|what|why|how)\b"#
        let excerpts = scan.items.prefix(24)
        let bodyScore = excerpts.reduce(0.0) { score, item in
            if matches(worked, in: item.excerpt.text) { return score + 6 }
            return matches(prompt, in: item.excerpt.text) ? score - 4 : score
        } / Double(max(1, excerpts.count))
        return filenameScore + headingsScore + bodyScore
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func read(_ url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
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

        // A standalone shared plot is already tightly cropped.
        if region.colorFigures == [source], let png = originalPNG(original) {
            return [WorkbookImportedObject(frame: frame, png: png, originalColor: true)]
        }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let pixelBoxes: [CGRect]
        if let figures = region.colorFigures {
            pixelBoxes = figures.map {
                let rect = $0.applying(transform).standardized
                return CGRect(x: (rect.minX - display.minX) * scale, y: (display.maxY - rect.maxY) * scale,
                              width: rect.width * scale, height: rect.height * scale)
            }
        } else {
            pixelBoxes = illustrationBoxes(page: page, source: source, original: original,
                                           pixels: pixels, pixelThresholdScale: pixelThresholdScale)
        }
        var diagrams: [WorkbookImportedObject] = []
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

    private static func illustrationBoxes(page: PDFPage, source: CGRect, original: CGImage,
                                          pixels: [UInt8], pixelThresholdScale: CGFloat) -> [CGRect] {
        let transform = page.transform(for: .cropBox)
        let display = source.applying(transform).standardized
        let width = original.width, height = original.height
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
            // A nearby heading badge can sit just above a diagram. Don't
            // bridge the gap when the two rows are horizontally disjoint.
            let row = CGRect(x: left, y: y, width: right - left + 2, height: 2)
            let gap = CGFloat(y - lastRow)
            let separated = row.minX > active.maxX || row.maxX < active.minX
            if !active.isNull, gap > (separated ? 2 : 12) * pixelThresholdScale {
                bands.append(active)
                active = .null
            }
            active = active.union(row)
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
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        // An embedded image may be the scan of the entire exercise. If it
        // crosses a crop boundary or contains prose, segment its pixels too.
        let illustrations = embeddedImages.filter { image in
            bounds.insetBy(dx: -2, dy: -2).contains(image) &&
            !textBoxes.contains { line in
                image.contains(CGPoint(x: line.midX, y: line.midY)) &&
                line.width > line.height * 7
            }
        }
        var pixelBoxes = illustrations
        for band in bands {
            guard band.width >= 45 * pixelThresholdScale, band.height >= 32 * pixelThresholdScale,
                  !illustrations.contains(where: { $0.insetBy(dx: -8 * pixelThresholdScale, dy: -8 * pixelThresholdScale).intersects(band) }) else { continue }
            // Leave short text badges in the ordinary ink layer. Include
            // compact labels alongside the figure (e.g. electrode names).
            if textBoxes.contains(where: { band.contains(CGPoint(x: $0.midX, y: $0.midY)) &&
                $0.height >= band.height * 0.5 && $0.width >= band.width * 0.5 }) { continue }
            let labels = textBoxes.filter {
                $0.midY >= band.minY && $0.midY <= band.maxY &&
                $0.width < band.width * 0.5 && $0.intersects(band.insetBy(dx: -20 * pixelThresholdScale, dy: 0))
            }
            pixelBoxes.append(labels.reduce(band) { $0.union($1) })
        }
        return pixelBoxes
    }

    private static func originalPNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(encoder, image, nil)
        return CGImageDestinationFinalize(encoder) ? data as Data : nil
    }
}
