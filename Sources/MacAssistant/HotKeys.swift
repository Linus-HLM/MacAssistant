import AppKit
import Carbon.HIToolbox
import CoreGraphics

extension Shortcut {
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.intersection([.control, .option, .command]).isEmpty else { return nil }

        let label: String
        if event.keyCode == UInt16(kVK_Space) {
            label = "Space"
        } else {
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

    private static let simulatedCopy: Int64 = 0x4D414343
    private let action: (Invocation) -> Void
    private var shortcut = ToolboxShortcut()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var sequence = ShortcutSequence()
    private var consumedKey: UInt32?
    private(set) var keyPressCount = 0

    init(action: @escaping (Invocation) -> Void) {
        self.action = action
    }

    func configure(_ shortcut: ToolboxShortcut) {
        self.shortcut = shortcut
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
        consumedKey = nil
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }

    func reset() {
        sequence.reset()
        keyPressCount &+= 1
    }

    static func copySelection(to pid: pid_t) -> Bool {
        guard !IsSecureEventInputEnabled(), CGPreflightPostEventAccess(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false)
        else { return false }
        for event in [down, up] {
            event.flags = [.maskCommand]
            event.setIntegerValueField(.eventSourceUserData, value: simulatedCopy)
            event.postToPid(pid)
        }
        return true
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reset()
            consumedKey = nil
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return true
        }
        guard event.getIntegerValueField(.eventSourceUserData) != Self.simulatedCopy else { return true }
        let keyCode = UInt32(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp, consumedKey == keyCode {
            consumedKey = nil
            return false
        }
        guard type == .keyDown else { return true }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return consumedKey != keyCode }

        keyPressCount &+= 1
        guard matches(event, keyCode: keyCode), !IsSecureEventInputEnabled(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else {
            sequence.reset()
            return true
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
        if !nativeCopy { consumedKey = keyCode }
        return nativeCopy
    }

    private func matches(_ event: CGEvent, keyCode: UInt32) -> Bool {
        let key = shortcut.chord
        let flags = event.flags
        var modifiers: UInt32 = 0
        if flags.contains(.maskControl) { modifiers |= UInt32(controlKey) }
        if flags.contains(.maskAlternate) { modifiers |= UInt32(optionKey) }
        if flags.contains(.maskShift) { modifiers |= UInt32(shiftKey) }
        if flags.contains(.maskCommand) { modifiers |= UInt32(cmdKey) }
        guard modifiers == key.modifiers else { return false }
        if key.isCopy, let character = NSEvent(cgEvent: event)?.charactersIgnoringModifiers, !character.isEmpty {
            return character.lowercased() == "c"
        }
        return keyCode == key.keyCode
    }
}
