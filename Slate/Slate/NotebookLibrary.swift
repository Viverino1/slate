import SwiftUI

func uniqueTitle(_ desired: String, among titles: [String]) -> String {
    let taken = Set(titles.map { $0.lowercased() })
    let base = desired.lowercased()
    guard taken.contains(base) else { return desired }
    var suffix = 1
    while taken.contains("\(base)\(suffix)") { suffix += 1 }
    return "\(desired)\(suffix)"
}

// Raw values are shared with the Metal background pass and persisted in Index.json.
enum CanvasBackground: Int, Codable, CaseIterable {
    case dots = 0, stars = 1, lines = 2, grid = 3, paper = 4

    var label: String {
        switch self {
        case .dots: "Dots"
        case .stars: "Stars"
        case .lines: "Lines"
        case .grid: "Grid"
        case .paper: "Paper"
        }
    }

    var symbol: String {
        switch self {
        case .dots: "circle.grid.3x3.fill"
        case .stars: "sparkle"
        case .lines: "line.3.horizontal"
        case .grid: "grid"
        case .paper: "doc"
        }
    }
}

struct NotebookPage: Identifiable, Equatable, Codable {
    let id: UUID
    var title: String
    private var savedBackground: CanvasBackground?

    var background: CanvasBackground {
        get { savedBackground ?? .stars }
        set { savedBackground = newValue }
    }

    init(id: UUID, title: String) {
        self.id = id
        self.title = title
    }
}

enum PageChange {
    case background(CanvasBackground)
    case select(Int)
    case rename(String)
    case insertAfter
    case delete
}

struct NotebookItem: Identifiable, Equatable, Codable {
    let id: UUID
    var title: String
    var colorIndex: Int
    var isArchived: Bool
    private var labelHidden: Bool?
    var toolSelection: ToolSelection?

    // Older indexes have one drawing named after the notebook. Keep that file in place.
    fileprivate var storedPages: [NotebookPage]?
    fileprivate var selectedPageIndex: Int?

    var pages: [NotebookPage] {
        if let storedPages, !storedPages.isEmpty { return storedPages }
        return [NotebookPage(id: id, title: "Page 1")]
    }

    var pageIndex: Int {
        guard let selectedPageIndex, pages.indices.contains(selectedPageIndex) else { return 0 }
        return selectedPageIndex
    }

    var currentPage: NotebookPage { pages[pageIndex] }

    var showsLabel: Bool {
        get { labelHidden != true }
        set { labelHidden = newValue ? nil : true }
    }

    init(title: String, colorIndex: Int = 0) {
        id = UUID()
        storedPages = [NotebookPage(id: id, title: "Untitled")]
        self.title = title
        self.colorIndex = colorIndex
        isArchived = false
    }

    var tint: Color {
        Self.colors[Self.colors.indices.contains(colorIndex) ? colorIndex : 0].color
    }

    static let colors: [(name: String, color: Color)] = [
        ("Black", Color(red: 0.16, green: 0.16, blue: 0.17)),
        ("Red", Color(red: 0.88, green: 0.18, blue: 0.16)),
        ("Orange", Color(red: 0.94, green: 0.46, blue: 0.14)),
        ("Yellow", Color(red: 0.96, green: 0.78, blue: 0.16)),
        ("Green", Color(red: 0.10, green: 0.56, blue: 0.40)),
        ("Blue", Color(red: 0.12, green: 0.42, blue: 0.86)),
        ("Lilac", Color(red: 0.62, green: 0.52, blue: 0.84))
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

    var activeNotebook: NotebookItem? {
        index.notebooks.first { $0.id == index.activeID }
    }

    func selectTools(_ selection: ToolSelection) throws {
        guard let slot = index.notebooks.firstIndex(where: { $0.id == index.activeID }),
              index.notebooks[slot].toolSelection != selection else { return }
        var next = index
        next.notebooks[slot].toolSelection = selection
        try save(next)
    }

    func changePage(_ change: PageChange, in notebookID: UUID, pageID: UUID) throws {
        guard let slot = index.notebooks.firstIndex(where: { $0.id == notebookID }) else { return }
        var book = index.notebooks[slot]
        var pages = book.pages
        var position = book.pageIndex
        guard pages[position].id == pageID else { return }

        var created: URL?
        var removed: URL?
        switch change {
        case .background(let style):
            guard pages[position].background != style else { return }
            pages[position].background = style
        case .select(let target):
            guard pages.indices.contains(target), target != position else { return }
            position = target
        case .rename(let title):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != pages[position].title else { return }
            let others = pages.filter { $0.id != pageID }.map(\.title)
            pages[position].title = uniqueTitle(trimmed, among: others)
        case .insertAfter:
            position += 1
            let title = uniqueTitle("Untitled", among: pages.map(\.title))
            let page = NotebookPage(id: UUID(), title: title)
            pages.insert(page, at: position)
            created = canvasURL(for: page.id)
        case .delete:
            removed = canvasURL(for: pages.remove(at: position).id)
            if pages.isEmpty {
                let blank = NotebookPage(id: UUID(), title: "Untitled")
                pages.append(blank)
                created = canvasURL(for: blank.id)
            }
            position = min(position, pages.count - 1)
        }

        book.storedPages = pages
        book.selectedPageIndex = position
        var next = index
        next.notebooks[slot] = book
        // Publish only after the new file exists. Keep the old drawing until the index commits.
        if let created { try InfiniteCanvasView.createBlankCanvas(at: created) }
        do {
            try save(next)
        } catch {
            if let created { try? InfiniteCanvasView.removeCanvas(at: created) }
            throw error
        }
        if let removed { try InfiniteCanvasView.removeCanvas(at: removed) }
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
