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
        precondition(pane.paste(from: board))
        let save = NSMenuItem(title: "Save", action: NSSelectorFromString("saveDocument:"), keyEquivalent: "s")
        precondition(app.sendAction(save.action!, to: editor, from: save))
        pane.textView.insertText("后续", replacementRange: unspecified)
        wait("save followed by typing") { !file.needsFileSave || editor.saveIssue(for: file) != nil }
        precondition(editor.saveIssue(for: file) == nil)
        let written = try Data(contentsOf: a)
        let full = body + input + "后续"
        let expected = try TextEncoding.utf16LE.encode(full)
        precondition(written == expected)
        print("Immediately save after paste, type during save, compare UTF-16LE bytes passed")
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
    }
}
