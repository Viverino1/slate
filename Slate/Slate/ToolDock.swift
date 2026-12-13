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
    fileprivate static let longSide: CGFloat = 298
    fileprivate static let shortSide: CGFloat = 60
    fileprivate static let edgeInset: CGFloat = 20
    private static let snap = Animation.easeOut(duration: 0.22)

    @Binding var tool: WritingTool
    @Binding var inkColor: InkColor
    @Binding var inkWidth: CGFloat
    @Binding var highlighterColor: HighlighterColor
    @Binding var highlighterWidth: CGFloat
    let session: CanvasSession
    let onViewportChange: (CGRect) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var dragSpace
    @AppStorage("Toolbar Dock Position") private var dock: DockPosition = .top
    @State private var showPencilOptions = false
    @State private var showHighlighterOptions = false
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
                button("arrow.uturn.backward", title: "Undo", action: session.undo)
                    .disabled(!session.canUndo)
                    .opacity(session.canUndo ? 1 : 0.34)
                button("arrow.uturn.forward", title: "Redo", action: session.redo)
                    .disabled(!session.canRedo)
                    .opacity(session.canRedo ? 1 : 0.34)
                Rectangle()
                    .fill(.primary.opacity(0.12))
                    .frame(width: dock.isVertical ? 27 : 1, height: dock.isVertical ? 1 : 27)
                    .padding(dock.isVertical ? .vertical : .horizontal, 2)
                    .accessibilityHidden(true)
                pencilButton
                highlighterButton
                toolButton(.eraser, icon: "eraser", title: "Eraser")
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
        }
        .coordinateSpace(.named(dragSpace))
        .onChange(of: tool) { _, newTool in
            if newTool != .pencil {
                showPencilOptions = false
            }
            if newTool != .highlighter {
                showHighlighterOptions = false
            }
        }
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

    private var pencilButton: some View {
        let isDark = colorScheme == .dark
        return pressableToolButton(
            target: .pencil,
            title: "Pencil",
            valueDescription: inkColor.title,
            swatch: Color(uiColor: inkColor.uiColor(dark: isDark)),
            showSwatch: tool != .pencil || inkColor != .adaptive,
            isShowingOptions: $showPencilOptions,
            iconView: {
                Image(systemName: "pencil")
                    .font(.system(size: 19, weight: .medium))
            },
            popover: {
                pencilOptionsPopover
            }
        )
    }

    private var highlighterButton: some View {
        let isDark = colorScheme == .dark
        let swatch = Color(uiColor: highlighterColor.swatchColor(dark: isDark))
        return pressableToolButton(
            target: .highlighter,
            title: "Highlighter",
            valueDescription: highlighterColor.title,
            swatch: swatch,
            showSwatch: true,
            isShowingOptions: $showHighlighterOptions,
            iconView: {
                HighlighterMarkerIcon(tipColor: swatch)
            },
            popover: {
                highlighterOptionsPopover
            }
        )
    }

    private func pressableToolButton<IconContent: View, PopoverContent: View>(
        target: WritingTool,
        title: String,
        valueDescription: String,
        swatch: Color,
        showSwatch: Bool,
        isShowingOptions: Binding<Bool>,
        @ViewBuilder iconView: () -> IconContent,
        @ViewBuilder popover: @escaping () -> PopoverContent
    ) -> some View {
        let isSelected = tool == target
        let isDark = colorScheme == .dark
        let iconColor: Color = isSelected ? Color(white: 0.12) : .primary

        return ZStack {
            iconView()
                .foregroundStyle(iconColor)
                .frame(width: 38, height: 38)
                .background {
                    if isSelected {
                        selectionHighlight(dark: isDark)
                    }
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

            PencilTriggerView(
                onTap: {
                    if tool == target {
                        isShowingOptions.wrappedValue.toggle()
                    } else {
                        tool = target
                    }
                },
                onForceOrLongPress: {
                    tool = target
                    isShowingOptions.wrappedValue = true
                }
            )
        }
        .frame(width: 44, height: 44)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(valueDescription)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            if tool == target {
                isShowingOptions.wrappedValue.toggle()
            } else {
                tool = target
            }
        }
        .accessibilityAction(named: "\(title) options") {
            tool = target
            isShowingOptions.wrappedValue = true
        }
        .popover(isPresented: isShowingOptions, attachmentAnchor: .rect(.bounds), arrowEdge: dock.popoverEdge) {
            popover()
                .presentationCompactAdaptation(.popover)
        }
    }

    private var pencilOptionsPopover: some View {
        let isDark = colorScheme == .dark
        let activeColor = Color(uiColor: inkColor.uiColor(dark: isDark))

        return VStack(spacing: 12) {
            thicknessPresetsRow(
                presets: InkStroke.widthPresets,
                dotSizes: [6, 10, 16],
                selectedWidth: $inkWidth,
                swatch: activeColor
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
            }
        }
        .padding(12)
    }

    private var highlighterOptionsPopover: some View {
        let isDark = colorScheme == .dark
        let activeColor = Color(uiColor: highlighterColor.swatchColor(dark: isDark))

        return VStack(spacing: 12) {
            thicknessPresetsRow(
                presets: InkStroke.highlighterWidthPresets,
                dotSizes: [8, 12, 18],
                selectedWidth: $highlighterWidth,
                swatch: activeColor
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
            }
        }
        .padding(12)
    }

    private func thicknessPresetsRow(
        presets: [CGFloat],
        dotSizes: [CGFloat],
        selectedWidth: Binding<CGFloat>,
        swatch: Color
    ) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(presets.enumerated()), id: \.offset) { index, width in
                let selected = abs(selectedWidth.wrappedValue - width) < 0.01
                let dotSize = dotSizes[index]
                let sizeLabel = switch index {
                case 0: "Small"
                case 1: "Medium"
                default: "Large"
                }
                Button {
                    selectedWidth.wrappedValue = width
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

    private func toolButton(_ choice: WritingTool, icon: String, title: String) -> some View {
        button(icon, title: title, selected: tool == choice) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                tool = choice
            }
        }
        .accessibilityAddTraits(tool == choice ? .isSelected : [])
    }

    private func button(_ icon: String, title: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        let isDark = colorScheme == .dark
        return Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(selected ? Color(white: 0.12) : Color.primary)
                .frame(width: 38, height: 38)
                .background {
                    if selected {
                        selectionHighlight(dark: isDark)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(SnapButtonStyle())
        .accessibilityLabel(title)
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
    let onTap: () -> Void
    let onForceOrLongPress: () -> Void

    func makeUIView(context: Context) -> PencilPressControl {
        let control = PencilPressControl()
        control.onTap = onTap
        control.onForceOrLongPress = onForceOrLongPress
        return control
    }

    func updateUIView(_ view: PencilPressControl, context: Context) {
        view.onTap = onTap
        view.onForceOrLongPress = onForceOrLongPress
    }
}

private final class PencilPressControl: UIView {
    var onTap: (() -> Void)?
    var onForceOrLongPress: (() -> Void)?

    private var touchStart: CGPoint?
    private var didTriggerOptions = false
    private let feedback = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.cancelsTouchesInView = false
        addGestureRecognizer(longPress)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Use init(frame:)")
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, !didTriggerOptions else { return }
        triggerOptions()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        touchStart = touch.location(in: self)
        didTriggerOptions = false
        feedback.prepare()
        checkForce(for: touch)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, !didTriggerOptions else { return }
        checkForce(for: touch)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        defer {
            touchStart = nil
            didTriggerOptions = false
        }
        guard !didTriggerOptions, let touch = touches.first, let start = touchStart else { return }
        let end = touch.location(in: self)
        if bounds.insetBy(dx: -8, dy: -8).contains(end), hypot(end.x - start.x, end.y - start.y) < 16 {
            onTap?()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchStart = nil
        didTriggerOptions = false
    }

    private func checkForce(for touch: UITouch) {
        guard touch.maximumPossibleForce > 0,
              touch.force / touch.maximumPossibleForce >= 0.65 else { return }
        triggerOptions()
    }

    private func triggerOptions() {
        didTriggerOptions = true
        feedback.impactOccurred()
        onForceOrLongPress?()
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
