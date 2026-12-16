import ImageIO
import UIKit
import simd

enum WritingTool: String, CaseIterable, Equatable, Sendable {
    case pencil, highlighter, eraser
}

enum EraserMode: String, CaseIterable {
    case precision, object

    var title: String {
        switch self {
        case .precision: "Precision eraser"
        case .object: "Object eraser"
        }
    }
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

nonisolated struct HighlighterEraseSweep: Codable, Equatable, Sendable {
    var start: CGPoint
    var end: CGPoint
    var radius: CGFloat

    var path: CGPath {
        if start == end {
            return CGPath(ellipseIn: CGRect(x: start.x - radius, y: start.y - radius, width: radius * 2, height: radius * 2), transform: nil)
        }
        let line = CGMutablePath()
        line.move(to: start)
        line.addLine(to: end)
        return line.copy(strokingWithWidth: radius * 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
    }

    var isValid: Bool {
        radius > 0 && radius.isFinite && start.x.isFinite && start.y.isFinite && end.x.isFinite && end.y.isFinite
    }
}

nonisolated struct HighlighterOutline: Codable, Sendable {
    private enum Element: Codable, Sendable {
        case move(CGPoint)
        case line(CGPoint)
        case quad(control: CGPoint, end: CGPoint)
        case cubic(first: CGPoint, second: CGPoint, end: CGPoint)
        case close
    }

    private let elements: [Element]

    init(path: CGPath) {
        var elements: [Element] = []
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let points = element.points
            switch element.type {
            case .moveToPoint: elements.append(.move(points[0]))
            case .addLineToPoint: elements.append(.line(points[0]))
            case .addQuadCurveToPoint: elements.append(.quad(control: points[0], end: points[1]))
            case .addCurveToPoint: elements.append(.cubic(first: points[0], second: points[1], end: points[2]))
            case .closeSubpath: elements.append(.close)
            @unknown default: break
            }
        }
        self.elements = elements
    }

    var path: CGPath {
        let path = CGMutablePath()
        for element in elements {
            switch element {
            case .move(let point): path.move(to: point)
            case .line(let point): path.addLine(to: point)
            case .quad(let control, let end): path.addQuadCurve(to: end, control: control)
            case .cubic(let first, let second, let end): path.addCurve(to: end, control1: first, control2: second)
            case .close: path.closeSubpath()
            }
        }
        return path
    }
}

nonisolated struct EncodedStroke: Codable, Sendable {
    var points: [CGPoint]
    var color: InkColor
    var width: CGFloat
    var highlighterColor: HighlighterColor?
    var smooth: Bool?
    var verticalWriting: Bool?
    var highlighterEraseSweeps: [HighlighterEraseSweep]?
    var highlighterOutline: HighlighterOutline?
    var workbookPart: Int?

    private enum CodingKeys: String, CodingKey {
        case points, color, width, highlighterColor, smooth, verticalWriting, highlighterEraseSweeps, highlighterOutline, workbookPart
    }

    init(
        points: [CGPoint],
        color: InkColor = .adaptive,
        width: CGFloat = InkStroke.defaultWidth,
        highlighterColor: HighlighterColor? = nil,
        smooth: Bool? = nil,
        verticalWriting: Bool? = nil,
        highlighterOutline: HighlighterOutline? = nil,
        workbookPart: Int? = nil
    ) {
        self.points = points
        self.color = color
        self.width = (width.isFinite && width > 0) ? width : InkStroke.defaultWidth
        self.highlighterColor = highlighterColor
        self.smooth = smooth
        self.verticalWriting = verticalWriting
        self.highlighterOutline = highlighterOutline
        self.workbookPart = workbookPart
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        points = try container.decode([CGPoint].self, forKey: .points)
        color = try container.decodeIfPresent(InkColor.self, forKey: .color) ?? .adaptive
        let decodedWidth = try container.decodeIfPresent(CGFloat.self, forKey: .width) ?? InkStroke.defaultWidth
        width = (decodedWidth.isFinite && decodedWidth > 0) ? decodedWidth : InkStroke.defaultWidth
        highlighterColor = try container.decodeIfPresent(HighlighterColor.self, forKey: .highlighterColor)
        smooth = try container.decodeIfPresent(Bool.self, forKey: .smooth)
        verticalWriting = try container.decodeIfPresent(Bool.self, forKey: .verticalWriting)
        highlighterEraseSweeps = try container.decodeIfPresent([HighlighterEraseSweep].self, forKey: .highlighterEraseSweeps)
        highlighterOutline = try container.decodeIfPresent(HighlighterOutline.self, forKey: .highlighterOutline)
        workbookPart = try container.decodeIfPresent(Int.self, forKey: .workbookPart)
    }
}

nonisolated struct EncodedPDFDocument: Codable, Sendable {
    var id: UUID
    var pdfData: Data
}

nonisolated struct PDFErasedCutout: Codable, Sendable, Equatable {
    var uvRect: CGRect
    var maskPNGData: Data
}

nonisolated struct EncodedPDFPage: Codable, Sendable {
    var id: UUID
    var documentID: UUID?
    var frame: CGRect
    var rotation: Int?
    var isCutout: Bool?
    var color: InkColor?
    var pngData: Data
    var sourceDocumentID: UUID?
    var sourcePageIndex: Int?
    var cleanupProfile: PDFCleanupProfile?
    var erasedPolygons: [[CGPoint]]?
    var erasedCutouts: [PDFErasedCutout]?
    var erasedInkRegions: [CGRect]?
    var sourceUVRect: CGRect?
    var originalColor: Bool? = nil
    var workbookPart: Int? = nil
}

nonisolated struct DrawingSnapshot: Codable, Sendable {
    var strokes: [EncodedStroke] = []
    var pdfPages: [EncodedPDFPage] = []
    var pdfDocuments: [EncodedPDFDocument] = []
    var viewport = CanvasViewport()

    var workbook: WorkbookData?

    private enum CodingKeys: String, CodingKey {
        case strokes, pdfPages, pdfDocuments, viewport, workbook
    }

    init(
        strokes: [EncodedStroke] = [],
        pdfPages: [EncodedPDFPage] = [],
        pdfDocuments: [EncodedPDFDocument] = [],
        viewport: CanvasViewport = CanvasViewport()
    ) {
        self.strokes = strokes
        self.pdfPages = pdfPages
        self.pdfDocuments = pdfDocuments
        self.viewport = viewport
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workbook = try container.decodeIfPresent(WorkbookData.self, forKey: .workbook)
        viewport = try container.decodeIfPresent(CanvasViewport.self, forKey: .viewport) ?? CanvasViewport()
        pdfPages = try container.decodeIfPresent([EncodedPDFPage].self, forKey: .pdfPages) ?? []
        pdfDocuments = try container.decodeIfPresent([EncodedPDFDocument].self, forKey: .pdfDocuments) ?? []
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

nonisolated struct ChiselSupport: Equatable {
    let maxIdx: Int
    let minIdx: Int
}

nonisolated struct ChiselNib {
    // Tilted ~22 deg from vertical so horizontal passes get full width and sharp chisel cuts.
    private static let u = CGPoint(x: sin(22 * CGFloat.pi / 180), y: -cos(22 * CGFloat.pi / 180))
    private static let v = CGPoint(x: cos(22 * CGFloat.pi / 180), y: sin(22 * CGFloat.pi / 180))

    let offsets: [CGPoint]

    init(width: CGFloat) {
        let halfLen = width * 0.52
        let halfThick = max(width * 0.14, 1.8)
        offsets = [
            CGPoint(x: Self.u.x * halfLen - Self.v.x * halfThick, y: Self.u.y * halfLen - Self.v.y * halfThick),
            CGPoint(x: Self.u.x * halfLen + Self.v.x * halfThick, y: Self.u.y * halfLen + Self.v.y * halfThick),
            CGPoint(x: -Self.u.x * halfLen + Self.v.x * halfThick, y: -Self.u.y * halfLen + Self.v.y * halfThick),
            CGPoint(x: -Self.u.x * halfLen - Self.v.x * halfThick, y: -Self.u.y * halfLen - Self.v.y * halfThick)
        ]
    }

    func appendCap(at center: CGPoint, to path: CGMutablePath) {
        appendOriented(capCorners(at: center), to: path)
    }

    func appendCapTriangles(at center: CGPoint, to vertices: inout [SIMD2<Float>]) {
        appendQuadTriangles(capCorners(at: center), to: &vertices)
    }

    func appendQuad(from a: CGPoint, to b: CGPoint, lastSupport: inout ChiselSupport?, to path: CGMutablePath) {
        guard let corners = segmentCorners(from: a, to: b, lastSupport: &lastSupport, onTurn: {
            appendCap(at: a, to: path)
        }) else { return }
        appendOriented(corners, to: path)
    }

    func appendQuadTriangles(from a: CGPoint, to b: CGPoint, lastSupport: inout ChiselSupport?, to vertices: inout [SIMD2<Float>]) {
        guard let corners = segmentCorners(from: a, to: b, lastSupport: &lastSupport, onTurn: {
            appendCapTriangles(at: a, to: &vertices)
        }) else { return }
        appendQuadTriangles(corners, to: &vertices)
    }

    private func capCorners(at center: CGPoint) -> (CGPoint, CGPoint, CGPoint, CGPoint) {
        (
            CGPoint(x: center.x + offsets[0].x, y: center.y + offsets[0].y),
            CGPoint(x: center.x + offsets[1].x, y: center.y + offsets[1].y),
            CGPoint(x: center.x + offsets[2].x, y: center.y + offsets[2].y),
            CGPoint(x: center.x + offsets[3].x, y: center.y + offsets[3].y)
        )
    }

    private func segmentCorners(
        from a: CGPoint,
        to b: CGPoint,
        lastSupport: inout ChiselSupport?,
        onTurn: () -> Void
    ) -> (CGPoint, CGPoint, CGPoint, CGPoint)? {
        let dx = b.x - a.x
        let dy = b.y - a.y
        guard dx * dx + dy * dy > 0.0001 else { return nil }
        let perpX = -dy
        let perpY = dx

        var maxProj = -CGFloat.infinity
        var minProj = CGFloat.infinity
        var maxIdx = 0
        var minIdx = 0
        for index in 0..<4 {
            let offset = offsets[index]
            let proj = offset.x * perpX + offset.y * perpY
            if proj > maxProj {
                maxProj = proj
                maxIdx = index
            }
            if proj < minProj {
                minProj = proj
                minIdx = index
            }
        }

        let support = ChiselSupport(maxIdx: maxIdx, minIdx: minIdx)
        if lastSupport != support {
            onTurn()
            lastSupport = support
        }

        let maxOffset = offsets[maxIdx]
        let minOffset = offsets[minIdx]
        return (
            CGPoint(x: a.x + maxOffset.x, y: a.y + maxOffset.y),
            CGPoint(x: b.x + maxOffset.x, y: b.y + maxOffset.y),
            CGPoint(x: b.x + minOffset.x, y: b.y + minOffset.y),
            CGPoint(x: a.x + minOffset.x, y: a.y + minOffset.y)
        )
    }

    private func appendQuadTriangles(_ corners: (CGPoint, CGPoint, CGPoint, CGPoint), to vertices: inout [SIMD2<Float>]) {
        let v0 = SIMD2<Float>(Float(corners.0.x), Float(corners.0.y))
        let v1 = SIMD2<Float>(Float(corners.1.x), Float(corners.1.y))
        let v2 = SIMD2<Float>(Float(corners.2.x), Float(corners.2.y))
        let v3 = SIMD2<Float>(Float(corners.3.x), Float(corners.3.y))
        vertices.append(contentsOf: [v0, v1, v2, v0, v2, v3])
    }

    private func appendOriented(_ corners: (CGPoint, CGPoint, CGPoint, CGPoint), to path: CGMutablePath) {
        // Guarantee consistent positive signed area so winding fill never cancels self-overlaps.
        let p0 = corners.0, p1 = corners.1, p2 = corners.2, p3 = corners.3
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

nonisolated final class StrokeDraft {
    private var path = CGMutablePath()
    private var chiselPath: CGMutablePath?
    private let nib: ChiselNib?
    private var spineAnchor: CGPoint
    private var lastSupport: ChiselSupport?
    private var liveVertices: [SIMD2<Float>] = []
    private var liveSpinePoint: CGPoint
    private var liveDir: CGPoint?
    private(set) var smooth = true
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
        liveSpinePoint = point
        path.move(to: point)
        if highlighterColor != nil {
            chiselPath = CGMutablePath()
            nib = ChiselNib(width: width)
        } else {
            chiselPath = nil
            nib = nil
        }
    }

    @discardableResult
    func append(_ point: CGPoint, minDistance: CGFloat = 0) -> CGRect? {
        guard let last = points.last, point != last else { return nil }
        if minDistance > 0 {
            let dx = point.x - last.x
            let dy = point.y - last.y
            if dx * dx + dy * dy < minDistance * minDistance {
                return nil
            }
        }
        let midpoint = CGPoint(x: (last.x + point.x) / 2, y: (last.y + point.y) / 2)
        path.addQuadCurve(to: midpoint, control: last)
        if let chiselPath, let nib {
            appendQuadChisel(from: spineAnchor, control: last, to: midpoint, nib: nib, path: chiselPath)
            spineAnchor = midpoint
        } else {
            StrokeTessellator.appendQuadraticPenCurve(
                from: spineAnchor,
                control: last,
                to: midpoint,
                radius: width * 0.5,
                joinSegments: 10,
                prevPoint: &liveSpinePoint,
                prevDir: &liveDir,
                into: &liveVertices
            )
            spineAnchor = midpoint
        }
        let prev = points.count >= 3 ? points[points.count - 3] : last
        points.append(point)
        let minX = min(prev.x, last.x, point.x)
        let maxX = max(prev.x, last.x, point.x)
        let minY = min(prev.y, last.y, point.y)
        let maxY = max(prev.y, last.y, point.y)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    func applyGeometricPoints(_ snappedPoints: [CGPoint]) {
        guard let first = snappedPoints.first else { return }
        smooth = false
        points = snappedPoints
        spineAnchor = first
        liveSpinePoint = first
        liveDir = nil
        lastSupport = nil
        path = CGMutablePath()

        if let nib {
            let builtChisel = CGMutablePath()
            var support: ChiselSupport?
            if snappedPoints.count > 1 {
                var prev = first
                for pt in snappedPoints.dropFirst() {
                    nib.appendQuad(from: prev, to: pt, lastSupport: &support, to: builtChisel)
                    prev = pt
                }
            }
            nib.appendCap(at: snappedPoints[snappedPoints.count - 1], to: builtChisel)
            chiselPath = builtChisel
            liveVertices = StrokeTessellator.chiselTriangles(points: snappedPoints, width: width, smooth: false)
        } else {
            path.move(to: first)
            for pt in snappedPoints.dropFirst() {
                path.addLine(to: pt)
            }
            let last = snappedPoints[snappedPoints.count - 1]
            if snappedPoints.count == 1 {
                path.addLine(to: CGPoint(x: last.x + 0.01, y: last.y))
            }
            liveVertices = StrokeTessellator.penTriangles(points: snappedPoints, width: width, smooth: false, capSegments: 16)
        }
    }

    func currentMetalVertices() -> [SIMD2<Float>] {
        if !smooth {
            return liveVertices
        }
        var result = liveVertices
        let last = points[points.count - 1]
        if let nib {
            var support = lastSupport
            if points.count > 1, spineAnchor != last {
                nib.appendQuadTriangles(from: spineAnchor, to: last, lastSupport: &support, to: &result)
            }
            nib.appendCapTriangles(at: last, to: &result)
            return result
        }
        let radius = width * 0.5
        if points.count == 1 {
            StrokeTessellator.appendDisc(at: last, radius: radius, segments: 16, into: &result)
            return result
        }
        var currentEnd = liveSpinePoint
        var currentDir = liveDir
        StrokeTessellator.appendDisc(at: points[0], radius: radius, segments: 14, into: &result)
        StrokeTessellator.appendSegment(from: currentEnd, to: last, radius: radius, joinSegments: 10, prevDir: &currentDir, into: &result)
        currentEnd = last
        StrokeTessellator.appendDisc(at: currentEnd, radius: radius, segments: 14, into: &result)
        return result
    }

    func addLivePath(to context: CGContext) {
        if !smooth {
            context.addPath(chiselPath ?? path)
            return
        }
        if let chiselPath, let nib {
            let live = chiselPath.mutableCopy() ?? CGMutablePath()
            var support = lastSupport
            let last = points[points.count - 1]
            if points.count > 1, spineAnchor != last {
                nib.appendQuad(from: spineAnchor, to: last, lastSupport: &support, to: live)
            }
            nib.appendCap(at: last, to: live)
            context.addPath(live)
            return
        }
        context.addPath(path)
        let last = points[points.count - 1]
        let end = points.count > 1 ? last : CGPoint(x: last.x + 0.01, y: last.y)
        context.addLine(to: end)
    }

    func completedPath() -> CGPath {
        if !smooth {
            return (chiselPath ?? path).mutableCopy() ?? (chiselPath ?? path)
        }
        if let chiselPath, let nib {
            let result = chiselPath.mutableCopy() ?? CGMutablePath()
            var support = lastSupport
            let last = points[points.count - 1]
            if points.count > 1, spineAnchor != last {
                nib.appendQuad(from: spineAnchor, to: last, lastSupport: &support, to: result)
            }
            nib.appendCap(at: last, to: result)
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
        let steps = min(max(1, Int(ceil(max(deviation * 0.9, length / 14)))), 5)
        var prev = p0
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let mt = 1 - t
            let pt = CGPoint(
                x: mt * mt * p0.x + 2 * mt * t * p1.x + t * t * p2.x,
                y: mt * mt * p0.y + 2 * mt * t * p1.y + t * t * p2.y
            )
            var support = lastSupport
            nib.appendQuad(from: prev, to: pt, lastSupport: &support, to: path)
            nib.appendQuadTriangles(from: prev, to: pt, lastSupport: &lastSupport, to: &liveVertices)
            prev = pt
        }
    }
}

nonisolated enum StrokeTessellator {
    private struct FillEdge {
        let top: CGPoint
        let bottom: CGPoint

        func x(at y: CGFloat) -> CGFloat {
            let t = (y - top.y) / (bottom.y - top.y)
            return top.x + (bottom.x - top.x) * t
        }
    }

    static func fillTriangles(for path: CGPath) -> [SIMD2<Float>] {
        var edges: [FillEdge] = []
        var start: CGPoint?
        var previous: CGPoint?
        func addEdge(to point: CGPoint) {
            if let previous, previous.y != point.y {
                if previous.y < point.y {
                    edges.append(FillEdge(top: previous, bottom: point))
                } else {
                    edges.append(FillEdge(top: point, bottom: previous))
                }
            }
            previous = point
        }

        path.flattened(threshold: 0.04).applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint:
                start = element.points[0]
                previous = start
            case .addLineToPoint:
                addEdge(to: element.points[0])
            case .closeSubpath:
                if let start { addEdge(to: start) }
            default:
                break
            }
        }

        // Between consecutive vertex heights, paired edges enclose the filled area.
        // Pairing crossings also leaves holes open in the normalized outline.
        let rows = Set(edges.flatMap { [$0.top.y, $0.bottom.y] }).sorted()
        edges.sort { $0.top.y < $1.top.y }
        var activeEdges: [FillEdge] = []
        var nextEdge = 0
        var vertices: [SIMD2<Float>] = []
        for (top, bottom) in zip(rows, rows.dropFirst()) {
            activeEdges.removeAll { $0.bottom.y <= top }
            while nextEdge < edges.count, edges[nextEdge].top.y <= top {
                activeEdges.append(edges[nextEdge])
                nextEdge += 1
            }
            let midY = (top + bottom) / 2
            activeEdges.sort { $0.x(at: midY) < $1.x(at: midY) }
            for index in stride(from: 1, to: activeEdges.count, by: 2) {
                let left = activeEdges[index - 1]
                let right = activeEdges[index]
                let a = SIMD2(Float(left.x(at: top)), Float(top))
                let b = SIMD2(Float(right.x(at: top)), Float(top))
                let c = SIMD2(Float(left.x(at: bottom)), Float(bottom))
                let d = SIMD2(Float(right.x(at: bottom)), Float(bottom))
                vertices.append(contentsOf: [a, b, c, c, b, d])
            }
        }
        return vertices
    }

    static func appendDisc(at center: CGPoint, radius: CGFloat, segments: Int, into vertices: inout [SIMD2<Float>]) {
        guard segments >= 3 else { return }
        let cx = Float(center.x)
        let cy = Float(center.y)
        let r = Float(radius)
        let c = SIMD2<Float>(cx, cy)
        let step = (2 * Float.pi) / Float(segments)
        var prev = SIMD2<Float>(cx + r, cy)
        for index in 1...segments {
            let angle = Float(index) * step
            let next = SIMD2<Float>(cx + cos(angle) * r, cy + sin(angle) * r)
            vertices.append(contentsOf: [c, prev, next])
            prev = next
        }
    }

    @discardableResult
    static func appendSegment(
        from a: CGPoint,
        to b: CGPoint,
        radius: CGFloat,
        joinSegments: Int,
        prevDir: inout CGPoint?,
        into vertices: inout [SIMD2<Float>]
    ) -> Bool {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0.0001 else { return false }
        let invLen = 1.0 / sqrt(lenSq)
        let dir = CGPoint(x: dx * invLen, y: dy * invLen)
        let nx = Float(-dir.y * radius)
        let ny = Float(dir.x * radius)
        let ax = Float(a.x), ay = Float(a.y)
        let bx = Float(b.x), by = Float(b.y)

        // Fill the exterior wedge between consecutive segments so curved strokes never open radial V-notches.
        if let prev = prevDir {
            let dot = prev.x * dir.x + prev.y * dir.y
            if dot < 0.99999 {
                if dot < -0.9999 {
                    appendDisc(at: a, radius: radius, segments: max(joinSegments, 8), into: &vertices)
                } else {
                    let cross = prev.x * dir.y - prev.y * dir.x
                    let sign: Float = cross >= 0 ? -1 : 1
                    let prevNx = Float(-prev.y * radius) * sign
                    let prevNy = Float(prev.x * radius) * sign
                    let nextNx = nx * sign
                    let nextNy = ny * sign
                    let center = SIMD2<Float>(ax, ay)
                    let startPt = SIMD2<Float>(ax + prevNx, ay + prevNy)
                    let endPt = SIMD2<Float>(ax + nextNx, ay + nextNy)
                    let angle = Float(acos(min(max(dot, -1.0), 1.0)))
                    let maxAnglePerStep = Float.pi / Float(max(joinSegments, 4))
                    let arcSteps = max(1, Int(ceil(angle / maxAnglePerStep)))
                    if arcSteps == 1 {
                        vertices.append(contentsOf: [center, startPt, endPt])
                    } else {
                        let startAngle = atan2(prevNy, prevNx)
                        let signedAngle = cross >= 0 ? angle : -angle
                        let r = Float(radius)
                        var prevArcPt = startPt
                        for step in 1..<arcSteps {
                            let theta = startAngle + signedAngle * (Float(step) / Float(arcSteps))
                            let nextArcPt = SIMD2<Float>(ax + cos(theta) * r, ay + sin(theta) * r)
                            vertices.append(contentsOf: [center, prevArcPt, nextArcPt])
                            prevArcPt = nextArcPt
                        }
                        vertices.append(contentsOf: [center, prevArcPt, endPt])
                    }
                }
            }
        }
        prevDir = dir

        let p0 = SIMD2<Float>(ax + nx, ay + ny)
        let p1 = SIMD2<Float>(bx + nx, by + ny)
        let p2 = SIMD2<Float>(bx - nx, by - ny)
        let p3 = SIMD2<Float>(ax - nx, ay - ny)
        vertices.append(contentsOf: [p0, p1, p2, p0, p2, p3])
        return true
    }

    static func appendQuadraticPenCurve(
        from p0: CGPoint,
        control p1: CGPoint,
        to p2: CGPoint,
        radius: CGFloat,
        joinSegments: Int,
        prevPoint: inout CGPoint,
        prevDir: inout CGPoint?,
        into vertices: inout [SIMD2<Float>]
    ) {
        let midChord = CGPoint(x: (p0.x + p2.x) * 0.5, y: (p0.y + p2.y) * 0.5)
        let deviation = hypot(p1.x - midChord.x, p1.y - midChord.y)
        let length = hypot(p2.x - p0.x, p2.y - p0.y)
        let steps = min(max(1, Int(ceil(max(deviation * 1.8, length / 6)))), 16)
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let mt = 1 - t
            let pt = CGPoint(
                x: mt * mt * p0.x + 2 * mt * t * p1.x + t * t * p2.x,
                y: mt * mt * p0.y + 2 * mt * t * p1.y + t * t * p2.y
            )
            if appendSegment(from: prevPoint, to: pt, radius: radius, joinSegments: joinSegments, prevDir: &prevDir, into: &vertices) {
                prevPoint = pt
            }
        }
    }

    static func penTriangles(points: [CGPoint], width: CGFloat, smooth: Bool, capSegments: Int) -> [SIMD2<Float>] {
        guard let first = points.first else { return [] }
        let radius = width * 0.5
        var vertices: [SIMD2<Float>] = []
        if points.count == 1 {
            appendDisc(at: first, radius: radius, segments: capSegments, into: &vertices)
            return vertices
        }
        vertices.reserveCapacity(points.count * (smooth ? 18 : 8))
        appendDisc(at: first, radius: radius, segments: capSegments, into: &vertices)
        var prevPoint = first
        var prevDir: CGPoint?
        let joinSegments = max(4, capSegments - 2)
        if smooth {
            var anchor = first
            var previous = first
            for point in points.dropFirst() {
                let midpoint = CGPoint(x: (previous.x + point.x) * 0.5, y: (previous.y + point.y) * 0.5)
                appendQuadraticPenCurve(
                    from: anchor,
                    control: previous,
                    to: midpoint,
                    radius: radius,
                    joinSegments: joinSegments,
                    prevPoint: &prevPoint,
                    prevDir: &prevDir,
                    into: &vertices
                )
                anchor = midpoint
                previous = point
            }
            appendSegment(from: prevPoint, to: points[points.count - 1], radius: radius, joinSegments: joinSegments, prevDir: &prevDir, into: &vertices)
        } else {
            for point in points.dropFirst() {
                appendSegment(from: prevPoint, to: point, radius: radius, joinSegments: joinSegments, prevDir: &prevDir, into: &vertices)
                prevPoint = point
            }
        }
        appendDisc(at: points[points.count - 1], radius: radius, segments: capSegments, into: &vertices)
        return vertices
    }

    static func chiselTriangles(points: [CGPoint], width: CGFloat, smooth: Bool = true) -> [SIMD2<Float>] {
        guard let first = points.first else { return [] }
        let nib = ChiselNib(width: width)
        var vertices: [SIMD2<Float>] = []
        vertices.reserveCapacity(points.count * (smooth ? 18 : 8))
        var lastSupport: ChiselSupport?
        if smooth {
            var anchor = first
            var previous = first
            for point in points.dropFirst() {
                let midpoint = CGPoint(x: (previous.x + point.x) * 0.5, y: (previous.y + point.y) * 0.5)
                let midChord = CGPoint(x: (anchor.x + midpoint.x) * 0.5, y: (anchor.y + midpoint.y) * 0.5)
                let deviation = hypot(previous.x - midChord.x, previous.y - midChord.y)
                let length = hypot(midpoint.x - anchor.x, midpoint.y - anchor.y)
                let steps = min(max(1, Int(ceil(max(deviation * 0.9, length / 14)))), 5)
                var prev = anchor
                for step in 1...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let mt = 1 - t
                    let pt = CGPoint(
                        x: mt * mt * anchor.x + 2 * mt * t * previous.x + t * t * midpoint.x,
                        y: mt * mt * anchor.y + 2 * mt * t * previous.y + t * t * midpoint.y
                    )
                    nib.appendQuadTriangles(from: prev, to: pt, lastSupport: &lastSupport, to: &vertices)
                    prev = pt
                }
                anchor = midpoint
                previous = point
            }
            let last = points[points.count - 1]
            if points.count > 1, anchor != last {
                nib.appendQuadTriangles(from: anchor, to: last, lastSupport: &lastSupport, to: &vertices)
            }
            nib.appendCapTriangles(at: last, to: &vertices)
        } else {
            var prev = first
            for point in points.dropFirst() {
                nib.appendQuadTriangles(from: prev, to: point, lastSupport: &lastSupport, to: &vertices)
                prev = point
            }
            nib.appendCapTriangles(at: points[points.count - 1], to: &vertices)
        }
        return vertices
    }
}

nonisolated final class InkStroke: @unchecked Sendable {
    nonisolated static let defaultWidth: CGFloat = 1.8
    static let widthPresets: [CGFloat] = [1.8, 3.2, 9.0]
    nonisolated static let defaultHighlighterWidth: CGFloat = 20
    static let highlighterWidthPresets: [CGFloat] = [14, 20, 28]
    let id: UUID
    let points: [CGPoint]
    let color: InkColor
    let width: CGFloat
    let highlighterColor: HighlighterColor?
    let smooth: Bool
    let verticalWriting: Bool
    let workbookPart: Int?
    let path: CGPath
    let clippedHighlighterPath: CGPath?
    private let mediumPath: CGPath
    private let coarsePath: CGPath
    private let mediumPoints: [CGPoint]?
    private let coarsePoints: [CGPoint]?
    let bounds: CGRect
    private var erasedCenterline: [CGPoint]?
    private var eraserTarget: (radius: CGFloat, path: CGPath)?

    var isHighlighter: Bool { highlighterColor != nil }
    var isHandwriting: Bool { smooth && !isHighlighter }

    init(draft: StrokeDraft, id: UUID = UUID(), verticalWriting: Bool = false, highlighterOutline: CGPath? = nil,
         legacyEraseSweeps: [HighlighterEraseSweep] = [], workbookPart: Int? = nil) {
        self.id = id
        self.workbookPart = workbookPart
        let pts = draft.points
        points = pts
        color = draft.color
        width = draft.width
        highlighterColor = draft.highlighterColor
        smooth = draft.smooth
        self.verticalWriting = verticalWriting
        let fullPath = draft.completedPath()
        path = fullPath
        let sweeps = draft.isHighlighter ? legacyEraseSweeps.filter(\.isValid) : []
        if let highlighterOutline, draft.isHighlighter {
            clippedHighlighterPath = highlighterOutline
        } else if !sweeps.isEmpty {
            clippedHighlighterPath = sweeps.reduce(fullPath) { $0.subtracting($1.path) }
        } else {
            clippedHighlighterPath = nil
        }
        if let hlColor = draft.highlighterColor {
            if pts.count > 10 {
                let simplified = Self.simplifyPoints(pts, tolerance: 2.5)
                if simplified.count < pts.count {
                    let coarseDraft = StrokeDraft(at: simplified[0], color: draft.color, width: draft.width, highlighterColor: hlColor)
                    if draft.smooth {
                        for point in simplified.dropFirst() {
                            coarseDraft.append(point)
                        }
                    } else {
                        coarseDraft.applyGeometricPoints(simplified)
                    }
                    let cp = coarseDraft.completedPath()
                    mediumPath = fullPath
                    coarsePath = cp
                    mediumPoints = nil
                    coarsePoints = simplified
                } else {
                    mediumPath = fullPath
                    coarsePath = fullPath
                    mediumPoints = nil
                    coarsePoints = nil
                }
            } else {
                mediumPath = fullPath
                coarsePath = fullPath
                mediumPoints = nil
                coarsePoints = nil
            }
        } else if pts.count > 8 {
            let medPts = Self.simplifyPoints(pts, tolerance: 0.9)
            let med = medPts.count < pts.count ? Self.makePenPath(from: medPts, smooth: draft.smooth) : fullPath
            mediumPath = med
            mediumPoints = medPts.count < pts.count ? medPts : nil
            if pts.count > 16 {
                let coarsePts = Self.simplifyPoints(medPts, tolerance: 3.0)
                coarsePath = coarsePts.count < medPts.count ? Self.makePenPath(from: coarsePts, smooth: false) : med
                coarsePoints = coarsePts.count < medPts.count ? coarsePts : mediumPoints
            } else {
                coarsePath = med
                coarsePoints = mediumPoints
            }
        } else {
            mediumPath = fullPath
            coarsePath = fullPath
            mediumPoints = nil
            coarsePoints = nil
        }
        let inset: CGFloat = draft.isHighlighter ? -1 : -width / 2
        let inkBounds = (clippedHighlighterPath ?? fullPath).boundingBoxOfPath
        bounds = inkBounds.isNull ? inkBounds : inkBounds.insetBy(dx: inset, dy: inset)
    }

    private init(highlighter: InkStroke, visiblePath: CGPath, id: UUID) {
        self.id = id
        self.workbookPart = highlighter.workbookPart
        let inkBounds = visiblePath.boundingBoxOfPath
        points = [CGPoint(x: inkBounds.midX, y: inkBounds.midY)]
        color = highlighter.color
        width = highlighter.width
        highlighterColor = highlighter.highlighterColor
        smooth = false
        verticalWriting = false
        path = visiblePath
        clippedHighlighterPath = visiblePath
        mediumPath = visiblePath
        coarsePath = visiblePath
        mediumPoints = nil
        coarsePoints = nil
        bounds = inkBounds.insetBy(dx: -1, dy: -1)
    }

    private func highlighterPieces(in remaining: CGPath) -> [InkStroke] {
        remaining.componentsSeparated().filter { !$0.isEmpty && !$0.boundingBoxOfPath.isEmpty }
            .enumerated().map { index, piece in
                InkStroke(highlighter: self, visiblePath: piece, id: index == 0 ? id : UUID())
            }
    }

    func separatingLegacyHighlighterPieces() -> [InkStroke] {
        guard let clippedHighlighterPath else { return [self] }
        return highlighterPieces(in: clippedHighlighterPath)
    }

    func metalVertices(forZoom zoom: CGFloat) -> [SIMD2<Float>] {
        if let clippedHighlighterPath {
            return StrokeTessellator.fillTriangles(for: clippedHighlighterPath)
        }
        if isHighlighter {
            let pts = zoom >= 0.35 ? points : (coarsePoints ?? points)
            return StrokeTessellator.chiselTriangles(points: pts, width: width, smooth: smooth)
        }
        if zoom >= 0.42 {
            return StrokeTessellator.penTriangles(points: points, width: width, smooth: smooth, capSegments: 16)
        }
        if zoom >= 0.16 {
            return StrokeTessellator.penTriangles(points: mediumPoints ?? points, width: width, smooth: smooth, capSegments: 6)
        }
        return StrokeTessellator.penTriangles(points: coarsePoints ?? points, width: width, smooth: false, capSegments: 4)
    }

    func metalLODLevel(forZoom zoom: CGFloat) -> Int {
        if clippedHighlighterPath != nil { return 0 }
        if isHighlighter {
            return zoom >= 0.35 ? 0 : 2
        }
        if zoom >= 0.42 { return 0 }
        if zoom >= 0.16 { return 1 }
        return 2
    }

    func path(forZoom zoom: CGFloat) -> CGPath {
        if let clippedHighlighterPath { return clippedHighlighterPath }
        if isHighlighter {
            return zoom >= 0.35 ? path : coarsePath
        }
        if zoom >= 0.42 { return path }
        if zoom >= 0.16 { return mediumPath }
        return coarsePath
    }

    private static func makePenPath(from pts: [CGPoint], smooth: Bool) -> CGPath {
        let result = CGMutablePath()
        guard let first = pts.first else { return result }
        result.move(to: first)
        if smooth {
            var previous = first
            for point in pts.dropFirst() {
                let midpoint = CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2)
                result.addQuadCurve(to: midpoint, control: previous)
                previous = point
            }
        } else {
            for point in pts.dropFirst() {
                result.addLine(to: point)
            }
        }
        let last = pts[pts.count - 1]
        let end = pts.count > 1 ? last : CGPoint(x: last.x + 0.01, y: last.y)
        result.addLine(to: end)
        return result
    }

