import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    let session: CanvasSession
    let openFiles: () -> Void
    @AppStorage("Toolbar Active Tool") private var tool: WritingTool = .pencil
    @AppStorage("Toolbar Ink Color") private var inkColor: InkColor = .adaptive
    @AppStorage("Toolbar Ink Width") private var inkWidth: Double = Double(InkStroke.defaultWidth)
    @AppStorage("Toolbar Highlighter Color") private var highlighterColor: HighlighterColor = .green
    @AppStorage("Toolbar Highlighter Width") private var highlighterWidth: Double = Double(InkStroke.defaultHighlighterWidth)
    @AppStorage("Toolbar Eraser Mode") private var eraserMode: EraserMode = .stroke
    @AppStorage("Toolbar Eraser Width") private var eraserWidth: Double = Double(InkStroke.defaultEraserWidth)
    @State private var surface = CanvasReference()
    @State private var menuModel = CanvasMenuModel()
    @State private var showPDFImporter = false
    @State private var pendingImportWorldPoint: CGPoint?
    @State private var importProgress: (completed: Int, total: Int)?
    @State private var importErrorMessage: String?
    @AppStorage(SlateApp.showFPSKey) private var showFPSCounter = false

    var body: some View {
        WritingSurface(
            session: session,
            tool: tool,
            inkColor: inkColor,
            inkWidth: resolvedWidth(inkWidth, fallback: InkStroke.defaultWidth),
            highlighterColor: highlighterColor,
            highlighterWidth: resolvedWidth(highlighterWidth, fallback: InkStroke.defaultHighlighterWidth),
            eraserMode: eraserMode,
            eraserWidth: resolvedWidth(eraserWidth, fallback: InkStroke.defaultEraserWidth),
            revision: session.revision,
            openFiles: openFiles,
            reference: surface,
            menuModel: menuModel
        )
        .ignoresSafeArea()
        .statusBarHidden(true)
        .overlay {
            CanvasOverlaysView(
                menuModel: menuModel,
                reference: surface,
                isImportingPDF: importProgress != nil,
                canFit: !session.inkBounds.isNull,
                onImportPDF: {
                    let screenAnchor = menuModel.pastePoint
                    pendingImportWorldPoint = screenAnchor.flatMap { surface.canvas?.worldPoint(at: $0) }
                    menuModel.pastePoint = nil
                    showPDFImporter = true
                }
            )
        }
        .overlay {
            ToolDock(
                tool: $tool,
                inkColor: $inkColor,
                inkWidth: cgFloatBinding($inkWidth, fallback: InkStroke.defaultWidth),
                highlighterColor: $highlighterColor,
                highlighterWidth: cgFloatBinding($highlighterWidth, fallback: InkStroke.defaultHighlighterWidth),
                eraserMode: $eraserMode,
                eraserWidth: cgFloatBinding($eraserWidth, fallback: InkStroke.defaultEraserWidth),
                session: session
            ) { viewport in
                surface.fitViewport = viewport
                surface.canvas?.fitViewport = viewport
            }
        }
        .overlay(alignment: .topLeading) {
            if showFPSCounter {
                FPSOverlayBadge()
                    .padding(.top, 16)
                    .padding(.leading, 16)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if let importProgress {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(importProgress.total > 1
                         ? "Importing PDF (\(importProgress.completed)/\(importProgress.total))…"
                         : "Importing PDF…")
                        .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 24)
            }
        }
        .fileImporter(
            isPresented: $showPDFImporter,
            allowedContentTypes: [.pdf],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                let importAnchor = pendingImportWorldPoint
                pendingImportWorldPoint = nil
                guard let url = urls.first else { return }
                startPDFImport(from: url, anchorWorldPoint: importAnchor)
            case .failure(let error):
                pendingImportWorldPoint = nil
                importErrorMessage = error.localizedDescription
            }
        }
        .alert("PDF Couldn’t Be Imported", isPresented: Binding(
            get: { importErrorMessage != nil },
            set: { if !$0 { importErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importErrorMessage ?? "")
        }
    }

    private func resolvedWidth(_ raw: Double, fallback: CGFloat) -> CGFloat {
        (raw.isFinite && raw > 0) ? CGFloat(raw) : fallback
    }

    private func cgFloatBinding(_ storage: Binding<Double>, fallback: CGFloat) -> Binding<CGFloat> {
        Binding(
            get: { resolvedWidth(storage.wrappedValue, fallback: fallback) },
            set: { storage.wrappedValue = Double($0) }
        )
    }

    private func startPDFImport(from url: URL, anchorWorldPoint: CGPoint?) {
        guard importProgress == nil else { return }
        importProgress = (0, 0)
        Task {
            do {
                let importedDocument = try await PDFImporter.importPDF(at: url) { completed, total in
                    Task { @MainActor in
                        if importProgress != nil {
                            importProgress = (completed, total)
                        }
                    }
                }
                importProgress = nil
                let visibleRect = surface.canvas?.visibleWritingWorldRect
                    ?? CGRect(origin: session.viewport.origin, size: CGSize(width: 760 / session.viewport.zoom, height: 900 / session.viewport.zoom))
                if let firstPage = session.importPDFPages(
                    importedDocument,
                    visibleWorldRect: visibleRect,
                    anchorWorldPoint: anchorWorldPoint
                ) {
                    surface.canvas?.revealImportedPage(firstPage)
                }
            } catch {
                importProgress = nil
                if !(error is CancellationError) {
                    importErrorMessage = error.localizedDescription
                }
            }
        }
    }
}

