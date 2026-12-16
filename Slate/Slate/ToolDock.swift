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

    fileprivate static let longSide: CGFloat = 206
    fileprivate static let shortSide: CGFloat = 60
    fileprivate static let navWidth: CGFloat = 160
    fileprivate static let navGap: CGFloat = 8
    fileprivate static let edgeInset: CGFloat = 20
    private static let snap = Animation.easeOut(duration: 0.22)

    @Binding var tool: WritingTool
    @Binding var inkColor: InkColor
    @Binding var inkWidth: CGFloat
    @Binding var highlighterColor: HighlighterColor
    @Binding var highlighterWidth: CGFloat
    @Binding var eraserMode: EraserMode
    let showsSizeOptions: Bool
    let session: CanvasSession
    let workbook: WorkbookSession?
    let onViewportChange: (CGRect) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var dragSpace
    @AppStorage("Toolbar Dock Position") private var dock: DockPosition = .top
    @State private var isPickerOpen = false
    @State private var optionsTool: WritingTool?
    @State private var hoveredTool: WritingTool?
    @State private var hoveredOption: ToolOption?
    @State private var optionTargets = ToolMenuTargets<ToolOption>()
    @State private var wasPickerOpenAtTouchDown = false
    @State private var pickerTargets = ToolMenuTargets<WritingTool>()
    @GestureState(resetTransaction: Transaction(animation: Self.snap)) private var translation: CGSize = .zero

    var body: some View {
        GeometryReader { geometry in
            let toolbarSize = dock.toolbarSize
            let scale = scale(for: dock, in: geometry.size)
            let origin = toolbarCenter(in: geometry.size, scale: scale)
            let effectiveSize = dock.scaledSize(scale: scale)
            let layout = dock.isVertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
            let viewport = dock.writingViewport(in: geometry.frame(in: .global), scale: scale)
            let toolbarPosition = CGPoint(
                x: clamped(origin.x + translation.width, half: effectiveSize.width / 2, extent: geometry.size.width),
                y: clamped(origin.y + translation.height, half: effectiveSize.height / 2, extent: geometry.size.height)
            )
            let navigationPosition = workbook != nil
                ? navigationCenter(in: geometry.size, scale: scale, toolbarCenter: toolbarPosition)
                : nil
            let answerKeyPosition = navigationPosition.map { position in
                answerKeyCenter(in: geometry.size, scale: scale, navigationCenter: position)
            }
            let answerKeyFrame = answerKeyPosition.map { position in
                let side = Self.shortSide * scale
                let offset = geometry.frame(in: .global).origin
                return CGRect(x: offset.x + position.x - side / 2,
                              y: offset.y + position.y - side / 2,
                              width: side, height: side)
            }

            ZStack(alignment: .topLeading) {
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
                .position(x: toolbarPosition.x, y: toolbarPosition.y)
                .onChange(of: viewport, initial: true) { _, newViewport in
                    onViewportChange(newViewport)
                }
                .onChange(of: translation) { _, newTranslation in
                    if newTranslation != .zero, isPickerOpen {
                        dismissMenu()
                    }
                }

                if let workbook, let navigationPosition {
                    navigationPill(workbook)
                        .scaleEffect(scale)
                        .position(navigationPosition)
                    if workbook.panel == nil, let answerKeyPosition {
                        answerKeyButton(workbook)
                            .scaleEffect(scale)
                            .position(answerKeyPosition)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .onChange(of: answerKeyFrame, initial: true) { _, newFrame in
                workbook?.answerButtonFrame = newFrame
            }
        }
        .coordinateSpace(.named(dragSpace))
    }

    private func scale(for position: DockPosition, in size: CGSize) -> CGFloat {
        let toolbar = position.toolbarSize
        guard workbook != nil else {
            return min(1, size.width / toolbar.width, size.height / toolbar.height)
        }
        let tail = Self.navWidth + Self.shortSide + Self.navGap * 2
        let requiredWidth: CGFloat
        let requiredHeight: CGFloat
        if position.isVertical {
            requiredWidth = max(toolbar.width, Self.shortSide)
            requiredHeight = toolbar.height + tail
        } else {
            requiredWidth = toolbar.width + tail
            requiredHeight = toolbar.height
        }
        return min(1, size.width / (requiredWidth + Self.edgeInset * 2),
                   size.height / (requiredHeight + Self.edgeInset * 2))
    }

    private func toolbarBaseCenter(for position: DockPosition, in size: CGSize, scale: CGFloat) -> CGPoint {
        let base = position.center(in: size, scale: scale)
        guard workbook != nil else { return base }
        let tail = (Self.navWidth + Self.shortSide + Self.navGap * 2) * scale
        if position.isVertical {
            return CGPoint(x: base.x, y: base.y - tail / 2)
        }
        let toolbar = position.scaledSize(scale: scale)
        let inset = Self.edgeInset * scale
        let x: CGFloat
        switch position {
        case .topLeft, .bottomLeft:
            x = inset + toolbar.width / 2
        case .topRight, .bottomRight:
            x = size.width - inset - tail - toolbar.width / 2
        case .top, .bottom:
            x = size.width / 2 - tail / 2
        default:
            x = base.x
        }
        return CGPoint(x: x, y: base.y)
    }

    private func toolbarCenter(in size: CGSize, scale: CGFloat) -> CGPoint {
        toolbarBaseCenter(for: dock, in: size, scale: scale)
    }

    private func navigationCenter(in size: CGSize, scale: CGFloat, toolbarCenter: CGPoint) -> CGPoint {
        let toolbar = dock.scaledSize(scale: scale)
        let nav = dock.isVertical
            ? CGSize(width: Self.shortSide * scale, height: Self.navWidth * scale)
            : CGSize(width: Self.navWidth * scale, height: Self.shortSide * scale)
        let gap = Self.navGap * scale
        let inset = Self.edgeInset * scale
        func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
            min(max(value, lower), max(lower, upper))
        }
        if dock.isVertical {
            let x = clamp(toolbarCenter.x, inset + nav.width / 2, size.width - inset - nav.width / 2)
            let y = clamp(toolbarCenter.y + toolbar.height / 2 + gap + nav.height / 2,
                          inset + nav.height / 2, size.height - inset - nav.height / 2)
            return CGPoint(x: x, y: y)
        }
        let x = clamp(toolbarCenter.x + toolbar.width / 2 + gap + nav.width / 2,
                      inset + nav.width / 2, size.width - inset - nav.width / 2)
        let y = clamp(toolbarCenter.y, inset + nav.height / 2, size.height - inset - nav.height / 2)
        return CGPoint(x: x, y: y)
    }

    private func answerKeyCenter(in size: CGSize, scale: CGFloat, navigationCenter: CGPoint) -> CGPoint {
        let nav = dock.isVertical
            ? CGSize(width: Self.shortSide * scale, height: Self.navWidth * scale)
            : CGSize(width: Self.navWidth * scale, height: Self.shortSide * scale)
        let answer = Self.shortSide * scale
        let gap = Self.navGap * scale
        let inset = Self.edgeInset * scale
        func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
            min(max(value, lower), max(lower, upper))
        }
        if dock.isVertical {
            let x = clamp(navigationCenter.x, inset + answer / 2, size.width - inset - answer / 2)
            let y = clamp(navigationCenter.y + nav.height / 2 + gap + answer / 2,
                          inset + answer / 2, size.height - inset - answer / 2)
            return CGPoint(x: x, y: y)
        }
        let x = clamp(navigationCenter.x + nav.width / 2 + gap + answer / 2,
                      inset + answer / 2, size.width - inset - answer / 2)
        let y = clamp(navigationCenter.y, inset + answer / 2, size.height - inset - answer / 2)
        return CGPoint(x: x, y: y)
    }

    private func navigationPill(_ workbook: WorkbookSession) -> some View {
        let vertical = dock.isVertical
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            if vertical {
                navChevron("chevron.up", title: "Next", enabled: workbook.canGoNext, action: workbook.next, vertical: true)
                problemMenuLabel(workbook, vertical: true)
                navChevron("chevron.down", title: "Previous", enabled: workbook.canGoBack, action: workbook.previous, vertical: true)
            } else {
                navChevron("chevron.left", title: "Previous", enabled: workbook.canGoBack, action: workbook.previous, vertical: false)
                problemMenuLabel(workbook, vertical: false)
                navChevron("chevron.right", title: "Next", enabled: workbook.canGoNext, action: workbook.next, vertical: false)
            }
        }
        .padding(vertical ? .vertical : .horizontal, 7)
        .frame(width: vertical ? Self.shortSide : Self.navWidth,
               height: vertical ? Self.navWidth : Self.shortSide)
        .background {
            Capsule().fill(.clear).contentShape(.capsule).onTapGesture {}
        }
        .contentShape(.capsule)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private func problemMenuLabel(_ workbook: WorkbookSession, vertical: Bool) -> some View {
        Menu {
            ForEach(workbook.problems.indices, id: \.self) { problemIndex in
                let title = workbook.problems[problemIndex].question.title
                if workbook.partCount(for: problemIndex) > 1 {
                    Menu {
                        ForEach(0..<workbook.partCount(for: problemIndex), id: \.self) { partIndex in
                            Button {
                                workbook.open(problemIndex, part: partIndex)
                            } label: {
                                if problemIndex == workbook.index && partIndex == workbook.part {
                                    Label("Part \(workbook.partLabel(for: partIndex))", systemImage: "checkmark")
                                } else {
                                    Text("Part \(workbook.partLabel(for: partIndex))")
                                }
                            }
                        }
                    } label: {
                        if problemIndex == workbook.index {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                } else {
                    Button {
                        workbook.open(problemIndex)
                    } label: {
                        if problemIndex == workbook.index {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
            }
        } label: {
            Text("\(workbook.index + 1)\(workbook.partLabel)")
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.primary)
                .frame(width: vertical ? 60 : 54, height: vertical ? 58 : 60)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Problem \(workbook.index + 1), part \(workbook.partLabel)")
    }

    private func navChevron(
        _ icon: String,
        title: String,
        enabled: Bool,
        action: @escaping () -> Void,
        vertical: Bool
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: 44, height: 44)
                .frame(width: vertical ? 60 : 46, height: vertical ? 44 : 60)
                .contentShape(.rect)
                .opacity(enabled ? 1 : 0.34)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(title)
    }

    private func answerKeyButton(_ workbook: WorkbookSession) -> some View {
        Button {
            workbook.toggleSolution()
        } label: {
            Image(systemName: "doc.text")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: Self.shortSide, height: Self.shortSide)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .background {
            Circle().fill(.clear).contentShape(.circle).onTapGesture {}
        }
        .contentShape(.circle)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(workbook.panel == .solution ? "Hide Answer Key" : "Show Answer Key")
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
                let origin = toolbarCenter(in: size, scale: scale)
                let landing = CGPoint(
                    x: releasePosition(origin.x, value.translation.width, value.predictedEndTranslation.width),
                    y: releasePosition(origin.y, value.translation.height, value.predictedEndTranslation.height)
                )
                let closest = DockPosition.allCases.min { first, second in
                    let firstScale = self.scale(for: first, in: size)
                    let secondScale = self.scale(for: second, in: size)
                    return distance(toolbarBaseCenter(for: first, in: size, scale: firstScale), landing)
                        < distance(toolbarBaseCenter(for: second, in: size, scale: secondScale), landing)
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

        return toolIconView(for: tool)
            .foregroundStyle(Color(white: 0.12))
            .frame(width: 38, height: 38)
            .background {
                selectionHighlight(dark: isDark)
            }
            .overlay(alignment: .bottomTrailing) {
                if let swatch {
                    Circle()
                        .fill(swatch)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.75))
                        .frame(width: 8, height: 8)
                        .padding(5)
                } else if tool == .eraser {
                    eraserModeIcon(eraserMode, size: 10, ink: Color(white: 0.12))
                        .frame(width: 15, height: 15)
                        .background(.white, in: .circle)
                        .padding(2)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(.rect)
            .overlay {
                PencilTriggerView(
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
                .frame(width: dock.isVertical ? 60 : 66, height: dock.isVertical ? 66 : 60)
                .offset(x: dock.isVertical ? 0 : 7, y: dock.isVertical ? 7 : 0)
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
        .popover(isPresented: $isPickerOpen, attachmentAnchor: .rect(.bounds), arrowEdge: dock.popoverEdge) {
            toolPickerPopover
                .presentationCompactAdaptation(.popover)
        }
        .onChange(of: isPickerOpen) { _, isOpen in
            if !isOpen { dismissMenu() }
        }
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
            PencilTriggerView(
                enableForcePress: false,
                slideDistance: PencilPressControl.optionDragDistance,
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

            PencilTriggerView(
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
            arrowEdge: dock.isVertical ? .top : dock.popoverEdge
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
    var slideDistance: CGFloat = 12
    var onTouchDown: (() -> Void)? = nil
    var toolForGlobalPoint: ((CGPoint) -> WritingTool?)? = nil
    var isGlobalPointOverTool: ((CGPoint, WritingTool) -> Bool)? = nil
    var onHoverToolChange: ((WritingTool?) -> Void)? = nil
    var onHoverHoldTool: ((WritingTool) -> Void)? = nil
    var onOptionsMove: ((CGPoint) -> Void)? = nil
    var onOptionsEnd: ((CGPoint, Bool) -> Void)? = nil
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

final class PencilPressControl: UIView {
    static let optionDragDistance: CGFloat = 4

    var enableForcePress = true
    var slideDistance: CGFloat = 12
    var onTouchDown: (() -> Void)?
    var toolForGlobalPoint: ((CGPoint) -> WritingTool?)?
    var isGlobalPointOverTool: ((CGPoint, WritingTool) -> Bool)?
    var onHoverToolChange: ((WritingTool?) -> Void)?
    var onHoverHoldTool: ((WritingTool) -> Void)?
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

    private func scheduleHoverHold(for hovered: WritingTool) {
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