    private static func simplifyPoints(_ pts: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
        let count = pts.count
        guard count > 2 else { return pts }
        let tolSq = tolerance * tolerance
        var keep = [Bool](repeating: false, count: count)
        keep[0] = true
        keep[count - 1] = true

        var stack: [(Int, Int)] = [(0, count - 1)]
        stack.reserveCapacity(32)
        while let (start, end) = stack.popLast() {
            guard end - start > 1 else { continue }
            let a = pts[start]
            let b = pts[end]
            let abx = b.x - a.x
            let aby = b.y - a.y
            let lenSq = abx * abx + aby * aby

            var maxDistSq: CGFloat = -1
            var splitIndex = start
            for index in (start + 1)..<end {
                let p = pts[index]
                let distSq: CGFloat
                if lenSq == 0 {
                    let dx = p.x - a.x
                    let dy = p.y - a.y
                    distSq = dx * dx + dy * dy
                } else {
                    let cross = abx * (a.y - p.y) - (a.x - p.x) * aby
                    distSq = (cross * cross) / lenSq
                }
                if distSq > maxDistSq {
                    maxDistSq = distSq
                    splitIndex = index
                }
            }
            if maxDistSq > tolSq {
                keep[splitIndex] = true
                stack.append((start, splitIndex))
                stack.append((splitIndex, end))
            }
        }

        var simplified: [CGPoint] = []
        simplified.reserveCapacity(count / 2)
        for index in 0..<count where keep[index] {
            simplified.append(pts[index])
        }
        return simplified
    }

