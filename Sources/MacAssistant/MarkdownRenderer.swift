import AppKit

@MainActor
final class MarkdownRenderer {
    private typealias Attributes = [NSAttributedString.Key: Any]
    private typealias Component = PresentationIntent.IntentType

    private struct Block {
        let identity: Int?
        let attributes: Attributes
        let marker: String?
        let isTableCell: Bool
    }

    private final class Table {
        private struct Cell: Hashable {
            let row: Int
            let column: Int
        }

        let native = NSTextTable()
        private var cells: [Cell: NSTextTableBlock] = [:]

        init(columns: Int) {
            native.numberOfColumns = columns
            native.collapsesBorders = true
        }

        func cell(row: Int, column: Int) -> NSTextTableBlock {
            let key = Cell(row: row, column: column)
            if let cached = cells[key] { return cached }
            let block = NSTextTableBlock(table: native, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
            block.setWidth(6, type: .absolute, for: .padding)
            block.setWidth(0.5, type: .absolute, for: .border)
            block.setBorderColor(.separatorColor)
            if row == 0 { block.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07) }
            cells[key] = block
            return block
        }
    }

    private static let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible
    )

    private let font: NSFont
    private let color: NSColor
    private let paragraph: NSParagraphStyle
    private var tables: [Int: Table] = [:]
    private var renderedSource: String?
    private var renderedText = NSAttributedString()

    init(font: NSFont, color: NSColor, paragraph: NSParagraphStyle) {
        self.font = font
        self.color = color
        self.paragraph = paragraph
    }

    func render(_ source: String) -> NSAttributedString {
        if let renderedSource, renderedSource.utf16.elementsEqual(source.utf16) { return renderedText }
        renderedText = renderDocument(source)
        renderedSource = source
        return renderedText
    }

    func separateDocument() -> MarkdownRenderer {
        MarkdownRenderer(font: font, color: color, paragraph: paragraph)
    }

    private func renderDocument(_ source: String) -> NSAttributedString {
        guard let parsed = try? AttributedString(markdown: source, options: Self.options), !parsed.characters.isEmpty else {
            tables.removeAll()
            return NSAttributedString(string: source, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
        }

        let output = NSMutableAttributedString()
        var block: Block?
        var lineEnded = false
        var listItems: Set<Int> = []
        var usedTables: Set<Int> = []
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            if block == nil || block?.identity != components.first?.identity {
                if let block, !lineEnded {
                    output.append(NSAttributedString(string: "\n", attributes: block.attributes))
                }
                block = makeBlock(components, listItems: &listItems, usedTables: &usedTables)
                if let block, let marker = block.marker {
                    output.append(NSAttributedString(string: marker + "\t", attributes: block.attributes))
                }
            }
            guard let block else { continue }
            let intent = run.inlinePresentationIntent ?? []
            let lineBreak = intent.contains(.lineBreak) || intent.contains(.softBreak)
            let text = lineBreak ? "\u{2028}" : String(parsed[run.range].characters)
            var attributes = inlineAttributes(intent, in: block.attributes)
            if let link = run.link, let scheme = link.scheme?.lowercased(), scheme == "https" || scheme == "http" {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor.linkColor
            }
            output.append(NSAttributedString(string: text, attributes: attributes))
            lineEnded = text.hasSuffix("\n")
        }
        if let block, block.isTableCell, !lineEnded {
            output.append(NSAttributedString(string: "\n", attributes: block.attributes))
        }
        tables = tables.filter { usedTables.contains($0.key) }
        return output
    }

    private func makeBlock(_ components: [Component], listItems: inout Set<Int>, usedTables: inout Set<Int>) -> Block {
        let style = paragraph.mutableCopy() as! NSMutableParagraphStyle
        style.paragraphSpacing = 7
        var blockFont = font
        var blockColor = color
        var background: NSColor?
        var marker: String?
        var isTableCell = false
        let leaf = components.first

        let quoteDepth = components.filter { $0.kind == .blockQuote }.count
        if quoteDepth > 0 {
            let indent = CGFloat(quoteDepth) * 14
            style.headIndent = indent
            style.firstLineHeadIndent = indent
            blockColor = .secondaryLabelColor
        }
        let items = components.filter { component in
            if case .listItem = component.kind { return true }
            return false
        }
        if let item = items.first, case .listItem(let ordinal) = item.kind {
            let firstLine = style.headIndent + CGFloat(items.count - 1) * 17
            style.headIndent = firstLine + 23
            style.firstLineHeadIndent = style.headIndent
            style.paragraphSpacing = 3
            if listItems.insert(item.identity).inserted {
                let list = components.first { $0.kind == .orderedList || $0.kind == .unorderedList }
                marker = list?.kind == .orderedList ? "\(ordinal)." : "•"
                style.firstLineHeadIndent = firstLine
                style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
            }
        }

        switch leaf?.kind {
        case .header(let level):
            let extraSize = max(0, 7 - CGFloat(level - 1) * 2)
            blockFont = .systemFont(ofSize: font.pointSize + extraSize, weight: .semibold)
            style.paragraphSpacingBefore = 5
        case .codeBlock:
            blockFont = .monospacedSystemFont(ofSize: font.pointSize - 2, weight: .regular)
            background = NSColor.labelColor.withAlphaComponent(0.055)
            style.headIndent += 8
            style.firstLineHeadIndent += 8
            style.paragraphSpacing = 2
        case .thematicBreak:
            blockColor = .separatorColor
        case .tableCell(let column):
            if let cell = tableCell(components, column: column, usedTables: &usedTables) {
                style.textBlocks = [cell.block]
                style.alignment = cell.alignment
                style.paragraphSpacing = 0
                style.paragraphSpacingBefore = 0
                style.lineSpacing = 2
                blockFont = .systemFont(ofSize: font.pointSize - 2, weight: cell.block.startingRow == 0 ? .semibold : .regular)
                isTableCell = true
            }
        default:
            break
        }

        var attributes: Attributes = [.font: blockFont, .foregroundColor: blockColor, .paragraphStyle: style]
        if let background { attributes[.backgroundColor] = background }
        return Block(identity: leaf?.identity, attributes: attributes, marker: marker, isTableCell: isTableCell)
    }

    private func tableCell(_ components: [Component], column: Int,
                           usedTables: inout Set<Int>) -> (block: NSTextTableBlock, alignment: NSTextAlignment)? {
        guard components.count >= 3, case .table(let columns) = components[2].kind,
              columns.indices.contains(column) else { return nil }
        let row: Int
        switch components[1].kind {
        case .tableHeaderRow: row = 0
        case .tableRow(let index): row = index
        default: return nil
        }
        let identity = components[2].identity
        let table: Table
        if let cached = tables[identity], cached.native.numberOfColumns == columns.count {
            table = cached
        } else {
            table = Table(columns: columns.count)
            tables[identity] = table
        }
        usedTables.insert(identity)
        let alignment: NSTextAlignment
        switch columns[column].alignment {
        case .left: alignment = .left
        case .center: alignment = .center
        case .right: alignment = .right
        @unknown default: alignment = .natural
        }
        return (table.cell(row: row, column: column), alignment)
    }

    private func inlineAttributes(_ intent: InlinePresentationIntent, in base: Attributes) -> Attributes {
        guard !intent.isEmpty else { return base }
        var attributes = base
        var inlineFont = base[.font] as? NSFont ?? font
        if intent.contains(.code) {
            inlineFont = .monospacedSystemFont(ofSize: inlineFont.pointSize - 1, weight: .regular)
            attributes[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.08)
        }
        if intent.contains(.stronglyEmphasized) { inlineFont = NSFontManager.shared.convert(inlineFont, toHaveTrait: .boldFontMask) }
        if intent.contains(.emphasized) { inlineFont = NSFontManager.shared.convert(inlineFont, toHaveTrait: .italicFontMask) }
        if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        attributes[.font] = inlineFont
        return attributes
    }
}
