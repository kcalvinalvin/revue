import Foundation

/// Persistent local reader preferences (stored per-device, e.g. in UserDefaults).
public struct ReaderPreferences: Codable, Equatable, Sendable {
    /// Supported text size bounds in points for user-configured defaults.
    public static let supportedMinFontSizePt = 8
    public static let supportedMaxFontSizePt = 24

    /// User's saved default text size in points, or `nil` to inherit the server/factory default.
    public var defaultFontSizePt: Int?

    /// When true, text size adjustments (including pinch-to-zoom) automatically save as the new default.
    public var autoSaveFontSize: Bool

    /// Optional preferred coding agent backend (`agy`, `claude`, `codex`, `opencode`), or `nil` for server default.
    public var preferredAgentBackend: String?

    /// Optional preferred color theme (`molokai` or `light`), or `nil` to inherit server default.
    public var preferredTheme: String?

    /// Whether the legacy one-handed side paging rail is shown (off by default for full-width reading).
    public var showThumbRail: Bool

    /// Preferred edge for the optional thumb rail when enabled (`left` or `right`), or `nil` for server default.
    public var preferredRailSide: RailSide?

    /// Whether the horizontal reading guide line is drawn across the code canvas (off by default).
    public var showReadingGuide: Bool

    /// Whether Approve / Reject (and Push) decision controls are shown in the reader bottom toolbar (off by default).
    public var showDecisionControls: Bool

    /// Where Whisper speech-to-text runs (on-device WhisperKit by default, or `revued` server).
    public var dictationBackendMode: DictationBackendMode

    /// On-device WhisperKit CoreML model variant (defaults to Large v3 Turbo ~632 MB).
    public var localWhisperModel: LocalWhisperModel

    /// Preferred audio input source for voice dictation, or `nil` for Automatic (System Default).
    public var dictationAudioInput: DictationAudioInputSelection?

    public init(
        defaultFontSizePt: Int? = nil,
        autoSaveFontSize: Bool = true,
        preferredAgentBackend: String? = nil,
        preferredTheme: String? = nil,
        showThumbRail: Bool = false,
        preferredRailSide: RailSide? = nil,
        showReadingGuide: Bool = false,
        showDecisionControls: Bool = false,
        dictationBackendMode: DictationBackendMode = .onDeviceWhisper,
        localWhisperModel: LocalWhisperModel = .defaultModel,
        dictationAudioInput: DictationAudioInputSelection? = nil
    ) {
        self.defaultFontSizePt = defaultFontSizePt.map { Self.clampFontSize($0) }
        self.autoSaveFontSize = autoSaveFontSize
        let trimmedBackend = preferredAgentBackend?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.preferredAgentBackend = (trimmedBackend?.isEmpty == false) ? trimmedBackend : nil
        self.preferredTheme = Self.normalizeTheme(preferredTheme)
        self.showThumbRail = showThumbRail
        self.preferredRailSide = preferredRailSide
        self.showReadingGuide = showReadingGuide
        self.showDecisionControls = showDecisionControls
        self.dictationBackendMode = dictationBackendMode
        self.localWhisperModel = localWhisperModel
        self.dictationAudioInput = dictationAudioInput
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawSize = try c.decodeIfPresent(Int.self, forKey: .defaultFontSizePt)
        self.defaultFontSizePt = rawSize.map { Self.clampFontSize($0) }
        self.autoSaveFontSize = try c.decodeIfPresent(Bool.self, forKey: .autoSaveFontSize) ?? true
        let rawBackend = try c.decodeIfPresent(String.self, forKey: .preferredAgentBackend)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        self.preferredAgentBackend = (rawBackend?.isEmpty == false) ? rawBackend : nil
        self.preferredTheme = Self.normalizeTheme(try c.decodeIfPresent(String.self, forKey: .preferredTheme))
        self.showThumbRail = try c.decodeIfPresent(Bool.self, forKey: .showThumbRail) ?? false
        self.preferredRailSide = try c.decodeIfPresent(RailSide.self, forKey: .preferredRailSide)
        self.showReadingGuide = try c.decodeIfPresent(Bool.self, forKey: .showReadingGuide) ?? false
        self.showDecisionControls = try c.decodeIfPresent(Bool.self, forKey: .showDecisionControls) ?? false
        let rawDictationMode = try c.decodeIfPresent(String.self, forKey: .dictationBackendMode)
        self.dictationBackendMode = DictationBackendMode.normalized(rawDictationMode)
        let rawLocalModel = try c.decodeIfPresent(String.self, forKey: .localWhisperModel)
        self.localWhisperModel = LocalWhisperModel.normalized(rawLocalModel)
        self.dictationAudioInput = try? c.decodeIfPresent(DictationAudioInputSelection.self, forKey: .dictationAudioInput)
    }

    public static let `default` = ReaderPreferences()

    public static func normalizeTheme(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed == "light" ? "light" : "molokai"
    }

    public static func clampFontSize(
        _ sizePt: Int,
        min minPt: Int = supportedMinFontSizePt,
        max maxPt: Int = supportedMaxFontSizePt
    ) -> Int {
        let lo = Swift.min(minPt, maxPt)
        let hi = Swift.max(minPt, maxPt)
        return Swift.max(lo, Swift.min(hi, sizePt))
    }

    /// Merges base/server tunables with saved local preferences.
    /// Ensures the client's supported font-size bounds remain reachable even if an older server
    /// advertises legacy 12..20 defaults, and preserves saved local text size, theme, and rail side.
    public func applying(to base: Tunables) -> Tunables {
        var effective = base
        effective.minFontSizePt = Swift.min(base.minFontSizePt, Self.supportedMinFontSizePt)
        effective.maxFontSizePt = Swift.max(base.maxFontSizePt, Self.supportedMaxFontSizePt)
        let chosen = defaultFontSizePt ?? base.fontSizePt
        effective.fontSizePt = Self.clampFontSize(
            chosen,
            min: effective.minFontSizePt,
            max: effective.maxFontSizePt
        )
        if let theme = preferredTheme {
            effective.theme = theme
        }
        if let side = preferredRailSide {
            effective.railSide = side
        }
        return effective
    }

    /// Effective starting font size for a given base `Tunables`.
    public func effectiveFontSize(for base: Tunables = .default) -> Int {
        applying(to: base).fontSizePt
    }
}
