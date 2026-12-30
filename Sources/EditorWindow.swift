import AppKit

private final class DraggableWindow: NSWindow {
#if SIMPLETXT_TESTS
    override func makeKeyAndOrderFront(_ sender: Any?) {
        contentView?.layoutSubtreeIfNeeded()
    }
#endif
    var onDrag: ((UUID?, NSPoint?, Bool) -> Void)?
    var canDragAt: ((NSPoint) -> Bool)?
    var tabControlAt: ((NSPoint) -> NSView?)?
    var selectTabAt: ((Int) -> Bool)?
    // Track both gestures here. The transparent title bar can swallow native
    // drop events, and the original tab view can be replaced during a reload.
    private var drag: (location: NSPoint, origin: NSPoint, tab: UUID?)?
    private var didDrag = false

    func cancelDrag() {
        guard let drag else { return }
        self.drag = nil
        guard didDrag else { return }
        if drag.tab == nil { setFrameOrigin(drag.origin) }
        onDrag?(drag.tab, nil, true)
    }

    override func sendEvent(_ event: NSEvent) {
        // The transparent title bar can intercept the tab's native tooltip.
        if let editor = windowController as? EditorWindow {
            switch event.type {
            case .mouseMoved:
                editor.trackTabTip(at: event.locationInWindow)
            case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown:
                editor.hideTabTip()
            default: break
            }
        }
        let isContextClick = event.type == .rightMouseDown ||
            (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        if isContextClick, attachedSheet == nil, let control = tabControlAt?(event.locationInWindow),
           let tab = (control as? DocumentTab) ?? (control.superview as? DocumentTab) {
            tab.rightMouseDown(with: event)
            return
        }

        switch event.type {
        case .leftMouseDown where attachedSheet == nil:
            cancelDrag()
            let point = event.locationInWindow
            if let control = tabControlAt?(point) {
                makeKeyAndOrderFront(nil)
                if let tab = control as? DocumentTab {
                    drag = (convertPoint(toScreen: point), frame.origin, tab.document.id)
                    didDrag = false
                }
                control.mouseDown(with: event)
                return
            }
            guard isInTitleBar(point) else { return super.sendEvent(event) }
            if event.clickCount == 2 {
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
                if action == "Minimize" { performMiniaturize(nil) }
                if action == nil || action == "Maximize" { performZoom(nil) }
                return
            }
            makeKeyAndOrderFront(nil)
            drag = (convertPoint(toScreen: point), frame.origin, nil)
            didDrag = false
        case .leftMouseDragged:
            guard let drag else { return super.sendEvent(event) }
            guard attachedSheet == nil else { cancelDrag(); return }
            let location = convertPoint(toScreen: event.locationInWindow)
            let dx = location.x - drag.location.x
            let dy = location.y - drag.location.y
            guard didDrag || hypot(dx, dy) >= 5 else { return }
            didDrag = true
            if drag.tab == nil { setFrameOrigin(NSPoint(x: drag.origin.x + dx, y: drag.origin.y + dy)) }
            onDrag?(drag.tab, location, false)
        case .leftMouseUp:
            guard let drag else { return super.sendEvent(event) }
            self.drag = nil
            if didDrag { onDrag?(drag.tab, convertPoint(toScreen: event.locationInWindow), true) }
        case .keyDown where event.keyCode == 53 && drag != nil:
            cancelDrag()
        default:
            super.sendEvent(event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let shortcutModifiers: NSEvent.ModifierFlags = [.command, .shift, .control, .option]
        if attachedSheet == nil,
           event.modifierFlags.intersection(shortcutModifiers) == .command,
           let key = event.charactersIgnoringModifiers, key.count == 1,
           let digit = key.first?.wholeNumberValue, (1...9).contains(digit),
           selectTabAt?(digit - 1) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func isInTitleBar(_ point: NSPoint) -> Bool {
        guard !styleMask.contains(.fullScreen), canDragAt?(point) == true else { return false }
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton, .documentIconButton]
        return !buttons.contains {
            guard let button = standardWindowButton($0), !button.isHidden else { return false }
            return button.convert(button.bounds, to: nil).contains(point)
        }
    }
}

private final class TabScrollView: NSScrollView {
    // The tab row needs its full height even when AppKit prefers legacy scroll bars.
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = .overlay }
    }
}

private final class TabInsertionMarker: NSView {
    var color: NSColor = .controlAccentColor {
        didSet { needsDisplay = true }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        let x = bounds.midX
        NSRect(x: x - 1, y: 0, width: 2, height: bounds.height).fill()
        for edge in [bounds.minY, bounds.maxY] {
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: bounds.minX, y: edge))
            arrow.line(to: NSPoint(x: bounds.maxX, y: edge))
            arrow.line(to: NSPoint(x: x, y: edge + (edge == bounds.minY ? 4 : -4)))
            arrow.close()
            arrow.fill()
        }
    }
}

