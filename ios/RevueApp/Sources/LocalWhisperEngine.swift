import Combine
import CoreML
import Foundation
import RevueCore
import SwiftUI
import UIKit
@preconcurrency import WhisperKit

/// Result of an on-device WhisperKit transcription.
struct LocalWhisperResult: Sendable {
    let text: String
    let model: LocalWhisperModel
    let durationMs: Int64
}

/// Lifecycle state published to Settings, Inbox, and dictation composers.
enum LocalWhisperPhase: Equatable, Sendable {
    case idle
    case downloading(model: LocalWhisperModel, progress: Double)
    case specializing(model: LocalWhisperModel)
    case loading(model: LocalWhisperModel)
    case ready(model: LocalWhisperModel)
    case failed(model: LocalWhisperModel, message: String)

    var isBusy: Bool {
        switch self {
        case .downloading, .specializing, .loading:
            return true
        case .idle, .ready, .failed:
            return false
        }
    }

    var activeModel: LocalWhisperModel? {
        switch self {
        case .idle:
            return nil
        case let .downloading(model, _),
             let .specializing(model),
             let .loading(model),
             let .ready(model),
             let .failed(model, _):
            return model
        }
    }
}

private enum LocalWhisperWorkerStage: Sendable {
    case downloading(Double)
    case specializing
    case loading
    case ready
}

enum LocalWhisperError: LocalizedError, Sendable {
    case modelNotDownloaded(LocalWhisperModel)
    case modelSpecializing(LocalWhisperModel)
    case modelStillLoading(LocalWhisperModel)
    case modelLoadTimedOut(LocalWhisperModel)
    case transcriptionTimedOut(LocalWhisperModel)
    case engineBusy
    case storageUnavailable
    case emptyAudioFile

    var errorDescription: String? {
        switch self {
        case let .modelNotDownloaded(model):
            return "\(model.shortName) is not downloaded yet."
        case let .modelSpecializing(model):
            return "\(model.shortName) is optimizing for Neural Engine."
        case let .modelStillLoading(model):
            return "\(model.shortName) is still loading into iPad memory."
        case let .modelLoadTimedOut(model):
            return "Timed out loading \(model.shortName) on iPad."
        case let .transcriptionTimedOut(model):
            return "On-device \(model.shortName) timed out."
        case .engineBusy:
            return "On-device Whisper is still finishing a previous request."
        case .storageUnavailable:
            return "Could not access Application Support storage for Whisper models."
        case .emptyAudioFile:
            return "Recorded audio clip was empty."
        }
    }
}

private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastReported: Double = -1.0

    func shouldReport(_ value: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if lastReported < 0 || value <= 0 || value >= 1.0 || abs(value - lastReported) >= 0.01 {
            lastReported = value
            return true
        }
        return false
    }
}

private final class LocalWhisperContinuationOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(throwing: error)
    }
}

private final class CancellableTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var task: Task<Void, Never>?

    func set(_ task: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = cancelled
        if !shouldCancel {
            self.task = task
        }
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = task
        task = nil
        lock.unlock()
        active?.cancel()
    }
}

private final class CancellableOnceBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var once: LocalWhisperContinuationOnce<T>?

    func set(_ once: LocalWhisperContinuationOnce<T>) {
        lock.lock()
        let shouldCancel = cancelled
        if !shouldCancel {
            self.once = once
        }
        lock.unlock()
        if shouldCancel {
            once.resume(throwing: CancellationError())
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = once
        once = nil
        lock.unlock()
        active?.resume(throwing: CancellationError())
    }
}

/// Races `operation` against a wall-clock timeout and immediate parent cancellation.
/// Unlike `withThrowingTaskGroup`, resumes promptly on timeout or user cancellation even if
/// `operation` is blocked inside non-cancellable CoreML / C++ code.
private func runWithNonBlockingTimeout<T: Sendable>(
    seconds timeoutSeconds: TimeInterval,
    timeoutError: @escaping @Sendable () -> Error,
    cancelWorkOnTimeout: Bool = true,
    cancelWorkOnParentCancel: Bool = true,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let workTask = Task<T, Error> {
        try await operation()
    }
    let timeoutNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000.0)
    let timerBox = CancellableTaskBox()
    let onceBox = CancellableOnceBox<T>()

    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let once = LocalWhisperContinuationOnce(continuation)
            onceBox.set(once)

            let timerTask = Task {
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled else { return }
                if cancelWorkOnTimeout {
                    workTask.cancel()
                }
                once.resume(throwing: timeoutError())
            }
            timerBox.set(timerTask)

            Task {
                do {
                    let value = try await workTask.value
                    timerTask.cancel()
                    once.resume(returning: value)
                } catch {
                    timerTask.cancel()
                    once.resume(throwing: error)
                }
            }

            if Task.isCancelled {
                timerTask.cancel()
                if cancelWorkOnParentCancel {
                    workTask.cancel()
                }
                once.resume(throwing: CancellationError())
            }
        }
    } onCancel: {
        timerBox.cancel()
        if cancelWorkOnParentCancel {
            workTask.cancel()
        }
        onceBox.cancel()
    }
}

