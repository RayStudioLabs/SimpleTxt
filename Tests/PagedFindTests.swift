import AppKit

private func check(_ ok: Bool, _ reason: String = #function, line: Int = #line) {
    if !ok { fatalError("\(reason) failed at line \(line)") }
}

private func contents(_ snapshot: TextSnapshot) throws -> String {
    try snapshot.read(NSRange(location: 0, length: snapshot.length))
}

@MainActor
private final class Client: PagedFindClient {
    let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 290))
    let findTextView = NSTextView(frame: .zero)
    var findSnapshot = TextSnapshot.empty
    var findSelection = NSRange(location: 0, length: 0)
    var findRevision: UInt64 = 0
    var commits = 0
    var reveals = 0

    func revealFindResult(_ range: NSRange) {
        reveals += 1
        findSelection = range
    }
    func commitFindResult(_ snapshot: TextSnapshot, selection: NSRange) {
        commits += 1
        findRevision += 1
        findSnapshot = snapshot
        findSelection = selection
    }
    func reportFindError(_ error: Error) { fatalError("Unexpected error \(error)") }
}

@main
enum PagedFindTests {
    @MainActor static func main() throws {
        if CommandLine.arguments.contains("--stress") {
            try testDense(blocks: 1_000)
            return
        }
        try testOverlaps()
        try testEdits()
        try testDense(blocks: 100)
        try testBar()
        print("PagedFind OK")
    }

    private static func testOverlaps() throws {
        for offset in [32_767, 32_768, 32_769, 65_535, 65_536] {
            let pad = String(repeating: "一", count: offset)
            let token = "🐈Straße\r\n終"
            let snapshot = try TextSnapshot((pad + token + pad) as NSString)
            let expected = NSRange(location: offset, length: token.utf16.count)
            let find = PagedFind(query: "🐈STRASSE\r\n終", matchCase: false)
            try check(find.matches(snapshot, selection: expected))
            for backwards in [false, true] {
                for start in [0, offset + 2, snapshot.length] {
                    let selected = NSRange(location: start, length: 0)
                    try check(find.next(in: snapshot, from: selected, backwards: backwards) == expected)
                }
                try check(find.next(in: snapshot, from: expected, backwards: backwards) == expected)
            }
            try check(PagedFind(query: find.query, matchCase: true).next(in: snapshot, from: expected) == nil)
        }
        let long = String(repeating: "💠", count: 40_000) + "!"
        let snapshot = try TextSnapshot(("x" + long + "y") as NSString)
        let finder = PagedFind(query: long, matchCase: true)
        try check(finder.next(in: snapshot, from: NSRange(0..<0)) == NSRange(1..<snapshot.length - 1))
        let missing = PagedFind(query: String(repeating: "💠", count: 39_999) + "?", matchCase: false)
        try check(missing.next(in: snapshot, from: NSRange(0..<0)) == nil)
        let folded = try TextSnapshot("ßﬃ𐐀ǰ")
        try check(PagedFind(query: "s", matchCase: false).next(in: folded, from: NSRange(0..<0)) == nil)
        try check(PagedFind(query: "SSffi𐐨j\u{30c}", matchCase: false).matches(folded, selection: NSRange(0..<folded.length)))
        var cancelled = false
        do {
            _ = try finder.next(in: snapshot, from: NSRange(0..<0), cancelled: { true })
        } catch is CancellationError { cancelled = true }
        check(cancelled)
    }

    private static func testEdits() throws {
        for token in ["abc", "é", "e\u{301}", "💌", "\r\n", "aaa", "ABab"] {
            let pad = String(repeating: "·", count: 32_767)
            let source = [pad, token, token, token, "a", pad, pad, pad, token, pad, token + token].joined()
            let snapshot = try TextSnapshot(source as NSString)
            let range = NSRange(location: 0, length: snapshot.length)
            let find = PagedFind(query: token, matchCase: true)
            for replacement in ["", "🐈\r\n", token + token] {
                let result = try find.replacingAll(in: snapshot, within: range, with: replacement)
                let expected = source.replacingOccurrences(of: token, with: replacement, options: .literal)
                check(result?.count == 6)
                try check(contents(result!.snapshot).utf8.elementsEqual(expected.utf8))
                try check(contents(snapshot).utf8.elementsEqual(source.utf8))
            }
        }
        let subset = try TextSnapshot("aaa-aaaa-aaa")
        let edit = try PagedFind(query: "aa", matchCase: true).replacingAll(in: subset, within: NSRange(4..<8), with: "X")
        check(edit?.count == 2 && edit?.selection == NSRange(4..<5))
        try check(contents(edit!.snapshot) == "aaa-XX-aaa")
        let large = String(repeating: "🧶", count: 34_000)
        let expanded = try PagedFind(query: "-", matchCase: true)
            .replacingAll(in: subset, within: NSRange(0..<subset.length), with: large)
        try check(contents(expanded!.snapshot) == "aaa" + large + "aaaa" + large + "aaa")
    }

