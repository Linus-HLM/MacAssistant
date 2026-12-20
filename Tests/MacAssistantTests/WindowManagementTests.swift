import AppKit
import Carbon.HIToolbox
import Testing
@testable import MacAssistant

struct WindowManagementTests {
    @Test func halvesCoverOddWidthWithoutOverlap() throws {
        let area = CGRect(x: -1430, y: 32, width: 1429, height: 840)
        let left = try #require(WindowLayout.leftHalf.frame(in: area))
        let right = try #require(WindowLayout.rightHalf.frame(in: area))
        #expect(left.width == 714)
        #expect(left.maxX == right.minX)
        #expect(left.union(right) == area)
    }

    @Test func centerMaximizeAndFullScreen() {
        let area = CGRect(x: 60, y: 30, width: 1200, height: 800)
        #expect(WindowLayout.center.frame(in: area) == CGRect(x: 210, y: 30, width: 900, height: 800))
        #expect(WindowLayout.maximize.frame(in: area) == area)
        #expect(WindowLayout.fullScreen.frame(in: area) == nil)
        let minimum = CGSize(width: 950, height: 700)
        #expect(WindowLayout.center.origin(for: minimum, in: area) == CGPoint(x: 185, y: 30))
        #expect(WindowLayout.rightHalf.origin(for: minimum, in: area) == CGPoint(x: 310, y: 30))
    }

    private final class ConstrainedWindow: WindowFrameTarget {
        let area = CGRect(x: -1440, y: 32, width: 1440, height: 880)
        var frame = CGRect(x: -900, y: 240, width: 750, height: 500)
        var position: CGPoint? { frame.origin }
        var size: CGSize? { frame.size }
        var ignoreFirstResize = false
        var resizeCount = 0

        func move(to point: CGPoint) -> Bool {
            frame.origin.x = min(point.x, area.maxX - frame.width)
            frame.origin.y = min(point.y, area.maxY - frame.height)
            return true
        }

        func resize(to size: CGSize) -> Bool {
            resizeCount += 1
            if ignoreFirstResize && resizeCount == 1 { return true }
            frame.size.width = min(size.width, area.maxX - frame.minX)
            frame.size.height = min(size.height, area.maxY - frame.minY)
            return true
        }
    }

    @Test func maximizeAndCenterInOneInvocationEach() async {
        let window = ConstrainedWindow()
        let manager = WindowManager()
        #expect(await manager.place(window, from: window.frame, layout: .maximize, in: window.area, stillFocused: { true }))
        #expect(window.frame == window.area)
        #expect(window.resizeCount == 1)
        #expect(await manager.place(window, from: window.frame, layout: .center, in: window.area, stillFocused: { true }))
        #expect(window.frame == window.area.insetBy(dx: window.area.width / 8, dy: 0))
        #expect(await manager.place(window, from: window.frame, layout: .maximize, in: window.area, stillFocused: { true }))
        #expect(window.frame == window.area)
    }

    @Test func retryMissedResizeOnlyWhileFocused() async {
        for focused in [true, false] {
            let window = ConstrainedWindow()
            window.ignoreFirstResize = true
            #expect(await WindowManager().place(window, from: window.frame, layout: .maximize, in: window.area, stillFocused: { focused }))
            #expect(window.resizeCount == (focused ? 2 : 1))
            #expect((window.frame == window.area) == focused)
        }
    }

