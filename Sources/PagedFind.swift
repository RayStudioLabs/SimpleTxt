import AppKit

/// AppKit only knows about the visible part of a paged document. Keep all finder
/// coordinates in the snapshot's UTF-16 space, including selections outside it.
@MainActor
protocol PagedFindClient: AnyObject {
    var scrollView: NSScrollView { get }
    var findTextView: NSTextView { get }
    var findSnapshot: TextSnapshot { get }
    var findSelection: NSRange { get }
    var findRevision: UInt64 { get }
    func revealFindResult(_ range: NSRange)
    func commitFindResult(_ snapshot: TextSnapshot, selection: NSRange)
    func reportFindError(_ error: Error)
}

struct PagedFind {
    struct Edit {
        let snapshot: TextSnapshot
        let selection: NSRange
        let count: Int
    }

    let query: String
    let matchCase: Bool

    // One character can fold to three scalars (ﬃ -> ffi), each up to two UTF-16 units.
    private var overlap: Int { query.utf16.count * (matchCase ? 1 : 6) }

    func matches(_ snapshot: TextSnapshot, selection: NSRange) throws -> Bool {
        guard selection.length > 0, selection.length <= overlap else { return false }
        var found = false
        try scan(snapshot, in: selection, backwards: false, cancelled: { false }) { _, _, hit in
            found = hit == selection
            return true
        }
        return found
    }

    func next(in snapshot: TextSnapshot, from selection: NSRange, backwards: Bool = false,
              cancelled: () -> Bool = { false }) throws -> NSRange? {
        let start = backwards ? selection.location : NSMaxRange(selection)
        let initial = backwards ? NSRange(0..<start) : NSRange(start..<snapshot.length)
        var result: NSRange?
        func search(_ range: NSRange) throws {
            try scan(snapshot, in: range, backwards: backwards, cancelled: cancelled) { _, _, hit in
                result = hit
                return true
            }
        }
        try search(initial)
        // On wrap include matches straddling the original caret, without
        // searching the whole initial range a second time.
        if result == nil, initial.length < snapshot.length {
            let lower = backwards ? try snapshot.boundary(at: max(0, start - overlap)) : 0
            let upper = backwards ? snapshot.length : try snapshot.boundary(at: min(snapshot.length, start + overlap), forward: true)
            try search(NSRange(lower..<upper))
        }
        return result
    }

    /// Retain the unchanged prefix and suffix by reference. Stream the middle to
    /// one builder, coalescing runs even for millions of one-character matches.
    func replacingAll(in snapshot: TextSnapshot, within range: NSRange, with replacement: String,
                      cancelled: () -> Bool = { false }) throws -> Edit? {
        let builder = TextBuilder()
        var output = ""
        var first: Int?
        var copied = 0
        var count = 0
        func flush() throws {
            guard !output.isEmpty else { return }
            if cancelled() { throw CancellationError() }
            try autoreleasepool { try builder.append(output) }
            output.removeAll(keepingCapacity: true)
        }

        try scan(snapshot, in: range, backwards: false, cancelled: cancelled) { page, base, hit in
            if first == nil {
                first = hit.location
            } else {
                let until = min(base, hit.location)
                if copied < until {
                    try flush()
                    try snapshot.forEachChunk(in: NSRange(copied..<until)) { chunk in
                        if cancelled() { throw CancellationError() }
                        try builder.append(chunk)
                    }
                }
                let begin = max(copied - base, 0)
                if begin < hit.location - base { output += page.substring(with: NSRange(begin..<hit.location - base)) }
            }
            if replacement.utf8.count >= 32_768 {
                try flush()
                if cancelled() { throw CancellationError() }
                try autoreleasepool { try builder.append(replacement) }
            } else {
                output += replacement
                if output.utf8.count >= 32_768 { try flush() }
            }
            count += 1
            copied = NSMaxRange(hit)
            return false
        }
        guard let first else { return nil }
        try flush()
        let edited = try snapshot.replacing(NSRange(first..<copied), with: builder.finish())
        return Edit(snapshot: edited, selection: NSRange(location: first, length: replacement.utf16.count),
                    count: count)
    }

    /// Knuth-Morris-Pratt carries partial matches across pages, including long
    /// repetitive queries. Remember only one query's worth of source positions.
    private struct Matcher {
        let pattern: [Unicode.Scalar]
        let fallback: [Int]
        private var positions: [Int]
        private var index = 0
        private var matched = 0
        private var folds: [Unicode.Scalar: [Unicode.Scalar]] = [:]

