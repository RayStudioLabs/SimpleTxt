import AppKit

// Drive the real transparent-title-bar event path without ordering windows
// front or moving the system mouse. All cursor positions below are on screen.
@MainActor
enum TabTests {
    @MainActor private struct Strip {
        let controller: EditorWindow
        let window: NSWindow
        let bar: NSView
        let scroll: NSScrollView
        var documents: [TextDocument] { controller.session.tabs }
        var views: [NSView] { scroll.documentView!.subviews }
        var marker: NSView? {
            bar.subviews.first { !$0.isHidden && $0.frame.size == NSSize(width: 8, height: 30) }
        }

        init(_ controller: EditorWindow, at frame: NSRect) {
            self.controller = controller
            let window = controller.window!
            self.window = window
            window.setFrame(frame, display: false)
            window.contentView!.layoutSubtreeIfNeeded()
            controller.reload()
            bar = window.contentView!.subviews.first {
                $0.subviews.contains { ($0 as? NSButton)?.action == NSSelectorFromString("addTab") }
            }!
            scroll = bar.subviews.compactMap { $0 as? NSScrollView }.first!
        }

        func point(_ view: NSView, _ fraction: CGFloat = 0.5) -> NSPoint {
            let p = NSPoint(x: view.bounds.minX + fraction * view.bounds.width, y: view.bounds.midY)
            return window.convertPoint(toScreen: view.convert(p, to: nil))
        }

