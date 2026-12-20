import AppKit
import Carbon.HIToolbox
import CryptoKit
import Testing
@testable import MacAssistant

struct ClipboardHistoryTests {
    private func archiveURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("History.sqlite")
    }

    @Test func defaultShortcutsAndMigration() throws {
        let old = Preferences()
        var settings = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(old))
        let binding = Shortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(controlKey), key: "C")
        #expect(settings.historySettings.enabled)
        #expect(settings.historySettings.retentionDays == 7)
        #expect(settings.historyCommand(for: binding) == .open)
        #expect(settings.historyConflict(binding, excluding: .open) == nil)
        #expect(settings.historyConflict(binding, excluding: .sequence) == "Clipboard History")
        #expect(settings.historyConflict(.copy, excluding: .open) == "Copy")
        #expect(settings.historyConflict(.screenshot, excluding: .open) == "Screenshot")
        settings.history = HistorySettings()
        settings.history?.enabled = false
        settings.history?.retentionDays = 90
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(settings))
        #expect(decoded.historySettings == settings.historySettings)
        #expect(decoded.effectiveScreenshotShortcut == old.effectiveScreenshotShortcut)
    }

    @Test @MainActor func concealedAndExcludedCopiesAreSkippedAsAGroup() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let settings = HistorySettings()
        func capture(_ app: String? = nil) -> ClipContent? {
            ClipContent.capture(board, settings: settings, source: app)
        }
        #expect(ClipContent.plain("sample").write(to: board))
        #expect(capture("com.apple.Passwords") == nil)
        #expect(capture("com.1password.1password.helper") == nil)
        #expect(capture("com.apple.TextEdit")?.text == "sample")
        for marker in ClipContent.concealed.union([ClipContent.sourceType, ClipContent.remote]) {
            board.clearContents()
            let first = NSPasteboardItem()
            first.setString("one", forType: .string)
            let second = NSPasteboardItem()
            second.setString("two", forType: .string)
            second.setString("com.apple.Passwords", forType: .init(marker))
            #expect(board.writeObjects([first, second]))
            #expect(capture() == nil)
            if marker == ClipContent.remote {
                #expect(ClipContent.capture(board, settings: settings, source: nil, allowRemote: true)?.text == "one\ntwo")
            }
        }
    }

    @Test @MainActor func restoringRichAndPlainText() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("Example", forType: .string)
        item.setString("<strong>Example</strong>", forType: .html)
        item.setString("custom", forType: .init("local.example.test"))
        #expect(board.writeObjects([item]))
        let content = try #require(ClipContent.capture(board, settings: HistorySettings(), source: nil))
        #expect(content.write(to: board, as: .plain, newline: true))
        #expect(board.string(forType: .string) == "Example\n")
        #expect(board.pasteboardItems?.first?.types == [.string])
        #expect(content.write(to: board, as: .format(NSPasteboard.PasteboardType.html.rawValue)))
        #expect(board.pasteboardItems?.first?.types == [.html])
        #expect(ClipContent.capture(board, settings: HistorySettings(), source: nil)?.text == "Example")
        #expect(content.write(to: board))
        #expect(ClipContent.capture(board, settings: HistorySettings(), source: nil) == content)
    }

    @Test @MainActor func multipleFilesStayTogether() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let urls = ["/tmp/first file.pdf", "/tmp/other.txt"].map { URL(fileURLWithPath: $0) }
        let items = urls.map { url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        #expect(board.writeObjects(items))
        let group = try #require(ClipContent.capture(board, settings: HistorySettings(), source: nil))
        let entry = try #require(group.entry(source: "Finder", bundle: nil))
        #expect(entry.kind == .file && entry.count == 2)
        #expect(entry.matches("other first"))
        #expect(group.write(to: board, as: .plain))
        #expect(ClipContent.capture(board, settings: HistorySettings(), source: nil)?.urls == urls)
    }

    @Test func typeAndSearch() throws {
        #expect(ClipKind.classify("http://example.com") == .link)
        #expect(ClipKind.classify("a@example.com") == .email)
        #expect(ClipKind.classify("a@example.com b") == .text)
        #expect(ClipKind.classify("#EAC") == .color)
        var item = try #require(ClipContent.plain("Café 週末").entry(source: "TextEdit", bundle: nil))
        item.name = "First draft"
        item.recognized = "Stitched Image"
        item.qr = "https://example.com"
        #expect(item.matches("DRAFT cafe 週末"))
        #expect(item.matches("stitched example TEXTEDIT"))
        #expect(!item.matches("example nowhere"))
    }

    @Test func encryptedPersistenceAndExpiration() async throws {
        let url = archiveURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let key = SymmetricKey(size: .bits256)
        let store = HistoryArchive(url: url, key: key)
        _ = try await store.open(retention: 7)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        func add(_ string: String) async throws -> UUID {
            let item = try await store.record(.plain(string), source: "Sample App", bundle: nil, at: date)
            return try #require(item).id
        }
        let id = try await add("private content marker")
        try await store.change(id, .rename("private name marker"))
        try await store.change(id, .pin)
        let again = try await add("private content marker")
        #expect(id == again)
        let other = try await add("expire after seven days")
        let snippet = try await add("permanent")
        try await store.change(snippet, .snippet("Greeting"))
        let bytes = try Data(contentsOf: url)
        #expect(bytes.range(of: Data("private content marker".utf8)) == nil)
        #expect(bytes.range(of: Data("private name marker".utf8)) == nil)
        let reloaded = HistoryArchive(url: url, key: key)
        let first = try await reloaded.open(retention: 7, now: date.addingTimeInterval(6 * 86_400))
        #expect(first.count == 3)
        #expect(first.first(where: { $0.id == id })?.name == "private name marker")
        let second = try await reloaded.prune(retention: 7, now: date.addingTimeInterval(8 * 86_400))
        #expect(Set(second.map(\.id)) == [id, snippet])
        await #expect(throws: HistoryArchive.Failure.missing) { try await reloaded.content(other) }
        try await reloaded.change(id, .edit("updated@example.org"))
        let value = try await reloaded.content(id)
        #expect(value.text == "updated@example.org")
        try await reloaded.remove([id, snippet])
        let remaining = await reloaded.entries
        #expect(remaining.isEmpty)
    }

    @Test func sequenceIgnoresPinOrderAndResetsOnTimeout() throws {
        var sequence = PasteSequence()
        let now = Date()
        var first = try #require(ClipContent.plain("first").entry(source:"Test", bundle:nil, now:now))
        first.pinned = true
        let last = try #require(ClipContent.plain("last").entry(source:"Test", bundle:nil, now:now.addingTimeInterval(2)))
        let entries = [first, last]
        #expect(sequence.next(entries: entries, now: 0, timeout: 60) == last.id)
        #expect(sequence.next(entries: entries, now: 1, timeout: 60) == first.id)
        #expect(sequence.next(entries: entries, now: 2, timeout: 60) == last.id)
        #expect(sequence.next(entries: entries, now: 63, timeout: 60) == last.id)
    }
}

