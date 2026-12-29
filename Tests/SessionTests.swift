import AppKit

@MainActor
enum SessionTests {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        setbuf(stdout, nil)
        let manager = FileManager.default
        let testID = UUID().uuidString
        let root = manager.temporaryDirectory.appendingPathComponent(testID, isDirectory: true)
        let preferences = UserDefaults(suiteName: testID)!
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            preferences.removePersistentDomain(forName: testID)
            try? manager.removeItem(at: root)
        }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let workspace = root.appendingPathComponent("Workspace.json")
        let a = root.appendingPathComponent("第一个.txt")
        let b = root.appendingPathComponent("第二个.txt")
        let c = root.appendingPathComponent("另存.txt")
        let body = String(repeating: "原目录🙂\r\n下一行\n", count: 46_000)
        let input = String(repeating: "Pasted 🎊 文本\n", count: 100_000)
        try TextEncoding.utf16LE.encode(body).write(to: a)
        try Data("B".utf8).write(to: b)
        board.clearContents()
        precondition(board.setData(Data(input.utf8), forType: .string))
        let unspecified = NSRange(location: NSNotFound, length: 0)
        let launched = Notification(name: NSApplication.didFinishLaunchingNotification)
        func openApp() -> SimpleTxt {
            let editor = SimpleTxt(store: WorkspaceStore(file: workspace), preferences: preferences)
            editor.installMenus()
            editor.applicationDidFinishLaunching(launched)
            return editor
        }
        func wait(_ message: String, until: () -> Bool) {
            let limit = Date(timeIntervalSinceNow: 20)
            while !until() {
                precondition(Date() < limit, "timed out waiting for " + message)
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
        }
        func verify(_ doc: TextDocument, _ text: String) throws {
            let snapshot = doc.snapshot!
            let captured = try snapshot.read(NSRange(0..<snapshot.length))
            precondition(captured.utf8.elementsEqual(text.utf8))
        }

        let editor = openApp()
        let controller = editor.activeWindow!
        let draft = controller.session.selection!
        let raced = root.appendingPathComponent("竞争.txt")
        for external in ["created", "replaced"] {
            var detail: String?
            editor.onTestAlert = { _, message in detail = message }
            do {
                DocumentQueues.saves.isSuspended = true
                defer { DocumentQueues.saves.isSuspended = false }
                try editor.saveAs(draft, to: raced, in: controller.window)
                try Data(external.utf8).write(to: raced, options: .atomic)
            }
            wait("Save As conflict") { detail != nil || draft.fileURL != nil }
            editor.onTestAlert = nil
            let observed = try Data(contentsOf: raced)
            precondition(detail == editor.language.describe(DocumentError.changedOnDisk))
            precondition(draft.fileURL == nil && observed == Data(external.utf8))
        }
        print("Save As kept external files created or replaced while the write was queued")
        editor.application(app, open: [a, b, a])
        do {
            try editor.saveAs(draft, to: a, in: controller.window)
            preconditionFailure("Save As accepted the file currently being opened")
        } catch DocumentError.alreadyOpen {}
        wait("multiple open") { controller.session.tabs.count == 3 && controller.session.selection?.fileURL == a }
        let file = controller.session.selection!
        precondition(controller.session.tabs[1] === file)
        let pane = editor.pane(for: file)
        precondition(pane.viewport.isPaged && pane.textView.isEditable)
        try verify(file, body)
        print("Open, duplicate focus and tab order passed")
        pane.textView.moveToEndOfDocument(nil)
        DocumentQueues.insertions.isSuspended = true
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { DocumentQueues.insertions.isSuspended = false }
        precondition(pane.paste(from: board))
        let save = NSMenuItem(title: "Save", action: NSSelectorFromString("saveDocument:"), keyEquivalent: "s")
        precondition(app.sendAction(save.action!, to: editor, from: save))
        precondition(file.snapshot!.length == body.utf16.count, "Save blocked until paste finished")
        DocumentQueues.insertions.isSuspended = false
        pane.textView.insertText("后续", replacementRange: unspecified)
        wait("save followed by typing") { !file.needsFileSave || editor.saveIssue(for: file) != nil }
        precondition(editor.saveIssue(for: file) == nil)
        let written = try Data(contentsOf: a)
        let full = body + input + "后续"
        let expected = try TextEncoding.utf16LE.encode(full)
        precondition(written == expected)
        print("Immediately save after paste, type during save, compare UTF-16LE bytes passed")
        let commands = app.mainMenu!.items.compactMap(\.submenu).flatMap(\.items)
        func find(_ action: NSTextFinder.Action) {
            let item = commands.first { $0.action == NSSelectorFromString("findInDocument:") && $0.tag == action.rawValue }!
            precondition(app.sendAction(item.action!, to: item.target, from: item))
        }
        pane.textView.moveToBeginningOfDocument(nil)
        find(.showFindInterface)
        let bar = pane.scrollView.findBarView!
        let fields = bar.subviews.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews)
            .compactMap { $0 as? NSTextField }.filter(\.isEditable)
        let query = fields.first { $0 is NSSearchField }!
        let replacement = fields.first { !($0 is NSSearchField) }!
        query.stringValue = "Pasted"
        replacement.stringValue = "新内容"
        find(.nextMatch)
        wait("find from menu") { pane.viewport.selection.location == body.utf16.count }
        find(.previousMatch)
        wait("backward wrap") { pane.viewport.selection.location > full.utf16.count - 50 }
        let priorRevision = file.revision
        pane.find(.replaceAll)
        precondition(app.sendAction(save.action!, to: editor, from: save))
        wait("replace all followed by save") { file.revision > priorRevision && !file.needsFileSave }
        let replaced = body + input.replacingOccurrences(of: "Pasted", with: "新内容") + "后续"
        let afterReplace = try Data(contentsOf: a)
        let updatedBytes = try TextEncoding.utf16LE.encode(replaced)
        precondition(afterReplace == updatedBytes)
        pane.find(.hideFindInterface)
        pane.undo()
        try verify(file, full)
        precondition(app.sendAction(save.action!, to: editor, from: save))
        wait("restore after replace all") { !file.needsFileSave }
        print("Find menu, reverse wrap, 100,000 replacements, immediate save and single undo passed")
        editor.select(draft, in: controller)
        let draftPane = editor.pane(for: draft)
        precondition(draftPane.paste(from: board))
        editor.closeTab(draft, in: controller)
        precondition(app.sendAction(NSSelectorFromString("reopenClosedTab"), to: editor, from: nil))
        precondition(controller.session.selection?.id == draft.id)
        wait("reopen closed draft") { draft.snapshot != nil }
        try verify(draft, input)
        print("Close during paste and reopen passed")
        try editor.saveAs(draft, to: c, in: controller.window)
        editor.pane(for: draft).textView.moveToEndOfDocument(nil)
        editor.pane(for: draft).textView.insertText("尾", replacementRange: unspecified)
        wait("typing during save as") { draft.fileURL == c && !draft.needsFileSave }
        let copied = try Data(contentsOf: c)
        precondition(copied == Data((input + "尾").utf8))
        print("Save As while editing a draft passed")
        editor.newTab(in: controller)
        let last = controller.session.selection!
        let lastPane = editor.pane(for: last)
        precondition(lastPane.paste(from: board))
        precondition(editor.applicationShouldTerminate(app) == .terminateNow)
        let restored = openApp()
        let nextWindow = restored.activeWindow!
        let restoredDraft = nextWindow.session.selection!
        wait("load last draft") { restoredDraft.snapshot != nil }
        try verify(restoredDraft, input)
        precondition(nextWindow.session.tabs.count == 4)
        precondition(nextWindow.session.tabs[0].snapshot == nil)
        let data = try Data(contentsOf: workspace)
        precondition(data.count < 4096)
        print("Quit during paste, restore selected tab and keep inactive bodies unloaded passed", data.count, "bytes")
        let inactive = nextWindow.session.tabs[0]
        let d = root.appendingPathComponent("inactive.txt")
        try restored.saveAs(inactive, to: d, in: nextWindow.window)
        wait("context save as") { inactive.fileURL == d }
        let saved = try Data(contentsOf: d)
        precondition(saved == Data(full.utf8))
        try Data("outside".utf8).write(to: d)
        let activePane = restored.pane(for: inactive)
        activePane.textView.insertText("a", replacementRange: unspecified)
        wait("external edit") { restored.saveIssue(for: inactive) != nil }
        let other = try Data(contentsOf: d)
        precondition(other == Data("outside".utf8) && inactive.needsFileSave)
        precondition(restored.applicationShouldTerminate(app) == .terminateNow)
        let afterConflict = try WorkspaceStore(file: workspace).load().documents[0]
        precondition(afterConflict.needsFileSave)
        try afterConflict.loadDraft(in: WorkspaceStore(file: workspace))
        try verify(afterConflict, "a" + full)
        print("Save an inactive restored tab and preserve conflict draft passed")
        try newFileCommands(in: root, preferences: preferences)
    }

    private static func newFileCommands(in root: URL, preferences: UserDefaults) throws {
        let store = WorkspaceStore(file: root.appendingPathComponent("Tabs.json"))
        let editor = SimpleTxt(store: store, preferences: preferences)
        // Record every creation, including a window that might be merged and closed before returning.
        var created: [EditorWindow] = []
        editor.onTestWindowCreated = { created.append($0) }
        editor.installMenus()
        editor.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let items = NSApp.mainMenu!.items.compactMap(\.submenu).flatMap(\.items)
        func command(_ key: String, modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let matches = items.filter { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers }
            precondition(matches.count == 1)
            return matches[0]
        }
        func send(_ item: NSMenuItem) {
            precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
        }
        let newFile = command("n")
        let newTab = command("t")
        let newWindow = command("N", modifiers: [.command, .shift])
        let languageItems = items.compactMap(\.submenu).flatMap(\.items)
        for language in InterfaceLanguage.allCases {
            send(languageItems.first { $0.representedObject as? String == language.rawValue }!)
            precondition(newFile.title == language.text("newFile") && newTab.title == language.text("newTab"))
            precondition(newWindow.title == language.text("newWindow"))
        }

        let first = created[0]
        let window = first.window!
        func press(_ key: String, code: UInt16, modifiers: NSEvent.ModifierFlags = .command) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                         characters: key, charactersIgnoringModifiers: key,
                                         isARepeat: false, keyCode: code)!
            precondition(NSApp.mainMenu!.performKeyEquivalent(with: event), "No menu action for " + key)
        }
        let original = first.session.selection!
        let pane = editor.pane(for: original)
        pane.textView.insertText("保留原稿", replacementRange: NSRange(location: NSNotFound, length: 0))
        press("n", code: 45)
        let blank = first.session.selection!
        precondition(blank !== original && blank.fileURL == nil && blank.snapshot?.length == 0)
        precondition(editor.pane(for: blank).textView.window === window)
        press("t", code: 17)
        let plus = window.contentView!.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }
            .first { $0.action == NSSelectorFromString("addTab") }!
        precondition(NSApp.sendAction(plus.action!, to: plus.target, from: plus))
        precondition(created.count == 1 && first.session.tabs.count == 4)
        precondition(first.session.selection === first.session.tabs.last && first.session.tabs.first === original)
        precondition(pane.textView.string == "保留原稿")

        press("N", code: 45, modifiers: [.command, .shift])
        precondition(created.count == 2 && created[1].session.tabs.count == 1)
        let second = created[1]
        // Offscreen windows never become key, so replay their focus callbacks.
        editor.didFocus(second)
        send(newFile)
        precondition(first.session.tabs.count == 4 && second.session.tabs.count == 2)
        editor.didFocus(first)
        send(newFile)
        precondition(created.count == 2 && first.session.tabs.count == 5 && second.session.tabs.count == 2)

        editor.didClose(second)
        editor.didClose(first)
        precondition(editor.activeWindow == nil)
        send(newFile)
        let restored = editor.activeWindow!
        precondition(created.count == 3 && restored.session.tabs.count == 6)
        precondition(restored.session.tabs.first === original && restored.session.selection === restored.session.tabs.last)
        for tab in restored.session.tabs.reversed() { editor.closeTab(tab, in: restored) }
        precondition(editor.activeWindow == nil)
        send(newFile)
        precondition(created.count == 4 && editor.activeWindow?.session.tabs.count == 1)
        precondition(editor.applicationShouldTerminate(NSApp) == .terminateNow)
        let saved = try store.load().closedTabs.first { $0.id == original.id }!
        try saved.loadDraft(in: store)
        try WorkspaceTests.compare(saved, "保留原稿")
        print("New File, New Tab and + created no transient windows. Separate window, focus and reopen passed.")
    }
}
