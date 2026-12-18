import Foundation
import PDFKit
import Vision

nonisolated struct WorkbookRegion: Codable, Sendable {
    var page: Int
    var box: CGRect
    // Ranked scans already have a page raster. An empty list means ink only.
    var colorFigures: [CGRect]? = nil

    func cropped(to rect: CGRect) -> WorkbookRegion {
        WorkbookRegion(page: page, box: rect, colorFigures: colorFigures?.filter { rect.contains($0) })
    }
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
        var recognizedPages: [Int: [Line]] = [:]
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
        var recognizedPages: [Int: [Line]] = [:]
        var ranked: [(number: String, excerpt: WorkbookExcerpt)] = []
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
                if let items = rankedItems(embeddedLines, recognized, page: index, box: box, image: image) {
                    for item in items {
                        // Continuation banners repeat the preceding rank.
                        if ranked.last?.number == item.number {
                            let last = ranked.count - 1
                            ranked[last].excerpt.regions?.append(contentsOf: item.excerpt.regions ?? [])
                            ranked[last].excerpt.text += "\n" + item.excerpt.text
                        } else {
                            ranked.append(item)
                        }
                    }
                    recognizedPages[index] = recognized
                }
                if sparse { lines = recognized }
                collect(recognized)
            }
            explicit += names
            numeric += numbers
            pages.append(lines.sorted { $0.box.midY > $1.box.midY })
            boxes.append(box)
        }
        if recognizedPages.count == boxes.count {
            return Scan(items: ranked, byPage: false, openingLines: pages[0].prefix(12).map(\.text),
                        recognizedPages: recognizedPages)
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

    // Review packets place scanned exercises under searchable rank banners.
    // Ranks are unique across source chapters even when example numbers repeat.
    private static func rankedItems(_ embedded: [Line], _ recognized: [Line], page: Int, box: CGRect, image: CGImage)
        -> [(number: String, excerpt: WorkbookExcerpt)]? {
        let banners = embedded.filter {
            $0.box.minX < box.minX + box.width * 0.25 &&
            $0.text.range(of: #"(?i)^\s*rank\s+\d+(?:\s*[-–—]\s*\d+)?(?:\s*/\s*continued)?\s*$"#, options: .regularExpression) != nil
        }.sorted { $0.box.midY > $1.box.midY }
        guard !banners.isEmpty else { return nil }
        let footer = embedded.filter { $0.box.maxY < box.minY + box.height * 0.06 }
            .map(\.box.maxY).max() ?? box.minY
        let lines = recognized.sorted { $0.box.midY > $1.box.midY }
        var items: [(String, WorkbookExcerpt)] = []
        for (index, banner) in banners.enumerated() {
            let ranks = banner.text.split { !$0.isNumber }.compactMap { Int($0) }
            guard let first = ranks.first, let last = ranks.last, first <= last, last - first < 10000 else { return nil }
            let top = banner.box.minY - banner.box.height
            let bottom = index + 1 < banners.count
                ? banners[index + 1].box.maxY + banner.box.height
                : footer + banner.box.height * 2
            guard top > bottom else { return nil }
            let area = WorkbookRegion(page: page, box: CGRect(x: box.minX, y: bottom, width: box.width, height: top - bottom),
                                      colorFigures: colorFigures(image, page: box, top: top, bottom: bottom))
            let body = lines.filter { $0.box.midY < top && $0.box.midY > bottom }
            let left = body.filter { $0.box.minX < box.minX + box.width * 0.25 }
            var headings = left.compactMap { heading(named, $0, page) }
            var shared: WorkbookRegion?
            var sharedThrough = first - 1
            if first != last && headings.count != last - first + 1 {
                // Exam packets number the questions independently of their ranks.
                let questions = left.compactMap { heading(numbered, $0, page) }
                guard let start = questions.first, let number = Int(start.number),
                      questions.count == last - first + 1,
                      questions.enumerated().allSatisfy({ Int($0.element.number) == number + $0.offset }) else { return nil }
                headings = questions.map { Heading(number: $0.number, title: "Question \($0.number)", page: page, top: $0.top) }
                // "Questions 5–7 rely on ..." applies only to that subset.
                let pattern = #"(?i)^\s*questions?\s+(\d+)\s*[-–—]\s*(\d+)\b"#
                if let intro = body.first(where: {
                    $0.box.midY > start.top && $0.text.range(of: pattern, options: .regularExpression) != nil
                }) {
                    let range = intro.text.split { !$0.isNumber }.prefix(2).compactMap { Int($0) }
                    if range.count == 2, range[0] == number, range[1] >= number, range[1] - number <= last - first, start.top + 5 < top {
                        sharedThrough = first + range[1] - number
                        shared = area.cropped(to: CGRect(x: box.minX, y: start.top + 5,
                            width: box.width, height: top - start.top - 5))
                    }
                }
            }
            var upper = shared?.box.minY ?? top
            for rank in first...last {
                let offset = rank - first
                let lower = rank == last ? bottom : headings[offset + 1].top + 5
                guard upper > lower else { return nil }
                let rect = CGRect(x: box.minX, y: lower, width: box.width, height: upper - lower)
                var regions = [area.cropped(to: rect)]
                if let shared, rank <= sharedThrough { regions.insert(shared, at: 0) }
                let text = body.filter { line in
                    regions.contains { line.box.midY < $0.box.maxY && line.box.midY >= $0.box.minY }
                }.map(\.text)
                let title = headings.indices.contains(offset) ? headings[offset].title : "Problem \(rank)"
                items.append((String(rank), WorkbookExcerpt(title: title, text: text.joined(separator: "\n"),
                    regions: regions)))
                upper = lower
            }
        }
        return items
    }

    // Group ink rows across small gaps so axes, ticks and captions stay with
    // a colored plot. Require sustained chroma to ignore pen ink and JPEG noise.
    private static func colorFigures(_ image: CGImage, page: CGRect, top: CGFloat, bottom: CGFloat) -> [CGRect] {
        guard image.bitsPerPixel == 32, let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return [] }
        let scale = CGFloat(image.height) / page.height
        var result: [CGRect] = []
        var band = CGRect.null
        var colored = 0
        func finish() {
            guard !band.isNull, band.height > 18 * scale, colored > Int(12 * scale * scale) else { return }
            let rect = CGRect(x: page.minX + band.minX / scale, y: page.maxY - band.maxY / scale,
                              width: band.width / scale, height: band.height / scale)
            result.append(rect.insetBy(dx: -2, dy: -2).intersection(
                CGRect(x: page.minX, y: bottom, width: page.width, height: top - bottom)))
        }
        let start = max(0, Int(ceil((page.maxY - top) * scale)))
        let end = min(image.height, Int((page.maxY - bottom) * scale))
        for y in stride(from: start, to: end, by: 2) {
            let row = bytes.advanced(by: y * image.bytesPerRow)
            var left = image.width, right = -1, count = 0
            for x in stride(from: 0, to: image.width, by: 2) {
                let r = row[x * 4], g = row[x * 4 + 1], b = row[x * 4 + 2]
                let dark = min(r, g, b)
                guard dark < 218 else { continue }
                left = min(left, x)
                right = x
                if max(r, g, b) - dark > 105 { count += 4 }
            }
            guard right >= left else { continue }
            if !band.isNull && CGFloat(y) - band.maxY > 10 * scale {
                finish()
                band = .null
                colored = 0
            }
            band = band.union(CGRect(x: left, y: y, width: right - left + 2, height: 2))
            colored += count
        }
        finish()
        return result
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

    // A scanned exercise has no separate PDF image for its side illustration.
    // Look for sustained ink alongside multiple prompts, then require a clear
    // vertical gutter separating that ink from the text above and beside it.
    private static func scannedSideFigure(_ region: WorkbookRegion, labels: [Label], page: PDFPage) -> CGRect? {
        let box = region.box
        guard let image = render(page, region: box, longestSide: 1400),
              image.bitsPerPixel == 32, let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return nil }
        let scale = CGFloat(image.width) / box.width
        let middle = image.width / 2
        let gap = Int(6 * scale)
        var lastInk = -gap - 1
        var start = 0
        var rightEdges = [Int]()
        var columns = Array(repeating: false, count: image.width)
        for y in 0..<image.height {
            let row = bytes.advanced(by: y * image.bytesPerRow)
            var right = 0
            for x in middle..<image.width where min(row[4*x], row[4*x+1], row[4*x+2]) < 180 {
                columns[x] = true
                right = x
            }
            if right > middle {
                if y - lastInk > gap { start = y }
                lastInk = y
            }
            rightEdges.append(right)
            if y - lastInk > gap && lastInk >= 0 { break }
        }
        guard lastInk > start else { return nil }
        let top = box.maxY - CGFloat(start) / scale
        let bottom = box.maxY - CGFloat(lastInk + 1) / scale
        let beside = labels.filter { $0.box.midY < top && $0.box.midY > bottom }
        guard beside.count >= 2 else { return nil }
        var blank = 0
        for x in middle..<image.width {
            if !columns[x] { blank += 1; continue }
            defer { blank = 0 }
            guard blank >= Int(12 * scale) else { continue }
            let left = box.minX + CGFloat(x) / scale
            guard beside.allSatisfy({ $0.box.maxX < left }),
                  let right = rightEdges.max(), right - x > image.width / 10,
                  rightEdges.filter({ $0 >= x }).count * 4 >= (lastInk - start) * 3 else { continue }
            return CGRect(x: left, y: bottom, width: CGFloat(right - x + 1) / scale, height: top - bottom)
                .insetBy(dx: -3, dy: -3).intersection(box)
        }
        return nil
    }

    static func parts(_ excerpt: WorkbookExcerpt, in document: PDFDocument,
                      recognizedPages: [Int: [Line]] = [:]) -> WorkbookQuestionLayout {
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
            if let lines = recognizedPages[region.page] {
                for line in lines {
                    // Vision sometimes reads a Latin part label as Cyrillic.
                    let text = line.text.replacingOccurrences(of: #"^а(?=[.)])"#, with: "a", options: .regularExpression)
                    collect(text) { _ in line.box }
                }
            } else if text.count >= 24 {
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
        if regions.count == 1, regions[0].colorFigures?.isEmpty == true,
           let page = document.page(at: regions[0].page),
           let figure = scannedSideFigure(regions[0], labels: labels, page: page) {
            images.append(figure)
        }
        let shared = images.filter { image in
            image.minX > regions[0].box.midX && labels.filter { image.minY < $0.box.midY && image.maxY > $0.box.midY }.count >= 2
        }.reduce(CGRect.null) { $0.union($1) }
        var segments: [[WorkbookRegion]] = [[]]
        for (index, region) in regions.enumerated() {
            var top = region.box.maxY
            func append(until bottom: CGFloat) {
                guard top > bottom else { return }
                let right = !shared.isNull && top > shared.minY ? shared.minX : region.box.maxX
                segments[segments.count - 1].append(region.cropped(to:
                    CGRect(x: region.box.minX, y: bottom, width: right - region.box.minX, height: top - bottom)))
            }
            for label in labels where label.region == index {
                // A scanned example badge can end just above the first prompt.
                let padding: CGFloat = region.colorFigures != nil && label.letter == 97 ? 1 : 4
                let cut = min(top, label.box.maxY + padding)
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
            // A figure referenced in the stem may follow the last prompt.
            if regions.count == 1, let figure = region.colorFigures?.first,
               figure.maxY < top - 20, figure.minY - region.box.minY < region.box.height * 0.08,
               recognizedPages[region.page]?.contains(where: {
                   $0.box.midY > region.box.minY && $0.box.midY < figure.minY
               }) == false,
               recognizedPages[region.page]?.contains(where: {
                   $0.box.midY > labels[0].box.maxY && $0.box.midY < region.box.maxY &&
                   $0.text.range(of: #"(?i)\b(diagram|graph|figure|plot)\b"#, options: .regularExpression) != nil
               }) == true {
                append(until: figure.maxY)
                segments[0].append(region.cropped(to: figure))
                continue
            }
            append(until: region.box.minY)
        }
        if !shared.isNull { segments[0].append(regions[0].cropped(to: shared)) }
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
        // OCR boxes on the same baseline vary slightly in height. Use a
        // single boundary so a taller label cannot truncate the shared stem.
        let scanned = region.colorFigures != nil
        let rowTops = labels.prefix(columns).map(\.box.maxY).sorted()
        header.origin.y = scanned ? rowTops[columns / 2] + 1 : first.maxY + 4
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
                let boundary = scanned && index == column ? header.minY : label.maxY + 4
                top = min(region.box.maxY, boundary)
                for image in images where image.midX > left && image.midX < right && image.minY < label.midY && image.maxY > label.midY {
                    top = max(top, image.maxY)
                }
                guard top > bottom else { return nil }
                if index == column, top > header.minY, column > 0 { header.size.width = min(header.width, left - header.minX) }
                let box = CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
                parts[index] = [region.cropped(to: box)]
            }
        }
        return WorkbookQuestionLayout(header: header.isEmpty ? [] : [region.cropped(to: header)], parts: parts)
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
