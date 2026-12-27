import CoreGraphics
import Foundation

struct EstimatedShape {
    enum Kind {
        case line(start: CGPoint, end: CGPoint)
        case semicircle(center: CGPoint, radius: CGFloat, startAngle: CGFloat, clockwise: Bool, closed: Bool)
        case circle(center: CGPoint, radius: CGFloat)
        case polygon([CGPoint]) // Strictly square, rectangle, or triangle
    }

    let kind: Kind
    let path: CGPath

    init(kind: Kind) {
        self.kind = kind
        self.path = Self.makePath(for: kind)
    }

    func adjusted(from snapPoint: CGPoint, to currentPoint: CGPoint) -> EstimatedShape {
        switch kind {
        case .line(let start, _):
            let snappedEnd = ShapeRecognizer.snapLineEndpoint(from: start, to: currentPoint)
            return EstimatedShape(kind: .line(start: start, end: snappedEnd))

        case .semicircle(let center, let radius, let startAngle, let clockwise, let closed):
            let d0 = hypot(snapPoint.x - center.x, snapPoint.y - center.y)
            let d1 = hypot(currentPoint.x - center.x, currentPoint.y - center.y)
            guard d0 > 1e-3, d1 > 1e-3 else { return self }
            let scale = max(0.2, min(5.0, d1 / d0))
            let a0 = atan2(snapPoint.y - center.y, snapPoint.x - center.x)
            let a1 = atan2(currentPoint.y - center.y, currentPoint.x - center.x)
            let newAngle = ShapeRecognizer.snapAngleIfNear45(startAngle + (a1 - a0), thresholdDegrees: 7.0)
            return EstimatedShape(kind: .semicircle(
                center: center,
                radius: radius * scale,
                startAngle: newAngle,
                clockwise: clockwise,
                closed: closed
            ))

        case .circle(let center, let radius):
            let d0 = hypot(snapPoint.x - center.x, snapPoint.y - center.y)
            let d1 = hypot(currentPoint.x - center.x, currentPoint.y - center.y)
            guard d0 > 1e-3, d1 > 1e-3 else { return self }
            let scale = max(0.2, min(5.0, d1 / d0))
            return EstimatedShape(kind: .circle(center: center, radius: radius * scale))

        case .polygon(let vertices):
            let center = ShapeRecognizer.centroid(of: vertices)
            let d0 = hypot(snapPoint.x - center.x, snapPoint.y - center.y)
            let d1 = hypot(currentPoint.x - center.x, currentPoint.y - center.y)
            guard d0 > 1e-3, d1 > 1e-3 else { return self }
            let scale = max(0.2, min(5.0, d1 / d0))
            let a0 = atan2(snapPoint.y - center.y, snapPoint.x - center.x)
            let a1 = atan2(currentPoint.y - center.y, currentPoint.x - center.x)
            let delta = a1 - a0
            let cosA = cos(delta)
            let sinA = sin(delta)
            let transformed = vertices.map { v -> CGPoint in
                let dx = (v.x - center.x) * scale
                let dy = (v.y - center.y) * scale
                return CGPoint(
                    x: center.x + dx * cosA - dy * sinA,
                    y: center.y + dx * sinA + dy * cosA
                )
            }
            let finalVertices = transformed.count == 4
                ? ShapeRecognizer.snapPolygonNear45(transformed, center: center, thresholdDegrees: 8.0)
                : transformed
            return EstimatedShape(kind: .polygon(finalVertices))
        }
    }

    private static func makePath(for kind: Kind) -> CGPath {
        let path = CGMutablePath()
        switch kind {
        case .line(let start, let end):
            path.move(to: start)
            path.addLine(to: end)

        case .semicircle(let center, let radius, let startAngle, let clockwise, let closed):
            let endAngle = clockwise ? (startAngle - .pi) : (startAngle + .pi)
            path.addArc(
                center: center,
                radius: radius,
                startAngle: startAngle,
                endAngle: endAngle,
                clockwise: clockwise
            )
            if closed {
                path.closeSubpath()
            }

        case .circle(let center, let radius):
            let rect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2.0,
                height: radius * 2.0
            )
            path.addEllipse(in: rect)

        case .polygon(let vertices):
            guard let first = vertices.first else { break }
            path.move(to: first)
            for vertex in vertices.dropFirst() {
                path.addLine(to: vertex)
            }
            path.closeSubpath()
        }
        return path
    }
}

