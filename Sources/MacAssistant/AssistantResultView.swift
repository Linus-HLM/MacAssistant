import AppKit
import QuartzCore

@MainActor
final class AssistantResultView: NSVisualEffectView {
    private enum Row: Int {
        case header, quote, answer, thinkingHeader, thinkingText, replyWaiting, notice, footer
    }

    private let heading = NSTextField(labelWithString: "")
    private let noticeLabel = NSTextField(wrappingLabelWithString: "")
    private let generationControls = NSStackView()
    private let body = NSView()
    private let waiting = ResultWaitingView()
    private let replyWaiting = ResultWaitingView(label: "Preparing reply", dots: true)
    private let thinkingBox = NSBox()
    private let thinking = StreamingTextView(fontSize: 13, color: .secondaryLabelColor, inset: 9)
    private let answer = StreamingTextView(fontSize: 16, color: .labelColor, inset: 0, markdown: true)
    private let closeButton: ActionButton
    static let sideInset: CGFloat = 12
    static let bottomInset: CGFloat = 11
    private let composer: FollowUpComposer
    private let viewport = NSView()
    private var expansion: Task<Void, Never>?
    private lazy var gridHeight = grid.heightAnchor.constraint(equalToConstant: 0)
    private lazy var gridStart = grid.topAnchor.constraint(equalTo: viewport.topAnchor)
    private lazy var gridEnd = grid.bottomAnchor.constraint(equalTo: viewport.bottomAnchor)
    private let quoteBox = NSBox()
    private let quoteText = NSTextView()
    private lazy var swapButton = ActionButton(symbol: "arrow.left.arrow.right", label: "Swap languages") {
        [weak self] in self?.swapAction?()
    }
    private lazy var copyButton = ActionButton(symbol: "doc.on.doc", label: "Copy result") {
        [weak self] in self?.copyAction?()
    }
    private lazy var replaceButton = ActionButton("Replace Selection") { [weak self] in self?.replaceAction?() }
    private lazy var disclosure = ActionButton("Model thinking") { [weak self] in self?.toggleThinking() }
    private lazy var grid = makeGrid()
    private lazy var leftEdge = viewport.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.sideInset)
    private lazy var rightEdge = viewport.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.sideInset)
    private lazy var topEdge = viewport.topAnchor.constraint(equalTo: topAnchor, constant: 16)
    private lazy var inputBottom = composer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.bottomInset)
    private lazy var gridBottom = viewport.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.bottomInset)
    private lazy var gridAboveComposer = viewport.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -9)
    private lazy var thinkingHeight = thinkingBox.heightAnchor.constraint(equalToConstant: 102)
    private lazy var minimumThinkingHeight = thinkingBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 30)
    private var swapAction: (() -> Void)?
    private var copyAction: (() -> Void)?
    private var replaceAction: (() -> Void)?
    private var copyFeedback: Task<Void, Never>?
    private var showingThinking = true
    private var hasThinking = false
    private var hasAnswer = false
    private var hasActiveAnswer = false
    private var generating = false
    private var replying = false
    private var displayedTurnCount = 0

    init(glassFraction: CGFloat, composer: FollowUpComposer? = nil, dismiss: @escaping () -> Void) {
        self.composer = composer ?? FollowUpComposer()
        closeButton = ActionButton(symbol: "xmark", label: "Close (Esc)", action: dismiss)
        super.init(frame: .zero)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 27
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor

        heading.font = .systemFont(ofSize: 20, weight: .semibold)
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noticeLabel.font = .systemFont(ofSize: 12)
        noticeLabel.textColor = .secondaryLabelColor
        noticeLabel.maximumNumberOfLines = 3
        noticeLabel.preferredMaxLayoutWidth = 310

        disclosure.isBordered = false
        disclosure.alignment = .left
        disclosure.imagePosition = .imageLeading
        disclosure.font = .systemFont(ofSize: 12, weight: .semibold)
        disclosure.contentTintColor = .secondaryLabelColor
        updateDisclosure()

        thinkingBox.boxType = .custom
        thinkingBox.borderWidth = 0
        thinkingBox.cornerRadius = 12
        thinkingBox.fillColor = NSColor.labelColor.withAlphaComponent(0.06)
        thinkingBox.contentViewMargins = .zero
        thinkingBox.contentView = thinking
        thinkingBox.setContentHuggingPriority(.defaultLow, for: .vertical)
        thinking.documentView?.setAccessibilityLabel("Model thinking")
        thinkingHeight.priority = .defaultLow
        minimumThinkingHeight.priority = .defaultHigh

        let tint = NSBox()
        tint.boxType = .custom
        tint.borderWidth = 0
        tint.fillColor = .windowBackgroundColor
        tint.alphaValue = 1 - glassFraction
        replyWaiting.setContentHuggingPriority(.fittingSizeCompression, for: .vertical)
        pin(tint, in: self)
        pin(answer, in: body)
        pin(waiting, in: body)
        configureQuote()
        viewport.wantsLayer = true
        viewport.layer?.masksToBounds = true
        viewport.translatesAutoresizingMaskIntoConstraints = false
        addSubview(viewport)
        viewport.addSubview(grid)
        addSubview(self.composer)
        let composer = self.composer
        grid.translatesAutoresizingMaskIntoConstraints = false
        composer.translatesAutoresizingMaskIntoConstraints = false
        composer.isHidden = true
        NSLayoutConstraint.activate([
            leftEdge,
            rightEdge,
            topEdge,
            gridBottom,
            grid.leadingAnchor.constraint(equalTo: viewport.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: viewport.trailingAnchor),
            gridStart,
            gridEnd,
            composer.leadingAnchor.constraint(equalTo: viewport.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: viewport.trailingAnchor),
            inputBottom,
        ])
    }

    required init?(coder: NSCoder) { fatalError("Use init(glassFraction:dismiss:)") }

    func expand(from start: CGRect, toHeight finalHeight: CGFloat) {
        guard let window else { return }
        maskImage = AssistantPanel.roundedMask(radius: 27)
        // Grow the margins with the window so the editor never moves in screen coordinates.
        let top = topEdge.constant
        let gap = -gridAboveComposer.constant
        let travel = finalHeight - FollowUpComposer.promptHeight - Self.bottomInset - top - gap
        let header = grid.cell(atColumnIndex: 0, rowIndex: Row.header.rawValue).contentView
        // Reveal the question first, then make room for the header as it fades in.
        let headerSpace = grid.row(at: Row.header.rawValue).height + grid.rowSpacing
        gridStart.constant = -headerSpace
        header?.alphaValue = 0
        let draftExtra = max(0, start.height - FollowUpComposer.promptHeight)
        gridEnd.isActive = false
        gridHeight.constant = travel
        gridHeight.isActive = true
        leftEdge.constant = 0
        rightEdge.constant = 0
        inputBottom.constant = 0
        topEdge.constant = 0
        gridAboveComposer.constant = 0
        layoutSubtreeIfNeeded()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        expansion = Task { @MainActor [weak self, weak window] in
            var previous = CACurrentMediaTime()
            var elapsed: TimeInterval = 0
            while !Task.isCancelled, let self, let window, window.contentView === self {
                // A delayed first draw should not skip the entire transition.
                let now = CACurrentMediaTime()
                elapsed += min(now - previous, 1.0 / 30)
                previous = now
                let t = reduceMotion ? 1 : min(1, elapsed / 0.46)
                // Critically damped lift with a long, non-overshooting finish.
                let progress = (1 - (1 + 7 * t) * exp(-7 * t)) / (1 - 8 * exp(-7.0))
                let side = round(Self.sideInset * progress)
                let bottom = round(Self.bottomInset * progress)
                self.gridStart.constant = -round(headerSpace * (1 - progress))
                self.leftEdge.constant = side
                self.rightEdge.constant = -side
                self.inputBottom.constant = -bottom
                self.topEdge.constant = round(top * progress)
                self.gridAboveComposer.constant = -round(gap * progress)
                let height = FollowUpComposer.promptHeight + bottom + self.topEdge.constant
                    - self.gridAboveComposer.constant + round(draftExtra + (travel - draftExtra) * progress)
                let frame = CGRect(x: start.minX - side, y: start.minY - bottom,
                                   width: start.width + 2 * side, height: height)
                header?.alphaValue =
                    min(1, max(0, (t - 0.58) / 0.36))
                window.setFrame(frame, display: false)
                self.layoutSubtreeIfNeeded()
                if t >= 1 {
                    self.gridHeight.isActive = false
                    self.gridEnd.isActive = true
                    window.contentMinSize = CGSize(width: ResultWindowSettings.minimumWidth,
                                                   height: ResultWindowSettings.minimumHeight)
                    window.invalidateShadow()
                    self.expansion = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            expansion?.cancel()
            expansion = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func focusComposer() { composer.focus() }

    private func configureQuote() {
        quoteBox.boxType = .custom
        quoteBox.borderWidth = 0
        quoteBox.cornerRadius = 12
        quoteBox.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.075)
        quoteBox.contentViewMargins = .zero
        let content = NSView()
        quoteBox.contentView = content
        let mark = NSImageView()
        mark.image = NSImage(systemSymbolName: "quote.opening", accessibilityDescription: "Quoted text")
        mark.contentTintColor = .controlAccentColor
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        quoteText.isEditable = false
        quoteText.drawsBackground = false
        quoteText.font = .systemFont(ofSize: 14)
        quoteText.textColor = .secondaryLabelColor
        quoteText.autoresizingMask = [.width]
        quoteText.isVerticallyResizable = true
        quoteText.textContainer?.widthTracksTextView = true
        quoteText.setAccessibilityLabel("Selected text")
        scroll.documentView = quoteText
        for view in [mark, scroll] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            mark.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            mark.topAnchor.constraint(equalTo: content.topAnchor, constant: 11),
            mark.widthAnchor.constraint(equalToConstant: 16),
            scroll.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 9),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -9),
        ])
    }

    func animateAppearance() { fadeIn(self) }

    func show(_ result: AssistantPanel.Result) {
        let quote = result.chatSource ?? ""
        let firstMessage = result.chatSource != nil && result.followUps.isEmpty
        heading.stringValue = result.chatSource != nil && !firstMessage ? "Chat" : result.title
        let quoteRow = grid.row(at: Row.quote.rawValue)
        quoteRow.isHidden = quote.isEmpty
        if !quote.isEmpty {
            quoteRow.height = firstMessage ? 84 : 54
            if quoteText.string != quote {
                quoteText.string = quote
                quoteText.scrollToBeginningOfDocument(nil)
            }
        }
        answer.documentView?.setAccessibilityLabel(result.title)
        swapAction = result.swap
        swapButton.isHidden = result.swap == nil
        swapButton.toolTip = result.language.map { "Translate to \($0.opposite.rawValue)" }
        copyAction = result.copy
        copyButton.isHidden = result.copy == nil
        copyFeedback?.cancel()
        showCopyIcon(copied: false)
        replaceAction = result.replace
        replaceButton.title = result.chatSource == nil ? "Replace Selection" : "Review History Edit…"
        grid.row(at: Row.footer.rawValue).isHidden = result.replace == nil

        generating = result.isGenerating
        replying = result.isReplying
        let hideComposer = result.ask == nil && !replying
        if composer.isHidden != hideComposer {
            composer.isHidden = hideComposer
            if hideComposer {
                gridAboveComposer.isActive = false
                gridBottom.isActive = true
            } else {
                gridBottom.isActive = false
                gridAboveComposer.isActive = true
            }
        }
        let placeholder = firstMessage && !quote.isEmpty ? "Ask about the selection…" : "Send a message"
        composer.configure(ask: result.ask, reset: generating && !replying, placeholder: placeholder)

        for button in generationControls.arrangedSubviews {
            generationControls.removeArrangedSubview(button)
            button.removeFromSuperview()
        }
        if let button = result.generationButton { generationControls.addArrangedSubview(button) }
        generationControls.isHidden = result.generationButton == nil
        update(content: result.content, followUps: result.followUps)
        update(notice: result.notice)
    }

    func update(content: ModelContent, followUps: [FollowUpTurn]) {
        let followConversation = followUps.count > displayedTurnCount || (!followUps.isEmpty && answer.isFollowingOutput)
        let visibleCharacter = CharacterSet.whitespacesAndNewlines.inverted
        let active = followUps.last?.content ?? content
        let isThinking = active.text.rangeOfCharacter(from: visibleCharacter) == nil
        thinking.setText(active.thinking, streaming: generating && showingThinking && isThinking)
        answer.setText(content.text, followUps: followUps, streaming: generating)
        hasActiveAnswer = answer.hasVisibleResponse
        hasAnswer = !followUps.isEmpty || hasActiveAnswer
        hasThinking = active.thinkingWasTruncated || thinking.hasVisibleResponse
        updateContentLayout()
        let title = generating && !hasActiveAnswer ? "Thinking…" : "Model thinking"
        let disclosureTitle = active.thinkingWasTruncated ? title + " (truncated)" : title
        if disclosure.title != disclosureTitle { disclosure.title = disclosureTitle }
        if followConversation {
            layoutSubtreeIfNeeded()
            answer.scrollToEnd()
        }
        displayedTurnCount = followUps.count
    }

    func update(notice: String) {
        if noticeLabel.stringValue != notice {
            noticeLabel.stringValue = notice
            noticeLabel.toolTip = notice
        }
        let row = grid.row(at: Row.notice.rawValue)
        if row.isHidden != notice.isEmpty { row.isHidden = notice.isEmpty }
    }

    func confirmCopy() {
        copyFeedback?.cancel()
        showCopyIcon(copied: true)
        fadeIn(copyButton)
        copyFeedback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.3))
            guard !Task.isCancelled else { return }
            self?.showCopyIcon(copied: false)
        }
    }

    private func showCopyIcon(copied: Bool) {
        copyButton.setSymbol(copied ? "checkmark" : "doc.on.doc", label: copied ? "Copied" : "Copy result")
        copyButton.contentTintColor = copied ? .controlAccentColor : .secondaryLabelColor
    }

    private func toggleThinking() {
        showingThinking.toggle()
        if !showingThinking { thinking.finishFading() }
        updateContentLayout()
        updateDisclosure()
    }

    private func updateContentLayout() {
        let expanded = hasThinking && showingThinking
        let hideAnswer = expanded && !hasAnswer
        let hideThinkingHeader = !hasThinking
        let hideThinking = !expanded
        let isWaiting = generating && !hasAnswer && !expanded
        let isWaitingForReply = replying && !hasActiveAnswer && !expanded
        waiting.setVisible(isWaiting)
        replyWaiting.setVisible(isWaitingForReply)
        let replyWaitingRow = grid.row(at: Row.replyWaiting.rawValue)
        if replyWaitingRow.isHidden == isWaitingForReply {
            replyWaitingRow.isHidden = !isWaitingForReply
        }
        if answer.isHidden != isWaiting { answer.isHidden = isWaiting }
        let answerRow = grid.row(at: Row.answer.rawValue)
        let thinkingHeader = grid.row(at: Row.thinkingHeader.rawValue)
        let thinkingRow = grid.row(at: Row.thinkingText.rawValue)
        if answerRow.isHidden != hideAnswer { answerRow.isHidden = hideAnswer }
        if thinkingHeader.isHidden != hideThinkingHeader { thinkingHeader.isHidden = hideThinkingHeader }
        if thinkingRow.isHidden != hideThinking { thinkingRow.isHidden = hideThinking }
        let fixThinkingHeight = expanded && hasAnswer
        if thinkingHeight.isActive != fixThinkingHeight {
            thinkingHeight.isActive = fixThinkingHeight
            minimumThinkingHeight.isActive = fixThinkingHeight
        }
    }

    private func updateDisclosure() {
        let label = showingThinking ? "Hide model thinking" : "Show model thinking"
        let symbol = showingThinking ? "chevron.down" : "chevron.right"
        disclosure.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        disclosure.setAccessibilityLabel(label)
        disclosure.toolTip = label
    }

    private func makeGrid() -> NSGridView {
        generationControls.orientation = .horizontal
        generationControls.alignment = .centerY
        let header = Self.makeRow([heading, NSView(), generationControls, swapButton, copyButton, closeButton])
        let footer = Self.makeRow([NSView(), replaceButton])
        let layout = NSGridView(views: [
            [header], [quoteBox], [body], [disclosure], [thinkingBox], [replyWaiting], [noticeLabel], [footer],
        ])
        layout.column(at: 0).xPlacement = .fill
        layout.row(at: Row.header.rawValue).height = 32
        layout.row(at: Row.replyWaiting.rawValue).height = 20
        layout.row(at: Row.replyWaiting.rawValue).yPlacement = .fill
        layout.row(at: Row.quote.rawValue).yPlacement = .fill
        layout.row(at: Row.thinkingText.rawValue).yPlacement = .fill
        layout.row(at: Row.answer.rawValue).yPlacement = .fill
        layout.row(at: Row.replyWaiting.rawValue).yPlacement = .fill
        layout.rowSpacing = 9
        let minimumAnswerHeight = body.heightAnchor.constraint(greaterThanOrEqualToConstant: 62)
        minimumAnswerHeight.priority = .dragThatCannotResizeWindow
        minimumAnswerHeight.isActive = true
        return layout
    }

    private func pin(_ view: NSView, in container: NSView) {
        container.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    private static func makeRow(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private func fadeIn(_ view: NSView) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = 0.18
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "fadeIn")
    }
}

