import UIKit

enum WritingTool {
    case pencil, eraser
}

nonisolated enum InkColor: String, Codable, CaseIterable, Equatable, Sendable {
    case adaptive
    case red
    case blue

    var title: String {
        switch self {
        case .adaptive: "Black / White"
        case .red: "Red"
        case .blue: "Blue"
        }
    }

    func uiColor(dark: Bool) -> UIColor {
        switch self {
        case .adaptive:
            dark ? UIColor(white: 0.93, alpha: 1) : UIColor(red: 0.12, green: 0.15, blue: 0.21, alpha: 1)
        case .red:
            dark ? UIColor(red: 0.98, green: 0.34, blue: 0.34, alpha: 1) : UIColor(red: 0.84, green: 0.18, blue: 0.20, alpha: 1)
        case .blue:
            dark ? UIColor(red: 0.35, green: 0.58, blue: 1.00, alpha: 1) : UIColor(red: 0.14, green: 0.36, blue: 0.86, alpha: 1)
        }
    }
}

nonisolated struct CanvasViewport: Codable, Equatable, Sendable {
    var origin: CGPoint = .zero
    var zoom: CGFloat = 1
}

nonisolated struct EncodedStroke: Codable, Sendable {
    var points: [CGPoint]
    var color: InkColor
    var width: CGFloat

    private enum CodingKeys: String, CodingKey {
        case points, color, width
    }

    init(points: [CGPoint], color: InkColor = .adaptive, width: CGFloat = InkStroke.defaultWidth) {
        self.points = points
        self.color = color
        self.width = (width.isFinite && width > 0) ? width : InkStroke.defaultWidth
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        points = try container.decode([CGPoint].self, forKey: .points)
        color = try container.decodeIfPresent(InkColor.self, forKey: .color) ?? .adaptive
        let decodedWidth = try container.decodeIfPresent(CGFloat.self, forKey: .width) ?? InkStroke.defaultWidth
        width = (decodedWidth.isFinite && decodedWidth > 0) ? decodedWidth : InkStroke.defaultWidth
    }
}

nonisolated struct EncodedPDFPage: Codable, Sendable {
    var id: UUID
    var documentID: UUID?
    var frame: CGRect
    var pngData: Data
}

nonisolated struct DrawingSnapshot: Codable, Sendable {
    var strokes: [EncodedStroke] = []
    var pdfPages: [EncodedPDFPage] = []
    var viewport = CanvasViewport()

    private enum CodingKeys: String, CodingKey {
        case strokes, pdfPages, viewport
    }

    init(strokes: [EncodedStroke] = [], pdfPages: [EncodedPDFPage] = [], viewport: CanvasViewport = CanvasViewport()) {
        self.strokes = strokes
        self.pdfPages = pdfPages
        self.viewport = viewport
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        viewport = try container.decodeIfPresent(CanvasViewport.self, forKey: .viewport) ?? CanvasViewport()
        pdfPages = try container.decodeIfPresent([EncodedPDFPage].self, forKey: .pdfPages) ?? []
        if let styled = try? container.decodeIfPresent([EncodedStroke].self, forKey: .strokes) {
            strokes = styled
        } else {
            let legacy = try container.decodeIfPresent([[CGPoint]].self, forKey: .strokes) ?? []
            strokes = legacy.map { EncodedStroke(points: $0) }
        }
    }

    var hasValidViewport: Bool {
        viewport.origin.x.isFinite && viewport.origin.y.isFinite
            && viewport.zoom.isFinite && viewport.zoom > 0
    }
}

final class StrokeDraft {
    private let path = CGMutablePath()
    private(set) var points: [CGPoint]
    let color: InkColor
    let width: CGFloat

    init(at point: CGPoint, color: InkColor = .adaptive, width: CGFloat = InkStroke.defaultWidth) {
        self.color = color
        self.width = width
        points = [point]
        path.move(to: point)
    }

    func append(_ point: CGPoint) {
        guard let last = points.last, point != last else { return }
        let midpoint = CGPoint(x: (last.x + point.x) / 2, y: (last.y + point.y) / 2)
        path.addQuadCurve(to: midpoint, control: last)
        points.append(point)
    }

    func addLivePath(to context: CGContext) {
        context.addPath(path)
        let last = points[points.count - 1]
        let end = points.count > 1 ? last : CGPoint(x: last.x + 0.01, y: last.y)
        context.addLine(to: end)
    }