// AppKit screen coordinates increase upward. Flip each axis independently.
private func tabTipFrame(at pointer: NSPoint, size: NSSize, in area: NSRect, offset: CGFloat? = nil) -> NSRect {
    let width = min(size.width, area.width)
    let height = min(size.height, area.height)
    let right = pointer.x + 12
    let below = pointer.y - (offset ?? 18) - height
    let x = right + width <= area.maxX ? right : pointer.x - 12 - width
    let y = below >= area.minY ? below : pointer.y + (offset ?? 12)
    return NSRect(x: min(max(x, area.minX), area.maxX - width),
                  y: min(max(y, area.minY), area.maxY - height),
                  width: width, height: height)
}

final class EditorWindow: NSWindowController, NSWindowDelegate {
    static let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    private static let controlsWidth: CGFloat = 104
    private static let rightDragWidth: CGFloat = 48
    private static let barHeight: CGFloat = 38
    private static let dragMargin: CGFloat = 4
    let session: WindowSession
    weak var appController: SimpleTxt?
    private let surface = EditorSurface()
    private let tabScroll = TabScrollView()
    private let tabList = NSView()
    private let tabBar = NSView()
    private let marker = TabInsertionMarker()
    private var mergePanel: NSPanel?
    private var dragLabel: NSPanel?
    private var edgeScroll: Timer?
    private var drop: (id: UUID?, point: NSPoint, initialX: CGFloat, direction: CGFloat)?
    private let barDivider = NSView()
    private let plus = NSButton()
    private let windowHandle = NSView()
    private let rightWindowHandle = NSView()
    private let fileProgress = NSProgressIndicator()
    private var openCount = 0
    private(set) var palette: EditorPalette
    private let editor = NSView()
    private var tabs: [DocumentTab] = []
    private weak var hoveredTab: DocumentTab?
    private var tipTimer: Timer?
    private let tabTip = NSTextField(wrappingLabelWithString: "")
    private var tipArea: NSRect?
    private lazy var tipPanel = Self.overlay(tabTip)
    private var pane: EditorPane?
    private var displayedID: UUID?