enum ShapeRecognizer {
    private static let resampleCount = 96

    static func recognize(points: [CGPoint], zoom: CGFloat) -> EstimatedShape? {
        let safeZoom = max(zoom, 0.1)
        guard points.count >= 4 else { return nil }

        let totalLength = arcLength(of: points)
        let minLength = 24.0 / safeZoom
        guard totalLength >= minLength else { return nil }

        let resampled = resample(points, count: resampleCount)
        guard resampled.count >= 4 else { return nil }

        let bbox = boundingBox(of: resampled)
        let diag = hypot(bbox.width, bbox.height)
        guard diag >= 16.0 / safeZoom else { return nil }

        if let loop = closedLoop(from: resampled, totalLength: totalLength, diag: diag, zoom: safeZoom) {
            return recognizeClosed(loop, diag: diag, zoom: safeZoom)
        } else {
            return recognizeOpen(resampled, totalLength: totalLength, diag: diag, zoom: safeZoom)
        }
    }

    // MARK: - Open Shapes (Line at any angle snapping near 45°, Open Semicircle)

    private static func recognizeOpen(
        _ points: [CGPoint],
        totalLength: CGFloat,
        diag: CGFloat,
        zoom: CGFloat
    ) -> EstimatedShape? {
        guard let first = points.first, let last = points.last else { return nil }
        let endToEnd = distance(first, last)

        // 1. Line (any angle, snaps to 45° multiples when within 7°)
        if endToEnd >= 20.0 / zoom, totalLength / endToEnd < 1.15 {
            let maxPerp = maxPerpendicularDistance(of: points, from: first, to: last)
            if maxPerp / endToEnd < 0.06 {
                let snappedEnd = snapLineEndpoint(from: first, to: last)
                return EstimatedShape(kind: .line(start: first, end: snappedEnd))
            }
        }

        // 2. Open Semicircle (~180° circular arc)
        if let semi = recognizeOpenSemicircle(points, diag: diag, zoom: zoom) {
            return semi
        }

        return nil
    }

    private static func recognizeOpenSemicircle(
        _ points: [CGPoint],
        diag: CGFloat,
        zoom: CGFloat
    ) -> EstimatedShape? {
        guard let p1 = points.first, let p3 = points.last else { return nil }
        let p2 = points[points.count / 2]

        guard let (fitCenter, fitRadius) = circumcircle(p1, p2, p3) else { return nil }
        guard fitRadius >= 14.0 / zoom, fitRadius <= diag * 4.0 else { return nil }

        var sumSqErr: CGFloat = 0
        for pt in points {
            let err = distance(pt, fitCenter) - fitRadius
            sumSqErr += err * err
        }
        let rmsErr = sqrt(sumSqErr / CGFloat(points.count))
        guard rmsErr / fitRadius < 0.09, rmsErr / diag < 0.075 else { return nil }

        let a1 = atan2(p1.y - fitCenter.y, p1.x - fitCenter.x)
        let a2 = atan2(p2.y - fitCenter.y, p2.x - fitCenter.x)
        let a3 = atan2(p3.y - fitCenter.y, p3.x - fitCenter.x)

        let cross = (p2.x - p1.x) * (p3.y - p2.y) - (p2.y - p1.y) * (p3.x - p2.x)
        let increasingAngle = cross > 0

        let sweep = angularSweep(from: a1, through: a2, to: a3, increasing: increasingAngle)
        // Must be roughly a semicircle (120° to 240°)
        guard sweep >= 120.0 * .pi / 180.0, sweep <= 240.0 * .pi / 180.0 else { return nil }

        // Ensure monotonic progression so S-curves don't match
        var prevAngle = a1
        var accumulated: CGFloat = 0
        for pt in points.dropFirst() {
            let a = atan2(pt.y - fitCenter.y, pt.x - fitCenter.x)
            var delta = a - prevAngle
            if delta > .pi { delta -= 2 * .pi }
            if delta < -.pi { delta += 2 * .pi }
            if increasingAngle && delta < -0.25 { return nil }
            if !increasingAngle && delta > 0.25 { return nil }
            accumulated += abs(delta)
            prevAngle = a
        }
        guard accumulated <= sweep * 1.25 else { return nil }

        // Snap to exact 180° semicircle centered on the chord midpoint, snapping chord near 45°/90°
        let chordCenter = CGPoint(x: (p1.x + p3.x) * 0.5, y: (p1.y + p3.y) * 0.5)
        let radius = max(fitRadius, distance(p1, p3) * 0.5)
        let rawStartAngle = atan2(p1.y - chordCenter.y, p1.x - chordCenter.x)
        let snappedStart = snapAngleIfNear45(rawStartAngle, thresholdDegrees: 7.0)
        return EstimatedShape(kind: .semicircle(
            center: chordCenter,
            radius: radius,
            startAngle: snappedStart,
            clockwise: !increasingAngle,
            closed: false
        ))
    }

