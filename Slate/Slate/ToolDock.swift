import SwiftUI

private enum DockPosition: String, CaseIterable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    var isVertical: Bool {
        self == .left || self == .right
    }

    var popoverEdge: Edge {
        switch self {
        case .topLeft, .top, .topRight: .top
        case .bottomLeft, .bottom, .bottomRight: .bottom
        case .left: .leading
        case .right: .trailing
        }
    }

    var toolbarSize: CGSize {
        let longSide = ToolDock.longSide
        let shortSide = ToolDock.shortSide
        return isVertical ? CGSize(width: shortSide, height: longSide) : CGSize(width: longSide, height: shortSide)
    }

    func scaledSize(scale: CGFloat) -> CGSize {
        CGSize(width: toolbarSize.width * scale, height: toolbarSize.height * scale)
    }

    func center(in size: CGSize, scale: CGFloat) -> CGPoint {
        let inset = ToolDock.edgeInset * scale
        let effective = scaledSize(scale: scale)
        let x = min(size.width / 2, effective.width / 2 + inset)
        let y = min(size.height / 2, effective.height / 2 + inset)

        switch self {
        case .topLeft: return CGPoint(x: x, y: y)
        case .top: return CGPoint(x: size.width / 2, y: y)
        case .topRight: return CGPoint(x: size.width - x, y: y)
        case .left: return CGPoint(x: x, y: size.height / 2)
        case .right: return CGPoint(x: size.width - x, y: size.height / 2)
        case .bottomLeft: return CGPoint(x: x, y: size.height - y)
        case .bottom: return CGPoint(x: size.width / 2, y: size.height - y)
        case .bottomRight: return CGPoint(x: size.width - x, y: size.height - y)
        }
    }

    func writingViewport(in frame: CGRect, scale: CGFloat) -> CGRect {
        let origin = center(in: frame.size, scale: scale)
        let clearance = ToolDock.shortSide * scale / 2
        var viewport = frame
        switch self {
        case .topLeft, .top, .topRight:
            viewport = viewport.divided(atDistance: origin.y + clearance, from: .minYEdge).remainder
        case .bottomLeft, .bottom, .bottomRight:
            viewport = viewport.divided(atDistance: frame.height - origin.y + clearance, from: .maxYEdge).remainder
        case .left:
            viewport = viewport.divided(atDistance: origin.x + clearance, from: .minXEdge).remainder
        case .right:
            viewport = viewport.divided(atDistance: frame.width - origin.x + clearance, from: .maxXEdge).remainder
        }
        return viewport
    }
}

struct ToolDock: View {
    private enum ToolPopover: Equatable {
        case picker
        case options
    }

    fileprivate static let longSide: CGFloat = 206
    fileprivate static let shortSide: CGFloat = 60
    fileprivate static let edgeInset: CGFloat = 20
    private static let snap = Animation.easeOut(duration: 0.22)

    @Binding var tool: WritingTool
    @Binding var inkColor: InkColor
    @Binding var inkWidth: CGFloat
    @Binding var highlighterColor: HighlighterColor
    @Binding var highlighterWidth: CGFloat
    @Binding var eraserMode: EraserMode
    @Binding var eraserWidth: CGFloat
    let session: CanvasSession
    let onViewportChange: (CGRect) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var dragSpace
    @AppStorage("Toolbar Dock Position") private var dock: DockPosition = .top
    @State private var activePopover: ToolPopover?
    @State private var hoveredTool: WritingTool?
    @State private var wasPickerOpenAtTouchDown = false
    @State private var pickerButtonFrames: [WritingTool: CGRect] = [:]
    @GestureState(resetTransaction: Transaction(animation: Self.snap)) private var translation: CGSize = .zero

