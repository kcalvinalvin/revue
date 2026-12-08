import Foundation
import RevueCore

/// Persists device-local reader preferences (such as default text size) in UserDefaults.
enum ReaderPreferencesStore {
    static let defaultFontSizeKey = "revue.defaultFontSizePt"
    static let autoSaveFontSizeKey = "revue.autoSaveFontSize"
    static let preferredAgentBackendKey = "revue.preferredAgentBackend"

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

        return ReaderPreferences(
            defaultFontSizePt: savedSize,
            autoSaveFontSize: autoSave,
            preferredAgentBackend: backend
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
    }
}