    // MARK: - Closed Shapes (Circle, Closed Semicircle, Square, Rectangle, Triangle)

    private static func closedLoop(
        from points: [CGPoint],
        totalLength: CGFloat,
        diag: CGFloat,
        zoom: CGFloat
    ) -> [CGPoint]? {
        guard let first = points.first, let last = points.last else { return nil }
        let n = points.count
        let tailStart = (n * 3) / 4
        let earlyEnd = max(3, n / 4)

        var bestTailIdx = n - 1
        var bestTailDist = CGFloat.greatestFiniteMagnitude
        for i in tailStart..<n {
            let d = distance(points[i], first)
            if d < bestTailDist {
                bestTailDist = d
                bestTailIdx = i
            }
        }

        var bestHeadIdx = 0
        var bestHeadDist = CGFloat.greatestFiniteMagnitude
        for i in 0..<earlyEnd {
            let d = distance(points[i], last)
            if d < bestHeadDist {
                bestHeadDist = d
                bestHeadIdx = i
            }
        }

        let endToEnd = distance(first, last)
        let closeLimit = max(22.0 / zoom, 0.22 * diag)

        // Trim overshoot tail if the stroke passed much closer to `first` (or `last`) before ending
        if bestTailIdx < n - 2, bestTailDist <= closeLimit, bestTailDist < endToEnd * 0.6, totalLength > diag * 2.0 {
            let trimmed = Array(points[0...bestTailIdx])
            return trimmed.count >= 12 ? resample(trimmed, count: resampleCount) : nil
        }
        if bestHeadIdx > 1, bestHeadDist <= closeLimit, bestHeadDist < endToEnd * 0.6, totalLength > diag * 2.0 {
            let trimmed = Array(points[bestHeadIdx..<n])
            return trimmed.count >= 12 ? resample(trimmed, count: resampleCount) : nil
        }

        let threshold = max(24.0 / zoom, 0.28 * diag)
        if endToEnd <= threshold, endToEnd <= totalLength * 0.30 {
            return points
        }

        return nil
    }

