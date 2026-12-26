import SwiftUI

struct ContentView: View {
    @State private var lowered = false
    @State private var pull: CGFloat = 0
    @State private var lastMotion: (time: TimeInterval, velocity: CGFloat)?
    @State private var problem: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let notebookColors: [Color] = [
        Color(red: 0.16, green: 0.16, blue: 0.17), // Black
        Color(red: 0.88, green: 0.18, blue: 0.16), // Red
        Color(red: 0.94, green: 0.46, blue: 0.14), // Orange
        Color(red: 0.96, green: 0.78, blue: 0.16), // Yellow
        Color(red: 0.10, green: 0.56, blue: 0.40), // Green
        Color(red: 0.12, green: 0.42, blue: 0.86), // Blue
        Color(red: 0.62, green: 0.52, blue: 0.84)  // Lilac
    ]

    @State private var notebooks: [NotebookItem] = [
        NotebookItem(title: "CMSC132", tint: notebookColors[0]),
        NotebookItem(title: "CHEM135", tint: notebookColors[1]),
        NotebookItem(title: "FIRE120", tint: notebookColors[2]),
        NotebookItem(title: "MATH141", tint: notebookColors[3]),
        NotebookItem(title: "CMSC132", tint: notebookColors[4]),
        NotebookItem(title: "CHEM135", tint: notebookColors[5]),
        NotebookItem(title: "FIRE120", tint: notebookColors[6])
    ]
    @State private var pressedBookID: UUID?
    @State private var menuBookID: UUID?
    @State private var menuVisible = false
    @State private var menuShowingColors = false
    @State private var menuGeneration = 0
    @State private var dragBook: NotebookDrag?
    @State private var settlingBook: (id: UUID, center: CGPoint)?
    @State private var fadingBook: (id: UUID, center: CGPoint, opacity: Double)?
    @State private var activeGesture: BookGestureSession?
    @State private var rowGlobalFrame: CGRect = .zero
    @State private var trayGlobalFrame: CGRect = .zero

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
        if !down { dismissMenu() }
    }

    private func openMenu(for id: UUID) {
        menuGeneration += 1
        let gen = menuGeneration
        let wasMounted = menuBookID == id
        menuBookID = id
        menuShowingColors = false
        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.34, bounce: 0.24)
        if wasMounted {
            menuVisible = false
            withAnimation(anim) {
                menuVisible = true
            }
        } else {
            menuVisible = false
            DispatchQueue.main.async {
                guard menuGeneration == gen else { return }
                withAnimation(anim) {
                    menuVisible = true
                }
            }
        }
    }

    private func dismissMenu() {
        guard menuBookID != nil, menuVisible else {
            if !menuVisible {
                menuBookID = nil
                menuShowingColors = false
            }
            return
        }
        let closingGen = menuGeneration
        let anim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.26, bounce: 0.14)
        withAnimation(anim, completionCriteria: .removed) {
            menuVisible = false
        } completion: {
            if menuGeneration == closingGen, !menuVisible {
                menuBookID = nil
                menuShowingColors = false
            }
        }
    }

    private func insertionSlot(for drag: NotebookDrag, bookWidth: CGFloat, step: CGFloat, bookHeight: CGFloat) -> Int? {
        if abs(drag.offset.height) > bookHeight * 0.65 {
            return nil
        }
        let rowStartX = rowGlobalFrame.minX + 40
        let draggedCenterX = drag.originCenter.x + drag.offset.width
        let localX = draggedCenterX - rowStartX - bookWidth / 2
        let slot = Int((localX / step).rounded())
        return min(max(slot, 0), max(0, notebooks.count - 1))
    }

    private func visualSlot(for index: Int, drag: NotebookDrag?, insertionSlot: Int?) -> CGFloat {
        guard let drag else { return CGFloat(index) }
        if index == drag.sourceIndex { return CGFloat(index) }
        let otherIndex = index < drag.sourceIndex ? index : index - 1
        guard let insertionSlot else { return CGFloat(otherIndex) }
        return CGFloat(otherIndex < insertionSlot ? otherIndex : otherIndex + 1)
    }

    private func slotGlobalCenter(for index: Int, bookWidth: CGFloat, step: CGFloat, travel: CGFloat) -> CGPoint {
        CGPoint(
            x: rowGlobalFrame.minX + 40 + CGFloat(index) * step + bookWidth / 2,
            y: rowGlobalFrame.minY + travel / 2
        )
    }

    private func handleBookGesture(
        _ recognizer: UILongPressGestureRecognizer,
        item: NotebookItem,
        index: Int,
        slotCenter: CGPoint,
        bookWidth: CGFloat,
        bookHeight: CGFloat,
        step: CGFloat,
        travel: CGFloat
    ) {
        let point = recognizer.location(in: recognizer.view?.window)
        let now = CACurrentMediaTime()
        let spring: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)

        switch recognizer.state {
        case .began:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            settlingBook = nil
            activeGesture = BookGestureSession(
                id: item.id,
                sourceIndex: index,
                originCenter: slotCenter,
                startPoint: point,
                lastPoint: point,
                lastTime: now,
                velocity: .zero
            )
            withAnimation(spring) {
                pressedBookID = item.id
            }
            openMenu(for: item.id)

        case .changed:
            guard var session = activeGesture, session.id == item.id else { return }
            let dt = now - session.lastTime
            if dt > 0.002 {
                let vx = (point.x - session.lastPoint.x) / dt
                let vy = (point.y - session.lastPoint.y) / dt
                session.velocity = CGSize(
                    width: session.velocity.width * 0.35 + vx * 0.65,
                    height: session.velocity.height * 0.35 + vy * 0.65
                )
                session.lastPoint = point
                session.lastTime = now
            }
            activeGesture = session

            let delta = CGSize(width: point.x - session.startPoint.x, height: point.y - session.startPoint.y)
            if dragBook == nil {
                if hypot(delta.width, delta.height) >= 10 {
                    dismissMenu()
                    pressedBookID = nil
                    dragBook = NotebookDrag(
                        id: item.id,
                        sourceIndex: session.sourceIndex,
                        originCenter: session.originCenter,
                        offset: delta,
                        velocity: session.velocity
                    )
                }
            } else {
                var transaction = Transaction()
                transaction.isContinuous = true
                withTransaction(transaction) {
                    dragBook?.offset = delta
                    dragBook?.velocity = session.velocity
                }
            }

        case .ended:
            if let drag = dragBook, drag.id == item.id {
                let releaseCenter = CGPoint(
                    x: drag.originCenter.x + drag.offset.width,
                    y: drag.originCenter.y + drag.offset.height
                )
                guard lowered else {
                    // Canvas was pulled back up while holding the book: fade it out without reordering.
                    fadingBook = (id: item.id, center: releaseCenter, opacity: 1)
                    withAnimation(spring) {
                        dragBook = nil
                    }
                    pressedBookID = nil
                    activeGesture = nil
                    withAnimation(.easeOut(duration: 0.18), completionCriteria: .removed) {
                        fadingBook = (id: item.id, center: releaseCenter, opacity: 0)
                    } completion: {
                        if fadingBook?.id == item.id {
                            fadingBook = nil
                        }
                    }
                    return
                }

                let slot = insertionSlot(for: drag, bookWidth: bookWidth, step: step, bookHeight: bookHeight)
                    ?? {
                        let rowStartX = rowGlobalFrame.minX + 40
                        let draggedCenterX = drag.originCenter.x + drag.offset.width
                        let localX = draggedCenterX - rowStartX - bookWidth / 2
                        return min(max(Int((localX / step).rounded()), 0), max(0, notebooks.count - 1))
                    }()
                let targetCenter = slotGlobalCenter(for: slot, bookWidth: bookWidth, step: step, travel: travel)
                let remainingX = targetCenter.x - releaseCenter.x
                let remainingY = targetCenter.y - releaseCenter.y
                let dist = hypot(remainingX, remainingY)
                let speedAlong = dist > 1
                    ? (drag.velocity.width * remainingX + drag.velocity.height * remainingY) / dist
                    : 0
                let initialVelocity = dist > 1 ? min(28, max(-28, speedAlong / dist)) : 0

                let moving = notebooks.remove(at: drag.sourceIndex)
                notebooks.insert(moving, at: slot)
                settlingBook = (id: item.id, center: releaseCenter)
                dragBook = nil
                pressedBookID = nil
                activeGesture = nil

                let settleAnim: Animation = reduceMotion
                    ? .easeOut(duration: 0.14)
                    : .interpolatingSpring(duration: 0.46, bounce: 0.30, initialVelocity: initialVelocity)
                withAnimation(settleAnim, completionCriteria: .removed) {
                    settlingBook = (id: item.id, center: targetCenter)
                } completion: {
                    if settlingBook?.id == item.id {
                        settlingBook = nil
                    }
                }
            } else {
                withAnimation(spring) {
                    pressedBookID = nil
                }
                activeGesture = nil
            }

        default:
            withAnimation(spring) {
                pressedBookID = nil
                dragBook = nil
            }
            activeGesture = nil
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
            let step = bookWidth + horizontalSpacing
            let travel = min(geometry.size.height * 0.75, bookHeight + verticalPadding * 2)
            let offset = (lowered ? travel : 0) + pull
            let radius = 30 * min(1, offset / max(1, travel))
            let totalRowWidth = CGFloat(notebooks.count) * bookWidth
                + CGFloat(max(0, notebooks.count - 1)) * horizontalSpacing + 80
            let activeInsertion = dragBook.flatMap {
                insertionSlot(for: $0, bookWidth: bookWidth, step: step, bookHeight: bookHeight)
            }
            let slotAnimation: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)

            // The exposed area owns its scroll gestures independently of the tray.
            ScrollView(.horizontal) {
                ZStack(alignment: .leading) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if menuVisible { dismissMenu() }
                        }

                    ForEach(Array(notebooks.enumerated()), id: \.element.id) { index, item in
                        let isFloating = dragBook?.id == item.id || settlingBook?.id == item.id
                        let slot = visualSlot(for: index, drag: dragBook, insertionSlot: activeInsertion)
                        let center = slotGlobalCenter(for: index, bookWidth: bookWidth, step: step, travel: travel)
                        let isFocused = pressedBookID == item.id || (menuBookID == item.id && menuVisible)

                        NotebookCard(title: item.title, tint: item.tint, width: bookWidth)
                            .frame(width: bookWidth, height: bookHeight)
                            .contentShape(Rectangle())
                            .scaleEffect(isFocused && !reduceMotion ? 1.05 : 1)
                            .shadow(color: .black.opacity(isFocused ? 0.45 : 0), radius: isFocused ? 10 : 0, y: isFocused ? 6 : 0)
                            .opacity(isFloating ? 0 : 1)
                            .transaction { if isFloating { $0.disablesAnimations = true } }
                            .overlay {
                                NotebookGestureOverlay(
                                    onTap: {
                                        if menuVisible { dismissMenu() }
                                    },
                                    onLongPress: { recognizer in
                                        handleBookGesture(
                                            recognizer,
                                            item: item,
                                            index: index,
                                            slotCenter: center,
                                            bookWidth: bookWidth,
                                            bookHeight: bookHeight,
                                            step: step,
                                            travel: travel
                                        )
                                    }
                                )
                            }
                            .offset(x: 40 + slot * step)
                            .animation(slotAnimation, value: slot)
                    }
                }
                .frame(width: max(geometry.size.width, totalRowWidth), height: travel, alignment: .leading)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rowGlobalFrame = $0 }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.always, axes: .horizontal)
            .scrollDisabled(pressedBookID != nil || dragBook != nil)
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
                            .onTapGesture {
                                if menuVisible {
                                    dismissMenu()
                                } else {
                                    settle(false, travel: travel)
                                }
                            }
                            .gesture(ReturnPan { track($0, travel: travel) })
                            .accessibilityLabel("Return to canvas")
                    }
                }
                .modifier(TrayOffset(y: offset))
                .accessibilityAction(named: "Slide canvas down") { settle(true, travel: travel) }

            if let menuID = menuBookID,
               let index = notebooks.firstIndex(where: { $0.id == menuID }) {
                let globalCenter = slotGlobalCenter(for: index, bookWidth: bookWidth, step: step, travel: travel)
                let localX = globalCenter.x - trayGlobalFrame.minX
                let localBottomY = globalCenter.y - trayGlobalFrame.minY + bookHeight / 2
                let menuWidth: CGFloat = menuShowingColors ? 352 : 208
                let pointerSize: CGFloat = 10
                let gap: CGFloat = 6
                let menuOriginX = min(max(localX - menuWidth / 2, 16), max(16, geometry.size.width - menuWidth - 16))
                let menuOriginY = localBottomY + gap
                let pointerX = min(max(localX - menuOriginX, 44), menuWidth - 44)
                let anchor = UnitPoint(x: pointerX / menuWidth, y: 0)
                let switchAnim: Animation = reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.46, bounce: 0.30)

                ZStack(alignment: .topLeading) {
                    Color.clear
                    NotebookContextMenu(
                        menuWidth: menuWidth,
                        pointerX: pointerX,
                        pointerSize: pointerSize,
                        showingColors: menuShowingColors,
                        colors: Self.notebookColors,
                        selectedColor: notebooks[index].tint,
                        reduceMotion: reduceMotion,
                        onRecolor: {
                            withAnimation(switchAnim) {
                                menuShowingColors = true
                            }
                        },
                        onSelectColor: { color in
                            if let current = notebooks.firstIndex(where: { $0.id == menuID }) {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    notebooks[current].tint = color
                                }
                            }
                            dismissMenu()
                        },
                        dismiss: dismissMenu
                    )
                    .scaleEffect(menuVisible ? 1 : (reduceMotion ? 0.94 : 0.01), anchor: anchor)
                    .opacity(menuVisible ? 1 : 0)
                    .offset(x: menuOriginX, y: menuOriginY)
                }
                .allowsHitTesting(menuVisible)
                .zIndex(50)
            }

            if let drag = dragBook,
               let item = notebooks.first(where: { $0.id == drag.id }) {
                let localCenter = CGPoint(
                    x: drag.originCenter.x + drag.offset.width - trayGlobalFrame.minX,
                    y: drag.originCenter.y + drag.offset.height - trayGlobalFrame.minY
                )
                NotebookCard(title: item.title, tint: item.tint, width: bookWidth)
                    .frame(width: bookWidth, height: bookHeight)
                    .scaleEffect(reduceMotion ? 1.0 : 1.10)
                    .shadow(color: .black.opacity(0.55), radius: 18, y: 12)
                    .position(localCenter)
                    .allowsHitTesting(false)
                    .zIndex(100)
            } else if let settling = settlingBook,
                      let item = notebooks.first(where: { $0.id == settling.id }) {
                let localCenter = CGPoint(
                    x: settling.center.x - trayGlobalFrame.minX,
                    y: settling.center.y - trayGlobalFrame.minY
                )
                NotebookCard(title: item.title, tint: item.tint, width: bookWidth)
                    .frame(width: bookWidth, height: bookHeight)
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                    .position(localCenter)
                    .allowsHitTesting(false)
                    .zIndex(100)
            } else if let fading = fadingBook,
                      let item = notebooks.first(where: { $0.id == fading.id }) {
                let localCenter = CGPoint(
                    x: fading.center.x - trayGlobalFrame.minX,
                    y: fading.center.y - trayGlobalFrame.minY
                )
                NotebookCard(title: item.title, tint: item.tint, width: bookWidth)
                    .frame(width: bookWidth, height: bookHeight)
                    .opacity(fading.opacity)
                    .position(localCenter)
                    .allowsHitTesting(false)
                    .zIndex(100)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { trayGlobalFrame = $0 }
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

private struct NotebookItem: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var tint: Color
}