        func send(_ type: NSEvent.EventType, _ point: NSPoint) {
            let event = NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point),
                                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                           clickCount: 1, pressure: 1)!
            window.sendEvent(event)
        }

        func escape() {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                         charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
            window.sendEvent(event)
        }

        func checkMarker(_ slot: Int) {
            let boundary = slot == views.count ? point(views.last!, 1) : point(views[slot], 0)
            guard let marker else { preconditionFailure("Missing marker at insertion slot \(slot)") }
            precondition(abs(point(marker).x - boundary.x) <= 0.51)
            precondition(marker.hitTest(NSPoint(x: marker.frame.midX, y: marker.frame.midY)) == nil)
        }

        func checkOrder(_ expected: [TextDocument], selected: TextDocument) {
            precondition(documents.map(\.id) == expected.map(\.id) && views.count == expected.count)
            precondition(controller.session.selection === selected)
            precondition(marker == nil && views.allSatisfy { $0.alphaValue == 1 })
        }

        func capture(_ file: String) throws {
            guard let dir = ProcessInfo.processInfo.environment["SIMPLETXT_TEST_IMAGES"] else { return }
            let root = window.contentView!
            let region = root.convert(bar.bounds, from: bar)
            let bitmap = root.bitmapImageRepForCachingDisplay(in: region)!
            root.cacheDisplay(in: region, to: bitmap)
            let url = URL(fileURLWithPath: dir).appendingPathComponent(file + ".png")
            try bitmap.representation(using: .png, properties: [:])!.write(to: url)
        }
    }

    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        setbuf(stdout, nil)
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let preferences = UserDefaults(suiteName: id)!
        defer {
            preferences.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = WorkspaceStore(file: root.appendingPathComponent("Tabs.json"))
        let editor = SimpleTxt(store: store, preferences: preferences)
        var created: [EditorWindow] = []
        editor.onTestWindowCreated = { created.append($0) }
        editor.installMenus()
        editor.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let area = NSScreen.main!.visibleFrame
        let frame = NSRect(x: area.minX + 10, y: area.minY + 20, width: 680, height: 340)
        let a = Strip(created[0], at: frame)
        for _ in 0..<3 { editor.newTab(in: a.controller) }
        let initial = a.documents
        let first = initial[0]
        let pane = editor.pane(for: first)
        pane.textView.insertText("移动后保留的草稿", replacementRange: NSRange(location: NSNotFound, length: 0))

        let start = a.point(a.views[0])
        a.send(.leftMouseDown, start)
        a.send(.leftMouseDragged, NSPoint(x: start.x + 3, y: start.y))
        a.checkOrder(initial, selected: first)
        let same = a.point(a.views[1], 0.25)
        a.send(.leftMouseDragged, same)
        precondition(a.marker == nil)
        a.send(.leftMouseUp, same)
        a.checkOrder(initial, selected: first)
        a.send(.leftMouseDown, start)
        a.send(.leftMouseDragged, a.point(a.views[2], 0.4))
        a.checkMarker(2)
        try a.capture("tabs-middle")
        let right = a.point(a.views[2], 0.6)
        a.send(.leftMouseDragged, right)
        a.checkMarker(3)
        try a.capture("tabs-third")
        precondition(a.documents.map(\.id) == initial.map(\.id))
        a.send(.leftMouseUp, right)
        a.checkOrder([initial[1], initial[2], first, initial[3]], selected: first)
        a.send(.leftMouseDown, a.point(a.views[2]))
        let left = a.point(a.views[0], 0.2)
        a.send(.leftMouseDragged, left)
        a.checkMarker(0)
        try a.capture("tabs-start")
        a.send(.leftMouseUp, left)
        a.checkOrder(initial, selected: first)
        let end = a.point(a.views[3], 0.8)
        a.send(.leftMouseDown, start)
        a.send(.leftMouseDragged, end)
        a.checkMarker(4)
        try a.capture("tabs-end")
        a.escape()
        a.send(.leftMouseUp, end)
        a.checkOrder(initial, selected: first)
        a.send(.leftMouseDown, start)
        a.send(.leftMouseDragged, end)
        a.send(.leftMouseDragged, a.point(a.window.contentView!))
        precondition(a.marker == nil)
        a.send(.leftMouseUp, a.point(a.window.contentView!))
        a.checkOrder(initial, selected: first)
        precondition(created.count == 1)
        print("Tab pointer threshold, both midpoint sides, no-op neighbours, first/last markers, Esc and body passed")

        editor.newWindow()
        let b = Strip(created[1], at: frame.offsetBy(dx: 700, dy: 0))
        editor.newTab(in: b.controller)
        let other = b.documents
        let into = b.point(b.views[0], 0.75)
        a.send(.leftMouseDown, start)
        a.send(.leftMouseDragged, right)
        a.send(.leftMouseDragged, into)
        precondition(a.marker == nil)
        b.checkMarker(1)
        a.send(.leftMouseUp, into)
        a.checkOrder(Array(initial.dropFirst()), selected: initial[1])
        b.checkOrder([other[0], first, other[1]], selected: first)
        precondition(pane.textView.window === b.window && pane.textView.string == "移动后保留的草稿")
        let body = a.point(a.window.contentView!)
        b.send(.leftMouseDown, b.point(b.views[1]))
        b.send(.leftMouseDragged, body)
        a.checkMarker(3)
        b.send(.leftMouseUp, body)
        b.checkOrder(other, selected: other[1])
        a.checkOrder(Array(initial.dropFirst()) + [first], selected: first)
        print("Cross-window middle and body drops preserved document identity and unsaved text")

        var narrow = frame
        narrow.size.width = 430
        a.window.setFrame(narrow, display: false)
        a.controller.reload()
        a.scroll.contentView.scroll(to: .zero)
        a.scroll.reflectScrolledClipView(a.scroll.contentView)
        b.send(.leftMouseDown, b.point(b.views[1]))
        b.send(.leftMouseDragged, a.point(a.window.contentView!))
        a.checkMarker(a.documents.count)
        precondition(a.scroll.contentView.bounds.minX > 0)
        b.send(.leftMouseDragged, a.point(a.scroll.contentView))
        precondition(a.scroll.contentView.bounds.minX == 0)
        a.checkMarker(1)
        b.escape()
        // A fast release may reach the strip without an intervening drag event.
        let original = a.documents
        let beforeFirst = a.point(a.views[0], 0.3)
        b.send(.leftMouseDown, b.point(b.views[1]))
        b.send(.leftMouseDragged, a.point(a.window.contentView!))
        precondition(a.scroll.contentView.bounds.minX > 0)
        b.send(.leftMouseUp, beforeFirst)
        a.checkOrder([other[1]] + original, selected: other[1])
        let returnPoint = b.point(b.window.contentView!)
        a.send(.leftMouseDown, a.point(a.views[0]))
        a.send(.leftMouseDragged, returnPoint)
        a.send(.leftMouseUp, returnPoint)
        b.checkOrder(other, selected: other[1])
        precondition(a.documents.map(\.id) == original.map(\.id))
        a.window.setFrame(frame, display: false)
        a.controller.reload()
        print("Moving or quickly releasing over another window's strip used its original viewport")

        let originalFrame = b.window.frame
        let handle = b.point(b.bar, 0.975)
        b.send(.leftMouseDown, handle)
        b.send(.leftMouseDragged, right)
        b.escape()
        precondition(b.window.frame == originalFrame)
        b.checkOrder(other, selected: other[1])
        b.send(.leftMouseDown, handle)
        b.send(.leftMouseDragged, right)
        b.send(.leftMouseUp, right)
        a.checkOrder(Array(initial.dropFirst()) + other + [first], selected: other[1])
        print("Window merge cancellation and insertion of a tab group at the pointer passed")

        let desktop = NSPoint(x: area.maxX - 35, y: area.maxY - 30)
        precondition(!a.window.frame.contains(desktop))
        editor.select(first, in: a.controller)
        a.send(.leftMouseDown, a.point(a.views.last!))
        a.send(.leftMouseDragged, desktop)
        a.send(.leftMouseUp, desktop)
        precondition(created.count == 3)
        let detached = Strip(created[2], at: frame.offsetBy(dx: 700, dy: 0))
        detached.checkOrder([first], selected: first)
        let tail = a.point(a.views.last!, 0.8)
        detached.send(.leftMouseDown, detached.point(detached.views[0]))
        detached.send(.leftMouseDragged, tail)
        a.checkMarker(a.views.count)
        detached.send(.leftMouseUp, tail)
        a.checkOrder(Array(initial.dropFirst()) + other + [first], selected: first)
        precondition(pane.textView.window === a.window)
        print("Dragging outside detached a tab and dragging it back removed the empty window")

        for _ in 0..<9 { editor.newTab(in: a.controller) }
        editor.select(first, in: a.controller)
        let clip = a.scroll.contentView
        let maxX = a.scroll.documentView!.bounds.width - clip.bounds.width
        func waitForScroll(_ condition: () -> Bool) {
            let until = Date(timeIntervalSinceNow: 8)
            while !condition() {
                precondition(Date() < until, "Drag edge scroll timed out")
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
            }
        }
        let trailing = a.point(clip, 0.99)
        clip.scroll(to: NSPoint(x: a.views[5].frame.minX, y: 0))
        a.scroll.reflectScrolledClipView(clip)
        let originalX = clip.bounds.minX
        a.send(.leftMouseDown, a.point(a.views[5]))
        let fixed = a.point(a.views[7], 0.4)
        a.send(.leftMouseDragged, fixed)
        a.checkMarker(7)
        clip.scroll(to: NSPoint(x: originalX + a.views[7].bounds.width / 2, y: 0))
        a.scroll.reflectScrolledClipView(clip)
        a.checkMarker(8)
        precondition(a.controller.insertionIndex(at: fixed) == 8)
        a.escape()
        precondition(clip.bounds.minX == originalX && a.marker == nil)
        print("Scrolling under a stationary pointer moved the marker and Escape restored the original viewport")
        a.send(.leftMouseDown, a.point(a.views[5]))
        a.send(.leftMouseDragged, trailing)
        waitForScroll { clip.bounds.minX > originalX }
        a.controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        a.send(.leftMouseUp, trailing)
        precondition(clip.bounds.minX == originalX && a.marker == nil && a.documents[5] === first)
        a.send(.leftMouseDown, a.point(a.views[5]))
        a.send(.leftMouseDragged, trailing)
        waitForScroll { clip.bounds.minX >= maxX - 0.5 }
        a.checkMarker(a.documents.count)
        a.send(.leftMouseDragged, a.point(clip, 0.01))
        waitForScroll { clip.bounds.minX == 0 }
        a.checkMarker(0)
        a.send(.leftMouseDragged, trailing)
        waitForScroll { clip.bounds.minX >= maxX - 0.5 }
        let reordered = a.documents.filter { $0 !== first } + [first]
        a.send(.leftMouseUp, trailing)
        a.checkOrder(reordered, selected: first)
        precondition(editor.applicationShouldTerminate(app) == .terminateNow)
        let windows = try store.load().windows
        precondition(windows.count == 1 && windows[0].tabs.map(\.id) == reordered.map(\.id))
        let restored = windows[0].selection!
        precondition(restored.id == first.id)
        try restored.loadDraft(in: store)
        try WorkspaceTests.compare(restored, "移动后保留的草稿")
        print("Edge scrolling both ways, end insertion and persisted order, selection and draft passed")
    }
}
