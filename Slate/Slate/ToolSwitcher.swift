import SwiftUI

private extension Color {
    static let markerGreen = Color(red: 0.38, green: 1.0, blue: 0.42)
}

enum CanvasTool: Int, CaseIterable, Codable {
    case pen, highlighter, lasso, eraser

    var options: [ToolOption] {
        switch self {
        case .pen: [.ink(.white), .ink(.red), .ink(.blue)]
        case .highlighter: [.ink(.yellow), .ink(.markerGreen)]
        case .eraser: [.object, .precision]
        case .lasso: []
        }
    }
}

enum ToolOption {
    case ink(Color), precision, object
}

struct ToolSelection: Codable, Equatable {
    var toolIndex = 0
    var optionIndices: [CanvasTool: Int] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let index = try values.decode(Int.self, forKey: .toolIndex)
        toolIndex = CanvasTool(rawValue: index)?.rawValue ?? 0
        let options = try values.decode([CanvasTool: Int].self, forKey: .optionIndices)
        optionIndices = options.filter { $0.key.options.indices.contains($0.value) }
    }

    var tool: CanvasTool {
        CanvasTool.allCases[toolIndex]
    }

    var optionIndex: Int { optionIndices[tool, default: 0] }
}

struct SwitcherDrag {
    let id = UUID()
    var selection: ToolSelection
    private(set) var isCoasting = false
    private static let toolPitch: CGFloat = 58
    private static let toolZoneWidth: CGFloat = 64
    private(set) var progress: CGFloat = 0
    private(set) var choosingOption = false
    private var anchorY: CGFloat
    private let startY: CGFloat
    private let startTime = CACurrentMediaTime()
    private var crossedLanes = false

    init(selection: ToolSelection, origin: CGPoint) {
        self.selection = selection
        startY = origin.y
        anchorY = origin.y
    }

    mutating func release(at point: CGPoint, velocityY: CGFloat) {
        let wasChoosingOption = choosingOption
        move(to: point)
        guard !choosingOption, !wasChoosingOption else { return }

        // UIKit can report a much slower final sample as the finger lifts.
        // Only supplement it for a short, uninterrupted, same-direction flick.
        var velocity = velocityY
        let elapsed = CACurrentMediaTime() - startTime
        let displacement = point.y - startY
        if !crossedLanes, elapsed < 0.22, abs(displacement) >= 36,
           displacement * velocityY >= 0 {
            let average = displacement / max(elapsed, 0.06)
            if abs(average) > abs(velocity) { velocity = average }
        }
        guard abs(velocity) >= 280 else { return }

        let last = CanvasTool.allCases.count - 1
        if abs(velocity) >= 550 {
            selection.toolIndex = velocity < 0 ? last : 0
        } else {
            // Project a softer release under constant deceleration, in tool pitches.
            let travel = velocity * abs(velocity) / (2 * 2000 * Self.toolPitch)
            let projected = CGFloat(selection.toolIndex) + progress - travel
            selection.toolIndex = min(max(Int(projected.rounded()), 0), last)
        }
        progress = 0
        isCoasting = true
    }

    mutating func move(to point: CGPoint) {
        let inOptions = point.x > Self.toolZoneWidth && !selection.tool.options.isEmpty
        if inOptions != choosingOption {
            crossedLanes = true
            choosingOption = inOptions
            progress = 0
            anchorY = point.y
            return
        }

        let pitch: CGFloat = choosingOption ? 48 : Self.toolPitch
        let current = choosingOption ? selection.optionIndex : selection.toolIndex
        let last = (choosingOption ? selection.tool.options.count : CanvasTool.allCases.count) - 1
        let distance = (anchorY - point.y) / pitch
        let steps = abs(distance) >= 0.58 ? Int(distance.rounded()) : 0
        let next = min(max(current + steps, 0), last)
        anchorY -= CGFloat(next - current) * pitch

        // Discard overshoot so reversing direction responds immediately at either end.
        if next == 0 {
            anchorY = max(anchorY, point.y)
        } else if next == last {
            anchorY = min(anchorY, point.y)
        }
        // Let the wheel lean into the drag between selection changes.
        progress = (anchorY - point.y) / pitch
        if choosingOption {
            selection.optionIndices[selection.tool] = next
        } else {
            selection.toolIndex = next
        }
    }
}