    var body: some View {
        GeometryReader { geometry in
            let toolbarSize = dock.toolbarSize
            let scale = min(1, geometry.size.width / toolbarSize.width, geometry.size.height / toolbarSize.height)
            let origin = dock.center(in: geometry.size, scale: scale)
            let effectiveSize = dock.scaledSize(scale: scale)
            let layout = dock.isVertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
            let viewport = dock.writingViewport(in: geometry.frame(in: .global), scale: scale)

            layout {
                dragHandle(in: geometry.size, scale: scale)
                undoRedoButton("arrow.uturn.backward", title: "Undo", enabled: session.canUndo, action: session.undo)
                undoRedoButton("arrow.uturn.forward", title: "Redo", enabled: session.canRedo, action: session.redo)
                Rectangle()
                    .fill(.primary.opacity(0.12))
                    .frame(width: dock.isVertical ? 27 : 1, height: dock.isVertical ? 1 : 27)
                    .padding(dock.isVertical ? .vertical : .horizontal, 2)
                    .accessibilityHidden(true)
                activeToolButton
            }
            .frame(width: toolbarSize.width, height: toolbarSize.height)
            .background {
                Capsule().fill(.clear).contentShape(.capsule).onTapGesture {}
            }
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
            .scaleEffect(scale)
            .position(
                x: clamped(origin.x + translation.width, half: effectiveSize.width / 2, extent: geometry.size.width),
                y: clamped(origin.y + translation.height, half: effectiveSize.height / 2, extent: geometry.size.height)
            )
            .onChange(of: viewport, initial: true) { _, newViewport in
                onViewportChange(newViewport)
            }
            .onChange(of: translation) { _, newTranslation in
                if newTranslation != .zero, activePopover != nil {
                    activePopover = nil
                    hoveredTool = nil
                }
            }
        }
        .coordinateSpace(.named(dragSpace))
    }

    private func dragHandle(in size: CGSize, scale: CGFloat) -> some View {
        Image(systemName: "ellipsis")
            .rotationEffect(.degrees(dock.isVertical ? 0 : 90))
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
            .accessibilityLabel("Move toolbar")
            .accessibilityAction(named: "Next toolbar position") { moveDock(by: 1) }
            .accessibilityAction(named: "Previous toolbar position") { moveDock(by: -1) }
            .gesture(dragDock(in: size, scale: scale))
    }

