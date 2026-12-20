import AppKit

enum MarkupTool: String, CaseIterable {
    case rectangle = "Rectangle", ellipse = "Ellipse", arrow = "Arrow", pen = "Pen"
    case highlight = "Highlighter", cover = "Cover", text = "Text"

    var symbol: String {
        switch self {
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .pen: return "pencil.tip"
        case .highlight: return "highlighter"
        case .cover: return "rectangle.fill"
        case .text: return "textformat"
        }
    }
}

struct ScreenshotMark {
    let tool: MarkupTool
    let color: NSColor
    var points: [CGPoint]
    var text = ""

    static func box(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    func draw() {
        guard let start = points.first, let end = points.last else { return }
        let box = Self.box(start, end)
        color.set()
        let path: NSBezierPath
        switch tool {
        case .rectangle: path = NSBezierPath(rect: box)
        case .ellipse: path = NSBezierPath(ovalIn: box)
        case .pen, .arrow:
            path = NSBezierPath()
            path.move(to: start)
            for point in points.dropFirst() { path.line(to: point) }
            if tool == .arrow {
                let angle = atan2(end.y - start.y, end.x - start.x)
                let length = min(16, hypot(box.width, box.height) * 0.45)
                for offset in [-0.5, 0.5] {
                    path.move(to: end)
                    path.line(to: CGPoint(x: end.x - cos(angle + offset) * length,
                                          y: end.y - sin(angle + offset) * length))
                }
            }
        case .highlight:
            color.withAlphaComponent(0.32).setFill()
            box.fill()
            return
        case .cover:
            NSColor.black.setFill()
            box.fill()
            return
        case .text:
            (text as NSString).draw(at: start, withAttributes: [
                .font: NSFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: color
            ])
            return
        }
        path.lineWidth = 3
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }
}

@MainActor
final class ScreenshotCanvas: NSView, NSTextFieldDelegate {
    override var isFlipped: Bool { true }
    private let source: CGImage
    private let image: NSImage
    let scale: CGFloat
    var tool: MarkupTool = .rectangle
    var color: NSColor = .systemRed
    var marks: [ScreenshotMark] { didSet { needsDisplay = true } }
    private var redoMarks: [ScreenshotMark] = []
    private var draft: ScreenshotMark?
    private var field: NSTextField?
    var editing: Bool { field != nil }

    init(source: CGImage, scale: CGFloat, marks: [ScreenshotMark] = []) {
        self.source = source
        self.scale = scale
        self.marks = marks
        let size = CGSize(width: CGFloat(source.width) / scale, height: CGFloat(source.height) / scale)
        image = NSImage(cgImage: source, size: size)
        super.init(frame: CGRect(origin: .zero, size: size))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: tool == .text ? .iBeam : .crosshair)
    }

    override func draw(_ dirtyRect: NSRect) {
        image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        for mark in marks { mark.draw() }
        draft?.draw()
    }

