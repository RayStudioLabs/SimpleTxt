import AppKit

private final class TextCanvas: NSView {
    override var isFlipped: Bool { true }
}

// The scroll view moves over the whole document, but TextKit only owns a
// window around the visible text. All public offsets are UTF-16 document
// offsets. The scroll estimate never participates in editing or saving.
@MainActor
final class TextViewport: NSObject {
    private static let initialFrame = NSRect(x: 0, y: 0, width: 780, height: 550)
    private let canvas = TextCanvas(frame: initialFrame)
    let scrollView = NSScrollView(frame: initialFrame)
    let textView = EditorTextView(frame: initialFrame)
    private(set) var snapshot = TextSnapshot.empty
    private(set) var range = NSRange(location: 0, length: 0)
    private(set) var selection = NSRange(location: 0, length: 0)
    private(set) var anchor = 0
    private(set) var isPaged = false
    private(set) var updating = false
    private var resizing = false
    private var layoutWidth: CGFloat = 0
    private var measuredHeight: CGFloat = 0
    private var measuredLines = 0
    private var needsRemount = false
    var onError: ((Error) -> Void)?

    private let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private lazy var lineHeight = ceil(textView.layoutManager!.defaultLineHeight(for: font))
    private lazy var advance = ceil(("0" as NSString).size(withAttributes: [.font: font]).width)
    private var clip: NSClipView { scrollView.contentView }
    private var columns: Int { max(8, Int((max(100, clip.bounds.width) - 50) / advance)) }
    private var visibleRows: Int { max(20, Int(clip.bounds.height / lineHeight) + 2) }
    // An ultra-wide/full-screen window can itself show more than 16k characters.
    private var maxSide: Int { max(16_384, (visibleRows + 12) * (columns + 8)) }
    var head: Int { anchor == selection.location ? NSMaxRange(selection) : selection.location }
    var containsSelection: Bool {
        range.location <= selection.location && NSMaxRange(selection) <= NSMaxRange(range)
    }