    private func dragDock(in size: CGSize, scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(dragSpace))
            .updating($translation) { value, offset, _ in
                offset = value.translation
            }
            .onEnded { value in
                let origin = dock.center(in: size, scale: scale)
                let landing = CGPoint(
                    x: releasePosition(origin.x, value.translation.width, value.predictedEndTranslation.width),
                    y: releasePosition(origin.y, value.translation.height, value.predictedEndTranslation.height)
                )
                let closest = DockPosition.allCases.min { first, second in
                    let firstScale = min(1, size.width / first.toolbarSize.width, size.height / first.toolbarSize.height)
                    let secondScale = min(1, size.width / second.toolbarSize.width, size.height / second.toolbarSize.height)
                    return distance(first.center(in: size, scale: firstScale), landing)
                        < distance(second.center(in: size, scale: secondScale), landing)
                }
                withAnimation(Self.snap) {
                    dock = closest ?? dock
                }
            }
    }

    private func moveDock(by step: Int) {
        let positions = DockPosition.allCases
        let index = positions.firstIndex(of: dock) ?? 0
        withAnimation(Self.snap) {
            dock = positions[(index + positions.count + step) % positions.count]
        }
    }

    private var activeToolButton: some View {
        let isDark = colorScheme == .dark
        let title: String
        let valueDescription: String
        let swatch: Color
        let showSwatch: Bool

        switch tool {
        case .pencil:
            title = "Pencil"
            valueDescription = inkColor.title
            swatch = Color(uiColor: inkColor.uiColor(dark: isDark))
            showSwatch = inkColor != .adaptive
        case .highlighter:
            title = "Highlighter"
            valueDescription = highlighterColor.title
            swatch = Color(uiColor: highlighterColor.swatchColor(dark: isDark))
            showSwatch = true
        case .eraser:
            title = "Eraser"
            valueDescription = eraserMode == .stroke ? "Object Eraser" : "Precision Eraser"
            swatch = .clear
            showSwatch = false
        case .lasso:
            title = "Lasso"
            valueDescription = "Selection"
            swatch = .clear
            showSwatch = false
        }

        let popoverBinding = Binding<Bool>(
            get: { activePopover != nil },
            set: {
                if !$0 {
                    activePopover = nil
                    hoveredTool = nil
                }
            }
        )

        return toolIconView(for: tool, highlighterSwatch: swatch)
            .foregroundStyle(Color(white: 0.12))
            .frame(width: 38, height: 38)
            .background {
                selectionHighlight(dark: isDark)
            }
            .overlay(alignment: .bottomTrailing) {
                if showSwatch {
                    Circle()
                        .fill(swatch)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.75))
                        .frame(width: 8, height: 8)
                        .padding(5)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(.rect)
            .overlay {
                PencilTriggerView(
                    enableForcePress: false,
                    onTouchDown: {
                        wasPickerOpenAtTouchDown = (activePopover == .picker)
                        hoveredTool = nil
                        if activePopover != .picker {
                            activePopover = .picker
                        }
                    },
                    toolForGlobalPoint: { globalPoint in
                        guard activePopover == .picker else { return nil }
                        return hitPickerTool(at: globalPoint)
                    },
                    isGlobalPointOverTool: { globalPoint, choice in
                        guard activePopover == .picker,
                              let rect = pickerButtonFrames[choice] else { return false }
                        return rect.insetBy(dx: -8, dy: -20).contains(globalPoint)
                    },
                    onHoverToolChange: { next in
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.7)) {
                            hoveredTool = next
                        }
                    },
                    onHoverHoldTool: { choice in
                        withAnimation(.snappy(duration: 0.24)) {
                            hoveredTool = nil
                            tool = choice
                            activePopover = .options
                        }
                    },
                    onSlideEnd: { globalPoint, slidOut in
                        let target = hoveredTool ?? (slidOut ? hitPickerTool(at: globalPoint) : nil)
                        hoveredTool = nil
                        if let target {
                            tool = target
                            activePopover = nil
                        } else if slidOut || wasPickerOpenAtTouchDown {
                            activePopover = nil
                        }
                    },
                    onForceOrLongPress: tool == .lasso ? nil : {
                        withAnimation(.snappy(duration: 0.24)) {
                            hoveredTool = nil
                            activePopover = .options
                        }
                    },
                    onCancel: {
                        hoveredTool = nil
                    }
                )
                .frame(width: dock.isVertical ? 60 : 66, height: dock.isVertical ? 66 : 60)
                .offset(x: dock.isVertical ? 0 : 7, y: dock.isVertical ? 7 : 0)
            }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(valueDescription)
        .accessibilityAddTraits([.isButton, .isSelected])
        .accessibilityAction {
            activePopover = (activePopover == .picker) ? nil : .picker
        }
        .accessibilityAction(named: "\(title) options") {
            if tool != .lasso {
                activePopover = .options
            }
        }
        .popover(isPresented: popoverBinding, attachmentAnchor: .rect(.bounds), arrowEdge: dock.popoverEdge) {
            Group {
                switch activePopover {
                case .picker:
                    toolPickerPopover
                case .options, .none:
                    toolOptionsPopover
                }
            }
            .presentationCompactAdaptation(.popover)
        }
    }

    private func hitPickerTool(at globalPoint: CGPoint) -> WritingTool? {
        var bestTool: WritingTool?
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        for (choice, rect) in pickerButtonFrames where !rect.isEmpty {
            let dx = globalPoint.x - rect.midX
            let dy = globalPoint.y - rect.midY
            let distSq = dx * dx + dy * dy
            if distSq < bestDistSq {
                bestDistSq = distSq
                bestTool = choice
            }
        }
        return bestTool
    }

    @ViewBuilder
    private func toolIconView(for toolChoice: WritingTool, highlighterSwatch: Color) -> some View {
        switch toolChoice {
        case .pencil:
            Image(systemName: "pencil")
                .font(.system(size: 19, weight: .medium))
        case .highlighter:
            HighlighterMarkerIcon(tipColor: highlighterSwatch)
        case .eraser:
            Image(systemName: eraserMode == .stroke ? "scribble.variable" : "eraser.fill")
                .font(.system(size: 19, weight: .medium))
        case .lasso:
            Image(systemName: "lasso")
                .font(.system(size: 19, weight: .medium))
        }
    }

    var toolPickerPopover: some View {
        let isDark = colorScheme == .dark
        let activeHighlighterColor = Color(uiColor: highlighterColor.swatchColor(dark: isDark))

        return HStack(spacing: 8) {
            toolModeOptionButton(choice: .pencil, label: "Pencil") {
                Image(systemName: "pencil")
                    .font(.system(size: 18, weight: .medium))
            }
            toolModeOptionButton(choice: .highlighter, label: "Highlighter") {
                HighlighterMarkerIcon(tipColor: activeHighlighterColor)
            }
            toolModeOptionButton(choice: .lasso, label: "Lasso") {
                Image(systemName: "lasso")
                    .font(.system(size: 18, weight: .medium))
            }
            toolModeOptionButton(choice: .eraser, label: "Eraser") {
                Image(systemName: eraserMode == .stroke ? "scribble.variable" : "eraser.fill")
                    .font(.system(size: 18, weight: .medium))
            }
        }
        .padding(10)
        .onDisappear {
            pickerButtonFrames.removeAll()
        }
    }

    @ViewBuilder
    var toolOptionsPopover: some View {
        let isDark = colorScheme == .dark
        let activeInkColor = Color(uiColor: inkColor.uiColor(dark: isDark))
        let activeHighlighterColor = Color(uiColor: highlighterColor.swatchColor(dark: isDark))

        VStack(spacing: 12) {
            switch tool {
            case .pencil:
                thicknessPresetsRow(
                    presets: InkStroke.widthPresets,
                    dotSizes: [6, 10, 16],
                    selectedWidth: $inkWidth,
                    swatch: activeInkColor
                )

                Divider()

                InkColorCircles(
                    selectedColor: inkColor,
                    circleSize: 26,
                    ringSize: 34,
                    hitSize: 38,
                    spacing: 10
                ) { choice in
                    inkColor = choice
                    dismissMenu()
                }

            case .highlighter:
                thicknessPresetsRow(
                    presets: InkStroke.highlighterWidthPresets,
                    dotSizes: [8, 12, 18],
                    selectedWidth: $highlighterWidth,
                    swatch: activeHighlighterColor
                )

                Divider()

                HighlighterColorCircles(
                    selectedColor: highlighterColor,
                    circleSize: 26,
                    ringSize: 34,
                    hitSize: 38,
                    spacing: 10
                ) { choice in
                    highlighterColor = choice
                    dismissMenu()
                }

            case .eraser:
                HStack(spacing: 8) {
                    eraserModeButton(
                        mode: .stroke,
                        icon: "scribble.variable",
                        label: "Object Eraser"
                    )
                    eraserModeButton(
                        mode: .regular,
                        icon: "eraser.fill",
                        label: "Precision Eraser"
                    )
                }

                Divider()
                    .opacity(eraserMode == .regular ? 1 : 0.35)

                thicknessPresetsRow(
                    presets: InkStroke.eraserWidthPresets,
                    dotSizes: [8, 12, 18],
                    selectedWidth: $eraserWidth,
                    swatch: Color.primary.opacity(eraserMode == .regular ? 0.85 : 0.28),
                    showSelection: eraserMode == .regular
                )
                .allowsHitTesting(eraserMode == .regular)

            case .lasso:
                EmptyView()
            }
        }
        .padding(12)
    }

    private func toolModeOptionButton<IconContent: View>(
        choice: WritingTool,
        label: String,
        @ViewBuilder icon: () -> IconContent
    ) -> some View {
        let isHovered = hoveredTool == choice
        let selected = (hoveredTool ?? tool) == choice
        let fillOpacity: CGFloat = isHovered ? 0.22 : (selected ? 0.12 : 0)
        return ZStack {
            icon()
                .foregroundStyle(.primary)
                .frame(width: 38, height: 38)
                .background {
                    if fillOpacity > 0 {
                        Circle().fill(Color.primary.opacity(fillOpacity))
                    }
                }
                .scaleEffect(isHovered ? 1.08 : 1)
                .animation(.spring(response: 0.22, dampingFraction: 0.7), value: isHovered)

            PencilTriggerView(
                onTap: {
                    withAnimation(.snappy(duration: 0.22)) {
                        tool = choice
                        dismissMenu()
                    }
                },
                onForceOrLongPress: choice == .lasso ? nil : {
                    withAnimation(.snappy(duration: 0.24)) {
                        hoveredTool = nil
                        tool = choice
                        activePopover = .options
                    }
                }
            )
        }
        .frame(width: 38, height: 38)
        .contentShape(.circle)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
            pickerButtonFrames[choice] = rect
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            tool = choice
            dismissMenu()
        }
        .accessibilityAction(named: "\(label) options") {
            if choice != .lasso {
                tool = choice
                activePopover = .options
            }
        }
    }

    private func dismissMenu() {
        hoveredTool = nil
        activePopover = nil
    }

    private func eraserModeButton(mode: EraserMode, icon: String, label: String) -> some View {
        selectableIconButton(selected: eraserMode == mode, label: label) {
            withAnimation(.snappy(duration: 0.22)) {
                eraserMode = mode
                dismissMenu()
            }
        } icon: {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
        }
    }

    private func selectableIconButton<IconContent: View>(
        selected: Bool,
        label: String,
        action: @escaping () -> Void,
        @ViewBuilder icon: () -> IconContent
    ) -> some View {
        Button(action: action) {
            icon()
                .foregroundStyle(.primary)
                .frame(width: 38, height: 38)
                .background {
                    if selected {
                        Circle().fill(Color.primary.opacity(0.12))
                    }
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func thicknessPresetsRow(
        presets: [CGFloat],
        dotSizes: [CGFloat],
        selectedWidth: Binding<CGFloat>,
        swatch: Color,
        showSelection: Bool = true
    ) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(presets.enumerated()), id: \.offset) { index, width in
                let selected = showSelection && abs(selectedWidth.wrappedValue - width) < 0.01
                let dotSize = dotSizes[index]
                let sizeLabel = switch index {
                case 0: "Small"
                case 1: "Medium"
                default: "Large"
                }
                Button {
                    selectedWidth.wrappedValue = width
                    dismissMenu()
                } label: {
                    Circle()
                        .fill(swatch)
                        .frame(width: dotSize, height: dotSize)
                        .frame(width: 34, height: 34)
                        .background {
                            if selected {
                                Circle().fill(Color.primary.opacity(0.12))
                            }
                        }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(sizeLabel) thickness")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func undoRedoButton(_ icon: String, title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        let hitWidth: CGFloat = dock.isVertical ? 60 : 46
        let hitHeight: CGFloat = dock.isVertical ? 46 : 60
        return Image(systemName: icon)
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(Color.primary)
            .frame(width: 44, height: 44)
            .opacity(enabled ? 1 : 0.34)
            .overlay {
                Button(action: action) {
                    Color.clear
                        .frame(width: hitWidth, height: hitHeight)
                        .contentShape(.rect)
                }
                .buttonStyle(SnapButtonStyle())
                .disabled(!enabled)
                .allowsHitTesting(enabled)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                if enabled { action() }
            }
    }

    private struct SnapButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
        }
    }

    private func selectionHighlight(dark: Bool) -> some View {
        Circle()
            .fill(Color.white)
            .overlay {
                if !dark {
                    Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                }
            }
            .transaction { $0.animation = nil }
    }

    private func clamped(_ position: CGFloat, half: CGFloat, extent: CGFloat) -> CGFloat {
        let margin = min(half, extent / 2)
        return min(max(position, margin), extent - margin)
    }

    private func releasePosition(_ origin: CGFloat, _ translation: CGFloat, _ predicted: CGFloat) -> CGFloat {
        origin + translation + min(max(predicted - translation, -80), 80)
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }
}

