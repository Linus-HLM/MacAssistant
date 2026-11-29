import AppKit

@MainActor
final class TranscriptLayoutManager: StreamingLayoutManager {
    static let question = NSAttributedString.Key("MacAssistant.FollowUpQuestion")
    private let questionFont: NSFont
    private static let horizontalPadding: CGFloat = 12
    private static let verticalPadding: CGFloat = 7

    init(bodyFont: NSFont) {
        questionFont = bodyFont
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("Use init(bodyFont:)") }

    func formatQuestion(_ question: String, index: Int, availableWidth: CGFloat) -> NSAttributedString {
        let message = NSMutableAttributedString(string: question + "\n", attributes: [
            .font: questionFont, .foregroundColor: NSColor.labelColor, Self.question: index,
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

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let textStorage, let container = textContainers.first, glyphsToShow.length > 0 {
            let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            let allText = NSRange(location: 0, length: textStorage.length)
            NSGraphicsContext.saveGraphicsState()
            NSColor.labelColor.withAlphaComponent(0.09).setFill()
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
                NSBezierPath(roundedRect: rect, xRadius: 13, yRadius: 13).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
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
        style.paragraphSpacing = 10
        text.addAttribute(.paragraphStyle, value: style.copy(), range: last)
        style.paragraphSpacingBefore = 19
        if first != last { style.paragraphSpacing = 0 }
        text.addAttribute(.paragraphStyle, value: style.copy(), range: first)
    }
}
