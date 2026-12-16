import SwiftUI

@Observable
final class CanvasMenuModel {
    var selectionBox: CGRect?
    var selectionColor: InkColor?
    var hasRecolorableSelection = false
    var pastePoint: CGPoint?
}

struct ToolMenuHitTarget: UIViewRepresentable {
    let register: (UIView) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        register(view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        register(view)
    }
}

final class ToolMenuTargets<Item: Hashable> {
    private final class Target {
        weak var view: UIView?

        init(_ view: UIView) {
            self.view = view
        }
    }

    private var targets: [Item: Target] = [:]
    var items: [Item] { Array(targets.keys) }

    func register(_ view: UIView, for item: Item) {
        if targets[item]?.view !== view {
            targets[item] = Target(view)
        }
    }

    func frame(for item: Item) -> CGRect? {
        guard let view = targets[item]?.view, let window = view.window,
              let screen = window.windowScene?.screen, !view.bounds.isEmpty else { return nil }
        return window.convert(view.convert(view.bounds, to: window), to: screen.coordinateSpace)
    }

    func closest(to point: CGPoint, among items: [Item]) -> Item? {
        var nearest: Item?
        var bestDistanceSquared = CGFloat.infinity
        for item in items {
            guard let frame = frame(for: item) else { continue }
            let dx = point.x - frame.midX
            let dy = point.y - frame.midY
            let distanceSquared = dx * dx + dy * dy
            if distanceSquared < bestDistanceSquared {
                nearest = item
                bestDistanceSquared = distanceSquared
            }
        }
        return nearest
    }
}

struct SwatchCirclesRow<Choice: Hashable>: View {
    let choices: [Choice]
    let selected: Choice?
    let circleSize: CGFloat
    let ringSize: CGFloat
    let hitSize: CGFloat
    let spacing: CGFloat
    let colorForChoice: (Choice, Bool) -> UIColor
    let labelForChoice: (Choice, Bool) -> String
    var hovered: ((Choice) -> Bool)? = nil
    var registerChoiceTarget: ((Choice, UIView) -> Void)? = nil
    let onSelect: (Choice) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: spacing) {
            ForEach(choices, id: \.self) { choice in
                let isSelected = selected == choice
                let isHovered = hovered?(choice) ?? false
                Button {
                    onSelect(choice)
                } label: {
                    ZStack {
                        if isSelected || isHovered {
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.75), lineWidth: 2)
                                .frame(width: ringSize, height: ringSize)
                        }
                        Circle()
                            .fill(Color(uiColor: colorForChoice(choice, isDark)))
                            .overlay {
                                Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                            }
                            .frame(width: circleSize, height: circleSize)
                    }
                    .frame(width: hitSize, height: hitSize)
                    .background {
                        Circle().fill(Color.primary.opacity(isHovered ? 0.16 : 0))
                    }
                    .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .background {
                    if let registerChoiceTarget {
                        ToolMenuHitTarget { registerChoiceTarget(choice, $0) }
                    }
                }
                .accessibilityLabel(labelForChoice(choice, isDark))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

struct InkColorCircles: View {
    let selectedColor: InkColor?
    let circleSize: CGFloat
    let ringSize: CGFloat
    let hitSize: CGFloat
    let spacing: CGFloat
    var hovered: ((InkColor) -> Bool)? = nil
    var registerChoiceTarget: ((InkColor, UIView) -> Void)? = nil
    let onSelect: (InkColor) -> Void

    var body: some View {
        SwatchCirclesRow(
            choices: InkColor.allCases,
            selected: selectedColor,
            circleSize: circleSize,
            ringSize: ringSize,
            hitSize: hitSize,
            spacing: spacing,
            colorForChoice: { $0.uiColor(dark: $1) },
            labelForChoice: { choice, isDark in
                choice == .adaptive ? (isDark ? "White" : "Black") : choice.title
            },
            hovered: hovered,
            registerChoiceTarget: registerChoiceTarget,
            onSelect: onSelect
        )
    }
}

struct HighlighterColorCircles: View {
    let selectedColor: HighlighterColor?
    let circleSize: CGFloat
    let ringSize: CGFloat
    let hitSize: CGFloat
    let spacing: CGFloat
    var hovered: ((HighlighterColor) -> Bool)? = nil
    var registerChoiceTarget: ((HighlighterColor, UIView) -> Void)? = nil
    let onSelect: (HighlighterColor) -> Void

    var body: some View {
        SwatchCirclesRow(
            choices: HighlighterColor.allCases,
            selected: selectedColor,
            circleSize: circleSize,
            ringSize: ringSize,
            hitSize: hitSize,
            spacing: spacing,
            colorForChoice: { $0.swatchColor(dark: $1) },
            labelForChoice: { choice, _ in choice.title },
            hovered: hovered,
            registerChoiceTarget: registerChoiceTarget,
            onSelect: onSelect
        )
    }
}

struct LassoSelectionMenu: View {
    let selectedColor: InkColor?
    let showColorOptions: Bool
    let onSelectColor: (InkColor) -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            if showColorOptions {
                InkColorCircles(
                    selectedColor: selectedColor,
                    circleSize: 22,
                    ringSize: 28,
                    hitSize: 34,
                    spacing: 2,
                    onSelect: onSelectColor
                )
                GlassMenuDivider()
            }
            GlassIconButton(icon: "doc.on.doc", label: "Copy", action: onCopy)
            GlassIconButton(icon: "trash", label: "Delete", action: onDelete)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular.interactive(), in: .capsule)
        .fixedSize()
    }
}

struct LongPressMenu: View {
    let canPaste: Bool
    let onPaste: () -> Void

    var body: some View {
        GlassIconButton(icon: "doc.on.clipboard", label: "Paste", disabled: !canPaste, action: onPaste)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .glassEffect(.regular.interactive(), in: .capsule)
            .fixedSize()
    }
}

struct WorkbookActionsMenu: View {
    let onPaste: () -> Void
    let onSolution: () -> Void

    var body: some View {
        HStack(spacing: 3) {
            GlassIconButton(icon: "doc.on.clipboard", label: "Paste", disabled: !HandwritingClipboard.shared.hasInk, action: onPaste)
            GlassIconButton(icon: "doc.text", label: "Show Answer Key", action: onSolution)
        }
        .padding(7)
        .glassEffect(.regular.interactive(), in: .capsule)
        .fixedSize()
    }
}

private struct GlassMenuDivider: View {
    var body: some View {
        Rectangle()
            .fill(.primary.opacity(0.14))
            .frame(width: 1, height: 22)
            .padding(.horizontal, 4)
            .accessibilityHidden(true)
    }
}

private struct GlassIconButton: View {
    let icon: String
    let label: String
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 34)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.34 : 1)
        .accessibilityLabel(label)
    }
}
