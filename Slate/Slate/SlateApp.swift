import SwiftUI
import UIKit

@main
final class SlateApp: UIResponder, UIApplicationDelegate {
    static let showFPSKey = "Show FPS Counter"
    static let showSizeOptionsKey = "Toolbar Show Size Options"
    private static let canvasEditMenuID = UIMenu.Identifier("com.vivekmaddineni.Slate.edit")
    private var recoveredScenes: [String: SlateScene] = [:]

    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        builder.remove(menu: .format)

        let saveCommand = UIKeyCommand(
            title: "Save",
            image: UIImage(systemName: "square.and.arrow.down"),
            action: #selector(saveActiveNote(_:)),
            input: "s",
            modifierFlags: .command
        )
        let openFilesCommand = UIKeyCommand(
            title: "Open",
            image: UIImage(systemName: "folder"),
            action: #selector(openFiles(_:)),
            input: "o",
            modifierFlags: .command
        )
        let newNoteCommand = UIKeyCommand(
            title: "Note",
            image: UIImage(systemName: "doc"),
            action: #selector(newNote(_:)),
            input: "n",
            modifierFlags: .command
        )
        let newWorkbookCommand = UIKeyCommand(
            title: "Workbook",
            image: UIImage(systemName: "book.closed"),
            action: #selector(newWorkbook(_:)),
            input: "n",
            modifierFlags: [.command, .shift]
        )
        let newMenu = UIMenu(
            title: "New",
            image: UIImage(systemName: "plus"),
            children: [newNoteCommand, newWorkbookCommand]
        )
        let importPDFCommand = UICommand(
            title: "Import",
            image: UIImage(systemName: "doc.badge.plus"),
            action: #selector(importPDF(_:))
        )
        let recentItems = SlateBrowser.recentNoteItems()
        let recentChildren: [UIMenuElement] = recentItems.isEmpty
            ? [UIAction(title: "No Recent Notes", attributes: .disabled) { _ in }]
            : recentItems.map { item in
                UIAction(title: item.title, image: UIImage(systemName: "doc.text")) { [weak self] _ in
                    self?.activeBrowser?.openNote(at: item.url)
                }
            }
        let recentMenu = UIMenu(
            title: "Recent",
            image: UIImage(systemName: "clock.arrow.circlepath"),
            children: recentChildren
        )
        let fileCommands: [UIMenuElement] = [recentMenu, openFilesCommand, newMenu, importPDFCommand, saveCommand]
        if builder.menu(for: .file) != nil {
            builder.replaceChildren(ofMenu: .file) { _ in fileCommands }
        } else {
            let fileMenu = UIMenu(title: "File", identifier: .file, children: fileCommands)
            if builder.menu(for: .edit) != nil {
                builder.insertSibling(fileMenu, beforeMenu: .edit)
            } else {
                builder.insertChild(fileMenu, atStartOfMenu: .root)
            }
        }

        installCanvasEditMenu(in: builder)

