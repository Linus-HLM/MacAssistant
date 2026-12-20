import AppKit
import Carbon.HIToolbox
import Testing
@testable import MacAssistant

struct TextOCRTests {
    @Test func EnglishSpacingAndLineWrapping() {
        #expect(OCRParagraph.clean("   Ｗe  are \n testing OCR，today！\n\n") == "We are testing OCR, today!")
        #expect(OCRParagraph.clean("recogni-\ntion and soft\u{00ad}\nware") == "recognition and software")
        #expect(OCRParagraph.clean("Time: 09 : 30 . Total: $ 12. 50 ( 10 % )") == "Time: 09:30. Total: $ 12.50 (10%)")
        #expect(OCRParagraph.clean("a@example.com   https://example.org/a?x=3.14") == "a@example.com https://example.org/a?x=3.14")
        #expect(OCRParagraph.clean(" \n\u{feff}\u{200b}\t") == "")
    }

    @Test func ChinesePunctuationAndMixedLanguages() {
        #expect(OCRParagraph.clean("今 天 是 星期三, \n我们 一起学习中文. ") == "今天是星期三，我们一起学习中文。")
        #expect(OCRParagraph.clean("請 問 :\n這是繁體中文 嗎 ?") == "請問：這是繁體中文嗎？")
        #expect(OCRParagraph.clean("中文（ OCR ） 測 試， 版本２.０。") == "中文（OCR）測試，版本 2.0。")
        #expect(OCRParagraph.clean("Hello, Mac Assistant!\n简体中文测试。繁體中文測試。") == "Hello, Mac Assistant! 简体中文测试。繁體中文測試。")
    }

    @Test func layoutUsesParagraphGapsWithoutSplittingWrappedLines() {
        for scale: CGFloat in [1, 2] {
            let lines = ["The morning train", "crossed the valley.", "我們到了車站，", "一起喝咖啡。"]
            let boxes = [150, 120, 60, 30].map { y in
                CGRect(x: 10, y: CGFloat(y) * scale, width: 148 * scale, height: 20 * scale)
            }
            let raw = OCRVision.textWithLayout(Array(zip(lines, boxes)))
            #expect(OCRParagraph.correctionDraft(raw) == "The morning train crossed the valley.\n\n我們到了車站，一起喝咖啡。")
            #expect(OCRParagraph.clean(raw) == "The morning train crossed the valley. 我們到了車站，一起喝咖啡。")
        }
    }

    @Test func twoLinesCanWrapOrStartNewParagraphs() {
        let first = ("First sentence.", CGRect(x: 10, y: 100, width: 200, height: 20))
        func format(x: CGFloat, y: CGFloat) -> String {
            let next = ("Second sentence.", CGRect(x: x, y: y, width: 160, height: 20))
            return OCRParagraph.correctionDraft(OCRVision.textWithLayout([first, next]))
        }
        #expect(format(x: 10, y: 72) == "First sentence. Second sentence.")
        #expect(format(x: 10, y: 45) == "First sentence.\n\nSecond sentence.")
        #expect(format(x: 42, y: 72) == "First sentence.\n\nSecond sentence.")
        #expect(OCRVision.textWithLayout([]).isEmpty)
    }

    @Test func listRowsPreserveItemBreaks() {
        let input = "備忘錄\n\n1. Call the\nstation\n2. Bring a map\n\n• 下午三點\n• 地點待定"
        #expect(OCRParagraph.correctionDraft(input) == "備忘錄\n\n1. Call the station\n2. Bring a map\n\n• 下午三點\n• 地點待定")
    }

    @Test func preservesGapsWhenTheModelOnlyReturnsOneBreak() {
        let result = OCRParagraph.correctedText("明天我们去公园。\n请记得带雨伞。", layout: "明天我们去公园。\n\n请记得带雨傘。")
        #expect(result == "明天我们去公园。\n\n请记得带雨伞。")
        let list = "Checklist\n1. Apples\n2. Tea"
        #expect(OCRParagraph.correctedText(list, layout: "Checklist\n\n1. Apples\n2. Tea") == list)
    }

