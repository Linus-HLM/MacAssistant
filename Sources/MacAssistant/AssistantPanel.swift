import AppKit

@MainActor
final class ActionButton: NSButton {
    private let perform: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        perform = action
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        self.action = #selector(invoke)
    }

    convenience init(symbol: String, label: String, pointSize: CGFloat = 12, action: @escaping () -> Void) {
        self.init("", action: action)
        bezelStyle = .circular
        contentTintColor = .secondaryLabelColor
        widthAnchor.constraint(equalToConstant: 30).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        setSymbol(symbol, label: label, pointSize: pointSize)
    }

    required init?(coder: NSCoder) { fatalError("Use init(_:action:)") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setSymbol(_ name: String, label: String, pointSize: CGFloat = 12) {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        imagePosition = .imageOnly
        toolTip = label
        setAccessibilityLabel(label)
    }

    @objc private func invoke() { perform() }
}

@MainActor
private final class AssistantWindow: NSPanel {
    var dismiss: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { dismiss?() }
}

@MainActor
final class AssistantPanel: NSObject, NSWindowDelegate {
    struct Location {
        let anchor: CGRect
    }

    struct Result {
        let title: String
        let language: TranslationLanguage?
        let content: ModelContent
        let followUps: [FollowUpTurn]
        let notice: String
        let isGenerating: Bool
        let isReplying: Bool
        let generationButton: ActionButton?
        let copy: (() -> Void)?
        let replace: (() -> Void)?
        let swap: (() -> Void)?
        let ask: ((String) -> Bool)?
    }

    let window: NSPanel
    private let dismissAction: () -> Void
    private var resultView: AssistantResultView?
    private var actionsMenu: NSMenu?
    private var selectedAction: UUID?

    var isShowingActions: Bool { actionsMenu != nil }