/// Wraps WhisperKit's `SegmentSeeker` to enforce strictly monotonic forward `seek` progress
/// in `TranscribeTask.run`, making zero-advance infinite seek loops impossible even if the
/// model emits unexpected timestamp tokens.
private final class MonotonicSegmentSeeker: SegmentSeeking {
    private let inner = SegmentSeeker()

    func findSeekPointAndSegments(
        decodingResult: DecodingResult,
        options: DecodingOptions,
        allSegmentsCount: Int,
        currentSeek seek: Int,
        segmentSize: Int,
        sampleRate: Int,
        timeToken: Int,
        specialToken: Int,
        tokenizer: WhisperTokenizer
    ) -> (Int, [TranscriptionSegment]?) {
        let (rawNextSeek, segments) = inner.findSeekPointAndSegments(
            decodingResult: decodingResult,
            options: options,
            allSegmentsCount: allSegmentsCount,
            currentSeek: seek,
            segmentSize: segmentSize,
            sampleRate: sampleRate,
            timeToken: timeToken,
            specialToken: specialToken,
            tokenizer: tokenizer
        )
        let minAdvance = max(1, segmentSize)
        let safeNextSeek = rawNextSeek > seek ? rawNextSeek : (seek + minAdvance)
        return (safeNextSeek, segments)
    }

    func addWordTimestamps(
        segments: [TranscriptionSegment],
        alignmentWeights: MLMultiArray,
        tokenizer: WhisperTokenizer,
        seek: Int,
        segmentSize: Int,
        prependPunctuations: String,
        appendPunctuations: String,
        lastSpeechTimestamp: Float,
        options: DecodingOptions,
        timings: TranscriptionTimings
    ) throws -> [TranscriptionSegment]? {
        try inner.addWordTimestamps(
            segments: segments,
            alignmentWeights: alignmentWeights,
            tokenizer: tokenizer,
            seek: seek,
            segmentSize: segmentSize,
            prependPunctuations: prependPunctuations,
            appendPunctuations: appendPunctuations,
            lastSpeechTimestamp: lastSpeechTimestamp,
            options: options,
            timings: timings
        )
    }
}

/// Synchronous filesystem helpers shared by `LocalWhisperWorker` and `LocalWhisperEngine.init()`
/// so downloaded-model state is immediately accurate on launch with zero UI flicker.
private enum LocalWhisperModelStorage {
    static let readyMarkerFilename = ".revue-ready-v1"
    static let requiredCoreMLBundles = [
        "MelSpectrogram.mlmodelc",
        "AudioEncoder.mlmodelc",
        "TextDecoder.mlmodelc",
    ]
    static let prewarmDefaultsPrefix = "revue.whisper.prewarmedOS."
    static let relativeFolderDefaultsPrefix = "revue.whisper.relativeFolder."