    convenience init?(
        points: [CGPoint],
        color: InkColor,
        width: CGFloat,
        highlighterColor: HighlighterColor? = nil,
        smooth: Bool = true,
        id: UUID = UUID(),
        verticalWriting: Bool = false,
        highlighterOutline: CGPath? = nil,
        legacyEraseSweeps: [HighlighterEraseSweep] = [],
        workbookPart: Int? = nil
    ) {
        guard let first = points.first else { return nil }
        let draft = StrokeDraft(at: first, color: color, width: width, highlighterColor: highlighterColor)
        if smooth {
            for point in points.dropFirst() {
                draft.append(point)
            }
        } else {
            draft.applyGeometricPoints(points)
        }
        self.init(draft: draft, id: id, verticalWriting: verticalWriting, highlighterOutline: highlighterOutline, legacyEraseSweeps: legacyEraseSweeps, workbookPart: workbookPart)
    }

    convenience init?(encoded: EncodedStroke, translation: CGPoint = .zero) {
        let sweeps = encoded.highlighterEraseSweeps ?? []
        func translated(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x + translation.x, y: point.y + translation.y)
        }
        var offset = CGAffineTransform(translationX: translation.x, y: translation.y)
        let outline = encoded.highlighterOutline?.path
        self.init(
            points: translation == .zero ? encoded.points : encoded.points.map(translated),
            color: encoded.color,
            width: encoded.width,
            highlighterColor: encoded.highlighterColor,
            smooth: encoded.smooth ?? true,
            verticalWriting: encoded.verticalWriting ?? false,
            highlighterOutline: translation == .zero ? outline : outline?.copy(using: &offset),
            legacyEraseSweeps: translation == .zero ? sweeps : sweeps.map {
                HighlighterEraseSweep(start: translated($0.start), end: translated($0.end), radius: $0.radius)
            },
            workbookPart: encoded.workbookPart
        )
    }

    var encoded: EncodedStroke {
        EncodedStroke(
            points: points, color: color, width: width, highlighterColor: highlighterColor,
            smooth: smooth ? nil : false,
            verticalWriting: verticalWriting ? true : nil,
            highlighterOutline: clippedHighlighterPath.map { HighlighterOutline(path: $0) },
            workbookPart: workbookPart
        )
    }

    func transformed(translation: CGPoint = .zero, scale: CGFloat = 1, anchor: CGPoint = .zero, newID: UUID? = nil) -> InkStroke {
        let maxWidth: CGFloat = isHighlighter ? 120 : 40
        let newWidth = scale == 1 ? width : min(max(width * scale, 0.8), maxWidth)
        func transform(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: anchor.x + (point.x - anchor.x) * scale + translation.x,
                y: anchor.y + (point.y - anchor.y) * scale + translation.y
            )
        }
        var outlineTransform = CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: anchor.x * (1 - scale) + translation.x,
            ty: anchor.y * (1 - scale) + translation.y
        )
        return InkStroke(
            points: points.map(transform),
            color: color,
            width: newWidth,
            highlighterColor: highlighterColor,
            smooth: smooth,
            id: newID ?? id,
            verticalWriting: verticalWriting,
            highlighterOutline: clippedHighlighterPath?.copy(using: &outlineTransform),
            workbookPart: workbookPart
        ) ?? self
    }

    func rotatedQuarterTurnsClockwise(_ turns: Int = 1, anchor: CGPoint) -> InkStroke {
        let normalized = ((turns % 4) + 4) % 4
        guard normalized != 0 else { return self }
        func rotate(_ point: CGPoint) -> CGPoint {
            let dx = point.x - anchor.x
            let dy = point.y - anchor.y
            switch normalized {
            case 1: return CGPoint(x: anchor.x - dy, y: anchor.y + dx)
            case 2: return CGPoint(x: anchor.x - dx, y: anchor.y - dy)
            default: return CGPoint(x: anchor.x + dy, y: anchor.y - dx)
            }
        }
        let origin = rotate(.zero)
        let xAxis = rotate(CGPoint(x: 1, y: 0))
        let yAxis = rotate(CGPoint(x: 0, y: 1))
        var outlineTransform = CGAffineTransform(a: xAxis.x - origin.x, b: xAxis.y - origin.y,
                                                 c: yAxis.x - origin.x, d: yAxis.y - origin.y,
                                                 tx: origin.x, ty: origin.y)
        return InkStroke(
            points: points.map(rotate),
            color: color,
            width: width,
            highlighterColor: highlighterColor,
            smooth: smooth,
            id: id,
            verticalWriting: isHandwriting && (normalized.isMultiple(of: 2) ? verticalWriting : !verticalWriting),
            highlighterOutline: clippedHighlighterPath?.copy(using: &outlineTransform),
            workbookPart: workbookPart
        ) ?? self
    }

    func recolored(_ newColor: InkColor) -> InkStroke {
        guard !isHighlighter, newColor != color else { return self }
        return InkStroke(points: points, color: newColor, width: width, highlighterColor: nil, smooth: smooth, id: id, verticalWriting: verticalWriting, workbookPart: workbookPart) ?? self
    }

    func assigningWorkbookPart(_ part: Int?) -> InkStroke {
        guard workbookPart != part else { return self }
        return InkStroke(points: points, color: color, width: width, highlighterColor: highlighterColor, smooth: smooth, id: id, verticalWriting: verticalWriting, highlighterOutline: clippedHighlighterPath, legacyEraseSweeps: [], workbookPart: part) ?? self
    }

    func removingInk(from start: CGPoint, to end: CGPoint, radius: CGFloat) -> [InkStroke]? {
        if isHighlighter {
            let sweep = HighlighterEraseSweep(start: start, end: end, radius: radius)
            let ink = clippedHighlighterPath ?? path
            let capsule = sweep.path
            guard ink.intersects(capsule) else { return nil }
            return highlighterPieces(in: ink.subtracting(capsule))
        }

        // Pencil strokes retain the sections of their centerline outside the sweep.
        let clearance = radius + width / 2
        let sweep = StrokeEraserSweep(start: start, end: end, radius: clearance)
        let centerline = precisionCenterline()
        guard let first = centerline.first else { return nil }
        if centerline.count == 1 {
            return sweep.erasedInterval(from: first, to: first) == nil ? nil : []
        }

        var current: [CGPoint] = [first]
        var retained: [[CGPoint]] = []
        var didCut = false
        for (a, b) in zip(centerline, centerline.dropFirst()) {
            guard let cut = sweep.erasedInterval(from: a, to: b) else {
                if current.last != a { current.append(a) }
                current.append(b)
                continue
            }
            didCut = true
            func point(at t: CGFloat) -> CGPoint {
                CGPoint(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y))
            }
            if cut.lowerBound > 0 {
                if current.last != a { current.append(a) }
                current.append(point(at: cut.lowerBound))
            }
            if current.count > 1 { retained.append(current) }
            current = cut.upperBound < 1 ? [point(at: cut.upperBound), b] : []
        }
        guard didCut else { return nil }
        if current.count > 1 { retained.append(current) }
        return retained.compactMap {
            InkStroke(points: $0, color: color, width: width, highlighterColor: highlighterColor, smooth: false, workbookPart: workbookPart)
        }
    }

    private func precisionCenterline() -> [CGPoint] {
        if let erasedCenterline { return erasedCenterline }
        guard smooth, let first = points.first, points.count > 2 else { return points }
        var vertices = [first]
        var start = first
        for (control, next) in zip(points, points.dropFirst()) {
            let end = CGPoint(x: (control.x + next.x) / 2, y: (control.y + next.y) / 2)
            let curvature = hypot(start.x + end.x - 2 * control.x, start.y + end.y - 2 * control.y)
            let steps = max(1, Int(ceil(sqrt(curvature))))
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let a = (1 - t) * (1 - t)
                let b = 2 * (1 - t) * t
                vertices.append(CGPoint(x: a * start.x + b * control.x + t * t * end.x,
                                        y: a * start.y + b * control.y + t * t * end.y))
            }
            start = end
        }
        if let last = points.last { vertices.append(last) }
        erasedCenterline = vertices
        return vertices
    }

    func intersectsEraser(from start: CGPoint, to end: CGPoint, radius: CGFloat) -> Bool {
        let sweep = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        ).insetBy(dx: -radius, dy: -radius)
        guard bounds.intersects(sweep) else { return false }

        if let clippedHighlighterPath {
            return clippedHighlighterPath.intersects(HighlighterEraseSweep(start: start, end: end, radius: radius).path)
        }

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