    func rendered() -> CGImage? {
        commitText()
        guard !marks.isEmpty else { return source }
        guard let context = CGImage.screenshotContext(width: source.width, height: source.height) else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        context.translateBy(x: 0, y: CGFloat(source.height))
        context.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        for mark in marks { mark.draw() }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    override func mouseDown(with event: NSEvent) {
        commitText()
        let point = convert(event.locationInWindow, from: nil)
        if tool == .text {
            let origin = CGPoint(x: max(0, min(point.x, bounds.width - 70)),
                                 y: max(0, min(point.y, bounds.height - 28)))
            let input = NSTextField(frame: CGRect(x: origin.x, y: origin.y, width: bounds.width - origin.x, height: 28))
            input.font = .systemFont(ofSize: 20, weight: .semibold)
            input.textColor = color
            input.backgroundColor = .black.withAlphaComponent(0.35)
            input.isBordered = false
            input.focusRingType = .none
            input.usesSingleLineMode = true
            input.delegate = self
            field = input
            addSubview(input)
            window?.makeFirstResponder(input)
        } else {
            draft = ScreenshotMark(tool: tool, color: color, points: [point])
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let first = draft?.points.first else { return }
        var point = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.shift), tool == .ellipse || tool == .rectangle {
            let side = min(abs(point.x - first.x), abs(point.y - first.y))
            point.x = first.x + (point.x < first.x ? -side : side)
            point.y = first.y + (point.y < first.y ? -side : side)
        }
        if tool == .pen { draft?.points.append(point) }
        else { draft?.points = [first, point] }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard draft != nil else { return }
        mouseDragged(with: event)
        if let draft, draft.points.first != draft.points.last || draft.points.count > 2 {
            marks.append(draft)
            redoMarks.removeAll()
        }
        draft = nil
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ obj: Notification) { commitText() }

    func commitText(discard: Bool = false) {
        guard let input = field else { return }
        field = nil
        let text = input.currentEditor()?.string ?? input.stringValue
        input.delegate = nil
        input.removeFromSuperview()
        if !discard, !text.isEmpty {
            marks.append(ScreenshotMark(tool: .text, color: color, points: [input.frame.origin], text: text))
            redoMarks.removeAll()
        }
    }

    func undoMark() {
        commitText()
        if let mark = marks.popLast() { redoMarks.append(mark) }
    }

    func redoMark() {
        if let mark = redoMarks.popLast() { marks.append(mark) }
    }
}

// The toolbar normally sits outside the capture. On a full-screen selection the
// grip lets the user move it away from the part of the image being annotated.
@MainActor
private final class ToolbarGrip: NSView {
    var move: ((CGPoint) -> Void)?
    private var last = CGPoint.zero

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) { last = event.locationInWindow }
    override func mouseDragged(with event: NSEvent) {
        let point = event.locationInWindow
        move?(CGPoint(x: point.x - last.x, y: last.y - point.y))
        last = point
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.setFill()
        for x in [-2.5, 2.5] {
            for y in [-5, 0, 5] {
                let dot = CGRect(x: bounds.midX + x - 1, y: bounds.midY + CGFloat(y) - 1, width: 2, height: 2)
                NSBezierPath(ovalIn: dot).fill()
            }
        }
    }
}

@MainActor
final class ScreenshotEditor: NSView {
    let canvas: ScreenshotCanvas
    private let scroll = NSScrollView()
    private let toolbar = NSStackView()
    override var isFlipped: Bool { true }
    private let region: CGRect
    private let backdrop: NSImage
    private var toolbarOrigin: CGPoint?
    private var positioned = false
    private var tools: [MarkupTool: NSButton] = [:]
    private var swatches: [NSButton] = []
    private let palette: [NSColor] = [.systemRed, .systemYellow, .systemGreen, .systemBlue, .white, .black]
    var copyImage: (() -> Void)?
    var pinImage: (() -> Void)?
    var beginScroll: (() -> Void)?
    var cancel: (() -> Void)?

