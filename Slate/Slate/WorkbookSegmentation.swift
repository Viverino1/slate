import Foundation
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

nonisolated struct WorkbookQuestionLayout: Sendable {
    var header: [WorkbookRegion]
    var parts: [[WorkbookRegion]]
}

nonisolated enum WorkbookPDF {
    enum ImportError: LocalizedError {
        case unreadable
        case duplicateFiles
        case unclearRoles

        var errorDescription: String? {
            switch self {
            case .unreadable: "A PDF is empty, locked, or could not be read."
            case .duplicateFiles: "Choose two different PDFs."
            case .unclearRoles: "Slate couldn’t tell which PDF contains the solutions. Try a pair with a clear title or filename."
            }
        }
    }

    struct Line {
        var text: String
        var box: CGRect
    }

    private struct Heading {
        var number: String
        var title: String
        var page: Int
        var top: CGFloat
    }

    struct Scan {
        let items: [(number: String, excerpt: WorkbookExcerpt)]
        let byPage: Bool
        let openingLines: [String]
    }

    private static let named = try! NSRegularExpression(pattern: #"(?im)^[\t ]*((?:example|problem|exercise|question|solution|answer)\s+(\d{1,4}(?:\.\d{1,4})?))\b"#)
    private static let numbered = try! NSRegularExpression(pattern: #"(?im)^[\t ]*(?:[(\[]\s*\d+(?:\.\d+)?\s*(?:pts?\.?|points?|marks?)?\s*[)\]]\s*)?((\d{1,4}(?:\.\d{1,4})?)[.)])(?=\s|$)"#)

    // Annotated keys often retain the entire worksheet text layer. Verify
    // geometry as well as text before reusing its cuts on a different PDF.
    static func sharesLayout(_ first: PDFDocument, _ second: PDFDocument) throws -> Bool {
        guard first.pageCount == second.pageCount, first.pageCount > 0 else { return false }
        var hasText = false
        for index in 0..<first.pageCount {
            try Task.checkCancellation()
            guard let a = first.page(at: index), let b = second.page(at: index),
                  a.rotation == b.rotation, a.bounds(for: .cropBox) == b.bounds(for: .cropBox),
                  a.string == b.string else { return false }
            let box = a.bounds(for: .cropBox)
            let lines = a.selection(for: box)?.selectionsByLine() ?? []
            let other = b.selection(for: box)?.selectionsByLine() ?? []
            guard lines.count == other.count,
                  zip(lines, other).allSatisfy({
                      // PDF exporters round font metrics differently.
                      let lhs = $0.bounds(for: a)
                      let rhs = $1.bounds(for: b)
                      return lhs.insetBy(dx: -0.5, dy: -0.5).contains(rhs)
                          && rhs.insetBy(dx: -0.5, dy: -0.5).contains(lhs)
                  }) else { return false }
            if (a.string?.count ?? 0) >= 24 { hasText = true }
        }
        return hasText
    }

    static func scan(_ data: Data, progress: (Int, Int) -> Void) throws -> Scan {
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
            let sparse = embedded.trimmingCharacters(in: .whitespacesAndNewlines).count < 24 || embeddedLines.isEmpty
            var lines = embeddedLines
            var names: [Heading] = []
            var numbers: [Heading] = []
            func collect(_ candidates: [Line]) {
                for line in candidates where line.box.minX < box.minX + box.width * 0.25 {
                    if let name = heading(named, line, index) { names.append(name) }
                    if let number = heading(numbered, line, index) { numbers.append(number) }
                }
            }
            if !sparse { collect(lines) }
            // Headings may be drawn as images even on otherwise searchable pages.
            // Keep the native text for extraction and use Vision only for missing anchors.
            if names.isEmpty && numbers.isEmpty, let image = render(page, region: box, longestSide: 2200) {
                let recognized = ((try? recognize(image)) ?? []).map {
                    let frame = $0.box
                    return Line(text: $0.text, box: CGRect(x: box.minX + frame.minX * box.width, y: box.minY + frame.minY * box.height,
                                                          width: frame.width * box.width, height: frame.height * box.height))
                }
                if sparse { lines = recognized }
                collect(recognized)
            }
            explicit += names
            numeric += numbers
            pages.append(lines.sorted { $0.box.midY > $1.box.midY })
            boxes.append(box)
        }
        let byPage = explicit.isEmpty && numeric.isEmpty
        let starts = byPage
            ? boxes.indices.map { Heading(number: String($0 + 1), title: "Problem \($0 + 1)", page: $0, top: boxes[$0].maxY) }
            : (explicit.isEmpty ? numeric : explicit).sorted {
                $0.page == $1.page ? $0.top > $1.top : $0.page < $1.page
            }
        // A trailing table of short cells is reference material. Leave prose,
        // diagrams and handwritten continuation pages attached to the last prompt.
        var end = boxes.count
        if !byPage, let last = starts.last {
            for page in (last.page + 1)..<boxes.count {
                let lines = pages[page]
                if lines.count >= 24 && lines.filter({ $0.text.count <= 6 }).count * 5 >= lines.count * 4 {
                    end = page
                    break
                }
            }
        }
        let items = starts.enumerated().map { index, start in
            let next = index + 1 < starts.count ? starts[index + 1] : nil
            let lastPage = next?.page ?? end - 1
            var regions: [WorkbookRegion] = []
            var text: [String] = []
            if start.page <= lastPage {
                for page in start.page...lastPage {
                    let box = boxes[page]
                    let top = page == start.page ? min(box.maxY, start.top + 6) : box.maxY
                    var bottom = box.minY
                    if let next, next.page == page {
                        bottom = next.top + 1
                        if let section = pages[page].last(where: {
                            $0.box.minY > next.top && $0.box.minY - next.top < 36 &&
                            $0.text.range(of: #"(?i)^\s*(part|section)\s+[ivx\d]+\b"#, options: .regularExpression) != nil
                        }) {
                            bottom = section.box.maxY + 3
                        }
                        // Do not append the empty top margin of the following page.
                        if page != start.page, top - bottom < box.height * 0.16,
                           !pages[page].contains(where: { $0.box.midY > bottom }) { continue }
                    } else if !byPage, let footer = pages[page].last,
                              footer.box.maxY < box.minY + box.height * 0.09,
                              abs(footer.box.midX - box.midX) < box.width * 0.1,
                              Int(footer.text.trimmingCharacters(in: .whitespaces)) != nil {
                        bottom = footer.box.maxY
                    }
                    guard top > bottom + 3 else { continue }
                    let region = CGRect(x: box.minX, y: bottom, width: box.width, height: top - bottom)
                    regions.append(WorkbookRegion(page: page, box: region))
                    text += pages[page].filter { region.contains(CGPoint(x: $0.box.midX, y: $0.box.midY)) }.map(\.text)
                }
            }
            return (start.number, WorkbookExcerpt(title: start.title, text: text.joined(separator: "\n"), regions: regions))
        }
        return Scan(items: items, byPage: byPage, openingLines: pages[0].prefix(12).map(\.text))
    }

    private static func heading(_ expression: NSRegularExpression, _ line: Line, _ page: Int) -> Heading? {
        let string = line.text as NSString
        guard !line.box.isEmpty,
              let match = expression.firstMatch(in: line.text, range: NSRange(location: 0, length: string.length)) else { return nil }
        return Heading(number: string.substring(with: match.range(at: 2)),
                       title: string.substring(with: match.range(at: 1)), page: page, top: line.box.maxY)
    }

    private struct Label {
        let letter: UInt8
        let region: Int
        let box: CGRect
        let lineStart: Bool
    }

    private static let partLabel = try! NSRegularExpression(
        pattern: #"(?m)(?<!\S)(?:\(\d+(?:\s*(?:pts?|points?|marks?))?\)\s*)?(?:\(([a-z])\)|([a-z])[.)])(?=\s|$)"#
    )

    static func parts(_ excerpt: WorkbookExcerpt, in document: PDFDocument) -> WorkbookQuestionLayout {
        let regions = excerpt.regions ?? []
        let whole = WorkbookQuestionLayout(header: [], parts: [regions])
        var labels: [Label] = []
        var images: [CGRect] = []
        for (index, region) in regions.enumerated() {
            guard let page = document.page(at: region.page) else { continue }
            var candidates: [Label] = []
            func collect(_ text: String, bounds: (NSRange) -> CGRect?) {
                let string = text as NSString
                for match in partLabel.matches(in: text, range: NSRange(location: 0, length: string.length)) {
                    let capture = match.range(at: 1).location == NSNotFound ? 2 : 1
                    guard let letter = string.substring(with: match.range(at: capture)).utf8.first,
                          let box = bounds(match.range), !box.isEmpty,
                          region.box.contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
                    let line = string.lineRange(for: NSRange(location: match.range.location, length: 0))
                    let prefix = string.substring(with: NSRange(location: line.location, length: match.range.location - line.location))
                    candidates.append(Label(letter: letter, region: index, box: box,
                                            lineStart: prefix.trimmingCharacters(in: .whitespaces).isEmpty))
                }
            }
            let text = page.string ?? ""
            if text.count >= 24 {
                collect(text) { page.selection(for: $0)?.bounds(for: page) }
                if regions.count == 1 {
                    images = (page.selection(for: region.box)?.selectionsByLine() ?? []).compactMap {
                        guard $0.string?.contains("\u{FFFC}") == true else { return nil }
                        let box = $0.bounds(for: page).intersection(region.box)
                        return box.isEmpty ? nil : box
                    }
                }
            } else if let image = render(page, region: region.box, longestSide: 1800),
                      let lines = try? recognize(image) {
                for line in lines {
                    collect(line.text) { _ in
                        CGRect(x: region.box.minX + line.box.minX * region.box.width,
                               y: region.box.minY + line.box.minY * region.box.height,
                               width: line.box.width * region.box.width, height: line.box.height * region.box.height)
                    }
                }
            }
            // Group by baseline before sorting left to right. A single PDF line
            // can hold several independent prompts, each with its own figure.
            candidates.sort { $0.box.midY > $1.box.midY }
            var remaining = candidates[...]
            while let first = remaining.first {
                let row = remaining.prefix { first.box.midY - $0.box.midY < first.box.height * 0.6 }
                for label in row.sorted(by: { $0.box.minX < $1.box.minX }) where Int(label.letter) == 97 + labels.count {
                    let sameRow = labels.last.map { $0.region == index && abs($0.box.midY - label.box.midY) < first.box.height * 0.6 } ?? false
                    guard label.lineStart || (sameRow && label.box.minX - first.box.minX > region.box.width * 0.2) else { continue }
                    labels.append(label)
                }
                remaining = remaining.dropFirst(row.count)
            }
        }
        guard labels.count >= 2 else { return whole }
        if zip(labels, labels.dropFirst()).contains(where: {
            $0.region == $1.region && abs($0.box.midY - $1.box.midY) < $0.box.height * 0.6
        }) {
            guard regions.count == 1 else { return whole }
            return columns(labels, in: regions[0], images: images) ?? whole
        }

        // A side illustration spanning multiple prompts belongs in the shared
        // header. Keep the full page width again below the illustration.
        let shared = images.filter { image in
            image.minX > regions[0].box.midX && labels.filter { image.minY < $0.box.midY && image.maxY > $0.box.midY }.count >= 2
        }.reduce(CGRect.null) { $0.union($1) }
        var segments: [[WorkbookRegion]] = [[]]
        for (index, region) in regions.enumerated() {
            var top = region.box.maxY
            func append(until bottom: CGFloat) {
                guard top > bottom else { return }
                let right = !shared.isNull && top > shared.minY ? shared.minX : region.box.maxX
                segments[segments.count - 1].append(WorkbookRegion(page: region.page, box:
                    CGRect(x: region.box.minX, y: bottom, width: right - region.box.minX, height: top - bottom)))
            }
            for label in labels where label.region == index {
                let cut = min(top, label.box.maxY + 4)
                if index > 0, top == region.box.maxY, top - cut < region.box.height * 0.5,
                   let page = document.page(at: region.page),
                   page.selection(for: CGRect(x: region.box.minX, y: cut, width: region.box.width, height: top - cut))?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                    // The new part starts on a fresh page. Discard only the blank margin.
                    top = cut
                }
                append(until: cut)
                segments.append([])
                top = cut
            }
            append(until: region.box.minY)
        }
        if !shared.isNull { segments[0].append(WorkbookRegion(page: regions[0].page, box: shared)) }
        let parts = Array(segments.dropFirst())
        guard parts.allSatisfy({ !$0.isEmpty }) else { return whole }
        return WorkbookQuestionLayout(header: segments[0], parts: parts)
    }

    private static func columns(_ labels: [Label], in region: WorkbookRegion, images: [CGRect]) -> WorkbookQuestionLayout? {
        let first = labels[0].box
        let columns = labels.prefix { abs($0.box.midY - first.midY) < first.height * 0.6 }.count
        guard columns > 1, labels.count.isMultiple(of: columns) else { return nil }
        var parts = Array(repeating: [WorkbookRegion](), count: labels.count)
        var header = region.box
        header.origin.y = first.maxY + 4
        header.size.height = region.box.maxY - header.minY
        for column in 0..<columns {
            let left = column == 0 ? region.box.minX : labels[column].box.minX - 8
            let right = column + 1 == columns ? region.box.maxX : labels[column + 1].box.minX - 8
            guard right > left else { return nil }
            var top = region.box.minY
            for index in stride(from: labels.count - columns + column, through: column, by: -columns) {
                let label = labels[index].box
                guard abs(label.minX - labels[column].box.minX) < 12,
                      abs(label.midY - labels[index - column].box.midY) < first.height * 0.6 else { return nil }
                let bottom = top
                top = min(region.box.maxY, label.maxY + 4)
                for image in images where image.midX > left && image.midX < right && image.minY < label.midY && image.maxY > label.midY {
                    top = max(top, image.maxY)
                }
                guard top > bottom else { return nil }
                if index == column, top > header.minY, column > 0 { header.size.width = min(header.width, left - header.minX) }
                let box = CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
                parts[index] = [WorkbookRegion(page: region.page, box: box)]
            }
        }
        return WorkbookQuestionLayout(header: header.isEmpty ? [] : [WorkbookRegion(page: region.page, box: header)], parts: parts)
    }

    static func recognize(_ image: CGImage) throws -> [Line] {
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
