import SwiftUI
import UniformTypeIdentifiers

@Observable
final class NoteEditorPresentation {
    var systemBarProgress: CGFloat = 0
    var showsPDFImporter = false
    var importProgress: (completed: Int, total: Int)?
    @ObservationIgnored var openDocument: (() -> Void)?
    @ObservationIgnored var createWorkbook: (() -> Void)?
    @ObservationIgnored var importDocument: (() -> Void)?
    fileprivate let surface = CanvasReference()

    var canImportPDF: Bool { !showsPDFImporter && importProgress == nil }

    var canvas: WritingCanvas? { surface.canvas }
}

struct ContentView: View {
    let session: CanvasSession
    @Bindable var presentation: NoteEditorPresentation
    var workbook: WorkbookSession? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("Toolbar Active Tool") private var tool: WritingTool = .pencil
    @AppStorage("Toolbar Ink Color") private var inkColor: InkColor = .adaptive
    @AppStorage("Toolbar Ink Width") private var inkWidth: Double = Double(InkStroke.defaultWidth)
    @AppStorage("Toolbar Highlighter Color") private var highlighterColor: HighlighterColor = .green
    @AppStorage("Toolbar Highlighter Width") private var highlighterWidth: Double = Double(InkStroke.defaultHighlighterWidth)
    @AppStorage("Toolbar Eraser Mode") private var eraserMode: EraserMode = .object
    @AppStorage(SlateApp.showSizeOptionsKey) private var showsSizeOptions = false
    private struct SwipePreview {
        let label: String
        let forward: Bool
        let progress: CGFloat
        var arrival: UUID?

        // Track the drag up to the navigation threshold, then add elastic travel.
        var inset: CGFloat {
            let extra = max(0, progress - 1)
            return 18 - 84 * max(0, 1 - progress) + 88 * extra / (extra + 2)
        }
    }

    @State private var swipePreview: SwipePreview?
    @State private var menuModel = CanvasMenuModel()
    @State private var importErrorMessage: String?
    @AppStorage(SlateApp.showFPSKey) private var showFPSCounter = false

    private static let systemBarHeight: CGFloat = 64

    private var systemBarProgress: CGFloat {
        presentation.systemBarProgress
    }

    private var visibleProgress: CGFloat {
        min(max(systemBarProgress, 0), 1)
    }

    private var showsSystemBar: Bool { systemBarProgress > 0.001 }
    private var surface: CanvasReference { presentation.surface }

