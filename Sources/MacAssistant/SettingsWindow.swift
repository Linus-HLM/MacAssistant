import AppKit
import UniformTypeIdentifiers
import ApplicationServices
import Carbon.HIToolbox

@MainActor
private final class ShortcutButton: NSButton {
    private(set) var isRecording = false { didSet { onRecording?(isRecording) } }
    var onRecording: ((Bool) -> Void)?
    var display: String { didSet { updateTitle() } }
    var onShortcut: ((Shortcut) -> Void)?
    var onClear: (() -> Void)?
    var onNotice: ((String) -> Void)?

    init(display: String) {
        self.display = display
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        action = #selector(record)
        updateTitle()
    }

    required init?(coder: NSCoder) { fatalError("Use init(display:)") }

    override var acceptsFirstResponder: Bool { true }

    @objc private func record() {
        guard window?.makeFirstResponder(self) == true else { return }
        isRecording = true
        updateTitle()
        onNotice?("Press a new shortcut. Press Esc to cancel.")
    }

    override func resignFirstResponder() -> Bool {
        if isRecording {
            stopRecording()
            onNotice?("")
        }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        guard !event.isARepeat else { return }
        if Int(event.keyCode) == kVK_Escape {
            stopRecording()
            onNotice?("")
            return
        }
        if let onClear, [kVK_Delete, kVK_ForwardDelete].contains(Int(event.keyCode)) {
            stopRecording()
            onClear()
            return
        }
        guard let replacement = Shortcut(event: event) else {
            onNotice?("Use Control, Option, or Command with a letter, number, arrow, Return, or Space.")
            return
        }
        onShortcut?(replacement)
        stopRecording()
    }

    private func stopRecording() {
        isRecording = false
        updateTitle()
    }

    private func updateTitle() { title = isRecording ? "Press Shortcut…" : display }
}

@MainActor
final class SettingsWindow: NSWindowController, NSWindowDelegate, NSComboBoxDelegate {
    private let store: PreferenceStore
    private let model: any ModelServing
    private let hotKeys: HotKeys
    private let demo: Bool
    private lazy var actionRows = column([])
    private let address = NSTextField(string: "")
    private let modelName = NSTextField(string: "")
    private let modelThinking = NSSwitch()
    private let modelStatus = NSTextField(wrappingLabelWithString: "")
    private let resultWidth = NSTextField(string: "")
    private let resultHeight = NSTextField(string: "")
    private let glassValue = NSTextField(labelWithString: "")
    private let resultStatus = NSTextField(wrappingLabelWithString: "")
    private lazy var glassSlider = NSSlider(
        value: 100, minValue: 0, maxValue: 100, target: self, action: #selector(glassChanged)
    )
    private var testTask: Task<Void, Never>?
    private var shortcutRecorder: ShortcutButton?
    private var shortcutMonitor: Any?
    private let shortcutNotice = NSTextField(wrappingLabelWithString: "")
    private let shortcutRepeat = NSSwitch()
    private var layoutRecorders: [WindowLayout: ShortcutButton] = [:]
    private let layoutNotice = NSTextField(wrappingLabelWithString: "")
    private let layoutSwitch = NSSwitch()
    private let screenshotRecorder = ShortcutButton(display: "")
    private let ocrRecorder = ShortcutButton(display: "")
    private let ocrNotice = NSTextField(wrappingLabelWithString: "")
    private let ocrModelName = NSComboBox()
    private let ocrModelStatus = NSTextField(wrappingLabelWithString: "")
    private var ocrModelsTask: Task<Void, Never>?
    private let screenshotNotice = NSTextField(wrappingLabelWithString: "")
    private let accessNotice = NSTextField(wrappingLabelWithString: "")

    private let historyNotice = NSTextField(wrappingLabelWithString: "")
    private let excludedApps = NSPopUpButton()
    private var historyRecorders: [HistorySettings.Command: ShortcutButton] = [:]
    var onHistoryChanged: ((HistorySettings) -> Void)?
    var didClose: (() -> Void)?

