import AppKit

@MainActor
private final class ShortcutButton: NSButton {
    private(set) var isRecording = false
    var shortcut: ToolboxShortcut { didSet { updateTitle() } }
    var onShortcut: ((Shortcut) -> Void)?
    var onNotice: ((String) -> Void)?

    init(shortcut: ToolboxShortcut) {
        self.shortcut = shortcut
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        action = #selector(record)
        updateTitle()
    }

    required init?(coder: NSCoder) { fatalError("Use init(shortcut:)") }

    override var acceptsFirstResponder: Bool { true }

    @objc private func record() {
        guard window?.makeFirstResponder(self) == true else { return }
        isRecording = true
        updateTitle()
        onNotice?("Press a new shortcut. Press Esc to cancel.")
    }

    override func resignFirstResponder() -> Bool {
        stopRecording()
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        guard !event.isARepeat else { return }
        if event.keyCode == 53 {
            stopRecording()
            onNotice?("")
            return
        }
        guard let replacement = Shortcut(event: event) else {
            onNotice?("Use Control, Option, or Command with a letter, number, or Space.")
            return
        }
        onShortcut?(replacement)
        stopRecording()
    }

    private func stopRecording() {
        isRecording = false
        updateTitle()
    }

    private func updateTitle() { title = isRecording ? "Press Shortcut…" : shortcut.display }
}

