import SwiftUI
import UIKit

struct InfiniteCanvas: UIViewRepresentable {
    var onEdgeDrag: (UIPanGestureRecognizer) -> Void

    func makeUIView(context: Context) -> InfiniteCanvasView {
        let view = InfiniteCanvasView()
        view.onEdgeDrag = onEdgeDrag
        return view
    }

    func updateUIView(_ uiView: InfiniteCanvasView, context: Context) {}
}

final class InfiniteCanvasView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var onEdgeDrag: ((UIPanGestureRecognizer) -> Void)?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touch.location(in: self).x <= 32
    }

    @objc private func edgeDragged(_ gesture: UIPanGestureRecognizer) {
        onEdgeDrag?(gesture)
    }

    private struct Stroke {
        let path: CGPath
        let bounds: CGRect
    }

    private final class CanvasRenderView: UIView {
        var contentOffset: CGPoint = .zero
        var worldOrigin: CGPoint = .zero
        var zoom: CGFloat = 1.0
        var strokes: [Stroke] = []
        var activePoints: [CGPoint] = []
        var estimatedShape: EstimatedShape?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = InfiniteCanvasView.canvasBackground
            isUserInteractionEnabled = false
            contentMode = .redraw
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func draw(_ rect: CGRect) {
            guard let ctx = UIGraphicsGetCurrentContext() else { return }

            let visibleWorld = CGRect(
                x: (contentOffset.x + bounds.minX) / zoom - worldOrigin.x,
                y: (contentOffset.y + bounds.minY) / zoom - worldOrigin.y,
                width: bounds.width / zoom,
                height: bounds.height / zoom
            )

            ctx.saveGState()
            ctx.translateBy(x: -contentOffset.x, y: -contentOffset.y)
            ctx.scaleBy(x: zoom, y: zoom)
            ctx.translateBy(x: worldOrigin.x, y: worldOrigin.y)

            drawCrossGrid(in: ctx, worldRect: visibleWorld)
            drawStrokes(in: ctx, worldRect: visibleWorld)

            ctx.restoreGState()
        }

        private func drawCrossGrid(in ctx: CGContext, worldRect: CGRect) {
            let spacing = InfiniteCanvasView.gridSpacing
            // Keep each cross five points across while its position follows the canvas.
            let radius = 2.5 / zoom
            let visible = worldRect.insetBy(dx: -radius, dy: -radius)
            let startX = ceil(visible.minX / spacing) * spacing
            let startY = ceil(visible.minY / spacing) * spacing
            ctx.beginPath()
            for x in stride(from: startX, through: visible.maxX, by: spacing) {
                for y in stride(from: startY, through: visible.maxY, by: spacing) {
                    ctx.move(to: CGPoint(x: x - radius, y: y))
                    ctx.addLine(to: CGPoint(x: x + radius, y: y))
                    ctx.move(to: CGPoint(x: x, y: y - radius))
                    ctx.addLine(to: CGPoint(x: x, y: y + radius))
                }
            }
            ctx.setLineWidth(0.8 / zoom)
            ctx.setStrokeColor(InfiniteCanvasView.gridColor.cgColor)
            ctx.strokePath()
        }

        private func drawStrokes(in ctx: CGContext, worldRect: CGRect) {
            ctx.setStrokeColor(UIColor.white.cgColor)
            ctx.setLineWidth(InfiniteCanvasView.strokeWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            for stroke in strokes where stroke.bounds.intersects(worldRect) {
                ctx.addPath(stroke.path)
                ctx.strokePath()
            }

            if let estimatedShape {
                if !activePoints.isEmpty {
                    ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.26).cgColor)
                    ctx.addPath(InfiniteCanvasView.smoothPath(for: activePoints))
                    ctx.strokePath()
                }
                ctx.setStrokeColor(UIColor.white.cgColor)
                ctx.addPath(estimatedShape.path)
                ctx.strokePath()
            } else if !activePoints.isEmpty {
                ctx.addPath(InfiniteCanvasView.smoothPath(for: activePoints))
                ctx.strokePath()
            }
        }
    }

    private final class PencilScrollView: UIScrollView {
        var onPencilBegan: ((UITouch, UIEvent?) -> Void)?
        var onPencilMoved: ((UITouch, UIEvent?) -> Void)?
        var onPencilEnded: ((UITouch, UIEvent?) -> Void)?
        var onPencilCancelled: ((UITouch) -> Void)?

        private var activePencilTouch: UITouch?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            if activePencilTouch == nil, let pencil = touches.first(where: { $0.type == .pencil }) {
                activePencilTouch = pencil
                onPencilBegan?(pencil, event)
            }
            super.touchesBegan(touches, with: event)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let pencil = activePencilTouch, touches.contains(pencil) {
                onPencilMoved?(pencil, event)
            }
            super.touchesMoved(touches, with: event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let pencil = activePencilTouch, touches.contains(pencil) {
                activePencilTouch = nil
                onPencilEnded?(pencil, event)
            }
            super.touchesEnded(touches, with: event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let pencil = activePencilTouch, touches.contains(pencil) {
                activePencilTouch = nil
                onPencilCancelled?(pencil)
            }
            super.touchesCancelled(touches, with: event)
        }
    }

    private static let canvasBackground = UIColor(red: 0.078, green: 0.082, blue: 0.094, alpha: 1)
    private static let gridColor = UIColor(red: 0.80, green: 0.84, blue: 0.87, alpha: 0.33)
    private static let gridSpacing: CGFloat = 26
    private static let strokeWidth: CGFloat = 2.0
    private static let minZoom: CGFloat = 0.5
    private static let maxZoom: CGFloat = 5.0
    private static let virtualCanvasSize: CGFloat = 200_000.0
    private static let shapeHoldDelay: TimeInterval = 0.45
    private static let holdMovementThreshold: CGFloat = 5.0
    private static let postSnapDragDeadzone: CGFloat = 8.0

    private let renderView = CanvasRenderView()
    private let scrollView = PencilScrollView()
    private let zoomContentView = UIView(frame: CGRect(x: 0, y: 0, width: virtualCanvasSize, height: virtualCanvasSize))

    private var worldOrigin = CGPoint(x: virtualCanvasSize * 0.5, y: virtualCanvasSize * 0.5)
    private var hasCenteredInitially = false
    private var isRecentering = false
    private var shapeHoldWorkItem: DispatchWorkItem?
    private var holdAnchorScreenPoint: CGPoint = .zero
    private var baseEstimatedShape: EstimatedShape?
    private var snapScreenPoint: CGPoint = .zero
    private var snapWorldPoint: CGPoint = .zero
    private var isDraggingAfterSnap = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Self.canvasBackground

        renderView.frame = bounds
        renderView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        renderView.worldOrigin = worldOrigin
        addSubview(renderView)

        scrollView.frame = bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.backgroundColor = .clear
        scrollView.delegate = self
        scrollView.minimumZoomScale = Self.minZoom
        scrollView.maximumZoomScale = Self.maxZoom
        scrollView.bounces = false
        scrollView.bouncesZoom = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delaysContentTouches = false
        scrollView.decelerationRate = .fast
        scrollView.isMultipleTouchEnabled = true

        let directTouch = NSNumber(value: UITouch.TouchType.direct.rawValue)
        let edgePan = UIPanGestureRecognizer(target: self, action: #selector(edgeDragged))
        edgePan.allowedTouchTypes = [directTouch]
        edgePan.maximumNumberOfTouches = 1
        edgePan.delegate = self
        addGestureRecognizer(edgePan)
        scrollView.panGestureRecognizer.require(toFail: edgePan)

        scrollView.panGestureRecognizer.allowedTouchTypes = [directTouch]
        scrollView.pinchGestureRecognizer?.allowedTouchTypes = [directTouch]

        zoomContentView.backgroundColor = .clear
        zoomContentView.isUserInteractionEnabled = false
        scrollView.addSubview(zoomContentView)
        scrollView.contentSize = zoomContentView.bounds.size

        scrollView.onPencilBegan = { [weak self] touch, event in
            self?.handlePencilBegan(touch, event: event)
        }
        scrollView.onPencilMoved = { [weak self] touch, event in
            self?.handlePencilMoved(touch, event: event)
        }
        scrollView.onPencilEnded = { [weak self] touch, event in
            self?.handlePencilEnded(touch, event: event)
        }
        scrollView.onPencilCancelled = { [weak self] _ in
            self?.handlePencilCancelled()
        }

        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !hasCenteredInitially, bounds.width > 0, bounds.height > 0 {
            hasCenteredInitially = true
            let centerOffset = CGPoint(
                x: worldOrigin.x - bounds.width * 0.5,
                y: worldOrigin.y - bounds.height * 0.5
            )
            scrollView.setContentOffset(centerOffset, animated: false)
            syncRenderView()
        }
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        zoomContentView
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isRecentering else { return }
        syncRenderView()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard !isRecentering else { return }
        syncRenderView()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            recenterIfNeeded()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        recenterIfNeeded()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        recenterIfNeeded()
    }

    private func syncRenderView() {
        renderView.contentOffset = scrollView.contentOffset
        renderView.worldOrigin = worldOrigin
        renderView.zoom = scrollView.zoomScale
        renderView.setNeedsDisplay()
    }

    private func recenterIfNeeded() {
        let zoom = scrollView.zoomScale
        let contentWidth = Self.virtualCanvasSize * zoom
        let contentHeight = Self.virtualCanvasSize * zoom
        let margin: CGFloat = 20_000 * zoom
        let offset = scrollView.contentOffset

        let needsX = offset.x < margin || offset.x > contentWidth - bounds.width - margin
        let needsY = offset.y < margin || offset.y > contentHeight - bounds.height - margin
        guard needsX || needsY else { return }

        let targetOffset = CGPoint(
            x: (contentWidth - bounds.width) * 0.5,
            y: (contentHeight - bounds.height) * 0.5
        )
        let deltaWorld = CGPoint(
            x: (targetOffset.x - offset.x) / zoom,
            y: (targetOffset.y - offset.y) / zoom
        )

        isRecentering = true
        worldOrigin.x += deltaWorld.x
        worldOrigin.y += deltaWorld.y
        scrollView.setContentOffset(targetOffset, animated: false)
        isRecentering = false
        syncRenderView()
    }

    // MARK: - Apple Pencil Drawing

    private func worldPoint(from viewPoint: CGPoint) -> CGPoint {
        let zoom = scrollView.zoomScale
        let offset = scrollView.contentOffset
        return CGPoint(
            x: (offset.x + viewPoint.x) / zoom - worldOrigin.x,
            y: (offset.y + viewPoint.y) / zoom - worldOrigin.y
        )
    }

    private func handlePencilBegan(_ touch: UITouch, event: UIEvent?) {
        resetShapeEstimation()
        renderView.activePoints.removeAll(keepingCapacity: true)
        appendSamples(for: touch, from: event)
        holdAnchorScreenPoint = touch.preciseLocation(in: self)
        scheduleShapeHoldTimer()
        renderView.setNeedsDisplay()
    }

    private func handlePencilMoved(_ touch: UITouch, event: UIEvent?) {
        let screenPoint = touch.preciseLocation(in: self)

        if let baseShape = baseEstimatedShape {
            let dx = screenPoint.x - snapScreenPoint.x
            let dy = screenPoint.y - snapScreenPoint.y
            if isDraggingAfterSnap || hypot(dx, dy) > Self.postSnapDragDeadzone {
                isDraggingAfterSnap = true
                let currentWorld = worldPoint(from: screenPoint)
                renderView.estimatedShape = baseShape.adjusted(from: snapWorldPoint, to: currentWorld)
                renderView.setNeedsDisplay()
            }
            return
        }

        appendSamples(for: touch, from: event)
        let dx = screenPoint.x - holdAnchorScreenPoint.x
        let dy = screenPoint.y - holdAnchorScreenPoint.y
        if hypot(dx, dy) > Self.holdMovementThreshold {
            holdAnchorScreenPoint = screenPoint
            scheduleShapeHoldTimer()
        }
        renderView.setNeedsDisplay()
    }

    private func handlePencilEnded(_ touch: UITouch, event: UIEvent?) {
        cancelShapeHoldTimer()
        if let estimated = renderView.estimatedShape {
            commitStrokePath(estimated.path)
        } else {
            appendSamples(for: touch, from: event)
            if !renderView.activePoints.isEmpty {
                let path = Self.smoothPath(for: renderView.activePoints)
                commitStrokePath(path)
            }
        }
        resetShapeEstimation()
        renderView.activePoints.removeAll(keepingCapacity: true)
        renderView.setNeedsDisplay()
    }

    private func handlePencilCancelled() {
        resetShapeEstimation()
        renderView.activePoints.removeAll(keepingCapacity: true)
        renderView.setNeedsDisplay()
    }

    private func commitStrokePath(_ path: CGPath) {
        let pad = Self.strokeWidth * 2.0
        let bounds = path.boundingBoxOfPath.insetBy(dx: -pad, dy: -pad)
        renderView.strokes.append(Stroke(path: path, bounds: bounds))
    }

    private func scheduleShapeHoldTimer() {
        cancelShapeHoldTimer()
        let item = DispatchWorkItem { [weak self] in
            self?.attemptShapeEstimation()
        }
        shapeHoldWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.shapeHoldDelay, execute: item)
    }

    private func cancelShapeHoldTimer() {
        shapeHoldWorkItem?.cancel()
        shapeHoldWorkItem = nil
    }

    private func resetShapeEstimation() {
        cancelShapeHoldTimer()
        baseEstimatedShape = nil
        renderView.estimatedShape = nil
        isDraggingAfterSnap = false
    }

    private func attemptShapeEstimation() {
        guard baseEstimatedShape == nil else { return }
        guard let shape = ShapeRecognizer.recognize(points: renderView.activePoints, zoom: scrollView.zoomScale) else {
            return
        }
        baseEstimatedShape = shape
        renderView.estimatedShape = shape
        snapScreenPoint = holdAnchorScreenPoint
        snapWorldPoint = worldPoint(from: holdAnchorScreenPoint)
        isDraggingAfterSnap = false
        renderView.setNeedsDisplay()
    }

    private func appendSamples(for touch: UITouch, from event: UIEvent?) {
        let samples = event?.coalescedTouches(for: touch) ?? [touch]
        for sample in samples {
            let point = worldPoint(from: sample.preciseLocation(in: self))
            if let last = renderView.activePoints.last {
                let dx = point.x - last.x
                let dy = point.y - last.y
                if dx * dx + dy * dy < 0.04 { continue }
            }
            renderView.activePoints.append(point)
        }
    }

    private static func smoothPath(for points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)

        if points.count == 1 {
            path.addLine(to: first)
            return path
        }

        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }

        for index in 1..<(points.count - 1) {
            let current = points[index]
            let next = points[index + 1]
            let mid = CGPoint(x: (current.x + next.x) * 0.5, y: (current.y + next.y) * 0.5)
            path.addQuadCurve(to: mid, control: current)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }
}
