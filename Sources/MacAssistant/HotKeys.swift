import AppKit
import Carbon.HIToolbox
import CoreGraphics

extension Shortcut {
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.intersection([.control, .option, .command]).isEmpty else { return nil }

        let label: String
        switch Int(event.keyCode) {
        case kVK_Space: label = "Space"
        case kVK_LeftArrow: label = "←"
        case kVK_RightArrow: label = "→"
        case kVK_UpArrow: label = "↑"
        case kVK_DownArrow: label = "↓"
        case kVK_Return: label = "↩"
        default:
            guard let character = event.charactersIgnoringModifiers?.uppercased(),
                  character.range(of: "^[A-Z0-9]$", options: .regularExpression) != nil else { return nil }
            label = character
        }
        var modifiers: UInt32 = 0
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        self.init(keyCode: UInt32(event.keyCode), modifiers: modifiers, key: label)
    }
}

struct ShortcutSequence {
    struct Press {
        let pid: pid_t
        let timestamp: UInt64
        let clipboardCount: Int
    }

    private var previous: Press?

    mutating func start(of press: Press, doublePress: Bool) -> Press? {
        guard doublePress else { return press }
        if let first = previous, first.pid == press.pid,
           press.timestamp >= first.timestamp, press.timestamp - first.timestamp <= 500_000_000 {
            previous = nil
            return first
        }
        previous = press
        return nil
    }

    mutating func reset() { previous = nil }
}

@MainActor
final class HotKeys {
    struct Invocation {
        enum Copy {
            case native(beforeFirst: Int, beforeSecond: Int)
            case simulated
        }

        let pid: pid_t
        let copy: Copy
    }

    private static let simulatedCommand: Int64 = 0x4D414343
    private let action: (Invocation) -> Void
    private let windowAction: (WindowLayout, pid_t) -> Void
    var historyAction: ((HistorySettings.Command, pid_t) -> Void)?
    var historyOpen = false
    var didPaste: (() -> Void)?
    private var historyKeys: [HistorySettings.Command: Shortcut] = [:]
    var screenshotAction: (() -> Void)?
    var ocrAction: (() -> Void)?
    var screenshotActive = false
    var recordingShortcut = false
    private var screenshot: Shortcut?
    private var ocr: Shortcut?
    private var shortcut = ToolboxShortcut()
    private var windows = WindowShortcuts(reserving: .copy)
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var sequence = ShortcutSequence()
    private var consumedKeys: Set<UInt32> = []
    private(set) var keyPressCount = 0

    init(action: @escaping (Invocation) -> Void, windowAction: @escaping (WindowLayout, pid_t) -> Void) {
        self.windowAction = windowAction
        self.action = action
    }

    func configure(_ preferences: Preferences) {
        historyKeys.removeAll()
        for command in HistorySettings.Command.allCases {
            guard let key = preferences.historySettings[command],
                  preferences.historyConflict(key, excluding: command) == nil else { continue }
            historyKeys[command] = key
        }
        screenshot = preferences.effectiveScreenshotShortcut
        ocr = preferences.effectiveOCRShortcut
        shortcut = preferences.toolboxShortcut ?? ToolboxShortcut()
        windows = preferences.effectiveWindowShortcuts
        reset()
    }

    func start() {
        guard tap == nil else { return }
        let events = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: events, callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let listener = Unmanaged<HotKeys>.fromOpaque(userInfo).takeUnretainedValue()
                let passThrough = MainActor.assumeIsolated { listener.handle(type, event: event) }
                return passThrough ? Unmanaged.passUnretained(event) : nil
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        reset()
        consumedKeys.removeAll()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }

    func reset() {
        sequence.reset()
        keyPressCount &+= 1
    }

    static func copySelection(to pid: pid_t) -> Bool { postCommand(kVK_ANSI_C, to: pid) }
    static func paste(to pid: pid_t) -> Bool { postCommand(kVK_ANSI_V, to: pid) }

    private static func postCommand(_ key: Int, to pid: pid_t) -> Bool {
        guard !IsSecureEventInputEnabled(), CGPreflightPostEventAccess(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: false)
        else { return false }
        for event in [down, up] {
            event.flags = [.maskCommand]
            event.setIntegerValueField(.eventSourceUserData, value: simulatedCommand)
            event.postToPid(pid)
        }
        return true
    }

