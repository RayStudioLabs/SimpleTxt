import AppKit

@MainActor
final class EditorPane: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate, PagedFindClient {
    // Even a string of only newlines must be intercepted before TextKit lays
    // it out. This applies to services and drag/drop as well as normal paste.
    static let directInputLimit = 2_999
    let viewport = TextViewport()
    var scrollView: NSScrollView { viewport.scrollView }
    var textView: EditorTextView { viewport.textView }
    let document: TextDocument
    let history = UndoManager()
    private let onChange: () -> Void
    private let onError: (Error) -> Void
    private var insertion: BackgroundJob<Result<TextSnapshot, Error>>?
    private var nextTypingOffset: Int?
    private var lastTypingTime = Date.distantPast
    private var compositionStart: NSRange?
    private var compositionChanged = false
    private var nativeEditFailure: Error?
    private var finder: PagedFindBar?
    private var language = InterfaceLanguage.english
    private var spinner: NSProgressIndicator?

    init(document: TextDocument, onChange: @escaping () -> Void, onError: @escaping (Error) -> Void) {
        self.document = document
        self.onChange = onChange
        self.onError = onError
        super.init()
        viewport.onError = onError
        history.groupsByEvent = false
        history.levelsOfUndo = 150
        textView.pane = self
        textView.delegate = self
        textView.textStorage?.delegate = self
        if document.snapshot != nil {
            showDocument()
        } else {
            textView.isEditable = false
            showProgress()
        }
    }