private nonisolated struct StrokeEraserSweep {
    let origin: CGPoint
    let axis: CGPoint
    let length: CGFloat
    let radius: CGFloat
    let bounds: CGRect

    init(start: CGPoint, end: CGPoint, radius: CGFloat) {
        origin = start
        length = hypot(end.x - start.x, end.y - start.y)
        axis = length > 0 ? CGPoint(x: (end.x - start.x) / length, y: (end.y - start.y) / length) : CGPoint(x: 1, y: 0)
        self.radius = radius
        bounds = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y)
        ).insetBy(dx: -radius, dy: -radius)
    }

    func erasedInterval(from start: CGPoint, to end: CGPoint) -> ClosedRange<CGFloat>? {
        let segmentBounds = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y),
            width: abs(end.x - start.x), height: abs(end.y - start.y)
        )
        guard bounds.intersects(segmentBounds) else { return nil }
        func local(_ point: CGPoint) -> CGPoint {
            let x = point.x - origin.x
            let y = point.y - origin.y
            return CGPoint(x: x * axis.x + y * axis.y, y: y * axis.x - x * axis.y)
        }
        let a = local(start)
        let b = local(end)
        let dx = b.x - a.x
        let dy = b.y - a.y
        let segmentLengthSquared = dx * dx + dy * dy
        var lower: CGFloat = 1
        var upper: CGFloat = 0
        func include(_ start: CGFloat, _ end: CGFloat) {
            let first = max(0, start)
            let last = min(1, end)
            if first <= last {
                lower = min(lower, first)
                upper = max(upper, last)
            }
        }

        // The swept circle is a rectangle with a circle at each end.
        func strip(_ position: CGFloat, _ delta: CGFloat, min start: CGFloat, max end: CGFloat) -> ClosedRange<CGFloat>? {
            if delta == 0 {
                return position >= start && position <= end ? 0...1 : nil
            }
            let a = (start - position) / delta
            let b = (end - position) / delta
            return min(a, b)...max(a, b)
        }
        if length > 0,
           let x = strip(a.x, dx, min: 0, max: length),
           let y = strip(a.y, dy, min: -radius, max: radius) {
            include(max(x.lowerBound, y.lowerBound), min(x.upperBound, y.upperBound))
        }
        func includeCircle(centerX: CGFloat) {
            let x = a.x - centerX
            let y = a.y
            if segmentLengthSquared == 0 {
                if x * x + y * y <= radius * radius { include(0, 1) }
                return
            }
            let mid = -(x * dx + y * dy) / segmentLengthSquared
            let cross = x * dy - y * dx
            let remainder = radius * radius - cross * cross / segmentLengthSquared
            if remainder >= 0 {
                let span = sqrt(remainder / segmentLengthSquared)
                include(mid - span, mid + span)
            }
        }
        includeCircle(centerX: 0)
        if length > 0 { includeCircle(centerX: length) }
        return lower < upper ? lower...upper : nil
    }
}

