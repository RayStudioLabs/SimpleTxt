import AppKit
import CryptoKit

// One scenario per process so /usr/bin/time -l includes the entire editor,
// clipboard value and test harness, without accumulating earlier peaks.
@MainActor
enum LargeFileTests {
    static func run(_ scenario: String) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        setbuf(stdout, nil)
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let preferences = UserDefaults(suiteName: id)!
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            preferences.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        let manifest = root.appendingPathComponent("Workspace.json")
        if scenario == "migration" {
            try migrate(manifest, preferences: preferences)
            return
        }
        let url = root.appendingPathComponent("large.txt")
        let editor = SimpleTxt(store: WorkspaceStore(file: manifest), preferences: preferences)
        editor.installMenus()
        editor.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let window = editor.activeWindow!
        let draft = window.session.selection!
        let initial = editor.pane(for: draft)
        try draw(initial, to: "empty")
        if scenario == "baseline" {
            precondition(editor.applicationShouldTerminate(app) == .terminateNow)
            print("Empty editor")
            return
        }
        let row = "文本" + String(repeating: "a", count: 52) + "😄\r\n"
        precondition(row.utf8.count == 64)
        let pasted = scenario == "paste"
        let single = scenario == "single"
        let block = single ? String(repeating: "abcd", count: 16_384) : String(repeating: row, count: pasted ? 100 : 1024)
        let count = pasted ? 1000 : 2048
        let size = block.utf8.count * count
        let length = block.utf16.count * count
        let time: Date
        let doc: TextDocument
        if pasted {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try autoreleasepool {
                var data = Data(capacity: size)
                let part = Data(block.utf8)
                for _ in 0..<count { data.append(part) }
                board.clearContents()
                guard board.setData(data, forType: .string) else { throw CocoaError(.fileWriteUnknown) }
            }
            time = Date()
            precondition(initial.textView.readSelection(from: board, type: .string))
            print("Paste action returned ms", elapsed(time))
            wait("paste") { draft.snapshot?.length == length }
            doc = draft
        } else {
            _ = try TextEncoding.utf8.write(to: url, checking: nil) { append in
                for _ in 0..<count { try append(block) }
            }
            time = Date()
            editor.application(app, open: [url])
            print("Open action returned ms", elapsed(time))
            wait("open") { window.session.selection?.fileURL == url }
            doc = window.session.selection!
        }
        let pane = editor.pane(for: doc)
        let view = pane.textView
        let viewport = pane.viewport
        window.window?.contentView?.layoutSubtreeIfNeeded()
        let clip = pane.scrollView.contentView
        try draw(pane, to: scenario + "-first")
        print(scenario, "bytes", size, "UTF16", viewport.snapshot.length, "lines", viewport.snapshot.lineCount,
              "first draw ms", elapsed(time), "local text", view.textStorage!.length)
        precondition(viewport.isPaged && viewport.snapshot.length == length)
        let scrollStart = Date()
        var largest = 0
        for index in 0...20 {
            try autoreleasepool {
                let height = pane.scrollView.documentView!.frame.height
                clip.scroll(to: NSPoint(x: 0, y: round((height - clip.bounds.height) * CGFloat(index) / 20)))
                pane.scrollView.reflectScrolledClipView(clip)
                if index == 0 { precondition(viewport.range.location == 0) }
                if index == 20 { precondition(NSMaxRange(viewport.range) == length) }
                if index == 10 { try draw(pane, to: scenario + "-middle") }
                if index == 20 { try draw(pane, to: scenario + "-end") }
                let span = viewport.range
                largest = max(largest, span.length)
                precondition(span.length <= 32_770)
                precondition(view.frame.minY <= clip.bounds.minY + 1 && view.frame.maxY >= clip.bounds.maxY - 1)
                let expected = try viewport.snapshot.read(span)
                precondition(view.string.utf8.elementsEqual(expected.utf8))
            }
        }
        print("21 jumps ms", elapsed(scrollStart), "largest TextKit window", largest,
              "clip", clip.bounds, "page", view.frame)
        let middle = length / 2
        pane.select(NSRange(middle..<middle), reveal: middle)
        let editStart = Date()
        let marker = "分段编辑✓"
        let unspecified = NSRange(location: NSNotFound, length: 0)
        view.insertText(marker, replacementRange: unspecified)
        let typedMS = elapsed(editStart)
        view.undo(nil)
        precondition(viewport.snapshot.length == length)
        view.redo(nil)
        precondition(viewport.snapshot.length == length + marker.utf16.count)
        print("Edit ms", typedMS, "with undo + redo ms", elapsed(editStart))
        let saveStart = Date()
        if pasted {
            try editor.saveAs(doc, to: url, in: window.window)
        } else {
            let save = NSMenuItem(title: "Save", action: NSSelectorFromString("saveDocument:"), keyEquivalent: "s")
            precondition(app.sendAction(save.action!, to: editor, from: save))
        }
        print("Save command returned ms", elapsed(saveStart))
        wait("save") { doc.fileURL == url && !doc.needsFileSave }
        precondition(editor.applicationShouldTerminate(app) == .terminateNow)
        print("Save and flush ms", elapsed(saveStart))
        let data = Data(block.utf8)
        var digest = SHA256()
        for i in 0..<count {
            if i == count / 2 { digest.update(data: Data(marker.utf8)) }
            digest.update(data: data)
        }
        let correct = digest.finalize().description
        let onDisk = try TextEncoding.hash(of: url)
        precondition(onDisk == correct)
        let reload = try TextDocument(fileURL: url)
        let check = try reload.snapshot!.read(NSRange(location: middle, length: marker.utf16.count))
        precondition(check == marker)
        let work = WorkspaceStore(file: manifest)
        let saved = try work.load().documents.first(where: { $0.id == doc.id })!
        try saved.loadDraft(in: work)
        var recovered = SHA256()
        try saved.snapshot!.forEachChunk { recovered.update(data: Data($0.utf8)) }
        precondition(recovered.finalize().description == correct)
        print("Verified saved bytes, reopened text and draft. Manifest bytes", try Data(contentsOf: manifest).count)
    }

    private static func migrate(_ manifest: URL, preferences: UserDefaults) throws {
        let legacy = manifest.deletingLastPathComponent().appendingPathComponent("Workspace-1.0.json")
        let tab = UUID().uuidString
        let header = """
        {"windows":[{"id":"\(UUID().uuidString)","selectedID":"\(tab)","tabs":[{"id":"\(tab)",
        "name":"未命名1.txt","encoding":"utf8","needsFileSave":false,"text":"
        """
        let block = String(repeating: "汉字😀\\r\\n" + String(repeating: "x", count: 50), count: 1024)
        let count = 1024
        let before = try TextEncoding.utf8.write(to: legacy, checking: nil) { emit in
            try emit(header)
            for _ in 0..<count { try emit(block) }
            try emit(#""}]}],"nextUntitled":2,"closedTabs":[]}"#)
        }
        let store = WorkspaceStore(file: manifest, legacyFile: legacy)
        let app = SimpleTxt(store: store, preferences: preferences)
        let start = Date()
        app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        print("Migration started ms", elapsed(start))
        wait("migration") { app.activeWindow?.session.selection?.snapshot != nil }
        let tabDoc = app.activeWindow!.session.selection!
        let pane = app.pane(for: tabDoc)
        precondition(pane.viewport.snapshot.lineCount == 1_048_577)
        print("64 MiB inline JSON open ms", elapsed(start), "local text", pane.viewport.range.length)
        precondition(app.applicationShouldTerminate(NSApp) == .terminateNow)
        let old = try TextEncoding.hash(of: legacy)
        precondition(old == before)
        let restored = try store.load().documents[0]
        try restored.loadDraft(in: store)
        let decoded = Data(block.replacingOccurrences(of: "\\r\\n", with: "\r\n").utf8)
        var expected = SHA256()
        for _ in 0..<count { expected.update(data: decoded) }
        var digest = SHA256()
        try restored.snapshot!.forEachChunk { digest.update(data: Data($0.utf8)) }
        precondition(digest.finalize() == expected.finalize())
        print("Migrated draft verified, original untouched. New manifest bytes", try Data(contentsOf: manifest).count)
    }

    private static func draw(_ pane: EditorPane, to name: String) throws {
        let scroll = pane.scrollView
        scroll.layoutSubtreeIfNeeded()
        let bounds = scroll.bounds
        guard let bitmap = scroll.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw CocoaError(.fileReadUnknown)
        }
        scroll.cacheDisplay(in: bounds, to: bitmap)
        if let folder = ProcessInfo.processInfo.environment["SIMPLETXT_TEST_IMAGES"] {
            let url = URL(fileURLWithPath: folder).appendingPathComponent(name).appendingPathExtension("png")
            try bitmap.representation(using: .png, properties: [:])?.write(to: url)
        }
    }

    private static func elapsed(_ date: Date) -> Int { Int(Date().timeIntervalSince(date) * 1000) }

    private static func wait(_ label: String, until: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 120)
        var maxInterval = 0
        var turns = 0
        while !until() {
            let before = Date()
            precondition(before < deadline, "timeout waiting for " + label)
            _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            maxInterval = max(maxInterval, elapsed(before))
            turns += 1
        }
        print(label, "run loop turns", turns, "longest interval ms", maxInterval)
    }
}