    private static func testDense(blocks: Int) throws {
        let source = TextBuilder()
        let block = String(repeating: "ABC", count: 10_000)
        for _ in 0..<blocks { try source.append(block) }
        let snapshot = try source.finish()
        let find = PagedFind(query: "Bc", matchCase: false)
        let started = Date()
        let edit = try find.replacingAll(in: snapshot, within: NSRange(0..<snapshot.length), with: "🌿\r\n")!
        let elapsed = Date().timeIntervalSince(started)
        check(edit.count == blocks * 10_000 && snapshot.length == edit.count * 3)
        let expected = Array("A🌿\r\n".utf16)
        var offset = 0
        try edit.snapshot.forEachChunk { chunk in
            for unit in chunk.utf16 {
                check(unit == expected[offset % expected.count])
                offset += 1
            }
        }
        check(offset == edit.count * 5)
        print("Replaced \(edit.count) occurrences in \(elapsed)s, verified \(offset) UTF-16 units")
    }

    @MainActor
    private static func testBar() throws {
        _ = NSApplication.shared
        let client = Client()
        let window = NSWindow(contentRect: client.scrollView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        client.scrollView.documentView = client.findTextView
        window.contentView = client.scrollView
        let finder = PagedFindBar(client: client)
        let middle = String(repeating: "🍏\r\n", count: 90_000)
        client.findSnapshot = try TextSnapshot(("猫" + middle + "猫") as NSString)
        finder.perform(.showFindInterface)
        check(client.scrollView.isFindBarVisible)
        let bar = client.scrollView.findBarView!
        let fields = bar.subviews.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews)
            .compactMap { $0 as? NSTextField }.filter(\.isEditable)
        let query = fields.first { $0 is NSSearchField }!
        let replacement = fields.first { !($0 is NSSearchField) }!
        for language in InterfaceLanguage.allCases {
            finder.applyLanguage(language)
            bar.layoutSubtreeIfNeeded()
            check(fields.allSatisfy { $0.frame.width > 70 })
            check(query.convert(query.bounds, to: nil).minY > replacement.convert(replacement.bounds, to: nil).minY)
        }
        let editor = query.currentEditor() as! NSTextView
        func waitForReveal(_ count: Int) {
            let deadline = Date().addingTimeInterval(8)
            while client.reveals < count && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            check(client.reveals == count)
        }
        editor.insertText("猫", replacementRange: NSRange(location: NSNotFound, length: 0))
        waitForReveal(1)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        waitForReveal(2)
        check(client.findSelection == NSRange(0..<1))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        waitForReveal(3)
        check(client.findSelection.location == client.findSnapshot.length - 1)
        // A quick Return before the preview finishes should find the first
        // occurrence too. The cancelled job must never override the result.
        client.findSelection = NSRange(0..<0)
        editor.insertText("🍏", replacementRange: NSRange(0..<1))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        waitForReveal(4)
        check(client.findSelection == NSRange(1..<3))
        editor.insertText("猫", replacementRange: NSRange(0..<2))
        replacement.stringValue = "🌞"
        finder.perform(.replaceAll)
        finder.finishPendingReplacement()
        finder.finishPendingReplacement()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        check(client.commits == 1 && client.findSelection == NSRange(0..<2))
        try check(contents(client.findSnapshot) == "🌞" + middle + "🌞")
        finder.perform(.setSearchString)
        replacement.stringValue = "🍵"
        finder.perform(.replace)
        finder.close()
        check(client.commits == 2)
        try check(contents(client.findSnapshot) == "🍵" + middle + "🌞")
        finder.perform(.showFindInterface)
        finder.perform(.replaceAll)
        finder.perform(.setSearchString)
        check(client.commits == 3)
        try check(contents(client.findSnapshot) == "🍵" + middle + "🍵")
        replacement.stringValue = "🔒"
        finder.perform(.replaceAll)
        client.findRevision += 1
        finder.finishPendingReplacement()
        check(client.commits == 3)
        (query.currentEditor() as! NSTextView).doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        check(!client.scrollView.isFindBarVisible)
    }
}