private struct PencilTriggerView: UIViewRepresentable {
    var enableForcePress = true
    var onTouchDown: (() -> Void)? = nil
    var toolForGlobalPoint: ((CGPoint) -> WritingTool?)? = nil
    var isGlobalPointOverTool: ((CGPoint, WritingTool) -> Bool)? = nil
    var onHoverToolChange: ((WritingTool?) -> Void)? = nil
    var onHoverHoldTool: ((WritingTool) -> Void)? = nil
    var onSlideEnd: ((CGPoint, Bool) -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var onForceOrLongPress: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil

    func makeUIView(context: Context) -> PencilPressControl {
        let control = PencilPressControl()
        apply(to: control)
        return control
    }

    func updateUIView(_ view: PencilPressControl, context: Context) {
        apply(to: view)
    }

    private func apply(to view: PencilPressControl) {
        view.enableForcePress = enableForcePress
        view.onTouchDown = onTouchDown
        view.toolForGlobalPoint = toolForGlobalPoint
        view.isGlobalPointOverTool = isGlobalPointOverTool
        view.onHoverToolChange = onHoverToolChange
        view.onHoverHoldTool = onHoverHoldTool
        view.onSlideEnd = onSlideEnd
        view.onTap = onTap
        view.onForceOrLongPress = onForceOrLongPress
        view.onCancel = onCancel
    }
}

final class PencilPressControl: UIView {
    var enableForcePress = true
    var onTouchDown: (() -> Void)?
    var toolForGlobalPoint: ((CGPoint) -> WritingTool?)?
    var isGlobalPointOverTool: ((CGPoint, WritingTool) -> Bool)?
    var onHoverToolChange: ((WritingTool?) -> Void)?
    var onHoverHoldTool: ((WritingTool) -> Void)?
    var onSlideEnd: ((CGPoint, Bool) -> Void)?
    var onTap: (() -> Void)?
    var onForceOrLongPress: (() -> Void)?
    var onCancel: (() -> Void)?

