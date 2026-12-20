import SwiftUI
import LinkPresentation

struct HistoryView: View {
    @ObservedObject var browser: HistoryBrowser
    @ObservedObject var history: ClipboardHistory
    private enum Field { case search, action, editor }
    @FocusState private var focus: Field?

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: HistoryPanel.cornerRadius, style: .circular)
        ZStack {
            VStack(spacing: 0) {
                searchBar
                Divider()
                if let item = browser.current {
                    HStack(spacing: 0) {
                        results.frame(width: 350)
                        Divider()
                        HistoryDetail(item: item, archive: history.archive, visualLinks: history.settings.visualLinks)
                    }
                } else { empty }
                Divider()
                footer
            }
            if browser.page != .list {
                Color.black.opacity(browser.isMenu ? 0.04 : 0.2).onTapGesture { browser.page = .list }
                if browser.isMenu { menu }
                else { editing }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(outline)
        .overlay(outline.strokeBorder(.primary.opacity(0.14)))
        .onAppear {
            // A nonactivating panel has to become key before its field editor can accept typing.
            DispatchQueue.main.async { if browser.page == .list { focus = .search } }
        }
        .onChange(of: browser.page) { _, _ in
            focus = browser.isMenu ? .action : browser.isEditing ? .editor : .search
        }
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").font(.system(size: 17)).foregroundStyle(.secondary)
            TextField("Search Clipboard History…", text: $browser.query)
                .textFieldStyle(.plain).font(.system(size: 18)).focused($focus, equals: .search)
            if !browser.query.isEmpty {
                Button { browser.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
            }
            Button { browser.show(.types) } label: {
                HStack(spacing: 7) {
                    Text(browser.filterName).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold))
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 7))
            }.help("Filter by type (⌘P)")
        }
        .buttonStyle(.plain).padding(.horizontal, 18).frame(height: 60)
    }

    private func group(_ item: ClipEntry) -> String {
        if item.pinned { return "Pinned" }
        if Calendar.current.isDateInToday(item.lastUsed) { return "Today" }
        if Calendar.current.isDateInYesterday(item.lastUsed) { return "Yesterday" }
        return item.lastUsed.formatted(date: .abbreviated, time: .omitted)
    }

    private var results: some View {
        let items = browser.results
        let selected = browser.current?.id
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                        if index == 0 || group(items[index - 1]) != group(entry) {
                            Text(group(entry)).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                                .padding(.horizontal, 10).padding(.top, 9).padding(.bottom, 4)
                        }
                        row(entry, selected: entry.id == selected).id(entry.id)
                    }
                }.padding(.horizontal, 8).padding(.bottom, 10)
            }
            .onChange(of: selected) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }

    private func row(_ item: ClipEntry, selected: Bool) -> some View {
        HStack(spacing: 10) {
            if item.kind == .image {
                HistoryThumbnail(id: item.id, archive: history.archive)
            } else if let color = item.color {
                RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: color)).frame(width: 22, height: 22)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(.primary.opacity(0.12)))
            } else {
                Image(systemName: item.snippet ? "text.badge.plus" : item.kind.symbol)
                    .frame(width: 23).font(.system(size: 15, weight: .medium))
                    .foregroundStyle(item.kind == .link ? Color.blue : Color.secondary)
            }
            Text(item.title).font(.system(size: 14)).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 2)
            if item.pinned { Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(.secondary) }
            if let bundle = item.bundle, let icon = HistoryIcons.icon(bundle) {
                Image(nsImage: icon).resizable().frame(width: 17, height: 17).help(item.source)
            }
        }
        .padding(.horizontal, 10).frame(height: 38)
        .background(.primary.opacity(selected ? 0.105 : 0), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { browser.activate(item.id) }
        .onTapGesture { browser.selection = item.id; focus = .search }
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: history.entries.isEmpty ? "list.clipboard" : "magnifyingglass")
                .font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
            Text(emptyTitle).font(.system(size: 17, weight: .semibold))
            Text(emptyDetail).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            if !history.settings.enabled || !history.notice.isEmpty {
                Button("Open Settings") { history.onSettings?() }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyTitle: String {
        if !history.settings.enabled { return "Recording paused" }
        if !history.ready { return history.notice.isEmpty ? "Loading history…" : "Clipboard History unavailable" }
        return history.entries.isEmpty ? "No copies yet" : "No matching entries"
    }

    private var emptyDetail: String {
        if !history.notice.isEmpty { return history.notice }
        if !history.settings.enabled { return "Enable Clipboard History in Settings to record new copies." }
        return history.entries.isEmpty ? "Copy text, an image, or files in another app to see them here." : "Try another search or change the type filter."
    }

    private func keycap(_ key: String) -> some View {
        Text(key).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 5).frame(minWidth: 20, minHeight: 20)
            .background(.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 4))
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button { history.onSettings?() } label: {
                HStack(spacing: 7) {
                    Image(systemName: history.settings.enabled ? "list.clipboard" : "pause.circle")
                    Text(history.notice.isEmpty ? (history.settings.enabled ? "Clipboard History" : "Recording paused") : history.notice)
                        .lineLimit(1).truncationMode(.tail)
                }.foregroundStyle(.secondary)
            }.help("Clipboard History Settings (⌘,)")
            Spacer(minLength: 4)
            if let item = browser.current {
                Button { browser.activate(item.id) } label: {
                    HStack(spacing: 8) { Text(browser.primary).fontWeight(.medium).lineLimit(1); keycap("↩") }
                }
                Divider().frame(height: 16)
            }
            Button { browser.show(.actions) } label: {
                HStack(spacing: 6) { Text("Actions"); keycap("⌘K") }
            }
        }.buttonStyle(.plain).font(.system(size: 12)).padding(.horizontal, 16).frame(height: 42)
            .background(.primary.opacity(0.025))
    }

    private var menu: some View {
        let options = browser.actions
        let top = browser.page == .types
        return VStack(spacing: 0) {
            TextField(top ? "Filter types…" : "Search actions…", text: $browser.actionQuery)
                .textFieldStyle(.plain).focused($focus, equals: .action).padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(Array(options.enumerated()), id: \.offset) { i, action in
                            Button(action: action.run) {
                                HStack(spacing: 10) {
                                    Image(systemName: action.symbol).frame(width: 16)
                                    Text(action.title).lineLimit(1)
                                    Spacer()
                                    if !action.key.isEmpty { keycap(action.key) }
                                }
                                .padding(.horizontal, 9).frame(height: 33)
                                .background(.primary.opacity(i == browser.actionIndex ? 0.11 : 0), in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(i)
                        }
                        if options.isEmpty { Text("No actions found").foregroundStyle(.secondary).padding(8) }
                    }.padding(6)
                }
                .frame(height: min(318, CGFloat(max(1, options.count)) * 34 + 12))
                .onChange(of: browser.actionIndex) { _, index in proxy.scrollTo(index) }
            }
        }
        .frame(width: top ? 230 : 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.23), radius: 14, y: 5)
        .padding(.horizontal, 12).padding(.top, top ? 52 : 0).padding(.bottom, top ? 0 : 38)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: top ? .topTrailing : .bottomTrailing)
    }

    private var editing: some View {
        let deleting = browser.page == .confirm
        let edit = browser.page == .edit
        return VStack(alignment: .leading, spacing: 15) {
            Text(deleting ? "Delete Entries · " + browser.deleteLabel :
                 edit ? "Edit Content" : browser.page == .snippet ? "Save as Snippet" : "Rename Entry")
                .font(.system(size: 17, weight: .semibold))
            if deleting {
                Text("Delete \(browser.pendingDeletion.count) entries, including any pins and snippets in this period? This cannot be undone.")
            } else if edit {
                TextEditor(text: $browser.draft).focused($focus, equals: .editor).frame(height: 180)
                Text("Saving replaces the original formats with plain text.").foregroundStyle(.secondary)
            } else {
                TextField("Name", text: $browser.draft).focused($focus, equals: .editor).textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button("Cancel") { browser.page = .list }
                Button(deleting ? "Delete" : edit ? "Save ⌘↩" : "Save") { browser.submit() }
                    .buttonStyle(.borderedProminent).tint(deleting ? .red : .accentColor)
            }
        }.padding(22).frame(width: 430)
            .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 14))
            .shadow(radius: 20)
    }
}

