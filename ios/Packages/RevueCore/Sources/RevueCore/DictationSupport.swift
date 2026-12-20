import Foundation

/// Selects where speech-to-text runs for Revue voice dictation.
public enum DictationBackendMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Use iPadOS's built-in on-device Apple Speech (`SpeechAnalyzer` on iOS 26+,
    /// with `SFSpeechRecognizer` fallback on older OS versions) — default.
    /// Zero in-app model loading or background battery drain.
    case onDeviceAppleSpeech = "apple_speech"

    /// Upload recorded dictation to `revued`'s server-side Whisper daemon (`POST /v1/transcribe`),
    /// falling back to on-device Apple Speech if the server is unavailable.
    case serverWhisper = "server_whisper"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .onDeviceAppleSpeech:
            return "On-Device Apple Speech (iPad)"
        case .serverWhisper:
            return "Server Whisper (revued)"
        }
    }

    public static func normalized(_ raw: String?) -> DictationBackendMode {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return .onDeviceAppleSpeech
        }
        if let mode = DictationBackendMode(rawValue: trimmed) {
            return mode
        }
        // Migrate legacy on-device WhisperKit preference ("local_whisper") to Apple Speech.
        if trimmed == "local_whisper" {
            return .onDeviceAppleSpeech
        }
        return .onDeviceAppleSpeech
    }
}

/// Pure-Swift locale candidate resolver for Apple's on-device `SpeechAnalyzer` / `SpeechTranscriber`.
public enum AppleSpeechLocaleResolver {
    /// Builds an ordered, case-insensitively deduplicated list of BCP-47 locale identifiers
    /// to probe against `SpeechTranscriber.supportedLocale(equivalentTo:)`.
    /// Always appends `"en-US"` last as a fallback if none of the device's locales are supported.
    public static func candidateLocaleIdentifiers(
        preferredLanguages: [String],
        currentLocaleIdentifier: String
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(preferredLanguages.count + 2)

        func appendIfValid(_ raw: String) {
            let normalized = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "_", with: "-")
            guard !normalized.isEmpty else { return }
            let key = normalized.lowercased()
            if seen.insert(key).inserted {
                result.append(normalized)
            }
        }

        for lang in preferredLanguages {
            appendIfValid(lang)
        }
        appendIfValid(currentLocaleIdentifier)
        appendIfValid("en-US")
        return result
    }
}

/// Hardware/transport class of an audio input port used for voice dictation.
public enum DictationAudioInputKind: String, Codable, Equatable, Hashable, Sendable {
    case builtInMic = "built_in_mic"
    case bluetoothHFP = "bluetooth_hfp"
    case usbAudio = "usb_audio"
    case headsetMic = "headset_mic"
    case lineIn = "line_in"
    case carAudio = "car_audio"
    case continuityMic = "continuity_mic"
    case other = "other"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try? container.decode(String.self)
        self = Self.normalized(raw)
    }

    public static func normalized(_ raw: String?) -> DictationAudioInputKind {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let kind = DictationAudioInputKind(rawValue: trimmed) else {
            return .other
        }
        return kind
    }

    public var isBluetooth: Bool {
        self == .bluetoothHFP
    }

    public var kindLabel: String {
        switch self {
        case .builtInMic:
            return "Built-In"
        case .bluetoothHFP:
            return "Bluetooth"
        case .usbAudio:
            return "USB"
        case .headsetMic:
            return "Wired Headset"
        case .lineIn:
            return "Line In"
        case .carAudio:
            return "Car Audio"
        case .continuityMic:
            return "Continuity"
        case .other:
            return "External"
        }
    }

    public var sfSymbolName: String {
        switch self {
        case .builtInMic:
            return "mic.fill"
        case .bluetoothHFP:
            return "headphones"
        case .usbAudio:
            return "cable.connector"
        case .headsetMic:
            return "headphones"
        case .lineIn:
            return "cable.connector"
        case .carAudio:
            return "car.fill"
        case .continuityMic:
            return "iphone"
        case .other:
            return "mic.circle"
        }
    }

    /// Stable display sort rank so built-in mic stays first, followed by wired/USB/external, then Bluetooth.
    public var displaySortOrder: Int {
        switch self {
        case .builtInMic: return 0
        case .usbAudio: return 1
        case .headsetMic: return 2
        case .lineIn: return 3
        case .continuityMic: return 4
        case .bluetoothHFP: return 5
        case .carAudio: return 6
        case .other: return 7
        }
    }
}