    override init() {
        super.init()
        scrollView.hasVerticalScroller = true
        scrollView.documentView = textView
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 20, height: 16)
        textView.isRichText = false
        textView.usesFontPanel = false
        textView.importsGraphics = false
        textView.usesFindBar = true
        textView.allowsUndo = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = font
        // Use TextKit 1 for precise glyph positions at viewport transitions.
        _ = textView.layoutManager
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged), name: name, object: clip)
        }
    }

    static func needsPaging(_ value: TextSnapshot) -> Bool {
        value.lineCount >= 3_000 || value.length >= 196_608
    }

    func show(_ value: TextSnapshot, selection next: NSRange, at target: Int? = nil) throws {
        let offset = target ?? NSMaxRange(next)
        let paged = isPaged || Self.needsPaging(value)
        let span = paged ? try page(around: offset, in: value) : NSRange(location: 0, length: value.length)
        let text = try value.read(span)
        updating = true
        defer { updating = false }
        snapshot = value
        selection = next
        anchor = next.location
        if paged && !isPaged {
            let focused = textView.window?.firstResponder === textView
            if scrollView.isFindBarVisible { scrollView.isFindBarVisible = false }
            textView.usesFindBar = false
            textView.autoresizingMask = []
            textView.isVerticallyResizable = false
            textView.textContainer?.heightTracksTextView = false
            scrollView.verticalScrollElasticity = .none
            scrollView.documentView = canvas
            canvas.addSubview(textView)
            if focused { textView.window?.makeFirstResponder(textView) }
            isPaged = true
        }
        if paged {
            try mount(text, in: span, around: offset, distance: offset == 0 ? 16 : clip.bounds.height * 0.45)
        } else {
            range = span
            textView.string = text
            projectSelection()
            textView.scrollRangeToVisible(next)
        }
    }

    // Limit both the line count and the number of code units. This also
    // bounds the cost of displaying a file consisting of a single huge line.
    private func page(around offset: Int, in value: TextSnapshot) throws -> NSRange {
        let line = try value.line(at: offset)
        let padding = max(100, visibleRows * 3)
        let units = min(maxSide, max(4096, padding * columns))
        let before = try value.offset(ofLine: max(0, line - padding))
        let after = try value.offset(ofLine: min(value.lineCount, line + padding + 1))
        var start = max(before, offset - units)
        var end = min(after, offset + units)
        // When possible start on a real line so wrapping matches the
        // overlapping page. A line larger than the window is cut safely.
        if start > before {
            let following = try value.offset(ofLine: value.line(at: start) + 1)
            if following <= offset - units / 2 { start = following }
        }
        start = try value.boundary(at: start)
        end = try value.boundary(at: end, forward: true)
        return NSRange(start..<end)
    }

    private func mount(_ text: String, in span: NSRange, around offset: Int, distance: CGFloat) throws {
        let old = updating
        updating = true
        defer { updating = old }
        range = span
        needsRemount = false
        layoutWidth = max(100, clip.bounds.width)
        textView.setFrameSize(NSSize(width: layoutWidth, height: max(1, clip.bounds.height)))
        textView.textContainer?.containerSize = NSSize(width: layoutWidth - 40, height: CGFloat.greatestFiniteMagnitude)
        textView.string = text
        try measure()
        projectSelection()
        let origin = textView.frame.minY + lineTop(offset) - distance
        scroll(to: origin)
    }

    private func measure() throws {
        guard let manager = textView.layoutManager, let container = textView.textContainer else { return }
        manager.ensureLayout(for: container)
        let used = max(manager.usedRect(for: container).maxY, manager.extraLineFragmentRect.maxY)
        measuredHeight = ceil(max(lineHeight, used) + 2 * textView.textContainerInset.height)
        let first = try snapshot.line(at: range.location)
        let last = try snapshot.line(at: NSMaxRange(range))
        measuredLines = last - first + 1
        let start = first + range.location / columns
        let end = last + NSMaxRange(range) / columns
        let total = snapshot.lineCount - 1 + snapshot.length / columns
        // Adjust only the estimated heights before and after this page. The
        // measured rectangle and actual glyph positions are always exact.
        let scale = CGFloat(max(snapshot.lineCount, snapshot.length / columns + snapshot.lineCount / 2))
            / CGFloat(max(1, total + 1))
        let top = round(CGFloat(start) * scale * lineHeight)
        let bottom = round(CGFloat(total - end) * scale * lineHeight)
        let height = max(clip.bounds.height, top + measuredHeight + bottom)
        canvas.setFrameSize(NSSize(width: layoutWidth, height: height))
        textView.frame = NSRect(x: 0, y: top, width: layoutWidth, height: max(measuredHeight, clip.bounds.height))
    }

    private func scroll(to y: CGFloat) {
        let limit = max(0, canvas.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: min(limit, max(0, round(y)))))
        scrollView.reflectScrolledClipView(clip)
    }

    // Return the vertical position of a global offset within this TextKit window.
    private func lineTop(_ offset: Int) -> CGFloat {
        let origin = textView.textContainerOrigin.y
        guard range.length > 0, let manager = textView.layoutManager else { return origin }
        if offset >= NSMaxRange(range), !manager.extraLineFragmentRect.isEmpty {
            return origin + manager.extraLineFragmentRect.minY
        }
        let local = max(0, min(range.length - 1, offset - range.location))
        let glyph = manager.glyphIndexForCharacter(at: local)
        return origin + manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
    }

    func globalOffset(at point: NSPoint) -> Int {
        let index = textView.characterIndexForInsertion(at: point)
        return range.location + min(range.length, index)
    }

    private func reload(around offset: Int, distance: CGFloat) throws {
        let span = try page(around: offset, in: snapshot)
        let text = try snapshot.read(span)
        try mount(text, in: span, around: offset, distance: distance)
    }

    @objc func boundsChanged() {
        guard isPaged, !updating, !resizing, clip.bounds.width >= 100, clip.bounds.height >= 20,
              !textView.hasMarkedText(), !needsRemount else { return }
        let visible = clip.bounds
        let top = textView.frame.minY
        let bottom = top + measuredHeight
        let margin = max(lineHeight * 6, visible.height * 0.45)
        let atStart = visible.minY <= 0
        let atEnd = visible.maxY >= canvas.frame.height - 1
        guard layoutWidth != visible.width
                || (range.location > 0 && visible.minY < top + margin)
                || (NSMaxRange(range) < snapshot.length && visible.maxY > bottom - margin) else { return }
        resizing = true
        defer { resizing = false }
        do {
            if atStart {
                try reload(around: 0, distance: 16)
            } else if atEnd {
                try reload(around: snapshot.length, distance: 0)
            } else if visible.midY >= top + 16 && visible.midY < bottom - 16 {
                // Keep a real glyph stationary while changing the window or width.
                let point = NSPoint(x: 26, y: visible.midY - top)
                let offset = globalOffset(at: point)
                let distance = top + lineTop(offset) - visible.minY
                try reload(around: offset, distance: distance)
            } else {
                // A jump of the scroll thumb has no overlap. Invert the sparse
                // index, not the whole text, to choose the new anchor.
                let rows = snapshot.lineCount + snapshot.length / columns
                let row = Int(CGFloat(rows) * visible.midY / max(1, canvas.frame.height))
                let offset = try snapshot.offset(nearRow: row, columns: columns)
                try reload(around: offset, distance: visible.height / 2)
            }
        } catch { onError?(error) }
    }

    private func projectSelection() {
        let start = max(0, min(range.length, selection.location - range.location))
        let end = max(start, min(range.length, NSMaxRange(selection) - range.location))
        textView.setSelectedRange(NSRange(start..<end))
    }

    func select(_ selected: NSRange, reveal target: Int? = nil, anchor newAnchor: Int? = nil) throws {
        guard selected.location >= 0, NSMaxRange(selected) <= snapshot.length else { return }
        updating = true
        defer { updating = false }
        selection = selected
        anchor = newAnchor ?? selected.location
        if let target, isPaged {
            let y = lineTop(target)
            let space = clip.bounds.height * 0.6 + 32
            if target < range.location || target > NSMaxRange(range)
                || (range.location > 0 && y < space)
                || (NSMaxRange(range) < snapshot.length && measuredHeight - y < space) {
                try reload(around: target, distance: target == 0 ? 16 : clip.bounds.height * 0.45)
            } else if textView.frame.minY + y < clip.bounds.minY || textView.frame.minY + y + lineHeight > clip.bounds.maxY {
                scroll(to: textView.frame.minY + y - clip.bounds.height * 0.45)
            }
        }
        projectSelection()
        if !isPaged, target != nil { textView.scrollRangeToVisible(selected) }
    }

    func readSelection(force: Bool = false) {
        guard !updating, !needsRemount else { return }
        let local = textView.selectedRange()
        guard local.location != NSNotFound, NSMaxRange(local) <= range.length else { return }
        let next = NSRange(location: local.location + range.location, length: local.length)
        if !force && !containsSelection {
            let projection = NSIntersectionRange(range, selection)
            if next == projection || (projection.length == 0 && next.length == 0 &&
                (next.location == range.location || NSMaxRange(range) == next.location)) { return }
        }
        if next != selection || force {
            anchor = next.length > 0 && NSMaxRange(next) == anchor ? NSMaxRange(next) : next.location
            selection = next
        }
    }

    func prepareCaret() {
        guard isPaged, !updating, !textView.hasMarkedText(), selection.length == 0 else { return }
        let offset = selection.location
        if (range.location > 0 && offset < range.location + 256)
            || (NSMaxRange(range) < snapshot.length && offset > NSMaxRange(range) - 256) {
            do { try reload(around: offset, distance: clip.bounds.height * 0.45) }
            catch { onError?(error) }
        }
    }

    // AppKit has already edited the local text. Do not replace the view's
    // string while input methods, drag/drop or find are processing an edit.
    func edited(_ value: TextSnapshot, delta: Int) {
        snapshot = value
        range.length += delta
        needsRemount = true
    }

    func finishNativeEdit() throws {
        guard needsRemount else { return }
        needsRemount = false
        readSelection(force: true)
        if textView.hasMarkedText() { return }
        if (!isPaged && Self.needsPaging(snapshot)) || (isPaged && range.length > 2 * maxSide + 2) {
            try show(snapshot, selection: selection)
        } else if isPaged {
            updating = true
            defer { updating = false }
            try measure()
            let top = textView.frame.minY
            if measuredLines > max(300, 8 * visibleRows)
                || (range.location > 0 && top + 16 > clip.bounds.minY)
                || (NSMaxRange(range) < snapshot.length && top + measuredHeight - 16 < clip.bounds.maxY) {
                let distance = top + lineTop(head) - clip.bounds.minY
                try reload(around: head, distance: min(max(16, distance), clip.bounds.height * 0.85))
            }
        }
    }
}
