import AVFoundation
import Combine
import Foundation
import Speech

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}

/// Non-isolated audio/speech pipeline isolating AVAudioEngine's real-time audio thread
/// from Swift 6 @MainActor state.
private final class SpeechAudioPipeline: @unchecked Sendable {
    private let lock = NSLock()
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var activeSessionID: Int = 0

    func start(
        contextualStrings: [String],
        onTranscript: @escaping @Sendable (Int, String, Bool) -> Void,
        onLevel: @escaping @Sendable (Int, Float) -> Void,
        onError: @escaping @Sendable (Int, String) -> Void
    ) throws -> Int {
        stop()

        let preferred = SFSpeechRecognizer(locale: Locale.current)
        let recognizer: SFSpeechRecognizer?
        if let preferred, preferred.isAvailable {
            recognizer = preferred
        } else if let fallback = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), fallback.isAvailable {
            recognizer = fallback
        } else {
            recognizer = preferred ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        }
        guard let recognizer else {
            throw NSError(
                domain: "RevueSpeech",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Speech recognizer is unavailable for this locale."]
            )
        }
        guard recognizer.isAvailable else {
            throw NSError(
                domain: "RevueSpeech",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Speech recognition is temporarily unavailable."]
            )
        }

        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.record, mode: .measurement, options: [.duckOthers])
        try audioSession.setActive(true, options: [.notifyOthersOnDeactivation])

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            try? audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
            throw NSError(
                domain: "RevueSpeech",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input format detected."]
            )
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        if !contextualStrings.isEmpty {
            request.contextualStrings = contextualStrings
        }
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        lock.lock()
        activeSessionID += 1
        let sessionID = activeSessionID
        audioEngine = engine
        recognitionRequest = request
        lock.unlock()

        let requestBox = UncheckedBox(value: request)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            requestBox.value.append(buffer)
            if let channelData = buffer.floatChannelData?[0] {
                let frameCount = Int(buffer.frameLength)
                if frameCount > 0 {
                    var sumSquares: Float = 0
                    let strideStep = max(1, frameCount / 128)
                    var samples = 0
                    var i = 0
                    while i < frameCount {
                        let sample = channelData[i]
                        sumSquares += sample * sample
                        samples += 1
                        i += strideStep
                    }
                    let rms = sqrt(sumSquares / Float(max(1, samples)))
                    let level = min(1.0, max(0.0, rms * 6.0))
                    onLevel(sessionID, level)
                }
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            try? audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
            lock.lock()
            audioEngine = nil
            recognitionRequest = nil
            lock.unlock()
            throw error
        }

        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                let isFinal = result.isFinal
                onTranscript(sessionID, text, isFinal)
            }
            if let error {
                let nsErr = error as NSError
                // Ignore benign cancellation codes emitted during normal stop.
                let isBenign = (nsErr.domain == "kAFAssistantErrorDomain" && (nsErr.code == 216 || nsErr.code == 203 || nsErr.code == 1110))
                if !isBenign {
                    onError(sessionID, error.localizedDescription)
                }
            }
        }

        lock.lock()
        if activeSessionID == sessionID {
            recognitionTask = task
        } else {
            task.cancel()
        }
        lock.unlock()

        return sessionID
    }

    func stop() {
        lock.lock()
        activeSessionID += 1
        let engine = audioEngine
        let request = recognitionRequest
        let task = recognitionTask
        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        lock.unlock()

        let hadActiveSession = (engine != nil || request != nil || task != nil)
        if let engine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        task?.cancel()
        if hadActiveSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }
}

/// Main-actor controller powering the iPadOS speech-to-text button inside the line comment composer.
@MainActor
final class SpeechDictationController: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var isStarting = false
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?

    private nonisolated let pipeline = SpeechAudioPipeline()
    private var currentSessionID: Int = 0
    private var startAttemptID: Int = 0
    private var onTranscriptCallback: ((String) -> Void)?

    deinit {
        pipeline.stop()
    }

    func toggleRecording(
        contextualStrings: [String],
        onTranscript: @escaping (String) -> Void
    ) {
        if isRecording || isStarting {
            stopRecording()
            return
        }
        startAttemptID += 1
        let attempt = startAttemptID
        isStarting = true
        onTranscriptCallback = onTranscript
        Task { [weak self] in
            await self?.startRecording(attempt: attempt, contextualStrings: contextualStrings)
        }
    }

    func stopRecording() {
        startAttemptID += 1
        pipeline.stop()
        currentSessionID = 0
        onTranscriptCallback = nil
        isStarting = false
        isRecording = false
        audioLevel = 0
        statusMessage = nil
    }

    private func startRecording(attempt: Int, contextualStrings: [String]) async {
        errorMessage = nil
        statusMessage = "Requesting mic & speech permissions..."

        let speechStatus = await Self.requestSpeechAuthorization()
        guard attempt == startAttemptID else { return }
        guard speechStatus == .authorized else {
            isStarting = false
            statusMessage = nil
            onTranscriptCallback = nil
            errorMessage = "Speech recognition permission denied. Enable it in Settings (or use the iPad keyboard mic)."
            return
        }

        let micGranted = await AVAudioApplication.requestRecordPermission()
        guard attempt == startAttemptID else { return }
        guard micGranted else {
            isStarting = false
            statusMessage = nil
            onTranscriptCallback = nil
            errorMessage = "Microphone permission denied. Enable it in Settings (or use the iPad keyboard mic)."
            return
        }

        do {
            let sessionID = try pipeline.start(
                contextualStrings: contextualStrings,
                onTranscript: { @Sendable [weak self] sid, text, isFinal in
                    Task { @MainActor [weak self] in
                        guard let self, self.isRecording, self.currentSessionID == sid else { return }
                        self.onTranscriptCallback?(text)
                        if isFinal {
                            self.stopRecording()
                        }
                    }
                },
                onLevel: { @Sendable [weak self] sid, level in
                    Task { @MainActor [weak self] in
                        guard let self, self.isRecording, self.currentSessionID == sid else { return }
                        self.audioLevel = level
                    }
                },
                onError: { @Sendable [weak self] sid, message in
                    Task { @MainActor [weak self] in
                        guard let self, self.isRecording, self.currentSessionID == sid else { return }
                        self.stopRecording()
                        self.errorMessage = message
                    }
                }
            )
            guard attempt == startAttemptID else {
                pipeline.stop()
                return
            }
            currentSessionID = sessionID
            isStarting = false
            isRecording = true
            statusMessage = contextualStrings.isEmpty
                ? "Listening..."
                : "Listening (biased for \(min(contextualStrings.count, 80)) code symbols)..."
        } catch {
            stopRecording()
            errorMessage = error.localizedDescription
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