        let fpsCommand = UICommand(
            title: "Show FPS Counter",
            image: UIImage(systemName: "speedometer"),
            action: #selector(toggleFPSCounter(_:))
        )
        let fitCommand = UICommand(
            title: "Fit to Ink",
            image: UIImage(systemName: "viewfinder"),
            action: #selector(fitToInk(_:))
        )
        let viewSection = UIMenu(title: "", options: .displayInline, children: [fitCommand, fpsCommand])
        if builder.menu(for: .view) != nil {
            builder.replaceChildren(ofMenu: .view) { children in
                children.compactMap {
                    filteredMenuElement($0, removing: [.sidebar, .toolbar], selectors: ["runToolbarCustomizationPalette:", "toggleSidebar:"])
                } + [viewSection]
            }
        } else {
            let viewMenu = UIMenu(title: "View", identifier: .view, children: [viewSection])
            builder.insertSibling(viewMenu, afterMenu: Self.canvasEditMenuID)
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
        } else if builder.menu(for: Self.canvasEditMenuID) != nil {
            builder.insertSibling(toolbarMenu, afterMenu: Self.canvasEditMenuID)
        } else {
            builder.insertChild(toolbarMenu, atEndOfMenu: .root)
        }
    }

    private func installCanvasEditMenu(in builder: UIMenuBuilder) {
        let undo = UIKeyCommand(title: "Undo", action: #selector(undoCanvasEdit(_:)), input: "z", modifierFlags: .command)
        let redo = UIKeyCommand(title: "Redo", action: #selector(redoCanvasEdit(_:)), input: "z", modifierFlags: [.command, .shift])
        let undoRedo = UIMenu(title: "", options: .displayInline, children: [undo, redo])
        let duplicate = UICommand(title: "Duplicate", image: UIImage(systemName: "plus.square.on.square"), action: #selector(duplicateCanvasSelection(_:)))
        let rotate = UICommand(title: "Rotate Clockwise", image: UIImage(systemName: "rotate.right"), action: #selector(rotateSelection(_:)))
        let existingMenu = builder.menu(for: .edit)
        let removedMenus: Set<UIMenu.Identifier> = [.undoRedo, .find, .findPanel, .autoFill]
        let removedSelectors: Set<String> = ["pasteAndMatchStyle:", "startDictation:", "orderFrontCharacterPalette:"]
        var children: [UIMenuElement] = [undoRedo]
        if builder.menu(for: .standardEdit) == nil {
            let clipboardCommands = [
                UIKeyCommand(title: "Cut", action: #selector(cut(_:)), input: "x", modifierFlags: .command),
                UIKeyCommand(title: "Copy", action: #selector(copy(_:)), input: "c", modifierFlags: .command),
                UIKeyCommand(title: "Paste", action: #selector(paste(_:)), input: "v", modifierFlags: .command),
                UIKeyCommand(title: "Select All", action: #selector(selectAll(_:)), input: "a", modifierFlags: .command)
            ]
            children.append(UIMenu(title: "", options: .displayInline, children: clipboardCommands))
        }
        children += (existingMenu?.children ?? []).compactMap {
            filteredMenuElement($0, removing: removedMenus, selectors: removedSelectors)
        }
        children.append(UIMenu(title: "", options: .displayInline, children: [duplicate, rotate]))
        // Keep the native menu without the system Edit identifier that can supply extra text commands.
        let edit = UIMenu(title: existingMenu?.title ?? "Edit", identifier: Self.canvasEditMenuID, children: children)
        if existingMenu == nil {
            builder.insertSibling(edit, afterMenu: .file)
        } else {
            builder.replace(menu: .edit, with: edit)
        }
    }

    private func filteredMenuElement(
        _ element: UIMenuElement,
        removing identifiers: Set<UIMenu.Identifier>,
        selectors: Set<String>
    ) -> UIMenuElement? {
        if let command = element as? UICommand, selectors.contains(NSStringFromSelector(command.action)) {
            return nil
        }
        guard let menu = element as? UIMenu else { return element }
        guard !identifiers.contains(menu.identifier) else { return nil }
        let children = menu.children.compactMap { filteredMenuElement($0, removing: identifiers, selectors: selectors) }
        return children.isEmpty ? nil : menu.replacingChildren(children)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(toggleFPSCounter(_:)) || action == #selector(toggleSizeOptions(_:)) {
            return true
        }
        if let enabled = noteCommandAvailability(action) {
            return enabled
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func validate(_ command: UICommand) {
        if command.action == #selector(toggleFPSCounter(_:)) {
            command.state = UserDefaults.standard.bool(forKey: Self.showFPSKey) ? .on : .off
        } else if command.action == #selector(toggleSizeOptions(_:)) {
            command.state = UserDefaults.standard.bool(forKey: Self.showSizeOptionsKey) ? .on : .off
        } else if let enabled = noteCommandAvailability(command.action) {
            command.attributes = enabled ? [] : [.disabled]
        }
        super.validate(command)
    }

    private func noteCommandAvailability(_ action: Selector) -> Bool? {
        switch action {
        case #selector(newNote(_:)), #selector(newWorkbook(_:)):
            return activeBrowser?.canCreateNewNote == true
        case #selector(saveActiveNote(_:)), #selector(openFiles(_:)):
            return activeBrowser?.canSaveActiveNote == true
        case #selector(importPDF(_:)):
            return activeBrowser?.canImportPDF == true
        case #selector(fitToInk(_:)):
            return activeBrowser?.canFitToInk == true
        case #selector(rotateSelection(_:)), #selector(duplicateCanvasSelection(_:)), #selector(cut(_:)), #selector(copy(_:)):
            return activeBrowser?.canvasForMenuCommands?.canEditSelection == true
        case #selector(paste(_:)):
            return activeBrowser?.canvasForMenuCommands != nil && HandwritingClipboard.shared.hasInk
        case #selector(selectAll(_:)):
            return activeBrowser?.canvasForMenuCommands?.canSelectAllContent == true
        case #selector(undoCanvasEdit(_:)):
            return activeBrowser?.sessionForMenuCommands?.canUndo == true
        case #selector(redoCanvasEdit(_:)):
            return activeBrowser?.sessionForMenuCommands?.canRedo == true
        default:
            return nil
        }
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

    @objc private func newNote(_ sender: Any?) {
        activeBrowser?.newNote()
    }

    @objc private func newWorkbook(_ sender: Any?) {
        activeBrowser?.newWorkbook()
    }

    @objc private func openFiles(_ sender: Any?) {
        activeBrowser?.closeNote()
    }

    @objc private func importPDF(_ sender: Any?) {
        activeBrowser?.presentPDFImporter()
    }

    @objc private func fitToInk(_ sender: Any?) {
        activeBrowser?.fitToInk()
    }

    @objc private func rotateSelection(_ sender: Any?) {
        activeBrowser?.canvasForMenuCommands?.rotateSelection()
    }

    @objc private func duplicateCanvasSelection(_ sender: Any?) {
        activeBrowser?.canvasForMenuCommands?.duplicateSelection()
    }

    override func cut(_ sender: Any?) {
        activeBrowser?.canvasForMenuCommands?.cutSelection()
    }

    override func copy(_ sender: Any?) {
        activeBrowser?.canvasForMenuCommands?.copySelection()
    }

    override func paste(_ sender: Any?) {
        activeBrowser?.canvasForMenuCommands?.pasteAtViewportCenter()
    }

    override func selectAll(_ sender: Any?) {
        activeBrowser?.canvasForMenuCommands?.selectAllContent()
    }

    @objc private func undoCanvasEdit(_ sender: Any?) {
        activeBrowser?.sessionForMenuCommands?.undo()
    }

    @objc private func redoCanvasEdit(_ sender: Any?) {
        activeBrowser?.sessionForMenuCommands?.redo()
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

    func sceneWillResignActive(_ scene: UIScene) {
        browser?.hideSystemBar()
    }
}

struct SlateRecentNoteItem {
    let title: String
    let url: URL
}

private struct SlateRecentNote: Codable {
    var relativePath: String?
    var bookmark: Data?
    var title: String
}

final class SlateBrowser: UIDocumentBrowserViewController, UIDocumentBrowserViewControllerDelegate {
    private static let recentNotesKey = "Recent Notes"
    private static let maxRecentNotes = 10
    var startupDocument: URL?
    private var hasStarted = false
    private var isChangingDocument = false
    private var activeDocument: SlateNoteDocument?
    private var noteSession: CanvasSession?
    private var activeWorkbook: WorkbookSession?
    private var activeSession: CanvasSession? { activeWorkbook?.canvas ?? noteSession }
    private var editorPresentation: NoteEditorPresentation?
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

    static func recentNoteItems() -> [SlateRecentNoteItem] {
        recentNotes().compactMap { entry in
            guard let url = resolvedURL(for: entry) else { return nil }
            if entry.relativePath != nil,
               !FileManager.default.fileExists(atPath: url.path) {
                return nil
            }
            let filename = url.deletingPathExtension().lastPathComponent
            return SlateRecentNoteItem(title: filename.isEmpty ? entry.title : filename, url: url)
        }
    }

    private static func resolvedURL(for entry: SlateRecentNote) -> URL? {
        if let relativePath = entry.relativePath {
            return URL.documentsDirectory.appending(path: relativePath)
        }
        guard let bookmark = entry.bookmark else { return nil }
        var isStale = false
        return try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }

    private static func recentNotes() -> [SlateRecentNote] {
        guard let data = UserDefaults.standard.data(forKey: recentNotesKey),
              let entries = try? JSONDecoder().decode([SlateRecentNote].self, from: data) else { return [] }
        return entries
    }

    private static func saveRecentNotes(_ entries: [SlateRecentNote]) {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: recentNotesKey)
        }
        DispatchQueue.main.async {
            UIMenuSystem.main.setNeedsRebuild()
        }
    }

    private func rememberRecentNote(_ url: URL) {
        let title = url.deletingPathExtension().lastPathComponent
        let entry: SlateRecentNote
        if let relative = localPath(of: url) {
            entry = SlateRecentNote(relativePath: relative, bookmark: nil, title: title)
        } else if let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            entry = SlateRecentNote(relativePath: nil, bookmark: bookmark, title: title)
        } else {
            return
        }
        let target = url.standardizedFileURL
        var entries = Self.recentNotes()
        entries.removeAll { existing in
            if let entryRelative = existing.relativePath, let relative = entry.relativePath {
                return entryRelative == relative
            }
            if let resolved = Self.resolvedURL(for: existing) {
                return resolved.standardizedFileURL == target
            }
            return existing.bookmark == entry.bookmark
        }
        entries.insert(entry, at: 0)
        if entries.count > Self.maxRecentNotes {
            entries = Array(entries.prefix(Self.maxRecentNotes))
        }
        Self.saveRecentNotes(entries)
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

    var canCreateNewNote: Bool {
        guard !isChangingDocument else { return false }
        if activeDocument == nil { return presentedViewController == nil }
        return presentedViewController?.presentedViewController == nil
    }

    var canImportPDF: Bool {
        canSaveActiveNote && editorPresentation?.canImportPDF == true && presentedViewController?.presentedViewController == nil
    }

    var canFitToInk: Bool {
        canvasForMenuCommands != nil && activeSession?.inkBounds.isNull == false
    }

    fileprivate var canvasForMenuCommands: WritingCanvas? {
        guard canSaveActiveNote, presentedViewController?.presentedViewController == nil else { return nil }
        return editorPresentation?.canvas
    }

    fileprivate var sessionForMenuCommands: CanvasSession? {
        canvasForMenuCommands == nil ? nil : activeSession
    }

    func presentPDFImporter() {
        guard canImportPDF else { return }
        editorPresentation?.showsPDFImporter = true
    }

    func fitToInk() {
        guard canFitToInk else { return }
        canvasForMenuCommands?.fitToInk()
    }

    func saveActiveNote() {
        guard !isChangingDocument, let document = activeDocument, let session = activeSession else { return }
        session.commitViewport()
        document.update(with: session, workbook: activeWorkbook)
        document.save(to: document.fileURL, for: .forOverwriting) { [weak self] success in
            if success {
                self?.rememberNote(document.fileURL)
            } else {
                self?.showError("Note Couldn’t Be Saved", "Try saving again.")
            }
        }
    }

    func commitActiveViewport() {
        activeSession?.commitViewport()
        if let document = activeDocument, let session = activeSession {
            document.update(with: session, workbook: activeWorkbook)
            document.save(to: document.fileURL, for: .forOverwriting) { [weak self] success in
                if success {
                    self?.rememberNote(document.fileURL)
                }
            }
        }
        if let url = activeDocument?.fileURL {
            rememberNote(url)
        }
    }

    func hideSystemBar() {
        editorPresentation?.systemBarProgress = 0
    }

    func documentBrowser(_ controller: UIDocumentBrowserViewController, didPickDocumentsAt urls: [URL]) {
        if let url = urls.first { openNote(at: url) }
    }

    func documentBrowser(
        _ controller: UIDocumentBrowserViewController,
        didRequestDocumentCreationWithHandler importHandler: @escaping (URL?, UIDocumentBrowserViewController.ImportMode) -> Void
    ) {
        presentNewNotePrompt(onCancel: { importHandler(nil, .none) }) { [weak self] name in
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
    }

    func newWorkbookFromToolbar() {
        whenPresentable { [weak self] in self?.newWorkbook() }
    }

    private func whenPresentable(_ action: @escaping () -> Void, attempts: Int = 30) {
        guard !isChangingDocument else { return }
        let blocked = activeDocument == nil
            ? presentedViewController != nil
            : presentedViewController?.presentedViewController != nil
        if !blocked {
            action()
        } else if attempts > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.whenPresentable(action, attempts: attempts - 1)
            }
        }
    }

    func newNote() {
        guard canCreateNewNote else { return }
        presentNewNotePrompt { [weak self] name in
            guard let self else { return }
            if activeDocument != nil {
                closeNote { [weak self] in self?.createLocalNote(named: name) }
            } else {
                createLocalNote(named: name)
            }
        }
    }

    func newWorkbook() {
        guard canCreateNewNote else { return }
        let presenter = presentedViewController ?? self
        let setup = WorkbookSetup(onClose: { [weak presenter] in presenter?.dismiss(animated: true) }) { [weak self, weak presenter] name, workbook in
            guard let self, let presenter else { return }
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Workbook" : Self.sanitizedNoteName(name)
            presenter.dismiss(animated: true) { [weak self] in
                guard let self else { return }
                if activeDocument != nil {
                    closeNote { [weak self] in self?.createLocalNote(named: title, workbook: workbook) }
                } else {
                    createLocalNote(named: title, workbook: workbook)
                }
            }
        }
        let host = UIHostingController(rootView: setup)
        host.modalPresentationStyle = .overFullScreen
        host.modalTransitionStyle = .crossDissolve
        host.view.backgroundColor = .clear
        host.view.accessibilityViewIsModal = true
        presenter.present(host, animated: true)
    }

    private func createLocalNote(named name: String, workbook: WorkbookData? = nil) {
        let directory = URL.documentsDirectory
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            var note = directory.appending(path: "\(name).\(SlateNoteDocument.filenameExtension)")
            var suffix = 2
            while fileManager.fileExists(atPath: note.path) {
                note = directory.appending(path: "\(name) \(suffix).\(SlateNoteDocument.filenameExtension)")
                suffix += 1
            }
            try SlateNoteDocument.createBlank(at: note, workbook: workbook)
            openNote(at: note)
        } catch {
            showError("Note Couldn’t Be Created", error.localizedDescription)
        }
    }

    private func presentNewNotePrompt(onCancel: @escaping () -> Void = {}, onCreate: @escaping (String) -> Void) {
        let alert = UIAlertController(title: "New Note", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "Untitled"
            field.autocapitalizationType = .words
            field.clearButtonMode = .whileEditing
            field.returnKeyType = .done
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
            onCancel()
        })
        let create = UIAlertAction(title: "Create", style: .default) { [weak alert] _ in
            let raw = alert?.textFields?.first?.text ?? ""
            onCreate(Self.sanitizedNoteName(raw))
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
            let snapshot = document.snapshot
            let presentation = NoteEditorPresentation()
            presentation.openDocument = { [weak self] in self?.closeNote() }
            presentation.createWorkbook = { [weak self] in self?.newWorkbookFromToolbar() }
            presentation.importDocument = { [weak self] in self?.presentPDFImporter() }
            editorPresentation = presentation
            let editor: UIViewController
            if let data = snapshot.workbook, data.problems.indices.contains(data.current) {
                let workbook = WorkbookSession(data: data)
                activeWorkbook = workbook
                workbook.didEdit = { [weak document, weak workbook] in
                    guard let workbook else { return }
                    document?.update(with: workbook.canvas, workbook: workbook)
                }
                editor = UIHostingController(rootView: WorkbookEditor(workbook: workbook, presentation: presentation))
            } else {
                let session = CanvasSession(snapshot: snapshot)
                noteSession = session
                session.didEdit = { [weak document, weak session] in
                    guard let session else { return }
                    document?.update(with: session)
                }
                document.setExternalReloadHandler { [weak session] snapshot in
                    session?.reload(from: snapshot)
                }
                editor = UIHostingController(rootView: ContentView(session: session, presentation: presentation))
            }
            observeStateChanges(for: document)
            editor.modalPresentationStyle = .fullScreen
            present(editor, animated: animated) { [weak self] in
                self?.hideLaunchSplash()
                self?.isChangingDocument = false
                self?.openPendingNoteIfNeeded()
            }
        }
    }

    fileprivate func closeNote(then completion: (() -> Void)? = nil) {
        guard !isChangingDocument, let document = activeDocument else { return }
        hideSystemBar()
        isChangingDocument = true
        activeSession?.commitViewport()
        if let session = activeSession {
            document.update(with: session, workbook: activeWorkbook)
        }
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
            noteSession = nil
            activeWorkbook = nil
            editorPresentation = nil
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
        rememberRecentNote(url)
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
