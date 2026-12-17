// Run on macOS with the original PDF pairs kept outside the repository:
// swiftc Slate/WorkbookSegmentation.swift Tests/WorkbookSegmentationChecks.swift -o /tmp/workbook-check
// /tmp/workbook-check ~/Downloads/ch18/*.pdf ~/Downloads/e1p/*.pdf
import PDFKit

@main
struct WorkbookSegmentationChecks {
    static func main() throws {
        let paths = CommandLine.arguments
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
