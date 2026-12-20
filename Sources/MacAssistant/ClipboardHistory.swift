import AppKit
import Carbon.HIToolbox
import Combine

struct PasteSequence {
    private var queue: [UUID] = []
    private var lastTime: TimeInterval?

    mutating func next(entries: [ClipEntry], now: TimeInterval, timeout: Int) -> UUID? {
        if queue.isEmpty || lastTime.map({ now - $0 >= Double(timeout) }) != false {
            queue = ClipEntry.ordered(entries, pinnedFirst: false).map(\.id)
        }
        lastTime = now
        guard !queue.isEmpty else { return nil }
        return queue.removeFirst()
    }
}

@MainActor
final class ClipboardHistory: ObservableObject {
    @Published private(set) var entries: [ClipEntry] = []
    @Published private(set) var settings = HistorySettings()
    @Published var notice = ""
    @Published private(set) var ready = false
    let archive: HistoryArchive
    private let board: NSPasteboard
    private var timer: Timer?
    private var lastChange: Int
    private var remoteChange: Int?
    private var lastCleanup = Date.distantPast
    private var sequence = PasteSequence()
    private var recognitionQueue: [UUID] = []
    private var recognitionTask: Task<Void, Never>?
    private var lastApp: NSRunningApplication?
    private var opening = false
    private var pendingCapture: Task<Void, Never>?
    private var pendingSequence: Task<Void, Never>?
    private let paste: @MainActor (pid_t) -> Bool
    var onDismiss: (() -> Void)?
    var onSettings: (() -> Void)?
    var onAI: ((String, UUID?) -> Void)?
    var onMessage: ((String) -> Void)?

    init(board: NSPasteboard = .general, archive: HistoryArchive = HistoryArchive(),
         paste: @escaping @MainActor (pid_t) -> Bool = { HotKeys.paste(to: $0) }) {
        self.board = board
        self.archive = archive
        self.paste = paste
        lastChange = board.changeCount
        lastApp = NSWorkspace.shared.frontmostApplication
    }

