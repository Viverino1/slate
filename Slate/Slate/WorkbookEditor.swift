import ImageIO
import PDFKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

nonisolated struct WorkbookFocus: Equatable, Sendable {
    var y: CGFloat
    var token: Int
}

enum WorkbookPanel: Equatable {
    case solution
}

@Observable
final class WorkbookSession {
    private static let layoutVersion = 3

    private var data: WorkbookData
    private(set) var canvas: CanvasSession
    var didEdit: (() -> Void)?
    private(set) var partCount = 1
    private(set) var focus: WorkbookFocus?
    private var focusToken = 0
    private var migrationTask: Task<Void, Never>?
    private(set) var isMigrating = false
    private(set) var headerBottomY: CGFloat?
    var importFailure: String?
    var panel: WorkbookPanel?
    var answerButtonFrame: CGRect?
    private var recentCanvases: [(index: Int, canvas: CanvasSession)] = []

    init(data: WorkbookData) {
        var loaded = data
        loaded.current = 0
        loaded.currentParts = [:]
        let needsMigration = Self.needsMigration(loaded)
        self.data = loaded
        canvas = CanvasSession(snapshot: loaded.drawings[0] ?? DrawingSnapshot())
        bindCanvas()
        configureCurrentCanvas()
        requestFocus()
        if needsMigration { migrateLegacyWorkbook() }
    }

    private static func needsMigration(_ data: WorkbookData) -> Bool {
        if (data.layoutVersion ?? 0) < layoutVersion { return true }
        if data.worksheet != nil || data.answerKey != nil { return true }
        return data.problems.contains { $0.partCount == nil }
    }

    var snapshot: WorkbookData {
        var updated = data
        updated.drawings[data.current] = canvas.snapshot
        updated.layoutVersion = Self.layoutVersion
        return updated
    }

    var index: Int { data.current }
    var problems: [WorkbookProblem] { data.problems }
    var problem: WorkbookProblem { data.problems[index] }
    var part: Int { min(max(0, partCount - 1), max(0, data.currentParts?[index] ?? 0)) }
    var partLabel: String { partLabel(for: part) }
    var canGoBack: Bool { !isMigrating && (part > 0 || index > 0) }
    var canGoNext: Bool { !isMigrating && (part + 1 < partCount || index + 1 < problems.count) }

    func partLabel(for part: Int) -> String {
        String(UnicodeScalar(97 + min(max(0, part), 25))!)
    }

    func partCount(for index: Int) -> Int {
        guard data.problems.indices.contains(index) else { return 1 }
        if let stored = data.problems[index].partCount, stored > 0 { return stored }
        let pages = data.drawings[index]?.pdfPages ?? []
        let highest = pages.compactMap(\.workbookPart).filter { $0 >= 0 }.max() ?? 0
        return max(1, highest + 1)
    }

    private func headerBottomY(for index: Int) -> CGFloat? {
        if let stored = data.problems[index].headerBottomY { return stored }
        let pages = data.drawings[index]?.pdfPages ?? []
        let header = pages.filter { $0.workbookPart == WorkbookPlan.headerTag }
        guard !header.isEmpty else { return nil }
        return header.map(\.frame.maxY).max()
    }

    private func configureCurrentCanvas() {
        let currentIndex = index
        let count = partCount(for: currentIndex)
        partCount = count
        headerBottomY = headerBottomY(for: currentIndex)
        let resolved = min(max(0, data.currentParts?[currentIndex] ?? 0), max(0, count - 1))
        var positions = data.currentParts ?? [:]
        if positions[currentIndex] != resolved {
            positions[currentIndex] = resolved
            data.currentParts = positions
        }
        canvas.setWorkbookContext(part: resolved, headerBottomY: headerBottomY)
    }

    func next() {
        guard canGoNext else { return }
        if part + 1 < partCount { showPart(part + 1) }
        else { open(index + 1) }
    }

    func previous() {
        guard canGoBack else { return }
        if part > 0 { showPart(part - 1) }
        else { open(index - 1) }
    }

    private func requestFocus() {
        focusToken += 1
        focus = WorkbookFocus(y: WorkbookPlan.startY, token: focusToken)
    }

