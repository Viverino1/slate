import CoreGraphics
import Foundation
import UIKit
import Vision

final class HandwritingClipboard {
    static let shared = HandwritingClipboard()

    private struct CopiedContent {
        let strokes: [EncodedStroke]
        let pages: [CanvasPDFPage]
        let pdfDocuments: [UUID: Data]
        let center: CGPoint
    }

    private var copiedContent: CopiedContent?
    private var recognitionGeneration = 0

    private init() {}

    var hasInk: Bool { copiedContent != nil }

    func copy(strokes: [InkStroke], pages: [CanvasPDFPage] = [], pdfDocuments: [UUID: Data] = [:]) {
        guard !strokes.isEmpty || !pages.isEmpty else { return }
        var box = strokes.reduce(CGRect.null) { $0.union($1.bounds) }
        box = pages.reduce(box) { $0.union($1.frame) }
        guard !box.isNull else { return }

        let encodedStrokes = strokes.map {
            EncodedStroke(
                points: $0.points,
                color: $0.color,
                width: $0.width,
                highlighterColor: $0.highlighterColor,
                smooth: $0.smooth ? nil : false
            )
        }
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

        recognitionGeneration += 1
        let penStrokes = encodedStrokes.filter { $0.highlighterColor == nil }
        guard !penStrokes.isEmpty else {
            if !encodedStrokes.isEmpty {
                UIPasteboard.general.items = []
            }
            return
        }
        let generation = recognitionGeneration
        let strokeBounds = strokes.filter { !$0.isHighlighter }.reduce(CGRect.null) { $0.union($1.bounds) }
        Task.detached(priority: .userInitiated) {
            let recognized = await Self.recognizeText(from: penStrokes, bounds: strokeBounds)
            await MainActor.run {
                guard self.recognitionGeneration == generation else { return }
                if !recognized.isEmpty {
                    UIPasteboard.general.string = recognized
                } else {
                    UIPasteboard.general.items = []
                }
            }
        }
    }

    func pasteContent(centeredAt targetCenter: CGPoint) -> (strokes: [InkStroke], pages: [CanvasPDFPage], pdfDocuments: [UUID: Data]) {
        guard let copiedContent else { return ([], [], [:]) }
        let offset = CGPoint(x: targetCenter.x - copiedContent.center.x, y: targetCenter.y - copiedContent.center.y)
        let strokes = copiedContent.strokes.compactMap { encoded in
            let shifted = encoded.points.map { CGPoint(x: $0.x + offset.x, y: $0.y + offset.y) }
            return InkStroke(
                points: shifted,
                color: encoded.color,
                width: encoded.width,
                highlighterColor: encoded.highlighterColor,
                smooth: encoded.smooth ?? true
            )
        }
        let pages = Self.clonePages(copiedContent.pages, offset: offset)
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

    nonisolated static func recognizeText(from strokes: [EncodedStroke], bounds: CGRect? = nil) async -> String {
        guard !strokes.isEmpty else { return "" }
        var resolvedBounds = bounds ?? .null
        if resolvedBounds.isNull {
            for stroke in strokes {
                for point in stroke.points {
                    let ptBox = CGRect(x: point.x, y: point.y, width: 0, height: 0).insetBy(dx: -stroke.width / 2, dy: -stroke.width / 2)
                    resolvedBounds = resolvedBounds.union(ptBox)
                }
            }
        }
        guard !resolvedBounds.isNull, resolvedBounds.width > 0.5, resolvedBounds.height > 0.5 else { return "" }

        let margin = max(28, min(resolvedBounds.width, resolvedBounds.height) * 0.25)
        let padded = resolvedBounds.insetBy(dx: -margin, dy: -margin)
        let maxSide = max(padded.width, padded.height)
        let scale = min(max(3.0, 420 / maxSide), 1800 / maxSide)
        let pixelW = max(32, Int((padded.width * scale).rounded()))
        let pixelH = max(32, Int((padded.height * scale).rounded()))

        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: pixelW,
                  height: pixelH,
                  bitsPerComponent: 8,
                  bytesPerRow: pixelW * 4,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return ""
        }

        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
        // Flip Y so canvas top-down strokes draw upright for Vision OCR.
        context.translateBy(x: 0, y: CGFloat(pixelH))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -padded.minX, y: -padded.minY)
        context.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for stroke in strokes {
            guard let first = stroke.points.first else { continue }
            let path = CGMutablePath()
            path.move(to: first)
            var last = first
            for point in stroke.points.dropFirst() where point != last {
                let midpoint = CGPoint(x: (last.x + point.x) / 2, y: (last.y + point.y) / 2)
                path.addQuadCurve(to: midpoint, control: last)
                last = point
            }
            let end = stroke.points.count > 1 ? last : CGPoint(x: last.x + 0.01, y: last.y)
            path.addLine(to: end)
            context.setLineWidth(max(stroke.width, 2.4))
            context.addPath(path)
            context.strokePath()
        }

        guard let image = context.makeImage() else { return "" }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return ""
        }

        let candidates: [(box: CGRect, text: String)] = (request.results ?? []).compactMap { observation in
            guard let top = observation.topCandidates(1).first else { return nil }
            let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (observation.boundingBox, trimmed)
        }
        guard !candidates.isEmpty else { return "" }

        // Group detections into top-to-bottom horizontal lines, then left-to-right within each line.
        let topDown = candidates.sorted { $0.box.midY > $1.box.midY }
        var lines: [[(box: CGRect, text: String)]] = []
        for item in topDown {
            if let lastIndex = lines.indices.last,
               let anchor = lines[lastIndex].first,
               abs(item.box.midY - anchor.box.midY) <= max(item.box.height, anchor.box.height) * 0.5 {
                lines[lastIndex].append(item)
            } else {
                lines.append([item])
            }
        }

        return lines
            .map { line in line.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: " ") }
            .joined(separator: "\n")
    }
}