    @Test func oldPreferencesAndShortcutConflicts() throws {
        var settings = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(Preferences()))
        #expect(settings.usesOCRAI)
        #expect(settings.effectiveOCRShortcut?.display == "⌃⌘A")
        #expect(settings.ocrConflict(.copy) == "Copy")
        #expect(settings.ocrConflict(.screenshot) == "Screenshot")
        #expect(settings.ocrConflict(HistorySettings().shortcut) == "Clipboard History")
        #expect(settings.historyConflict(.textOCR, excluding: .open) == "Text OCR")
        #expect(settings.ocrConflict(WindowLayout.center.defaultShortcut) != nil)
        settings.screenshotShortcut = .textOCR
        #expect(settings.effectiveOCRShortcut == nil)
        #expect(settings.effectiveScreenshotShortcut == .textOCR)
    }

    private func image() throws -> CGImage {
        let context = try #require(CGImage.screenshotContext(width: 280, height: 80))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0,y: 0,width: 280,height: 80))
        return try #require(context.makeImage())
    }

    @Test func modelReceivesJustTheCropAndDraft() throws {
        let screen = try image()
        let region = CGRect(x: 10,y: 5,width: 90,height: 30)
        let crop = try #require(screen.cropSelection(region, displaySize: CGSize(width: 140,height: 40)))
        var settings = Preferences()
        settings.model = ModelConfiguration(baseAddress:"http://localhost:9931/v1", identifier:"Other chat model")
        let config = settings.ocrModelConfiguration
        let request = try LocalModelClient.ocrRequest("Draft 測試", png: OCRVision.encode(crop), using: config)
        #expect(request.url?.absoluteString == "http://127.0.0.1:9931/v1/chat/completions")
        #expect(request.httpMethod == "POST")
        let body = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String:Any])
        #expect(json["model"] as? String == "ggml-org/LFM3-Omni-2B-GGUF:Q8_0")
        let messages = try #require(json["messages"] as? [[String:Any]])
        let parts = try #require(messages.last?["content"] as? [[String:Any]])
        #expect(parts.last?["text"] as? String == "OCR draft:\nDraft 測試")
        let url = try #require((parts.first?["image_url"] as? [String:String])?["url"])
        #expect(url.hasPrefix("data:image/png;base64,"))
        let bytes = try #require(Data(base64Encoded:String(url.dropFirst("data:image/png;base64,".count))))
        let bitmap = try #require(NSBitmapImageRep(data: bytes))
        #expect(bitmap.pixelsWide == 180 && bitmap.pixelsHigh == 60)
        let remote = ModelConfiguration(baseAddress: "https://example.com/v1")
        #expect(throws: ModelFailure.self) { try LocalModelClient.ocrRequest("test",png: OCRVision.encode(crop), using: remote) }
    }

    @Test func customOCRModelUsesTheCurrentServerAndKeepsChatIndependent() throws {
        var settings = Preferences()
        settings.model = ModelConfiguration(identifier: "chat-only")
        let previous = try JSONEncoder().encode(settings)
        settings = try JSONDecoder().decode(Preferences.self, from: previous)
        #expect(settings.ocrModelConfiguration.modelName == ModelConfiguration.defaultOCRModel)
        settings.ocrModelIdentifier = "  vision/local:Q4  "
        settings.model.baseAddress = "http://127.0.0.1:8090/v1"
        let request = try LocalModelClient.ocrRequest("Draft", png: OCRVision.encode(image()),
                                                      using: settings.ocrModelConfiguration)
        #expect(request.url?.absoluteString == "http://127.0.0.1:8090/v1/chat/completions")
        let body = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "vision/local:Q4")
        #expect(settings.model.modelName == "chat-only")
        settings.ocrModelIdentifier = "  "
        #expect(settings.ocrModelConfiguration.modelName == ModelConfiguration.defaultOCRModel)
    }

    private struct Corrector: OCRCorrecting {
        let output: String?
        var expectedDraft: String?
        func correctOCR(_ text: String, png: Data, using configuration: ModelConfiguration) async throws -> String {
            if let expectedDraft { #expect(text == expectedDraft) }
            guard let output else { throw ModelFailure.unavailable }
            return output
        }
    }

    @Test @MainActor func singleDraftThenTwoCorrectedParagraphs() async throws {
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let service = Corrector(output: "\nFirst paragraph.\r\n\r\n第二段。\n", expectedDraft: "First paragrapn.\n\n第二段。")
        let ocr = TextOCR(board: clipboard, service: service) {
            _ in "First\nparagrapn.\n\n第二段。"
        }
        var events: [OCRStage] = []
        await ocr.start(try image(), ai: ModelConfiguration()) { stage in
            events.append(stage)
            if stage == .correcting { #expect(clipboard.string(forType: .string) == "First paragrapn. 第二段。") }
        }.value
        #expect(events == [.recognizing,.formatting,.correcting,.corrected])
        #expect(clipboard.string(forType: .string) == "First paragraph.\n\n第二段。")
    }

    @Test @MainActor func preservesHeadingListAndIndentation() async throws {
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let list = "Checklist\n\n1. First item\n   • 詳細資料\n2. Second item"
        let ocr = TextOCR(board: clipboard, service: Corrector(output: list)) { _ in "Checklist" }
        await ocr.start(try image(), ai: ModelConfiguration()) { _ in }.value
        #expect(clipboard.string(forType: .string) == list)
    }

    @Test @MainActor func disabledAIOrFailureLeavesDraft() async throws {
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        for ai in [false,true] {
            for output in [nil, "  \n"] as [String?] {
                let ocr = TextOCR(board:clipboard,service:Corrector(output: output)) { _ in "繁 體\n中 文 ." }
                var events: [OCRStage] = []
                await ocr.start(try image(),ai: ai ? ModelConfiguration() : nil) { events.append($0) }.value
                #expect(events == (ai ? [.recognizing,.formatting,.correcting,.correctionFailed] : [.recognizing,.formatting,.copied]))
                #expect(clipboard.string(forType:.string) == "繁體中文。")
            }
        }
    }

    @Test @MainActor func preserveNewerCopiesAndEmptySelection() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for stage in [OCRStage.recognizing, .correcting] {
            let ocr = TextOCR(board: board, service: Corrector(output:"late")) { _ in "draft" }
            var last: OCRStage?
            await ocr.start(try image(),ai:ModelConfiguration()) { value in
                if value == stage { board.clearContents(); board.setString("newer", forType:.string) }
                last = value
            }.value
            #expect(last == .changedClipboard)
            #expect(board.string(forType:.string) == "newer")
        }
        let blank = TextOCR(board: board, service: Corrector(output:"ignored")) { _ in "\n   " }
        let before = board.changeCount
        var events: [OCRStage] = []
        await blank.start(try image(),ai:ModelConfiguration()) { events.append($0) }.value
        #expect(events == [.recognizing,.noText])
        #expect(board.changeCount == before)
    }

    @Test @MainActor func newCaptureCancelsThePreviousOne() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let ocr = TextOCR(board: board, service: Corrector(output:"old")) { _ in "new" }
        var first: [OCRStage] = []
        let old = ocr.start(try image(),ai:ModelConfiguration()) { first.append($0) }
        await ocr.start(try image(),ai:nil) { _ in }.value
        await old.value
        #expect(first == [.recognizing])
        #expect(board.string(forType:.string) == "new")
    }
}

