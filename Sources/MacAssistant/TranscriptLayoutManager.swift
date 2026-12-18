import AppKit
import QuartzCore

// TextKit clips layout-manager background drawing to the text container.
// Paint in view coordinates so the first bubble can extend into the text inset.
@MainActor
final class TranscriptTextView: NSTextView {
    override func draw(_ dirtyRect: NSRect) {
        if let layout = layoutManager as? TranscriptLayoutManager, let container = textContainer {
            let origin = textContainerOrigin
            let area = dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y)
                .insetBy(dx: 0, dy: -TranscriptLayoutManager.verticalPadding)
            let glyphs = layout.glyphRange(forBoundingRect: area, in: container)
            layout.drawQuestions(forGlyphRange: glyphs, at: origin)
        }
        super.draw(dirtyRect)
    }
}

@MainActor
final class TranscriptLayoutManager: StreamingLayoutManager {
    static let question = NSAttributedString.Key("MacAssistant.FollowUpQuestion")
    private let questionFont: NSFont
    private static let horizontalPadding: CGFloat = 16
    static let verticalPadding: CGFloat = 8
    static let messageBlue = NSColor(srgbRed: 0.45, green: 0.58, blue: 0.73, alpha: 1)

    init(bodyFont: NSFont) {
        questionFont = bodyFont
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("Use init(bodyFont:)") }

    func formatQuestion(_ question: String, index: Int, availableWidth: CGFloat) -> NSAttributedString {
        let message = NSMutableAttributedString(string: question + "\n", attributes: [
            .font: questionFont, .foregroundColor: NSColor.white, Self.question: index,
        ])
        applyQuestionStyle(in: message, range: NSRange(location: 0, length: message.length), width: availableWidth)
        return message
    }

    func resizeQuestions(to width: CGFloat) {
        guard let textStorage else { return }
        textStorage.beginEditing()
        textStorage.enumerateAttribute(Self.question, in: NSRange(location: 0, length: textStorage.length)) { index, range, _ in
            guard index != nil else { return }
            applyQuestionStyle(in: textStorage, range: range, width: width)
        }
        textStorage.endEditing()
    }

    private var arriving: (index: Int, progress: CGFloat)?
    private var arrival: Task<Void, Never>?

    func revealQuestion(_ index: Int, in view: NSTextView) {
        arrival?.cancel()
        arriving = nil
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        arriving = (index, 0)
        arrival = Task { @MainActor [weak self, weak view] in
            let start = CACurrentMediaTime()
            while !Task.isCancelled, let self, let view, view.window != nil {
                let t = min(1, (CACurrentMediaTime() - start) / 0.30)
                self.arriving = t < 1 ? (index, 1 - pow(1 - t, 3)) : nil
                view.setNeedsDisplay(view.visibleRect)
                if t >= 1 { break }
                try? await Task.sleep(for: .milliseconds(12))
            }
        }
    }

    // Draw text and fill with the same transform, without a second floating view.
    private func withArrival(_ index: Any?, draw: () -> Void) {
        guard let arriving, index as? Int == arriving.index,
              let context = NSGraphicsContext.current?.cgContext else { return draw() }
        context.saveGState()
        context.translateBy(x: 0, y: 12 * (1 - arriving.progress))
        context.setAlpha(arriving.progress)
        draw()
        context.restoreGState()
    }

    override func drawGlyphs(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        guard arriving != nil, let textStorage, glyphs.length > 0 else {
            return super.drawGlyphs(forGlyphRange: glyphs, at: origin)
        }
        let visible = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        textStorage.enumerateAttribute(Self.question, in: visible) { index, range, _ in
            let run = NSIntersectionRange(glyphs, glyphRange(forCharacterRange: range, actualCharacterRange: nil))
            withArrival(index) { super.drawGlyphs(forGlyphRange: run, at: origin) }
        }
    }

    func drawQuestions(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let textStorage, let container = textContainers.first, glyphsToShow.length > 0 {
            let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            let allText = NSRange(location: 0, length: textStorage.length)
            NSGraphicsContext.saveGraphicsState()
            Self.messageBlue.setFill()
            textStorage.enumerateAttribute(Self.question, in: visible) { index, visibleRange, _ in
                guard index != nil else { return }
                var range = NSRange()
                textStorage.attribute(Self.question, at: visibleRange.location, longestEffectiveRange: &range, in: allText)
                guard let style = textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle else { return }
                let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                guard glyphs.length > 0 else { return }
                let first = lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
                let last = lineFragmentUsedRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
                let left = style.firstLineHeadIndent - Self.horizontalPadding
                let rect = NSRect(x: origin.x + left, y: origin.y + first.minY - Self.verticalPadding,
                                  width: container.containerSize.width - left,
                                  height: last.maxY - first.minY + 2 * Self.verticalPadding)
                let radius = min(rect.height / 2, 21)
                withArrival(index) {
                    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func applyQuestionStyle(in text: NSMutableAttributedString, range: NSRange, width: CGFloat) {
        let string = text.string as NSString
        let lines = string.substring(with: range).split(whereSeparator: \.isNewline)
        let font = questionFont
        let textWidth = lines.map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let bubbleWidth = min(ceil(textWidth) + 1 + 2 * Self.horizontalPadding, min(width * 0.80, 560))
        let style = NSMutableParagraphStyle()
        style.baseWritingDirection = .leftToRight
        style.headIndent = width - bubbleWidth + Self.horizontalPadding
        style.firstLineHeadIndent = style.headIndent
        style.tailIndent = -Self.horizontalPadding
        style.lineSpacing = 3

        let first = string.paragraphRange(for: NSRange(location: range.location, length: 0))
        let last = string.paragraphRange(for: NSRange(location: NSMaxRange(range) - 1, length: 0))
        text.addAttribute(.paragraphStyle, value: style.copy(), range: range)
        style.paragraphSpacing = 23
        text.addAttribute(.paragraphStyle, value: style.copy(), range: last)
        style.paragraphSpacingBefore = 24
        if first != last { style.paragraphSpacing = 0 }
        text.addAttribute(.paragraphStyle, value: style.copy(), range: first)
    }
}
