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

    func writingViewport(in frame: CGRect, scale: CGFloat, clearanceFraction: CGFloat) -> CGRect {
        let origin = center(in: frame.size, scale: scale)
        let clearance = ToolDock.shortSide * scale / 2
        var viewport = frame
        switch self {
        case .topLeft, .top, .topRight:
            viewport = viewport.divided(atDistance: (origin.y + clearance) * clearanceFraction, from: .minYEdge).remainder
        case .bottomLeft, .bottom, .bottomRight:
            viewport = viewport.divided(atDistance: (frame.height - origin.y + clearance) * clearanceFraction, from: .maxYEdge).remainder
        case .left:
            viewport = viewport.divided(atDistance: (origin.x + clearance) * clearanceFraction, from: .minXEdge).remainder
        case .right:
            viewport = viewport.divided(atDistance: (frame.width - origin.x + clearance) * clearanceFraction, from: .maxXEdge).remainder
        }
        return viewport
    }
}

private struct RotatedToolbarCapsule: Shape {
    var size: CGSize
    var rotation: Angle

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, Double> {
        get { AnimatablePair(AnimatablePair(size.width, size.height), rotation.radians) }
        set {
            size = CGSize(width: newValue.first.first, height: newValue.first.second)
            rotation = .radians(newValue.second)
        }
    }

    func path(in rect: CGRect) -> Path {
        let capsule = Capsule().path(in: CGRect(
            x: -size.width / 2, y: -size.height / 2,
            width: size.width, height: size.height
        ))
        let transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .rotated(by: rotation.radians)
        return capsule.applying(transform)
    }
}

struct ToolDock: View {
    private enum ToolOption: Hashable {
        case pencilWidth(CGFloat)
        case highlighterWidth(CGFloat)
        case pencilColor(InkColor)
        case highlighterColor(HighlighterColor)
        case eraserMode(EraserMode)

        var isSize: Bool {
            switch self {
            case .pencilWidth, .highlighterWidth: true
            case .pencilColor, .highlighterColor, .eraserMode: false
            }
        }

        var tool: WritingTool {
            switch self {
            case .pencilWidth, .pencilColor: .pencil
            case .highlighterWidth, .highlighterColor: .highlighter
            case .eraserMode: .eraser
            }
        }
    }

