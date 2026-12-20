import Foundation
import RevueCore

/// Persists device-local reader preferences (text size, theme, layout toggles) in UserDefaults.
enum ReaderPreferencesStore {
    static let defaultFontSizeKey = "revue.defaultFontSizePt"
    static let autoSaveFontSizeKey = "revue.autoSaveFontSize"
    static let preferredAgentBackendKey = "revue.preferredAgentBackend"
    static let preferredThemeKey = "revue.preferredTheme"
    static let showThumbRailKey = "revue.showThumbRail"
    static let preferredRailSideKey = "revue.preferredRailSide"
    static let showReadingGuideKey = "revue.showReadingGuide"
    static let showDecisionControlsKey = "revue.showDecisionControls"
    static let dictationBackendModeKey = "revue.dictationBackendMode"
    static let localWhisperModelKey = "revue.localWhisperModel"
    static let dictationAudioInputKey = "revue.dictationAudioInput"

    static func load(from defaults: UserDefaults = .standard) -> ReaderPreferences {
        let savedSize: Int?
        if defaults.object(forKey: defaultFontSizeKey) != nil {
            savedSize = ReaderPreferences.clampFontSize(defaults.integer(forKey: defaultFontSizeKey))
        } else {
            savedSize = nil
        }

        let autoSave: Bool
        if defaults.object(forKey: autoSaveFontSizeKey) != nil {
            autoSave = defaults.bool(forKey: autoSaveFontSizeKey)
        } else {
            autoSave = true
        }

        let backend = defaults.string(forKey: preferredAgentBackendKey)
        let theme = ReaderPreferences.normalizeTheme(defaults.string(forKey: preferredThemeKey))
        let showThumbRail = defaults.object(forKey: showThumbRailKey) != nil
            ? defaults.bool(forKey: showThumbRailKey)
            : false
        let railSide = defaults.string(forKey: preferredRailSideKey).flatMap(RailSide.init(rawValue:))
        let showReadingGuide = defaults.object(forKey: showReadingGuideKey) != nil
            ? defaults.bool(forKey: showReadingGuideKey)
            : false
        let showDecisionControls = defaults.object(forKey: showDecisionControlsKey) != nil
            ? defaults.bool(forKey: showDecisionControlsKey)
            : false
        let dictationBackendMode = DictationBackendMode.normalized(defaults.string(forKey: dictationBackendModeKey))
        let localWhisperModel = LocalWhisperModel.normalized(defaults.string(forKey: localWhisperModelKey))
        let dictationAudioInput: DictationAudioInputSelection?
        if let rawData = defaults.data(forKey: dictationAudioInputKey) {
            dictationAudioInput = try? JSONDecoder().decode(DictationAudioInputSelection.self, from: rawData)
        } else {
            dictationAudioInput = nil
        }

        return ReaderPreferences(
            defaultFontSizePt: savedSize,
            autoSaveFontSize: autoSave,
            preferredAgentBackend: backend,
            preferredTheme: theme,
            showThumbRail: showThumbRail,
            preferredRailSide: railSide,
            showReadingGuide: showReadingGuide,
            showDecisionControls: showDecisionControls,
            dictationBackendMode: dictationBackendMode,
            localWhisperModel: localWhisperModel,
            dictationAudioInput: dictationAudioInput
        )
    }

    static func save(_ preferences: ReaderPreferences, to defaults: UserDefaults = .standard) {
        if let size = preferences.defaultFontSizePt {
            defaults.set(ReaderPreferences.clampFontSize(size), forKey: defaultFontSizeKey)
        } else {
            defaults.removeObject(forKey: defaultFontSizeKey)
        }
        defaults.set(preferences.autoSaveFontSize, forKey: autoSaveFontSizeKey)

        if let backend = preferences.preferredAgentBackend, !backend.isEmpty {
            defaults.set(backend, forKey: preferredAgentBackendKey)
        } else {
            defaults.removeObject(forKey: preferredAgentBackendKey)
        }

        if let theme = ReaderPreferences.normalizeTheme(preferences.preferredTheme) {
            defaults.set(theme, forKey: preferredThemeKey)
        } else {
            defaults.removeObject(forKey: preferredThemeKey)
        }

        defaults.set(preferences.showThumbRail, forKey: showThumbRailKey)

        if let side = preferences.preferredRailSide {
            defaults.set(side.rawValue, forKey: preferredRailSideKey)
        } else {
            defaults.removeObject(forKey: preferredRailSideKey)
        }

        defaults.set(preferences.showReadingGuide, forKey: showReadingGuideKey)
        defaults.set(preferences.showDecisionControls, forKey: showDecisionControlsKey)
        defaults.set(preferences.dictationBackendMode.rawValue, forKey: dictationBackendModeKey)
        defaults.set(preferences.localWhisperModel.rawValue, forKey: localWhisperModelKey)
        saveDictationAudioInput(preferences.dictationAudioInput, to: defaults)
    }

    static func saveDictationAudioInput(
        _ selection: DictationAudioInputSelection?,
        to defaults: UserDefaults = .standard
    ) {
        if let selection, let data = try? JSONEncoder().encode(selection) {
            defaults.set(data, forKey: dictationAudioInputKey)
        } else {
            defaults.removeObject(forKey: dictationAudioInputKey)
        }
    }

    @discardableResult
    static func update(
        in defaults: UserDefaults = .standard,
        _ mutate: (inout ReaderPreferences) -> Void
    ) -> ReaderPreferences {
        var current = load(from: defaults)
        mutate(&current)
        save(current, to: defaults)
        return current
    }
}