    private func showPart(_ newPart: Int) {
        let count = partCount(for: index)
        guard newPart >= 0, newPart < count else { return }
        panel = nil
        var positions = data.currentParts ?? [:]
        positions[index] = newPart
        data.currentParts = positions
        canvas.setWorkbookContext(part: newPart, headerBottomY: headerBottomY)
        focus = nil
        didEdit?()
    }

    func retryMigration() { migrateLegacyWorkbook() }

    func viewSolution() { panel = .solution }

    func toggleSolution() {
        panel = panel == .solution ? nil : .solution
    }

    func open(_ index: Int, part: Int? = nil) {
        guard !isMigrating, data.problems.indices.contains(index) else { return }
        if index == data.current {
            if let part { showPart(part) }
            return
        }
        panel = nil
        let viewport = canvas.viewport
        data.drawings[data.current] = canvas.snapshot
        recentCanvases.append((data.current, canvas))
        canvas.didEdit = nil
        data.current = index
        let count = partCount(for: index)
        let resolved = min(max(0, part ?? data.currentParts?[index] ?? 0), max(0, count - 1))
        var positions = data.currentParts ?? [:]
        positions[index] = resolved
        data.currentParts = positions
        if let cached = recentCanvases.firstIndex(where: { $0.index == index }) {
            canvas = recentCanvases.remove(at: cached).canvas
        } else {
            canvas = CanvasSession(snapshot: data.drawings[index] ?? DrawingSnapshot())
        }
        if recentCanvases.count > 3 { recentCanvases.removeFirst() }
        bindCanvas()
        configureCurrentCanvas()
        canvas.updateViewport(viewport)
        focus = nil
        didEdit?()
    }

    private func bindCanvas() {
        canvas.didEdit = { [weak self] in self?.didEdit?() }
    }

    private func migrateLegacyWorkbook() {
        importFailure = nil
        guard let worksheet = data.worksheet, let answerKey = data.answerKey else {
            var updated = data
            for problemIndex in updated.problems.indices {
                if updated.problems[problemIndex].partCount == nil {
                    updated.problems[problemIndex].partCount = partCount(for: problemIndex)
                }
                if updated.problems[problemIndex].headerBottomY == nil {
                    updated.problems[problemIndex].headerBottomY = headerBottomY(for: problemIndex)
                }
            }
            updated.worksheet = nil
            updated.answerKey = nil
            updated.answerOptions = nil
            updated.layoutVersion = Self.layoutVersion
            data = updated
            configureCurrentCanvas()
            didEdit?()
            return
        }
        guard migrationTask == nil else { return }
        isMigrating = true
        data.drawings[index] = canvas.snapshot
        let initialPageIDs = Set(canvas.pdfPages.map(\.id))
        let source = data
        let previousLayout = data.layoutVersion ?? 1
        let version = Self.layoutVersion
        migrationTask = Task { [weak self] in
            let job = Task.detached(priority: .userInitiated) { () throws -> WorkbookData in
                var updated = source
                guard let questionDocument = PDFDocument(data: worksheet) else {
                    throw WorkbookPDF.ImportError.unreadable
                }
                let answerDocument = PDFDocument(data: answerKey)
                for problemIndex in updated.problems.indices {
                    try Task.checkCancellation()
                    var problem = updated.problems[problemIndex]
                    let layout = WorkbookPDF.parts(problem.question, in: questionDocument)
                    let plan = WorkbookPlan.make(header: layout.header, parts: layout.parts)
                    var drawing = updated.drawings[problemIndex] ?? DrawingSnapshot()
                    let hasWorkbookPages = drawing.pdfPages.contains { $0.workbookPart != nil }
                    if previousLayout >= 2, hasWorkbookPages {
                        // Keep already imported workbook pages, including cutouts and edits.
                    } else {
                        let pages = try WorkbookPDF.encodedQuestionPages(plan: plan, in: questionDocument)
                        if previousLayout >= 2 {
                            let existing = drawing.pdfPages.filter { $0.workbookPart == nil }
                            drawing.pdfPages = pages + existing
                        } else {
                            drawing.pdfPages.removeAll { $0.sourceDocumentID == nil && $0.sourcePageIndex == nil }
                            drawing.pdfPages = pages + drawing.pdfPages
                        }
                        updated.drawings[problemIndex] = drawing
                    }
                    problem.partCount = max(1, plan.parts.count)
                    problem.headerBottomY = plan.headerBottomY
                    problem.question.regions = nil
                    if var solution = problem.solution {
                        if solution.objects == nil, let regions = solution.regions,
                           let answerDocument {
                            solution.objects = try WorkbookPDF.excerptObjects(regions: regions, in: answerDocument)
                        }
                        solution.regions = nil
                        problem.solution = solution
                    }
                    updated.problems[problemIndex] = problem
                }
                updated.worksheet = nil
                updated.answerKey = nil
                updated.answerOptions = nil
                updated.layoutVersion = version
                return updated
            }
            do {
                let migrated = try await job.value
                guard !Task.isCancelled, let self else { return }
                self.migrationTask = nil
                self.isMigrating = false
                self.panel = nil
                let current = self.data.current
                var merged = migrated
                var drawing = migrated.drawings[current] ?? DrawingSnapshot()
                let live = self.canvas.snapshot
                drawing.strokes = live.strokes
                let existingIDs = Set(drawing.pdfPages.map(\.id))
                let newPages = live.pdfPages.filter {
                    $0.workbookPart == nil && !initialPageIDs.contains($0.id) && !existingIDs.contains($0.id)
                }
                if !newPages.isEmpty {
                    drawing.pdfPages += newPages
                }
                drawing.viewport = live.viewport
                merged.drawings[current] = drawing
                self.data = merged
                self.canvas.reload(from: drawing)
                self.configureCurrentCanvas()
                self.requestFocus()
                self.didEdit?()
            } catch {
                guard !Task.isCancelled, let self else { return }
                if error is CancellationError { return }
                self.migrationTask = nil
                self.isMigrating = false
                self.importFailure = error.localizedDescription
            }
        }
    }
}