    static func storageBaseURL() throws -> URL {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw LocalWhisperError.storageUnavailable
        }
        var dir = appSupport.appendingPathComponent("RevueWhisper", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // Keep ~632 MB weights out of iCloud backups while preserving them across app launches/updates.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    static func resolvedModelFolder(for model: LocalWhisperModel) -> URL? {
        guard let base = try? storageBaseURL() else { return nil }
        let defaultsKey = relativeFolderDefaultsPrefix + model.rawValue
        if let rel = UserDefaults.standard.string(forKey: defaultsKey), !rel.isEmpty {
            let candidate = base.appendingPathComponent(rel, isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return base
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(LocalWhisperModel.huggingFaceRepo, isDirectory: true)
            .appendingPathComponent(model.rawValue, isDirectory: true)
    }

    static func isModelReadyOnDisk(_ model: LocalWhisperModel) -> Bool {
        guard let folder = resolvedModelFolder(for: model) else { return false }
        let fm = FileManager.default
        let marker = folder.appendingPathComponent(readyMarkerFilename)
        guard fm.fileExists(atPath: marker.path) else { return false }
        for bundle in requiredCoreMLBundles {
            if !fm.fileExists(atPath: folder.appendingPathComponent(bundle).path) {
                return false
            }
        }
        return true
    }

    static func prewarmSignature() -> String {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let buildVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
        return "\(osVersion)|\(buildVersion)"
    }

    static func needsPrewarm(for model: LocalWhisperModel) -> Bool {
        let key = prewarmDefaultsPrefix + model.rawValue
        return UserDefaults.standard.string(forKey: key) != prewarmSignature()
    }

    static func markPrewarmed(for model: LocalWhisperModel) {
        let key = prewarmDefaultsPrefix + model.rawValue
        UserDefaults.standard.set(prewarmSignature(), forKey: key)
    }

    static func downloadedModelSet() -> Set<LocalWhisperModel> {
        var result = Set<LocalWhisperModel>()
        for model in LocalWhisperModel.allCases where isModelReadyOnDisk(model) {
            result.insert(model)
        }
        return result
    }
}

/// Non-isolated Sendable wrapper around the non-Sendable `WhisperKit` class.
/// All lifecycle mutations and transcription calls are serialized by `LocalWhisperWorker`,
/// while keeping `WhisperKit` / `WhisperKitConfig` off actor boundaries under Swift 6 strict concurrency.
private final class WhisperPipeBox: @unchecked Sendable {
    private let pipe: WhisperKit

    private init(_ pipe: WhisperKit) {
        self.pipe = pipe
    }

    static func load(
        model: LocalWhisperModel,
        storageBase: URL,
        modelFolder: URL,
        prewarm: Bool
    ) async throws -> WhisperPipeBox {
        let config = WhisperKitConfig(
            model: model.rawValue,
            downloadBase: storageBase,
            modelRepo: LocalWhisperModel.huggingFaceRepo,
            modelFolder: modelFolder.path,
            tokenizerFolder: storageBase,
            computeOptions: ModelComputeOptions(),
            segmentSeeker: MonotonicSegmentSeeker(),
            verbose: false,
            logLevel: .error,
            prewarm: prewarm,
            load: true,
            download: false
        )
        let initialized = try await WhisperKit(config)
        if Task.isCancelled {
            await initialized.unloadModels()
            throw CancellationError()
        }
        return WhisperPipeBox(initialized)
    }

    func unload() async {
        await pipe.unloadModels()
    }

    func encodePromptTokens(from promptText: String, maxTokens: Int = WhisperTranscriptHelper.maxOnDevicePromptTokens) -> [Int]? {
        guard !promptText.isEmpty, maxTokens > 0, let tokenizer = pipe.tokenizer else { return nil }
        // Leading space matches Whisper's BPE tokenization convention for continuation prompts.
        let encoded = tokenizer
            .encode(text: " " + promptText)
            .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        guard !encoded.isEmpty else { return nil }
        return encoded.count > maxTokens ? Array(encoded.prefix(maxTokens)) : encoded
    }

    func transcribe(
        audioPath: String,
        options: DecodingOptions
    ) async throws -> String {
        // WhisperKit checks `Task.checkCancellation()` before mel, encoder, and every decoder step,
        // so passing `callback: nil` avoids spawning hundreds of per-token detached tasks.
        let results: [TranscriptionResult] = try await self.pipe.transcribe(
            audioPath: audioPath,
            decodeOptions: options,
            callback: nil
        )
        return results.map(\.text).joined(separator: " ")
    }
}

/// Actor isolating model lifecycle and filesystem operations off the main thread under Swift 6.
private actor LocalWhisperWorker {
    private var pipeBox: WhisperPipeBox?
    private var loadedModel: LocalWhisperModel?
    private var activeTranscriptions: Int = 0

    func storageBaseURL() throws -> URL {
        try LocalWhisperModelStorage.storageBaseURL()
    }

    func resolvedModelFolder(for model: LocalWhisperModel) -> URL? {
        LocalWhisperModelStorage.resolvedModelFolder(for: model)
    }

    func isModelDownloaded(_ model: LocalWhisperModel) -> Bool {
        LocalWhisperModelStorage.isModelReadyOnDisk(model)
    }

    func inventorySnapshot() -> (downloaded: Set<LocalWhisperModel>, sizes: [LocalWhisperModel: Int64]) {
        var downloaded = Set<LocalWhisperModel>()
        var sizes: [LocalWhisperModel: Int64] = [:]
        for model in LocalWhisperModel.allCases {
            if isModelDownloaded(model), let folder = resolvedModelFolder(for: model) {
                downloaded.insert(model)
                sizes[model] = Self.directorySizeBytes(at: folder)
            }
        }
        return (downloaded, sizes)
    }

    func isLoaded(_ model: LocalWhisperModel) -> Bool {
        pipeBox != nil && loadedModel == model
    }

    func ensureLoaded(
        model: LocalWhisperModel,
        allowDownload: Bool,
        onStage: @escaping @Sendable (LocalWhisperWorkerStage) -> Void
    ) async throws {
        if pipeBox != nil && loadedModel == model {
            onStage(.ready)
            return
        }

        if let existing = pipeBox {
            pipeBox = nil
            loadedModel = nil
            await existing.unload()
        }

        let storageBase = try storageBaseURL()
        let modelFolder: URL

        if isModelDownloaded(model), let existingFolder = resolvedModelFolder(for: model) {
            modelFolder = existingFolder
        } else {
            guard allowDownload else {
                throw LocalWhisperError.modelNotDownloaded(model)
            }
            onStage(.downloading(0.0))
            let throttle = ProgressThrottle()
            let downloadedFolder = try await WhisperKit.download(
                variant: model.rawValue,
                downloadBase: storageBase,
                useBackgroundSession: false,
                from: LocalWhisperModel.huggingFaceRepo
            ) { progress in
                let raw = progress.fractionCompleted
                let clamped = raw.isFinite ? min(1.0, max(0.0, raw)) : 0.0
                if throttle.shouldReport(clamped) {
                    onStage(.downloading(clamped))
                }
            }
            try Task.checkCancellation()
            saveRelativeFolderPath(downloadedFolder, relativeTo: storageBase, for: model)
            modelFolder = downloadedFolder
        }

        let needsPrewarm = LocalWhisperModelStorage.needsPrewarm(for: model)
        onStage(needsPrewarm ? .specializing : .loading)

        let loadedBox = try await WhisperPipeBox.load(
            model: model,
            storageBase: storageBase,
            modelFolder: modelFolder,
            prewarm: needsPrewarm
        )
        try Task.checkCancellation()

        // Mark download + tokenizer + CoreML specialization complete only after full load succeeds.
        let markerURL = modelFolder.appendingPathComponent(LocalWhisperModelStorage.readyMarkerFilename)
        try Data("ok\n".utf8).write(to: markerURL, options: .atomic)
        LocalWhisperModelStorage.markPrewarmed(for: model)

        self.pipeBox = loadedBox
        self.loadedModel = model
        onStage(.ready)
    }

    func transcribe(
        audioURL: URL,
        model: LocalWhisperModel,
        hints: [String],
        onStage: @escaping @Sendable (LocalWhisperWorkerStage) -> Void
    ) async throws -> LocalWhisperResult {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw LocalWhisperError.emptyAudioFile
        }

        if pipeBox == nil || loadedModel != model {
            try await ensureLoaded(model: model, allowDownload: false, onStage: onStage)
        }
        guard let activeBox = pipeBox else {
            throw LocalWhisperError.modelNotDownloaded(model)
        }

        let promptText = WhisperTranscriptHelper.buildOnDevicePrompt(hints: hints)
        let promptTokens = activeBox.encodePromptTokens(
            from: promptText,
            maxTokens: WhisperTranscriptHelper.maxOnDevicePromptTokens
        )

        // Workarounds for upstream WhisperKit v1.1.1 bugs on iPadOS 18+ / Large v3 Turbo:
        // - `withoutTimestamps: true`: bypasses `TimestampRulesFilter.sampleBegin` prefix(3) bug
        //   (#569) where multilingual + promptTokens disables timestamp guards and can infinite-loop
        //   `seek` in `TranscribeTask.run` (we only consume plain text).
        // - `firstTokenLogProbThreshold: nil`: avoids spurious empty-output aborts when promptTokens
        //   shift the first token distribution on turbo models (#438 / #372).
        // - `temperatureFallbackCount: 0`: stays on greedy argmax and avoids v1.1.1's broken
        //   MLTensor cumulative-sum argsort tie bug at temperature > 0 (#575).
        // - `windowClipTime: 0.0`: prevents clips <= 1.0s from executing zero decode windows (#538).
        // - `sampleLength: 224` + `concurrentWorkerCount: 1`: caps worst-case decode steps and
        //   avoids competing CoreML ANE predictions on iPad.
        let options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: model.languageCode,
            temperature: 0.0,
            temperatureIncrementOnFallback: 0.2,
            temperatureFallbackCount: 0,
            sampleLength: 224,
            usePrefillPrompt: true,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            windowClipTime: 0.0,
            promptTokens: promptTokens,
            firstTokenLogProbThreshold: nil,
            concurrentWorkerCount: 1,
            chunkingStrategy: .vad
        )

        let started = CFAbsoluteTimeGetCurrent()
        activeTranscriptions += 1
        defer { activeTranscriptions = max(0, activeTranscriptions - 1) }

        let joined = try await activeBox.transcribe(
            audioPath: audioURL.path,
            options: options
        )
        try Task.checkCancellation()

        let elapsedMs = max(1, Int64(((CFAbsoluteTimeGetCurrent() - started) * 1000.0).rounded()))
        let cleaned = WhisperTranscriptHelper.cleanTranscript(joined)
        return LocalWhisperResult(text: cleaned, model: model, durationMs: elapsedMs)
    }