    @Test func displayWithLargestIntersectionUsesItsOwnInsets() {
        let main = WindowScreen(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                visibleFrame: CGRect(x: 0, y: 75, width: 1440, height: 800), primaryHeight: 900)
        let above = WindowScreen(frame: CGRect(x: -200, y: 900, width: 1600, height: 1000),
                                 visibleFrame: CGRect(x: -140, y: 900, width: 1540, height: 970), primaryHeight: 900)
        let window = CGRect(x: 40, y: -400, width: 900, height: 600)
        #expect(WindowScreen.workArea(for: window, on: [main, above]) == CGRect(x: -140, y: -970, width: 1540, height: 970))
        #expect(WindowScreen.workArea(for: window.offsetBy(dx: 0, dy: 400), on: [main, above]) ==
                CGRect(x: 0, y: 25, width: 1440, height: 800))
        #expect(WindowScreen.workArea(for: window, on: []) == nil)
    }

    @Test func olderPreferencesPreserveToolboxShortcut() throws {
        var old = Preferences()
        old.toolboxShortcut = ToolboxShortcut(chord: WindowLayout.center.defaultShortcut, doublePress: false)
        let data = try JSONEncoder().encode(old)
        let restored = try JSONDecoder().decode(Preferences.self, from: data)
        #expect(restored.toolboxShortcut == old.toolboxShortcut)
        #expect(restored.effectiveWindowShortcuts[.center] == nil)
        #expect(restored.effectiveWindowShortcuts[.leftHalf] == WindowLayout.leftHalf.defaultShortcut)
    }

    @Test func shortcutLookupUsesPhysicalKeyAndExactModifiers() throws {
        var settings = WindowShortcuts(reserving: .copy)
        let shortcut = Shortcut(keyCode: UInt32(kVK_DownArrow), modifiers: UInt32(cmdKey | shiftKey), key: "↓")
        settings[.center] = shortcut
        settings[.maximize] = nil
        settings.enabled = false
        let data = try JSONEncoder().encode(settings)
        let restored = try JSONDecoder().decode(WindowShortcuts.self, from: data)
        #expect(!restored.enabled)
        #expect(restored[.maximize] == nil)
        #expect(restored.layout(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) == .center)
        #expect(restored.layout(keyCode: shortcut.keyCode, modifiers: UInt32(cmdKey)) == nil)
        let old = WindowLayout.center.defaultShortcut
        #expect(restored.layout(keyCode: old.keyCode, modifiers: old.modifiers) == nil)
    }

    @Test @MainActor func recordClearRestoreAndRejectConflicts() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PreferenceStore(defaults: defaults)
        let settings = SettingsWindow(store: store, model: DemoModelClient(),
                                      hotKeys: HotKeys(action: { _ in }, windowAction: { _, _ in }), demo: true)
        defer { settings.close() }
        let window = try #require(settings.window)
        let root = try #require(window.contentView)
        func buttons(_ view: NSView) -> [NSButton] {
            [view as? NSButton].compactMap { $0 } + view.subviews.flatMap(buttons)
        }
        func button(_ label: String) throws -> NSButton {
            try #require(buttons(root).first { $0.accessibilityLabel() == label || $0.title == label })
        }
        func record(_ label: String, _ key: Int, _ flags: NSEvent.ModifierFlags, _ text: String = "") throws {
            let recorder = try button(label)
            recorder.performClick(nil)
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(key)))
            recorder.keyDown(with: event)
        }

        try button("Window Management").performClick(nil)
        for layout in WindowLayout.allCases {
            let chord = layout.defaultShortcut
            #expect(store.value.effectiveWindowShortcuts.layout(keyCode: chord.keyCode, modifiers: chord.modifiers) == layout)
        }
        let center = "Center shortcut"
        try record(center, kVK_ANSI_C, .command, "c")
        try record(center, kVK_LeftArrow, [.control, .option])
        try record(center, kVK_Escape, [])
        #expect(store.value.windowShortcuts == nil)
        try record(center, kVK_DownArrow, [.command, .shift])
        let changed = PreferenceStore(defaults: defaults).value.effectiveWindowShortcuts
        #expect(changed[.center]?.display == "⇧⌘↓")
        #expect(changed[.rightHalf] == WindowLayout.rightHalf.defaultShortcut)
        try button("AI").performClick(nil)
        try record("Open Toolbox or Chat shortcut", kVK_DownArrow, [.command, .shift])
        #expect(store.value.toolboxShortcut == nil)
        try record("Open Toolbox or Chat shortcut", kVK_ANSI_J, [.option, .control], "j")
        #expect(store.value.toolboxShortcut?.chord.display == "⌃⌥J")
        try button("Window Management").performClick(nil)
        try record(center, kVK_ANSI_J, [.option, .control], "j")
        #expect(store.value.effectiveWindowShortcuts == changed)
        try record(center, kVK_Delete, [])
        #expect(PreferenceStore(defaults: defaults).value.effectiveWindowShortcuts[.center] == nil)
        try button("Restore Defaults").performClick(nil)
        #expect(store.value.effectiveWindowShortcuts == WindowShortcuts(reserving: .copy))
    }
}
