import SwiftUI

struct ContentView: View {
    private struct StatusChip: Equatable {
        let id = UUID()
        let title: String
        let systemImage: String
        let isDimmed: Bool
    }

    @State private var selection = ToolSelection()
    @State private var drag: SwitcherDrag?
    @State private var statusChip: StatusChip?
    @State private var menuPosition: CGPoint = .zero
    @State private var isMenuVisible = false
    @State private var canvasSize: CGSize = .zero
    @State private var canvasActions = CanvasSelectionActions()

    var body: some View {
        InfiniteCanvas(
            selection: selection,
            actions: canvasActions,
            onEdgeDrag: handleDrag,
            onStatusMessage: showStatus,
            onSelectionAnchorChange: { anchor, animated in
                if let anchor {
                    if isMenuVisible && animated {
                        withAnimation(.spring(duration: 0.26, bounce: 0.25)) {
                            menuPosition = anchor
                        }
                    } else {
                        var t = Transaction()
                        t.disablesAnimations = true
                        withTransaction(t) {
                            menuPosition = anchor
                        }
                        if !isMenuVisible {
                            isMenuVisible = true
                        }
                    }
                } else {
                    isMenuVisible = false
                }
            }
        )
        .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = $0 }
        .overlay(alignment: .topLeading) {
            let width = max(canvasSize.width, 140)
            let height = max(canvasSize.height, 88)
            let clampedX = min(max(menuPosition.x, 70), width - 70)
            let clampedY = min(max(menuPosition.y, 44), height - 44)
            HStack(spacing: 4) {
                Button {
                    canvasActions.copy?()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }

                Divider()
                    .frame(height: 16)
                    .overlay(.white.opacity(0.16))

                Button {
                    canvasActions.delete?()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background {
                Capsule().fill(
                    LinearGradient(
                        colors: [.white.opacity(0.18), .white.opacity(0.05), .white.opacity(0.12)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            }
            .glassEffect(.clear, in: .capsule)
            .overlay {
                Capsule().strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.28), .white.opacity(0.04), .white.opacity(0.16)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
            }
            .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
            .frame(width: 98, height: 40)
            .scaleEffect(isMenuVisible ? 1 : 0.65, anchor: .top)
            .opacity(isMenuVisible ? 1 : 0)
            .animation(.spring(duration: 0.26, bounce: 0.25), value: isMenuVisible)
            .offset(x: clampedX - 49, y: clampedY - 20)
            .allowsHitTesting(isMenuVisible)
        }
        .overlay {
            ToolSwitcher(drag: drag, committedSelection: selection)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .clipped()
                .allowsHitTesting(false)
                .accessibilityHidden(drag == nil)
        }
            .overlay(alignment: .top) {
                if let statusChip {
                    HStack(spacing: 7) {
                        Image(systemName: statusChip.systemImage)
                            .font(.system(size: 13, weight: .semibold))
                        Text(statusChip.title)
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(statusChip.isDimmed ? 0.36 : 0.92))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background {
                        Capsule().fill(
                            LinearGradient(
                                colors: [.white.opacity(0.18), .white.opacity(0.05), .white.opacity(0.12)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    }
                    .glassEffect(.clear, in: .capsule)
                    .overlay {
                        Capsule().strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.28), .white.opacity(0.04), .white.opacity(0.16)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.75
                        )
                    }
                    .opacity(statusChip.isDimmed ? 0.65 : 1)
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                    .padding(.top, 24)
                    .allowsHitTesting(false)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                    .id(statusChip.id)
                }
            }
            .animation(.spring(duration: 0.3, bounce: 0.25), value: statusChip)
            .task(id: statusChip?.id) {
                guard let current = statusChip else { return }
                try? await Task.sleep(for: .milliseconds(1150))
                if !Task.isCancelled, statusChip?.id == current.id {
                    statusChip = nil
                }
            }
            .ignoresSafeArea()
            .statusBarHidden(true)
    }

    private func showStatus(_ title: String, _ systemImage: String, _ isDimmed: Bool) {
        statusChip = StatusChip(title: title, systemImage: systemImage, isDimmed: isDimmed)
    }

    private func handleDrag(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: gesture.view)
        if gesture.state == .began {
            let delta = gesture.translation(in: gesture.view)
            drag = SwitcherDrag(selection: selection, origin: CGPoint(x: point.x - delta.x, y: point.y - delta.y))
        }
        switch gesture.state {
        case .began, .changed:
            drag?.move(to: point)
        case .ended:
            guard var finished = drag else { return }
            finished.release(at: point, velocityY: gesture.velocity(in: gesture.view).y)
            selection = finished.selection
            guard finished.isCoasting else {
                drag = nil
                return
            }

            let released = finished
            withAnimation(.timingCurve(0.18, 0.65, 0.3, 1, duration: 0.42), completionCriteria: .removed) {
                drag = released
            } completion: {
                // A new edge drag can interrupt the glide.
                if drag?.id == released.id { drag = nil }
            }
        default:
            drag = nil
        }
    }
}

#Preview {
    ContentView()
        .preferredColorScheme(.dark)
}
