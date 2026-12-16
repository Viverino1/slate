import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@Observable
final class WorkbookSession {
    private var data: WorkbookData
    private(set) var canvas: CanvasSession
    var didEdit: (() -> Void)?
    private(set) var partCount = 1
    private(set) var focusY: CGFloat?
    private var pageTask: Task<Void, Never>?
    private var partRegions: [[WorkbookRegion]] = []
    var importFailure: String?
    var showResponse = false
    private var recentCanvases: [(index: Int, canvas: CanvasSession)] = []

    init(data: WorkbookData) {
        self.data = data
        canvas = CanvasSession(snapshot: data.drawings[data.current] ?? DrawingSnapshot())
        bindCanvas()
        loadPrompt()
    }

    var snapshot: WorkbookData {
        var updated = data
        updated.drawings[data.current] = canvas.snapshot
        return updated
    }

    var index: Int { data.current }
    var problems: [WorkbookProblem] { data.problems }
    var problem: WorkbookProblem { data.problems[index] }
    var worksheet: Data { data.worksheet }
    var answerKey: Data { data.answerKey }
    var part: Int { min(partCount - 1, data.currentParts?[index] ?? 0) }
    var partLabel: String { String(UnicodeScalar(97 + min(part, 25))!) }
    var canGoBack: Bool { !partRegions.isEmpty && (part > 0 || index > 0) }
    var canGoNext: Bool { !partRegions.isEmpty && (part + 1 < partCount || index + 1 < problems.count) }

    func next() {
        if part + 1 < partCount { showPart(part + 1) }
        else { open(index + 1) }
    }

    func previous() {
        if part > 0 { showPart(part - 1) }
        else { open(index - 1) }
    }

    func showEntireProblem() {
        var revealed = data.revealedParts ?? [:]
        revealed[index] = partCount - 1
        data.revealedParts = revealed
        updatePrompt()
        didEdit?()
    }

    private func showPart(_ part: Int) {
        showResponse = false
        var positions = data.currentParts ?? [:]
        positions[index] = part
        data.currentParts = positions
        var revealed = data.revealedParts ?? [:]
        revealed[index] = max(revealed[index] ?? 0, part)
        data.revealedParts = revealed

        updatePrompt(focus: true)
        didEdit?()
    }

    private func loadPrompt() {
        pageTask?.cancel()
        importFailure = nil
        partRegions = []
        partCount = 1
        focusY = nil
        let question = problem.question
        let pdf = worksheet
        let target = index
        pageTask = Task { [weak self] in
            let parts = await Task.detached(priority: .userInitiated) { WorkbookPDF.parts(question, in: pdf) }.value
            guard !Task.isCancelled, let self, index == target else { return }
            partRegions = parts
            partCount = parts.count
            updatePrompt()
        }
    }

    private func updatePrompt(focus: Bool = false) {
        guard !partRegions.isEmpty else { return }
        pageTask?.cancel()
        let count = min(partRegions.count, max(part, data.revealedParts?[index] ?? 0) + 1)
        let parts = Array(partRegions.prefix(count))
        let completed = data.importedParts?[index] ?? 0
        let pdf = worksheet
        let target = index
        let focusedPart = part
        importFailure = nil
        pageTask = Task { [weak self] in
            let job = Task.detached(priority: .userInitiated) { () throws -> ([WorkbookImportedObject], CGFloat?) in
                guard let document = PDFDocument(data: pdf) else { throw PDFImportError.unreadable }
                var y: CGFloat = 96
                var objects: [WorkbookImportedObject] = []
                var focusPosition: CGFloat?
                for (partIndex, regions) in parts.enumerated() {
                    try Task.checkCancellation()
                    let start = y
                    if focus && focusedPart == partIndex { focusPosition = y }
                    for region in regions {
                        let height = 520 * region.box.height / region.box.width
                        let frame = CGRect(x: 20, y: y, width: 520, height: height)
                        y += height + 8
                        if partIndex >= completed {
                            objects += try WorkbookPDF.objects(in: document, region: region, frame: frame)
                        }
                    }
                    y = max(y, start + 220) + 28
                }
                return (objects, focusPosition)
            }
            do {
                let (objects, focusPosition) = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: {
                    job.cancel()
                }
                guard !Task.isCancelled, let self, index == target else { return }
                if completed < count {
                    var imported = data.importedParts ?? [:]
                    imported[target] = count
                    data.importedParts = imported
                    canvas.installWorkbookObjects(objects.map {
                        CanvasPDFPage(frame: $0.frame, isCutout: $0.originalColor,
                                      pngData: $0.png, originalColor: $0.originalColor)
                    })
                    didEdit?()
                }
                if let focusPosition { focusY = focusPosition }
            } catch {
                guard !Task.isCancelled, let self, index == target else { return }
                importFailure = error.localizedDescription
            }
        }
    }

    func retryImport() { updatePrompt() }

    func viewSolution() { showResponse = true }

    func open(_ index: Int) {
        guard data.problems.indices.contains(index), index != data.current else { return }
        showResponse = false
        data.drawings[data.current] = canvas.snapshot
        recentCanvases.append((data.current, canvas))
        canvas.didEdit = nil
        data.current = index
        if let cached = recentCanvases.firstIndex(where: { $0.index == index }) {
            canvas = recentCanvases.remove(at: cached).canvas
        } else {
            canvas = CanvasSession(snapshot: data.drawings[index] ?? DrawingSnapshot())
        }
        if recentCanvases.count > 3 { recentCanvases.removeFirst() }
        bindCanvas()
        loadPrompt()
        didEdit?()
    }