    private var touchStart: CGPoint?
    private var didTriggerOptions = false
    private var didSlideOut = false
    private var currentHoverTool: WritingTool?
    private var holdTask: Task<Void, Never>?
    private var hoverHoldTask: Task<Void, Never>?
    private let feedback = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        let fraction = touch.maximumPossibleForce > 0 ? touch.force / touch.maximumPossibleForce : 0
        beginPress(at: touch.location(in: self), forceFraction: fraction)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        let fraction = touch.maximumPossibleForce > 0 ? touch.force / touch.maximumPossibleForce : 0
        movePress(at: touch.location(in: self), forceFraction: fraction)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        endPress(at: touches.first?.location(in: self) ?? touchStart ?? .zero)
    }

    func beginPress(at local: CGPoint, forceFraction: CGFloat = 0) {
        touchStart = local
        didTriggerOptions = false
        didSlideOut = false
        currentHoverTool = nil
        holdTask?.cancel()
        holdTask = nil
        cancelHoverHold()
        feedback.prepare()
        onTouchDown?()

        if onForceOrLongPress != nil {
            holdTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(380))
                guard let self,
                      !Task.isCancelled,
                      self.touchStart != nil,
                      !self.didTriggerOptions,
                      !self.didSlideOut else { return }
                self.triggerOptions()
            }
            if enableForcePress, forceFraction >= 0.65 {
                triggerOptions()
            }
        }
    }

    func movePress(at local: CGPoint, forceFraction: CGFloat = 0) {
        guard let start = touchStart, !didTriggerOptions else { return }
        if !didSlideOut {
            let movedDistance = hypot(local.x - start.x, local.y - start.y)
            if movedDistance > 12 || !bounds.insetBy(dx: -4, dy: -4).contains(local) {
                didSlideOut = true
                holdTask?.cancel()
                holdTask = nil
            }
        }
        if enableForcePress, !didSlideOut, forceFraction >= 0.65 {
            triggerOptions()
            return
        }
        if didSlideOut, let toolForGlobalPoint {
            let global = convert(local, to: nil)
            let nextHover = toolForGlobalPoint(global)
            let overToolButton = nextHover.map { isGlobalPointOverTool?(global, $0) ?? true } ?? false
            if nextHover != currentHoverTool {
                currentHoverTool = nextHover
                cancelHoverHold()
                onHoverToolChange?(nextHover)
                if let hovered = nextHover, hovered != .lasso, overToolButton {
                    scheduleHoverHold(for: hovered)
                }
            } else if !overToolButton {
                cancelHoverHold()
            } else if let hovered = nextHover, hovered != .lasso, hoverHoldTask == nil {
                scheduleHoverHold(for: hovered)
            }
        }
    }

    private func scheduleHoverHold(for hovered: WritingTool) {
        guard onHoverHoldTool != nil else { return }
        hoverHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(420))
            guard let self,
                  !Task.isCancelled,
                  self.touchStart != nil,
                  !self.didTriggerOptions,
                  self.currentHoverTool == hovered else { return }
            self.hoverHoldTask = nil
            self.holdTask?.cancel()
            self.holdTask = nil
            self.didTriggerOptions = true
            self.currentHoverTool = nil
            self.feedback.impactOccurred()
            self.onHoverHoldTool?(hovered)
        }
    }

    func endPress(at end: CGPoint) {
        holdTask?.cancel()
        holdTask = nil
        cancelHoverHold()
        currentHoverTool = nil
        let wasTriggered = didTriggerOptions
        let slidOut = didSlideOut
        let start = touchStart
        touchStart = nil
        didTriggerOptions = false
        didSlideOut = false

        guard !wasTriggered else { return }
        if let onSlideEnd {
            onSlideEnd(convert(end, to: nil), slidOut)
        } else if !slidOut,
                  let start,
                  bounds.insetBy(dx: -8, dy: -8).contains(end),
                  hypot(end.x - start.x, end.y - start.y) < 16 {
            onTap?()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        holdTask?.cancel()
        holdTask = nil
        cancelHoverHold()
        currentHoverTool = nil
        let wasTriggered = didTriggerOptions
        touchStart = nil
        didTriggerOptions = false
        didSlideOut = false
        if !wasTriggered {
            onCancel?()
        }
    }

    private func cancelHoverHold() {
        hoverHoldTask?.cancel()
        hoverHoldTask = nil
    }

    private func triggerOptions() {
        guard let onForceOrLongPress else { return }
        holdTask?.cancel()
        holdTask = nil
        cancelHoverHold()
        currentHoverTool = nil
        didTriggerOptions = true
        feedback.impactOccurred()
        onForceOrLongPress()
    }
}