private struct CanvasOverlaysView: View {
    let menuModel: CanvasMenuModel
    let reference: CanvasReference
    let isImportingPDF: Bool
    let canFit: Bool
    let onImportPDF: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let safe = geometry.safeAreaInsets
            let bounds = geometry.size

            FloatingAnchoredMenu(
                anchorRect: menuModel.selectionBox,
                originPoint: nil,
                preferAbove: false,
                initialSize: CGSize(width: menuModel.hasRecolorableSelection ? 244 : 132, height: 46),
                container: bounds,
                safeArea: safe
            ) {
                LassoSelectionMenu(
                    selectedColor: menuModel.selectionColor,
                    showColorOptions: menuModel.hasRecolorableSelection,
                    onSelectColor: { reference.canvas?.recolorSelection($0) },
                    onCopy: { reference.canvas?.copySelection() },
                    onRotate: { reference.canvas?.rotateSelection() },
                    onDelete: { reference.canvas?.deleteSelection() }
                )
            }

            FloatingAnchoredMenu(
                anchorRect: menuModel.pastePoint.map { CGRect(x: $0.x - 1, y: $0.y - 12, width: 2, height: 24) },
                originPoint: menuModel.pastePoint,
                preferAbove: true,
                initialSize: CGSize(width: 128, height: 44),
                container: bounds,
                safeArea: safe
            ) {
                LongPressMenu(
                    canPaste: HandwritingClipboard.shared.hasInk,
                    isImportingPDF: isImportingPDF,
                    canFit: canFit,
                    onPaste: { reference.canvas?.pasteSelection() },
                    onImportPDF: onImportPDF,
                    onFitToInk: { reference.canvas?.fitToInk() }
                )
            }
        }
        .ignoresSafeArea()
    }
}

private struct OriginPopTransition: Transition {
    let offset: CGSize

    func body(content: Content, phase: TransitionPhase) -> some View {
        let isIdentity = phase.isIdentity
        content
            .scaleEffect(isIdentity ? 1 : 0.25)
            .opacity(isIdentity ? 1 : 0)
            .offset(isIdentity ? .zero : offset)
    }
}

private struct FloatingAnchoredMenu<Content: View>: View {
    let anchorRect: CGRect?
    let originPoint: CGPoint?
    let preferAbove: Bool
    let initialSize: CGSize
    let container: CGSize
    let safeArea: EdgeInsets
    @ViewBuilder let content: Content

    @State private var contentSize: CGSize?
    @State private var lastAnchorRect: CGRect = .zero
    @State private var lastOriginPoint: CGPoint?