    init(store: PreferenceStore, model: any ModelServing, hotKeys: HotKeys, demo: Bool) {
        self.store = store
        self.model = model
        self.hotKeys = hotKeys
        self.demo = demo
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 960, height: min(820, (NSScreen.main?.visibleFrame.height ?? 800) - 48)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.title = "Mac Assistant Settings"
        window.collectionBehavior = [.managed, .primary]
        super.init(window: window)
        window.delegate = self
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.contentMinSize = NSSize(width: 760, height: 480)
        let settings = makeSettings()
        settings.frame = window.contentView?.bounds ?? .zero
        window.contentView = settings
        window.initialFirstResponder = navigation.arrangedSubviews.first
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, let recorder = self.window?.firstResponder as? ShortcutButton,
                  recorder.isRecording else { return event }
            recorder.keyDown(with: event)
            return nil
        }
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("Use init(store:model:hotKeys:demo:)") }

    func windowDidBecomeKey(_ notification: Notification) {
        accessNotice.isHidden = AXIsProcessTrusted()
    }

    func windowDidResignKey(_ notification: Notification) {
        if window?.firstResponder is ShortcutButton { window?.makeFirstResponder(nil) }
    }

    func windowWillClose(_ notification: Notification) {
        hotKeys.recordingShortcut = false
        testTask?.cancel()
        ocrModelsTask?.cancel()
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        shortcutMonitor = nil
        didClose?()
    }

    func controlTextDidChange(_ notification: Notification) {
        let field = notification.object as? NSTextField
        if field === resultWidth || field === resultHeight {
            resultStatus.stringValue = ""
        } else if field === ocrModelName {
            ocrModelStatus.stringValue = "Click Save to use this model."
        } else {
            modelSettingsChanged()
        }
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        ocrModelStatus.stringValue = "Click Save to use this model."
    }

    @objc private func modelSettingsChanged() {
        testTask?.cancel()
        modelStatus.stringValue = "Click Save to use these model settings."
    }

    private final class SettingsDocument: NSView {
        override var isFlipped: Bool { true }
    }

    private final class SettingsBackground: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.textBackgroundColor.setFill()
            dirtyRect.fill()
        }
    }

    private final class NavigationButton: NSButton {
        override func draw(_ dirtyRect: NSRect) {
            if state == .on || isHighlighted {
                NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.11 : 0.06).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
            }
            cell?.drawInterior(withFrame: bounds.insetBy(dx: 10, dy: 0), in: self)
        }
    }

    private let pages = NSTabView()
    private lazy var navigation = column([])

    @objc private func selectPage(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        window?.makeFirstResponder(nil)
        pages.selectTabViewItem(withIdentifier: name)
        ocrModelsTask?.cancel()
        if name == "Text OCR" { loadOCRModels() }
        for case let item as NSButton in navigation.arrangedSubviews {
            item.state = item === sender ? .on : .off
            item.needsDisplay = true
        }
    }

    private func makeSettings() -> NSView {
        let root = SettingsBackground()
        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        let title = NSTextField(labelWithString: "Settings")
        title.font = .systemFont(ofSize: 16, weight: .medium)
        pages.tabViewType = .noTabsNoBorder
        pages.drawsBackground = false
        navigation.spacing = 4

        func addPage(_ name: String, symbol: String, content: NSView) {
            let page = NSTabViewItem(identifier: name)
            page.label = name
            page.view = content
            pages.addTabViewItem(page)
            let button = NavigationButton(title: name, target: self, action: #selector(selectPage(_:)))
            button.setButtonType(.toggle)
            button.bezelStyle = .regularSquare
            button.isBordered = false
            button.alignment = .left
            button.font = .systemFont(ofSize: 14, weight: .regular)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.attributedTitle = NSAttributedString(string: "  " + name, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
            button.identifier = NSUserInterfaceItemIdentifier(name)
            button.setAccessibilityLabel(name)
            button.contentTintColor = .labelColor
            button.image = button.image?.withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
            button.state = pages.numberOfTabViewItems == 1 ? .on : .off
            navigation.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: navigation.widthAnchor).isActive = true
            button.heightAnchor.constraint(equalToConstant: 34).isActive = true
        }
        addPage("AI", symbol: "sparkles", content: makeAIPage())
        addPage("Window Management", symbol: "rectangle.split.2x1", content: makeWindowPage())
        addPage("Screenshot", symbol: "camera.viewfinder", content: makeScreenshotPage())
        addPage("Text OCR", symbol: "text.viewfinder", content: makeOCRPage())
        addPage("Clipboard History", symbol: "list.clipboard", content: makeHistoryPage())
        let divider = NSBox()
        divider.boxType = .separator
        for view in [sidebar, divider, pages] as [NSView] {
            root.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        for view in [title, navigation] as [NSView] {
            sidebar.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 228),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            title.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 20),
            title.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 42),
            navigation.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 18),
            navigation.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            navigation.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.topAnchor.constraint(equalTo: root.topAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            pages.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            pages.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pages.topAnchor.constraint(equalTo: root.topAnchor, constant: 30),
            pages.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        return root
    }

    private func makeAIPage() -> NSView {
        let add = ActionButton("Add Action…") { [weak self] in self?.showActionEditor(nil) }
        refreshActions()
        let sections = [
            section("Actions", actionRows, accessory: add),
            section("Local Model", makeModelTab()),
            section("Result Window", makeResultWindowTab()),
            section("Shortcuts", makeShortcutTab()),
        ]
        return settingsPage("AI", "Manage your toolbox, local model and chat preferences.", sections)
    }

    private func settingsPage(_ title: String, _ description: String, _ sections: [NSView]) -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let document = SettingsDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 23, weight: .medium)
        let intro = column([heading, hint(description)])
        intro.spacing = 6
        let stack = column([intro] + sections)
        stack.spacing = 32
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let clip = scroll.contentView
        let preferredWidth = stack.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -88)
        preferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            stack.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 660),
            preferredWidth,
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -32),
        ] + sections.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
        return scroll
    }

    private func hint(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.textColor = NSColor.labelColor.withAlphaComponent(0.60)
        return label
    }

    private final class Separator: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.labelColor.withAlphaComponent(0.09).setFill()
            bounds.fill()
        }
    }

    private func line() -> NSView {
        let rule = Separator()
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return rule
    }

    private func fullWidth(_ views: [NSView]) -> NSStackView {
        let stack = column(views)
        stack.spacing = 0
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    private func section(_ title: String, _ body: NSView, accessory: NSView? = nil) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        let header = row([label, NSView()] + (accessory.map { [$0] } ?? []))
        header.heightAnchor.constraint(equalToConstant: 38).isActive = true
        return fullWidth([header, line(), body])
    }

    private func setting(_ title: String, _ detail: String, _ control: NSView) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 14)
        let text = column([label, hint(detail)])
        text.spacing = 3
        let item = row([text, NSView(), control])
        item.heightAnchor.constraint(equalToConstant: 62).isActive = true
        return item
    }

    private func footer(_ status: NSTextField, _ controls: [NSView]) -> NSView {
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let item = row([status, NSView()] + controls)
        item.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return item
    }

    private func refreshActions() {
        for view in actionRows.arrangedSubviews { view.removeFromSuperview() }
        actionRows.spacing = 0
        let actions = store.value.actions
        for (index, action) in actions.enumerated() {
            func icon(_ symbol: String, _ title: String, _ block: @escaping () -> Void) -> NSButton {
                let button = ActionButton(symbol: symbol, label: title, pointSize: 13, action: block)
                button.isBordered = false
                button.setAccessibilityLabel(title + " " + action.name)
                return button
            }
            let edit = icon("pencil", "Edit") { [weak self] in self?.showActionEditor(action) }
            let more = NSButton(image: NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "More")!,
                                target: self, action: #selector(showActionMenu(_:)))
            more.isBordered = false
            more.contentTintColor = .secondaryLabelColor
            more.tag = index
            more.toolTip = "More options for " + action.name
            more.setAccessibilityLabel("More options for " + action.name)
            more.widthAnchor.constraint(equalToConstant: 30).isActive = true
            more.heightAnchor.constraint(equalToConstant: 30).isActive = true
            let name = NSTextField(labelWithString: action.name)
            name.font = .systemFont(ofSize: 14)
            name.lineBreakMode = .byTruncatingTail
            name.toolTip = action.name
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let item = row([name, NSView(), edit, more])
            item.spacing = 4
            item.heightAnchor.constraint(equalToConstant: 43).isActive = true
            let group = fullWidth(index == 0 ? [item] : [line(), item])
            actionRows.addArrangedSubview(group)
            group.widthAnchor.constraint(equalTo: actionRows.widthAnchor).isActive = true
        }
        if actions.isEmpty { actionRows.addArrangedSubview(hint("Add an action to customize the toolbox.")) }
    }

    private func makeModelTab() -> NSView {
        address.stringValue = store.value.model.baseAddress
        modelName.placeholderString = "Detect automatically"
        modelName.stringValue = store.value.model.identifier
        modelThinking.state = store.value.model.thinkingEnabled ? .on : .off
        address.setAccessibilityLabel("Local API Address")
        modelName.setAccessibilityLabel("Model Name")
        for field in [address, modelName] {
            field.delegate = self
            field.bezelStyle = .roundedBezel
            field.widthAnchor.constraint(equalToConstant: 258).isActive = true
        }
        modelThinking.target = self
        modelThinking.action = #selector(modelSettingsChanged)
        modelThinking.setAccessibilityLabel("Model thinking")
        let save = ActionButton("Save") { [weak self] in self?.saveModel() }
        let test = ActionButton("Test Connection") { [weak self] in self?.testModel() }
        modelStatus.preferredMaxLayoutWidth = 245
        modelStatus.textColor = .secondaryLabelColor
        modelStatus.stringValue = demo ? "Demo mode is active." : "Using \(store.value.model.displayName)."
        return fullWidth([
            setting("Local API Address", "Your llama.cpp server endpoint", address), line(),
            setting("Model Name", "Leave blank for a single model", modelName), line(),
            setting("Model Thinking", "Allow supported models to reason", modelThinking), line(),
            footer(modelStatus, [test, save])
        ])
    }

    private func makeResultWindowTab() -> NSView {
        let saved = store.value.resultWindow ?? ResultWindowSettings()
        resultWidth.stringValue = String(max(saved.width, ResultWindowSettings.minimumWidth))
        resultHeight.stringValue = String(max(saved.height, ResultWindowSettings.minimumHeight))
        resultWidth.setAccessibilityLabel("Default width in points")
        resultHeight.setAccessibilityLabel("Default height in points")
        for field in [resultWidth, resultHeight] {
            field.delegate = self
            field.alignment = .right
            field.widthAnchor.constraint(equalToConstant: 76).isActive = true
        }

        glassSlider.doubleValue = Double(saved.glassFraction * 100)
        glassSlider.isContinuous = true
        glassSlider.widthAnchor.constraint(equalToConstant: 180).isActive = true
        glassSlider.setAccessibilityLabel("Frosted glass strength")
        glassSlider.toolTip = "0% is solid. 100% uses the full frosted material."
        glassValue.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        glassValue.alignment = .right
        glassValue.widthAnchor.constraint(equalToConstant: 40).isActive = true
        glassChanged()

        let dimensions = row([resultWidth, NSTextField(labelWithString: "×"), resultHeight,
                              NSTextField(labelWithString: "pt")])
        resultStatus.preferredMaxLayoutWidth = 340
        let save = ActionButton("Save") { [weak self] in self?.saveResultWindow() }
        return fullWidth([
            setting("Default Size", "Width and height in points", dimensions), line(),
            setting("Frosted Glass", "Adjust the background blur", row([glassSlider, glassValue])), line(),
            footer(resultStatus, [save])
        ])
    }

    @objc private func glassChanged() {
        glassValue.stringValue = "\(Int(glassSlider.doubleValue.rounded()))%"
        resultStatus.stringValue = ""
    }

    private func saveResultWindow() {
        window?.makeFirstResponder(nil)
        let minWidth = ResultWindowSettings.minimumWidth
        let minHeight = ResultWindowSettings.minimumHeight
        guard let width = Int(resultWidth.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              let height = Int(resultHeight.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              width >= minWidth, height >= minHeight else {
            resultStatus.stringValue = "Enter a width of at least \(minWidth) pt and a height of at least \(minHeight) pt."
            return
        }
        let settings = ResultWindowSettings(width: width, height: height, glassPercent: Int(glassSlider.doubleValue.rounded()))
        store.update { $0.resultWindow = settings }
        resultStatus.stringValue = "Saved for new result windows."
    }

    private func makeShortcutTab() -> NSView {
        shortcutNotice.textColor = .secondaryLabelColor
        shortcutNotice.preferredMaxLayoutWidth = 310
        let initial = store.value.toolboxShortcut ?? ToolboxShortcut()
        let recorder = ShortcutButton(display: initial.display)
        recorder.onRecording = { [weak self] in self?.hotKeys.recordingShortcut = $0 }
        recorder.setAccessibilityLabel("Open Toolbox or Chat shortcut")
        shortcutRepeat.state = initial.needsSecondPress ? .on : .off
        shortcutRepeat.isEnabled = !initial.chord.isCopy
        shortcutRepeat.toolTip = "Command-C uses two presses so regular Copy stays available."
        shortcutRecorder = recorder
        recorder.onNotice = { [weak self] in self?.shortcutNotice.stringValue = $0 }
        recorder.onShortcut = { [weak self] chord in
            guard let self else { return }
            self.saveShortcut(ToolboxShortcut(chord: chord, doublePress: self.shortcutRepeat.state == .on))
        }
        let reset = ActionButton("Restore Default") { [weak self] in self?.saveShortcut(ToolboxShortcut()) }
        shortcutRepeat.target = self
        shortcutRepeat.action = #selector(shortcutRepetitionChanged(_:))
        shortcutRepeat.setAccessibilityLabel("Press twice")
        return fullWidth([
            setting("Open Toolbox or Chat", "Click the shortcut to change it", recorder), line(),
            setting("Press Twice", "Required for ⌘C to preserve Copy", shortcutRepeat), line(),
            footer(shortcutNotice, [reset])
        ])
    }

    @objc private func shortcutRepetitionChanged(_ sender: NSSwitch) {
        let chord = store.value.toolboxShortcut?.chord ?? .copy
        saveShortcut(ToolboxShortcut(chord: chord, doublePress: sender.state == .on))
    }

    private func saveShortcut(_ shortcut: ToolboxShortcut) {
        if shortcut.chord == store.value.effectiveOCRShortcut {
            shortcutNotice.stringValue = "Already used by Text OCR."
            return
        }
        if let conflict = store.value.historyCommand(for: shortcut.chord) {
            shortcutNotice.stringValue = "Already used by " + conflict.rawValue + "."
            return
        }
        if shortcut.chord == store.value.effectiveScreenshotShortcut {
            shortcutNotice.stringValue = "Already used by Screenshot."
            return
        }
        let layouts = store.value.effectiveWindowShortcuts
        if let layout = layouts.layout(keyCode: shortcut.chord.keyCode, modifiers: shortcut.chord.modifiers) {
            shortcutNotice.stringValue = "Already used by " + layout.title + " in Window Management."
            return
        }
        store.update {
            $0.toolboxShortcut = shortcut
            $0.windowShortcuts = layouts
        }
        hotKeys.configure(store.value)
        refreshScreenshotShortcut()
        shortcutRecorder?.display = shortcut.display
        shortcutRepeat.state = shortcut.needsSecondPress ? .on : .off
        shortcutRepeat.isEnabled = !shortcut.chord.isCopy
        shortcutNotice.stringValue = "Shortcut saved."
    }

    private func makeScreenshotPage() -> NSView {
        refreshScreenshotShortcut()
        screenshotRecorder.setAccessibilityLabel("Take Screenshot shortcut")
        screenshotRecorder.onRecording = { [weak self] in self?.hotKeys.recordingShortcut = $0 }
        screenshotRecorder.onNotice = { [weak self] in self?.screenshotNotice.stringValue = $0 }
        screenshotRecorder.onShortcut = { [weak self] in self?.saveScreenshotShortcut($0) }
        screenshotNotice.preferredMaxLayoutWidth = 280
        let reset = ActionButton("Restore Default") { [weak self] in self?.saveScreenshotShortcut(.screenshot) }
        let shortcut = fullWidth([
            setting("Take Screenshot", "Click a window or drag to select an area", screenshotRecorder), line(),
            footer(screenshotNotice, [reset])
        ])
        func command(_ title: String, _ detail: String, _ key: String) -> NSView {
            let label = NSTextField(labelWithString: key)
            label.font = .systemFont(ofSize: 14, weight: .medium)
            return setting(title, detail, label)
        }
        let preview = fullWidth([
            command("Copy", "Copy the image with your annotations", "Return"), line(),
            command("Pin", "Drag to move, or drag an edge to resize", "T"), line(),
            command("Undo", "Remove the last annotation", "⌘Z"), line(),
            command("Cancel", "Close without copying", "Esc"), line(),
            command("Long Screenshot", "Scroll down, then click Done to copy and close", "Scroll")
        ])
        let info = NSTextField(wrappingLabelWithString: "Allow Screen Recording when prompted. Global shortcuts also need Accessibility. Uncopied screenshots stay in memory. Clipboard History can save copied screenshots.")
        info.textColor = .secondaryLabelColor
        return settingsPage("Screenshot", "Select, annotate, and share a region of your screen.", [
            section("Shortcut", shortcut), section("Preview", preview), section("Permissions", info)
        ])
    }

    private func refreshScreenshotShortcut() {
        screenshotRecorder.display = store.value.effectiveScreenshotShortcut?.display ?? "Set Shortcut…"
    }

    private func saveScreenshotShortcut(_ key: Shortcut) {
        let settings = store.value
        if key == settings.effectiveOCRShortcut {
            screenshotNotice.stringValue = "Already used by Text OCR."
            return
        }
        if let conflict = store.value.historyCommand(for: key) {
            screenshotNotice.stringValue = "Already used by " + conflict.rawValue + "."
            return
        }
        if key.isCopy || key == .copy || key == settings.toolboxShortcut?.chord {
            screenshotNotice.stringValue = "Already used by Copy or AI."
            return
        }
        if let layout = settings.effectiveWindowShortcuts.layout(keyCode: key.keyCode, modifiers: key.modifiers) {
            screenshotNotice.stringValue = "Already used by " + layout.title + "."
            return
        }
        store.update { $0.screenshotShortcut = key }
        hotKeys.configure(store.value)
        refreshScreenshotShortcut()
        screenshotNotice.stringValue = "Shortcut saved."
    }

    private func makeWindowPage() -> NSView {
        let shortcuts = store.value.effectiveWindowShortcuts
        layoutSwitch.state = shortcuts.enabled ? .on : .off
        layoutSwitch.setAccessibilityLabel("Enable window shortcuts")
        layoutSwitch.target = self
        layoutSwitch.action = #selector(toggleWindowShortcuts)
        var rows: [NSView] = []
        for layout in WindowLayout.allCases {
            let recorder = ShortcutButton(display: shortcuts[layout]?.display ?? "Set Shortcut…")
            recorder.onRecording = { [weak self] in self?.hotKeys.recordingShortcut = $0 }
            recorder.widthAnchor.constraint(equalToConstant: 142).isActive = true
            recorder.setAccessibilityLabel(layout.title + " shortcut")
            recorder.onNotice = { [weak self] in self?.layoutNotice.stringValue = $0 }
            recorder.onShortcut = { [weak self] in self?.assign($0, to: layout) }
            recorder.onClear = { [weak self] in self?.assign(nil, to: layout) }
            layoutRecorders[layout] = recorder

            let detail: String
            switch layout {
            case .leftHalf: detail = "Fill the left half of the desktop"
            case .rightHalf: detail = "Fill the right half of the desktop"
            case .center: detail = "Use 75% width and full height"
            case .maximize: detail = "Fill the desktop in the current Space"
            case .fullScreen: detail = "Enter or exit macOS full screen"
            }
            let preview = layoutPreview(layout)
            let item = row([preview, setting(layout.title, detail, recorder)])
            item.spacing = 14
            rows += [item, line()]
        }
        let reset = ActionButton("Restore Defaults") { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(nil)
            var defaults = WindowShortcuts(reserving: self.store.value.toolboxShortcut?.chord ?? .copy)
            if let key = self.store.value.effectiveScreenshotShortcut,
               let conflict = defaults.layout(keyCode: key.keyCode, modifiers: key.modifiers) {
                defaults[conflict] = nil
            }
            for layout in WindowLayout.allCases {
                if let key = defaults[layout],
                   self.store.value.historyCommand(for: key) != nil || key == self.store.value.effectiveOCRShortcut {
                    defaults[layout] = nil
                }
            }
            defaults.enabled = self.layoutSwitch.state == .on
            let skipped = WindowLayout.allCases.first { defaults[$0] == nil }
            self.saveWindowShortcuts(defaults, notice: skipped.map {
                $0.title + " left unassigned. Its default is in use."
            } ?? "Default shortcuts restored.")
        }
        layoutNotice.preferredMaxLayoutWidth = 280
        rows.append(footer(layoutNotice, [reset]))
        accessNotice.stringValue = "To use global shortcuts, choose Enable Accessibility from the Mac Assistant menu."
        accessNotice.textColor = .secondaryLabelColor
        accessNotice.font = .systemFont(ofSize: 13)
        accessNotice.isHidden = AXIsProcessTrusted()
        let instructions = row([hint("Click a shortcut to change it. Press Delete to clear it or Esc to cancel."), NSView()])
        instructions.heightAnchor.constraint(equalToConstant: 40).isActive = true
        let body = fullWidth([instructions, accessNotice] + rows)
        return settingsPage("Window Management", "Move and resize the active window on its current display.", [
            section("Window Shortcuts", body, accessory: layoutSwitch)
        ])
    }

    private func layoutPreview(_ layout: WindowLayout) -> NSView {
        let view = NSImageView()
        view.widthAnchor.constraint(equalToConstant: 38).isActive = true
        if layout == .fullScreen {
            view.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 21, weight: .medium))
            view.contentTintColor = .controlAccentColor
        } else {
            view.image = NSImage(size: NSSize(width: 38, height: 26), flipped: false) { rect in
                NSColor.secondaryLabelColor.setStroke()
                NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4).stroke()
                guard let tile = layout.frame(in: rect.insetBy(dx: 3, dy: 3)) else { return false }
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: tile, xRadius: 2, yRadius: 2).fill()
                return true
            }
        }
        return view
    }

    @objc private func toggleWindowShortcuts() {
        window?.makeFirstResponder(nil)
        var shortcuts = store.value.effectiveWindowShortcuts
        shortcuts.enabled = layoutSwitch.state == .on
        saveWindowShortcuts(shortcuts, notice: shortcuts.enabled ? "Window shortcuts enabled." : "Window shortcuts disabled.")
    }

    private func assign(_ chord: Shortcut?, to layout: WindowLayout) {
        var shortcuts = store.value.effectiveWindowShortcuts
        if let chord {
            if chord == store.value.effectiveOCRShortcut {
                layoutNotice.stringValue = "Already used by Text OCR."
                return
            }
            if chord.isCopy || chord == .copy {
                layoutNotice.stringValue = "⌘C is reserved for Copy."
                return
            }
            if let conflict = store.value.historyCommand(for: chord) {
                layoutNotice.stringValue = "Already used by " + conflict.rawValue + "."
                return
            }
            if chord == store.value.effectiveScreenshotShortcut {
                layoutNotice.stringValue = "Already used by Screenshot."
                return
            }
            if chord == store.value.toolboxShortcut?.chord {
                layoutNotice.stringValue = "Already used by Open Toolbox or Chat in AI."
                return
            }
            if let other = shortcuts.layout(keyCode: chord.keyCode, modifiers: chord.modifiers), other != layout {
                layoutNotice.stringValue = "Already used by " + other.title + "."
                return
            }
        }
        shortcuts[layout] = chord
        saveWindowShortcuts(shortcuts, notice: layout.title + (chord == nil ? " shortcut cleared." : " shortcut saved."))
    }

    private func saveWindowShortcuts(_ shortcuts: WindowShortcuts, notice: String) {
        store.update { $0.windowShortcuts = shortcuts }
        hotKeys.configure(store.value)
        refreshScreenshotShortcut()
        for (layout, recorder) in layoutRecorders {
            recorder.display = shortcuts[layout]?.display ?? "Set Shortcut…"
        }
        layoutNotice.stringValue = notice
    }

    @objc private func showActionMenu(_ button: NSButton) {
        let index = button.tag
        let actions = store.value.actions
        guard actions.indices.contains(index) else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ selector: Selector, enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
            item.target = self
            item.tag = index
            item.isEnabled = enabled
        }
        add("Move Up", #selector(moveUpAction(_:)), enabled: index > 0)
        add("Move Down", #selector(moveDownAction(_:)), enabled: index + 1 < actions.count)
        menu.addItem(.separator())
        add("Delete…", #selector(deleteAction(_:)))
        menu.popUp(positioning: nil, at: .zero, in: button)
    }

    @objc private func moveUpAction(_ item: NSMenuItem) { moveAction(item.tag, by: -1) }
    @objc private func moveDownAction(_ item: NSMenuItem) { moveAction(item.tag, by: 1) }

    @objc private func deleteAction(_ item: NSMenuItem) {
        guard store.value.actions.indices.contains(item.tag) else { return }
        let action = store.value.actions[item.tag]
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(action.name)”?"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self else { return }
            self.store.update { $0.actions.removeAll { $0.id == action.id } }
            self.refreshActions()
        }
    }

    private func moveAction(_ index: Int, by offset: Int) {
        let destination = index + offset
        guard store.value.actions.indices.contains(index), store.value.actions.indices.contains(destination) else {
            return
        }
        store.update { $0.actions.swapAt(index, destination) }
        refreshActions()
    }

    private func showActionEditor(_ original: TextAction?) {
        guard let window else { return }
        let sheet = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 485, height: 310),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.title = original == nil ? "Add Action" : "Edit Action"
        let name = NSTextField(string: original?.name ?? "")
        name.setAccessibilityLabel("Action Name")
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        let prompt = scroll.documentView as! NSTextView
        prompt.isRichText = false
        prompt.font = .systemFont(ofSize: NSFont.systemFontSize)
        prompt.string = original?.prompt ?? ""
        prompt.setAccessibilityLabel("Prompt")
        let notice = NSTextField(labelWithString: "")
        notice.textColor = .secondaryLabelColor
        let cancel = ActionButton("Cancel") { [weak window, weak sheet] in
            if let sheet { window?.endSheet(sheet, returnCode: .cancel) }
        }
        cancel.keyEquivalent = "\u{1B}"
        let save = ActionButton("Save") { [weak self, weak window, weak sheet] in
            let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = prompt.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !text.isEmpty else {
                notice.stringValue = "Enter a name and a prompt."
                return
            }
            guard let self, let sheet else { return }
            var action = original ?? TextAction(id: UUID(), name: title, prompt: text, kind: .general)
            action.name = title
            action.prompt = text
            self.store.update { preferences in
                if let index = preferences.actions.firstIndex(where: { $0.id == action.id }) {
                    preferences.actions[index] = action
                } else {
                    preferences.actions.append(action)
                }
            }
            self.refreshActions()
            window?.endSheet(sheet, returnCode: .OK)
        }
        let content = column([
            NSTextField(labelWithString: "Name"), name,
            NSTextField(labelWithString: "Prompt"), scroll,
            notice, row([cancel, save]),
        ])
        scroll.heightAnchor.constraint(equalToConstant: 130).isActive = true
        scroll.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        name.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        sheet.contentView = wrap(content)
        window.beginSheet(sheet)
        sheet.makeFirstResponder(name)
    }

    private func modelConfiguration() -> ModelConfiguration {
        window?.makeFirstResponder(nil)
        return ModelConfiguration(
            baseAddress: address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            identifier: modelName.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            thinkingEnabled: modelThinking.state == .on
        )
    }

    private func saveModel() {
        testTask?.cancel()
        let configuration = modelConfiguration()
        do {
            _ = try configuration.endpoint("models")
            store.update { $0.model = configuration }
            modelStatus.stringValue = "Saved. Using \(configuration.displayName)."
        } catch {
            modelStatus.stringValue = error.localizedDescription
        }
    }

    private func testModel() {
        testTask?.cancel()
        let configuration = modelConfiguration()
        let service = model
        let isDemo = demo
        modelStatus.stringValue = "Checking the local service…"
        testTask = Task { [weak self] in
            do {
                _ = try configuration.endpoint("models")
                try await service.check(configuration)
                guard let self, !Task.isCancelled else { return }
                if isDemo {
                    self.modelStatus.stringValue = "Demo mode is ready."
                } else if self.store.value.model == configuration {
                    self.modelStatus.stringValue = "Connected. Using \(configuration.displayName)."
                } else {
                    self.modelStatus.stringValue = "Connected. Click Save to apply these settings."
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.modelStatus.stringValue = error.localizedDescription
            }
        }
    }

    private func wrap(_ content: NSView, margin: CGFloat = 16) -> NSView {
        let root = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: margin),
            content.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -margin),
        ])
        return root
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        return stack
    }

    private func column(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        return stack
    }
}