    func completedPath() -> CGPath {
        let result = path.mutableCopy() ?? CGMutablePath()
        // A tiny segment gives taps the same round cap as the rest of the ink.
        let last = points[points.count - 1]
        let end = points.count > 1 ? last : CGPoint(x: last.x + 0.01, y: last.y)
        result.addLine(to: end)
        return result
    }
}

final class InkStroke {
    nonisolated static let defaultWidth: CGFloat = 1.8
    static let widthPresets: [CGFloat] = [1.8, 3.2, 9.0]
    let id: UUID
    let points: [CGPoint]
    let color: InkColor
    let width: CGFloat
    let path: CGPath
    let bounds: CGRect
    private var eraserTarget: (radius: CGFloat, path: CGPath)?

    init(draft: StrokeDraft, id: UUID = UUID()) {
        self.id = id
        points = draft.points
        color = draft.color
        width = draft.width
        path = draft.completedPath()
        bounds = path.boundingBoxOfPath.insetBy(dx: -width / 2, dy: -width / 2)
    }

    convenience init?(points: [CGPoint], color: InkColor, width: CGFloat, id: UUID = UUID()) {
        guard let first = points.first else { return nil }
        let draft = StrokeDraft(at: first, color: color, width: width)
        for point in points.dropFirst() {
            draft.append(point)
        }
        self.init(draft: draft, id: id)
    }

    func transformed(translation: CGPoint = .zero, scale: CGFloat = 1, anchor: CGPoint = .zero, newID: UUID? = nil) -> InkStroke {
        let newWidth = scale == 1 ? width : min(max(width * scale, 0.8), 40)
        let transformedPoints = points.map { point in
            CGPoint(
                x: anchor.x + (point.x - anchor.x) * scale + translation.x,
                y: anchor.y + (point.y - anchor.y) * scale + translation.y
            )
        }
        return InkStroke(points: transformedPoints, color: color, width: newWidth, id: newID ?? id) ?? self
    }

    func recolored(_ newColor: InkColor) -> InkStroke {
        guard newColor != color else { return self }
        return InkStroke(points: points, color: newColor, width: width, id: id) ?? self
    }

    func intersectsEraser(from start: CGPoint, to end: CGPoint, radius: CGFloat) -> Bool {
        let sweep = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        ).insetBy(dx: -radius, dy: -radius)
        guard bounds.intersects(sweep) else { return false }

        let target: CGPath
        if let eraserTarget, eraserTarget.radius == radius {
            target = eraserTarget.path
        } else {
            target = path.copy(strokingWithWidth: width + 2 * radius, lineCap: .round, lineJoin: .round, miterLimit: 1)
            eraserTarget = (radius, target)
        }
        let steps = max(1, Int(ceil(hypot(end.x - start.x, end.y - start.y) / (radius / 4))))
        return (0...steps).contains { step in
            let t = CGFloat(step) / CGFloat(steps)
            return target.contains(CGPoint(
                x: start.x + t * (end.x - start.x),
                y: start.y + t * (end.y - start.y)
            ))
        }
    }
}

final class CanvasPDFPage: Identifiable {
    final class MaskStorage {
        let pngData: Data
        lazy var mask: CGImage? = PDFImporter.decodeInkMask(from: pngData)

        init(pngData: Data) {
            self.pngData = pngData
        }
    }

    let id: UUID
    let documentID: UUID
    let frame: CGRect
    let storage: MaskStorage

    var pngData: Data { storage.pngData }
    var inkMask: CGImage? { storage.mask }

    init(id: UUID = UUID(), documentID: UUID = UUID(), frame: CGRect, pngData: Data) {
        self.id = id
        self.documentID = documentID
        self.frame = frame
        self.storage = MaskStorage(pngData: pngData)
    }

    init(id: UUID, documentID: UUID, frame: CGRect, storage: MaskStorage) {
        self.id = id
        self.documentID = documentID
        self.frame = frame
        self.storage = storage
    }

    func transformed(
        translation: CGPoint = .zero,
        scale: CGFloat = 1,
        anchor: CGPoint = .zero,
        newID: UUID? = nil,
        newDocumentID: UUID? = nil
    ) -> CanvasPDFPage {
        let transformedFrame = CGRect(
            x: anchor.x + (frame.minX - anchor.x) * scale + translation.x,
            y: anchor.y + (frame.minY - anchor.y) * scale + translation.y,
            width: max(frame.width * scale, 24),
            height: max(frame.height * scale, 24)
        ).standardized
        return CanvasPDFPage(
            id: newID ?? id,
            documentID: newDocumentID ?? documentID,
            frame: transformedFrame,
            storage: storage
        )
    }
}

