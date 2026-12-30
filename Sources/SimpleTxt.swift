import AppKit
import UniformTypeIdentifiers

@MainActor
final class SimpleTxt: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private struct RecentFileAction {
        let path: String
        let tabID: UUID?
    }

    private enum SaveIssue {
        case message(String)
        case wrapped(String, Error)
        case error(Error)

        func text(in language: InterfaceLanguage) -> String {
            switch self {
            case .message(let key): language.text(key)
            case .wrapped(let key, let error): language.text(key, language.describe(error))
            case .error(let error): language.describe(error)
            }
        }
    }

    private static let themePreference = "colorTheme"
    private static let languagePreferenceKey = "interfaceLanguage"
    private static let recentFilesPreference = "recentFiles"
    private static let recentFilesLimit = 50
    private let preferences: UserDefaults
    private(set) var theme: EditorTheme
    private(set) var language: InterfaceLanguage
    private var languagePreference: String
    private var workspace = WorkspaceState()
    private let store: WorkspaceStore
    private var windows: [UUID: EditorWindow] = [:]
#if SIMPLETXT_TESTS
    var onTestWindowCreated: ((EditorWindow) -> Void)?
#endif
    private var panes: [UUID: EditorPane] = [:]
    private var accessErrors: [UUID: SaveIssue] = [:]
    private var workspaceError: SaveIssue?
    private var canWriteWorkspace = true
    private var autosave: Timer?
    private var launching: BackgroundJob<Result<WorkspaceState, Error>>?
    private var editingSince: Date?
    private var saving: BackgroundJob<WorkspaceWrite>?
    private var savingAs: BackgroundJob<Result<Void, Error>>?
    private var queuedSaves = Set<UUID>()
    private var restoring: [UUID: BackgroundJob<Result<Error?, Error>>] = [:]
    private struct Opening {
        let url: URL
        let job: BackgroundJob<Result<TextDocument, Error>>
    }
    private var opening: [UUID: Opening] = [:]
    private var launched = false
    private var terminating = false
    private var pendingOpens: [URL] = []
    private let recentMenu = NSMenu()
    private var localizedMenuItems: [(item: NSMenuItem, key: String)] = []

    private weak var dropTarget: EditorWindow?

    init(store: WorkspaceStore = WorkspaceStore(), preferences: UserDefaults = .standard) {
        self.store = store
        self.preferences = preferences
        theme = preferences.string(forKey: Self.themePreference).flatMap(EditorTheme.init(rawValue:)) ?? .solarizedLight
        let preference = preferences.string(forKey: Self.languagePreferenceKey) ?? InterfaceLanguage.system
        languagePreference = InterfaceLanguage(rawValue: preference)?.rawValue ?? InterfaceLanguage.system
        language = InterfaceLanguage.resolve(preference)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = theme.appearance
        if store.needsStreaming {
            launching = BackgroundJob(on: DocumentQueues.reads, run: { [store] in
                Result { try store.load() }
            }) { [weak self] in self?.finishLaunch($0) }
        } else {
            finishLaunch(Result { try store.load() })
        }
    }

    private func finishLaunch(_ result: Result<WorkspaceState, Error>) {
        launching = nil
        do {
            workspace = try result.get()
        } catch {
            do {
                let backup = try store.preserveUnreadableFile()
                alert(language.text("restoreWorkspaceFailed"), detail: language.text("workspaceBackup", backup.path))
            } catch {
                canWriteWorkspace = false
                workspaceError = .message("workspaceUnreadable")
                alert(language.text("readWorkspaceFailed"), detail: language.describe(error))
            }
        }

        restoreWindows()
        launched = true
        open(pendingOpens)
        pendingOpens.removeAll()
        if windows.isEmpty && opening.isEmpty { newWindow() }
        scheduleAutosave()
#if !SIMPLETXT_TESTS
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
#endif
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if launched {
            open(urls)
        } else {
            pendingOpens.append(contentsOf: urls)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if launching != nil { return true }
        if !hasVisibleWindows {
            restoreWindows()
            if let window = activeWindow?.window {
                window.deminiaturize(nil)
                window.makeKeyAndOrderFront(nil)
            } else {
                newWindow()
            }
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        launching?.finish()
        guard flushAutosave() else {
            alert(language.text("workspaceSaveUnavailable"),
                  detail: workspaceError?.text(in: language) ?? language.text("checkDraftPermissions"))
            return .terminateCancel
        }
        terminating = true
        return .terminateNow
    }

    var activeWindow: EditorWindow? {
        if let window = NSApp.keyWindow?.windowController as? EditorWindow,
           windows[window.session.id] != nil {
            return window
        }
        return workspace.activeWindowID.flatMap { windows[$0] } ?? windows.values.first
    }

    private func restoreWindows() {
        guard windows.isEmpty else { return }
        let activeWindowID = workspace.activeWindowID
        workspace.windows.removeAll { $0.tabs.isEmpty }
        for session in workspace.windows {
            createWindow(for: session)
        }
        if let activeWindowID { windows[activeWindowID]?.window?.makeKeyAndOrderFront(nil) }
    }

    private func createWindow(for session: WindowSession) {
        let frame = session.frame.map(NSRectFromString)
            .flatMap { $0.width >= 390 && $0.height >= 280 ? fitToScreen($0) : nil }
            ?? defaultFrame()
        let controller = EditorWindow(session: session, frame: frame, appController: self)
        windows[session.id] = controller
#if SIMPLETXT_TESTS
        onTestWindowCreated?(controller)
#endif
        session.frame = NSStringFromRect(frame)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private func defaultFrame() -> NSRect {
        if let frame = activeWindow?.window?.frame {
            return fitToScreen(frame.offsetBy(dx: 32, dy: -32))
        }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = NSSize(width: min(820, screen.width - 42), height: min(620, screen.height - 42))
        return NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    private func fitToScreen(_ frame: NSRect) -> NSRect {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) })
                ?? NSScreen.main else { return frame }
        let area = screen.visibleFrame
        let width = min(frame.width, area.width)
        let height = min(frame.height, area.height)
        return NSRect(x: max(area.minX, min(frame.minX, area.maxX - width)),
                      y: max(area.minY, min(frame.minY, area.maxY - height)),
                      width: width, height: height)
    }

    private func addWindow(with document: TextDocument, near point: NSPoint? = nil) {
        var frame = defaultFrame()
        if let point {
            frame.origin = NSPoint(x: point.x - 55, y: point.y - frame.height + 32)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
                let area = screen.visibleFrame
                frame.origin.x = max(area.minX, min(frame.minX, area.maxX - frame.width))
                frame.origin.y = max(area.minY, min(frame.minY, area.maxY - frame.height))
            }
        }
        let session = WindowSession(document: document, frame: frame)
        workspace.windows.append(session)
        createWindow(for: session)
        scheduleAutosave()
    }

    @objc func newWindow() {
        launching?.finish()
        restoreWindows()
        let document = workspace.newDocument()
        addWindow(with: document)
    }

    @objc private func newTabCommand() {
        launching?.finish()
        restoreWindows()
        guard let controller = activeWindow else {
            addWindow(with: workspace.newDocument())
            return
        }
        newTab(in: controller)
        if let window = controller.window, window.isMiniaturized { window.deminiaturize(nil) }
    }

    func newTab(in controller: EditorWindow) {
        let document = workspace.newDocument()
        addTab(document, to: controller)
    }

    private func addTab(_ document: TextDocument, to controller: EditorWindow, after tabID: UUID? = nil) {
        let anchor = tabID.flatMap { id in controller.session.tabs.firstIndex { $0.id == id } }
        let index = anchor.map { $0 + 1 } ?? controller.session.tabs.count
        controller.session.tabs.insert(document, at: index)
        select(document, in: controller)
    }

    func select(_ document: TextDocument, in controller: EditorWindow) {
        controller.session.selectedID = document.id
        controller.reload()
        scheduleAutosave()
    }

    func pane(for document: TextDocument) -> EditorPane {
        if let pane = panes[document.id] { return pane }
        let pane = EditorPane(document: document, onChange: { [weak self] in
            self?.scheduleAutosave(editing: document)
        }, onError: { [weak self] error in
            guard let self else { return }
            self.alert(self.language.text("documentBody"), detail: self.language.describe(error),
                       in: self.sourceOfTab(document.id)?.window)
        })
        pane.apply(theme.palette)
        pane.applyLanguage(language)
        panes[document.id] = pane
        if document.snapshot == nil { restore(document, in: pane) }
        return pane
    }

    private func restore(_ document: TextDocument, in pane: EditorPane) {
        let copy = TextDocument(copying: document)
        restoring[document.id] = BackgroundJob(on: DocumentQueues.reads, run: { [store] in
            Result { try copy.restore(in: store) }
        }) { [weak self, weak pane] result in
            guard let self, let pane else { return }
            self.restoring[document.id] = nil
            switch result {
            case .success(let warning):
                // A concurrent retry may already have persisted this draft.
                document.acceptRestore(copy)
                if !document.needsFileSave {
                    self.accessErrors[document.id] = warning.map { .wrapped("readFileFailed", $0) }
                }
                pane.showDocument()
                self.scheduleAutosave()
            case .failure(let error):
                self.accessErrors[document.id] = .error(error)
                pane.stopLoading()
                self.alert(self.language.text("openFileFailed", document.displayName(in: self.language)),
                           detail: self.language.describe(error), in: self.sourceOfTab(document.id)?.window)
            }
            self.sourceOfTab(document.id)?.refreshTabs()
        }
    }

    private func discardPane(for document: TextDocument) {
        savingAs?.finish()
        panes.removeValue(forKey: document.id)?.finishPendingEdits()
        restoring.removeValue(forKey: document.id)
        queuedSaves.remove(document.id)
        document.unload(in: store)
    }

    func didFocus(_ controller: EditorWindow) {
        workspace.activeWindowID = controller.session.id
        scheduleAutosave()
    }

    func updateFrame(_ controller: EditorWindow) {
        guard let window = controller.window, windows[controller.session.id] != nil else { return }
        controller.session.frame = NSStringFromRect(window.frame)
        scheduleAutosave()
    }

    func closeTab(_ document: TextDocument, in controller: EditorWindow) {
        guard let window = controller.window, window.attachedSheet == nil else { return }
        controller.session.remove(document)
        workspace.closedTabs.append(document)
        discardPane(for: document)
        if controller.session.tabs.isEmpty {
            window.close()
        } else {
            controller.reload()
            runAutosave()
        }
    }

    func didClose(_ controller: EditorWindow) {
        guard !terminating, windows.removeValue(forKey: controller.session.id) != nil else { return }
        let session = controller.session
        if windows.isEmpty, !session.tabs.isEmpty {
            // Leave the last window in the saved workspace for the next reopen or launch.
            workspace.activeWindowID = session.id
        } else {
            workspace.closedTabs.append(contentsOf: session.tabs.filter { $0.id != session.selectedID })
            if let selected = session.selection { workspace.closedTabs.append(selected) }
            workspace.windows.removeAll { $0.id == session.id }
            if workspace.activeWindowID == session.id { workspace.activeWindowID = nil }
        }
        controller.removeEditor()
        for tab in session.tabs { discardPane(for: tab) }
        runAutosave()
    }

    @objc private func closeCurrentTab() {
        guard let activeWindow, let document = activeWindow.session.selection else { return }
        closeTab(document, in: activeWindow)
    }

    @objc private func closeCurrentWindow() { activeWindow?.window?.performClose(nil) }

    @objc private func reopenClosedTab() {
        launching?.finish()
        savingAs?.finish()
        guard let document = workspace.closedTabs.popLast() else { return }
        restoreWindows()
        if let activeWindow { addTab(document, to: activeWindow) } else { addWindow(with: document) }
    }

    @objc private func previousTab() { cycleTabs(by: -1) }
    @objc private func nextTab() { cycleTabs(by: 1) }

    private func cycleTabs(by amount: Int) {
        guard let activeWindow else { return }
        let tabs = activeWindow.session.tabs
        guard let index = tabs.firstIndex(where: { $0.id == activeWindow.session.selectedID }) else { return }
        select(tabs[(index + amount + tabs.count) % tabs.count], in: activeWindow)
    }

    private func removeEmptyWindow(_ controller: EditorWindow) {
        let id = controller.session.id
        windows.removeValue(forKey: id)
        workspace.windows.removeAll { $0.id == id }
        if workspace.activeWindowID == id { workspace.activeWindowID = nil }
        controller.removeEditor()
        controller.window?.close()
    }

    private func sourceOfTab(_ id: UUID) -> EditorWindow? {
        windows.values.first { $0.session.tabs.contains { $0.id == id } }
    }

    private func moveTab(_ document: TextDocument, from source: EditorWindow, to target: EditorWindow, at index: Int) {
        guard let adjustedIndex = target.destinationIndex(for: document.id, at: index) else { return }
        source.session.remove(document)
        if source !== target {
            if source.session.tabs.isEmpty { removeEmptyWindow(source) } else { source.reload() }
        }
        target.session.tabs.insert(document, at: adjustedIndex)
        select(document, in: target)
        target.window?.makeKeyAndOrderFront(nil)
    }

    private func detach(_ id: UUID, from source: EditorWindow, near point: NSPoint? = nil) {
        guard let document = source.session.tabs.first(where: { $0.id == id }) else { return }
        if source.session.tabs.count == 1 {
            if let point, let frame = source.window?.frame {
                let moved = NSRect(x: point.x - 55, y: point.y - frame.height + 32,
                                   width: frame.width, height: frame.height)
                source.window?.setFrame(fitToScreen(moved), display: true)
            }
            source.window?.makeKeyAndOrderFront(nil)
            return
        }
        source.session.remove(document)
        source.reload()
        addWindow(with: document, near: point)
    }

    @objc private func detachCurrentTab() {
        guard let activeWindow, let document = activeWindow.session.selection else { return }
        detach(document.id, from: activeWindow)
    }

    private func window(at point: NSPoint, excluding source: EditorWindow) -> EditorWindow? {
#if SIMPLETXT_TESTS
        // The test windows are never ordered onto the user's screen.
        let candidates = windows.values.compactMap(\.window)
#else
        let candidates = NSApp.orderedWindows.filter { $0.isVisible && !$0.isMiniaturized }
#endif
        for window in candidates {
            guard let controller = window.windowController as? EditorWindow,
                  controller !== source, window.frame.contains(point) else { continue }
            return controller
        }
        return nil
    }

    // A nil tab means a whole-window drag; a nil point cancels the gesture.
    func drag(_ source: EditorWindow, tab id: UUID?, to point: NSPoint?, ended: Bool) {
        let document = id.flatMap { id in source.session.tabs.first { $0.id == id } }
        guard let point, source.window?.attachedSheet == nil, id == nil || document != nil else {
            source.hideDragLabel()
            dropTarget?.clearDrop()
            dropTarget = nil
            return
        }

        // The frontmost window receives its own tab drops, but a moving
        // window must look through itself to find the merge destination.
        let inside = document != nil && source.window?.frame.contains(point) == true
        let candidate = inside ? source : window(at: point, excluding: source)
        let acceptsBody = document != nil && !inside
        let target = candidate.flatMap {
            $0.window?.attachedSheet == nil && (acceptsBody || $0.isInTabBar(point)) ? $0 : nil
        }
        if dropTarget !== target || ended {
            dropTarget?.clearDrop(restoreScroll: dropTarget !== target)
            dropTarget = ended ? nil : target
        }
        if !ended {
            if let document { source.showDragLabel(document, at: point) }
            target?.previewDrop(for: id, at: point)
            return
        }
        source.hideDragLabel()
        if let target {
            let index = target.insertionIndex(at: point)
            if let document {
                moveTab(document, from: source, to: target, at: index)
            } else {
                merge(source, into: target, at: index)
            }
        } else if candidate == nil, let id, NSScreen.screens.contains(where: { $0.visibleFrame.contains(point) }) {
            detach(id, from: source, near: point)
        }
    }

    private func merge(_ source: EditorWindow, into target: EditorWindow, at index: Int) {
        guard let window = target.window, let selected = source.session.selection else { return }
        target.session.tabs.insert(contentsOf: source.session.tabs, at: index)
        removeEmptyWindow(source)
        select(selected, in: target)
        window.makeKeyAndOrderFront(nil)
    }

    private func window(forTab tabID: UUID?) -> EditorWindow? {
        if let tabID { return sourceOfTab(tabID) }
        return activeWindow
    }

    @objc private func openPanel(_ item: NSMenuItem) {
        let tabID = item.representedObject as? UUID
        let window = window(forTab: tabID)?.window
        guard tabID == nil || window != nil, window?.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.prompt = language.text("openButton")
        panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if let window {
            panel.beginSheetModal(for: window) { [weak self] response in
                if response == .OK { self?.open(panel.urls, after: tabID) }
            }
        } else if panel.runModal() == .OK {
            open(panel.urls, after: tabID)
        }
    }

    private func open(_ urls: [URL], after tabID: UUID? = nil) {
        guard !urls.isEmpty else { return }
        if !launched { pendingOpens.append(contentsOf: urls); return }
        savingAs?.finish()
        restoreWindows()
        openNext(urls[...], in: window(forTab: tabID)?.session.id, after: tabID)
    }

    // Open a selection in order, and recheck identity after each background
    // read in case another window opened or saved the same file meanwhile.
    private func openNext(_ urls: ArraySlice<URL>, in windowID: UUID?, after tabID: UUID?) {
        guard let url = urls.first, !terminating else { return }
        savingAs?.finish()
        let id = UUID()
        func finish(_ result: Result<TextDocument, Error>?) {
            if opening.removeValue(forKey: id) != nil { windowID.flatMap { windows[$0] }?.endedOpening() }
            var anchor = tabID
            if let session = workspace.windows.first(where: { $0.tabs.contains { $0.refersTo(url) } }),
               let existing = session.tabs.first(where: { $0.refersTo(url) }),
               let controller = windows[session.id] {
                select(existing, in: controller)
                controller.window?.makeKeyAndOrderFront(nil)
                recordRecentFile(url)
            } else {
                do {
                    let document: TextDocument
                    if let index = workspace.closedTabs.lastIndex(where: { $0.refersTo(url) }) {
                        document = workspace.closedTabs.remove(at: index)
                    } else if let result {
                        document = try result.get()
                    } else { return }
                    if let controller = tabID.flatMap(sourceOfTab) ?? windowID.flatMap({ windows[$0] }) ?? activeWindow {
                        addTab(document, to: controller, after: anchor)
                        controller.window?.makeKeyAndOrderFront(nil)
                    } else {
                        addWindow(with: document)
                    }
                    if anchor != nil { anchor = document.id }
                    recordRecentFile(url)
                } catch {
                    alert(language.text("openFileFailed", url.lastPathComponent), detail: language.describe(error))
                }
            }
            if urls.count > 1 {
                openNext(urls.dropFirst(), in: windowID ?? activeWindow?.session.id, after: anchor)
            } else if windows.isEmpty && opening.isEmpty {
                newWindow()
            }
        }
        if workspace.documents.contains(where: { $0.refersTo(url) }) {
            finish(nil)
        } else {
            windowID.flatMap { windows[$0] }?.beganOpening()
            let job = BackgroundJob(on: DocumentQueues.reads, run: {
                Result { try TextDocument(fileURL: url) }
            }, completion: { result in
                if !self.terminating { finish(result) }
            })
            opening[id] = Opening(url: url, job: job)
        }
    }

    private var recentFilePaths: [String] {
        preferences.stringArray(forKey: Self.recentFilesPreference) ?? []
    }

    private func recordRecentFile(_ url: URL) {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        var paths = recentFilePaths.filter { $0 != path }
        paths.insert(path, at: 0)
        updateRecentFiles(paths)
    }

    private func updateRecentFiles(_ paths: [String]) {
        preferences.set(Array(paths.prefix(Self.recentFilesLimit)), forKey: Self.recentFilesPreference)
        populateRecentMenu(recentMenu)
    }

    private func populateRecentMenu(_ menu: NSMenu, forTab tabID: UUID? = nil) {
        menu.removeAllItems()
        for path in recentFilePaths.prefix(Self.recentFilesLimit) {
            let title = URL(fileURLWithPath: path).lastPathComponent
            let item = NSMenuItem(title: title, action: #selector(openRecentFile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = RecentFileAction(path: path, tabID: tabID)
            item.toolTip = path
            menu.addItem(item)
        }
        if menu.items.isEmpty {
            menu.addItem(NSMenuItem(title: language.text("noRecent"), action: nil, keyEquivalent: ""))
        }
    }

    @objc private func openRecentFile(_ item: NSMenuItem) {
        guard let action = item.representedObject as? RecentFileAction else { return }
        let path = action.path
        if FileManager.default.fileExists(atPath: path) {
            open([URL(fileURLWithPath: path)], after: action.tabID)
            return
        }

        let alert = NSAlert()
        alert.messageText = language.text("fileNotFound")
        alert.informativeText = path
        alert.addButton(withTitle: language.text("cancel"))
        alert.addButton(withTitle: language.text("removeRecent"))
        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            self.updateRecentFiles(self.recentFilePaths.filter { $0 != path })
        }
        if let window = window(forTab: action.tabID)?.window, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    func tabMenu(for tabID: UUID) -> NSMenu {
        let menu = NSMenu()
        let actions: [(String, Selector)] = [
            ("save", #selector(saveDocument(_:))),
            ("saveAs", #selector(saveDocumentAs(_:))),
            ("open", #selector(openPanel(_:)))
        ]
        for (key, action) in actions {
            let item = NSMenuItem(title: language.text(key), action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = tabID
            menu.addItem(item)
        }
        let recent = NSMenuItem(title: recentMenu.title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: recent.title)
        populateRecentMenu(submenu, forTab: tabID)
        recent.submenu = submenu
        menu.addItem(recent)
        return menu
    }

    @objc private func saveDocument(_ item: NSMenuItem) {
        save(choosingLocation: false, tabID: item.representedObject as? UUID)
    }

    @objc private func saveDocumentAs(_ item: NSMenuItem) {
        save(choosingLocation: true, tabID: item.representedObject as? UUID)
    }

    private func save(choosingLocation: Bool, tabID: UUID?) {
        guard let controller = window(forTab: tabID), let window = controller.window,
              window.attachedSheet == nil else { return }
        let target = tabID.flatMap { id in controller.session.tabs.first { $0.id == id } }
        guard let document = target ?? controller.session.selection else { return }
        if choosingLocation || document.fileURL == nil {
            let panel = NSSavePanel()
            panel.prompt = language.text("save")
            panel.allowedContentTypes = [.plainText]
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = document.displayName(in: language)
            panel.directoryURL = document.fileURL?.deletingLastPathComponent()
            panel.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .OK, let url = panel.url else { return }
                do { try self.saveAs(document, to: url, in: window) }
                catch {
                    self.alert(self.language.text("saveFileFailed", document.displayName(in: self.language)),
                               detail: self.language.describe(error), in: window)
                }
            }
        } else {
            requestSave(document)
        }
    }

    // Keep the event loop free while a paste, replacement or earlier save
    // finishes. Recheck the latest revision when the queued command runs.
    private func requestSave(_ document: TextDocument) {
        guard let window = sourceOfTab(document.id)?.window, queuedSaves.insert(document.id).inserted else { return }
        let retry = { [weak self] in
            guard let self else { return }
            self.queuedSaves.remove(document.id)
            self.requestSave(document)
        }
        if let savingAs { savingAs.afterCommit(retry); return }
        if let saving { saving.afterCommit(retry); return }
        let pane = pane(for: document)
        if let loading = restoring[document.id] { loading.afterCommit(retry); return }
        if pane.deferSaveUntilEdited(retry) { return }
        queuedSaves.remove(document.id)
        pane.finishPendingEdits()
        startAutosave { [weak self, weak window] in
            guard let self else { return }
            if let issue = self.accessErrors[document.id] ?? self.workspaceError {
                self.alert(self.language.text("saveProblem"), detail: issue.text(in: self.language), in: window)
            } else if let url = document.fileURL {
                self.recordRecentFile(url)
            }
        }
    }

    func saveAs(_ document: TextDocument, to selectedURL: URL, in window: NSWindow?) throws {
        let target = try SaveDestination(selectedURL)
        let url = target.url
        prepareForSave(document)
        let openTabs = workspace.windows.flatMap(\.tabs)
        let unsavedClosedTabs = workspace.closedTabs.filter(\.needsFileSave)
        if opening.values.contains(where: { TextDocument.sameFile($0.url, url) })
            || (openTabs + unsavedClosedTabs).contains(where: { $0.id != document.id && $0.refersTo(url) }) {
            throw DocumentError.alreadyOpen
        }
        guard document.snapshot != nil else { throw CocoaError(.fileReadCorruptFile) }
        let copy = TextDocument(copying: document)
        savingAs = BackgroundJob(on: DocumentQueues.saves, run: {
            Result { try copy.save(as: target) }
        }) { [weak self, weak window] result in
            guard let self else { return }
            self.savingAs = nil
            switch result {
            case .success:
                document.acceptSaveAs(copy)
                self.recordRecentFile(url)
                self.workspace.closedTabs.removeAll {
                    $0.id != document.id && !$0.needsFileSave && $0.refersTo(url)
                }
                self.accessErrors.removeValue(forKey: document.id)
                self.sourceOfTab(document.id)?.reload()
                self.runAutosave()
            case .failure(let error):
                self.alert(self.language.text("saveFileFailed", document.displayName(in: self.language)),
                           detail: self.language.describe(error), in: window)
            }
        }
    }

    private func prepareForSave(_ document: TextDocument) {
        // A context-menu save can target a restored tab not yet displayed.
        if document.snapshot == nil { _ = pane(for: document) }
        restoring[document.id]?.finish()
        panes[document.id]?.finishPendingEdits()
        savingAs?.finish()
        while let saving { saving.finish() }
    }

    private func scheduleAutosave(editing document: TextDocument? = nil) {
        // Coalesce bursts on large files, but still checkpoint sustained typing.
        if let value = document?.snapshot, TextViewport.needsPaging(value) {
            let now = Date()
            if editingSince == nil { editingSince = now }
            if let editingSince, now.timeIntervalSince(editingSince) < 5 {
                autosave?.invalidate()
                autosave = nil
            }
        }
        guard autosave == nil, !terminating else { return }
        let timer = Timer(timeInterval: 0.55, target: self, selector: #selector(runAutosave),
                          userInfo: nil, repeats: false)
        autosave = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func runAutosave() {
        autosave?.invalidate()
        autosave = nil
        if saving != nil || savingAs != nil {
            scheduleAutosave()
        } else {
            startAutosave()
        }
    }

    private func startAutosave(completion: (() -> Void)? = nil) {
        autosave?.invalidate()
        autosave = nil
        editingSince = nil
        let state = workspace.checkpoint()
        saving = BackgroundJob(on: DocumentQueues.saves, run: { [store, canWriteWorkspace] in
            WorkspaceWrite(state, store: store, canWriteWorkspace: canWriteWorkspace)
        }) { [weak self] write in
            guard let self else { return }
            self.saving = nil
            self.apply(write)
            completion?()
        }
    }

    private func apply(_ write: WorkspaceWrite) {
        let previousWorkspaceError = workspaceError?.text(in: language)
        let previousAccessErrors = accessErrors.mapValues { $0.text(in: language) }
        if canWriteWorkspace {
            workspaceError = write.workspaceError.map {
                .wrapped(write.saved ? "workspaceUpdateFailed" : "draftAutosaveFailed", $0)
            }
        }
        var current: [UUID: TextDocument] = [:]
        for document in workspace.documents { current[document.id] = document }
        for saved in write.documents {
            guard let document = current[saved.id] else { continue }
            let written = write.written.contains(saved.id)
            document.acceptCheckpoint(saved, wroteFile: written, savedWorkspace: write.saved)
            if written { accessErrors[saved.id] = nil }
            if let error = write.fileErrors[saved.id] { accessErrors[saved.id] = .error(error) }
            if write.saved && panes[saved.id] == nil { document.unload(in: store) }
        }
        if previousWorkspaceError != workspaceError?.text(in: language)
            || previousAccessErrors != accessErrors.mapValues({ $0.text(in: language) }) {
            windows.values.forEach { $0.refreshTabs() }
        }
    }

    @discardableResult
    private func flushAutosave() -> Bool {
        panes.values.forEach { $0.finishPendingEdits() }
        savingAs?.finish()
        while let saving { saving.finish() }
        startAutosave()
        saving?.finish()
        return workspaceError == nil
    }

    func saveIssue(for document: TextDocument) -> String? {
        (workspaceError ?? accessErrors[document.id])?.text(in: language)
    }

    @objc private func findInDocument(_ item: NSMenuItem) {
        guard let document = activeWindow?.session.selection else { return }
        pane(for: document).textView.performFindPanelAction(item)
    }

    @objc private func associateTextFiles() {
        let type = UTType(filenameExtension: "txt") ?? .plainText
        Task {
            do {
                try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type)
                alert(language.text("defaultAppSet"), in: activeWindow?.window)
            } catch {
                alert(language.text("defaultAppFailed"), detail: language.describe(error), in: activeWindow?.window)
            }
        }
    }

#if SIMPLETXT_TESTS
    var onTestAlert: ((String, String) -> Void)?
#endif

    private func alert(_ title: String, detail: String = "", in window: NSWindow? = nil) {
#if SIMPLETXT_TESTS
        guard let onTestAlert else { preconditionFailure("Unexpected alert: \(title) \(detail)") }
        onTestAlert(title, detail)
#else
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: language.text("ok"))
        if let window, window.attachedSheet == nil {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
#endif
    }

    @objc private func selectTheme(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let next = EditorTheme(rawValue: id),
              next != theme else { return }
        theme = next
        preferences.set(next.rawValue, forKey: Self.themePreference)
        NSApp.appearance = next.appearance
        let palette = next.palette
        panes.values.forEach { $0.apply(palette) }
        windows.values.forEach { $0.apply(next, palette: palette) }
    }

    @objc private func selectLanguage(_ item: NSMenuItem) {
        guard let preference = item.representedObject as? String else { return }
        languagePreference = preference
        preferences.set(preference, forKey: Self.languagePreferenceKey)

        let next = InterfaceLanguage.resolve(preference)
        guard next != language else { return }
        language = next
        updateMenuLanguage()
        panes.values.forEach { $0.applyLanguage(next) }
        windows.values.forEach { $0.applyLanguage() }
    }

    private func updateMenuLanguage() {
        for (item, key) in localizedMenuItems {
            let title = language.text(key)
            item.title = title
            item.submenu?.title = title
        }
        populateRecentMenu(recentMenu)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(selectTheme(_:)):
            item.state = (item.representedObject as? String) == theme.rawValue ? .on : .off
            return true
        case #selector(selectLanguage(_:)):
            item.state = (item.representedObject as? String) == languagePreference ? .on : .off
            return true
        case #selector(reopenClosedTab): return !workspace.closedTabs.isEmpty
        case #selector(previousTab), #selector(nextTab), #selector(detachCurrentTab):
            return (activeWindow?.session.tabs.count ?? 0) > 1
        case #selector(saveDocument(_:)), #selector(saveDocumentAs(_:)), #selector(findInDocument(_:)):
            guard let window = window(forTab: item.representedObject as? UUID)?.window else { return false }
            return window.attachedSheet == nil
        case #selector(closeCurrentTab), #selector(closeCurrentWindow):
            return activeWindow != nil && activeWindow?.window?.attachedSheet == nil
        default: return true
        }
    }

    func installMenus() {
        let mainMenu = NSMenu()
        func makeMenu(_ title: String, localized: Bool = true) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            mainMenu.addItem(item)
            item.submenu = menu
            if localized { localizedMenuItems.append((item, title)) }
            return menu
        }

        func add(_ menu: NSMenu, _ titleKey: String, _ action: Selector, _ key: String = "",
                 modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            menu.addItem(item)
            localizedMenuItems.append((item, titleKey))
        }

        let app = makeMenu("SimpleTxt", localized: false)
        add(app, "aboutApp", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp)
        app.addItem(.separator())
        add(app, "setDefaultApp", #selector(associateTextFiles), target: self)
        app.addItem(.separator())
        add(app, "hideApp", #selector(NSApplication.hide(_:)), "h", target: NSApp)
        add(app, "quitApp", #selector(NSApplication.terminate(_:)), "q", target: NSApp)

        let file = makeMenu("file")
        add(file, "newFile", #selector(newTabCommand), "n", target: self)
        add(file, "newTab", #selector(newTabCommand), "t", target: self)
        add(file, "newWindow", #selector(newWindow), "N", modifiers: [.command, .shift], target: self)
        add(file, "open", #selector(openPanel(_:)), "o", target: self)
        let recent = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        recent.submenu = recentMenu
        file.addItem(recent)
        localizedMenuItems.append((recent, "openRecent"))
        file.addItem(.separator())
        add(file, "save", #selector(saveDocument(_:)), "s", target: self)
        add(file, "saveAs", #selector(saveDocumentAs(_:)), "s", modifiers: [.command, .shift], target: self)
        file.addItem(.separator())
        add(file, "closeTab", #selector(closeCurrentTab), "w", target: self)
        add(file, "closeWindow", #selector(closeCurrentWindow), "w", modifiers: [.command, .shift], target: self)
        add(file, "reopenClosedTab", #selector(reopenClosedTab), "t",
            modifiers: [.command, .shift], target: self)

        let edit = makeMenu("edit")
        add(edit, "undo", NSSelectorFromString("undo:"), "z")
        add(edit, "redo", NSSelectorFromString("redo:"), "z", modifiers: [.command, .shift])
        edit.addItem(.separator())
        add(edit, "cut", #selector(NSText.cut(_:)), "x")
        add(edit, "copy", #selector(NSText.copy(_:)), "c")
        add(edit, "paste", #selector(NSText.paste(_:)), "v")
        add(edit, "selectAll", #selector(NSText.selectAll(_:)), "a")
        for (name, action, key) in [("find", NSTextFinder.Action.showFindInterface, "f"),
                                    ("findNext", .nextMatch, "g"), ("findPrevious", .previousMatch, "g")] {
            let find = NSMenuItem(title: "", action: #selector(findInDocument(_:)), keyEquivalent: key)
            find.target = self
            find.tag = action.rawValue
            if action == .previousMatch { find.keyEquivalentModifierMask = [.command, .shift] }
            edit.addItem(find)
            localizedMenuItems.append((find, name))
        }

        let appearance = makeMenu("appearance")
        let languageItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let languageMenu = NSMenu()
        languageItem.submenu = languageMenu
        appearance.addItem(languageItem)
        localizedMenuItems.append((languageItem, "language"))

        func addLanguage(_ title: String, preference: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preference
            item.state = preference == languagePreference ? .on : .off
            languageMenu.addItem(item)
            return item
        }
        let system = addLanguage("", preference: InterfaceLanguage.system)
        localizedMenuItems.append((system, "systemLanguage"))
        languageMenu.addItem(.separator())
        for supported in InterfaceLanguage.allCases {
            _ = addLanguage(supported.name, preference: supported.rawValue)
        }
        appearance.addItem(.separator())
        for theme in EditorTheme.allCases {
            let item = NSMenuItem(title: theme.title, action: #selector(selectTheme(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = theme.rawValue
            item.state = theme == self.theme ? .on : .off
            appearance.addItem(item)
        }

        let window = makeMenu("window")
        add(window, "minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(window, "moveToNewWindow", #selector(detachCurrentTab), target: self)
        add(window, "previousTab", #selector(previousTab), "[", modifiers: [.command, .shift], target: self)
        add(window, "nextTab", #selector(nextTab), "]", modifiers: [.command, .shift], target: self)
        updateMenuLanguage()
        NSApp.windowsMenu = window
        NSApp.mainMenu = mainMenu
    }
}

#if !SIMPLETXT_TESTS
@main
enum SimpleTxtMain {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
#if DEBUG
        let testWorkspace = ProcessInfo.processInfo.environment["SIMPLETXT_TEST_WORKSPACE"].map { URL(fileURLWithPath: $0) }
        let editor = SimpleTxt(store: WorkspaceStore(file: testWorkspace))
#else
        let editor = SimpleTxt()
#endif
        application.delegate = editor
        editor.installMenus()
        application.run()
    }
}
#endif
