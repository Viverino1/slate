import SwiftUI

struct ContentView: View {
    @State private var lowered = false
    @State private var pull: CGFloat = 0
    @State private var lastMotion: (time: TimeInterval, velocity: CGFloat)?
    @State private var problem: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let notebookCount = 32

    private static let notebookTitles: [String] = [
        "CMSC132", "CHEM135", "FIRE120", "MATH141"
    ]

    private static let notebookTints: [Color] = [
        Color(red: 0.16, green: 0.16, blue: 0.17), // Black
        Color(red: 0.88, green: 0.18, blue: 0.16), // Red
        Color(red: 0.94, green: 0.46, blue: 0.14), // Orange
        Color(red: 0.96, green: 0.78, blue: 0.16), // Yellow
        Color(red: 0.10, green: 0.56, blue: 0.40), // Green
        Color(red: 0.12, green: 0.42, blue: 0.86), // Blue
        Color(red: 0.62, green: 0.52, blue: 0.84)  // Lilac
    ]

    // Continue using the last open drawing without altering any other saved files.
    private static let canvasURL: URL = {
        struct PreviousSession: Decodable { let activeID: UUID }
        let directory = URL.applicationSupportDirectory
        if let data = try? Data(contentsOf: directory.appending(path: "Library.json")),
           let session = try? JSONDecoder().decode(PreviousSession.self, from: data) {
            return directory.appending(path: session.activeID.uuidString + ".canvas")
        }
        return directory.appending(path: "Slate.canvas")
    }()

    private func settle(_ down: Bool, travel: CGFloat, velocity: CGFloat = 0) {
        let remaining = (down ? travel : 0) - ((lowered ? travel : 0) + pull)
        // SwiftUI takes velocity in multiples of the distance left to animate.
        let speed = abs(remaining) > 1 ? min(36, max(-36, velocity / remaining)) : 0
        let motion: Animation = reduceMotion ? .easeOut(duration: 0.12)
            : .interpolatingSpring(duration: 0.46, bounce: down ? 0.24 : 0.08, initialVelocity: speed)
        withAnimation(motion) {
            lowered = down
            pull = 0
        }
    }

    private func track(_ pan: UIPanGestureRecognizer, travel: CGFloat) {
        // Measure in window coordinates because the canvas itself moves.
        updatePull(pan.state, y: pan.translation(in: pan.view?.window).y,
                   velocity: pan.velocity(in: pan.view?.window).y, travel: travel)
    }

