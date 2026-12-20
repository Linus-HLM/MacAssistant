import AppKit
import Carbon.HIToolbox
import CryptoKit
import Vision

struct HistorySettings: Codable, Equatable {
    var enabled = true
    var retentionDays = 7
    var shortcut = Shortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(controlKey), key: "C")
    var sequenceShortcut: Shortcut?
    var resetShortcut: Shortcut?
    var copyOnReturn = false
    var preferPlain = false
    var moveToTop = true
    var recognition = 1
    var visualLinks = false
    var remoteImmediately = false
    var sequenceSeconds = 60
    var addNewline = true
    static let passwordManagers = [
        "com.apple.Passwords": "Passwords", "com.apple.keychainaccess": "Keychain Access",
        "com.1password.1password": "1Password", "com.agilebits.onepassword7": "1Password 7",
        "com.agilebits.onepassword-osx": "1Password (legacy)", "com.bitwarden.desktop": "Bitwarden",
        "com.dashlane.dashlanephonefinal": "Dashlane", "com.lastpass.LastPass": "LastPass",
        "org.keepassxc.keepassxc": "KeePassXC", "me.proton.pass.mac": "Proton Pass",
        "com.keepassium.KeePassium": "KeePassium"
    ]
    var excluded = passwordManagers.keys.sorted()

    func excludes(_ bundle: String?) -> Bool {
        guard let bundle else { return false }
        return excluded.contains { bundle.caseInsensitiveCompare($0) == .orderedSame || bundle.lowercased().hasPrefix($0.lowercased() + ".") }
    }

    enum Command: String, CaseIterable {
        case open = "Clipboard History", sequence = "Paste Sequentially", reset = "Reset Paste Sequence"
    }

    subscript(_ command: Command) -> Shortcut? {
        get {
            switch command {
            case .open: return shortcut
            case .sequence: return sequenceShortcut
            case .reset: return resetShortcut
            }
        }
        set {
            switch command {
            case .open: if let newValue { shortcut = newValue }
            case .sequence: sequenceShortcut = newValue
            case .reset: resetShortcut = newValue
            }
        }
    }
}

enum ClipKind: String, Codable, CaseIterable {
    case text = "Text", image = "Images", file = "Files", link = "Links", email = "Emails", color = "Colors"

    var symbol: String {
        switch self {
        case .text: return "text.alignleft"
        case .image: return "photo"
        case .file: return "doc"
        case .link: return "link"
        case .email: return "envelope"
        case .color: return "paintpalette"
        }
    }

    static func rgb(_ value: String) -> NSColor? {
        let lower = value.lowercased()
        let hasAlpha = lower.hasPrefix("rgba(")
        guard (hasAlpha || lower.hasPrefix("rgb(")), lower.hasSuffix(")") else { return nil }
        let parts = lower.dropFirst(hasAlpha ? 5 : 4).dropLast().split(separator: ",", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == (hasAlpha ? 4 : 3), numbers.count == parts.count,
              numbers.prefix(3).allSatisfy({ (0...255).contains($0) }),
              !hasAlpha || (0...1).contains(numbers[3]) else { return nil }
        return NSColor(srgbRed: numbers[0] / 255, green: numbers[1] / 255,
                       blue: numbers[2] / 255, alpha: hasAlpha ? numbers[3] : 1)
    }

    static func classify(_ string: String) -> Self {
        let value = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count < 8192 else { return .text }
        if rgb(value) != nil || value.range(of: #"^#(?:[0-9a-fA-F]{3,4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$"#, options: .regularExpression) != nil {
            return .color
        }
        if value.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil { return .email }
        if !value.contains(where: \.isWhitespace), let url = URL(string: value), url.host != nil,
           ["http","https","ftp"].contains(url.scheme?.lowercased() ?? "") { return .link }
        return .text
    }
}

struct ClipEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    var date: Date
    var lastUsed: Date
    var source: String
    var bundle: String?
    var kind: ClipKind
    var text: String
    var digest: Data
    var types: [String]
    var bytes: Int
    var count: Int
    var name: String?
    var pinned = false
    var snippet = false
    var recognized: String?
    var qr: String?
    var thumbnail: Data?
    var pixels: String?

    var title: String {
        if let name, !name.isEmpty { return name }
        if kind == .image { return count > 1 ? "\(count) images" : "Image" + (pixels.map { " · " + $0 } ?? "") }
        let label = text.prefix(200).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return label.isEmpty ? kind.rawValue : label
    }

