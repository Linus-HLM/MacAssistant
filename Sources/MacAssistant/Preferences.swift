import Carbon.HIToolbox
import Foundation
import NaturalLanguage

struct TextAction: Codable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case translation
        case general
    }

    let id: UUID
    var name: String
    var prompt: String
    let kind: Kind

    private static let translateID = UUID(uuidString: "5526F3C1-20DB-4FCF-B894-60C2F2808F15")!
    private static let polishID = UUID(uuidString: "163B3EBC-F3B4-4F16-86FD-913DD3BF3A67")!
    private static let summarizeID = UUID(uuidString: "C00E5A38-839D-44F1-A01E-EC44C8066311")!

    static let translationPreset = TextAction(
        id: translateID,
        name: "Translate",
        prompt: "Translate the source text into the specified target language. Preserve the meaning, proper nouns, and paragraph structure. Return only the translation.",
        kind: .translation
    )

    static let presets = [
        translationPreset,
        TextAction(
            id: polishID,
            name: "Polish",
            prompt: "Improve the grammar and flow in the source language. Preserve the facts, tone, proper nouns, and paragraph structure. Return only the revised text.",
            kind: .general
        ),
        TextAction(
            id: summarizeID,
            name: "Summarize",
            prompt: "Summarize the main ideas and key facts in the source language. Use short bullet points when helpful. Return only the summary.",
            kind: .general
        ),
    ]

    var symbolName: String {
        if kind == .translation { return "character.bubble" }
        switch id {
        case Self.polishID: return "wand.and.stars"
        case Self.summarizeID: return "text.alignleft"
        default: return "sparkle"
        }
    }

    private static let originalDefaults: [UUID: (name: String, prompt: String)] = [
        translateID: ("翻译", "把原文译为本次指定的目标语言，保留原意、专有名词和段落结构。只输出译文。"),
        polishID: ("润色", "用原文语言提升语法和表达流畅度，保留事实、语气、专有名词和段落结构。只输出润色后的文字。"),
        summarizeID: ("总结", "用原文语言概括主旨与关键事实。适合用列表时使用简短要点。只输出摘要。"),
    ]

    static func migrateOriginalDefaults(in actions: inout [Self]) -> Bool {
        var changed = false
        for index in actions.indices {
            let id = actions[index].id
            guard let original = originalDefaults[id],
                  let english = presets.first(where: { $0.id == id }) else { continue }
            if actions[index].name == original.name {
                actions[index].name = english.name
                changed = true
            }
            if actions[index].prompt == original.prompt {
                actions[index].prompt = english.prompt
                changed = true
            }
        }
        return changed
    }
}

enum TranslationLanguage: String, Sendable {
    case chinese = "Chinese"
    case english = "English"

    var opposite: Self { self == .chinese ? .english : .chinese }
    var instruction: String { self == .chinese ? "Simplified Chinese" : "English" }

    static func target(for text: String) -> Self? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let estimates = recognizer.languageHypotheses(withMaximum: 5)
        let chinese = (estimates[.simplifiedChinese] ?? 0) + (estimates[.traditionalChinese] ?? 0)
        let english = estimates[.english] ?? 0
        if chinese >= 0.70 { return .english }
        if english >= 0.70 { return .chinese }
        return nil
    }
}

struct Shortcut: Codable, Equatable, Sendable {
    let keyCode: UInt32
    let modifiers: UInt32
    let key: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.keyCode == rhs.keyCode && lhs.modifiers == rhs.modifiers
    }

    static let screenshot = Shortcut(keyCode: UInt32(kVK_ANSI_Z), modifiers: UInt32(controlKey | cmdKey), key: "Z")
    static let textOCR = Shortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | cmdKey), key: "A")
    static let copy = Shortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey), key: "C")

    var isCopy: Bool { modifiers == UInt32(cmdKey) && key == "C" }

    var display: String {
        let modifierNames = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        return modifierNames
            .filter { modifiers & UInt32($0.0) != 0 }
            .map(\.1)
            .joined() + key
    }
}

struct ToolboxShortcut: Codable, Equatable {
    var chord: Shortcut = .copy
    var doublePress = true

