import Carbon
import CoreGraphics
import Foundation
import ServiceManagement

enum AppLanguage: String, CaseIterable {
    case english = "en", chineseSimplified = "zh-Hans", japanese = "ja"
    var displayName: String {
        switch self { case .english: "English"; case .chineseSimplified: "简体中文"; case .japanese: "日本語" }
    }
}

func L(_ en: String, _ zh: String, _ ja: String) -> String {
    switch AppPreferences.language() { case .english: en; case .chineseSimplified: zh; case .japanese: ja }
}

struct CustomFunction: Codable, Equatable, Identifiable {
    static let defaultSummaryID = UUID(uuidString: "70E04CD5-D763-4401-906B-72793E91E102")!
    static let defaultSummaryPrompt = "Summarize it in one sentence."
    let id: UUID; var title: String; var prompt: String; var isEnabled: Bool

    init(id: UUID = UUID(), title: String, prompt: String, isEnabled: Bool = true) {
        self.id = id; self.title = title; self.prompt = prompt; self.isEnabled = isEnabled
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id); title = try c.decode(String.self, forKey: .title); prompt = try c.decode(String.self, forKey: .prompt)
        let isDefSum = id == Self.defaultSummaryID || (title == "Summary" && prompt == Self.defaultSummaryPrompt)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? !isDefSum
    }
}

enum PopupFontPreferences {
    static let key = "PopupFontSize", defaultSize: CGFloat = 14, minSize: CGFloat = 10, maxSize: CGFloat = 20
    static func load() -> CGFloat { let v = AppPreferences.defaults.double(forKey: key); return v > 0 ? clamp(CGFloat(v)) : defaultSize }
    static func save(_ s: CGFloat) { AppPreferences.defaults.set(Double(clamp(s)), forKey: key) }
    static func clamp(_ s: CGFloat) -> CGFloat { min(max(s.rounded(), minSize), maxSize) }
    static func format(_ s: CGFloat) -> String { "\(Int(s.rounded())) pt" }
}

enum AppPreferences {
    static var defaults: UserDefaults {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--preview") { return UserDefaults(suiteName: "com.mrcroxx.digger.preview.preferences")! }
        #endif
        return .standard
    }

    static let popupAutomaticSizeKey = "PopupAutomaticSize"
    static let defaultModel = "gpt-4.1-mini", defaultEndpoint = "https://api.openai.com/v1"
    static let defaultSystemPrompt = "Only return the result, without extra output."
    static let defaultCustomFunctions = [
        CustomFunction(id: UUID(uuidString: "70E04CD5-D763-4401-906B-72793E91E101")!, title: "Translation", prompt: PromptTemplates.defaultTranslationPrompt),
        CustomFunction(id: CustomFunction.defaultSummaryID, title: "Summary", prompt: CustomFunction.defaultSummaryPrompt, isEnabled: false),
    ]