@MainActor
extension ClipboardHistoryTests {
    @Test func panelClipsMaterialAndContentToTheSameCorners() throws {
        _ = NSApplication.shared
        let radius = HistoryPanel.cornerRadius
        let view = HistoryPanel.background(size: CGSize(width: 820, height: 524), radius: radius)
        #expect(view.layer?.masksToBounds == true)
        #expect(view.layer?.cornerRadius == radius)
        let mask = try #require(view.maskImage)
        #expect(mask.resizingMode == .stretch)
        let edges = mask.capInsets
        #expect([edges.left, edges.right, edges.top, edges.bottom].allSatisfy { $0 == radius })
        let data = try #require(mask.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: data))
        for x in [0, bitmap.pixelsWide - 1] {
            for y in [0, bitmap.pixelsHigh - 1] {
                #expect(bitmap.colorAt(x: x, y: y)?.alphaComponent == 0)
            }
            #expect(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.alphaComponent == 1)
        }
        #expect(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.alphaComponent == 1)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func monitorPasteAndKeyboardActions() async throws {
        _ = NSApplication.shared
        let url = archiveURL()
        let board = NSPasteboard.withUniqueName()
        let store = HistoryArchive(url: url, key: SymmetricKey(size: .bits256))
        #expect(ClipContent.plain("preexisting").write(to: board))
        var pasted: [String] = []
        let history = ClipboardHistory(board: board, archive: store) { pid in
            #expect(pid == NSRunningApplication.current.processIdentifier)
            pasted.append(board.string(forType: .string) ?? "")
            return true
        }
        defer {
            history.stop()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        var settings = HistorySettings()
        settings.excluded = []
        history.configure(settings)
        try await waitUntil { history.ready }
        history.checkForCopy()
        #expect(history.entries.isEmpty)
        settings.enabled = false
        history.configure(settings)
        #expect(ClipContent.plain("while paused").write(to: board))
        settings.enabled = true
        history.configure(settings)
        history.checkForCopy()
        #expect(ClipContent.plain("first").write(to: board))
        history.checkForCopy()
        try await waitUntil { history.entries.count == 1 }
        let target = NSRunningApplication.current
        let pid = target.processIdentifier
        #expect(ClipContent.plain("second").write(to: board))
        history.pasteNext(to: pid)
        history.pasteNext(to: pid)
        try await waitUntil { pasted.count == 2 }
        #expect(pasted == ["second\n", "first\n"])
        history.checkForCopy()
        #expect(history.entries.map(\.text) == ["second","first"])
        let browser = HistoryBrowser(history: history)
        browser.reset(target: target)
        func press(_ code: Int, _ flags: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: UInt16(code)))
            #expect(browser.key(event))
        }
        try press(kVK_DownArrow)
        #expect(browser.current?.text == "first")
        try press(kVK_ANSI_E, .command)
        browser.draft = "Title"
        try press(kVK_Return)
        try await waitUntil { browser.current?.name == "Title" }
        try press(kVK_ANSI_Period, .command)
        try await waitUntil { history.entries.first?.pinned == true }
        browser.query = "Title"
        #expect(browser.results.count == 1)
        try press(kVK_Return)
        try await waitUntil { pasted.count == 3 }
        #expect(pasted.last == "first")
        browser.query = "second"
        try press(kVK_Return, .command)
        try await waitUntil { board.string(forType: .string) == "second" }
        #expect(pasted.count == 3)
        try press(kVK_ANSI_K, .command)
        browser.actionQuery = "pin entry"
        #expect(browser.actions.count == 1)
        try press(kVK_Escape)
        try press(kVK_ANSI_P, .command)
        browser.actionQuery = "Images"
        try press(kVK_Return)
        #expect(browser.kind == .image && browser.results.isEmpty)
        browser.reset(target: target)
        try press(kVK_ANSI_X, [.command, .shift])
        browser.actionQuery = "All Entries"
        try press(kVK_Return)
        #expect(browser.page == .confirm && history.entries.count == 2)
        try press(kVK_Return)
        try await waitUntil { history.entries.isEmpty }
    }

    @Test func imageAndColorCopies() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let canvas = try #require(CGImage.screenshotContext(width: 36, height: 30))
        let bitmap = NSBitmapImageRep(cgImage: try #require(canvas.makeImage()))
        let data = try #require(bitmap.representation(using: .tiff, properties: [:]))
        #expect(board.setData(data, forType: .tiff))
        let content = try #require(ClipContent.capture(board, settings: HistorySettings(), source: nil))
        let image = try #require(content.entry(source: "Test", bundle: nil))
        #expect(image.kind == .image && image.pixels == "36 × 30")
        #expect(image.thumbnail != nil)
        #expect(content.write(to: board, as: .png))
        #expect(board.data(forType: .png) != nil)
        let sample = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        board.clearContents()
        #expect(board.writeObjects([sample]))
        let native = try #require(ClipContent.capture(board, settings: HistorySettings(), source: nil))
        #expect(native.text == "#FF0000")
        #expect(native.write(to: board, as: .plain))
        #expect(board.string(forType: .string) == "#FF0000")
        #expect(ClipKind.classify("rgb(255, 110, 19)") == .color)
        #expect(ClipKind.classify("rgba(255, 110, 19, 0.3)") == .color)
        #expect(ClipKind.classify("rgb(300, 110, 19)") == .text)
    }
}