@MainActor
final class SettingsWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate,
                            NSTextFieldDelegate {
    private let store: PreferenceStore
    private let model: any ModelServing
    private let hotKeys: HotKeys
    private let demo: Bool
    private let actionsTable = NSTableView()
    private let address = NSTextField(string: "")
    private let modelName = NSTextField(string: "")
    private lazy var modelThinking = NSButton(
        checkboxWithTitle: "Enable model thinking", target: self, action: #selector(modelSettingsChanged)
    )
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
    private lazy var shortcutRepeat = NSButton(
        checkboxWithTitle: "Press twice", target: self, action: #selector(shortcutRepetitionChanged(_:))
    )

    private lazy var editButton = ActionButton("Edit…") { [weak self] in self?.editSelectedAction() }
    private lazy var deleteButton = ActionButton("Delete") { [weak self] in self?.deleteSelectedAction() }
    private lazy var upButton = ActionButton("Move Up") { [weak self] in self?.moveAction(by: -1) }
    private lazy var downButton = ActionButton("Move Down") { [weak self] in self?.moveAction(by: 1) }

    var didClose: (() -> Void)?

    init(store: PreferenceStore, model: any ModelServing, hotKeys: HotKeys, demo: Bool) {
        self.store = store
        self.model = model
        self.hotKeys = hotKeys
        self.demo = demo
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 550, height: 390),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.title = "Mac Assistant Settings"
        window.collectionBehavior = [.managed, .primary]
        super.init(window: window)
        window.delegate = self
        window.contentView = makeTabs()
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, let recorder = self.shortcutRecorder,
                  recorder.isRecording else { return event }
            recorder.keyDown(with: event)
            return nil
        }
        window.center()
        updateButtons()
    }

    required init?(coder: NSCoder) { fatalError("Use init(store:model:hotKeys:demo:)") }

    func windowWillClose(_ notification: Notification) {
        testTask?.cancel()
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        shortcutMonitor = nil
        didClose?()
    }

    func controlTextDidChange(_ notification: Notification) {
        let field = notification.object as? NSTextField
        if field === resultWidth || field === resultHeight {
            resultStatus.stringValue = ""
        } else {
            modelSettingsChanged()
        }
    }

    @objc private func modelSettingsChanged() {
        testTask?.cancel()
        modelStatus.stringValue = "Click Save to use these model settings."
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        store.value.actions.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let name = store.value.actions[row].name
        let field = NSTextField(labelWithString: name)
        field.lineBreakMode = .byTruncatingTail
        field.toolTip = name
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    private func makeTabs() -> NSView {
        let tabs = NSTabView()
        tabs.addTabViewItem(tab("Actions", makeActionsTab()))
        tabs.addTabViewItem(tab("Local Model", makeModelTab()))
        tabs.addTabViewItem(tab("Result Window", makeResultWindowTab()))
        tabs.addTabViewItem(tab("Shortcuts", makeShortcutTab()))
        return wrap(tabs, margin: 10, fillHeight: true)
    }

    private func tab(_ title: String, _ view: NSView) -> NSTabViewItem {
        let item = NSTabViewItem(identifier: title)
        item.label = title
        item.view = view
        return item
    }

    private func makeActionsTab() -> NSView {
        actionsTable.target = self
        actionsTable.doubleAction = #selector(editSelectedAction)
        let scroll = makeTable(actionsTable, "Actions")
        let add = ActionButton("Add…") { [weak self] in self?.showActionEditor(nil) }
        let controls = row([add, editButton, deleteButton, upButton, downButton])
        let content = column([scroll, controls])
        scroll.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        return wrap(content)
    }

    private func makeModelTab() -> NSView {
        address.stringValue = store.value.model.baseAddress
        modelName.placeholderString = "Automatic for a single llama.cpp model"
        modelName.stringValue = store.value.model.identifier
        modelThinking.state = store.value.model.thinkingEnabled ? .on : .off
        address.setAccessibilityLabel("Local API Address")
        modelName.setAccessibilityLabel("Model Name")
        for field in [address, modelName] {
            field.delegate = self
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 310).isActive = true
        }
        let fields = NSGridView(views: [
            [NSTextField(labelWithString: "Local API Address"), address],
            [NSTextField(labelWithString: "Model Name"), modelName],
        ])
        fields.rowSpacing = 12
        fields.columnSpacing = 12
        fields.column(at: 0).xPlacement = .leading
        fields.column(at: 1).xPlacement = .fill

        let save = ActionButton("Save") { [weak self] in self?.saveModel() }
        let test = ActionButton("Test Connection") { [weak self] in self?.testModel() }
        modelStatus.preferredMaxLayoutWidth = 440
        modelStatus.textColor = .secondaryLabelColor
        modelStatus.stringValue = demo ? "Demo mode is active." : "Using \(store.value.model.displayName)."
        return wrap(column([fields, modelThinking, row([save, test]), modelStatus]))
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

        let fields = NSGridView(views: [
            [NSTextField(labelWithString: "Default Width"), row([resultWidth, NSTextField(labelWithString: "pt")])],
            [NSTextField(labelWithString: "Default Height"), row([resultHeight, NSTextField(labelWithString: "pt")])],
            [NSTextField(labelWithString: "Frosted Glass"), row([glassSlider, glassValue])],
        ])
        fields.rowSpacing = 13
        fields.columnSpacing = 16
        fields.column(at: 0).xPlacement = .leading
        fields.column(at: 1).xPlacement = .leading
        resultStatus.textColor = .secondaryLabelColor
        resultStatus.preferredMaxLayoutWidth = 400
        let save = ActionButton("Save") { [weak self] in self?.saveResultWindow() }
        return wrap(column([fields, save, resultStatus]))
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
        shortcutNotice.preferredMaxLayoutWidth = 430
        let initial = store.value.toolboxShortcut ?? ToolboxShortcut()
        let recorder = ShortcutButton(shortcut: initial)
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
        let label = NSTextField(labelWithString: "Open Toolbox or Chat")
        return wrap(column([row([label, recorder]), shortcutRepeat, reset, shortcutNotice]))
    }

    @objc private func shortcutRepetitionChanged(_ sender: NSButton) {
        guard let chord = shortcutRecorder?.shortcut.chord else { return }
        saveShortcut(ToolboxShortcut(chord: chord, doublePress: sender.state == .on))
    }

    private func saveShortcut(_ shortcut: ToolboxShortcut) {
        hotKeys.configure(shortcut)
        store.update { $0.toolboxShortcut = shortcut }
        shortcutRecorder?.shortcut = shortcut
        shortcutRepeat.state = shortcut.needsSecondPress ? .on : .off
        shortcutRepeat.isEnabled = !shortcut.chord.isCopy
        shortcutNotice.stringValue = "Shortcut saved."
    }

    private func makeTable(_ table: NSTableView, _ title: String) -> NSScrollView {
        let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        tableColumn.resizingMask = .autoresizingMask
        table.addTableColumn(tableColumn)
        table.headerView = nil
        table.rowHeight = 24
        table.delegate = self
        table.dataSource = self
        table.usesAlternatingRowBackgroundColors = true
        table.setAccessibilityLabel(title)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(equalToConstant: 203).isActive = true
        return scroll
    }

    @objc private func editSelectedAction() {
        let index = actionsTable.selectedRow
        guard store.value.actions.indices.contains(index) else { return }
        showActionEditor(store.value.actions[index])
    }

    private func deleteSelectedAction() {
        let index = actionsTable.selectedRow
        guard let window, store.value.actions.indices.contains(index) else { return }
        let action = store.value.actions[index]
        let alert = NSAlert()
        alert.messageText = "Delete “\(action.name)”?"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self else { return }
            self.store.update { $0.actions.removeAll { $0.id == action.id } }
            self.actionsTable.reloadData()
            self.updateButtons()
        }
    }

    private func moveAction(by offset: Int) {
        let index = actionsTable.selectedRow
        let destination = index + offset
        guard store.value.actions.indices.contains(index), store.value.actions.indices.contains(destination) else {
            return
        }
        store.update { $0.actions.swapAt(index, destination) }
        actionsTable.reloadData()
        actionsTable.selectRowIndexes(IndexSet(integer: destination), byExtendingSelection: false)
        updateButtons()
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
            self.actionsTable.reloadData()
            if let index = self.store.value.actions.firstIndex(where: { $0.id == action.id }) {
                self.actionsTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            }
            self.updateButtons()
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

    private func updateButtons() {
        let index = actionsTable.selectedRow
        let valid = store.value.actions.indices.contains(index)
        editButton.isEnabled = valid
        deleteButton.isEnabled = valid
        upButton.isEnabled = valid && index > 0
        downButton.isEnabled = valid && index + 1 < store.value.actions.count
    }

    private func wrap(_ content: NSView, margin: CGFloat = 16, fillHeight: Bool = false) -> NSView {
        let root = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: margin),
            fillHeight
                ? content.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -margin)
                : content.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -margin),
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
