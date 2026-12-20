import Foundation

/// Selects where Whisper speech-to-text runs for Revue dictation.
public enum DictationBackendMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Run WhisperKit directly on the iPad Neural Engine (default), falling back to `revued`
    /// server Whisper or Apple on-device speech only if the local model is not yet ready.
    case onDeviceWhisper = "local_whisper"

    /// Always upload recorded dictation to `revued`'s local Whisper daemon (with Apple Speech fallback).
    case serverWhisper = "server_whisper"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .onDeviceWhisper:
            return "On-Device Whisper (iPad)"
        case .serverWhisper:
            return "Server Whisper (revued)"
        }
    }

    public static func normalized(_ raw: String?) -> DictationBackendMode {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let mode = DictationBackendMode(rawValue: trimmed) else {
            return .onDeviceWhisper
        }
        return mode
    }
}

/// Verified CoreML WhisperKit model variants hosted in `argmaxinc/whisperkit-coreml`.
public enum LocalWhisperModel: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Quantized Large v3 Turbo (~632 MB) — best accuracy on technical / code terminology.
    case largeV3Turbo = "openai_whisper-large-v3-v20240930_turbo_632MB"

    /// Quantized Small English (~217 MB) — smaller footprint and fastest cold load.
    case smallEn = "openai_whisper-small.en_217MB"

    public static let huggingFaceRepo = "argmaxinc/whisperkit-coreml"
    public static let defaultModel: LocalWhisperModel = .largeV3Turbo

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .largeV3Turbo:
            return "Large v3 Turbo (~632 MB)"
        case .smallEn:
            return "Small English (~217 MB)"
        }
    }

    public var shortName: String {
        switch self {
        case .largeV3Turbo:
            return "Large v3 Turbo"
        case .smallEn:
            return "Small.en"
        }
    }

    public var approxSizeLabel: String {
        switch self {
        case .largeV3Turbo:
            return "~632 MB"
        case .smallEn:
            return "~217 MB"
        }
    }

    public var languageCode: String {
        "en"
    }

    public static func normalized(_ raw: String?) -> LocalWhisperModel {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let model = LocalWhisperModel(rawValue: trimmed) else {
            return .defaultModel
        }
        return model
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

/// CoreML operation stage tracked by the persisted crash-loop guard around on-device WhisperKit.
public enum LocalWhisperCoreMLOperation: String, Codable, Equatable, Sendable {
    case prewarm
    case load
    case transcribe

    public var displayLabel: String {
        switch self {
        case .prewarm:
            return "Neural Engine optimization"
        case .load:
            return "model loading"
        case .transcribe:
            return "on-device transcription"
        }
    }
}

/// Persisted record indicating that a previous process was terminated abnormally (e.g. iOS Jetsam
/// OOM kill or fatal CoreML error) while running an on-device WhisperKit operation.
public struct LocalWhisperCrashRecord: Codable, Equatable, Sendable {
    public let osSignature: String
    public let operation: LocalWhisperCoreMLOperation
    public let count: Int

    public init(osSignature: String, operation: LocalWhisperCoreMLOperation, count: Int = 1) {
        self.osSignature = osSignature
        self.operation = operation
        self.count = max(1, count)
    }
}

/// Pure-Swift lifecycle and crash-loop protection rules for on-device WhisperKit.
public enum LocalWhisperLifecyclePolicy {
    /// Cooldown after a memory warning before automatic dictation warmup may retry CoreML loading.
    public static let memoryWarningCooldownSeconds: TimeInterval = 300.0

    /// Normalizes the OS version string used as the CoreML ANE specialization cache key.
    /// Intentionally excludes `CFBundleVersion` so routine TestFlight updates do not invalidate
    /// CoreML specialization caches or force redundant heavy prewarming.
    public static func prewarmSignature(osVersion: String) -> String {
        osVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns whether `model` requires one-time CoreML ANE specialization on this OS version.
    /// Accepts legacy `"<osVersion>|<buildVersion>"` signatures for the same OS version so
    /// upgrading Revue does not trigger a redundant re-prewarm.
    public static func needsPrewarm(storedSignature: String?, currentOSSignature: String) -> Bool {
        let current = prewarmSignature(osVersion: currentOSSignature)
        guard !current.isEmpty else { return false }
        guard let rawStored = storedSignature?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawStored.isEmpty else {
            return true
        }
        if rawStored == current {
            return false
        }
        if rawStored.hasPrefix(current + "|") {
            return false
        }
        return true
    }

    /// Encodes a persisted in-flight CoreML breadcrumb written immediately before entering CoreML
    /// and cleared on clean return/throw. If still present on next launch, the app died mid-CoreML.
    public static func encodeInFlightBreadcrumb(
        osSignature: String,
        operation: LocalWhisperCoreMLOperation
    ) -> String {
        let sig = prewarmSignature(osVersion: osSignature)
        return "\(sig)|\(operation.rawValue)"
    }

    /// Parses a persisted in-flight CoreML breadcrumb.
    public static func parseInFlightBreadcrumb(
        _ raw: String?
    ) -> (osSignature: String, operation: LocalWhisperCoreMLOperation)? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let sep = trimmed.lastIndex(of: "|") else {
            return nil
        }
        let sig = String(trimmed[..<sep]).trimmingCharacters(in: .whitespacesAndNewlines)
        let opRaw = String(trimmed[trimmed.index(after: sep)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sig.isEmpty, let op = LocalWhisperCoreMLOperation(rawValue: opRaw) else {
            return nil
        }
        return (sig, op)
    }

    /// Blocks automatic local loading/transcription after an abnormal termination on the current OS
    /// version until the user explicitly retries in Settings, deletes the model, or upgrades iPadOS.
    public static func isAutoLoadBlocked(
        crashRecord: LocalWhisperCrashRecord?,
        currentOSSignature: String
    ) -> Bool {
        guard let crashRecord, crashRecord.count > 0 else { return false }
        let current = prewarmSignature(osVersion: currentOSSignature)
        guard !current.isEmpty else { return false }
        return crashRecord.osSignature == current
    }

    /// Returns whether the post-memory-warning cooldown is still active.
    public static func isMemoryWarningCooldownActive(
        lastWarningUptime: TimeInterval?,
        nowUptime: TimeInterval,
        cooldownSeconds: TimeInterval = memoryWarningCooldownSeconds
    ) -> Bool {
        guard let lastWarningUptime,
              lastWarningUptime.isFinite,
              nowUptime.isFinite,
              cooldownSeconds > 0 else {
            return false
        }
        let elapsed = nowUptime - lastWarningUptime
        return elapsed >= 0 && elapsed < cooldownSeconds
    }

    /// Determines whether automatic dictation-start warmup may launch CoreML preparation.
    public static func shouldAllowAutoWarmup(
        isForeground: Bool,
        isCriticalThermal: Bool,
        crashRecord: LocalWhisperCrashRecord?,
        currentOSSignature: String,
        lastMemoryWarningUptime: TimeInterval?,
        nowUptime: TimeInterval
    ) -> Bool {
        guard isForeground, !isCriticalThermal else { return false }
        if isAutoLoadBlocked(crashRecord: crashRecord, currentOSSignature: currentOSSignature) {
            return false
        }
        if isMemoryWarningCooldownActive(lastWarningUptime: lastMemoryWarningUptime, nowUptime: nowUptime) {
            return false
        }
        return true
    }
}

/// Pure-Swift Whisper prompt conditioning and transcript post-processing helpers
/// (mirrors `server/internal/transcribe/whisper.go` so on-device and server paths behave identically).
public enum WhisperTranscriptHelper {
    public static let maxHints = 32
    public static let maxPromptChars = 420
    public static let maxFreeformChars = 200

    /// Tighter prompt budgets for on-device WhisperKit, which runs one CoreML decoder step
    /// per prompt token rather than batch-prefilling like whisper.cpp.
    public static let maxOnDeviceHints = 14
    public static let maxOnDevicePromptChars = 180
    public static let maxOnDevicePromptTokens = 48

    /// Maximum time to wait for a downloaded on-device model to finish loading before falling
    /// back to server Whisper for the current dictation clip (while load continues in background).
    public static let localModelReadyWaitSeconds: TimeInterval = 8.0

    /// Hard upper bound for loading an already-downloaded local model into CoreML memory.
    public static let localModelLoadHardTimeoutSeconds: TimeInterval = 90.0

    /// Hard upper bound when one-time CoreML ANE prewarming/specialization is also running.
    public static let localModelPrewarmHardTimeoutSeconds: TimeInterval = 180.0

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

    /// Builds a compact conditioning prompt for on-device WhisperKit so single-token prefill
    /// remains fast on iPad while preserving the highest-priority nearby code symbols.
    public static func buildOnDevicePrompt(freeform: String = "", hints: [String]) -> String {
        buildPrompt(
            freeform: freeform,
            hints: hints,
            maxHints: maxOnDeviceHints,
            maxPromptChars: maxOnDevicePromptChars
        )
    }

    /// Computes a bounded wall-clock timeout for on-device WhisperKit transcription of a clip
    /// of `audioDurationSec` seconds so a stuck decode can never spin forever.
    public static func localTranscriptionTimeoutSeconds(audioDurationSec: TimeInterval) -> TimeInterval {
        let clampedDuration = audioDurationSec.isFinite ? max(0.0, audioDurationSec) : 0.0
        let scaled = clampedDuration * 2.5 + 12.0
        return min(120.0, max(18.0, scaled))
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
