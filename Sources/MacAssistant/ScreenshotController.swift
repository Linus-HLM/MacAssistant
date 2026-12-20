import AppKit
import ScreenCaptureKit

struct ScreenshotDisplay {
    let display: SCDisplay
    let frame: CGRect
    let scale: CGFloat

    func capture(region: CGRect, filter: SCContentFilter) async throws -> CGImage {
        let config = SCStreamConfiguration()
        if filter.style == .window {
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipSingleWindow = true
        } else {
            config.sourceRect = region
        }
        config.width = Int((region.width * scale).rounded())
        config.height = Int((region.height * scale).rounded())
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    func globalFrame(for region: CGRect) -> CGRect {
        CGRect(x: frame.minX + region.minX, y: frame.maxY - region.maxY,
               width: region.width, height: region.height)
    }
}

@MainActor
final class ScreenshotController {
    private let activeChanged: (Bool) -> Void
    private var loading: Task<Void, Never>?
    private var panels: [ScreenshotPanel] = []
    private var pins: [ScreenshotPanel] = []
    private var scrolling: ScrollingCapture?
    private var screenObserver: NSObjectProtocol?

    init(activeChanged: @escaping (Bool) -> Void) {
        self.activeChanged = activeChanged
    }

    typealias TextSelectionHandler = (CGImage, CGRect) -> Void

    func start(onTextSelection: TextSelectionHandler? = nil) {
        guard loading == nil, panels.isEmpty, scrolling == nil else { return }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            let alert = NSAlert()
            alert.messageText = "Allow Screen Recording"
            alert.informativeText = "Enable Mac Assistant in System Settings → Privacy & Security → Screen & System Audio Recording (or Screen Recording), then reopen Mac Assistant if prompted."
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
            return
        }

        activeChanged(true)
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
        loading = Task { [weak self] in
            guard let self else { return }
            do {
                // Finish closing the status menu before freezing the displays.
                try await Task.sleep(for: .milliseconds(100))
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let windows = onTextSelection == nil ? Self.orderedWindows(content.windows) : []
                var snapshots: [(ScreenshotDisplay, CGImage)] = []
                for screen in NSScreen.screens {
                    guard let id = screen.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID,
                          let display = content.displays.first(where: { $0.displayID == id }) else { continue }
                    let filter = SCContentFilter(display: display, excludingWindows: [])
                    let target = ScreenshotDisplay(display: display, frame: screen.frame, scale: screen.backingScaleFactor)
                    let image = try await target.capture(region: CGRect(origin: .zero, size: screen.frame.size), filter: filter)
                    try Task.checkCancellation()
                    snapshots.append((target, image))
                }
                guard !snapshots.isEmpty else { throw CocoaError(.fileReadUnknown) }
                self.loading = nil
                for (display, image) in snapshots {
                    self.select(on: display, image: image, windows: windows, onTextSelection: onTextSelection)
                }
                (self.panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? self.panels.first)?.makeKey()
            } catch {
                guard !Task.isCancelled else { return }
                self.cancel()
                self.showError("Couldn’t capture the screen", error.localizedDescription)
            }
        }
    }