    private static func overlay(_ view: NSView) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.ignoresMouseEvents = true
        panel.isExcludedFromWindowsMenu = true
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
        panel.level = .popUpMenu
        panel.hasShadow = true
        panel.contentView = view
        return panel
    }

    var language: InterfaceLanguage { appController?.language ?? .english }

    init(session: WindowSession, frame: NSRect, appController: SimpleTxt) {
        self.session = session
        self.appController = appController
        self.palette = appController.theme.palette
        let window = DraggableWindow(
            contentRect: NSWindow.contentRect(forFrameRect: frame, styleMask: Self.style),
            styleMask: Self.style, backing: .buffered, defer: false
        )
        super.init(window: window)
        window.delegate = self
        window.isMovable = false
        window.acceptsMouseMovedEvents = true
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.tabControlAt = { [weak self] point in self?.tabControl(at: point) }
        window.canDragAt = { [weak self] point in self?.canDragWindow(at: point) == true }
        window.selectTabAt = { [weak self] index in
            guard let self, self.session.tabs.indices.contains(index), let app = self.appController else { return false }
            app.select(self.session.tabs[index], in: self)
            return true
        }
        window.onDrag = { [weak self] tab, point, ended in
            guard let self else { return }
            self.appController?.drag(self, tab: tab, to: point, ended: ended)
        }
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 390, height: 280)
        window.setFrame(frame, display: false)
        window.contentView = surface
        surface.controller = self
        configureViews()
        apply(appController.theme, palette: palette)
        applyLanguage()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configureViews() {
        fileProgress.style = .spinning
        fileProgress.controlSize = .small
        fileProgress.isDisplayedWhenStopped = false
        fileProgress.translatesAutoresizingMaskIntoConstraints = false
        rightWindowHandle.addSubview(fileProgress)
        NSLayoutConstraint.activate([
            fileProgress.centerXAnchor.constraint(equalTo: rightWindowHandle.centerXAnchor),
            fileProgress.centerYAnchor.constraint(equalTo: rightWindowHandle.centerYAnchor)
        ])
        plus.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        plus.target = self
        plus.action = #selector(addTab)
        plus.bezelStyle = .regularSquare
        plus.isBordered = false

        tabScroll.documentView = tabList
        tabScroll.drawsBackground = false
        tabScroll.automaticallyAdjustsContentInsets = false
        tabScroll.hasHorizontalScroller = true
        tabScroll.scrollerStyle = .overlay
        tabScroll.autohidesScrollers = true
        tabScroll.verticalScrollElasticity = .none
        tabScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(refreshDrop),
            name: NSView.boundsDidChangeNotification, object: tabScroll.contentView)

        tabBar.wantsLayer = true
        barDivider.wantsLayer = true
        for view in [editor, tabBar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(view)
        }
        tabTip.isSelectable = false
        tabTip.font = .systemFont(ofSize: 12)
        tabTip.lineBreakMode = .byCharWrapping
        tabTip.drawsBackground = true
        tabTip.isBordered = true
        for view in [barDivider, windowHandle, tabScroll, plus, rightWindowHandle] {
            view.translatesAutoresizingMaskIntoConstraints = false
            tabBar.addSubview(view)
        }

        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: surface.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: Self.barHeight),
            windowHandle.leadingAnchor.constraint(equalTo: tabBar.leadingAnchor),
            windowHandle.topAnchor.constraint(equalTo: tabBar.topAnchor),
            windowHandle.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor),
            windowHandle.widthAnchor.constraint(equalToConstant: Self.controlsWidth),
            barDivider.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor),
            barDivider.leadingAnchor.constraint(equalTo: tabBar.leadingAnchor),
            barDivider.trailingAnchor.constraint(equalTo: tabBar.trailingAnchor),
            barDivider.heightAnchor.constraint(equalToConstant: 1),
            tabScroll.leadingAnchor.constraint(equalTo: windowHandle.trailingAnchor),
            tabScroll.trailingAnchor.constraint(equalTo: plus.leadingAnchor),
            tabScroll.topAnchor.constraint(equalTo: tabBar.topAnchor, constant: Self.dragMargin),
            tabScroll.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor),
            plus.trailingAnchor.constraint(equalTo: rightWindowHandle.leadingAnchor),
            plus.centerYAnchor.constraint(equalTo: tabBar.centerYAnchor),
            plus.widthAnchor.constraint(equalToConstant: 32),
            plus.heightAnchor.constraint(equalToConstant: 28),
            rightWindowHandle.trailingAnchor.constraint(equalTo: tabBar.trailingAnchor),
            rightWindowHandle.topAnchor.constraint(equalTo: tabBar.topAnchor),
            rightWindowHandle.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor),
            rightWindowHandle.widthAnchor.constraint(equalToConstant: Self.rightDragWidth),

            editor.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            editor.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            editor.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            editor.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
        ])
    }

    func beganOpening() {
        openCount += 1
        fileProgress.startAnimation(nil)
    }

    func endedOpening() {
        openCount -= 1
        if openCount == 0 { fileProgress.stopAnimation(nil) }
    }

    func apply(_ theme: EditorTheme, palette: EditorPalette) {
        self.palette = palette
        window?.appearance = theme.appearance
        window?.backgroundColor = palette.chrome
        surface.layer?.backgroundColor = palette.chrome.cgColor
        marker.color = palette.accent
        barDivider.layer?.backgroundColor = palette.divider.cgColor
        plus.contentTintColor = palette.foreground
        refreshTabs()
    }

    func applyLanguage() {
        let title = language.text("newTab")
        plus.image = NSImage(systemSymbolName: "plus", accessibilityDescription: title)
        plus.toolTip = "\(title) (⌘T)"
        plus.setAccessibilityLabel(title)
        let drag = language.text("dragWindow")
        windowHandle.toolTip = drag
        rightWindowHandle.toolTip = drag
        tabs.forEach { $0.applyLanguage(language) }
        reload()
    }

    @objc private func addTab() { appController?.newTab(in: self) }

    func reload() {
        let selection = session.selection
        if session.tabs.map(\.id) != tabs.map(\.document.id) {
            tabs.forEach { $0.removeFromSuperview() }
            tabs = session.tabs.map { DocumentTab(document: $0, controller: self) }
            tabs.forEach { tabList.addSubview($0) }
        }
        if let selection, displayedID != selection.id, let next = appController?.pane(for: selection) {
            removeEditor()
            pane = next
            displayedID = selection.id
            let view = next.scrollView
            view.translatesAutoresizingMaskIntoConstraints = false
            editor.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: editor.topAnchor),
                view.bottomAnchor.constraint(equalTo: editor.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: editor.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: editor.trailingAnchor)
            ])
            window?.makeFirstResponder(next.textView)
        } else if selection == nil {
            removeEditor()
        }

        refreshTabs()
        layoutTabs()
        window?.title = selection?.displayName(in: language) ?? "SimpleTxt"
        window?.representedURL = selection?.fileURL
    }

    func refreshTabs() {
        hideTabTip()
        let selectedID = session.selection?.id
        for (index, tab) in tabs.enumerated() {
            tab.refresh(selected: tab.document.id == selectedID, index: index, palette: palette,
                        saveIssue: appController?.saveIssue(for: tab.document))
        }
    }

    private func layoutTabs() {
        hideTabTip()
        surface.layoutSubtreeIfNeeded()
        let area = tabScroll.contentView.bounds.size
        let width = max(108, area.width / CGFloat(max(1, tabs.count)))
        tabList.setFrameSize(NSSize(width: width * CGFloat(tabs.count), height: area.height))
        for (index, tab) in tabs.enumerated() {
            tab.frame = NSRect(x: width * CGFloat(index), y: 0, width: width, height: area.height)
        }
        let selectedID = session.selection?.id
        if let selected = tabs.first(where: { $0.document.id == selectedID }) {
            _ = tabList.scrollToVisible(selected.frame)
        }
        refreshDrop()
    }

    func removeEditor() {
        pane?.scrollView.removeFromSuperview()
        pane = nil
        displayedID = nil
    }

    // The transparent native title bar can receive events over its underlying controls.
    private func tabControl(at pointInWindow: NSPoint) -> NSView? {
        if plus.bounds.contains(plus.convert(pointInWindow, from: nil)) { return plus }
        let clip = tabScroll.contentView
        let point = clip.convert(pointInWindow, from: nil)
        guard clip.bounds.contains(point) else { return nil }
        let hit = tabList.hitTest(point)
        return (hit is DocumentTab || hit is NSButton) ? hit : nil
    }

    fileprivate func hideTabTip() {
        tipTimer?.invalidate()
        tipTimer = nil
        if tipArea != nil {
            tipPanel.orderOut(nil)
            tipArea = nil
        }
        hoveredTab = nil
    }

    fileprivate func trackTabTip(at point: NSPoint) {
        let tab = tabControl(at: point) as? DocumentTab
        if tab === hoveredTab {
            if tab != nil, tipArea != nil { positionTabTip(at: point) }
            return
        }
        hideTabTip()
        guard let tab, tab.tipText != nil else { return }
        hoveredTab = tab
        tipTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            self?.showTabTip()
        }
    }

    private func showTabTip() {
        tipTimer = nil
        guard let window, window.isKeyWindow, window.attachedSheet == nil,
              let tab = hoveredTab, let text = tab.tipText else { hideTabTip(); return }
        let point = window.mouseLocationOutsideOfEventStream
        guard tabControl(at: point) === tab else { hideTabTip(); return }
        tabTip.stringValue = text
        tabTip.backgroundColor = palette.chrome
        tabTip.textColor = palette.foreground
        tipPanel.appearance = window.appearance
        positionTabTip(at: point)
    }

    private func positionTabTip(at point: NSPoint) {
        guard let window, let cell = tabTip.cell else { return }
        let pointer = window.convertPoint(toScreen: point)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? window.screen else {
            hideTabTip()
            return
        }
        let area = screen.visibleFrame.insetBy(dx: 6, dy: 6)
        if tipArea == area {
            let frame = tabTipFrame(at: pointer, size: tipPanel.frame.size, in: area)
            tipPanel.setFrameOrigin(frame.origin)
            return
        }
        tipArea = area
        // Wrap long names so that even near the middle one side can fit the tip.
        let limit = min(480, floor(area.width / 2) - 12)
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: limit - 8, height: .greatestFiniteMagnitude))
        let padded = NSSize(width: min(limit, ceil(size.width) + 8), height: ceil(size.height) + 4)
        tipPanel.setFrame(tabTipFrame(at: pointer, size: padded, in: area), display: true)
        if !tipPanel.isVisible { tipPanel.orderFront(nil) }
    }

    private func canDragWindow(at pointInWindow: NSPoint) -> Bool {
        let point = tabBar.convert(pointInWindow, from: nil)
        return tabBar.bounds.contains(point) &&
            (point.x < Self.controlsWidth ||
             point.x >= tabBar.bounds.maxX - Self.rightDragWidth ||
             point.y >= tabBar.bounds.maxY - Self.dragMargin)
    }

    func isInTabBar(_ screenPoint: NSPoint) -> Bool {
        guard let window else { return false }
        let point = tabBar.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        return tabBar.bounds.contains(point)
    }

    // Slots are between the original tabs. Removing the dragged tab first
    // shifts later slots one place to the left. Its two neighbours are no-ops.
    func destinationIndex(for id: UUID?, at slot: Int) -> Int? {
        guard let id, let old = session.tabs.firstIndex(where: { $0.id == id }) else { return slot }
        let result = slot > old ? slot - 1 : slot
        return result == old ? nil : result
    }

    func insertionIndex(at point: NSPoint) -> Int {
        guard let window, isInTabBar(point) else { return tabs.count }
        let x = tabList.convert(window.convertPoint(fromScreen: point), from: nil).x
        let visible = tabScroll.documentVisibleRect
        return tabs.firstIndex {
            let frame = $0.frame
            if frame.maxX <= visible.minX { return false }
            return frame.minX >= visible.maxX || x < frame.intersection(visible).midX
        } ?? tabs.count
    }

    func previewDrop(for id: UUID?, at point: NSPoint) {
        hideTabTip()
        let previous = drop
        drop = (id, point, previous?.initialX ?? tabScroll.contentView.bounds.minX, 0)
        // Hovering the body previews an append. Return to the original tabs
        // as soon as the pointer reaches the strip for a precise drop.
        if !isInTabBar(point), let last = tabs.last {
            _ = tabList.scrollToVisible(last.frame)
        } else if let previous, !isInTabBar(previous.point) {
            scrollTabs(to: previous.initialX)
        }
        refreshDrop()
    }

    // The strip can move under a stationary pointer (trackpad or edge scrolling).
    @objc private func refreshDrop() {
        guard let drop, let window else { return }
        let onBar = isInTabBar(drop.point)
        let x = tabList.convert(window.convertPoint(fromScreen: drop.point), from: nil).x
        let visible = tabScroll.documentVisibleRect
        var direction: CGFloat = 0
        if onBar && x < visible.minX + 24 && visible.minX > 0 { direction = -1 }
        if onBar && x > visible.maxX - 24 && visible.maxX < tabList.bounds.maxX { direction = 1 }
        self.drop?.direction = direction
        updateEdgeScroll(direction)

        let slot = insertionIndex(at: drop.point)
        guard destinationIndex(for: drop.id, at: slot) != nil else { marker.isHidden = true; return }
        let boundary = slot < tabs.count ? tabs[slot].frame.minX : tabList.bounds.maxX
        let center = tabList.convert(NSPoint(x: min(visible.maxX, max(visible.minX, boundary)),
                                             y: visible.midY), to: tabBar)
        let frame = NSRect(x: round(center.x) - 4, y: round(center.y) - 15, width: 8, height: 30)
        showMarker(frame, aboveMovingWindow: drop.id == nil)
    }

    private func updateEdgeScroll(_ direction: CGFloat) {
        if direction == 0 {
            edgeScroll?.invalidate()
            edgeScroll = nil
        } else if edgeScroll == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                guard let self, let drop = self.drop else { timer.invalidate(); return }
                self.scrollTabs(to: self.tabScroll.contentView.bounds.minX + drop.direction * 12)
            }
            edgeScroll = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func scrollTabs(to x: CGFloat) {
        let clip = tabScroll.contentView
        let limit = tabList.bounds.width - clip.bounds.width
        clip.scroll(to: NSPoint(x: max(0, min(limit, x)), y: clip.bounds.minY))
        tabScroll.reflectScrolledClipView(clip)
    }

    private func showMarker(_ frame: NSRect, aboveMovingWindow: Bool) {
        marker.isHidden = false
        if aboveMovingWindow, let window {
            // During a whole-window merge the moving window covers the target.
            // Keep just the marker above it, without taking focus or clicks.
            if mergePanel == nil {
                let panel = Self.overlay(marker)
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.hasShadow = false
                mergePanel = panel
            }
            mergePanel?.setFrame(window.convertToScreen(tabBar.convert(frame, to: nil)), display: true)
#if !SIMPLETXT_TESTS
            if mergePanel?.isVisible == false { mergePanel?.orderFront(nil) }
#endif
        } else {
            if marker.superview == nil { tabBar.addSubview(marker) }
            marker.frame = frame
        }
    }

    func clearDrop(restoreScroll: Bool = true) {
        edgeScroll?.invalidate()
        edgeScroll = nil
        let previous = drop
        drop = nil
        // A mouse-up can arrive directly over the strip after a body preview.
        // Remove its temporary scroll before computing the final insertion slot.
        if let previous, restoreScroll || !isInTabBar(previous.point) {
            scrollTabs(to: previous.initialX)
        }
        marker.removeFromSuperview()
        mergePanel?.orderOut(nil)
        mergePanel = nil
    }

    func showDragLabel(_ document: TextDocument, at point: NSPoint) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? window?.screen else { return }
        if dragLabel == nil {
            let label = NSTextField(labelWithString: document.displayName(in: language))
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.lineBreakMode = .byTruncatingMiddle
            label.alignment = .center
            label.textColor = palette.foreground
            label.drawsBackground = true
            label.backgroundColor = palette.chrome
            label.isBordered = true
            let panel = Self.overlay(label)
            panel.appearance = window?.appearance
            panel.setContentSize(NSSize(width: min(220, label.intrinsicContentSize.width + 26), height: 22))
            dragLabel = panel
            tabs.first { $0.document.id == document.id }?.alphaValue = 0.6
        }
        guard let dragLabel else { return }
        let frame = tabTipFrame(at: point, size: dragLabel.frame.size, in: screen.visibleFrame, offset: 42)
        dragLabel.setFrameOrigin(frame.origin)
