import AppKit

// Translate commands whose scope extends beyond the local TextKit window.
// Ordinary typing, marked text, word/line motion and spelling stay native.
@MainActor
final class EditorTextView: NSTextView {
    weak var pane: EditorPane?
    private var paged: Bool { pane?.viewport.isPaged == true }
    private var composing = false

    // Keep AppKit from registering page-relative undo operations alongside our snapshots.
    override var undoManager: UndoManager? { nil }

    @objc func undo(_ sender: Any?) { pane?.undo() }
    @objc func redo(_ sender: Any?) { pane?.redo() }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): return pane?.history.canUndo == true
        case #selector(redo(_:)): return pane?.history.canRedo == true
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
        if let pane, !hasMarkedText(), let value = (string as? NSString) ?? ((string as? NSAttributedString)?.string as NSString?),
           isEditable && (value.length >= 32_768 || !pane.viewport.containsSelection) {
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
        if let pane, paged, event.modifierFlags.contains(.shift), event.clickCount == 1 {
            let hit = pane.viewport.globalOffset(at: convert(event.locationInWindow, from: nil))
            pane.extend(to: hit, reveal: false)
            return
        }
        super.mouseDown(with: event)
        pane?.viewport.readSelection(force: true)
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

    override func deleteBackward(_ sender: Any?) {
        pane?.finishPendingEdits(includingMarkedText: false)
        if let pane, paged, !pane.viewport.containsSelection { pane.replace(pane.viewport.selection, with: ""); return }
        pane?.viewport.prepareCaret()
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        pane?.finishPendingEdits(includingMarkedText: false)
        if let pane, paged, !pane.viewport.containsSelection { pane.replace(pane.viewport.selection, with: ""); return }
        pane?.viewport.prepareCaret()
        super.deleteForward(sender)
    }

    override func doCommand(by selector: Selector) {
        pane?.finishPendingEdits(includingMarkedText: false)
        guard let pane, paged, !hasMarkedText() else { return super.doCommand(by: selector) }
        let view = pane.viewport
        let command = NSStringFromSelector(selector)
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
        view.prepareCaret()
        super.doCommand(by: selector)
    }
}
