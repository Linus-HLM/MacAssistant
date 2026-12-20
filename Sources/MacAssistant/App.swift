import AppKit
import ApplicationServices

@main
@MainActor
struct MacAssistant {
    static func main() {
        RecognitionWorker.runIfRequested()
        let app = NSApplication.shared
        let delegate = AssistantController(demo: CommandLine.arguments.contains("--demo"))
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class AssistantController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Stage {
        case chooseLanguage
        case running
        case preview
        case replying
        case writing
    }

    private struct Session {
        let source: String
        var selection: TextSelection?
        let location: AssistantPanel.Location
        var action: TextAction?
        var target: TranslationLanguage?
        var stage = Stage.preview
        var content = ModelContent()
        var followUps: [FollowUpTurn] = []
        var notice = ""
        var complete = false
        var allowReplacement = true
        var historyID: UUID?

        var isChat: Bool { action == nil }
        var copyText: String { isChat ? followUps.last?.content.text ?? "" : content.text }
    }

    private let preferences = PreferenceStore()
    private let selectionService = SelectionService()
    private let demo: Bool
    private lazy var model: any ModelServing = demo ? DemoModelClient() : LocalModelClient()
    private let windowManager = WindowManager()
    private lazy var textOCR = TextOCR()
    private lazy var ocrNotification = OCRNotification()
    private lazy var screenshots = ScreenshotController { [weak self] active in
        self?.hotKeys.screenshotActive = active
        self?.hotKeys.reset()
    }
    private lazy var hotKeys = HotKeys(
        action: { [weak self] in self?.captureToolboxSelection($0) },
        windowAction: { [weak self] layout, pid in
            guard let self else { return }
            let screens = WindowScreen.current()
            Task {
                if !(await self.windowManager.apply(layout, to: pid, screens: screens)) {
                    NSSound.beep()
                }
            }
        }
    )
    private var statusItem: NSStatusItem?
    private var permissionItem: NSMenuItem?
    private var panel: AssistantPanel?
    private var settings: SettingsWindow?
    private lazy var history = ClipboardHistory()
    private var historyPanel: HistoryPanel?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var session: Session?
    private var captureTask: Task<Void, Never>?
    private var generationTask: Task<Void, Never>?
    private var writeTask: Task<Void, Never>?
    private var captureVersion = 0
    private var operationVersion = 0

    init(demo: Bool) {
        self.demo = demo
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installApplicationMenu()
        installMenu()
        registerMonitors()
        hotKeys.screenshotAction = { [weak self] in self?.takeScreenshot() }
        hotKeys.ocrAction = { [weak self] in self?.recognizeText() }
        if !demo { setupHistory() }
        hotKeys.configure(preferences.value)
        refreshAccessibility()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(frontAppChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
    }

    func applicationWillTerminate(_ notification: Notification) {
        dismissHistory()
        if !demo { history.stop() }
        dismissPanel()
        settings?.close()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        screenshots.cancel()
        textOCR.cancel()
        hotKeys.stop()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func menuWillOpen(_ menu: NSMenu) { refreshAccessibility() }

    @discardableResult
    private func refreshAccessibility() -> Bool {
        let trusted = AXIsProcessTrusted()
        permissionItem?.title = trusted ? "Accessibility Enabled" : "Enable Accessibility…"
        permissionItem?.isEnabled = !trusted
        if trusted {
            hotKeys.start()
        } else {
            hotKeys.stop()
        }
        return trusted
    }

    private func installApplicationMenu() {
        let main = NSMenu()
        let application = NSMenu(title: "Mac Assistant")
        addMenuItem("Settings…", action: #selector(openSettings), to: application, equivalent: ",")
        application.addItem(.separator())
        addMenuItem("Quit Mac Assistant", action: #selector(quit), to: application, equivalent: "q")

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")

        let windows = NSMenu(title: "Window")
        windows.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for menu in [application, edit, windows] {
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = windows
    }

    private func installMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "Mac Assistant")
        item.button?.toolTip = demo ? "Mac Assistant (Demo)" : "Mac Assistant"
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        permissionItem = addMenuItem("Enable Accessibility…", action: #selector(requestAccessibility), to: menu)
        if demo { addMenuItem("Try Demo", action: #selector(openSample), to: menu) }
        menu.addItem(.separator())
        addMenuItem("Settings…", action: #selector(openSettings), to: menu, equivalent: ",")
        addMenuItem("Quit Mac Assistant", action: #selector(quit), to: menu, equivalent: "q")
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            menu.addItem(.separator())
            let versionItem = NSMenuItem(title: "Version \(version)", action: nil, keyEquivalent: "")
            versionItem.isEnabled = false
            menu.addItem(versionItem)
        }
        item.menu = menu
        statusItem = item
    }

    @discardableResult
    private func addMenuItem(_ title: String, action: Selector, to menu: NSMenu, equivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: equivalent)
        item.target = self
        menu.addItem(item)
        return item
    }

    private func registerMonitors() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hotKeys.reset()
                self.dismissHistory()
                if self.panel?.isShowingActions != true { self.dismissPanel() }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] event in
            self?.hotKeys.reset()
            if let self, event.window !== self.historyPanel, event.window?.parent !== self.historyPanel {
                self.dismissHistory()
            }
            if let self, self.panel?.isShowingActions != true, event.window !== self.panel?.window {
                self.dismissPanel()
            }
            return event
        }
    }

    @objc private func frontAppChanged(_ notification: Notification) {
        hotKeys.reset()
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if !demo { history.switchedApp(to: app) }
        if app?.processIdentifier == ProcessInfo.processInfo.processIdentifier { return }
        if historyPanel?.browser.target?.processIdentifier != app?.processIdentifier { dismissHistory() }
        dismissPanel()
        refreshAccessibility()
    }

    private func takeScreenshot() {
        dismissHistory()
        screenshots.start()
    }

    private func recognizeText() {
        dismissHistory()
        textOCR.cancel()
        ocrNotification.hide()
        screenshots.start { [weak self] image, screen in
            guard let self else { return }
            let settings = self.preferences.value
            let ai = settings.usesOCRAI && !self.demo ? settings.ocrModelConfiguration : nil
            self.textOCR.start(image, ai: ai) { [weak self] stage in
                self?.ocrNotification.show(stage, on: screen, usesAI: ai != nil)
            }
        }
    }

    private func setupHistory() {
        history.onDismiss = { [weak self] in self?.dismissHistory() }
        history.onSettings = { [weak self] in
            self?.openSettings()
            self?.settings?.showHistoryPage()
        }
        history.onAI = { [weak self] source, historyID in
            guard let self else { return }
            self.dismissPanel()
            self.session = Session(source: source, selection: nil, location: self.inputLocation(at: NSEvent.mouseLocation))
            self.session?.historyID = historyID
            self.render()
        }
        history.onMessage = { [weak self] text in
            guard let self else { return }
            if self.hotKeys.historyOpen { self.history.notice = text }
            else { HistoryPanel.showMessage(text) }
        }
        hotKeys.historyAction = { [weak self] command, pid in
            guard let self, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            switch command {
            case .open: self.openHistory()
            case .sequence: self.history.pasteNext(to: pid)
            case .reset: self.history.resetSequence()
            }
        }
        hotKeys.didPaste = { [weak self] in self?.history.afterPaste() }
        history.configure(preferences.value.historySettings)
    }

    private func openHistory() {
        if hotKeys.historyOpen { dismissHistory(); return }
        dismissPanel()
        let target = NSWorkspace.shared.frontmostApplication
        let browser = historyPanel ?? HistoryPanel(history: history)
        historyPanel = browser
        hotKeys.historyOpen = true
        browser.present(target: target)
        if history.ready { history.checkForCopy() }
        else { history.configure(preferences.value.historySettings) }
    }

    private func dismissHistory() {
        guard hotKeys.historyOpen else { return }
        hotKeys.historyOpen = false
        historyPanel?.dismiss()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc(translateSelection:userData:error:)
    func translateSelection(
        _ pasteboard: NSPasteboard, userData _: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) {
        let text: String
        switch TextInput(pasteboard.string(forType: .string)) {
        case .text(let selection): text = selection
        case .empty:
            error?.pointee = "Select text to translate."
            return
        }

        let location = inputLocation(at: NSEvent.mouseLocation)
        // Let AppKit finish the Services menu command before showing the result panel.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dismissPanel()
            NSApp.activate()
            self.openTranslation(source: text, at: location)
        }
    }

    private func captureToolboxSelection(_ invocation: HotKeys.Invocation) {
        let pid = invocation.pid
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        dismissPanel()
        let location = inputLocation(at: NSEvent.mouseLocation)
        let pasteboard = NSPasteboard.general
        let beforeCopy: Int
        let beforeSecondCopy: Int?
        switch invocation.copy {
        case .native(let first, let second):
            beforeCopy = first
            beforeSecondCopy = second
        case .simulated:
            beforeCopy = pasteboard.changeCount
            beforeSecondCopy = nil
            guard HotKeys.copySelection(to: pid) else {
                floatingPanel().showNotice("Couldn't copy the selection from the active app.", at: location)
                return
            }
        }
        let version = captureVersion
        let keyPressCount = hotKeys.keyPressCount
        let selectionService = selectionService
        captureTask = Task { [weak self] in
            guard let self else { return }
            async let capture = selectionService.capture(pid: pid)
            let input = await Clipboard.waitForCopy(from: pasteboard, since: beforeCopy, beforeSecondCopy: beforeSecondCopy) {
                self.isCurrentCapture(version, from: pid) && self.hotKeys.keyPressCount == keyPressCount
            }
            let selection = await capture
            guard self.isCurrentCapture(version, from: pid), self.hotKeys.keyPressCount == keyPressCount else { return }
            switch (selection, input ?? .empty) {
            case (.empty, _):
                self.openSession(source: "", selection: nil, location: location)
            case (.selected(let original), .empty):
                self.openSession(source: original.text, selection: original, location: location)
            case (.selected(let original), .text(let text)) where original.text.utf16.elementsEqual(text.utf16):
                self.openSession(source: text, selection: original, location: location)
            case (_, .text(let text)):
                self.openSession(source: text, selection: nil, location: location)
            case (.unknown, .empty):
                self.openSession(source: "", selection: nil, location: location)
            }
        }
    }

    private func isCurrentCapture(_ version: Int, from pid: pid_t) -> Bool {
        captureVersion == version && !Task.isCancelled
            && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private func inputLocation(at pointer: CGPoint) -> AssistantPanel.Location {
        AssistantPanel.Location(anchor: CGRect(origin: pointer, size: CGSize(width: 1, height: 1)))
    }

    @objc private func requestAccessibility() {
        dismissPanel()
        guard !refreshAccessibility() else { return }
        let alert = NSAlert()
        alert.messageText = "Enable Accessibility"
        alert.informativeText = """
            Mac Assistant needs Accessibility access for global shortcuts, window management, and selection replacement.

            In System Settings, open Privacy & Security → Device Control and Data Access. On earlier versions of macOS, open Accessibility. Add the app from this location.

            \(Bundle.main.bundlePath)

            If an older build is already enabled, remove that entry and add this copy again.
            """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Request Access")
        alert.addButton(withTitle: "Later")
        NSApp.activate()
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let location = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
                NSWorkspace.shared.open(location)
            }
        } else if response == .alertSecondButtonReturn, !refreshAccessibility() {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
    }

    @objc private func openSample() {
        dismissPanel()
        openSession(source: DemoModelClient.sample, selection: nil,
                    location: inputLocation(at: NSEvent.mouseLocation))
    }

    @objc private func openSettings() {
        dismissHistory()
        dismissPanel()
        if settings == nil {
            let controller = SettingsWindow(store: preferences, model: model, hotKeys: hotKeys, demo: demo)
            if !demo { controller.onHistoryChanged = { [weak self] in self?.history.configure($0) } }
            controller.didClose = { [weak self] in
                self?.settings = nil
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.settings == nil else { return }
                    NSApp.setActivationPolicy(.accessory)
                }
            }
            settings = controller
        }
        NSApp.setActivationPolicy(.regular)
        DispatchQueue.main.async { [weak self] in
            guard let settings = self?.settings else { return }
            settings.showWindow(nil)
            NSApp.activate()
            settings.window?.makeKeyAndOrderFront(nil)
        }
    }

    private func openSession(source: String, selection: TextSelection?, location: AssistantPanel.Location) {
        session = Session(source: source, selection: selection, location: location)
        let panel = floatingPanel()
        if source.isEmpty {
            panel.showPrompt(at: location, using: preferences.value.resultWindow ?? ResultWindowSettings()) { [weak self] in self?.askFollowUp($0) ?? false }
            return
        }
        let version = captureVersion
        let choice = panel.showActions(preferences.value.actions, at: location)
        guard version == captureVersion else { return }
        switch choice {
        case .askAI: render()
        case .action(let action): startAction(action)
        case nil: dismissPanel()
        }
    }

    private func openTranslation(source: String, at location: AssistantPanel.Location) {
        session = Session(source: source, selection: nil, location: location)
        let action = preferences.value.actions.first { $0.kind == .translation } ?? TextAction.translationPreset
        startAction(action)
    }

    private func startAction(_ action: TextAction) {
        guard let source = session?.source else { return }
        session?.action = action
        if action.kind == .translation {
            session?.target = TranslationLanguage.target(for: source)
            if session?.target == nil {
                session?.stage = .chooseLanguage
                render()
                return
            }
        }
        generate()
    }

    private func chooseLanguage(_ target: TranslationLanguage) {
        session?.target = target
        generate()
    }

    private func swapLanguages() {
        guard let target = session?.target, session?.stage != .writing else { return }
        chooseLanguage(target.opposite)
    }

    private func generate() {
        guard let action = session?.action, let source = session?.source,
              session?.stage != .writing else { return }
        stopOperation()
        session?.stage = .running
        session?.content = ModelContent()
        session?.followUps.removeAll()
        session?.complete = false
        session?.notice = ""
        runGeneration(.action(action: action, input: source, targetLanguage: session?.target))
    }

    private func askFollowUp(_ text: String) -> Bool {
        guard let current = session, current.stage == .preview, current.isChat || !current.content.text.isEmpty else { return false }
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return false }
        guard question.utf8.count <= ModelRequest.questionByteLimit else {
            panel?.update(notice: "The question is too long. Shorten it and try again.")
            return false
        }
        session?.followUps.append(FollowUpTurn(question: question))
        generateFollowUp()
        return true
    }

    private func generateFollowUp() {
        guard let current = session, current.stage == .preview,
              let index = current.followUps.indices.last else { return }
        stopOperation()
        let question = current.followUps[index].question
        session?.followUps[index] = FollowUpTurn(question: question)
        session?.stage = .replying
        runGeneration(.followUp(source: current.source, result: current.isChat ? nil : current.content.text,
                                history: Array(current.followUps.dropLast()), question: question))
    }

    private func runGeneration(_ request: ModelRequest) {
        render()
        let version = operationVersion
        let service = model
        let configuration = preferences.value.model
        generationTask = Task { [weak self] in
            do {
                let output = try await service.generate(request, using: configuration) { [weak self] content in
                    self?.acceptPartial(content, version: version)
                }
                guard let self, self.operationVersion == version, !Task.isCancelled else { return }
                let notice: String
                switch output.ending {
                case .finished:
                    notice = !configuration.thinkingEnabled && output.content.hasThinking
                        ? "The model returned thinking with the setting off." : ""
                case .lengthLimit: notice = "The answer reached the length limit and is incomplete."
                case .interrupted: notice = "The local service ended the request before finishing."
                }
                self.finishGeneration(content: output.content, complete: output.ending == .finished, notice: notice)
            } catch {
                guard let self, self.operationVersion == version, !Task.isCancelled else { return }
                let failure = error as? ModelFailure ?? .streamFailed
                self.finishGeneration(notice: failure.localizedDescription)
            }
        }
    }

    private func acceptPartial(_ content: ModelContent, version: Int) {
        guard operationVersion == version, session?.stage == .running || session?.stage == .replying else { return }
        setGenerationContent(content)
        if let current = session { panel?.update(content: current.content, followUps: current.followUps) }
    }

    private var activeFollowUpIndex: Int? {
        guard session?.stage == .replying else { return nil }
        return session?.followUps.indices.last
    }

    private func setGenerationContent(_ content: ModelContent) {
        if let index = activeFollowUpIndex {
            session?.followUps[index].content = content
        } else {
            session?.content = content
        }
    }

    private func finishGeneration(content: ModelContent? = nil, complete: Bool = false, notice: String) {
        if let content { setGenerationContent(content) }
        if let index = activeFollowUpIndex {
            session?.followUps[index].notice = notice
            session?.followUps[index].complete = complete
        } else {
            session?.notice = notice
            session?.complete = complete
        }
        session?.stage = .preview
        generationTask = nil
        render()
    }

    private func cancelGeneration() {
        guard session?.stage == .running || session?.stage == .replying else { return }
        stopOperation()
        finishGeneration(notice: "Generation stopped.")
    }

    private func copyResult() {
        guard session?.stage == .preview, let text = session?.copyText, !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(text, forType: .string) {
            panel?.update(notice: session?.followUps.last?.notice ?? session?.notice ?? "")
            panel?.confirmCopy()
        } else {
            panel?.update(notice: "Couldn't copy the result. You can select and copy the text.")
        }
    }

    private func replaceSelection() {
        if let current = session, let id = current.historyID, current.stage == .preview,
           current.followUps.last?.complete == true, !current.copyText.isEmpty {
            guard history.entries.contains(where: { $0.id == id }) else {
                panel?.update(notice: "This history entry is no longer available.")
                return
            }
            openHistory()
            let browser = historyPanel?.browser
            browser?.selection = id
            browser?.show(.edit)
            browser?.draft = current.copyText
            return
        }
        guard !demo, let current = session, current.stage == .preview, current.complete,
              current.allowReplacement, let selection = current.selection else { return }
        stopOperation()
        session?.stage = .writing
        session?.notice = "Checking and replacing the selection…"
        panel?.window.orderOut(nil)
        let version = operationVersion
        let service = selectionService
        let text = current.content.text
        writeTask = Task { [weak self] in
            let result = await service.replace(selection, with: text)
            guard let self, self.operationVersion == version, !Task.isCancelled else { return }
            self.writeTask = nil
            if case .succeeded = result {
                self.dismissPanel()
                return
            }
            self.session?.stage = .preview
            self.session?.allowReplacement = false
            switch result {
            case .changed: self.session?.notice = "The original selection changed. You can copy and paste the result."
            case .unavailable: self.session?.notice = "Couldn't replace the selection here. You can copy and paste the result."
            case .unknown: self.session?.notice = "Check the original document to see whether the text was replaced."
            case .succeeded: break
            }
            self.render()
        }
    }

    private func render() {
        guard let current = session else { return }
        let panel = floatingPanel()
        switch current.stage {
        case .chooseLanguage:
            panel.showLanguageChoice(at: current.location) {
                [weak self] in self?.chooseLanguage($0)
            }
        case .running, .preview, .replying, .writing:
            let generating = current.stage == .running || current.stage == .replying
            let generationButton: ActionButton?
            if generating {
                generationButton = ActionButton(symbol: "stop.fill", label: "Stop generation") { [weak self] in
                    self?.cancelGeneration()
                }
            } else if current.stage == .preview, current.followUps.last?.complete == false {
                generationButton = ActionButton(symbol: "arrow.clockwise", label: "Retry reply") { [weak self] in
                    self?.generateFollowUp()
                }
            } else if current.stage == .preview, current.followUps.isEmpty, !current.isChat, !current.complete {
                generationButton = ActionButton(symbol: "arrow.clockwise", label: "Retry") { [weak self] in self?.generate() }
            } else {
                generationButton = nil
            }
            let canCopy = current.stage == .preview && !current.copyText.isEmpty
            let canAsk = current.stage == .preview && (current.isChat || canCopy)
            let canEditHistory = current.historyID != nil && current.followUps.last?.complete == true && canCopy
            let canReplace = canEditHistory || (current.stage == .preview && current.complete && current.allowReplacement
                && current.selection != nil && !demo)
            panel.showResult(AssistantPanel.Result(
                title: current.action?.kind == .translation ? "Translation" : current.action?.name ?? "New Chat",
                chatSource: current.isChat ? current.source : nil,
                language: current.target,
                content: current.content,
                followUps: current.followUps,
                notice: current.followUps.last?.notice ?? current.notice,
                isGenerating: generating,
                isReplying: current.stage == .replying,
                generationButton: generationButton,
                copy: canCopy ? { [weak self] in self?.copyResult() } : nil,
                replace: canReplace ? { [weak self] in self?.replaceSelection() } : nil,
                swap: current.target == nil ? nil : { [weak self] in self?.swapLanguages() },
                ask: canAsk ? { [weak self] in self?.askFollowUp($0) ?? false } : nil
            ), at: current.location, using: preferences.value.resultWindow ?? ResultWindowSettings())
        }
    }

    private func floatingPanel() -> AssistantPanel {
        if let panel { return panel }
        let created = AssistantPanel { [weak self] in self?.dismissPanel() }
        panel = created
        return created
    }

    private func stopOperation() {
        operationVersion &+= 1
        generationTask?.cancel()
        generationTask = nil
        writeTask?.cancel()
        writeTask = nil
    }

    private func dismissPanel() {
        captureVersion &+= 1
        captureTask?.cancel()
        captureTask = nil
        stopOperation()
        session = nil
        panel?.hide()
    }
}