    var needsSecondPress: Bool { chord.isCopy || doublePress }
    var display: String { needsSecondPress ? "\(chord.display), \(chord.display)" : chord.display }
}

struct ResultWindowSettings: Codable {
    static let minimumWidth = 352
    static let minimumHeight = 290

    var width = 490
    var height = 368
    var glassPercent = 100

    var contentSize: CGSize {
        CGSize(width: max(width, Self.minimumWidth), height: max(height, Self.minimumHeight))
    }

    var glassFraction: CGFloat { CGFloat(max(0, min(glassPercent, 100))) / 100 }
}

struct Preferences: Codable {
    var actions = TextAction.presets
    var model = ModelConfiguration()
    var toolboxShortcut: ToolboxShortcut?
    var resultWindow: ResultWindowSettings?
    var windowShortcuts: WindowShortcuts?
    var screenshotShortcut: Shortcut?
    var ocrShortcut: Shortcut?
    var ocrAIEnabled: Bool?
    var ocrModelIdentifier: String?
    var history: HistorySettings?

    var usesOCRAI: Bool { ocrAIEnabled ?? true }

    // Share the local server address with chat, but keep the model choice independent.
    var ocrModelConfiguration: ModelConfiguration {
        let name = ocrModelIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ModelConfiguration(baseAddress: model.baseAddress,
                                  identifier: name.isEmpty ? ModelConfiguration.defaultOCRModel : name,
                                  thinkingEnabled: false)
    }

    // Leave previously assigned shortcuts intact when upgrading.
    var effectiveOCRShortcut: Shortcut? {
        let key = ocrShortcut ?? .textOCR
        return ocrConflict(key) == nil ? key : nil
    }

    func ocrConflict(_ key: Shortcut) -> String? {
        if let conflict = sharedConflict(key) { return conflict }
        return historyCommand(for: key)?.rawValue
    }

    var historySettings: HistorySettings { history ?? HistorySettings() }

    func historyCommand(for chord: Shortcut) -> HistorySettings.Command? {
        HistorySettings.Command.allCases.first { historySettings[$0] == chord }
    }

    func historyConflict(_ chord: Shortcut, excluding command: HistorySettings.Command) -> String? {
        if let conflict = sharedConflict(chord) { return conflict }
        if chord == effectiveOCRShortcut { return "Text OCR" }
        return HistorySettings.Command.allCases.first { $0 != command && historySettings[$0] == chord }?.rawValue
    }

    private func sharedConflict(_ chord: Shortcut) -> String? {
        if chord == .copy || chord.isCopy { return "Copy" }
        if chord == toolboxShortcut?.chord { return "AI" }
        if chord == effectiveScreenshotShortcut { return "Screenshot" }
        if let layout = effectiveWindowShortcuts.layout(keyCode: chord.keyCode, modifiers: chord.modifiers) { return layout.title }
        return nil
    }

    var effectiveScreenshotShortcut: Shortcut? {
        let key = screenshotShortcut ?? .screenshot
        guard toolboxShortcut?.chord != key,
              effectiveWindowShortcuts.layout(keyCode: key.keyCode, modifiers: key.modifiers) == nil else { return nil }
        return key
    }

    var effectiveWindowShortcuts: WindowShortcuts {
        windowShortcuts ?? WindowShortcuts(reserving: toolboxShortcut?.chord ?? .copy)
    }

    private var migratedToLlamaCpp: Bool? = true

    mutating func migrateModelDefaults() -> Bool {
        guard migratedToLlamaCpp != true else { return false }
        if let url = try? model.endpoint("models"), url.port == 11434, url.path == "/v1/models" {
            model = ModelConfiguration(thinkingEnabled: model.thinkingEnabled)
        }
        migratedToLlamaCpp = true
        return true
    }

}

@MainActor
final class PreferenceStore {
    private let defaults: UserDefaults
    private let key = "AssistantPreferences"
    private(set) var value: Preferences

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var stored = defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        let actionsChanged = TextAction.migrateOriginalDefaults(in: &stored.actions)
        let modelChanged = stored.migrateModelDefaults()
        value = stored
        if actionsChanged || modelChanged { save() }
    }

    func update(_ edit: (inout Preferences) -> Void) {
        edit(&value)
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }
}