@Observable
final class CanvasSession {
    private enum Edit {
        case insert(strokes: [InkStroke], pages: [CanvasPDFPage])
        case erase(strokes: [(index: Int, stroke: InkStroke)], pages: [(index: Int, page: CanvasPDFPage)])
        case replace(strokes: [(index: Int, before: InkStroke, after: InkStroke)], pages: [(index: Int, before: CanvasPDFPage, after: CanvasPDFPage)])
    }

    private(set) var strokes: [InkStroke]
    private(set) var pdfPages: [CanvasPDFPage]
    private(set) var revision = 0
    private var past: [Edit] = []
    private var future: [Edit] = []
    @ObservationIgnored var viewport: CanvasViewport
    @ObservationIgnored private var committedViewport: CanvasViewport
    @ObservationIgnored var didEdit: (() -> Void)?

    init(snapshot: DrawingSnapshot = DrawingSnapshot()) {
        viewport = snapshot.viewport
        committedViewport = snapshot.viewport
        strokes = Self.makeStrokes(from: snapshot)
        pdfPages = Self.makePDFPages(from: snapshot)
    }

    private static func makePDFPages(from snapshot: DrawingSnapshot) -> [CanvasPDFPage] {
        snapshot.pdfPages.map {
            CanvasPDFPage(id: $0.id, documentID: $0.documentID ?? $0.id, frame: $0.frame, pngData: $0.pngData)
        }
    }

    private static func makeStrokes(from snapshot: DrawingSnapshot) -> [InkStroke] {
        snapshot.strokes.compactMap { encoded in
            guard let first = encoded.points.first else { return nil }
            let draft = StrokeDraft(at: first, color: encoded.color, width: encoded.width)
            for point in encoded.points.dropFirst() {
                draft.append(point)
            }
            return InkStroke(draft: draft)
        }
    }

    var snapshot: DrawingSnapshot {
        DrawingSnapshot(
            strokes: strokes.map { EncodedStroke(points: $0.points, color: $0.color, width: $0.width) },
            pdfPages: pdfPages.map {
                EncodedPDFPage(id: $0.id, documentID: $0.documentID, frame: $0.frame, pngData: $0.pngData)
            },
            viewport: viewport
        )
    }

    var inkBounds: CGRect {
        strokes.reduce(CGRect.null) { $0.union($1.bounds) }
    }

