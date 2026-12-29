import AppKit

// Translate commands whose scope extends beyond the local TextKit window.
// Ordinary typing, marked text, word/line motion and spelling stay native.
@MainActor
final class EditorTextView: NSTextView {
    weak var pane: EditorPane?
    private var paged: Bool { pane?.viewport.isPaged == true }
    private var composing = false
    private var dragAnchor: Int?
    private var dragTimer: Timer?
    private var dragEvent: NSEvent?

    // Keep AppKit from registering page-relative undo operations alongside our snapshots.
    override var undoManager: UndoManager? { nil }

    @objc func undo(_ sender: Any?) { pane?.undo() }
    @objc func redo(_ sender: Any?) { pane?.redo() }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): return pane?.canUndo == true
        case #selector(redo(_:)): return pane?.canRedo == true
        case #selector(copy(_:)) where paged, #selector(cut(_:)) where paged:
            return pane?.viewport.selection.length != 0
        case #selector(performFindPanelAction(_:)) where paged: return true
        default: return super.validateUserInterfaceItem(item)
        }
    }

    override func performFindPanelAction(_ sender: Any?) {
        pane?.finishPendingEdits()
        if paged, let tag = (sender as? NSMenuItem)?.tag, let action = NSTextFinder.Action(rawValue: tag) {
            pane?.find(action)
        } else {
            super.performFindPanelAction(sender)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if paged && enclosingScrollView?.isFindBarVisible == true && !hasMarkedText() {
            pane?.find(.hideFindInterface)
        } else {
            super.cancelOperation(sender)
        }
    }

    override func paste(_ sender: Any?) {
        if pane?.paste(from: .general) != true { super.paste(sender) }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if pane?.paste(from: .general) != true { super.pasteAsPlainText(sender) }
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .string, pane?.paste(from: pasteboard) == true { return true }
        return super.readSelection(from: pasteboard, type: type)
    }

    override func copy(_ sender: Any?) {
        pane?.finishPendingEdits()
        if paged { pane?.copy(to: .general) } else { super.copy(sender) }
    }

    override func cut(_ sender: Any?) {
        pane?.finishPendingEdits()
        if paged { pane?.copy(to: .general, cut: true) } else { super.cut(sender) }
    }

    override func selectAll(_ sender: Any?) {
        pane?.finishPendingEdits()
        if let pane, paged {
            pane.select(NSRange(location: 0, length: pane.viewport.snapshot.length))
        } else {
            super.selectAll(sender)
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        pane?.finishPendingEdits(includingMarkedText: false)
        if hasMarkedText() {
            composing = true
            super.insertText(string, replacementRange: replacementRange)
            composing = false
            pane?.endComposition()
            return
        }
        if let pane, let value = (string as? NSString) ?? ((string as? NSAttributedString)?.string as NSString?),
           isEditable && (value.length >= EditorPane.directInputLimit || !pane.viewport.containsSelection) {
            let range = replacementRange.location == NSNotFound || !pane.viewport.containsSelection
                ? pane.viewport.selection
                : NSRange(location: pane.viewport.range.location + replacementRange.location, length: replacementRange.length)
            pane.replace(range, with: value)
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        pane?.finishPendingEdits(includingMarkedText: false)
        pane?.beginComposition()
        composing = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        composing = false
        if !hasMarkedText() { pane?.endComposition() }
    }

    override func unmarkText() {
        super.unmarkText()
        if !composing { pane?.endComposition() }
    }

    override func keyDown(with event: NSEvent) {
        pane?.finishPendingEdits(includingMarkedText: false)
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        pane?.finishPendingEdits()
        if let pane, paged, event.clickCount == 1, event.modifierFlags.intersection([.option, .command]).isEmpty {
            window?.makeFirstResponder(self)
            let hit = pane.viewport.globalOffset(at: convert(event.locationInWindow, from: nil))
            let anchor = event.modifierFlags.contains(.shift) ? pane.viewport.anchor : hit
            dragAnchor = anchor
            pane.select(NSRange(min(anchor, hit)..<max(anchor, hit)), anchor: anchor)
            return
        }
        super.mouseDown(with: event)
        pane?.viewport.readSelection(force: true)
    }

    // TextKit tracks a drag using local offsets. Keep the anchor in the
    // document instead so the selection survives a page swap mid-drag.
    override func mouseDragged(with event: NSEvent) {
        guard dragAnchor != nil else { return super.mouseDragged(with: event) }
        dragEvent = event
        updateDrag()
    }

    @objc private func updateDrag() {
        guard let event = dragEvent, let anchor = dragAnchor, let pane, window != nil else {
            endDrag()
            return
        }
        let scrolling = autoscroll(with: event)
        let point = convert(event.locationInWindow, from: nil)
        let edge = NSPoint(x: point.x, y: min(visibleRect.maxY - 1, max(visibleRect.minY, point.y)))
        let hit = pane.viewport.globalOffset(at: edge)
        pane.select(NSRange(min(anchor, hit)..<max(anchor, hit)), anchor: anchor)
        dragTimer?.invalidate()
        if scrolling {
            let timer = Timer(timeInterval: 1.0 / 30, target: self, selector: #selector(updateDrag),
                              userInfo: nil, repeats: false)
            RunLoop.main.add(timer, forMode: .common)
            dragTimer = timer
        }
    }

    private func endDrag() {
        dragTimer?.invalidate()
        dragTimer = nil
        dragEvent = nil
        dragAnchor = nil
    }

    override func mouseUp(with event: NSEvent) {
        guard dragAnchor != nil else { return super.mouseUp(with: event) }
        endDrag()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endDrag() }
    }

    override func moveToBeginningOfDocument(_ sender: Any?) {
        guard let pane, paged else { return super.moveToBeginningOfDocument(sender) }
        pane.select(NSRange(location: 0, length: 0), reveal: 0)
    }

    override func moveToEndOfDocument(_ sender: Any?) {
        guard let pane, paged else { return super.moveToEndOfDocument(sender) }
        let end = pane.viewport.snapshot.length
        pane.select(NSRange(location: end, length: 0), reveal: end)
    }

    override func moveToBeginningOfDocumentAndModifySelection(_ sender: Any?) {
        guard let pane, paged else { return super.moveToBeginningOfDocumentAndModifySelection(sender) }
        pane.extend(to: 0)
    }

    override func moveToEndOfDocumentAndModifySelection(_ sender: Any?) {
        guard let pane, paged else { return super.moveToEndOfDocumentAndModifySelection(sender) }
        pane.extend(to: pane.viewport.snapshot.length)
    }

    // A visible paragraph can be part of a much longer physical line. Only
    // take over when the native operation would stop at a window boundary.
    private func moveBeyondPage(_ command: String) -> Bool {
        guard let pane, paged, !hasMarkedText() else { return false }
        let viewport = pane.viewport
        let isParagraph = command.contains("Paragraph")
        let isWord = command.hasPrefix("moveWord") || command.hasPrefix("deleteWord")
        guard isWord || (isParagraph && (command.hasPrefix("move") || command.hasPrefix("delete"))) else {
            return false
        }
        let forward = command.contains("Right") || command.contains("Forward") || command.contains("End")
        let deleting = command.hasPrefix("delete")
        let extending = command.hasSuffix("AndModifySelection:")
        let point = viewport.head
        let source = viewport.snapshot
        if deleting && viewport.selection.length > 0 { return false }
        do {
            let destination: Int
            if isParagraph {
                let line = try source.line(at: point)
                if forward {
                    let next = try source.offset(ofLine: line + 1)
                    let end = line == source.lineCount - 1 ? next : try source.boundary(at: next - 1)
                    if point == end && command.hasPrefix("moveParagraphForward") && line + 1 < source.lineCount {
                        let after = try source.offset(ofLine: line + 2)
                        destination = line + 2 == source.lineCount ? after : try source.boundary(at: after - 1)
                    } else { destination = end }
                } else {
                    let start = try source.offset(ofLine: line)
                    destination = point == start && command.hasPrefix("moveParagraphBackward") && line > 0
                        ? try source.offset(ofLine: line - 1) : start
                }
                if destination >= viewport.range.location && destination <= NSMaxRange(viewport.range)
                    && viewport.containsSelection { return false }
            } else {
                if viewport.containsSelection, let storage = textStorage {
                    let local = storage.nextWord(from: point - viewport.range.location, forward: forward)
                    if forward ? local < storage.length : local > 0 { return false }
                    if forward ? NSMaxRange(viewport.range) == source.length : viewport.range.location == 0 {
                        return false
                    }
                }
                destination = try source.wordBoundary(from: point, forward: forward)
            }
            if deleting {
                if point != destination {
                    pane.replace(NSRange(min(point, destination)..<max(point, destination)), with: "")
                }
            } else if extending {
                pane.extend(to: destination)
            } else {
                pane.select(NSRange(location: destination, length: 0), reveal: destination)
            }
        } catch { pane.reportFindError(error) }
        return true
    }

    override func moveToBeginningOfParagraph(_ sender: Any?) {
        if !moveBeyondPage("moveToBeginningOfParagraph:") { super.moveToBeginningOfParagraph(sender) }
    }

    override func moveToEndOfParagraph(_ sender: Any?) {
        if !moveBeyondPage("moveToEndOfParagraph:") { super.moveToEndOfParagraph(sender) }
    }

    override func deleteToBeginningOfParagraph(_ sender: Any?) {
        if !moveBeyondPage("deleteToBeginningOfParagraph:") { super.deleteToBeginningOfParagraph(sender) }
    }

    override func deleteToEndOfParagraph(_ sender: Any?) {
        if !moveBeyondPage("deleteToEndOfParagraph:") { super.deleteToEndOfParagraph(sender) }
    }

    override func moveWordLeft(_ sender: Any?) {
        if !moveBeyondPage("moveWordLeft:") { super.moveWordLeft(sender) }
    }

    override func moveWordRight(_ sender: Any?) {
        if !moveBeyondPage("moveWordRight:") { super.moveWordRight(sender) }
    }

    override func deleteBackward(_ sender: Any?) {
        pane?.finishPendingEdits(includingMarkedText: false)
        pane?.viewport.prepareCaret()
        if let pane, paged, !pane.viewport.containsSelection { pane.replace(pane.viewport.selection, with: ""); return }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        pane?.finishPendingEdits(includingMarkedText: false)
        pane?.viewport.prepareCaret()
        if let pane, paged, !pane.viewport.containsSelection { pane.replace(pane.viewport.selection, with: ""); return }
        super.deleteForward(sender)
    }

    override func doCommand(by selector: Selector) {
        pane?.finishPendingEdits(includingMarkedText: false)
        guard let pane, paged, !hasMarkedText() else { return super.doCommand(by: selector) }
        let view = pane.viewport
        view.prepareCaret()
        let command = NSStringFromSelector(selector)
        if moveBeyondPage(command) { return }
        if command.hasPrefix("move") && command.hasSuffix("AndModifySelection:") && !view.containsSelection {
            let anchor = view.anchor
            let head = view.head
            pane.select(NSRange(location: head, length: 0), reveal: head)
            view.prepareCaret()
            super.doCommand(by: selector)
            let newHead = view.head
            pane.select(NSRange(min(anchor, newHead)..<max(anchor, newHead)), reveal: newHead, anchor: anchor)
            return
        }
        if !view.containsSelection && command.hasPrefix("delete") {
            pane.replace(view.selection, with: "")
            return
        }
        if !view.containsSelection && (command == "moveLeft:" || command == "moveRight:") {
            let offset = command == "moveLeft:" ? view.selection.location : NSMaxRange(view.selection)
            pane.select(NSRange(location: offset, length: 0), reveal: offset)
            return
        }
        super.doCommand(by: selector)
    }
}

private extension TextSnapshot {
    // Retain an overlap for words that end exactly at a chunk boundary.
    func wordBoundary(from offset: Int, forward: Bool) throws -> Int {
        var cursor = offset
        while forward ? cursor < length : cursor > 0 {
            let start = try boundary(at: max(0, cursor - (forward ? 64 : 16_384)))
            let end = try boundary(at: min(length, cursor + (forward ? 16_384 : 64)), forward: true)
            let next = try autoreleasepool {
                let segment = try NSAttributedString(string: read(NSRange(start..<end)))
                return start + segment.nextWord(from: cursor - start, forward: forward)
            }
            if forward {
                if next < end || end == length { return next }
                cursor = try boundary(at: end - 64)
            } else {
                if next > start || start == 0 { return next }
                cursor = try boundary(at: start + 64, forward: true)
            }
        }
        return cursor
    }
}