        init(_ pattern: [Unicode.Scalar]) {
            self.pattern = pattern
            var table = [Int](repeating: 0, count: pattern.count)
            for i in 1..<pattern.count {
                var j = table[i - 1]
                while j > 0 && pattern[j] != pattern[i] { j = table[j - 1] }
                if pattern[i] == pattern[j] { j += 1 }
                table[i] = j
            }
            fallback = table
            positions = [Int](repeating: 0, count: pattern.count)
        }

        mutating func advance(_ scalar: Unicode.Scalar, at position: Int, matchCase: Bool, backwards: Bool) -> Int {
            let start: Int
            if matchCase {
                start = push(scalar, at: position)
            } else if scalar.isASCII {
                let code = UInt8(scalar.value)
                start = push(Unicode.Scalar((65...90).contains(code) ? code + 32 : code), at: position)
            } else if !scalar.properties.isCased {
                start = push(scalar, at: position)
            } else {
                var values = folds[scalar] ?? []
                if values.isEmpty {
                    values = Array(String(scalar).folding(options: .caseInsensitive, locale: nil).unicodeScalars)
                    if backwards { values.reverse() }
                    folds[scalar] = values
                }
                // A match cannot start or end inside an expanded scalar (ß -> ss).
                var result = -1
                for (i, value) in values.enumerated() {
                    result = push(value, at: i == 0 ? position : -1)
                }
                start = result
            }
            if start >= 0 { matched = 0 }
            return start
        }

        private mutating func push(_ value: Unicode.Scalar, at position: Int) -> Int {
            positions[index] = position
            index = index + 1 == pattern.count ? 0 : index + 1
            while matched > 0 && pattern[matched] != value { matched = fallback[matched - 1] }
            if pattern[matched] == value { matched += 1 }
            guard matched == pattern.count else { return -1 }
            matched = fallback[matched - 1]
            return positions[index]
        }
    }

    private func scan(_ snapshot: TextSnapshot, in range: NSRange, backwards: Bool, cancelled: () -> Bool,
                      visit: (NSString, Int, NSRange) throws -> Bool) throws {
        guard !query.isEmpty, range.length > 0 else { return }
        if cancelled() { throw CancellationError() }
        let folded = matchCase ? query : query.folding(options: .caseInsensitive, locale: nil)
        guard !folded.isEmpty else { return }
        var pattern = Array(folded.unicodeScalars)
        if backwards { pattern.reverse() }
        var matcher = Matcher(pattern)
        let pageSize = 32_768
        let end = NSMaxRange(range)
        var cursor = backwards ? end : range.location
        while backwards ? cursor > range.location : cursor < end {
            if cancelled() { throw CancellationError() }
            let low, high: Int
            if backwards {
                low = cursor - range.location > pageSize
                    ? try snapshot.boundary(at: cursor - pageSize, forward: true) : range.location
                high = cursor
            } else {
                low = cursor
                high = end - cursor > pageSize ? try snapshot.boundary(at: cursor + pageSize) : end
            }
            let stop = try autoreleasepool {
                let text = try snapshot.read(NSRange(low..<high))
                let page = text as NSString
                func advance(_ scalar: Unicode.Scalar) throws -> Bool {
                    let original = cursor
                    cursor += backwards ? -scalar.utf16.count : scalar.utf16.count
                    let start = matcher.advance(scalar, at: original, matchCase: matchCase, backwards: backwards)
                    guard start >= 0 else { return false }
                    return try visit(page, low, NSRange(min(start, cursor)..<max(start, cursor)))
                }
                if backwards {
                    for scalar in text.unicodeScalars.reversed() where try advance(scalar) { return true }
                } else {
                    for scalar in text.unicodeScalars where try advance(scalar) { return true }
                }
                return false
            }
            if stop { return }
        }
    }
}

private final class FindOperation: Operation, @unchecked Sendable {
    enum Output {
        case match(NSRange?)
        case edit(PagedFind.Edit)
    }

    let action: NSTextFinder.Action
    let revision: UInt64
    let selection: NSRange
    private let source: TextSnapshot
    private let find: PagedFind
    private let replacement: String
    private let incremental: Bool
    private(set) var result: Result<Output, Error>?

