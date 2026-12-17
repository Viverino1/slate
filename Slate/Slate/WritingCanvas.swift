import Metal
import UIKit

enum SystemBarDragPhase {
    case changed
    case ended
    case cancelled
}

enum ProblemSwipe {
    case dragging(forward: Bool, progress: CGFloat)
    case navigate(forward: Bool)
    case cancelled
}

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

    private struct PanGestureState {
        let initialZoom: CGFloat
        var translation: CGPoint = .zero
        var velocity: CGPoint = .zero
        var lastMotion: CFTimeInterval = 0
        var didPinch = false
    }

    private struct ThreeFingerPan {
        enum Axis { case vertical, horizontal }

        let startProgress: CGFloat
        var axis: Axis?
        var lastVelocityY: CGFloat = 0
        var lastMotion: CFTimeInterval = 0

        mutating func lockAxis(for translation: CGPoint) {
            guard axis == nil else { return }
            let horizontal = abs(translation.x)
            let vertical = abs(translation.y)
            if vertical >= 8, vertical >= horizontal * 1.25 {
                axis = .vertical
            } else if horizontal >= 8, horizontal >= vertical * 1.25 {
                axis = .horizontal
            }
        }

        func progress(at translationY: CGFloat) -> CGFloat {
            min(max(startProgress + translationY / 120, 0), 1)
        }
    }

    private enum SelectionAction {
        case lasso(startScreen: CGPoint, points: [CGPoint], maxDragDistance: CGFloat)
        case move(startWorld: CGPoint, translation: CGPoint)
        case resize(anchor: CGPoint, initialHandle: CGPoint, grabOffset: CGPoint, initialBounds: CGRect, scale: CGFloat)
    }

    private static let minZoom: CGFloat = 0.05
    private static let maxZoom: CGFloat = 5
    private static let fitDuration: CFTimeInterval = 0.36
    private static let shapeHoldDelay: TimeInterval = 0.36
    private static let shapeHoldMoveTolerance: CGFloat = 7
    private var session: CanvasSession
    private var metalView: CanvasMetalView?
    private let overlayView = CanvasOverlayView()
    private let eraserCursorLayer = CALayer()
    private let eraserHaloLayer = CAShapeLayer()
    private let eraserRingLayer = CAShapeLayer()
    private var spatialGrid = SpatialGrid(strokes: [], pages: [])
    private var spatialGridRevision = -1
    private var camera = CGPoint.zero
    private var zoom: CGFloat = 1
    private var drawingRevision = 0
    private var fingerTouches: Set<UITouch> = []
    private var activeTouch: UITouch?
    private var selectionPanCenter: CGPoint?
    private var draft: StrokeDraft?
    private var shapeHoldTimer: Timer?
    private var holdAnchorScreen: CGPoint?
    private var snappedShape: SnapShapeKind?
    private var erased: Set<UUID> = []
    private var precisionFragments: [UUID: [InkStroke]] = [:]
    private var pendingPDFErasePatches: [UUID: PDFImporter.LivePDFErasePatch] = [:]
    private var pdfEraseBuffers: [UUID: PDFImporter.PDFObjectEraseBuffer] = [:]
    private var lastEraserPoint: CGPoint?
    private var selectedIDs: Set<UUID> = [] {
        didSet { cachedSelectionBounds = nil }
    }
    private var selectedPageIDs: Set<UUID> = [] {
        didSet { cachedSelectionBounds = nil }
    }
    private var selectedCutouts: [(sourceID: UUID, erasedSource: CanvasPDFPage, cutout: CanvasPDFPage)] = [] {
        didSet { cachedSelectionBounds = nil }
    }
    private var cachedSelectionBounds: CGRect?
    private var selectionAction: SelectionAction?
    private var fitAnimation: FitAnimation?
    private var fitDisplayLink: CADisplayLink?
    private var panGesture: UIPanGestureRecognizer?
    private var panGestureState: PanGestureState?
    private var panMomentum: (motion: CanvasPanMomentum, startedAt: CFTimeInterval)?
    private var panDisplayLink: CADisplayLink?
    private var pinchGesture: UIPinchGestureRecognizer?
    private var systemBarPanGesture: UIPanGestureRecognizer?
    private var threeFingerPan: ThreeFingerPan?
    private let feedback = UIImpactFeedbackGenerator(style: .light)

    private var isTransformingSelection: Bool {
        switch selectionAction {
        case .move, .resize: true
        case .lasso, .none: false
        }
    }

    private var isHoldingSelection: Bool {
        activeTouch?.type == .direct && isTransformingSelection
    }

    var tool: WritingTool = .pencil {
        didSet {
            if tool != oldValue {
                cancelEdit()
            }
        }
    }
    var eraserMode: EraserMode = .object {
        didSet {
            if tool == .eraser, eraserMode != oldValue { cancelEdit() }
        }
    }
    var inkColor: InkColor = .adaptive
    var inkWidth: CGFloat = InkStroke.defaultWidth
    var highlighterColor: HighlighterColor = .green
    var highlighterWidth: CGFloat = InkStroke.defaultHighlighterWidth
    var fitViewport: CGRect?
    var menuModel: CanvasMenuModel?
    private var workbookFocus: WorkbookFocus?

    func setWorkbookFocus(_ focus: WorkbookFocus?) {
        guard workbookFocus != focus else { return }
        workbookFocus = focus
        guard let focus else { return }
        stopFitting()
        stopPanMomentum()
        applyViewport(CanvasViewport(origin: CGPoint(x: camera.x, y: focus.y - 96 / zoom), zoom: zoom))
        session.commitViewport()
    }

    func setSession(_ newSession: CanvasSession) {
        guard newSession !== session else { return }
        stopFitting()
        stopPanMomentum(commit: false)
        cancelEdit()
        session = newSession
        drawingRevision = newSession.revision
        spatialGridRevision = -1
        pendingPDFErasePatches.removeAll()
        pdfEraseBuffers.removeAll()
        erased.removeAll()
        precisionFragments.removeAll()
        lastEraserPoint = nil
        selectedIDs.removeAll()
        selectedPageIDs.removeAll()
        selectedCutouts.removeAll()
        selectionAction = nil
        cachedSelectionBounds = nil
        metalView?.clearLivePDFErases()
        camera = newSession.viewport.origin
        zoom = newSession.viewport.zoom
        updateEraserCursorLayer()
        updateSelectionMenu()
        setCanvasNeedsDisplay()
        invalidateOverlayIfActive()
    }
    var systemBarProgress: CGFloat = 0
    var onSystemBarDrag: ((CGFloat, SystemBarDragPhase) -> Void)?
    var onProblemSwipe: ((ProblemSwipe) -> Void)?
    var onShowAnswerKey: (() -> Void)? {
        didSet { answerKeySwipe.isEnabled = onShowAnswerKey != nil }
    }
    private lazy var answerKeySwipe = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleAnswerKeySwipe(_:)))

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

        if let device = MTLCreateSystemDefaultDevice(),
           let metal = CanvasMetalView(frame: bounds, metalDevice: device) {
            metal.frameProvider = { [weak self] in
                self?.makeMetalFrame()
            }
            addSubview(metal)
            metalView = metal
        }
        overlayView.canvas = self
        overlayView.frame = bounds
        overlayView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlayView.isHidden = true
        addSubview(overlayView)

        let cursorRect = CGRect(x: 0, y: 0, width: 22, height: 22)
        let cursorPath = CGPath(ellipseIn: cursorRect, transform: nil)
        eraserCursorLayer.bounds = cursorRect
        eraserCursorLayer.isHidden = true
        eraserHaloLayer.frame = cursorRect
        eraserHaloLayer.path = cursorPath
        eraserHaloLayer.lineWidth = 2.5
        eraserRingLayer.frame = cursorRect
        eraserRingLayer.path = cursorPath
        eraserRingLayer.lineWidth = 1.25
        eraserCursorLayer.addSublayer(eraserHaloLayer)
        eraserCursorLayer.addSublayer(eraserRingLayer)
        layer.addSublayer(eraserCursorLayer)

        let directType = [NSNumber(value: UITouch.TouchType.direct.rawValue)]

        let pastePress = UILongPressGestureRecognizer(target: self, action: #selector(showPasteMenu(_:)))
        pastePress.allowedTouchTypes = directType
        pastePress.minimumPressDuration = 0.45
        pastePress.allowableMovement = 8
        pastePress.delegate = self
        addGestureRecognizer(pastePress)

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

        let systemBarPan = UIPanGestureRecognizer(target: self, action: #selector(handleSystemBarPan(_:)))
        systemBarPan.minimumNumberOfTouches = 3
        systemBarPan.maximumNumberOfTouches = 3
        systemBarPan.allowedTouchTypes = directType
        systemBarPan.cancelsTouchesInView = false
        systemBarPan.delegate = self
        systemBarPanGesture = systemBarPan
        addGestureRecognizer(systemBarPan)

        answerKeySwipe.edges = .right
        answerKeySwipe.maximumNumberOfTouches = 1
        answerKeySwipe.allowedTouchTypes = directType
        answerKeySwipe.delegate = self
        answerKeySwipe.isEnabled = false
        addGestureRecognizer(answerKeySwipe)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: WritingCanvas, _) in
            view.setCanvasNeedsDisplay()
            view.invalidateOverlayIfActive()
            view.updateEraserCursorLayer()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        metalView?.frame = bounds
        overlayView.frame = bounds
        updateSelectionMenu()
        invalidateOverlayIfActive()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Use init(session:)")
    }

    func refreshDrawing(revision: Int) {
        guard drawingRevision != revision else { return }
        drawingRevision = revision
        cachedSelectionBounds = nil
        stopFitting()
        stopPanMomentum(commit: false)
        cancelEdit()
        selectedIDs.formIntersection(Set(session.strokes.filter(session.isStrokeVisible).map(\.id)))
        selectedPageIDs.formIntersection(Set(session.pdfPages.filter(session.isPageVisible).map(\.id)))
        selectedCutouts.removeAll()
        applyViewport(session.viewport)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        gestureRecognizer !== systemBarPanGesture || !isHoldingSelection
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UILongPressGestureRecognizer {
            return activeTouch?.type == .direct && !isHoldingSelection && fingerTouches.count == 1
                && HandwritingClipboard.shared.hasInk
        }
        if gestureRecognizer === answerKeySwipe || gestureRecognizer === systemBarPanGesture {
            return !isHoldingSelection && activeTouch?.type != .pencil
        }
        if isHoldingSelection,
           gestureRecognizer === panGesture || gestureRecognizer === pinchGesture {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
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
            stopPanMomentum()
            cancelShapeHold()
        }
    }

    private func ensureGrid() -> SpatialGrid {
        if session.revision != spatialGridRevision {
            let hiddenStrokes = Set(session.strokes.filter { !session.isStrokeVisible($0) }.map(\.id))
            let hiddenPages = Set(session.pdfPages.filter { !session.isPageVisible($0) }.map(\.id))
            spatialGrid = SpatialGrid(
                strokes: session.strokes,
                pages: session.pdfPages,
                hiddenStrokeIDs: hiddenStrokes,
                hiddenPageIDs: hiddenPages
            )
            spatialGridRevision = session.revision
        }
        return spatialGrid
    }

    private func setCanvasNeedsDisplay() {
        metalView?.setNeedsDisplay()
    }

    private func makeMetalFrame() -> CanvasMetalFrame {
        let dark = traitCollection.userInterfaceStyle == .dark
        let hiddenStrokes = (isTransformingSelection ? erased.union(selectedIDs) : erased)
            .union(session.strokes.filter { !session.isStrokeVisible($0) }.map(\.id))
        // Coalesced Pencil samples can touch the same texture before the next frame.
        for (pageID, patch) in pendingPDFErasePatches {
            guard let buffer = pdfEraseBuffers[pageID] else { continue }
            metalView?.applyLivePDFErase(patch: patch, bytes: buffer.bytes)
        }
        pendingPDFErasePatches.removeAll(keepingCapacity: true)
        let hiddenPages = (isTransformingSelection ? selectedPageIDs : [])
            .union(session.pdfPages.filter { !session.isPageVisible($0) }.map(\.id))
        var overriddenPages: [UUID: CanvasPDFPage] = [:]
        if isTransformingSelection && !selectedCutouts.isEmpty {
            for item in selectedCutouts {
                overriddenPages[item.sourceID] = item.erasedSource
            }
        }
        let floatingCutouts = isTransformingSelection ? selectedCutouts.map(\.cutout) : []
        let transform: CanvasSelectionTransform? = switch selectionAction {
        case .move(_, let translation):
            CanvasSelectionTransform(origin: .zero, scale: 1, offset: translation)
        case .resize(let anchor, _, _, _, let scale):
            CanvasSelectionTransform(origin: anchor, scale: scale, offset: .zero)
        case .lasso, .none:
            nil
        }
        return CanvasMetalFrame(
            session: session,
            grid: ensureGrid(),
            camera: camera,
            zoom: zoom,
            dark: dark,
            hiddenStrokeIDs: hiddenStrokes,
            hiddenPageIDs: hiddenPages,
            overriddenPages: overriddenPages,
            floatingCutoutPages: floatingCutouts,
            selectedStrokeIDs: selectedIDs,
            selectedPageIDs: selectedPageIDs,
            selectionTransform: transform,
            draft: draft,
            precisionFragments: precisionFragments.values.flatMap { $0 }
        )
    }

    fileprivate func drawActiveOverlay(in context: CGContext, dirtyRect: CGRect) {
        if selectionAction != nil || !selectedIDs.isEmpty || !selectedPageIDs.isEmpty || !selectedCutouts.isEmpty {
            drawSelectionOverlay(in: context)
        }
    }

    private func updateEraserCursorLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        guard let eraserPoint = lastEraserPoint else {
            eraserCursorLayer.isHidden = true
            CATransaction.commit()
            return
        }
        let dark = traitCollection.userInterfaceStyle == .dark
        let ringColor = dark ? UIColor.white : UIColor(white: 0.15, alpha: 1)
        let haloColor = dark ? UIColor(white: 0, alpha: 0.35) : UIColor(white: 1, alpha: 0.65)
        eraserRingLayer.fillColor = ringColor.withAlphaComponent(0.06).cgColor
        eraserHaloLayer.fillColor = nil
        eraserHaloLayer.strokeColor = haloColor.cgColor
        eraserRingLayer.strokeColor = ringColor.withAlphaComponent(0.85).cgColor
        eraserCursorLayer.position = screenPoint(at: eraserPoint)
        eraserCursorLayer.isHidden = false
        CATransaction.commit()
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
        menuModel?.pastePoint = nil
        stopPanMomentum()
        let liveFingers = activeFingerCount(event: event, adding: touches)
        if let active = activeTouch, active.phase == .ended || active.phase == .cancelled {
            cancelEdit()
        }
        if let pencil = touches.first(where: { $0.type == .pencil }), activeTouch?.type != .pencil {
            cancelSystemBarPan()
            cancelEdit()
            beginEdit(pencil)
        } else if liveFingers > 1 {
            if isHoldingSelection {
                selectionPanCenter = selectionNavigationCenter()
            } else if activeTouch?.type != .pencil {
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
        let liveFingers = activeFingerCount(event: event)
        if isHoldingSelection {
            if panWhileHoldingSelection() { return }
        } else if activeTouch?.type != .pencil, liveFingers > 1 {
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
        endSelectionPanIfNeeded()
        guard let touch = activeTouch, touches.contains(touch) else { return }
        if snappedShape == nil {
            for sample in event?.coalescedTouches(for: touch) ?? [touch] {
                updateEdit(sample)
            }
            if let draft {
                _ = draft.append(worldPoint(for: touch), minDistance: 0)
            }
        }
        let ink = draft.map { draft -> InkStroke in
            let ys = draft.points.map(\.y)
            let midY = ((ys.min() ?? 0) + (ys.max() ?? 0)) / 2
            return InkStroke(draft: draft, workbookPart: session.workbookPart(forContentAtY: midY))
        }
        let removed = erased
        let strokeFragments = precisionFragments
        var removedPages: Set<UUID> = []
        let finalizedPDFErases: [(sourceID: UUID, erasedSource: CanvasPDFPage, bytes: [UInt8], width: Int, height: Int)] = pdfEraseBuffers.compactMap { id, buffer in
            guard buffer.didModify else { return nil }
            if buffer.isCompletelyEmpty {
                removedPages.insert(id)
                return nil
            }
            guard let finalized = buffer.finalizeErasedPage() else { return nil }
            return (sourceID: id, erasedSource: finalized, bytes: buffer.bytes, width: buffer.width, height: buffer.height)
        }
        pdfEraseBuffers.removeAll()
        let completedSelection = selectionAction
        let wasTransforming = isTransformingSelection
        cancelEdit()
        session.updateViewport(CanvasViewport(origin: camera, zoom: zoom))
        if let ink {
            session.draw(ink)
            setCanvasNeedsDisplay()
        } else if !removed.isEmpty || !removedPages.isEmpty || !finalizedPDFErases.isEmpty {
            session.commitPDFCutoutsDelete(
                cutouts: finalizedPDFErases.map { ($0.sourceID, $0.erasedSource) },
                extraStrokeIDs: removed.subtracting(strokeFragments.keys),
                extraPageIDs: removedPages,
                strokeFragments: strokeFragments
            )
            for item in finalizedPDFErases {
                metalView?.commitLivePDFErase(for: item.erasedSource, bytes: item.bytes, width: item.width, height: item.height)
            }
            setCanvasNeedsDisplay()
        } else if let completedSelection {
            finishSelection(completedSelection)
            if wasTransforming {
                cachedSelectionBounds = nil
                setCanvasNeedsDisplay()
            }
        } else {
            session.commitViewport()
        }
        drawingRevision = session.revision
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        _ = activeFingerCount(event: event, removing: touches)
        endSelectionPanIfNeeded()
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

    private func selectionNavigationCenter() -> CGPoint? {
        guard isHoldingSelection, let activeTouch, fingerTouches.contains(activeTouch),
              fingerTouches.count == 3 else { return nil }
        let navigationPoints = fingerTouches.lazy.filter { $0 !== activeTouch }.map { $0.location(in: self) }
        return navigationPoints.reduce(.zero) {
            CGPoint(x: $0.x + $1.x / 2, y: $0.y + $1.y / 2)
        }
    }

    private func panWhileHoldingSelection() -> Bool {
        let previous = selectionPanCenter
        selectionPanCenter = selectionNavigationCenter()
        guard let activeTouch, let previous, let center = selectionPanCenter, center != previous else { return false }
        let origin = CGPoint(
            x: camera.x - (center.x - previous.x) / zoom,
            y: camera.y - (center.y - previous.y) / zoom
        )
        applyViewport(
            CanvasViewport(origin: origin, zoom: zoom),
            keepingSelectionAt: activeTouch.preciseLocation(in: self)
        )
        return true
    }

    private func endSelectionPanIfNeeded() {
        if selectionPanCenter != nil, selectionNavigationCenter() == nil {
            selectionPanCenter = nil
            session.commitViewport()
        }
    }

    @objc private func panCanvas(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        let velocity = gesture.velocity(in: self)

        switch gesture.state {
        case .began, .changed:
            guard !isHoldingSelection, activeTouch?.type != .pencil, gesture.numberOfTouches == 2 else { return }
            stopFitting()
            stopPanMomentum()
            cancelEdit()
            var state = panGestureState ?? PanGestureState(initialZoom: zoom)
            let movement = CGPoint(x: translation.x - state.translation.x, y: translation.y - state.translation.y)
            state.translation = translation
            state.velocity = velocity
            state.lastMotion = CACurrentMediaTime()
            panGestureState = state
            applyViewport(CanvasViewport(
                origin: CGPoint(x: camera.x - movement.x / zoom, y: camera.y - movement.y / zoom),
                zoom: zoom
            ))
        case .ended:
            let state = panGestureState
            panGestureState = nil
            if let state, !state.didPinch, CACurrentMediaTime() - state.lastMotion <= 0.10 {
                // UIKit can zero the velocity after one of the two fingers lifts.
                let releaseVelocity = velocity == .zero ? state.velocity : velocity
                if startPanMomentum(screenVelocity: releaseVelocity) { return }
            }
            session.commitViewport()
        case .cancelled, .failed:
            panGestureState = nil
            session.commitViewport()
        default:
            break
        }
    }

    private func startPanMomentum(screenVelocity: CGPoint) -> Bool {
        guard window != nil, let motion = CanvasPanMomentum(
            origin: camera, screenVelocity: screenVelocity, zoom: zoom,
            decelerationRate: Double(UIScrollView.DecelerationRate.normal.rawValue)
        ) else { return false }

        panMomentum = (motion, CACurrentMediaTime())
        let link = CADisplayLink(target: self, selector: #selector(updatePanMomentum(_:)))
        panDisplayLink = link
        link.add(to: .main, forMode: .common)
        return true
    }

    @objc private func updatePanMomentum(_ link: CADisplayLink) {
        guard let panMomentum else { return }
        let elapsed = link.targetTimestamp - panMomentum.startedAt
        applyViewport(CanvasViewport(origin: panMomentum.motion.origin(after: elapsed), zoom: zoom))
        if elapsed >= panMomentum.motion.duration {
            stopPanMomentum()
        }
    }

    private func stopPanMomentum(commit: Bool = true) {
        guard panMomentum != nil else { return }
        panDisplayLink?.invalidate()
        panDisplayLink = nil
        panMomentum = nil
        if commit { session.commitViewport() }
    }

    @objc private func pinchCanvas(_ gesture: UIPinchGestureRecognizer) {
        let scale = gesture.scale
        gesture.scale = 1
        switch gesture.state {
        case .began, .changed:
            guard !isHoldingSelection, activeTouch?.type != .pencil, gesture.numberOfTouches == 2, scale.isFinite, scale > 0 else { return }
            let lowerBound = min(Self.minZoom, zoom)
            let newZoom = min(max(zoom * scale, lowerBound), Self.maxZoom)
            guard newZoom != zoom else { return }
            if let initialZoom = panGestureState?.initialZoom, abs(log(newZoom / initialZoom)) > 0.04 {
                panGestureState?.didPinch = true
            }
            stopFitting()
            stopPanMomentum()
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

    func fitToInk() {
        cancelEdit()
        selectedIDs.removeAll()
        selectedPageIDs.removeAll()
        selectedCutouts.removeAll()
        updateSelectionMenu()
        let viewport = fitViewport ?? convert(bounds.inset(by: safeAreaInsets), to: nil)
        fitDrawing(in: viewport)
    }

    @objc private func handleAnswerKeySwipe(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard gesture.state == .ended else { return }
        let movement = gesture.translation(in: self)
        guard -movement.x >= 40, -movement.x > abs(movement.y) else { return }
        onShowAnswerKey?()
    }

    @objc private func handleSystemBarPan(_ gesture: UIPanGestureRecognizer) {
        // The canvas moves as the bar opens. Measure the swipe in window coordinates.
        let translation = gesture.translation(in: window)
        let velocity = gesture.velocity(in: window)
        let threshold: CGFloat = 70
        switch gesture.state {
        case .began, .changed:
            if gesture.state == .began {
                guard !isHoldingSelection, activeTouch?.type != .pencil else { return }
                cancelEdit()
                threeFingerPan = ThreeFingerPan(startProgress: systemBarProgress)
            }
            guard var pan = threeFingerPan else { return }
            pan.lockAxis(for: translation)
            pan.lastVelocityY = velocity.y
            pan.lastMotion = CACurrentMediaTime()
            threeFingerPan = pan
            if pan.axis == .vertical {
                onSystemBarDrag?(pan.progress(at: translation.y), .changed)
            } else if pan.axis == .horizontal {
                onProblemSwipe?(.dragging(forward: translation.x < 0, progress: abs(translation.x) / threshold))
            }
        case .ended:
            guard var pan = threeFingerPan else { return }
            threeFingerPan = nil
            pan.lockAxis(for: translation)
            switch pan.axis {
            case .vertical:
                let releaseVelocity = velocity == .zero && CACurrentMediaTime() - pan.lastMotion <= 0.10
                    ? pan.lastVelocityY : velocity.y
                let projectedTravel = translation.y + releaseVelocity * 0.16
                onSystemBarDrag?(pan.progress(at: projectedTravel), .ended)
            case .horizontal:
                if translation.x <= -threshold || velocity.x <= -500 {
                    onProblemSwipe?(.navigate(forward: true))
                } else if translation.x >= threshold || velocity.x >= 500 {
                    onProblemSwipe?(.navigate(forward: false))
                } else {
                    onProblemSwipe?(.cancelled)
                }
            case nil:
                break
            }
        case .cancelled, .failed:
            cancelSystemBarPan()
        default:
            break
        }
    }

    private func cancelSystemBarPan() {
        guard let pan = threeFingerPan else { return }
        threeFingerPan = nil
        if pan.axis == .vertical {
            onSystemBarDrag?(pan.startProgress, .cancelled)
        } else if pan.axis == .horizontal {
            onProblemSwipe?(.cancelled)
        }
    }

    var visibleWritingWorldRect: CGRect {
        let viewport = screenWritingViewport()
        return CGRect(
            origin: worldPoint(at: viewport.origin),
            size: CGSize(width: viewport.width / zoom, height: viewport.height / zoom)
        )
    }

    private func screenWritingViewport() -> CGRect {
        if let fitViewport {
            let converted = convert(fitViewport, from: nil).intersection(bounds)
            if !converted.isEmpty { return converted }
        }
        let safe = bounds.inset(by: safeAreaInsets)
        return safe.isEmpty ? bounds : safe
    }

    func revealImportedPage(_ pageFrame: CGRect) {
        let viewport = screenWritingViewport()
        guard !viewport.isEmpty else { return }
        let padding = min(24, viewport.width / 4, viewport.height / 4)
        let available = viewport.insetBy(dx: padding, dy: padding)
        let targetZoom = max(min(zoom, available.width / pageFrame.width), Self.minZoom)
        guard targetZoom.isFinite, targetZoom > 0 else { return }

        let currentVisible = CGRect(
            origin: worldPoint(at: available.origin),
            size: CGSize(width: available.width / zoom, height: available.height / zoom)
        )
        let previewHeight = min(pageFrame.height, max(120, available.height * 0.45))
        let topBand = CGRect(x: pageFrame.minX, y: pageFrame.minY, width: pageFrame.width, height: previewHeight)
        if targetZoom == zoom, currentVisible.contains(topBand) {
            return
        }

        let destination = CanvasViewport(
            origin: CGPoint(
                x: pageFrame.midX - available.midX / targetZoom,
                y: pageFrame.minY - available.minY / targetZoom
            ),
            zoom: targetZoom
        )
        animateViewport(to: destination, anchor: CGPoint(x: available.midX, y: available.midY))
    }

    func fitDrawing(in windowViewport: CGRect) {
        let content = session.inkBounds
        guard !content.isNull else { return }

        let viewport = convert(windowViewport, from: nil).intersection(bounds)
        guard !viewport.isEmpty else { return }
        let padding = min(24, viewport.width / 4, viewport.height / 4)
        let available = viewport.insetBy(dx: padding, dy: padding)
        let fittedZoom = min(1, available.width / content.width, available.height / content.height)
        guard fittedZoom.isFinite, fittedZoom > 0 else { return }

        let destination = CanvasViewport(
            origin: CGPoint(x: content.midX - available.midX / fittedZoom, y: content.midY - available.midY / fittedZoom),
            zoom: fittedZoom
        )
        animateViewport(to: destination, anchor: CGPoint(x: available.midX, y: available.midY))
    }

    private func animateViewport(to destination: CanvasViewport, anchor: CGPoint) {
        cancelEdit()
        stopFitting()
        stopPanMomentum()
        guard camera != destination.origin || zoom != destination.zoom else { return }
        if UIAccessibility.isReduceMotionEnabled || window == nil {
            applyViewport(destination)
            session.commitViewport()
            return
        }

        fitAnimation = FitAnimation(
            start: CanvasViewport(origin: camera, zoom: zoom),
            end: destination,
            anchor: anchor,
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

    private func applyViewport(_ viewport: CanvasViewport, keepingSelectionAt screen: CGPoint? = nil) {
        menuModel?.pastePoint = nil
        camera = viewport.origin
        zoom = viewport.zoom
        if let screen {
            updateSelection(at: worldPoint(at: screen), screen: screen)
        }
        session.updateViewport(viewport)
        updateSelectionMenu()
        setCanvasNeedsDisplay()
        invalidateOverlayIfActive()
    }

    private func stopFitting() {
        fitDisplayLink?.invalidate()
        fitDisplayLink = nil
        fitAnimation = nil
    }

    private func invalidateOverlayIfActive() {
        let hasOverlay = selectionAction != nil
            || !selectedIDs.isEmpty
            || !selectedPageIDs.isEmpty
            || !selectedCutouts.isEmpty
        overlayView.isHidden = !hasOverlay
        if hasOverlay {
            overlayView.setNeedsDisplay()
        }
    }

    private func beginEdit(_ touch: UITouch) {
        stopFitting()
        cancelShapeHold()
        activeTouch = touch
        let point = worldPoint(for: touch)
        let pointerSelects = touch.type == .indirectPointer && tool != .eraser
            && (object(at: point) != nil || baseSelectionWorldBounds()?.contains(point) == true)
        if touch.type == .direct || pointerSelects {
            beginSelection(at: point, screen: touch.preciseLocation(in: self))
            if isTransformingSelection {
                setCanvasNeedsDisplay()
            }
            invalidateOverlayIfActive()
        } else {
            let hadSelection = !selectedIDs.isEmpty || !selectedPageIDs.isEmpty || !selectedCutouts.isEmpty
            selectedIDs.removeAll()
            selectedPageIDs.removeAll()
            selectedCutouts.removeAll()
            if hadSelection {
                invalidateOverlayIfActive()
            }
            switch tool {
            case .pencil:
                draft = StrokeDraft(at: point, color: inkColor, width: inkWidth)
                holdAnchorScreen = touch.preciseLocation(in: self)
                setCanvasNeedsDisplay()
            case .highlighter:
                draft = StrokeDraft(at: point, color: inkColor, width: highlighterWidth, highlighterColor: highlighterColor)
                holdAnchorScreen = touch.preciseLocation(in: self)
                setCanvasNeedsDisplay()
            case .eraser:
                erase(from: point, to: point)
            }
        }
        updateSelectionMenu()
    }

    private func updateEdit(_ touch: UITouch) {
        let point = worldPoint(for: touch)
        if let draft {
            if let snappedShape {
                let adjusted = snappedShape.adjusted(toCurrentPoint: point, zoom: zoom)
                if adjusted != snappedShape {
                    self.snappedShape = adjusted
                    draft.applyGeometricPoints(adjusted.strokePoints(zoom: zoom))
                    setCanvasNeedsDisplay()
                }
                return
            }

            let isFinal = touch.phase == .ended || touch.phase == .cancelled
            let minDistance: CGFloat = isFinal ? 0 : 1.75 / max(zoom, 0.25)
            if draft.append(point, minDistance: minDistance) != nil {
                setCanvasNeedsDisplay()
            }

            if !isFinal {
                let screenPt = touch.preciseLocation(in: self)
                if let anchor = holdAnchorScreen {
                    if hypot(screenPt.x - anchor.x, screenPt.y - anchor.y) > Self.shapeHoldMoveTolerance {
                        holdAnchorScreen = screenPt
                        scheduleShapeHoldTimer()
                    } else if shapeHoldTimer == nil, draft.points.count >= 4 {
                        scheduleShapeHoldTimer()
                    }
                } else {
                    holdAnchorScreen = screenPt
                    scheduleShapeHoldTimer()
                }
            }
        } else if let previous = lastEraserPoint {
            erase(from: previous, to: point)
        } else if selectionAction != nil {
            updateSelection(at: point, screen: touch.preciseLocation(in: self))
            if isTransformingSelection {
                setCanvasNeedsDisplay()
            }
            invalidateOverlayIfActive()
        }
    }

    private func scheduleShapeHoldTimer() {
        shapeHoldTimer?.invalidate()
        shapeHoldTimer = Timer.scheduledTimer(withTimeInterval: Self.shapeHoldDelay, repeats: false) { [weak self] _ in
            self?.attemptShapeSnap()
        }
    }

    private func cancelShapeHold() {
        shapeHoldTimer?.invalidate()
        shapeHoldTimer = nil
        holdAnchorScreen = nil
        snappedShape = nil
    }

    private func attemptShapeSnap() {
        shapeHoldTimer = nil
        guard snappedShape == nil,
              let touch = activeTouch,
              touch.type != .direct,
              let draft else {
            return
        }
        guard let recognized = ShapeSnapper.recognize(
            points: draft.points,
            zoom: zoom,
            highlighterOnly: draft.isHighlighter
        ) else {
            return
        }
        snappedShape = recognized
        draft.applyGeometricPoints(recognized.strokePoints(zoom: zoom))
        setCanvasNeedsDisplay()
        feedback.impactOccurred()
    }

    private func cancelEdit() {
        menuModel?.pastePoint = nil
        cancelShapeHold()
        fingerTouches = fingerTouches.filter { $0.phase != .ended && $0.phase != .cancelled }
        guard activeTouch != nil else { return }
        let cancelledPDFErase = !pdfEraseBuffers.isEmpty
        let needsCanvasRedraw = draft != nil
            || !erased.isEmpty
            || cancelledPDFErase
            || isTransformingSelection
        activeTouch = nil
        selectionPanCenter = nil
        draft = nil
        erased.removeAll()
        precisionFragments.removeAll()
        pendingPDFErasePatches.removeAll(keepingCapacity: true)
        pdfEraseBuffers.removeAll()
        metalView?.clearLivePDFErases()
        lastEraserPoint = nil
        updateEraserCursorLayer()
        selectionAction = nil
        updateSelectionMenu()
        if needsCanvasRedraw {
            setCanvasNeedsDisplay()
        }
        invalidateOverlayIfActive()
    }

    private func beginSelection(at point: CGPoint, screen: CGPoint) {
        if let worldBox = baseSelectionWorldBounds() {
            let screenBox = selectionScreenRect(for: worldBox)
            let screenCornersList = corners(of: screenBox)
            let worldCornersList = corners(of: worldBox)
            let handleHitRadius = min(24, min(screenBox.width, screenBox.height) / 2)
            for index in screenCornersList.indices {
                let corner = screenCornersList[index]
                if hypot(screen.x - corner.x, screen.y - corner.y) <= handleHitRadius {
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
            if maxDragDistance >= 12, points.count >= 3 {
                let lassoPath = CGMutablePath()
                lassoPath.move(to: points[0])
                for point in points.dropFirst() {
                    lassoPath.addLine(to: point)
                }
                lassoPath.closeSubpath()
                let lassoBounds = lassoPath.boundingBoxOfPath
                let grid = ensureGrid()
                selectedIDs = selectInkObjects(forLasso: lassoPath, bounds: lassoBounds, grid: grid)
                selectedPageIDs = []
                selectedCutouts = []
                for index in grid.pageIndices(in: lassoBounds) {
                    let page = session.pdfPages[index]
                    let pageBox = page.frame
                    guard pageBox.intersects(lassoBounds) else { continue }
                    if page.originalColor {
                        if lassoPath.contains(CGPoint(x: pageBox.midX, y: pageBox.midY)) {
                            selectedPageIDs.insert(page.id)
                        }
                    } else if !page.isCutout, lassoCoversMost(of: pageBox, path: lassoPath, bounds: lassoBounds) {
                        selectedPageIDs.insert(page.id)
                    } else if let extracted = PDFImporter.extractCutout(from: page, lassoWorldPoints: points) {
                        if let erasedPage = extracted.erasedPage {
                            selectedCutouts.append((sourceID: page.id, erasedSource: erasedPage, cutout: extracted.cutout))
                        } else {
                            selectedPageIDs.insert(page.id)
                        }
                    }
                }
            } else if let point = points.first {
                selectObject(at: point)
            }
            session.commitViewport()
            updateSelectionMenu()
            setCanvasNeedsDisplay()
            invalidateOverlayIfActive()
        case .move(let start, let translation):
            if hypot(translation.x * zoom, translation.y * zoom) >= 1.5 {
                if !selectedCutouts.isEmpty {
                    let inserted = session.commitPDFCutoutsTransform(
                        cutouts: selectedCutouts,
                        extraStrokeIDs: selectedIDs,
                        extraPageIDs: selectedPageIDs,
                        translation: translation
                    )
                    selectedPageIDs.formUnion(inserted.map(\.id))
                    selectedCutouts.removeAll()
                } else {
                    session.transform(strokeIDs: selectedIDs, pageIDs: selectedPageIDs, translation: translation)
                }
            } else {
                if object(at: start) != nil { selectObject(at: start) }
                session.commitViewport()
            }
            cachedSelectionBounds = nil
            updateSelectionMenu()
        case .resize(let anchor, _, _, _, let scale):
            if abs(scale - 1) >= 0.003 {
                if !selectedCutouts.isEmpty {
                    let inserted = session.commitPDFCutoutsTransform(
                        cutouts: selectedCutouts,
                        extraStrokeIDs: selectedIDs,
                        extraPageIDs: selectedPageIDs,
                        scale: scale,
                        anchor: anchor
                    )
                    selectedPageIDs.formUnion(inserted.map(\.id))
                    selectedCutouts.removeAll()
                } else {
                    session.transform(strokeIDs: selectedIDs, pageIDs: selectedPageIDs, scale: scale, anchor: anchor)
                }
            } else {
                session.commitViewport()
            }
            cachedSelectionBounds = nil
            updateSelectionMenu()
        }
    }

    private func lassoCoversMost(of page: CGRect, path: CGPath, bounds: CGRect) -> Bool {
        let pageArea = page.width * page.height
        let overlapBounds = page.intersection(bounds)
        guard !overlapBounds.isEmpty, overlapBounds.width * overlapBounds.height > pageArea / 2 else { return false }

        let overlap = path.intersection(CGPath(rect: page, transform: nil))
        var origin = CGPoint.zero
        var previous = CGPoint.zero
        var twiceArea: CGFloat = 0
        // The intersection of these polygons has straight edges. Contours around holes subtract area.
        overlap.applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint:
                origin = element.points[0]
                previous = .zero
            case .addLineToPoint:
                let point = element.points[0]
                let relative = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
                twiceArea += previous.x * relative.y - relative.x * previous.y
                previous = relative
            default:
                break
            }
        }
        return abs(twiceArea) > pageArea
    }

    func selectInkObjects(
        forLasso lassoPath: CGPath,
        bounds lassoBounds: CGRect,
        grid: SpatialGrid
    ) -> Set<UUID> {
        var seedIndices = Set<Int>()
        for index in grid.strokeIndices(in: lassoBounds) {
            let stroke = session.strokes[index]
            guard stroke.bounds.intersects(lassoBounds) else { continue }
            if let visible = stroke.clippedHighlighterPath {
                if visible.intersects(lassoPath) { seedIndices.insert(index) }
                continue
            }
            let center = CGPoint(x: stroke.bounds.midX, y: stroke.bounds.midY)
            if lassoPath.contains(center) {
                seedIndices.insert(index)
                continue
            }
            let points = stroke.points
            var insideCount = 0
            var insideArcLength: CGFloat = 0
            for idx in 0..<points.count {
                let p = points[idx]
                let inside = lassoPath.contains(p)
                if inside {
                    insideCount += 1
                }
                if idx > 0 {
                    let prev = points[idx - 1]
                    let mid = CGPoint(x: (prev.x + p.x) * 0.5, y: (prev.y + p.y) * 0.5)
                    if inside || lassoPath.contains(mid) {
                        insideArcLength += hypot(p.x - prev.x, p.y - prev.y)
                    }
                }
            }
            let isLongLine = max(stroke.bounds.width, stroke.bounds.height) >= 180
            if insideCount >= max(1, (points.count + 2) / 3)
                || (isLongLine && insideCount >= 4 && insideArcLength >= 36) {
                seedIndices.insert(index)
            }
        }

        return inkObjectIDs(from: seedIndices, using: grid)
    }

    private enum CanvasObject {
        case stroke(Int)
        case pdf([CanvasPDFPage])
    }

    private func object(at point: CGPoint) -> CanvasObject? {
        let grid = ensureGrid()
        for radius in [2 / zoom, 8 / zoom] {
            let bounds = CGRect(origin: point, size: .zero).insetBy(dx: -radius, dy: -radius)
            for index in grid.strokeIndices(in: bounds).reversed() {
                if session.strokes[index].intersectsEraser(from: point, to: point, radius: radius) {
                    return .stroke(index)
                }
            }
        }

        let bounds = CGRect(origin: point, size: .zero).insetBy(dx: -1 / zoom, dy: -1 / zoom)
        let pages = grid.pageIndices(in: bounds).reversed().compactMap { index -> CanvasPDFPage? in
            let page = session.pdfPages[index]
            return page.frame.contains(point) ? page : nil
        }
        guard !pages.isEmpty else { return nil }
        var visiblePages = pages.filter(\.isCutout)
        if let backing = pages.first(where: { !$0.isCutout }) {
            visiblePages.append(backing)
        }
        return .pdf(visiblePages)
    }

    private func selectObject(at point: CGPoint) {
        selectedIDs.removeAll()
        selectedPageIDs.removeAll()
        selectedCutouts.removeAll()
        switch object(at: point) {
        case .stroke(let index):
            selectedIDs = inkObjectIDs(from: [index], using: ensureGrid())
        case .pdf(let pages):
            for page in pages {
                if page.originalColor {
                    selectedPageIDs = [page.id]
                    break
                }
                let sourcePDF = session.pdfDocuments[page.sourceDocumentID ?? page.documentID]
                guard let hit = PDFImporter.extractTappedElement(from: page, at: point, tolerance: 6 / zoom,
                                                                 sourcePDF: sourcePDF) else { continue }
                if let erasedPage = hit.erasedPage {
                    selectedCutouts = [(sourceID: page.id, erasedSource: erasedPage, cutout: hit.cutout)]
                } else if page.isCutout {
                    selectedPageIDs = [page.id]
                }
                break
            }
        case nil:
            break
        }
    }

    private func inkObjectIDs(from seeds: Set<Int>, using grid: SpatialGrid) -> Set<UUID> {
        func expand(_ seeds: Set<Int>, vertical: Bool) -> Set<Int> {
            guard !seeds.isEmpty else { return [] }
            func orient(_ rect: CGRect) -> CGRect {
                vertical ? CGRect(x: rect.minY, y: rect.minX, width: rect.height, height: rect.width) : rect
            }
            return HandwrittenWords.expand(seeds) { index in
                let stroke = session.strokes[index]
                guard stroke.isHandwriting, stroke.verticalWriting == vertical else { return nil }
                return HandwrittenWords.Stroke(bounds: orient(stroke.bounds), width: stroke.width)
            } nearby: { grid.strokeIndices(in: orient($0)) }
        }
        let vertical = Set(seeds.filter { session.strokes[$0].verticalWriting })
        let members = expand(seeds.subtracting(vertical), vertical: false).union(expand(vertical, vertical: true))
        return Set(members.map { session.strokes[$0].id })
    }

    private func selectedStrokes() -> [InkStroke] {
        session.strokes.filter { selectedIDs.contains($0.id) }
    }

    private func selectedPages() -> [CanvasPDFPage] {
        session.pdfPages.filter { selectedPageIDs.contains($0.id) }
    }

    private func commonSelectionColor(_ colors: [InkColor]) -> InkColor? {
        guard let first = colors.first else { return nil }
        return colors.allSatisfy { $0 == first } ? first : nil
    }

    func recolorSelection(_ color: InkColor) {
        guard !selectedIDs.isEmpty || !selectedPageIDs.isEmpty || !selectedCutouts.isEmpty else { return }
        if !selectedCutouts.isEmpty {
            let inserted = session.commitPDFCutoutsRecolor(
                cutouts: selectedCutouts,
                extraStrokeIDs: selectedIDs,
                extraPageIDs: selectedPageIDs,
                to: color
            )
            selectedPageIDs.formUnion(inserted.map(\.id))
            selectedCutouts.removeAll()
        } else {
            session.recolor(selectedIDs, pageIDs: selectedPageIDs, to: color)
        }
        drawingRevision = session.revision
        updateSelectionMenu()
        setCanvasNeedsDisplay()
        invalidateOverlayIfActive()
    }

    var canEditSelection: Bool {
        selectionAction == nil && baseSelectionWorldBounds() != nil
    }

    var canSelectAllContent: Bool {
        session.strokes.contains(where: session.isStrokeVisible) || session.pdfPages.contains(where: session.isPageVisible)
    }

    func selectAllContent() {
        guard canSelectAllContent else { return }
        stopFitting()
        stopPanMomentum()
        cancelEdit()
        selectedIDs = Set(session.strokes.filter(session.isStrokeVisible).map(\.id))
        selectedPageIDs = Set(session.pdfPages.filter(session.isPageVisible).map(\.id))
        selectedCutouts.removeAll()
        updateSelectionMenu()
        setCanvasNeedsDisplay()
        invalidateOverlayIfActive()
    }

    private func copySelectedContent() -> Bool {
        guard canEditSelection else { return false }
        return HandwritingClipboard.shared.copy(
            strokes: selectedStrokes(),
            pages: selectedPages() + selectedCutouts.map(\.cutout),
            pdfDocuments: session.pdfDocuments,
            dark: traitCollection.userInterfaceStyle == .dark
        )
    }

    func copySelection() {
        guard copySelectedContent() else { return }
        selectedIDs.removeAll()
        selectedPageIDs.removeAll()
        selectedCutouts.removeAll()
        selectionAction = nil
        updateSelectionMenu()
        invalidateOverlayIfActive()
        feedback.impactOccurred()
    }

    func duplicateSelection() {
        guard canEditSelection else { return }
        let duplicated = HandwritingClipboard.duplicate(
            strokes: selectedStrokes(),
            pages: selectedPages() + selectedCutouts.map(\.cutout)
        )
        guard !duplicated.strokes.isEmpty || !duplicated.pages.isEmpty else { return }
        session.insert(strokes: duplicated.strokes, pages: duplicated.pages)
        drawingRevision = session.revision
        selectedIDs = Set(duplicated.strokes.map(\.id))
        selectedPageIDs = Set(duplicated.pages.map(\.id))
        selectedCutouts.removeAll()
        selectionAction = nil
        updateSelectionMenu()
        setCanvasNeedsDisplay()
        invalidateOverlayIfActive()
        feedback.impactOccurred()
    }

    func cutSelection() {
        guard copySelectedContent() else { return }
        deleteSelection()
        feedback.impactOccurred()
    }

    func rotateSelection() {
        guard selectionAction == nil, let box = baseSelectionWorldBounds() else { return }
        let anchor = CGPoint(x: box.midX, y: box.midY)
        if !selectedCutouts.isEmpty {
            let inserted = session.commitPDFCutoutsRotate(
                cutouts: selectedCutouts,
                extraStrokeIDs: selectedIDs,
                extraPageIDs: selectedPageIDs,
                quarterTurnsClockwise: 1,
                anchor: anchor
            )
            selectedPageIDs.formUnion(inserted.map(\.id))
            selectedCutouts.removeAll()
        } else {
            session.rotate(strokeIDs: selectedIDs, pageIDs: selectedPageIDs, quarterTurnsClockwise: 1, anchor: anchor)
        }
        drawingRevision = session.revision
        cachedSelectionBounds = nil
        updateSelectionMenu()
        setCanvasNeedsDisplay()
        invalidateOverlayIfActive()
        feedback.impactOccurred()
    }

    @objc private func showPasteMenu(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: self)
        selectedIDs.removeAll()
        selectedPageIDs.removeAll()
        selectedCutouts.removeAll()
        cancelEdit()
        updateSelectionMenu()
        invalidateOverlayIfActive()
        menuModel?.pastePoint = point
        feedback.impactOccurred()
    }

    func pasteAtLongPress() {
        guard let point = menuModel?.pastePoint else { return }
        paste(at: point)
    }

    func pasteAtViewportCenter() {
        let viewport = screenWritingViewport()
        paste(at: CGPoint(x: viewport.midX, y: viewport.midY))
    }

    private func paste(at anchor: CGPoint) {
        menuModel?.pastePoint = nil
        let center = worldPoint(at: anchor)
        let pasted = HandwritingClipboard.shared.pasteContent(
            centeredAt: center,
            workbookPart: session.workbookPart(forContentAtY: center.y)
        )
        guard !pasted.strokes.isEmpty || !pasted.pages.isEmpty else { return }
        session.insert(strokes: pasted.strokes, pages: pasted.pages, pdfDocuments: pasted.pdfDocuments)
        drawingRevision = session.revision
        selectedIDs = Set(pasted.strokes.map(\.id))
        selectedPageIDs = Set(pasted.pages.map(\.id))
        selectedCutouts.removeAll()
        selectionAction = nil
        updateSelectionMenu()
        setCanvasNeedsDisplay()
        invalidateOverlayIfActive()
    }

    func deleteSelection() {
        let strokeIDs = selectedIDs
        let pageIDs = selectedPageIDs
        let cutouts = selectedCutouts
        guard !strokeIDs.isEmpty || !pageIDs.isEmpty || !cutouts.isEmpty else { return }
        selectedIDs.subtract(strokeIDs)
        selectedPageIDs.subtract(pageIDs)
        selectedCutouts.removeAll()
        selectionAction = nil
        if !cutouts.isEmpty {
            session.commitPDFCutoutsDelete(
                cutouts: cutouts.map { ($0.sourceID, $0.erasedSource) },
                extraStrokeIDs: strokeIDs,
                extraPageIDs: pageIDs
            )
        } else {
            session.erase(strokeIDs: strokeIDs, pageIDs: pageIDs)
        }
        drawingRevision = session.revision
        updateSelectionMenu()
        setCanvasNeedsDisplay()
        invalidateOverlayIfActive()
    }

    private func updateSelectionMenu() {
        guard selectionAction == nil,
              let worldBox = baseSelectionWorldBounds(),
              bounds.width > 0, bounds.height > 0 else {
            menuModel?.selectionBox = nil
            menuModel?.selectionColor = nil
            menuModel?.hasRecolorableSelection = false
            menuModel?.canEditSelection = false
            return
        }
        let penStrokes = selectedStrokes().filter { !$0.isHighlighter }
        let selectedColors = penStrokes.map(\.color)
            + selectedPages().map(\.color)
            + selectedCutouts.map(\.cutout.color)
        menuModel?.selectionBox = selectionScreenRect(for: worldBox)
        menuModel?.selectionColor = commonSelectionColor(selectedColors)
        menuModel?.hasRecolorableSelection = !selectedColors.isEmpty
        menuModel?.canEditSelection = true
    }

    private func baseSelectionWorldBounds() -> CGRect? {
        guard !selectedIDs.isEmpty || !selectedPageIDs.isEmpty || !selectedCutouts.isEmpty else { return nil }
        if let cachedSelectionBounds {
            return cachedSelectionBounds.isNull ? nil : cachedSelectionBounds
        }
        var box = session.strokes.reduce(CGRect.null) { partial, stroke in
            selectedIDs.contains(stroke.id) ? partial.union(stroke.bounds) : partial
        }
        box = session.pdfPages.reduce(box) { partial, page in
            selectedPageIDs.contains(page.id) ? partial.union(page.frame) : partial
        }
        box = selectedCutouts.reduce(box) { partial, item in
            partial.union(item.cutout.frame)
        }
        cachedSelectionBounds = box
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

    func erase(from start: CGPoint, to end: CGPoint) {
        lastEraserPoint = end
        let radius = 11 / zoom
        let sweepBounds = CGRect(
            x: min(start.x, end.x) - radius,
            y: min(start.y, end.y) - radius,
            width: abs(end.x - start.x) + radius * 2,
            height: abs(end.y - start.y) + radius * 2
        )
        let grid = ensureGrid()
        var hitAny = false

        var strokeSeeds = Set<Int>()
        for index in grid.strokeIndices(in: sweepBounds) {
            let stroke = session.strokes[index]
            if eraserMode != .precision || stroke.isHandwriting {
                if !erased.contains(stroke.id), stroke.intersectsEraser(from: start, to: end, radius: radius) {
                    strokeSeeds.insert(index)
                }
                continue
            }

            guard stroke.bounds.intersects(sweepBounds) else { continue }
            let candidates = precisionFragments[stroke.id] ?? [stroke]
            var remaining: [InkStroke] = []
            var didCut = false
            for candidate in candidates {
                if candidate.bounds.intersects(sweepBounds),
                   let fragments = candidate.removingInk(from: start, to: end, radius: radius) {
                    remaining.append(contentsOf: fragments)
                    didCut = true
                } else {
                    remaining.append(candidate)
                }
            }
            if didCut {
                erased.insert(stroke.id)
                precisionFragments[stroke.id] = remaining
                hitAny = true
            }
        }
        for id in inkObjectIDs(from: strokeSeeds, using: grid) where erased.insert(id).inserted {
            hitAny = true
        }

        for index in grid.pageIndices(in: sweepBounds) {
            let page = session.pdfPages[index]
            guard !page.originalColor, page.frame.intersects(sweepBounds) else { continue }
            let buffer = pdfEraseBuffers[page.id] ?? {
                guard let created = PDFImporter.PDFObjectEraseBuffer(page: page) else { return nil }
                pdfEraseBuffers[page.id] = created
                return created
            }()
            guard let buffer,
                  let patch = buffer.eraseCapsule(from: start, to: end, radius: radius, mode: eraserMode) else {
                continue
            }
            if let previous = pendingPDFErasePatches[page.id] {
                pendingPDFErasePatches[page.id]?.dirtyRect = previous.dirtyRect.union(patch.dirtyRect)
            } else {
                pendingPDFErasePatches[page.id] = patch
            }
            hitAny = true
        }

        if hitAny {
            setCanvasNeedsDisplay()
        }
        updateEraserCursorLayer()
    }

    private func worldPoint(for touch: UITouch) -> CGPoint {
        worldPoint(at: touch.preciseLocation(in: self))
    }

    func worldPoint(at point: CGPoint) -> CGPoint {
        CGPoint(x: point.x / zoom + camera.x, y: point.y / zoom + camera.y)
    }
}

private final class CanvasOverlayView: UIView {
    weak var canvas: WritingCanvas?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func draw(_ rect: CGRect) {
        guard let canvas, let context = UIGraphicsGetCurrentContext() else { return }
        canvas.drawActiveOverlay(in: context, dirtyRect: rect)
    }
}