#if !SIMPLETXT_TESTS
        if !dragLabel.isVisible { dragLabel.orderFront(nil) }
#endif
    }

    func hideDragLabel() {
        guard let dragLabel else { return }
        dragLabel.orderOut(nil)
        self.dragLabel = nil
        tabs.forEach { $0.alphaValue = 1 }
    }

    private func endTracking() {
        hideTabTip()
        (window as? DraggableWindow)?.cancelDrag()
        clearDrop()
    }

    func windowDidResignKey(_ notification: Notification) { endTracking() }
    func windowDidBecomeKey(_ notification: Notification) { appController?.didFocus(self) }
    func windowDidMove(_ notification: Notification) { hideTabTip(); appController?.updateFrame(self) }
    func windowDidResize(_ notification: Notification) {
        layoutTabs()
        appController?.updateFrame(self)
    }
    func windowWillClose(_ notification: Notification) { endTracking(); appController?.didClose(self) }
}

private final class EditorSurface: NSView {
    weak var controller: EditorWindow?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeInKeyWindow], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseExited(with event: NSEvent) { controller?.hideTabTip() }
}

private final class DocumentTab: NSView {
    let document: TextDocument
    private weak var controller: EditorWindow?
    private let label = NSTextField(labelWithString: "")
    private var saveIssue: String?
    private let shortcut = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private var selected = false
    private var palette: EditorPalette