    var isReplacement: Bool { action != .nextMatch && action != .previousMatch }

    @MainActor
    init(client: PagedFindClient, action: NSTextFinder.Action, find: PagedFind,
         replacement: String, incremental: Bool) {
        self.action = action
        revision = client.findRevision
        selection = client.findSelection
        source = client.findSnapshot
        self.find = find
        self.replacement = replacement
        self.incremental = incremental
    }

    override func main() {
        result = Result {
            if action == .replaceAll || action == .replaceAllInSelection {
                let scope = action == .replaceAll ? NSRange(location: 0, length: source.length) : selection
                let edit = try find.replacingAll(in: source, within: scope, with: replacement, cancelled: { isCancelled })
                return edit.map(Output.edit) ?? .match(nil)
            }
            if isReplacement, try find.matches(source, selection: selection) {
                let value = try TextSnapshot(replacement as NSString)
                let updated = try source.replacing(selection, with: value)
                var range = NSRange(location: selection.location, length: value.length)
                if action == .replaceAndFind {
                    range = try find.next(in: updated, from: range, cancelled: { isCancelled }) ?? range
                }
                return .edit(PagedFind.Edit(snapshot: updated, selection: range, count: 1))
            }
            let start = incremental ? NSRange(location: selection.location, length: 0) : selection
            return .match(try find.next(in: source, from: start, backwards: action == .previousMatch,
                                        cancelled: { isCancelled }))
        }
    }
}

@MainActor
final class PagedFindBar: NSObject, NSSearchFieldDelegate {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private weak var client: PagedFindClient?
    private var operation: FindOperation?
    var replacing: Bool { operation?.isReplacement == true }
    private var afterReplacement: (() -> Void)?

    func waitForReplacement(_ action: @escaping () -> Void) -> Bool {
        guard replacing else { return false }
        afterReplacement = action
        return true
    }
    private var typedQuery = false
    private var language = InterfaceLanguage.english
    private let bar = NSView()
    private let search = NSSearchField()
    private let replacement = NSTextField()
    private let caseButton = NSButton(title: "Aa", target: nil, action: nil)
    private let previous = NSButton()
    private let next = NSButton()
    private let closeButton = NSButton()
    private let replace = NSButton()
    private let replaceAll = NSButton()
    private let status = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()

    init(client: PagedFindClient) {
        self.client = client
        super.init()
        bar.frame.size = NSSize(width: max(client.scrollView.bounds.width, 380), height: 64)
        bar.autoresizingMask = [.width]
        for field in [search, replacement] {
            field.delegate = self
            field.usesSingleLineMode = true
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        search.nextKeyView = replacement
        replacement.nextKeyView = search
        caseButton.setButtonType(.toggle)
        caseButton.controlSize = .small
        caseButton.target = self
        caseButton.action = #selector(preview)
        for (button, action) in [(previous, NSTextFinder.Action.previousMatch), (next, .nextMatch),
                                 (replace, .replaceAndFind), (replaceAll, .replaceAll), (closeButton, .hideFindInterface)] {
            button.controlSize = .small
            button.bezelStyle = .rounded
            button.tag = action.rawValue
            button.target = self
            button.action = #selector(performButton(_:))
        }
        for (button, symbol) in [(previous, "chevron.left"), (next, "chevron.right"), (closeButton, "xmark")] {
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        closeButton.isBordered = false
        closeButton.widthAnchor.constraint(equalToConstant: 22).isActive = true
        closeButton.heightAnchor.constraint(equalToConstant: 22).isActive = true
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.widthAnchor.constraint(lessThanOrEqualToConstant: 130).isActive = true
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        for (views, y) in [([search, status, progress, caseButton, previous, next, closeButton], -14.0),
                           ([replacement, replace, replaceAll], 14.0)] {
            let row = NSStackView(views: views)
            row.spacing = 4
            row.alignment = .centerY
            bar.addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
                row.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
                row.centerYAnchor.constraint(equalTo: bar.centerYAnchor, constant: y)
            ])
        }
        applyLanguage(language)
    }

    deinit { operation?.cancel() }

