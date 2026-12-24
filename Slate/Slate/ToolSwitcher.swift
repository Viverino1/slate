import SwiftUI

enum CanvasTool: Int, CaseIterable {
    case pencil, highlighter, eraser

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
                wheel(CanvasTool.allCases, index: selection.toolIndex, active: !drag.choosingOption, size: 82) { tool in
                    ToolTipArtwork(tool: tool, option: tool.options[selection.optionIndices[tool, default: 0]])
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

private struct ToolTipArtwork: View {
    let tool: CanvasTool
    let option: ToolOption

    var body: some View {
        GeometryReader { bounds in
            // The atlas contains three upright tools in equal-width columns.
            let diameter = bounds.size.width
            let column = diameter * 0.54
            Image(.toolTips)
                .resizable()
                .interpolation(.high)
                .frame(width: column * 3, height: column * 2)
                .offset(x: CGFloat(1 - tool.rawValue) * column)
                .frame(width: column)
                .clipped()
                .overlay(alignment: .top) {
                    if tool == .pencil, case .ink(let color) = option, color != .white {
                        PencilPaint().fill(pencilFinish(color))
                            .blendMode(.sourceAtop)
                    }
                }
                .compositingGroup()
                .hueRotation(tool == .highlighter && isGreen ? .degrees(78) : .zero)
                .shadow(color: .black.opacity(0.35), radius: 3, y: 2)
                .position(x: diameter / 2, y: diameter * 0.64)
        }
        .clipShape(Circle())
    }

    private func pencilFinish(_ color: Color) -> LinearGradient {
        let shade = color.mix(with: .black, by: 0.34)
        let highlight = color.mix(with: .white, by: 0.46)
        return LinearGradient(
            stops: [
                .init(color: shade, location: 0.18),
                .init(color: color, location: 0.28),
                .init(color: highlight, location: 0.36),
                .init(color: color, location: 0.45),
                .init(color: shade, location: 0.74),
                .init(color: color, location: 0.83)
            ],
            startPoint: .leading, endPoint: .trailing
        )
    }

    // Trace the lacquer edge in the pencil's 512 × 1024 atlas cell.
    // Source-atop keeps the outer silhouette and leaves the cedar exposed.
    private struct PencilPaint: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.addRect(CGRect(x: 0, y: 0, width: 512, height: 237))
            path.move(to: CGPoint(x: 0, y: 524))
            path.addLine(to: CGPoint(x: 101, y: 524))
            path.addCurve(to: CGPoint(x: 170, y: 532), control1: CGPoint(x: 137, y: 580), control2: CGPoint(x: 128, y: 554))
            path.addCurve(to: CGPoint(x: 255, y: 562), control1: CGPoint(x: 209, y: 512), control2: CGPoint(x: 231, y: 562))
            path.addCurve(to: CGPoint(x: 340, y: 532), control1: CGPoint(x: 282, y: 562), control2: CGPoint(x: 310, y: 512))
            path.addCurve(to: CGPoint(x: 411, y: 524), control1: CGPoint(x: 389, y: 566), control2: CGPoint(x: 380, y: 570))
            path.addLine(to: CGPoint(x: 512, y: 524))
            path.addLine(to: CGPoint(x: 512, y: 1024))
            path.addLine(to: CGPoint(x: 0, y: 1024))
            path.closeSubpath()
            return path.applying(.init(scaleX: rect.width / 512, y: rect.height / 1024))
        }
    }

    private var isGreen: Bool {
        if case .ink(.green) = option { return true }
        return false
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
