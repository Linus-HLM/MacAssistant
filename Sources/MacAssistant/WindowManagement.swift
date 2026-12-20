import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum WindowLayout: String, CaseIterable, Sendable {
    case leftHalf, rightHalf, center, maximize, fullScreen

    var title: String {
        switch self {
        case .leftHalf: return "Left Half"
        case .rightHalf: return "Right Half"
        case .center: return "Center"
        case .maximize: return "Maximize"
        case .fullScreen: return "Full Screen"
        }
    }

    var defaultShortcut: Shortcut {
        let key: (Int, String)
        switch self {
        case .leftHalf: key = (kVK_LeftArrow, "←")
        case .rightHalf: key = (kVK_RightArrow, "→")
        case .center: key = (kVK_ANSI_C, "C")
        case .maximize: key = (kVK_UpArrow, "↑")
        case .fullScreen: key = (kVK_ANSI_F, "F")
        }
        return Shortcut(keyCode: UInt32(key.0), modifiers: UInt32(controlKey | optionKey), key: key.1)
    }

    func frame(in area: CGRect) -> CGRect? {
        let split = floor(area.width / 2)
        switch self {
        case .leftHalf:
            return CGRect(x: area.minX, y: area.minY, width: split, height: area.height)
        case .rightHalf:
            return CGRect(x: area.minX + split, y: area.minY, width: area.width - split, height: area.height)
        case .center:
            let size = CGSize(width: (area.width * 0.75).rounded(), height: area.height)
            return CGRect(origin: origin(for: size, in: area), size: size)
        case .maximize: return area
        case .fullScreen: return nil
        }
    }

    // Some apps enforce a minimum size or resize in whole character cells.
    func origin(for size: CGSize, in area: CGRect) -> CGPoint {
        switch self {
        case .rightHalf:
            return CGPoint(x: max(area.minX, area.maxX - size.width), y: area.minY)
        case .center:
            return CGPoint(x: max(area.minX, floor(area.midX - size.width / 2)), y: area.minY)
        default: return area.origin
        }
    }
}

struct WindowShortcuts: Codable, Equatable, Sendable {
    var enabled = true
    private var bindings: [String: Shortcut] = [:]

    init(reserving toolbox: Shortcut) {
        for layout in WindowLayout.allCases where layout.defaultShortcut != toolbox {
            self[layout] = layout.defaultShortcut
        }
    }

    subscript(layout: WindowLayout) -> Shortcut? {
        get { bindings[layout.rawValue] }
        set { bindings[layout.rawValue] = newValue }
    }

    func layout(keyCode: UInt32, modifiers: UInt32) -> WindowLayout? {
        WindowLayout.allCases.first { layout in
            guard let binding = self[layout] else { return false }
            return binding.keyCode == keyCode && binding.modifiers == modifiers
        }
    }
}

struct WindowScreen: Sendable {
    let frame: CGRect
    let visibleFrame: CGRect

    // Accessibility measures down from the top of the primary display, even on other displays.
    init(frame: CGRect, visibleFrame: CGRect, primaryHeight: CGFloat) {
        func flipped(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
        }
        self.frame = flipped(frame)
        self.visibleFrame = flipped(visibleFrame)
    }

    @MainActor static func current() -> [Self] {
        let screens = NSScreen.screens
        guard let height = screens.first?.frame.height else { return [] }
        return screens.map { Self(frame: $0.frame, visibleFrame: $0.visibleFrame, primaryHeight: height) }
    }

    static func workArea(for window: CGRect, on screens: [Self]) -> CGRect? {
        func overlap(_ screen: Self) -> CGFloat {
            let intersection = window.intersection(screen.frame)
            return intersection.width * intersection.height
        }
        return screens.max { overlap($0) < overlap($1) }?.visibleFrame
    }
}

protocol WindowFrameTarget {
    var position: CGPoint? { get }
    var size: CGSize? { get }
    func move(to point: CGPoint) -> Bool
    func resize(to size: CGSize) -> Bool
}

// Keep synchronous cross-process Accessibility calls off the event tap's main run loop.
actor WindowManager {
    private var request = 0

    func apply(_ layout: WindowLayout, to pid: pid_t, screens: [WindowScreen]) async -> Bool {
        request &+= 1
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let window = app.element(kAXFocusedWindowAttribute) else { return false }
        AXUIElementSetMessagingTimeout(window, 0.3)
        guard window.attribute(kAXRoleAttribute) as? String == kAXWindowRole,
              window.attribute(kAXMinimizedAttribute) as? Bool != true else { return false }

        func stillFocused() -> Bool {
            guard !Task.isCancelled, app.attribute(kAXFrontmostAttribute) as? Bool == true,
                  let focused = app.element(kAXFocusedWindowAttribute) else { return false }
            return CFEqual(window, focused)
        }

        let fullScreen = window.attribute("AXFullScreen") as? Bool
        if layout == .fullScreen {
            guard let fullScreen, window.canSet("AXFullScreen"), stillFocused() else { return false }
            return AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, !fullScreen as CFBoolean) == .success
        }

        guard fullScreen != true, window.canSet(kAXPositionAttribute), window.canSet(kAXSizeAttribute),
              let position = window.position, let size = window.size else { return false }
        let frame = CGRect(origin: position, size: size)
        guard let area = WindowScreen.workArea(for: frame, on: screens), stillFocused() else { return false }
        return await place(window, from: frame, layout: layout, in: area, stillFocused: stillFocused)
    }

    func place(_ window: WindowFrameTarget, from frame: CGRect, layout: WindowLayout, in area: CGRect,
               stillFocused: () -> Bool) async -> Bool {
        guard let target = layout.frame(in: area) else { return false }
        let currentRequest = request

        // Apps may clamp a resize to the space below and to the right of the old origin.
        // Move up or left before growing. Wait until after shrinking to move right.
        func setFrame(from current: CGRect) -> Bool {
            let anchor = CGPoint(x: min(current.minX, target.minX), y: target.minY)
            if current.origin != anchor, !window.move(to: anchor) { return false }
            if current.size != target.size, !window.resize(to: target.size) { return false }
            let origin = layout.origin(for: window.size ?? target.size, in: area)
            return window.position == origin || window.move(to: origin)
        }

        if frame == target { return true }
        if setFrame(from: frame), window.size == target.size, window.position == target.origin { return true }

        // Retry once if the app delayed or constrained the first resize.
        try? await Task.sleep(for: .milliseconds(80))
        guard currentRequest == request, !Task.isCancelled, stillFocused() else { return true }
        guard let position = window.position, let size = window.size else { return false }
        return setFrame(from: CGRect(origin: position, size: size))
    }
}

extension AXUIElement: WindowFrameTarget {
    func move(to point: CGPoint) -> Bool {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(self, kAXPositionAttribute as CFString, value) == .success
    }

    func resize(to size: CGSize) -> Bool {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return false }
        return AXUIElementSetAttributeValue(self, kAXSizeAttribute as CFString, value) == .success
    }

    var position: CGPoint? {
        guard let value = attribute(kAXPositionAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    var size: CGSize? {
        guard let value = attribute(kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }
}