    // ScreenCaptureKit supplies the capture targets. Window Server supplies front-to-back
    // order so a click in an overlap always picks the window visible under the pointer.
    private static func orderedWindows(_ windows: [SCWindow]) -> [SCWindow] {
        let candidates = windows.filter { window in
            guard window.isOnScreen, let owner = window.owningApplication,
                  owner.bundleIdentifier != "com.apple.dock",
                  window.windowLayer == NSWindow.Level.normal.rawValue || window.windowLayer == NSWindow.Level.floating.rawValue
            else { return false }
            return window.frame.width >= 32 && window.frame.height >= 24
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return candidates }
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.windowID, $0) })
        return list.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { return nil }
            return byID[id]
        }
    }

    private func select(on display: ScreenshotDisplay, image: CGImage, windows: [SCWindow],
                        onTextSelection: TextSelectionHandler?) {
        let panel = ScreenshotPanel(frame: display.frame)
        let bounds = CGDisplayBounds(display.display.displayID)
        let candidates = windows.compactMap {
            WindowCandidate(id: $0.windowID, frame: $0.frame.integral,
                            name: $0.owningApplication?.applicationName ?? "Window").onDisplay(bounds)
        }
        let view = RegionSelector(frame: CGRect(origin: .zero, size: display.frame.size),
                                  image: image, candidates: candidates)
        if onTextSelection != nil { view.selectionHint = "Drag to recognize text" }
        view.cancel = { [weak self] in self?.cancel() }
        view.selected = { [weak self, weak view] region, id in
            guard let self, let view, self.loading == nil else { return }
            if let onTextSelection {
                let crop = image.cropSelection(region, displaySize: display.frame.size)
                self.cancel()
                if let crop { onTextSelection(crop, display.frame) }
                else { self.showError("Couldn’t read this area", "Try selecting a larger region.") }
                return
            }
            let backdrop = view.snapshot
            if let id, let window = windows.first(where: { $0.windowID == id }) {
                let filter = SCContentFilter(desktopIndependentWindow: window)
                self.loading = Task { [weak self] in
                    do {
                        let capture = try await display.capture(region: region, filter: filter)
                        try Task.checkCancellation()
                        self?.loading = nil
                        self?.preview(capture, on: display, region: region, backdrop: backdrop, windowFilter: filter)
                    } catch {
                        guard !Task.isCancelled else { return }
                        self?.cancel()
                        self?.showError("Couldn’t capture the window", error.localizedDescription)
                    }
                }
            } else if let crop = image.cropSelection(region, displaySize: display.frame.size) {
                self.preview(crop, on: display, region: region, backdrop: backdrop, windowFilter: nil)
            }
        }
        panel.contentView = view
        panel.acceptsMouseMovedEvents = true
        panel.handleKey = { [weak self] event in
            if event.keyCode == 53 { self?.cancel() }
            return true
        }
        panels.append(panel)
        panel.orderFrontRegardless()
        view.highlight(at: view.convert(panel.mouseLocationOutsideOfEventStream, from: nil))
    }

    private func preview(_ image: CGImage, on display: ScreenshotDisplay, region: CGRect,
                         backdrop: NSImage, windowFilter: SCContentFilter?,
                         marks: [ScreenshotMark] = [], canScroll: Bool = true) {
        // Swap the content of the selection panel without briefly exposing the live desktop.
        let panel = panels.first { $0.frame == display.frame } ?? ScreenshotPanel(frame: display.frame)
        for other in panels where other !== panel { other.orderOut(nil) }
        let canvas = ScreenshotCanvas(source: image, scale: display.scale, marks: marks)
        let editor = ScreenshotEditor(frame: CGRect(origin: .zero, size: display.frame.size),
                                      canvas: canvas, region: region, backdrop: backdrop, canScroll: canScroll)
        editor.copyImage = { [weak self, weak canvas] in
            guard let self, let rendered = canvas?.rendered(), Self.copy(rendered, scale: display.scale) else {
                NSSound.beep()
                return
            }
            self.cancel()
        }
        editor.pinImage = { [weak self, weak canvas] in
            guard let self, let rendered = canvas?.rendered() else { NSSound.beep(); return }
            self.cancel()
            self.pin(rendered, display: display, region: region)
        }
        editor.cancel = { [weak self] in self?.cancel() }
        editor.beginScroll = { [weak self, weak canvas] in
            guard let self, let canvas else { return }
            canvas.commitText()
            let marks = canvas.marks
            self.closePanels()
            let session = ScrollingCapture(display: display, region: region, initial: image, windowFilter: windowFilter)
            self.scrolling = session
            session.completion = { [weak self, weak session] outcome in
                guard let self, let session, self.scrolling === session else { return }
                self.scrolling = nil
                switch outcome {
                case .copy(let result, let partial):
                    if self.copyFinishedScroll(result, scale: display.scale, marks: marks) {
                        if partial { self.showPartialCopyNotice(on: display.frame) }
                    } else {
                        self.showError("Couldn’t copy the screenshot", "The image is still available in the editor.")
                        self.preview(result, on: display, region: region, backdrop: backdrop,
                                     windowFilter: windowFilter, marks: marks, canScroll: false)
                    }
                case .review(let stitched, let message):
                    if let message { self.showError("Scrolling capture stopped", message) }
                    self.preview(stitched ?? image, on: display, region: region, backdrop: backdrop,
                                 windowFilter: windowFilter, marks: marks, canScroll: stitched == nil)
                }
            }
            session.start()
        }
        panel.contentView = editor
        panel.handleKey = { [weak editor] in editor?.handleKey($0) ?? false }
        panels = [panel]
        panel.makeKeyAndOrderFront(nil)
    }

    func copyFinishedScroll(_ image: CGImage, scale: CGFloat, marks: [ScreenshotMark],
                            to clipboard: NSPasteboard = .general) -> Bool {
        let output: CGImage
        if marks.isEmpty {
            output = image
        } else {
            guard let rendered = ScreenshotCanvas(source: image, scale: scale, marks: marks).rendered() else { return false }
            output = rendered
        }
        guard Self.copy(output, scale: scale, to: clipboard) else { return false }
        cancel()
        return true
    }

    private func showPartialCopyNotice(on display: CGRect) {
        let label = NSTextField(labelWithString: "Copied through the last match. The end may be missing.")
        label.textColor = .white
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.sizeToFit()
        let width = label.frame.width + 32
        let panel = ScreenshotPanel(frame: CGRect(x: display.midX - width / 2, y: display.minY + 100,
                                                   width: width, height: 44))
        panel.ignoresMouseEvents = true
        panel.contentView?.wantsLayer = true
        panel.contentView?.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        panel.contentView?.layer?.cornerRadius = 12
        label.setFrameOrigin(CGPoint(x: 16, y: (44 - label.frame.height) / 2))
        panel.contentView?.addSubview(label)
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { panel.orderOut(nil) }
    }

    static func copy(_ image: CGImage, scale: CGFloat, to clipboard: NSPasteboard = .general) -> Bool {
        let bitmap = NSBitmapImageRep(cgImage: image)
        bitmap.size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return false }
        clipboard.clearContents()
        return clipboard.setData(data, forType: .png)
    }

    private func pin(_ image: CGImage, display: ScreenshotDisplay, region: CGRect) {
        let original = CGSize(width: CGFloat(image.width) / display.scale, height: CGFloat(image.height) / display.scale)
        let visible = NSScreen.screens.first { $0.frame == display.frame }?.visibleFrame ?? display.frame
        let source = display.globalFrame(for: region)
        let topLeft = CGPoint(x: source.minX, y: source.maxY)
        let frame = PinnedScreenshot.fittedFrame(for: original, topLeft: topLeft, in: visible)
        let view = PinnedScreenshot(image: NSImage(cgImage: image, size: original), size: frame.size)
        let panel = view.makePanel(at: frame.origin)
        view.closePin = { [weak self, weak panel] in
            panel?.orderOut(nil)
            self?.pins.removeAll { $0 === panel }
        }
        view.copyPin = { _ = Self.copy(image, scale: display.scale) }
        panel.handleKey = { [weak view] event in
            if event.keyCode == 53 { view?.closePin?(); return true }
            if event.modifierFlags.contains(.command), event.keyCode == 8 { view?.copyPin?(); return true }
            return false
        }
        pins.append(panel)
        panel.orderFrontRegardless()
    }

    private func showError(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }

    private func closePanels() {
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
    }

    func cancel() {
        loading?.cancel()
        loading = nil
        scrolling?.cancel()
        scrolling = nil
        closePanels()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        activeChanged(false)
    }
}
