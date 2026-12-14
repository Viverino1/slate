import SwiftUI
import UIKit

@main
final class SlateApp: UIResponder, UIApplicationDelegate {
    static let showFPSKey = "Show FPS Counter"
    static let showSizeOptionsKey = "Toolbar Show Size Options"
    private var recoveredScenes: [String: SlateScene] = [:]

    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }

        let saveCommand = UIKeyCommand(
            title: "Save",
            image: UIImage(systemName: "square.and.arrow.down"),
            action: #selector(saveActiveNote(_:)),
            input: "s",
            modifierFlags: .command
        )
        let saveSection = UIMenu(title: "", options: .displayInline, children: [saveCommand])
        if builder.menu(for: .file) != nil {
            builder.insertChild(saveSection, atEndOfMenu: .file)
        } else {
            let fileMenu = UIMenu(title: "File", identifier: .file, children: [saveSection])
            if builder.menu(for: .edit) != nil {
                builder.insertSibling(fileMenu, beforeMenu: .edit)
            } else {
                builder.insertChild(fileMenu, atStartOfMenu: .root)
            }
        }

        let fpsCommand = UICommand(
            title: "Show FPS Counter",
            image: UIImage(systemName: "speedometer"),
            action: #selector(toggleFPSCounter(_:))
        )
        let fpsSection = UIMenu(title: "", options: .displayInline, children: [fpsCommand])
        if builder.menu(for: .view) != nil {
            builder.insertChild(fpsSection, atEndOfMenu: .view)
        } else {
            let viewMenu = UIMenu(title: "View", identifier: .view, children: [fpsSection])
            builder.insertSibling(viewMenu, afterMenu: .edit)
        }

        let sizeOptionsCommand = UICommand(
            title: "Show Size Options",
            action: #selector(toggleSizeOptions(_:))
        )
        let toolbarMenu = UIMenu(
            title: "Toolbar",
            identifier: UIMenu.Identifier("com.vivekmaddineni.Slate.toolbar"),
            children: [sizeOptionsCommand]
        )
        if builder.menu(for: .view) != nil {
            builder.insertSibling(toolbarMenu, afterMenu: .view)
        } else if builder.menu(for: .edit) != nil {
            builder.insertSibling(toolbarMenu, afterMenu: .edit)
        } else {
            builder.insertChild(toolbarMenu, atEndOfMenu: .root)
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(toggleFPSCounter(_:)) || action == #selector(toggleSizeOptions(_:)) {
            return true
        }
        if action == #selector(saveActiveNote(_:)) {
            return activeBrowser?.canSaveActiveNote == true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func validate(_ command: UICommand) {
        if command.action == #selector(toggleFPSCounter(_:)) {
            command.state = UserDefaults.standard.bool(forKey: Self.showFPSKey) ? .on : .off
        } else if command.action == #selector(toggleSizeOptions(_:)) {
            command.state = UserDefaults.standard.bool(forKey: Self.showSizeOptionsKey) ? .on : .off
        } else if command.action == #selector(saveActiveNote(_:)) {
            command.attributes = activeBrowser?.canSaveActiveNote == true ? [] : [.disabled]
        }
        super.validate(command)
    }

    private var activeBrowser: SlateBrowser? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }),
           let browser = browser(for: active) {
            return browser
        }
        for scene in scenes {
            if let browser = browser(for: scene), browser.canSaveActiveNote {
                return browser
            }
        }
        return scenes.compactMap { browser(for: $0) }.first
    }

    private func browser(for scene: UIWindowScene) -> SlateBrowser? {
        (scene.delegate as? SlateScene)?.activeBrowser ?? recoveredScenes[scene.session.persistentIdentifier]?.activeBrowser
    }

    @objc private func saveActiveNote(_ sender: Any?) {
        activeBrowser?.saveActiveNote()
    }

    @objc private func toggleFPSCounter(_ sender: Any?) {
        let next = !UserDefaults.standard.bool(forKey: Self.showFPSKey)
        UserDefaults.standard.set(next, forKey: Self.showFPSKey)
        UIMenuSystem.main.setNeedsRebuild()
        UIMenuSystem.main.setNeedsRevalidate()
    }

    @objc private func toggleSizeOptions(_ sender: Any?) {
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: Self.showSizeOptionsKey), forKey: Self.showSizeOptionsKey)
        UIMenuSystem.main.setNeedsRevalidate()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sceneWillConnect(_:)),
            name: UIScene.willConnectNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sceneDidDisconnect(_:)),
            name: UIScene.didDisconnectNotification,
            object: nil
        )
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SlateScene.self
        return configuration
    }

    @objc private func sceneWillConnect(_ notification: Notification) {
        guard let windowScene = notification.object as? UIWindowScene,
              !(windowScene.delegate is SlateScene) else { return }
        let sceneDelegate = SlateScene()
        recoveredScenes[windowScene.session.persistentIdentifier] = sceneDelegate
        windowScene.delegate = sceneDelegate
        sceneDelegate.connect(to: windowScene)
    }

    @objc private func sceneDidDisconnect(_ notification: Notification) {
        guard let scene = notification.object as? UIScene else { return }
        recoveredScenes.removeValue(forKey: scene.session.persistentIdentifier)
    }
}

