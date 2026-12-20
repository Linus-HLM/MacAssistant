import AppKit
import ImageIO
import Vision

enum OCRParagraph {
    // Fold full-width ASCII without changing Chinese variants, units or mathematical symbols.
    private static func narrow(_ ch: Character) -> Character {
        guard ch.unicodeScalars.count == 1, let value = ch.unicodeScalars.first?.value,
              (0xFF01...0xFF5E).contains(value), let scalar = Unicode.Scalar(value - 0xFEE0) else { return ch }
        return Character(scalar)
    }

    private static func han(_ ch: Character) -> Bool {
        guard let value = ch.unicodeScalars.first?.value else { return false }
        switch value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return true
        default: return false
        }
    }

    private static let chinese: [Character: Character] = [
        ",": "，", ".": "。", "!": "！", "?": "？", ":": "：", ";": "；", "(": "（", ")": "）"
    ]

    // Clean wrapping within each block while retaining the layout cues for the model.
    static func correctionDraft(_ raw: String) -> String {
        let item = #"^\s*(?:[•◦▪●‣]|[-*+]\s+|(?:\d+|[A-Za-z])[.)]\s+|[一二三四五六七八九十\d]+、)"#
        return raw.components(separatedBy: "\n\n").map { block in
            var rows: [String] = []
            for line in block.split(separator: "\n") {
                if rows.isEmpty || line.range(of: item, options: .regularExpression) != nil {
                    rows.append(String(line))
                } else {
                    rows[rows.count - 1] += "\n" + line
                }
            }
            return rows.map(clean).joined(separator: "\n")
        }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    static func correctedText(_ response: String, layout: String) -> String {
        let text = response.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .newlines)
        // Some responses keep the paragraph boundaries as single newlines.
        // Restore the gaps only when each detected paragraph maps to one line.
        guard layout.contains("\n\n"), !text.contains("\n\n") else { return text }
        let blocks = layout.components(separatedBy: "\n\n")
        let lines = text.components(separatedBy: "\n")
        guard blocks.count == lines.count, blocks.allSatisfy({ !$0.contains("\n") }) else { return text }
        return lines.joined(separator: "\n\n")
    }

    static func clean(_ raw: String) -> String {
        // Keep word boundaries until the script and punctuation on both sides are known.
        var chars: [Character] = []
        var gaps: [Bool] = []
        var gap = false
        var lineBreak = false
        var softHyphen = false
        for ch in raw {
            if ch.isWhitespace {
                gap = true
                lineBreak = lineBreak || ch.isNewline
                continue
            }
            if ch == "\u{00ad}" { softHyphen = true; continue }
            if ch == "\u{200b}" || ch == "\u{feff}" { continue }
            let value = narrow(ch)
            if lineBreak && value.isLowercase && chars.count >= 2 && chars.last == "-" && chars[chars.count - 2].isLetter {
                chars.removeLast()
                gaps.removeLast()
                gap = false
            }
            gaps.append(gap && !softHyphen)
            chars.append(value)
            gap = false
            lineBreak = false
            softHyphen = false
        }
        var result = ""
        var parentheses: [Bool] = []
        var previous: Character = " "
        for i in chars.indices {
            var ch = chars[i]
            let next: Character = i + 1 < chars.count ? chars[i + 1] : " "
            let leftHan = han(previous)
            let rightHan = han(next)
            let numeric = previous.isNumber && next.isNumber
            if let wide = chinese[ch], !numeric {
                let useChinese: Bool
                if ch == "(" {
                    useChinese = rightHan || leftHan
                    parentheses.append(useChinese)
                } else if ch == ")" {
                    useChinese = parentheses.popLast() ?? leftHan
                } else {
                    useChinese = leftHan || "」』】）》".contains(previous) || (rightHan && (ch == "," || !previous.isLetter))
                }
                if useChinese { ch = wide }
            }
            let currentHan = han(ch)
            var space = gaps[i]
            if (currentHan && leftHan) || "。，、；：！？（）】」』》".contains(ch)
                || "（【「『《".contains(previous) || ",.;:!?%)]}".contains(ch) || "([{".contains(previous) {
                space = false
            } else if "。，、；：！？）".contains(previous) {
                space = false
            } else if (leftHan && ch.isASCII && (ch.isLetter || ch.isNumber))
                        || (currentHan && previous.isASCII && (previous.isLetter || previous.isNumber)) {
                space = true
            } else if ",;!".contains(previous) && ch.isLetter && !currentHan {
                space = true
            } else if ".,:".contains(previous) && i >= 2 && chars[i - 2].isNumber && ch.isNumber {
                space = false
            }
            if space && !result.isEmpty { result.append(" ") }
            result.append(ch)
            previous = ch
        }
        return result
    }
}