    func configure(_ value: HistorySettings) {
        if settings.enabled != value.enabled {
            lastChange = board.changeCount
            remoteChange = nil
        }
        settings = value
        if !value.enabled || value.recognition == 0 { cancelRecognition() }
        sequence = PasteSequence()
        if timer == nil {
            let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            timer.tolerance = 0.04
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        guard !opening else { return }
        opening = true
        Task {
            defer { opening = false }
            do {
                entries = try await archive.open(retention: settings.retentionDays)
                ready = true
                lastCleanup = Date()
                refreshAccessNotice()
                if settings.enabled && settings.recognition != 0 {
                    for entry in entries where entry.kind == .image && entry.recognized == nil { enqueue(entry.id) }
                }
            } catch { notice = error.localizedDescription }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pendingSequence?.cancel()
        cancelRecognition()
    }

    private func tick() {
        guard ready else { return }
        if Date().timeIntervalSince(lastCleanup) >= 60 {
            lastCleanup = Date()
            Task {
                do { entries = try await archive.prune(retention: settings.retentionDays) }
                catch { notice = error.localizedDescription }
            }
        }
        checkForCopy()
    }

    func switchedApp(to app: NSRunningApplication?) {
        if settings.excludes(lastApp?.bundleIdentifier) || settings.excludes(app?.bundleIdentifier) {
            lastChange = board.changeCount
            remoteChange = nil
        } else { checkForCopy(source: lastApp) }
        lastApp = app
    }

    func afterPaste() {
        guard let change = remoteChange, change == board.changeCount else { return }
        remoteChange = nil
        checkForCopy(remote: true)
    }

    func refreshAccessNotice() {
        if #available(macOS 15.4, *), settings.enabled, board.accessBehavior == .alwaysDeny {
            notice = "Allow Mac Assistant to paste from the clipboard in System Settings."
        } else { notice = "" }
    }

    func checkForCopy(source: NSRunningApplication? = nil, remote: Bool = false) {
        guard ready, settings.enabled else { return }
        let change = board.changeCount
        guard remote || change != lastChange else { return }
        lastChange = change
        remoteChange = nil
        let app = source ?? NSWorkspace.shared.frontmostApplication
        guard !IsSecureEventInputEnabled(), !settings.excludes(app?.bundleIdentifier) else { return }
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny {
            refreshAccessNotice()
            return
        }
        if !remote && !settings.remoteImmediately && board.types?.contains(.init(ClipContent.remote)) == true {
            remoteChange = change
            return
        }
        guard let content = ClipContent.capture(board, settings: settings, source: app?.bundleIdentifier, allowRemote: remote),
              board.changeCount == change else { return }
        sequence = PasteSequence()
        let name = app?.localizedName ?? "Unknown App"
        let bundle = app?.bundleIdentifier
        let date = Date()
        let previous = pendingCapture
        pendingCapture = Task {
            await previous?.value
            do {
                guard let entry = try await archive.record(content, source: name, bundle: bundle, at: date) else { return }
                notice = ""
                entries = await archive.entries
                if entry.kind == .image && entry.recognized == nil && settings.enabled && settings.recognition != 0 {
                    enqueue(entry.id, image: content.imageData)
                }
            } catch { notice = error.localizedDescription }
        }
    }

    private func cancelRecognition() {
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionQueue.removeAll()
    }

    private func enqueue(_ id: UUID, image: Data? = nil) {
        guard !recognitionQueue.contains(id) else { return }
        recognitionQueue.append(id)
        // Reuse a fresh copy without decrypting the entire entry again. Queue
        // only IDs for later jobs so a burst of large images stays on disk.
        if recognitionTask == nil { recognizeNext(image: image) }
    }

    private func recognizeNext(image: Data? = nil) {
        guard let id = recognitionQueue.first else { return }
        recognitionTask = Task {
            defer {
                if !Task.isCancelled {
                    recognitionQueue.removeFirst()
                    recognitionTask = nil
                    recognizeNext()
                }
            }
            let bytes: Data
            if let image { bytes = image }
            else if let stored = try? await archive.content(id).imageData { bytes = stored }
            else { return }
            let mode: RecognitionWorker.Mode = settings.recognition == 2 ? .accurate : .fast
            guard let result = try? await RecognitionWorker.run(bytes, mode: mode), !Task.isCancelled else { return }
            try? await archive.change(id, .recognized(result.text, result.qr))
            entries = await archive.entries
        }
    }

    func change(_ id: UUID, _ change: HistoryArchive.Change) {
        Task {
            do {
                try await archive.change(id, change)
                entries = await archive.entries
            } catch { notice = error.localizedDescription }
        }
    }

    func remove(_ ids: Set<UUID>) {
        sequence = PasteSequence()
        Task {
            do {
                try await archive.remove(ids)
                entries = await archive.entries
            } catch { notice = error.localizedDescription }
        }
    }

    func pasteNext(to pid: pid_t) {
        checkForCopy()
        let previous = pendingSequence
        let capture = pendingCapture
        let now = ProcessInfo.processInfo.systemUptime
        pendingSequence = Task {
            // A copy immediately followed by the shortcut may still be entering the archive.
            await capture?.value
            await previous?.value
            guard !Task.isCancelled else { return }
            guard let id = sequence.next(entries: entries, now: now, timeout: settings.sequenceSeconds)
            else { onMessage?("Clipboard History is empty"); return }
            do {
                let content = try await archive.content(id)
                guard !Task.isCancelled else { return }
                deliver(content, to: pid, newline: settings.addNewline)
                // Let the destination consume the paste before the next shortcut replaces it.
                try? await Task.sleep(for: .milliseconds(160))
            } catch { notice = error.localizedDescription }
        }
    }

    func resetSequence() {
        pendingSequence?.cancel()
        sequence = PasteSequence()
        onMessage?("Paste sequence reset")
    }

    func use(_ id: UUID, pasteTo pid: pid_t?, output: ClipContent.Output? = nil) {
        Task {
            do {
                let content = try await archive.content(id)
                let format = output ?? (settings.preferPlain && pid != nil ? .plain : .original)
                guard deliver(content, to: pid, output: format) else { return }
                if settings.moveToTop { change(id, .used) }
                sequence = PasteSequence()
            } catch { notice = error.localizedDescription }
        }
    }

    @discardableResult
    func deliver(_ content: ClipContent, to pid: pid_t?, output: ClipContent.Output = .original, newline: Bool = false) -> Bool {
        guard content.write(to: board, as: output, newline: newline) else {
            notice = "Couldn’t restore this format."
            return false
        }
        lastChange = board.changeCount
        remoteChange = nil
        let count = lastChange
        onDismiss?()
        guard let pid else { return true }
        // The nonactivating panel returns keyboard focus to the original target.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.board.changeCount == count else { return }
            if !self.paste(pid) { self.onMessage?("Copied. Use ⌘V to paste in the destination.") }
        }
        return true
    }

    func extract(_ entry: ClipEntry, qr: Bool) {
        Task {
            do {
                let result: String
                if let stored = qr ? entry.qr : entry.recognized, !stored.isEmpty { result = stored }
                else {
                    guard let image = try await archive.content(entry.id).imageData else { throw HistoryArchive.Failure.missing }
                    let recognized = try await RecognitionWorker.run(image, mode: .accurate)
                    result = qr ? recognized.qr : recognized.text
                }
                guard !result.isEmpty else { notice = qr ? "No QR code found." : "No text found."; return }
                deliver(.plain(result), to: nil)
            } catch { notice = error.localizedDescription }
        }
    }
}
