import CryptoKit
import CoreGraphics
import Foundation
import Security
import SQLite3

// Keep the searchable index in memory. Original pasteboard data is decrypted on demand.
actor HistoryArchive {
    enum Failure: LocalizedError {
        case key, storage, missing
        var errorDescription: String? {
            switch self {
            case .key: return "Unlock your login keychain to use Clipboard History."
            case .storage: return "Couldn’t access the local Clipboard History database."
            case .missing: return "This clipboard entry is no longer available."
            }
        }
    }

    private var database: OpaquePointer?
    private var key: SymmetricKey?
    private let url: URL?
    private(set) var entries: [ClipEntry] = []
    private let encoder = PropertyListEncoder()
    private let decoder = PropertyListDecoder()

    init(url: URL? = nil, key: SymmetricKey? = nil) {
        self.url = url
        self.key = key
    }

    deinit { sqlite3_close(database) }

    private static func localKey(create: Bool) throws -> SymmetricKey {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                                      kSecAttrService: "local.macassistant.app.ClipboardHistory",
                                      kSecAttrAccount: "History encryption"]
        var read = query
        read[kSecReturnData] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &value)
        if status == errSecSuccess, let data = value as? Data, data.count == 32 { return SymmetricKey(data: data) }
        guard create, status == errSecItemNotFound else { throw Failure.key }
        let key = SymmetricKey(size: .bits256)
        var insert = query
        insert[kSecValueData] = key.withUnsafeBytes { Data($0) }
        insert[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw Failure.key }
        return key
    }

    func open(retention: Int, now: Date = Date()) throws -> [ClipEntry] {
        if database != nil { return try prune(retention: retention, now: now) }
        let fm = FileManager.default
        let file = url ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mac Assistant/Clipboard History/History.sqlite")
        var dir = file.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var resource = URLResourceValues()
        resource.isExcludedFromBackup = true
        try? dir.setResourceValues(resource)
        if key == nil { key = try Self.localKey(create: !fm.fileExists(atPath: file.path)) }
        do {
            guard sqlite3_open(file.path, &database) == SQLITE_OK else { throw Failure.storage }
            try run("CREATE TABLE IF NOT EXISTS clips (id TEXT PRIMARY KEY, info BLOB NOT NULL, body BLOB NOT NULL)")
            try run("PRAGMA secure_delete = ON")
            var index: [ClipEntry] = []
            try run("SELECT id, info FROM clips") { stmt in
                try autoreleasepool {
                    let id = String(cString: sqlite3_column_text(stmt, 0))
                    var entry: ClipEntry = try self.read(stmt, column: 1, label: id + ".info")
                    entry.thumbnail = nil
                    index.append(entry)
                }
            }
            entries = ClipEntry.ordered(index)
            return try prune(retention: retention, now: now)
        } catch {
            sqlite3_close(database)
            database = nil
            throw error
        }
    }

    private func run(_ sql: String, id: String? = nil, blobs: [Data] = [], row: ((OpaquePointer) throws -> Void)? = nil) throws {
        var statement: OpaquePointer?
        guard let database, sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let stmt = statement else { throw Failure.storage }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let id, sqlite3_bind_text(stmt, 1, id, -1, transient) != SQLITE_OK { throw Failure.storage }
        for (i, data) in blobs.enumerated() {
            let result = data.withUnsafeBytes { sqlite3_bind_blob(stmt, Int32(i + 2), $0.baseAddress, Int32(data.count), transient) }
            guard result == SQLITE_OK else { throw Failure.storage }
        }
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            try row?(stmt)
            status = sqlite3_step(stmt)
        }
        guard status == SQLITE_DONE else { throw Failure.storage }
    }

    private func encrypted<T: Encodable>(_ value: T, label: String) throws -> Data {
        guard let key, let bytes = try AES.GCM.seal(encoder.encode(value), using: key,
                                                    authenticating: Data(label.utf8)).combined else { throw Failure.key }
        return bytes
    }

    private func read<T: Decodable>(_ stmt: OpaquePointer, column: Int32, label: String) throws -> T {
        guard let key, let bytes = sqlite3_column_blob(stmt, column) else { throw Failure.storage }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: Data(label.utf8))
        return try decoder.decode(T.self, from: plain)
    }

    func content(_ id: UUID) throws -> ClipContent {
        var value: ClipContent?
        try run("SELECT body FROM clips WHERE id = ?1", id: id.uuidString) { stmt in
            value = try self.read(stmt, column: 0, label: id.uuidString + ".body")
        }
        guard let value else { throw Failure.missing }
        return value
    }

    // Thumbnails stay in the encrypted metadata. Only visible rows request them.
    func thumbnail(_ id: UUID) throws -> Data? {
        try Task.checkCancellation()
        var data: Data?
        try run("SELECT info FROM clips WHERE id = ?1", id: id.uuidString) { stmt in
            let entry: ClipEntry = try self.read(stmt, column: 0, label: id.uuidString + ".info")
            data = entry.thumbnail
        }
        return data
    }

    // Serialize large preview decodes and skip stale work when navigating quickly.
    func preview(_ id: UUID) throws -> (image: CGImage?, files: [URL]) {
        try Task.checkCancellation()
        return try autoreleasepool {
            let clip = try content(id)
            try Task.checkCancellation()
            let files = clip.urls
            return (files.isEmpty ? clip.image(maxDimension: 1200) : nil, files)
        }
    }

    private func store(_ entry: ClipEntry, content: ClipContent? = nil) throws {
        let id = entry.id.uuidString
        var metadata = entry
        if content == nil && entry.kind == .image && entry.thumbnail == nil {
            metadata.thumbnail = try thumbnail(entry.id)
        }
        let info = try encrypted(metadata, label: id + ".info")
        if let content {
            let body = try encrypted(content, label: id + ".body")
            try run("INSERT OR REPLACE INTO clips VALUES (?1, ?2, ?3)", id: id, blobs: [info, body])
        } else {
            try run("UPDATE clips SET info = ?2 WHERE id = ?1", id: id, blobs: [info])
        }
        entries.removeAll { $0.id == entry.id }
        metadata.thumbnail = nil
        entries.append(metadata)
        entries = ClipEntry.ordered(entries)
    }

    func record(_ content: ClipContent, source: String, bundle: String?, at date: Date = Date()) throws -> ClipEntry? {
        guard let entry = content.entry(source: source, bundle: bundle, now: date) else { return nil }
        if var duplicate = entries.first(where: { $0.digest == entry.digest }) {
            duplicate.lastUsed = date
            duplicate.date = date
            duplicate.source = source
            duplicate.bundle = bundle
            try store(duplicate)
            return duplicate
        }
        try store(entry, content: content)
        return entry
    }

    enum Change {
        case pin, rename(String), edit(String), snippet(String), used, recognized(String, String)
    }

    func change(_ id: UUID, _ change: Change) throws {
        guard var item = entries.first(where: { $0.id == id }) else { return }
        switch change {
        case .pin: item.pinned.toggle()
        case .rename(let name): item.name = name
        case .used: item.lastUsed = Date()
        case .recognized(let text, let qr):
            item.recognized = text
            item.qr = qr
        case .snippet(let name):
            item.snippet = true
            item.name = name
            item.pinned = true
        case .edit(let text):
            let content = ClipContent.plain(text)
            guard var replacement = content.entry(source: item.source, bundle: item.bundle) else { return }
            replacement.id = id
            replacement.name = item.name
            replacement.pinned = item.pinned
            replacement.snippet = item.snippet
            try store(replacement, content: content)
            return
        }
        try store(item)
    }

    func remove(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        try run("BEGIN IMMEDIATE")
        do {
            for id in ids { try run("DELETE FROM clips WHERE id = ?1", id: id.uuidString) }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        entries.removeAll { ids.contains($0.id) }
    }

    @discardableResult
    func prune(retention: Int, now: Date = Date()) throws -> [ClipEntry] {
        guard retention > 0 else { return entries }
        let cutoff = now.addingTimeInterval(-Double(retention) * 86_400)
        try remove(Set(entries.filter { !$0.pinned && !$0.snippet && $0.lastUsed < cutoff }.map(\.id)))
        return entries
    }
}
