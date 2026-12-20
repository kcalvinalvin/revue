import AVFoundation
import Combine
import Foundation
import RevueCore
import Speech

private final class ContinuationOnce<T: Sendable>: @unchecked Sendable {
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

private final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String = ""

    func set(_ next: String) {
        lock.lock()
        value = next
        lock.unlock()
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedSpeechCancelHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var task: SFSpeechRecognitionTask?
    private var once: ContinuationOnce<String>?

    func bind(task: SFSpeechRecognitionTask, once: ContinuationOnce<String>) {
        lock.lock()
        let alreadyCancelled = cancelled
        if !alreadyCancelled {
            self.task = task
            self.once = once
        }
        lock.unlock()

        if alreadyCancelled {
            task.cancel()
            once.resume(throwing: CancellationError())
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let activeTask = task
        let activeOnce = once
        task = nil
        once = nil
        lock.unlock()

        activeTask?.cancel()
        activeOnce?.resume(throwing: CancellationError())
    }
}

private struct RecordedAudioClip: Sendable {
    let url: URL
    let durationSec: TimeInterval
}

private struct StartedRecordingInfo: Sendable {
    let url: URL
    let activeInput: DictationAudioInputDescriptor?
    let activeInputDisplayName: String?
    let availableInputs: [DictationAudioInputDescriptor]
    let includedBluetoothHFP: Bool
    let fallbackFromName: String?
}

/// Non-isolated audio recorder pipeline isolating AVAudioRecorder lifecycle and temp-file cleanup
/// from Swift 6 @MainActor state (allowing safe cleanup from `deinit`).
private final class DictationRecordingPipeline: @unchecked Sendable {
    private static let maxRecordingDurationSec: TimeInterval = 300 // 5 minutes max per dictation

    private let lock = NSLock()
    /// Serializes `startRecording` audio-session configuration so rapid cancel+restart cycles
    /// never race on `AVAudioSession`, while keeping `stopRecording()` non-blocking.
    private let startSerialLock = NSLock()
    private var generation: Int = 0
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var startedAt: Date?
    private var ownsGateToken: Bool = false

    private func isCurrentGeneration(_ expected: Int) -> Bool {
        lock.lock()
        let matches = (generation == expected)
        lock.unlock()
        return matches
    }

    func startRecording(preferredInput: DictationAudioInputSelection?) throws -> StartedRecordingInfo {
        lock.lock()
        generation += 1
        let myGeneration = generation
        lock.unlock()

        startSerialLock.lock()
        defer { startSerialLock.unlock() }

        guard isCurrentGeneration(myGeneration) else {
            throw CancellationError()
        }

        // Stop any previous recorder held by this pipeline without bumping `generation`.
        if let staleClip = detachAndStopRecorder(bumpGeneration: false) {
            try? FileManager.default.removeItem(at: staleClip.url)
        }

        let audioSession = AVAudioSession.sharedInstance()
        DictationAudioSessionGate.shared.beginRecording()
        var gateOwnedLocally = true
        var sessionActivated = false
        defer {
            if gateOwnedLocally {
                let becameIdle = DictationAudioSessionGate.shared.endRecording()
                if sessionActivated && becameIdle {
                    try? audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
                }
            }
        }

        var includeBluetoothHFP = DictationAudioInputResolver.shouldEnableBluetoothHFPForRecording(
            preference: preferredInput
        )
        try DictationAudioSessionHelper.configureForRecording(
            session: audioSession,
            includeBluetoothHFP: includeBluetoothHFP
        )
        try audioSession.setActive(true, options: [.notifyOthersOnDeactivation])
        sessionActivated = true

        guard isCurrentGeneration(myGeneration) else {
            throw CancellationError()
        }

        var avPorts = audioSession.availableInputs ?? []
        var descriptors = DictationAudioInputResolver.sortedInputs(
            avPorts.map(DictationAudioSessionHelper.descriptor(from:))
        )
        var resolution = DictationAudioInputResolver.resolve(
            preference: preferredInput,
            available: descriptors
        )

        // If user saved a non-Bluetooth external mic (e.g. USB-C) that is currently unplugged,
        // widen session options to include Bluetooth HFP so fallback respects connected headsets.
        if case .unavailableFallback = resolution, !includeBluetoothHFP {
            includeBluetoothHFP = true
            if (try? DictationAudioSessionHelper.configureForRecording(
                session: audioSession,
                includeBluetoothHFP: true
            )) != nil {
                avPorts = audioSession.availableInputs ?? []
                descriptors = DictationAudioInputResolver.sortedInputs(
                    avPorts.map(DictationAudioSessionHelper.descriptor(from:))
                )
                resolution = DictationAudioInputResolver.resolve(
                    preference: preferredInput,
                    available: descriptors
                )
            }
        }

        var fallbackFromName: String? = nil
        var appliedPortUID: String? = nil
        var appliedDataSourceName: String? = nil

        switch resolution {
        case .systemDefault:
            try? audioSession.setPreferredInput(nil)
        case let .matched(portDesc, dataSourceDesc):
            if let avPort = avPorts.first(where: { $0.uid == portDesc.uid }) {
                if let dataSourceDesc,
                   let avDS = avPort.dataSources?.first(where: { $0.dataSourceID.intValue == dataSourceDesc.id }) {
                    try? avPort.setPreferredDataSource(avDS)
                    appliedDataSourceName = dataSourceDesc.name
                } else if avPort.dataSources?.isEmpty == false {
                    try? avPort.setPreferredDataSource(nil)
                }
                if (try? audioSession.setPreferredInput(avPort)) != nil {
                    appliedPortUID = portDesc.uid
                }
            }
        case let .unavailableFallback(requested, _):
            fallbackFromName = requested.displayName
            try? audioSession.setPreferredInput(nil)
        }

        guard isCurrentGeneration(myGeneration) else {
            throw CancellationError()
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("revue-dictation-\(UUID().uuidString).m4a")

        // 16 kHz mono AAC keeps uploads tiny (~48 kbps = ~6 KB/s) while matching Whisper's native rate.
        let primarySettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            AVEncoderBitRateKey: 48_000,
        ]
        // Fallback AAC settings omitting explicit bitrate for narrowband Bluetooth HFP or exotic USB mics.
        let fallbackSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]

        let rec = try Self.makeStartedRecorder(
            url: tempURL,
            primarySettings: primarySettings,
            fallbackSettings: fallbackSettings
        )

        // Read `currentRoute` after `AVAudioRecorder` has started so asynchronous Bluetooth/USB
        // route switches have settled and the UI reflects the actual capturing input.
        let liveRoutePort = audioSession.currentRoute.inputs.first
        let liveRouteDescriptor = liveRoutePort.map(DictationAudioSessionHelper.descriptor(from:))
        let activeInputDisplayName: String?
        if let liveRouteDescriptor {
            if let appliedDataSourceName,
               !appliedDataSourceName.isEmpty,
               appliedPortUID == liveRouteDescriptor.uid {
                activeInputDisplayName = "\(liveRouteDescriptor.name) (\(appliedDataSourceName))"
            } else {
                activeInputDisplayName = liveRouteDescriptor.name
            }
        } else if case let .matched(portDesc, dataSourceDesc) = resolution {
            if let ds = dataSourceDesc {
                activeInputDisplayName = "\(portDesc.name) (\(ds.name))"
            } else {
                activeInputDisplayName = portDesc.name
            }
        } else {
            activeInputDisplayName = nil
        }

        lock.lock()
        let stillCurrent = (generation == myGeneration)
        if stillCurrent {
            recorder = rec
            fileURL = tempURL
            startedAt = Date()
            ownsGateToken = true
            gateOwnedLocally = false
            sessionActivated = false
        }
        lock.unlock()

        if !stillCurrent {
            rec.stop()
            try? FileManager.default.removeItem(at: tempURL)
            throw CancellationError()
        }

        return StartedRecordingInfo(
            url: tempURL,
            activeInput: liveRouteDescriptor,
            activeInputDisplayName: activeInputDisplayName,
            availableInputs: descriptors,
            includedBluetoothHFP: includeBluetoothHFP,
            fallbackFromName: fallbackFromName
        )
    }

    private static func makeStartedRecorder(
        url: URL,
        primarySettings: [String: Any],
        fallbackSettings: [String: Any]
    ) throws -> AVAudioRecorder {
        let candidates = [primarySettings, fallbackSettings]
        var lastError: Error?
        for settings in candidates {
            try? FileManager.default.removeItem(at: url)
            do {
                let rec = try AVAudioRecorder(url: url, settings: settings)
                rec.isMeteringEnabled = true
                if rec.prepareToRecord(), rec.record(forDuration: Self.maxRecordingDurationSec) {
                    return rec
                }
            } catch {
                lastError = error
            }
        }
        try? FileManager.default.removeItem(at: url)
        if let lastError {
            throw lastError
        }
        throw NSError(
            domain: "RevueSpeech",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Could not start microphone recording."]
        )
    }

    func pollMeter() -> (isActive: Bool, level: Float) {
        lock.lock()
        let rec = recorder
        lock.unlock()
        guard let rec else { return (false, 0) }
        guard rec.isRecording else { return (false, 0) }
        rec.updateMeters()
        let db = rec.averagePower(forChannel: 0)
        // Map typical voice dB range [-55, -5] into [0, 1].
        let normalized = (db + 55.0) / 50.0
        return (true, min(1.0, max(0.0, normalized)))
    }

    func stopRecording() -> RecordedAudioClip? {
        detachAndStopRecorder(bumpGeneration: true)
    }

    private func detachAndStopRecorder(bumpGeneration: Bool) -> RecordedAudioClip? {
        lock.lock()
        if bumpGeneration {
            generation += 1
        }
        let rec = recorder
        let url = fileURL
        let started = startedAt
        let releaseGate = ownsGateToken
        recorder = nil
        fileURL = nil
        startedAt = nil
        ownsGateToken = false
        lock.unlock()

        let hadActive = (rec != nil || url != nil)
        let recordedDuration = rec?.currentTime ?? 0
        rec?.stop()
        if releaseGate {
            let becameIdle = DictationAudioSessionGate.shared.endRecording()
            if hadActive && becameIdle {
                try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            }
        } else if hadActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
        guard let url else { return nil }
        let elapsed = started.map { Date().timeIntervalSince($0) } ?? recordedDuration
        let effectiveDuration = recordedDuration > 0 ? recordedDuration : elapsed
        return RecordedAudioClip(url: url, durationSec: effectiveDuration)
    }

    func cancelAndCleanup() {
        if let clip = stopRecording() {
            try? FileManager.default.removeItem(at: clip.url)
        }
    }
}

private struct OnDeviceAppleSpeechResult: Sendable {
    let text: String
    let durationMs: Int64
}

/// Main-actor dictation controller: records compressed 16 kHz mono AAC audio on the iPad and
/// transcribes locally by default via Apple's system-managed on-device `SpeechAnalyzer`
/// (iOS/iPadOS 26+, matching T3 Code, with `SFSpeechRecognizer` fallback on older OS versions),
/// or via `revued`'s server-side Whisper daemon (`POST /v1/transcribe`) when selected in Settings.
@MainActor
final class SpeechDictationController: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var isStarting = false
    @Published private(set) var isTranscribing = false
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var activeInputName: String?
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?