    func handle(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reset()
            consumedKeys.removeAll()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return true
        }
        guard event.getIntegerValueField(.eventSourceUserData) != Self.simulatedCommand else { return true }
        let keyCode = UInt32(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp { return consumedKeys.remove(keyCode) == nil }
        guard type == .keyDown else { return true }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return !consumedKeys.contains(keyCode) }

        keyPressCount &+= 1
        let modifiers = modifierMask(event.flags)
        if screenshotActive || recordingShortcut {
            sequence.reset()
            return true
        }
        if let command = historyKeys.first(where: { $0.value.keyCode == keyCode && $0.value.modifiers == modifiers })?.key,
           let historyAction, !IsSecureEventInputEnabled(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            sequence.reset()
            consumedKeys.insert(keyCode)
            DispatchQueue.main.async { historyAction(command, pid) }
            return false
        }
        if let ocr, keyCode == ocr.keyCode, modifiers == ocr.modifiers,
           let ocrAction, !IsSecureEventInputEnabled() {
            sequence.reset()
            consumedKeys.insert(keyCode)
            DispatchQueue.main.async { ocrAction() }
            return false
        }
        if historyOpen { sequence.reset(); return true }
        if keyCode == UInt32(kVK_ANSI_V), modifiers == UInt32(cmdKey), let didPaste {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { didPaste() }
        }
        if let screenshot, keyCode == screenshot.keyCode, modifiers == screenshot.modifiers,
           let screenshotAction, !IsSecureEventInputEnabled() {
            sequence.reset()
            consumedKeys.insert(keyCode)
            DispatchQueue.main.async { screenshotAction() }
            return false
        }
        let toolbox = matchesToolbox(event, keyCode: keyCode, modifiers: modifiers)
        let layout = windows.enabled && !toolbox
            ? windows.layout(keyCode: keyCode, modifiers: modifiers) : nil
        guard toolbox || layout != nil, !IsSecureEventInputEnabled(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else {
            sequence.reset()
            return true
        }

        if let layout {
            sequence.reset()
            consumedKeys.insert(keyCode)
            DispatchQueue.main.async { [weak self] in
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self?.windowAction(layout, pid)
            }
            return false
        }

        let nativeCopy = shortcut.chord.isCopy
        let count = nativeCopy ? NSPasteboard.general.changeCount : 0
        let press = ShortcutSequence.Press(pid: pid, timestamp: event.timestamp, clipboardCount: count)
        if let first = sequence.start(of: press, doublePress: shortcut.needsSecondPress) {
            let copy: Invocation.Copy = nativeCopy ? .native(beforeFirst: first.clipboardCount, beforeSecond: count) : .simulated
            let invocation = Invocation(pid: pid, copy: copy)
            let version = keyPressCount
            DispatchQueue.main.async { [weak self] in
                guard let self, self.keyPressCount == version else { return }
                self.action(invocation)
            }
        }
        // A normal ⌘C always reaches the source app. A custom shortcut runs Copy separately.
        if !nativeCopy { consumedKeys.insert(keyCode) }
        return nativeCopy
    }

    private func modifierMask(_ flags: CGEventFlags) -> UInt32 {
        var modifiers: UInt32 = 0
        if flags.contains(.maskControl) { modifiers |= UInt32(controlKey) }
        if flags.contains(.maskAlternate) { modifiers |= UInt32(optionKey) }
        if flags.contains(.maskShift) { modifiers |= UInt32(shiftKey) }
        if flags.contains(.maskCommand) { modifiers |= UInt32(cmdKey) }
        return modifiers
    }

    private func matchesToolbox(_ event: CGEvent, keyCode: UInt32, modifiers: UInt32) -> Bool {
        let key = shortcut.chord
        guard modifiers == key.modifiers else { return false }
        if key.isCopy, let character = NSEvent(cgEvent: event)?.charactersIgnoringModifiers, !character.isEmpty {
            return character.lowercased() == "c"
        }
        return keyCode == key.keyCode
    }
}