extension ClipboardHistoryTests {
    @Test @MainActor func globalHistoryShortcutDispatch() async throws {
        let listener = HotKeys(action: { _ in Issue.record("Unexpected AI action") },
                               windowAction: { _, _ in Issue.record("Unexpected layout") })
        listener.configure(Preferences())
        var actions = [HistorySettings.Command]()
        listener.historyAction = { key, _ in actions.append(key) }
        func press(_ flags: CGEventFlags) throws -> Bool {
            let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true))
            down.flags = flags
            let pass = listener.handle(.keyDown, event: down)
            #expect(listener.handle(.keyUp, event: down) == pass)
            return pass
        }
        #expect(try press(.maskCommand))
        #expect(try !press(.maskControl))
        try await waitUntil { actions == [.open] }
        listener.recordingShortcut = true
        #expect(try press(.maskControl))
        listener.recordingShortcut = false
        listener.historyOpen = true
        #expect(try !press(.maskControl))
        try await waitUntil { actions == [.open, .open] }
    }

    @Test func archivedThumbnailsLoadOnDemandAfterMetadataChanges() async throws {
        let url = archiveURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let key = SymmetricKey(size: .bits256)
        let store = HistoryArchive(url: url, key: key)
        _ = try await store.open(retention: 7)
        let context = try #require(CGImage.screenshotContext(width: 180, height: 120))
        context.fill(CGRect(x: 0, y: 0, width: 180, height: 120))
        let png = try OCRVision.encode(try #require(context.makeImage()))
        let content = ClipContent(items: [[.init(type: "public.png", data: png)]])
        let item = try await store.record(content, source: "Sample", bundle: nil)
        let id = try #require(item).id
        let original = try #require(try await store.thumbnail(id))
        let rows = await store.entries
        #expect(rows.first?.thumbnail == nil)
        try await store.change(id, .pin)
        try await store.change(id, .rename("Diagram"))
        try await store.change(id, .recognized("Caption", ""))
        _ = try await store.record(content, source: "Sample", bundle: nil)

        let reopened = HistoryArchive(url: url, key: key)
        let entries = try await reopened.open(retention: 7)
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry.pinned && entry.name == "Diagram")
        #expect(entry.recognized == "Caption")
        #expect(entry.thumbnail == nil)
        #expect(try await reopened.thumbnail(id) == original)
        let preview = try await reopened.preview(id)
        #expect(preview.image?.width == 180)
        try await reopened.remove([id])
        #expect(try await reopened.thumbnail(id) == nil)
    }

    private final class TestBundleMarker {}

    @Test func qrCodesAreRecognizedOnDevice() async throws {
        let generator = try #require(CIFilter(name: "CIQRCodeGenerator"))
        generator.setValue(Data("https://example.com".utf8), forKey: "inputMessage")
        let output = try #require(generator.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)))
        let data = try #require(CIContext().pngRepresentation(of: output, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()))
        let executable = Bundle(for: TestBundleMarker.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("MacAssistant")
        let qr = try await RecognitionWorker.run(data, mode: .fast, executable: executable).qr
        #expect(qr == "https://example.com")
    }
}