private struct NotebookDrag: Equatable {
    let id: UUID
    let sourceIndex: Int
    let originCenter: CGPoint
    var offset: CGSize
    var velocity: CGSize
}

private struct BookGestureSession {
    let id: UUID
    let sourceIndex: Int
    let originCenter: CGPoint
    let startPoint: CGPoint
    var lastPoint: CGPoint
    var lastTime: TimeInterval
    var velocity: CGSize
}

private struct NotebookGestureOverlay: UIViewRepresentable {
    let onTap: () -> Void
    let onLongPress: (UILongPressGestureRecognizer) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: () -> Void
        var onLongPress: (UILongPressGestureRecognizer) -> Void

        init(onTap: @escaping () -> Void, onLongPress: @escaping (UILongPressGestureRecognizer) -> Void) {
            self.onTap = onTap
            self.onLongPress = onLongPress
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            if recognizer.state == .ended {
                onTap()
            }
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            onLongPress(recognizer)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap, onLongPress: onLongPress)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.28
        longPress.allowableMovement = 20
        longPress.delegate = context.coordinator

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.require(toFail: longPress)
        tap.delegate = context.coordinator

        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onLongPress = onLongPress
    }
}

private nonisolated struct PopoverBubbleShape: InsettableShape {
    var pointerX: CGFloat
    let pointerSize: CGFloat
    var cornerRadius: CGFloat = 16
    var insetAmount: CGFloat = 0

    var animatableData: CGFloat {
        get { pointerX }
        set { pointerX = newValue }
    }

    func inset(by amount: CGFloat) -> PopoverBubbleShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let bodyRect = CGRect(
            x: r.minX,
            y: r.minY + pointerSize,
            width: r.width,
            height: max(0, r.height - pointerSize)
        )
        let radius = min(cornerRadius, min(bodyRect.width, bodyRect.height) / 2)
        let pHalfWidth: CGFloat = 10
        let px = min(max(r.minX + pointerX, bodyRect.minX + radius + pHalfWidth), bodyRect.maxX - radius - pHalfWidth)

        var path = Path()
        path.move(to: CGPoint(x: bodyRect.minX + radius, y: bodyRect.minY))
        path.addLine(to: CGPoint(x: px - pHalfWidth, y: bodyRect.minY))
        path.addQuadCurve(
            to: CGPoint(x: px - 1.5, y: r.minY),
            control: CGPoint(x: px - pHalfWidth * 0.36, y: bodyRect.minY - pointerSize * 0.5)
        )
        path.addQuadCurve(
            to: CGPoint(x: px + 1.5, y: r.minY),
            control: CGPoint(x: px, y: r.minY - 1.5)
        )
        path.addQuadCurve(
            to: CGPoint(x: px + pHalfWidth, y: bodyRect.minY),
            control: CGPoint(x: px + pHalfWidth * 0.36, y: bodyRect.minY - pointerSize * 0.5)
        )
        path.addLine(to: CGPoint(x: bodyRect.maxX - radius, y: bodyRect.minY))
        path.addArc(
            center: CGPoint(x: bodyRect.maxX - radius, y: bodyRect.minY + radius),
            radius: radius, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false
        )
        path.addLine(to: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY - radius))
        path.addArc(
            center: CGPoint(x: bodyRect.maxX - radius, y: bodyRect.maxY - radius),
            radius: radius, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false
        )
        path.addLine(to: CGPoint(x: bodyRect.minX + radius, y: bodyRect.maxY))
        path.addArc(
            center: CGPoint(x: bodyRect.minX + radius, y: bodyRect.maxY - radius),
            radius: radius, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false
        )
        path.addLine(to: CGPoint(x: bodyRect.minX, y: bodyRect.minY + radius))
        path.addArc(
            center: CGPoint(x: bodyRect.minX + radius, y: bodyRect.minY + radius),
            radius: radius, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

private struct NotebookContextMenu: View {
    let menuWidth: CGFloat
    let pointerX: CGFloat
    let pointerSize: CGFloat
    let showingColors: Bool
    let colors: [Color]
    let selectedColor: Color
    let reduceMotion: Bool
    let onRecolor: () -> Void
    let onSelectColor: (Color) -> Void
    let dismiss: () -> Void

    var body: some View {
        let shape = PopoverBubbleShape(pointerX: pointerX, pointerSize: pointerSize, cornerRadius: 32)
        let contentTransition: AnyTransition = reduceMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity)

        ZStack {
            if showingColors {
                HStack(spacing: 0) {
                    ForEach(colors.indices, id: \.self) { idx in
                        colorSwatch(colors[idx])
                    }
                }
                .transition(contentTransition)
            } else {
                HStack(spacing: 0) {
                    menuButton("Rename", systemImage: "pencil", action: dismiss)
                    menuButton("Recolor", systemImage: "paintpalette", action: onRecolor)
                    menuButton("Archive", systemImage: "archivebox", action: dismiss)
                    menuButton("Delete", systemImage: "trash", destructive: true, action: dismiss)
                }
                .transition(contentTransition)
            }
        }
        .padding(8)
        .frame(width: menuWidth, height: 64)
        .clipped()
        .padding(.top, pointerSize)
        .background {
            shape.fill(
                LinearGradient(
                    colors: [.white.opacity(0.16), .white.opacity(0.05), .white.opacity(0.11)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        }
        .glassEffect(.clear, in: shape)
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    colors: [.white.opacity(0.28), .white.opacity(0.05), .white.opacity(0.16)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.75
            )
        }
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }

    private func menuButton(_ label: String, systemImage: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(destructive ? Color(red: 1, green: 0.38, blue: 0.38) : .white.opacity(0.92))
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func colorSwatch(_ color: Color) -> some View {
        let isSelected = color == selectedColor
        return Button {
            onSelectColor(color)
        } label: {
            Circle()
                .fill(color.gradient)
                .overlay {
                    Circle().strokeBorder(.white.opacity(isSelected ? 0.95 : 0.36), lineWidth: isSelected ? 2 : 0.8)
                }
                .shadow(color: color.opacity(0.32), radius: 5)
                .frame(width: 32, height: 32)
                .scaleEffect(isSelected ? 1.10 : 1.0)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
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