final class CanvasPDFPage: Identifiable {
    final class MaskStorage {
        let pngData: Data
        let originalColor: Bool
        lazy var mask: CGImage? = PDFImporter.decodeInkMask(from: pngData)

        init(pngData: Data, originalColor: Bool = false) {
            self.pngData = pngData
            self.originalColor = originalColor
        }
    }

    let id: UUID
    let documentID: UUID
    let frame: CGRect
    let rotation: Int
    let isCutout: Bool
    let color: InkColor
    let storage: MaskStorage
    let sourceDocumentID: UUID?
    let sourcePageIndex: Int?
    let cleanupProfile: PDFCleanupProfile?
    let erasedPolygons: [[CGPoint]]
    let erasedCutouts: [PDFErasedCutout]
    let erasedInkRegions: [CGRect]
    let sourceUVRect: CGRect?
    let workbookPart: Int?

    var pngData: Data { storage.pngData }
    var originalColor: Bool { storage.originalColor }
    var rendersAsInkOnly: Bool { isCutout || workbookPart != nil }
    var colorImage: CGImage? { originalColor ? CGImageSourceCreateWithData(pngData as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) } : nil }
    var inkMask: CGImage? { storage.mask }

    init(
        id: UUID = UUID(),
        documentID: UUID = UUID(),
        frame: CGRect,
        rotation: Int = 0,
        isCutout: Bool = false,
        color: InkColor = .adaptive,
        pngData: Data,
        originalColor: Bool = false,
        sourceDocumentID: UUID? = nil,
        sourcePageIndex: Int? = nil,
        cleanupProfile: PDFCleanupProfile? = nil,
        erasedPolygons: [[CGPoint]] = [],
        erasedCutouts: [PDFErasedCutout] = [],
        erasedInkRegions: [CGRect] = [],
        sourceUVRect: CGRect? = nil,
        workbookPart: Int? = nil
    ) {
        self.id = id
        self.documentID = documentID
        self.frame = frame
        self.rotation = ((rotation % 4) + 4) % 4
        self.isCutout = isCutout
        self.color = color
        self.storage = MaskStorage(pngData: pngData, originalColor: originalColor)
        self.sourceDocumentID = sourceDocumentID
        self.sourcePageIndex = sourcePageIndex
        self.cleanupProfile = cleanupProfile
        self.erasedPolygons = erasedPolygons
        self.erasedCutouts = erasedCutouts
        self.erasedInkRegions = erasedInkRegions
        self.sourceUVRect = sourceUVRect
        self.workbookPart = workbookPart
    }

    init(
        id: UUID,
        documentID: UUID,
        frame: CGRect,
        rotation: Int = 0,
        isCutout: Bool = false,
        color: InkColor = .adaptive,
        storage: MaskStorage,
        sourceDocumentID: UUID? = nil,
        sourcePageIndex: Int? = nil,
        cleanupProfile: PDFCleanupProfile? = nil,
        erasedPolygons: [[CGPoint]] = [],
        erasedCutouts: [PDFErasedCutout] = [],
        erasedInkRegions: [CGRect] = [],
        sourceUVRect: CGRect? = nil,
        workbookPart: Int? = nil
    ) {
        self.id = id
        self.documentID = documentID
        self.frame = frame
        self.rotation = ((rotation % 4) + 4) % 4
        self.isCutout = isCutout
        self.color = color
        self.storage = storage
        self.sourceDocumentID = sourceDocumentID
        self.sourcePageIndex = sourcePageIndex
        self.workbookPart = workbookPart
        self.cleanupProfile = cleanupProfile
        self.erasedPolygons = erasedPolygons
        self.erasedCutouts = erasedCutouts
        self.erasedInkRegions = erasedInkRegions
        self.sourceUVRect = sourceUVRect
    }

    func recolored(_ color: InkColor) -> CanvasPDFPage {
        CanvasPDFPage(
            id: id,
            documentID: documentID,
            frame: frame,
            rotation: rotation,
            isCutout: isCutout,
            color: color,
            storage: storage,
            sourceDocumentID: sourceDocumentID,
            sourcePageIndex: sourcePageIndex,
            cleanupProfile: cleanupProfile,
            erasedPolygons: erasedPolygons,
            erasedCutouts: erasedCutouts,
            erasedInkRegions: erasedInkRegions,
            sourceUVRect: sourceUVRect,
            workbookPart: workbookPart
        )
    }

    func assigningWorkbookPart(_ part: Int?) -> CanvasPDFPage {
        guard workbookPart != part else { return self }
        return CanvasPDFPage(
            id: id,
            documentID: documentID,
            frame: frame,
            rotation: rotation,
            isCutout: isCutout,
            color: color,
            storage: storage,
            sourceDocumentID: sourceDocumentID,
            sourcePageIndex: sourcePageIndex,
            cleanupProfile: cleanupProfile,
            erasedPolygons: erasedPolygons,
            erasedCutouts: erasedCutouts,
            erasedInkRegions: erasedInkRegions,
            sourceUVRect: sourceUVRect,
            workbookPart: part
        )
    }

    func transformed(
        translation: CGPoint = .zero,
        scale: CGFloat = 1,
        anchor: CGPoint = .zero,
        quarterTurnsClockwise: Int = 0,
        newID: UUID? = nil,
        newDocumentID: UUID? = nil
    ) -> CanvasPDFPage {
        var transformedFrame = CGRect(
            x: anchor.x + (frame.minX - anchor.x) * scale + translation.x,
            y: anchor.y + (frame.minY - anchor.y) * scale + translation.y,
            width: isCutout ? frame.width * scale : max(frame.width * scale, 4),
            height: isCutout ? frame.height * scale : max(frame.height * scale, 4)
        ).standardized
        let extraTurns = ((quarterTurnsClockwise % 4) + 4) % 4
        if extraTurns != 0 {
            let dx = transformedFrame.midX - anchor.x
            let dy = transformedFrame.midY - anchor.y
            let rotatedCenter: CGPoint
            switch extraTurns {
            case 1: rotatedCenter = CGPoint(x: anchor.x - dy, y: anchor.y + dx)
            case 2: rotatedCenter = CGPoint(x: anchor.x - dx, y: anchor.y - dy)
            default: rotatedCenter = CGPoint(x: anchor.x + dy, y: anchor.y - dx)
            }
            let newSize = extraTurns.isMultiple(of: 2)
                ? transformedFrame.size
                : CGSize(width: transformedFrame.height, height: transformedFrame.width)
            transformedFrame = CGRect(
                x: rotatedCenter.x - newSize.width / 2,
                y: rotatedCenter.y - newSize.height / 2,
                width: newSize.width,
                height: newSize.height
            )
        }
        return CanvasPDFPage(
            id: newID ?? id,
            documentID: newDocumentID ?? documentID,
            frame: transformedFrame,
            rotation: (rotation + extraTurns) % 4,
            isCutout: isCutout,
            color: color,
            storage: storage,
            sourceDocumentID: sourceDocumentID,
            sourcePageIndex: sourcePageIndex,
            cleanupProfile: cleanupProfile,
            erasedPolygons: erasedPolygons,
            erasedCutouts: erasedCutouts,
            erasedInkRegions: erasedInkRegions,
            sourceUVRect: sourceUVRect,
            workbookPart: workbookPart
        )
    }
}