/// One selectable microphone capsule / orientation exposed by an input port (e.g. Front, Back, Bottom).
public struct DictationAudioInputDataSource: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: Int
    public let name: String

    public init(id: Int, name: String) {
        self.id = id
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed.isEmpty ? "Source \(id)" : trimmed
    }
}

/// Pure-Swift snapshot of an available audio input port (mapped from `AVAudioSessionPortDescription`).
public struct DictationAudioInputDescriptor: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let uid: String
    public let name: String
    public let kind: DictationAudioInputKind
    public let dataSources: [DictationAudioInputDataSource]
    public let selectedDataSourceID: Int?

    public var id: String { uid }

    public init(
        uid: String,
        name: String,
        kind: DictationAudioInputKind,
        dataSources: [DictationAudioInputDataSource] = [],
        selectedDataSourceID: Int? = nil
    ) {
        let trimmedUID = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.uid = trimmedUID
        self.name = trimmedName.isEmpty ? trimmedUID : trimmedName
        self.kind = kind
        self.dataSources = dataSources
        self.selectedDataSourceID = selectedDataSourceID
    }

    /// Human-readable label shown in Settings and input menus.
    public var settingsDisplayLabel: String {
        let lower = name.lowercased()
        let kindLower = kind.kindLabel.lowercased()
        if kind == .builtInMic || lower.contains(kindLower) {
            return name
        }
        return "\(name) (\(kind.kindLabel))"
    }

    /// Creates a persisted selection targeting this input port (and optional capsule/data source).
    public func asSelection(dataSource: DictationAudioInputDataSource? = nil) -> DictationAudioInputSelection? {
        DictationAudioInputSelection(
            uid: uid,
            name: name,
            kind: kind,
            dataSourceID: dataSource?.id,
            dataSourceName: dataSource?.name
        )
    }
}

/// User-selected audio input source preference for voice dictation.
/// When `ReaderPreferences.dictationAudioInput` is `nil`, Revue uses iPadOS's automatic system default route.
public struct DictationAudioInputSelection: Codable, Equatable, Hashable, Sendable {
    public var uid: String
    public var name: String
    public var kind: DictationAudioInputKind
    public var dataSourceID: Int?
    public var dataSourceName: String?

    public init?(
        uid: String,
        name: String,
        kind: DictationAudioInputKind = .other,
        dataSourceID: Int? = nil,
        dataSourceName: String? = nil
    ) {
        let trimmedUID = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUID.isEmpty else { return nil }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDSName = dataSourceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.uid = trimmedUID
        self.name = trimmedName.isEmpty ? trimmedUID : trimmedName
        self.kind = kind
        self.dataSourceID = dataSourceID
        self.dataSourceName = (trimmedDSName?.isEmpty == false) ? trimmedDSName : nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawUID = try c.decode(String.self, forKey: .uid)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawUID.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .uid,
                in: c,
                debugDescription: "DictationAudioInputSelection uid must not be empty"
            )
        }
        let rawName = (try c.decodeIfPresent(String.self, forKey: .name) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawKind = try c.decodeIfPresent(String.self, forKey: .kind)
        let rawDSID = try c.decodeIfPresent(Int.self, forKey: .dataSourceID)
        let rawDSName = try c.decodeIfPresent(String.self, forKey: .dataSourceName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.uid = rawUID
        self.name = rawName.isEmpty ? rawUID : rawName
        self.kind = DictationAudioInputKind.normalized(rawKind)
        self.dataSourceID = rawDSID
        self.dataSourceName = (rawDSName?.isEmpty == false) ? rawDSName : nil
    }

    public var displayName: String {
        if let ds = dataSourceName, !ds.isEmpty {
            return "\(name) (\(ds))"
        }
        return name
    }
}

