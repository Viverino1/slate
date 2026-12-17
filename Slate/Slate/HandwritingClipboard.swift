import CoreGraphics
import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers

@Observable
final class HandwritingClipboard {
    static let shared = HandwritingClipboard()

    private struct CopiedContent {
        let strokes: [EncodedStroke]
        let pages: [CanvasPDFPage]
        let pdfDocuments: [UUID: Data]
        let center: CGPoint
    }

    private var copiedContent: CopiedContent?

    private init() {}

    var hasInk: Bool { copiedContent != nil }

    func copy(
        strokes: [InkStroke],
        pages: [CanvasPDFPage] = [],
        pdfDocuments: [UUID: Data] = [:],
        dark: Bool = false
    ) -> Bool {
        guard !strokes.isEmpty || !pages.isEmpty else { return false }
        var box = strokes.reduce(CGRect.null) { $0.union($1.bounds) }
        box = pages.reduce(box) { $0.union($1.frame) }
        guard !box.isNull else { return false }

        let encodedStrokes = strokes.map(\.encoded)
        var referencedDocs: [UUID: Data] = [:]
        for page in pages {
            if let docID = page.sourceDocumentID, let data = pdfDocuments[docID] {
                referencedDocs[docID] = data
            }
        }
        copiedContent = CopiedContent(
            strokes: encodedStrokes,
            pages: pages,
            pdfDocuments: referencedDocs,
            center: CGPoint(x: box.midX, y: box.midY)
        )

        if let png = Self.selectionPNG(strokes: strokes, pages: pages, bounds: box, dark: dark) {
            UIPasteboard.general.items = [[UTType.png.identifier: png]]
        }
        return true
    }

    func pasteContent(centeredAt targetCenter: CGPoint, workbookPart: Int? = nil) -> (strokes: [InkStroke], pages: [CanvasPDFPage], pdfDocuments: [UUID: Data]) {
        guard let copiedContent else { return ([], [], [:]) }
        let offset = CGPoint(x: targetCenter.x - copiedContent.center.x, y: targetCenter.y - copiedContent.center.y)
        let strokes = copiedContent.strokes.compactMap {
            InkStroke(encoded: $0, translation: offset)?.assigningWorkbookPart(workbookPart)
        }
        let pages = Self.clonePages(copiedContent.pages, offset: offset).map {
            $0.assigningWorkbookPart(workbookPart)
        }
        return (strokes, pages, copiedContent.pdfDocuments)
    }

    static func duplicate(
        strokes: [InkStroke],
        pages: [CanvasPDFPage] = [],
        offset: CGPoint = CGPoint(x: 28, y: 28)
    ) -> (strokes: [InkStroke], pages: [CanvasPDFPage]) {
        let newStrokes = strokes.map { $0.transformed(translation: offset, newID: UUID()) }
        let newPages = clonePages(pages, offset: offset)
        return (newStrokes, newPages)
    }

    private static func clonePages(_ pages: [CanvasPDFPage], offset: CGPoint) -> [CanvasPDFPage] {
        var docMap: [UUID: UUID] = [:]
        return pages.map { page in
            let mappedDocID = docMap[page.documentID] ?? {
                let id = UUID()
                docMap[page.documentID] = id
                return id
            }()
            return page.transformed(translation: offset, newID: UUID(), newDocumentID: mappedDocID)
        }
    }

    private static func selectionPNG(
        strokes: [InkStroke], pages: [CanvasPDFPage], bounds: CGRect, dark: Bool
    ) -> Data? {
        guard !bounds.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { return nil }
        let padded = bounds.insetBy(dx: -12, dy: -12)
        let scale = min(3, 4096 / max(padded.width, padded.height), sqrt(8_000_000 / (padded.width * padded.height)))
        guard scale > 0 else { return nil }
        let size = CGSize(width: ceil(padded.width * scale), height: ceil(padded.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let background = CanvasMetalView.canvasBackgroundColor(dark: dark).cgColor

        return UIGraphicsImageRenderer(size: size, format: format).pngData { renderer in
            let context = renderer.cgContext
            context.setFillColor(background)
            context.fill(CGRect(origin: .zero, size: size))
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -padded.minX, y: -padded.minY)
            context.interpolationQuality = .high

            for page in pages where !page.rendersAsInkOnly {
                context.setFillColor(background)
                context.fill(page.frame)
                drawPDFInk(page, in: context, dark: dark)
                context.setStrokeColor(CanvasMetalView.pdfPageBorderColor(dark: dark).cgColor)
                context.setLineWidth(0.75)
                context.stroke(page.frame.insetBy(dx: 0.375, dy: 0.375))
            }
            for page in pages where page.rendersAsInkOnly {
                drawPDFInk(page, in: context, dark: dark)
            }

            context.setBlendMode(dark ? .screen : .multiply)
            for stroke in strokes {
                guard let color = stroke.highlighterColor else { continue }
                context.setFillColor(color.uiColor(dark: dark).cgColor)
                context.addPath(stroke.path(forZoom: 1))
                context.fillPath()
            }

            context.setBlendMode(.normal)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            for stroke in strokes where !stroke.isHighlighter {
                context.setStrokeColor(stroke.color.uiColor(dark: dark).cgColor)
                context.setLineWidth(stroke.width)
                context.addPath(stroke.path(forZoom: 1))
                context.strokePath()
            }
        }
    }

    private static func drawPDFInk(_ page: CanvasPDFPage, in context: CGContext, dark: Bool) {
        let color = page.colorImage
        let mask = page.originalColor ? nil : page.inkMask
        guard color != nil || mask != nil else { return }
        let frame = page.frame
        let swapsAxes = page.rotation % 2 != 0
        let width = swapsAxes ? frame.height : frame.width
        let height = swapsAxes ? frame.width : frame.height
        let maskRect = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)

        context.saveGState()
        context.translateBy(x: frame.midX, y: frame.midY)
        context.rotate(by: CGFloat(page.rotation) * .pi / 2)
        // Core Graphics image masks use the opposite Y axis from the canvas.
        context.scaleBy(x: 1, y: -1)
        if let color {
            context.draw(color, in: maskRect)
        } else if let mask {
            context.clip(to: maskRect, mask: mask)
            context.setFillColor(page.color.uiColor(dark: dark).cgColor)
            context.fill(maskRect)
        }
        context.restoreGState()
    }
}