private extension SettingsWindow {
    final class HistorySwitch: NSSwitch {
        var save: ((Bool) -> Void)?
        @objc func apply() { save?(state == .on) }
    }

    final class HistoryChoice: NSPopUpButton {
        var save: ((Int) -> Void)?
        @objc func apply() { save?(selectedTag()) }
    }

    func saveHistory(_ edit: (inout HistorySettings) -> Void) {
        var settings = store.value.historySettings
        edit(&settings)
        store.update { $0.history = settings }
        hotKeys.configure(store.value)
        onHistoryChanged?(settings)
    }

    func assignHistory(_ key: Shortcut?, to command: HistorySettings.Command) {
        if let key, let conflict = store.value.historyConflict(key, excluding: command) {
            historyNotice.stringValue = "Already used by " + conflict + "."
            return
        }
        saveHistory { $0[command] = key }
        historyRecorders[command]?.display = key?.display ?? "Set Shortcut…"
        historyNotice.stringValue = key == nil ? "Shortcut cleared." : "Shortcut saved."
    }

    func makeHistoryPage() -> NSView {
        let settings = store.value.historySettings
        func toggle(_ key: WritableKeyPath<HistorySettings, Bool>, _ label: String) -> NSSwitch {
            let control = HistorySwitch()
            control.setAccessibilityLabel(label)
            control.state = settings[keyPath: key] ? .on : .off
            control.target = control
            control.action = #selector(HistorySwitch.apply)
            control.save = { [weak self] on in self?.saveHistory { $0[keyPath: key] = on } }
            return control
        }
        func choice(_ key: WritableKeyPath<HistorySettings, Int>, _ label: String, _ options: [(String, Int)]) -> NSView {
            let menu = HistoryChoice()
            menu.setAccessibilityLabel(label)
            for (title, value) in options {
                menu.addItem(withTitle: title)
                menu.lastItem?.tag = value
            }
            menu.selectItem(withTag: settings[keyPath: key])
            menu.target = menu
            menu.action = #selector(HistoryChoice.apply)
            menu.save = { [weak self] value in self?.saveHistory { $0[keyPath: key] = value } }
            return menu
        }
        let retention = choice(\.retentionDays, "Keep history for", [
            ("1 Day", 1), ("1 Week", 7), ("1 Month", 30), ("3 Months", 90),
            ("6 Months", 180), ("1 Year", 365), ("Unlimited", 0)
        ])
        let recognition = choice(\.recognition, "Text recognition", [("Off", 0), ("Fast", 1), ("Accurate", 2)])
        let record = fullWidth([
            setting("Keep history for", "Pins and snippets stay until you remove them", retention), line(),
            setting("Text recognition", "Search text and QR codes in images on this Mac", recognition), line(),
            setting("Save Universal Clipboard items immediately", "Otherwise save them after you paste with ⌘V",
                    toggle(\.remoteImmediately, "Save immediately"))
        ])
        func shortcut(_ command: HistorySettings.Command, _ detail: String) -> NSView {
            let key = settings[command]
            let recorder = ShortcutButton(display: key?.display ?? "Set Shortcut…")
            recorder.setAccessibilityLabel(command.rawValue + " shortcut")
            recorder.onRecording = { [weak self] in self?.hotKeys.recordingShortcut = $0 }
            recorder.onNotice = { [weak self] in self?.historyNotice.stringValue = $0 }
            recorder.onShortcut = { [weak self] in self?.assignHistory($0, to: command) }
            if command != .open { recorder.onClear = { [weak self] in self?.assignHistory(nil, to: command) } }
            if let key, let conflict = store.value.historyConflict(key, excluding: command) {
                recorder.display = "Set Shortcut…"
                historyNotice.stringValue = key.display + " is assigned to " + conflict + "."
            }
            historyRecorders[command] = recorder
            return setting(command.rawValue, detail, recorder)
        }
        historyNotice.preferredMaxLayoutWidth = 300
        let restore = ActionButton("Restore Default") { [weak self] in self?.assignHistory(HistorySettings().shortcut, to: .open) }
        let shortcuts = fullWidth([
            shortcut(.open, "Open history in any app, including Terminal"), line(),
            shortcut(.sequence, "Paste the next older entry each time"), line(),
            shortcut(.reset, "Start again with the most recent entry"), line(),
            footer(historyNotice, [restore])
        ])
        let actions = fullWidth([
            setting("Copy on Return", "Off uses Return to paste and ⌘Return to copy", toggle(\.copyOnReturn, "Copy on Return")), line(),
            setting("Prefer plain text", "Strip formatting when pasting text", toggle(\.preferPlain, "Prefer plain text")), line(),
            setting("Update history after an action", "Move used entries to the top", toggle(\.moveToTop, "Update history")), line(),
            setting("Show link previews", "Contact websites for previews of selected links", toggle(\.visualLinks, "Link previews"))
        ])
        let sequence = fullWidth([
            setting("Sequence timeout", "Restart after this much time between pastes",
                    choice(\.sequenceSeconds, "Sequence timeout", [("30 Seconds", 30), ("1 Minute", 60), ("3 Minutes", 180), ("5 Minutes", 300)])), line(),
            setting("Add a line break", "Separate sequential text pastes", toggle(\.addNewline, "Add a line break"))
        ])
        excludedApps.widthAnchor.constraint(equalToConstant: 260).isActive = true
        excludedApps.setAccessibilityLabel("Excluded applications")
        refreshExcludedApps()
        let add = ActionButton("Add…") { [weak self] in self?.addExcludedApp() }
        let remove = ActionButton("Remove") { [weak self] in
            guard let self, let bundle = self.excludedApps.selectedItem?.representedObject as? String else { return }
            self.saveHistory { $0.excluded.removeAll { $0 == bundle } }
            self.refreshExcludedApps()
        }
        let exclusions = fullWidth([
            footer(NSTextField(labelWithString: ""), [excludedApps, NSView(), remove, add]),
            hint("Copies from excluded apps and items marked as concealed are skipped.")
        ])
        return settingsPage("Clipboard History", "Record new copies in encrypted storage on this Mac.", [
            section("Record new copies", record, accessory: toggle(\.enabled, "Record new copies")),
            section("Shortcuts", shortcuts), section("Excluded Applications", exclusions),
            section("Clipboard Actions", actions), section("Paste Sequentially", sequence)
        ])
    }