@MainActor
private final class StreamingTextView: NSScrollView {
    private let textView = TranscriptTextView(usingTextLayoutManager: false)
    private let textLayout: StreamingLayoutManager
    private let textAttributes: [NSAttributedString.Key: Any]
    private let renderer: MarkdownRenderer?
    private var source = ""
    private var followUps: [FollowUpTurn] = []
    private var replyRenderers: [MarkdownRenderer] = []
    private var lastTranscriptWidth: CGFloat = 0
    private var responseStart = 0
    private var streaming = false

    init(fontSize: CGFloat, color: NSColor, inset: CGFloat, markdown: Bool = false) {
        let font = NSFont.systemFont(ofSize: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        textAttributes = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        renderer = markdown ? MarkdownRenderer(font: font, color: color, paragraph: paragraph) : nil
        textLayout = markdown ? TranscriptLayoutManager(bodyFont: font) : StreamingLayoutManager()
        super.init(frame: .zero)

        borderType = .noBorder
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        wantsLayer = true
        setContentHuggingPriority(.defaultLow, for: .vertical)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = markdown
        textView.importsGraphics = false
        textView.linkTextAttributes = [.underlineStyle: NSUnderlineStyle.single.rawValue]
        textView.drawsBackground = false
        textView.font = font
        textView.textColor = color
        // TextKit ignores paragraphSpacingBefore at the start of a document.
        let verticalInset = markdown ? TranscriptLayoutManager.verticalPadding + 5 : 5
        textView.textContainerInset = NSSize(width: inset, height: verticalInset)
        textView.autoresizingMask = [.width]
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = textView.maxSize
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.replaceLayoutManager(textLayout)
        documentView = textView
        NotificationCenter.default.addObserver(self, selector: #selector(updateReadingPosition),
            name: NSScrollView.didLiveScrollNotification, object: self)
    }

    required init?(coder: NSCoder) { fatalError("Use init(fontSize:color:inset:markdown:)") }

    func setText(_ text: String, followUps: [FollowUpTurn] = [], streaming: Bool) {
        guard let storage = textView.textStorage else { return }
        let wasStreaming = self.streaming
        self.streaming = streaming
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion { finishFading() }
        let changed = !source.utf16.elementsEqual(text.utf16) || self.followUps != followUps
        guard changed || wasStreaming != streaming else { return }

        let follow = isFollowingOutput
        let readingPosition = contentView.bounds.origin
        var revealFrom = textLayout.revealedLength
        if changed {
            if self.followUps.count != followUps.count {
                finishFading()
                if followUps.count > self.followUps.count, let layout = textLayout as? TranscriptLayoutManager {
                    layout.revealQuestion(followUps.count - 1, in: textView)
                }
            }
            source = text
            self.followUps = followUps
            let rendered = renderText(text, followUps: followUps)
            let oldLength = storage.length
            let shared = zip(storage.string.utf16, rendered.string.utf16).prefix { $0 == $1 }.count
            revealFrom = min(revealFrom, shared)
            let previous = NSRange(location: 0, length: oldLength)
            if shared == oldLength, oldLength == 0 || storage.isEqual(to: rendered.attributedSubstring(from: previous)) {
                let appended = NSRange(location: oldLength, length: rendered.length - oldLength)
                if appended.length > 0 { storage.append(rendered.attributedSubstring(from: appended)) }
            } else {
                if shared < oldLength { finishFading() }
                let selection = textView.selectedRange()
                storage.setAttributedString(rendered)
                if NSMaxRange(selection) <= shared { textView.setSelectedRange(selection) }
            }
        }
        if (streaming || wasStreaming) && !reduceMotion {
            let active = followUps.last?.content.text ?? text
            textLayout.revealLines(from: max(responseStart, revealFrom),
                                   includeLastLine: !streaming || active.last?.isNewline == true)
        } else {
            finishFading()
        }
        if follow {
            scrollToEnd()
        } else if contentView.bounds.origin != readingPosition {
            contentView.scroll(to: readingPosition)
            reflectScrolledClipView(contentView)
        }
    }

    var hasVisibleResponse: Bool {
        let end = textLayout.revealedLength
        guard end > responseStart else { return false }
        let range = NSRange(location: responseStart, length: end - responseStart)
        return (textView.string as NSString).rangeOfCharacter(from: .whitespacesAndNewlines.inverted,
                                                              options: [], range: range).location != NSNotFound
    }

    private var readingHistory = false

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        updateReadingPosition()
    }