struct WorkbookEditor: View {
    let workbook: WorkbookSession
    let presentation: NoteEditorPresentation
    @State private var panelOrigin: CGPoint?
    @State private var panelSize = CGSize(width: 400, height: 340)
    @State private var answerKeyShown = false
    @State private var answerKeyProgress: CGFloat = 0
    @State private var answerKeyHideTask: Task<Void, Never>?

    private static let panelMargin: CGFloat = 10
    private static let cornerRadius: CGFloat = 24
    private static let minimumSize = CGSize(width: 180, height: 140)

    private var answerAspectRatio: CGFloat {
        guard let objects = workbook.problem.solution?.objects, !objects.isEmpty else {
            return 4.0 / 3.0
        }
        let bounds = objects.reduce(CGRect.null) { $0.union($1.frame) }
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return 4.0 / 3.0 }
        return bounds.width / bounds.height
    }

    var body: some View {
        ContentView(session: workbook.canvas, presentation: presentation, workbook: workbook)
            .overlay {
                if answerKeyShown {
                    GeometryReader { geometry in
                        let container = geometry.size
                        let aspect = answerAspectRatio
                        let committedSize = clampedSize(panelSize, aspect: aspect, in: container)
                        let defaultOrigin = CGPoint(
                            x: container.width - committedSize.width - 16,
                            y: container.height - committedSize.height - 76
                        )
                        let committedOrigin = clampedOrigin(panelOrigin ?? defaultOrigin, size: committedSize, in: container)
                        let panelRect = CGRect(origin: committedOrigin, size: committedSize)
                        let overlayOrigin = geometry.frame(in: .global).origin
                        let buttonRect = workbook.answerButtonFrame.map { frame in
                            CGRect(x: frame.minX - overlayOrigin.x, y: frame.minY - overlayOrigin.y,
                                   width: frame.width, height: frame.height)
                        }
                        let progress = min(max(answerKeyProgress, 0), 1)
                        let animatedRect = interpolatedRect(from: buttonRect, to: panelRect, progress: progress)
                        let startSide = min(buttonRect?.width ?? panelRect.width,
                                            buttonRect?.height ?? panelRect.height)
                        let radius = startSide / 2 + (Self.cornerRadius - startSide / 2) * progress
                        let interactionEnabled = workbook.panel == .solution && progress >= 0.999
                        floatingAnswerKey(
                            size: animatedRect.size,
                            radius: radius,
                            container: container,
                            committedOrigin: committedOrigin,
                            committedSize: committedSize,
                            aspectRatio: aspect,
                            interactionEnabled: interactionEnabled
                        )
                        .frame(width: animatedRect.width, height: animatedRect.height)
                        .position(x: animatedRect.midX, y: animatedRect.midY)
                        .opacity(0.25 + 0.75 * progress)
                        .allowsHitTesting(interactionEnabled)
                    }
                }
            }
            .overlay {
                if workbook.isMigrating {
                    ZStack {
                        Color.black.opacity(0.001)
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Preparing workbook…")
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                }
            }
            .coordinateSpace(.named("workbook"))
            .alert("Problem Couldn’t Be Imported", isPresented: Binding(
                get: { workbook.importFailure != nil },
                set: { if !$0 { workbook.importFailure = nil } }
            )) {
                Button("Retry", action: workbook.retryMigration)
                Button("Close", role: .cancel) {}
            } message: {
                Text(workbook.importFailure ?? "")
            }
            .onChange(of: workbook.panel, initial: true) { _, panel in
                handlePanelChange(panel)
            }
    }

    private func floatingAnswerKey(
        size: CGSize,
        radius: CGFloat,
        container: CGSize,
        committedOrigin: CGPoint,
        committedSize: CGSize,
        aspectRatio: CGFloat,
        interactionEnabled: Bool
    ) -> some View {
        answerKeyContent
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                AnswerKeyGestureView(
                    origin: Binding(
                        get: { panelOrigin ?? committedOrigin },
                        set: { panelOrigin = $0 }
                    ),
                    size: Binding(
                        get: { committedSize },
                        set: { panelSize = $0 }
                    ),
                    container: container,
                    aspectRatio: aspectRatio,
                    minimumSize: Self.minimumSize,
                    margin: Self.panelMargin,
                    isEnabled: interactionEnabled
                )
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    workbook.panel = nil
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.8))
                        .frame(width: 34, height: 34)
                        .background {
                            Circle().fill(Color.black.opacity(0.08))
                        }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Minimize Answer Key")
                .padding(8)
            }
    }

    @ViewBuilder private var answerKeyContent: some View {
        if let solution = workbook.problem.solution {
            if let objects = solution.objects, !objects.isEmpty {
                WorkbookObjectsPreview(objects: objects)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .padding(10)
                    .background(Color.white)
            } else if !solution.text.isEmpty {
                ScrollView {
                    Text(solution.text)
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .background(Color.white)
            } else {
                noSolutionCard
            }
        } else {
            noSolutionCard
        }
    }

    private var noSolutionCard: some View {
        Text("No matching solution was found in the answer key.")
            .font(.subheadline)
            .foregroundStyle(Color.black)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(16)
            .background(Color.white)
    }

    private func handlePanelChange(_ panel: WorkbookPanel?) {
        answerKeyHideTask?.cancel()
        if panel == .solution {
            let animation = Animation.spring(response: 0.38, dampingFraction: 0.82)
            if answerKeyShown {
                withAnimation(animation) { answerKeyProgress = 1 }
            } else {
                answerKeyShown = true
                answerKeyProgress = 0
                DispatchQueue.main.async {
                    withAnimation(animation) { answerKeyProgress = 1 }
                }
            }
        } else if answerKeyShown {
            withAnimation(.easeIn(duration: 0.2)) {
                answerKeyProgress = 0
            }
            answerKeyHideTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, workbook.panel == nil else { return }
                answerKeyShown = false
            }
        }
    }

    private func interpolatedRect(from start: CGRect?, to end: CGRect, progress: CGFloat) -> CGRect {
        guard let start, progress < 1 else { return end }
        let t = min(max(progress, 0), 1)
        let center = CGPoint(
            x: start.midX + (end.midX - start.midX) * t,
            y: start.midY + (end.midY - start.midY) * t
        )
        let width = start.width + (end.width - start.width) * t
        let height = start.height + (end.height - start.height) * t
        return CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    }

    private func clampedSize(_ size: CGSize, aspect: CGFloat, in container: CGSize) -> CGSize {
        let safeAspect = max(aspect.isFinite && aspect > 0 ? aspect : 1, 0.01)
        let margin = Self.panelMargin
        let maxWidth = max(1, container.width - margin * 2)
        let maxHeight = max(1, container.height - margin * 2)
        let maxAllowedWidth = min(maxWidth, maxHeight * safeAspect)
        let minAllowedWidth = min(max(Self.minimumSize.width, Self.minimumSize.height * safeAspect), maxAllowedWidth)
        let width = min(max(size.width, minAllowedWidth), maxAllowedWidth)
        return CGSize(width: width, height: width / safeAspect)
    }

    private func clampedOrigin(_ origin: CGPoint, size: CGSize, in container: CGSize) -> CGPoint {
        let margin = Self.panelMargin
        return CGPoint(
            x: min(max(origin.x, margin), max(margin, container.width - size.width - margin)),
            y: min(max(origin.y, margin), max(margin, container.height - size.height - margin))
        )
    }
}