    func refreshExcludedApps() {
        excludedApps.removeAllItems()
        for bundle in store.value.historySettings.excluded {
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
            let name = url?.deletingPathExtension().lastPathComponent ?? HistorySettings.passwordManagers[bundle] ?? bundle
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.representedObject = bundle
            item.toolTip = bundle
            if let url {
                item.image = NSWorkspace.shared.icon(forFile: url.path)
                item.image?.size = NSSize(width: 16, height: 16)
            }
            excludedApps.menu?.addItem(item)
        }
        excludedApps.selectItem(at: excludedApps.numberOfItems - 1)
    }

    func addExcludedApp() {
        guard let window else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.application]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.allowsMultipleSelection = true
        picker.prompt = "Exclude"
        picker.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK else { return }
            let ids = picker.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
            self.saveHistory { settings in
                for id in ids where !settings.excludes(id) { settings.excluded.append(id) }
            }
            self.refreshExcludedApps()
        }
    }
}

extension SettingsWindow {
    func showHistoryPage() {
        for case let item as NSButton in navigation.arrangedSubviews where item.identifier?.rawValue == "Clipboard History" {
            selectPage(item)
        }
    }
}

private extension SettingsWindow {
    func makeOCRPage() -> NSView {
        ocrRecorder.setAccessibilityLabel("Text OCR shortcut")
        ocrRecorder.onRecording = { [weak self] in self?.hotKeys.recordingShortcut = $0 }
        ocrRecorder.onNotice = { [weak self] in self?.ocrNotice.stringValue = $0 }
        ocrRecorder.onShortcut = { [weak self] in self?.saveOCRShortcut($0) }
        ocrRecorder.display = store.value.effectiveOCRShortcut?.display ?? "Set Shortcut…"
        if let conflict = store.value.ocrConflict(store.value.ocrShortcut ?? .textOCR) {
            ocrNotice.stringValue = "Already used by " + conflict + "."
        }
        ocrNotice.preferredMaxLayoutWidth = 300
        let reset = ActionButton("Restore Default") { [weak self] in self?.saveOCRShortcut(.textOCR) }
        let shortcut = fullWidth([
            setting("Text OCR", "Drag to select text on any display. Press Esc to cancel.", ocrRecorder), line(),
            footer(ocrNotice, [reset])
        ])

        let ai = NSSwitch()
        ai.setAccessibilityLabel("Use AI for OCR correction")
        ai.state = store.value.usesOCRAI ? .on : .off
        ai.target = self
        ai.action = #selector(toggleOCRAI(_:))
        ocrModelName.setAccessibilityLabel("OCR correction model")
        ocrModelName.stringValue = store.value.ocrModelConfiguration.modelName
        ocrModelName.placeholderString = ModelConfiguration.defaultOCRModel
        ocrModelName.toolTip = "Choose a model from the local server or enter its exact model ID."
        ocrModelName.delegate = self
        ocrModelName.isEditable = true
        ocrModelName.lineBreakMode = .byTruncatingMiddle
        ocrModelName.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        ocrModelName.widthAnchor.constraint(equalToConstant: 296).isActive = true
        let restore = ActionButton("Restore Default") { [weak self] in
            self?.saveOCRModel(ModelConfiguration.defaultOCRModel)
        }
        restore.setAccessibilityLabel("Restore default OCR model")
        let save = ActionButton("Save") { [weak self] in
            guard let self else { return }
            self.saveOCRModel(self.ocrModelName.stringValue)
        }
        save.setAccessibilityLabel("Save OCR model")
        ocrModelStatus.preferredMaxLayoutWidth = 260
        ocrModelStatus.stringValue = "Uses the server in AI settings."
        let correction = fullWidth([
            setting("Use AI for OCR correction", "Correct text and restore the original paragraph breaks", ai), line(),
            setting("Model Name", "Requires image input", ocrModelName), line(),
            footer(ocrModelStatus, [restore, save])
        ])

        let info = NSTextField(wrappingLabelWithString: """
            Mac Assistant reads English, Simplified Chinese and Traditional Chinese on this Mac. It cleans up spacing and punctuation and copies the draft as a single paragraph.

            AI correction uses the image to restore paragraphs, headings and lists. It replaces the draft unless you’ve copied something else. If the model is unavailable, you can still paste the draft.
            """)
        info.textColor = .secondaryLabelColor
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let explanation = section("Recognition and Clipboard", info)
        explanation.setCustomSpacing(12, after: explanation.arrangedSubviews[1])
        return settingsPage("Text OCR", "Select an area on screen to copy its text.", [
            section("Shortcut", shortcut), section("AI Correction", correction),
            explanation
        ])
    }