    private func updatePull(_ state: UIGestureRecognizer.State, y: CGFloat, velocity: CGFloat, travel: CGFloat) {
        let start = lowered ? travel : 0
        let now = CACurrentMediaTime()
        switch state {
        case .began, .changed:
            lastMotion = (now, velocity)
            let position = max(0, start + y)
            let excess = max(0, position - travel)
            // More resistance as the tray stretches, with a bounded amount of extra travel.
            let limit = max(1, travel * 0.22)
            let stretch = limit * excess / (limit + excess)
            let displacement = min(position, travel) + stretch - start
            var transaction = Transaction()
            transaction.isContinuous = true
            withTransaction(transaction) { pull = displacement }
        case .ended:
            // A staggered three-finger lift can leave UIKit's final sample nearly stationary.
            var release = velocity
            if let lastMotion, now - lastMotion.time < 0.05,
               abs(release) < 80, abs(lastMotion.velocity) > 300 {
                release = lastMotion.velocity
            }
            lastMotion = nil
            let direction: CGFloat = lowered ? -1 : 1
            let projected = direction * (y + release * 0.14)
            let change = direction * y >= 24 && projected > travel * 0.4
            let excess = max(0, pull + start - travel)
            let slope = 1 - excess / max(1, travel * 0.22)
            settle(change ? !lowered : lowered, travel: travel, velocity: release * slope * slope)
        default:
            lastMotion = nil
            settle(lowered, travel: travel)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let bookWidth: CGFloat = 136
            let bookHeight = bookWidth * (373.0 / 259.0)
            let verticalPadding: CGFloat = 28
            let horizontalSpacing: CGFloat = 46
            let travel = min(geometry.size.height * 0.75, bookHeight + verticalPadding * 2)
            let offset = (lowered ? travel : 0) + pull
            let radius = 30 * min(1, offset / max(1, travel))

            // The exposed area owns its scroll gestures independently of the tray.
            ScrollView(.horizontal) {
                LazyHStack(spacing: horizontalSpacing) {
                    ForEach(0..<Self.notebookCount, id: \.self) { index in
                        let tint = Self.notebookTints[index % Self.notebookTints.count]
                        let title = Self.notebookTitles[index % Self.notebookTitles.count]
                        NotebookCard(title: title, tint: tint, width: bookWidth)
                            .frame(width: bookWidth, height: bookHeight)
                    }
                }
                .padding(.horizontal, 40)
                .frame(height: travel)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.always, axes: .horizontal)
            .frame(height: travel)
            .background(.black)
            .allowsHitTesting(lowered)

            CanvasSurface(url: Self.canvasURL, reveal: { track($0, travel: travel) },
                          onError: { problem = $0 })
                .clipShape(.rect(cornerRadius: radius, style: .circular))
                .overlay(alignment: .top) {
                    CanvasRim(radius: radius)
                        .opacity(min(1, offset / 48))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .allowsHitTesting(!lowered)
                .overlay {
                    if lowered {
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { settle(false, travel: travel) }
                            .gesture(ReturnPan { track($0, travel: travel) })
                            .accessibilityLabel("Return to canvas")
                    }
                }
                .modifier(TrayOffset(y: offset))
                .accessibilityAction(named: "Slide canvas down") { settle(true, travel: travel) }
        }
        .background(.black)
        .clipped()
        .ignoresSafeArea()
        .statusBarHidden(true)
        .alert("Slate", isPresented: Binding(get: { problem != nil },
                                             set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(problem ?? "") }
    }
}

private struct NotebookCard: View {
    let title: String
    let tint: Color
    let width: CGFloat

    var body: some View {
        ZStack(alignment: .top) {
            Image(.notebookPages)
                .resizable()
                .interpolation(.high)
            Image(.notebookCover)
                .resizable()
                .interpolation(.high)
                .colorMultiply(tint)

            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color(white: 0.14))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .frame(width: width * 0.48)
                .background {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color(red: 0.94, green: 0.92, blue: 0.87))
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(.black.opacity(0.14), lineWidth: 0.5)
                        }
                        .shadow(color: .black.opacity(0.24), radius: 1.5, y: 1)
                }
                .offset(x: -width * 0.033, y: width * 0.30)
        }
        .scaledToFit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

// Keep the bottom edge covered if the spring overshoots full screen.
private struct TrayOffset: GeometryEffect {
    var y: CGFloat
    var animatableData: CGFloat {
        get { y }
        set { y = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 0, y: max(0, y)))
    }
}

private struct CanvasRim: View {
    let radius: CGFloat

    var body: some View {
        let edge = RoundedRectangle(cornerRadius: radius, style: .circular)
        Color.clear
            .glassEffect(.regular, in: edge)
            .mask(edge.strokeBorder(lineWidth: 1))
            .frame(height: 80)
            .mask(alignment: .top) {
                LinearGradient(stops: [
                    .init(color: .white, location: 0.5),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .frame(height: 36)
            }
            .overlay(alignment: .top) {
                Capsule()
                    .fill(.white.opacity(0.30))
                    .frame(width: 60, height: 4)
                    .padding(.top, 11)
            }
    }
}

private struct ReturnPan: UIGestureRecognizerRepresentable {
    let update: (UIPanGestureRecognizer) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 3
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        update(recognizer)
    }
}

private struct CanvasSurface: View {
    let url: URL
    let reveal: (UIPanGestureRecognizer) -> Void
    let onError: (String) -> Void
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
            url: url, reveal: reveal, onError: onError,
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