    private var canvasEdge: UnevenRoundedRectangle {
        let radius: CGFloat = 30 * visibleProgress
        return UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius)
    }

    var body: some View {
        GeometryReader { geometry in
            editor(topInset: geometry.safeAreaInsets.top)
        }
        .statusBarHidden(true)
        .defersSystemGestures(on: showsSystemBar ? [] : .bottom)
    }

    private func editor(topInset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            Color(uiColor: .secondarySystemBackground).ignoresSafeArea()

            SystemBarControls(
                workbook: workbook,
                menuModel: menuModel,
                surface: surface,
                canOpen: presentation.openDocument != nil,
                canImport: presentation.importDocument != nil && presentation.canImportPDF,
                onOpen: { presentation.openDocument?() },
                onNewWorkbook: presentation.createWorkbook,
                onImport: { presentation.importDocument?() }
            )
            .allowsHitTesting(showsSystemBar && systemBarProgress > 0.5)
            .accessibilityHidden(!showsSystemBar)

            canvas
                .anchorPreference(key: EditorLayoutAnchors.self, value: .bounds) { [.canvas: $0] }
                .padding(.top, (topInset + Self.systemBarHeight) * visibleProgress)
                .ignoresSafeArea(.container)
        }
        .overlayPreferenceValue(EditorLayoutAnchors.self) { anchors in
            GeometryReader { geometry in
                ToolDock(
                    tool: $tool,
                    inkColor: $inkColor,
                    inkWidth: cgFloatBinding($inkWidth, fallback: InkStroke.defaultWidth),
                    highlighterColor: $highlighterColor,
                    highlighterWidth: cgFloatBinding($highlighterWidth, fallback: InkStroke.defaultHighlighterWidth),
                    eraserMode: $eraserMode,
                    showsSizeOptions: showsSizeOptions,
                    session: session,
                    canvasFrame: anchors[.canvas].map { geometry[$0] } ?? CGRect(origin: .zero, size: geometry.size),
                    topBarFrame: anchors[.toolbar].map { geometry[$0] },
                    topBarProgress: visibleProgress,
                    onShowTopBar: { setSystemBarVisible(true) }
                ) { viewport in
                    surface.fitViewport = viewport
                    surface.canvas?.fitViewport = viewport
                }
            }
        }
        .overlay {
            if let preview = swipePreview {
                HStack(spacing: 8) {
                    if !preview.forward { Image(systemName: "chevron.left") }
                    Text(preview.label).monospacedDigit()
                    if preview.forward { Image(systemName: "chevron.right") }
                }
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .padding(.horizontal, 18)
                .frame(height: 44)
                .glassEffect(.regular, in: .capsule)
                .opacity(0.45 + 0.55 * min(1, preview.progress))
                .offset(x: (preview.forward ? -1 : 1) * (reduceMotion ? 18 : preview.inset))
                .frame(maxWidth: .infinity, alignment: preview.forward ? .trailing : .leading)
                .environment(\.layoutDirection, .leftToRight)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(reduceMotion ? .opacity : .offset(x: preview.forward ? 110 : -110).combined(with: .opacity))
                .task(id: preview.arrival) {
                    guard let id = preview.arrival else { return }
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                    guard swipePreview?.arrival == id else { return }
                    withAnimation(.easeOut(duration: 0.18)) { swipePreview = nil }
                }
            }
        }
    }

    private var canvas: some View {
        let answerKeyWorkbook = workbook.flatMap { $0.panel == nil && !$0.isMigrating ? $0 : nil }
        return WritingSurface(
            session: session,
            tool: tool,
            inkColor: inkColor,
            inkWidth: showsSizeOptions ? resolvedWidth(inkWidth, fallback: InkStroke.defaultWidth) : InkStroke.defaultWidth,
            highlighterColor: highlighterColor,
            highlighterWidth: showsSizeOptions
                ? resolvedWidth(highlighterWidth, fallback: InkStroke.defaultHighlighterWidth)
                : InkStroke.defaultHighlighterWidth,
            eraserMode: eraserMode,
            revision: session.revision,
            systemBarProgress: visibleProgress,
            onSystemBarDrag: handleSystemBarDrag,
            onProblemSwipe: handleProblemSwipe,
            onShowAnswerKey: answerKeyWorkbook.map { $0.viewSolution },
            reference: surface,
            menuModel: menuModel,
            workbookFocus: workbook?.focus
        )
        .clipShape(canvasEdge)
        .overlay(alignment: .top) {
            CanvasTopBorder(radius: 30 * visibleProgress)
                .stroke(Color.primary.opacity(0.16 * visibleProgress), lineWidth: 1)
                .frame(height: max(1, 30 * visibleProgress))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityAction(named: Text(showsSystemBar ? "Hide Status Bar" : "Show Status Bar")) {
            setSystemBarVisible(!showsSystemBar)
        }
        .overlay {
            CanvasOverlaysView(menuModel: menuModel, reference: surface)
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
            if let importProgress = presentation.importProgress {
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
            isPresented: $presentation.showsPDFImporter,
            allowedContentTypes: [.pdf],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                startPDFImport(from: url)
            case .failure(let error):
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

    private func setSystemBarVisible(_ isVisible: Bool) {
        animateSystemBar(to: isVisible ? 1 : 0)
    }

    private func animateSystemBar(to progress: CGFloat) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 1)) {
            presentation.systemBarProgress = progress
        }
    }

    private func handleProblemSwipe(_ event: ProblemSwipe) {
        guard let workbook else { return }
        let forward: Bool
        let progress: CGFloat
        switch event {
        case .dragging(let direction, let fraction):
            forward = direction
            progress = fraction
        case .navigate(let direction):
            forward = direction
            progress = 1
        case .cancelled:
            withAnimation(.easeOut(duration: 0.14)) { swipePreview = nil }
            return
        }

        guard let target = workbook.destination(forward: forward) else {
            swipePreview = nil
            return
        }
        let suffix = workbook.partCount(for: target.index) > 1 ? workbook.partLabel(for: target.part) : ""
        var preview = SwipePreview(label: "\(target.index + 1)\(suffix)", forward: forward, progress: progress)
        if case .navigate = event {
            preview.arrival = UUID()
            workbook.open(target.index, part: target.part)
            // Animate the existing Metal surface without changing its viewport or ink coordinates.
            if !reduceMotion, let canvas = surface.canvas {
                let slide = CABasicAnimation(keyPath: "transform.translation.x")
                slide.fromValue = (forward ? 1 : -1) * min(64, canvas.bounds.width * 0.08)
                slide.toValue = 0
                slide.duration = 0.24
                slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
                canvas.layer.add(slide, forKey: "problemArrival")
            }
        }
        if preview.arrival != nil, !reduceMotion {
            withAnimation(.snappy(duration: 0.24)) { swipePreview = preview }
        } else {
            swipePreview = preview
        }
    }

    private func handleSystemBarDrag(progress: CGFloat, phase: SystemBarDragPhase) {
        switch phase {
        case .changed:
            presentation.systemBarProgress = progress
        case .ended:
            setSystemBarVisible(progress > 0.5)
        case .cancelled:
            animateSystemBar(to: progress)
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

    private func startPDFImport(from url: URL) {
        guard presentation.importProgress == nil else { return }
        presentation.importProgress = (0, 0)
        Task {
            defer { presentation.importProgress = nil }
            do {
                let importedDocument = try await PDFImporter.importPDF(at: url) { completed, total in
                    Task { @MainActor in
                        if presentation.importProgress != nil {
                            presentation.importProgress = (completed, total)
                        }
                    }
                }
                let visibleRect = surface.canvas?.visibleWritingWorldRect
                    ?? CGRect(origin: session.viewport.origin, size: CGSize(width: 760 / session.viewport.zoom, height: 900 / session.viewport.zoom))
                if let firstPage = session.importPDFPages(
                    importedDocument,
                    visibleWorldRect: visibleRect
                ) {
                    surface.canvas?.revealImportedPage(firstPage)
                }
            } catch {
                if !(error is CancellationError) {
                    importErrorMessage = error.localizedDescription
                }
            }
        }
    }
}

private struct EditorLayoutAnchors: PreferenceKey {
    enum Region: Hashable { case canvas, toolbar }

    static var defaultValue: [Region: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [Region: Anchor<CGRect>], nextValue: () -> [Region: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct ProblemSelector: View {
    let workbook: WorkbookSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var selection
    @State private var browsing: Int?

    private var primaryInk: Color { Color(uiColor: InkColor.adaptive.uiColor(dark: colorScheme == .dark)) }
    private var selected: Int { browsing ?? workbook.index }

    var body: some View {
        let count = workbook.problems.count
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 6), spacing: 6) {
                    ForEach(0..<count, id: \.self) { index in
                        let hasParts = workbook.partCount(for: index) > 1
                        cell("\(index + 1)", selected: index == selected, dot: hasParts) {
                            if hasParts {
                                withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                                    browsing = index
                                }
                            } else {
                                jump(index)
                            }
                        }
                        .accessibilityLabel(workbook.problems[index].question.title)
                        .accessibilityHint(hasParts ? "Shows parts" : "Opens problem")
                        .popover(isPresented: Binding(
                            get: { browsing == index },
                            set: { if !$0 && browsing == index { browsing = nil } }
                        )) {
                            partSelector(for: index)
                                .presentationCompactAdaptation(.popover)
                        }
                        .id(index)
                    }
                }
            }
            .frame(height: CGFloat(max(1, min(5, (count + 5) / 6))) * 50 - 6)
            .scrollBounceBehavior(.basedOnSize)
            .onAppear { proxy.scrollTo(workbook.index, anchor: .center) }
        }
        .frame(width: 308)
        .padding(14)
    }

    private func partSelector(for index: Int) -> some View {
        let count = workbook.partCount(for: index)
        let columns = min(count, 7)
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 0), count: columns), spacing: 2) {
            ForEach(0..<count, id: \.self) { part in
                let letter = workbook.partLabel(for: part)
                cell(letter, isPart: true, selected: index == workbook.index && part == workbook.part) {
                    jump(index, part: part)
                }
                .accessibilityLabel("Problem \(index + 1), part \(letter)")
            }
        }
        .frame(width: CGFloat(columns) * 44)
        .padding(10)
    }

    private func cell(_ label: String, isPart: Bool = false, selected: Bool, dot: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 18, weight: selected ? .semibold : .regular, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(selected ? primaryInk : Color.primary.opacity(0.8))
                .frame(maxWidth: .infinity, minHeight: 44)
                .overlay(alignment: .bottom) {
                    if dot {
                        Circle()
                            .fill(selected ? primaryInk : Color.secondary.opacity(0.55))
                            .frame(width: 3, height: 3)
                            .padding(.bottom, 6)
                            .accessibilityHidden(true)
                    }
                }
                .background {
                    if selected {
                        Circle()
                            .fill(.clear)
                            .frame(width: 40, height: 40)
                            .glassEffect(.regular.tint(primaryInk.opacity(0.16)).interactive(), in: .circle)
                            .matchedGeometryEffect(id: isPart ? "part" : "problem", in: selection)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func jump(_ index: Int, part: Int? = nil) {
        dismiss()
        workbook.open(index, part: part)
    }
}

private struct SystemBarControls: View {
    let workbook: WorkbookSession?
    let menuModel: CanvasMenuModel
    let surface: CanvasReference
    let canOpen: Bool
    let canImport: Bool
    let onOpen: () -> Void
    let onNewWorkbook: (() -> Void)?
    let onImport: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controlRow.fixedSize(horizontal: true, vertical: false)
            ScrollView(.horizontal) {
                controlRow
            }
            .scrollIndicators(.hidden)
            .frame(height: 44)
        }
        .padding(.top, 14)
    }

    private var controlRow: some View {
        HStack(spacing: 10) {
            control("Open", symbol: "folder", enabled: canOpen, action: onOpen)
            control("New Workbook", symbol: "book.closed", enabled: onNewWorkbook != nil) { onNewWorkbook?() }
            control("Import", symbol: "square.and.arrow.down", enabled: canImport, action: onImport)

            sectionDivider
            Color.clear
                .frame(width: ToolDock.topBarWidth, height: 36)
                .anchorPreference(key: EditorLayoutAnchors.self, value: .bounds) { [.toolbar: $0] }
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            if let workbook {
                sectionDivider
                navigationControls(workbook)
            }

            sectionDivider
            editingControls
        }
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(.primary.opacity(0.12))
            .frame(width: 1, height: 24)
            .accessibilityHidden(true)
    }

    private var editingControls: some View {
        HStack(spacing: 4) {
            control("Cut", symbol: "scissors", enabled: menuModel.canEditSelection) {
                surface.canvas?.cutSelection()
            }
            control("Copy", symbol: "doc.on.doc", enabled: menuModel.canEditSelection) {
                surface.canvas?.copySelection()
            }
            control("Paste", symbol: "doc.on.clipboard", enabled: menuModel.canPaste) {
                surface.canvas?.pasteAtViewportCenter()
            }
            control("Delete", symbol: "trash", enabled: menuModel.canEditSelection) {
                surface.canvas?.deleteSelection()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Editing")
    }

    private func navigationControls(_ workbook: WorkbookSession) -> some View {
        HStack(spacing: 0) {
            navChevron("chevron.left", title: "Previous", enabled: workbook.canGoBack, action: workbook.previous)
            problemMenuLabel(workbook)
            navChevron("chevron.right", title: "Next", enabled: workbook.canGoNext, action: workbook.next)
        }
    }

    private func navChevron(
        _ icon: String,
        title: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: 36, height: 36)
                .contentShape(.rect)
                .opacity(enabled ? 1 : 0.3)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(title)
    }

    @State private var showingProblems = false

    private func problemMenuLabel(_ workbook: WorkbookSession) -> some View {
        let number = workbook.index + 1
        let hasParts = workbook.partCount > 1
        return Button {
            showingProblems = true
        } label: {
            Text("\(number)\(hasParts ? workbook.partLabel : "")")
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.primary)
                .frame(width: 54, height: 36)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hasParts ? Text("Problem \(number), part \(workbook.partLabel)") : Text("Problem \(number)"))
        .popover(isPresented: $showingProblems, arrowEdge: .top) {
            ProblemSelector(workbook: workbook)
                .presentationCompactAdaptation(.popover)
        }
    }

    private func control(_ title: String, symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            icon(symbol, enabled: enabled)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(title)
    }

    private func icon(_ symbol: String, enabled: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(Color.primary)
            .frame(width: 36, height: 36)
            .contentShape(.rect)
            .opacity(enabled ? 1 : 0.3)
    }
}

