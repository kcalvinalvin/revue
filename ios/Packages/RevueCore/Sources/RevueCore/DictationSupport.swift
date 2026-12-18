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