final class SlateScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var browser: SlateBrowser?
    fileprivate var activeBrowser: SlateBrowser? { browser }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        connect(to: scene, startupDocument: options.urlContexts.first?.url)
    }

    func connect(to scene: UIWindowScene, startupDocument: URL? = nil) {
        guard window == nil else { return }
        let browser = SlateBrowser()
        browser.startupDocument = startupDocument
        let window = UIWindow(windowScene: scene)
        window.rootViewController = browser
        window.backgroundColor = UIColor(named: "SplashBackground")
        self.browser = browser
        self.window = window
        window.makeKeyAndVisible()
        browser.showLaunchSplash(in: window)
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url {
            browser?.openNote(at: url)
        }
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        browser?.commitActiveViewport()
    }
}

final class SlateBrowser: UIDocumentBrowserViewController, UIDocumentBrowserViewControllerDelegate {
    var startupDocument: URL?
    private var hasStarted = false
    private var isChangingDocument = false
    private var activeDocument: SlateNoteDocument?
    private var activeSession: CanvasSession?
    private var accessURL: URL?
    private var pendingURL: URL?
    private var launchSplash: UIView?

    init() {
        super.init(forOpening: [.slateNote])
        delegate = self
        allowsDocumentCreation = true
        allowsPickingMultipleItems = false
        localizedCreateDocumentActionTitle = "New Note"
        shouldShowFileExtensions = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Use init()")
    }

    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        shouldShowFileExtensions = false
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        shouldShowFileExtensions = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasStarted else { return }
        hasStarted = true
        do {
            let startupNote = startupDocument.flatMap {
                SlateNoteDocument.isSupported($0) ? $0 : nil
            }
            startupDocument = nil
            let localNote = try prepareLocalNotes(createIfEmpty: startupNote == nil)
            if let note = startupNote ?? localNote {
                openNote(at: note, animated: false)
            } else {
                hideLaunchSplash()
            }
        } catch {
            hideLaunchSplash()
            showError("Notes Couldn’t Be Prepared", error.localizedDescription)
        }
    }

    func showLaunchSplash(in window: UIWindow) {
        guard launchSplash == nil else { return }
        let overlay = UIView(frame: window.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.backgroundColor = UIColor(named: "SplashBackground")

        let icon = UIImageView(image: UIImage(named: "SplashIcon"))
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 120),
            icon.heightAnchor.constraint(equalToConstant: 120)
        ])

        window.addSubview(overlay)
        launchSplash = overlay
    }

    private func hideLaunchSplash() {
        guard let splash = launchSplash else { return }
        launchSplash = nil
        UIView.animate(withDuration: 0.22, delay: 0, options: .curveEaseOut) {
            splash.alpha = 0
        } completion: { _ in
            splash.removeFromSuperview()
        }
    }

    var canSaveActiveNote: Bool {
        activeDocument != nil && !isChangingDocument
    }

    func saveActiveNote() {
        guard !isChangingDocument, let document = activeDocument, let session = activeSession else { return }
        session.commitViewport()
        document.update(with: session)
        document.save(to: document.fileURL, for: .forOverwriting) { [weak self] success in
            if !success {
                self?.showError("Note Couldn’t Be Saved", "Try saving again.")
            }
        }
    }

    func commitActiveViewport() {
        activeSession?.commitViewport()
        if let url = activeDocument?.fileURL {
            rememberNote(url)
        }
    }

    func documentBrowser(_ controller: UIDocumentBrowserViewController, didPickDocumentsAt urls: [URL]) {
        if let url = urls.first { openNote(at: url) }
    }

    func documentBrowser(
        _ controller: UIDocumentBrowserViewController,
        didRequestDocumentCreationWithHandler importHandler: @escaping (URL?, UIDocumentBrowserViewController.ImportMode) -> Void
    ) {
        let alert = UIAlertController(title: "New Note", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "Untitled"
            field.autocapitalizationType = .words
            field.clearButtonMode = .whileEditing
            field.returnKeyType = .done
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
            importHandler(nil, .none)
        })
        let create = UIAlertAction(title: "Create", style: .default) { [weak self, weak alert] _ in
            let raw = alert?.textFields?.first?.text ?? ""
            let name = Self.sanitizedNoteName(raw)
            do {
                let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let note = directory.appending(path: "\(name).\(SlateNoteDocument.filenameExtension)")
                try SlateNoteDocument.createBlank(at: note)
                importHandler(note, .move)
            } catch {
                importHandler(nil, .none)
                self?.showError("Note Couldn’t Be Created", error.localizedDescription)
            }
        }
        alert.addAction(create)
        alert.preferredAction = create
        (presentedViewController ?? self).present(alert, animated: true)
    }

    private static func sanitizedNoteName(_ input: String) -> String {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        for ext in SlateNoteDocument.supportedExtensions {
            let suffix = "." + ext
            if trimmed.lowercased().hasSuffix(suffix) {
                trimmed = String(trimmed.dropLast(suffix.count))
                break
            }
        }
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        let cleaned = trimmed
            .components(separatedBy: .controlCharacters.union(CharacterSet(charactersIn: "/:")))
            .joined(separator: " ")
            .trimmingCharacters(in: trimSet)
        return cleaned.isEmpty ? "Untitled" : cleaned
    }

    func documentBrowser(_ controller: UIDocumentBrowserViewController, didImportDocumentAt sourceURL: URL, toDestinationURL destinationURL: URL) {
        cleanupTempImport(at: sourceURL)
        openNote(at: destinationURL)
    }

    func documentBrowser(_ controller: UIDocumentBrowserViewController, failedToImportDocumentAt url: URL, error: Error?) {
        cleanupTempImport(at: url)
        if let error {
            showError("Note Couldn’t Be Imported", error.localizedDescription)
        }
    }

    func openNote(at url: URL, animated: Bool = true) {
        guard SlateNoteDocument.isSupported(url) else { return }
        guard !isChangingDocument else {
            pendingURL = url
            return
        }
        if let activeDocument {
            guard activeDocument.fileURL.standardizedFileURL != url.standardizedFileURL else { return }
            closeNote { [weak self] in self?.openNote(at: url, animated: animated) }
            return
        }

        isChangingDocument = true
        let document = SlateNoteDocument(fileURL: url)
        let accessed = url.startAccessingSecurityScopedResource()
        document.open { [weak self, document] success in
            guard let self else {
                if accessed { url.stopAccessingSecurityScopedResource() }
                return
            }
            guard success else {
                if accessed { url.stopAccessingSecurityScopedResource() }
                if localPath(of: url) == nil {
                    UserDefaults.standard.removeObject(forKey: "Last Note Bookmark")
                }
                isChangingDocument = false
                hideLaunchSplash()
                showError("Note Couldn’t Be Opened", "Try opening it again from Files.")
                openPendingNoteIfNeeded()
                return
            }

            activeDocument = document
            accessURL = accessed ? url : nil
            rememberNote(document.fileURL)
            let session = CanvasSession(snapshot: document.snapshot)
            activeSession = session
            session.didEdit = { [weak document, weak session] in
                guard let document, let session else { return }
                document.update(with: session)
            }
            document.setExternalReloadHandler { [weak session] snapshot in
                session?.reload(from: snapshot)
            }
            observeStateChanges(for: document)
            let editor = NoteEditorController(rootView: ContentView(session: session) { [weak self] in
                self?.closeNote()
            })
            editor.modalPresentationStyle = .fullScreen
            present(editor, animated: animated) { [weak self] in
                self?.hideLaunchSplash()
                self?.isChangingDocument = false
                self?.openPendingNoteIfNeeded()
            }
        }
    }

    private func closeNote(then completion: (() -> Void)? = nil) {
        guard !isChangingDocument, let document = activeDocument else { return }
        isChangingDocument = true
        activeSession?.commitViewport()
        presentedViewController?.view.isUserInteractionEnabled = false
        document.close { [weak self] success in
            guard let self else { return }
            guard success else {
                presentedViewController?.view.isUserInteractionEnabled = true
                isChangingDocument = false
                pendingURL = nil
                showError("Note Couldn’t Be Saved", "Your drawing is still open. Try again before leaving the note.")
                return
            }
            let savedURL = document.fileURL
            rememberNote(savedURL)
            clearStateObserver()
            activeDocument = nil
            activeSession = nil
            accessURL?.stopAccessingSecurityScopedResource()
            accessURL = nil
            dismiss(animated: true) { [weak self] in
                guard let self else { return }
                isChangingDocument = false
                if let pending = pendingURL {
                    pendingURL = nil
                    openNote(at: pending)
                } else if let completion {
                    completion()
                } else {
                    revealDocument(at: savedURL, importIfNeeded: false)
                }
            }
        }
    }

    private func openPendingNoteIfNeeded() {
        guard !isChangingDocument, let pending = pendingURL else { return }
        pendingURL = nil
        openNote(at: pending)
    }

    private func observeStateChanges(for document: SlateNoteDocument) {
        clearStateObserver()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(documentStateChanged(_:)),
            name: UIDocument.stateChangedNotification,
            object: document
        )
    }

    private func clearStateObserver() {
        NotificationCenter.default.removeObserver(self, name: UIDocument.stateChangedNotification, object: nil)
    }

    @objc private func documentStateChanged(_ notification: Notification) {
        guard let document = notification.object as? SlateNoteDocument,
              activeDocument === document else { return }
        let state = document.documentState
        if state.contains(.savingError) {
            showError("Note Couldn’t Be Saved", "Changes couldn’t be written to disk.")
        } else if state.contains(.inConflict) {
            showError("Note Has Conflicting Versions", "Another copy of this note was modified elsewhere.")
        }
    }

    private func cleanupTempImport(at url: URL) {
        let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"
        let directory = url.deletingLastPathComponent().resolvingSymlinksInPath()
        if directory.path.hasPrefix(tempRoot) {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func prepareLocalNotes(createIfEmpty: Bool) throws -> URL? {
        var documents = URL.documentsDirectory
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        var backupValues = URLResourceValues()
        backupValues.isExcludedFromBackup = true
        try? documents.setResourceValues(backupValues)
        let migrated = try LegacyLibraryMigration().migrate()
        migrateLegacyExtensions(in: documents)
        let localNotes = (FileManager.default.enumerator(at: documents, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?
            .allObjects as? [URL] ?? []).filter {
                $0.pathExtension.lowercased() == SlateNoteDocument.filenameExtension
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
        if let migrated { return migrated }
        if let relative = UserDefaults.standard.string(forKey: "Last Local Note"),
           let previous = localNotes.first(where: { localPath(of: $0) == relative }) {
            return previous
        }
        if let remembered = restoreRememberedExternalNote() {
            return remembered
        }
        if let first = localNotes.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }).first {
            return first
        }
        guard createIfEmpty else { return nil }
        let note = documents.appending(path: "Untitled." + SlateNoteDocument.filenameExtension)
        try SlateNoteDocument.createBlank(at: note)
        return note
    }

    private func migrateLegacyExtensions(in directory: URL) {
        let files = FileManager.default
        let items = files.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?
            .allObjects as? [URL] ?? []
        let lastLocal = UserDefaults.standard.string(forKey: "Last Local Note")

        for oldURL in items where oldURL.pathExtension.lowercased() == "slatenote" {
            guard (try? oldURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let folder = oldURL.deletingLastPathComponent()
            let stem = oldURL.deletingPathExtension().lastPathComponent
            var candidate = folder.appending(path: "\(stem).\(SlateNoteDocument.filenameExtension)")
            var number = 2
            while files.fileExists(atPath: candidate.path) {
                candidate = folder.appending(path: "\(stem) \(number).\(SlateNoteDocument.filenameExtension)")
                number += 1
            }
            let oldRelative = localPath(of: oldURL)
            if (try? files.moveItem(at: oldURL, to: candidate)) != nil {
                if let oldRelative, oldRelative == lastLocal, let newRelative = localPath(of: candidate) {
                    UserDefaults.standard.set(newRelative, forKey: "Last Local Note")
                }
            }
        }
    }

    private func rememberNote(_ url: URL) {
        let defaults = UserDefaults.standard
        if let relative = localPath(of: url) {
            defaults.set(relative, forKey: "Last Local Note")
            defaults.removeObject(forKey: "Last Note Bookmark")
        } else if let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(bookmark, forKey: "Last Note Bookmark")
            defaults.removeObject(forKey: "Last Local Note")
        }
    }

    private func restoreRememberedExternalNote() -> URL? {
        let defaults = UserDefaults.standard
        guard let bookmark = defaults.data(forKey: "Last Note Bookmark") else { return nil }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            defaults.removeObject(forKey: "Last Note Bookmark")
            return nil
        }

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let reachable = (try? url.checkResourceIsReachable()) == true
        let isUbiquitous = (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
        guard reachable || isUbiquitous else {
            defaults.removeObject(forKey: "Last Note Bookmark")
            return nil
        }
        if isStale, let refreshed = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(refreshed, forKey: "Last Note Bookmark")
        }
        return url
    }

    private func localPath(of url: URL) -> String? {
        let root = URL.documentsDirectory.resolvingSymlinksInPath().path + "/"
        let path = url.resolvingSymlinksInPath().path
        return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : nil
    }

    private func showError(_ title: String, _ message: String) {
        var presenter: UIViewController = self
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        guard !(presenter is UIAlertController) else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter.present(alert, animated: true)
    }
}

private final class NoteEditorController: UIHostingController<ContentView> {
    override var prefersStatusBarHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .bottom }
}
