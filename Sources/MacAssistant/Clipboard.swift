import AppKit

enum TextInput {
    case text(String)
    case empty

    init(_ value: String?) {
        guard let value, value.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) != nil else {
            self = .empty
            return
        }
        self = .text(value)
    }
}

@MainActor
enum Clipboard {
    private static func read(_ pasteboard: NSPasteboard) -> TextInput {
        let plain = TextInput(pasteboard.string(forType: .string))
        guard case .empty = plain else { return plain }
        guard let rtf = pasteboard.data(forType: .rtf) else { return .empty }
        return TextInput(NSAttributedString(rtf: rtf, documentAttributes: nil)?.string)
    }

    static func waitForCopy(
        from pasteboard: NSPasteboard, since originalCount: Int, beforeSecondCopy: Int? = nil,
        whileActive: () -> Bool
    ) async -> TextInput? {
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start + .milliseconds(beforeSecondCopy == nil ? 1_200 : 280)
        let secondCopyGrace = start + .milliseconds(200)
        var observedCount = originalCount
        var stableAfter = start
        while !Task.isCancelled, whileActive() {
            let now = clock.now
            let count = pasteboard.changeCount
            if count != observedCount {
                observedCount = count
                stableAfter = now + .milliseconds(40)
            }
            // Some apps reuse the first copy when the selection hasn't changed.
            if count != originalCount, now >= stableAfter,
               count != beforeSecondCopy || now >= secondCopyGrace,
               pasteboard.types?.isEmpty == false || now >= deadline {
                let input = read(pasteboard)
                if pasteboard.changeCount == count { return input }
            }
            if now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }
}
