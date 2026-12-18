import AppKit
import Carbon.HIToolbox

@MainActor
private final class FollowUpEditor: NSTextView {
    var placeholderColor = NSColor.placeholderTextColor
    var placeholder = "Send a message"
    var submit: (() -> Void)?
    var focusChanged: ((Bool) -> Void)?

    override var textContainerOrigin: NSPoint {
        // AppKit rounds the inset down, losing half a point on odd-height lines.
        NSPoint(x: super.textContainerOrigin.x, y: textContainerInset.height)
    }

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
        (placeholder as NSString).draw(at: textContainerOrigin, withAttributes: [
            .font: font, .foregroundColor: placeholderColor,
        ])
    }
}

@MainActor
final class FollowUpComposer: NSView, NSTextViewDelegate {
    static let promptHeight: CGFloat = 38
    private lazy var insertButton = ActionButton(symbol: "plus", label: "Insert clipboard text", pointSize: 15) { [weak self] in
        self?.focus()
        self?.editor.pasteAsPlainText(nil)
    }
    private let minimumHeight = FollowUpComposer.promptHeight
    private let verticalInset: CGFloat = 7
    private let minimumTextInset: CGFloat = 2
    var heightChanged: ((CGFloat) -> Void)?
    private let editor = FollowUpEditor(usingTextLayoutManager: false)
    private let scroll = NSScrollView()
    private lazy var composerHeight = heightAnchor.constraint(equalToConstant: minimumHeight)
    private lazy var sendButton = ActionButton(symbol: "arrow.up.circle.fill", label: "Send question", pointSize: 25) {
        [weak self] in self?.submit()
    }
    private var ask: ((String) -> Bool)?
    private var isFocused = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        editor.placeholderColor = .secondaryLabelColor
        editor.insertionPointColor = .controlAccentColor
        insertButton.isBordered = false
        insertButton.contentTintColor = .labelColor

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
        editor.textContainerInset = NSSize(width: 0, height: minimumTextInset)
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
        for view in [insertButton, scroll, sendButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: minimumHeight),
            composerHeight,
            insertButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            insertButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            scroll.leadingAnchor.constraint(equalTo: insertButton.trailingAnchor, constant: 5),
            scroll.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -7),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: verticalInset),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -verticalInset),
            sendButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            sendButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        updateDraft()
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    override var needsPanelToBecomeKey: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        focus()
        if heightChanged != nil { window?.performDrag(with: event) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        // The empty field is also a drag surface. Preserve native text selection once typing starts.
        if heightChanged != nil, editor.string.isEmpty, let hit, hit.isDescendant(of: scroll) || hit === scroll {
            return self
        }
        return hit
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = Self.promptHeight / 2
        let shape = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.controlBackgroundColor.withAlphaComponent(0.32).setFill()
        shape.fill()
        let rim = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                               xRadius: radius - 0.5, yRadius: radius - 0.5)
        NSColor.labelColor.withAlphaComponent(isFocused ? 0.21 : 0.14).setStroke()
        rim.lineWidth = 1
        rim.stroke()
    }

    override func layout() {
        super.layout()
        updateHeight()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func focus() { window?.makeFirstResponder(editor) }

    func configure(ask: ((String) -> Bool)?, reset: Bool, placeholder: String) {
        editor.placeholder = placeholder
        editor.setAccessibilityLabel(placeholder)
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
        let textHeight = min(max(usedHeight, lineHeight), 4 * lineHeight)
        let height = max(minimumHeight, ceil(textHeight + 2 * (verticalInset + minimumTextInset)))
        // Share a centered line box between the caret, placeholder and typed text.
        let inset = (height - textHeight) / 2 - verticalInset
        if editor.textContainerInset.height != inset {
            editor.textContainerInset = NSSize(width: 0, height: inset)
        }
        if composerHeight.constant != height {
            composerHeight.constant = height
            heightChanged?(height)
        }
    }

    private func updateAppearance() {
        sendButton.contentTintColor = TranscriptLayoutManager.messageBlue
        needsDisplay = true
    }
}
