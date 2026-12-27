import Metal
import SwiftUI
import UIKit

final class CanvasSelectionActions {
    var delete: (() -> Void)?
    var copy: (() -> Void)?
    var flush: (() -> Void)?
}

struct InfiniteCanvas: UIViewRepresentable {
    let url: URL?
    let switchDirection: Int
    let reveal: (UIPanGestureRecognizer) -> Void
    let onShowPages: () -> Void
    let onInteractionBegan: () -> Void
    let onError: (String) -> Void

    var selection: ToolSelection
    var actions: CanvasSelectionActions
    var onEdgeDrag: (UIPanGestureRecognizer) -> Void
    var onStatusMessage: (String, String, Bool) -> Void
    var onSelectionAnchorChange: (CGPoint?, Bool) -> Void

    func makeUIView(context: Context) -> InfiniteCanvasView {
        let view = InfiniteCanvasView()
        view.onReveal = reveal
        view.onShowPages = onShowPages
        view.onInteractionBegan = onInteractionBegan
        view.toolSelection = selection
        view.onEdgeDrag = onEdgeDrag
        view.onStatusMessage = onStatusMessage
        view.switchCanvas(to: url, direction: switchDirection, animated: false, onError: onError)
        view.onSelectionAnchorChange = onSelectionAnchorChange
        actions.delete = { [weak view] in view?.deleteSelectedStrokes() }
        actions.copy = { [weak view] in view?.copySelectedStrokes() }
        actions.flush = { [weak view] in view?.flushCanvas() }
        return view
    }

    static func dismantleUIView(_ view: InfiniteCanvasView, coordinator: ()) { view.flushCanvas() }

    func updateUIView(_ uiView: InfiniteCanvasView, context: Context) {
        // Switching clears the outgoing selection and restores the incoming one.
        // Don't publish either intermediate position while SwiftUI is updating.
        uiView.onSelectionAnchorChange = nil
        if uiView.currentDocumentURL != url {
            uiView.switchCanvas(to: url, direction: switchDirection, animated: true, selection: selection, onError: onError)
        } else {
            uiView.toolSelection = selection
        }
        uiView.onReveal = reveal
        uiView.onShowPages = onShowPages
        uiView.onInteractionBegan = onInteractionBegan
        uiView.onStatusMessage = onStatusMessage
        uiView.onSelectionAnchorChange = onSelectionAnchorChange
        actions.delete = { [weak uiView] in uiView?.deleteSelectedStrokes() }
        actions.copy = { [weak uiView] in uiView?.copySelectedStrokes() }
        actions.flush = { [weak uiView] in uiView?.flushCanvas() }
    }
}