    func unload() async {
        let existing = pipeBox
        pipeBox = nil
        loadedModel = nil
        if let existing {
            await existing.unload()
        }
    }

    /// Unloads cached CoreML weights only if no transcription is currently executing.
    func unloadIfIdle() async -> Bool {
        guard activeTranscriptions == 0 else { return false }
        await unload()
        return true
    }

    func deleteDownloadedModel(_ model: LocalWhisperModel) async throws {
        if loadedModel == model {
            await unload()
        }
        let fm = FileManager.default
        if let folder = resolvedModelFolder(for: model),
           fm.fileExists(atPath: folder.path) {
            try fm.removeItem(at: folder)
        }
        // Also remove any cached HuggingFace metadata / `.incomplete` partial files for this variant.
        if let base = try? storageBaseURL() {
            let cacheVariantDir = base
                .appendingPathComponent("models", isDirectory: true)
                .appendingPathComponent(LocalWhisperModel.huggingFaceRepo, isDirectory: true)
                .appendingPathComponent(".cache", isDirectory: true)
                .appendingPathComponent("huggingface", isDirectory: true)
                .appendingPathComponent("download", isDirectory: true)
                .appendingPathComponent(model.rawValue, isDirectory: true)
            if fm.fileExists(atPath: cacheVariantDir.path) {
                try? fm.removeItem(at: cacheVariantDir)
            }
        }
        UserDefaults.standard.removeObject(forKey: LocalWhisperModelStorage.prewarmDefaultsPrefix + model.rawValue)
        UserDefaults.standard.removeObject(forKey: LocalWhisperModelStorage.relativeFolderDefaultsPrefix + model.rawValue)
    }