    private nonisolated let pipeline = DictationRecordingPipeline()
    private var attemptID: Int = 0
    private var startTask: Task<Void, Never>?
    private var meterTask: Task<Void, Never>?
    private var appleSpeechPrepareTask: Task<Locale, Error>?
    private var transcribeTask: Task<Void, Never>?
    private var activeAPI: RevueAPIClient?
    private var activeContextualStrings: [String] = []
    private var activeInputUID: String?
    private var activeBackendDetail: String = ""
    private var isPreparingAppleSpeechAsset = false
    private var isDownloadingAppleSpeechAsset = false
    private var onTranscriptCallback: (@MainActor (String) -> Void)?

    deinit {
        pipeline.cancelAndCleanup()
    }

    func toggleRecording(
        api: RevueAPIClient? = nil,
        contextualStrings: [String],
        publishAudioLevel: Bool = true,
        onTranscript: @escaping @MainActor (String) -> Void
    ) {
        if isRecording {
            finishRecordingAndTranscribe()
            return
        }
        if isStarting || isTranscribing {
            stopRecording()
            return
        }

        attemptID += 1
        let attempt = attemptID
        isStarting = true
        activeInputName = nil
        errorMessage = nil
        activeAPI = api
        activeContextualStrings = contextualStrings
        onTranscriptCallback = onTranscript
        startTask?.cancel()
        startTask = Task { [weak self] in
            await self?.startRecording(
                attempt: attempt,
                contextualStrings: contextualStrings,
                publishAudioLevel: publishAudioLevel
            )
        }
    }