    init(dismiss: @escaping () -> Void) {
        dismissAction = dismiss
        let floating = AssistantWindow(
            contentRect: CGRect(x: 0, y: 0, width: 260, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        floating.dismiss = dismiss
        floating.isReleasedWhenClosed = false
        floating.isOpaque = false
        floating.backgroundColor = .clear
        floating.hasShadow = true
        floating.level = .floating
        floating.becomesKeyOnlyIfNeeded = true
        floating.hidesOnDeactivate = false
        floating.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        floating.setAccessibilityLabel("Mac Assistant")
        window = floating
        super.init()
        window.delegate = self
    }

    func windowWillClose(_ notification: Notification) { dismissAction() }

    func showActions(_ actions: [TextAction], at location: Location) -> UUID? {
        guard actionsMenu == nil, !actions.isEmpty else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for action in actions {
            let item = NSMenuItem(title: action.name, action: #selector(selectAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action.id
            item.image = NSImage(systemSymbolName: action.symbolName, accessibilityDescription: nil)
            menu.addItem(item)
        }

        actionsMenu = menu
        defer {
            actionsMenu = nil
            selectedAction = nil
        }
        let point = NSPoint(x: location.anchor.minX, y: location.anchor.minY - 3)
        guard menu.popUp(positioning: nil, at: point, in: nil) else { return nil }
        return selectedAction
    }

    func showLanguageChoice(at location: Location, choose: @escaping (TranslationLanguage) -> Void) {
        let row = horizontal()
        let chinese = ActionButton("Chinese") { choose(.chinese) }
        row.addArrangedSubview(titleLabel("Translation"))
        row.addArrangedSubview(chinese)
        row.addArrangedSubview(ActionButton("English") { choose(.english) })
        row.addArrangedSubview(closeButton())
        present(row, at: location, first: chinese)
    }

    func showNotice(
        _ notice: String,
        at location: Location,
        button: ActionButton? = nil
    ) {
        let column = vertical()
        let header = horizontal()
        let text = NSTextField(wrappingLabelWithString: notice)
        text.preferredMaxLayoutWidth = 285
        header.addArrangedSubview(text)
        header.addArrangedSubview(closeButton())
        column.addArrangedSubview(header)
        if let button { column.addArrangedSubview(button) }
        present(column, at: location, first: button)
    }

    func showResult(_ result: Result, at location: Location, using settings: ResultWindowSettings) {
        if let resultView {
            window.title = result.title
            resultView.show(result)
            if !window.isVisible {
                window.makeKeyAndOrderFront(nil)
            }
            return
        }

        let topLeft = window.isVisible ? CGPoint(x: window.frame.minX, y: window.frame.maxY) : nil
        let view = AssistantResultView(glassFraction: settings.glassFraction, dismiss: dismissAction)
        view.show(result)
        resultView = view
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel]
        window.title = result.title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = .clear
        window.isOpaque = false
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        window.isMovableByWindowBackground = true
        let maximum = window.contentRect(forFrameRect: visibleFrame(at: location, topLeft: topLeft))
        window.contentMinSize = CGSize(width: min(CGFloat(ResultWindowSettings.minimumWidth), maximum.width),
                                       height: min(CGFloat(ResultWindowSettings.minimumHeight), maximum.height))
        window.contentView = view
        let preferred = settings.contentSize
        let size = CGSize(width: min(preferred.width, maximum.width), height: min(preferred.height, maximum.height))
        position(contentSize: size, at: location, topLeft: topLeft)
        window.makeKeyAndOrderFront(nil)
        view.animateAppearance()
    }

    func update(content: ModelContent, followUps: [FollowUpTurn]) {
        resultView?.update(content: content, followUps: followUps)
    }

    func update(notice: String) { resultView?.update(notice: notice) }

    func confirmCopy() { resultView?.confirmCopy() }

    func hide() {
        actionsMenu?.cancelTrackingWithoutAnimation()
        window.orderOut(nil)
        window.contentView = nil
        resultView = nil
    }

    @objc private func selectAction(_ sender: NSMenuItem) {
        guard let actionsMenu, sender.menu === actionsMenu else { return }
        selectedAction = sender.representedObject as? UUID
    }

    private func present(_ view: NSView, at location: Location, first: NSView?) {
        resultView = nil
        window.contentMinSize = .zero
        window.styleMask = [.borderless, .nonactivatingPanel]
        window.title = ""
        window.backgroundColor = .clear
        window.isOpaque = false
        window.isMovableByWindowBackground = true
        let padding: CGFloat = 10
        let content = NSVisualEffectView()
        content.material = .popover
        content.blendingMode = .behindWindow
        content.state = .active
        content.wantsLayer = true
        content.layer?.cornerRadius = 10
        content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: padding),
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -padding),
            view.topAnchor.constraint(equalTo: content.topAnchor, constant: padding),
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -padding),
        ])
        window.contentView = content
        position(contentSize: content.fittingSize, at: location)
        window.makeKeyAndOrderFront(nil)
        if let first { window.makeFirstResponder(first) }
    }

    private func position(contentSize: CGSize, at location: Location, topLeft: CGPoint? = nil) {
        let screen = visibleFrame(at: location, topLeft: topLeft)
        let preferredFrame = window.frameRect(forContentRect: CGRect(origin: .zero, size: contentSize))
        let size = CGSize(width: min(preferredFrame.width, screen.width),
                          height: min(preferredFrame.height, screen.height))
        let anchor = location.anchor
        let preferredY = anchor.minY - size.height - 9
        let positionY = preferredY >= screen.minY ? preferredY : anchor.maxY + 9
        let x = topLeft?.x ?? anchor.midX - size.width / 2
        let y = topLeft.map { $0.y - size.height } ?? positionY
        let frame = CGRect(
            x: max(screen.minX, min(x, screen.maxX - size.width)),
            y: max(screen.minY, min(y, screen.maxY - size.height)),
            width: size.width, height: size.height
        ).integral
        window.setFrame(frame, display: true)
    }

    private func visibleFrame(at location: Location, topLeft: CGPoint?) -> CGRect {
        let anchor = topLeft.map { CGRect(x: $0.x + 2, y: $0.y - 2, width: 1, height: 1) } ?? location.anchor
        return screen(at: anchor).insetBy(dx: 7, dy: 7)
    }

    private func screen(at anchor: CGRect) -> CGRect {
        let anchorPoint = CGPoint(x: anchor.midX, y: anchor.midY)
        if let visible = (NSScreen.screens.first { $0.frame.contains(anchorPoint) } ?? NSScreen.main)?.visibleFrame,
           !visible.isInfinite, visible.width > 14, visible.height > 14 {
            return visible
        }
        return CGRect(x: 0, y: 0, width: 800, height: 550)
    }

    private func closeButton() -> ActionButton {
        ActionButton(symbol: "xmark", label: "Close", action: dismissAction)
    }

    private func titleLabel(_ title: String) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        return field
    }

    private func horizontal() -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private func vertical() -> NSStackView {
        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        return column
    }
}