private struct AnswerKeyGestureView: UIViewRepresentable {
    @Binding var origin: CGPoint
    @Binding var size: CGSize
    let container: CGSize
    let aspectRatio: CGFloat
    let minimumSize: CGSize
    let margin: CGFloat
    let isEnabled: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = isEnabled
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = true
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        pinch.cancelsTouchesInView = true
        pinch.delegate = context.coordinator
        view.addGestureRecognizer(pinch)
        context.coordinator.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        view.isUserInteractionEnabled = isEnabled
        context.coordinator.parent = self
        context.coordinator.syncIfIdle()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        enum PanMode {
            case move
            case resize(left: Bool, right: Bool, top: Bool, bottom: Bool)
        }

        var parent: AnswerKeyGestureView
        weak var view: UIView?
        private var liveOrigin: CGPoint = .zero
        private var liveSize: CGSize = .zero
        private var panning = false
        private var pinching = false
        private var panMode: PanMode = .move
        private var lastPanTranslation: CGPoint = .zero
        private var lastPinchScale: CGFloat = 1

        init(_ parent: AnswerKeyGestureView) {
            self.parent = parent
            self.liveOrigin = parent.origin
            self.liveSize = parent.size
        }

        func syncIfIdle() {
            guard !panning, !pinching else { return }
            liveOrigin = parent.origin
            liveSize = parent.size
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard parent.isEnabled, let view else { return }
            switch gesture.state {
            case .began:
                if !panning, !pinching {
                    liveOrigin = parent.origin
                    liveSize = parent.size
                }
                panning = true
                lastPanTranslation = .zero
                let point = gesture.location(in: view)
                let zone = min(22, min(liveSize.width, liveSize.height) * 0.25)
                let left = point.x <= zone
                let right = point.x >= liveSize.width - zone
                let top = point.y <= zone
                let bottom = point.y >= liveSize.height - zone
                if gesture.numberOfTouches >= 2 || (!left && !right && !top && !bottom) {
                    panMode = .move
                } else {
                    panMode = .resize(left: left, right: right, top: top, bottom: bottom)
                }
            case .changed:
                if gesture.numberOfTouches >= 2 {
                    panMode = .move
                }
                let translation = gesture.translation(in: view)
                let delta = CGPoint(x: translation.x - lastPanTranslation.x,
                                    y: translation.y - lastPanTranslation.y)
                lastPanTranslation = translation
                applyPan(delta)
                push()
            case .ended, .cancelled, .failed:
                panning = false
                lastPanTranslation = .zero
                push()
            default:
                break
            }
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard parent.isEnabled else { return }
            switch gesture.state {
            case .began:
                if !panning, !pinching {
                    liveOrigin = parent.origin
                    liveSize = parent.size
                }
                pinching = true
                lastPinchScale = 1
            case .changed:
                let scale = max(gesture.scale, 0.01)
                let delta = scale / max(lastPinchScale, 0.01)
                lastPinchScale = scale
                applyPinch(delta)
                push()
            case .ended, .cancelled, .failed:
                pinching = false
                lastPinchScale = 1
                push()
            default:
                break
            }
        }

