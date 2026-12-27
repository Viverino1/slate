import CoreGraphics
import Metal
import QuartzCore
import UIKit

// MARK: - GPU Shared Structs (aligned with CanvasShaders.metal)

private struct CanvasUniforms {
    var viewportSize: SIMD2<Float>
    var gridPhase: SIMD2<Float>
    var zoom: Float
    var scale: Float
    var invScale: Float
    var gridSpacing: Float
    var gridRadius: Float
    var backgroundStyle: UInt32
    var bgColor: SIMD4<Float>
    var gridColor: SIMD4<Float>
}

private struct StrokeDrawUniforms {
    var originInView: SIMD2<Float>
    var pad0: SIMD2<Float> = .zero
    var color: SIMD4<Float>
    var worldMatCol0: SIMD2<Float>
    var worldMatCol1: SIMD2<Float>
    var radius: Float
    var strokeID: Float
    var pad1: SIMD2<Float> = .zero
}

private struct PenSegmentGPU {
    var p0: SIMD2<Float>
    var p1: SIMD2<Float>
}

private struct ActiveHighlighterUniforms {
    var originInView: SIMD2<Float>
    var nibOriginInWorld: SIMD2<Float>
    var nibFwdCol0: SIMD2<Float>
    var nibFwdCol1: SIMD2<Float>
    var worldMatCol0: SIMD2<Float>
    var worldMatCol1: SIMD2<Float>
    var color: SIMD4<Float>
    var zoom: Float
    var scale: Float
    var nibRadius: Float
    var pad0: Float = 0
}

private struct IndicatorUniforms {
    var originInView: SIMD2<Float>
    var worldMatCol0: SIMD2<Float>
    var worldMatCol1: SIMD2<Float>
    var center: SIMD2<Float>
    var halfSize: SIMD2<Float>
    var fillColor: SIMD4<Float>
    var strokeColor: SIMD4<Float>
    var radius: Float
    var strokeHalfWidth: Float
    var zoom: Float
    var scale: Float
}

// MARK: - Growable Shared Metal Buffer Arena

private final class MetalBufferArena<Element> {
    private let device: MTLDevice
    private(set) var buffer: MTLBuffer?
    private(set) var capacity: Int = 0
    private(set) var count: Int = 0

    init(device: MTLDevice, initialCapacity: Int = 4096) {
        self.device = device
        ensureCapacity(initialCapacity)
    }

    func reset() {
        count = 0
    }

    @discardableResult
    func append(_ elements: [Element]) -> Range<Int> {
        guard !elements.isEmpty else { return count..<count }
        let start = count
        let needed = count + elements.count
        if needed > capacity {
            ensureCapacity(max(needed, capacity * 2))
        }
        guard let buffer else { return 0..<0 }
        let ptr = buffer.contents().assumingMemoryBound(to: Element.self)
        elements.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            ptr.advanced(by: start).update(from: base, count: elements.count)
        }
        count = needed
        return start..<needed
    }

    private func ensureCapacity(_ minCapacity: Int) {
        let newCap = max(minCapacity, 1024)
        let byteSize = newCap * MemoryLayout<Element>.stride
        guard let next = device.makeBuffer(length: byteSize, options: .storageModeShared) else { return }
        if let old = buffer, count > 0 {
            memcpy(next.contents(), old.contents(), count * MemoryLayout<Element>.stride)
        }
        buffer = next
        capacity = newCap
    }
}

// MARK: - Path Flattening & Tessellation

private enum MetalGeometryBuilder {
    static let curveFlatness: CGFloat = 0.05
    private static let maxSubdivideDepth = 8

    static func flattenQuadratic(p0: CGPoint, p1: CGPoint, p2: CGPoint,
                                 flatness: CGFloat, depth: Int = 0,
                                 append: (CGPoint) -> Void) {
        let mx = (p0.x + 2 * p1.x + p2.x) * 0.25
        let my = (p0.y + 2 * p1.y + p2.y) * 0.25
        let lx = (p0.x + p2.x) * 0.5
        let ly = (p0.y + p2.y) * 0.5
        let err = hypot(mx - lx, my - ly)
        if err <= flatness || depth >= maxSubdivideDepth {
            append(p2)
            return
        }
        let q01 = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
        let q12 = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)
        let mid = CGPoint(x: (q01.x + q12.x) * 0.5, y: (q01.y + q12.y) * 0.5)
        flattenQuadratic(p0: p0, p1: q01, p2: mid, flatness: flatness, depth: depth + 1, append: append)
        flattenQuadratic(p0: mid, p1: q12, p2: p2, flatness: flatness, depth: depth + 1, append: append)
    }

    static func flattenCubic(p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint,
                             flatness: CGFloat, depth: Int = 0,
                             append: (CGPoint) -> Void) {
        let d1 = perpendicularDistance(p1, from: p0, to: p3)
        let d2 = perpendicularDistance(p2, from: p0, to: p3)
        if max(d1, d2) <= flatness || depth >= maxSubdivideDepth {
            append(p3)
            return
        }
        let p01 = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
        let p12 = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)
        let p23 = CGPoint(x: (p2.x + p3.x) * 0.5, y: (p2.y + p3.y) * 0.5)
        let p012 = CGPoint(x: (p01.x + p12.x) * 0.5, y: (p01.y + p12.y) * 0.5)
        let p123 = CGPoint(x: (p12.x + p23.x) * 0.5, y: (p12.y + p23.y) * 0.5)
        let mid = CGPoint(x: (p012.x + p123.x) * 0.5, y: (p012.y + p123.y) * 0.5)
        flattenCubic(p0: p0, p1: p01, p2: p012, p3: mid, flatness: flatness, depth: depth + 1, append: append)
        flattenCubic(p0: mid, p1: p123, p2: p23, p3: p3, flatness: flatness, depth: depth + 1, append: append)
    }

    private static func perpendicularDistance(_ p: CGPoint, from a: CGPoint, to b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 1e-6 else { return hypot(p.x - a.x, p.y - a.y) }
        return abs(dx * (a.y - p.y) - (a.x - p.x) * dy) / len
    }

    static func buildPenSegments(from path: CGPath, origin: CGPoint) -> [PenSegmentGPU] {
        var segments: [PenSegmentGPU] = []
        var currentSubpathCount = 0
        var subpathStart: CGPoint = .zero
        var currentPoint: CGPoint = .zero

        func toLocal(_ pt: CGPoint) -> SIMD2<Float> {
            SIMD2<Float>(Float(pt.x - origin.x), Float(pt.y - origin.y))
        }

        func addPoint(_ next: CGPoint) {
            segments.append(PenSegmentGPU(p0: toLocal(currentPoint), p1: toLocal(next)))
            currentPoint = next
            currentSubpathCount += 1
        }

        path.applyWithBlock { ptr in
            let el = ptr.pointee
            switch el.type {
            case .moveToPoint:
                if currentSubpathCount == 1 {
                    let p = toLocal(currentPoint)
                    segments.append(PenSegmentGPU(p0: p, p1: p))
                }
                let pt = el.points[0]
                subpathStart = pt
                currentPoint = pt
                currentSubpathCount = 1
            case .addLineToPoint:
                addPoint(el.points[0])
            case .addQuadCurveToPoint:
                flattenQuadratic(p0: currentPoint, p1: el.points[0], p2: el.points[1], flatness: curveFlatness) { pt in
                    addPoint(pt)
                }
            case .addCurveToPoint:
                flattenCubic(p0: currentPoint, p1: el.points[0], p2: el.points[1], p3: el.points[2], flatness: curveFlatness) { pt in
                    addPoint(pt)
                }
            case .closeSubpath:
                if currentPoint != subpathStart {
                    addPoint(subpathStart)
                }
            @unknown default:
                break
            }
        }
        if currentSubpathCount == 1 {
            let p = toLocal(currentPoint)
            segments.append(PenSegmentGPU(p0: p, p1: p))
        }
        return segments
    }

    static func buildHighlighterTriangles(from path: CGPath, origin: CGPoint) -> (vertices: [SIMD2<Float>], localBounds: SIMD4<Float>) {
        var vertices: [SIMD2<Float>] = []
        var loop: [SIMD2<Float>] = []
        var currentPoint: CGPoint = .zero
        var minX: Float = .greatestFiniteMagnitude
        var minY: Float = .greatestFiniteMagnitude
        var maxX: Float = -.greatestFiniteMagnitude
        var maxY: Float = -.greatestFiniteMagnitude

        func toLocal(_ pt: CGPoint) -> SIMD2<Float> {
            let v = SIMD2<Float>(Float(pt.x - origin.x), Float(pt.y - origin.y))
            minX = min(minX, v.x)
            minY = min(minY, v.y)
            maxX = max(maxX, v.x)
            maxY = max(maxY, v.y)
            return v
        }

        func flushLoop() {
            guard loop.count >= 3 else {
                loop.removeAll(keepingCapacity: true)
                return
            }
            let anchor = loop[0]
            for i in 1..<(loop.count - 1) {
                vertices.append(anchor)
                vertices.append(loop[i])
                vertices.append(loop[i + 1])
            }
            loop.removeAll(keepingCapacity: true)
        }

        path.applyWithBlock { ptr in
            let el = ptr.pointee
            switch el.type {
            case .moveToPoint:
                flushLoop()
                let pt = el.points[0]
                currentPoint = pt
                loop.append(toLocal(pt))
            case .addLineToPoint:
                let pt = el.points[0]
                currentPoint = pt
                loop.append(toLocal(pt))
            case .addQuadCurveToPoint:
                flattenQuadratic(p0: currentPoint, p1: el.points[0], p2: el.points[1], flatness: curveFlatness) { pt in
                    loop.append(toLocal(pt))
                }
                currentPoint = el.points[1]
            case .addCurveToPoint:
                flattenCubic(p0: currentPoint, p1: el.points[0], p2: el.points[1], p3: el.points[2], flatness: curveFlatness) { pt in
                    loop.append(toLocal(pt))
                }
                currentPoint = el.points[2]
            case .closeSubpath:
                flushLoop()
            @unknown default:
                break
            }
        }
        flushLoop()

        if minX > maxX {
            return ([], .zero)
        }
        let bounds = SIMD4<Float>(minX - 1.0, minY - 1.0, maxX + 1.0, maxY + 1.0)
        return (vertices, bounds)
    }

    static func buildDashedSegments(along points: [CGPoint], origin: CGPoint,
                                    dashLength: CGFloat, gapLength: CGFloat,
                                    closed: Bool = false) -> [PenSegmentGPU] {
        guard points.count >= 2, dashLength > 1e-5, gapLength > 1e-5 else { return [] }
        var segments: [PenSegmentGPU] = []
        let totalVertices = closed ? points.count + 1 : points.count
        let patternLen = dashLength + gapLength
        var phase: CGFloat = 0

        func toLocal(_ pt: CGPoint) -> SIMD2<Float> {
            SIMD2<Float>(Float(pt.x - origin.x), Float(pt.y - origin.y))
        }

        for idx in 0..<(totalVertices - 1) {
            let a = points[idx % points.count]
            let b = points[(idx + 1) % points.count]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let segLen = hypot(dx, dy)
            guard segLen > 1e-5 else { continue }
            var pos: CGFloat = 0
            while pos < segLen {
                if phase < dashLength {
                    let step = max(1e-5, dashLength - phase)
                    let nextPos = min(segLen, pos + step)
                    guard nextPos > pos else { break }
                    let t0 = pos / segLen
                    let t1 = nextPos / segLen
                    let p0 = CGPoint(x: a.x + dx * t0, y: a.y + dy * t0)
                    let p1 = CGPoint(x: a.x + dx * t1, y: a.y + dy * t1)
                    segments.append(PenSegmentGPU(p0: toLocal(p0), p1: toLocal(p1)))
                    let consumed = nextPos - pos
                    pos = nextPos
                    phase = nextPos < segLen ? dashLength : phase + consumed
                } else {
                    let step = max(1e-5, patternLen - phase)
                    let nextPos = min(segLen, pos + step)
                    guard nextPos > pos else { break }
                    let consumed = nextPos - pos
                    pos = nextPos
                    phase = nextPos < segLen ? 0 : phase + consumed
                }
                if phase >= patternLen - 1e-9 { phase = 0 }
            }
        }
        return segments
    }

    static func buildRoundedRectPerimeterPoints(rect: CGRect, cornerRadius: CGFloat) -> [CGPoint] {
        let r = min(cornerRadius, min(rect.width, rect.height) * 0.5)
        guard r > 1e-4 else {
            return [
                CGPoint(x: rect.minX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.maxY),
                CGPoint(x: rect.minX, y: rect.maxY)
            ]
        }
        var pts: [CGPoint] = []
        let stepsPerCorner = 6
        let corners: [(center: CGPoint, startAngle: CGFloat)] = [
            (CGPoint(x: rect.maxX - r, y: rect.minY + r), -.pi * 0.5),
            (CGPoint(x: rect.maxX - r, y: rect.maxY - r), 0),
            (CGPoint(x: rect.minX + r, y: rect.maxY - r), .pi * 0.5),
            (CGPoint(x: rect.minX + r, y: rect.minY + r), .pi)
        ]
        for (center, start) in corners {
            for s in 0...stepsPerCorner {
                let a = start + (.pi * 0.5) * CGFloat(s) / CGFloat(stepsPerCorner)
                pts.append(CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r))
            }
        }
        return pts
    }
}