struct ToolSwitcher: View {
    let drag: SwitcherDrag?
    let committedSelection: ToolSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var visible: Bool { drag != nil }
    private var choosingOption: Bool { drag?.choosingOption == true }
    private var progress: CGFloat { drag?.progress ?? 0 }
    private var coasting: Bool { drag?.isCoasting == true }
    @State private var settled = false
    private var selection: ToolSelection { drag?.selection ?? committedSelection }

    var body: some View {
        HStack(spacing: 12) {
            toolWheel
            if choosingOption {
                optionWheel
                    .transition(.scale(scale: 0.75, anchor: .leading).combined(with: .opacity))
            }
        }
        .task(id: progress) {
            // Center the selection when the finger pauses between steps.
            settled = false
            guard visible else { return }
            try? await Task.sleep(for: .milliseconds(100))
            if !Task.isCancelled { settled = true }
        }
        .animation(reduceMotion ? nil : .bouncy(duration: 0.48), value: choosingOption)
    }

    private var toolWheel: some View {
        let position = CGFloat(selection.toolIndex) + (choosingOption || settled ? 0 : progress * 0.18)
        return ZStack {
            ForEach(CanvasTool.allCases, id: \.self) { tool in
                Group {
                    if tool == .lasso {
                        LassoArtwork()
                    } else {
                        let option = tool.options[selection.optionIndices[tool, default: 0]]
                        if tool == .pen, case .ink(let ink) = option {
                            PenArtwork(ink: ink)
                        } else {
                            ToolTipArtwork(tool: tool, option: option)
                                .frame(width: 64, height: 128)
                                .rotationEffect(.degrees(90))
                        }
                    }
                }
                .frame(width: 128, height: 64)
                .modifier(ToolPosition(offset: CGFloat(tool.rawValue) - position))
                .modifier(ToolSlide(tool: tool, visible: visible, reduceMotion: reduceMotion))
            }
        }
        .opacity(choosingOption ? 0.65 : 1)
        .animation(reduceMotion ? nil : .spring(duration: 0.46, bounce: 0.3), value: position)
        // Keep the explicit release animation, even when the drag spring is still moving.
        .transaction { if coasting { $0.disablesAnimations = true } }
        .offset(x: coasting ? 4 : 0)
    }

    @ViewBuilder
    private func optionIcon(_ option: ToolOption) -> some View {
        switch option {
        case .ink(let color):
            Circle()
                .fill(color.gradient)
                .overlay(Circle().strokeBorder(.white.opacity(0.38), lineWidth: 1))
                .shadow(color: color.opacity(0.32), radius: 6)
                .frame(width: 29, height: 29)
        case .precision:
            Image(systemName: "scope").font(.system(size: 26))
        case .object:
            Image(systemName: "square.dashed.inset.filled").font(.system(size: 25))
        }
    }

    private var optionWheel: some View {
        let items = selection.tool.options
        let index = selection.optionIndex
        let position = CGFloat(index) + (settled ? 0 : progress * 0.18)
        return ZStack {
            ForEach(items.indices, id: \.self) { slot in
                let offset = CGFloat(slot) - position
                let distance = abs(offset)
                optionIcon(items[slot])
                    .foregroundStyle(.white)
                    .frame(width: 60, height: 60)
                    .modifier(GlassLens(focused: slot == index))
                    .scaleEffect(1 / (1 + distance * 0.42))
                    .offset(x: -13 * distance, y: offset * 64)
                    .opacity(1 - distance * 0.19)
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.46, bounce: 0.3), value: position)
    }
}