        private func applyPan(_ delta: CGPoint) {
            var origin = liveOrigin
            var width = liveSize.width
            switch panMode {
            case .move:
                origin.x += delta.x
                origin.y += delta.y
            case .resize(let left, let right, let top, let bottom):
                let horizontal: CGFloat? = left ? -delta.x : (right ? delta.x : nil)
                let vertical: CGFloat? = top ? -delta.y * parent.aspectRatio
                    : (bottom ? delta.y * parent.aspectRatio : nil)
                let change: CGFloat
                switch (horizontal, vertical) {
                case let (h?, v?):
                    change = abs(h) >= abs(v) ? h : v
                case let (h?, nil):
                    change = h
                case let (nil, v?):
                    change = v
                default:
                    change = 0
                }
                let oldWidth = liveSize.width
                let oldHeight = liveSize.height
                width = clampWidth(oldWidth + change)
                let newHeight = width / max(parent.aspectRatio, 0.01)
                if left {
                    origin.x += oldWidth - width
                } else if !right {
                    origin.x += (oldWidth - width) / 2
                }
                if top {
                    origin.y += oldHeight - newHeight
                } else if !bottom {
                    origin.y += (oldHeight - newHeight) / 2
                }
            }
            let lockedWidth = clampWidth(width)
            liveSize = CGSize(width: lockedWidth, height: lockedWidth / max(parent.aspectRatio, 0.01))
            liveOrigin = clampOrigin(origin, size: liveSize)
        }