    func applyLanguage(_ language: InterfaceLanguage) {
        self.language = language
        search.placeholderString = language.text("find")
        search.setAccessibilityLabel(search.placeholderString)
        replacement.placeholderString = language.text("replaceWith")
        replacement.setAccessibilityLabel(replacement.placeholderString)
        replace.title = language.text("replace")
        replaceAll.title = language.text("replaceAll")
        for (button, key) in [(previous, "findPrevious"), (next, "findNext"),
                              (caseButton, "findMatchCase"), (closeButton, "findClose")] {
            let title = language.text(key)
            button.toolTip = title
            button.setAccessibilityLabel(title)
        }
        status.stringValue = ""
    }

    func perform(_ action: NSTextFinder.Action) {
        guard let client else { return }
        finishPendingReplacement()
        typedQuery = false
        switch action {
        case .showFindInterface, .showReplaceInterface:
            if client.scrollView.findBarView !== bar {
                client.scrollView.findBarPosition = .aboveContent
                client.scrollView.findBarView = bar
            }
            client.scrollView.isFindBarVisible = true
            search.selectText(nil)
        case .hideFindInterface, .hideReplaceInterface:
            close()
        case .setSearchString:
            cancelSearch()
            let range = client.findSelection
            guard (1...65_536).contains(range.length) else { NSSound.beep(); return }
            do { search.stringValue = try client.findSnapshot.read(range) }
            catch { client.reportFindError(error) }
        case .nextMatch, .previousMatch, .replace, .replaceAndFind, .replaceAll, .replaceAllInSelection:
            start(action)
        default: break
        }
    }

    func close() {
        finishPendingReplacement()
        guard let client, client.scrollView.findBarView === bar, client.scrollView.isFindBarVisible else { return }
        cancelSearch()
        client.scrollView.window?.makeFirstResponder(client.findTextView)
        client.scrollView.isFindBarVisible = false
    }

    // Save, undo and close may arrive before the main queue receives completion.
    // Only wait on the worker, which never waits on AppKit. Commit exactly once.
    func finishPendingReplacement() {
        guard let operation, operation.isReplacement else { return }
        operation.waitUntilFinished()
        complete(operation)
    }

    @objc private func performButton(_ button: NSButton) {
        if let action = NSTextFinder.Action(rawValue: button.tag) { perform(action) }
    }

    @objc private func preview() {
        typedQuery = true
        start(.nextMatch, incremental: true)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSSearchField === search,
              (search.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        preview()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.cancelOperation(_:)): close()
        case #selector(NSResponder.insertNewline(_:)):
            if control === replacement { perform(.replaceAndFind) }
            else if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { perform(.previousMatch) }
            else if typedQuery {
                // Whether the live preview has already arrived or not, the
                // first Return must land on the same initial match.
                typedQuery = false
                start(.nextMatch, incremental: true)
            } else { perform(.nextMatch) }
        default: return false
        }
        return true
    }

    private func cancelSearch() {
        guard operation?.isReplacement != true else { return }
        operation?.cancel()
        operation = nil
        progress.stopAnimation(nil)
        status.stringValue = ""
    }

    private func start(_ action: NSTextFinder.Action, incremental: Bool = false) {
        finishPendingReplacement()
        cancelSearch()
        guard let client, !search.stringValue.isEmpty else { return }
        let find = PagedFind(query: search.stringValue, matchCase: caseButton.state == .on)
        let job = FindOperation(client: client, action: action, find: find,
                                replacement: replacement.stringValue, incremental: incremental)
        operation = job
        progress.startAnimation(nil)
        job.completionBlock = { [weak self, weak job] in
            DispatchQueue.main.async { [weak self, weak job] in
                if let job { self?.complete(job) }
            }
        }
        Self.queue.addOperation(job)
    }

    private func complete(_ job: FindOperation) {
        guard operation === job else { return }
        let callback = afterReplacement
        afterReplacement = nil
        defer { callback?() }
        operation = nil
        progress.stopAnimation(nil)
        guard let client, job.revision == client.findRevision, let result = job.result else { return }
        switch result {
        case .success(.match(let range)):
            guard client.findSelection == job.selection else { return }
            if let range { client.revealFindResult(range) }
            else { status.stringValue = language.text("findNone") }
        case .success(.edit(let edit)):
            client.commitFindResult(edit.snapshot, selection: edit.selection)
            if job.action == .replaceAll || job.action == .replaceAllInSelection {
                status.stringValue = language.text("findReplaced", String(edit.count))
            }
        case .failure(let error):
            client.reportFindError(error)
        }
    }
}