// MARK: - Incremental Active Stroke State

struct IncrementalStrokeCurveCache {
    private(set) var pointCount: Int = 0
    private(set) var origin: CGPoint = .zero
    private(set) var finalizedWorldSegments: [SIMD4<Float>] = []
    private(set) var trailingWorldSegment: SIMD4<Float>?
    private(set) var finalizedNibSegments: [SIMD4<Float>] = []
    private(set) var trailingNibSegment: SIMD4<Float>?
    private(set) var nibTransform: CGAffineTransform = .identity
    private(set) var nibInverse: CGAffineTransform = .identity
    private(set) var nibOrigin: CGPoint = .zero

    mutating func reset(nibTransform: CGAffineTransform?) {
        pointCount = 0
        origin = .zero
        finalizedWorldSegments.removeAll(keepingCapacity: true)
        trailingWorldSegment = nil
        finalizedNibSegments.removeAll(keepingCapacity: true)
        trailingNibSegment = nil
        if let nibTransform {
            self.nibTransform = nibTransform
            self.nibInverse = nibTransform.inverted()
        } else {
            self.nibTransform = .identity
            self.nibInverse = .identity
        }
        nibOrigin = .zero
    }

    mutating func update(points: [CGPoint], hasNib: Bool) {
        let count = points.count
        guard count > 0 else {
            pointCount = 0
            finalizedWorldSegments.removeAll(keepingCapacity: true)
            trailingWorldSegment = nil
            finalizedNibSegments.removeAll(keepingCapacity: true)
            trailingNibSegment = nil
            return
        }

        if count < pointCount {
            pointCount = 0
            finalizedWorldSegments.removeAll(keepingCapacity: true)
            trailingWorldSegment = nil
            finalizedNibSegments.removeAll(keepingCapacity: true)
            trailingNibSegment = nil
        }

        if pointCount == 0 {
            origin = points[0]
            if hasNib {
                nibOrigin = origin.applying(nibInverse)
            }
        }

        if count == 1 {
            let p0 = toLocalWorld(points[0])
            trailingWorldSegment = SIMD4<Float>(p0.x, p0.y, p0.x, p0.y)
            if hasNib {
                let n0 = toLocalNib(points[0])
                trailingNibSegment = SIMD4<Float>(n0.x, n0.y, n0.x, n0.y)
            }
            pointCount = 1
            return
        }

        if count == 2 {
            let p0 = toLocalWorld(points[0])
            let p1 = toLocalWorld(points[1])
            trailingWorldSegment = SIMD4<Float>(p0.x, p0.y, p1.x, p1.y)
            if hasNib {
                let n0 = toLocalNib(points[0])
                let n1 = toLocalNib(points[1])
                trailingNibSegment = SIMD4<Float>(n0.x, n0.y, n1.x, n1.y)
            }
            pointCount = 2
            return
        }

        // Points 0...(count-2) produce finalized quadratic curves matching InfiniteCanvasView.smoothPath.
        let startIndex = max(1, pointCount - 1)
        if startIndex < count - 1 {
            for idx in startIndex..<(count - 1) {
                let startPt: CGPoint
                if idx == 1 {
                    startPt = points[0]
                } else {
                    let prev = points[idx - 1]
                    let curr = points[idx]
                    startPt = CGPoint(x: (prev.x + curr.x) * 0.5, y: (prev.y + curr.y) * 0.5)
                }
                let ctrl = points[idx]
                let next = points[idx + 1]
                let endPt = CGPoint(x: (ctrl.x + next.x) * 0.5, y: (ctrl.y + next.y) * 0.5)

                var prevW = toLocalWorld(startPt)
                MetalGeometryBuilder.flattenQuadratic(p0: startPt, p1: ctrl, p2: endPt,
                                                      flatness: MetalGeometryBuilder.curveFlatness) { pt in
                    let curW = toLocalWorld(pt)
                    finalizedWorldSegments.append(SIMD4<Float>(prevW.x, prevW.y, curW.x, curW.y))
                    prevW = curW
                }

                if hasNib {
                    let ns = startPt.applying(nibInverse)
                    let nc = ctrl.applying(nibInverse)
                    let ne = endPt.applying(nibInverse)
                    var prevN = SIMD2<Float>(Float(ns.x - nibOrigin.x), Float(ns.y - nibOrigin.y))
                    MetalGeometryBuilder.flattenQuadratic(p0: ns, p1: nc, p2: ne,
                                                          flatness: MetalGeometryBuilder.curveFlatness) { pt in
                        let curN = SIMD2<Float>(Float(pt.x - nibOrigin.x), Float(pt.y - nibOrigin.y))
                        finalizedNibSegments.append(SIMD4<Float>(prevN.x, prevN.y, curN.x, curN.y))
                        prevN = curN
                    }
                }
            }
        }

        let prev = points[count - 2]
        let last = points[count - 1]
        let mid = CGPoint(x: (prev.x + last.x) * 0.5, y: (prev.y + last.y) * 0.5)
        let mW = toLocalWorld(mid)
        let lW = toLocalWorld(last)
        trailingWorldSegment = SIMD4<Float>(mW.x, mW.y, lW.x, lW.y)
        if hasNib {
            let mN = toLocalNib(mid)
            let lN = toLocalNib(last)
            trailingNibSegment = SIMD4<Float>(mN.x, mN.y, lN.x, lN.y)
        }
        pointCount = count
    }

    private func toLocalWorld(_ pt: CGPoint) -> SIMD2<Float> {
        SIMD2<Float>(Float(pt.x - origin.x), Float(pt.y - origin.y))
    }

    private func toLocalNib(_ pt: CGPoint) -> SIMD2<Float> {
        let np = pt.applying(nibInverse)
        return SIMD2<Float>(Float(np.x - nibOrigin.x), Float(np.y - nibOrigin.y))
    }
}

// MARK: - Metal Renderer

final class CanvasMetalRenderer {
    struct StrokeInput {
        let path: CGPath
        let bounds: CGRect
        let color: UIColor
        let isHighlight: Bool
    }

