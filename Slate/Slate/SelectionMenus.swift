import SwiftUI

@Observable
final class CanvasMenuModel {
    var selectionBox: CGRect?
    var selectionColor: InkColor?
    var hasSelectedInkStrokes = false
    var pastePoint: CGPoint?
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
    let onSelect: (Choice) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: spacing) {
            ForEach(choices, id: \.self) { choice in
                let isSelected = selected == choice
                Button {
                    onSelect(choice)
                } label: {
                    ZStack {
                        if isSelected {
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
                    .contentShape(.circle)
                }
                .buttonStyle(.plain)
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
            onSelect: onSelect
        )
    }
}

struct LassoSelectionMenu: View {
    let selectedColor: InkColor?
    let showColorOptions: Bool
    let onSelectColor: (InkColor) -> Void
    let onCopy: () -> Void
    let onDuplicate: () -> Void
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
            GlassIconButton(icon: "plus.square.on.square", label: "Duplicate", action: onDuplicate)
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
    let isImportingPDF: Bool
    let canFit: Bool
    let onPaste: () -> Void
    let onImportPDF: () -> Void
    let onFitToInk: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            GlassIconButton(icon: "doc.on.clipboard", label: "Paste", disabled: !canPaste, action: onPaste)
            GlassIconButton(icon: "doc.badge.plus", label: "Import PDF", disabled: isImportingPDF, action: onImportPDF)
            GlassIconButton(icon: "viewfinder", label: "Fit to Ink", disabled: !canFit, action: onFitToInk)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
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