private struct HighlighterMarkerIcon: View {
    let tipColor: Color

    var body: some View {
        ZStack {
            HighlighterTipFillShape()
                .fill(tipColor)
            HighlighterOutlineShape()
                .stroke(style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 19, height: 19)
        .accessibilityHidden(true)
    }
}

private struct HighlighterTipFillShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 10.1 * s, y: rect.minY + 3.7 * s))
        p.addLine(to: CGPoint(x: rect.minX + 14.0 * s, y: rect.minY + 2.4 * s))
        p.addLine(to: CGPoint(x: rect.minX + 14.4 * s, y: rect.minY + 6.5 * s))
        p.addLine(to: CGPoint(x: rect.minX + 9.6 * s, y: rect.minY + 6.5 * s))
        p.closeSubpath()
        return p
    }
}

private struct HighlighterOutlineShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * s, y: rect.minY + y * s)
        }
        var p = Path()
        p.move(to: pt(9.3, 8.8))
        p.addLine(to: pt(10.0, 3.6))
        p.addLine(to: pt(14.0, 2.3))
        p.addLine(to: pt(14.7, 8.8))

        p.move(to: pt(6.2, 13.8))
        p.addLine(to: pt(8.4, 8.8))
        p.addLine(to: pt(15.6, 8.8))
        p.addLine(to: pt(17.8, 13.8))

        p.move(to: pt(5.4, 20.8))
        p.addLine(to: pt(5.4, 15.2))
        p.addQuadCurve(to: pt(6.8, 13.8), control: pt(5.4, 13.8))
        p.addLine(to: pt(17.2, 13.8))
        p.addQuadCurve(to: pt(18.6, 15.2), control: pt(18.6, 13.8))
        p.addLine(to: pt(18.6, 20.8))
        return p
    }
}