private struct CanvasTopBorder: Shape {
    var radius: CGFloat = 30

    func path(in rect: CGRect) -> Path {
        let radius = min(max(radius, 0), min(rect.width / 2, rect.height))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addArc(
            center: CGPoint(x: rect.minX + radius, y: rect.minY + radius),
            radius: radius,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - radius, y: rect.minY + radius),
            radius: radius,
            startAngle: .degrees(270),
            endAngle: .degrees(360),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return path
    }
}

private struct CanvasOverlaysView: View {
    let menuModel: CanvasMenuModel
    let reference: CanvasReference

    var body: some View {
        GeometryReader { geometry in
            let safe = geometry.safeAreaInsets
            let bounds = geometry.size

            FloatingAnchoredMenu(
                anchorRect: menuModel.pastePoint.map { CGRect(origin: $0, size: .zero) },
                originPoint: menuModel.pastePoint,
                preferAbove: true,
                initialSize: CGSize(width: 46, height: 46),
                container: bounds,
                safeArea: safe
            ) {
                Button {
                    reference.canvas?.pasteAtLongPress()
                } label: {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 18, weight: .medium))
                        .frame(width: 46, height: 46)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Paste")
            }

            FloatingAnchoredMenu(
                anchorRect: menuModel.selectionBox,
                originPoint: nil,
                preferAbove: false,
                initialSize: CGSize(width: menuModel.hasRecolorableSelection ? 206 : 94, height: 46),
                container: bounds,
                safeArea: safe
            ) {
                LassoSelectionMenu(
                    selectedColor: menuModel.selectionColor,
                    showColorOptions: menuModel.hasRecolorableSelection,
                    onSelectColor: { reference.canvas?.recolorSelection($0) },
                    onCopy: { reference.canvas?.copySelection() },
                    onDelete: { reference.canvas?.deleteSelection() }
                )
            }
        }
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
    let revision: Int
    let systemBarProgress: CGFloat
    let onSystemBarDrag: (CGFloat, SystemBarDragPhase) -> Void
    let onProblemSwipe: (ProblemSwipe) -> Void
    let onShowAnswerKey: (() -> Void)?
    let reference: CanvasReference
    let menuModel: CanvasMenuModel
    let workbookFocus: WorkbookFocus?