    @objc func toggleOCRAI(_ sender: NSSwitch) {
        store.update { $0.ocrAIEnabled = sender.state == .on }
    }

    func loadOCRModels() {
        let configuration = store.value.ocrModelConfiguration
        let service = model
        ocrModelsTask = Task { [weak self] in
            let names = (try? await service.availableModelNames(configuration)) ?? []
            guard let self, !Task.isCancelled else { return }
            // Keep any text the user typed while the local server was responding.
            let draft = self.ocrModelName.stringValue
            self.ocrModelName.removeAllItems()
            self.ocrModelName.addItems(withObjectValues: names)
            if self.ocrModelName.stringValue != draft { self.ocrModelName.stringValue = draft }
            if draft == self.store.value.ocrModelConfiguration.modelName {
                self.ocrModelStatus.stringValue = names.isEmpty
                    ? "No models listed. Enter a model ID."
                    : "Uses the server in AI settings."
            }
        }
    }

    func saveOCRModel(_ value: String) {
        window?.makeFirstResponder(nil)
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let useDefault = name.isEmpty || name == ModelConfiguration.defaultOCRModel
        store.update { $0.ocrModelIdentifier = useDefault ? nil : name }
        ocrModelName.stringValue = store.value.ocrModelConfiguration.modelName
        ocrModelStatus.stringValue = useDefault ? "Using the default OCR model." : "OCR model saved."
    }

    func saveOCRShortcut(_ key: Shortcut) {
        if let conflict = store.value.ocrConflict(key) {
            ocrNotice.stringValue = "Already used by " + conflict + "."
            return
        }
        store.update { $0.ocrShortcut = key }
        hotKeys.configure(store.value)
        ocrRecorder.display = key.display
        ocrNotice.stringValue = "Shortcut saved."
    }
}
