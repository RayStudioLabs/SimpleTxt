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
    private(set) var theme = UserDefaults.standard.string(forKey: SimpleTxt.themePreference)
        .flatMap(EditorTheme.init(rawValue:)) ?? .solarizedLight
    private(set) var language: InterfaceLanguage
    private var languagePreference: String
    private var workspace = WorkspaceState()
    private let store: WorkspaceStore
    private var windows: [UUID: EditorWindow] = [:]
    private var panes: [UUID: EditorPane] = [:]
    private var accessErrors: [UUID: SaveIssue] = [:]
    private var workspaceError: SaveIssue?
    private var canWriteWorkspace = true
    private var autosave: Timer?
    private var launched = false
    private var terminating = false
    private var pendingOpens: [URL] = []
    private let recentMenu = NSMenu()
    private var localizedMenuItems: [(item: NSMenuItem, key: String)] = []

    private weak var mergeTarget: EditorWindow?

    init(store: WorkspaceStore = WorkspaceStore()) {
        self.store = store
        let preference = UserDefaults.standard.string(forKey: Self.languagePreferenceKey) ?? InterfaceLanguage.system
        languagePreference = InterfaceLanguage(rawValue: preference)?.rawValue ?? InterfaceLanguage.system
        language = InterfaceLanguage.resolve(preference)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = theme.appearance
        do {
            workspace = try store.load()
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
        if windows.isEmpty { newWindow() }
        scheduleAutosave()
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if launched {
            open(urls)
        } else {
            pendingOpens.append(contentsOf: urls)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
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
        guard flushAutosave() else {
            alert(language.text("workspaceSaveUnavailable"),
                  detail: workspaceError?.text(in: language) ?? language.text("checkDraftPermissions"))
            return .terminateCancel
        }
        terminating = true
        return .terminateNow
    }

    private var activeWindow: EditorWindow? {
        if let window = NSApp.keyWindow?.windowController as? EditorWindow,
           windows[window.session.id] != nil {
            return window
        }
        return workspace.activeWindowID.flatMap { windows[$0] } ?? windows.values.first
    }

    private var allDocuments: [TextDocument] {
        workspace.windows.flatMap(\.tabs) + workspace.closedTabs
    }

    private func restoreWindows() {
        guard windows.isEmpty else { return }
        let activeWindowID = workspace.activeWindowID
        workspace.windows.removeAll { $0.tabs.isEmpty }
        for session in workspace.windows {
            session.tabs.forEach(refreshFile)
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
        restoreWindows()
        let document = workspace.newDocument()
        addWindow(with: document)
    }

    @objc private func newTabCommand() {
        restoreWindows()
        if let activeWindow { newTab(in: activeWindow) } else { newWindow() }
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
        let pane = EditorPane(text: document.text) { [weak self, weak document] text in
            guard let self, let document else { return }
            document.edit(text)
            self.scheduleAutosave()
        }
        pane.apply(theme.palette)
        pane.applyLanguage(language)
        panes[document.id] = pane
        return pane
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
        panes.removeValue(forKey: document.id)
        if controller.session.tabs.isEmpty {
            window.close()
        } else {
            controller.reload()
            _ = flushAutosave()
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
        for tab in session.tabs { panes.removeValue(forKey: tab.id) }
        _ = flushAutosave()
    }

    @objc private func closeCurrentTab() {
        guard let activeWindow, let document = activeWindow.session.selection else { return }
        closeTab(document, in: activeWindow)
    }

    @objc private func closeCurrentWindow() { activeWindow?.window?.performClose(nil) }

    @objc private func reopenClosedTab() {
        guard let document = workspace.closedTabs.popLast() else { return }
        restoreWindows()
        refreshFile(document)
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

    func moveTab(_ id: UUID, to target: EditorWindow, at index: Int) -> Bool {
        guard let source = sourceOfTab(id),
              let oldIndex = source.session.tabs.firstIndex(where: { $0.id == id })
        else { return false }

        let document = source.session.tabs[oldIndex]
        let adjustedIndex = source === target && oldIndex < index ? index - 1 : index
        source.session.remove(document)
        if source !== target {
            if source.session.tabs.isEmpty { removeEmptyWindow(source) } else { source.reload() }
        }
        target.session.tabs.insert(document, at: max(0, min(adjustedIndex, target.session.tabs.count)))
        select(document, in: target)
        target.window?.makeKeyAndOrderFront(nil)
        return true
    }

    func finishTabDrag(_ id: UUID, at point: NSPoint) {
        guard let source = sourceOfTab(id) else { return }
        if let target = window(at: point, excluding: source), let window = target.window {
            _ = moveTab(id, to: target, at: target.insertionIndex(at: window.convertPoint(fromScreen: point)))
        } else if source.window?.frame.contains(point) == false,
                  NSScreen.screens.contains(where: { $0.visibleFrame.contains(point) }) {
            detach(id, from: source, near: point)
        }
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
        for window in NSApp.orderedWindows where window.isVisible && !window.isMiniaturized {
            guard let controller = window.windowController as? EditorWindow,
                  controller !== source, window.frame.contains(point) else { continue }
            return window.attachedSheet == nil ? controller : nil
        }
        return nil
    }

    func dragWindow(_ source: EditorWindow, to point: NSPoint?, ended: Bool) {
        let candidate = point.flatMap { window(at: $0, excluding: source) }
        let destination = point.flatMap { candidate?.isInTabBar($0) == true ? candidate : nil }
        if destination !== mergeTarget || ended {
            mergeTarget?.highlightDrop(false)
            mergeTarget = ended ? nil : destination
            mergeTarget?.highlightDrop(true)
        }
        if ended, let destination, let point { merge(source, into: destination, at: point) }
    }

    private func merge(_ source: EditorWindow, into target: EditorWindow, at point: NSPoint) {
        guard let window = target.window, let selected = source.session.selection else { return }
        let index = target.insertionIndex(at: window.convertPoint(fromScreen: point))
        target.session.tabs.insert(contentsOf: source.session.tabs, at: index)
        removeEmptyWindow(source)
        select(selected, in: target)
        window.makeKeyAndOrderFront(nil)
    }

    private func refreshFile(_ document: TextDocument) {
        do {
            try document.reload()
            accessErrors.removeValue(forKey: document.id)
        } catch {
            accessErrors[document.id] = .wrapped("readFileFailed", error)
        }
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
        restoreWindows()
        var anchorID = tabID
        for url in urls {
            do {
                if let session = workspace.windows.first(where: { $0.tabs.contains { $0.refersTo(url) } }),
                   let document = session.tabs.first(where: { $0.refersTo(url) }),
                   let controller = windows[session.id] {
                    select(document, in: controller)
                    controller.window?.makeKeyAndOrderFront(nil)
                    recordRecentFile(url)
                    continue
                }
                let document: TextDocument
                if let index = workspace.closedTabs.lastIndex(where: { $0.refersTo(url) }) {
                    document = workspace.closedTabs.remove(at: index)
                    refreshFile(document)
                } else {
                    document = try TextDocument(fileURL: url)
                }
                if let controller = window(forTab: anchorID) ?? activeWindow {
                    addTab(document, to: controller, after: anchorID)
                    controller.window?.makeKeyAndOrderFront(nil)
                } else {
                    addWindow(with: document)
                }
                if anchorID != nil { anchorID = document.id }
                recordRecentFile(url)
            } catch {
                alert(language.text("openFileFailed", url.lastPathComponent), detail: language.describe(error))
            }
        }
    }

    private var recentFilePaths: [String] {
        UserDefaults.standard.stringArray(forKey: Self.recentFilesPreference) ?? []
    }

    private func recordRecentFile(_ url: URL) {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        var paths = recentFilePaths.filter { $0 != path }
        paths.insert(path, at: 0)
        updateRecentFiles(paths)
    }

    private func updateRecentFiles(_ paths: [String]) {
        UserDefaults.standard.set(Array(paths.prefix(Self.recentFilesLimit)), forKey: Self.recentFilesPreference)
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
                do {
                    let openTabs = self.workspace.windows.flatMap(\.tabs)
                    let unsavedClosedTabs = self.workspace.closedTabs.filter(\.needsFileSave)
                    if (openTabs + unsavedClosedTabs).contains(where: { $0.id != document.id && $0.refersTo(url) }) {
                        throw DocumentError.alreadyOpen
                    }
                    try document.save(to: url)
                    self.recordRecentFile(url)
                    self.workspace.closedTabs.removeAll { !$0.needsFileSave && $0.refersTo(url) }
                    self.accessErrors.removeValue(forKey: document.id)
                    self.sourceOfTab(document.id)?.reload()
                    _ = self.flushAutosave()
                } catch {
                    self.alert(self.language.text("saveFileFailed", document.displayName(in: self.language)),
                               detail: self.language.describe(error), in: window)
                }
            }
        } else {
            _ = flushAutosave()
            if let error = accessErrors[document.id] ?? workspaceError {
                alert(language.text("saveProblem"), detail: error.text(in: language), in: window)
            } else if let url = document.fileURL {
                recordRecentFile(url)
            }
        }
    }

    private func scheduleAutosave() {
        guard autosave == nil, !terminating else { return }
        let timer = Timer(timeInterval: 0.55, target: self, selector: #selector(runAutosave),
                          userInfo: nil, repeats: false)
        autosave = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func runAutosave() { _ = flushAutosave() }

    @discardableResult
    private func flushAutosave() -> Bool {
        autosave?.invalidate()
        autosave = nil
        let previousWorkspaceError = workspaceError?.text(in: language)
        let previousAccessErrors = accessErrors.mapValues { $0.text(in: language) }
        var saved = false
        if canWriteWorkspace {
            do {
                try store.save(workspace)
                workspaceError = nil
                saved = true
            } catch {
                workspaceError = .wrapped("draftAutosaveFailed", error)
            }
        }

        var fileChanged = false
        for document in allDocuments where document.needsFileSave {
            do {
                try document.writeToCurrentFile()
                accessErrors.removeValue(forKey: document.id)
                fileChanged = true
            } catch {
                accessErrors[document.id] = .error(error)
            }
        }

        if saved && fileChanged {
            do {
                try store.save(workspace)
            } catch {
                workspaceError = .wrapped("workspaceUpdateFailed", error)
            }
        }
        if previousWorkspaceError != workspaceError?.text(in: language)
            || previousAccessErrors != accessErrors.mapValues({ $0.text(in: language) }) {
            windows.values.forEach { $0.refreshTabs() }
        }
        return saved
    }

    func saveIssue(for document: TextDocument) -> String? {
        (workspaceError ?? accessErrors[document.id])?.text(in: language)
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

    private func alert(_ title: String, detail: String = "", in window: NSWindow? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: language.text("ok"))
        if let window, window.attachedSheet == nil {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    @objc private func selectTheme(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let next = EditorTheme(rawValue: id),
              next != theme else { return }
        theme = next
        UserDefaults.standard.set(next.rawValue, forKey: Self.themePreference)
        NSApp.appearance = next.appearance
        let palette = next.palette
        panes.values.forEach { $0.apply(palette) }
        windows.values.forEach { $0.apply(next, palette: palette) }
    }

    @objc private func selectLanguage(_ item: NSMenuItem) {
        guard let preference = item.representedObject as? String else { return }
        languagePreference = preference
        UserDefaults.standard.set(preference, forKey: Self.languagePreferenceKey)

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
        case #selector(saveDocument(_:)), #selector(saveDocumentAs(_:)):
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
        add(file, "newWindow", #selector(newWindow), "n", target: self)
        add(file, "newTab", #selector(newTabCommand), "t", target: self)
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
        let find = NSMenuItem(title: "", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "f")
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        edit.addItem(find)
        localizedMenuItems.append((find, "find"))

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
