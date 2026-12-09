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