    var contentBounds: CGRect {
        pdfPages.reduce(inkBounds) { $0.union($1.frame) }
    }

    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }

    func updateViewport(_ newViewport: CanvasViewport) {
        viewport = newViewport
    }

    func commitViewport() {
        guard viewport != committedViewport else { return }
        committedViewport = viewport
        didEdit?()
    }

    func reload(from snapshot: DrawingSnapshot) {
        viewport = snapshot.viewport
        committedViewport = snapshot.viewport
        strokes = Self.makeStrokes(from: snapshot)
        pdfPages = Self.makePDFPages(from: snapshot)
        past.removeAll()
        future.removeAll()
        revision += 1
    }

    @discardableResult
    func importPDFPages(_ imported: [ImportedPDFPage], visibleWorldRect: CGRect) -> CGRect? {
        guard !imported.isEmpty else { return nil }
        let pageGap: CGFloat = 28
        let anchorGap: CGFloat = 56
        let existing = contentBounds
        let centerX = existing.isNull ? visibleWorldRect.midX : existing.midX
        var cursorY = existing.isNull ? (visibleWorldRect.minY + pageGap) : (existing.maxY + anchorGap)
        let documentID = UUID()

        var placed: [CanvasPDFPage] = []
        placed.reserveCapacity(imported.count)
        for page in imported {
            let frame = CGRect(
                x: centerX - page.size.width / 2,
                y: cursorY,
                width: page.size.width,
                height: page.size.height
            )
            placed.append(CanvasPDFPage(documentID: documentID, frame: frame, pngData: page.pngData))
            cursorY = frame.maxY + pageGap
        }
        apply(.insert(strokes: [], pages: placed))
        return placed.first?.frame
    }

    func draw(_ stroke: InkStroke) {
        apply(.insert(strokes: [stroke], pages: []))
    }

    func insert(strokes newStrokes: [InkStroke] = [], pages newPages: [CanvasPDFPage] = []) {
        guard !newStrokes.isEmpty || !newPages.isEmpty else { return }
        apply(.insert(strokes: newStrokes, pages: newPages))
    }

    func erase(strokeIDs: Set<UUID> = [], pageIDs: Set<UUID> = []) {
        let removedStrokes = strokeIDs.isEmpty ? [] : strokes.enumerated().compactMap { index, stroke in
            strokeIDs.contains(stroke.id) ? (index, stroke) : nil
        }
        let removedPages = pageIDs.isEmpty ? [] : pdfPages.enumerated().compactMap { index, page in
            pageIDs.contains(page.id) ? (index, page) : nil
        }
        guard !removedStrokes.isEmpty || !removedPages.isEmpty else { return }
        apply(.erase(strokes: removedStrokes, pages: removedPages))
    }

    func erase(_ ids: Set<UUID>) {
        erase(strokeIDs: ids)
    }

    func deletePDFPage(_ id: UUID) {
        erase(pageIDs: [id])
    }

    func transform(
        strokeIDs: Set<UUID> = [],
        pageIDs: Set<UUID> = [],
        translation: CGPoint = .zero,
        scale: CGFloat = 1,
        anchor: CGPoint = .zero
    ) {
        let changedStrokes: [(index: Int, before: InkStroke, after: InkStroke)] = strokeIDs.isEmpty ? [] : strokes.enumerated().compactMap { index, stroke in
            guard strokeIDs.contains(stroke.id) else { return nil }
            return (index, stroke, stroke.transformed(translation: translation, scale: scale, anchor: anchor))
        }
        let changedPages: [(index: Int, before: CanvasPDFPage, after: CanvasPDFPage)] = pageIDs.isEmpty ? [] : pdfPages.enumerated().compactMap { index, page in
            guard pageIDs.contains(page.id) else { return nil }
            return (index, page, page.transformed(translation: translation, scale: scale, anchor: anchor))
        }
        guard !changedStrokes.isEmpty || !changedPages.isEmpty else { return }
        apply(.replace(strokes: changedStrokes, pages: changedPages))
    }

    func recolor(_ ids: Set<UUID>, to color: InkColor) {
        guard !ids.isEmpty else { return }
        let changed = strokes.enumerated().compactMap { index, stroke -> (index: Int, before: InkStroke, after: InkStroke)? in
            guard ids.contains(stroke.id), stroke.color != color else { return nil }
            return (index, stroke, stroke.recolored(color))
        }
        guard !changed.isEmpty else { return }
        apply(.replace(strokes: changed, pages: []))
    }

    func undo() {
        guard let edit = past.popLast() else { return }
        switch edit {
        case .insert(let insertedStrokes, let insertedPages):
            let sIDs = Set(insertedStrokes.map(\.id))
            strokes.removeAll { sIDs.contains($0.id) }
            let pIDs = Set(insertedPages.map(\.id))
            pdfPages.removeAll { pIDs.contains($0.id) }
        case .erase(let removedStrokes, let removedPages):
            for (index, stroke) in removedStrokes {
                strokes.insert(stroke, at: index)
            }
            for (index, page) in removedPages {
                pdfPages.insert(page, at: index)
            }
        case .replace(let changedStrokes, let changedPages):
            for (index, before, _) in changedStrokes {
                strokes[index] = before
            }
            for (index, before, _) in changedPages {
                pdfPages[index] = before
            }
        }
        future.append(edit)
        committedViewport = viewport
        revision += 1
        didEdit?()
    }

    func redo() {
        guard let edit = future.popLast() else { return }
        perform(edit)
    }

    private func apply(_ edit: Edit) {
        future.removeAll()
        perform(edit)
    }

    private func perform(_ edit: Edit) {
        switch edit {
        case .insert(let insertedStrokes, let insertedPages):
            strokes.append(contentsOf: insertedStrokes)
            pdfPages.append(contentsOf: insertedPages)
        case .erase(let removedStrokes, let removedPages):
            let sIDs = Set(removedStrokes.map { $0.stroke.id })
            strokes.removeAll { sIDs.contains($0.id) }
            let pIDs = Set(removedPages.map { $0.page.id })
            pdfPages.removeAll { pIDs.contains($0.id) }
        case .replace(let changedStrokes, let changedPages):
            for (index, _, after) in changedStrokes {
                strokes[index] = after
            }
            for (index, _, after) in changedPages {
                pdfPages[index] = after
            }
        }
        past.append(edit)
        committedViewport = viewport
        revision += 1
        didEdit?()
    }
}