    private func saveRelativeFolderPath(_ folder: URL, relativeTo base: URL, for model: LocalWhisperModel) {
        let basePath = base.standardizedFileURL.path
        let folderPath = folder.standardizedFileURL.path
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard folderPath.hasPrefix(prefix) else { return }
        let relative = String(folderPath.dropFirst(prefix.count))
        if !relative.isEmpty {
            UserDefaults.standard.set(relative, forKey: LocalWhisperModelStorage.relativeFolderDefaultsPrefix + model.rawValue)
        }
    }

    private static func directorySizeBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }
}

/// Process-wide singleton managing one-time CoreML Whisper model download, warm ANE caching,
/// memory-warning eviction, and on-device transcription across all dictation sheets.
@MainActor
final class LocalWhisperEngine: ObservableObject {
    static let shared = LocalWhisperEngine()

    @Published private(set) var phase: LocalWhisperPhase = .idle
    @Published private(set) var downloadedModels: Set<LocalWhisperModel> = []
    @Published private(set) var modelDiskSizes: [LocalWhisperModel: Int64] = [:]

    private static let idleEvictionDelayNs: UInt64 = 360_000_000_000 // 6 minutes idle eviction (> 5m max recording)

    private let worker = LocalWhisperWorker()
    private var prepareTask: Task<Void, Error>?
    private var prepareTaskModel: LocalWhisperModel?
    private var prepareTaskAllowsDownload = false
    private var drainingPrepareTask: Task<Void, Error>?
    private var idleUnloadTask: Task<Void, Never>?
    private var prepareGeneration: Int = 0
    private var usageEpoch: Int = 0
    private var inFlightWorkerTranscriptions: Int = 0
    private var hasAutoTriggeredDownloadThisSession = false
    private var memoryWarningToken: NSObjectProtocol?
    private var didEnterBackgroundToken: NSObjectProtocol?