@Observable
final class CanvasSession {
    enum DirtyRegion: Equatable {
        case none
        case rect(CGRect)
        case all
    }

    private enum Edit {
        case insert(strokes: [InkStroke], pages: [CanvasPDFPage])
        case erase(strokes: [(index: Int, stroke: InkStroke)], pages: [(index: Int, page: CanvasPDFPage)])
        case replace(strokes: [(index: Int, before: InkStroke, after: InkStroke)], pages: [(index: Int, before: CanvasPDFPage, after: CanvasPDFPage)])
        case splitStrokes([(index: Int, original: InkStroke, fragments: [InkStroke])])
        case group([Edit])

        var dirtyBounds: CGRect {
            var bounds = CGRect.null
            switch self {
            case .insert(let insertedStrokes, let insertedPages):
                for s in insertedStrokes { bounds = bounds.union(s.bounds) }
                for p in insertedPages { bounds = bounds.union(p.frame) }
            case .erase(let removedStrokes, let removedPages):
                for item in removedStrokes { bounds = bounds.union(item.stroke.bounds) }
                for item in removedPages { bounds = bounds.union(item.page.frame) }
            case .replace(let changedStrokes, let changedPages):
                for item in changedStrokes {
                    bounds = bounds.union(item.before.bounds).union(item.after.bounds)
                }
                for item in changedPages {
                    bounds = bounds.union(item.before.frame).union(item.after.frame)
                }
            case .splitStrokes(let changes):
                for change in changes {
                    bounds = bounds.union(change.original.bounds)
                    for fragment in change.fragments { bounds = bounds.union(fragment.bounds) }
                }
            case .group(let edits):
                for sub in edits {
                    let subBounds = sub.dirtyBounds
                    if !subBounds.isNull { bounds = bounds.union(subBounds) }
                }
            }
            return bounds
        }
    }

    private(set) var strokes: [InkStroke]
    private(set) var pdfPages: [CanvasPDFPage]
    private(set) var pdfDocuments: [UUID: Data]
    private(set) var revision = 0
    private var past: [Edit] = []
    private var future: [Edit] = []
    private var cachedInkBounds: CGRect?
    private var cachedContentBounds: CGRect?
    private var changeLog: [(revision: Int, rect: CGRect?)] = []
    @ObservationIgnored var viewport: CanvasViewport
    @ObservationIgnored private var committedViewport: CanvasViewport
    @ObservationIgnored var didEdit: (() -> Void)?
    @ObservationIgnored var activeWorkbookPart: Int?
    @ObservationIgnored var activeWorkbookHeaderBottomY: CGFloat?

    init(snapshot: DrawingSnapshot = DrawingSnapshot()) {
        viewport = snapshot.viewport
        committedViewport = snapshot.viewport
        strokes = Self.makeStrokes(from: snapshot)
        pdfPages = Self.makePDFPages(from: snapshot)
        pdfDocuments = Dictionary(uniqueKeysWithValues: snapshot.pdfDocuments.map { ($0.id, $0.pdfData) })
    }

    private static func makePDFPages(from snapshot: DrawingSnapshot) -> [CanvasPDFPage] {
        snapshot.pdfPages.map {
            let docID = $0.documentID ?? $0.id
            return CanvasPDFPage(
                id: $0.id,
                documentID: docID,
                frame: $0.frame,
                rotation: $0.rotation ?? 0,
                isCutout: $0.isCutout ?? false,
                color: $0.color ?? .adaptive,
                pngData: $0.pngData,
                originalColor: $0.originalColor ?? false,
                sourceDocumentID: $0.sourceDocumentID,
                sourcePageIndex: $0.sourcePageIndex,
                cleanupProfile: $0.cleanupProfile,
                erasedPolygons: $0.erasedPolygons ?? [],
                erasedCutouts: $0.erasedCutouts ?? [],
                erasedInkRegions: $0.erasedInkRegions ?? [],
                sourceUVRect: $0.sourceUVRect,
                workbookPart: $0.workbookPart
            )
        }
    }

    private static func makeStrokes(from snapshot: DrawingSnapshot) -> [InkStroke] {
        snapshot.strokes.flatMap { encoded -> [InkStroke] in
            guard let stroke = InkStroke(encoded: encoded), !stroke.bounds.isNull else { return [] }
            if encoded.highlighterOutline == nil, encoded.highlighterEraseSweeps != nil {
                return stroke.separatingLegacyHighlighterPieces()
            }
            return [stroke]
        }
    }