    private func bindCanvas() {
        canvas.didEdit = { [weak self] in self?.didEdit?() }
    }

}

struct WorkbookEditor: View {
    let workbook: WorkbookSession
    let presentation: NoteEditorPresentation
    @State private var panelOrigin: CGPoint?
    @State private var panelSize = CGSize(width: 400, height: 370)
    @GestureState private var moveOffset = CGSize.zero
    @GestureState private var growOffset = CGSize.zero

    var body: some View {
        ContentView(session: workbook.canvas, presentation: presentation, workbook: workbook)
            .id(workbook.index)
            .overlay(alignment: .bottom) {
                navigation
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
            .overlay {
                if workbook.showResponse {
                    GeometryReader { geometry in
                        let maximumWidth = max(1, geometry.size.width - 20)
                        let maximumHeight = max(1, geometry.size.height - 20)
                        let width = min(maximumWidth, max(230, panelSize.width + growOffset.width))
                        let height = min(maximumHeight, max(175, panelSize.height + growOffset.height))
                        let defaultOrigin = CGPoint(x: geometry.size.width - width - 16, y: geometry.size.height - height - 76)
                        let origin = panelOrigin ?? defaultOrigin
                        let x = min(max(10, origin.x + moveOffset.width), max(10, geometry.size.width - width - 10))
                        let y = min(max(10, origin.y + moveOffset.height), max(10, geometry.size.height - height - 10))
                        responsePanel(
                            origin: CGPoint(x: x, y: y),
                            size: CGSize(width: width, height: height)
                        )
                        .frame(width: width, height: height)
                        .position(x: x + width / 2, y: y + height / 2)
                    }
                }
            }
            .coordinateSpace(.named("workbook"))
            .alert("Problem Couldn’t Be Imported", isPresented: Binding(
                get: { workbook.importFailure != nil },
                set: { if !$0 { workbook.importFailure = nil } }
            )) {
                Button("Retry", action: workbook.retryImport)
                Button("Close", role: .cancel) {}
            } message: {
                Text(workbook.importFailure ?? "")
            }
    }

    private var navigation: some View {
        HStack(spacing: 10) {
            Button("Previous", systemImage: "chevron.left", action: workbook.previous)
                .labelStyle(.iconOnly)
                .disabled(!workbook.canGoBack)
            Menu {
                Button("Show Entire Problem", action: workbook.showEntireProblem)
                Divider()
                ForEach(workbook.problems.indices, id: \.self) { index in
                    Button {
                        workbook.open(index)
                    } label: {
                        if index == workbook.index {
                            Label("\(index + 1). \(workbook.problems[index].question.title)", systemImage: "checkmark")
                        } else {
                            Text("\(index + 1). \(workbook.problems[index].question.title)")
                        }
                    }
                }
            } label: {
                Text(workbook.partCount > 1
                     ? "\(workbook.index + 1) of \(workbook.problems.count) · \(workbook.partLabel)"
                     : "\(workbook.index + 1) of \(workbook.problems.count)").monospacedDigit()
            }
            Button("Next", systemImage: "chevron.right", action: workbook.next)
                .labelStyle(.iconOnly)
                .disabled(!workbook.canGoNext)
        }
        .padding(10)
        .glassEffect(.regular.interactive(), in: .capsule)

    }

    private func responsePanel(origin: CGPoint, size: CGSize) -> some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.secondary)
                Text("Answer Key").font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark") { workbook.showResponse = false }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
            }
            .padding(14)
            .contentShape(Rectangle())
            .gesture(DragGesture(coordinateSpace: .named("workbook"))
                .updating($moveOffset) { value, state, _ in state = value.translation }
                .onEnded { _ in panelOrigin = origin })
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let solution = workbook.problem.solution {
                        WorkbookExcerptView(excerpt: solution, pdf: workbook.answerKey)
                            .id(workbook.index)
                    } else {
                        Text("No matching solution was found in the answer key.")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            HStack {
                Spacer()
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .padding(12)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(coordinateSpace: .named("workbook"))
                        .updating($growOffset) { value, state, _ in state = value.translation }
                        .onEnded { _ in panelSize = size })
                    .accessibilityLabel("Resize response")
            }
        }
        .background(.regularMaterial, in: .rect(cornerRadius: 24))
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }
}

private struct WorkbookExcerptView: View {
    let excerpt: WorkbookExcerpt
    let pdf: Data
    var showsTitle = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsTitle { Text(excerpt.title).font(.headline) }
            if excerpt.regions.isEmpty {
                Text(excerpt.text).textSelection(.enabled)
            }
            LazyVStack(spacing: 8) {
                ForEach(excerpt.regions.indices, id: \.self) { index in
                    WorkbookPageImage(pdf: pdf, region: excerpt.regions[index])
                }
            }
        }
    }
}

private struct WorkbookPageImage: View {
    let pdf: Data
    let region: WorkbookRegion
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .clipShape(.rect(cornerRadius: 8))
                    .accessibilityLabel("PDF page \(region.page + 1)")
            } else if failed {
                Text("Couldn’t display PDF page \(region.page + 1).")
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 60)
            }
        }
        .task {
            if image == nil {
                image = await Task.detached { WorkbookPDF.image(pdf, region: region) }.value
                failed = image == nil
            }
        }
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
                            Button("\(answer.title) · Page \((answer.regions.first?.page ?? 0) + 1)") {
                                self.prepared?.problems[index].solution = answer
                            }
                        }
                    } label: {
                        LabeledContent("\(index + 1). \(problem.question.title)", value: problem.solution.map {
                            "\($0.title) · Page \(($0.regions.first?.page ?? 0) + 1)"
                        } ?? "Unmatched")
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
