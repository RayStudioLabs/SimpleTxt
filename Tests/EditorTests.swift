import AppKit

@main
@MainActor
enum EditorTests {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        setbuf(stdout, nil)
        let document = TextDocument(untitledNumber: 1)
        var changes = 0
        let pane = EditorPane(document: document, onChange: { changes += 1 }, onError: { fatalError("\($0)") })
        let view = pane.textView
        let viewport = pane.viewport
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 780, height: 550),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = pane.scrollView
        window.makeFirstResponder(view)
        window.contentView?.layoutSubtreeIfNeeded()
        let unspecified = NSRange(location: NSNotFound, length: 0)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        func verify(_ message: String, _ expected: String) throws {
            let snapshot = document.snapshot!
            let body = try snapshot.read(NSRange(location: 0, length: snapshot.length))
            precondition(body.utf8.elementsEqual(expected.utf8), message + " wrong text, length \(snapshot.length)")
            let span = viewport.range
            let chunk = try snapshot.read(span)
            precondition(chunk.utf8.elementsEqual(view.string.utf8), message + " out of sync")
            if viewport.isPaged { precondition(span.length <= 32_770) }
            print(message, "ok", snapshot.length, "units, window", span, "selection", viewport.selection)
        }

        view.insertText("初始😀", replacementRange: unspecified)
        try verify("Insert", "初始😀")
        view.undo(nil)
        try verify("Undo", "")
        view.redo(nil)
        try verify("Redo", "初始😀")
        let input = (0..<100_000).map { "Line \($0) 🌲 漢字 abc\r\n" }.joined()
        let data = Data(input.utf8)
        board.clearContents()
        precondition(board.setData(data, forType: .string))
        let start = Date()
        precondition(view.readSelection(from: board, type: .string))
        let posted = Date()
        pane.finishPendingEdits()
        print("Paste returned after", posted.timeIntervalSince(start), "s, committed after", Date().timeIntervalSince(start), "s")
        let full = "初始😀" + input
        try verify("Paste 100k", full)
        let count = full.utf16.count
        precondition(viewport.selection.location == count && viewport.isPaged)
        precondition(viewport.range.location > 0 && NSMaxRange(viewport.range) == count)
        view.undo(nil)
        try verify("Undo paste", "初始😀")
        view.redo(nil)
        try verify("Redo paste", full)
        let clip = pane.scrollView.contentView
        func scroll(_ fraction: CGFloat) throws {
            let height = pane.scrollView.documentView!.frame.height
            clip.scroll(to: NSPoint(x: 0, y: max(0, height - clip.bounds.height) * fraction))
            pane.scrollView.reflectScrolledClipView(clip)
            let visible = view.visibleRect
            let frame = view.frame
            print("Scroll", fraction, "->", viewport.range, "clip", clip.bounds, "frame", frame, "visible", visible)
            precondition(visible.height >= clip.bounds.height - 2 && frame.width >= clip.bounds.width - 2)
            let chunk = try document.snapshot!.read(viewport.range)
            precondition(chunk.utf8.elementsEqual(view.string.utf8))
        }
        try scroll(0)
        precondition(viewport.range.location == 0)
        try scroll(0.5)
        let middle = try viewport.snapshot.offset(ofLine: 50_000)
        precondition(abs(viewport.range.location - middle) < 20_000)
        try scroll(1)
        precondition(NSMaxRange(viewport.range) == count)
        view.moveToBeginningOfDocument(nil)
        precondition(viewport.selection.location == 0 && viewport.range.location == 0)
        view.moveToEndOfDocument(nil)
        precondition(viewport.selection.location == count)
        pane.select(NSRange(location: middle, length: 0), reveal: middle)
        view.insertText("编辑", replacementRange: unspecified)
        let edited = (full as NSString).replacingCharacters(in: NSRange(location: middle, length: 0), with: "编辑")
        try verify("Middle edit", edited)
        view.undo(nil)
        try verify("Middle undo", full)
        let wide = NSRange(4..<middle)
        pane.select(wide, reveal: middle)
        precondition(pane.copy(to: board, cut: true))
        let cut = (full as NSString).substring(with: wide)
        precondition(board.data(forType: .string) == Data(cut.utf8))
        try verify("Cut across pages", (full as NSString).replacingCharacters(in: wide, with: ""))
        view.undo(nil)
        try verify("Undo cut", full)
        view.selectAll(nil)
        precondition(viewport.selection == NSRange(0..<count))
        try scroll(0.22)
        precondition(viewport.selection == NSRange(0..<count))
        view.insertText("替换", replacementRange: unspecified)
        try verify("Select all and replace", "替换")
        view.undo(nil)
        try verify("Restore all", full)
        view.selectAll(nil)
        view.deleteBackward(nil)
        try verify("Delete all", "")
        let long = String(repeating: "0123456789😀", count: 180_000)
        view.insertText(long, replacementRange: unspecified)
        pane.finishPendingEdits()
        try verify("Long line", long)
        for fraction in [0.0, 0.5, 0.99, 1.0, 0.8, 0.25] { try scroll(fraction) }
        precondition(changes > 10)
        print("Offscreen AppKit editor passed", changes, "changes")
    }
}