    func stopRecording() {
        attemptID += 1
        startTask?.cancel()
        startTask = nil
        meterTask?.cancel()
        meterTask = nil
        appleSpeechPrepareTask?.cancel()
        appleSpeechPrepareTask = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        pipeline.cancelAndCleanup()
        activeAPI = nil
        activeContextualStrings = []
        activeInputUID = nil
        activeBackendDetail = ""
        isPreparingAppleSpeechAsset = false
        isDownloadingAppleSpeechAsset = false
        onTranscriptCallback = nil
        isStarting = false
        isRecording = false
        isTranscribing = false
        audioLevel = 0
        activeInputName = nil
        statusMessage = nil
    }

    private func startRecording(attempt: Int, contextualStrings: [String], publishAudioLevel: Bool) async {
        statusMessage = "Requesting microphone permission..."

        let micGranted = await AVAudioApplication.requestRecordPermission()
        guard !Task.isCancelled, attempt == attemptID else { return }
        guard micGranted else {
            stopRecording()
            errorMessage = "Microphone permission denied. Enable it in Settings (or use the iPad keyboard mic)."
            return
        }

        let prefs = ReaderPreferencesStore.load()
        let preferredInput = prefs.dictationAudioInput
        if let preferredInput {
            statusMessage = "Connecting to \(preferredInput.displayName)..."
        } else {
            statusMessage = "Starting microphone..."
        }

        do {
            let pipelineRef = pipeline
            let started = try await Task.detached(priority: .userInitiated) {
                try pipelineRef.startRecording(preferredInput: preferredInput)
            }.value
            guard !Task.isCancelled, attempt == attemptID else {
                pipeline.cancelAndCleanup()
                return
            }
            isStarting = false
            isRecording = true
            activeInputUID = started.activeInput?.uid
            activeInputName = started.activeInputDisplayName
            DictationAudioInputManager.shared.updateLiveSnapshot(
                available: started.availableInputs,
                activeRoute: started.activeInput,
                includesBluetoothHFP: started.includedBluetoothHFP
            )

            appleSpeechPrepareTask?.cancel()
            appleSpeechPrepareTask = nil
            isPreparingAppleSpeechAsset = false
            isDownloadingAppleSpeechAsset = false

            let hintCount = min(contextualStrings.count, WhisperTranscriptHelper.maxHints)
            let backendDetail: String
            switch prefs.dictationBackendMode {
            case .onDeviceAppleSpeech:
                #if compiler(>=6.2)
                if #available(iOS 26.0, *), AppleSpeechEngine.isSpeechAnalyzerAvailable {
                    // Prepare Apple's system-managed speech asset in parallel while recording
                    // so transcription starts immediately when the user taps Stop.
                    isPreparingAppleSpeechAsset = true
                    let candidates = AppleSpeechEngine.defaultCandidateLocales()
                    let onPrepareFinished: @Sendable () -> Void = { [weak self] in
                        guard let self else { return }
                        Task { @MainActor in
                            guard self.attemptID == attempt else { return }
                            self.isPreparingAppleSpeechAsset = false
                            self.isDownloadingAppleSpeechAsset = false
                        }
                    }
                    let onAssetDownloadStarted: @Sendable () -> Void = { [weak self] in
                        guard let self else { return }
                        Task { @MainActor in
                            guard self.attemptID == attempt, self.isPreparingAppleSpeechAsset else { return }
                            self.isDownloadingAppleSpeechAsset = true
                            if self.isTranscribing {
                                self.statusMessage = "Downloading Apple Speech asset (one-time)..."
                            }
                        }
                    }
                    appleSpeechPrepareTask = Task.detached(priority: .userInitiated) {
                        defer { onPrepareFinished() }
                        return try await AppleSpeechEngine.prepare(
                            candidateLocales: candidates,
                            onAssetDownloadStarted: onAssetDownloadStarted
                        )
                    }
                }
                #endif
                backendDetail = "Apple Speech"
            case .serverWhisper:
                backendDetail = hintCount > 0
                    ? "server Whisper, \(hintCount) code symbols"
                    : "server Whisper"
            }

            activeBackendDetail = backendDetail
            statusMessage = DictationAudioInputResolver.listeningStatusMessage(
                activeInputName: started.activeInputDisplayName,
                fallbackFromName: started.fallbackFromName,
                backendDetail: backendDetail
            )
            startLevelMetering(attempt: attempt, publishAudioLevel: publishAudioLevel)
        } catch is CancellationError {
            return
        } catch {
            guard attempt == attemptID else { return }
            stopRecording()
            errorMessage = error.localizedDescription
        }
    }

    private func startLevelMetering(attempt: Int, publishAudioLevel: Bool) {
        meterTask?.cancel()
        let sleepNs: UInt64 = publishAudioLevel ? 65_000_000 : 250_000_000
        let minInterruptTicks = publishAudioLevel ? 6 : 2
        meterTask = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                guard let self, self.isRecording, self.attemptID == attempt else { return }
                let sample = self.pipeline.pollMeter()
                if publishAudioLevel {
                    self.audioLevel = sample.level
                }
                if let liveRoute = DictationAudioInputManager.shared.activeRouteInput,
                   liveRoute.uid != self.activeInputUID {
                    self.activeInputUID = liveRoute.uid
                    self.activeInputName = liveRoute.name
                    self.statusMessage = DictationAudioInputResolver.listeningStatusMessage(
                        activeInputName: liveRoute.name,
                        fallbackFromName: nil,
                        backendDetail: self.activeBackendDetail
                    )
                }
                // If iOS interrupts recording (call/Siri/lock) or max duration expires,
                // automatically transcribe whatever was recorded instead of staying stuck.
                if !sample.isActive && ticks >= minInterruptTicks {
                    self.finishRecordingAndTranscribe()
                    return
                }
                ticks += 1
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }

    private func finishRecordingAndTranscribe() {
        meterTask?.cancel()
        meterTask = nil
        let capturedAttempt = attemptID
        let hints = activeContextualStrings
        let callback = onTranscriptCallback
        let apiClient = activeAPI ?? RevueAPIClient()
        let prepareTask = appleSpeechPrepareTask
        appleSpeechPrepareTask = nil
        activeAPI = nil

        guard let clip = pipeline.stopRecording() else {
            prepareTask?.cancel()
            stopRecording()
            return
        }

        isRecording = false
        audioLevel = 0
        activeInputUID = nil
        activeInputName = nil
        activeBackendDetail = ""

        if clip.durationSec < 0.2 {
            prepareTask?.cancel()
            try? FileManager.default.removeItem(at: clip.url)
            onTranscriptCallback = nil
            activeContextualStrings = []
            statusMessage = "Recording too short — tap Dictate, speak, then tap Stop."
            return
        }

        let prefs = ReaderPreferencesStore.load()
        let backendMode = prefs.dictationBackendMode

        isTranscribing = true
        errorMessage = nil
        switch backendMode {
        case .onDeviceAppleSpeech:
            statusMessage = (isPreparingAppleSpeechAsset && isDownloadingAppleSpeechAsset)
                ? "Downloading Apple Speech asset (one-time)..."
                : "Transcribing on iPad (Apple Speech)..."
        case .serverWhisper:
            prepareTask?.cancel()
            isPreparingAppleSpeechAsset = false
            isDownloadingAppleSpeechAsset = false
            statusMessage = "Transcribing via server Whisper..."
        }

        let onAppleSpeechStatus: @Sendable (String) -> Void = { [weak self] nextStatus in
            guard let self else { return }
            Task { @MainActor in
                guard self.attemptID == capturedAttempt, self.isTranscribing else { return }
                if !nextStatus.hasPrefix("Downloading") {
                    self.isPreparingAppleSpeechAsset = false
                    self.isDownloadingAppleSpeechAsset = false
                }
                self.statusMessage = nextStatus
            }
        }

        transcribeTask?.cancel()
        transcribeTask = Task { [weak self] in
            defer { try? FileManager.default.removeItem(at: clip.url) }

            switch backendMode {
            case .onDeviceAppleSpeech:
                var appleErrorDescription: String?
                do {
                    let result = try await Self.transcribeWithAppleSpeech(
                        url: clip.url,
                        prepareTask: prepareTask,
                        contextualStrings: hints,
                        onStatus: onAppleSpeechStatus
                    )
                    guard !Task.isCancelled, let self, self.attemptID == capturedAttempt else { return }

                    self.isTranscribing = false
                    self.isPreparingAppleSpeechAsset = false
                    self.isDownloadingAppleSpeechAsset = false
                    self.onTranscriptCallback = nil
                    self.activeContextualStrings = []

                    let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.isEmpty {
                        self.statusMessage = "No speech detected."
                    } else {
                        callback?(cleaned)
                        let secs = String(format: "%.1fs", Double(result.durationMs) / 1000.0)
                        self.statusMessage = "Transcribed on iPad (Apple Speech, \(secs))"
                    }
                    return
                } catch is CancellationError {
                    if Task.isCancelled { return }
                    appleErrorDescription = "cancelled"
                } catch {
                    if Task.isCancelled { return }
                    appleErrorDescription = error.localizedDescription
                }

                // Fallback: Apple Speech unavailable or failed — try revued Server Whisper so the
                // user doesn't lose the recorded dictation clip.
                guard self?.attemptID == capturedAttempt else { return }
                self?.isPreparingAppleSpeechAsset = false
                self?.isDownloadingAppleSpeechAsset = false
                self?.statusMessage = "Apple Speech unavailable — trying server Whisper..."
                do {
                    let response = try await Self.transcribeWithServerWhisper(
                        apiClient: apiClient,
                        clipURL: clip.url,
                        hints: hints
                    )
                    guard !Task.isCancelled, let self, self.attemptID == capturedAttempt else { return }

                    self.isTranscribing = false
                    self.onTranscriptCallback = nil
                    self.activeContextualStrings = []

                    let cleaned = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.isEmpty {
                        self.statusMessage = "No speech detected."
                    } else {
                        callback?(cleaned)
                        let timeSuffix = Self.formatDurationSuffix(ms: response.durationMs)
                        self.statusMessage = "Apple Speech unavailable — transcribed via server Whisper\(timeSuffix)"
                    }
                } catch is CancellationError {
                    return
                } catch let serverError {
                    if (serverError as? URLError)?.code == .cancelled || Task.isCancelled {
                        return
                    }
                    guard let self, self.attemptID == capturedAttempt else { return }
                    self.isTranscribing = false
                    self.onTranscriptCallback = nil
                    self.activeContextualStrings = []
                    self.statusMessage = nil
                    if let appleErrorDescription, !appleErrorDescription.isEmpty {
                        self.errorMessage = "Dictation failed (Apple Speech: \(appleErrorDescription); server: \(serverError.localizedDescription))"
                    } else {
                        self.errorMessage = "Dictation failed: \(serverError.localizedDescription)"
                    }
                }

            case .serverWhisper:
                do {
                    let response = try await Self.transcribeWithServerWhisper(
                        apiClient: apiClient,
                        clipURL: clip.url,
                        hints: hints
                    )
                    guard !Task.isCancelled, let self, self.attemptID == capturedAttempt else { return }

                    self.isTranscribing = false
                    self.onTranscriptCallback = nil
                    self.activeContextualStrings = []

                    let cleaned = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.isEmpty {
                        self.statusMessage = "No speech detected."
                    } else {
                        callback?(cleaned)
                        let timeSuffix = Self.formatDurationSuffix(ms: response.durationMs)
                        self.statusMessage = "Transcribed via server Whisper\(timeSuffix)"
                    }
                    return
                } catch is CancellationError {
                    return
                } catch let serverError {
                    if (serverError as? URLError)?.code == .cancelled || Task.isCancelled {
                        return
                    }
                    guard self?.attemptID == capturedAttempt else { return }

                    // Fallback: Server Whisper unreachable — try on-device Apple Speech on the
                    // already-recorded clip so the user does not have to re-dictate.
                    self?.statusMessage = "Server Whisper unavailable — trying Apple Speech..."
                    do {
                        let result = try await Self.transcribeWithAppleSpeech(
                            url: clip.url,
                            prepareTask: nil,
                            contextualStrings: hints,
                            onStatus: nil
                        )
                        guard !Task.isCancelled, let self, self.attemptID == capturedAttempt else { return }

                        self.isTranscribing = false
                        self.onTranscriptCallback = nil
                        self.activeContextualStrings = []

                        let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if cleaned.isEmpty {
                            self.statusMessage = "No speech detected (Apple Speech fallback)."
                        } else {
                            callback?(cleaned)
                            self.statusMessage = "Server Whisper unavailable — transcribed with Apple Speech"
                        }
                        return
                    } catch is CancellationError {
                        if Task.isCancelled { return }
                    } catch {
                        // Fall through to surface the primary server Whisper error.
                    }

                    guard let self, self.attemptID == capturedAttempt else { return }
                    self.isTranscribing = false
                    self.onTranscriptCallback = nil
                    self.activeContextualStrings = []
                    self.statusMessage = nil
                    self.errorMessage = "Server Whisper failed: \(serverError.localizedDescription)"
                }
            }
        }
    }

    private nonisolated static func formatDurationSuffix(ms: Int64?) -> String {
        guard let ms, ms > 0 else { return "" }
        return " (\(String(format: "%.1fs", Double(ms) / 1000.0)))"
    }

    private nonisolated static func transcribeWithServerWhisper(
        apiClient: RevueAPIClient,
        clipURL: URL,
        hints: [String]
    ) async throws -> RevueAPIClient.TranscribeResponse {
        let audioData = try Data(contentsOf: clipURL)
        guard !audioData.isEmpty else {
            throw NSError(
                domain: "RevueSpeech",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Recorded audio was empty."]
            )
        }
        return try await apiClient.transcribeAudio(
            audioData: audioData,
            filename: clipURL.lastPathComponent,
            hints: hints,
            language: "en"
        )
    }

    /// Runs on-device Apple Speech transcription: uses iOS/iPadOS 26+ `SpeechAnalyzer`
    /// (`AppleSpeechEngine`) when available, falling back cleanly to on-device `SFSpeechRecognizer`
    /// on iOS 17–25 or devices where `SpeechTranscriber` is unavailable.
    private nonisolated static func transcribeWithAppleSpeech(
        url: URL,
        prepareTask: Task<Locale, Error>?,
        contextualStrings: [String],
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> OnDeviceAppleSpeechResult {
        try Task.checkCancellation()
        let started = Date()

        #if compiler(>=6.2)
        if #available(iOS 26.0, *), AppleSpeechEngine.isSpeechAnalyzerAvailable {
            do {
                let locale: Locale
                if let prepareTask {
                    locale = try await withTaskCancellationHandler {
                        try await prepareTask.value
                    } onCancel: {
                        prepareTask.cancel()
                    }
                } else {
                    locale = try await AppleSpeechEngine.prepare(
                        onAssetDownloadStarted: {
                            onStatus?("Downloading Apple Speech asset (one-time)...")
                        }
                    )
                }
                try Task.checkCancellation()
                onStatus?("Transcribing on iPad (Apple Speech)...")
                let text = try await AppleSpeechEngine.transcribe(fileURL: url, locale: locale)
                let durationMs = max(1, Int64((Date().timeIntervalSince(started) * 1000.0).rounded()))
                return OnDeviceAppleSpeechResult(text: text, durationMs: durationMs)
            } catch is CancellationError {
                throw CancellationError()
            } catch AppleSpeechEngine.Failure.unavailable, AppleSpeechEngine.Failure.unsupportedLocale(_) {
                // Fall through to legacy SFSpeechRecognizer below.
            } catch {
                // If SpeechAnalyzer failed unexpectedly, try legacy SFSpeechRecognizer once before failing.
                if let legacy = await transcribeFileWithLegacyAppleSpeech(url: url, contextualStrings: contextualStrings) {
                    let durationMs = max(1, Int64((Date().timeIntervalSince(started) * 1000.0).rounded()))
                    return OnDeviceAppleSpeechResult(text: legacy, durationMs: durationMs)
                }
                try Task.checkCancellation()
                throw error
            }
        }
        #endif

        prepareTask?.cancel()
        if let legacy = await transcribeFileWithLegacyAppleSpeech(url: url, contextualStrings: contextualStrings) {
            let durationMs = max(1, Int64((Date().timeIntervalSince(started) * 1000.0).rounded()))
            return OnDeviceAppleSpeechResult(text: legacy, durationMs: durationMs)
        }
        try Task.checkCancellation()
        throw NSError(
            domain: "RevueSpeech",
            code: 5,
            userInfo: [NSLocalizedDescriptionKey: "On-device Apple Speech is unavailable or not authorized."]
        )
    }

    private nonisolated static func transcribeFileWithLegacyAppleSpeech(
        url: URL,
        contextualStrings: [String]
    ) async -> String? {
        guard !Task.isCancelled else { return nil }
        let authStatus = await requestSpeechAuthorization()
        guard !Task.isCancelled, authStatus == .authorized else { return nil }

        let preferred = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        let recognizer: SFSpeechRecognizer?
        if let preferred, preferred.isAvailable {
            recognizer = preferred
        } else if let current = SFSpeechRecognizer(locale: Locale.current), current.isAvailable {
            recognizer = current
        } else {
            recognizer = nil
        }
        guard let recognizer else { return nil }

        let cancelHandle = LockedSpeechCancelHandle()
        return try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                let once = ContinuationOnce(continuation)
                let latest = LockedString()

                let request = SFSpeechURLRecognitionRequest(url: url)
                request.shouldReportPartialResults = false
                request.taskHint = .dictation
                request.addsPunctuation = true
                if !contextualStrings.isEmpty {
                    request.contextualStrings = contextualStrings
                }
                if recognizer.supportsOnDeviceRecognition {
                    request.requiresOnDeviceRecognition = true
                }

                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let result {
                        latest.set(result.bestTranscription.formattedString)
                        if result.isFinal {
                            once.resume(returning: result.bestTranscription.formattedString)
                            return
                        }
                    }
                    if let error {
                        let partial = latest.get()
                        if !partial.isEmpty {
                            once.resume(returning: partial)
                        } else {
                            once.resume(throwing: error)
                        }
                    }
                }
                cancelHandle.bind(task: task, once: once)
            }
        } onCancel: {
            cancelHandle.cancel()
        }
    }

    private nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status)
            }
        }
    }
}