    fileprivate static let longSide: CGFloat = 199
    fileprivate static let shortSide: CGFloat = 60
    fileprivate static let edgeInset: CGFloat = 20
    private static let topBarButtonSide: CGFloat = 36
    private static let buttonSpacing: CGFloat = 2
    private var snap: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.44, bounce: 0.22)
    }

    static let topBarWidth = 3 * topBarButtonSide + 2 * buttonSpacing

    @Binding var tool: WritingTool
    @Binding var inkColor: InkColor
    @Binding var inkWidth: CGFloat
    @Binding var highlighterColor: HighlighterColor
    @Binding var highlighterWidth: CGFloat
    @Binding var eraserMode: EraserMode
    let showsSizeOptions: Bool
    let session: CanvasSession
    let canvasFrame: CGRect
    let topBarFrame: CGRect?
    let topBarProgress: CGFloat
    let onShowTopBar: () -> Void
    let onViewportChange: (CGRect) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var dragSpace
    @AppStorage("Toolbar Dock Position") private var dock: DockPosition = .top
    @State private var isPickerOpen = false
    @State private var optionsTool: WritingTool?
    @State private var hoveredTool: WritingTool?
    @State private var hoveredOption: ToolOption?
    @State private var optionTargets = ToolMenuTargets<ToolOption>()
    @State private var wasPickerOpenAtTouchDown = false
    @State private var pickerTargets = ToolMenuTargets<WritingTool>()
    @GestureState private var dragging = false
    @State private var dragCenter: CGPoint?

    private var dockingProgress: CGFloat { topBarFrame == nil ? 0 : topBarProgress }
    private var floatingFraction: CGFloat { 1 - dockingProgress }
    private var toolbarRotation: Angle { .degrees(dock.isVertical ? 90 * floatingFraction : 0) }
    private var popoverEdge: Edge { dockingProgress > 0.5 ? .top : dock.popoverEdge }

    private func dockingSize(from floating: CGFloat, to docked: CGFloat) -> CGFloat {
        floating + (docked - floating) * dockingProgress
    }

    var body: some View {
        GeometryReader { geometry in
            let size = canvasFrame.size
            let toolbarSize = CGSize(
                width: dockingSize(from: Self.longSide, to: Self.topBarWidth),
                height: dockingSize(from: Self.shortSide, to: Self.topBarButtonSide)
            )
            let scale = scale(for: dock, in: size)
            let origin = dock.center(in: size, scale: scale)
            let globalOrigin = geometry.frame(in: .global).origin
            let globalCanvas = canvasFrame.offsetBy(dx: globalOrigin.x, dy: globalOrigin.y)
            let viewport = dock.writingViewport(in: globalCanvas, scale: scale, clearanceFraction: floatingFraction)
            let dockPosition = dragCenter ?? origin
            let floatingCenter = CGPoint(x: dockPosition.x + canvasFrame.minX, y: dockPosition.y + canvasFrame.minY)
            let toolbarPosition = topBarFrame.map { frame in
                CGPoint(x: floatingCenter.x + (frame.midX - floatingCenter.x) * dockingProgress,
                        y: floatingCenter.y + (frame.midY - floatingCenter.y) * dockingProgress)
            } ?? floatingCenter

            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    dragHandle(in: size, scale: scale)
                        .frame(width: 44 * floatingFraction)
                        .padding(.trailing, Self.buttonSpacing * floatingFraction)
                        .opacity(floatingFraction)
                        .allowsHitTesting(dockingProgress == 0)
                        .accessibilityHidden(dockingProgress > 0)
                    undoRedoButton("arrow.uturn.backward", title: "Undo", enabled: session.canUndo, action: session.undo)
                        .padding(.trailing, Self.buttonSpacing)
                    undoRedoButton("arrow.uturn.forward", title: "Redo", enabled: session.canRedo, action: session.redo)
                        .padding(.trailing, Self.buttonSpacing)
                    activeToolButton
                }
                .frame(width: toolbarSize.width, height: toolbarSize.height)
                .background {
                    if dockingProgress == 0 {
                        Capsule().fill(.clear).contentShape(.capsule).onTapGesture {}
                    }
                }
                .rotationEffect(toolbarRotation)
                .background { toolbarGlass(size: toolbarSize) }
                .scaleEffect(dockingSize(from: scale, to: 1))
                .scaleEffect(dragCenter != nil && !reduceMotion ? 1.045 : 1)
                .animation(dragCenter == nil ? snap : .spring(duration: 0.24, bounce: 0.14), value: dragCenter != nil)
                .offset(x: toolbarPosition.x - toolbarSize.width / 2,
                        y: toolbarPosition.y - toolbarSize.height / 2)
                .onChange(of: viewport, initial: true) { _, newViewport in
                    onViewportChange(newViewport)
                }
                .onChange(of: dragging) { _, active in
                    // Cancellation skips onEnded. Always return to the saved dock.
                    if !active, dragCenter != nil {
                        withAnimation(snap) { dragCenter = nil }
                    }
                }
                .onChange(of: dockingProgress == 0) { _, _ in dismissMenu() }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .coordinateSpace(.named(dragSpace))
    }

    private func scale(for position: DockPosition, in size: CGSize) -> CGFloat {
        let toolbar = position.toolbarSize
        return min(1, size.width / toolbar.width, size.height / toolbar.height)
    }

    private func toolbarGlass(size: CGSize) -> some View {
        let shape = RotatedToolbarCapsule(size: size, rotation: toolbarRotation)
        // Give the path room to rotate while the toolbar settles.
        return Color.clear
            .frame(width: Self.longSide, height: Self.longSide)
            .glassEffect(.regular.interactive(), in: shape)
            .opacity(floatingFraction)
            .allowsHitTesting(false)
    }

    private func dragHandle(in size: CGSize, scale: CGFloat) -> some View {
        Image(systemName: "ellipsis")
            .rotationEffect(.degrees(90))
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
            .accessibilityLabel("Show Top Bar")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onShowTopBar() }
            .accessibilityAction(named: "Next toolbar position") { moveDock(by: 1) }
            .accessibilityAction(named: "Previous toolbar position") { moveDock(by: -1) }
            .gesture(
                dragDock(in: size, scale: scale)
                    .exclusively(before: TapGesture().onEnded { onShowTopBar() })
            )
    }

    private func dragDock(in size: CGSize, scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(dragSpace))
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                if dragCenter == nil, isPickerOpen { dismissMenu() }
                let origin = dock.center(in: size, scale: scale)
                let bounds = dock.scaledSize(scale: scale)
                // Track the finger directly. SwiftUI carries the measured velocity
                // of the offset into the spring when the gesture ends.
                var transaction = Transaction(animation: nil)
                transaction.isContinuous = true
                transaction.tracksVelocity = !reduceMotion
                withTransaction(transaction) {
                    dragCenter = CGPoint(
                        x: constrained(origin.x + value.translation.width, half: bounds.width / 2, extent: size.width),
                        y: constrained(origin.y + value.translation.height, half: bounds.height / 2, extent: size.height)
                    )
                }
            }
            .onEnded { value in
                guard let center = dragCenter else { return }
                // Limit the throw by distance, preserving diagonal flick direction.
                let velocity = value.velocity
                let speed = hypot(velocity.width, velocity.height)
                let horizon = min(0.14, min(size.width, size.height) * 0.23 / max(speed, 1))
                let landing = CGPoint(x: center.x + velocity.width * horizon,
                                      y: center.y + velocity.height * horizon)
                let closest = DockPosition.allCases.min { first, second in
                    let firstScale = self.scale(for: first, in: size)
                    let secondScale = self.scale(for: second, in: size)
                    return distance(first.center(in: size, scale: firstScale), landing)
                        < distance(second.center(in: size, scale: secondScale), landing)
                }
                withAnimation(snap) {
                    dragCenter = nil
                    dock = closest ?? dock
                }
            }
    }

    private func moveDock(by step: Int) {
        let positions = DockPosition.allCases
        let index = positions.firstIndex(of: dock) ?? 0
        withAnimation(snap) {
            dock = positions[(index + positions.count + step) % positions.count]
        }
    }

    private var activeToolButton: some View {
        let isDark = colorScheme == .dark
        let title: String
        let valueDescription: String
        let swatch: Color?

        switch tool {
        case .pencil:
            title = "Pencil"
            valueDescription = inkColor.title
            swatch = isDark && inkColor == .adaptive ? nil : Color(uiColor: inkColor.uiColor(dark: isDark))
        case .highlighter:
            title = "Highlighter"
            valueDescription = highlighterColor.title
            swatch = Color(uiColor: highlighterColor.swatchColor(dark: isDark))
        case .eraser:
            title = "Eraser"
            valueDescription = eraserMode.title
            swatch = nil
        }

        let iconSide = dockingSize(from: 38, to: Self.topBarButtonSide)
        let buttonSide = dockingSize(from: 44, to: Self.topBarButtonSide)
        return toolIconView(for: tool)
            .foregroundStyle(Color.primary)
            .frame(width: iconSide, height: iconSide)
            .overlay(alignment: .bottomTrailing) {
                if let swatch {
                    Circle()
                        .fill(swatch)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.75))
                        .frame(width: 8, height: 8)
                        .padding(5)
                }
            }
            .frame(width: buttonSide, height: buttonSide)
            .contentShape(.rect)
            .overlay {
                PencilTriggerView<WritingTool>(
                    enableForcePress: false,
                    onTouchDown: {
                        wasPickerOpenAtTouchDown = isPickerOpen
                        hoveredTool = nil
                        isPickerOpen = true
                    },
                    toolForGlobalPoint: { globalPoint in
                        guard isPickerOpen, optionsTool == nil else { return nil }
                        return hitPickerTool(at: globalPoint)
                    },
                    isGlobalPointOverTool: { globalPoint, choice in
                        guard isPickerOpen, optionsTool == nil,
                              let rect = pickerTargets.frame(for: choice) else { return false }
                        return rect.insetBy(dx: -8, dy: -20).contains(globalPoint)
                    },
                    onHoverToolChange: { next in
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.7)) {
                            hoveredTool = next
                        }
                    },
                    onHoverHoldTool: showOptions,
                    onOptionsMove: highlightOption,
                    onOptionsEnd: finishOptionDrag,
                    onSlideEnd: { globalPoint, slidOut in
                        let target = hoveredTool ?? (slidOut ? hitPickerTool(at: globalPoint) : nil)
                        hoveredTool = nil
                        if let target {
                            tool = target
                            dismissMenu()
                        } else if slidOut || wasPickerOpenAtTouchDown {
                            dismissMenu()
                        }
                    },
                    onForceOrLongPress: { showOptions(for: tool) },
                    onCancel: {
                        hoveredTool = nil
                        hoveredOption = nil
                    }
                )
                .frame(
                    width: dockingSize(from: dock.isVertical ? 60 : 66, to: Self.topBarButtonSide),
                    height: dockingSize(from: dock.isVertical ? 66 : 60, to: Self.topBarButtonSide)
                )
                .offset(x: dock.isVertical ? 0 : 7 * floatingFraction, y: dock.isVertical ? 7 * floatingFraction : 0)
            }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(valueDescription)
        .accessibilityAddTraits([.isButton, .isSelected])
        .accessibilityAction {
            if isPickerOpen {
                dismissMenu()
            } else {
                isPickerOpen = true
            }
        }
        .accessibilityAction(named: "\(title) options") {
            showOptions(for: tool)
        }
        .popover(isPresented: $isPickerOpen, attachmentAnchor: .rect(.bounds), arrowEdge: popoverEdge) {
            toolPickerPopover
                .presentationCompactAdaptation(.popover)
        }
        .onChange(of: isPickerOpen) { _, isOpen in
            if !isOpen { dismissMenu() }
        }
        .rotationEffect(-toolbarRotation)
    }

    private func hitPickerTool(at globalPoint: CGPoint) -> WritingTool? {
        pickerTargets.closest(to: globalPoint, among: WritingTool.allCases)
    }

    @ViewBuilder
    private func toolIconView(for toolChoice: WritingTool) -> some View {
        switch toolChoice {
        case .pencil:
            Image(systemName: "pencil")
                .font(.system(size: 19, weight: .medium))
        case .highlighter:
            HighlighterMarkerIcon()
        case .eraser:
            Image(systemName: "eraser.fill")
                .font(.system(size: 19, weight: .medium))
        }
    }

    private var toolPickerPopover: some View {
        HStack(spacing: 8) {
            toolModeOptionButton(choice: .pencil, label: "Pencil") {
                Image(systemName: "pencil")
                    .font(.system(size: 18, weight: .medium))
            }
            toolModeOptionButton(choice: .highlighter, label: "Highlighter") {
                HighlighterMarkerIcon()
            }
            toolModeOptionButton(choice: .eraser, label: "Eraser") {
                Image(systemName: "eraser.fill")
                    .font(.system(size: 18, weight: .medium))
            }
        }
        .padding(10)
    }

    @ViewBuilder
    private func toolOptionsPopover(for choice: WritingTool) -> some View {
        let isDark = colorScheme == .dark
        let activeInkColor = Color(uiColor: inkColor.uiColor(dark: isDark))
        let activeHighlighterColor = Color(uiColor: highlighterColor.swatchColor(dark: isDark))

        VStack(spacing: 12) {
            switch choice {
            case .pencil:
                if showsSizeOptions {
                    thicknessPresetsRow(
                        presets: InkStroke.widthPresets,
                        dotSizes: [6, 10, 16],
                        selectedWidth: inkWidth,
                        swatch: activeInkColor,
                        option: ToolOption.pencilWidth
                    )

                    Divider()
                }

                InkColorCircles(
                    selectedColor: nil,
                    circleSize: 26,
                    ringSize: 34,
                    hitSize: 38,
                    spacing: 10,
                    hovered: { hoveredOption == .pencilColor($0) },
                    registerChoiceTarget: { optionTargets.register($1, for: .pencilColor($0)) }
                ) { chooseOption(.pencilColor($0)) }

            case .highlighter:
                if showsSizeOptions {
                    thicknessPresetsRow(
                        presets: InkStroke.highlighterWidthPresets,
                        dotSizes: [8, 12, 18],
                        selectedWidth: highlighterWidth,
                        swatch: activeHighlighterColor,
                        option: ToolOption.highlighterWidth
                    )

                    Divider()
                }

                HighlighterColorCircles(
                    selectedColor: nil,
                    circleSize: 26,
                    ringSize: 34,
                    hitSize: 38,
                    spacing: 10,
                    hovered: { hoveredOption == .highlighterColor($0) },
                    registerChoiceTarget: { optionTargets.register($1, for: .highlighterColor($0)) }
                ) { chooseOption(.highlighterColor($0)) }

            case .eraser:
                eraserModeOptions
            }
        }
        .padding(12)
        .overlay {
            PencilTriggerView<WritingTool>(
                enableForcePress: false,
                slideDistance: PencilPressControl<WritingTool>.optionDragDistance,
                onOptionsMove: highlightOption,
                onSlideEnd: finishOptionDrag,
                onCancel: { hoveredOption = nil }
            )
            .accessibilityHidden(true)
        }
    }

    private var eraserModeOptions: some View {
        HStack(spacing: 6) {
            ForEach(EraserMode.allCases, id: \.self) { mode in
                let option = ToolOption.eraserMode(mode)
                Button { chooseOption(option) } label: {
                    eraserModeIcon(mode, size: 24, ink: Color(uiColor: .label), lineWeight: 1.4)
                        .frame(width: 42, height: 42)
                        .background { optionHighlight(option, selected: false) }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .background {
                    ToolMenuHitTarget { optionTargets.register($0, for: option) }
                }
                .accessibilityLabel(mode.title)
            }
        }
    }

    private func eraserModeIcon(_ mode: EraserMode, size: CGFloat, ink: Color, lineWeight: CGFloat = 1) -> some View {
        EraserModeGlyph(mode: mode, lineWeight: lineWeight)
            .fill(ink)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private func toolModeOptionButton<IconContent: View>(
        choice: WritingTool,
        label: String,
        @ViewBuilder icon: () -> IconContent
    ) -> some View {
        let isHovered = hoveredTool == choice
        let isShowingOptions = optionsTool == choice
        let selected = (hoveredTool ?? optionsTool ?? tool) == choice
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

            PencilTriggerView<WritingTool>(
                onOptionsMove: highlightOption,
                onOptionsEnd: finishOptionDrag,
                onTap: {
                    withAnimation(.snappy(duration: 0.22)) {
                        tool = choice
                        dismissMenu()
                    }
                },
                onForceOrLongPress: { showOptions(for: choice) },
                onCancel: { hoveredOption = nil }
            )
        }
        .frame(width: 38, height: 38)
        .contentShape(.circle)
        .background {
            ToolMenuHitTarget { pickerTargets.register($0, for: choice) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            tool = choice
            dismissMenu()
        }
        .accessibilityAction(named: "\(label) options") {
            showOptions(for: choice)
        }
        .popover(
            isPresented: Binding(
                get: { isShowingOptions },
                set: { if !$0, optionsTool == choice { closeOptions() } }
            ),
            attachmentAnchor: .rect(.bounds),
            arrowEdge: dock.isVertical ? .top : popoverEdge
        ) {
            toolOptionsPopover(for: choice)
                .presentationCompactAdaptation(.popover)
        }
    }

    private func showOptions(for choice: WritingTool) {
        if optionsTool != choice { closeOptions() }
        isPickerOpen = true
        hoveredTool = nil
        // Keep the toolbar control that owns the touch intact until Pencil lifts.
        optionsTool = choice
    }

    private func option(at point: CGPoint, nearest: Bool) -> ToolOption? {
        guard let optionsTool else { return nil }
        let available = optionTargets.items.filter { $0.tool == optionsTool && (showsSizeOptions || !$0.isSize) }
        if nearest {
            return optionTargets.closest(to: point, among: available)
        }
        return available.first { optionTargets.frame(for: $0)?.contains(point) == true }
    }

    private func highlightOption(at point: CGPoint) {
        let next = option(at: point, nearest: true)
        if hoveredOption != next { hoveredOption = next }
    }

    private func finishOptionDrag(at point: CGPoint, dragged: Bool) {
        hoveredOption = nil
        if let choice = option(at: point, nearest: dragged) {
            chooseOption(choice)
        } else if let optionsTool {
            tool = optionsTool
        }
    }

    private func chooseOption(_ choice: ToolOption) {
        guard showsSizeOptions || !choice.isSize else { return }
        tool = choice.tool
        switch choice {
        case .pencilWidth(let width): inkWidth = width
        case .highlighterWidth(let width): highlighterWidth = width
        case .pencilColor(let color): inkColor = color
        case .highlighterColor(let color): highlighterColor = color
        case .eraserMode(let mode): eraserMode = mode
        }
        closeOptions()
    }

    private func closeOptions() {
        hoveredOption = nil
        optionsTool = nil
    }

    private func dismissMenu() {
        hoveredTool = nil
        closeOptions()
        isPickerOpen = false
    }

    private func optionHighlight(_ choice: ToolOption, selected: Bool) -> some View {
        Circle().fill(Color.primary.opacity(hoveredOption == choice ? 0.22 : (selected ? 0.12 : 0)))
    }

    private func thicknessPresetsRow(
        presets: [CGFloat],
        dotSizes: [CGFloat],
        selectedWidth: CGFloat,
        swatch: Color,
        option: @escaping (CGFloat) -> ToolOption
    ) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(presets.enumerated()), id: \.offset) { index, width in
                let choice = option(width)
                let selected = abs(selectedWidth - width) < 0.01
                let sizeLabel = switch index {
                case 0: "Small"
                case 1: "Medium"
                default: "Large"
                }
                Button { chooseOption(choice) } label: {
                    Circle()
                        .fill(swatch)
                        .frame(width: dotSizes[index], height: dotSizes[index])
                        .frame(width: 34, height: 34)
                        .background { optionHighlight(choice, selected: selected) }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .background {
                    ToolMenuHitTarget { optionTargets.register($0, for: choice) }
                }
                .accessibilityLabel("\(sizeLabel) thickness")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func undoRedoButton(_ icon: String, title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        let hitWidth = dockingSize(from: dock.isVertical ? 60 : 46, to: Self.topBarButtonSide)
        let hitHeight = dockingSize(from: dock.isVertical ? 46 : 60, to: Self.topBarButtonSide)
        let buttonSide = dockingSize(from: 44, to: Self.topBarButtonSide)
        return Image(systemName: icon)
            .font(.system(size: dockingSize(from: 19, to: 18), weight: .medium))
            .foregroundStyle(Color.primary)
            .frame(width: buttonSide, height: buttonSide)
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
            .rotationEffect(-toolbarRotation)
    }

    private struct SnapButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
        }
    }

    // Ease into the last few points of travel without sliding off-screen.
    private func constrained(_ position: CGFloat, half: CGFloat, extent: CGFloat) -> CGFloat {
        let radius = extent / 2 - half
        guard radius > 0 else { return extent / 2 }
        let cushion = min(16, radius)
        let delta = position - extent / 2
        let overshoot = abs(delta) - (radius - cushion)
        guard overshoot > 0 else { return position }
        let travel = radius - cushion / (1 + overshoot / cushion)
        return extent / 2 + (delta < 0 ? -travel : travel)
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }
}

