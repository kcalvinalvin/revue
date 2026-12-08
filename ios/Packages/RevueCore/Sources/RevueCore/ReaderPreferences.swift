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

    public init(
        defaultFontSizePt: Int? = nil,
        autoSaveFontSize: Bool = true,
        preferredAgentBackend: String? = nil
    ) {
        self.defaultFontSizePt = defaultFontSizePt.map { Self.clampFontSize($0) }
        self.autoSaveFontSize = autoSaveFontSize
        let trimmed = preferredAgentBackend?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.preferredAgentBackend = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    public static let `default` = ReaderPreferences(
        defaultFontSizePt: nil,
        autoSaveFontSize: true,
        preferredAgentBackend: nil
    )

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
    /// advertises legacy 12..20 defaults, and preserves the user's saved default text size.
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
        return effective
    }

    /// Effective starting font size for a given base `Tunables`.
    public func effectiveFontSize(for base: Tunables = .default) -> Int {
        applying(to: base).fontSizePt
    }
}