    init(frame: CGRect, canvas: ScreenshotCanvas, region: CGRect, backdrop: NSImage, canScroll: Bool) {
        self.canvas = canvas
        self.region = region
        self.backdrop = backdrop
        super.init(frame: frame)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = canvas
        addSubview(scroll)

        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 4
        toolbar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor
        toolbar.layer?.cornerRadius = 16
        toolbar.layer?.borderWidth = 1
        toolbar.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        addSubview(toolbar)
        let grip = ToolbarGrip()
        grip.toolTip = "Drag to move the toolbar"
        grip.widthAnchor.constraint(equalToConstant: 16).isActive = true
        grip.heightAnchor.constraint(equalToConstant: 30).isActive = true
        grip.move = { [weak self] delta in
            guard let self else { return }
            self.toolbarOrigin = self.toolbar.frame.offsetBy(dx: delta.x, dy: delta.y).origin
            self.needsLayout = true
        }
        toolbar.addArrangedSubview(grip)
        for tool in MarkupTool.allCases {
            let button = icon(tool.symbol, tool.rawValue) { [weak self] in
                self?.canvas.commitText()
                self?.canvas.tool = tool
                self?.updateSelection()
            }
            if tool == .ellipse { button.toolTip = "Ellipse · Hold Shift for a circle" }
            if tool == .rectangle { button.toolTip = "Rectangle · Hold Shift for a square" }
            tools[tool] = button
        }
        divider()
        for (index, name) in ["Red", "Yellow", "Green", "Blue", "White", "Black"].enumerated() {
            let button = ActionButton("") { [weak self] in
                guard let self else { return }
                self.canvas.commitText()
                self.canvas.color = self.palette[index]
                self.updateSelection()
            }
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 9
            button.layer?.backgroundColor = palette[index].cgColor
            button.layer?.borderColor = NSColor.white.cgColor
            button.widthAnchor.constraint(equalToConstant: 18).isActive = true
            button.heightAnchor.constraint(equalToConstant: 18).isActive = true
            button.toolTip = name
            button.setAccessibilityLabel(name)
            toolbar.addArrangedSubview(button)
            swatches.append(button)
        }
        divider()
        icon("arrow.uturn.backward", "Undo (⌘Z)") { [weak canvas] in canvas?.undoMark() }
        icon("arrow.uturn.forward", "Redo (⇧⌘Z)") { [weak canvas] in canvas?.redoMark() }
        divider()
        if canScroll {
            let button = ActionButton("Scroll") { [weak self] in self?.beginScroll?() }
            button.image = NSImage(systemSymbolName: "arrow.down.to.line", accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.isEnabled = canvas.frame.height * canvas.scale >= 60
            button.toolTip = button.isEnabled ? "Capture a scrolling region" : "Select a region at least 60 pixels tall"
            toolbar.addArrangedSubview(button)
        }
        icon("pin", "Pin (T)") { [weak self] in self?.pinImage?() }
        let copy = ActionButton("Copy ↩") { [weak self] in self?.copyImage?() }
        copy.bezelColor = .controlAccentColor
        toolbar.addArrangedSubview(copy)
        icon("xmark", "Cancel (Esc)") { [weak self] in self?.cancel?() }
        updateSelection()
        needsLayout = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        backdrop.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        NSColor.black.withAlphaComponent(0.44).setFill()
        bounds.fill()
        NSColor.white.setStroke()
        NSBezierPath(rect: region.insetBy(dx: -0.5, dy: -0.5)).stroke()
    }

    override func layout() {
        super.layout()
        // Keep points in the original display coordinate system. Long images use
        // the same viewport, with the additional rows available by scrolling.
        let viewport = region.intersection(bounds)
        scroll.frame = viewport
        if !positioned {
            scroll.contentView.scroll(to: CGPoint(x: viewport.minX - region.minX, y: viewport.minY - region.minY))
            positioned = true
        }

        let size = toolbar.fittingSize
        let safe = bounds.insetBy(dx: 8, dy: 8)
        let below = viewport.maxY + 8
        let above = viewport.minY - 8 - size.height
        let y = below + size.height <= safe.maxY ? below
            : above >= safe.minY ? above : viewport.maxY - size.height - 10
        let x = viewport.width < size.width ? viewport.midX - size.width / 2 : viewport.maxX - size.width
        let origin = toolbarOrigin ?? CGPoint(x: x, y: y)
        toolbar.frame = CGRect(x: floor(max(safe.minX, min(origin.x, safe.maxX - size.width))),
                               y: floor(max(safe.minY, min(origin.y, safe.maxY - size.height))),
                               width: size.width, height: size.height)
    }

    @discardableResult
    private func icon(_ symbol: String, _ title: String, action: @escaping () -> Void) -> NSButton {
        let button = ActionButton(symbol: symbol, label: title, pointSize: 15, action: action)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 7
        toolbar.addArrangedSubview(button)
        return button
    }

    private func divider() {
        let line = NSBox()
        line.boxType = .separator
        line.heightAnchor.constraint(equalToConstant: 22).isActive = true
        line.widthAnchor.constraint(equalToConstant: 1).isActive = true
        toolbar.addArrangedSubview(line)
    }

    private func updateSelection() {
        for (tool, button) in tools {
            button.layer?.backgroundColor = (tool == canvas.tool ? NSColor.controlAccentColor : .clear).cgColor
            button.contentTintColor = .white
        }
        for (index, button) in swatches.enumerated() {
            button.layer?.borderWidth = palette[index] == canvas.color ? 3 : 0.5
        }
        window?.invalidateCursorRects(for: canvas)
    }

    func handleKey(_ event: NSEvent) -> Bool {
        if canvas.editing {
            if event.keyCode == 53 { canvas.commitText(discard: true); return true }
            return false
        }
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "z": event.modifierFlags.contains(.shift) ? canvas.redoMark() : canvas.undoMark()
            case "c": copyImage?()
            case "w": cancel?()
            default: return false
            }
        } else {
            switch event.keyCode {
            case 36, 76: copyImage?()
            case 53: cancel?()
            case 17: pinImage?()
            default: return false
            }
        }
        return true
    }
}