struct PencilTriggerView<Choice: Hashable>: UIViewRepresentable {
    var enableForcePress = true
    var slideDistance: CGFloat = 12
    var onTouchDown: (() -> Void)? = nil
    var toolForGlobalPoint: ((CGPoint) -> Choice?)? = nil
    var isGlobalPointOverTool: ((CGPoint, Choice) -> Bool)? = nil
    var onHoverToolChange: ((Choice?) -> Void)? = nil
    var onHoverHoldTool: ((Choice) -> Void)? = nil
    var onOptionsMove: ((CGPoint) -> Void)? = nil
    var onOptionsEnd: ((CGPoint, Bool) -> Void)? = nil
    var onSlideEnd: ((CGPoint, Bool) -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var onForceOrLongPress: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil

    func makeUIView(context: Context) -> PencilPressControl<Choice> {
        let control = PencilPressControl<Choice>()
        apply(to: control)
        return control
    }

    func updateUIView(_ view: PencilPressControl<Choice>, context: Context) {
        apply(to: view)
    }

    private func apply(to view: PencilPressControl<Choice>) {
        view.enableForcePress = enableForcePress
        view.slideDistance = slideDistance
        view.onTouchDown = onTouchDown
        view.toolForGlobalPoint = toolForGlobalPoint
        view.isGlobalPointOverTool = isGlobalPointOverTool
        view.onHoverToolChange = onHoverToolChange
        view.onHoverHoldTool = onHoverHoldTool
        view.onOptionsMove = onOptionsMove
        view.onOptionsEnd = onOptionsEnd
        view.onSlideEnd = onSlideEnd
        view.onTap = onTap
        view.onForceOrLongPress = onForceOrLongPress
        view.onCancel = onCancel
    }
}

final class PencilPressControl<Choice: Hashable>: UIView {
    static var optionDragDistance: CGFloat { 4 }