    @objc private func updateReadingPosition() {
        readingHistory = contentView.bounds.maxY < textView.bounds.maxY - 2
    }

    var isFollowingOutput: Bool {
        guard !readingHistory else { return false }
        let length = textView.textStorage?.length ?? 0
        let bottomTolerance: CGFloat = textLayout.revealedLength < length ? 24 : 3
        return textView.selectedRange().length == 0
            && (textLayout.revealedLength == 0 || contentView.bounds.maxY >= textView.bounds.maxY - bottomTolerance)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let follow = documentView === textView && newSize != frame.size && isFollowingOutput
        super.setFrameSize(newSize)
        if follow { scrollToEnd() }
    }

    override func tile() {
        super.tile()
        let width = transcriptWidth
        guard width != lastTranscriptWidth else { return }
        lastTranscriptWidth = width
        if !followUps.isEmpty, let layout = textView.layoutManager as? TranscriptLayoutManager {
            layout.resizeQuestions(to: width)
        }
    }

    private var transcriptWidth: CGFloat {
        let width = contentSize.width
        return width > 0 ? width : CGFloat(ResultWindowSettings.minimumWidth - Int(2 * AssistantResultView.sideInset))
    }

    func scrollToEnd() {
        readingHistory = false
        let end = textLayout.revealedLength
        if end == textView.textStorage?.length {
            textView.scrollRangeToVisible(NSRange(location: end, length: 0))
        } else if end > 0 {
            let range = (textView.string as NSString).rangeOfComposedCharacterSequence(at: end - 1)
            textView.scrollRangeToVisible(range)
        }
    }