private struct HistoryThumbnail: View {
    let id: UUID
    let archive: HistoryArchive
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .frame(width: 23, height: 23)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: id) {
            guard let bytes = try? await archive.thumbnail(id), !Task.isCancelled else { return }
            image = NSImage(data: bytes)
        }
        .onDisappear { image = nil }
    }
}

@MainActor
private enum HistoryIcons {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 32
        return cache
    }()
    static func icon(_ bundle: String) -> NSImage? {
        if let value = cache.object(forKey: bundle as NSString) { return value }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return nil }
        let value = NSWorkspace.shared.icon(forFile: url.path)
        cache.setObject(value, forKey: bundle as NSString)
        return value
    }
}

private struct HistoryDetail: View {
    let item: ClipEntry
    let archive: HistoryArchive
    let visualLinks: Bool
    @State private var image: NSImage?
    @State private var paths: [URL] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            preview.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider().padding(.vertical, 14)
            VStack(spacing: 9) {
                metadata("Type", item.kind.rawValue)
                metadata("Source", item.source)
                metadata("Copied", item.date.formatted(date: .abbreviated, time: .standard))
                if let pixels = item.pixels { metadata("Dimensions", pixels + " px") }
                else if item.kind == .file { metadata("Files", String(item.count)) }
                else { metadata("Characters", item.text.count.formatted()) }
                metadata("Size", ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))
            }.font(.system(size: 12))
        }
        .padding(22)
        .task(id: item.id) {
            image = nil
            paths = []
            guard item.kind == .image || item.kind == .file,
                  let preview = try? await archive.preview(item.id), !Task.isCancelled else { return }
            if let thumbnail = preview.image { image = NSImage(cgImage: thumbnail, size: .zero) }
            paths = preview.files
        }
    }

    @ViewBuilder private var preview: some View {
        switch item.kind {
        case .image:
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        case .file:
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(paths.enumerated()), id: \.offset) { _, file in
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: file.path)).resizable().frame(width: 32, height: 32)
                            VStack(alignment: .leading) {
                                Text(file.lastPathComponent).fontWeight(.medium)
                                Text(file.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        case .color:
            if let color = item.color {
                RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: color))
                Text(item.text).font(.system(.body, design: .monospaced)).padding(.top, 10)
            }
        case .link where visualLinks:
            LinkPreview(address: item.text.trimmingCharacters(in: .whitespacesAndNewlines)).id(item.id)
        default:
            ScrollView {
                Text(verbatim: item.text).font(.system(size: 14)).lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.id(item.id)
        }
    }

    private func metadata(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).foregroundStyle(.secondary)
            Spacer()
            Text(value).lineLimit(1).truncationMode(.middle)
        }
    }
}

// Construct the provider only for the selected link when previews have been explicitly enabled.
private struct LinkPreview: View {
    let address: String
    @State private var title: String?
    @State private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 150)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            if let title { Text(title).font(.headline).lineLimit(2) }
            Text(verbatim: address).textSelection(.enabled).lineLimit(4).foregroundStyle(.secondary)
        }.task {
            guard let url = URL(string: address), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil else { return }
            // Avoid contacting sites as the selection moves through the list.
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            let provider = LPMetadataProvider()
            provider.timeout = 8
            guard let metadata = try? await provider.startFetchingMetadata(for: url), !Task.isCancelled else { return }
            title = metadata.title
            let art = metadata.imageProvider ?? metadata.iconProvider
            art?.loadObject(ofClass: NSImage.self) { value, _ in
                DispatchQueue.main.async { image = value as? NSImage }
            }
        }
    }
}