final class InfiniteCanvasView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var onReveal: ((UIPanGestureRecognizer) -> Void)?
    var onShowPages: (() -> Void)?
    var onInteractionBegan: (() -> Void)?
    var toolSelection = ToolSelection() {
        didSet {
            if oldValue.tool != toolSelection.tool, toolSelection.tool != .lasso {
                let wasSelected = !selectedIndices.isEmpty
                clearLassoSelection()
                if wasSelected {
                    DispatchQueue.main.async { [weak self] in
                        self?.notifySelectionMenuPosition(animated: false, force: true)
                    }
                }
                renderView.setNeedsDisplay()
            }
        }
    }
    var onEdgeDrag: ((UIPanGestureRecognizer) -> Void)?
    var onStatusMessage: ((String, String, Bool) -> Void)?
    var onSelectionAnchorChange: ((CGPoint?, Bool) -> Void)?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === edgePan {
            return touch.location(in: self).x <= 32
        }
        if gestureRecognizer === selectionPan {
            let pt = worldPoint(from: touch.location(in: self))
            return hitTestSelectionHandle(at: pt) != nil
        }
        return true
    }

    @objc private func edgeDragged(_ gesture: UIPanGestureRecognizer) {
        onEdgeDrag?(gesture)
    }

    private lazy var slidePan = UIPanGestureRecognizer(target: self, action: #selector(slideCanvas))

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === slidePan else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        let v = slidePan.velocity(in: window)
        return v.y > abs(v.x) && !scrollView.didTriggerThreeFingerPinchSpread
    }

    @objc private func slideCanvas(_ pan: UIPanGestureRecognizer) {
        onReveal?(pan)
    }

    @objc private func handleThreeFingerSwipeUp() {
        guard !scrollView.didTriggerThreeFingerPinchSpread else { return }
        onShowPages?()
    }

    // MARK: - Fit ink

    private struct InkFit {
        let startCenter: CGPoint
        let startZoom: CGFloat
        let center: CGPoint
        let zoom: CGFloat
        let spring = Spring(duration: 0.48, bounce: 0.22)
        let startTime = CACurrentMediaTime()
    }

    private var inkFit: InkFit?
    private var fitLink: CADisplayLink?

    @objc private func fitInk() {
        performFitInk(showStatus: true)
    }

    private func performFitInk(showStatus: Bool) {
        guard !scrollView.isDrawing, activeSelectionInteraction == nil,
              !bounds.isEmpty else { return }
        guard !renderView.strokes.isEmpty else {
            if showStatus {
                onStatusMessage?("Fit", "viewfinder", true)
            }
            return
        }

        // These bounds already include nib outlines and lasso transformations.
        let ink = renderView.strokes.reduce(CGRect.null) { $0.union($1.bounds) }
        guard !ink.isNull else {
            if showStatus {
                onStatusMessage?("Fit", "viewfinder", true)
            }
            return
        }
        let margin = min(36, min(bounds.width, bounds.height) * 0.06)
        let scale = min((bounds.width - 2 * margin) / max(ink.width, 1),
                        (bounds.height - 2 * margin) / max(ink.height, 1))
        let zoom = min(Self.maxZoom, max(Self.minZoom, scale))
        let center = CGPoint(x: ink.midX, y: ink.midY)
        stopFit()
        scrollView.stopScrollingAndZooming()
        if UIAccessibility.isReduceMotionEnabled {
            setViewport(center: center, zoom: zoom)
            scheduleSave()
            if showStatus {
                onStatusMessage?("Fit", "viewfinder", false)
            }
            return
        }

        inkFit = InkFit(startCenter: worldPoint(from: CGPoint(x: bounds.midX, y: bounds.midY)),
                        startZoom: scrollView.zoomScale, center: center, zoom: zoom)
        let link = CADisplayLink(target: self, selector: #selector(advanceFit))
        fitLink = link
        link.add(to: .main, forMode: .common)
        if showStatus {
            onStatusMessage?("Fit", "viewfinder", false)
        }
    }

    @objc private func advanceFit(_ link: CADisplayLink) {
        guard let fit = inkFit else { return }
        let elapsed = link.targetTimestamp - fit.startTime
        let finishTime = 0.85
        if elapsed >= finishTime {
            setViewport(center: fit.center, zoom: fit.zoom)
            stopFit()
            return
        }

        // Ease the spring to rest so the final frame can land exactly on the fit.
        let settleDuration = 0.20
        let settle = Self.fitEase((elapsed - (finishTime - settleDuration)) / settleDuration)
        let springRemaining = (1 - fit.spring.value(target: 1.0, time: elapsed)) * (1 - settle)
        let zoom = min(Self.maxZoom, max(Self.minZoom,
            fit.startZoom * pow(fit.zoom / fit.startZoom, 1 - springRemaining)))

        // Keep the bounce local so a distant start cannot amplify the spring's tail.
        // Measure the approach in screen points so zooming does not push the ink away.
        let dx = (fit.startCenter.x - fit.center.x) * fit.startZoom
        let dy = (fit.startCenter.y - fit.center.y) * fit.startZoom
        let distance = hypot(dx, dy)
        let springShare = min(1, 180 / max(1, distance))
        let approachRemaining = 1 - Self.fitEase(elapsed / 0.38)
        let remaining = (1 - springShare) * approachRemaining + springShare * springRemaining
        let center = CGPoint(x: fit.center.x + dx * remaining / zoom,
                             y: fit.center.y + dy * remaining / zoom)
        setViewport(center: center, zoom: zoom)
    }

    private static func fitEase(_ progress: Double) -> Double {
        let t = min(1, max(0, progress))
        return t * t * t * (t * (6 * t - 15) + 10)
    }

    private func setViewport(center: CGPoint, zoom: CGFloat) {
        // Rebase the virtual scroll area so even very distant ink is reachable.
        isRecentering = true
        let middle = Self.virtualCanvasSize * 0.5
        worldOrigin = CGPoint(x: middle - center.x, y: middle - center.y)
        scrollView.zoomScale = zoom
        let offset = middle * scrollView.zoomScale
        scrollView.contentOffset = CGPoint(x: offset - bounds.midX, y: offset - bounds.midY)
        isRecentering = false
        syncRenderView()
    }

    private func stopFit() {
        guard let fitLink else { return }
        fitLink.invalidate()
        self.fitLink = nil
        inkFit = nil
        scheduleSave()
    }

    // Store just the range to reverse, so adding a stroke doesn't archive the entire page again.
    private nonisolated struct Edit: Codable {
        let start: Int
        let count: Int
        let replacement: [Stroke]

        func apply(to strokes: inout [Stroke]) -> Edit {
            let range = start..<(start + count)
            let inverse = Edit(start: start, count: replacement.count, replacement: Array(strokes[range]))
            strokes.replaceSubrange(range, with: replacement)
            return inverse
        }

        static func validStack(_ stack: [Edit], startingAt size: Int) -> Bool {
            var size = size
            for edit in stack.reversed() {
                guard edit.start >= 0, edit.start <= size,
                      edit.count >= 0, edit.count <= size - edit.start else { return false }
                size += edit.replacement.count - edit.count
            }
            return true
        }
    }

    private func recordAppend(start: Int) {
        let count = renderView.strokes.count - start
        guard count > 0 else { return }
        record(Edit(start: start, count: count, replacement: []))
    }

    private func recordChange(from before: [Stroke]) {
        let after = renderView.strokes
        var start = 0
        let limit = min(before.count, after.count)
        while start < limit, before[start].path === after[start].path { start += 1 }
        var tail = 0
        while tail < limit - start, before[before.count - tail - 1].path === after[after.count - tail - 1].path {
            tail += 1
        }
        let previous = before[start..<(before.count - tail)]
        let count = after.count - start - tail
        guard !previous.isEmpty || count > 0 else { return }
        record(Edit(start: start, count: count, replacement: Array(previous)))
    }

    private func record(_ edit: Edit) {
        undoHistory.append(edit)
        redoHistory.removeAll(keepingCapacity: true)
        scheduleSave()
    }

    @objc private func handleThreeFingerUndo() {
        guard !scrollView.didTriggerThreeFingerPinchSpread, !scrollView.isDrawing,
              activeSelectionInteraction == nil else { return }
        guard let previous = undoHistory.popLast() else {
            onStatusMessage?("Undo", "arrow.uturn.backward", true)
            return
        }
        redoHistory.append(previous.apply(to: &renderView.strokes))
        scheduleSave()
        clearLassoSelection()
        renderView.setNeedsDisplay()
        onStatusMessage?("Undo", "arrow.uturn.backward", false)
    }

    @objc private func handleThreeFingerRedo() {
        guard !scrollView.didTriggerThreeFingerPinchSpread, !scrollView.isDrawing,
              activeSelectionInteraction == nil else { return }
        guard let next = redoHistory.popLast() else {
            onStatusMessage?("Redo", "arrow.uturn.forward", true)
            return
        }
        undoHistory.append(next.apply(to: &renderView.strokes))
        scheduleSave()
        clearLassoSelection()
        renderView.setNeedsDisplay()
        onStatusMessage?("Redo", "arrow.uturn.forward", false)
    }

    func copySelectedStrokes() {
        handleThreeFingerCopy()
        clearLassoSelection()
        renderView.setNeedsDisplay()
    }

    func deleteSelectedStrokes() {
        guard !selectedIndices.isEmpty else { return }
        let before = renderView.strokes
        renderView.strokes = before.enumerated()
            .filter { !selectedIndices.contains($0.offset) }
            .map(\.element)
        recordChange(from: before)
        clearLassoSelection()
        renderView.setNeedsDisplay()
        onStatusMessage?("Delete", "trash", false)
    }

    private func handleThreeFingerCopy() {
        guard !selectedIndices.isEmpty else {
            onStatusMessage?("Copy", "doc.on.doc", true)
            return
        }
        let copied = selectedIndices.sorted().compactMap { idx -> Stroke? in
            guard idx < renderView.strokes.count else { return nil }
            return renderView.strokes[idx]
        }
        guard !copied.isEmpty else {
            onStatusMessage?("Copy", "doc.on.doc", true)
            return
        }
        copiedStrokes = copied
        if let clipboardURL, let reportError {
            Self.writes.async {
                do {
                    let encoder = PropertyListEncoder()
                    encoder.outputFormat = .binary
                    let data = try encoder.encode(copied)
                    try data.write(to: clipboardURL, options: .atomic)
                } catch {
                    DispatchQueue.main.async { reportError("Couldn’t save copied ink. " + error.localizedDescription) }
                }
            }
        }
        if let image = Self.clipboardImage(for: copied) {
            UIPasteboard.general.image = image
        }
        onStatusMessage?("Copy", "doc.on.doc", false)
    }

    // One editable clipboard per library. Only an explicit copy touches the system pasteboard.
    private var clipboardURL: URL?

    private func restoreClipboard(for page: URL) {
        let url = page.deletingLastPathComponent().appending(path: "Clipboard.plist")
        guard url != clipboardURL else { return }
        clipboardURL = url
        copiedStrokes = (try? PropertyListDecoder().decode([Stroke].self, from: Data(contentsOf: url))) ?? []
    }

    private static func clipboardImage(for strokes: [Stroke]) -> UIImage? {
        let ink = strokes.reduce(CGRect.null) { $0.union($1.path.boundingBoxOfPath) }
        guard !ink.isNull else { return nil }
        let bounds = ink.insetBy(dx: -8, dy: -8)
        // Bound bitmap memory even when copying ink spread across the infinite canvas.
        let scale = min(3, 4096 / max(bounds.width, bounds.height))
        guard scale.isFinite, scale > 0 else { return nil }
        let size = CGSize(width: ceil(bounds.width * scale), height: ceil(bounds.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let ctx = renderer.cgContext
            ctx.setFillColor(UIColor.black.cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
            ctx.setLineWidth(strokeWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            for stroke in strokes where stroke.isHighlight { stroke.draw(in: ctx) }
            for stroke in strokes where !stroke.isHighlight { stroke.draw(in: ctx) }
        }
    }

    private func handleThreeFingerPaste(at viewCenter: CGPoint) {
        guard !scrollView.isDrawing, activeSelectionInteraction == nil else { return }
        guard !copiedStrokes.isEmpty else {
            onStatusMessage?("Paste", "doc.on.clipboard", true)
            return
        }
        var unionRect: CGRect?
        for stroke in copiedStrokes {
            unionRect = unionRect.map { $0.union(stroke.bounds) } ?? stroke.bounds
        }
        guard let sourceRect = unionRect else {
            onStatusMessage?("Paste", "doc.on.clipboard", true)
            return
        }

        let targetWorld = worldPoint(from: viewCenter)
        let dx = targetWorld.x - sourceRect.midX
        let dy = targetWorld.y - sourceRect.midY
        var transform = CGAffineTransform(translationX: dx, y: dy)

        let startIndex = renderView.strokes.count
        for stroke in copiedStrokes {
            if let movedPath = stroke.path.copy(using: &transform) {
                renderView.strokes.append(Stroke(
                    path: movedPath,
                    bounds: stroke.bounds.offsetBy(dx: dx, dy: dy),
                    color: stroke.color,
                    isHighlight: stroke.isHighlight,
                    selectionAngle: stroke.selectionAngle
                ))
            }
        }
        let endIndex = renderView.strokes.count
        recordAppend(start: startIndex)
        selectedIndices = Set(startIndex..<endIndex)
        updateSelectionBox()
        renderView.setNeedsDisplay()
        onStatusMessage?("Paste", "doc.on.clipboard", false)
    }

    struct SelectionFrame {
        var center: CGPoint
        var size: CGSize
        var angle: CGFloat

        var localRect: CGRect {
            CGRect(x: -size.width * 0.5, y: -size.height * 0.5, width: size.width, height: size.height)
        }

        func toLocal(_ worldPoint: CGPoint) -> CGPoint {
            let dx = worldPoint.x - center.x
            let dy = worldPoint.y - center.y
            let c = cos(-angle)
            let s = sin(-angle)
            return CGPoint(x: dx * c - dy * s, y: dx * s + dy * c)
        }

        func toWorld(_ localPoint: CGPoint) -> CGPoint {
            let c = cos(angle)
            let s = sin(angle)
            return CGPoint(
                x: center.x + localPoint.x * c - localPoint.y * s,
                y: center.y + localPoint.x * s + localPoint.y * c
            )
        }
    }

    // Encode the path verbs and control points together so curves and closed
    // highlighter outlines survive a round trip without resampling.
    private nonisolated struct Archive: Codable {
        var center: CGPoint
        var zoom: CGFloat
        var strokes: [Stroke]
        var undo: [Edit]?
        var redo: [Edit]?
        var selected: Set<Int>?
    }

    private static let writes = DispatchQueue(label: "Slate.canvas", qos: .utility)
    private var documentURL: URL?
    private var reportError: ((String) -> Void)?
    private var pendingSave: DispatchWorkItem?
    private var restoredCenter = CGPoint.zero
    private var restoredZoom: CGFloat = 1

    static func createBlankCanvas(at url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(Archive(center: .zero, zoom: 1, strokes: []))
        try data.write(to: url, options: .atomic)
    }

    static func removeCanvas(at url: URL) throws {
        try writes.sync {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }

    private var switchGeneration = 0
    private weak var transitionSnapshot: UIView?

    // A failed read must never leave the previous page as the save destination.
    private(set) var currentDocumentURL: URL?

    func switchCanvas(to url: URL?, direction: Int = 1, animated: Bool = true, selection: ToolSelection? = nil, onError: @escaping (String) -> Void) {
        switchGeneration += 1
        let gen = switchGeneration
        scrollView.isUserInteractionEnabled = false

        transitionSnapshot?.removeFromSuperview()
        transitionSnapshot = nil
        renderView.layer.removeAllAnimations()
        renderView.transform = .identity

        let shouldAnimate = animated && viewportSize != .zero && !bounds.isEmpty && documentURL != nil
        let oldZoom = scrollView.zoomScale
        let outgoingSnapshot = shouldAnimate ? renderView.makeSnapshotView() : nil

        scrollView.cancelActivePencil()
        if documentURL != nil, documentURL != url {
            flushCanvas()
        }
        stopFit()
        scrollView.stopScrollingAndZooming()
        documentURL = nil
        clearLassoSelection()
        if let selection { toolSelection = selection }
        strokesBeforeErase = nil
        strokesBeforeTransform = nil
        pendingSelectionTransform = nil
        pendingSelectionDeltaAngle = 0
        renderView.selectionTransform = nil
        renderView.resetActiveStroke(nib: nil)
        lastPublishedAnchor = .uninitialized
        undoHistory.removeAll()
        redoHistory.removeAll()
        undoManager?.removeAllActions()
        restoredCenter = .zero
        restoredZoom = 1

        currentDocumentURL = url
        var loadSucceeded = false
        if let url {
            renderView.strokes = []
            loadSucceeded = loadCanvas(url, onError: onError)
            if viewportSize != .zero {
                setViewport(center: restoredCenter, zoom: restoredZoom)
            }
        } else {
            renderView.strokes = []
            if viewportSize != .zero {
                setViewport(center: .zero, zoom: 1)
            }
        }

        // Publish the restored selection after SwiftUI has finished updating this view.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.switchGeneration == gen else { return }
            self.notifySelectionMenuPosition(animated: false, force: true)
        }
        guard let outgoingSnapshot else {
            scrollView.isUserInteractionEnabled = url != nil && loadSucceeded
            return
        }

        scrollView.isUserInteractionEnabled = false
        outgoingSnapshot.frame = bounds
        outgoingSnapshot.isUserInteractionEnabled = false
        insertSubview(outgoingSnapshot, aboveSubview: renderView)
        transitionSnapshot = outgoingSnapshot

        let dir = CGFloat(direction >= 0 ? 1 : -1)
        let rawRatio = restoredZoom / max(oldZoom, 0.001)
        let hasZoomChange = abs(rawRatio - 1) > 0.03
        let clampedRatio = min(2.4, max(1 / 2.4, rawRatio))
        let outgoingEndScale: CGFloat = hasZoomChange ? clampedRatio : 0.94
        let incomingStartScale: CGFloat = hasZoomChange ? (1 / clampedRatio) : 0.94
        let incomingStartX = dir * (bounds.width * (0.5 + 0.5 * incomingStartScale) + 24)
        let outgoingEndX = -dir * (bounds.width * (0.5 + 0.5 * outgoingEndScale) + 24)

        if UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut]) {
                outgoingSnapshot.alpha = 0
            } completion: { [weak self, weak outgoingSnapshot] _ in
                outgoingSnapshot?.removeFromSuperview()
                guard let self, self.switchGeneration == gen else { return }
                self.transitionSnapshot = nil
                self.scrollView.isUserInteractionEnabled = self.documentURL != nil && loadSucceeded
            }
            return
        }

        renderView.transform = CGAffineTransform(translationX: incomingStartX, y: 0)
            .scaledBy(x: incomingStartScale, y: incomingStartScale)
        let timing = UISpringTimingParameters(duration: 0.48, bounce: 0.12)
        let animator = UIViewPropertyAnimator(duration: 0, timingParameters: timing)
        animator.addAnimations {
            outgoingSnapshot.transform = CGAffineTransform(translationX: outgoingEndX, y: 0)
                .scaledBy(x: outgoingEndScale, y: outgoingEndScale)
            outgoingSnapshot.alpha = hasZoomChange && clampedRatio > 1.2 ? 0.65 : 0.85
            self.renderView.transform = .identity
        }
        animator.addCompletion { [weak self, weak outgoingSnapshot] _ in
            outgoingSnapshot?.removeFromSuperview()
            guard let self, self.switchGeneration == gen else { return }
            self.transitionSnapshot = nil
            self.renderView.transform = .identity
            self.scrollView.isUserInteractionEnabled = self.documentURL != nil && loadSucceeded
        }
        animator.startAnimation()
    }

    @discardableResult
    func loadCanvas(_ url: URL, onError: @escaping (String) -> Void) -> Bool {
        do {
            let archive = try PropertyListDecoder().decode(Archive.self, from: Data(contentsOf: url))
            guard archive.center.x.isFinite, archive.center.y.isFinite, archive.zoom.isFinite,
                  archive.zoom > 0 else { throw CocoaError(.fileReadCorruptFile) }
            restoredCenter = archive.center
            restoredZoom = min(Self.maxZoom, max(Self.minZoom, archive.zoom))
            renderView.strokes = archive.strokes.filter { !$0.path.isEmpty }
            if renderView.strokes.count == archive.strokes.count {
                let undo = archive.undo ?? []
                let redo = archive.redo ?? []
                if Edit.validStack(undo, startingAt: archive.strokes.count),
                   Edit.validStack(redo, startingAt: archive.strokes.count) {
                    undoHistory = undo
                    redoHistory = redo
                }
                selectedIndices = (archive.selected ?? []).filter { archive.strokes.indices.contains($0) }
                if !selectedIndices.isEmpty { updateSelectionBox() }
            }
            restoreClipboard(for: url)
            documentURL = url
            reportError = onError
            scrollView.isUserInteractionEnabled = true
            return true
        } catch {
            scrollView.isUserInteractionEnabled = false
            DispatchQueue.main.async { onError("Couldn’t read the canvas. The original file is unchanged.") }
            return false
        }
    }

    private func scheduleSave() {
        guard documentURL != nil, viewportSize != .zero else { return }
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveCanvas() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    @objc func flushCanvas() {
        stopFit()
        if pendingSave != nil { saveCanvas() }
        Self.writes.sync {}
    }

    private func saveCanvas() {
        pendingSave?.cancel()
        pendingSave = nil
        guard let documentURL, let reportError else { return }
        let archive = Archive(center: worldPoint(from: CGPoint(x: bounds.midX, y: bounds.midY)),
                              zoom: scrollView.zoomScale,
                              strokes: strokesBeforeErase ?? strokesBeforeTransform ?? renderView.strokes,
                              undo: undoHistory, redo: redoHistory, selected: selectedIndices)
        Self.writes.async {
            do {
                guard FileManager.default.fileExists(atPath: documentURL.path) else { return }
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                let data = try encoder.encode(archive)
                try data.write(to: documentURL, options: .atomic)
            } catch {
                DispatchQueue.main.async { reportError("Couldn’t save the drawing. " + error.localizedDescription) }
            }
        }
    }

    fileprivate nonisolated struct Stroke: Codable, @unchecked Sendable {
        @MainActor func draw(in context: CGContext) {
            context.addPath(path)
            if isHighlight {
                context.setFillColor(color.cgColor)
                context.fillPath()
            } else {
                context.setStrokeColor(color.cgColor)
                context.strokePath()
            }
        }

        private enum PayloadError: Error { case invalidPath }
        func encode(to encoder: Encoder) throws {
            var values = [Double]()
            path.applyWithBlock { ptr in
                let element = ptr.pointee
                values.append(Double(element.type.rawValue))
                let count: Int
                switch element.type {
                case .moveToPoint, .addLineToPoint: count = 1
                case .addQuadCurveToPoint: count = 2
                case .addCurveToPoint: count = 3
                case .closeSubpath: count = 0
                @unknown default: count = 0
                }
                for i in 0..<count {
                    values.append(element.points[i].x)
                    values.append(element.points[i].y)
                }
            }
            var output = encoder.unkeyedContainer()
            try output.encode(values.withUnsafeBytes { Data($0) })
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            try output.encode([r, g, b, a])
            try output.encode(isHighlight)
            try output.encode(selectionAngle)
        }

        let path: CGPath
        let bounds: CGRect
        let color: UIColor
        let isHighlight: Bool
        var selectionAngle: CGFloat = 0
    }

    private final class CanvasRenderView: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }

        private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
        private let metalRenderer: CanvasMetalRenderer?

        var contentOffset: CGPoint = .zero
        var worldOrigin: CGPoint = .zero
        var zoom: CGFloat = 1.0
        var strokes: [Stroke] = [] {
            didSet {
                strokesVersion &+= 1
                cachedStrokeInputs = strokes.map {
                    CanvasMetalRenderer.StrokeInput(path: $0.path, bounds: $0.bounds,
                                                    color: $0.color, isHighlight: $0.isHighlight)
                }
            }
        }
        var selectedIndices: Set<Int> = []
        var selectionTransform: CGAffineTransform?
        var activePoints: [CGPoint] = []
        var activeStrokeColor: UIColor = .white
        var activeNib: HighlighterNib? {
            didSet {
                refreshEstimatedOutline()
            }
        }
        var estimatedShape: EstimatedShape? {
            didSet {
                refreshEstimatedOutline()
            }
        }
        var eraserIndicator: (center: CGPoint, radius: CGFloat)?
        var lassoPoints: [CGPoint] = []
        var selectionFrame: SelectionFrame?

        private var strokesVersion: UInt64 = 0
        private var cachedStrokeInputs: [CanvasMetalRenderer.StrokeInput] = []
        private var estimatedShapeHighlightOutline: CGPath?
        private var activeCurveCache = IncrementalStrokeCurveCache()

        override init(frame: CGRect) {
            if let dev = MTLCreateSystemDefaultDevice() {
                self.metalRenderer = CanvasMetalRenderer(device: dev)
            } else {
                self.metalRenderer = nil
            }
            super.init(frame: frame)
            backgroundColor = InfiniteCanvasView.canvasBackground
            isUserInteractionEnabled = false
            contentMode = .redraw
            if let metalRenderer {
                metalRenderer.configureLayer(metalLayer)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateDrawableSize()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            updateDrawableSize()
        }

        override func setNeedsDisplay() {
            super.setNeedsDisplay()
            layer.setNeedsDisplay()
        }

        override func setNeedsDisplay(_ rect: CGRect) {
            super.setNeedsDisplay(rect)
            layer.setNeedsDisplay()
        }

        override func display(_ layer: CALayer) {
            guard let metalRenderer else { return }
            updateDrawableSize()
            metalRenderer.render(to: metalLayer, state: makeRenderState(), incrementalActive: activeCurveCache)
        }

        func resetActiveStroke(nib: HighlighterNib?) {
            activePoints.removeAll(keepingCapacity: true)
            activeNib = nib
            estimatedShape = nil
            estimatedShapeHighlightOutline = nil
            activeCurveCache.reset(nibTransform: nib?.transform)
        }

        func updateActiveStrokeCurve() {
            activeCurveCache.update(points: activePoints, hasNib: activeNib != nil)
        }

        func clearActiveStroke() {
            activePoints.removeAll(keepingCapacity: true)
            activeNib = nil
            estimatedShape = nil
            estimatedShapeHighlightOutline = nil
            activeCurveCache.reset(nibTransform: nil)
        }

        func makeSnapshotView() -> UIView? {
            guard let metalRenderer else {
                return snapshotView(afterScreenUpdates: false)
            }
            updateDrawableSize()
            return metalRenderer.makeSnapshotView(layer: metalLayer, state: makeRenderState(), incrementalActive: activeCurveCache)
                ?? snapshotView(afterScreenUpdates: false)
        }

        private func refreshEstimatedOutline() {
            if let activeNib, let path = estimatedShape?.path {
                estimatedShapeHighlightOutline = activeNib.outline(of: path)
            } else {
                estimatedShapeHighlightOutline = nil
            }
        }

        private func updateDrawableSize() {
            let scale = window?.screen.scale ?? max(1.0, traitCollection.displayScale)
            if metalLayer.contentsScale != scale {
                metalLayer.contentsScale = scale
            }
            let targetSize = CGSize(width: round(bounds.width * scale), height: round(bounds.height * scale))
            if targetSize.width > 0, targetSize.height > 0, metalLayer.drawableSize != targetSize {
                metalLayer.drawableSize = targetSize
            }
        }

        private func makeRenderState() -> CanvasMetalRenderer.RenderState {
            CanvasMetalRenderer.RenderState(
                boundsSize: bounds.size,
                contentOffset: contentOffset,
                worldOrigin: worldOrigin,
                zoom: zoom,
                strokesVersion: strokesVersion,
                strokes: cachedStrokeInputs,
                selectedIndices: selectedIndices,
                selectionTransform: selectionTransform,
                activePoints: activePoints,
                activeColor: activeStrokeColor,
                activeNibTransform: activeNib?.transform,
                estimatedShapePath: estimatedShape?.path,
                estimatedShapeHighlightOutline: estimatedShapeHighlightOutline,
                eraserIndicator: eraserIndicator,
                lassoPoints: lassoPoints,
                selectionFrame: selectionFrame,
                bgColor: InfiniteCanvasView.canvasBackground,
                gridColor: InfiniteCanvasView.gridColor,
                gridSpacing: InfiniteCanvasView.gridSpacing,
                strokeWidth: InfiniteCanvasView.strokeWidth
            )
        }
    }

    private final class ThreeFingerDoubleTapGestureRecognizer: UIGestureRecognizer {
        private static let maxTapDuration: TimeInterval = 0.40
        private static let maxDoubleTapGap: TimeInterval = 0.45
        private static let maxTapMovement: CGFloat = 24.0
        private static let maxCentroidDrift: CGFloat = 120.0

        private var activeTouches: [UITouch: CGPoint] = [:]
        private var clusterTouchCount = 0
        private var clusterStartTime: TimeInterval = 0
        private var clusterInvalidated = false
        private var clusterCentroidSum: CGPoint = .zero
        private var firstTapTime: TimeInterval?
        private var firstTapCentroid: CGPoint = .zero

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        override func shouldRequireFailure(of otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        override func shouldBeRequiredToFail(by otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            let now = CACurrentMediaTime()
            if activeTouches.isEmpty {
                if let firstTime = firstTapTime, now - firstTime > Self.maxDoubleTapGap {
                    firstTapTime = nil
                }
                clusterTouchCount = 0
                clusterStartTime = now
                clusterInvalidated = false
                clusterCentroidSum = .zero
            }

            for touch in touches where touch.type == .direct {
                guard activeTouches[touch] == nil else { continue }
                let loc = touch.location(in: view)
                activeTouches[touch] = loc
                clusterTouchCount += 1
                clusterCentroidSum.x += loc.x
                clusterCentroidSum.y += loc.y
                if clusterTouchCount > 3 {
                    clusterInvalidated = true
                }
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesMoved(touches, with: event)
            guard !clusterInvalidated else { return }
            for touch in touches {
                guard let startLoc = activeTouches[touch] else { continue }
                let loc = touch.location(in: view)
                if hypot(loc.x - startLoc.x, loc.y - startLoc.y) > Self.maxTapMovement {
                    clusterInvalidated = true
                    break
                }
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesCancelled(touches, with: event)
            for touch in touches {
                activeTouches.removeValue(forKey: touch)
            }
            clusterInvalidated = true
            if activeTouches.isEmpty {
                firstTapTime = nil
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesEnded(touches, with: event)
            for touch in touches {
                activeTouches.removeValue(forKey: touch)
            }
            guard activeTouches.isEmpty else { return }

            let now = CACurrentMediaTime()
            let duration = now - clusterStartTime
            guard !clusterInvalidated, clusterTouchCount == 3, duration <= Self.maxTapDuration else {
                firstTapTime = nil
                return
            }

            let centroid = CGPoint(x: clusterCentroidSum.x / 3.0, y: clusterCentroidSum.y / 3.0)
            if let firstTime = firstTapTime,
               clusterStartTime - firstTime <= Self.maxDoubleTapGap,
               hypot(centroid.x - firstTapCentroid.x, centroid.y - firstTapCentroid.y) <= Self.maxCentroidDrift {
                firstTapTime = nil
                state = .recognized
            } else {
                firstTapTime = now
                firstTapCentroid = centroid
            }
        }

        override func reset() {
            super.reset()
            activeTouches.removeAll()
            clusterTouchCount = 0
            clusterStartTime = 0
            clusterInvalidated = false
            clusterCentroidSum = .zero
            firstTapTime = nil
            firstTapCentroid = .zero
        }
    }

    private final class PencilScrollView: UIScrollView {
        var onPencilBegan: ((UITouch, UIEvent?) -> Void)?
        var onPencilMoved: ((UITouch, UIEvent?) -> Void)?
        var onPencilEnded: ((UITouch, UIEvent?) -> Void)?
        var onPencilCancelled: ((UITouch) -> Void)?
        var onThreeFingerPinch: (() -> Void)?
        var onThreeFingerSpread: ((CGPoint) -> Void)?

        var onTouchBegan: (() -> Void)?
        var isDrawing: Bool { activePencilTouch != nil }
        private var activePencilTouch: UITouch?
        private var threeFingerInitialRadius: CGFloat?
        private var threeFingerInitialCentroid: CGPoint = .zero
        private(set) var didTriggerThreeFingerPinchSpread = false

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            onTouchBegan?()
            if activePencilTouch == nil, let pencil = touches.first(where: { $0.type == .pencil }) {
                activePencilTouch = pencil
                onPencilBegan?(pencil, event)
            }
            updateThreeFingerLock(from: event)
            super.touchesBegan(touches, with: event)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let pencil = activePencilTouch, touches.contains(pencil) {
                onPencilMoved?(pencil, event)
            }
            updateThreeFingerLock(from: event)
            super.touchesMoved(touches, with: event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let pencil = activePencilTouch, touches.contains(pencil) {
                activePencilTouch = nil
                onPencilEnded?(pencil, event)
            }
            updateThreeFingerLock(from: event)
            super.touchesEnded(touches, with: event)
        }

        func cancelActivePencil() {
            guard let pencil = activePencilTouch else { return }
            activePencilTouch = nil
            onPencilCancelled?(pencil)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let pencil = activePencilTouch, touches.contains(pencil) {
                cancelActivePencil()
            }
            updateThreeFingerLock(from: event)
            super.touchesCancelled(touches, with: event)
        }

        private func updateThreeFingerLock(from event: UIEvent?) {
            var directCount = 0
            var t0: UITouch?
            var t1: UITouch?
            var t2: UITouch?
            if let allTouches = event?.allTouches {
                for touch in allTouches where touch.type == .direct && touch.phase != .ended && touch.phase != .cancelled {
                    if directCount == 0 { t0 = touch }
                    else if directCount == 1 { t1 = touch }
                    else if directCount == 2 { t2 = touch }
                    directCount += 1
                    if directCount > 3 { break }
                }
            }
            let allowScrollZoom = directCount < 3
            if panGestureRecognizer.isEnabled != allowScrollZoom {
                panGestureRecognizer.isEnabled = allowScrollZoom
            }
            if let pinch = pinchGestureRecognizer, pinch.isEnabled != allowScrollZoom {
                pinch.isEnabled = allowScrollZoom
            }

            if directCount == 3, let t0, let t1, let t2 {
                let refView = self.superview ?? self
                let p0 = t0.location(in: refView)
                let p1 = t1.location(in: refView)
                let p2 = t2.location(in: refView)
                let centroid = CGPoint(
                    x: (p0.x + p1.x + p2.x) / 3.0,
                    y: (p0.y + p1.y + p2.y) / 3.0
                )
                let avgRadius = (
                    hypot(p0.x - centroid.x, p0.y - centroid.y) +
                    hypot(p1.x - centroid.x, p1.y - centroid.y) +
                    hypot(p2.x - centroid.x, p2.y - centroid.y)
                ) / 3.0

                if let initialR = threeFingerInitialRadius {
                    if !didTriggerThreeFingerPinchSpread && initialR > 8.0 {
                        let centroidShift = hypot(
                            centroid.x - threeFingerInitialCentroid.x,
                            centroid.y - threeFingerInitialCentroid.y
                        )
                        let scale = avgRadius / initialR
                        if centroidShift < 60.0 {
                            if scale <= 0.72 || (avgRadius - initialR) <= -22.0 {
                                didTriggerThreeFingerPinchSpread = true
                                onThreeFingerPinch?()
                            } else if scale >= 1.32 || (avgRadius - initialR) >= 24.0 {
                                didTriggerThreeFingerPinchSpread = true
                                onThreeFingerSpread?(centroid)
                            }
                        }
                    }
                } else {
                    threeFingerInitialRadius = avgRadius
                    threeFingerInitialCentroid = centroid
                    didTriggerThreeFingerPinchSpread = false
                }
            } else {
                threeFingerInitialRadius = nil
                didTriggerThreeFingerPinchSpread = false
            }
        }
    }

    private static let canvasBackground = UIColor(red: 0.078, green: 0.082, blue: 0.094, alpha: 1)
    private static let gridColor = UIColor(red: 0.80, green: 0.84, blue: 0.87, alpha: 0.20)
    private static let gridSpacing: CGFloat = 26
    private static let strokeWidth: CGFloat = 2.0
    private static let minZoom: CGFloat = 0.5
    private static let maxZoom: CGFloat = 5.0
    private static let virtualCanvasSize: CGFloat = 200_000.0
    private static let shapeHoldDelay: TimeInterval = 0.45
    private static let holdMovementThreshold: CGFloat = 5.0
    private static let postSnapDragDeadzone: CGFloat = 8.0
    private static let eraserScreenRadius: CGFloat = 12.0

    private enum SelectionInteraction {
        case move(startPoint: CGPoint)
        case resize(anchor: CGPoint, startDistance: CGFloat)
        case rotate(center: CGPoint, startAngle: CGFloat)
    }

    private let renderView = CanvasRenderView()
    private let scrollView = PencilScrollView()
    private let zoomContentView = UIView(frame: CGRect(x: 0, y: 0, width: virtualCanvasSize, height: virtualCanvasSize))
    private lazy var edgePan = UIPanGestureRecognizer(target: self, action: #selector(edgeDragged))
    private lazy var selectionPan = UIPanGestureRecognizer(target: self, action: #selector(handleSelectionPan))

    private var undoHistory: [Edit] = []
    private var redoHistory: [Edit] = []
    private var copiedStrokes: [Stroke] = []
    private var pencilTool: CanvasTool = .pen
    private var eraserMode: ToolOption?
    private var lastEraserWorldPoint: CGPoint?
    private var strokesBeforeErase: [Stroke]?
    private var didEraseInGesture = false

    private var selectedIndices: Set<Int> = [] {
        didSet {
            renderView.selectedIndices = selectedIndices
            if oldValue != selectedIndices { scheduleSave() }
        }
    }
    private enum AnchorState: Equatable {
        case uninitialized
        case hidden
        case visible(CGPoint)
    }
    private var lastPublishedAnchor: AnchorState = .uninitialized
    private var activeSelectionInteraction: SelectionInteraction?
    private var strokesBeforeTransform: [Stroke]?
    private var frameBeforeTransform: SelectionFrame?
    private var pendingSelectionTransform: CGAffineTransform?
    private var pendingSelectionDeltaAngle: CGFloat = 0
    private var didTransformSelection = false

    private var worldOrigin = CGPoint(x: virtualCanvasSize * 0.5, y: virtualCanvasSize * 0.5)
    private var viewportSize: CGSize = .zero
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
        clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(flushCanvas),
            name: UIApplication.willResignActiveNotification, object: nil)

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
        scrollView.scrollsToTop = false
        scrollView.delaysContentTouches = false
        scrollView.decelerationRate = .fast
        scrollView.isMultipleTouchEnabled = true

        let directTouch = NSNumber(value: UITouch.TouchType.direct.rawValue)
        edgePan.allowedTouchTypes = [directTouch]
        edgePan.maximumNumberOfTouches = 1
        edgePan.delegate = self
        addGestureRecognizer(edgePan)
        scrollView.panGestureRecognizer.require(toFail: edgePan)

        selectionPan.allowedTouchTypes = [directTouch]
        selectionPan.maximumNumberOfTouches = 1
        selectionPan.delegate = self
        addGestureRecognizer(selectionPan)
        scrollView.panGestureRecognizer.require(toFail: selectionPan)

        let fingerTap = UITapGestureRecognizer(target: self, action: #selector(handleFingerTap))
        fingerTap.allowedTouchTypes = [directTouch]
        fingerTap.numberOfTapsRequired = 1
        fingerTap.numberOfTouchesRequired = 1
        addGestureRecognizer(fingerTap)

        let fitTap = ThreeFingerDoubleTapGestureRecognizer(target: self, action: #selector(fitInk))
        fitTap.allowedTouchTypes = [directTouch]
        fitTap.delaysTouchesEnded = false
        fitTap.cancelsTouchesInView = false
        addGestureRecognizer(fitTap)

        slidePan.minimumNumberOfTouches = 3
        slidePan.maximumNumberOfTouches = 3
        slidePan.allowedTouchTypes = [directTouch]
        slidePan.cancelsTouchesInView = false
        slidePan.delegate = self
        addGestureRecognizer(slidePan)

        let undoSwipe = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerUndo))
        undoSwipe.direction = .left
        undoSwipe.numberOfTouchesRequired = 3
        undoSwipe.allowedTouchTypes = [directTouch]
        addGestureRecognizer(undoSwipe)

        let redoSwipe = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerRedo))
        redoSwipe.direction = .right
        redoSwipe.numberOfTouchesRequired = 3
        redoSwipe.allowedTouchTypes = [directTouch]
        addGestureRecognizer(redoSwipe)

        let pagesSwipe = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipeUp))
        pagesSwipe.direction = .up
        pagesSwipe.numberOfTouchesRequired = 3
        pagesSwipe.allowedTouchTypes = [directTouch]
        addGestureRecognizer(pagesSwipe)

        scrollView.panGestureRecognizer.allowedTouchTypes = [directTouch]
        scrollView.panGestureRecognizer.maximumNumberOfTouches = 2
        scrollView.pinchGestureRecognizer?.allowedTouchTypes = [directTouch]

        zoomContentView.backgroundColor = .clear
        zoomContentView.isUserInteractionEnabled = false
        scrollView.addSubview(zoomContentView)
        scrollView.contentSize = zoomContentView.bounds.size

        scrollView.onTouchBegan = { [weak self] in
            self?.stopFit()
            self?.onInteractionBegan?()
        }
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
        scrollView.onThreeFingerPinch = { [weak self] in
            self?.handleThreeFingerCopy()
        }
        scrollView.onThreeFingerSpread = { [weak self] viewCenter in
            self?.handleThreeFingerPaste(at: viewCenter)
        }

        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let previous = viewportSize
        guard bounds.width > 0, bounds.height > 0, previous != bounds.size else { return }
        let refit = inkFit != nil
        viewportSize = bounds.size
        if previous == .zero {
            setViewport(center: restoredCenter, zoom: restoredZoom)
        } else {
            // Offsets are already in zoomed screen points. Keep the same world point
            // centered when the iPad rotates or its window changes size.
            let offset = scrollView.contentOffset
            scrollView.setContentOffset(CGPoint(
                x: offset.x + (previous.width - bounds.width) * 0.5,
                y: offset.y + (previous.height - bounds.height) * 0.5
            ), animated: false)
        }
        syncRenderView()
        if refit { performFitInk(showStatus: false) }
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
        notifySelectionMenuPosition(animated: false)
    }

    private func recenterIfNeeded() {
        guard !isRecentering else { return }
        scheduleSave()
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

    private func viewPoint(from worldPoint: CGPoint) -> CGPoint {
        let zoom = scrollView.zoomScale
        let offset = scrollView.contentOffset
        return CGPoint(
            x: (worldPoint.x + worldOrigin.x) * zoom - offset.x,
            y: (worldPoint.y + worldOrigin.y) * zoom - offset.y
        )
    }

    private func notifySelectionMenuPosition(animated: Bool = true, force: Bool = false) {
        guard let onSelectionAnchorChange else { return }
        guard let frame = renderView.selectionFrame, activeSelectionInteraction == nil else {
            if force || lastPublishedAnchor != .hidden {
                lastPublishedAnchor = .hidden
                onSelectionAnchorChange(nil, animated)
            }
            return
        }
        let localBox = frame.localRect
        let localCorners = [
            CGPoint(x: localBox.minX, y: localBox.minY),
            CGPoint(x: localBox.maxX, y: localBox.minY),
            CGPoint(x: localBox.maxX, y: localBox.maxY),
            CGPoint(x: localBox.minX, y: localBox.maxY)
        ]
        let viewCorners = localCorners.map { viewPoint(from: frame.toWorld($0)) }
        let minX = viewCorners.map(\.x).min() ?? 0
        let maxX = viewCorners.map(\.x).max() ?? 0
        let maxY = viewCorners.map(\.y).max() ?? 0
        let anchor = CGPoint(x: (minX + maxX) * 0.5, y: maxY + 36.0)
        let nextState = AnchorState.visible(anchor)
        if force || lastPublishedAnchor != nextState {
            lastPublishedAnchor = nextState
            onSelectionAnchorChange(anchor, animated)
        }
    }

    private var activeEraserMode: ToolOption? {
        guard toolSelection.tool == .eraser else { return nil }
        let options = CanvasTool.eraser.options
        let idx = min(max(toolSelection.optionIndex, 0), options.count - 1)
        return options[idx]
    }

    private var activeInkColor: UIColor {
        let options = toolSelection.tool.options
        guard !options.isEmpty else { return .white }
        let idx = min(max(toolSelection.optionIndex, 0), options.count - 1)
        if case .ink(let color) = options[idx] {
            return UIColor(color)
        }
        return .white
    }

    private func worldPoint(from viewPoint: CGPoint) -> CGPoint {
        let zoom = scrollView.zoomScale
        let offset = scrollView.contentOffset
        return CGPoint(
            x: (offset.x + viewPoint.x) / zoom - worldOrigin.x,
            y: (offset.y + viewPoint.y) / zoom - worldOrigin.y
        )
    }

    private func handlePencilBegan(_ touch: UITouch, event: UIEvent?) {
        // Finger gestures may change the selected tool before the Pencil lifts.
        pencilTool = toolSelection.tool
        resetShapeEstimation()

        if let mode = activeEraserMode {
            clearLassoSelection()
            eraserMode = mode
            strokesBeforeErase = renderView.strokes
            didEraseInGesture = false
            let pt = worldPoint(from: touch.preciseLocation(in: self))
            lastEraserWorldPoint = pt
            performErase(segments: [(pt, pt)])
            renderView.setNeedsDisplay()
            return
        }

        if pencilTool == .lasso {
            let pt = worldPoint(from: touch.preciseLocation(in: self))
            if let interaction = hitTestSelectionHandle(at: pt) {
                activeSelectionInteraction = interaction
                strokesBeforeTransform = renderView.strokes
                frameBeforeTransform = renderView.selectionFrame
                pendingSelectionTransform = nil
                pendingSelectionDeltaAngle = 0
                didTransformSelection = false
                notifySelectionMenuPosition(animated: false)
            } else {
                clearLassoSelection()
                renderView.lassoPoints = [pt]
            }
            renderView.setNeedsDisplay()
            return
        }

        clearLassoSelection()
        let highlighting = pencilTool == .highlighter
        renderView.resetActiveStroke(nib: highlighting ? HighlighterNib(roll: touch.rollAngle) : nil)
        renderView.activeStrokeColor = highlighting ? activeInkColor.withAlphaComponent(0.46) : activeInkColor
        appendSamples(for: touch, from: event)
        holdAnchorScreenPoint = touch.preciseLocation(in: self)
        scheduleShapeHoldTimer()
        renderView.setNeedsDisplay()
    }

    private func handlePencilMoved(_ touch: UITouch, event: UIEvent?) {
        if eraserMode != nil {
            let samples = event?.coalescedTouches(for: touch) ?? [touch]
            var segments: [(CGPoint, CGPoint)] = []
            segments.reserveCapacity(samples.count)
            for sample in samples {
                let pt = worldPoint(from: sample.preciseLocation(in: self))
                let prev = lastEraserWorldPoint ?? pt
                segments.append((prev, pt))
                lastEraserWorldPoint = pt
            }
            performErase(segments: segments)
            renderView.setNeedsDisplay()
            return
        }

        if pencilTool == .lasso {
            if let interaction = activeSelectionInteraction {
                let pt = worldPoint(from: touch.preciseLocation(in: self))
                applySelectionInteraction(interaction, currentPoint: pt)
            } else {
                let samples = event?.coalescedTouches(for: touch) ?? [touch]
                for sample in samples {
                    let pt = worldPoint(from: sample.preciseLocation(in: self))
                    if let last = renderView.lassoPoints.last {
                        let dx = pt.x - last.x
                        let dy = pt.y - last.y
                        if dx * dx + dy * dy < 0.25 { continue }
                    }
                    renderView.lassoPoints.append(pt)
                }
            }
            renderView.setNeedsDisplay()
            return
        }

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
        if eraserMode != nil {
            let pt = worldPoint(from: touch.preciseLocation(in: self))
            let prev = lastEraserWorldPoint ?? pt
            performErase(segments: [(prev, pt)])
            if didEraseInGesture, let before = strokesBeforeErase {
                recordChange(from: before)
            }
            finishErasing()
            renderView.setNeedsDisplay()
            return
        }

        if pencilTool == .lasso {
            if activeSelectionInteraction != nil {
                commitPendingSelectionTransform()
                if didTransformSelection, let before = strokesBeforeTransform {
                    recordChange(from: before)
                }
                activeSelectionInteraction = nil
                strokesBeforeTransform = nil
                frameBeforeTransform = nil
                didTransformSelection = false
                notifySelectionMenuPosition()
            } else {
                let pt = worldPoint(from: touch.preciseLocation(in: self))
                renderView.lassoPoints.append(pt)
                finalizeLassoSelection()
                renderView.lassoPoints.removeAll(keepingCapacity: true)
            }
            renderView.setNeedsDisplay()
            return
        }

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
        renderView.clearActiveStroke()
        renderView.setNeedsDisplay()
    }

    private func handlePencilCancelled() {
        if eraserMode != nil {
            if let before = strokesBeforeErase {
                renderView.strokes = before
            }
            finishErasing()
            renderView.setNeedsDisplay()
            return
        }

        if pencilTool == .lasso {
            if activeSelectionInteraction != nil {
                renderView.selectionTransform = nil
                renderView.selectionFrame = frameBeforeTransform
            }
            activeSelectionInteraction = nil
            strokesBeforeTransform = nil
            frameBeforeTransform = nil
            pendingSelectionTransform = nil
            pendingSelectionDeltaAngle = 0
            didTransformSelection = false
            renderView.lassoPoints.removeAll(keepingCapacity: true)
            renderView.setNeedsDisplay()
            return
        }

        resetShapeEstimation()
        renderView.clearActiveStroke()
        renderView.setNeedsDisplay()
    }

    private func finishErasing() {
        eraserMode = nil
        lastEraserWorldPoint = nil
        strokesBeforeErase = nil
        didEraseInGesture = false
        renderView.eraserIndicator = nil
    }

    private func performErase(segments: [(CGPoint, CGPoint)]) {
        guard let lastEnd = segments.last?.1 else { return }
        let radius = Self.eraserScreenRadius / max(scrollView.zoomScale, 0.1)
        renderView.eraserIndicator = (center: lastEnd, radius: radius)

        guard let mode = eraserMode, !segments.isEmpty else { return }
        switch mode {
        case .object:
            eraseObjects(segments: segments, radius: radius)
        case .precision:
            erasePrecision(segments: segments, radius: radius)
        case .ink:
            break
        }
    }

    private static func eraserSweep(from start: CGPoint, to end: CGPoint, radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: start)
        path.addLine(to: end)
        return path.copy(strokingWithWidth: radius * 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
    }

    private static func sweptBounds(for segments: [(CGPoint, CGPoint)], radius: CGFloat) -> CGRect {
        var box = CGRect.null
        for (start, end) in segments {
            let segBox = CGRect(
                x: min(start.x, end.x) - radius,
                y: min(start.y, end.y) - radius,
                width: abs(end.x - start.x) + radius * 2.0,
                height: abs(end.y - start.y) + radius * 2.0
            )
            box = box.union(segBox)
        }
        return box
    }

    private func eraseObjects(segments: [(CGPoint, CGPoint)], radius: CGFloat) {
        let sweptHitBox = Self.sweptBounds(for: segments, radius: radius)
        guard !sweptHitBox.isNull,
              renderView.strokes.contains(where: { $0.bounds.intersects(sweptHitBox) }) else { return }

        let maxSeg = max(2.0 / max(scrollView.zoomScale, 0.1), radius * 0.5)
        var hitIndices: Set<Int> = []
        var cachedSweeps: [CGPath?]? = nil

        for (idx, stroke) in renderView.strokes.enumerated() {
            guard stroke.bounds.intersects(sweptHitBox) else { continue }
            if stroke.isHighlight {
                if cachedSweeps == nil {
                    cachedSweeps = Array(repeating: nil, count: segments.count)
                }
                for (sIdx, (start, end)) in segments.enumerated() {
                    let segBox = CGRect(
                        x: min(start.x, end.x) - radius,
                        y: min(start.y, end.y) - radius,
                        width: abs(end.x - start.x) + radius * 2.0,
                        height: abs(end.y - start.y) + radius * 2.0
                    )
                    guard stroke.bounds.intersects(segBox) else { continue }
                    let sweep = cachedSweeps?[sIdx] ?? {
                        let p = Self.eraserSweep(from: start, to: end, radius: radius)
                        cachedSweeps?[sIdx] = p
                        return p
                    }()
                    if stroke.path.intersects(sweep) {
                        hitIndices.insert(idx)
                        break
                    }
                }
                continue
            }

            let subpaths = Self.flattenPath(stroke.path, maxSegmentLength: maxSeg)
            let isHit = subpaths.contains { pts in
                guard !pts.isEmpty else { return false }
                if pts.count == 1 {
                    return segments.contains { start, end in
                        Self.pointToSegmentDistance(pts[0], segA: start, segB: end) <= radius
                    }
                }
                for i in 0..<(pts.count - 1) {
                    let a = pts[i]
                    let b = pts[i + 1]
                    for (start, end) in segments {
                        if Self.segmentToSegmentDistance(a, b, start, end) <= radius {
                            return true
                        }
                    }
                }
                return false
            }
            if isHit {
                hitIndices.insert(idx)
            }
        }

        guard !hitIndices.isEmpty else { return }
        let indicesToErase = wordCluster(containing: hitIndices)
        didEraseInGesture = true
        renderView.strokes = renderView.strokes.enumerated()
            .filter { !indicesToErase.contains($0.offset) }
            .map(\.element)
    }

    // MARK: - Word Clustering & Lasso Selection

    private func wordCluster(containing seeds: Set<Int>) -> Set<Int> {
        let strokes = renderView.strokes
        guard !seeds.isEmpty else { return [] }

        var cluster = seeds
        var queue = Array(seeds)
        let pad = Self.strokeWidth * 2.0
        let maxWordStrokeSize: CGFloat = 140.0
        let maxHorizontalGap: CGFloat = 5.5
        let maxVerticalGap: CGFloat = 7.0

        var candidates: [(index: Int, rect: CGRect)] = []
        candidates.reserveCapacity(strokes.count)
        for (idx, stroke) in strokes.enumerated() where !stroke.isHighlight && !cluster.contains(idx) {
            let rect = stroke.bounds.insetBy(dx: pad, dy: pad)
            if max(rect.width, rect.height) <= maxWordStrokeSize {
                candidates.append((idx, rect))
            }
        }
        candidates.sort { $0.rect.minX < $1.rect.minX }

        while let idx = queue.popLast() {
            guard idx < strokes.count, !strokes[idx].isHighlight else { continue }
            let a = strokes[idx].bounds.insetBy(dx: pad, dy: pad)
            guard max(a.width, a.height) <= maxWordStrokeSize else { continue }

            let minCandidateX = a.minX - maxHorizontalGap - maxWordStrokeSize
            let maxCandidateX = a.maxX + maxHorizontalGap
            var lo = 0
            var hi = candidates.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if candidates[mid].rect.minX < minCandidateX {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }

            for i in lo..<candidates.count {
                let entry = candidates[i]
                if entry.rect.minX > maxCandidateX { break }
                guard !cluster.contains(entry.index) else { continue }
                let b = entry.rect
                let dx = max(0, max(a.minX, b.minX) - min(a.maxX, b.maxX))
                let dy = max(0, max(a.minY, b.minY) - min(a.maxY, b.maxY))

                // Adjacent letters overlap vertically with a tight horizontal gap;
                // diacritics/i-dots/t-crossbars overlap horizontally with a tight vertical gap.
                let sameWordLetters = (dy == 0 && dx <= maxHorizontalGap)
                let diacritic = (dx == 0 && dy <= maxVerticalGap)
                if sameWordLetters || diacritic {
                    cluster.insert(entry.index)
                    queue.append(entry.index)
                }
            }
        }
        return cluster
    }

    private func clearLassoSelection() {
        selectedIndices.removeAll()
        renderView.selectionFrame = nil
        renderView.selectionTransform = nil
        renderView.lassoPoints.removeAll(keepingCapacity: true)
        activeSelectionInteraction = nil
        strokesBeforeTransform = nil
        frameBeforeTransform = nil
        pendingSelectionTransform = nil
        pendingSelectionDeltaAngle = 0
        didTransformSelection = false
        notifySelectionMenuPosition()
    }

    private func updateSelectionBox() {
        guard !selectedIndices.isEmpty else {
            renderView.selectionFrame = nil
            notifySelectionMenuPosition()
            return
        }

        let validIndices = selectedIndices.filter { $0 < renderView.strokes.count }
        guard let firstIdx = validIndices.first else {
            renderView.selectionFrame = nil
            return
        }

        let candidateAngle = renderView.strokes[firstIdx].selectionAngle
        let sharesAngle = validIndices.allSatisfy {
            abs(renderView.strokes[$0].selectionAngle - candidateAngle) < 0.02
        }
        let frameAngle: CGFloat = sharesAngle ? candidateAngle : 0

        if abs(frameAngle) < 1e-4 {
            var unionRect: CGRect?
            for idx in validIndices {
                let b = renderView.strokes[idx].bounds
                unionRect = unionRect.map { $0.union(b) } ?? b
            }
            if let rect = unionRect {
                renderView.selectionFrame = SelectionFrame(
                    center: CGPoint(x: rect.midX, y: rect.midY),
                    size: rect.size,
                    angle: 0
                )
            } else {
                renderView.selectionFrame = nil
            }
            notifySelectionMenuPosition()
            return
        }

        // Compute tight bounding box in the strokes' remembered rotated coordinate space
        let pad = Self.strokeWidth * 2.0
        var invTransform = CGAffineTransform(rotationAngle: -frameAngle)
        var localUnion: CGRect?
        for idx in validIndices {
            if let localPath = renderView.strokes[idx].path.copy(using: &invTransform) {
                let b = localPath.boundingBoxOfPath.insetBy(dx: -pad, dy: -pad)
                localUnion = localUnion.map { $0.union(b) } ?? b
            }
        }
        if let localRect = localUnion {
            let localCenter = CGPoint(x: localRect.midX, y: localRect.midY)
            let c = cos(frameAngle)
            let s = sin(frameAngle)
            let worldCenter = CGPoint(
                x: localCenter.x * c - localCenter.y * s,
                y: localCenter.x * s + localCenter.y * c
            )
            renderView.selectionFrame = SelectionFrame(
                center: worldCenter,
                size: localRect.size,
                angle: frameAngle
            )
        } else {
            renderView.selectionFrame = nil
        }
        notifySelectionMenuPosition()
    }

    private func hitTestSelectionHandle(at pt: CGPoint) -> SelectionInteraction? {
        guard let frame = renderView.selectionFrame, !selectedIndices.isEmpty else { return nil }
        let zoom = max(scrollView.zoomScale, 0.1)
        let handleRadius = 32.0 / zoom
        let localPt = frame.toLocal(pt)
        let localBox = frame.localRect
        let rotateCenter = CGPoint(x: 0, y: localBox.minY - 28.0 / zoom)

        if hypot(localPt.x - rotateCenter.x, localPt.y - rotateCenter.y) <= handleRadius {
            return .rotate(center: frame.center, startAngle: atan2(pt.y - frame.center.y, pt.x - frame.center.x))
        }

        let corners: [(corner: CGPoint, anchor: CGPoint)] = [
            (CGPoint(x: localBox.minX, y: localBox.minY), CGPoint(x: localBox.maxX, y: localBox.maxY)),
            (CGPoint(x: localBox.maxX, y: localBox.minY), CGPoint(x: localBox.minX, y: localBox.maxY)),
            (CGPoint(x: localBox.maxX, y: localBox.maxY), CGPoint(x: localBox.minX, y: localBox.minY)),
            (CGPoint(x: localBox.minX, y: localBox.maxY), CGPoint(x: localBox.maxX, y: localBox.minY))
        ]
        for (localCorner, localAnchor) in corners {
            if hypot(localPt.x - localCorner.x, localPt.y - localCorner.y) <= handleRadius {
                let worldAnchor = frame.toWorld(localAnchor)
                let startDist = max(1e-3, hypot(pt.x - worldAnchor.x, pt.y - worldAnchor.y))
                return .resize(anchor: worldAnchor, startDistance: startDist)
            }
        }

        let hitPad = 12.0 / zoom
        if localBox.insetBy(dx: -hitPad, dy: -hitPad).contains(localPt) {
            return .move(startPoint: pt)
        }
        return nil
    }

    private func applySelectionInteraction(_ interaction: SelectionInteraction, currentPoint: CGPoint) {
        guard let baseFrame = frameBeforeTransform else { return }

        var transform: CGAffineTransform
        var nextFrame = baseFrame
        var deltaAngle: CGFloat = 0

        switch interaction {
        case .move(let startPoint):
            let dx = currentPoint.x - startPoint.x
            let dy = currentPoint.y - startPoint.y
            guard abs(dx) > 1e-4 || abs(dy) > 1e-4 else { return }
            transform = CGAffineTransform(translationX: dx, y: dy)
            nextFrame.center = CGPoint(x: baseFrame.center.x + dx, y: baseFrame.center.y + dy)

        case .resize(let anchor, let startDist):
            let currDist = hypot(currentPoint.x - anchor.x, currentPoint.y - anchor.y)
            let scale = max(0.2, min(5.0, currDist / startDist))
            transform = CGAffineTransform(translationX: anchor.x, y: anchor.y)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -anchor.x, y: -anchor.y)
            nextFrame.size = CGSize(width: baseFrame.size.width * scale, height: baseFrame.size.height * scale)
            nextFrame.center = CGPoint(
                x: anchor.x + (baseFrame.center.x - anchor.x) * scale,
                y: anchor.y + (baseFrame.center.y - anchor.y) * scale
            )

        case .rotate(let center, let startAngle):
            let rawDelta = atan2(currentPoint.y - center.y, currentPoint.x - center.x) - startAngle
            let snappedTarget = ShapeRecognizer.snapAngleIfNear45(baseFrame.angle + rawDelta, thresholdDegrees: 7.0)
            let angle = snappedTarget - baseFrame.angle
            deltaAngle = angle
            transform = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: angle)
                .translatedBy(x: -center.x, y: -center.y)
            nextFrame.angle = snappedTarget
        }

        pendingSelectionTransform = transform
        pendingSelectionDeltaAngle = deltaAngle
        didTransformSelection = true
        renderView.selectionTransform = transform
        renderView.selectionFrame = nextFrame
    }

    private func commitPendingSelectionTransform() {
        guard didTransformSelection, let transform = pendingSelectionTransform,
              let baseStrokes = strokesBeforeTransform else {
            renderView.selectionTransform = nil
            pendingSelectionTransform = nil
            pendingSelectionDeltaAngle = 0
            return
        }
        let pad = Self.strokeWidth * 2.0
        var updated = baseStrokes
        for idx in selectedIndices where idx < updated.count {
            let base = updated[idx]
            var t = transform
            if let movedPath = base.path.copy(using: &t) {
                let newBounds = movedPath.boundingBoxOfPath.insetBy(dx: -pad, dy: -pad)
                updated[idx] = Stroke(
                    path: movedPath,
                    bounds: newBounds,
                    color: base.color,
                    isHighlight: base.isHighlight,
                    selectionAngle: base.selectionAngle + pendingSelectionDeltaAngle
                )
            }
        }
        renderView.strokes = updated
        renderView.selectionTransform = nil
        pendingSelectionTransform = nil
        pendingSelectionDeltaAngle = 0
    }

    @objc private func handleFingerTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        let pt = worldPoint(from: gesture.location(in: self))
        if selectWordAtPoint(pt) {
            renderView.setNeedsDisplay()
        } else if !selectedIndices.isEmpty {
            clearLassoSelection()
            renderView.setNeedsDisplay()
        }
    }

    @objc private func handleSelectionPan(_ gesture: UIPanGestureRecognizer) {
        let pt = worldPoint(from: gesture.location(in: self))
        switch gesture.state {
        case .began:
            if let interaction = hitTestSelectionHandle(at: pt) {
                activeSelectionInteraction = interaction
                strokesBeforeTransform = renderView.strokes
                frameBeforeTransform = renderView.selectionFrame
                pendingSelectionTransform = nil
                pendingSelectionDeltaAngle = 0
                didTransformSelection = false
                notifySelectionMenuPosition(animated: false)
            }
        case .changed:
            if let interaction = activeSelectionInteraction {
                applySelectionInteraction(interaction, currentPoint: pt)
                renderView.setNeedsDisplay()
            }
        case .ended:
            commitPendingSelectionTransform()
            if didTransformSelection, let before = strokesBeforeTransform {
                recordChange(from: before)
            }
            activeSelectionInteraction = nil
            strokesBeforeTransform = nil
            frameBeforeTransform = nil
            didTransformSelection = false
            notifySelectionMenuPosition()
            renderView.setNeedsDisplay()
        case .cancelled, .failed:
            if activeSelectionInteraction != nil {
                renderView.selectionTransform = nil
                renderView.selectionFrame = frameBeforeTransform
                renderView.setNeedsDisplay()
            }
            activeSelectionInteraction = nil
            strokesBeforeTransform = nil
            frameBeforeTransform = nil
            pendingSelectionTransform = nil
            pendingSelectionDeltaAngle = 0
            didTransformSelection = false
            notifySelectionMenuPosition()
        default:
            break
        }
    }

    @discardableResult
    private func selectWordAtPoint(_ tapPoint: CGPoint) -> Bool {
        let zoom = max(scrollView.zoomScale, 0.1)
        let hitRadius = 16.0 / zoom
        let maxSeg = max(2.0 / zoom, hitRadius * 0.5)
        for (idx, stroke) in renderView.strokes.enumerated() {
            guard stroke.bounds.insetBy(dx: -hitRadius, dy: -hitRadius).contains(tapPoint) else { continue }
            if stroke.isHighlight && stroke.path.contains(tapPoint) {
                selectedIndices = [idx]
                updateSelectionBox()
                return true
            }
            let subpaths = Self.flattenPath(stroke.path, maxSegmentLength: maxSeg)
            let isHit = subpaths.contains { sub in
                guard !sub.isEmpty else { return false }
                if sub.count == 1 {
                    return hypot(sub[0].x - tapPoint.x, sub[0].y - tapPoint.y) <= hitRadius
                }
                for i in 0..<(sub.count - 1) {
                    if Self.pointToSegmentDistance(tapPoint, segA: sub[i], segB: sub[i + 1]) <= hitRadius {
                        return true
                    }
                }
                return false
            }
            if isHit {
                selectedIndices = wordCluster(containing: [idx])
                updateSelectionBox()
                return true
            }
        }
        return false
    }

    private func finalizeLassoSelection() {
        let pts = renderView.lassoPoints
        guard !pts.isEmpty else { return }

        let zoom = max(scrollView.zoomScale, 0.1)
        var length: CGFloat = 0
        for i in 1..<pts.count {
            length += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }

        if length < 16.0 / zoom {
            if !selectWordAtPoint(pts[0]) {
                selectedIndices.removeAll()
                updateSelectionBox()
            }
            return
        }

        // Circled objects with lasso -> select circled words & shapes
        let lassoBox = pts.reduce(CGRect(origin: pts[0], size: .zero)) { rect, pt in
            rect.union(CGRect(origin: pt, size: .zero))
        }
        let maxSeg = 8.0 / zoom
        var hitSeeds: Set<Int> = []

        for (idx, stroke) in renderView.strokes.enumerated() {
            guard stroke.bounds.intersects(lassoBox) else { continue }
            let subpaths = Self.flattenPath(stroke.path, maxSegmentLength: maxSeg)
            let totalSamples = subpaths.reduce(0) { $0 + $1.count }
            guard totalSamples > 0 else { continue }
            let required = (totalSamples + 1) / 2
            var insideCount = 0
            var remaining = totalSamples
            sampleLoop: for sub in subpaths {
                for pt in sub {
                    if lassoBox.contains(pt) && Self.pointInPolygon(pt, polygon: pts) {
                        insideCount += 1
                        if insideCount >= required { break sampleLoop }
                    }
                    remaining -= 1
                    if insideCount + remaining < required { break sampleLoop }
                }
            }
            if insideCount >= required {
                hitSeeds.insert(idx)
            }
        }

        selectedIndices = wordCluster(containing: hitSeeds)
        updateSelectionBox()
    }

    private static func pointInPolygon(_ point: CGPoint, polygon: [CGPoint]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let pi = polygon[i]
            let pj = polygon[j]
            if ((pi.y > point.y) != (pj.y > point.y)) &&
                (point.x < (pj.x - pi.x) * (point.y - pi.y) / (pj.y - pi.y) + pi.x) {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    private func erasePrecision(segments: [(CGPoint, CGPoint)], radius: CGFloat) {
        let sweptHitBox = Self.sweptBounds(for: segments, radius: radius)
        guard !sweptHitBox.isNull,
              renderView.strokes.contains(where: { $0.bounds.intersects(sweptHitBox) }) else { return }

        var updated: [Stroke] = []
        updated.reserveCapacity(renderView.strokes.count)
        let maxSeg = max(1.5 / max(scrollView.zoomScale, 0.1), radius * 0.35)
        let pad = Self.strokeWidth * 2.0
        var cachedSweeps: [CGPath?]? = nil
        var modifiedAny = false

        for stroke in renderView.strokes {
            guard stroke.bounds.intersects(sweptHitBox) else {
                updated.append(stroke)
                continue
            }

            if stroke.isHighlight {
                if cachedSweeps == nil {
                    cachedSweeps = Array(repeating: nil, count: segments.count)
                }
                var activePieces = [stroke]
                var highlightModified = false
                for (sIdx, (start, end)) in segments.enumerated() {
                    let segBox = CGRect(
                        x: min(start.x, end.x) - radius,
                        y: min(start.y, end.y) - radius,
                        width: abs(end.x - start.x) + radius * 2.0,
                        height: abs(end.y - start.y) + radius * 2.0
                    )
                    guard activePieces.contains(where: { $0.bounds.intersects(segBox) }) else { continue }
                    let sweep = cachedSweeps?[sIdx] ?? {
                        let p = Self.eraserSweep(from: start, to: end, radius: radius)
                        cachedSweeps?[sIdx] = p
                        return p
                    }()
                    var nextPieces: [Stroke] = []
                    nextPieces.reserveCapacity(activePieces.count)
                    for piece in activePieces {
                        guard piece.bounds.intersects(segBox), piece.path.intersects(sweep) else {
                            nextPieces.append(piece)
                            continue
                        }
                        highlightModified = true
                        let remainder = piece.path.subtracting(sweep)
                        if !remainder.isEmpty {
                            for sub in Self.splitDisconnectedPaths(of: remainder) {
                                nextPieces.append(Stroke(path: sub, bounds: sub.boundingBoxOfPath.insetBy(dx: -pad, dy: -pad),
                                                         color: stroke.color, isHighlight: true, selectionAngle: stroke.selectionAngle))
                            }
                        }
                    }
                    activePieces = nextPieces
                    if activePieces.isEmpty { break }
                }
                if highlightModified {
                    modifiedAny = true
                    didEraseInGesture = true
                }
                updated.append(contentsOf: activePieces)
                continue
            }

            let subpaths = Self.flattenPath(stroke.path, maxSegmentLength: maxSeg)
            var strokeWasModified = false
            var replacementPaths: [CGPath] = []

            for pts in subpaths {
                guard pts.count >= 2 else {
                    if let pt = pts.first, segments.contains(where: { start, end in
                        Self.pointToSegmentDistance(pt, segA: start, segB: end) <= radius
                    }) {
                        strokeWasModified = true
                    } else if !pts.isEmpty {
                        replacementPaths.append(Self.polylinePath(for: pts))
                    }
                    continue
                }

                var currentPiece: [CGPoint] = []
                for i in 0..<(pts.count - 1) {
                    let a = pts[i]
                    let b = pts[i + 1]
                    var hit = false
                    for (start, end) in segments {
                        if Self.segmentToSegmentDistance(a, b, start, end) <= radius {
                            hit = true
                            break
                        }
                    }
                    if hit {
                        strokeWasModified = true
                        if currentPiece.count >= 2 {
                            replacementPaths.append(Self.polylinePath(for: currentPiece))
                        }
                        currentPiece.removeAll(keepingCapacity: true)
                    } else {
                        if currentPiece.isEmpty {
                            currentPiece.append(a)
                        }
                        currentPiece.append(b)
                    }
                }
                if currentPiece.count >= 2 {
                    replacementPaths.append(Self.polylinePath(for: currentPiece))
                }
            }

            if strokeWasModified {
                modifiedAny = true
                didEraseInGesture = true
                for path in replacementPaths {
                    let bounds = path.boundingBoxOfPath.insetBy(dx: -pad, dy: -pad)
                    updated.append(Stroke(path: path, bounds: bounds, color: stroke.color, isHighlight: false, selectionAngle: stroke.selectionAngle))
                }
            } else {
                updated.append(stroke)
            }
        }

        if modifiedAny {
            renderView.strokes = updated
        }
    }

    private func commitStrokePath(_ centerline: CGPath) {
        let nib = renderView.activeNib
        let path = nib?.outline(of: centerline) ?? centerline
        guard !path.isEmpty else { return }
        let pad = Self.strokeWidth * 2.0
        let bounds = path.boundingBoxOfPath.insetBy(dx: -pad, dy: -pad)
        renderView.strokes.append(Stroke(path: path, bounds: bounds,
                                         color: renderView.activeStrokeColor, isHighlight: nib != nil))
        recordAppend(start: renderView.strokes.count - 1)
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
        var added = false
        for sample in samples {
            let point = worldPoint(from: sample.preciseLocation(in: self))
            if let last = renderView.activePoints.last {
                let dx = point.x - last.x
                let dy = point.y - last.y
                if dx * dx + dy * dy < 0.04 { continue }
            }
            renderView.activePoints.append(point)
            added = true
        }
        if added {
            renderView.updateActiveStrokeCurve()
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

    private static func splitDisconnectedPaths(of path: CGPath) -> [CGPath] {
        var subpaths: [CGPath] = []
        var samplePoints: [CGPoint] = []
        var current: CGMutablePath?
        var currentSample: CGPoint?

        path.applyWithBlock { elementPtr in
            let element = elementPtr.pointee
            switch element.type {
            case .moveToPoint:
                if let existing = current, !existing.isEmpty {
                    subpaths.append(existing)
                    samplePoints.append(currentSample ?? .zero)
                }
                let next = CGMutablePath()
                let pt = element.points[0]
                next.move(to: pt)
                current = next
                currentSample = pt

            case .addLineToPoint:
                current?.addLine(to: element.points[0])

            case .addQuadCurveToPoint:
                current?.addQuadCurve(to: element.points[1], control: element.points[0])

            case .addCurveToPoint:
                current?.addCurve(to: element.points[2], control1: element.points[0], control2: element.points[1])

            case .closeSubpath:
                current?.closeSubpath()
                if let existing = current, !existing.isEmpty {
                    subpaths.append(existing)
                    samplePoints.append(currentSample ?? .zero)
                }
                current = nil
                currentSample = nil

            @unknown default:
                break
            }
        }
        if let existing = current, !existing.isEmpty {
            subpaths.append(existing)
            samplePoints.append(currentSample ?? .zero)
        }

        guard subpaths.count > 1 else { return subpaths }

        // Keep any enclosed hole subpath grouped with its enclosing outer contour.
        let boxes = subpaths.map(\.boundingBoxOfPath)
        var parent = Array(0..<subpaths.count)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var c = x
            while parent[c] != r {
                let n = parent[c]
                parent[c] = r
                c = n
            }
            return r
        }
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        for i in 0..<subpaths.count {
            for j in (i + 1)..<subpaths.count {
                let iContainsJ = boxes[i].contains(boxes[j]) && subpaths[i].contains(samplePoints[j], using: .evenOdd)
                let jContainsI = boxes[j].contains(boxes[i]) && subpaths[j].contains(samplePoints[i], using: .evenOdd)
                if iContainsJ || jContainsI {
                    unite(i, j)
                }
            }
        }

        var groups: [Int: CGMutablePath] = [:]
        var order: [Int] = []
        for i in 0..<subpaths.count {
            let root = find(i)
            if let combined = groups[root] {
                combined.addPath(subpaths[i])
            } else {
                let combined = CGMutablePath()
                combined.addPath(subpaths[i])
                groups[root] = combined
                order.append(root)
            }
        }
        return order.compactMap { groups[$0] }
    }

    private static func polylinePath(for points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        for pt in points.dropFirst() {
            path.addLine(to: pt)
        }
        return path
    }

    private static func flattenPath(_ path: CGPath, maxSegmentLength: CGFloat) -> [[CGPoint]] {
        var subpaths: [[CGPoint]] = []
        var current: [CGPoint] = []
        var subpathStart: CGPoint?

        func appendSubdividedLine(from a: CGPoint, to b: CGPoint) {
            let d = hypot(b.x - a.x, b.y - a.y)
            let steps = max(1, Int(ceil(d / maxSegmentLength)))
            for s in 1...steps {
                let t = CGFloat(s) / CGFloat(steps)
                current.append(CGPoint(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y)))
            }
        }

        path.applyWithBlock { elementPtr in
            let element = elementPtr.pointee
            switch element.type {
            case .moveToPoint:
                if !current.isEmpty {
                    subpaths.append(current)
                }
                let pt = element.points[0]
                current = [pt]
                subpathStart = pt

            case .addLineToPoint:
                let prev = current.last ?? .zero
                appendSubdividedLine(from: prev, to: element.points[0])

            case .addQuadCurveToPoint:
                let p0 = current.last ?? .zero
                let p1 = element.points[0]
                let p2 = element.points[1]
                let approxLen = hypot(p1.x - p0.x, p1.y - p0.y) + hypot(p2.x - p1.x, p2.y - p1.y)
                let steps = max(4, Int(ceil(approxLen / maxSegmentLength)))
                for s in 1...steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let mt = 1.0 - t
                    let pt = CGPoint(
                        x: mt * mt * p0.x + 2 * mt * t * p1.x + t * t * p2.x,
                        y: mt * mt * p0.y + 2 * mt * t * p1.y + t * t * p2.y
                    )
                    current.append(pt)
                }

            case .addCurveToPoint:
                let p0 = current.last ?? .zero
                let p1 = element.points[0]
                let p2 = element.points[1]
                let p3 = element.points[2]
                let approxLen = hypot(p1.x - p0.x, p1.y - p0.y)
                    + hypot(p2.x - p1.x, p2.y - p1.y)
                    + hypot(p3.x - p2.x, p3.y - p2.y)
                let steps = max(6, Int(ceil(approxLen / maxSegmentLength)))
                for s in 1...steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let mt = 1.0 - t
                    let mt2 = mt * mt
                    let t2 = t * t
                    let pt = CGPoint(
                        x: mt2 * mt * p0.x + 3 * mt2 * t * p1.x + 3 * mt * t2 * p2.x + t2 * t * p3.x,
                        y: mt2 * mt * p0.y + 3 * mt2 * t * p1.y + 3 * mt * t2 * p2.y + t2 * t * p3.y
                    )
                    current.append(pt)
                }

            case .closeSubpath:
                if let start = subpathStart, let prev = current.last {
                    appendSubdividedLine(from: prev, to: start)
                }
                if !current.isEmpty {
                    subpaths.append(current)
                    current = []
                }
                subpathStart = nil

            @unknown default:
                break
            }
        }

        if !current.isEmpty {
            subpaths.append(current)
        }
        return subpaths
    }

    private static func pointToSegmentDistance(_ p: CGPoint, segA a: CGPoint, segB b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 1e-8 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    private static func segmentToSegmentDistance(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> CGFloat {
        if segmentsIntersect(a, b, c, d) { return 0 }
        return min(
            pointToSegmentDistance(a, segA: c, segB: d),
            pointToSegmentDistance(b, segA: c, segB: d),
            pointToSegmentDistance(c, segA: a, segB: b),
            pointToSegmentDistance(d, segA: a, segB: b)
        )
    }

    private static func segmentsIntersect(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func cross(_ o: CGPoint, _ p: CGPoint, _ q: CGPoint) -> CGFloat {
            (p.x - o.x) * (q.y - o.y) - (p.y - o.y) * (q.x - o.x)
        }
        let d1 = cross(c, d, a)
        let d2 = cross(c, d, b)
        let d3 = cross(a, b, c)
        let d4 = cross(a, b, d)
        return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0))
            && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0))
    }
}

