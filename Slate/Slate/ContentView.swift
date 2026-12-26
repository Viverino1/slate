import SwiftUI

struct ContentView: View {
    @State private var lowered = false
    @State private var pull: CGFloat = 0
    @State private var lastMotion: (time: TimeInterval, velocity: CGFloat)?
    @State private var problem: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let notebookCount = 32

    private static let notebookCovers: [UIImage] = {
        let template = UIImage(resource: .notebookCover)
        let coverHueRange: ClosedRange<CGFloat> = 0.45...0.80

        let specs: [(hueShift: CGFloat, saturationScale: CGFloat, valueScale: CGFloat)] = [
            (0,      0,    0.24), // Black
            (-0.605, 0.92, 1.02), // Red
            (-0.540, 0.95, 1.08), // Orange
            (-0.470, 0.92, 1.16), // Yellow
            (-0.155, 0.90, 0.92), // Green
            (0,      1.00, 1.00), // Blue
            (0.115,  0.46, 1.06)  // Lilac
        ]

        return specs.map { spec in
            recolorHardcover(
                template,
                hueShift: spec.hueShift,
                saturationScale: spec.saturationScale,
                hueRange: coverHueRange,
                valueTransform: { min(1, $0 * spec.valueScale) }
            )
        }
    }()

    private static func recolorHardcover(
        _ source: UIImage,
        hueShift: CGFloat,
        saturationScale: CGFloat = 1,
        hueRange: ClosedRange<CGFloat>? = nil,
        valueTransform: ((CGFloat) -> CGFloat)? = nil
    ) -> UIImage {
        guard let cgImage = source.cgImage else { return source }
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return source }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        for offset in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            let a = pixels[offset + 3]
            guard a > 0 else { continue }
            let invA = 1.0 / CGFloat(a)
            let r = CGFloat(pixels[offset]) * invA
            let g = CGFloat(pixels[offset + 1]) * invA
            let b = CGFloat(pixels[offset + 2]) * invA

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let delta = maxC - minC
            guard maxC > 0.06, delta > 0 else { continue }
            let saturation = delta / maxC

            var hue: CGFloat
            if maxC == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                hue = (b - r) / delta + 2
            } else {
                hue = (r - g) / delta + 4
            }
            hue /= 6
            if hue < 0 { hue += 1 }

            if let hueRange, !hueRange.contains(hue) { continue }
            let satLow: CGFloat = hueRange != nil ? 0.10 : 0.22
            let satHigh: CGFloat = hueRange != nil ? 0.22 : 0.30
            guard saturation > satLow else { continue }
            let tSat = min(1, max(0, (saturation - satLow) / (satHigh - satLow)))
            let blend = tSat * tSat * (3 - 2 * tSat)

            var shiftedHue = (hue + hueShift).truncatingRemainder(dividingBy: 1)
            if shiftedHue < 0 { shiftedHue += 1 }

            let newSaturation = min(1, max(0, saturation * saturationScale))
            let newValue = min(1, max(0, valueTransform?(maxC) ?? maxC))

            let h6 = shiftedHue * 6
            let sector = Int(floor(h6))
            let f = h6 - CGFloat(sector)
            let p = newValue * (1 - newSaturation)
            let q = newValue * (1 - newSaturation * f)
            let t = newValue * (1 - newSaturation * (1 - f))

            let nr, ng, nb: CGFloat
            switch sector % 6 {
            case 0: (nr, ng, nb) = (newValue, t, p)
            case 1: (nr, ng, nb) = (q, newValue, p)
            case 2: (nr, ng, nb) = (p, newValue, t)
            case 3: (nr, ng, nb) = (p, q, newValue)
            case 4: (nr, ng, nb) = (t, p, newValue)
            default: (nr, ng, nb) = (newValue, p, q)
            }

            let outR = r + (nr - r) * blend
            let outG = g + (ng - g) * blend
            let outB = b + (nb - b) * blend

            let alphaScale = CGFloat(a)
            pixels[offset] = UInt8(clamping: Int((outR * alphaScale).rounded()))
            pixels[offset + 1] = UInt8(clamping: Int((outG * alphaScale).rounded()))
            pixels[offset + 2] = UInt8(clamping: Int((outB * alphaScale).rounded()))
        }

        guard let output = context.makeImage() else { return source }
        return UIImage(cgImage: output, scale: source.scale, orientation: source.imageOrientation)
    }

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
            let travel = geometry.size.height * 0.52
            let bookWidth: CGFloat = 136
            let horizontalSpacing: CGFloat = 46
            let verticalSpacing: CGFloat = 28
            let availableWidth = geometry.size.width * 0.92
            let columnCount = max(1, Int((availableWidth + horizontalSpacing) / (bookWidth + horizontalSpacing)))
            let gridWidth = min(availableWidth, CGFloat(columnCount) * bookWidth + CGFloat(max(0, columnCount - 1)) * horizontalSpacing)
            let columns = Array(repeating: GridItem(.flexible(), spacing: horizontalSpacing), count: columnCount)
            let offset = (lowered ? travel : 0) + pull
            let radius = 30 * min(1, offset / max(1, travel))

            // The exposed area owns its scroll gestures independently of the tray.
            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: verticalSpacing) {
                    ForEach(0..<Self.notebookCount, id: \.self) { index in
                        let cover = Self.notebookCovers[index % Self.notebookCovers.count]
                        Image(uiImage: cover)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: gridWidth, alignment: .topLeading)
                .padding(.vertical, 28)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .scrollBounceBehavior(.always, axes: .vertical)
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