extension ClipboardHistoryTests {
    @Test @MainActor func shortcutsAndHistoryControlsPersist() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = PreferenceStore(defaults: defaults)
        let listener = HotKeys(action: { _ in }, windowAction: { _, _ in })
        let controller = SettingsWindow(store: prefs, model: DemoModelClient(), hotKeys: listener, demo: true)
        defer { controller.close() }
        controller.showHistoryPage()
        let window = try #require(controller.window)
        let root = try #require(window.contentView)
        func controls(_ view: NSView) -> [NSControl] {
            [view as? NSControl].compactMap { $0 } + view.subviews.flatMap(controls)
        }
        let fields = controls(root)
        func record(_ label: String, _ key: Int, _ flags: NSEvent.ModifierFlags, _ text: String) throws {
            let button = try #require(fields.first(where: { $0.accessibilityLabel() == label }) as? NSButton)
            button.performClick(nil)
            #expect(listener.recordingShortcut)
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(key)))
            button.keyDown(with: event)
            #expect(!listener.recordingShortcut)
        }
        var updates: [HistorySettings] = []
        controller.onHistoryChanged = { updates.append($0) }
        try record("Clipboard History shortcut", kVK_ANSI_C, .command, "c")
        try record("Clipboard History shortcut", kVK_ANSI_Z, [.control, .command], "z")
        try record("Paste Sequentially shortcut", kVK_ANSI_C, .control, "c")
        #expect(updates.isEmpty)
        try record("Paste Sequentially shortcut", kVK_ANSI_V, .control, "v")
        #expect(updates.last?.sequenceShortcut?.display == "⌃V")
        try record("Paste Sequentially shortcut", kVK_Delete, [], "")
        #expect(updates.last?.sequenceShortcut == nil)
        try record("Clipboard History shortcut", kVK_ANSI_H, [.control, .option], "h")
        let toggle = try #require(fields.first(where: { $0.accessibilityLabel() == "Record new copies" }) as? NSSwitch)
        toggle.state = .off
        _ = toggle.sendAction(toggle.action, to: toggle.target)
        let retention = try #require(fields.first(where: { $0.accessibilityLabel() == "Keep history for" }) as? NSPopUpButton)
        retention.selectItem(withTag: 30)
        _ = retention.sendAction(retention.action, to: retention.target)
        let loaded = PreferenceStore(defaults: defaults).value.historySettings
        #expect(loaded.shortcut.display == "⌃⌥H")
        #expect(loaded.retentionDays == 30)
        #expect(!loaded.enabled)
        #expect(updates.last == loaded)
    }
}