    var enableForcePress = true
    var slideDistance: CGFloat = 12
    var onTouchDown: (() -> Void)?
    var toolForGlobalPoint: ((CGPoint) -> Choice?)?
    var isGlobalPointOverTool: ((CGPoint, Choice) -> Bool)?
    var onHoverToolChange: ((Choice?) -> Void)?
    var onHoverHoldTool: ((Choice) -> Void)?
    var onOptionsMove: ((CGPoint) -> Void)?
    var onOptionsEnd: ((CGPoint, Bool) -> Void)?
    var onSlideEnd: ((CGPoint, Bool) -> Void)?
    var onTap: (() -> Void)?
    var onForceOrLongPress: (() -> Void)?
    var onCancel: (() -> Void)?

    private var touchStart: CGPoint?
    private var lastPressPoint: CGPoint?
    private var optionsStart: CGPoint?
    private var didDragInOptions = false
    private var didSlideOut = false
    private var currentHoverTool: Choice?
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
        lastPressPoint = local
        optionsStart = nil
        didDragInOptions = false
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
                      self.optionsStart == nil,
                      !self.didSlideOut else { return }
                self.triggerOptions()
            }
            if enableForcePress, forceFraction >= 0.65 {
                triggerOptions()
            }
        }
    }

    func movePress(at local: CGPoint, forceFraction: CGFloat = 0) {
        guard let start = touchStart else { return }
        lastPressPoint = local
        let global = screenPoint(local)
        if let optionsStart {
            didDragInOptions = didDragInOptions || distance(from: optionsStart, to: local) > Self.optionDragDistance
            if didDragInOptions { onOptionsMove?(global) }
            return
        }
        if !didSlideOut, distance(from: start, to: local) > slideDistance || !bounds.insetBy(dx: -4, dy: -4).contains(local) {
            didSlideOut = true
            holdTask?.cancel()
            holdTask = nil
        }
        if enableForcePress, !didSlideOut, forceFraction >= 0.65 {
            triggerOptions()
            return
        }
        if didSlideOut { onOptionsMove?(global) }
        if didSlideOut, let toolForGlobalPoint {
            let nextHover = toolForGlobalPoint(global)
            let overToolButton = nextHover.map { isGlobalPointOverTool?(global, $0) ?? true } ?? false
            if nextHover != currentHoverTool {
                currentHoverTool = nextHover
                cancelHoverHold()
                onHoverToolChange?(nextHover)
                if let hovered = nextHover, overToolButton {
                    scheduleHoverHold(for: hovered)
                }
            } else if !overToolButton {
                cancelHoverHold()
            } else if let hovered = nextHover, hoverHoldTask == nil {
                scheduleHoverHold(for: hovered)
            }
        }
    }

    private func scheduleHoverHold(for hovered: Choice) {
        guard onHoverHoldTool != nil else { return }
        hoverHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(420))
            guard let self,
                  !Task.isCancelled,
                  self.touchStart != nil,
                  self.optionsStart == nil,
                  self.currentHoverTool == hovered else { return }
            self.hoverHoldTask = nil
            self.holdTask?.cancel()
            self.holdTask = nil
            self.optionsStart = self.lastPressPoint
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
        let optionsOrigin = optionsStart
        let draggedInOptions = didDragInOptions
        let start = touchStart
        touchStart = nil
        lastPressPoint = nil
        optionsStart = nil
        didDragInOptions = false
        let slidOut = didSlideOut || start.map { distance(from: $0, to: end) > slideDistance } == true
        didSlideOut = false

        guard start != nil else { return }
        if let optionsOrigin {
            let dragged = draggedInOptions || distance(from: optionsOrigin, to: end) > Self.optionDragDistance
            onOptionsEnd?(screenPoint(end), dragged)
        } else if let onSlideEnd {
            onSlideEnd(screenPoint(end), slidOut)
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
        touchStart = nil
        lastPressPoint = nil
        optionsStart = nil
        didDragInOptions = false
        didSlideOut = false
        onCancel?()
    }

    private func distance(from start: CGPoint, to end: CGPoint) -> CGFloat {
        hypot(end.x - start.x, end.y - start.y)
    }

    private func screenPoint(_ local: CGPoint) -> CGPoint {
        guard let window, let screen = window.windowScene?.screen else { return convert(local, to: nil) }
        return window.convert(convert(local, to: window), to: screen.coordinateSpace)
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
        optionsStart = lastPressPoint
        feedback.impactOccurred()
        onForceOrLongPress()
    }
}

