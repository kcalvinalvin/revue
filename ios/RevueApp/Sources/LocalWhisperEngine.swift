import Combine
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

private enum LocalWhisperError: LocalizedError, Sendable {
    case modelNotDownloaded(LocalWhisperModel)
    case storageUnavailable
    case emptyAudioFile

    var errorDescription: String? {
        switch self {
        case let .modelNotDownloaded(model):
            return "\(model.shortName) is not downloaded yet."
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

private final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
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

    func encodePromptTokens(from promptText: String) -> [Int]? {
        guard !promptText.isEmpty, let tokenizer = pipe.tokenizer else { return nil }
        // Leading space matches Whisper's BPE tokenization convention for continuation prompts.
        let encoded = tokenizer
            .encode(text: " " + promptText)
            .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        return encoded.isEmpty ? nil : encoded
    }

    func transcribe(
        audioPath: String,
        options: DecodingOptions,
        cancelFlag: AtomicCancelFlag
    ) async throws -> String {
        try await withTaskCancellationHandler {
            let results: [TranscriptionResult] = try await self.pipe.transcribe(
                audioPath: audioPath,
                decodeOptions: options
            ) { _ in
                cancelFlag.isCancelled ? false : nil
            }
            return results.map(\.text).joined(separator: " ")
        } onCancel: {
            cancelFlag.cancel()
        }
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

        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let prewarmKey = LocalWhisperModelStorage.prewarmDefaultsPrefix + model.rawValue
        let needsPrewarm = (UserDefaults.standard.string(forKey: prewarmKey) != osVersion)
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
        UserDefaults.standard.set(osVersion, forKey: prewarmKey)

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

        let promptText = WhisperTranscriptHelper.buildPrompt(hints: hints)
        let promptTokens = activeBox.encodePromptTokens(from: promptText)

        let options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: model.languageCode,
            temperature: 0.0,
            temperatureIncrementOnFallback: 0.2,
            temperatureFallbackCount: 3,
            usePrefillPrompt: true,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            promptTokens: promptTokens,
            chunkingStrategy: .vad
        )

        let cancelFlag = AtomicCancelFlag()
        let started = CFAbsoluteTimeGetCurrent()
        activeTranscriptions += 1
        defer { activeTranscriptions = max(0, activeTranscriptions - 1) }

        let joined = try await activeBox.transcribe(
            audioPath: audioURL.path,
            options: options,
            cancelFlag: cancelFlag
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
    private var activeTranscriptionCount: Int = 0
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

    /// Transcribes `audioURL` locally if `model` is already warm or downloaded on disk.
    /// Returns `nil` immediately if the model is not yet downloaded so the caller can fall back
    /// to server Whisper without blocking the user behind a large download.
    func transcribeIfAvailableLocally(
        audioURL: URL,
        model: LocalWhisperModel,
        hints: [String]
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

        if phase != .ready(model: model) {
            try await ensurePrepared(model: model, allowDownload: false)
        }

        activeTranscriptionCount += 1
        defer {
            activeTranscriptionCount = max(0, activeTranscriptionCount - 1)
            if activeTranscriptionCount == 0 {
                scheduleIdleEviction()
            }
        }

        let generation = prepareGeneration
        return try await worker.transcribe(
            audioURL: audioURL,
            model: model,
            hints: hints
        ) { stage in
            Task { @MainActor in
                LocalWhisperEngine.shared.applyWorkerStage(stage, for: model, generation: generation)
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

        let task: Task<Void, Error>
        if let existing = prepareTask,
           prepareTaskModel == model,
           (!prepareTaskAllowsDownload || allowDownload) {
            task = existing
        } else {
            task = beginPrepareTask(model: model, allowDownload: allowDownload)
        }

        try await task.value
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

        if allowDownload && !downloadedModels.contains(model) {
            phase = .downloading(model: model, progress: 0.0)
        } else {
            phase = .loading(model: model)
        }

        let task = Task<Void, Error> { [weak self, worker] in
            do {
                if let previousDraining {
                    _ = try? await previousDraining.value
                }
                try Task.checkCancellation()
                try await worker.ensureLoaded(model: model, allowDownload: allowDownload) { stage in
                    Task { @MainActor in
                        LocalWhisperEngine.shared.applyWorkerStage(stage, for: model, generation: generation)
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

    private func finishPrepareTaskSuccess(generation: Int) {
        guard prepareGeneration == generation else { return }
        prepareTask = nil
        prepareTaskModel = nil
        prepareTaskAllowsDownload = false
        if activeTranscriptionCount == 0 {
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
        guard activeTranscriptionCount == 0, !phase.isBusy else { return }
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
               activeTranscriptionCount == 0,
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
        default:
            EmptyView()
        }
    }
}
