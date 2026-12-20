import AppKit
import ScreenCaptureKit

// Sample through the tail of a scroll, then leave the settled page alone.
// In particular, moving the pointer to Done can change hover states on the page.
struct ScrollSampling {
    private var lastScroll: TimeInterval?
    private var lastSample: TimeInterval?
    private(set) var ending = false

    mutating func scrolled(at time: TimeInterval) {
        if !ending { lastScroll = time }
    }

    mutating func sampled(at time: TimeInterval) { lastSample = time }
    mutating func end() { ending = true }

    var needsFrame: Bool {
        guard let lastScroll else { return false }
        guard let lastSample else { return true }
        return lastSample - lastScroll < (ending ? 0.18 : 0.45)
    }

    func timedOut(at time: TimeInterval, since start: TimeInterval) -> Bool {
        time - (lastScroll ?? start) > 90
    }
}

@MainActor
final class ScrollingCapture {
    let display: ScreenshotDisplay
    let region: CGRect
    private let windowFilter: SCContentFilter?
    let stitcher: ScrollStitcher
    enum Outcome {
        case copy(CGImage, partial: Bool)
        case review(CGImage?, message: String?)
    }
    var completion: ((Outcome) -> Void)?
    private let border: ScreenshotPanel
    private let controls: ScreenshotPanel
    private let status = NSTextField(labelWithString: "Preparing scrolling capture…")
    private var monitors: [Any] = []
    private var task: Task<Void, Never>?
    private var sampling = ScrollSampling()
    private var hasAdded = false
    private var missedFrames = 0

    init(display: ScreenshotDisplay, region: CGRect, initial: CGImage, windowFilter: SCContentFilter?) {
        self.windowFilter = windowFilter
        self.display = display
        self.region = region
        stitcher = ScrollStitcher(initial)
        let frame = display.globalFrame(for: region).intersection(display.frame)
        border = ScreenshotPanel(frame: frame.insetBy(dx: -2, dy: -2))
        let size = CGSize(width: min(480, display.frame.width - 16), height: 48)
        let x = min(display.frame.maxX - size.width - 8, max(display.frame.minX + 8, frame.midX - size.width / 2))
        let y = frame.minY > display.frame.minY + size.height + 12
            ? frame.minY - size.height - 8 : min(display.frame.maxY - size.height - 42, frame.maxY + 8)
        controls = ScreenshotPanel(frame: CGRect(origin: CGPoint(x: x, y: y), size: size))
    }

    func start() {
        border.ignoresMouseEvents = true
        border.contentView?.wantsLayer = true
        border.contentView?.layer?.borderWidth = 2
        border.contentView?.layer?.borderColor = NSColor.systemBlue.cgColor
        border.orderFrontRegardless()
        let stop = ActionButton("Done") { [weak self] in self?.done() }
        stop.toolTip = "Copy to clipboard and close"
        stop.bezelColor = .controlAccentColor
        let back = ActionButton("Cancel") { [weak self] in self?.finish(.review(nil, message: nil)) }
        let bar = NSStackView(views: [status, NSView(), back, stop])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 12)
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.98).cgColor
        bar.layer?.cornerRadius = 14
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        controls.contentView = bar
        controls.handleKey = { [weak self] event in
            switch event.keyCode {
            case 53: self?.finish(.review(nil, message: nil))
            case 36, 76: self?.done()
            default: return false
            }
            return true
        }
        controls.makeKeyAndOrderFront(nil)

        // Wheel events still reach the app below the click-through border.
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.didScroll() }
        }) { monitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            self?.didScroll()
            return event
        }) { monitors.append(monitor) }

        task = Task { [weak self] in await self?.capture() }
    }

    private func done() {
        sampling.end()
        status.stringValue = "Copying screenshot…"
    }

    private func didScroll() {
        if display.globalFrame(for: region).contains(NSEvent.mouseLocation) {
            sampling.scrolled(at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func captureFilter() async throws -> SCContentFilter {
        if let windowFilter { return windowFilter }
        // Exclude both panels even when the selection takes up the whole screen.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ids = [border.windowNumber, controls.windowNumber]
        let pid = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == pid }
        let visible = content.windows.filter { $0.owningApplication?.processID == pid && !ids.contains(Int($0.windowID)) }
        return ownApps.isEmpty
            ? SCContentFilter(display: display.display, excludingWindows: content.windows.filter { ids.contains(Int($0.windowID)) })
            : SCContentFilter(display: display.display, excludingApplications: ownApps, exceptingWindows: visible)
    }

    private func capture() async {
        do {
            let filter = try await captureFilter()
            let started = ProcessInfo.processInfo.systemUptime
            status.stringValue = "Scroll down slowly inside the outline"
            while !Task.isCancelled {
                let now = ProcessInfo.processInfo.systemUptime
                guard sampling.needsFrame else {
                    if sampling.ending || sampling.timedOut(at: now, since: started) {
                        await complete()
                        return
                    }
                    try await Task.sleep(for: .milliseconds(30))
                    continue
                }

                let image = try await display.capture(region: region, filter: filter)
                try Task.checkCancellation()
                sampling.sampled(at: now)
                switch await stitcher.append(image) {
                case .added(let height):
                    hasAdded = true
                    missedFrames = 0
                    status.stringValue = "\(image.width) × \(height) px    ·    Scroll down for more"
                case .noOverlap:
                    missedFrames += 1
                    if missedFrames >= 2 { status.stringValue = "Scroll back up a little to reconnect." }
                case .unchanged:
                    if missedFrames > 0 {
                        missedFrames = 0
                        status.stringValue = "Matched. Scroll down slowly."
                    }
                case .limitReached:
                    await complete(message: "Size limit reached. Review the captured portion.")
                    return
                }

                // Count capture and matching time toward the frame interval.
                let remaining = 1.0 / 30 - (ProcessInfo.processInfo.systemUptime - now)
                if remaining > 0 && sampling.needsFrame {
                    try await Task.sleep(for: .seconds(remaining))
                }
            }
        } catch {
            if !Task.isCancelled { await complete(message: error.localizedDescription) }
        }
    }

    private func complete(message: String? = nil) async {
        let result = await stitcher.finish()
        guard !Task.isCancelled else { return }
        guard let result else {
            finish(.review(nil, message: "Couldn’t assemble the image."))
            return
        }
        if sampling.ending {
            finish(.copy(result, partial: missedFrames > 0 || message != nil))
        } else {
            finish(.review(hasAdded ? result : nil, message: message))
        }
    }

    private func finish(_ outcome: Outcome) {
        cancel()
        completion?(outcome)
    }

    func cancel() {
        task?.cancel()
        task = nil
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        controls.orderOut(nil)
        border.orderOut(nil)
    }
}
