import UIKit

enum WritingTool {
    case pencil, highlighter, eraser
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

nonisolated enum HighlighterColor: String, Codable, CaseIterable, Equatable, Sendable {
    case yellow
    case green

    var title: String {
        switch self {
        case .yellow: "Yellow"
        case .green: "Green"
        }
    }

    func uiColor(dark: Bool) -> UIColor {
        switch self {
        case .yellow:
            dark
                ? UIColor(red: 1.00, green: 0.88, blue: 0.10, alpha: 0.55)
                : UIColor(red: 1.00, green: 0.94, blue: 0.05, alpha: 0.45)
        case .green:
            dark
                ? UIColor(red: 0.18, green: 0.96, blue: 0.36, alpha: 0.50)
                : UIColor(red: 0.20, green: 0.96, blue: 0.34, alpha: 0.40)
        }
    }

    func swatchColor(dark: Bool) -> UIColor {
        switch self {
        case .yellow:
            dark
                ? UIColor(red: 0.99, green: 0.86, blue: 0.16, alpha: 1)
                : UIColor(red: 0.98, green: 0.84, blue: 0.08, alpha: 1)
        case .green:
            dark
                ? UIColor(red: 0.26, green: 0.92, blue: 0.44, alpha: 1)
                : UIColor(red: 0.22, green: 0.84, blue: 0.38, alpha: 1)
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
    var highlighterColor: HighlighterColor?

    private enum CodingKeys: String, CodingKey {
        case points, color, width, highlighterColor
    }

    init(
        points: [CGPoint],
        color: InkColor = .adaptive,
        width: CGFloat = InkStroke.defaultWidth,
        highlighterColor: HighlighterColor? = nil
    ) {
        self.points = points
        self.color = color
        self.width = (width.isFinite && width > 0) ? width : InkStroke.defaultWidth
        self.highlighterColor = highlighterColor
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        points = try container.decode([CGPoint].self, forKey: .points)
        color = try container.decodeIfPresent(InkColor.self, forKey: .color) ?? .adaptive
        let decodedWidth = try container.decodeIfPresent(CGFloat.self, forKey: .width) ?? InkStroke.defaultWidth
        width = (decodedWidth.isFinite && decodedWidth > 0) ? decodedWidth : InkStroke.defaultWidth
        highlighterColor = try container.decodeIfPresent(HighlighterColor.self, forKey: .highlighterColor)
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

nonisolated private struct ChiselNib {
    // Tilted ~22 deg from vertical so horizontal passes get full width and sharp chisel cuts.
    private static let u = CGPoint(x: sin(22 * CGFloat.pi / 180), y: -cos(22 * CGFloat.pi / 180))
    private static let v = CGPoint(x: cos(22 * CGFloat.pi / 180), y: sin(22 * CGFloat.pi / 180))

    let offsets: [CGPoint]

    init(width: CGFloat) {
        let halfLen = width * 0.52
        let halfThick = max(width * 0.14, 1.8)
        // Consistent positive winding order (in UIKit coordinates).
        offsets = [
            CGPoint(x: Self.u.x * halfLen - Self.v.x * halfThick, y: Self.u.y * halfLen - Self.v.y * halfThick),
            CGPoint(x: Self.u.x * halfLen + Self.v.x * halfThick, y: Self.u.y * halfLen + Self.v.y * halfThick),
            CGPoint(x: -Self.u.x * halfLen + Self.v.x * halfThick, y: -Self.u.y * halfLen + Self.v.y * halfThick),
            CGPoint(x: -Self.u.x * halfLen - Self.v.x * halfThick, y: -Self.u.y * halfLen - Self.v.y * halfThick)
        ]
    }

    func appendCap(at center: CGPoint, to path: CGMutablePath) {
        appendOriented([
            CGPoint(x: center.x + offsets[0].x, y: center.y + offsets[0].y),
            CGPoint(x: center.x + offsets[1].x, y: center.y + offsets[1].y),
            CGPoint(x: center.x + offsets[2].x, y: center.y + offsets[2].y),
            CGPoint(x: center.x + offsets[3].x, y: center.y + offsets[3].y)
        ], to: path)
    }

    func appendQuad(from a: CGPoint, to b: CGPoint, to path: CGMutablePath) {
        let dx = b.x - a.x
        let dy = b.y - a.y
        guard dx * dx + dy * dy > 0.0001 else { return }
        let perpX = -dy
        let perpY = dx

        var maxProj = -CGFloat.infinity
        var minProj = CGFloat.infinity
        var maxOffset = offsets[0]
        var minOffset = offsets[0]
        for offset in offsets {
            let proj = offset.x * perpX + offset.y * perpY
            if proj > maxProj {
                maxProj = proj
                maxOffset = offset
            }
            if proj < minProj {
                minProj = proj
                minOffset = offset
            }
        }

        appendOriented([
            CGPoint(x: a.x + maxOffset.x, y: a.y + maxOffset.y),
            CGPoint(x: b.x + maxOffset.x, y: b.y + maxOffset.y),
            CGPoint(x: b.x + minOffset.x, y: b.y + minOffset.y),
            CGPoint(x: a.x + minOffset.x, y: a.y + minOffset.y)
        ], to: path)
        appendCap(at: b, to: path)
    }

    private func appendOriented(_ pts: [CGPoint], to path: CGMutablePath) {
        // Guarantee consistent positive signed area so winding fill never cancels self-overlaps.
        let p0 = pts[0], p1 = pts[1], p2 = pts[2], p3 = pts[3]
        let area = (p0.x * p1.y - p1.x * p0.y)
            + (p1.x * p2.y - p2.x * p1.y)
            + (p2.x * p3.y - p3.x * p2.y)
            + (p3.x * p0.y - p0.x * p3.y)
        guard abs(area) > 0.001 else { return }
        if area > 0 {
            path.move(to: p0)
            path.addLine(to: p1)
            path.addLine(to: p2)
            path.addLine(to: p3)
        } else {
            path.move(to: p0)
            path.addLine(to: p3)
            path.addLine(to: p2)
            path.addLine(to: p1)
        }
        path.closeSubpath()
    }
}

final class StrokeDraft {
    private let path = CGMutablePath()
    private let chiselPath: CGMutablePath?
    private let nib: ChiselNib?
    private var spineAnchor: CGPoint
    private(set) var points: [CGPoint]
    let color: InkColor
    let width: CGFloat
    let highlighterColor: HighlighterColor?

    var isHighlighter: Bool { highlighterColor != nil }

    init(
        at point: CGPoint,
        color: InkColor = .adaptive,
        width: CGFloat = InkStroke.defaultWidth,
        highlighterColor: HighlighterColor? = nil
    ) {
        self.color = color
        self.width = width
        self.highlighterColor = highlighterColor
        points = [point]
        spineAnchor = point
        path.move(to: point)
        if highlighterColor != nil {
            let built = CGMutablePath()
            let builtNib = ChiselNib(width: width)
            builtNib.appendCap(at: point, to: built)
            chiselPath = built
            nib = builtNib
        } else {
            chiselPath = nil
            nib = nil
        }
    }

    func append(_ point: CGPoint) {
        guard let last = points.last, point != last else { return }
        let midpoint = CGPoint(x: (last.x + point.x) / 2, y: (last.y + point.y) / 2)
        path.addQuadCurve(to: midpoint, control: last)
        if let chiselPath, let nib {
            appendQuadChisel(from: spineAnchor, control: last, to: midpoint, nib: nib, path: chiselPath)
            spineAnchor = midpoint
        }
        points.append(point)
    }

    func addLivePath(to context: CGContext) {
        if let chiselPath, let nib {
            let live = chiselPath.mutableCopy() ?? CGMutablePath()
            let last = points[points.count - 1]
            if points.count > 1, spineAnchor != last {
                nib.appendQuad(from: spineAnchor, to: last, to: live)
            }
            context.addPath(live)
            return
        }
        context.addPath(path)
        let last = points[points.count - 1]
        let end = points.count > 1 ? last : CGPoint(x: last.x + 0.01, y: last.y)
        context.addLine(to: end)
    }

    func completedPath() -> CGPath {
        if let chiselPath, let nib {
            let result = chiselPath.mutableCopy() ?? CGMutablePath()
            let last = points[points.count - 1]
            if points.count > 1, spineAnchor != last {
                nib.appendQuad(from: spineAnchor, to: last, to: result)
            }
            return result
        }
        let result = path.mutableCopy() ?? CGMutablePath()
        // A tiny segment gives taps the same round cap as the rest of the ink.
        let last = points[points.count - 1]
        let end = points.count > 1 ? last : CGPoint(x: last.x + 0.01, y: last.y)
        result.addLine(to: end)
        return result
    }

    private func appendQuadChisel(
        from p0: CGPoint,
        control p1: CGPoint,
        to p2: CGPoint,
        nib: ChiselNib,
        path: CGMutablePath
    ) {
        let midChord = CGPoint(x: (p0.x + p2.x) * 0.5, y: (p0.y + p2.y) * 0.5)
        let deviation = hypot(p1.x - midChord.x, p1.y - midChord.y)
        let length = hypot(p2.x - p0.x, p2.y - p0.y)
        let steps = min(max(1, Int(ceil(max(deviation * 1.5, length / 6)))), 8)
        var prev = p0
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let mt = 1 - t
            let pt = CGPoint(
                x: mt * mt * p0.x + 2 * mt * t * p1.x + t * t * p2.x,
                y: mt * mt * p0.y + 2 * mt * t * p1.y + t * t * p2.y
            )
            nib.appendQuad(from: prev, to: pt, to: path)
            prev = pt
        }
    }
}

final class InkStroke {
    nonisolated static let defaultWidth: CGFloat = 1.8
    static let widthPresets: [CGFloat] = [1.8, 3.2, 9.0]
    nonisolated static let defaultHighlighterWidth: CGFloat = 20
    static let highlighterWidthPresets: [CGFloat] = [14, 20, 28]
    let id: UUID
    let points: [CGPoint]
    let color: InkColor
    let width: CGFloat
    let highlighterColor: HighlighterColor?
    let path: CGPath
    let bounds: CGRect
    private var eraserTarget: (radius: CGFloat, path: CGPath)?

    var isHighlighter: Bool { highlighterColor != nil }

    init(draft: StrokeDraft, id: UUID = UUID()) {
        self.id = id
        points = draft.points
        color = draft.color
        width = draft.width
        highlighterColor = draft.highlighterColor
        path = draft.completedPath()
        let inset: CGFloat = draft.isHighlighter ? -1 : -width / 2
        bounds = path.boundingBoxOfPath.insetBy(dx: inset, dy: inset)
    }

    convenience init?(
        points: [CGPoint],
        color: InkColor,
        width: CGFloat,
        highlighterColor: HighlighterColor? = nil,
        id: UUID = UUID()
    ) {
        guard let first = points.first else { return nil }
        let draft = StrokeDraft(at: first, color: color, width: width, highlighterColor: highlighterColor)
        for point in points.dropFirst() {
            draft.append(point)
        }
        self.init(draft: draft, id: id)
    }

    func transformed(translation: CGPoint = .zero, scale: CGFloat = 1, anchor: CGPoint = .zero, newID: UUID? = nil) -> InkStroke {
        let maxWidth: CGFloat = isHighlighter ? 120 : 40
        let newWidth = scale == 1 ? width : min(max(width * scale, 0.8), maxWidth)
        let transformedPoints = points.map { point in
            CGPoint(
                x: anchor.x + (point.x - anchor.x) * scale + translation.x,
                y: anchor.y + (point.y - anchor.y) * scale + translation.y
            )
        }
        return InkStroke(
            points: transformedPoints,
            color: color,
            width: newWidth,
            highlighterColor: highlighterColor,
            id: newID ?? id
        ) ?? self
    }

    func recolored(_ newColor: InkColor) -> InkStroke {
        guard !isHighlighter, newColor != color else { return self }
        return InkStroke(points: points, color: newColor, width: width, highlighterColor: nil, id: id) ?? self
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
            let strokeWidth = isHighlighter ? (2 * radius) : (width + 2 * radius)
            target = path.copy(strokingWithWidth: strokeWidth, lineCap: .round, lineJoin: .round, miterLimit: 1)
            eraserTarget = (radius, target)
        }
        let steps = max(1, Int(ceil(hypot(end.x - start.x, end.y - start.y) / (radius / 4))))
        return (0...steps).contains { step in
            let t = CGFloat(step) / CGFloat(steps)
            let sample = CGPoint(
                x: start.x + t * (end.x - start.x),
                y: start.y + t * (end.y - start.y)
            )
            return target.contains(sample) || (isHighlighter && path.contains(sample))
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
            let draft = StrokeDraft(
                at: first,
                color: encoded.color,
                width: encoded.width,
                highlighterColor: encoded.highlighterColor
            )
            for point in encoded.points.dropFirst() {
                draft.append(point)
            }
            return InkStroke(draft: draft)
        }
    }

    var snapshot: DrawingSnapshot {
        DrawingSnapshot(
            strokes: strokes.map {
                EncodedStroke(
                    points: $0.points,
                    color: $0.color,
                    width: $0.width,
                    highlighterColor: $0.highlighterColor
                )
            },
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
            guard ids.contains(stroke.id), !stroke.isHighlighter, stroke.color != color else { return nil }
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