    private static func recognizeClosed(
        _ points: [CGPoint],
        diag: CGFloat,
        zoom: CGFloat
    ) -> EstimatedShape? {
        let center = centroid(of: points)
        let ellipseFit = fitEllipsePCA(points: points, center: center)
        let ellipseErr = ellipseError(points: points, center: center, fit: ellipseFit)

        let vertices = simplifyClosedPolygon(points, center: center, diag: diag, zoom: zoom)

        // Generate 4-vertex and 3-vertex candidates by iteratively removing the flattest vertex
        let quadCandidate = reduceVertices(vertices, targetCount: 4)
        let quadErr = quadCandidate.map { polygonError(points: points, vertices: $0, diag: diag) } ?? .greatestFiniteMagnitude

        let triCandidate = reduceVertices(vertices, targetCount: 3)
        let triErr = triCandidate.map { polygonError(points: points, vertices: $0, diag: diag) } ?? .greatestFiniteMagnitude

        // 1. Square or Rectangle (4 corners must fit significantly better than 3 corners)
        if let quad = quadCandidate,
           quadErr < 0.13,
           quadErr < triErr * 0.75,
           let rectPoly = fitRectangleOrSquare(vertices: quad, center: center) {
            return EstimatedShape(kind: .polygon(rectPoly))
        }

        // 2. Closed Semicircle (D-shape: one flat chord + one 180° arc)
        if let closedSemi = recognizeClosedSemicircle(points, diag: diag, zoom: zoom) {
            return closedSemi
        }

        // 3. Triangle (no angle snapping)
        if let tri = triCandidate,
           triErr < 0.13,
           triErr < ellipseErr * 1.4 {
            return EstimatedShape(kind: .polygon(tri))
        }

        // 4. Circle (strict enough to never swallow squares/rectangles)
        if ellipseErr < 0.095, ellipseFit.rx > 4.0 / zoom, ellipseFit.ry > 4.0 / zoom {
            let ratio = ellipseFit.ry / ellipseFit.rx
            if ratio >= 0.70 {
                let r = (ellipseFit.rx + ellipseFit.ry) * 0.5
                return EstimatedShape(kind: .circle(center: center, radius: r))
            }
        }

        return nil
    }

    private static func recognizeClosedSemicircle(
        _ points: [CGPoint],
        diag: CGFloat,
        zoom: CGFloat
    ) -> EstimatedShape? {
        // Find the longest straight chord in the closed loop; the complement should be a 180° arc.
        let n = points.count
        guard n >= 24 else { return nil }

        // Test candidate split pairs separated by roughly 30%-48% of the loop (the flat base of a D-shape).
        var bestChordStart = 0
        var bestChordEnd = 0
        var bestScore: CGFloat = .greatestFiniteMagnitude

        let minSpan = n / 4
        let maxSpan = (n * 48) / 100
        let stride = max(1, n / 24)

        for i in Swift.stride(from: 0, to: n, by: stride) {
            for span in Swift.stride(from: minSpan, through: maxSpan, by: stride) {
                let j = (i + span) % n
                let a = points[i]
                let b = points[j]
                let chordLen = distance(a, b)
                guard chordLen >= 24.0 / zoom else { continue }

                // Measure straightness of segment i..j
                let dx = b.x - a.x
                let dy = b.y - a.y
                var maxCross: CGFloat = 0
                for step in 0...span {
                    let pt = points[(i + step) % n]
                    let cross = abs(dx * (a.y - pt.y) - (a.x - pt.x) * dy)
                    if cross > maxCross { maxCross = cross }
                }
                let lineRatio = (maxCross / chordLen) / chordLen
                guard lineRatio < 0.065 else { continue }

                // Measure circularity of the remaining arc around midpoint(a, b) with radius = chordLen / 2
                let mid = CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
                let radius = chordLen * 0.5
                let arcSpan = n - span
                var sumSq: CGFloat = 0
                for step in 0...arcSpan {
                    let pt = points[(j + step) % n]
                    let err = distance(pt, mid) - radius
                    sumSq += err * err
                }
                let arcRms = sqrt(sumSq / CGFloat(arcSpan + 1)) / radius
                let totalScore = lineRatio + arcRms
                if arcRms < 0.09, totalScore < bestScore {
                    bestScore = totalScore
                    bestChordStart = i
                    bestChordEnd = j
                }
            }
        }

        guard bestScore < 0.17 else { return nil }

        let a = points[bestChordStart]
        let b = points[bestChordEnd]
        let chordCenter = CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
        let radius = distance(a, b) * 0.5
        guard radius >= 14.0 / zoom, radius <= diag * 2.0 else { return nil }

        // Determine which side of (a -> b) the arc lies on
        let arcMidIdx = (bestChordEnd + (n - ((bestChordEnd - bestChordStart + n) % n)) / 2) % n
        let arcMid = points[arcMidIdx]
        let cross = (b.x - a.x) * (arcMid.y - a.y) - (b.y - a.y) * (arcMid.x - a.x)
        // Arc goes from b -> a around chordCenter; if cross > 0, arcMid is on +90° side of (b - a)
        let startAngle = snapAngleIfNear45(atan2(b.y - chordCenter.y, b.x - chordCenter.x), thresholdDegrees: 7.0)
        let clockwise = cross < 0

        return EstimatedShape(kind: .semicircle(
            center: chordCenter,
            radius: radius,
            startAngle: startAngle,
            clockwise: clockwise,
            closed: true
        ))
    }