/// Resolution outcome when matching a persisted audio input preference against currently connected ports.
public enum DictationAudioInputResolution: Equatable, Sendable {
    /// Automatic mode (`preference == nil`): let iPadOS select its system default input route.
    case systemDefault(predicted: DictationAudioInputDescriptor?)
    /// Matched the user's preferred input port (and optional capsule/data source).
    case matched(port: DictationAudioInputDescriptor, dataSource: DictationAudioInputDataSource?)
    /// Preferred input is disconnected/unavailable; fall back to system default without erasing preference.
    case unavailableFallback(requested: DictationAudioInputSelection, fallback: DictationAudioInputDescriptor?)
}

/// Pure-Swift matching, sorting, session policy, and formatting rules for dictation audio input selection.
public enum DictationAudioInputResolver {
    /// Sorts available input ports stably for Settings and inline menus.
    public static func sortedInputs(_ inputs: [DictationAudioInputDescriptor]) -> [DictationAudioInputDescriptor] {
        var seen = Set<String>()
        var deduped: [DictationAudioInputDescriptor] = []
        deduped.reserveCapacity(inputs.count)
        for input in inputs where !input.uid.isEmpty {
            if seen.insert(input.uid).inserted {
                deduped.append(input)
            }
        }
        return deduped.sorted { lhs, rhs in
            if lhs.kind.displaySortOrder != rhs.kind.displaySortOrder {
                return lhs.kind.displaySortOrder < rhs.kind.displaySortOrder
            }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.uid < rhs.uid
        }
    }

    /// Merges a fresh `AVAudioSession.availableInputs` snapshot with previously discovered inputs.
    /// When `snapshotIncludesBluetoothHFP` is `false` (for example, while actively recording from
    /// an explicitly chosen Built-In or USB microphone with Bluetooth HFP suppressed), previously
    /// known Bluetooth ports are preserved instead of vanishing from the menu.
    public static func mergeDiscoveredInputs(
        previous: [DictationAudioInputDescriptor],
        fresh: [DictationAudioInputDescriptor],
        snapshotIncludesBluetoothHFP: Bool
    ) -> [DictationAudioInputDescriptor] {
        if snapshotIncludesBluetoothHFP || previous.isEmpty {
            return sortedInputs(fresh)
        }
        let preservedBluetooth = previous.filter { $0.kind.isBluetooth }
        return sortedInputs(fresh + preservedBluetooth)
    }

    /// Whether the initial recording session configuration should include `.allowBluetoothHFP`.
    /// When the user explicitly targets a non-Bluetooth input (e.g. Built-In Mic or USB mic),
    /// skipping Bluetooth HFP avoids unnecessary AirPods SCO handoff glitches while keeping A2DP intact.
    public static func shouldEnableBluetoothHFPForRecording(
        preference: DictationAudioInputSelection?
    ) -> Bool {
        guard let preference else { return true }
        return preference.kind.isBluetooth
    }

    /// Resolves `preference` against currently available input ports.
    /// Matching priority: exact UID -> case-insensitive UID -> same kind + name -> unique built-in mic.
    public static func resolve(
        preference: DictationAudioInputSelection?,
        available: [DictationAudioInputDescriptor],
        activeRoute: DictationAudioInputDescriptor? = nil
    ) -> DictationAudioInputResolution {
        let predictedDefault = predictedSystemDefault(from: available, activeRoute: activeRoute)
        guard let preference else {
            return .systemDefault(predicted: predictedDefault)
        }

        let matchedPort: DictationAudioInputDescriptor? =
            available.first(where: { $0.uid == preference.uid })
            ?? available.first(where: { $0.uid.caseInsensitiveCompare(preference.uid) == .orderedSame })
            ?? available.first(where: {
                $0.kind == preference.kind
                    && $0.name.caseInsensitiveCompare(preference.name) == .orderedSame
            })
            ?? (preference.kind == .builtInMic
                ? available.first(where: { $0.kind == .builtInMic })
                : nil)

        guard let matchedPort else {
            return .unavailableFallback(requested: preference, fallback: predictedDefault)
        }

        let matchedDataSource: DictationAudioInputDataSource?
        if let requestedID = preference.dataSourceID {
            matchedDataSource = matchedPort.dataSources.first(where: { $0.id == requestedID })
                ?? preference.dataSourceName.flatMap { name in
                    matchedPort.dataSources.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
                }
        } else if let requestedDSName = preference.dataSourceName {
            matchedDataSource = matchedPort.dataSources.first(where: {
                $0.name.caseInsensitiveCompare(requestedDSName) == .orderedSame
            })
        } else {
            matchedDataSource = nil
        }

        return .matched(port: matchedPort, dataSource: matchedDataSource)
    }