    struct RenderState {
        var boundsSize: CGSize
        var contentOffset: CGPoint
        var worldOrigin: CGPoint
        var zoom: CGFloat
        var strokesVersion: UInt64
        var strokes: [StrokeInput]
        var selectedIndices: Set<Int>
        var selectionTransform: CGAffineTransform?
        var activePoints: [CGPoint]
        var activeColor: UIColor
        var activeNibTransform: CGAffineTransform?
        var estimatedShapePath: CGPath?
        var estimatedShapeHighlightOutline: CGPath?
        var eraserIndicator: (center: CGPoint, radius: CGFloat)?
        var lassoPoints: [CGPoint]
        var selectionFrame: InfiniteCanvasView.SelectionFrame?
        var bgColor: UIColor
        var backgroundStyle: CanvasBackground
        var gridColor: UIColor
        var gridSpacing: CGFloat
        var strokeWidth: CGFloat
    }

    private final class CachedStrokeEntry {
        let path: CGPath
        let origin: CGPoint
        let isHighlight: Bool
        let range: Range<Int>
        let localBounds: SIMD4<Float>

        init(path: CGPath, origin: CGPoint, isHighlight: Bool, range: Range<Int>, localBounds: SIMD4<Float>) {
            self.path = path
            self.origin = origin
            self.isHighlight = isHighlight
            self.range = range
            self.localBounds = localBounds
        }
    }

    private struct ViewportSignature: Equatable {
        let width: Int
        let height: Int
        let contentOffset: CGPoint
        let worldOrigin: CGPoint
        let zoom: CGFloat
        let backgroundStyle: CanvasBackground
        let strokesVersion: UInt64
    }

    let device: MTLDevice
    let supportsProgrammableBlending: Bool
    private let commandQueue: MTLCommandQueue
    private static let colorFormat: MTLPixelFormat = .bgra8Unorm
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    // Pipelines
    private let dotGridMSAA: MTLRenderPipelineState
    private let dotGrid1x: MTLRenderPipelineState
    private let blitMSAA: MTLRenderPipelineState
    private let blit1x: MTLRenderPipelineState
    private let penProgrammable: MTLRenderPipelineState?
    private let penFallbackMSAA: MTLRenderPipelineState
    private let highlighterStencilMSAA: MTLRenderPipelineState
    private let highlighterCoverMSAA: MTLRenderPipelineState
    private let activeHighlighterStencilMSAA: MTLRenderPipelineState
    private let activeHighlighterCoverMSAA: MTLRenderPipelineState
    private let circleIndicator1x: MTLRenderPipelineState
    private let circleIndicatorMSAA: MTLRenderPipelineState
    private let roundedRectFill1x: MTLRenderPipelineState
    private let roundedRectFillMSAA: MTLRenderPipelineState

    // Depth-Stencil States
    private let stencilWindingWrite: MTLDepthStencilState
    private let stencilReplaceOne: MTLDepthStencilState
    private let stencilCoverNotZeroAndZero: MTLDepthStencilState
    private let stencilCoverEqualOneAndZero: MTLDepthStencilState
    private let stencilNotEqualRefAndReplace: MTLDepthStencilState
    private let stencilDisabled: MTLDepthStencilState

    // Persistent Geometry Arenas & Stroke Cache
    private let penArena: MetalBufferArena<PenSegmentGPU>
    private let highlighterArena: MetalBufferArena<SIMD2<Float>>
    private var strokeCache: [ObjectIdentifier: CachedStrokeEntry] = [:]
    private var cachedEntriesVersion: UInt64 = .max
    private var resolvedEntries: [(entry: CachedStrokeEntry, bounds: CGRect, color: SIMD4<Float>, isHighlight: Bool)] = []
    private var cachedHighlightIndices: [Int] = []
    private var cachedPenIndices: [Int] = []

    // Dynamic Scratch Buffers
    private var scratchSegments: [PenSegmentGPU] = []

    // Offscreen Render Targets
    private var targetWidth: Int = 0
    private var targetHeight: Int = 0
    private var msaaColorTex: MTLTexture?
    private var msaaStencilTex: MTLTexture?
    private var savedBgTex: MTLTexture?
    private var strokeStateTex: MTLTexture?
    private var cachedCommittedTex: MTLTexture?
    private var cachedHighlighterBaseTex: MTLTexture?

    // Cache Invalidation Tracking
    private var committedCacheValid = false
    private var committedCacheExcludedSelected = false
    private var committedCacheSelectedSet: Set<Int> = []
    private var highlighterBaseCacheValid = false
    private var lastCacheSignature: ViewportSignature?
    private var lastSeenViewportSignature: ViewportSignature?
    private var consecutiveStaticViewportFrames = 0

    private let transientStorageMode: MTLStorageMode = {
        #if targetEnvironment(simulator)
        return .private
        #else
        return .memoryless
        #endif
    }()