    private static func reduceVertices(_ vertices: [CGPoint], targetCount: Int) -> [CGPoint]? {
        guard vertices.count >= targetCount else { return nil }
        var current = vertices
        while current.count > targetCount {
            var flattestIdx = 0
            var minCos = CGFloat.greatestFiniteMagnitude
            for i in 0..<current.count {
                let prev = current[(i + current.count - 1) % current.count]
                let curr = current[i]
                let next = current[(i + 1) % current.count]
                let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
                let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
                let l1 = hypot(v1.x, v1.y)
                let l2 = hypot(v2.x, v2.y)
                guard l1 > 1e-4, l2 > 1e-4 else {
                    flattestIdx = i
                    break
                }
                let cosAngle = (v1.x * v2.x + v1.y * v2.y) / (l1 * l2)
                if cosAngle < minCos {
                    minCos = cosAngle
                    flattestIdx = i
                }
            }
            current.remove(at: flattestIdx)
        }
        return current
    }

    static func snapPolygonNear45(_ vertices: [CGPoint], center: CGPoint, thresholdDegrees: CGFloat) -> [CGPoint] {
        guard vertices.count >= 3 else { return vertices }

        let step = CGFloat.pi / 4.0
        var bestDelta: CGFloat = 0
        var minAbsDelta = CGFloat.greatestFiniteMagnitude

        for i in 0..<vertices.count {
            let a = vertices[i]
            let b = vertices[(i + 1) % vertices.count]
            let angle = atan2(b.y - a.y, b.x - a.x)
            let snapped = (angle / step).rounded() * step
            let delta = snapped - angle
            if abs(delta) < minAbsDelta {
                minAbsDelta = abs(delta)
                bestDelta = delta
            }
        }

        let threshold = thresholdDegrees * .pi / 180.0
        guard minAbsDelta <= threshold else { return vertices }

        let cosA = cos(bestDelta)
        let sinA = sin(bestDelta)
        return vertices.map { v in
            let dx = v.x - center.x
            let dy = v.y - center.y
            return CGPoint(
                x: center.x + dx * cosA - dy * sinA,
                y: center.y + dx * sinA + dy * cosA
            )
        }
    }

