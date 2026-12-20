import AVFoundation
import Foundation
import RevueCore
import Speech

/// On-device Apple Speech transcription engine modeled on T3 Code's `AppleSpeechEngine`:
/// uses iOS/iPadOS 26+'s system-managed `SpeechAnalyzer` + `SpeechTranscriber` + `AssetInventory`
/// so speech models live out-of-process on the Apple Neural Engine with zero in-app model loading,
/// memory pressure, or background battery drain.
enum AppleSpeechEngine {
    enum Failure: LocalizedError, Sendable {
        case unavailable
        case unsupportedLocale(String)
        case unknownAssetStatus

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return "Apple SpeechAnalyzer is not available on this device."
            case let .unsupportedLocale(locale):
                return "Apple Speech does not support locale '\(locale)'."
            case .unknownAssetStatus:
                return "Unknown Apple Speech asset status."
            }
        }
    }

    /// Returns true when the current OS/device supports iOS 26+ `SpeechTranscriber`.
    static var isSpeechAnalyzerAvailable: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return SpeechTranscriber.isAvailable
        }
        #endif
        return false
    }

    static func defaultCandidateLocales() -> [String] {
        AppleSpeechLocaleResolver.candidateLocaleIdentifiers(
            preferredLanguages: Locale.preferredLanguages,
            currentLocaleIdentifier: Locale.current.identifier
        )
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private static func makeTranscriber(for locale: Locale) -> SpeechTranscriber {
        let preset = SpeechTranscriber.Preset.timeIndexedTranscriptionWithAlternatives
        return SpeechTranscriber(
            locale: locale,
            transcriptionOptions: preset.transcriptionOptions,
            reportingOptions: preset.reportingOptions.subtracting([.alternativeTranscriptions]),
            attributeOptions: preset.attributeOptions
        )
    }

    /// Resolves the first supported locale from `candidateLocales` and ensures its system-managed
    /// `AssetInventory` speech model is installed (one-time OS download, shared across apps).
    /// Safe to run in parallel while recording is in progress so stop-to-text has minimal latency.
    @available(iOS 26.0, *)
    static func prepare(
        candidateLocales: [String] = defaultCandidateLocales(),
        onAssetDownloadStarted: (@Sendable () -> Void)? = nil
    ) async throws -> Locale {
        guard SpeechTranscriber.isAvailable else {
            throw Failure.unavailable
        }
        try Task.checkCancellation()

        var lastUnsupported = candidateLocales.first ?? "en-US"
        for identifier in candidateLocales {
            try Task.checkCancellation()
            guard let supported = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale(identifier: identifier)
            ) else {
                lastUnsupported = identifier
                continue
            }

            let transcriber = makeTranscriber(for: supported)
            switch await AssetInventory.status(forModules: [transcriber]) {
            case .installed:
                return supported
            case .supported, .downloading:
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    onAssetDownloadStarted?()
                    try await request.downloadAndInstall()
                }
                try Task.checkCancellation()
                return supported
            case .unsupported:
                lastUnsupported = identifier
                continue
            @unknown default:
                throw Failure.unknownAssetStatus
            }
        }
        throw Failure.unsupportedLocale(lastUnsupported)
    }

    /// Transcribes a finished audio clip in one fast on-device Neural Engine pass using
    /// `SpeechAnalyzer` + `SpeechTranscriber`, then immediately tears down the analyzer.
    @available(iOS 26.0, *)
    static func transcribe(fileURL: URL, locale: Locale) async throws -> String {
        guard SpeechTranscriber.isAvailable else {
            throw Failure.unavailable
        }
        guard fileURL.isFileURL else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        try Task.checkCancellation()

        let transcriber = makeTranscriber(for: locale)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task<[String], Error> {
            var texts: [String] = []
            for try await result in transcriber.results where result.isFinal {
                let text = String(result.text.characters)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    texts.append(text)
                }
            }
            return texts
        }

        return try await withTaskCancellationHandler {
            do {
                let audioFile = try AVAudioFile(forReading: fileURL)
                let lastSampleTime = try await analyzer.analyzeSequence(from: audioFile)
                try Task.checkCancellation()
                if let lastSampleTime {
                    try await analyzer.finalizeAndFinish(through: lastSampleTime)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                let segments = try await collector.value
                return segments.joined(separator: " ")
            } catch {
                collector.cancel()
                await analyzer.cancelAndFinishNow()
                _ = try? await collector.value
                throw error
            }
        } onCancel: {
            collector.cancel()
            Task {
                await analyzer.cancelAndFinishNow()
            }
        }
    }
    #endif
}

/// One-time cleanup removing orphaned CoreML WhisperKit weights (`Application Support/RevueWhisper`)
/// and obsolete UserDefaults keys left behind by earlier builds.
enum LegacyWhisperStorageCleanup {
    private static let doneKey = "revue.migratedOffLocalWhisperV1"

    static func purgeIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)

        defaults.removeObject(forKey: "revue.localWhisperModel")
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("revue.whisper.") {
            defaults.removeObject(forKey: key)
        }

        Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                return
            }
            let legacyDir = appSupport.appendingPathComponent("RevueWhisper", isDirectory: true)
            if fm.fileExists(atPath: legacyDir.path) {
                try? fm.removeItem(at: legacyDir)
            }
        }
    }
}