    init(document: TextDocument, controller: EditorWindow) {
        self.document = document
        self.controller = controller
        self.palette = controller.palette
        super.init(frame: .zero)

        label.alignment = .center
        shortcut.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        shortcut.alignment = .right
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        closeButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(close)
        applyLanguage(controller.language)

        for view in [label, shortcut, closeButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 18),
            closeButton.heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 27),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -27),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcut.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            shortcut.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyLanguage(_ language: InterfaceLanguage) {
        let title = language.text("closeTab")
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: title)
        closeButton.toolTip = title
        closeButton.setAccessibilityLabel(title)
    }

    func refresh(selected: Bool, index: Int, palette: EditorPalette, saveIssue: String?) {
        self.selected = selected
        self.palette = palette
        let name = document.displayName(in: controller?.language ?? .english)
        label.stringValue = name
        label.font = .systemFont(ofSize: 12, weight: selected ? .semibold : .regular)
        let normalColor = selected ? palette.foreground : palette.secondaryText
        label.textColor = saveIssue == nil ? normalColor : palette.error
        shortcut.stringValue = index < 9 ? "⌘\(index + 1)" : ""
        shortcut.textColor = selected
            ? palette.accent.blended(withFraction: 0.5, of: palette.foreground) ?? palette.foreground
            : palette.secondaryText
        closeButton.contentTintColor = normalColor
        self.saveIssue = saveIssue
        setAccessibilityLabel(name)
        setAccessibilityHelp(saveIssue)
        setAccessibilitySelected(selected)
        needsDisplay = true
    }

    var tipText: String? {
        guard label.intrinsicContentSize.width > label.bounds.width else { return saveIssue }
        let name = label.stringValue
        return saveIssue.map { name + "\n" + $0 } ?? name
    }

    override func draw(_ dirtyRect: NSRect) {
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        (selected ? palette.background : palette.chrome).setFill()
        bounds.fill()
        palette.divider.setFill()
        NSRect(x: bounds.maxX - pixel, y: 0, width: pixel, height: bounds.height).fill()
        if selected {
            NSRect(x: 0, y: 0, width: pixel, height: bounds.height).fill()
        } else {
            NSRect(x: 0, y: 0, width: bounds.width, height: pixel).fill()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === label || hit === shortcut ? self : hit
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        controller?.appController?.tabMenu(for: document.id)
    }

    override func mouseDown(with event: NSEvent) { activate() }

    override func accessibilityPerformPress() -> Bool {
        activate()
        return true
    }

    @objc private func close() {
        guard let controller else { return }
        controller.appController?.closeTab(document, in: controller)
    }

    private func activate() {
        guard let controller else { return }
        controller.appController?.select(document, in: controller)
    }
}