    private static func fitRectangleOrSquare(vertices: [CGPoint], center: CGPoint) -> [CGPoint]? {
        guard vertices.count == 4 else { return nil }

        for i in 0..<4 {
            let prev = vertices[(i + 3) % 4]
            let curr = vertices[i]
            let next = vertices[(i + 1) % 4]
            let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
            let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
            let len1 = hypot(v1.x, v1.y)
            let len2 = hypot(v2.x, v2.y)
            guard len1 > 1e-4, len2 > 1e-4 else { return nil }
            let cosAngle = abs((v1.x * v2.x + v1.y * v2.y) / (len1 * len2))
            if cosAngle > sin(35.0 * .pi / 180.0) {
                return nil
            }
        }

        let e0 = CGPoint(x: vertices[1].x - vertices[0].x, y: vertices[1].y - vertices[0].y)
        let angle = snapAngleIfNear45(atan2(e0.y, e0.x), thresholdDegrees: 10.0)

        let cosA = cos(-angle)
        let sinA = sin(-angle)
        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude

        for v in vertices {
            let dx = v.x - center.x
            let dy = v.y - center.y
            let rx = dx * cosA - dy * sinA
            let ry = dx * sinA + dy * cosA
            minX = min(minX, rx)
            maxX = max(maxX, rx)
            minY = min(minY, ry)
            maxY = max(maxY, ry)
        }

        var w = maxX - minX
        var h = maxY - minY
        if min(w, h) / max(w, h) >= 0.85 {
            let side = (w + h) * 0.5
            w = side
            h = side
        }

        let hw = w * 0.5
        let hh = h * 0.5
        let localCorners = [
            CGPoint(x: -hw, y: -hh),
            CGPoint(x: hw, y: -hh),
            CGPoint(x: hw, y: hh),
            CGPoint(x: -hw, y: hh)
        ]

        let fwdCos = cos(angle)
        let fwdSin = sin(angle)
        return localCorners.map { p in
            CGPoint(
                x: center.x + p.x * fwdCos - p.y * fwdSin,
                y: center.y + p.x * fwdSin + p.y * fwdCos
            )
        }
    }

    // MARK: - Polygon Simplification & Errors

    private static func simplifyClosedPolygon(
        _ points: [CGPoint],
        center: CGPoint,
        diag: CGFloat,
        zoom: CGFloat
    ) -> [CGPoint] {
        guard points.count >= 4 else { return points }

        let anchorIdx = points.indices.max { distance(center, points[$0]) < distance(center, points[$1]) } ?? 0
        let rotated = Array(points[anchorIdx...]) + Array(points[..<anchorIdx]) + [points[anchorIdx]]

        let epsilon = max(6.0 / zoom, 0.036 * diag)
        var simplified = rdp(rotated, epsilon: epsilon)
        if simplified.count > 1 {
            simplified.removeLast()
        }

        let minEdge = max(12.0 / zoom, 0.11 * diag)
        var merged: [CGPoint] = []
        for pt in simplified {
            if let last = merged.last, distance(last, pt) < minEdge {
                merged[merged.count - 1] = CGPoint(x: (last.x + pt.x) * 0.5, y: (last.y + pt.y) * 0.5)
            } else {
                merged.append(pt)
            }
        }
        if merged.count > 2, distance(merged[0], merged[merged.count - 1]) < minEdge {
            merged[0] = CGPoint(
                x: (merged[0].x + merged[merged.count - 1].x) * 0.5,
                y: (merged[0].y + merged[merged.count - 1].y) * 0.5
            )
            merged.removeLast()
        }

        let maxInteriorCos = cos(155.0 * .pi / 180.0)
        var changed = true
        while changed && merged.count > 3 {
            changed = false
            for i in 0..<merged.count {
                let prev = merged[(i + merged.count - 1) % merged.count]
                let curr = merged[i]
                let next = merged[(i + 1) % merged.count]
                let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
                let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
                let l1 = hypot(v1.x, v1.y)
                let l2 = hypot(v2.x, v2.y)
                if l1 > 1e-4 && l2 > 1e-4 {
                    let cosAngle = (v1.x * v2.x + v1.y * v2.y) / (l1 * l2)
                    if cosAngle < maxInteriorCos {
                        merged.remove(at: i)
                        changed = true
                        break
                    }
                }
            }
        }

        return merged
    }

    private static func rdp(_ points: [CGPoint], epsilon: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var result: [CGPoint] = [points[0]]
        result.reserveCapacity(points.count / 4 + 2)
        rdpRange(points, start: 0, end: points.count - 1, epsilon: epsilon, into: &result)
        return result
    }

