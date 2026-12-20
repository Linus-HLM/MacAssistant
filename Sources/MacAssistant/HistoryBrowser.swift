import AppKit
import SwiftUI
import Carbon.HIToolbox

@MainActor
final class HistoryBrowser: ObservableObject {
    enum Page: Equatable { case list, actions, types, formats, rename, edit, snippet, deletion, confirm }
    struct Action: Identifiable {
        var id: String { title }
        let title: String
        let symbol: String
        let key: String
        let run: () -> Void
    }

    let history: ClipboardHistory
    @Published var query = "" { didSet { if oldValue != query { selection = nil } } }
    @Published var kind: ClipKind?
    @Published var snippetsOnly = false
    @Published var selection: UUID?
    @Published var page = Page.list { didSet { actionIndex = 0; actionQuery = "" } }
    @Published var actionIndex = 0
    @Published var actionQuery = "" { didSet { actionIndex = 0 } }
    @Published var draft = ""
    @Published var deleteLabel = ""
    @Published var pendingDeletion: Set<UUID> = []
    @Published var target: NSRunningApplication?
    weak var panel: NSPanel?
    private var sharePicker: NSSharingServicePicker?

    init(history: ClipboardHistory) { self.history = history }

    var results: [ClipEntry] {
        history.entries.filter { (kind == nil || $0.kind == kind) && (!snippetsOnly || $0.snippet)
            && (query.isEmpty || $0.matches(query)) }
    }
    var current: ClipEntry? {
        let list = results
        return list.first { $0.id == selection } ?? list.first
    }
    var primary: String {
        history.settings.copyOnReturn ? "Copy to Clipboard" : "Paste to " + (target?.localizedName ?? "Active App")
    }
    var filterName: String { snippetsOnly ? "Snippets" : kind?.rawValue ?? "All Types" }
    var isEditing: Bool { [.rename, .snippet, .edit].contains(page) }
    var isMenu: Bool { [.actions, .types, .formats, .deletion].contains(page) }

    func reset(target: NSRunningApplication?) {
        self.target = target
        page = .list
        selection = nil
        kind = nil
        snippetsOnly = false
        query = ""
        draft = ""
        pendingDeletion = []
        sharePicker = nil
        if history.ready { history.refreshAccessNotice() }
    }

    func show(_ next: Page) {
        if page == next { page = .list; return }
        history.notice = ""
        if let item = current { selection = item.id }
        if next == .rename || next == .snippet { draft = current?.name ?? "" }
        if next == .edit, let entry = current {
            draft = entry.text
            Task {
                if let full = try? await history.archive.content(entry.id), page == .edit,
                   selection == entry.id, draft == entry.text { draft = full.text }
            }
        }
        page = next
    }

    func applyFilter(_ type: ClipKind?, snippets: Bool = false) {
        kind = type
        snippetsOnly = snippets
        selection = nil
        page = .list
    }

    private func move(_ delta: Int) {
        if isMenu {
            let count = actions.count
            if count > 0 { actionIndex = (actionIndex + delta + count) % count }
        } else {
            let list = results
            if list.isEmpty { return }
            let position = list.firstIndex { $0.id == selection } ?? 0
            selection = list[(position + delta + list.count) % list.count].id
        }
    }

    func activate(_ id: UUID, copy: Bool? = nil, output: ClipContent.Output? = nil) {
        let shouldCopy = copy ?? history.settings.copyOnReturn
        history.use(id, pasteTo: shouldCopy ? nil : target?.processIdentifier, output: output)
    }

    private func delete(_ id: UUID) {
        let list = results
        if let i = list.firstIndex(where: { $0.id == id }), list.count > 1 {
            selection = list[i == list.count - 1 ? i - 1 : i + 1].id
        } else { selection = nil }
        page = .list
        history.remove([id])
    }

    private func share(_ item: ClipEntry) {
        Task {
            guard let view = panel?.contentView, let clip = try? await history.archive.content(item.id) else { return }
            let objects: [Any]
            if !clip.urls.isEmpty { objects = clip.urls }
            else if let data = clip.imageData, let image = NSImage(data: data) { objects = [image] }
            else { objects = [clip.text] }
            page = .list
            sharePicker = NSSharingServicePicker(items: objects)
            sharePicker?.show(relativeTo: view.bounds, of: view, preferredEdge: .maxX)
        }
    }

    private func askAI(_ entries: [ClipEntry]) {
        var source = ""
        for entry in entries {
            let text = entry.kind == .image
                ? [entry.recognized, entry.qr].compactMap { $0 }.joined(separator: "\n")
                : entry.text
            guard !text.isEmpty else { continue }
            if entries.count > 1 {
                let date = entry.date.formatted(date: .abbreviated, time: .shortened)
                let fields = [date, entry.source, entry.kind.rawValue, entry.name].compactMap { $0 }
                source += (source.isEmpty ? "" : "\n\n") + fields.joined(separator: " · ") + "\n"
            }
            source += text
            if source.utf8.count > 50_000 {
                source = String(decoding: source.utf8.prefix(50_000), as: UTF8.self) + "\n[Preview truncated]"
                break
            }
        }
        guard !source.isEmpty else { history.notice = "No text available for AI."; return }
        let editable = entries.count == 1 && entries[0].kind != .image && entries[0].kind != .file
        history.onDismiss?()
        history.onAI?(source, editable ? entries.first?.id : nil)
    }

