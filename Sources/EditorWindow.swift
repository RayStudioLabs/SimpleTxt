import AppKit

private let tabType = NSPasteboard.PasteboardType("local.simpletxt.editor.tab")

final class EditorPane: NSObject, NSTextViewDelegate {
    let scrollView = NSScrollView()
    let textView = NSTextView(frame: .zero)
    private let documentUndoManager = UndoManager()
    private let onChange: (String) -> Void

    init(text: String, onChange: @escaping (String) -> Void) {
        self.onChange = onChange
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
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        textView.string = text
        textView.delegate = self
    }

    func applyLanguage(_ language: InterfaceLanguage) {
        textView.setAccessibilityLabel(language.text("documentBody"))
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

    func textDidChange(_ notification: Notification) { onChange(textView.string) }
    func undoManager(for view: NSTextView) -> UndoManager? { documentUndoManager }

    func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        let changeOrientation = #selector(NSTextView.changeLayoutOrientation(_:))
        for item in menu.items where item.submenu?.items.contains(where: { $0.action == changeOrientation }) == true {
            menu.removeItem(item)
        }
        return menu
    }
}

private final class DraggableWindow: NSWindow {
    var onTitleDrag: ((NSPoint?, Bool) -> Void)?
    var canDragAt: ((NSPoint) -> Bool)?
    var tabControlAt: ((NSPoint) -> NSView?)?
    var selectTabAt: ((Int) -> Bool)?
    private var drag: (location: NSPoint, origin: NSPoint)?
    private weak var pressedTab: DocumentTab?
    private var didDrag = false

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
            pressedTab = nil
            let point = event.locationInWindow
            if let control = tabControlAt?(point) {
                makeKeyAndOrderFront(nil)
                pressedTab = control as? DocumentTab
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
            drag = (convertPoint(toScreen: event.locationInWindow), frame.origin)
            didDrag = false
        case .leftMouseDragged:
            if let pressedTab {
                pressedTab.mouseDragged(with: event)
                return
            }
            guard let drag else { return super.sendEvent(event) }
            let location = convertPoint(toScreen: event.locationInWindow)
            let dx = location.x - drag.location.x
            let dy = location.y - drag.location.y
            guard didDrag || hypot(dx, dy) >= 5 else { return }
            didDrag = true
            setFrameOrigin(NSPoint(x: drag.origin.x + dx, y: drag.origin.y + dy))
            onTitleDrag?(location, false)
        case .leftMouseUp:
            if let tab = pressedTab {
                pressedTab = nil
                tab.mouseUp(with: event)
                return
            }
            guard drag != nil else { return super.sendEvent(event) }
            drag = nil
            if didDrag { onTitleDrag?(convertPoint(toScreen: event.locationInWindow), true) }
        case .keyDown where event.keyCode == 53 && drag != nil:
            if let drag { setFrameOrigin(drag.origin) }
            drag = nil
            onTitleDrag?(nil, true)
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

// AppKit screen coordinates increase upward. Flip each axis independently.
private func tabTipFrame(at pointer: NSPoint, size: NSSize, in area: NSRect) -> NSRect {
    let width = min(size.width, area.width)
    let height = min(size.height, area.height)
    let right = pointer.x + 12
    let below = pointer.y - 18 - height
    let x = right + width <= area.maxX ? right : pointer.x - 12 - width
    let y = below >= area.minY ? below : pointer.y + 12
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
    private let barDivider = NSView()
    private let plus = NSButton()
    private let windowHandle = NSView()
    private let rightWindowHandle = NSView()
    private(set) var palette: EditorPalette
    private let editor = NSView()
    private var tabs: [DocumentTab] = []
    private weak var hoveredTab: DocumentTab?
    private var tipTimer: Timer?
    private let tabTip = NSTextField(wrappingLabelWithString: "")
    private var tipArea: NSRect?
    private lazy var tipPanel: NSPanel = {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.ignoresMouseEvents = true
        panel.isExcludedFromWindowsMenu = true
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
        panel.level = .popUpMenu
        panel.hasShadow = true
        panel.contentView = tabTip
        return panel
    }()
    private var pane: EditorPane?
    private var displayedID: UUID?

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
        window.onTitleDrag = { [weak self] point, ended in
            guard let self else { return }
            self.appController?.dragWindow(self, to: point, ended: ended)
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

    func apply(_ theme: EditorTheme, palette: EditorPalette) {
        self.palette = palette
        window?.appearance = theme.appearance
        window?.backgroundColor = palette.chrome
        surface.layer?.backgroundColor = palette.chrome.cgColor
        tabBar.layer?.borderColor = palette.accent.cgColor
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

    func insertionIndex(at pointInWindow: NSPoint) -> Int {
        let clip = tabScroll.contentView
        guard clip.bounds.contains(clip.convert(pointInWindow, from: nil)) else { return tabs.count }
        let point = tabList.convert(pointInWindow, from: nil)
        return tabs.firstIndex { point.x < $0.frame.midX } ?? tabs.count
    }

    func highlightDrop(_ active: Bool) { tabBar.layer?.borderWidth = active ? 2 : 0 }

    func windowDidResignKey(_ notification: Notification) { hideTabTip() }
    func windowDidBecomeKey(_ notification: Notification) { appController?.didFocus(self) }
    func windowDidMove(_ notification: Notification) { hideTabTip(); appController?.updateFrame(self) }
    func windowDidResize(_ notification: Notification) {
        layoutTabs()
        appController?.updateFrame(self)
    }
    func windowWillClose(_ notification: Notification) { hideTabTip(); appController?.didClose(self) }
}

private final class EditorSurface: NSView {
    weak var controller: EditorWindow?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        registerForDraggedTypes([tabType])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeInKeyWindow], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseExited(with event: NSEvent) { controller?.hideTabTip() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard id(from: sender) != nil, window?.attachedSheet == nil else { return [] }
        controller?.highlightDrop(true)
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { controller?.highlightDrop(false) }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        id(from: sender) != nil && window?.attachedSheet == nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        controller?.highlightDrop(false)
        guard let controller, let id = id(from: sender) else { return false }
        let index = controller.insertionIndex(at: sender.draggingLocation)
        return controller.appController?.moveTab(id, to: controller, at: index) == true
    }

    private func id(from sender: NSDraggingInfo) -> UUID? {
        guard sender.draggingSource is DocumentTab,
              let value = sender.draggingPasteboard.string(forType: tabType) else { return nil }
        return UUID(uuidString: value)
    }
}

private final class DocumentTab: NSView, NSDraggingSource {
    let document: TextDocument
    private weak var controller: EditorWindow?
    private let label = NSTextField(labelWithString: "")
    private var saveIssue: String?
    private let shortcut = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private var selected = false
    private var mouseStart: NSPoint?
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

    override func mouseDown(with event: NSEvent) {
        mouseStart = event.locationInWindow
        activate()
    }

    override func mouseUp(with event: NSEvent) { mouseStart = nil }

    override func accessibilityPerformPress() -> Bool {
        activate()
        return true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseStart,
              hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 5
        else { return }
        mouseStart = nil

        let item = NSPasteboardItem()
        item.setString(document.id.uuidString, forType: tabType)
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        let size = NSSize(width: min(bounds.width, 220), height: bounds.height)
        let image = NSImage(size: size, flipped: false) { [name = label.stringValue, palette] rect in
            palette.background.setFill()
            rect.fill()
            palette.divider.setStroke()
            NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            paragraph.alignment = .center
            (name as NSString).draw(in: rect.insetBy(dx: 12, dy: 8), withAttributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: palette.foreground, .paragraphStyle: paragraph
            ])
            return true
        }
        let pointer = convert(event.locationInWindow, from: nil)
        let origin = max(0, min(pointer.x - size.width / 2, bounds.width - size.width))
        draggingItem.setDraggingFrame(NSRect(origin: NSPoint(x: origin, y: 0), size: size), contents: image)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
            .animatesToStartingPositionsOnCancelOrFail = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard operation.isEmpty, NSEvent.pressedMouseButtons & 1 == 0 else { return }
        controller?.appController?.finishTabDrag(document.id, at: NSEvent.mouseLocation)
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