    private static func rdpRange(
        _ points: [CGPoint],
        start: Int,
        end: Int,
        epsilon: CGFloat,
        into result: inout [CGPoint]
    ) {
        guard end - start > 1 else {
            result.append(points[end])
            return
        }
        let first = points[start]
        let last = points[end]
        let dx = last.x - first.x
        let dy = last.y - first.y
        let len = hypot(dx, dy)

        var maxDist: CGFloat = 0
        var maxIdx = start
        if len > 1e-6 {
            let invLen = 1.0 / len
            for i in (start + 1)..<end {
                let p = points[i]
                let d = abs(dx * (first.y - p.y) - (first.x - p.x) * dy) * invLen
                if d > maxDist {
                    maxDist = d
                    maxIdx = i
                }
            }
        } else {
            for i in (start + 1)..<end {
                let d = distance(points[i], first)
                if d > maxDist {
                    maxDist = d
                    maxIdx = i
                }
            }
        }

        if maxDist > epsilon {
            rdpRange(points, start: start, end: maxIdx, epsilon: epsilon, into: &result)
            rdpRange(points, start: maxIdx, end: end, epsilon: epsilon, into: &result)
        } else {
            result.append(last)
        }
    }

    private static func polygonError(points: [CGPoint], vertices: [CGPoint], diag: CGFloat) -> CGFloat {
        guard vertices.count >= 3, diag > 1e-4 else { return .greatestFiniteMagnitude }
        var sumSq: CGFloat = 0
        for pt in points {
            var bestSq = CGFloat.greatestFiniteMagnitude
            for i in 0..<vertices.count {
                let a = vertices[i]
                let b = vertices[(i + 1) % vertices.count]
                let dSq = segmentDistanceSquared(pt, from: a, to: b)
                if dSq < bestSq { bestSq = dSq }
            }
            sumSq += bestSq
        }
        return sqrt(sumSq / CGFloat(points.count)) / (diag * 0.5)
    }

    // MARK: - PCA Circle Fit

    private struct EllipseFit {
        let rx: CGFloat
        let ry: CGFloat
        let angle: CGFloat
    }

    private static func fitEllipsePCA(points: [CGPoint], center: CGPoint) -> EllipseFit {
        var cxx: CGFloat = 0
        var cyy: CGFloat = 0
        var cxy: CGFloat = 0
        let n = CGFloat(points.count)
        for pt in points {
            let dx = pt.x - center.x
            let dy = pt.y - center.y
            cxx += dx * dx
            cyy += dy * dy
            cxy += dx * dy
        }
        cxx /= n
        cyy /= n
        cxy /= n

        let trace = cxx + cyy
        let diff = cxx - cyy
        let disc = sqrt(diff * diff + 4.0 * cxy * cxy)
        let lambda1 = max(0, (trace + disc) * 0.5)
        let lambda2 = max(0, (trace - disc) * 0.5)
        let angle = 0.5 * atan2(2.0 * cxy, diff)

        return EllipseFit(
            rx: sqrt(2.0 * lambda1),
            ry: sqrt(2.0 * lambda2),
            angle: angle
        )
    }

    private static func ellipseError(points: [CGPoint], center: CGPoint, fit: EllipseFit) -> CGFloat {
        guard fit.rx > 1e-4, fit.ry > 1e-4 else { return .greatestFiniteMagnitude }
        let cosA = cos(-fit.angle)
        let sinA = sin(-fit.angle)
        var sumSq: CGFloat = 0
        for pt in points {
            let dx = pt.x - center.x
            let dy = pt.y - center.y
            let u = dx * cosA - dy * sinA
            let v = dx * sinA + dy * cosA
            let normR = hypot(u / fit.rx, v / fit.ry)
            let err = normR - 1.0
            sumSq += err * err
        }
        return sqrt(sumSq / CGFloat(points.count))
    }

    // MARK: - Geometry Helpers

    static func snapLineEndpoint(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = hypot(dx, dy)
        guard len > 1e-4 else { return end }
        let angle = snapAngleIfNear45(atan2(dy, dx), thresholdDegrees: 7.0)
        return CGPoint(x: start.x + cos(angle) * len, y: start.y + sin(angle) * len)
    }

    static func snapAngleIfNear45(_ angle: CGFloat, thresholdDegrees: CGFloat) -> CGFloat {
        let step = CGFloat.pi / 4.0
        let nearest = (angle / step).rounded() * step
        let threshold = thresholdDegrees * .pi / 180.0
        return abs(angle - nearest) <= threshold ? nearest : angle
    }