    /// Returns whether `descriptor` (and optional `dataSourceID`) is currently represented by `preference`.
    public static func isPortSelected(
        _ descriptor: DictationAudioInputDescriptor,
        dataSourceID: Int? = nil,
        preference: DictationAudioInputSelection?,
        available: [DictationAudioInputDescriptor]
    ) -> Bool {
        guard case let .matched(port, ds) = resolve(preference: preference, available: available) else {
            return false
        }
        guard port.uid == descriptor.uid else { return false }
        if let dataSourceID {
            return ds?.id == dataSourceID
        }
        return true
    }

    /// Returns whether the selected port is targeting its automatic (default) capsule rather than a specific one.
    public static func isPortSelectedWithAutomaticDataSource(
        _ descriptor: DictationAudioInputDescriptor,
        preference: DictationAudioInputSelection?,
        available: [DictationAudioInputDescriptor]
    ) -> Bool {
        guard case let .matched(port, ds) = resolve(preference: preference, available: available) else {
            return false
        }
        return port.uid == descriptor.uid && ds == nil
    }

    /// Best guess of which input iPadOS will use in Automatic mode when idle.
    public static func predictedSystemDefault(
        from available: [DictationAudioInputDescriptor],
        activeRoute: DictationAudioInputDescriptor? = nil
    ) -> DictationAudioInputDescriptor? {
        if let activeRoute,
           let matched = available.first(where: { $0.uid == activeRoute.uid }) {
            return matched
        }
        if let activeRoute, available.isEmpty {
            return activeRoute
        }
        // When external devices are connected, iOS typically prioritizes the most recently attached
        // external/wired/Bluetooth mic over built-in; fall back to built-in mic when alone.
        if let external = available.first(where: { $0.kind != .builtInMic }) {
            return external
        }
        return available.first
    }

    /// Compact pill/menu button title for dictation composers.
    public static func compactButtonLabel(
        preference: DictationAudioInputSelection?,
        available: [DictationAudioInputDescriptor],
        activeRoute: DictationAudioInputDescriptor? = nil,
        activeRecordingInputName: String? = nil
    ) -> String {
        if let live = activeRecordingInputName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !live.isEmpty {
            return live
        }
        switch resolve(preference: preference, available: available, activeRoute: activeRoute) {
        case let .systemDefault(predicted):
            if let predicted {
                return "Auto (\(shortPortName(predicted.name)))"
            }
            return "Auto Mic"
        case let .matched(port, dataSource):
            if let dataSource {
                return "\(shortPortName(port.name)) · \(dataSource.name)"
            }
            return port.name
        case let .unavailableFallback(requested, _):
            return "\(shortPortName(requested.name)) (Off)"
        }
    }

    /// SF Symbol representing the active or resolved audio input.
    public static func buttonSymbolName(
        preference: DictationAudioInputSelection?,
        available: [DictationAudioInputDescriptor],
        activeRoute: DictationAudioInputDescriptor? = nil
    ) -> String {
        switch resolve(preference: preference, available: available, activeRoute: activeRoute) {
        case let .systemDefault(predicted):
            return predicted?.kind.sfSymbolName ?? "mic"
        case let .matched(port, _):
            return port.kind.sfSymbolName
        case .unavailableFallback:
            return "exclamationmark.triangle"
        }
    }

    /// Builds the listening status message shown while recording dictation.
    public static func listeningStatusMessage(
        activeInputName: String?,
        fallbackFromName: String?,
        backendDetail: String
    ) -> String {
        let live = activeInputName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let missing = fallbackFromName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = backendDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        let head = live.isEmpty ? "Listening" : "Listening via \(live)"

        var parts: [String] = []
        if !missing.isEmpty {
            parts.append("\(missing) unavailable")
        }
        if !detail.isEmpty {
            parts.append(detail)
        }
        guard !parts.isEmpty else {
            return "\(head)..."
        }
        return "\(head) (\(parts.joined(separator: " — ")))..."
    }