        private func applyPinch(_ delta: CGFloat) {
            guard delta.isFinite, delta > 0 else { return }
            let newWidth = clampWidth(liveSize.width * delta)
            let newSize = CGSize(width: newWidth, height: newWidth / max(parent.aspectRatio, 0.01))
            let center = CGPoint(x: liveOrigin.x + liveSize.width / 2,
                                 y: liveOrigin.y + liveSize.height / 2)
            let origin = CGPoint(x: center.x - newSize.width / 2,
                                 y: center.y - newSize.height / 2)
            liveSize = newSize
            liveOrigin = clampOrigin(origin, size: newSize)
        }

        private func clampWidth(_ value: CGFloat) -> CGFloat {
            let aspect = max(parent.aspectRatio, 0.01)
            let maxWidth = max(1, parent.container.width - parent.margin * 2)
            let maxHeight = max(1, parent.container.height - parent.margin * 2)
            let maxAllowedWidth = min(maxWidth, maxHeight * aspect)
            let rawMinWidth = max(parent.minimumSize.width, parent.minimumSize.height * aspect)
            let minWidth = min(rawMinWidth, maxAllowedWidth)
            return min(max(value, minWidth), maxAllowedWidth)
        }

        private func clampOrigin(_ origin: CGPoint, size: CGSize) -> CGPoint {
            let margin = parent.margin
            return CGPoint(
                x: min(max(origin.x, margin), max(margin, parent.container.width - size.width - margin)),
                y: min(max(origin.y, margin), max(margin, parent.container.height - size.height - margin))
            )
        }

        private func push() {
            if parent.origin != liveOrigin {
                parent.origin = liveOrigin
            }
            if parent.size != liveSize {
                parent.size = liveSize
            }
        }
    }
}

private struct WorkbookObjectsPreview: View {
    let objects: [WorkbookObject]

    var body: some View {
        let bounds = objects.reduce(CGRect.null) { $0.union($1.frame) }
        if objects.isEmpty || bounds.isNull {
            EmptyView()
        } else {
            GeometryReader { geometry in
                let boundsWidth = max(bounds.width, 1)
                let boundsHeight = max(bounds.height, 1)
                let scale = min(geometry.size.width / boundsWidth, geometry.size.height / boundsHeight)
                let size = CGSize(width: boundsWidth * scale, height: boundsHeight * scale)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(objects.enumerated()), id: \.offset) { _, object in
                        WorkbookObjectImage(object: object)
                            .frame(width: object.frame.width * scale, height: object.frame.height * scale)
                            .position(
                                x: (object.frame.midX - bounds.minX) * scale,
                                y: (object.frame.midY - bounds.minY) * scale
                            )
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
            }
        }
    }
}

