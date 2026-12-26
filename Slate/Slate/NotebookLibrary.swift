import SwiftUI

struct NotebookItem: Identifiable, Equatable, Codable {
    let id: UUID
    var title: String
    var colorIndex: Int
    var isArchived: Bool
    private var labelHidden: Bool?

    var showsLabel: Bool {
        get { labelHidden != true }
        set { labelHidden = newValue ? nil : true }
    }

    init(title: String, colorIndex: Int = 0) {
        id = UUID()
        self.title = title
        self.colorIndex = colorIndex
        isArchived = false
    }

    var tint: Color {
        Self.colors.indices.contains(colorIndex) ? Self.colors[colorIndex] : Self.colors[0]
    }

    static let colors: [Color] = [
        Color(red: 0.16, green: 0.16, blue: 0.17), // Black
        Color(red: 0.88, green: 0.18, blue: 0.16), // Red
        Color(red: 0.94, green: 0.46, blue: 0.14), // Orange
        Color(red: 0.96, green: 0.78, blue: 0.16), // Yellow
        Color(red: 0.10, green: 0.56, blue: 0.40), // Green
        Color(red: 0.12, green: 0.42, blue: 0.86), // Blue
        Color(red: 0.62, green: 0.52, blue: 0.84)  // Lilac
    ]
}

@Observable
final class NotebookLibrary {
    private struct Index: Codable {
        var notebooks: [NotebookItem] = []
        var activeID: UUID?
    }

    private let directory: URL
    private var index = Index()
    private let loadError: Error?
    private var bootstrapError: Error?

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Notebooks", directoryHint: .isDirectory)) {
        self.directory = directory
        do {
            let data = try Data(contentsOf: directory.appending(path: "Index.json"))
            index = try JSONDecoder().decode(Index.self, from: data)
            loadError = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            loadError = nil
        } catch {
            loadError = error
        }
        if loadError == nil && index.notebooks.isEmpty {
            do {
                try add(NotebookItem(title: "Untitled"), openImmediately: true)
            } catch {
                bootstrapError = error
            }
        }
    }

    var notebooks: [NotebookItem] { index.notebooks }
    var activeID: UUID? { index.activeID }
    var startupProblem: String? {
        if let loadError { return "Couldn’t load notebooks. " + loadError.localizedDescription }
        return bootstrapError.map { "Couldn’t create the first notebook. " + $0.localizedDescription }
    }

    func canvasURL(for id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".canvas")
    }

    func add(_ notebook: NotebookItem, openImmediately: Bool = false) throws {
        if let loadError { throw loadError }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = canvasURL(for: notebook.id)
        try InfiniteCanvasView.createBlankCanvas(at: url)
        do {
            try save(Index(notebooks: [notebook] + index.notebooks,
                           activeID: openImmediately ? notebook.id : index.activeID))
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func replaceNotebooks(_ notebooks: [NotebookItem], activeID preferredActiveID: UUID? = nil) throws {
        let candidateID = preferredActiveID ?? index.activeID
        let activeID = candidateID.flatMap { id in notebooks.contains { $0.id == id } ? id : nil }
        try save(Index(notebooks: notebooks, activeID: activeID))
    }

    func open(_ id: UUID) throws {
        guard id != index.activeID else { return }
        try save(Index(notebooks: index.notebooks, activeID: id))
    }

    private func save(_ next: Index) throws {
        if let loadError { throw loadError }
        let data = try JSONEncoder().encode(next)
        try data.write(to: directory.appending(path: "Index.json"), options: .atomic)
        index = next
    }
}
