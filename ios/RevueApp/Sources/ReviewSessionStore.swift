import Combine
import Foundation
import RevueCore
import UIKit

/// Persists the active live review session in UserDefaults so switching away from Revue
/// or iPadOS cold-restarting the app resumes seamlessly on the same review, commit, and Q&A thread.
enum ReviewSessionStore {
    static let activeSessionKey = "revue.activeSession.v1"

    static func load(from defaults: UserDefaults = .standard) -> ReviewSessionSnapshot? {
        guard let data = defaults.data(forKey: activeSessionKey) else {
            return nil
        }
        return try? JSONDecoder().decode(ReviewSessionSnapshot.self, from: data)
    }

    static func save(
        reviewId: String,
        commitSha: String?,
        activeQuestionId: String?,
        serverURL: String,
        to defaults: UserDefaults = .standard
    ) {
        let trimmedId = reviewId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return }
        let cleanCommit = commitSha?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanQuestion = activeQuestionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let snap = ReviewSessionSnapshot(
            reviewId: trimmedId,
            commitSha: (cleanCommit?.isEmpty == false) ? cleanCommit : nil,
            activeQuestionId: (cleanQuestion?.isEmpty == false) ? cleanQuestion : nil,
            serverURL: serverURL,
            updatedAtEpochSec: Date().timeIntervalSince1970
        )
        if let data = try? JSONEncoder().encode(snap) {
            defaults.set(data, forKey: activeSessionKey)
        }
    }

    static func clear(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: activeSessionKey)
    }
}

/// Persists per-server Review Queue ordering, pinned branches, and settled reviews in UserDefaults.
enum ReviewQueueStore {
    private static let keyPrefix = "revue.reviewQueue.v1."

    private static func storageKey(for serverURL: String) -> String {
        keyPrefix + ReviewSessionContinuity.normalizeServerURL(serverURL)
    }

    static func load(
        for serverURL: String,
        from defaults: UserDefaults = .standard
    ) -> ReviewQueueState {
        guard let data = defaults.data(forKey: storageKey(for: serverURL)),
              let state = try? JSONDecoder().decode(ReviewQueueState.self, from: data) else {
            return ReviewQueueState()
        }
        return state
    }

    static func save(
        _ state: ReviewQueueState,
        for serverURL: String,
        to defaults: UserDefaults = .standard
    ) {
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: storageKey(for: serverURL))
        }
    }
}

/// Swift 6 strict-concurrency-safe wrapper around UIApplication background execution tasks.
/// Keeps outgoing agent launch POST requests alive if the reviewer immediately switches apps.
@MainActor
enum RevueBackgroundTask {
    @MainActor
    private final class Token {
        private var identifier: UIBackgroundTaskIdentifier = .invalid

        init(name: String) {
            self.identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                Task { @MainActor in
                    self?.end()
                }
            }
        }

        func end() {
            guard identifier != .invalid else { return }
            let id = identifier
            identifier = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    static func run<T: Sendable>(
        name: String,
        operation: @MainActor () async throws -> T
    ) async rethrows -> T {
        let token = Token(name: name)
        defer { token.end() }
        return try await operation()
    }
}

/// Reliable UIKit-backed foreground/background lifecycle observer for SwiftUI views hosted inside
/// UIKit-presented `UIHostingController` modals (where `@Environment(\.scenePhase)` is not
/// reliably delivered across app switches or iPadOS Stage Manager / Split View focus changes).
@MainActor
final class AppForegroundObserver: ObservableObject {
    static let shared = AppForegroundObserver()

    @Published private(set) var state: AppForegroundSyncState
    private var tokens: [NSObjectProtocol] = []

    var isForeground: Bool { state.isForeground }
    var foregroundGeneration: Int { state.foregroundGeneration }

    private init() {
        let initialForeground = UIApplication.shared.applicationState != .background
        self.state = AppForegroundSyncState(isForeground: initialForeground)

        let center = NotificationCenter.default
        tokens.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AppForegroundObserver.shared.handleWillResignActive()
            }
        })
        tokens.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AppForegroundObserver.shared.handleDidEnterBackground()
            }
        })
        tokens.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AppForegroundObserver.shared.handleWillEnterForeground()
            }
        })
        tokens.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AppForegroundObserver.shared.handleDidBecomeActive()
            }
        })
    }

    private func handleWillResignActive() {
        state.handleWillResignActive()
    }

    private func handleDidEnterBackground() {
        state.handleDidEnterBackground()
    }

    private func handleWillEnterForeground() {
        if state.handleWillEnterForeground() {
            URLSession.shared.flush {}
        }
    }

    private func handleDidBecomeActive() {
        if state.handleDidBecomeActive() {
            URLSession.shared.flush {}
        }
    }
}

/// Live one-way bridge allowing `ReviewShellViewController` to push freshly synced Q&A threads
/// and edit jobs into an already-open `AgentQuestionSheetView` modal without dismissing it.
@MainActor
final class QuestionSheetLiveBridge: ObservableObject {
    @Published private(set) var questions: [AgentQuestion]
    @Published private(set) var editJobs: [AgentEditJob]
    @Published private(set) var syncVersion: Int = 0

    init(questions: [AgentQuestion] = [], editJobs: [AgentEditJob] = []) {
        self.questions = questions
        self.editJobs = editJobs
    }

    func publish(questions: [AgentQuestion], editJobs: [AgentEditJob]) {
        var changed = false
        if self.questions != questions {
            self.questions = questions
            changed = true
        }
        if self.editJobs != editJobs {
            self.editJobs = editJobs
            changed = true
        }
        if changed {
            syncVersion += 1
        }
    }
}