extension TextOCRTests {
    @Test @MainActor func hotkeyIsExclusiveAndCanBeReassigned() async throws {
        _ = NSApplication.shared
        let keys = HotKeys(action: { _ in Issue.record("Unexpected AI action") },
                           windowAction: { _, _ in Issue.record("Unexpected window shortcut") })
        var invocations = 0
        keys.ocrAction = { invocations += 1 }
        keys.screenshotAction = { Issue.record("Opened screenshot editor") }
        keys.configure(Preferences())

        func press(_ code: Int, _ flags: CGEventFlags) throws -> Bool {
            let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true))
            key.flags = flags
            let passed = keys.handle(.keyDown, event: key)
            #expect(keys.handle(.keyUp, event: key) == passed)
            return passed
        }
        let modifiers: CGEventFlags = [.maskControl, .maskCommand]
        #expect(try press(kVK_ANSI_A, .maskCommand))
        #expect(try !press(kVK_ANSI_A, modifiers))
        keys.screenshotActive = true
        #expect(try press(kVK_ANSI_A, modifiers))
        keys.screenshotActive = false
        keys.recordingShortcut = true
        #expect(try press(kVK_ANSI_A, modifiers))
        keys.recordingShortcut = false
        var custom = Preferences()
        custom.ocrShortcut = Shortcut(keyCode: UInt32(kVK_ANSI_B), modifiers: UInt32(cmdKey | controlKey), key: "B")
        keys.configure(custom)
        #expect(try press(kVK_ANSI_A, modifiers))
        #expect(try !press(kVK_ANSI_B, modifiers))
        for _ in 0..<100 where invocations < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(invocations == 2)
    }

    private final class ModelListStub: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let url = request.url!
            let data = Data(#"{"data":[{"id":"vision-a"},{"id":"embed","tags":["embedding"]},{"id":"vision-b"}]}"#.utf8)
            let response = HTTPURLResponse(url: url, statusCode: url.path == "/v1/models" ? 200 : 404,
                                           httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test @MainActor func settingsDefaultOnAndPersistIndependently() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PreferenceStore(defaults: defaults)
        let originalModel = store.value.model
        let keys = HotKeys(action: { _ in }, windowAction: { _, _ in })
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [ModelListStub.self]
        let settings = SettingsWindow(store: store, model: LocalModelClient(configuration: session), hotKeys: keys, demo: false)
        defer { settings.close() }
        let root = try #require(settings.window?.contentView)
        func control(_ view: NSView, _ name: String) -> NSControl? {
            if let item = view as? NSControl, item.accessibilityLabel() == name { return item }
            for child in view.subviews {
                if let match = control(child, name) { return match }
            }
            return nil
        }
        let tab = try #require(control(root,"Text OCR") as? NSButton)
        tab.performClick(nil)
        let field = try #require(control(root, "OCR correction model") as? NSComboBox)
        let save = try #require(control(root, "Save OCR model") as? NSButton)
        let restore = try #require(control(root, "Restore default OCR model") as? NSButton)
        #expect(field.stringValue == ModelConfiguration.defaultOCRModel)
        #expect(field.isEditable)
        field.stringValue = "  custom/vision:Q8  "
        for _ in 0..<100 where field.numberOfItems == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(field.objectValues as? [String] == ["vision-a", "vision-b"])
        #expect(field.stringValue == "  custom/vision:Q8  ")
        save.performClick(nil)
        #expect(field.stringValue == "custom/vision:Q8")
        let toggle = try #require(control(root, "Use AI for OCR correction") as? NSSwitch)
        #expect(toggle.state == .on)
        toggle.state = .off
        _ = toggle.sendAction(toggle.action, to: toggle.target)
        let saved = PreferenceStore(defaults:defaults).value
        #expect(!saved.usesOCRAI)
        #expect(saved.model == originalModel)
        #expect(saved.ocrModelConfiguration.modelName == "custom/vision:Q8")
        restore.performClick(nil)
        #expect(field.stringValue == ModelConfiguration.defaultOCRModel)
        let restored = PreferenceStore(defaults: defaults).value
        #expect(restored.ocrModelIdentifier == nil)
        #expect(!restored.usesOCRAI)
        #expect(restored.model == originalModel)
        let record = try #require(control(root,"Text OCR shortcut") as? NSButton)
        #expect(record.title == "⌃⌘A")
        record.performClick(nil)
        let conflict = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .control],
            timestamp: 0, windowNumber: settings.window!.windowNumber, context: nil, characters: "z",
            charactersIgnoringModifiers: "z", isARepeat: false, keyCode: UInt16(kVK_ANSI_Z)))
        record.keyDown(with: conflict)
        #expect(store.value.effectiveOCRShortcut == .textOCR)
        #expect(store.value.effectiveScreenshotShortcut == .screenshot)
    }
}

extension TextOCRTests {
    @Test @MainActor func dragOnlySelectionUsesRetinaPixelsAndDoesNotOpenEditor() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 140, height: 40)
        let source = try image()
        let panel = ScreenshotPanel(frame: bounds)
        defer { panel.close() }
        let view = RegionSelector(frame: bounds, image: source, candidates: [])
        panel.contentView = view
        var crops: [CGImage] = []
        view.selected = { rect, id in
            #expect(id == nil)
            if let crop = source.cropSelection(rect, displaySize: bounds.size) { crops.append(crop) }
        }
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: view.convert(CGPoint(x: x, y: y), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, 20, 8))
        view.mouseUp(with: try event(.leftMouseUp, 20, 8))
        #expect(crops.isEmpty)
        view.mouseDown(with: try event(.leftMouseDown, 120, 32))
        view.mouseDragged(with: try event(.leftMouseDragged, 20, 8))
        #expect(crops.isEmpty)
        view.mouseUp(with: try event(.leftMouseUp, 20, 8))
        #expect(crops.count == 1)
        #expect(crops.first?.width == 200 && crops.first?.height == 48)
    }
}