    var snapshot: DrawingSnapshot {
        let activeSourceIDs = Set(pdfPages.compactMap { page in
            page.sourcePageIndex != nil ? (page.sourceDocumentID ?? page.documentID) : nil
        })
        let encodedDocs = activeSourceIDs.compactMap { id in
            pdfDocuments[id].map { EncodedPDFDocument(id: id, pdfData: $0) }
        }
        return DrawingSnapshot(
            strokes: strokes.map(\.encoded),
            pdfPages: pdfPages.map {
                EncodedPDFPage(
                    id: $0.id,
                    documentID: $0.documentID,
                    frame: $0.frame,
                    rotation: $0.rotation == 0 ? nil : $0.rotation,
                    isCutout: $0.isCutout ? true : nil,
                    color: $0.color == .adaptive ? nil : $0.color,
                    pngData: $0.pngData,
                    sourceDocumentID: $0.sourceDocumentID,
                    sourcePageIndex: $0.sourcePageIndex,
                    cleanupProfile: $0.cleanupProfile,
                    erasedPolygons: $0.erasedPolygons.isEmpty ? nil : $0.erasedPolygons,
                    erasedCutouts: $0.erasedCutouts.isEmpty ? nil : $0.erasedCutouts,
                    erasedInkRegions: $0.erasedInkRegions.isEmpty ? nil : $0.erasedInkRegions,
                    sourceUVRect: $0.sourceUVRect,
                    originalColor: $0.originalColor ? true : nil,
                    workbookPart: $0.workbookPart
                )
            },
            pdfDocuments: encodedDocs,
            viewport: viewport
        )
    }

    func isStrokeVisible(_ stroke: InkStroke) -> Bool {
        guard let part = stroke.workbookPart, part >= 0 else { return true }
        guard let active = activeWorkbookPart else { return true }
        return part == active
    }

    func isPageVisible(_ page: CanvasPDFPage) -> Bool {
        guard let part = page.workbookPart, part >= 0 else { return true }
        guard let active = activeWorkbookPart else { return true }
        return part == active
    }

    func workbookPart(forContentAtY y: CGFloat) -> Int? {
        guard let active = activeWorkbookPart else { return nil }
        if let headerBottomY = activeWorkbookHeaderBottomY, y < headerBottomY { return nil }
        return active
    }

    func setWorkbookContext(part: Int?, headerBottomY: CGFloat?) {
        let partChanged = activeWorkbookPart != part
        activeWorkbookPart = part
        activeWorkbookHeaderBottomY = headerBottomY
        if partChanged {
            recordChange(dirtyRect: nil)
        }
    }

    var inkBounds: CGRect {
        if let cachedInkBounds {
            return cachedInkBounds
        }
        let result = strokes.filter(isStrokeVisible).reduce(CGRect.null) { $0.union($1.bounds) }
        cachedInkBounds = result
        return result
    }

    var contentBounds: CGRect {
        if let cachedContentBounds {
            return cachedContentBounds
        }
        let result = pdfPages.filter(isPageVisible).reduce(inkBounds) { $0.union($1.frame) }
        cachedContentBounds = result
        return result
    }

    func dirtyRegion(since previousRevision: Int) -> DirtyRegion {
        if previousRevision == revision { return .none }
        guard let earliest = changeLog.first, previousRevision >= earliest.revision - 1 else {
            return .all
        }
        var combined = CGRect.null
        for entry in changeLog where entry.revision > previousRevision {
            guard let rect = entry.rect else { return .all }
            if !rect.isNull {
                combined = combined.union(rect)
            }
        }
        return combined.isNull ? .none : .rect(combined)
    }

    private func recordChange(dirtyRect: CGRect?) {
        cachedInkBounds = nil
        cachedContentBounds = nil
        revision += 1
        changeLog.append((revision, dirtyRect))
        if changeLog.count > 32 {
            changeLog.removeFirst(changeLog.count - 32)
        }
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
        pdfDocuments = Dictionary(uniqueKeysWithValues: snapshot.pdfDocuments.map { ($0.id, $0.pdfData) })
        past.removeAll()
        future.removeAll()
        recordChange(dirtyRect: nil)
    }

    @discardableResult
    func importPDFPages(
        _ importedDocument: ImportedPDFDocument,
        visibleWorldRect: CGRect,
        anchorWorldPoint: CGPoint? = nil
    ) -> CGRect? {
        let imported = importedDocument.pages
        guard let firstImported = imported.first else { return nil }
        let pageGap: CGFloat = 28
        let anchorGap: CGFloat = 56
        let clearance: CGFloat = 28
        let maxPageWidth = imported.map(\.size.width).max() ?? firstImported.size.width
        let stackHeight = imported.reduce(CGFloat(0)) { $0 + $1.size.height }
            + pageGap * CGFloat(max(0, imported.count - 1))

        let origin = resolvePDFImportOrigin(
            firstPageSize: firstImported.size,
            stackSize: CGSize(width: maxPageWidth, height: stackHeight),
            pageGap: pageGap,
            anchorGap: anchorGap,
            clearance: clearance,
            visibleWorldRect: visibleWorldRect,
            anchorWorldPoint: anchorWorldPoint
        )

        let centerX = origin.x + maxPageWidth / 2
        var cursorY = origin.y
        let documentID = UUID()
        pdfDocuments[documentID] = importedDocument.pdfData

        var placed: [CanvasPDFPage] = []
        placed.reserveCapacity(imported.count)
        for page in imported {
            let frame = CGRect(
                x: centerX - page.size.width / 2,
                y: cursorY,
                width: page.size.width,
                height: page.size.height
            )
            placed.append(
                CanvasPDFPage(
                    documentID: documentID,
                    frame: frame,
                    pngData: page.pngData,
                    sourceDocumentID: documentID,
                    sourcePageIndex: page.pageIndex,
                    cleanupProfile: page.cleanupProfile
                )
            )
            for object in page.colorObjects {
                placed.append(
                    CanvasPDFPage(
                        documentID: documentID,
                        frame: CGRect(
                            x: frame.minX + object.frame.minX,
                            y: frame.minY + object.frame.minY,
                            width: object.frame.width,
                            height: object.frame.height
                        ),
                        isCutout: true,
                        pngData: object.pngData,
                        originalColor: true
                    )
                )
            }
            cursorY = frame.maxY + pageGap
        }
        apply(.insert(strokes: [], pages: placed))
        return placed.first?.frame
    }

    private func resolvePDFImportOrigin(
        firstPageSize: CGSize,
        stackSize: CGSize,
        pageGap: CGFloat,
        anchorGap: CGFloat,
        clearance: CGFloat,
        visibleWorldRect: CGRect,
        anchorWorldPoint: CGPoint?
    ) -> CGPoint {
        let existing = contentBounds
        let alignedTopY = existing.isNull
            ? (visibleWorldRect.minY + pageGap)
            : (pdfPages.first(where: { !$0.isCutout })?.frame.minY ?? existing.minY)
        let fallbackOrigin = existing.isNull
            ? CGPoint(x: visibleWorldRect.midX - stackSize.width / 2, y: alignedTopY)
            : CGPoint(x: existing.maxX + anchorGap, y: alignedTopY)

        guard let anchor = anchorWorldPoint,
              anchor.x.isFinite, anchor.y.isFinite else {
            return fallbackOrigin
        }

        let prefStackX = anchor.x - stackSize.width / 2
        let prefStackY = anchor.y - min(firstPageSize.height * 0.22, 140)
        if existing.isNull {
            return CGPoint(x: prefStackX, y: prefStackY)
        }

        let rawObstacles: [CGRect] = strokes.map { $0.bounds.insetBy(dx: -clearance, dy: -clearance) }
            + pdfPages.map { $0.frame.insetBy(dx: -clearance, dy: -clearance) }
        guard !rawObstacles.isEmpty else {
            return CGPoint(x: prefStackX, y: prefStackY)
        }

        // Build compact edge boxes from PDF pages + low-waste merged ink clusters
        // (we always test final collision against rawObstacles so concavities stay open).
        var edgeBoxes = pdfPages.map { $0.frame.insetBy(dx: -clearance, dy: -clearance) }
        for stroke in strokes {
            let box = stroke.bounds.insetBy(dx: -clearance, dy: -clearance)
            var mergedIntoCluster = false
            for i in 0..<edgeBoxes.count {
                let cur = edgeBoxes[i]
                guard cur.intersects(box) else { continue }
                let united = cur.union(box)
                let curArea = cur.width * cur.height
                let boxArea = box.width * box.height
                if united.width * united.height <= (curArea + boxArea) * 1.45 {
                    edgeBoxes[i] = united
                    mergedIntoCluster = true
                    break
                }
            }
            if !mergedIntoCluster {
                edgeBoxes.append(box)
            }
        }
        edgeBoxes.append(existing.insetBy(dx: -anchorGap, dy: -anchorGap))

        var rawXs: [CGFloat] = [
            prefStackX,
            anchor.x,
            anchor.x - stackSize.width,
            fallbackOrigin.x
        ]
        var rawYs: [CGFloat] = [
            prefStackY,
            anchor.y,
            anchor.y - firstPageSize.height,
            anchor.y - stackSize.height,
            alignedTopY
        ]
        for box in edgeBoxes {
            rawXs.append(box.maxX)
            rawXs.append(box.minX - stackSize.width)
            rawYs.append(box.maxY)
            rawYs.append(box.minY - stackSize.height)
        }

        func deduplicatedClosest(_ values: [CGFloat], target: CGFloat, limit: Int) -> [CGFloat] {
            let sortedByValue = values.filter(\.isFinite).sorted()
            var deduped: [CGFloat] = []
            for v in sortedByValue {
                if let last = deduped.last, abs(v - last) < 2.0 { continue }
                deduped.append(v)
            }
            deduped.sort { abs($0 - target) < abs($1 - target) }
            return Array(deduped.prefix(limit))
        }

        let xs = deduplicatedClosest(rawXs, target: prefStackX, limit: 72)
        let ys = deduplicatedClosest(rawYs, target: prefStackY, limit: 72)

        func isFree(_ rect: CGRect) -> Bool {
            for obstacle in rawObstacles where obstacle.intersects(rect) {
                return false
            }
            return true
        }

        var bestOrigin = fallbackOrigin
        var bestScore = CGFloat.greatestFiniteMagnitude
        let firstOffsetX = (stackSize.width - firstPageSize.width) * 0.5

        for x in xs {
            for y in ys {
                let candidate = CGRect(x: x, y: y, width: stackSize.width, height: stackSize.height)
                guard isFree(candidate) else { continue }
                let firstRect = CGRect(
                    x: x + firstOffsetX,
                    y: y,
                    width: firstPageSize.width,
                    height: firstPageSize.height
                )
                let dx = max(0, max(firstRect.minX - anchor.x, anchor.x - firstRect.maxX))
                let dy = max(0, max(firstRect.minY - anchor.y, anchor.y - firstRect.maxY))
                let dist = hypot(dx, dy)
                let prefTie = hypot(x - prefStackX, y - prefStackY) * 0.005
                let score = dist + prefTie
                if score < bestScore {
                    bestScore = score
                    bestOrigin = CGPoint(x: x, y: y)
                }
            }
        }

        return bestOrigin
    }