    private func renderText(_ text: String, followUps: [FollowUpTurn]) -> NSAttributedString {
        responseStart = 0
        guard let renderer, let transcriptLayout = textLayout as? TranscriptLayoutManager else {
            return NSAttributedString(string: text, attributes: textAttributes)
        }
        let initial = renderer.render(text)
        if replyRenderers.count > followUps.count {
            replyRenderers.removeLast(replyRenderers.count - followUps.count)
        }
        guard !followUps.isEmpty else { return initial }

        let transcript = NSMutableAttributedString(attributedString: initial)
        let spacing = NSMutableParagraphStyle()
        spacing.paragraphSpacingBefore = 12
        spacing.paragraphSpacing = 4
        let speakerAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: spacing,
        ]
        for (index, turn) in followUps.enumerated() {
            if index == replyRenderers.count { replyRenderers.append(renderer.separateDocument()) }
            if transcript.length > 0, !transcript.string.hasSuffix("\n") {
                transcript.append(NSAttributedString(string: "\n", attributes: textAttributes))
            }
            transcript.append(transcriptLayout.formatQuestion(turn.question, index: index, availableWidth: transcriptWidth))
            if !turn.content.text.isEmpty {
                if index == followUps.count - 1 { responseStart = transcript.length }
                transcript.append(replyRenderers[index].render(turn.content.text))
            } else if index == followUps.count - 1 {
                responseStart = transcript.length
            }
            if index < followUps.count - 1, !turn.notice.isEmpty {
                transcript.append(NSAttributedString(string: "\n" + turn.notice + "\n", attributes: speakerAttributes))
            }
        }
        return transcript
    }

    func finishFading() { textLayout.finishFading() }
}