extension InfiniteCanvasView.Stroke {
    nonisolated init(from decoder: Decoder) throws {
        var input = try decoder.unkeyedContainer()
        let data = try input.decode(Data.self)
        let result = CGMutablePath()
        try data.withUnsafeBytes { bytes in
            var i = 0
            func number() throws -> Double {
                guard i + 8 <= bytes.count else { throw PayloadError.invalidPath }
                defer { i += 8 }
                let n = bytes.loadUnaligned(fromByteOffset: i, as: Double.self)
                guard n.isFinite else { throw PayloadError.invalidPath }
                return n
            }
            func point() throws -> CGPoint { try CGPoint(x: number(), y: number()) }
            while i < bytes.count {
                guard let verb = Int32(exactly: try number()), let type = CGPathElementType(rawValue: verb)
                else { throw PayloadError.invalidPath }
                switch type {
                case .moveToPoint: result.move(to: try point())
                case .addLineToPoint: result.addLine(to: try point())
                case .addQuadCurveToPoint:
                    let control = try point()
                    result.addQuadCurve(to: try point(), control: control)
                case .addCurveToPoint:
                    let first = try point(), second = try point()
                    result.addCurve(to: try point(), control1: first, control2: second)
                case .closeSubpath: result.closeSubpath()
                @unknown default: throw PayloadError.invalidPath
                }
            }
        }
        let rgba = try input.decode([CGFloat].self)
        let highlight = try input.decode(Bool.self)
        let angle = try input.decode(CGFloat.self)
        guard rgba.count == 4, rgba.allSatisfy(\.isFinite), angle.isFinite else {
            throw PayloadError.invalidPath
        }
        self.init(path: result, bounds: result.boundingBoxOfPath.insetBy(dx: -4, dy: -4),
                  color: UIColor(red: rgba[0], green: rgba[1], blue: rgba[2], alpha: rgba[3]),
                  isHighlight: highlight, selectionAngle: angle)
    }
}