// Each tool owns its horizontal motion so drag updates don't restart the slide.
private struct ToolSlide: ViewModifier {
    let tool: CanvasTool
    let visible: Bool
    let reduceMotion: Bool
    @State private var extended = false

    func body(content: Content) -> some View {
        content
            .offset(x: extended || reduceMotion ? 0 : -140)
            .opacity(extended || !reduceMotion ? 1 : 0)
            .onChange(of: visible, initial: true) { _, show in
                guard extended != show else { return }
                let order = show ? tool.rawValue : CanvasTool.allCases.count - 1 - tool.rawValue
                let spring = show ? Animation.spring(duration: 0.4, bounce: 0.36)
                                  : Animation.spring(duration: 0.29, bounce: 0.2)
                withAnimation(reduceMotion ? .easeOut(duration: 0.16) : spring.delay(Double(order) * 0.032)) {
                    extended = show
                }
            }
    }
}

// Recompute the curve every frame so intermediate tools extend as they cross center.
private struct ToolPosition: ViewModifier, Animatable {
    var offset: CGFloat

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    func body(content: Content) -> some View {
        let distance = abs(offset)
        let inset = 32 * min(distance, 2) + 10 * max(distance - 2, 0)
        content
            .scaleEffect(1 / (1 + distance * 0.14), anchor: .trailing)
            .offset(x: -6 - inset, y: offset * 78)
            .opacity(1 - distance * 0.18)
    }
}

private struct ToolTipArtwork: View {
    let tool: CanvasTool
    let option: ToolOption

    var body: some View {
        GeometryReader { bounds in
            let column = bounds.size.width
            let eraser = tool == .eraser
            Image(eraser ? .eraserTip : .highlighterTip)
                .resizable()
                .interpolation(.high)
                .colorMultiply(tipTint)
                .frame(width: column, height: column * 2)
                .overlay(alignment: .bottom) {
                    // Match the sleeve boundaries in the 512 × 1024 tip cells.
                    LinearGradient.blackBarrel(from: UnitPoint(x: eraser ? 0.05 : 0.12, y: 0.5),
                                               to: UnitPoint(x: eraser ? 0.85 : 0.86, y: 0.5))
                        .frame(height: column * (eraser ? 546 : 444) / 512)
                        .overlay(alignment: .top) {
                            VStack(spacing: 0) {
                                Rectangle().fill(.white.opacity(0.28)).frame(height: 0.7)
                                if eraser {
                                    ForEach(0..<2) { _ in
                                        Rectangle().fill(.black.opacity(0.55)).frame(height: 1.5)
                                            .shadow(color: .white.opacity(0.25), radius: 0.5, y: 1)
                                            .padding(.top, 5)
                                    }
                                    .offset(y: 10)
                                }
                            }
                        }
                        .blendMode(.sourceAtop)
                }
                .compositingGroup()
                .shadow(color: .black.opacity(0.35), radius: 3, y: 2)
        }
    }

    private var tipTint: Color {
        guard tool == .highlighter, case .ink(let color) = option else { return .white }
        return color == .yellow ? Color(red: 0.94, green: 1.0, blue: 0.12) : color
    }
}

private struct GlassLens: ViewModifier {
    let focused: Bool

    func body(content: Content) -> some View {
        content
            .background {
                Circle().fill(
                    LinearGradient(colors: [.white.opacity(focused ? 0.24 : 0.11),
                                            .white.opacity(0.035), .white.opacity(0.1)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
            }
            .glassEffect(.clear, in: .circle)
            .overlay {
                Circle().strokeBorder(
                    LinearGradient(colors: [.white, .white.opacity(0.08), .white.opacity(0.65)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: focused ? 1.5 : 0.8
                )
                .opacity(focused ? 0.95 : 0.46)
            }
            .shadow(color: .black.opacity(0.24), radius: 8, y: 4)
    }
}