    private static func shortPortName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.caseInsensitiveCompare("iPad Microphone") == .orderedSame {
            return "iPad Mic"
        }
        if trimmed.caseInsensitiveCompare("iPhone Microphone") == .orderedSame {
            return "iPhone Mic"
        }
        if trimmed.caseInsensitiveCompare("Built-In Microphone") == .orderedSame {
            return "Built-In Mic"
        }
        return trimmed
    }
}

/// Pure-Swift Whisper prompt conditioning and transcript post-processing helpers
/// (mirrors `server/internal/transcribe/whisper.go` for server-side Whisper dictation).
public enum WhisperTranscriptHelper {
    public static let maxHints = 32
    public static let maxPromptChars = 420
    public static let maxFreeformChars = 200

    /// Builds a concise Whisper conditioning prompt from optional freeform context and
    /// code symbol hints, capped well within Whisper's 224-token prompt window.
    public static func buildPrompt(
        freeform: String = "",
        hints: [String],
        maxHints: Int = WhisperTranscriptHelper.maxHints,
        maxPromptChars: Int = WhisperTranscriptHelper.maxPromptChars
    ) -> String {
        var parts: [String] = []
        let cleanedFreeform = cleanSingleLine(freeform)
        if !cleanedFreeform.isEmpty {
            parts.append(truncate(cleanedFreeform, maxChars: maxFreeformChars).trimmingCharacters(in: .whitespaces))
        }

        let effectiveMaxHints = max(0, maxHints)
        var seen = Set<String>()
        var cleanHints: [String] = []
        cleanHints.reserveCapacity(min(hints.count, effectiveMaxHints))

        for rawHint in hints {
            guard cleanHints.count < effectiveMaxHints else { break }
            let s = cleanSingleLine(rawHint)
            let len = s.count
            if len < 2 || len > 64 {
                continue
            }
            let key = s.lowercased()
            if !seen.insert(key).inserted {
                continue
            }
            cleanHints.append(s)
        }

        if !cleanHints.isEmpty {
            parts.append(cleanHints.joined(separator: ", "))
        }

        var combined = parts.joined(separator: ". ")
        if maxPromptChars > 0, combined.count > maxPromptChars {
            var cut = truncate(combined, maxChars: maxPromptChars)
            if let idx = cut.lastIndex(where: { $0 == "," || $0 == " " }) {
                let offset = cut.distance(from: cut.startIndex, to: idx)
                if offset > cut.count / 2 {
                    cut = String(cut[..<idx])
                }
            }
            combined = cut
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: ",."))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return combined
    }

    /// Strips any leftover Whisper special tokens (`<|...|>`), trims whitespace,
    /// suppresses standalone silence/non-speech hallucinations, and normalizes spacing.
    public static func cleanTranscript(_ raw: String) -> String {
        let stripped = stripWhisperSpecialTags(raw)
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let lower = trimmed.lowercased()
        switch lower {
        case "[blank_audio]", "(blank audio)", "[silence]", "(silence)",
             "[no speech]", "(no speech)", "[music]", "(music)",
             "[inaudible]", "(inaudible)", "[applause]", "(applause)":
            return ""
        default:
            break
        }

        let words = trimmed.split(whereSeparator: { $0.isWhitespace })
        return words.joined(separator: " ")
    }

    private static func cleanSingleLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func truncate(_ s: String, maxChars: Int) -> String {
        guard maxChars > 0 else { return "" }
        guard s.count > maxChars else { return s }
        return String(s.prefix(maxChars))
    }

    private static func stripWhisperSpecialTags(_ s: String) -> String {
        guard s.contains("<|") else { return s }
        var out = ""
        out.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "<",
               let next = s.index(i, offsetBy: 1, limitedBy: s.endIndex),
               next < s.endIndex,
               s[next] == "|",
               let closeRange = s.range(of: "|>", range: next..<s.endIndex) {
                i = closeRange.upperBound
                continue
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }
}
