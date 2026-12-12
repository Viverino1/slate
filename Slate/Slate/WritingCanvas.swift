import UIKit

final class WritingCanvas: UIView, UIGestureRecognizerDelegate {
    private struct FitAnimation {
        let start: CanvasViewport
        let end: CanvasViewport
        let anchor: CGPoint
        let startTime: CFTimeInterval

        func viewport(at fraction: CGFloat) -> CanvasViewport {
            let progress = fraction * fraction * (3 - 2 * fraction)
            let zoom = exp(log(start.zoom) + (log(end.zoom) - log(start.zoom)) * progress)
            // Keep the point under the viewport center moving smoothly as the scale changes.
            let zoomOffset = (1 - progress) / start.zoom + progress / end.zoom - 1 / zoom
            return CanvasViewport(
                origin: CGPoint(
                    x: start.origin.x + (end.origin.x - start.origin.x) * progress + anchor.x * zoomOffset,
                    y: start.origin.y + (end.origin.y - start.origin.y) * progress + anchor.y * zoomOffset
                ),
                zoom: zoom
            )
        }
    }

    private enum SelectionAction {
        case lasso(startScreen: CGPoint, points: [CGPoint], maxDragDistance: CGFloat)
        case move(startWorld: CGPoint, translation: CGPoint)
        case resize(anchor: CGPoint, initialHandle: CGPoint, grabOffset: CGPoint, initialBounds: CGRect, scale: CGFloat)
    }

    private static let gridSpacing: CGFloat = 28
    private static let gridDotDiameter: CGFloat = 1.6
    private static let minZoom: CGFloat = 0.05
    private static let maxZoom: CGFloat = 5
    private static let fitDuration: CFTimeInterval = 0.36
    private let session: CanvasSession
    private var camera = CGPoint.zero
    private var zoom: CGFloat = 1
    private var drawingRevision = 0
    private var fingerTouches: Set<UITouch> = []
    private var activeTouch: UITouch?
    private var draft: StrokeDraft?
    private var erased: Set<UUID> = []
    private var lastEraserPoint: CGPoint?
    private var selectedIDs: Set<UUID> = []
    private var selectionAction: SelectionAction?
    private lazy var deleteButton = makeDeleteButton()
    private var fitAnimation: FitAnimation?
    private var fitDisplayLink: CADisplayLink?
    private var panGesture: UIPanGestureRecognizer?
    private var pinchGesture: UIPinchGestureRecognizer?

