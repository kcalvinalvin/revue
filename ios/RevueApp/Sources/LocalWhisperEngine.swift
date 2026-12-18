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
    case idle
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
    case previousCrashGuard(LocalWhisperModel, operation: LocalWhisperCoreMLOperation)
    case memoryPressureCooldown(LocalWhisperModel)
    case appBackgrounded(LocalWhisperModel)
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
        case let .previousCrashGuard(model, operation):
            return "On-device \(model.shortName) crashed previously during \(operation.displayLabel)."
        case let .memoryPressureCooldown(model):
            return "Skipping on-device \(model.shortName) after a recent iPad memory warning."
        case let .appBackgrounded(model):
            return "Paused on-device \(model.shortName) while app is in background."
        case .engineBusy:
            return "On-device Whisper is still finishing a previous request."
        case .storageUnavailable:
            return "Could not access Application Support storage for Whisper models."
        case .emptyAudioFile:
            return "Recorded audio clip was empty."
        }
    }
}

private final class InFlightCoreMLTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var isBackgrounded = false
    private var isTerminating = false
    private var activeOps: [LocalWhisperModel: LocalWhisperCoreMLOperation] = [:]

    func begin(
        _ operation: LocalWhisperCoreMLOperation,
        for model: LocalWhisperModel,
        osSignature: String,
        keyPrefix: String
    ) {
        let shouldFlush: Bool
        lock.lock()
        if isTerminating {
            shouldFlush = false
        } else {
            activeOps[model] = operation
            if !isBackgrounded {
                let breadcrumb = LocalWhisperLifecyclePolicy.encodeInFlightBreadcrumb(
                    osSignature: osSignature,
                    operation: operation
                )
                UserDefaults.standard.set(breadcrumb, forKey: keyPrefix + model.rawValue)
                shouldFlush = true
            } else {
                shouldFlush = false
            }
        }
        lock.unlock()
        // Flush outside the lock (always on a background CoreML thread, never blocking MainActor).
        if shouldFlush {
            UserDefaults.standard.synchronize()
        }
    }

    func end(for model: LocalWhisperModel, keyPrefix: String) {
        lock.lock()
        activeOps.removeValue(forKey: model)
        UserDefaults.standard.removeObject(forKey: keyPrefix + model.rawValue)
        lock.unlock()
    }

    func setBackgrounded(_ backgrounded: Bool, osSignature: String, keyPrefix: String) {
        lock.lock()
        isBackgrounded = backgrounded
        if backgrounded || isTerminating {
            for model in LocalWhisperModel.allCases {
                UserDefaults.standard.removeObject(forKey: keyPrefix + model.rawValue)
            }
        } else {
            for (model, operation) in activeOps {
                let breadcrumb = LocalWhisperLifecyclePolicy.encodeInFlightBreadcrumb(
                    osSignature: osSignature,
                    operation: operation
                )
                UserDefaults.standard.set(breadcrumb, forKey: keyPrefix + model.rawValue)
            }
        }
        lock.unlock()
    }

    func markTerminatingAndClearAll(keyPrefix: String) {
        lock.lock()
        isTerminating = true
        activeOps.removeAll()
        for model in LocalWhisperModel.allCases {
            UserDefaults.standard.removeObject(forKey: keyPrefix + model.rawValue)
        }
        lock.unlock()
    }
}