    static func centroid(of points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        var sx: CGFloat = 0
        var sy: CGFloat = 0
        for p in points {
            sx += p.x
            sy += p.y
        }
        let inv = 1.0 / CGFloat(points.count)
        return CGPoint(x: sx * inv, y: sy * inv)
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(b.x - a.x, b.y - a.y)
    }

    private static func arcLength(of points: [CGPoint]) -> CGFloat {
        guard points.count > 1 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<points.count {
            total += distance(points[i - 1], points[i])
        }
        return total
    }

    private static func resample(_ points: [CGPoint], count: Int) -> [CGPoint] {
        guard points.count > 1, count > 1 else { return points }
        let total = arcLength(of: points)
        guard total > 1e-4 else { return points }

        let step = total / CGFloat(count - 1)
        var result: [CGPoint] = [points[0]]
        result.reserveCapacity(count)

        var accumulated: CGFloat = 0
        var prev = points[0]
        var i = 1
        while i < points.count {
            let curr = points[i]
            let d = distance(prev, curr)
            if accumulated + d >= step {
                let t = (step - accumulated) / d
                let interpolated = CGPoint(x: prev.x + t * (curr.x - prev.x), y: prev.y + t * (curr.y - prev.y))
                result.append(interpolated)
                prev = interpolated
                accumulated = 0
            } else {
                accumulated += d
                prev = curr
                i += 1
            }
        }
        while result.count < count {
            result.append(points[points.count - 1])
        }
        return result
    }

    private static func boundingBox(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func perpendicularDistance(_ p: CGPoint, from a: CGPoint, to b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 1e-6 else { return distance(p, a) }
        return abs(dx * (a.y - p.y) - (a.x - p.x) * dy) / len
    }

    private static func segmentDistanceSquared(_ p: CGPoint, from a: CGPoint, to b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 1e-8 else {
            let ex = p.x - a.x
            let ey = p.y - a.y
            return ex * ex + ey * ey
        }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let rx = p.x - (a.x + t * dx)
        let ry = p.y - (a.y + t * dy)
        return rx * rx + ry * ry
    }

    private static func maxPerpendicularDistance(of points: [CGPoint], from a: CGPoint, to b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 1e-6 else {
            return points.reduce(0) { max($0, distance($1, a)) }
        }
        let maxCross = points.reduce(0 as CGFloat) { best, p in
            max(best, abs(dx * (a.y - p.y) - (a.x - p.x) * dy))
        }
        return maxCross / len
    }

    private static func circumcircle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> (CGPoint, CGFloat)? {
        let d = 2.0 * (a.x * (b.y - c.y) + b.x * (c.y - a.y) + c.x * (a.y - b.y))
        guard abs(d) > 1e-4 else { return nil }
        let aSq = a.x * a.x + a.y * a.y
        let bSq = b.x * b.x + b.y * b.y
        let cSq = c.x * c.x + c.y * c.y
        let ux = (aSq * (b.y - c.y) + bSq * (c.y - a.y) + cSq * (a.y - b.y)) / d
        let uy = (aSq * (c.x - b.x) + bSq * (a.x - c.x) + cSq * (b.x - a.x)) / d
        let center = CGPoint(x: ux, y: uy)
        return (center, distance(center, a))
    }

    private static func angularSweep(from a1: CGFloat, through a2: CGFloat, to a3: CGFloat, increasing: Bool) -> CGFloat {
        func positiveMod(_ x: CGFloat) -> CGFloat {
            let twoPi = 2.0 * CGFloat.pi
            let r = x.truncatingRemainder(dividingBy: twoPi)
            return r >= 0 ? r : r + twoPi
        }
        let s12 = increasing ? positiveMod(a2 - a1) : positiveMod(a1 - a2)
        let s23 = increasing ? positiveMod(a3 - a2) : positiveMod(a2 - a3)
        return s12 + s23
    }
}
