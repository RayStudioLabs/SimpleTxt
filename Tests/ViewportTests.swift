import AppKit

@MainActor
enum ViewportTests {
    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        setbuf(stdout, nil)
        let document = TextDocument(untitledNumber: 1)
        let pane = EditorPane(document: document, onChange: {}, onError: { fatalError("\($0)") })
        let viewport = pane.viewport
        let view = pane.textView
        let clip = pane.scrollView.contentView
        let window = NSWindow(contentRect: NSRect(x: -8000, y: 0, width: 820, height: 560),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = pane.scrollView
        window.makeFirstResponder(view)
        let unspecified = NSRange(location: NSNotFound, length: 0)
        let menu = NSMenuItem(title: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")

        func show(_ string: String) throws {
            document.edit(try TextSnapshot(string as NSString))
            pane.showDocument()
            window.contentView?.layoutSubtreeIfNeeded()
            precondition(document.snapshot!.length == string.utf16.count)
        }

        func atCenter() -> Int {
            let point = NSPoint(x: 27, y: clip.bounds.midY - view.frame.minY)
            return viewport.globalOffset(at: point)
        }

        func scroll(_ y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            pane.scrollView.reflectScrolledClipView(clip)
        }
        func checkCoverage() {
            precondition(view.frame.minY <= clip.bounds.minY + 1 && view.frame.maxY >= clip.bounds.maxY - 1,
                         "Blank page at \(viewport.range), clip \(clip.bounds), page \(view.frame)")
        }

        func traverse(_ increment: CGFloat, steps: Int) throws {
            var visits = 0
            for step in 0..<steps {
                try autoreleasepool {
                    let before = atCenter()
                    let range = viewport.range
                    scroll(clip.bounds.minY + increment)
                    let after = atCenter()
                    if range != viewport.range { visits += 1 }
                    let offset = after - before
                    if offset.signum() != Int(increment).signum() || abs(offset) > 1800 {
                        fatalError("Scroll \(step) jumped \(before) -> \(after), \(range) => \(viewport.range)")
                    }
                    checkCoverage()
                    if range != viewport.range {
                        let expected = try viewport.snapshot.read(viewport.range)
                        precondition(expected.utf8.elementsEqual(view.string.utf8))
                    }
                }
            }
            print("Scroll", increment, steps, "steps", visits, "page transitions", atCenter())
        }

        try show("a\nb\nc")
        view.setSelectedRange(NSRange(location: 2, length: 1))
        view.insertText("中", replacementRange: unspecified)
        precondition(view.string == "a\n中\nc" && viewport.selection == NSRange(3..<3))
        precondition(view.validateUserInterfaceItem(menu))
        precondition(NSApp.sendAction(menu.action!, to: view, from: menu))
        precondition(view.string == "a\nb\nc")
        print("Native small editor undo validated")
        precondition(!viewport.isPaged)
        try show("")
        pane.history.removeAllActions()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        precondition(board.setString(String(repeating: "Tab\n", count: 90_000), forType: .string))
        precondition(pane.paste(from: board))
        precondition(view.validateUserInterfaceItem(menu))
        precondition(NSApp.sendAction(menu.action!, to: view, from: menu))
        precondition(document.snapshot!.length == 0)
        print("Immediate Undo via menu validated")
        let numbered = (0..<100_000).map { "row \($0) 汉字🌲\n" }.joined()
        try show(numbered)
        precondition(viewport.isPaged)
        let pos = try viewport.snapshot.offset(ofLine: 12) + 1
        for command in [#selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteForward(_:)),
                        #selector(NSResponder.moveRight(_:))] {
            pane.select(NSRange(pos..<pos), reveal: pos)
            scroll(80_000)
            precondition(!viewport.containsSelection)
            view.doCommand(by: command)
            if command == #selector(NSResponder.moveRight(_:)) {
                precondition(viewport.selection.location == pos + 1)
            } else {
                let index = command == #selector(NSResponder.deleteBackward(_:)) ? pos - 1 : pos
                let expected = (numbered as NSString).replacingCharacters(in: NSRange(index..<index+1), with: "")
                let changed = try viewport.snapshot.read(NSRange(0..<viewport.snapshot.length))
                precondition(expected == changed)
                view.undo(nil)
            }
        }
        print("Offscreen caret backspace, delete and right arrow passed")
        func mouse(_ type: NSEvent.EventType, at y: CGFloat, flags: NSEvent.ModifierFlags = []) -> NSEvent {
            let point = clip.convert(NSPoint(x: 48, y: clip.bounds.minY + y), to: nil)
            return NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                      clickCount: 1, pressure: 0.5)!
        }
        scroll(0)
        view.mouseDown(with: mouse(.leftMouseDown, at: 45))
        let beginning = viewport.selection.location
        for _ in 0..<55 {
            view.mouseDragged(with: mouse(.leftMouseDragged, at: clip.bounds.height + 110))
        }
        view.mouseUp(with: mouse(.leftMouseUp, at: clip.bounds.height + 110))
        precondition(viewport.selection.location == beginning)
        precondition(viewport.range.location > beginning && !viewport.containsSelection)
        let end = NSMaxRange(viewport.selection)
        scroll(450_000)
        view.mouseDown(with: mouse(.leftMouseDown, at: 200, flags: .shift))
        view.mouseUp(with: mouse(.leftMouseUp, at: 200, flags: .shift))
        precondition(viewport.selection.location == beginning && NSMaxRange(viewport.selection) > end)
        print("Drag and Shift-click across windows", viewport.selection)
        let edge = NSMaxRange(viewport.range) - 1
        pane.select(NSRange(edge..<edge), reveal: edge)
        checkCoverage()
        let local = viewport.range
        pane.select(NSRange(location: local.location, length: local.length - 1))
        view.deleteBackward(nil)
        checkCoverage()
        precondition(viewport.range.length > 100)
        view.undo(nil)
        checkCoverage()
        scroll(0)
        try traverse(85, steps: 550)
        try traverse(-85, steps: 400)
        let before = atCenter()
        for size in [NSSize(width: 390, height: 380), NSSize(width: 1640, height: 1100),
                     NSSize(width: 820, height: 560)] {
            window.setContentSize(size)
            pane.scrollView.layoutSubtreeIfNeeded()
            print("Resize", size, "visible", view.visibleRect, "offset", atCenter())
            precondition(abs(atCenter() - before) < 1000)
        }
        let caret = try viewport.snapshot.offset(ofLine: 66_666)
        pane.select(NSRange(caret..<caret), reveal: caret)
        view.setMarkedText("zh", selectedRange: NSRange(2..<2), replacementRange: unspecified)
        view.setMarkedText("zhong", selectedRange: NSRange(5..<5), replacementRange: unspecified)
        let duringComposition = try document.snapshot!.read(NSRange(caret..<caret+4))
        precondition(duringComposition == "row ")
        view.insertText("中", replacementRange: unspecified)
        let composed = try viewport.snapshot.read(NSRange(caret..<caret+4))
        print("Composition", composed, "cursor", viewport.selection)
        precondition(composed == "中row" && viewport.selection == NSRange(caret+1..<caret+1))
        view.undo(nil)
        let undone = try viewport.snapshot.read(NSRange(caret..<caret+4))
        print("Composition undo", undone)
        precondition(undone == "row ")
        view.redo(nil)
        let redone = try viewport.snapshot.read(NSRange(caret..<caret+4))
        precondition(redone == "中row")
        view.moveToBeginningOfDocument(nil)
        for _ in 0..<600 { view.doCommand(by: #selector(NSResponder.moveDown(_:))) }
        let line = try viewport.snapshot.line(at: viewport.selection.location)
        precondition(line == 600, "Keyboard stopped at \(line)")
        print("Keyboard reached line", line)
        view.moveToEndOfDocumentAndModifySelection(nil)
        let selected = viewport.selection
        precondition(NSMaxRange(selected) == viewport.snapshot.length)
        view.doCommand(by: #selector(NSResponder.moveLeftAndModifySelection(_:)))
        precondition(viewport.selection.length == selected.length - 1)
        try show(String(repeating: "abcdefghij", count: 200_000))
        let middle = 1_000_000
        for command in [#selector(NSResponder.moveWordLeft(_:)), #selector(NSResponder.moveWordRight(_:)),
                        #selector(NSResponder.moveToBeginningOfParagraph(_:)), #selector(NSResponder.moveToEndOfParagraph(_:)),
                        #selector(NSResponder.deleteToBeginningOfParagraph(_:)), #selector(NSResponder.deleteToEndOfParagraph(_:))] {
            pane.select(NSRange(middle..<middle), reveal: middle)
            view.doCommand(by: command)
            let name = NSStringFromSelector(command)
            if name.hasPrefix("delete") {
                precondition(viewport.snapshot.length == middle)
                view.undo(nil)
            } else {
                let forward = name.contains("Right") || name.contains("End")
                precondition(viewport.selection.location == (forward ? 2_000_000 : 0), name)
            }
        }
        print("Commands span a 2,000,000-character word and paragraph")
        scroll(0)
        try traverse(85, steps: 300)
        try traverse(-85, steps: 210)
        for size in [NSSize(width: 2800, height: 1600), NSSize(width: 390, height: 280)] {
            window.setContentSize(size)
            pane.scrollView.layoutSubtreeIfNeeded()
            scroll(0)
            let last = viewport.globalOffset(at: NSPoint(x: 30, y: clip.bounds.height - 30))
            print("Single line", size, "range", viewport.range, "bottom character", last)
            precondition(last < NSMaxRange(viewport.range))
            precondition(last > 0)
        }
        view.selectAll(nil)
        view.insertText(String(repeating: "\n", count: 12_000), replacementRange: unspecified)
        precondition(viewport.snapshot.lineCount == 12_001)
        precondition(viewport.range.length < 500)
        let small = TextDocument(untitledNumber: 2)
        small.edit(try TextSnapshot(String(repeating: "a\n", count: 2_998) as NSString))
        let growing = EditorPane(document: small, onChange: {}, onError: { fatalError("\($0)") })
        window.contentView = growing.scrollView
        window.makeFirstResponder(growing.textView)
        precondition(!growing.viewport.isPaged)
        growing.textView.moveToEndOfDocument(nil)
        for i in 0..<450 {
            growing.textView.insertText("\n", replacementRange: unspecified)
            precondition(growing.viewport.isPaged)
            precondition(small.snapshot!.lineCount == 3_000 + i)
            precondition(growing.viewport.range.length < 500)
        }
        print("Live threshold transition and 450 consecutive line breaks passed")
        print("Viewport OK")
    }
}