    private static func str(_ k: String) -> String { defaults.string(forKey: k)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    private static func setStr(_ v: String, _ k: String) {
        let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { defaults.removeObject(forKey: k) } else { defaults.set(s, forKey: k) }
    }
    private static func bool(_ k: String, _ d: Bool) -> Bool { (defaults.object(forKey: k) as? Bool) ?? d }
    private static func num(_ k: String, _ d: Double) -> Double { defaults.object(forKey: k) == nil ? d : defaults.double(forKey: k) }

    static func apiKey() -> String { defaults.string(forKey: "OpenAIAPIKey") ?? "" }
    static func setApiKey(_ v: String) { defaults.set(v, forKey: "OpenAIAPIKey") }
    static func endpoint() -> String { str("OpenAIEndpoint") }
    static func setEndpoint(_ v: String) { setStr(v, "OpenAIEndpoint") }
    static func resolvedEndpoint(_ v: String) -> String { let s = v.trimmingCharacters(in: .whitespacesAndNewlines); return s.isEmpty ? defaultEndpoint : s }
    static func endpointOrDefault() -> String { resolvedEndpoint(endpoint()) }
    static func model() -> String { let s = str("OpenAIModel"); return s.isEmpty ? defaultModel : s }
    static func setModel(_ v: String) { setStr(v, "OpenAIModel") }
    static func thinkEffort() -> String { str("OpenAIThinkEffort") }
    static func setThinkEffort(_ v: String) { setStr(v, "OpenAIThinkEffort") }
    static func systemPrompt() -> String { let s = str("SystemPrompt"); return s.isEmpty ? defaultSystemPrompt : s }
    static func setSystemPrompt(_ v: String) { setStr(v, "SystemPrompt") }

    static func popupAutomaticSize() -> Bool { bool(popupAutomaticSizeKey, true) }
    static func setPopupAutomaticSize(_ v: Bool) { defaults.set(v, forKey: popupAutomaticSizeKey) }
    static func popupMaxWidth() -> CGFloat { let v = defaults.double(forKey: "PopupMaxWidth"); return v > 0 ? CGFloat(v) : 640 }
    static func setPopupMaxWidth(_ v: CGFloat) { defaults.set(Double(max(v, 360)), forKey: "PopupMaxWidth") }
    static func popupMaxHeight() -> CGFloat { let v = defaults.double(forKey: "PopupMaxHeight"); return v > 0 ? CGFloat(v) : 600 }
    static func setPopupMaxHeight(_ v: CGFloat) { defaults.set(Double(max(v, 160)), forKey: "PopupMaxHeight") }
    static func popupOpacity() -> CGFloat { min(max(CGFloat(num("PopupOpacity", 100)), 0), 100) }
    static func setPopupOpacity(_ v: CGFloat) { defaults.set(Double(min(max(v, 0), 100)), forKey: "PopupOpacity") }
    static func popupOriginalCollapsed() -> Bool { bool("PopupOriginalCollapsed", true) }
    static func setPopupOriginalCollapsed(_ v: Bool) { defaults.set(v, forKey: "PopupOriginalCollapsed") }

    static func popupCollapsedFunctionIDs() -> Set<UUID> {
        Set((defaults.array(forKey: "PopupCollapsedFunctionIDs") as? [String] ?? []).compactMap(UUID.init(uuidString:)))
    }
    static func setPopupFunctionCollapsed(_ id: UUID, isCollapsed: Bool) {
        var ids = popupCollapsedFunctionIDs(); if isCollapsed { ids.insert(id) } else { ids.remove(id) }
        defaults.set(ids.map(\.uuidString).sorted(), forKey: "PopupCollapsedFunctionIDs")
    }

    static func popupShortcut() -> KeyboardShortcut {
        KeyboardShortcut(
            keyCode: (defaults.object(forKey: "PopupShortcutKeyCode") as? NSNumber).map { CGKeyCode($0.intValue) } ?? CGKeyCode(kVK_ANSI_E),
            modifiers: (defaults.object(forKey: "PopupShortcutModifiers") as? NSNumber).map { CGEventFlags(rawValue: $0.uint64Value) } ?? [.maskCommand])
    }
    static func setPopupShortcut(_ s: KeyboardShortcut) {
        defaults.set(Int(s.keyCode), forKey: "PopupShortcutKeyCode")
        defaults.set(s.modifiers.rawValue, forKey: "PopupShortcutModifiers")
        NotificationCenter.default.post(name: KeyboardShortcut.didChange, object: nil)
    }

    static func translationStreamingEnabled() -> Bool { bool("TranslationStreaming", true) }
    static func setTranslationStreamingEnabled(_ v: Bool) { defaults.set(v, forKey: "TranslationStreaming") }
    static func translationCacheMaxSizeGiB() -> Double { max(num("TranslationCacheMaxSizeGiB", 1), 0) }
    static func setTranslationCacheMaxSizeGiB(_ v: Double) { defaults.set(max(v, 0), forKey: "TranslationCacheMaxSizeGiB") }
    static func translationCacheMaxBytes() -> Int64 {
        let b = translationCacheMaxSizeGiB() * 1_073_741_824
        return b >= Double(Int64.max) ? Int64.max : Int64(b.rounded(.down))
    }
    static func translationCacheTTLHours() -> Double { max(num("TranslationCacheTTLHours", 168), 0) }
    static func setTranslationCacheTTLHours(_ v: Double) { defaults.set(max(v, 0), forKey: "TranslationCacheTTLHours") }
    static func translationCacheTTLSeconds() -> TimeInterval { translationCacheTTLHours() * 3600 }

    static func language() -> AppLanguage { AppLanguage(rawValue: defaults.string(forKey: "AppLanguage") ?? "") ?? .english }
    static func setLanguage(_ v: AppLanguage) { defaults.set(v.rawValue, forKey: "AppLanguage") }
    static func customFunctions() -> [CustomFunction] {
        (defaults.data(forKey: "CustomFunctions").flatMap { try? JSONDecoder().decode([CustomFunction].self, from: $0) }) ?? defaultCustomFunctions
    }
    static func setCustomFunctions(_ v: [CustomFunction]) {
        if let d = try? JSONEncoder().encode(v) { defaults.set(d, forKey: "CustomFunctions") }
    }

    static func hasLaunchedBefore() -> Bool { defaults.bool(forKey: "HasLaunchedBefore") }
    static func setHasLaunchedBefore(_ v: Bool) { defaults.set(v, forKey: "HasLaunchedBefore") }
    static func skipWelcomeWhenReady() -> Bool { defaults.bool(forKey: "SkipWelcomeWhenReady") }
    static func setSkipWelcomeWhenReady(_ v: Bool) { defaults.set(v, forKey: "SkipWelcomeWhenReady") }
    static func startOnLoginEnabled() -> Bool { defaults.bool(forKey: "StartOnLogin") }
    static func setStartOnLoginEnabled(_ v: Bool) { defaults.set(v, forKey: "StartOnLogin") }
}

enum StartOnLoginManager {
    static func isEnabled() -> Bool { SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval }
    static func apply(enabled: Bool) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--preview") { return }
        #endif
        let s = SMAppService.mainApp
        try? enabled ? (s.status != .enabled ? s.register() : ()) : (s.status != .notRegistered ? s.unregister() : ())
    }
    static func refreshPreference() {
        let on = isEnabled()
        if AppPreferences.startOnLoginEnabled() != on { AppPreferences.setStartOnLoginEnabled(on) }
    }
}