    private func addActions(for entry: ClipEntry, to items: inout [Action]) {
        let id = entry.id
        func add(_ title: String, _ symbol: String, _ key: String = "", _ run: @escaping () -> Void) {
            items.append(Action(title: title, symbol: symbol, key: key, run: run))
        }
        add(primary, history.settings.copyOnReturn ? "doc.on.doc" : "arrow.turn.down.left", "↩") { self.activate(id) }
        if history.settings.copyOnReturn {
            add("Paste to Active App", "arrow.turn.down.left", "⌘↩") { self.activate(id, copy: false) }
        } else {
            add("Copy to Clipboard", "doc.on.doc", "⌘↩") { self.activate(id, copy: true) }
        }
        if entry.kind != .file && entry.kind != .image {
            add("Paste as Plain Text", "textformat", "⇧↩") { self.activate(id, copy: false, output: .plain) }
        }
        if entry.kind == .image {
            add("Paste as PNG", "photo") { self.activate(id, copy: false, output: .png) }
            add("Copy Text from Image", "text.viewfinder") { self.page = .list; self.history.extract(entry, qr: false) }
            add("Copy Text from QR Code", "qrcode.viewfinder") { self.page = .list; self.history.extract(entry, qr: true) }
        }
        add("Paste As…", "doc.on.clipboard") { self.show(.formats) }
        add(entry.pinned ? "Unpin Entry" : "Pin Entry", entry.pinned ? "pin.slash" : "pin", "⌘.") {
            self.history.change(id, .pin); self.page = .list
        }
        add("Rename Entry", "pencil", "⌘E") { self.show(.rename) }
        if entry.kind != .image && entry.kind != .file {
            add("Edit Content", "square.and.pencil") { self.show(.edit) }
            if !entry.snippet { add("Save as Snippet", "text.badge.plus") { self.show(.snippet) } }
        }
        add("Share…", "square.and.arrow.up") { self.share(entry) }
        if entry.kind != .image || entry.recognized?.isEmpty == false || entry.qr?.isEmpty == false {
            let title = entry.kind == .file ? "Ask AI About File Names" :
                entry.kind == .image ? "Send Recognized Text to AI Chat" : "Send to AI Chat"
            add(title, "sparkles") { self.askAI([entry]) }
        }
        if results.count > 1 {
            let all = query.isEmpty && kind == nil && !snippetsOnly
            add(all ? "Ask Clipboard…" : "Ask AI About Filtered Results…", "text.bubble") { self.askAI(self.results) }
        }
        add("Delete Entry", "trash", "⌘X") { self.delete(id) }
        add("Delete Entries…", "trash.slash", "⇧⌘X") { self.show(.deletion) }
    }

    var actions: [Action] {
        var items: [Action] = []
        switch page {
        case .types:
            items.append(Action(title: "All Types", symbol: "square.grid.2x2", key: "") { self.applyFilter(nil) })
            for type in ClipKind.allCases {
                items.append(Action(title: type.rawValue, symbol: type.symbol, key: "") { self.applyFilter(type) })
            }
            items.append(Action(title: "Snippets", symbol: "text.badge.plus", key: "") { self.applyFilter(nil, snippets: true) })
        case .deletion:
            for (title, minutes) in [("Last 5 Minutes", 5), ("Last 15 Minutes", 15), ("Last 30 Minutes", 30),
                                     ("Last Hour", 60), ("Last 24 Hours", 1440), ("All Entries", 0)] {
                items.append(Action(title: title, symbol: "trash", key: "") {
                    self.deleteLabel = title
                    self.pendingDeletion = Set(self.history.entries.filter {
                        minutes == 0 || $0.date.timeIntervalSinceNow >= -Double(minutes * 60)
                    }.map(\.id))
                    self.page = .confirm
                })
            }
        case .formats:
            if let item = current {
                items.append(Action(title: "Original Formats", symbol: "doc.on.clipboard", key: "") {
                    self.activate(item.id, copy: false, output: .original)
                })
                for type in item.types {
                    let name = ["public.utf8-plain-text":"Plain Text", "public.rtf":"RTF", "public.html":"HTML",
                                "public.png":"PNG", "public.tiff":"TIFF", "public.file-url":"File URL"][type] ?? type
                    items.append(Action(title: name, symbol: "doc", key: "") {
                        self.activate(item.id, copy: false, output: .format(type))
                    })
                }
            }
        case .actions:
            if let item = current { addActions(for: item, to: &items) }
            items.append(Action(title: "Paste Sequentially", symbol: "list.number", key: "") {
                if let pid = self.target?.processIdentifier { self.history.pasteNext(to: pid) }
            })
            items.append(Action(title: "Reset Paste Sequence", symbol: "arrow.counterclockwise", key: "") {
                self.page = .list; self.history.resetSequence()
            })
            items.append(Action(title: "Clipboard History Settings", symbol: "gearshape", key: "⌘,") {
                self.history.onSettings?()
            })
        default: break
        }
        return actionQuery.isEmpty ? items : items.filter { $0.title.localizedStandardContains(actionQuery) }
    }

