import SwiftUI

enum CanvasTool: Int, CaseIterable {
    case pencil, highlighter, eraser

    var symbol: String {
        switch self {
        case .pencil: "pencil"
        case .highlighter: "highlighter"
        case .eraser: "eraser.fill"
        }
    }

    var options: [ToolOption] {
        switch self {
        case .pencil: [.ink(.red), .ink(.white), .ink(.blue)]
        case .highlighter: [.ink(.yellow), .ink(.green)]
        case .eraser: [.precision, .object]
        }
    }
}

enum ToolOption {
    case ink(Color), precision, object
}

struct ToolSelection {
    var toolIndex = 0
    var optionIndices: [CanvasTool: Int] = [.pencil: 1]

    var tool: CanvasTool {
        CanvasTool.allCases[toolIndex]
    }

    var optionIndex: Int { optionIndices[tool, default: 0] }
}

struct SwitcherDrag {
    var selection: ToolSelection
    private static let toolZoneWidth: CGFloat = 64
    private(set) var progress: CGFloat = 0
    private(set) var choosingOption = false
    private var anchorY: CGFloat

    init(selection: ToolSelection, origin: CGPoint) {
        self.selection = selection
        anchorY = origin.y
    }

    mutating func move(to point: CGPoint) {
        let inOptions = point.x > Self.toolZoneWidth
        if inOptions != choosingOption {
            choosingOption = inOptions
            progress = 0
            anchorY = point.y
            return
        }

        let pitch: CGFloat = choosingOption ? 48 : 58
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
    let drag: SwitcherDrag
    @State private var settled = false
    private var selection: ToolSelection { drag.selection }

    var body: some View {
        GeometryReader { bounds in
            HStack(spacing: 10) {
                wheel(CanvasTool.allCases, index: selection.toolIndex, active: !drag.choosingOption, size: 72) { tool in
                    Image(systemName: tool.symbol)
                        .font(.system(size: 31, weight: .medium))
                }
                ZStack {
                    if drag.choosingOption {
                        wheel(selection.tool.options, index: selection.optionIndex,
                              active: true, size: 60, icon: optionIcon)
                            .transition(.scale(scale: 0.75, anchor: .leading).combined(with: .opacity))
                    }
                }
                .frame(width: 60)
            }
            .position(x: 116, y: bounds.size.height / 2)
            .task(id: drag.progress) {
                // Center both lenses when the finger pauses between steps.
                settled = false
                do {
                    try await Task.sleep(for: .milliseconds(100))
                    settled = true
                } catch {
                    // A new drag sample superseded this one.
                }
            }
            .animation(.bouncy(duration: 0.48), value: drag.choosingOption)
            .animation(.easeInOut(duration: 0.2), value: selection.tool)
        }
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

    private func wheel<Item, Icon: View>(_ items: [Item], index: Int, active: Bool, size: CGFloat,
                                         @ViewBuilder icon: @escaping (Item) -> Icon) -> some View {
        let position = CGFloat(index) + (active && !settled ? drag.progress * 0.45 : 0)
        return ZStack {
            ForEach(items.indices, id: \.self) { slot in
                let offset = CGFloat(slot) - position
                let distance = abs(offset)
                let focused = active && slot == index
                icon(items[slot])
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .modifier(GlassLens(focused: focused))
                    .scaleEffect(1 / (1 + distance * 0.42))
                    .offset(x: -13 * distance, y: offset * size * 0.94)
                    .opacity(1 - distance * 0.19)
            }
        }
        .scaleEffect(active ? 1 : 0.9)
        .opacity(active ? 1 : 0.62)
        .animation(.spring(duration: 0.46, bounce: 0.3), value: position)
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