    var body: some View {
        let isVisible = anchorRect != nil
        let effectiveAnchor = anchorRect ?? lastAnchorRect
        let placement = placement(for: effectiveAnchor)
        let center = placement.center
        let popOffset: CGSize = if let effectiveOrigin = originPoint ?? lastOriginPoint {
            CGSize(width: effectiveOrigin.x - center.x, height: effectiveOrigin.y - center.y)
        } else {
            CGSize(width: 0, height: placement.isBelow ? -18 : 18)
        }

        ZStack {
            if isVisible {
                content
                    .onGeometryChange(for: CGSize.self) { proxy in
                        proxy.size
                    } action: { newSize in
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            contentSize = newSize
                        }
                    }
                    .transition(OriginPopTransition(offset: popOffset))
            }
        }
        .animation(.spring(duration: 0.26, bounce: 0.26), value: isVisible)
        .position(center)
        .allowsHitTesting(isVisible)
        .onChange(of: anchorRect) { _, newValue in
            if let newValue { lastAnchorRect = newValue }
        }
        .onChange(of: originPoint) { _, newValue in
            if let newValue { lastOriginPoint = newValue }
        }
    }

    private func placement(for rect: CGRect) -> (center: CGPoint, isBelow: Bool) {
        let size = contentSize ?? initialSize
        let margin: CGFloat = 12
        let halfW = size.width / 2
        let halfH = size.height / 2
        let minX = safeArea.leading + margin + halfW
        let maxX = max(minX, container.width - safeArea.trailing - margin - halfW)
        let centerX = min(max(rect.midX, minX), maxX)

        let minY = safeArea.top + margin + halfH
        let maxY = max(minY, container.height - safeArea.bottom - margin - halfH)
        let aboveY = rect.minY - margin - halfH
        let belowY = rect.maxY + margin + halfH
        let isBelow = preferAbove ? (aboveY < minY) : (belowY <= maxY)
        let centerY = min(max(isBelow ? belowY : aboveY, minY), maxY)
        return (CGPoint(x: centerX, y: centerY), isBelow)
    }
}

private final class CanvasReference {
    weak var canvas: WritingCanvas?
    var fitViewport: CGRect?
}

private struct WritingSurface: UIViewRepresentable {
    let session: CanvasSession
    let tool: WritingTool
    let inkColor: InkColor
    let inkWidth: CGFloat
    let highlighterColor: HighlighterColor
    let highlighterWidth: CGFloat
    let eraserMode: EraserMode
    let eraserWidth: CGFloat
    let revision: Int
    let openFiles: () -> Void
    let reference: CanvasReference
    let menuModel: CanvasMenuModel

    func makeUIView(context: Context) -> WritingCanvas {
        let canvas = WritingCanvas(session: session)
        canvas.tool = tool
        canvas.inkColor = inkColor
        canvas.inkWidth = inkWidth
        canvas.highlighterColor = highlighterColor
        canvas.highlighterWidth = highlighterWidth
        canvas.eraserMode = eraserMode
        canvas.eraserWidth = eraserWidth
        canvas.onOpenFiles = openFiles
        canvas.fitViewport = reference.fitViewport
        canvas.menuModel = menuModel
        reference.canvas = canvas
        return canvas
    }

    func updateUIView(_ view: WritingCanvas, context: Context) {
        view.tool = tool
        view.inkColor = inkColor
        view.inkWidth = inkWidth
        view.highlighterColor = highlighterColor
        view.highlighterWidth = highlighterWidth
        view.eraserMode = eraserMode
        view.eraserWidth = eraserWidth
        view.onOpenFiles = openFiles
        view.fitViewport = reference.fitViewport
        view.menuModel = menuModel
        view.refreshDrawing(revision: revision)
    }
}

private struct FPSOverlayBadge: View {
    @State private var monitor = FPSMonitor()

    private var statusColor: Color {
        if monitor.fps >= 55 { return .green }
        if monitor.fps >= 40 { return .yellow }
        return .red
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(monitor.fps > 0 ? "\(monitor.fps) FPS" : "— FPS")
                .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
        .onAppear {
            monitor.setActive(true)
        }
        .onDisappear {
            monitor.setActive(false)
        }
    }
}

@Observable
private final class FPSMonitor {
    private(set) var fps: Int = 0
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var lastTimestamp: CFTimeInterval = 0
    @ObservationIgnored private var windowStart: CFTimeInterval = 0
    @ObservationIgnored private var frameCount: Int = 0

    func setActive(_ active: Bool) {
        if active {
            guard displayLink == nil else { return }
            lastTimestamp = 0
            windowStart = 0
            frameCount = 0
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            displayLink = link
            link.add(to: .main, forMode: .common)
        } else {
            displayLink?.invalidate()
            displayLink = nil
            fps = 0
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        guard lastTimestamp > 0 else {
            lastTimestamp = now
            windowStart = now
            return
        }
        lastTimestamp = now
        frameCount += 1
        let elapsed = now - windowStart
        if elapsed >= 0.25 {
            fps = Int((Double(frameCount) / elapsed).rounded())
            windowStart = now
            frameCount = 0
        }
    }
}