private struct EraserModeGlyph: Shape {
    let mode: EraserMode
    let lineWeight: CGFloat

    func path(in rect: CGRect) -> Path {
        let size = min(rect.width, rect.height)
        func box(x: CGFloat = 0, y: CGFloat = 0, width: CGFloat, height: CGFloat) -> CGRect {
            CGRect(
                x: rect.midX + (x - width / 2) * size,
                y: rect.midY + (y - height / 2) * size,
                width: width * size,
                height: height * size
            )
        }

        var path = Path()
        switch mode {
        case .precision:
            path.addEllipse(in: box(width: 0.20, height: 0.20))
            let thickness = 0.082 * lineWeight
            let cap = CGSize(width: size * thickness / 2, height: size * thickness / 2)
            for side in [-0.31, 0.31] as [CGFloat] {
                path.addRoundedRect(in: box(x: side, width: 0.30, height: thickness), cornerSize: cap)
                path.addRoundedRect(in: box(y: side, width: thickness, height: 0.30), cornerSize: cap)
            }
        case .object:
            let thickness = 0.065 * lineWeight
            let sides: [CGFloat] = [-0.31, 0.31]
            let handle = CGSize(width: size * 0.03, height: size * 0.03)
            for side in sides {
                path.addRect(box(x: side, width: thickness, height: 0.62))
                path.addRect(box(y: side, width: 0.62, height: thickness))
                for corner in sides {
                    path.addRoundedRect(in: box(x: side, y: corner, width: 0.16, height: 0.16), cornerSize: handle)
                }
            }
        }
        return path
    }
}

struct HighlighterMarkerIcon: View {
    var body: some View {
        HighlighterOutlineShape()
            .stroke(style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
            .frame(width: 19, height: 19)
            .accessibilityHidden(true)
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