    func makeUIView(context: Context) -> WritingCanvas {
        let canvas = WritingCanvas(session: session)
        canvas.tool = tool
        canvas.eraserMode = eraserMode
        canvas.inkColor = inkColor
        canvas.inkWidth = inkWidth
        canvas.highlighterColor = highlighterColor
        canvas.highlighterWidth = highlighterWidth
        canvas.systemBarProgress = systemBarProgress
        canvas.onSystemBarDrag = onSystemBarDrag
        canvas.onProblemSwipe = onProblemSwipe
        canvas.onShowAnswerKey = onShowAnswerKey
        canvas.fitViewport = reference.fitViewport
        canvas.menuModel = menuModel
        canvas.setWorkbookFocus(workbookFocus)
        reference.canvas = canvas
        return canvas
    }

    func updateUIView(_ view: WritingCanvas, context: Context) {
        view.setSession(session)
        view.tool = tool
        view.eraserMode = eraserMode
        view.inkColor = inkColor
        view.inkWidth = inkWidth
        view.highlighterColor = highlighterColor
        view.highlighterWidth = highlighterWidth
        view.systemBarProgress = systemBarProgress
        view.onSystemBarDrag = onSystemBarDrag
        view.onProblemSwipe = onProblemSwipe
        view.onShowAnswerKey = onShowAnswerKey
        view.fitViewport = reference.fitViewport
        view.menuModel = menuModel
        view.setWorkbookFocus(workbookFocus)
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
