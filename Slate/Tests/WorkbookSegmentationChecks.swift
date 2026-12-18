// Run on macOS with the original PDF pairs kept outside the repository:
// swiftc Slate/WorkbookSegmentation.swift Tests/WorkbookSegmentationChecks.swift -o /tmp/workbook-check
// /tmp/workbook-check ~/Downloads/ch18/*.pdf ~/Downloads/e1p/*.pdf
// /tmp/workbook-check --ranked 01-Cells-Practice.pdf 01-Cells-Key.pdf
// /tmp/workbook-check --review 03-Kinetics-{Practice,Key}-Core.pdf 02-Equilibrium-{Practice,Key}-Core.pdf
// /tmp/workbook-check --structure 05-Structure-Practice-Core.pdf 05-Structure-Key-Core.pdf
import PDFKit

@main
struct WorkbookSegmentationChecks {
    static func main() throws {
        let paths = CommandLine.arguments
        if paths.count == 4, paths[1] == "--structure" {
            let files = try paths[2...3].map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
            let scans = try files.map { try WorkbookPDF.scan($0) { _, _ in } }
            precondition(scans[0].items.map(\.number) == scans[1].items.map(\.number))
            let item = scans[0].items[1]
            precondition(item.number == "10")
            let layout = WorkbookPDF.parts(item.excerpt, in: PDFDocument(data: files[0])!,
                                           recognizedPages: scans[0].recognizedPages)
            precondition(layout.parts.count == 5 && layout.header.count == 2)
            let figure = layout.header[1]
            precondition(figure.colorFigures == [])
            precondition(figure.box.contains(CGRect(x: 382, y: 375, width: 158, height: 129)))
            precondition(figure.box.width < 175 && figure.box.height < 145)
            precondition(layout.header[0].box.maxX <= figure.box.minX)
            for part in layout.parts.prefix(4) {
                precondition(part.count == 1 && part[0].box.maxX <= figure.box.minX)
                precondition(part[0].box.maxX > 347)
            }
            precondition(layout.parts[4][0].box.width == item.excerpt.regions![0].box.width)
            print("Passed shared structure and five separate prompts")
            return
        }
        if paths.count == 6, paths[1] == "--review" {
            for path in 2...5 {
                let kinetics = path < 4
                let ranks = kinetics ? [4, 5, 6, 7, 15, 22, 32, 41, 42, 50, 61, 62]
                                     : [2, 3, 13, 14, 20, 21, 30, 31, 39, 40, 48, 49, 58, 59, 60]
                let counts = kinetics ? [1, 1, 1, 1, 1, 8, 2, 4, 1, 4, 2, 1]
                                      : [2, 1, 1, 1, 1, 1, 1, 4, 3, 1, 1, 1, 1, 1, 4]
                let data = try Data(contentsOf: URL(fileURLWithPath: paths[path]))
                let doc = PDFDocument(data: data)!
                let scan = try WorkbookPDF.scan(data) { _, _ in }
                precondition(!scan.byPage && scan.items.map(\.number) == ranks.map(String.init))
                for (i, item) in scan.items.enumerated() {
                    let regions = item.excerpt.regions!
                    let figures = regions.flatMap { $0.colorFigures! }
                    precondition(figures.count == (item.number == "50" ? 1 : 0))
                    if kinetics && i < 4 {
                        precondition(regions.count == (i == 3 ? 1 : 2))
                        if i < 3 { precondition(regions.first!.box == scan.items[0].excerpt.regions!.first!.box) }
                        if i > 0 { precondition(regions.last!.box.maxY <= scan.items[i-1].excerpt.regions!.last!.box.minY + 0.001) }
                    }
                    if item.number == "22" { precondition(regions.map(\.page) == [2, 3]) }
                    guard path.isMultiple(of: 2) else { continue }
                    let layout = WorkbookPDF.parts(item.excerpt, in: doc, recognizedPages: scan.recognizedPages)
                    precondition(layout.parts.count == counts[i], "Incorrect parts for rank \(item.number)")
                    precondition(layout.parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { !$0.box.isEmpty } })
                    if item.number == "22" {
                        precondition(layout.parts.map { $0.map(\.page) } == [[2],[2],[2],[2],[2],[2],[3],[3]])
                    }
                    if item.number == "60" {
                        let stem = layout.header[0].box
                        precondition(stem.width == regions[0].box.width)
                        precondition(layout.parts.allSatisfy { abs($0[0].box.maxY - stem.minY) < 0.001 })
                    }
                    if item.number == "50" {
                        precondition(layout.header.last?.box == figures.first)
                        precondition(figures[0].width > 380 && figures[0].height > 300)
                    }
                }
                print("Passed", ranks.count, "ranks for", paths[path])
            }
            return
        }
        if paths.count == 4, paths[1] == "--ranked" {
            let ranks = [1, 12, 18, 19, 28, 29, 37, 38, 46, 47, 56, 57, 69, 70]
            let pages = [0, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7]
            let counts = [1, 1, 4, 1, 3, 1, 1, 1, 3, 1, 3, 1, 3, 1]
            for path in 2...3 {
                let data = try Data(contentsOf: URL(fileURLWithPath: paths[path]))
                let doc = PDFDocument(data: data)!
                let scan = try WorkbookPDF.scan(data) { _, _ in }
                precondition(!scan.byPage && scan.items.map(\.number) == ranks.map(String.init))
                for (i, item) in scan.items.enumerated() {
                    let excerpt = item.excerpt
                    precondition(excerpt.regions?.map(\.page) == [pages[i]])
                    let box = excerpt.regions![0].box
                    precondition(box.minY > 30 && box.maxY < 700 && !box.isEmpty)
                    precondition(!excerpt.text.isEmpty && !excerpt.text.contains("Rank "))
                    if i > 0 && pages[i] == pages[i - 1] {
                        precondition(box.maxY <= scan.items[i - 1].excerpt.regions![0].box.minY + 0.001)
                    }
                    if path == 2 {
                        let layout = WorkbookPDF.parts(excerpt, in: doc, recognizedPages: scan.recognizedPages)
                        precondition(layout.parts.count == counts[i], "Incorrect parts for rank \(item.number)")
                    }
                }
            }
            print("Passed", ranks.count, "ranked pairs,", counts.reduce(0, +), "practice parts")
            return
        }
        precondition(paths.count == 5, "Supply the chapter pair followed by the exam pair")
        for (offset, counts) in [(1, [3, 1]), (3, [7, 2, 5, 1, 4, 4, 1, 2, 1, 2, 1, 1])] {
            let files = try paths[offset...offset + 1].map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
            let docs = files.map { PDFDocument(data: $0)! }
            let aligned = try WorkbookPDF.sharesLayout(docs[0], docs[1])
            precondition(aligned, "Annotated worksheet should share cuts")
            for (data, doc) in zip(files, docs) {
                let scan = try WorkbookPDF.scan(data) { _, _ in }
                precondition(!scan.byPage && scan.items.map(\.number) == (1...counts.count).map(String.init))
                for (i, item) in scan.items.enumerated() {
                    let regions = item.excerpt.regions!
                    let layout = WorkbookPDF.parts(item.excerpt, in: doc)
                    precondition(layout.parts.count == counts[i], "Incorrect parts for \(item.excerpt.title)")
                    precondition(layout.parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { !$0.box.isEmpty } })
                    if offset == 1 {
                        precondition(regions.map(\.page) == [i])
                        precondition(item.excerpt.title == "Example \(i + 1)")
                        if i == 1 { precondition(item.excerpt.text.contains("1)") && item.excerpt.text.contains("2)")) }
                    } else {
                        precondition(regions.allSatisfy { (3...7).contains($0.page) })
                        if i == 2 { precondition(layout.header.contains { $0.box.height > 150 }) }
                        if i == 5 {
                            let cells = layout.parts.map { $0[0].box }
                            precondition(cells[0].maxX <= cells[1].minX && cells[0].minY >= cells[2].maxY)
                        }
                        if i == 9 { precondition(layout.parts.map { $0.map(\.page) } == [[6], [7]]) }
                    }
                }
                print("Passed", scan.items.count, "problems,", counts.reduce(0, +), "parts")
            }
        }
    }
}
