import CoreGraphics
import Foundation

nonisolated enum SnapShapeKind: Equatable, Sendable {
    case line(start: CGPoint, end: CGPoint)
    case arrow(start: CGPoint, end: CGPoint)
    case circle(center: CGPoint, radius: CGFloat)
    case ellipse(center: CGPoint, rx: CGFloat, ry: CGFloat, angle: CGFloat)
    case semicircleArc(center: CGPoint, radius: CGFloat, startAngle: CGFloat, span: CGFloat)
    case closedSemicircle(chordStart: CGPoint, chordEnd: CGPoint, sweepClockwise: Bool)
    case polygon(vertices: [CGPoint])

    func strokePoints(zoom: CGFloat) -> [CGPoint] {
        switch self {
        case .line(let start, let end):
            return [start, end]
        case .arrow(let start, let end):
            return Self.arrowPoints(from: start, to: end, zoom: zoom)
        case .circle(let center, let radius):
            return Self.arcPoints(center: center, rx: radius, ry: radius, angle: 0, start: 0, span: .pi * 2, count: 64, close: true)
        case .ellipse(let center, let rx, let ry, let angle):
            return Self.arcPoints(center: center, rx: rx, ry: ry, angle: angle, start: 0, span: .pi * 2, count: 64, close: true)
        case .semicircleArc(let center, let radius, let startAngle, let span):
            let segments = max(24, Int(ceil(abs(span) / (.pi * 2) * 56)))
            return Self.arcPoints(center: center, rx: radius, ry: radius, angle: 0, start: startAngle, span: span, count: segments, close: false)
        case .closedSemicircle(let c0, let c1, let clockwise):
            let center = CGPoint(x: (c0.x + c1.x) * 0.5, y: (c0.y + c1.y) * 0.5)
            let radius = hypot(c1.x - c0.x, c1.y - c0.y) * 0.5
            let startAngle = atan2(c1.y - center.y, c1.x - center.x)
            let span: CGFloat = clockwise ? .pi : -.pi
            var pts = [c0]
            pts.append(contentsOf: Self.arcPoints(center: center, rx: radius, ry: radius, angle: 0, start: startAngle, span: span, count: 36, close: false))
            pts.append(c0)
            return pts
        case .polygon(let vertices):
            guard let first = vertices.first else { return [] }
            return vertices + [first]
        }
    }

    func adjusted(toCurrentPoint point: CGPoint, zoom: CGFloat) -> SnapShapeKind {
        switch self {
        case .line(let start, _):
            let snappedEnd = ShapeSnapper.snapEndpointAngle(from: start, to: point)
            return .line(start: start, end: snappedEnd)
        case .arrow(let start, _):
            let snappedEnd = ShapeSnapper.snapEndpointAngle(from: start, to: point)
            return .arrow(start: start, end: snappedEnd)
        case .circle(let center, _):
            let newR = max(hypot(point.x - center.x, point.y - center.y), 10 / max(zoom, 0.25))
            return .circle(center: center, radius: newR)
        case .ellipse(let center, let rx, let ry, let angle):
            let baseR = max((rx + ry) * 0.5, 1)
            let targetR = max(hypot(point.x - center.x, point.y - center.y), 10 / max(zoom, 0.25))
            let ratio = targetR / baseR
            return .ellipse(center: center, rx: rx * ratio, ry: ry * ratio, angle: angle)
        case .semicircleArc(let center, _, let startAngle, let span):
            let newR = max(hypot(point.x - center.x, point.y - center.y), 10 / max(zoom, 0.25))
            return .semicircleArc(center: center, radius: newR, startAngle: startAngle, span: span)
        case .closedSemicircle(let c0, let c1, let clockwise):
            let center = CGPoint(x: (c0.x + c1.x) * 0.5, y: (c0.y + c1.y) * 0.5)
            let oldR = max(hypot(c1.x - c0.x, c1.y - c0.y) * 0.5, 1)
            let newR = max(hypot(point.x - center.x, point.y - center.y), 10 / max(zoom, 0.25))
            let scale = newR / oldR
            return .closedSemicircle(
                chordStart: CGPoint(x: center.x + (c0.x - center.x) * scale, y: center.y + (c0.y - center.y) * scale),
                chordEnd: CGPoint(x: center.x + (c1.x - center.x) * scale, y: center.y + (c1.y - center.y) * scale),
                sweepClockwise: clockwise
            )
        case .polygon(let vertices):
            guard !vertices.isEmpty else { return self }
            let center = vertices.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
            let centroid = CGPoint(x: center.x / CGFloat(vertices.count), y: center.y / CGFloat(vertices.count))
            let maxDist = vertices.map { hypot($0.x - centroid.x, $0.y - centroid.y) }.max() ?? 1
            let newDist = max(hypot(point.x - centroid.x, point.y - centroid.y), 10 / max(zoom, 0.25))
            let scale = newDist / max(maxDist, 1)
            let scaled = vertices.map {
                CGPoint(x: centroid.x + ($0.x - centroid.x) * scale, y: centroid.y + ($0.y - centroid.y) * scale)
            }
            return .polygon(vertices: scaled)
        }
    }

    private static func arrowPoints(from start: CGPoint, to end: CGPoint, zoom: CGFloat) -> [CGPoint] {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0.001 else { return [start, end] }
        let ux = dx / length
        let uy = dy / length
        let headLen = min(max(length * 0.18, 12 / max(zoom, 0.25)), 38 / max(zoom, 0.25))
        let spread: CGFloat = 0.52 // ~30 deg half-angle
        let cosA = cos(spread)
        let sinA = sin(spread)
        let left = CGPoint(
            x: end.x - headLen * (ux * cosA - uy * sinA),
            y: end.y - headLen * (uy * cosA + ux * sinA)
        )
        let right = CGPoint(
            x: end.x - headLen * (ux * cosA + uy * sinA),
            y: end.y - headLen * (uy * cosA - ux * sinA)
        )
        return [start, end, left, end, right]
    }

    private static func arcPoints(
        center: CGPoint,
        rx: CGFloat,
        ry: CGFloat,
        angle: CGFloat,
        start: CGFloat,
        span: CGFloat,
        count: Int,
        close: Bool
    ) -> [CGPoint] {
        let cosR = cos(angle)
        let sinR = sin(angle)
        var pts: [CGPoint] = []
        pts.reserveCapacity(count + 1)
        let limit = close ? count : count
        for i in 0...limit {
            let t = CGFloat(i) / CGFloat(count)
            let theta = start + span * t
            let lx = cos(theta) * rx
            let ly = sin(theta) * ry
            pts.append(CGPoint(
                x: center.x + lx * cosR - ly * sinR,
                y: center.y + lx * sinR + ly * cosR
            ))
        }
        return pts
    }
}