private struct WorkbookObjectImage: View {
    let object: WorkbookObject
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
            } else {
                Color.clear
            }
        }
        .task {
            if image == nil {
                image = await Task.detached { WorkbookObjectRenderer.image(for: object) }.value
            }
        }
    }
}

private enum WorkbookObjectRenderer {
    nonisolated static func image(for object: WorkbookObject) -> CGImage? {
        if object.originalColor {
            guard let source = CGImageSourceCreateWithData(object.png as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        guard let mask = PDFImporter.decodeInkMask(from: object.png) else { return nil }
        return inkImage(mask: mask)
    }

    private nonisolated static func inkImage(mask: CGImage) -> CGImage? {
        let width = mask.width
        let height = mask.height
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.clip(to: rect, mask: mask)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(rect)
        return context.makeImage()
    }
}

struct WorkbookSetup: View {
    let create: (String, WorkbookData) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var worksheet: URL?
    @State private var key: URL?
    @State private var selectingWorksheet = true
    @State private var choosing = false
    @State private var importing = false
    @State private var failure: String?
    @State private var prepared: WorkbookData?
    @State private var progress = "Reading PDFs on-device…"
    @State private var importTask: Task<WorkbookData, Error>?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Workbook name", text: $title)
                Button {
                    selectingWorksheet = true
                    choosing = true
                } label: {
                    LabeledContent("Problem Set", value: worksheet?.lastPathComponent ?? "Choose PDF")
                }
                Button {
                    selectingWorksheet = false
                    choosing = true
                } label: {
                    LabeledContent("Answer Key", value: key?.lastPathComponent ?? "Choose PDF")
                }
                if importing { ProgressView(progress) }
                if let prepared {
                    let matched = prepared.problems.count { $0.solution != nil }
                    LabeledContent("Problems", value: String(prepared.problems.count))
                    LabeledContent("Matched solutions", value: "\(matched) of \(prepared.problems.count)")
                    NavigationLink("Review Matches") { matchReview }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .disabled(importing)
            .navigationTitle("New Workbook")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        importTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(prepared == nil ? "Analyze" : "Create") {
                        if var prepared {
                            prepared.answerOptions = nil
                            create(title, prepared)
                        } else { analyze() }
                    }
                    .disabled(worksheet == nil || key == nil || importing)
                }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.pdf]) { result in
                switch result {
                case .success(let url):
                    if selectingWorksheet { worksheet = url } else { key = url }
                    prepared = nil
                    failure = nil
                case .failure(let error): failure = error.localizedDescription
                }
            }
        }
        .interactiveDismissDisabled(importing)
    }

    private var matchReview: some View {
        List {
            if let prepared, let answers = prepared.answerOptions {
                ForEach(prepared.problems.indices, id: \.self) { index in
                    let problem = prepared.problems[index]
                    Menu {
                        Button("Unmatched") { self.prepared?.problems[index].solution = nil }
                        ForEach(answers.indices, id: \.self) { answerIndex in
                            let answer = answers[answerIndex]
                            Button(answer.title) {
                                self.prepared?.problems[index].solution = answer
                            }
                        }
                    } label: {
                        LabeledContent("\(index + 1). \(problem.question.title)", value: problem.solution?.title ?? "Unmatched")
                    }
                }
            }
        }
        .navigationTitle("Review Matches")
    }

    private func analyze() {
        guard let worksheet, let key else { return }
        importing = true
        failure = nil
        let updates = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task.detached(priority: .userInitiated) {
            defer { updates.continuation.finish() }
            return try WorkbookPDF.load(worksheet: worksheet, answerKey: key) { file, page, total in
                updates.continuation.yield("\(file) · Page \(page) of \(total)")
            }
        }
        importTask = task
        Task {
            for await status in updates.stream { progress = status }
        }
        Task {
            defer { importing = false; importTask = nil }
            do {
                prepared = try await task.value
            } catch is CancellationError {
                return
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