    func draw(_ stroke: InkStroke) {
        apply(.insert(strokes: [stroke], pages: []))
    }

    func insert(strokes newStrokes: [InkStroke] = [], pages newPages: [CanvasPDFPage] = [], pdfDocuments extraDocs: [UUID: Data] = [:]) {
        guard !newStrokes.isEmpty || !newPages.isEmpty else { return }
        for (id, data) in extraDocs where pdfDocuments[id] == nil {
            pdfDocuments[id] = data
        }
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

    func rotate(
        strokeIDs: Set<UUID> = [],
        pageIDs: Set<UUID> = [],
        quarterTurnsClockwise: Int = 1,
        anchor: CGPoint
    ) {
        let turns = ((quarterTurnsClockwise % 4) + 4) % 4
        guard turns != 0 else { return }
        let changedStrokes: [(index: Int, before: InkStroke, after: InkStroke)] = strokeIDs.isEmpty ? [] : strokes.enumerated().compactMap { index, stroke in
            guard strokeIDs.contains(stroke.id) else { return nil }
            return (index, stroke, stroke.rotatedQuarterTurnsClockwise(turns, anchor: anchor))
        }
        let changedPages: [(index: Int, before: CanvasPDFPage, after: CanvasPDFPage)] = pageIDs.isEmpty ? [] : pdfPages.enumerated().compactMap { index, page in
            guard pageIDs.contains(page.id) else { return nil }
            return (index, page, page.transformed(anchor: anchor, quarterTurnsClockwise: turns))
        }
        guard !changedStrokes.isEmpty || !changedPages.isEmpty else { return }
        apply(.replace(strokes: changedStrokes, pages: changedPages))
    }

    private func commitPDFCutoutsEdit(
        cutouts: [(sourceID: UUID, erasedSource: CanvasPDFPage, cutout: CanvasPDFPage)],
        extraStrokeIDs: Set<UUID>,
        extraPageIDs: Set<UUID>,
        transformPage: (CanvasPDFPage) -> CanvasPDFPage?,
        transformStroke: (InkStroke) -> InkStroke?,
        transformCutout: (CanvasPDFPage) -> CanvasPDFPage
    ) -> [CanvasPDFPage] {
        var changedPages: [(index: Int, before: CanvasPDFPage, after: CanvasPDFPage)] = []
        var erasedMap: [UUID: CanvasPDFPage] = [:]
        for item in cutouts { erasedMap[item.sourceID] = item.erasedSource }

        for (index, page) in pdfPages.enumerated() {
            if let erased = erasedMap[page.id] {
                changedPages.append((index, page, erased))
            } else if extraPageIDs.contains(page.id), let updated = transformPage(page) {
                changedPages.append((index, page, updated))
            }
        }
        let changedStrokes: [(index: Int, before: InkStroke, after: InkStroke)] = extraStrokeIDs.isEmpty ? [] : strokes.enumerated().compactMap { index, stroke in
            guard extraStrokeIDs.contains(stroke.id), let updated = transformStroke(stroke) else { return nil }
            return (index, stroke, updated)
        }
        let resultingCutouts = cutouts.map { transformCutout($0.cutout) }
        var edits: [Edit] = []
        if !changedStrokes.isEmpty || !changedPages.isEmpty {
            edits.append(.replace(strokes: changedStrokes, pages: changedPages))
        }
        if !resultingCutouts.isEmpty {
            edits.append(.insert(strokes: [], pages: resultingCutouts))
        }
        guard !edits.isEmpty else { return [] }
        apply(edits.count == 1 ? edits[0] : .group(edits))
        return resultingCutouts
    }

    func commitPDFCutoutsTransform(
        cutouts: [(sourceID: UUID, erasedSource: CanvasPDFPage, cutout: CanvasPDFPage)],
        extraStrokeIDs: Set<UUID> = [],
        extraPageIDs: Set<UUID> = [],
        translation: CGPoint = .zero,
        scale: CGFloat = 1,
        anchor: CGPoint = .zero
    ) -> [CanvasPDFPage] {
        commitPDFCutoutsEdit(
            cutouts: cutouts,
            extraStrokeIDs: extraStrokeIDs,
            extraPageIDs: extraPageIDs,
            transformPage: { $0.transformed(translation: translation, scale: scale, anchor: anchor) },
            transformStroke: { $0.transformed(translation: translation, scale: scale, anchor: anchor) },
            transformCutout: { $0.transformed(translation: translation, scale: scale, anchor: anchor) }
        )
    }

    func commitPDFCutoutsRotate(
        cutouts: [(sourceID: UUID, erasedSource: CanvasPDFPage, cutout: CanvasPDFPage)],
        extraStrokeIDs: Set<UUID> = [],
        extraPageIDs: Set<UUID> = [],
        quarterTurnsClockwise: Int = 1,
        anchor: CGPoint
    ) -> [CanvasPDFPage] {
        let turns = ((quarterTurnsClockwise % 4) + 4) % 4
        guard turns != 0 else { return [] }
        return commitPDFCutoutsEdit(
            cutouts: cutouts,
            extraStrokeIDs: extraStrokeIDs,
            extraPageIDs: extraPageIDs,
            transformPage: { $0.transformed(anchor: anchor, quarterTurnsClockwise: turns) },
            transformStroke: { $0.rotatedQuarterTurnsClockwise(turns, anchor: anchor) },
            transformCutout: { $0.transformed(anchor: anchor, quarterTurnsClockwise: turns) }
        )
    }

    func commitPDFCutoutsRecolor(
        cutouts: [(sourceID: UUID, erasedSource: CanvasPDFPage, cutout: CanvasPDFPage)],
        extraStrokeIDs: Set<UUID> = [],
        extraPageIDs: Set<UUID> = [],
        to color: InkColor
    ) -> [CanvasPDFPage] {
        commitPDFCutoutsEdit(
            cutouts: cutouts,
            extraStrokeIDs: extraStrokeIDs,
            extraPageIDs: extraPageIDs,
            transformPage: { $0.color == color ? nil : $0.recolored(color) },
            transformStroke: { (!$0.isHighlighter && $0.color != color) ? $0.recolored(color) : nil },
            transformCutout: { $0.recolored(color) }
        )
    }

    func commitPDFCutoutsDelete(
        cutouts: [(sourceID: UUID, erasedSource: CanvasPDFPage)],
        extraStrokeIDs: Set<UUID> = [],
        extraPageIDs: Set<UUID> = [],
        strokeFragments: [UUID: [InkStroke]] = [:]
    ) {
        var changedPages: [(index: Int, before: CanvasPDFPage, after: CanvasPDFPage)] = []
        var erasedMap: [UUID: CanvasPDFPage] = [:]
        for item in cutouts { erasedMap[item.sourceID] = item.erasedSource }
        for (index, page) in pdfPages.enumerated() {
            if let erased = erasedMap[page.id] {
                changedPages.append((index, page, erased))
            }
        }
        let changedStrokes = extraStrokeIDs.isEmpty && strokeFragments.isEmpty ? [] :
            strokes.enumerated().compactMap { index, stroke -> (Int, InkStroke, [InkStroke])? in
                if let fragments = strokeFragments[stroke.id] { return (index, stroke, fragments) }
                return extraStrokeIDs.contains(stroke.id) ? (index, stroke, []) : nil
            }
        let removedPages = extraPageIDs.isEmpty ? [] : pdfPages.enumerated().compactMap { index, page in
            extraPageIDs.contains(page.id) ? (index, page) : nil
        }
        var edits: [Edit] = []
        if !changedPages.isEmpty {
            edits.append(.replace(strokes: [], pages: changedPages))
        }
        if !changedStrokes.isEmpty {
            edits.append(.splitStrokes(changedStrokes))
        }
        if !removedPages.isEmpty {
            edits.append(.erase(strokes: [], pages: removedPages))
        }
        guard !edits.isEmpty else { return }
        apply(edits.count == 1 ? edits[0] : .group(edits))
    }

    func recolor(_ strokeIDs: Set<UUID>, pageIDs: Set<UUID> = [], to color: InkColor) {
        guard !strokeIDs.isEmpty || !pageIDs.isEmpty else { return }
        let changedStrokes = strokeIDs.isEmpty ? [] : strokes.enumerated().compactMap { index, stroke -> (index: Int, before: InkStroke, after: InkStroke)? in
            guard strokeIDs.contains(stroke.id), !stroke.isHighlighter, stroke.color != color else { return nil }
            return (index, stroke, stroke.recolored(color))
        }
        let changedPages = pageIDs.isEmpty ? [] : pdfPages.enumerated().compactMap { index, page -> (index: Int, before: CanvasPDFPage, after: CanvasPDFPage)? in
            guard pageIDs.contains(page.id), page.color != color else { return nil }
            return (index, page, page.recolored(color))
        }
        guard !changedStrokes.isEmpty || !changedPages.isEmpty else { return }
        apply(.replace(strokes: changedStrokes, pages: changedPages))
    }

    func undo() {
        guard let edit = past.popLast() else { return }
        revertEdit(edit)
        future.append(edit)
        committedViewport = viewport
        recordChange(dirtyRect: edit.dirtyBounds)
        didEdit?()
    }

    private func revertEdit(_ edit: Edit) {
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
        case .splitStrokes(let changes):
            for (index, original, fragments) in changes {
                strokes.replaceSubrange(index..<(index + fragments.count), with: [original])
            }
        case .group(let edits):
            for sub in edits.reversed() {
                revertEdit(sub)
            }
        }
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
        executeEdit(edit)
        past.append(edit)
        committedViewport = viewport
        recordChange(dirtyRect: edit.dirtyBounds)
        didEdit?()
    }

    private func executeEdit(_ edit: Edit) {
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
        case .splitStrokes(let changes):
            for (index, _, fragments) in changes.reversed() {
                strokes.replaceSubrange(index...index, with: fragments)
            }
        case .group(let edits):
            for sub in edits {
                executeEdit(sub)
            }
        }
    }
}
