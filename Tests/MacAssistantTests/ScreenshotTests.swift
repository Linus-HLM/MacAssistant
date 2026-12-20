import AppKit
import Carbon.HIToolbox
import Testing
@testable import MacAssistant

struct ScreenshotTests {
    private func sample(width: Int = 320, height: Int = 900) throws -> CGImage {
        let context = try #require(CGImage.screenshotContext(width: width, height: height))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for y in stride(from: 0, to: height, by: 17) {
            context.setFillColor(gray: CGFloat(y * 73 % 200) / 255, alpha: 1)
            context.fill(CGRect(x: 4, y: y, width: 30 + (y * 41) % (width - 40), height: 7))
        }
        return try #require(context.makeImage())
    }

    private func bytes(_ image: CGImage) throws -> Data {
        let context = try #require(CGImage.screenshotContext(width: image.width, height: image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try #require(context.data), count: context.bytesPerRow * image.height)
    }

    @Test func dragAndRetinaCrop() throws {
        let rect = ScreenshotMark.box(CGPoint(x: 135, y: 190), CGPoint(x: 20, y: 115))
        let source = try sample()
        let crop = try #require(source.cropSelection(rect, displaySize: CGSize(width: 160, height: 450)))
        let expected = try #require(source.cropping(to: CGRect(x: 40, y: 230, width: 230, height: 150)))
        #expect(crop.width == 230 && crop.height == 150)
        #expect(try bytes(crop) == bytes(expected))
    }

    @Test func windowOnSecondaryDisplayRetainsFullFrame() throws {
        let left = CGRect(x: -1440, y: -150, width: 1440, height: 900)
        let item = WindowCandidate(id: 1, frame: CGRect(x: -250, y: -100, width: 850, height: 600), name: "Editor")
        let local = try #require(item.onDisplay(left))
        #expect(local.frame == CGRect(x: 1190, y: 50, width: 850, height: 600))
        #expect(item.onDisplay(CGRect(x: 1000, y: 0, width: 1000, height: 800)) == nil)
    }

    @Test @MainActor func clickSelectsFrontWindowAndDragOverridesIt() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let front = WindowCandidate(id: 12, frame: CGRect(x: 150, y: 100, width: 400, height: 250), name: "Notes")
        let back = WindowCandidate(id: 14, frame: CGRect(x: 50, y: 60, width: 700, height: 400), name: "Editor")
        let view = RegionSelector(frame: bounds, image: try sample(width: 1000, height: 700), candidates: [front, back])
        let panel = ScreenshotPanel(frame: bounds)
        panel.contentView = view
        defer { panel.close() }
        var selected: [(CGRect, CGWindowID?)] = []
        view.selected = { selected.append(($0, $1)) }
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: view.convert(CGPoint(x: x, y: y), to: nil),
                modifierFlags: [], timestamp: 1, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseMoved(with: try event(.mouseMoved, 250, 180))
        #expect(view.hovered == front)
        view.mouseDown(with: try event(.leftMouseDown, 250, 180))
        view.mouseUp(with: try event(.leftMouseUp, 251, 181))
        #expect(selected.last?.0 == front.frame && selected.last?.1 == front.id)
        view.mouseDown(with: try event(.leftMouseDown, 70, 110))
        view.mouseUp(with: try event(.leftMouseUp, 70, 110))
        #expect(selected.last?.0 == back.frame && selected.last?.1 == back.id)
        view.mouseDown(with: try event(.leftMouseDown, 300, 220))
        view.mouseDragged(with: try event(.leftMouseDragged, 100, 60))
        #expect(view.hovered == nil)
        view.mouseUp(with: try event(.leftMouseUp, 100, 60))
        #expect(selected.last?.0 == CGRect(x: 100, y: 60, width: 200, height: 160))
        #expect(selected.last?.1 == nil)
        view.mouseDown(with: try event(.leftMouseDown, 900, 680))
        view.mouseUp(with: try event(.leftMouseUp, 900, 680))
        #expect(selected.count == 3)
    }

    @Test @MainActor func editorStaysAtSelectionAndToolbarFits() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 1050, height: 750)
        let panel = ScreenshotPanel(frame: frame)
        defer { panel.close() }
        for region in [CGRect(x: 830, y: 35, width: 200, height: 320),
                       CGRect(x: 5, y: 420, width: 220, height: 330), frame] {
            let source = try sample(width: Int(region.width * 2), height: Int(region.height * 2))
            let canvas = ScreenshotCanvas(source: source, scale: 2)
            let editor = ScreenshotEditor(frame: frame, canvas: canvas, region: region,
                                          backdrop: NSImage(size: frame.size), canScroll: true)
            panel.contentView = editor
            editor.layoutSubtreeIfNeeded()
            #expect(canvas.convert(canvas.bounds, to: editor) == region)
            let bar = try #require(editor.subviews.compactMap { $0 as? NSStackView }.first)
            #expect(frame.contains(bar.frame))
            if region != frame { #expect(!bar.frame.intersects(region)) }
        }
    }

    @Test func scrollingMatchesOriginalPixels() async throws {
        let page = try sample()
        func frame(_ offset: Int) throws -> CGImage {
            try #require(page.cropping(to: CGRect(x: 0, y: offset, width: 320, height: 300)))
        }
        let stitcher = ScrollStitcher(try frame(0))
        let repeated = await stitcher.append(try frame(0))
        #expect(repeated == .unchanged)
        for y in [2, 26, 143, 266, 320, 440, 600] {
            let progress = await stitcher.append(try frame(y))
            #expect(progress == .added(300 + y))
        }
        let stitched = try #require(await stitcher.finish())
        #expect(stitched.height == page.height)
        let identical = try bytes(stitched) == bytes(page)
        #expect(identical)
        let repeatedFinish = await stitcher.finish()
        #expect(repeatedFinish === stitched)
        let afterFinish = await stitcher.append(try frame(0))
        #expect(afterFinish == .limitReached)
    }

    @Test func doneDrainsPendingScrollWithoutResamplingIdlePage() {
        var idle = ScrollSampling()
        idle.end()
        #expect(!idle.needsFrame)

        var settled = ScrollSampling()
        settled.scrolled(at: 10)
        settled.sampled(at: 10.5)
        #expect(!settled.needsFrame)
        settled.end()
        #expect(!settled.needsFrame)

        var active = ScrollSampling()
        active.scrolled(at: 10)
        active.sampled(at: 10.1)
        active.scrolled(at: 10.2)
        active.end()
        #expect(active.needsFrame)
        active.sampled(at: 10.42)
        #expect(!active.needsFrame)
    }

    @Test func fastScrollAndHoverChange() async throws {
        let page = try sample()
        let initial = try #require(page.cropping(to: CGRect(x: 0, y: 0, width: 320, height: 300)))
        let next = try #require(page.cropping(to: CGRect(x: 0, y: 222, width: 320, height: 300)))
        let stitcher = ScrollStitcher(initial)
        let progress = await stitcher.append(next)
        try #require(progress == .added(522))

        let context = try #require(CGImage.screenshotContext(width: 320, height: 300))
        context.draw(next, in: CGRect(x: 0, y: 0, width: 320, height: 300))
        context.setFillColor(gray: 0.35, alpha: 1)
        context.fill(CGRect(x: 35, y: 100, width: 180, height: 24))
        let changed = try #require(context.makeImage())
        let hover = await stitcher.append(changed)
        #expect(hover == .unchanged)
        let stitched = try #require(await stitcher.finish())
        let original = try #require(page.cropping(to: CGRect(x: 0, y: 0, width: 320, height: 522)))
        let identical = try bytes(stitched) == bytes(original)
        #expect(identical)
    }

    @Test func scrollBounceAndFixedSidebarDoNotDuplicateRows() async throws {
        let page = try sample()
        func frame(_ offset: Int) throws -> CGImage {
            let ctx = try #require(CGImage.screenshotContext(width: 320, height: 300))
            let crop = try #require(page.cropping(to: CGRect(x: 0, y: offset, width: 320, height: 300)))
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 320, height: 300))
            ctx.setFillColor(gray: 0.8, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 110, height: 300))
            ctx.setFillColor(gray: 0.2, alpha: 1)
            for y in stride(from: 0, to: 300, by: 13) {
                ctx.fill(CGRect(x: 0, y: y, width: 110, height: 6))
            }
            return try #require(ctx.makeImage())
        }
        let stitcher = ScrollStitcher(try frame(0))
        let first = await stitcher.append(try frame(98))
        #expect(first == .added(398))
        let bounce = await stitcher.append(try frame(80))
        #expect(bounce == .unchanged)
        let resumed = await stitcher.append(try frame(144))
        #expect(resumed == .added(444))
    }

    @Test @MainActor func doneCopiesAnnotatedImageAndExits() async throws {
        _ = NSApplication.shared
        let temporary = NSPasteboard.withUniqueName()
        defer { temporary.releaseGlobally() }
        var active = true
        let controller = ScreenshotController { active = $0 }
        let page = try sample()
        let stitcher = ScrollStitcher(try #require(page.cropping(to: CGRect(x: 0, y: 0, width: 320, height: 300))))
        let next = try #require(page.cropping(to: CGRect(x: 0, y: 115, width: 320, height: 300)))
        _ = await stitcher.append(next)
        let joined = try #require(await stitcher.finish())
        let mark = ScreenshotMark(tool: .cover, color: .red, points: [CGPoint(x: 10, y: 10), CGPoint(x: 40, y: 40)])
        #expect(controller.copyFinishedScroll(joined, scale: 2, marks: [mark], to: temporary))
        #expect(!active)
        let png = try #require(temporary.data(forType: .png))
        let copied = try #require(NSBitmapImageRep(data: png)?.cgImage)
        #expect(copied.height == 415)
        let marked = try bytes(copied)
        let offset = (40 * copied.width + 40) * 4
        #expect(Array(marked[offset..<(offset + 4)]) == [0, 0, 0, 255])
        #expect(try marked.suffix(6400) == bytes(joined).suffix(6400))
    }

    @Test func noOverlapKeepsLastGoodFrame() async throws {
        let page = try sample()
        let initial = try #require(page.cropping(to: CGRect(x: 0, y: 0, width: 320, height: 300)))
        let jump = try #require(page.cropping(to: CGRect(x: 0, y: 470, width: 320, height: 300)))
        let stitcher = ScrollStitcher(initial)
        let result = await stitcher.append(jump)
        #expect(result == .noOverlap)
        #expect(await stitcher.height == 300)
    }

    @Test @MainActor func annotationOutputAndUndo() throws {
        _ = NSApplication.shared
        let original = try sample()
        let cover = ScreenshotMark(tool: .cover, color: .red, points: [CGPoint(x: 5, y: 10), CGPoint(x: 25, y: 22)])
        let canvas = ScreenshotCanvas(source: original, scale: 2, marks: [cover])
        let output = try #require(canvas.rendered())
        #expect(output.width == original.width && output.height == original.height)
        let marked = try bytes(output)
        let offset = 31 * 320 * 4 + 30 * 4
        #expect(Array(marked[offset..<(offset + 4)]) == [0, 0, 0, 255])
        #expect(try marked.suffix(6400) == bytes(original).suffix(6400))
        canvas.undoMark()
        #expect(canvas.marks.isEmpty)
        canvas.redoMark()
        #expect(canvas.marks.count == 1)
    }

    @Test @MainActor func previewKeysAndTextEditing() throws {
        _ = NSApplication.shared
        let canvas = ScreenshotCanvas(source: try sample(), scale: 1)
        let frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        let editor = ScreenshotEditor(frame: frame, canvas: canvas, region: CGRect(x: 75, y: 40, width: 320, height: 440),
                                      backdrop: NSImage(size: frame.size), canScroll: true)
        let window = ScreenshotPanel(frame: editor.frame)
        window.contentView = editor
        defer { window.close() }
        var actions: [String] = []
        editor.copyImage = { actions.append("copy") }
        editor.pinImage = { actions.append("pin") }
        editor.cancel = { actions.append("cancel") }
        editor.beginScroll = { actions.append("scroll") }
        func press(_ code: Int) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code)))
            _ = editor.handleKey(event)
        }
        try press(kVK_Return)
        try press(kVK_ANSI_T)
        try press(kVK_Escape)
        try press(kVK_ANSI_KeypadEnter)
        let toolbar = try #require(editor.subviews.compactMap { $0 as? NSStackView }.first)
        let button = try #require(toolbar.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.title == "Scroll" })
        button.performClick(nil)
        canvas.tool = .text
        let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: canvas.convert(CGPoint(x: 35, y: 60), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1))
        canvas.mouseDown(with: event)
        #expect(canvas.editing)
        try press(kVK_ANSI_T)
        try press(kVK_Escape)
        #expect(!canvas.editing)
        #expect(actions == ["copy", "pin", "cancel", "copy", "scroll"])
    }

    @Test @MainActor func clipboardContainsFullResolutionPNG() throws {
        let temporary = NSPasteboard.withUniqueName()
        defer { temporary.releaseGlobally() }
        let source = try sample()
        #expect(ScreenshotController.copy(source, scale: 2, to: temporary))
        let data = try #require(temporary.data(forType: .png))
        let bitmap = try #require(NSBitmapImageRep(data: data))
        #expect(bitmap.pixelsWide == 320 && bitmap.pixelsHigh == 900)
        let output = try #require(bitmap.cgImage)
        let identical = try bytes(source) == bytes(output)
        #expect(identical)
    }

    @Test func stationaryHeaderAndFooterAreIncludedOnce() async throws {
        let page = try sample()
        func frame(_ offset: Int) throws -> CGImage {
            let ctx = try #require(CGImage.screenshotContext(width: 320, height: 300))
            let crop = try #require(page.cropping(to: CGRect(x: 0, y: offset, width: 320, height: 300)))
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 320, height: 300))
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 24))
            ctx.fill(CGRect(x: 0, y: 280, width: 320, height: 20))
            return try #require(ctx.makeImage())
        }
        let stitcher = ScrollStitcher(try frame(0))
        for offset in [83, 135, 200] {
            let progress = await stitcher.append(try frame(offset))
            #expect(progress == .added(300 + offset))
        }
        let result = try #require(await stitcher.finish())
        let interior = CGRect(x: 0, y: 20, width: 320, height: 456)
        let joined = try #require(result.cropping(to: interior))
        let original = try #require(page.cropping(to: interior))
        let identical = try bytes(joined) == bytes(original)
        #expect(identical)
    }

    @Test @MainActor func pinResizesAndResetsWithoutChangingSource() throws {
        _ = NSApplication.shared
        let source = try sample(width: 800, height: 480)
        let size = CGSize(width: 400, height: 240)
        let image = NSImage(cgImage: source, size: size)
        let view = PinnedScreenshot(image: image, size: size)
        let panel = view.makePanel(at: CGPoint(x: 80, y: 150))
        defer { panel.close() }
        #expect(panel.styleMask.contains(.resizable))
        #expect(panel.level == .floating)
        let ratio = panel.contentAspectRatio
        #expect(abs(ratio.width / ratio.height - size.width / size.height) < 0.001)
        panel.setContentSize(CGSize(width: 250, height: 150))
        panel.layoutIfNeeded()
        let close = try #require(view.subviews.first as? NSButton)
        #expect(view.bounds.height - close.frame.maxY == 4)
        #expect(image.size == size)
        #expect(image.representations.first?.pixelsWide == 800)
        let menu = try #require(view.menu)
        let reset = menu.indexOfItem(withTitle: "Reset Size")
        try #require(reset >= 0)
        menu.performActionForItem(at: reset)
        #expect(panel.frame.size == size)
        let overlay = ScreenshotPanel(frame: panel.frame)
        defer { overlay.close() }
        #expect(!overlay.styleMask.contains(.resizable))
    }

    @Test @MainActor func resetPinFitsCurrentDisplay() {
        let visible = CGRect(x: -1440, y: 40, width: 1440, height: 900)
        let frame = PinnedScreenshot.fittedFrame(for: CGSize(width: 400, height: 2000),
                                                topLeft: CGPoint(x: -40, y: 650), in: visible)
        #expect(frame == CGRect(x: -180, y: 40, width: 180, height: 900))
    }

    @Test func preservesExistingShortcuts() throws {
        var prefs = Preferences()
        #expect(prefs.effectiveScreenshotShortcut?.display == "⌃⌘Z")
        var layouts = prefs.effectiveWindowShortcuts
        layouts[.center] = .screenshot
        prefs.windowShortcuts = layouts
        #expect(prefs.effectiveScreenshotShortcut == nil)
        prefs.screenshotShortcut = Shortcut(keyCode: UInt32(kVK_ANSI_X), modifiers: UInt32(controlKey | cmdKey), key: "X")
        let saved = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
        #expect(saved.effectiveWindowShortcuts[.center] == .screenshot)
        #expect(saved.effectiveScreenshotShortcut?.display == "⌃⌘X")
    }
}
