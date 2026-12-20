import AppKit

@MainActor
final class ScreenshotPanel: NSPanel {
    var handleKey: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(frame: CGRect, level: NSWindow.Level = .screenSaver) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.level = level
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(frame, display: false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, handleKey?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey?(event) == true { return }
        super.sendEvent(event)
    }
}

// Coordinates are relative to a display's top-left corner. Keep the complete
// frame, including offscreen pixels, for an isolated window capture.
struct WindowCandidate: Equatable {
    let id: CGWindowID
    let frame: CGRect
    let name: String

    func onDisplay(_ display: CGRect) -> Self? {
        guard frame.intersects(display) else { return nil }
        return Self(id: id, frame: frame.offsetBy(dx: -display.minX, dy: -display.minY), name: name)
    }
}

@MainActor
final class RegionSelector: NSView {
    override var isFlipped: Bool { true }
    let snapshot: NSImage
    private let scale: CGFloat
    private let candidates: [WindowCandidate]
    private var start: CGPoint?
    private var dragging = false
    private(set) var hovered: WindowCandidate?
    private var region: CGRect = .zero
    var selectionHint = "Click a window or drag to select an area"
    var selected: ((CGRect, CGWindowID?) -> Void)?
    var cancel: (() -> Void)?

    init(frame: CGRect, image: CGImage, candidates: [WindowCandidate]) {
        self.candidates = candidates
        snapshot = NSImage(cgImage: image, size: frame.size)
        scale = CGFloat(image.width) / frame.width
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseMoved, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    func highlight(at point: CGPoint) {
        guard start == nil else { return }
        let target = bounds.contains(point) ? candidates.first { $0.frame.contains(point) } : nil
        guard target != hovered else { return }
        hovered = target
        region = target?.frame.intersection(bounds) ?? .zero
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) { highlight(at: convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { highlight(at: CGPoint(x: -1, y: -1)) }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        let point = convert(event.locationInWindow, from: nil)
        highlight(at: point)
        start = point
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard dragging || hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
        dragging = true
        hovered = nil
        region = ScreenshotMark.box(start, point).integral.intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        mouseDragged(with: event)
        start = nil
        if !dragging, let hovered {
            selected?(hovered.frame, hovered.id)
        } else if dragging, region.width >= 2, region.height >= 2 {
            selected?(region, nil)
        } else {
            region = .zero
            mouseMoved(with: event)
            needsDisplay = true
        }
    }

    override func rightMouseDown(with event: NSEvent) { cancel?() }

    override func draw(_ dirtyRect: NSRect) {
        snapshot.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        let shade = NSBezierPath(rect: bounds)
        shade.windingRule = .evenOdd
        if !region.isEmpty { shade.appendRect(region) }
        NSColor.black.withAlphaComponent(0.44).setFill()
        shade.fill()
        let message: String
        if region.isEmpty {
            message = selectionHint + "    ·    Esc to cancel"
        } else {
            if let hovered {
                NSColor.systemBlue.withAlphaComponent(0.12).setFill()
                region.fill()
                NSColor.systemBlue.setStroke()
                let outline = NSBezierPath(rect: region.insetBy(dx: 1, dy: 1))
                outline.lineWidth = 2
                outline.stroke()
                message = "\(hovered.name.prefix(32))    ·    Click to capture or drag to select"
            } else {
                NSColor.white.setStroke()
                NSBezierPath(rect: region.insetBy(dx: -0.5, dy: -0.5)).stroke()
                message = "\(Int(region.width * scale)) × \(Int(region.height * scale)) px"
            }
        }
        let label = NSAttributedString(string: message, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white
        ])
        let size = label.size()
        let x = region.isEmpty ? (bounds.width - size.width) / 2 : min(bounds.maxX - size.width - 20, region.minX + 12)
        let y = region.isEmpty ? 74 : (region.minY > 46 ? region.minY - 31 : min(bounds.maxY - 32, region.maxY + 14))
        let rect = CGRect(origin: CGPoint(x: x, y: y), size: size)
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: rect.insetBy(dx: -10, dy: -6), xRadius: 9, yRadius: 9).fill()
        label.draw(in: rect)
    }
}

@MainActor
final class PinnedScreenshot: NSView {
    private let image: NSImage
    private let closeButton: NSButton
    var closePin: (() -> Void)?
    var copyPin: (() -> Void)?

    init(image: NSImage, size: CGSize) {
        self.image = image
        closeButton = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close pin")!,
                               target: nil, action: #selector(close))
        super.init(frame: CGRect(origin: .zero, size: size))
        closeButton.target = self
        closeButton.isBordered = false
        closeButton.contentTintColor = .white
        closeButton.wantsLayer = true
        closeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        closeButton.layer?.cornerRadius = 11
        closeButton.frame = CGRect(x: 4, y: bounds.height - 26, width: 22, height: 22)
        closeButton.autoresizingMask = [.minYMargin, .maxXMargin]
        closeButton.isHidden = true
        addSubview(closeButton)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copyPinImage), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Reset Size", action: #selector(resetSize), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Close Pin", action: #selector(close), keyEquivalent: "").target = self
        self.menu = menu
    }

    required init?(coder: NSCoder) { fatalError() }

    func makePanel(at origin: CGPoint) -> ScreenshotPanel {
        let panel = ScreenshotPanel(frame: CGRect(origin: origin, size: frame.size), level: .floating)
        panel.styleMask.insert(.resizable)
        panel.hasShadow = true
        panel.contentView = self
        // Use native resizing only on pins, leaving the selection overlays fixed.
        panel.contentAspectRatio = image.size
        let minimum = min(1, 42 / min(frame.width, frame.height), 120 / max(frame.width, frame.height))
        panel.contentMinSize = CGSize(width: frame.width * minimum, height: frame.height * minimum)
        return panel
    }

    static func fittedFrame(for original: CGSize, topLeft: CGPoint, in visible: CGRect) -> CGRect {
        let scale = min(1, visible.width / original.width, visible.height / original.height)
        let size = CGSize(width: original.width * scale, height: original.height * scale)
        let x = min(max(visible.minX, topLeft.x), visible.maxX - size.width)
        let y = min(max(visible.minY, topLeft.y - size.height), visible.maxY - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    @objc private func resetSize() {
        guard let window, let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        let topLeft = CGPoint(x: window.frame.minX, y: window.frame.maxY)
        window.setFrame(Self.fittedFrame(for: image.size, topLeft: topLeft, in: visible), display: true)
    }

    @objc private func close() { closePin?() }
    @objc private func copyPinImage() { copyPin?() }
    override func mouseEntered(with event: NSEvent) { closeButton.isHidden = false }
    override func mouseExited(with event: NSEvent) { closeButton.isHidden = true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { closePin?() }
        else { window?.performDrag(with: event) }
    }
    override func draw(_ dirtyRect: NSRect) { image.draw(in: bounds) }
}