enum OCRVision {
    static func encode(_ image: CGImage) throws -> Data {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return bytes as Data
    }

    static func read(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US", "zh-Hans", "zh-Hant"]
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        try Task.checkCancellation()
        let pixels = CGAffineTransform(scaleX: CGFloat(image.width), y: CGFloat(image.height))
        return textWithLayout((request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            return (text, observation.boundingBox.applying(pixels))
        })
    }

    static func textWithLayout(_ lines: [(text: String, box: CGRect)]) -> String {
        guard let first = lines.first else { return "" }
        // Vision's origin is at the bottom left. Compare the vertical whitespace
        // to local line height so the threshold works at different display scales.
        let gaps = zip(lines, lines.dropFirst()).map { previous, next -> CGFloat in
            let height = max(1, (previous.box.height + next.box.height) / 2)
            return max(0, previous.box.minY - next.box.maxY) / height
        }
        let normalGap = gaps.count > 1 ? gaps.sorted()[(gaps.count - 1) / 4] : 0.4
        let paragraphGap = min(0.95, max(0.50, normalGap + 0.45))
        var text = first.text
        for (i, gap) in gaps.enumerated() {
            let previous = lines[i], next = lines[i + 1]
            let indented = next.box.minX - previous.box.minX >= next.box.height
                && previous.text.last.map { ".!?。！？".contains($0) } == true
            let heading = gap > 0 && previous.box.height > 1.4 * next.box.height
            text += (gap >= paragraphGap || indented || heading) ? "\n\n" : "\n"
            text += next.text
        }
        return text
    }
}

protocol OCRCorrecting: Sendable {
    func correctOCR(_ text: String, png: Data, using configuration: ModelConfiguration) async throws -> String
}

enum OCRStage: Equatable {
    case recognizing, formatting, correcting
    case copied, corrected, noText, recognitionFailed, copyFailed, changedClipboard, correctionFailed
}

@MainActor
final class TextOCR {
    typealias Recognizer = @Sendable (Data) async throws -> String
    private let board: NSPasteboard
    private let service: any OCRCorrecting
    private let recognize: Recognizer
    private var task: Task<Void, Never>?

    init(board: NSPasteboard = .general, service: any OCRCorrecting = LocalModelClient(),
         recognize: @escaping Recognizer = { try await RecognitionWorker.run($0, mode: .screen).text }) {
        self.board = board
        self.service = service
        self.recognize = recognize
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    @discardableResult
    func start(_ image: CGImage, ai: ModelConfiguration?,
               status: @escaping (OCRStage) -> Void) -> Task<Void, Never> {
        cancel()
        let initialChange = board.changeCount
        status(.recognizing)
        // Encode the selected pixels once and release the full-size bitmap
        // before recognition or the local AI request can block on I/O.
        let encoded = Task.detached(priority: .userInitiated) { try OCRVision.encode(image) }
        let work = Task {
            let raw: String
            let png: Data
            do {
                png = try await encoded.value
                try Task.checkCancellation()
                raw = try await recognize(png)
            } catch {
                if !Task.isCancelled { status(.recognitionFailed) }
                return
            }
            guard !Task.isCancelled else { return }
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { status(.noText); return }
            status(.formatting)
            let draft = await Task.detached(priority: .userInitiated) { OCRParagraph.clean(raw) }.value
            guard !Task.isCancelled else { return }
            guard !draft.isEmpty else { status(.noText); return }
            guard board.changeCount == initialChange else { status(.changedClipboard); return }
            guard write(draft) else { status(.copyFailed); return }
            guard let ai else { status(.copied); return }
            let draftChange = board.changeCount
            status(.correcting)
            do {
                let layout = await Task.detached(priority: .userInitiated) { OCRParagraph.correctionDraft(raw) }.value
                try Task.checkCancellation()
                let result = try await service.correctOCR(layout, png: png, using: ai)
                guard !Task.isCancelled else { return }
                let corrected = OCRParagraph.correctedText(result, layout: layout)
                guard !corrected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ModelFailure.emptyResponse
                }
                guard board.changeCount == draftChange else { status(.changedClipboard); return }
                if corrected != draft && !write(corrected) { status(.copyFailed); return }
                status(.corrected)
            } catch {
                if !Task.isCancelled {
                    status(board.changeCount == draftChange ? .correctionFailed : .changedClipboard)
                }
            }
        }
        task = work
        return work
    }

    private func write(_ text: String) -> Bool {
        board.clearContents()
        return board.setString(text, forType: .string)
    }
}