    private func showProgress() {
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(indicator)
        NSLayoutConstraint.activate([
            indicator.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            indicator.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor)
        ])
        indicator.startAnimation(nil)
        spinner = indicator
    }

    func stopLoading() {
        spinner?.stopAnimation(nil)
        spinner?.removeFromSuperview()
        spinner = nil
    }

    func showDocument() {
        stopLoading()
        guard let snapshot = document.snapshot else { return }
        do {
            try viewport.show(snapshot, selection: NSRange(location: 0, length: 0))
            textView.isEditable = true
        } catch {
            textView.isEditable = false
            onError(error)
        }
    }

    func applyLanguage(_ language: InterfaceLanguage) {
        self.language = language
        textView.setAccessibilityLabel(language.text("documentBody"))
        finder?.applyLanguage(language)
    }

    func apply(_ palette: EditorPalette) {
        scrollView.backgroundColor = palette.background
        textView.backgroundColor = palette.background
        textView.textColor = palette.foreground
        textView.insertionPointColor = palette.cursor
        var attributes = textView.selectedTextAttributes
        attributes[.backgroundColor] = palette.selection
        attributes[.foregroundColor] = palette.selectedText
        textView.selectedTextAttributes = attributes
    }

    func finishPendingEdits(includingMarkedText: Bool = true) {
        insertion?.finish()
        finder?.finishPendingReplacement()
        if includingMarkedText && compositionStart != nil { textView.unmarkText() }
    }

    func deferSaveUntilEdited(_ action: @escaping () -> Void) -> Bool {
        if let insertion {
            insertion.afterCommit(action)
            return true
        }
        return finder?.waitForReplacement(action) == true
    }

    // Provisional IME characters belong to the view, not the last committed
    // draft. Neither autosave nor undo should expose intermediate spellings.
    func beginComposition() {
        guard compositionStart == nil else { return }
        compositionStart = viewport.selection
        nextTypingOffset = nil
        if !viewport.containsSelection {
            let selection = viewport.selection
            do {
                let cleared = try viewport.snapshot.replacing(selection, with: .empty)
                try viewport.show(cleared, selection: NSRange(location: selection.location, length: 0))
                compositionChanged = true
            } catch { onError(error) }
        }
    }

    func endComposition() {
        guard let selection = compositionStart, let before = document.snapshot else { return }
        compositionStart = nil
        guard compositionChanged else { return }
        compositionChanged = false
        remember(before, selection: selection)
        document.edit(viewport.snapshot)
        onChange()
        do { try viewport.finishNativeEdit() } catch { onError(error) }
    }

    // Keep undo in global coordinates. A window change must not turn an old
    // TextKit range into an edit on an unrelated page.
    private func remember(_ before: TextSnapshot, selection: NSRange) {
        let group = !history.isUndoing && !history.isRedoing
        if group { history.beginUndoGrouping() }
        history.registerUndo(withTarget: self) { pane in
            pane.commit(before, selection: selection)
        }
        if group { history.endUndoGrouping() }
    }

    private var hasPendingEdit: Bool { insertion != nil || compositionChanged || finder?.replacing == true }
    var canUndo: Bool { hasPendingEdit || history.canUndo }
    var canRedo: Bool { !hasPendingEdit && history.canRedo }

    func undo() {
        let pendingRevision = hasPendingEdit ? document.revision : nil
        finishPendingEdits()
        // A failed paste or a replacement with no matches must not undo
        // the previous, unrelated edit.
        if pendingRevision == document.revision { return }
        if history.canUndo { history.undo() }
    }

    func redo() {
        finishPendingEdits()
        if history.canRedo { history.redo() }
    }

    private func commit(_ next: TextSnapshot, selection: NSRange) {
        guard let before = document.snapshot else { return }
        let original = viewport.selection
        do {
            try viewport.show(next, selection: selection)
            nextTypingOffset = nil
            remember(before, selection: original)
            document.edit(next)
            onChange()
        } catch { onError(error) }
    }

    func replace(_ range: NSRange, with text: NSString) {
        finishPendingEdits()
        if text.length >= 32_768 {
            insert(in: range) { try TextSnapshot(text) }
        } else {
            do { try replace(range, with: TextSnapshot(text)) }
            catch { onError(error) }
        }
    }

    private func replace(_ range: NSRange, with value: TextSnapshot) throws {
        guard let snapshot = document.snapshot, textView.isEditable else { return }
        let next = try snapshot.replacing(range, with: value)
        commit(next, selection: NSRange(location: range.location + value.length, length: 0))
    }

    private func insert(in range: NSRange, build: @escaping () throws -> TextSnapshot) {
        let revision = document.revision
        showProgress()
        insertion = BackgroundJob(on: DocumentQueues.insertions, run: { Result { try build() } }) { [weak self] result in
            guard let self else { return }
            self.insertion = nil
            self.stopLoading()
            do {
                guard revision == self.document.revision else { throw CocoaError(.fileWriteUnknown) }
                try self.replace(range, with: result.get())
            } catch { self.onError(error) }
        }
    }

    func paste(from pasteboard: NSPasteboard) -> Bool {
        finishPendingEdits()
        guard textView.isEditable, let data = pasteboard.data(forType: .string) else { return false }
        let selected = viewport.selection
        if data.count >= 32_768 {
            insert(in: selected) { try TextClipboard.snapshot(data) }
        } else {
            do { try replace(selected, with: TextClipboard.snapshot(data)) }
            catch { onError(error) }
        }
        return true
    }

    @discardableResult
    func copy(to pasteboard: NSPasteboard, cut: Bool = false) -> Bool {
        finishPendingEdits()
        let selected = viewport.selection
        guard selected.length > 0 else { return false }
        do {
            let data = try TextClipboard.data(from: viewport.snapshot, range: selected)
            pasteboard.clearContents()
            guard pasteboard.setData(data, forType: .string) else { throw CocoaError(.fileWriteUnknown) }
            if cut { try replace(selected, with: .empty) }
            return true
        } catch {
            onError(error)
            return false
        }
    }

    func select(_ range: NSRange, reveal offset: Int? = nil, anchor: Int? = nil) {
        nextTypingOffset = nil
        do { try viewport.select(range, reveal: offset, anchor: anchor) }
        catch { onError(error) }
    }

    func extend(to offset: Int, reveal: Bool = true) {
        let anchor = viewport.anchor
        select(NSRange(min(anchor, offset)..<max(anchor, offset)), reveal: reveal ? offset : nil, anchor: anchor)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        viewport.readSelection()
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affected: NSRange,
                  replacementString string: String?) -> Bool {
        guard !viewport.updating, let string else { return true }
        guard document.snapshot != nil else { return false }
        let global = NSRange(location: viewport.range.location + affected.location, length: affected.length)
        let replacement = string as NSString
        if !viewport.containsSelection || replacement.length >= Self.directInputLimit {
            replace(viewport.containsSelection ? global : viewport.selection, with: replacement)
            return false
        }
        return true
    }

    // Capture the actual edited range (including input-method composition and
    // built-in Find replacements), without ever asking for textView.string.
    func textStorage(_ storage: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions,
                     range changed: NSRange, changeInLength delta: Int) {
        guard !viewport.updating, mask.contains(.editedCharacters), document.snapshot != nil,
              nativeEditFailure == nil else { return }
        do {
            let before = viewport.snapshot
            let old = NSRange(location: viewport.range.location + changed.location, length: changed.length - delta)
            let added = storage.mutableString.substring(with: changed)
            let value = try TextSnapshot(added as NSString)
            let next = try before.replacing(old, with: value)
            if compositionStart != nil {
                compositionChanged = true
                viewport.edited(next, delta: delta)
                return
            }
            let typing = old.length == 0 && (1...2).contains(value.length)
            let now = Date()
            if !typing || old.location != nextTypingOffset || now.timeIntervalSince(lastTypingTime) > 0.9 {
                remember(before, selection: viewport.selection)
            }
            nextTypingOffset = typing ? old.location + value.length : nil
            lastTypingTime = now
            document.edit(next)
            viewport.edited(next, delta: delta)
            onChange()
        } catch {
            nativeEditFailure = error
        }
    }

    func textDidChange(_ notification: Notification) {
        guard !viewport.updating else { return }
        if let failure = nativeEditFailure {
            nativeEditFailure = nil
            compositionStart = nil
            compositionChanged = false
            if let snapshot = document.snapshot {
                try? viewport.show(snapshot, selection: viewport.selection)
            }
            onError(failure)
            return
        }
        do { try viewport.finishNativeEdit() } catch { onError(error) }
    }


    func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        let changeOrientation = #selector(NSTextView.changeLayoutOrientation(_:))
        for item in menu.items where item.submenu?.items.contains(where: { $0.action == changeOrientation }) == true {
            menu.removeItem(item)
        }
        return menu
    }

    var findTextView: NSTextView { textView }
    var findSnapshot: TextSnapshot { viewport.snapshot }
    var findSelection: NSRange { viewport.selection }
    var findRevision: UInt64 { document.revision }

    func find(_ action: NSTextFinder.Action) {
        finishPendingEdits()
        if finder == nil {
            finder = PagedFindBar(client: self)
            finder?.applyLanguage(language)
        }
        finder?.perform(action)
    }

    func revealFindResult(_ range: NSRange) { select(range, reveal: range.location) }

    func commitFindResult(_ snapshot: TextSnapshot, selection: NSRange) {
        commit(snapshot, selection: selection)
    }

    func reportFindError(_ error: Error) { onError(error) }
}

// The pasteboard owns one complete value. Do not convert that value to a
// second full-size String or pass it to TextKit for layout.
enum TextClipboard {
    static func snapshot(_ data: Data) throws -> TextSnapshot {
        let builder = TextBuilder()
        var start = data.startIndex
        while start < data.endIndex {
            var end = min(start + 65_536, data.endIndex)
            while end < data.endIndex && end > start && data[end] & 0xc0 == 0x80 { end -= 1 }
            guard start < end else { throw DocumentError.unsupportedEncoding }
            try autoreleasepool {
                let block = data[start..<end]
                let text = String(decoding: block, as: UTF8.self)
                guard Data(text.utf8) == block else { throw DocumentError.unsupportedEncoding }
                try builder.append(text)
            }
            start = end
        }
        return try builder.finish()
    }

    static func data(from value: TextSnapshot, range: NSRange) throws -> Data {
        if range.length <= 65_536 { return try Data(value.read(range).utf8) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try TextEncoding.utf8.write(to: url, checking: nil) { append in
            try value.forEachChunk(in: range, append)
        }
        return try Data(contentsOf: url, options: .alwaysMapped)
    }
}
