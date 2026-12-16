import UIKit
import UniformTypeIdentifiers
import Synchronization

extension UTType {
    static let slateNote = UTType(exportedAs: "com.slatepad.note")
}

final class SlateNoteDocument: UIDocument {
    static let filenameExtension = "sn"
    static let supportedExtensions: Set<String> = ["sn", "slatenote"]
    private let drawing = Mutex(DrawingSnapshot())

    static func isSupported(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }
    private let hasLoaded = Mutex(false)
    private let reloadHandler = Mutex<(@MainActor @Sendable (DrawingSnapshot) -> Void)?>(nil)

    var snapshot: DrawingSnapshot { drawing.withLock { $0 } }

    func setExternalReloadHandler(_ handler: (@MainActor @Sendable (DrawingSnapshot) -> Void)?) {
        reloadHandler.withLock { $0 = handler }
    }

    override func contents(forType typeName: String) throws -> Any {
        try JSONEncoder().encode(snapshot)
    }

    override func load(fromContents contents: Any, ofType typeName: String?) throws {
        guard let data = contents as? Data else { throw CocoaError(.fileReadCorruptFile) }
        let loaded = try JSONDecoder().decode(DrawingSnapshot.self, from: data)
        guard loaded.hasValidViewport else {
            throw CocoaError(.fileReadCorruptFile)
        }
        drawing.withLock { $0 = loaded }
        let isReload = hasLoaded.withLock { loadedBefore in
            let wasLoaded = loadedBefore
            loadedBefore = true
            return wasLoaded
        }
        if isReload, let handler = reloadHandler.withLock({ $0 }) {
            Task { @MainActor in
                handler(loaded)
            }
        }
    }

    func update(with session: CanvasSession, workbook: WorkbookSession? = nil) {
        var updated = workbook == nil ? session.snapshot : DrawingSnapshot()
        updated.workbook = workbook?.snapshot
        drawing.withLock { $0 = updated }
        updateChangeCount(.done)
    }

    static func createBlank(at url: URL, workbook: WorkbookData? = nil) throws {
        var snapshot = DrawingSnapshot()
        snapshot.workbook = workbook
        try writeNew(JSONEncoder().encode(snapshot), to: url)
    }

    static func writeNew(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appending(path: "." + UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .atomic)
        try FileManager.default.moveItem(at: temporary, to: url)
        var target = url
        var values = URLResourceValues()
        values.hasHiddenExtension = true
        try? target.setResourceValues(values)
    }
}