private final class CoreMLResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?

    func set(_ value: Result<T, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() throws -> T {
        lock.lock()
        let captured = result
        lock.unlock()
        guard let captured else {
            throw CancellationError()
        }
        return try captured.get()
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
    static let inFlightOpDefaultsPrefix = "revue.whisper.inFlightCoreMLOp."
    static let crashRecordDefaultsPrefix = "revue.whisper.crashRecord."
    private static let inFlightTracker = InFlightCoreMLTracker()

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

    static func hasRequiredCoreMLBundles(in folder: URL) -> Bool {
        let fm = FileManager.default
        for bundle in requiredCoreMLBundles {
            if !fm.fileExists(atPath: folder.appendingPathComponent(bundle).path) {
                return false
            }
        }
        return true
    }

    static func isModelReadyOnDisk(_ model: LocalWhisperModel) -> Bool {
        guard let folder = resolvedModelFolder(for: model) else { return false }
        let marker = folder.appendingPathComponent(readyMarkerFilename)
        guard FileManager.default.fileExists(atPath: marker.path) else { return false }
        return hasRequiredCoreMLBundles(in: folder)
    }

    static func prewarmSignature() -> String {
        LocalWhisperLifecyclePolicy.prewarmSignature(
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
    }

    static func needsPrewarm(for model: LocalWhisperModel) -> Bool {
        let key = prewarmDefaultsPrefix + model.rawValue
        return LocalWhisperLifecyclePolicy.needsPrewarm(
            storedSignature: UserDefaults.standard.string(forKey: key),
            currentOSSignature: prewarmSignature()
        )
    }

    static func markPrewarmed(for model: LocalWhisperModel) {
        let key = prewarmDefaultsPrefix + model.rawValue
        UserDefaults.standard.set(prewarmSignature(), forKey: key)
    }

    static func beginInFlightCoreMLOperation(
        _ operation: LocalWhisperCoreMLOperation,
        for model: LocalWhisperModel
    ) {
        inFlightTracker.begin(
            operation,
            for: model,
            osSignature: prewarmSignature(),
            keyPrefix: inFlightOpDefaultsPrefix
        )
    }

    static func endInFlightCoreMLOperation(for model: LocalWhisperModel) {
        inFlightTracker.end(for: model, keyPrefix: inFlightOpDefaultsPrefix)
    }

    /// Suppresses persisted in-flight breadcrumbs while backgrounded so normal iOS background
    /// suspension/eviction is never misreported as a crash, and restores them if a CoreML call
    /// is still executing when the user returns to the foreground.
    static func setAppBackgrounded(_ backgrounded: Bool) {
        inFlightTracker.setBackgrounded(
            backgrounded,
            osSignature: prewarmSignature(),
            keyPrefix: inFlightOpDefaultsPrefix
        )
    }

    /// Clears persisted in-flight breadcrumbs on clean app termination (e.g. App Switcher swipe-up).
    static func clearAllInFlightBreadcrumbsForCleanTermination() {
        inFlightTracker.markTerminatingAndClearAll(keyPrefix: inFlightOpDefaultsPrefix)
    }

    static func loadCrashRecord(for model: LocalWhisperModel) -> LocalWhisperCrashRecord? {
        let key = crashRecordDefaultsPrefix + model.rawValue
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(LocalWhisperCrashRecord.self, from: data)
    }

    static func saveCrashRecord(_ record: LocalWhisperCrashRecord, for model: LocalWhisperModel) {
        let key = crashRecordDefaultsPrefix + model.rawValue
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: key)
            UserDefaults.standard.synchronize()
        }
    }

    static func clearCrashRecord(for model: LocalWhisperModel) {
        UserDefaults.standard.removeObject(forKey: crashRecordDefaultsPrefix + model.rawValue)
        UserDefaults.standard.synchronize()
    }

    /// Inspects persisted in-flight CoreML breadcrumbs on launch. Any leftover breadcrumb means the
    /// previous process died abnormally (e.g. Jetsam OOM kill or CoreML crash) mid-operation.
    static func harvestCrashedOperationsOnLaunch() -> [LocalWhisperModel: LocalWhisperCrashRecord] {
        let currentSig = prewarmSignature()
        var active: [LocalWhisperModel: LocalWhisperCrashRecord] = [:]
        for model in LocalWhisperModel.allCases {
            let inFlightKey = inFlightOpDefaultsPrefix + model.rawValue
            if let parsed = LocalWhisperLifecyclePolicy.parseInFlightBreadcrumb(
                UserDefaults.standard.string(forKey: inFlightKey)
            ) {
                UserDefaults.standard.removeObject(forKey: inFlightKey)
                let existing = loadCrashRecord(for: model)
                let nextCount = (existing?.osSignature == parsed.osSignature ? (existing?.count ?? 0) : 0) + 1
                let updated = LocalWhisperCrashRecord(
                    osSignature: parsed.osSignature,
                    operation: parsed.operation,
                    count: nextCount
                )
                saveCrashRecord(updated, for: model)
            }
            if let record = loadCrashRecord(for: model),
               LocalWhisperLifecyclePolicy.isAutoLoadBlocked(
                   crashRecord: record,
                   currentOSSignature: currentSig
               ) {
                active[model] = record
            }
        }
        return active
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

    private static func makeComputeOptions() -> ModelComputeOptions {
        // Keep MelSpectrogram on CPU (matching WhisperKit 1.2+) to avoid Metal GPU allocation
        // spikes and background-GPU execution terminations while AudioEncoder/TextDecoder use ANE.
        ModelComputeOptions(melCompute: .cpuOnly)
    }

    /// Runs one-time CoreML ANE specialization strictly one model bundle at a time (`load: false`)
    /// so AudioEncoder and TextDecoder are never resident in memory simultaneously during compile.
    static func prewarmOnly(
        model: LocalWhisperModel,
        storageBase: URL,
        modelFolder: URL
    ) async throws {
        LocalWhisperModelStorage.beginInFlightCoreMLOperation(.prewarm, for: model)
        defer { LocalWhisperModelStorage.endInFlightCoreMLOperation(for: model) }

        let config = WhisperKitConfig(
            model: model.rawValue,
            downloadBase: storageBase,
            modelRepo: LocalWhisperModel.huggingFaceRepo,
            modelFolder: modelFolder.path,
            tokenizerFolder: storageBase,
            computeOptions: makeComputeOptions(),
            segmentSeeker: MonotonicSegmentSeeker(),
            verbose: false,
            logLevel: .error,
            prewarm: true,
            load: false,
            download: false
        )
        let prewarmed = try await WhisperKit(config)
        await prewarmed.unloadModels()
        try Task.checkCancellation()
    }

    static func load(
        model: LocalWhisperModel,
        storageBase: URL,
        modelFolder: URL
    ) async throws -> WhisperPipeBox {
        LocalWhisperModelStorage.beginInFlightCoreMLOperation(.load, for: model)
        defer { LocalWhisperModelStorage.endInFlightCoreMLOperation(for: model) }

        let config = WhisperKitConfig(
            model: model.rawValue,
            downloadBase: storageBase,
            modelRepo: LocalWhisperModel.huggingFaceRepo,
            modelFolder: modelFolder.path,
            tokenizerFolder: storageBase,
            computeOptions: makeComputeOptions(),
            segmentSeeker: MonotonicSegmentSeeker(),
            verbose: false,
            logLevel: .error,
            prewarm: false,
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
        model: LocalWhisperModel,
        options: DecodingOptions
    ) async throws -> String {
        LocalWhisperModelStorage.beginInFlightCoreMLOperation(.transcribe, for: model)
        defer { LocalWhisperModelStorage.endInFlightCoreMLOperation(for: model) }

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
    private var activeCoreMLOperationTask: Task<Void, Never>?

    func hasActiveCoreMLOperation() -> Bool {
        activeCoreMLOperationTask != nil
    }

    private func runSerializedCoreML<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        while let previous = activeCoreMLOperationTask {
            await previous.value
            try Task.checkCancellation()
        }
        try Task.checkCancellation()

        let box = CoreMLResultBox<T>()
        let opTask = Task<Void, Never> {
            do {
                let value = try await operation()
                box.set(.success(value))
            } catch {
                box.set(.failure(error))
            }
        }
        activeCoreMLOperationTask = opTask
        defer {
            if activeCoreMLOperationTask == opTask {
                activeCoreMLOperationTask = nil
            }
        }
        await withTaskCancellationHandler {
            await opTask.value
        } onCancel: {
            opTask.cancel()
        }
        return try box.get()
    }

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

    @discardableResult
    func ensureLoaded(
        model: LocalWhisperModel,
        allowDownload: Bool,
        loadAfterPrewarm: Bool = true,
        onStage: @escaping @Sendable (LocalWhisperWorkerStage) -> Void
    ) async throws -> Bool {
        while let previous = activeCoreMLOperationTask {
            await previous.value
            try Task.checkCancellation()
        }
        guard activeTranscriptions == 0 else {
            throw LocalWhisperError.engineBusy
        }
        if pipeBox != nil && loadedModel == model {
            onStage(.ready)
            return true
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
            ) { @Sendable progress in
                let raw = progress.fractionCompleted
                let clamped = raw.isFinite ? min(1.0, max(0.0, raw)) : 0.0
                if throttle.shouldReport(clamped) {
                    onStage(.downloading(clamped))
                }
            }
            try Task.checkCancellation()
            saveRelativeFolderPath(downloadedFolder, relativeTo: storageBase, for: model)
            // Persist download completion as soon as all CoreML bundles exist on disk so a
            // subsequent prewarm crash or cancellation never orphans ~632 MB without a Delete action.
            if LocalWhisperModelStorage.hasRequiredCoreMLBundles(in: downloadedFolder) {
                let markerURL = downloadedFolder.appendingPathComponent(LocalWhisperModelStorage.readyMarkerFilename)
                try Data("ok\n".utf8).write(to: markerURL, options: .atomic)
            }
            modelFolder = downloadedFolder
        }

        let markerURL = modelFolder.appendingPathComponent(LocalWhisperModelStorage.readyMarkerFilename)
        let needsPrewarm = LocalWhisperModelStorage.needsPrewarm(for: model)
        if needsPrewarm {
            // Never execute CoreML ANE specialization after the app has moved to background
            // (or under critical thermal pressure for automatic background prewarm).
            let isForeground = await MainActor.run { UIApplication.shared.applicationState != .background }
            guard isForeground else {
                throw LocalWhisperError.appBackgrounded(model)
            }
            if !loadAfterPrewarm && ProcessInfo.processInfo.thermalState == .critical {
                throw CancellationError()
            }
            onStage(.specializing)
            try await runWithNonBlockingTimeout(
                seconds: WhisperTranscriptHelper.localModelPrewarmHardTimeoutSeconds,
                timeoutError: { LocalWhisperError.modelLoadTimedOut(model) },
                cancelWorkOnTimeout: true,
                cancelWorkOnParentCancel: true
            ) {
                try await self.runSerializedCoreML {
                    try await WhisperPipeBox.prewarmOnly(
                        model: model,
                        storageBase: storageBase,
                        modelFolder: modelFolder
                    )
                }
            }
            try Task.checkCancellation()

            // Persist ANE specialization completion immediately after single-model prewarm succeeds.
            try Data("ok\n".utf8).write(to: markerURL, options: .atomic)
            LocalWhisperModelStorage.markPrewarmed(for: model)

            if !loadAfterPrewarm {
                onStage(.idle)
                return false
            }

            // Let CoreML/ARC release specialization buffers before loading all model weights.
            try await Task.sleep(nanoseconds: 500_000_000)
            try Task.checkCancellation()
        }

        let isForegroundForLoad = await MainActor.run { UIApplication.shared.applicationState != .background }
        guard isForegroundForLoad else {
            throw LocalWhisperError.appBackgrounded(model)
        }
        onStage(.loading)

        let loadedBox = try await runWithNonBlockingTimeout(
            seconds: WhisperTranscriptHelper.localModelLoadHardTimeoutSeconds,
            timeoutError: { LocalWhisperError.modelLoadTimedOut(model) },
            cancelWorkOnTimeout: true,
            cancelWorkOnParentCancel: true
        ) {
            try await self.runSerializedCoreML {
                try await WhisperPipeBox.load(
                    model: model,
                    storageBase: storageBase,
                    modelFolder: modelFolder
                )
            }
        }
        try Task.checkCancellation()

        // Ensure marker + prewarm signature remain persisted on disk once full load succeeds.
        try Data("ok\n".utf8).write(to: markerURL, options: .atomic)
        LocalWhisperModelStorage.markPrewarmed(for: model)

        self.pipeBox = loadedBox
        self.loadedModel = model
        onStage(.ready)
        return true
    }

    func transcribe(
        audioURL: URL,
        model: LocalWhisperModel,
        hints: [String]
    ) async throws -> LocalWhisperResult {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw LocalWhisperError.emptyAudioFile
        }
        guard activeTranscriptions == 0 else {
            throw LocalWhisperError.engineBusy
        }
        let isForeground = await MainActor.run { UIApplication.shared.applicationState != .background }
        guard isForeground else {
            throw LocalWhisperError.appBackgrounded(model)
        }
        guard let activeBox = pipeBox, loadedModel == model else {
            throw LocalWhisperError.modelStillLoading(model)
        }

        let promptText = WhisperTranscriptHelper.buildOnDevicePrompt(hints: hints)
        let promptTokens = activeBox.encodePromptTokens(
            from: promptText,
            maxTokens: WhisperTranscriptHelper.maxOnDevicePromptTokens
        )

        // Conservative DecodingOptions for iPadOS / Large v3 Turbo:
        // - `withoutTimestamps: true`: we only consume plain text and avoid timestamp-loop edge cases.
        // - `firstTokenLogProbThreshold: nil`: avoids spurious empty-output aborts when promptTokens
        //   shift the first token distribution on turbo models.
        // - `temperatureFallbackCount: 0`: stays on fast greedy argmax decoding.
        // - `windowClipTime: 0.0`: prevents clips <= 1.0s from executing zero decode windows.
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

        let joined = try await runSerializedCoreML {
            try await activeBox.transcribe(
                audioPath: audioURL.path,
                model: model,
                options: options
            )
        }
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

    /// Unloads cached CoreML weights only if no transcription or CoreML load is currently executing.
    func unloadIfIdle() async -> Bool {
        guard activeTranscriptions == 0, activeCoreMLOperationTask == nil else { return false }
        await unload()
        return true
    }

    func deleteDownloadedModel(_ model: LocalWhisperModel) async throws {
        while let pendingCoreML = activeCoreMLOperationTask {
            await pendingCoreML.value
        }
        guard activeTranscriptions == 0 else {
            throw LocalWhisperError.engineBusy
        }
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
        LocalWhisperModelStorage.clearCrashRecord(for: model)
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
    @Published private(set) var crashedModels: [LocalWhisperModel: LocalWhisperCrashRecord] = [:]

    private static let idleEvictionDelayNs: UInt64 = 360_000_000_000 // 6 minutes idle eviction (> 5m max recording)

    private let worker = LocalWhisperWorker()
    private var prepareTask: Task<Void, Error>?
    private var prepareTaskModel: LocalWhisperModel?
    private var prepareTaskAllowsDownload = false
    private var prepareTaskLoadsAfterPrewarm = false
    private var prepareTaskIsPrewarmOnly = false
    private var drainingPrepareTask: Task<Void, Error>?
    private var idleUnloadTask: Task<Void, Never>?
    private var prepareGeneration: Int = 0
    private var usageEpoch: Int = 0
    private var inFlightWorkerTranscriptions: Int = 0
    private var activeTranscriptionCancel: (() -> Void)?
    private var hasAutoTriggeredDownloadThisSession = false
    private var lastMemoryWarningUptime: TimeInterval?
    private var memoryWarningToken: NSObjectProtocol?
    private var didEnterBackgroundToken: NSObjectProtocol?
    private var willEnterForegroundToken: NSObjectProtocol?
    private var willTerminateToken: NSObjectProtocol?

    private init() {
        downloadedModels = LocalWhisperModelStorage.downloadedModelSet()
        crashedModels = LocalWhisperModelStorage.harvestCrashedOperationsOnLaunch()
        LocalWhisperModelStorage.setAppBackgrounded(UIApplication.shared.applicationState == .background)
        memoryWarningToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                LocalWhisperEngine.shared.handleMemoryWarning()
            }
        }
        didEnterBackgroundToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            LocalWhisperModelStorage.setAppBackgrounded(true)
            Task { @MainActor in
                LocalWhisperEngine.shared.handleDidEnterBackground()
            }
        }
        willEnterForegroundToken = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            LocalWhisperModelStorage.setAppBackgrounded(false)
        }
        willTerminateToken = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            LocalWhisperModelStorage.clearAllInFlightBreadcrumbsForCleanTermination()
        }
    }

    func isDownloaded(_ model: LocalWhisperModel) -> Bool {
        downloadedModels.contains(model)
    }

    func isReady(_ model: LocalWhisperModel) -> Bool {
        phase == .ready(model: model)
    }

    func crashRecord(for model: LocalWhisperModel) -> LocalWhisperCrashRecord? {
        guard let record = crashedModels[model],
              LocalWhisperLifecyclePolicy.isAutoLoadBlocked(
                  crashRecord: record,
                  currentOSSignature: LocalWhisperModelStorage.prewarmSignature()
              ) else {
            return nil
        }
        return record
    }

    func clearCrashGuard(for model: LocalWhisperModel) {
        crashedModels.removeValue(forKey: model)
        LocalWhisperModelStorage.clearCrashRecord(for: model)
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
    /// when backgrounded, under critical thermal pressure, during memory-warning cooldown, or
    /// when a prior CoreML crash-guard record is active for that model.
    func warmUpIfDownloaded() {
        let prefs = ReaderPreferencesStore.load()
        guard prefs.dictationBackendMode == .onDeviceWhisper else {
            return
        }
        let target = prefs.localWhisperModel
        let allowed = LocalWhisperLifecyclePolicy.shouldAllowAutoWarmup(
            isForeground: UIApplication.shared.applicationState != .background,
            isCriticalThermal: ProcessInfo.processInfo.thermalState == .critical,
            crashRecord: crashedModels[target],
            currentOSSignature: LocalWhisperModelStorage.prewarmSignature(),
            lastMemoryWarningUptime: lastMemoryWarningUptime,
            nowUptime: ProcessInfo.processInfo.systemUptime
        )
        guard allowed else {
            return
        }
        usageEpoch += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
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
            // If a cancelled CoreML load is still unwinding, don't queue another warmup behind it.
            if await worker.hasActiveCoreMLOperation() {
                return
            }
            // Re-verify lifecycle gates after suspending on actor calls (app may have backgrounded,
            // received a memory warning, or started another prepare task in the meantime).
            let stillAllowed = LocalWhisperLifecyclePolicy.shouldAllowAutoWarmup(
                isForeground: UIApplication.shared.applicationState != .background,
                isCriticalThermal: ProcessInfo.processInfo.thermalState == .critical,
                crashRecord: crashedModels[target],
                currentOSSignature: LocalWhisperModelStorage.prewarmSignature(),
                lastMemoryWarningUptime: lastMemoryWarningUptime,
                nowUptime: ProcessInfo.processInfo.systemUptime
            )
            guard stillAllowed, !phase.isBusy, phase != .ready(model: target) else {
                return
            }
            _ = try? await ensurePrepared(model: target, allowDownload: false, loadAfterPrewarm: false)
        }
    }

    /// Starts the one-time Hugging Face download + CoreML specialization + load for `model`.
    /// Explicit user invocation from Settings clears any previous crash-guard block for `model`.
    func startDownloadAndLoad(model: LocalWhisperModel) {
        clearCrashGuard(for: model)
        lastMemoryWarningUptime = nil
        if case .ready(let loaded) = phase, loaded == model {
            return
        }
        // Never cancel and restart an active 632 MB download at 0% if the user taps Download/Retry.
        if case .downloading(let active, _) = phase, active == model {
            return
        }
        if prepareTask != nil,
           prepareTaskModel == model,
           (prepareTaskAllowsDownload || downloadedModels.contains(model)),
           !prepareTaskIsPrewarmOnly {
            return
        }
        let task = beginPrepareTask(model: model, allowDownload: true, loadAfterPrewarm: true)
        Task {
            _ = try? await task.value
        }
    }

    /// Triggers the one-time background download at most once per app session when the user
    /// first tries to dictate before the model has been downloaded.
    func triggerOneTimeAutoDownloadIfNeeded(model: LocalWhisperModel) {
        guard !hasAutoTriggeredDownloadThisSession else { return }
        guard !downloadedModels.contains(model) else { return }
        let allowed = LocalWhisperLifecyclePolicy.shouldAllowAutoWarmup(
            isForeground: UIApplication.shared.applicationState != .background,
            isCriticalThermal: ProcessInfo.processInfo.thermalState == .critical,
            crashRecord: crashedModels[model],
            currentOSSignature: LocalWhisperModelStorage.prewarmSignature(),
            lastMemoryWarningUptime: lastMemoryWarningUptime,
            nowUptime: ProcessInfo.processInfo.systemUptime
        )
        guard allowed else { return }
        if prepareTask != nil { return }
        hasAutoTriggeredDownloadThisSession = true
        let task = beginPrepareTask(model: model, allowDownload: true, loadAfterPrewarm: false)
        Task {
            _ = try? await task.value
        }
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
        prepareTaskLoadsAfterPrewarm = false
        prepareTaskIsPrewarmOnly = false
        if phase.isBusy {
            phase = .idle
        }
    }

    func unloadModel() {
        usageEpoch += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        let previousReadyModel: LocalWhisperModel? = {
            if case let .ready(m) = phase { return m }
            return nil
        }()
        cancelActivePreparation()
        if case .ready = phase {
            prepareGeneration += 1
            phase = .idle
        }
        let generation = prepareGeneration
        let toDrain = drainingPrepareTask
        drainingPrepareTask = nil
        Task {
            if let toDrain {
                _ = try? await toDrain.value
            }
            guard self.prepareGeneration == generation else { return }
            let didUnload = await worker.unloadIfIdle()
            if !didUnload,
               let previousReadyModel,
               self.prepareGeneration == generation,
               self.phase == .idle,
               await worker.isLoaded(previousReadyModel) {
                self.phase = .ready(model: previousReadyModel)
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
            crashedModels.removeValue(forKey: model)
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
    /// `LocalWhisperError` (e.g. `.modelSpecializing`, `.modelStillLoading`, `.previousCrashGuard`)
    /// so the caller can fall back seamlessly to server Whisper without ever hanging or crash-looping.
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

        if let crash = crashRecord(for: model) {
            throw LocalWhisperError.previousCrashGuard(model, operation: crash.operation)
        }
        guard UIApplication.shared.applicationState != .background else {
            throw LocalWhisperError.appBackgrounded(model)
        }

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
            if LocalWhisperLifecyclePolicy.isMemoryWarningCooldownActive(
                lastWarningUptime: lastMemoryWarningUptime,
                nowUptime: ProcessInfo.processInfo.systemUptime
            ) {
                throw LocalWhisperError.memoryPressureCooldown(model)
            }

            // Never block dictation behind a one-time Neural Engine specialization pass: kick off
            // single-model prewarm-only in the background and transcribe this clip via server now.
            if case .specializing(let active) = phase, active == model {
                throw LocalWhisperError.modelSpecializing(model)
            }
            if LocalWhisperModelStorage.needsPrewarm(for: model) {
                let workerBusy = await worker.hasActiveCoreMLOperation()
                try Task.checkCancellation()
                if UIApplication.shared.applicationState != .background,
                   ProcessInfo.processInfo.thermalState != .critical,
                   !LocalWhisperLifecyclePolicy.isMemoryWarningCooldownActive(
                       lastWarningUptime: lastMemoryWarningUptime,
                       nowUptime: ProcessInfo.processInfo.systemUptime
                   ),
                   !workerBusy,
                   phase != .ready(model: model) {
                    _ = ensurePrepareTask(model: model, allowDownload: false, loadAfterPrewarm: false)
                }
                throw LocalWhisperError.modelSpecializing(model)
            }

            // If an earlier cancelled CoreML load is still unwinding, fall back to server now
            // rather than waiting or piling up another load behind it.
            let workerBusy = await worker.hasActiveCoreMLOperation()
            try Task.checkCancellation()
            if phase != .ready(model: model) {
                if UIApplication.shared.applicationState == .background {
                    throw LocalWhisperError.appBackgrounded(model)
                }
                if LocalWhisperLifecyclePolicy.isMemoryWarningCooldownActive(
                    lastWarningUptime: lastMemoryWarningUptime,
                    nowUptime: ProcessInfo.processInfo.systemUptime
                ) {
                    throw LocalWhisperError.memoryPressureCooldown(model)
                }
                if prepareTask == nil && workerBusy {
                    throw LocalWhisperError.engineBusy
                }

                onStatus?("Loading \(model.shortName) on iPad...")
                let prepTask = ensurePrepareTask(model: model, allowDownload: false, loadAfterPrewarm: false)
                // Keep the background warmup running if the caller times out or cancels so the next
                // dictation starts warm, while immediately unblocking this clip for server fallback.
                do {
                    try await runWithNonBlockingTimeout(
                        seconds: WhisperTranscriptHelper.localModelReadyWaitSeconds,
                        timeoutError: { LocalWhisperError.modelStillLoading(model) },
                        cancelWorkOnTimeout: false,
                        cancelWorkOnParentCancel: false
                    ) {
                        try await prepTask.value
                    }
                } catch is CancellationError {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    // `prepTask` itself was cancelled by a memory warning or background transition;
                    // translate into a typed fallback error so dictation falls back to server Whisper.
                    if UIApplication.shared.applicationState == .background {
                        throw LocalWhisperError.appBackgrounded(model)
                    }
                    if LocalWhisperLifecyclePolicy.isMemoryWarningCooldownActive(
                        lastWarningUptime: lastMemoryWarningUptime,
                        nowUptime: ProcessInfo.processInfo.systemUptime
                    ) {
                        throw LocalWhisperError.memoryPressureCooldown(model)
                    }
                    throw LocalWhisperError.modelStillLoading(model)
                }
            }
        }

        try Task.checkCancellation()
        guard UIApplication.shared.applicationState != .background else {
            throw LocalWhisperError.appBackgrounded(model)
        }
        guard inFlightWorkerTranscriptions == 0 else {
            throw LocalWhisperError.engineBusy
        }
        guard phase == .ready(model: model) else {
            throw LocalWhisperError.modelStillLoading(model)
        }

        // Copy the recorded clip to a private temp file owned by the worker task so the caller can
        // safely delete `audioURL` on timeout/cancellation while CoreML finishes unwinding.
        let ext = audioURL.pathExtension.isEmpty ? "m4a" : audioURL.pathExtension
        let privateClipURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("revue-whisper-local-\(UUID().uuidString).\(ext)")
        do {
            try FileManager.default.copyItem(at: audioURL, to: privateClipURL)
        } catch {
            throw LocalWhisperError.emptyAudioFile
        }

        inFlightWorkerTranscriptions += 1
        let timeoutSec = WhisperTranscriptHelper.localTranscriptionTimeoutSeconds(audioDurationSec: audioDurationSec)
        onStatus?("Transcribing on iPad (\(model.shortName))...")

        let bgCancelTask = Task<LocalWhisperResult, Error> { [worker] in
            defer { try? FileManager.default.removeItem(at: privateClipURL) }
            do {
                let result = try await worker.transcribe(
                    audioURL: privateClipURL,
                    model: model,
                    hints: hints
                )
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
        activeTranscriptionCancel = {
            bgCancelTask.cancel()
        }
        defer {
            activeTranscriptionCancel = nil
        }

        do {
            return try await runWithNonBlockingTimeout(
                seconds: timeoutSec,
                timeoutError: { LocalWhisperError.transcriptionTimedOut(model) },
                cancelWorkOnTimeout: true,
                cancelWorkOnParentCancel: true
            ) {
                try await withTaskCancellationHandler {
                    try await bgCancelTask.value
                } onCancel: {
                    bgCancelTask.cancel()
                }
            }
        } catch is CancellationError {
            if Task.isCancelled {
                throw CancellationError()
            }
            if UIApplication.shared.applicationState == .background {
                throw LocalWhisperError.appBackgrounded(model)
            }
            throw LocalWhisperError.transcriptionTimedOut(model)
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
            if let crash = crashRecord(for: model) {
                return "Paused after previous iPad crash during \(crash.operation.displayLabel) — using server Whisper (tap Retry or try Small.en)"
            }
            if downloadedModels.contains(model) {
                if let size = formattedDiskSize(for: model) {
                    return "Downloaded (\(size)) — loads on demand"
                }
                return "Downloaded — loads on demand"
            }
            return "Not downloaded (\(model.approxSizeLabel) one-time download)"
        }
    }

    private func ensurePrepared(
        model: LocalWhisperModel,
        allowDownload: Bool,
        loadAfterPrewarm: Bool
    ) async throws {
        if case .ready(let loaded) = phase, loaded == model {
            return
        }

        let task = ensurePrepareTask(
            model: model,
            allowDownload: allowDownload,
            loadAfterPrewarm: loadAfterPrewarm
        )
        try await task.value
    }

    private func ensurePrepareTask(
        model: LocalWhisperModel,
        allowDownload: Bool,
        loadAfterPrewarm: Bool
    ) -> Task<Void, Error> {
        if let existing = prepareTask,
           prepareTaskModel == model,
           (allowDownload || !prepareTaskAllowsDownload || downloadedModels.contains(model)),
           (!prepareTaskIsPrewarmOnly || (LocalWhisperModelStorage.needsPrewarm(for: model) && !loadAfterPrewarm)) {
            return existing
        }
        return beginPrepareTask(
            model: model,
            allowDownload: allowDownload,
            loadAfterPrewarm: loadAfterPrewarm
        )
    }

    /// Synchronously creates and registers a preparation task (updating `phase` immediately on MainActor
    /// with zero run-loop race window for concurrent callers or UI status checks).
    private func beginPrepareTask(
        model: LocalWhisperModel,
        allowDownload: Bool,
        loadAfterPrewarm: Bool
    ) -> Task<Void, Error> {
        usageEpoch += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        if let existing = prepareTask {
            existing.cancel()
            drainingPrepareTask = existing
            prepareTask = nil
            prepareTaskModel = nil
            prepareTaskAllowsDownload = false
            prepareTaskLoadsAfterPrewarm = false
            prepareTaskIsPrewarmOnly = false
        }

        prepareGeneration += 1
        let generation = prepareGeneration
        let previousDraining = drainingPrepareTask
        drainingPrepareTask = nil

        let willDownload = allowDownload && !downloadedModels.contains(model)
        let needsPrewarm = LocalWhisperModelStorage.needsPrewarm(for: model)
        let isPrewarmOnly = needsPrewarm && !loadAfterPrewarm
        if willDownload {
            phase = .downloading(model: model, progress: 0.0)
        } else if needsPrewarm {
            phase = .specializing(model: model)
        } else {
            phase = .loading(model: model)
        }

        let task = Task<Void, Error> { [weak self, worker] in
            do {
                if let previousDraining {
                    _ = try? await previousDraining.value
                }
                try Task.checkCancellation()
                let didLoad = try await worker.ensureLoaded(
                    model: model,
                    allowDownload: allowDownload,
                    loadAfterPrewarm: loadAfterPrewarm
                ) { stage in
                    Task { @MainActor in
                        LocalWhisperEngine.shared.applyWorkerStage(stage, for: model, generation: generation)
                    }
                }
                self?.finishPrepareTaskSuccess(model: model, loaded: didLoad, generation: generation)
                await self?.refreshInventory()
            } catch is CancellationError {
                self?.finishPrepareTaskCancelled(generation: generation)
                await self?.refreshInventory()
                throw CancellationError()
            } catch let whisperErr as LocalWhisperError {
                if case .appBackgrounded = whisperErr {
                    self?.finishPrepareTaskCancelled(generation: generation)
                    await self?.refreshInventory()
                    throw whisperErr
                }
                self?.finishPrepareTaskFailed(
                    model: model,
                    message: whisperErr.localizedDescription,
                    generation: generation
                )
                await self?.refreshInventory()
                throw whisperErr
            } catch {
                self?.finishPrepareTaskFailed(
                    model: model,
                    message: error.localizedDescription,
                    generation: generation
                )
                await self?.refreshInventory()
                throw error
            }
        }

        prepareTask = task
        prepareTaskModel = model
        prepareTaskAllowsDownload = allowDownload
        prepareTaskLoadsAfterPrewarm = loadAfterPrewarm
        prepareTaskIsPrewarmOnly = isPrewarmOnly
        return task
    }

    private func finishInFlightWorkerTranscription() {
        inFlightWorkerTranscriptions = max(0, inFlightWorkerTranscriptions - 1)
        if inFlightWorkerTranscriptions == 0 {
            scheduleIdleEviction()
        }
    }

    private func finishPrepareTaskSuccess(model: LocalWhisperModel, loaded: Bool, generation: Int) {
        guard prepareGeneration == generation else { return }
        prepareGeneration += 1
        prepareTask = nil
        prepareTaskModel = nil
        prepareTaskAllowsDownload = false
        prepareTaskLoadsAfterPrewarm = false
        prepareTaskIsPrewarmOnly = false
        if LocalWhisperModelStorage.isModelReadyOnDisk(model) {
            downloadedModels.insert(model)
        }
        phase = loaded ? .ready(model: model) : .idle
        if loaded && inFlightWorkerTranscriptions == 0 {
            scheduleIdleEviction()
        }
    }

    private func finishPrepareTaskCancelled(generation: Int) {
        guard prepareGeneration == generation else { return }
        prepareGeneration += 1
        prepareTask = nil
        prepareTaskModel = nil
        prepareTaskAllowsDownload = false
        prepareTaskLoadsAfterPrewarm = false
        prepareTaskIsPrewarmOnly = false
        if phase.isBusy {
            phase = .idle
        }
    }

    private func finishPrepareTaskFailed(model: LocalWhisperModel, message: String, generation: Int) {
        guard prepareGeneration == generation else { return }
        prepareGeneration += 1
        prepareTask = nil
        prepareTaskModel = nil
        prepareTaskAllowsDownload = false
        prepareTaskLoadsAfterPrewarm = false
        prepareTaskIsPrewarmOnly = false
        phase = .failed(model: model, message: message)
    }

    private func applyWorkerStage(_ stage: LocalWhisperWorkerStage, for model: LocalWhisperModel, generation: Int) {
        guard generation == prepareGeneration else { return }
        switch stage {
        case .idle:
            if LocalWhisperModelStorage.isModelReadyOnDisk(model) {
                downloadedModels.insert(model)
            }
            if phase.activeModel == model {
                phase = .idle
            }
        case let .downloading(progress):
            phase = .downloading(model: model, progress: progress)
        case .specializing:
            if LocalWhisperModelStorage.isModelReadyOnDisk(model) {
                downloadedModels.insert(model)
            }
            phase = .specializing(model: model)
        case .loading:
            if LocalWhisperModelStorage.isModelReadyOnDisk(model) {
                downloadedModels.insert(model)
            }
            phase = .loading(model: model)
        case .ready:
            downloadedModels.insert(model)
            phase = .ready(model: model)
        }
    }

    private func handleMemoryWarning() {
        lastMemoryWarningUptime = ProcessInfo.processInfo.systemUptime
        switch phase {
        case .specializing, .loading:
            cancelActivePreparation()
        default:
            break
        }
        evictIfIdle()
    }

    private func handleDidEnterBackground() {
        switch phase {
        case .specializing, .loading:
            cancelActivePreparation()
        default:
            break
        }
        activeTranscriptionCancel?()
        evictIfIdle()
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
        guard case let .ready(evictedModel) = phase else { return }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        prepareGeneration += 1
        let generation = prepareGeneration
        // Transition synchronously to `.idle` BEFORE awaiting `worker.unloadIfIdle()` so no
        // concurrent caller can observe a stale `.ready` state and bypass cooldown/prewarm guards.
        phase = .idle
        Task {
            let didUnload = await worker.unloadIfIdle()
            if !didUnload,
               self.prepareGeneration == generation,
               self.phase == .idle,
               await worker.isLoaded(evictedModel) {
                self.phase = .ready(model: evictedModel)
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