    private init() {
        downloadedModels = LocalWhisperModelStorage.downloadedModelSet()
        memoryWarningToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                LocalWhisperEngine.shared.evictIfIdle()
            }
        }
        didEnterBackgroundToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                LocalWhisperEngine.shared.evictIfIdle()
            }
        }
    }

    func isDownloaded(_ model: LocalWhisperModel) -> Bool {
        downloadedModels.contains(model)
    }

    func isReady(_ model: LocalWhisperModel) -> Bool {
        phase == .ready(model: model)
    }

    func formattedDiskSize(for model: LocalWhisperModel) -> String? {
        guard let bytes = modelDiskSizes[model], bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func refreshInventory() async {
        let snapshot = await worker.inventorySnapshot()
        downloadedModels = snapshot.downloaded
        modelDiskSizes = snapshot.sizes
    }

    /// Warms up the user's selected on-device Whisper model on demand (when dictation begins)
    /// if it is already downloaded on disk (zero network requests). Skips background warmup
    /// under critical thermal pressure to avoid compounding heat.
    func warmUpIfDownloaded() {
        let prefs = ReaderPreferencesStore.load()
        guard prefs.dictationBackendMode == .onDeviceWhisper else {
            return
        }
        guard ProcessInfo.processInfo.thermalState != .critical else {
            return
        }
        usageEpoch += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        let target = prefs.localWhisperModel
        Task {
            let onDisk: Bool
            if downloadedModels.contains(target) {
                onDisk = true
            } else {
                onDisk = await worker.isModelDownloaded(target)
            }
            guard onDisk else { return }
            if !downloadedModels.contains(target) {
                downloadedModels.insert(target)
            }
            if case .ready(let loaded) = phase, loaded == target {
                scheduleIdleEviction()
                return
            }
            if phase.isBusy {
                return
            }
            _ = try? await ensurePrepared(model: target, allowDownload: false)
        }
    }

    /// Starts the one-time Hugging Face download + CoreML specialization + load for `model`.
    func startDownloadAndLoad(model: LocalWhisperModel) {
        if case .ready(let loaded) = phase, loaded == model {
            return
        }
        if prepareTask != nil, prepareTaskModel == model, (prepareTaskAllowsDownload || downloadedModels.contains(model)) {
            return
        }
        let task = beginPrepareTask(model: model, allowDownload: true)
        Task {
            _ = try? await task.value
        }
    }

    /// Triggers the one-time background download at most once per app session when the user
    /// first tries to dictate before the model has been downloaded.
    func triggerOneTimeAutoDownloadIfNeeded(model: LocalWhisperModel) {
        guard !hasAutoTriggeredDownloadThisSession else { return }
        guard !downloadedModels.contains(model) else { return }
        if prepareTask != nil { return }
        hasAutoTriggeredDownloadThisSession = true
        startDownloadAndLoad(model: model)
    }

    func cancelActivePreparation() {
        prepareGeneration += 1
        if let active = prepareTask {
            active.cancel()
            drainingPrepareTask = active
        }
        prepareTask = nil
        prepareTaskModel = nil
        prepareTaskAllowsDownload = false
        if phase.isBusy {
            phase = .idle
        }
    }

    func unloadModel() {
        usageEpoch += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        cancelActivePreparation()
        let generation = prepareGeneration
        let toDrain = drainingPrepareTask
        drainingPrepareTask = nil
        Task {
            if let toDrain {
                _ = try? await toDrain.value
            }
            guard self.prepareGeneration == generation else { return }
            await worker.unload()
            if self.prepareGeneration == generation, case .ready = phase {
                phase = .idle
            }
        }
    }

    func deleteDownloadedModel(_ model: LocalWhisperModel) async {
        if prepareTaskModel == model {
            cancelActivePreparation()
        }
        let toDrain = drainingPrepareTask
        drainingPrepareTask = nil
        if let toDrain {
            _ = try? await toDrain.value
        }
        do {
            try await worker.deleteDownloadedModel(model)
            if phase.activeModel == model {
                phase = .idle
            }
            await refreshInventory()
        } catch {
            phase = .failed(model: model, message: error.localizedDescription)
        }
    }

    /// Transcribes `audioURL` locally if `model` is already warm or finishes loading quickly.
    /// Returns `nil` immediately if the model is not yet downloaded, or throws a typed
    /// `LocalWhisperError` (e.g. `.modelSpecializing`, `.modelStillLoading`, `.transcriptionTimedOut`)
    /// so the caller can fall back seamlessly to server Whisper without ever hanging.
    func transcribeIfAvailableLocally(
        audioURL: URL,
        audioDurationSec: TimeInterval,
        model: LocalWhisperModel,
        hints: [String],
        onStatus: (@MainActor (String) -> Void)? = nil
    ) async throws -> LocalWhisperResult? {
        usageEpoch += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        let onDisk: Bool
        if downloadedModels.contains(model) {
            onDisk = true
        } else {
            onDisk = await worker.isModelDownloaded(model)
        }
        if onDisk && !downloadedModels.contains(model) {
            downloadedModels.insert(model)
        }
        guard onDisk else {
            return nil
        }

        guard inFlightWorkerTranscriptions == 0 else {
            throw LocalWhisperError.engineBusy
        }

        if phase != .ready(model: model) {
            // Never block dictation behind a one-time Neural Engine specialization pass: kick it
            // off in the background and let this clip transcribe via server Whisper immediately.
            if case .specializing(let active) = phase, active == model {
                throw LocalWhisperError.modelSpecializing(model)
            }
            if LocalWhisperModelStorage.needsPrewarm(for: model) {
                _ = ensurePrepareTask(model: model, allowDownload: false)
                throw LocalWhisperError.modelSpecializing(model)
            }

            onStatus?("Loading \(model.shortName) on iPad...")
            let prepTask = ensurePrepareTask(model: model, allowDownload: false)
            // Keep the background warmup running if the caller times out or cancels so the next
            // dictation starts warm, while immediately unblocking this clip for server fallback.
            try await runWithNonBlockingTimeout(
                seconds: WhisperTranscriptHelper.localModelReadyWaitSeconds,
                timeoutError: { LocalWhisperError.modelStillLoading(model) },
                cancelWorkOnTimeout: false,
                cancelWorkOnParentCancel: false
            ) {
                try await prepTask.value
            }
        }

        try Task.checkCancellation()
        guard inFlightWorkerTranscriptions == 0 else {
            throw LocalWhisperError.engineBusy
        }

        inFlightWorkerTranscriptions += 1
        let generation = prepareGeneration
        let timeoutSec = WhisperTranscriptHelper.localTranscriptionTimeoutSeconds(audioDurationSec: audioDurationSec)
        onStatus?("Transcribing on iPad (\(model.shortName))...")

        return try await runWithNonBlockingTimeout(
            seconds: timeoutSec,
            timeoutError: { LocalWhisperError.transcriptionTimedOut(model) },
            cancelWorkOnTimeout: true,
            cancelWorkOnParentCancel: true
        ) { [worker] in
            do {
                let result = try await worker.transcribe(
                    audioURL: audioURL,
                    model: model,
                    hints: hints
                ) { stage in
                    Task { @MainActor in
                        LocalWhisperEngine.shared.applyWorkerStage(stage, for: model, generation: generation)
                    }
                }
                await MainActor.run {
                    LocalWhisperEngine.shared.finishInFlightWorkerTranscription()
                }
                return result
            } catch {
                await MainActor.run {
                    LocalWhisperEngine.shared.finishInFlightWorkerTranscription()
                }
                throw error
            }
        }
    }

    /// Short human-readable summary for dictation sheet headers and Settings.
    func statusSummary(for model: LocalWhisperModel) -> String {
        switch phase {
        case let .downloading(active, progress) where active == model:
            let pct = Int((progress * 100.0).rounded())
            return "Downloading \(model.shortName) (\(pct)%)..."
        case let .specializing(active) where active == model:
            return "Optimizing \(model.shortName) for Neural Engine (one-time)..."
        case let .loading(active) where active == model:
            return "Loading \(model.shortName) on iPad..."
        case let .ready(active) where active == model:
            return "Ready on iPad (\(model.shortName))"
        case let .failed(active, message) where active == model:
            return "Download/load failed: \(message)"
        default:
            if downloadedModels.contains(model) {
                if let size = formattedDiskSize(for: model) {
                    return "Downloaded (\(size)) — loads on demand"
                }
                return "Downloaded — loads on demand"
            }
            return "Not downloaded (\(model.approxSizeLabel) one-time download)"
        }
    }

    private func ensurePrepared(model: LocalWhisperModel, allowDownload: Bool) async throws {
        if case .ready(let loaded) = phase, loaded == model {
            return
        }

        let task = ensurePrepareTask(model: model, allowDownload: allowDownload)
        try await task.value
    }

    private func ensurePrepareTask(model: LocalWhisperModel, allowDownload: Bool) -> Task<Void, Error> {
        if let existing = prepareTask,
           prepareTaskModel == model,
           (allowDownload || !prepareTaskAllowsDownload || downloadedModels.contains(model)) {
            return existing
        }
        return beginPrepareTask(model: model, allowDownload: allowDownload)
    }

    /// Synchronously creates and registers a preparation task (updating `phase` immediately on MainActor
    /// with zero run-loop race window for concurrent callers or UI status checks).
    private func beginPrepareTask(model: LocalWhisperModel, allowDownload: Bool) -> Task<Void, Error> {
        usageEpoch += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        if let existing = prepareTask {
            existing.cancel()
            drainingPrepareTask = existing
            prepareTask = nil
            prepareTaskModel = nil
            prepareTaskAllowsDownload = false
        }

        prepareGeneration += 1
        let generation = prepareGeneration
        let previousDraining = drainingPrepareTask
        drainingPrepareTask = nil

        let willDownload = allowDownload && !downloadedModels.contains(model)
        let needsPrewarm = LocalWhisperModelStorage.needsPrewarm(for: model)
        if willDownload {
            phase = .downloading(model: model, progress: 0.0)
        } else if needsPrewarm {
            phase = .specializing(model: model)
        } else {
            phase = .loading(model: model)
        }

        let loadTimeoutSec: TimeInterval? = willDownload
            ? nil
            : (needsPrewarm
                ? WhisperTranscriptHelper.localModelPrewarmHardTimeoutSeconds
                : WhisperTranscriptHelper.localModelLoadHardTimeoutSeconds)

        let task = Task<Void, Error> { [weak self, worker] in
            do {
                if let previousDraining {
                    _ = try? await previousDraining.value
                }
                try Task.checkCancellation()
                if let loadTimeoutSec {
                    try await runWithNonBlockingTimeout(
                        seconds: loadTimeoutSec,
                        timeoutError: { LocalWhisperError.modelLoadTimedOut(model) },
                        cancelWorkOnTimeout: true,
                        cancelWorkOnParentCancel: true
                    ) {
                        try await worker.ensureLoaded(model: model, allowDownload: allowDownload) { stage in
                            Task { @MainActor in
                                LocalWhisperEngine.shared.applyWorkerStage(stage, for: model, generation: generation)
                            }
                        }
                    }
                } else {
                    try await worker.ensureLoaded(model: model, allowDownload: allowDownload) { stage in
                        Task { @MainActor in
                            LocalWhisperEngine.shared.applyWorkerStage(stage, for: model, generation: generation)
                        }
                    }
                }
                self?.finishPrepareTaskSuccess(generation: generation)
                await self?.refreshInventory()
            } catch is CancellationError {
                self?.finishPrepareTaskCancelled(generation: generation)
                throw CancellationError()
            } catch {
                self?.finishPrepareTaskFailed(
                    model: model,
                    message: error.localizedDescription,
                    generation: generation
                )
                throw error
            }
        }

        prepareTask = task
        prepareTaskModel = model
        prepareTaskAllowsDownload = allowDownload
        return task
    }

    private func finishInFlightWorkerTranscription() {
        inFlightWorkerTranscriptions = max(0, inFlightWorkerTranscriptions - 1)
        if inFlightWorkerTranscriptions == 0 {
            scheduleIdleEviction()
        }
    }

    private func finishPrepareTaskSuccess(generation: Int) {
        guard prepareGeneration == generation else { return }
        prepareTask = nil
        prepareTaskModel = nil
        prepareTaskAllowsDownload = false
        if inFlightWorkerTranscriptions == 0 {
            scheduleIdleEviction()
        }
    }

    private func finishPrepareTaskCancelled(generation: Int) {
        guard prepareGeneration == generation else { return }
        prepareTask = nil
        prepareTaskModel = nil
        prepareTaskAllowsDownload = false
        if phase.isBusy {
            phase = .idle
        }
    }

    private func finishPrepareTaskFailed(model: LocalWhisperModel, message: String, generation: Int) {
        guard prepareGeneration == generation else { return }
        prepareTask = nil
        prepareTaskModel = nil
        prepareTaskAllowsDownload = false
        phase = .failed(model: model, message: message)
    }

    private func applyWorkerStage(_ stage: LocalWhisperWorkerStage, for model: LocalWhisperModel, generation: Int) {
        guard generation == prepareGeneration else { return }
        switch stage {
        case let .downloading(progress):
            phase = .downloading(model: model, progress: progress)
        case .specializing:
            phase = .specializing(model: model)
        case .loading:
            phase = .loading(model: model)
        case .ready:
            phase = .ready(model: model)
        }
    }

    private func scheduleIdleEviction() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleEvictionDelayNs)
            guard !Task.isCancelled else { return }
            self?.evictIfIdle()
        }
    }

    private func evictIfIdle() {
        // Never interrupt an active download or transcription; safely evict idle warm weights
        // on memory warnings, app backgrounding, or after sustained dictation inactivity.
        guard inFlightWorkerTranscriptions == 0, !phase.isBusy else { return }
        guard case .ready = phase else { return }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        let generation = prepareGeneration
        let epoch = usageEpoch
        Task {
            let didUnload = await worker.unloadIfIdle()
            if didUnload,
               self.prepareGeneration == generation,
               self.usageEpoch == epoch,
               inFlightWorkerTranscriptions == 0,
               !phase.isBusy,
               case .ready = phase {
                phase = .idle
            }
        }
    }
}

/// Compact inline progress bar rendered inside dictation composers while a one-time on-device
/// Whisper model download or Neural Engine specialization is running in the background.
/// Renders nothing once idle or ready.
struct WhisperDownloadProgressStrip: View {
    var horizontalPadding: CGFloat = 0
    @ObservedObject private var engine = LocalWhisperEngine.shared

    var body: some View {
        switch engine.phase {
        case let .downloading(model, progress):
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Downloading \(model.shortName) for iPad (\(Int((progress * 100).rounded()))%)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") {
                        engine.cancelActivePreparation()
                    }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(.orange)
                }
                ProgressView(value: progress)
                    .tint(.cyan)
            }
            .padding(.top, 2)
            .padding(.horizontal, horizontalPadding)
        case let .specializing(model):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.cyan)
                Text("Optimizing \(model.shortName) for Neural Engine (one-time)...")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 2)
            .padding(.horizontal, horizontalPadding)
        case let .loading(model):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.cyan)
                Text("Loading \(model.shortName) into iPad memory...")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 2)
            .padding(.horizontal, horizontalPadding)
        default:
            EmptyView()
        }
    }
}