    init?(device: MTLDevice) {
        self.device = device
        guard let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else {
            return nil
        }
        self.commandQueue = queue
        self.penArena = MetalBufferArena(device: device, initialCapacity: 8192)
        self.highlighterArena = MetalBufferArena(device: device, initialCapacity: 8192)

        guard let fullscreenVert = library.makeFunction(name: "fullscreenQuadVertex"),
              let dotGridFrag = library.makeFunction(name: "dotGridFragment"),
              let blitFrag = library.makeFunction(name: "blitTextureFragment"),
              let penProgVert = library.makeFunction(name: "penCapsuleVertex"),
              let penProgFrag = library.makeFunction(name: "penCapsuleProgrammableFragment"),
              let penFallVert = library.makeFunction(name: "penCapsuleFallbackVertex"),
              let penFallFrag = library.makeFunction(name: "penCapsuleFallbackFragment"),
              let hlStencilVert = library.makeFunction(name: "highlighterStencilVertex"),
              let hlCoverVert = library.makeFunction(name: "highlighterCoverVertex"),
              let hlCoverFrag = library.makeFunction(name: "highlighterCoverFragment"),
              let activeHlStencilVert = library.makeFunction(name: "activeHighlighterStencilVertex"),
              let activeHlStencilFrag = library.makeFunction(name: "activeHighlighterStencilFragment"),
              let activeHlCoverFrag = library.makeFunction(name: "activeHighlighterCoverFragment"),
              let indVert = library.makeFunction(name: "indicatorVertex"),
              let circleFrag = library.makeFunction(name: "circleIndicatorFragment"),
              let rrectFrag = library.makeFunction(name: "roundedRectFillFragment") else {
            return nil
        }

        let colorFormat = Self.colorFormat
        func make1xPipeline(vertex: MTLFunction, fragment: MTLFunction?, blend: Bool, writeAttachments12: Bool = false) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertex
            desc.fragmentFunction = fragment
            desc.rasterSampleCount = 1
            desc.colorAttachments[0].pixelFormat = colorFormat
            if blend {
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .add
                desc.colorAttachments[0].alphaBlendOperation = .add
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            if writeAttachments12 {
                desc.colorAttachments[1].pixelFormat = colorFormat
                desc.colorAttachments[2].pixelFormat = .rg32Float
            }
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        func makeMSAAPLine(vertex: MTLFunction, fragment: MTLFunction?, blend: Bool, writeColor: Bool = true, stencil: Bool = true) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertex
            desc.fragmentFunction = fragment
            desc.rasterSampleCount = 4
            desc.colorAttachments[0].pixelFormat = colorFormat
            desc.colorAttachments[0].writeMask = writeColor ? .all : []
            if blend && writeColor {
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .add
                desc.colorAttachments[0].alphaBlendOperation = .add
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            if stencil {
                desc.stencilAttachmentPixelFormat = .stencil8
            }
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        do {
            // Try programmable blending first; if Simulator or GPU doesn't support it, penProgrammable stays nil and MSAA fallback is used.
            let progDesc = MTLRenderPipelineDescriptor()
            progDesc.vertexFunction = penProgVert
            progDesc.fragmentFunction = penProgFrag
            progDesc.rasterSampleCount = 1
            progDesc.colorAttachments[0].pixelFormat = colorFormat
            progDesc.colorAttachments[1].pixelFormat = colorFormat
            progDesc.colorAttachments[2].pixelFormat = .rg32Float
            let progPipe = try? device.makeRenderPipelineState(descriptor: progDesc)
            self.penProgrammable = progPipe
            self.supportsProgrammableBlending = progPipe != nil

            let use3Att = progPipe != nil
            if use3Att {
                func make1x3Att(vertex: MTLFunction, fragment: MTLFunction, blend: Bool) throws -> MTLRenderPipelineState {
                    let desc = MTLRenderPipelineDescriptor()
                    desc.vertexFunction = vertex
                    desc.fragmentFunction = fragment
                    desc.rasterSampleCount = 1
                    desc.colorAttachments[0].pixelFormat = colorFormat
                    if blend {
                        desc.colorAttachments[0].isBlendingEnabled = true
                        desc.colorAttachments[0].rgbBlendOperation = .add
                        desc.colorAttachments[0].alphaBlendOperation = .add
                        desc.colorAttachments[0].sourceRGBBlendFactor = .one
                        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                        desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                    }
                    desc.colorAttachments[1].pixelFormat = colorFormat
                    desc.colorAttachments[1].writeMask = []
                    desc.colorAttachments[2].pixelFormat = .rg32Float
                    desc.colorAttachments[2].writeMask = []
                    return try device.makeRenderPipelineState(descriptor: desc)
                }
                self.dotGrid1x = try make1x3Att(vertex: fullscreenVert, fragment: dotGridFrag, blend: false)
                self.blit1x = try make1x3Att(vertex: fullscreenVert, fragment: blitFrag, blend: false)
                self.circleIndicator1x = try make1x3Att(vertex: indVert, fragment: circleFrag, blend: true)
                self.roundedRectFill1x = try make1x3Att(vertex: indVert, fragment: rrectFrag, blend: true)
            } else {
                self.dotGrid1x = try make1xPipeline(vertex: fullscreenVert, fragment: dotGridFrag, blend: false)
                self.blit1x = try make1xPipeline(vertex: fullscreenVert, fragment: blitFrag, blend: false)
                self.circleIndicator1x = try make1xPipeline(vertex: indVert, fragment: circleFrag, blend: true)
                self.roundedRectFill1x = try make1xPipeline(vertex: indVert, fragment: rrectFrag, blend: true)
            }

            self.dotGridMSAA = try makeMSAAPLine(vertex: fullscreenVert, fragment: dotGridFrag, blend: false)
            self.blitMSAA = try makeMSAAPLine(vertex: fullscreenVert, fragment: blitFrag, blend: false)
            self.penFallbackMSAA = try makeMSAAPLine(vertex: penFallVert, fragment: penFallFrag, blend: true)
            self.highlighterStencilMSAA = try makeMSAAPLine(vertex: hlStencilVert, fragment: nil, blend: false, writeColor: false)
            self.highlighterCoverMSAA = try makeMSAAPLine(vertex: hlCoverVert, fragment: hlCoverFrag, blend: true)
            self.activeHighlighterStencilMSAA = try makeMSAAPLine(vertex: activeHlStencilVert, fragment: activeHlStencilFrag, blend: false, writeColor: false)
            self.activeHighlighterCoverMSAA = try makeMSAAPLine(vertex: fullscreenVert, fragment: activeHlCoverFrag, blend: true)
            self.circleIndicatorMSAA = try makeMSAAPLine(vertex: indVert, fragment: circleFrag, blend: true)
            self.roundedRectFillMSAA = try makeMSAAPLine(vertex: indVert, fragment: rrectFrag, blend: true)
        } catch {
            return nil
        }

        // Stencil states
        let windingDesc = MTLDepthStencilDescriptor()
        let frontWinding = MTLStencilDescriptor()
        frontWinding.stencilCompareFunction = .always
        frontWinding.depthStencilPassOperation = .incrementWrap
        let backWinding = MTLStencilDescriptor()
        backWinding.stencilCompareFunction = .always
        backWinding.depthStencilPassOperation = .decrementWrap
        windingDesc.frontFaceStencil = frontWinding
        windingDesc.backFaceStencil = backWinding
        guard let dsWinding = device.makeDepthStencilState(descriptor: windingDesc) else { return nil }
        self.stencilWindingWrite = dsWinding

        let replaceDesc = MTLDepthStencilDescriptor()
        let replaceOp = MTLStencilDescriptor()
        replaceOp.stencilCompareFunction = .always
        replaceOp.depthStencilPassOperation = .replace
        replaceDesc.frontFaceStencil = replaceOp
        replaceDesc.backFaceStencil = replaceOp
        guard let dsReplace = device.makeDepthStencilState(descriptor: replaceDesc) else { return nil }
        self.stencilReplaceOne = dsReplace

        let coverNZDesc = MTLDepthStencilDescriptor()
        let coverNZ = MTLStencilDescriptor()
        coverNZ.stencilCompareFunction = .notEqual
        coverNZ.depthStencilPassOperation = .zero
        coverNZ.stencilFailureOperation = .keep
        coverNZDesc.frontFaceStencil = coverNZ
        coverNZDesc.backFaceStencil = coverNZ
        guard let dsCoverNZ = device.makeDepthStencilState(descriptor: coverNZDesc) else { return nil }
        self.stencilCoverNotZeroAndZero = dsCoverNZ

        let coverEqDesc = MTLDepthStencilDescriptor()
        let coverEq = MTLStencilDescriptor()
        coverEq.stencilCompareFunction = .equal
        coverEq.depthStencilPassOperation = .zero
        coverEq.stencilFailureOperation = .keep
        coverEqDesc.frontFaceStencil = coverEq
        coverEqDesc.backFaceStencil = coverEq
        guard let dsCoverEq = device.makeDepthStencilState(descriptor: coverEqDesc) else { return nil }
        self.stencilCoverEqualOneAndZero = dsCoverEq

        let uniqueSampleDesc = MTLDepthStencilDescriptor()
        let uniqueSample = MTLStencilDescriptor()
        uniqueSample.stencilCompareFunction = .notEqual
        uniqueSample.depthStencilPassOperation = .replace
        uniqueSample.stencilFailureOperation = .keep
        uniqueSampleDesc.frontFaceStencil = uniqueSample
        uniqueSampleDesc.backFaceStencil = uniqueSample
        guard let dsUniqueSample = device.makeDepthStencilState(descriptor: uniqueSampleDesc) else { return nil }
        self.stencilNotEqualRefAndReplace = dsUniqueSample

        let disabledDesc = MTLDepthStencilDescriptor()
        guard let dsDisabled = device.makeDepthStencilState(descriptor: disabledDesc) else { return nil }
        self.stencilDisabled = dsDisabled
    }

    func configureLayer(_ layer: CAMetalLayer) {
        layer.device = device
        layer.pixelFormat = Self.colorFormat
        layer.colorspace = Self.colorSpace
        layer.isOpaque = true
        layer.framebufferOnly = true
        layer.presentsWithTransaction = false
    }

    func invalidateCommittedCache() {
        committedCacheValid = false
        highlighterBaseCacheValid = false
    }

    func invalidateStrokeCache() {
        strokeCache.removeAll()
        resolvedEntries.removeAll(keepingCapacity: true)
        cachedHighlightIndices.removeAll(keepingCapacity: true)
        cachedPenIndices.removeAll(keepingCapacity: true)
        penArena.reset()
        highlighterArena.reset()
        cachedEntriesVersion = .max
        invalidateCommittedCache()
    }

    // MARK: - Main Render Entry

    func render(to layer: CAMetalLayer, state: RenderState, incrementalActive: IncrementalStrokeCurveCache) {
        let width = Int(layer.drawableSize.width)
        let height = Int(layer.drawableSize.height)
        guard width > 0, height > 0, state.boundsSize.width > 0, state.boundsSize.height > 0 else { return }

        ensureTextures(width: width, height: height)
        syncStrokeCache(strokes: state.strokes, version: state.strokesVersion)

        let scale = Float(Double(width) / Double(state.boundsSize.width))
        let uniforms = makeCanvasUniforms(state: state, scale: scale)
        let visibleWorld = CGRect(
            x: state.contentOffset.x / state.zoom - state.worldOrigin.x,
            y: state.contentOffset.y / state.zoom - state.worldOrigin.y,
            width: state.boundsSize.width / state.zoom,
            height: state.boundsSize.height / state.zoom
        )

        let currentSig = ViewportSignature(
            width: width,
            height: height,
            contentOffset: state.contentOffset,
            worldOrigin: state.worldOrigin,
            zoom: state.zoom,
            backgroundStyle: state.backgroundStyle,
            strokesVersion: state.strokesVersion
        )

        if currentSig == lastSeenViewportSignature {
            consecutiveStaticViewportFrames += 1
        } else {
            consecutiveStaticViewportFrames = 0
            lastSeenViewportSignature = currentSig
        }

        if lastCacheSignature != currentSig {
            committedCacheValid = false
            highlighterBaseCacheValid = false
        }

        let isTransformingSelection = state.selectionTransform != nil && !state.selectedIndices.isEmpty
        if isTransformingSelection {
            if !committedCacheExcludedSelected || committedCacheSelectedSet != state.selectedIndices {
                committedCacheValid = false
            }
        } else if committedCacheExcludedSelected {
            committedCacheValid = false
        }

        guard let drawable = layer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        let hasDynamicOverlay = !state.activePoints.isEmpty
            || state.eraserIndicator != nil
            || !state.lassoPoints.isEmpty
            || state.selectionFrame != nil
            || isTransformingSelection
        let shouldUseCommittedCache = (hasDynamicOverlay || consecutiveStaticViewportFrames >= 1)
            && state.activeNibTransform == nil

        let visibleHighlights = visibleIndices(from: cachedHighlightIndices, visibleWorld: visibleWorld,
                                               exclude: isTransformingSelection ? state.selectedIndices : [])
        let visiblePens = visibleIndices(from: cachedPenIndices, visibleWorld: visibleWorld,
                                         exclude: isTransformingSelection ? state.selectedIndices : [])

        // Case 1: Active Highlighter drawing (must insert active highlighter BELOW committed pen strokes).
        if state.activeNibTransform != nil, !state.activePoints.isEmpty {
            renderWithActiveHighlighter(
                commandBuffer: commandBuffer,
                drawableTexture: drawable.texture,
                state: state,
                uniforms: uniforms,
                scale: scale,
                currentSig: currentSig,
                visibleHighlights: visibleHighlights,
                visiblePens: visiblePens,
                incrementalActive: incrementalActive
            )
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return
        }

        // Case 2: Static viewport with active overlay (pen, shape snap, eraser, lasso, or selection transform).
        if shouldUseCommittedCache, let cachedTex = cachedCommittedTex {
            if !committedCacheValid {
                renderCommittedLayer(
                    commandBuffer: commandBuffer,
                    targetTexture: cachedTex,
                    state: state,
                    uniforms: uniforms,
                    visibleHighlights: visibleHighlights,
                    visiblePens: visiblePens
                )
                committedCacheValid = true
                committedCacheExcludedSelected = isTransformingSelection
                committedCacheSelectedSet = isTransformingSelection ? state.selectedIndices : []
                lastCacheSignature = currentSig
            }

            renderOverlayOverCached(
                commandBuffer: commandBuffer,
                cachedTexture: cachedTex,
                drawableTexture: drawable.texture,
                state: state,
                uniforms: uniforms,
                scale: scale,
                isTransformingSelection: isTransformingSelection,
                incrementalActive: incrementalActive
            )
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return
        }

        // Case 3: Direct frame render (pan / zoom / Fit Ink).
        renderDirectFullFrame(
            commandBuffer: commandBuffer,
            drawableTexture: drawable.texture,
            state: state,
            uniforms: uniforms,
            scale: scale,
            visibleHighlights: visibleHighlights,
            visiblePens: visiblePens,
            incrementalActive: incrementalActive
        )
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    func makeSnapshotView(layer: CAMetalLayer, state: RenderState, incrementalActive: IncrementalStrokeCurveCache) -> UIView? {
        let width = Int(layer.drawableSize.width)
        let height = Int(layer.drawableSize.height)
        guard width > 0, height > 0, state.boundsSize.width > 0, state.boundsSize.height > 0 else { return nil }

        ensureTextures(width: width, height: height)
        syncStrokeCache(strokes: state.strokes, version: state.strokesVersion)

        let snapDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.colorFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        snapDesc.usage = [.renderTarget, .shaderRead]
        snapDesc.storageMode = .shared
        guard let snapTex = device.makeTexture(descriptor: snapDesc),
              let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }

        let scale = Float(Double(width) / Double(state.boundsSize.width))
        let uniforms = makeCanvasUniforms(state: state, scale: scale)
        let visibleWorld = CGRect(
            x: state.contentOffset.x / state.zoom - state.worldOrigin.x,
            y: state.contentOffset.y / state.zoom - state.worldOrigin.y,
            width: state.boundsSize.width / state.zoom,
            height: state.boundsSize.height / state.zoom
        )
        let visibleHighlights = visibleIndices(from: cachedHighlightIndices, visibleWorld: visibleWorld, exclude: [])
        let visiblePens = visibleIndices(from: cachedPenIndices, visibleWorld: visibleWorld, exclude: [])

        renderDirectFullFrame(
            commandBuffer: commandBuffer,
            drawableTexture: snapTex,
            state: state,
            uniforms: uniforms,
            scale: scale,
            visibleHighlights: visibleHighlights,
            visiblePens: visiblePens,
            incrementalActive: incrementalActive
        )
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        let totalBytes = bytesPerRow * height
        var data = Data(count: totalBytes)
        data.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            snapTex.getBytes(base, bytesPerRow: bytesPerRow,
                             from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let cs = Self.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else {
            return nil
        }
        let image = UIImage(cgImage: cgImage, scale: CGFloat(scale), orientation: .up)
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleToFill
        return imageView
    }

    // MARK: - Sub-Renderers

    private func renderCommittedLayer(
        commandBuffer: MTLCommandBuffer,
        targetTexture: MTLTexture,
        state: RenderState,
        uniforms: CanvasUniforms,
        visibleHighlights: [Int],
        visiblePens: [Int]
    ) {
        if !visibleHighlights.isEmpty || !supportsProgrammableBlending {
            renderMSAACommittedPass(
                commandBuffer: commandBuffer,
                resolveTexture: targetTexture,
                state: state,
                uniforms: uniforms,
                visibleHighlights: visibleHighlights,
                visiblePens: supportsProgrammableBlending ? [] : visiblePens,
                loadFromTexture: nil
            )
            if supportsProgrammableBlending && !visiblePens.isEmpty {
                render1xPass(
                    commandBuffer: commandBuffer,
                    targetTexture: targetTexture,
                    loadAction: .load,
                    blitSource: nil,
                    state: state,
                    uniforms: uniforms,
                    penIndices: visiblePens,
                    selectionTransform: nil,
                    drawActiveOverlay: false,
                    incrementalActive: nil
                )
            }
        } else {
            render1xPass(
                commandBuffer: commandBuffer,
                targetTexture: targetTexture,
                loadAction: .dontCare,
                blitSource: nil,
                state: state,
                uniforms: uniforms,
                penIndices: visiblePens,
                selectionTransform: nil,
                drawActiveOverlay: false,
                incrementalActive: nil,
                drawDotGrid: true
            )
        }
    }

    private func renderOverlayOverCached(
        commandBuffer: MTLCommandBuffer,
        cachedTexture: MTLTexture,
        drawableTexture: MTLTexture,
        state: RenderState,
        uniforms: CanvasUniforms,
        scale: Float,
        isTransformingSelection: Bool,
        incrementalActive: IncrementalStrokeCurveCache
    ) {
        let selectedHighlights = isTransformingSelection
            ? state.selectedIndices.filter { $0 < resolvedEntries.count && resolvedEntries[$0].isHighlight }.sorted()
            : []
        let selectedPens = isTransformingSelection
            ? state.selectedIndices.filter { $0 < resolvedEntries.count && !resolvedEntries[$0].isHighlight }.sorted()
            : []

        if !selectedHighlights.isEmpty || !supportsProgrammableBlending {
            renderMSAACommittedPass(
                commandBuffer: commandBuffer,
                resolveTexture: drawableTexture,
                state: state,
                uniforms: uniforms,
                visibleHighlights: selectedHighlights,
                visiblePens: supportsProgrammableBlending ? [] : selectedPens,
                selectionTransform: state.selectionTransform,
                loadFromTexture: cachedTexture,
                drawOverlayInMSAA: !supportsProgrammableBlending,
                incrementalActive: !supportsProgrammableBlending ? incrementalActive : nil
            )
            if supportsProgrammableBlending {
                let needs1x = !selectedPens.isEmpty || !state.activePoints.isEmpty
                    || state.eraserIndicator != nil || !state.lassoPoints.isEmpty || state.selectionFrame != nil
                if needs1x {
                    render1xPass(
                        commandBuffer: commandBuffer,
                        targetTexture: drawableTexture,
                        loadAction: .load,
                        blitSource: nil,
                        state: state,
                        uniforms: uniforms,
                        penIndices: selectedPens,
                        selectionTransform: state.selectionTransform,
                        drawActiveOverlay: true,
                        incrementalActive: incrementalActive
                    )
                }
            }
        } else {
            render1xPass(
                commandBuffer: commandBuffer,
                targetTexture: drawableTexture,
                loadAction: .dontCare,
                blitSource: cachedTexture,
                state: state,
                uniforms: uniforms,
                penIndices: selectedPens,
                selectionTransform: state.selectionTransform,
                drawActiveOverlay: true,
                incrementalActive: incrementalActive
            )
        }
        _ = scale
    }

    private func renderWithActiveHighlighter(
        commandBuffer: MTLCommandBuffer,
        drawableTexture: MTLTexture,
        state: RenderState,
        uniforms: CanvasUniforms,
        scale: Float,
        currentSig: ViewportSignature,
        visibleHighlights: [Int],
        visiblePens: [Int],
        incrementalActive: IncrementalStrokeCurveCache
    ) {
        if let baseTex = cachedHighlighterBaseTex, !highlighterBaseCacheValid {
            renderMSAACommittedPass(
                commandBuffer: commandBuffer,
                resolveTexture: baseTex,
                state: state,
                uniforms: uniforms,
                visibleHighlights: visibleHighlights,
                visiblePens: [],
                loadFromTexture: nil
            )
            highlighterBaseCacheValid = true
            lastCacheSignature = currentSig
        }

        // Draw base (cached or direct) + active highlighter in MSAA -> resolve to drawableTexture.
        guard let msaaColorTex, let msaaStencilTex else { return }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = msaaColorTex
        rpd.colorAttachments[0].resolveTexture = drawableTexture
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .multisampleResolve
        rpd.stencilAttachment.texture = msaaStencilTex
        rpd.stencilAttachment.loadAction = .clear
        rpd.stencilAttachment.clearStencil = 0
        rpd.stencilAttachment.storeAction = .dontCare

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setCullMode(.none)
        var u = uniforms
        enc.setVertexBytes(&u, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<CanvasUniforms>.stride, index: 0)

        if highlighterBaseCacheValid, let baseTex = cachedHighlighterBaseTex {
            enc.setDepthStencilState(stencilDisabled)
            enc.setRenderPipelineState(blitMSAA)
            enc.setFragmentTexture(baseTex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        } else {
            enc.setDepthStencilState(stencilDisabled)
            enc.setRenderPipelineState(dotGridMSAA)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            encodeHighlighterStrokes(encoder: enc, indices: visibleHighlights, state: state, transform: nil)
        }

        // Active highlighter
        if let finalOutline = state.estimatedShapeHighlightOutline {
            let origin = finalOutline.boundingBoxOfPath.origin
            let tess = MetalGeometryBuilder.buildHighlighterTriangles(from: finalOutline, origin: origin)
            if !tess.vertices.isEmpty {
                var su = makeStrokeDrawUniforms(
                    origin: origin,
                    color: rgba(state.activeColor),
                    transform: nil,
                    worldOrigin: state.worldOrigin,
                    contentOffset: state.contentOffset,
                    zoom: state.zoom,
                    radius: 0,
                    strokeID: 1
                )
                enc.setVertexBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)
                enc.setFragmentBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)
                enc.setDepthStencilState(stencilWindingWrite)
                enc.setRenderPipelineState(highlighterStencilMSAA)
                enc.setVertexBytes(tess.vertices, length: tess.vertices.count * MemoryLayout<SIMD2<Float>>.stride, index: 2)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: tess.vertices.count)

                var lb = tess.localBounds
                enc.setDepthStencilState(stencilCoverNotZeroAndZero)
                enc.setRenderPipelineState(highlighterCoverMSAA)
                enc.setVertexBytes(&lb, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        } else if let nibTransform = state.activeNibTransform {
            var segs: [PenSegmentGPU] = []
            segs.reserveCapacity(incrementalActive.finalizedNibSegments.count + 1)
            for s in incrementalActive.finalizedNibSegments {
                segs.append(PenSegmentGPU(p0: SIMD2<Float>(s.x, s.y), p1: SIMD2<Float>(s.z, s.w)))
            }
            if let t = incrementalActive.trailingNibSegment {
                segs.append(PenSegmentGPU(p0: SIMD2<Float>(t.x, t.y), p1: SIMD2<Float>(t.z, t.w)))
            }
            if !segs.isEmpty {
                let origin = incrementalActive.origin
                let originInViewDouble = CGPoint(
                    x: (origin.x + state.worldOrigin.x) * state.zoom - state.contentOffset.x,
                    y: (origin.y + state.worldOrigin.y) * state.zoom - state.contentOffset.y
                )
                let nibWorldOrigin = incrementalActive.nibOrigin.applying(nibTransform)
                var au = ActiveHighlighterUniforms(
                    originInView: SIMD2<Float>(Float(originInViewDouble.x), Float(originInViewDouble.y)),
                    nibOriginInWorld: SIMD2<Float>(Float(nibWorldOrigin.x - origin.x), Float(nibWorldOrigin.y - origin.y)),
                    nibFwdCol0: SIMD2<Float>(Float(nibTransform.a), Float(nibTransform.b)),
                    nibFwdCol1: SIMD2<Float>(Float(nibTransform.c), Float(nibTransform.d)),
                    worldMatCol0: SIMD2<Float>(1, 0),
                    worldMatCol1: SIMD2<Float>(0, 1),
                    color: rgba(state.activeColor),
                    zoom: Float(state.zoom),
                    scale: scale,
                    nibRadius: 9.0
                )
                enc.setVertexBytes(&au, length: MemoryLayout<ActiveHighlighterUniforms>.stride, index: 1)
                enc.setFragmentBytes(&au, length: MemoryLayout<ActiveHighlighterUniforms>.stride, index: 1)
                enc.setDepthStencilState(stencilReplaceOne)
                enc.setStencilReferenceValue(1)
                enc.setRenderPipelineState(activeHighlighterStencilMSAA)
                enc.setVertexBytes(segs, length: segs.count * MemoryLayout<PenSegmentGPU>.stride, index: 2)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: segs.count)

                enc.setDepthStencilState(stencilCoverEqualOneAndZero)
                enc.setStencilReferenceValue(1)
                enc.setRenderPipelineState(activeHighlighterCoverMSAA)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        }

        if !supportsProgrammableBlending && !visiblePens.isEmpty {
            encodePenStrokesFallback(encoder: enc, indices: visiblePens, state: state, transform: nil)
        }
        enc.endEncoding()

        if supportsProgrammableBlending && !visiblePens.isEmpty {
            render1xPass(
                commandBuffer: commandBuffer,
                targetTexture: drawableTexture,
                loadAction: .load,
                blitSource: nil,
                state: state,
                uniforms: uniforms,
                penIndices: visiblePens,
                selectionTransform: nil,
                drawActiveOverlay: false,
                incrementalActive: nil
            )
        }
    }

    private func renderDirectFullFrame(
        commandBuffer: MTLCommandBuffer,
        drawableTexture: MTLTexture,
        state: RenderState,
        uniforms: CanvasUniforms,
        scale: Float,
        visibleHighlights: [Int],
        visiblePens: [Int],
        incrementalActive: IncrementalStrokeCurveCache
    ) {
        if !visibleHighlights.isEmpty || !supportsProgrammableBlending {
            renderMSAACommittedPass(
                commandBuffer: commandBuffer,
                resolveTexture: drawableTexture,
                state: state,
                uniforms: uniforms,
                visibleHighlights: visibleHighlights,
                visiblePens: supportsProgrammableBlending ? [] : visiblePens,
                loadFromTexture: nil,
                drawOverlayInMSAA: !supportsProgrammableBlending,
                incrementalActive: !supportsProgrammableBlending ? incrementalActive : nil
            )
            if supportsProgrammableBlending {
                let needs1x = !visiblePens.isEmpty || !state.activePoints.isEmpty
                    || state.eraserIndicator != nil || !state.lassoPoints.isEmpty || state.selectionFrame != nil
                if needs1x {
                    render1xPass(
                        commandBuffer: commandBuffer,
                        targetTexture: drawableTexture,
                        loadAction: .load,
                        blitSource: nil,
                        state: state,
                        uniforms: uniforms,
                        penIndices: visiblePens,
                        selectionTransform: nil,
                        drawActiveOverlay: true,
                        incrementalActive: incrementalActive
                    )
                }
            }
        } else {
            render1xPass(
                commandBuffer: commandBuffer,
                targetTexture: drawableTexture,
                loadAction: .dontCare,
                blitSource: nil,
                state: state,
                uniforms: uniforms,
                penIndices: visiblePens,
                selectionTransform: nil,
                drawActiveOverlay: true,
                incrementalActive: incrementalActive,
                drawDotGrid: true
            )
        }
        _ = scale
    }

    private func renderMSAACommittedPass(
        commandBuffer: MTLCommandBuffer,
        resolveTexture: MTLTexture,
        state: RenderState,
        uniforms: CanvasUniforms,
        visibleHighlights: [Int],
        visiblePens: [Int],
        selectionTransform: CGAffineTransform? = nil,
        loadFromTexture: MTLTexture?,
        drawOverlayInMSAA: Bool = false,
        incrementalActive: IncrementalStrokeCurveCache? = nil
    ) {
        guard let msaaColorTex, let msaaStencilTex else { return }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = msaaColorTex
        rpd.colorAttachments[0].resolveTexture = resolveTexture
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .multisampleResolve
        rpd.stencilAttachment.texture = msaaStencilTex
        rpd.stencilAttachment.loadAction = .clear
        rpd.stencilAttachment.clearStencil = 0
        rpd.stencilAttachment.storeAction = .dontCare

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setCullMode(.none)
        var u = uniforms
        enc.setVertexBytes(&u, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<CanvasUniforms>.stride, index: 0)

        enc.setDepthStencilState(stencilDisabled)
        if let loadFromTexture {
            enc.setRenderPipelineState(blitMSAA)
            enc.setFragmentTexture(loadFromTexture, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        } else {
            enc.setRenderPipelineState(dotGridMSAA)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        encodeHighlighterStrokes(encoder: enc, indices: visibleHighlights, state: state, transform: selectionTransform)
        if !visiblePens.isEmpty {
            encodePenStrokesFallback(encoder: enc, indices: visiblePens, state: state, transform: selectionTransform)
        }
        if drawOverlayInMSAA {
            encodeOverlays(encoder: enc, state: state, uniforms: uniforms, incrementalActive: incrementalActive,
                           useProgrammableBlending: false, nextStrokeID: 1)
        }
        enc.endEncoding()
    }

    private func render1xPass(
        commandBuffer: MTLCommandBuffer,
        targetTexture: MTLTexture,
        loadAction: MTLLoadAction,
        blitSource: MTLTexture?,
        state: RenderState,
        uniforms: CanvasUniforms,
        penIndices: [Int],
        selectionTransform: CGAffineTransform?,
        drawActiveOverlay: Bool,
        incrementalActive: IncrementalStrokeCurveCache?,
        drawDotGrid: Bool = false
    ) {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = targetTexture
        rpd.colorAttachments[0].loadAction = loadAction
        rpd.colorAttachments[0].storeAction = .store
        if supportsProgrammableBlending, let savedBgTex, let strokeStateTex {
            rpd.colorAttachments[1].texture = savedBgTex
            rpd.colorAttachments[1].loadAction = .clear
            rpd.colorAttachments[1].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            rpd.colorAttachments[1].storeAction = .dontCare

            rpd.colorAttachments[2].texture = strokeStateTex
            rpd.colorAttachments[2].loadAction = .clear
            rpd.colorAttachments[2].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            rpd.colorAttachments[2].storeAction = .dontCare
        }

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setCullMode(.none)
        var u = uniforms
        enc.setVertexBytes(&u, length: MemoryLayout<CanvasUniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<CanvasUniforms>.stride, index: 0)

        if let blitSource {
            enc.setRenderPipelineState(blit1x)
            enc.setFragmentTexture(blitSource, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        } else if drawDotGrid {
            enc.setRenderPipelineState(dotGrid1x)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        var nextID: Float = 1
        if !penIndices.isEmpty, let penProgrammable, let penBuf = penArena.buffer {
            enc.setRenderPipelineState(penProgrammable)
            enc.setVertexBuffer(penBuf, offset: 0, index: 2)
            let halfWidth = Float(state.strokeWidth * 0.5)
            for idx in penIndices {
                let item = resolvedEntries[idx]
                let range = item.entry.range
                guard !range.isEmpty else { continue }
                var su = makeStrokeDrawUniforms(
                    origin: item.entry.origin,
                    color: item.color,
                    transform: selectionTransform,
                    worldOrigin: state.worldOrigin,
                    contentOffset: state.contentOffset,
                    zoom: state.zoom,
                    radius: halfWidth,
                    strokeID: nextID
                )
                nextID += 1
                enc.setVertexBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)
                enc.setFragmentBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                                   instanceCount: range.count, baseInstance: range.lowerBound)
            }
        }

        if drawActiveOverlay {
            encodeOverlays(encoder: enc, state: state, uniforms: uniforms, incrementalActive: incrementalActive,
                           useProgrammableBlending: supportsProgrammableBlending, nextStrokeID: nextID)
        }

        enc.endEncoding()
    }

    // MARK: - Sub-Pass Encoders

    private func encodeHighlighterStrokes(encoder: MTLRenderCommandEncoder, indices: [Int],
                                          state: RenderState, transform: CGAffineTransform?) {
        guard !indices.isEmpty, let hlBuf = highlighterArena.buffer else { return }
        for idx in indices {
            let item = resolvedEntries[idx]
            let range = item.entry.range
            guard !range.isEmpty else { continue }
            var su = makeStrokeDrawUniforms(
                origin: item.entry.origin,
                color: item.color,
                transform: transform,
                worldOrigin: state.worldOrigin,
                contentOffset: state.contentOffset,
                zoom: state.zoom,
                radius: 0,
                strokeID: 1
            )
            encoder.setVertexBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)

            encoder.setDepthStencilState(stencilWindingWrite)
            encoder.setRenderPipelineState(highlighterStencilMSAA)
            encoder.setVertexBuffer(hlBuf, offset: 0, index: 2)
            encoder.drawPrimitives(type: .triangle, vertexStart: range.lowerBound, vertexCount: range.count)

            var lb = item.entry.localBounds
            encoder.setDepthStencilState(stencilCoverNotZeroAndZero)
            encoder.setRenderPipelineState(highlighterCoverMSAA)
            encoder.setVertexBytes(&lb, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        encoder.setDepthStencilState(stencilDisabled)
    }

    private func encodePenStrokesFallback(encoder: MTLRenderCommandEncoder, indices: [Int],
                                          state: RenderState, transform: CGAffineTransform?) {
        guard !indices.isEmpty, let penBuf = penArena.buffer else { return }
        encoder.setDepthStencilState(stencilDisabled)
        encoder.setRenderPipelineState(penFallbackMSAA)
        encoder.setVertexBuffer(penBuf, offset: 0, index: 2)
        let halfWidth = Float(state.strokeWidth * 0.5)
        for idx in indices {
            let item = resolvedEntries[idx]
            let range = item.entry.range
            guard !range.isEmpty else { continue }
            var su = makeStrokeDrawUniforms(
                origin: item.entry.origin,
                color: item.color,
                transform: transform,
                worldOrigin: state.worldOrigin,
                contentOffset: state.contentOffset,
                zoom: state.zoom,
                radius: halfWidth,
                strokeID: 1
            )
            encoder.setVertexBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                               instanceCount: range.count, baseInstance: range.lowerBound)
        }
    }

    private func encodeOverlays(encoder: MTLRenderCommandEncoder, state: RenderState, uniforms: CanvasUniforms,
                                incrementalActive: IncrementalStrokeCurveCache?,
                                useProgrammableBlending: Bool, nextStrokeID: Float) {
        var strokeID = nextStrokeID
        let halfWidth = Float(state.strokeWidth * 0.5)

        // 1. Active pen stroke & estimated shape
        if state.activeNibTransform == nil, !state.activePoints.isEmpty, let incrementalActive {
            if let estPath = state.estimatedShapePath {
                // Draw 0.26 alpha ghost of original freehand stroke
                encodeIncrementalPen(
                    encoder: encoder,
                    incremental: incrementalActive,
                    color: rgba(state.activeColor.withAlphaComponent(0.26)),
                    radius: halfWidth,
                    strokeID: strokeID,
                    state: state,
                    useProgrammableBlending: useProgrammableBlending
                )
                strokeID += 1

                // Draw crisp estimated shape on top
                let origin = estPath.boundingBoxOfPath.origin
                let segs = MetalGeometryBuilder.buildPenSegments(from: estPath, origin: origin)
                encodeScratchPenSegments(
                    encoder: encoder,
                    segments: segs,
                    origin: origin,
                    transform: nil,
                    color: rgba(state.activeColor),
                    radius: halfWidth,
                    strokeID: strokeID,
                    state: state,
                    useProgrammableBlending: useProgrammableBlending
                )
                strokeID += 1
            } else {
                encodeIncrementalPen(
                    encoder: encoder,
                    incremental: incrementalActive,
                    color: rgba(state.activeColor),
                    radius: halfWidth,
                    strokeID: strokeID,
                    state: state,
                    useProgrammableBlending: useProgrammableBlending
                )
                strokeID += 1
            }
        }

        // 2. Eraser indicator
        if let eraser = state.eraserIndicator {
            var iu = IndicatorUniforms(
                originInView: viewOriginOffset(worldOrigin: eraser.center, state: state),
                worldMatCol0: SIMD2<Float>(1, 0),
                worldMatCol1: SIMD2<Float>(0, 1),
                center: .zero,
                halfSize: SIMD2<Float>(Float(eraser.radius), Float(eraser.radius)),
                fillColor: SIMD4<Float>(1, 1, 1, 0.12),
                strokeColor: SIMD4<Float>(1, 1, 1, 0.50),
                radius: Float(eraser.radius),
                strokeHalfWidth: Float(0.625 / state.zoom),
                zoom: Float(state.zoom),
                scale: uniforms.scale
            )
            encoder.setRenderPipelineState(useProgrammableBlending ? circleIndicator1x : circleIndicatorMSAA)
            if !useProgrammableBlending {
                encoder.setDepthStencilState(stencilDisabled)
            }
            encoder.setVertexBytes(&iu, length: MemoryLayout<IndicatorUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&iu, length: MemoryLayout<IndicatorUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        // 3. Lasso dashed stroke
        if state.lassoPoints.count >= 2 {
            let origin = state.lassoPoints[0]
            let dashSegs = MetalGeometryBuilder.buildDashedSegments(
                along: state.lassoPoints,
                origin: origin,
                dashLength: 6.0 / state.zoom,
                gapLength: 4.0 / state.zoom,
                closed: false
            )
            encodeScratchPenSegments(
                encoder: encoder,
                segments: dashSegs,
                origin: origin,
                transform: nil,
                color: SIMD4<Float>(1, 1, 1, 0.75),
                radius: Float(0.75 / state.zoom),
                strokeID: strokeID,
                state: state,
                useProgrammableBlending: useProgrammableBlending
            )
            strokeID += 1
        }

        // 4. Selection bounding box, rotate stem & 5 handles
        if let frame = state.selectionFrame {
            let cosA = Float(cos(frame.angle))
            let sinA = Float(sin(frame.angle))
            let originInView = viewOriginOffset(worldOrigin: frame.center, state: state)
            let localBox = frame.localRect
            let cornerRadius = min(6.0 / state.zoom, min(localBox.width, localBox.height) * 0.5)

            // Box subtle fill
            var boxFill = IndicatorUniforms(
                originInView: originInView,
                worldMatCol0: SIMD2<Float>(cosA, sinA),
                worldMatCol1: SIMD2<Float>(-sinA, cosA),
                center: .zero,
                halfSize: SIMD2<Float>(Float(localBox.width * 0.5), Float(localBox.height * 0.5)),
                fillColor: SIMD4<Float>(1, 1, 1, 0.06),
                strokeColor: .zero,
                radius: Float(cornerRadius),
                strokeHalfWidth: 0,
                zoom: Float(state.zoom),
                scale: uniforms.scale
            )
            encoder.setRenderPipelineState(useProgrammableBlending ? roundedRectFill1x : roundedRectFillMSAA)
            if !useProgrammableBlending {
                encoder.setDepthStencilState(stencilDisabled)
            }
            encoder.setVertexBytes(&boxFill, length: MemoryLayout<IndicatorUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&boxFill, length: MemoryLayout<IndicatorUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

            // Dashed border around rounded box
            let rotTransform = CGAffineTransform(translationX: frame.center.x, y: frame.center.y)
                .rotated(by: frame.angle)
            let perimeterPts = MetalGeometryBuilder.buildRoundedRectPerimeterPoints(rect: localBox, cornerRadius: cornerRadius)
            let dashSegs = MetalGeometryBuilder.buildDashedSegments(
                along: perimeterPts,
                origin: .zero,
                dashLength: 6.0 / state.zoom,
                gapLength: 4.0 / state.zoom,
                closed: true
            )
            encodeScratchPenSegments(
                encoder: encoder,
                segments: dashSegs,
                origin: .zero,
                transform: rotTransform,
                color: SIMD4<Float>(1, 1, 1, 0.75),
                radius: Float(0.625 / state.zoom),
                strokeID: strokeID,
                state: state,
                useProgrammableBlending: useProgrammableBlending
            )
            strokeID += 1

            // Rotate stem
            let rotateOffset = 28.0 / state.zoom
            let stemSeg = [PenSegmentGPU(
                p0: SIMD2<Float>(0, Float(localBox.minY)),
                p1: SIMD2<Float>(0, Float(localBox.minY - rotateOffset))
            )]
            encodeScratchPenSegments(
                encoder: encoder,
                segments: stemSeg,
                origin: .zero,
                transform: rotTransform,
                color: SIMD4<Float>(1, 1, 1, 0.70),
                radius: Float(0.625 / state.zoom),
                strokeID: strokeID,
                state: state,
                useProgrammableBlending: useProgrammableBlending
            )
            strokeID += 1

            // 5 handles
            let handleRadius = Float(7.0 / state.zoom)
            let handleStrokeHalf = Float(0.75 / state.zoom)
            let bgRGBA = rgba(state.bgColor)
            let handleColor = SIMD4<Float>(1, 1, 1, 0.90)
            let handlePoints = [
                CGPoint(x: localBox.minX, y: localBox.minY),
                CGPoint(x: localBox.maxX, y: localBox.minY),
                CGPoint(x: localBox.maxX, y: localBox.maxY),
                CGPoint(x: localBox.minX, y: localBox.maxY),
                CGPoint(x: 0, y: localBox.minY - rotateOffset)
            ]
            encoder.setRenderPipelineState(useProgrammableBlending ? circleIndicator1x : circleIndicatorMSAA)
            if !useProgrammableBlending {
                encoder.setDepthStencilState(stencilDisabled)
            }
            for pt in handlePoints {
                var hu = IndicatorUniforms(
                    originInView: originInView,
                    worldMatCol0: SIMD2<Float>(cosA, sinA),
                    worldMatCol1: SIMD2<Float>(-sinA, cosA),
                    center: SIMD2<Float>(Float(pt.x), Float(pt.y)),
                    halfSize: SIMD2<Float>(handleRadius, handleRadius),
                    fillColor: bgRGBA,
                    strokeColor: handleColor,
                    radius: handleRadius,
                    strokeHalfWidth: handleStrokeHalf,
                    zoom: Float(state.zoom),
                    scale: uniforms.scale
                )
                encoder.setVertexBytes(&hu, length: MemoryLayout<IndicatorUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&hu, length: MemoryLayout<IndicatorUniforms>.stride, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        }
    }

    private func encodeIncrementalPen(
        encoder: MTLRenderCommandEncoder,
        incremental: IncrementalStrokeCurveCache,
        color: SIMD4<Float>,
        radius: Float,
        strokeID: Float,
        state: RenderState,
        useProgrammableBlending: Bool
    ) {
        scratchSegments.removeAll(keepingCapacity: true)
        scratchSegments.reserveCapacity(incremental.finalizedWorldSegments.count + 1)
        for s in incremental.finalizedWorldSegments {
            scratchSegments.append(PenSegmentGPU(p0: SIMD2<Float>(s.x, s.y), p1: SIMD2<Float>(s.z, s.w)))
        }
        if let t = incremental.trailingWorldSegment {
            scratchSegments.append(PenSegmentGPU(p0: SIMD2<Float>(t.x, t.y), p1: SIMD2<Float>(t.z, t.w)))
        }
        encodeScratchPenSegments(
            encoder: encoder,
            segments: scratchSegments,
            origin: incremental.origin,
            transform: nil,
            color: color,
            radius: radius,
            strokeID: strokeID,
            state: state,
            useProgrammableBlending: useProgrammableBlending
        )
    }

    private func encodeScratchPenSegments(
        encoder: MTLRenderCommandEncoder,
        segments: [PenSegmentGPU],
        origin: CGPoint,
        transform: CGAffineTransform?,
        color: SIMD4<Float>,
        radius: Float,
        strokeID: Float,
        state: RenderState,
        useProgrammableBlending: Bool
    ) {
        guard !segments.isEmpty else { return }
        if useProgrammableBlending, let penProgrammable {
            encoder.setRenderPipelineState(penProgrammable)
        } else {
            if color.w < 0.999 {
                let ref = UInt32(max(1, min(254, Int(strokeID))))
                encoder.setDepthStencilState(stencilNotEqualRefAndReplace)
                encoder.setStencilReferenceValue(ref)
            } else {
                encoder.setDepthStencilState(stencilDisabled)
            }
            encoder.setRenderPipelineState(penFallbackMSAA)
        }
        var su = makeStrokeDrawUniforms(
            origin: origin,
            color: color,
            transform: transform,
            worldOrigin: state.worldOrigin,
            contentOffset: state.contentOffset,
            zoom: state.zoom,
            radius: radius,
            strokeID: strokeID
        )
        encoder.setVertexBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&su, length: MemoryLayout<StrokeDrawUniforms>.stride, index: 1)

        if !segments.isEmpty {
            let byteCount = segments.count * MemoryLayout<PenSegmentGPU>.stride
            if byteCount <= 4096 {
                encoder.setVertexBytes(segments, length: byteCount, index: 2)
            } else if let tmp = device.makeBuffer(bytes: segments, length: byteCount, options: .storageModeShared) {
                encoder.setVertexBuffer(tmp, offset: 0, index: 2)
            } else {
                return
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: segments.count)
        }
        if !useProgrammableBlending {
            encoder.setDepthStencilState(stencilDisabled)
        }
    }

    // MARK: - Helpers & Caching

    private func ensureTextures(width: Int, height: Int) {
        guard width != targetWidth || height != targetHeight else { return }
        targetWidth = width
        targetHeight = height
        committedCacheValid = false
        highlighterBaseCacheValid = false

        func makeTex(pixelFormat: MTLPixelFormat, sampleCount: Int, storage: MTLStorageMode, usage: MTLTextureUsage) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
            desc.textureType = sampleCount > 1 ? .type2DMultisample : .type2D
            desc.sampleCount = sampleCount
            desc.storageMode = storage
            desc.usage = usage
            return device.makeTexture(descriptor: desc)
        }

        msaaColorTex = makeTex(pixelFormat: Self.colorFormat, sampleCount: 4, storage: transientStorageMode, usage: .renderTarget)
        msaaStencilTex = makeTex(pixelFormat: .stencil8, sampleCount: 4, storage: transientStorageMode, usage: .renderTarget)
        cachedCommittedTex = makeTex(pixelFormat: Self.colorFormat, sampleCount: 1, storage: .private, usage: [.renderTarget, .shaderRead])
        cachedHighlighterBaseTex = makeTex(pixelFormat: Self.colorFormat, sampleCount: 1, storage: .private, usage: [.renderTarget, .shaderRead])

        if supportsProgrammableBlending {
            savedBgTex = makeTex(pixelFormat: Self.colorFormat, sampleCount: 1, storage: transientStorageMode, usage: .renderTarget)
            strokeStateTex = makeTex(pixelFormat: .rg32Float, sampleCount: 1, storage: transientStorageMode, usage: .renderTarget)
        }
    }

    private func syncStrokeCache(strokes: [StrokeInput], version: UInt64) {
        guard cachedEntriesVersion != version else { return }
        cachedEntriesVersion = version

        // Prune dead cache entries if the cache grew noticeably larger than active strokes (preserving undo hits).
        if strokeCache.count > strokes.count + 256 {
            var liveIDs = Set<ObjectIdentifier>()
            liveIDs.reserveCapacity(strokes.count)
            for s in strokes { liveIDs.insert(ObjectIdentifier(s.path)) }
            strokeCache = strokeCache.filter { liveIDs.contains($0.key) }
            if penArena.count > 131_072 || highlighterArena.count > 131_072 {
                strokeCache.removeAll(keepingCapacity: true)
                penArena.reset()
                highlighterArena.reset()
            }
        }

        resolvedEntries.removeAll(keepingCapacity: true)
        resolvedEntries.reserveCapacity(strokes.count)
        cachedHighlightIndices.removeAll(keepingCapacity: true)
        cachedPenIndices.removeAll(keepingCapacity: true)

        for (idx, stroke) in strokes.enumerated() {
            let key = ObjectIdentifier(stroke.path)
            let entry: CachedStrokeEntry
            if let existing = strokeCache[key], existing.path === stroke.path, existing.isHighlight == stroke.isHighlight {
                entry = existing
            } else {
                let origin = stroke.bounds.origin
                if stroke.isHighlight {
                    let tess = MetalGeometryBuilder.buildHighlighterTriangles(from: stroke.path, origin: origin)
                    let range = highlighterArena.append(tess.vertices)
                    entry = CachedStrokeEntry(path: stroke.path, origin: origin, isHighlight: true,
                                              range: range, localBounds: tess.localBounds)
                } else {
                    let segs = MetalGeometryBuilder.buildPenSegments(from: stroke.path, origin: origin)
                    let range = penArena.append(segs)
                    entry = CachedStrokeEntry(path: stroke.path, origin: origin, isHighlight: false,
                                              range: range, localBounds: .zero)
                }
                strokeCache[key] = entry
            }
            resolvedEntries.append((entry: entry, bounds: stroke.bounds, color: rgba(stroke.color), isHighlight: stroke.isHighlight))
            if stroke.isHighlight {
                cachedHighlightIndices.append(idx)
            } else {
                cachedPenIndices.append(idx)
            }
        }
    }

    private func visibleIndices(from indices: [Int], visibleWorld: CGRect, exclude: Set<Int>) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(min(indices.count, 512))
        if exclude.isEmpty {
            for idx in indices {
                if resolvedEntries[idx].bounds.intersects(visibleWorld) {
                    result.append(idx)
                }
            }
        } else {
            for idx in indices where !exclude.contains(idx) {
                if resolvedEntries[idx].bounds.intersects(visibleWorld) {
                    result.append(idx)
                }
            }
        }
        return result
    }

    private func makeCanvasUniforms(state: RenderState, scale: Float) -> CanvasUniforms {
        let worldAtTopLeftX = Double(state.contentOffset.x) / Double(state.zoom) - Double(state.worldOrigin.x)
        let worldAtTopLeftY = Double(state.contentOffset.y) / Double(state.zoom) - Double(state.worldOrigin.y)
        let spacing = state.backgroundStyle == .paper ? 4096.0 : Double(state.gridSpacing)
        let phaseX = worldAtTopLeftX.truncatingRemainder(dividingBy: spacing)
        let phaseY = worldAtTopLeftY.truncatingRemainder(dividingBy: spacing)

        return CanvasUniforms(
            viewportSize: SIMD2<Float>(Float(state.boundsSize.width), Float(state.boundsSize.height)),
            gridPhase: SIMD2<Float>(Float(phaseX), Float(phaseY)),
            zoom: Float(state.zoom),
            scale: scale,
            invScale: 1.0 / scale,
            gridSpacing: Float(state.gridSpacing),
            gridRadius: 2.8,
            backgroundStyle: UInt32(state.backgroundStyle.rawValue),
            bgColor: rgba(state.bgColor),
            gridColor: rgba(state.gridColor)
        )
    }

    private func viewOriginOffset(worldOrigin origin: CGPoint, state: RenderState) -> SIMD2<Float> {
        let vx = (Double(origin.x) + Double(state.worldOrigin.x)) * Double(state.zoom) - Double(state.contentOffset.x)
        let vy = (Double(origin.y) + Double(state.worldOrigin.y)) * Double(state.zoom) - Double(state.contentOffset.y)
        return SIMD2<Float>(Float(vx), Float(vy))
    }

    private func makeStrokeDrawUniforms(
        origin: CGPoint,
        color: SIMD4<Float>,
        transform: CGAffineTransform?,
        worldOrigin: CGPoint,
        contentOffset: CGPoint,
        zoom: CGFloat,
        radius: Float,
        strokeID: Float
    ) -> StrokeDrawUniforms {
        let transformedOrigin = transform.map { origin.applying($0) } ?? origin
        let vx = (Double(transformedOrigin.x) + Double(worldOrigin.x)) * Double(zoom) - Double(contentOffset.x)
        let vy = (Double(transformedOrigin.y) + Double(worldOrigin.y)) * Double(zoom) - Double(contentOffset.y)

        let col0 = transform.map { SIMD2<Float>(Float($0.a), Float($0.b)) } ?? SIMD2<Float>(1, 0)
        let col1 = transform.map { SIMD2<Float>(Float($0.c), Float($0.d)) } ?? SIMD2<Float>(0, 1)

        return StrokeDrawUniforms(
            originInView: SIMD2<Float>(Float(vx), Float(vy)),
            color: color,
            worldMatCol0: col0,
            worldMatCol1: col1,
            radius: radius,
            strokeID: strokeID
        )
    }

    private func rgba(_ color: UIColor) -> SIMD4<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return SIMD4<Float>(Float(r), Float(g), Float(b), Float(a))
        }
        var w: CGFloat = 0
        if color.getWhite(&w, alpha: &a) {
            return SIMD4<Float>(Float(w), Float(w), Float(w), Float(a))
        }
        return SIMD4<Float>(1, 1, 1, 1)
    }
}