    var tool: WritingTool = .pencil {
        didSet {
            if tool != oldValue {
                cancelEdit()
            }
        }
    }
    var inkColor: InkColor = .adaptive
    var inkWidth: CGFloat = InkStroke.defaultWidth
    var fitViewport: CGRect?
    var onOpenFiles: (() -> Void)?

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    init(session: CanvasSession) {
        self.session = session
        camera = session.viewport.origin
        zoom = session.viewport.zoom
        drawingRevision = session.revision
        super.init(frame: .zero)
        isOpaque = true
        isMultipleTouchEnabled = true
        contentMode = .redraw
        accessibilityIdentifier = "writingCanvas"

        let directType = [NSNumber(value: UITouch.TouchType.direct.rawValue)]

        let pan = UIPanGestureRecognizer(target: self, action: #selector(panCanvas(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.allowedTouchTypes = directType
        pan.cancelsTouchesInView = false
        pan.delegate = self
        panGesture = pan
        addGestureRecognizer(pan)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinchCanvas(_:)))
        pinch.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)
        ]
        pinch.cancelsTouchesInView = false
        pinch.delegate = self
        pinchGesture = pinch
        addGestureRecognizer(pinch)

        let fitTap = UITapGestureRecognizer(target: self, action: #selector(handleFitTap(_:)))
        fitTap.numberOfTouchesRequired = 3
        fitTap.numberOfTapsRequired = 2
        fitTap.allowedTouchTypes = directType
        fitTap.cancelsTouchesInView = false
        addGestureRecognizer(fitTap)

        let filesSwipe = UISwipeGestureRecognizer(target: self, action: #selector(handleFilesSwipe(_:)))
        filesSwipe.numberOfTouchesRequired = 3
        filesSwipe.direction = .down
        filesSwipe.allowedTouchTypes = directType
        filesSwipe.cancelsTouchesInView = false
        addGestureRecognizer(filesSwipe)

        addSubview(deleteButton)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: WritingCanvas, _) in
            view.setNeedsDisplay()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateDeleteButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Use init(session:)")
    }

    func refreshDrawing(revision: Int) {
        guard drawingRevision != revision else { return }
        drawingRevision = revision
        stopFitting()
        cancelEdit()
        selectedIDs.formIntersection(Set(session.strokes.map(\.id)))
        applyViewport(session.viewport)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        let isCanvasGesture = { (gesture: UIGestureRecognizer) in
            gesture === self.panGesture || gesture === self.pinchGesture
        }
        return isCanvasGesture(gestureRecognizer) && isCanvasGesture(otherGestureRecognizer)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopFitting()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let dark = traitCollection.userInterfaceStyle == .dark
        context.setFillColor((dark ? UIColor(white: 0.10, alpha: 1) : UIColor(red: 0.985, green: 0.980, blue: 0.966, alpha: 1)).cgColor)
        context.fill(rect)

        let visible = CGRect(
            origin: worldPoint(at: rect.origin),
            size: CGSize(width: rect.width / zoom, height: rect.height / zoom)
        )
        context.saveGState()
        context.scaleBy(x: zoom, y: zoom)
        context.translateBy(x: -camera.x, y: -camera.y)
        drawGrid(in: context, visible: visible, dark: dark)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        drawStrokes(in: context, visible: visible, dark: dark)
        if let draft {
            context.setStrokeColor(draft.color.uiColor(dark: dark).cgColor)
            context.setLineWidth(draft.width)
            draft.addLivePath(to: context)
            context.strokePath()
        }
        context.restoreGState()

        drawSelectionOverlay(in: context)
    }

    private func drawStrokes(in context: CGContext, visible: CGRect, dark: Bool) {
        let isTransforming = switch selectionAction {
        case .move, .resize: true
        case .lasso, .none: false
        }

        strokeBatch(in: context, dark: dark) { addStroke in
            for stroke in session.strokes where !erased.contains(stroke.id) {
                if isTransforming && selectedIDs.contains(stroke.id) { continue }
                guard stroke.bounds.intersects(visible) else { continue }
                addStroke(stroke)
            }
        }

        switch selectionAction {
        case .move(_, let translation):
            context.saveGState()
            context.translateBy(x: translation.x, y: translation.y)
            let shiftedVisible = visible.offsetBy(dx: -translation.x, dy: -translation.y)
            strokeBatch(in: context, dark: dark) { addStroke in
                for stroke in session.strokes where selectedIDs.contains(stroke.id) && stroke.bounds.intersects(shiftedVisible) {
                    addStroke(stroke)
                }
            }
            context.restoreGState()
        case .resize(let anchor, _, _, _, let scale):
            context.saveGState()
            context.translateBy(x: anchor.x, y: anchor.y)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -anchor.x, y: -anchor.y)
            strokeBatch(in: context, dark: dark) { addStroke in
                for stroke in session.strokes where selectedIDs.contains(stroke.id) {
                    addStroke(stroke)
                }
            }
            context.restoreGState()
        case .lasso, .none:
            break
        }
    }

    private func strokeBatch(in context: CGContext, dark: Bool, body: (_ addStroke: (InkStroke) -> Void) -> Void) {
        var activeStyle: (color: InkColor, width: CGFloat)?
        var hasPendingPath = false
        body { stroke in
            if activeStyle?.color != stroke.color || activeStyle?.width != stroke.width {
                if hasPendingPath {
                    context.strokePath()
                    hasPendingPath = false
                }
                context.setStrokeColor(stroke.color.uiColor(dark: dark).cgColor)
                context.setLineWidth(stroke.width)
                activeStyle = (stroke.color, stroke.width)
            }
            context.addPath(stroke.path)
            hasPendingPath = true
        }
        if hasPendingPath {
            context.strokePath()
        }
    }

    private func drawSelectionOverlay(in context: CGContext) {
        let dark = traitCollection.userInterfaceStyle == .dark
        let accent = dark ? UIColor.white : UIColor(white: 0.18, alpha: 1)
        if case .lasso(_, let points, _) = selectionAction, points.count > 1 {
            let path = CGMutablePath()
            path.move(to: screenPoint(at: points[0]))
            for point in points.dropFirst() {
                path.addLine(to: screenPoint(at: point))
            }
            context.saveGState()
            context.addPath(path)
            context.setFillColor(accent.withAlphaComponent(0.08).cgColor)
            context.fillPath()
            context.addPath(path)
            context.setStrokeColor(accent.withAlphaComponent(0.9).cgColor)
            context.setLineWidth(2)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineDash(phase: 0, lengths: [6, 5])
            context.strokePath()
            context.restoreGState()
            return
        }

        guard let worldBox = activeSelectionWorldBounds() else { return }
        let screenBox = selectionScreenRect(for: worldBox)
        context.saveGState()
        context.setStrokeColor(accent.withAlphaComponent(0.85).cgColor)
        context.setLineWidth(1.5)
        context.setLineDash(phase: 0, lengths: [5, 4])
        context.stroke(screenBox)
        context.setLineDash(phase: 0, lengths: [])

        let handleRadius: CGFloat = 6
        for corner in corners(of: screenBox) {
            let handleRect = CGRect(
                x: corner.x - handleRadius,
                y: corner.y - handleRadius,
                width: handleRadius * 2,
                height: handleRadius * 2
            )
            context.setFillColor(UIColor.white.cgColor)
            context.fillEllipse(in: handleRect)
            context.setStrokeColor(accent.cgColor)
            context.setLineWidth(2)
            context.strokeEllipse(in: handleRect)
        }
        context.restoreGState()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let liveFingers = activeFingerCount(event: event, adding: touches)
        if let active = activeTouch, active.phase == .ended || active.phase == .cancelled {
            cancelEdit()
        }
        if let pencil = touches.first(where: { $0.type == .pencil }), activeTouch?.type != .pencil {
            cancelEdit()
            beginEdit(pencil)
        } else if liveFingers > 1 {
            if activeTouch?.type != .pencil {
                cancelEdit()
            }
        } else if activeTouch == nil, let finger = touches.first(where: { $0.type == .direct || $0.type == .indirectPointer }) {
            beginEdit(finger)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let active = activeTouch, active.phase == .ended || active.phase == .cancelled {
            cancelEdit()
            return
        }
        if activeTouch?.type != .pencil, activeFingerCount(event: event) > 1 {
            cancelEdit()
            return
        }
        guard let touch = activeTouch, touches.contains(touch) else { return }
        for sample in event?.coalescedTouches(for: touch) ?? [touch] {
            updateEdit(sample)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        _ = activeFingerCount(event: event, removing: touches)
        guard let touch = activeTouch, touches.contains(touch) else { return }
        for sample in event?.coalescedTouches(for: touch) ?? [touch] {
            updateEdit(sample)
        }
        let ink = draft.map { InkStroke(draft: $0) }
        let removed = erased
        let completedSelection = selectionAction
        cancelEdit()
        session.updateViewport(CanvasViewport(origin: camera, zoom: zoom))
        if let ink {
            session.draw(ink)
        } else if !removed.isEmpty {
            session.erase(removed)
        } else if let completedSelection {
            finishSelection(completedSelection)
        } else {
            session.commitViewport()
        }
        drawingRevision = session.revision
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        _ = activeFingerCount(event: event, removing: touches)
        if let touch = activeTouch, touches.contains(touch) {
            cancelEdit()
        }
    }

    private func activeFingerCount(event: UIEvent?, adding: Set<UITouch> = [], removing: Set<UITouch> = []) -> Int {
        if let touches = event?.touches(for: self) {
            fingerTouches = touches.filter {
                $0.type == .direct && $0.phase != .ended && $0.phase != .cancelled && !removing.contains($0)
            }
        } else {
            fingerTouches = fingerTouches.filter {
                $0.phase != .ended && $0.phase != .cancelled && !removing.contains($0)
            }
        }
        for touch in adding where touch.type == .direct && touch.phase != .ended && touch.phase != .cancelled && !removing.contains(touch) {
            fingerTouches.insert(touch)
        }
        return fingerTouches.count
    }

    @objc private func panCanvas(_ gesture: UIPanGestureRecognizer) {
        let movement = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        switch gesture.state {
        case .began, .changed:
            guard activeTouch?.type != .pencil, gesture.numberOfTouches == 2 else { return }
            stopFitting()
            cancelEdit()
            camera.x -= movement.x / zoom
            camera.y -= movement.y / zoom
            session.updateViewport(CanvasViewport(origin: camera, zoom: zoom))
            updateDeleteButton()
            setNeedsDisplay()
        case .ended, .cancelled:
            session.commitViewport()
        default:
            break
        }
    }

    @objc private func pinchCanvas(_ gesture: UIPinchGestureRecognizer) {
        let scale = gesture.scale
        gesture.scale = 1
        switch gesture.state {
        case .began, .changed:
            guard activeTouch?.type != .pencil, gesture.numberOfTouches == 2, scale.isFinite, scale > 0 else { return }
            let lowerBound = min(Self.minZoom, zoom)
            let newZoom = min(max(zoom * scale, lowerBound), Self.maxZoom)
            guard newZoom != zoom else { return }
            stopFitting()
            cancelEdit()
            let focus = gesture.location(in: self)
            let worldFocus = worldPoint(at: focus)
            let newOrigin = CGPoint(x: worldFocus.x - focus.x / newZoom, y: worldFocus.y - focus.y / newZoom)
            applyViewport(CanvasViewport(origin: newOrigin, zoom: newZoom))
        case .ended, .cancelled:
            session.commitViewport()
        default:
            break
        }
    }

    @objc private func handleFitTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        cancelEdit()
        let viewport = fitViewport ?? convert(bounds.inset(by: safeAreaInsets), to: nil)
        fitDrawing(in: viewport)
    }

    @objc private func handleFilesSwipe(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .ended else { return }
        cancelEdit()
        onOpenFiles?()
    }

    func fitDrawing(in windowViewport: CGRect) {
        let ink = session.strokes.reduce(CGRect.null) { $0.union($1.bounds) }
        guard !ink.isNull else { return }

        let viewport = convert(windowViewport, from: nil).intersection(bounds)
        guard !viewport.isEmpty else { return }
        let padding = min(24, viewport.width / 4, viewport.height / 4)
        let available = viewport.insetBy(dx: padding, dy: padding)
        let fittedZoom = min(1, available.width / ink.width, available.height / ink.height)
        guard fittedZoom.isFinite, fittedZoom > 0 else { return }

        cancelEdit()
        stopFitting()
        let destination = CanvasViewport(
            origin: CGPoint(x: ink.midX - available.midX / fittedZoom, y: ink.midY - available.midY / fittedZoom),
            zoom: fittedZoom
        )
        guard camera != destination.origin || zoom != destination.zoom else { return }
        if UIAccessibility.isReduceMotionEnabled || window == nil {
            applyViewport(destination)
            session.commitViewport()
            return
        }

        fitAnimation = FitAnimation(
            start: CanvasViewport(origin: camera, zoom: zoom),
            end: destination,
            anchor: CGPoint(x: available.midX, y: available.midY),
            startTime: CACurrentMediaTime()
        )
        let link = CADisplayLink(target: self, selector: #selector(updateFit(_:)))
        fitDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func updateFit(_ link: CADisplayLink) {
        guard let fitAnimation else { return }
        let fraction = CGFloat(max(0, (link.targetTimestamp - fitAnimation.startTime) / Self.fitDuration))
        if fraction >= 1 {
            applyViewport(fitAnimation.end)
            stopFitting()
            session.commitViewport()
        } else {
            applyViewport(fitAnimation.viewport(at: fraction))
        }
    }

    private func applyViewport(_ viewport: CanvasViewport) {
        camera = viewport.origin
        zoom = viewport.zoom
        session.updateViewport(viewport)
        updateDeleteButton()
        setNeedsDisplay()
    }

    private func stopFitting() {
        fitDisplayLink?.invalidate()
        fitDisplayLink = nil
        fitAnimation = nil
    }

    private func beginEdit(_ touch: UITouch) {
        stopFitting()
        activeTouch = touch
        let point = worldPoint(for: touch)
        if touch.type == .direct {
            beginSelection(at: point, screen: touch.preciseLocation(in: self))
        } else {
            selectedIDs.removeAll()
            switch tool {
            case .pencil:
                draft = StrokeDraft(at: point, color: inkColor, width: inkWidth)
            case .eraser:
                erase(from: point, to: point)
            }
        }
        updateDeleteButton()
        setNeedsDisplay()
    }

    private func updateEdit(_ touch: UITouch) {
        let point = worldPoint(for: touch)
        if let draft {
            draft.append(point)
        } else if let previous = lastEraserPoint {
            erase(from: previous, to: point)
        } else if selectionAction != nil {
            updateSelection(at: point, screen: touch.preciseLocation(in: self))
        }
        setNeedsDisplay()
    }

    private func cancelEdit() {
        fingerTouches = fingerTouches.filter { $0.phase != .ended && $0.phase != .cancelled }
        guard activeTouch != nil else { return }
        activeTouch = nil
        draft = nil
        erased.removeAll()
        lastEraserPoint = nil
        selectionAction = nil
        updateDeleteButton()
        setNeedsDisplay()
    }

    private func beginSelection(at point: CGPoint, screen: CGPoint) {
        if let worldBox = baseSelectionWorldBounds() {
            let screenBox = selectionScreenRect(for: worldBox)
            let screenCornersList = corners(of: screenBox)
            let worldCornersList = corners(of: worldBox)
            for index in screenCornersList.indices {
                let corner = screenCornersList[index]
                if hypot(screen.x - corner.x, screen.y - corner.y) <= 24 {
                    let worldCorner = worldCornersList[index]
                    let opposite = worldCornersList[(index + 2) % 4]
                    let offset = CGPoint(x: point.x - worldCorner.x, y: point.y - worldCorner.y)
                    selectionAction = .resize(
                        anchor: opposite,
                        initialHandle: worldCorner,
                        grabOffset: offset,
                        initialBounds: worldBox,
                        scale: 1
                    )
                    return
                }
            }
            if screenBox.insetBy(dx: -10, dy: -10).contains(screen) {
                selectionAction = .move(startWorld: point, translation: .zero)
                return
            }
        }
        selectionAction = .lasso(startScreen: screen, points: [point], maxDragDistance: 0)
    }

    private func updateSelection(at point: CGPoint, screen: CGPoint) {
        guard let selectionAction else { return }
        switch selectionAction {
        case .lasso(let startScreen, var points, let maxDrag):
            if let last = points.last, last != point {
                points.append(point)
            }
            let dist = max(maxDrag, hypot(screen.x - startScreen.x, screen.y - startScreen.y))
            self.selectionAction = .lasso(startScreen: startScreen, points: points, maxDragDistance: dist)
        case .move(let startWorld, _):
            let translation = CGPoint(x: point.x - startWorld.x, y: point.y - startWorld.y)
            self.selectionAction = .move(startWorld: startWorld, translation: translation)
        case .resize(let anchor, let initialHandle, let grabOffset, let initialBounds, _):
            let diag = CGPoint(x: initialHandle.x - anchor.x, y: initialHandle.y - anchor.y)
            let diagLenSq = diag.x * diag.x + diag.y * diag.y
            guard diagLenSq > 0 else { return }
            let targetHandle = CGPoint(x: point.x - grabOffset.x, y: point.y - grabOffset.y)
            let delta = CGPoint(x: targetHandle.x - anchor.x, y: targetHandle.y - anchor.y)
            let rawScale = (delta.x * diag.x + delta.y * diag.y) / diagLenSq
            let minExtent = 16 / zoom
            let maxDim = max(initialBounds.width, initialBounds.height, 1)
            let minScale = max(0.1, minExtent / maxDim)
            let clampedScale = min(max(rawScale, minScale), 20)
            self.selectionAction = .resize(
                anchor: anchor,
                initialHandle: initialHandle,
                grabOffset: grabOffset,
                initialBounds: initialBounds,
                scale: clampedScale
            )
        }
    }

    private func finishSelection(_ action: SelectionAction) {
        switch action {
        case .lasso(_, let points, let maxDragDistance):
            if maxDragDistance < 8, let tap = points.last {
                let radius = 14 / zoom
                if let hit = session.strokes.last(where: { $0.intersectsEraser(from: tap, to: tap, radius: radius) }) {
                    selectedIDs = [hit.id]
                } else {
                    selectedIDs.removeAll()
                }
            } else if points.count >= 3 {
                let lassoPath = CGMutablePath()
                lassoPath.move(to: points[0])
                for point in points.dropFirst() {
                    lassoPath.addLine(to: point)
                }
                lassoPath.closeSubpath()
                let lassoBounds = lassoPath.boundingBoxOfPath
                selectedIDs = Set(session.strokes.compactMap { stroke in
                    guard stroke.bounds.intersects(lassoBounds) else { return nil }
                    let center = CGPoint(x: stroke.bounds.midX, y: stroke.bounds.midY)
                    if lassoPath.contains(center) {
                        return stroke.id
                    }
                    let insideCount = stroke.points.reduce(0) { $0 + (lassoPath.contains($1) ? 1 : 0) }
                    return insideCount >= max(1, (stroke.points.count + 2) / 3) ? stroke.id : nil
                })
            } else {
                selectedIDs.removeAll()
            }
            session.commitViewport()
            updateDeleteButton()
            setNeedsDisplay()
        case .move(_, let translation):
            if hypot(translation.x * zoom, translation.y * zoom) >= 1.5 {
                session.transform(selectedIDs, translation: translation)
            } else {
                session.commitViewport()
            }
            updateDeleteButton()
        case .resize(let anchor, _, _, _, let scale):
            if abs(scale - 1) >= 0.003 {
                session.transform(selectedIDs, scale: scale, anchor: anchor)
            } else {
                session.commitViewport()
            }
            updateDeleteButton()
        }
    }

    @objc private func deleteSelection() {
        let ids = selectedIDs
        guard !ids.isEmpty else { return }
        selectedIDs.removeAll()
        selectionAction = nil
        session.erase(ids)
        drawingRevision = session.revision
        updateDeleteButton()
        setNeedsDisplay()
    }

    private func makeDeleteButton() -> UIButton {
        var config = UIButton.Configuration.glass()
        config.image = UIImage(systemName: "trash")
        config.title = "Delete"
        config.imagePadding = 6
        config.baseForegroundColor = .label
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 9, leading: 14, bottom: 9, trailing: 14)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 15, weight: .medium)
            return outgoing
        }
        let button = UIButton(configuration: config)
        button.isHidden = true
        button.accessibilityLabel = "Delete selection"
        button.addTarget(self, action: #selector(deleteSelection), for: .touchUpInside)
        return button
    }

    private func updateDeleteButton() {
        guard selectionAction == nil,
              let worldBox = baseSelectionWorldBounds(),
              bounds.width > 0, bounds.height > 0 else {
            deleteButton.isHidden = true
            return
        }
        let screenBox = selectionScreenRect(for: worldBox)
        let size = deleteButton.sizeThatFits(bounds.size)
        let width = max(size.width, 96)
        let height = max(size.height, 38)
        let margin: CGFloat = 12
        let minX = safeAreaInsets.left + margin + width / 2
        let maxX = max(minX, bounds.width - safeAreaInsets.right - margin - width / 2)
        let centerX = min(max(screenBox.midX, minX), maxX)

        let minY = safeAreaInsets.top + margin + height / 2
        let maxY = max(minY, bounds.height - safeAreaInsets.bottom - margin - height / 2)
        let belowY = screenBox.maxY + margin + height / 2
        let targetY = belowY <= maxY ? belowY : (screenBox.minY - margin - height / 2)
        let centerY = min(max(targetY, minY), maxY)

        deleteButton.bounds = CGRect(origin: .zero, size: CGSize(width: width, height: height))
        deleteButton.center = CGPoint(x: centerX, y: centerY)
        deleteButton.isHidden = false
    }

    private func baseSelectionWorldBounds() -> CGRect? {
        guard !selectedIDs.isEmpty else { return nil }
        let box = session.strokes.reduce(CGRect.null) { partial, stroke in
            selectedIDs.contains(stroke.id) ? partial.union(stroke.bounds) : partial
        }
        return box.isNull ? nil : box
    }

    private func activeSelectionWorldBounds() -> CGRect? {
        guard let base = baseSelectionWorldBounds() else { return nil }
        switch selectionAction {
        case .move(_, let translation):
            return base.offsetBy(dx: translation.x, dy: translation.y)
        case .resize(let anchor, _, _, _, let scale):
            return CGRect(
                x: anchor.x + (base.minX - anchor.x) * scale,
                y: anchor.y + (base.minY - anchor.y) * scale,
                width: base.width * scale,
                height: base.height * scale
            ).standardized
        case .lasso, .none:
            return base
        }
    }

    private func selectionScreenRect(for worldBox: CGRect) -> CGRect {
        let origin = screenPoint(at: worldBox.origin)
        let screenRect = CGRect(
            x: origin.x,
            y: origin.y,
            width: worldBox.width * zoom,
            height: worldBox.height * zoom
        )
        return screenRect.insetBy(dx: -10, dy: -10)
    }

    private func corners(of rect: CGRect) -> [CGPoint] {
        [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY)
        ]
    }

    private func screenPoint(at worldPoint: CGPoint) -> CGPoint {
        CGPoint(x: (worldPoint.x - camera.x) * zoom, y: (worldPoint.y - camera.y) * zoom)
    }

    private func erase(from start: CGPoint, to end: CGPoint) {
        lastEraserPoint = end
        let radius = 11 / zoom
        for stroke in session.strokes where !erased.contains(stroke.id) {
            if stroke.intersectsEraser(from: start, to: end, radius: radius) {
                erased.insert(stroke.id)
            }
        }
    }

    private func worldPoint(for touch: UITouch) -> CGPoint {
        worldPoint(at: touch.preciseLocation(in: self))
    }

    private func worldPoint(at point: CGPoint) -> CGPoint {
        CGPoint(x: point.x / zoom + camera.x, y: point.y / zoom + camera.y)
    }

    private func drawGrid(in context: CGContext, visible: CGRect, dark: Bool) {
        let spacing = Self.gridSpacing
        let screenSpacing = spacing * zoom
        let fadeStart: CGFloat = 7
        let fadeEnd: CGFloat = 3.5
        guard screenSpacing > fadeEnd else { return }

        let alpha = min(1, max(0, (screenSpacing - fadeEnd) / (fadeStart - fadeEnd)))
        let dotColor = dark ? UIColor(white: 0.23, alpha: alpha) : UIColor(red: 0.84, green: 0.83, blue: 0.80, alpha: alpha)
        let halfSpacing = spacing / 2
        let diameter = Self.gridDotDiameter
        let radius = diameter / 2
        let firstCol = Int(floor((visible.minX - radius - halfSpacing) / spacing))
        let lastCol = Int(ceil((visible.maxX + radius - halfSpacing) / spacing))
        let firstRow = Int(floor((visible.minY - radius - halfSpacing) / spacing))
        let lastRow = Int(ceil((visible.maxY + radius - halfSpacing) / spacing))
        guard firstCol <= lastCol, firstRow <= lastRow else { return }

        let useEllipses = screenSpacing >= 12
        var rects: [CGRect] = []
        if !useEllipses {
            rects.reserveCapacity((lastRow - firstRow + 1) * (lastCol - firstCol + 1))
        }

        for row in firstRow...lastRow {
            let y = CGFloat(row) * spacing + halfSpacing - radius
            for col in firstCol...lastCol {
                let dotRect = CGRect(x: CGFloat(col) * spacing + halfSpacing - radius, y: y, width: diameter, height: diameter)
                if useEllipses {
                    context.addEllipse(in: dotRect)
                } else {
                    rects.append(dotRect)
                }
            }
        }

        context.saveGState()
        context.setFillColor(dotColor.cgColor)
        if useEllipses {
            context.fillPath()
        } else {
            context.fill(rects)
        }
        context.restoreGState()
    }
}