    func submit() {
        if isMenu {
            let options = actions
            if options.indices.contains(actionIndex) { options[actionIndex].run() }
        } else if page == .confirm {
            history.remove(pendingDeletion)
            pendingDeletion = []
            selection = nil
            page = .list
        } else if let entry = current {
            // Never apply an edit to the next result if the original entry expired.
            if isEditing && entry.id != selection {
                history.notice = "This clipboard entry is no longer available."
                page = .list
                return
            }
            switch page {
            case .rename: history.change(entry.id, .rename(draft.trimmingCharacters(in: .whitespacesAndNewlines)))
            case .snippet:
                guard !draft.isEmpty else { return }
                history.change(entry.id, .snippet(draft))
            case .edit:
                guard !draft.isEmpty else { return }
                history.change(entry.id, .edit(draft))
            default: activate(entry.id); return
            }
            page = .list
        }
    }

    func key(_ event: NSEvent) -> Bool {
        let command = event.modifierFlags.contains(.command)
        let shift = event.modifierFlags.contains(.shift)
        let key = Int(event.keyCode)
        if (panel?.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        if key == kVK_Escape {
            if page != .list { page = .list }
            else if !query.isEmpty { query = "" }
            else { history.onDismiss?() }
            return true
        }
        if key == kVK_Return || key == kVK_ANSI_KeypadEnter {
            if page == .edit && !command { return false }
            if page == .list, let entry = current {
                if command { activate(entry.id, copy: !history.settings.copyOnReturn) }
                else if shift { activate(entry.id, copy: false, output: .plain) }
                else { submit() }
            } else { submit() }
            return true
        }
        if isEditing || page == .confirm { return false }
        if key == kVK_UpArrow || key == kVK_DownArrow { move(key == kVK_UpArrow ? -1 : 1); return true }
        guard command else { return false }
        switch key {
        case kVK_ANSI_K: show(.actions)
        case kVK_ANSI_P: show(.types)
        case kVK_ANSI_Comma: history.onSettings?()
        case kVK_ANSI_E: if current != nil { show(.rename) }
        case kVK_ANSI_Period:
            if let entry = current { selection = entry.id; history.change(entry.id, .pin); page = .list }
        case kVK_ANSI_X:
            if shift { show(.deletion) }
            else if let item = current { delete(item.id) }
        default: return false
        }
        return true
    }
}

@MainActor
final class HistoryPanel: NSPanel {
    static let cornerRadius: CGFloat = 20
    let browser: HistoryBrowser
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func background(size: CGSize, radius: CGFloat) -> NSVisualEffectView {
        let view = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        // AppKit masks the backdrop and window shadow separately from the content layer.
        view.maskImage = AssistantPanel.roundedMask(radius: radius)
        view.wantsLayer = true
        view.layer?.cornerRadius = radius
        view.layer?.masksToBounds = true
        return view
    }

    // Sequence feedback must leave keyboard focus in the destination app.
    static func showMessage(_ text: String) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.sizeToFit()
        let size = CGSize(width: label.frame.width + 36, height: label.frame.height + 22)
        let rect = CGRect(x: floor(screen.visibleFrame.midX - size.width / 2), y: screen.visibleFrame.minY + 52,
                          width: size.width, height: size.height)
        let message = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        message.level = .floating
        message.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        message.ignoresMouseEvents = true
        message.hidesOnDeactivate = false
        message.isOpaque = false
        message.backgroundColor = .clear
        let material = background(size: size, radius: 12)
        label.setFrameOrigin(CGPoint(x: 18, y: 11))
        material.addSubview(label)
        message.contentView = material
        message.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { message.orderOut(nil) }
    }

    init(history: ClipboardHistory) {
        browser = HistoryBrowser(history: history)
        super.init(contentRect: CGRect(x: 0, y: 0, width: 820, height: 524),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .none
        title = "Clipboard History"
        browser.panel = self
    }

    func present(target: NSRunningApplication?) {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            let width = min(820, area.width - 24), height = min(524, area.height - 24)
            setFrame(CGRect(x: floor(area.midX - width / 2), y: floor(area.midY - height * 0.42),
                            width: width, height: height), display: false)
        }
        browser.reset(target: target)
        let root = Self.background(size: frame.size, radius: Self.cornerRadius)
        let host = NSHostingView(rootView: HistoryView(browser: browser, history: browser.history))
        host.frame = root.bounds
        host.autoresizingMask = [.width, .height]
        root.addSubview(host)
        contentView = root
        invalidateShadow()
        makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        orderOut(nil)
        contentView = nil
        browser.reset(target: nil)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, browser.key(event) { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.contains(.command), browser.key(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}