nonisolated enum ShapeSnapper {
    static func recognize(points raw: [CGPoint], zoom: CGFloat, highlighterOnly: Bool = false) -> SnapShapeKind? {
        guard raw.count >= 4 else { return nil }
        let bbox = raw.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        let diag = hypot(bbox.width, bbox.height)
        guard diag * max(zoom, 0.2) >= 22 else { return nil }

        let totalLen = polylineLength(raw)
        guard totalLen > 0.001 else { return nil }

        let first = raw[0]
        let last = raw[raw.count - 1]
        let chord = hypot(last.x - first.x, last.y - first.y)

        // 1. Straight line (checked for both Pen and Highlighter)
        let lineMaxPerp = maxPerpendicularDistance(points: raw, from: first, to: last)
        if chord >= totalLen * 0.86, lineMaxPerp <= max(14 / max(zoom, 0.25), chord * 0.065) {
            return .line(start: first, end: snapEndpointAngle(from: first, to: last))
        }
        if highlighterOnly {
            return nil
        }

        let resampled = resamplePolyline(raw, count: 64)

        // 2. Arrow (open stroke with straight shaft followed by sharp turnback arrowhead)
        if let arrow = detectArrow(raw: raw, resampled: resampled, totalLen: totalLen, zoom: zoom) {
            return arrow
        }

        // Check if stroke ends near its start
        let closureThreshold = max(28 / max(zoom, 0.25), diag * 0.30)
        let isClosed = chord <= closureThreshold

        if !isClosed {
            // 3. Open semicircle / circular arc
            if let arc = detectOpenArc(resampled: resampled, diag: diag, chord: chord, totalLen: totalLen, zoom: zoom) {
                return arc
            }
            return nil
        }

        // 4. Closed shapes: compare Triangle, Rectangle/Square, Closed Semicircle, Circle, Ellipse, Pentagon/Hexagon
        let closedRing = trimClosureTail(resampled)
        let circleFit = fitCircle(closedRing)
        let circleAngleSpan = angularSpan(points: closedRing, around: circleFit.center)
        let circleRMSE = circleResidual(points: closedRing, fit: circleFit)
        let canBeCircle = abs(circleAngleSpan) >= .pi * 1.55

        if let closedSemi = detectClosedSemicircle(points: closedRing, diag: diag, zoom: zoom),
           closedSemi.rmse < circleRMSE * 0.92 {
            return closedSemi.shape
        }

        let polyVertices = extractPolygonVertices(from: closedRing, diag: diag, zoom: zoom)
        if polyVertices.count == 3 {
            let tri = refineTriangle(polyVertices, diag: diag)
            let triRMSE = polygonResidual(points: closedRing, vertices: tri)
            if triRMSE <= 0.085 && (!canBeCircle || triRMSE < circleRMSE * 1.1) {
                return .polygon(vertices: tri)
            }
        } else if polyVertices.count == 4 {
            let quad = refineQuad(polyVertices, points: closedRing)
            let quadRMSE = polygonResidual(points: closedRing, vertices: quad)
            if quadRMSE <= 0.085 && (!canBeCircle || quadRMSE < circleRMSE * 1.15) {
                return .polygon(vertices: quad)
            }
        } else if polyVertices.count == 5 || polyVertices.count == 6 {
            let polyRMSE = polygonResidual(points: closedRing, vertices: polyVertices)
            if polyRMSE <= 0.055 && (!canBeCircle || polyRMSE < circleRMSE * 0.72) {
                return .polygon(vertices: polyVertices)
            }
        }

        if canBeCircle {
            let pca = fitOrientedAxes(points: closedRing)
            let aspect = pca.rx / max(pca.ry, 1)
            if aspect <= 1.28 {
                if circleRMSE <= 0.145 {
                    return .circle(center: circleFit.center, radius: circleFit.radius)
                }
            } else {
                let ellRMSE = ellipseResidual(points: closedRing, fit: pca)
                if ellRMSE <= 0.145 {
                    let snappedAngle = snapCardinalAngle(pca.angle, toleranceDegrees: 7)
                    return .ellipse(center: pca.center, rx: pca.rx, ry: pca.ry, angle: snappedAngle)
                }
            }
        }

        return nil
    }

    static func snapEndpointAngle(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = hypot(dx, dy)
        guard len > 0.001 else { return end }
        let angle = atan2(dy, dx)
        let step = CGFloat.pi / 4
        let snapped = (angle / step).rounded() * step
        if abs(angle - snapped) <= 6.5 * .pi / 180 {
            return CGPoint(x: start.x + cos(snapped) * len, y: start.y + sin(snapped) * len)
        }
        return end
    }

    private static func snapCardinalAngle(_ angle: CGFloat, toleranceDegrees: CGFloat) -> CGFloat {
        let step = CGFloat.pi / 2
        let snapped = (angle / step).rounded() * step
        if abs(angle - snapped) <= toleranceDegrees * .pi / 180 {
            return snapped
        }
        return angle
    }

    private static func detectArrow(
        raw: [CGPoint],
        resampled: [CGPoint],
        totalLen: CGFloat,
        zoom: CGFloat
    ) -> SnapShapeKind? {
        let n = resampled.count
        guard n >= 16 else { return nil }
        let start = resampled[0]

        // Look for the tip in the second half of the stroke where direction reverses into the arrowhead.
        var bestIdx = -1
        var bestScore: CGFloat = -1
        let minIdx = n / 2
        let maxIdx = n - 4
        guard minIdx < maxIdx else { return nil }

        for i in minIdx..<maxIdx {
            let pPrev = resampled[max(0, i - 3)]
            let pTip = resampled[i]
            let pNext = resampled[min(n - 1, i + 3)]
            let v1 = CGPoint(x: pTip.x - pPrev.x, y: pTip.y - pPrev.y)
            let v2 = CGPoint(x: pNext.x - pTip.x, y: pNext.y - pTip.y)
            let l1 = hypot(v1.x, v1.y)
            let l2 = hypot(v2.x, v2.y)
            guard l1 > 0.001, l2 > 0.001 else { continue }
            let dot = (v1.x * v2.x + v1.y * v2.y) / (l1 * l2)
            if dot < -0.15 {
                let shaftLen = hypot(pTip.x - start.x, pTip.y - start.y)
                let score = shaftLen * (1 - dot)
                if score > bestScore {
                    bestScore = score
                    bestIdx = i
                }
            }
        }
        guard bestIdx > 0 else { return nil }

        let tip = resampled[bestIdx]
        let shaftLen = hypot(tip.x - start.x, tip.y - start.y)
        guard shaftLen * max(zoom, 0.25) >= 24 else { return nil }

        let shaftPerp = maxPerpendicularDistance(points: Array(resampled[0...bestIdx]), from: start, to: tip)
        guard shaftPerp <= max(14 / max(zoom, 0.25), shaftLen * 0.085) else { return nil }

        let headPts = Array(resampled[bestIdx..<n])
        let ux = (tip.x - start.x) / shaftLen
        let uy = (tip.y - start.y) / shaftLen
        var maxHeadDist: CGFloat = 0
        var hasBackwardProgress = false
        for pt in headPts {
            let dx = pt.x - tip.x
            let dy = pt.y - tip.y
            let d = hypot(dx, dy)
            if d > maxHeadDist { maxHeadDist = d }
            let proj = dx * ux + dy * uy
            if proj < -min(12 / max(zoom, 0.25), shaftLen * 0.15) {
                hasBackwardProgress = true
            }
        }

        guard hasBackwardProgress,
              maxHeadDist >= 6 / max(zoom, 0.25),
              maxHeadDist <= max(48 / max(zoom, 0.25), shaftLen * 0.45) else {
            return nil
        }

        return .arrow(start: start, end: snapEndpointAngle(from: start, to: tip))
    }

    private static func detectOpenArc(
        resampled: [CGPoint],
        diag: CGFloat,
        chord: CGFloat,
        totalLen: CGFloat,
        zoom: CGFloat
    ) -> SnapShapeKind? {
        guard chord < totalLen * 0.85, resampled.count >= 12 else { return nil }
        let fit = fitCircle(resampled)
        guard fit.radius.isFinite, fit.radius >= 10 / max(zoom, 0.25), fit.radius <= diag * 3 else { return nil }
        let rmse = circleResidual(points: resampled, fit: fit)
        guard rmse <= 0.095 else { return nil }

        let span = angularSpan(points: resampled, around: fit.center)
        let absSpan = abs(span)
        guard absSpan >= 110 * .pi / 180, absSpan <= 255 * .pi / 180 else { return nil }

        let first = resampled[0]
        var startAngle = atan2(first.y - fit.center.y, first.x - fit.center.x)
        var finalSpan = span

        // Snap near-180 degree arcs to a clean semicircle.
        if abs(absSpan - .pi) <= 35 * .pi / 180 {
            finalSpan = span >= 0 ? .pi : -.pi
            let last = resampled[resampled.count - 1]
            let chordAngle = atan2(last.y - first.y, last.x - first.x)
            let snappedChord = snapCardinalAngle(chordAngle, toleranceDegrees: 8)
            startAngle = snappedChord - .pi
            // Preserve the side of the semicircle relative to the chord.
            let mid = resampled[resampled.count / 2]
            let cross = (last.x - first.x) * (mid.y - first.y) - (last.y - first.y) * (mid.x - first.x)
            let shouldBePositive = cross < 0
            if (finalSpan > 0) != shouldBePositive {
                finalSpan = -finalSpan
            }
            // Start angle from first->last: first is at chordAngle + pi from center, OR just chordAngle + pi!
            // Align startAngle cleanly so chord endpoint matches snapped orientation:
            startAngle = snappedChord + .pi
        }

        return .semicircleArc(center: fit.center, radius: fit.radius, startAngle: startAngle, span: finalSpan)
    }

    private static func detectClosedSemicircle(
        points: [CGPoint],
        diag: CGFloat,
        zoom: CGFloat
    ) -> (shape: SnapShapeKind, rmse: CGFloat)? {
        let n = points.count
        guard n >= 16 else { return nil }

        // Find the two endpoints of the longest straight chord boundary on the closed loop.
        var bestChordStart = 0
        var bestChordEnd = 0
        var bestChordLen: CGFloat = 0

        let step = max(1, n / 32)
        for i in stride(from: 0, to: n, by: step) {
            for offset in stride(from: n / 4, through: (n * 3) / 4, by: step) {
                let j = (i + offset) % n
                let a = points[i]
                let b = points[j]
                let len = hypot(b.x - a.x, b.y - a.y)
                guard len > bestChordLen, len >= diag * 0.72 else { continue }

                let forwardPts = sliceLoop(points, from: i, to: j)
                let backwardPts = sliceLoop(points, from: j, to: i)
                let fwdPerp = maxPerpendicularDistance(points: forwardPts, from: a, to: b)
                let bwdPerp = maxPerpendicularDistance(points: backwardPts, from: b, to: a)

                let flatTol = max(12 / max(zoom, 0.25), len * 0.06)
                if fwdPerp <= flatTol && bwdPerp > len * 0.25 {
                    bestChordLen = len
                    bestChordStart = i
                    bestChordEnd = j
                } else if bwdPerp <= flatTol && fwdPerp > len * 0.25 {
                    bestChordLen = len
                    bestChordStart = j
                    bestChordEnd = i
                }
            }
        }

        guard bestChordLen > 0 else { return nil }
        let flatSide = sliceLoop(points, from: bestChordStart, to: bestChordEnd)
        let arcSide = sliceLoop(points, from: bestChordEnd, to: bestChordStart)
        guard arcSide.count >= 8 else { return nil }

        var c0 = points[bestChordStart]
        var c1 = points[bestChordEnd]
        let center = CGPoint(x: (c0.x + c1.x) * 0.5, y: (c0.y + c1.y) * 0.5)
        let radius = bestChordLen * 0.5
        let rmse = circleResidual(points: arcSide, fit: (center, radius))
        guard rmse <= 0.11, flatSide.count >= 2 else { return nil }

        let midArc = arcSide[arcSide.count / 2]
        let cross = (c1.x - c0.x) * (midArc.y - c0.y) - (c1.y - c0.y) * (midArc.x - c0.x)
        let sweepClockwise = cross >= 0

        let angle = atan2(c1.y - c0.y, c1.x - c0.x)
        let snapped = snapCardinalAngle(angle, toleranceDegrees: 7)
        if snapped != angle {
            c0 = CGPoint(x: center.x - cos(snapped) * radius, y: center.y - sin(snapped) * radius)
            c1 = CGPoint(x: center.x + cos(snapped) * radius, y: center.y + sin(snapped) * radius)
        }

        return (.closedSemicircle(chordStart: c0, chordEnd: c1, sweepClockwise: sweepClockwise), rmse)
    }

    private static func extractPolygonVertices(from ring: [CGPoint], diag: CGFloat, zoom: CGFloat) -> [CGPoint] {
        guard ring.count >= 6 else { return ring }
        // Split at the point farthest from centroid so open-RDP preserves all corners cleanly.
        let centroid = ring.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let c = CGPoint(x: centroid.x / CGFloat(ring.count), y: centroid.y / CGFloat(ring.count))
        var maxIdx = 0
        var maxDist: CGFloat = -1
        for i in ring.indices {
            let d = hypot(ring[i].x - c.x, ring[i].y - c.y)
            if d > maxDist {
                maxDist = d
                maxIdx = i
            }
        }
        let reordered = Array(ring[maxIdx...]) + Array(ring[..<maxIdx]) + [ring[maxIdx]]
        let eps = max(10 / max(zoom, 0.25), diag * 0.048)
        var simplified = rdp(reordered, epsilon: eps)
        if simplified.count > 1, hypot(simplified.last!.x - simplified.first!.x, simplified.last!.y - simplified.first!.y) < eps {
            simplified.removeLast()
        }

        // Iteratively remove nearly collinear vertices around the closed loop.
        var changed = true
        while changed && simplified.count > 3 {
            changed = false
            let m = simplified.count
            for i in 0..<m {
                let prev = simplified[(i + m - 1) % m]
                let curr = simplified[i]
                let next = simplified[(i + 1) % m]
                let perp = pointToLineDistance(curr, lineStart: prev, lineEnd: next)
                let edgeLen = hypot(next.x - prev.x, next.y - prev.y)
                if perp <= max(8 / max(zoom, 0.25), edgeLen * 0.075) || hypot(curr.x - prev.x, curr.y - prev.y) < diag * 0.11 {
                    simplified.remove(at: i)
                    changed = true
                    break
                }
            }
        }
        return simplified
    }

    private static func refineTriangle(_ verts: [CGPoint], diag: CGFloat) -> [CGPoint] {
        guard verts.count == 3 else { return verts }
        let a = verts[0], b = verts[1], c = verts[2]
        let ab = hypot(b.x - a.x, b.y - a.y)
        let bc = hypot(c.x - b.x, c.y - b.y)
        let ca = hypot(a.x - c.x, a.y - c.y)
        let minS = min(ab, min(bc, ca))
        let maxS = max(ab, max(bc, ca))

        // If roughly equilateral, return clean upright/oriented equilateral triangle.
        if maxS <= minS * 1.18 && minS > diag * 0.45 {
            let center = CGPoint(x: (a.x + b.x + c.x) / 3, y: (a.y + b.y + c.y) / 3)
            let radius = (ab + bc + ca) / (3 * sqrt(3))
            // Pick vertex closest to top (-pi/2) to orient cleanly
            let angles = verts.map { atan2($0.y - center.y, $0.x - center.x) }
            let topAngle = angles.min { abs($0 + .pi / 2) < abs($1 + .pi / 2) } ?? -.pi / 2
            let snappedTop = abs(topAngle + .pi / 2) <= 10 * .pi / 180 ? -CGFloat.pi / 2 : topAngle
            return (0..<3).map { idx in
                let theta = snappedTop + CGFloat(idx) * (.pi * 2 / 3)
                return CGPoint(x: center.x + cos(theta) * radius, y: center.y + sin(theta) * radius)
            }
        }
        return verts
    }

    private static func refineQuad(_ verts: [CGPoint], points: [CGPoint]) -> [CGPoint] {
        guard verts.count == 4 else { return verts }
        // Check if corners are reasonably rectangular (within 22 deg of 90 deg).
        var rightAngleCount = 0
        for i in 0..<4 {
            let p0 = verts[(i + 3) % 4]
            let p1 = verts[i]
            let p2 = verts[(i + 1) % 4]
            let v1 = CGPoint(x: p0.x - p1.x, y: p0.y - p1.y)
            let v2 = CGPoint(x: p2.x - p1.x, y: p2.y - p1.y)
            let l1 = hypot(v1.x, v1.y)
            let l2 = hypot(v2.x, v2.y)
            guard l1 > 0.001, l2 > 0.001 else { continue }
            let cosAngle = abs(v1.x * v2.x + v1.y * v2.y) / (l1 * l2)
            if cosAngle <= cos(68 * .pi / 180) {
                rightAngleCount += 1
            }
        }
        guard rightAngleCount >= 3 else { return verts }

        // Compute dominant edge orientation weighted by edge length.
        var sumCos: CGFloat = 0
        var sumSin: CGFloat = 0
        for i in 0..<4 {
            let a = verts[i], b = verts[(i + 1) % 4]
            let len = hypot(b.x - a.x, b.y - a.y)
            let theta = atan2(b.y - a.y, b.x - a.x)
            sumCos += cos(theta * 4) * len
            sumSin += sin(theta * 4) * len
        }
        var rectAngle = atan2(sumSin, sumCos) / 4
        rectAngle = snapCardinalAngle(rectAngle, toleranceDegrees: 8)

        let ux = cos(rectAngle), uy = sin(rectAngle)
        let vx = -uy, vy = ux
        var minU = CGFloat.infinity, maxU = -CGFloat.infinity
        var minV = CGFloat.infinity, maxV = -CGFloat.infinity
        for p in points {
            let u = p.x * ux + p.y * uy
            let v = p.x * vx + p.y * vy
            if u < minU { minU = u }
            if u > maxU { maxU = u }
            if v < minV { minV = v }
            if v > maxV { maxV = v }
        }
        var width = maxU - minU
        var height = maxV - minV
        let midU = (minU + maxU) * 0.5
        let midV = (minV + maxV) * 0.5
        if min(width, height) > 0, max(width, height) / min(width, height) <= 1.15 {
            let side = (width + height) * 0.5
            width = side
            height = side
        }
        let halfW = width * 0.5
        let halfH = height * 0.5
        let localCorners = [
            (midU - halfW, midV - halfH),
            (midU + halfW, midV - halfH),
            (midU + halfW, midV + halfH),
            (midU - halfW, midV + halfH)
        ]
        return localCorners.map { (u, v) in
            CGPoint(x: u * ux + v * vx, y: u * uy + v * vy)
        }
    }

    // Taubin algebraic circle fit (accurate for both full circles and partial arcs).
    private static func fitCircle(_ points: [CGPoint]) -> (center: CGPoint, radius: CGFloat) {
        let n = CGFloat(points.count)
        guard n > 0 else { return (.zero, 0) }
        var meanX: CGFloat = 0, meanY: CGFloat = 0
        for p in points { meanX += p.x; meanY += p.y }
        meanX /= n; meanY /= n

        var mxx: CGFloat = 0, myy: CGFloat = 0, mxy: CGFloat = 0
        var mxz: CGFloat = 0, myz: CGFloat = 0, mzz: CGFloat = 0
        for p in points {
            let xi = p.x - meanX
            let yi = p.y - meanY
            let zi = xi * xi + yi * yi
            mxx += xi * xi
            myy += yi * yi
            mxy += xi * yi
            mxz += xi * zi
            myz += yi * zi
            mzz += zi * zi
        }
        mxx /= n; myy /= n; mxy /= n
        mxz /= n; myz /= n; mzz /= n

        let mz = mxx + myy
        let covXY = mxx * myy - mxy * mxy
        let varZ = mzz - mz * mz
        let a2 = 4 * covXY - 3 * mz * mz - mzz
        let a1 = varZ * mz + 4 * covXY * mz - mxz * mxz - myz * myz
        let a0 = mxz * (mxz * myy - myz * mxy) + myz * (myz * mxx - mxz * mxy) - varZ * covXY
        let a22 = a2 + a2

        var x: CGFloat = 0
        var y = a0
        for _ in 0..<8 {
            let dy = a1 + x * (a22 + 16 * x * x)
            guard abs(dy) > 1e-12 else { break }
            let xNext = x - y / dy
            let yNext = a0 + xNext * (a1 + xNext * (a2 + 4 * xNext * xNext))
            if abs(xNext - x) < 1e-9 { x = xNext; break }
            x = xNext
            y = yNext
        }

        let det = x * x - x * mz + covXY
        guard abs(det) > 1e-10 else {
            return (CGPoint(x: meanX, y: meanY), max(sqrt(mz), 1))
        }
        let cxRel = (mxz * (myy - x) - myz * mxy) / (det * 2)
        let cyRel = (myz * (mxx - x) - mxz * mxy) / (det * 2)
        let radius = sqrt(max(cxRel * cxRel + cyRel * cyRel + mz - 2 * x, 1))
        return (CGPoint(x: meanX + cxRel, y: meanY + cyRel), radius)
    }

    private static func circleResidual(points: [CGPoint], fit: (center: CGPoint, radius: CGFloat)) -> CGFloat {
        guard !points.isEmpty, fit.radius > 0 else { return .infinity }
        var sumSq: CGFloat = 0
        for p in points {
            let diff = hypot(p.x - fit.center.x, p.y - fit.center.y) - fit.radius
            sumSq += diff * diff
        }
        return sqrt(sumSq / CGFloat(points.count)) / fit.radius
    }

    private static func fitOrientedAxes(points: [CGPoint]) -> (center: CGPoint, rx: CGFloat, ry: CGFloat, angle: CGFloat) {
        let n = CGFloat(points.count)
        guard n > 0 else { return (.zero, 1, 1, 0) }
        var cx: CGFloat = 0, cy: CGFloat = 0
        for p in points { cx += p.x; cy += p.y }
        cx /= n; cy /= n

        var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
        for p in points {
            let dx = p.x - cx, dy = p.y - cy
            sxx += dx * dx; syy += dy * dy; sxy += dx * dy
        }
        sxx /= n; syy /= n; sxy /= n
        let angle = 0.5 * atan2(2 * sxy, sxx - syy)
        let ux = cos(angle), uy = sin(angle)
        let vx = -uy, vy = ux
        var maxU: CGFloat = 0, maxV: CGFloat = 0
        for p in points {
            let dx = p.x - cx, dy = p.y - cy
            maxU = max(maxU, abs(dx * ux + dy * uy))
            maxV = max(maxV, abs(dx * vx + dy * vy))
        }
        if maxV > maxU {
            return (CGPoint(x: cx, y: cy), max(maxV, 1), max(maxU, 1), angle + .pi / 2)
        }
        return (CGPoint(x: cx, y: cy), max(maxU, 1), max(maxV, 1), angle)
    }

    private static func ellipseResidual(points: [CGPoint], fit: (center: CGPoint, rx: CGFloat, ry: CGFloat, angle: CGFloat)) -> CGFloat {
        guard !points.isEmpty else { return .infinity }
        let cosA = cos(-fit.angle), sinA = sin(-fit.angle)
        var sumSq: CGFloat = 0
        for p in points {
            let dx = p.x - fit.center.x, dy = p.y - fit.center.y
            let lx = dx * cosA - dy * sinA
            let ly = dx * sinA + dy * cosA
            let normR = hypot(lx / fit.rx, ly / fit.ry)
            let diff = (normR - 1) * min(fit.rx, fit.ry) / max(fit.rx, 1)
            sumSq += diff * diff
        }
        return sqrt(sumSq / CGFloat(points.count))
    }

    private static func polygonResidual(points: [CGPoint], vertices: [CGPoint]) -> CGFloat {
        guard !points.isEmpty, vertices.count >= 3 else { return .infinity }
        var minX = CGFloat.infinity, maxX = -CGFloat.infinity
        var minY = CGFloat.infinity, maxY = -CGFloat.infinity
        for p in vertices {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let scale = max(hypot(maxX - minX, maxY - minY) * 0.5, 1)
        var sumSq: CGFloat = 0
        let count = vertices.count
        for p in points {
            var bestDist = CGFloat.infinity
            for i in 0..<count {
                let d = pointToSegmentDistance(p, a: vertices[i], b: vertices[(i + 1) % count])
                if d < bestDist { bestDist = d }
            }
            sumSq += bestDist * bestDist
        }
        return sqrt(sumSq / CGFloat(points.count)) / scale
    }

    private static func trimClosureTail(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 8 else { return points }
        // Trim any tiny overshoot tail beyond the closest revisit to points[0].
        let first = points[0]
        var bestIdx = points.count - 1
        var bestDist = hypot(points[bestIdx].x - first.x, points[bestIdx].y - first.y)
        let startScan = (points.count * 3) / 4
        for i in startScan..<(points.count - 1) {
            let d = hypot(points[i].x - first.x, points[i].y - first.y)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        return Array(points[0...bestIdx])
    }

    private static func sliceLoop(_ pts: [CGPoint], from start: Int, to end: Int) -> [CGPoint] {
        if start <= end {
            return Array(pts[start...end])
        }
        return Array(pts[start...]) + Array(pts[0...end])
    }

    private static func angularSpan(points: [CGPoint], around center: CGPoint) -> CGFloat {
        guard points.count >= 2 else { return 0 }
        var total: CGFloat = 0
        var prev = atan2(points[0].y - center.y, points[0].x - center.x)
        for p in points.dropFirst() {
            let curr = atan2(p.y - center.y, p.x - center.x)
            var delta = curr - prev
            while delta > .pi { delta -= 2 * .pi }
            while delta < -.pi { delta += 2 * .pi }
            total += delta
            prev = curr
        }
        return total
    }

    private static func polylineLength(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count >= 2 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<pts.count {
            total += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }
        return total
    }

    private static func resamplePolyline(_ pts: [CGPoint], count: Int) -> [CGPoint] {
        guard pts.count >= 2, count >= 2 else { return pts }
        let total = polylineLength(pts)
        guard total > 0.001 else { return pts }
        let step = total / CGFloat(count - 1)
        var result: [CGPoint] = [pts[0]]
        result.reserveCapacity(count)
        var accum: CGFloat = 0
        var prev = pts[0]
        var idx = 1
        while idx < pts.count && result.count < count {
            let curr = pts[idx]
            let seg = hypot(curr.x - prev.x, curr.y - prev.y)
            if accum + seg >= step {
                let t = (step - accum) / max(seg, 1e-6)
                let inserted = CGPoint(x: prev.x + t * (curr.x - prev.x), y: prev.y + t * (curr.y - prev.y))
                result.append(inserted)
                prev = inserted
                accum = 0
            } else {
                accum += seg
                prev = curr
                idx += 1
            }
        }
        while result.count < count {
            result.append(pts[pts.count - 1])
        }
        return result
    }

    private static func rdp(_ pts: [CGPoint], epsilon: CGFloat) -> [CGPoint] {
        guard pts.count > 2 else { return pts }
        var bestDist: CGFloat = -1
        var bestIndex = 0
        let first = pts[0], last = pts[pts.count - 1]
        for i in 1..<(pts.count - 1) {
            let d = pointToSegmentDistance(pts[i], a: first, b: last)
            if d > bestDist {
                bestDist = d
                bestIndex = i
            }
        }
        if bestDist > epsilon {
            let left = rdp(Array(pts[0...bestIndex]), epsilon: epsilon)
            let right = rdp(Array(pts[bestIndex...(pts.count - 1)]), epsilon: epsilon)
            return left.dropLast() + right
        }
        return [first, last]
    }

    private static func maxPerpendicularDistance(points: [CGPoint], from a: CGPoint, to b: CGPoint) -> CGFloat {
        var worst: CGFloat = 0
        for p in points {
            let d = pointToSegmentDistance(p, a: a, b: b)
            if d > worst { worst = d }
        }
        return worst
    }

    private static func pointToLineDistance(_ p: CGPoint, lineStart a: CGPoint, lineEnd b: CGPoint) -> CGFloat {
        let abx = b.x - a.x, aby = b.y - a.y
        let len = hypot(abx, aby)
        guard len > 1e-6 else { return hypot(p.x - a.x, p.y - a.y) }
        return abs(abx * (a.y - p.y) - (a.x - p.x) * aby) / len
    }

    private static func pointToSegmentDistance(_ p: CGPoint, a: CGPoint, b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 1e-6 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}