    var color: NSColor? {
        guard kind == .color else { return nil }
        if let color = ClipKind.rgb(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return color }
        var hex = String(text.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst())
        if hex.count <= 4 { hex = hex.map { "\($0)\($0)" }.joined() }
        if hex.count == 6 { hex += "ff" }
        guard let n = UInt32(hex, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat(n >> 24) / 255, green: CGFloat(n >> 16 & 255) / 255,
                       blue: CGFloat(n >> 8 & 255) / 255, alpha: CGFloat(n & 255) / 255)
    }

    func matches(_ query: String) -> Bool {
        let fields = [name, text, recognized, qr, source, kind.rawValue].compactMap { $0 }
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            fields.contains { $0.localizedStandardContains(String(word)) }
        }
    }

    static func ordered(_ list: [Self], pinnedFirst: Bool = true) -> [Self] {
        list.sorted {
            if pinnedFirst && $0.pinned != $1.pinned { return $0.pinned }
            return $0.lastUsed > $1.lastUsed
        }
    }
}

// Preserve item boundaries as well as each item's ordered representations.
struct ClipContent: Codable, Equatable {
    struct Format: Codable, Equatable {
        let type: String
        let data: Data
    }
    var items: [[Format]]
    var nativeColor: String?
    static let concealed = Set(["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                               "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword",
                               "com.typeit4me.clipping", "de.petermaurer.TransientPasteboardType",
                               "com.appliedpastenumerics.temporary", "com.apple.pasteboard.promised-file-url"])
    static let remote = "com.apple.is-remote-clipboard"
    static let sourceType = "org.nspasteboard.source"
    static let imageTypes = ["public.png", "public.jpeg", "public.tiff", "public.heic", "com.compuserve.gif", "org.webmproject.webp"]
    static let maxBytes = 64 * 1024 * 1024

    static func plain(_ string: String) -> Self {
        Self(items: [[Format(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(string.utf8))]])
    }

    @MainActor static func capture(_ board: NSPasteboard, settings: HistorySettings,
                                   source: String?, allowRemote: Bool = false) -> Self? {
        guard settings.enabled, !settings.excludes(source), let raw = board.pasteboardItems, !raw.isEmpty else { return nil }
        let start = board.changeCount
        for item in raw {
            let types = Set(item.types.map(\.rawValue))
            if !types.isDisjoint(with: concealed) { return nil }
            if !allowRemote && !settings.remoteImmediately && types.contains(remote) { return nil }
            if types.contains(sourceType), settings.excludes(item.string(forType: .init(sourceType))) { return nil }
        }
        var bytes = 0
        var items: [[Format]] = []
        for item in raw {
            var formats: [Format] = []
            for type in item.types where ![remote, sourceType].contains(type.rawValue) {
                guard let data = item.data(forType: type), !data.isEmpty else { continue }
                bytes += data.count
                guard bytes <= maxBytes else { return nil }
                formats.append(Format(type: type.rawValue, data: data))
            }
            guard !formats.isEmpty else { return nil }
            items.append(formats)
        }
        var color: String?
        if items.count == 1, raw[0].types.contains(.color),
           let rgb = NSColor(from: board)?.usingColorSpace(.sRGB) {
            var parts = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            if rgb.alphaComponent < 1 { parts.append(rgb.alphaComponent) }
            color = "#" + parts.map { String(format: "%02X", Int((min(1, max(0, $0)) * 255).rounded())) }.joined()
        }
        guard start == board.changeCount else { return nil }
        return Self(items: items, nativeColor: color)
    }

    static func value(_ formats: [Format], _ type: NSPasteboard.PasteboardType) -> String? {
        guard let data = formats.first(where: { $0.type == type.rawValue })?.data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func text(_ formats: [Format]) -> String? {
        if let value = value(formats, .string) ?? value(formats, .URL) { return value }
        if let data = formats.first(where: { $0.type == "public.utf16-external-plain-text" })?.data,
           let string = String(data: data, encoding: .utf16) { return string }
        if let data = formats.first(where: { $0.type == NSPasteboard.PasteboardType.rtf.rawValue })?.data {
            return NSAttributedString(rtf: data, documentAttributes: nil)?.string
        }
        // For HTML-only copies, keep the original bytes and derive a local, inert text preview.
        if let html = value(formats, .html) {
            var text = ""
            var inTag = false
            for ch in html {
                if ch == "<" { inTag = true }
                else if ch == ">" && inTag { inTag = false }
                else if !inTag { text.append(ch) }
            }
            for (entity, replacement) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"),
                                          ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
                text = text.replacingOccurrences(of: entity, with: replacement)
            }
            return text.isEmpty ? html : text
        }
        return nil
    }

