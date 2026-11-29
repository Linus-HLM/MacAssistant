import AppKit
import Carbon.HIToolbox

@MainActor
private final class FollowUpEditor: NSTextView {
    var submit: (() -> Void)?
    var focusChanged: ((Bool) -> Void)?

    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        focusChanged?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focusChanged?(false)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(), event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            switch modifiers {
            case []:
                submit?()
                return
            case .shift:
                insertNewline(nil)
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let font else { return }
        ("Ask a follow-up…" as NSString).draw(at: textContainerOrigin, withAttributes: [
            .font: font, .foregroundColor: NSColor.placeholderTextColor,
        ])
    }
}

@MainActor
final class FollowUpComposer: NSView, NSTextViewDelegate {
    private let minimumHeight: CGFloat = 42
    private let verticalInset: CGFloat = 7
    private let editor = FollowUpEditor(usingTextLayoutManager: false)
    private let scroll = NSScrollView()
    private lazy var composerHeight = heightAnchor.constraint(equalToConstant: minimumHeight)
    private lazy var sendButton = ActionButton(symbol: "arrow.up.circle.fill", label: "Send question", pointSize: 23) {
        [weak self] in self?.submit()
    }
    private var ask: ((String) -> Bool)?
    private var isFocused = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        editor.font = .systemFont(ofSize: 14)
        editor.textColor = .labelColor
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.containerSize = editor.maxSize
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainerInset = NSSize(width: 0, height: 2)
        editor.setAccessibilityLabel("Follow-up question")
        editor.delegate = self
        editor.submit = { [weak self] in self?.submit() }
        editor.focusChanged = { [weak self] focused in
            self?.isFocused = focused
            self?.updateAppearance()
        }

        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = editor

        sendButton.isBordered = false
        sendButton.toolTip = "Send question (Return)"
        // Leave room for the answer when the desired editor height does not fit.
        composerHeight.priority = NSLayoutConstraint.Priority(rawValue: 480)
        for view in [scroll, sendButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: minimumHeight),
            composerHeight,
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            scroll.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -7),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: verticalInset),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -verticalInset),
            sendButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            sendButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        updateDraft()
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    override var needsPanelToBecomeKey: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(editor) }

    override func layout() {
        super.layout()
        updateHeight()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func configure(ask: ((String) -> Bool)?, reset: Bool) {
        self.ask = ask
        if reset { clearDraft() } else { updateDraft() }
    }

    func textDidChange(_ notification: Notification) { updateDraft() }

    private var question: String { editor.string.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func submit() {
        let draft = question
        guard !editor.hasMarkedText(), !draft.isEmpty, ask?(draft) == true else { return }
        clearDraft()
    }

    private func clearDraft() {
        if !editor.string.isEmpty {
            editor.string = ""
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
            editor.undoManager?.removeAllActions(withTarget: editor)
        }
        updateDraft()
    }

    private func updateDraft() {
        editor.needsDisplay = true
        sendButton.isEnabled = ask != nil && !question.isEmpty
        updateHeight()
        updateAppearance()
    }

    private func updateHeight() {
        guard let layout = editor.layoutManager, let container = editor.textContainer,
              let font = editor.font, scroll.contentSize.width > 0 else { return }
        layout.ensureLayout(for: container)
        let usedHeight = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentUsedRect.maxY)
        let lineHeight = layout.defaultLineHeight(for: font)
        let insets = 2 * (verticalInset + editor.textContainerInset.height)
        let height = max(minimumHeight, ceil(min(usedHeight, 4 * lineHeight) + insets))
        if composerHeight.constant != height { composerHeight.constant = height }
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let outline = isFocused ? NSColor.controlAccentColor.withAlphaComponent(0.45)
                : NSColor.labelColor.withAlphaComponent(0.13)
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.64).cgColor
            layer?.borderColor = outline.cgColor
            sendButton.contentTintColor = sendButton.isEnabled ? .labelColor : .tertiaryLabelColor
        }
    }
}