    var urls: [URL] {
        items.compactMap { item in
            guard let value = Self.value(item, .fileURL), let url = URL(string: value), url.isFileURL else { return nil }
            return url
        }
    }

    var text: String { nativeColor ?? items.compactMap(Self.text).joined(separator: "\n") }
    var imageData: Data? {
        guard let first = items.first else { return nil }
        for type in Self.imageTypes {
            if let format = first.first(where: { $0.type == type }) { return format.data }
        }
        return nil
    }

    func image(maxDimension: Int) -> CGImage? {
        guard let data = imageData else { return nil }
        return Self.thumbnail(data, maxDimension: maxDimension)
    }

    private static func thumbnail(_ data: Data, maxDimension: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ] as CFDictionary)
    }

    func entry(source: String, bundle: String?, now: Date = Date()) -> ClipEntry? {
        let files = urls
        let string = text
        let kind: ClipKind
        var label: String
        if !files.isEmpty {
            kind = .file
            label = files.map(\.lastPathComponent).joined(separator: ", ")
        } else if imageData != nil && string.isEmpty {
            kind = .image
            label = ""
        } else if !string.isEmpty {
            kind = ClipKind.classify(string)
            label = string
        } else { return nil }

        var hasher = SHA256()
        for item in items {
            for format in item.sorted(by: { $0.type < $1.type }) {
                hasher.update(data: Data("\(format.type):\(format.data.count):".utf8))
                hasher.update(data: format.data)
            }
            hasher.update(data: Data([0]))
        }
        let formats = items.flatMap { $0 }
        var entry = ClipEntry(date: now, lastUsed: now, source: source, bundle: bundle, kind: kind,
                              text: String(label.prefix(100_000)), digest: Data(hasher.finalize()),
                              types: formats.map(\.type).reduce(into: []) { if !$0.contains($1) { $0.append($1) } },
                              bytes: formats.reduce(0) { $0 + $1.data.count }, count: items.count)
        if kind == .image, let img = image(maxDimension: 96) {
            entry.thumbnail = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
            if let data = imageData, let src = CGImageSourceCreateWithData(data as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
                entry.pixels = "\(w) × \(h)"
            }
        }
        return entry
    }

    enum Output: Equatable {
        case original, plain, png, format(String)
    }

    @MainActor func write(to board: NSPasteboard, as output: Output = .original, newline: Bool = false) -> Bool {
        var result: [NSPasteboardItem] = []
        for formats in items {
            let item = NSPasteboardItem()
            var values = formats
            if output == .plain, let string = nativeColor ?? Self.text(formats), Self.value(formats, .fileURL) == nil {
                values = Self.plain(string).items[0]
            } else if output == .png {
                guard let data = Self(items: [formats]).imageData, let bitmap = NSBitmapImageRep(data: data),
                      let png = bitmap.representation(using: .png, properties: [:]) else { return false }
                values = [Format(type: "public.png", data: png)]
            } else if case .format(let type) = output {
                values = formats.filter { $0.type == type }
            }
            guard !values.isEmpty else { return false }
            for value in values {
                let type = NSPasteboard.PasteboardType(value.type)
                var data = value.data
                if newline && Self.value(formats, .fileURL) == nil {
                    if type == .string { data.append(10) }
                    if type == .html { data.append(Data("<br>".utf8)) }
                    if type == .rtf, let text = NSMutableAttributedString(rtf: data, documentAttributes: nil) {
                        text.append(NSAttributedString(string: "\n"))
                        data = text.rtf(from: NSRange(location: 0, length: text.length)) ?? data
                    }
                }
                guard item.setData(data, forType: type) else { return false }
            }
            result.append(item)
        }
        guard !result.isEmpty else { return false }
        board.clearContents()
        return board.writeObjects(result)
    }

    static func recognizeImage(_ data: Data, accurate: Bool) throws -> RecognitionWorker.Output {
        guard let cg = thumbnail(data, maxDimension: 4096) else { throw CocoaError(.fileReadCorruptFile) }
        let ocr = VNRecognizeTextRequest()
        ocr.recognitionLevel = accurate ? .accurate : .fast
        ocr.automaticallyDetectsLanguage = true
        let qr = VNDetectBarcodesRequest()
        qr.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: cg).perform([ocr, qr])
        let text = ocr.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
        let codes = qr.results?.compactMap(\.payloadStringValue).joined(separator: "\n") ?? ""
        return RecognitionWorker.Output(text: text, qr: codes)
    }
}
