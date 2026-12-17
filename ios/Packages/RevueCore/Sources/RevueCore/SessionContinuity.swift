import Foundation

/// Lightweight snapshot of the user's active live review session so switching apps
/// or iPadOS cold-restarting Revue resumes seamlessly on the same review, commit,
/// and Ask AI thread without losing running or recently finished agents.
public struct ReviewSessionSnapshot: Codable, Equatable, Sendable {
    public let reviewId: String
    public let commitSha: String?
    public let activeQuestionId: String?
    public let serverURL: String
    public let updatedAtEpochSec: Double

    public init(
        reviewId: String,
        commitSha: String? = nil,
        activeQuestionId: String? = nil,
        serverURL: String,
        updatedAtEpochSec: Double
    ) {
        self.reviewId = reviewId
        self.commitSha = commitSha
        self.activeQuestionId = activeQuestionId
        self.serverURL = serverURL
        self.updatedAtEpochSec = updatedAtEpochSec
    }
}

public enum ReviewSessionContinuity {
    public static let defaultMaxRestoreAgeSec: Double = 7 * 24 * 60 * 60
    public static let defaultRecentFinishWindowSec: Double = 30 * 60

    public static func normalizeServerURL(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }

    public static func isRestorable(
        snapshot: ReviewSessionSnapshot,
        currentServerURL: String,
        nowEpochSec: Double,
        maxAgeSec: Double = defaultMaxRestoreAgeSec
    ) -> Bool {
        guard !snapshot.reviewId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        guard normalizeServerURL(snapshot.serverURL) == normalizeServerURL(currentServerURL) else {
            return false
        }
        let age = nowEpochSec - snapshot.updatedAtEpochSec
        return age >= -60 && age <= maxAgeSec
    }

    /// Resolves which commit index to restore when reopening a review, following
    /// succeeded agent edits if the saved commit was rewritten while the app was closed.
    public static func resolveRestoredCommitIndex(
        commitSHAs: [String],
        savedCommitSha: String?,
        recentEditJobs: [AgentEditJob]
    ) -> Int? {
        guard let rawSaved = savedCommitSha?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSaved.isEmpty else {
            return nil
        }
        if let direct = commitSHAs.firstIndex(of: rawSaved) {
            return direct
        }

        // Follow succeeded rewrites oldest-to-newest in case one or more edits landed while closed.
        let succeeded = recentEditJobs
            .filter { $0.status == "succeeded" && ($0.newCommitSha?.isEmpty == false) }
            .sorted { $0.createdAt < $1.createdAt }

        var tracked = rawSaved
        for _ in 0..<8 {
            if let rewrite = succeeded.first(where: { $0.targetSha == tracked }),
               let nextSha = rewrite.newCommitSha,
               !nextSha.isEmpty,
               nextSha != tracked {
                tracked = nextSha
                if let idx = commitSHAs.firstIndex(of: tracked) {
                    return idx
                }
            } else {
                break
            }
        }
        return nil
    }

    public static func resolveRestoredCommitIndex(
        commits: [CommitWithState],
        previous: CommitWithState,
        recentEditJobs: [AgentEditJob]
    ) -> Int? {
        if let index = resolveRestoredCommitIndex(
            commitSHAs: commits.map(\.sha),
            savedCommitSha: previous.sha,
            recentEditJobs: recentEditJobs
        ) {
            return index
        }
        // Rebasing descendants can change their SHAs without a job targeting them.
        if !previous.commitKey.isEmpty,
           let keyMatch = commits.firstIndex(where: { $0.commitKey == previous.commitKey }) {
            return keyMatch
        }
        // External amends or reorders change both SHA and commitKey; follow a unique subject match.
        let trimmedSubject = previous.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSubject.isEmpty {
            let subjectMatches = commits.indices.filter {
                commits[$0].subject.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedSubject
            }
            if subjectMatches.count == 1 {
                return subjectMatches[0]
            }
        }
        return nil
    }

    /// Parses an RFC3339 / ISO8601 timestamp string (with or without fractional seconds
    /// and with `Z` or `±HH:MM` offset) into Unix epoch seconds using pure Swift integer math.
    public static func parseISO8601EpochSec(_ raw: String?) -> Double? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.count >= 20 else {
            return nil
        }
        let bytes = Array(trimmed.utf8)
        func digit(_ idx: Int) -> Int? {
            guard idx < bytes.count else { return nil }
            let b = bytes[idx]
            guard b >= 48 && b <= 57 else { return nil }
            return Int(b - 48)
        }
        func parseInt(_ start: Int, _ len: Int) -> Int? {
            var val = 0
            for i in 0..<len {
                guard let d = digit(start + i) else { return nil }
                val = val * 10 + d
            }
            return val
        }
        guard bytes[4] == 45, bytes[7] == 45,
              (bytes[10] == 84 || bytes[10] == 116 || bytes[10] == 32),
              bytes[13] == 58, bytes[16] == 58 else {
            return nil
        }
        guard let year = parseInt(0, 4),
              let month = parseInt(5, 2), (1...12).contains(month),
              let day = parseInt(8, 2), (1...31).contains(day),
              let hour = parseInt(11, 2), (0...23).contains(hour),
              let minute = parseInt(14, 2), (0...59).contains(minute),
              let second = parseInt(17, 2), (0...60).contains(second) else {
            return nil
        }

        var idx = 19
        var frac = 0.0
        if idx < bytes.count && bytes[idx] == 46 {
            idx += 1
            var scale = 0.1
            var sawDigit = false
            while idx < bytes.count, let d = digit(idx) {
                sawDigit = true
                frac += Double(d) * scale
                scale *= 0.1
                idx += 1
            }
            guard sawDigit else { return nil }
        }

        guard idx < bytes.count else { return nil }
        var tzOffsetSec = 0
        let tzChar = bytes[idx]
        if tzChar == 90 || tzChar == 122 { // 'Z' or 'z'
            guard idx + 1 == bytes.count else { return nil }
        } else if tzChar == 43 || tzChar == 45 { // '+' or '-'
            let sign = (tzChar == 43) ? 1 : -1
            guard idx + 6 == bytes.count, bytes[idx + 3] == 58,
                  let tzH = parseInt(idx + 1, 2), (0...23).contains(tzH),
                  let tzM = parseInt(idx + 4, 2), (0...59).contains(tzM) else {
                return nil
            }
            tzOffsetSec = sign * (tzH * 3600 + tzM * 60)
        } else {
            return nil
        }

        // Howard Hinnant's days_from_civil (days since 1970-01-01).
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468

        let totalSec = Double(days) * 86400.0 + Double(hour * 3600 + minute * 60 + second - tzOffsetSec) + frac
        return totalSec
    }

    /// Returns whether a completed/failed edit or question finished recently enough to highlight
    /// in the top status banner when reopening a review after an app restart.
    public static func shouldSurfaceRecentCompletion(
        status: String,
        completedAtISO: String?,
        updatedAtISO: String?,
        nowEpochSec: Double,
        windowSec: Double = defaultRecentFinishWindowSec
    ) -> Bool {
        guard status == "succeeded" || status == "failed" else {
            return false
        }
        guard let ts = parseISO8601EpochSec(completedAtISO) ?? parseISO8601EpochSec(updatedAtISO) else {
            return false
        }
        let age = nowEpochSec - ts
        return age >= -60 && age <= windowSec
    }
}

/// Pure-Swift exponential backoff helper shared by polling loops so transient Tailscale / server
/// outages back off cleanly instead of spinning the iPad radio and CPU every second.
public enum PollBackoffPolicy {
    public static func delayNanoseconds(
        baseNs: UInt64,
        consecutiveFailures: Int,
        maxNs: UInt64 = 15_000_000_000
    ) -> UInt64 {
        let clampedBase = max(UInt64(100_000_000), baseNs)
        let clampedMax = max(clampedBase, maxNs)
        guard consecutiveFailures > 0 else {
            return clampedBase
        }
        let shift = min(consecutiveFailures, 6)
        var delay = clampedBase
        for _ in 0..<shift {
            let (doubled, overflow) = delay.multipliedReportingOverflow(by: 2)
            if overflow || doubled >= clampedMax {
                return clampedMax
            }
            delay = doubled
        }
        return min(delay, clampedMax)
    }
}

/// Pure-Swift foreground/background lifecycle state machine for polling views and UIKit
/// controllers (especially SwiftUI sheets hosted inside UIKit-presented `UIHostingController`
/// modals where `@Environment(\.scenePhase)` is not reliably delivered across app switches or
/// iPadOS Stage Manager / Split View focus changes).
public struct AppForegroundSyncState: Equatable, Sendable {
    public private(set) var isForeground: Bool
    public private(set) var needsForegroundResync: Bool
    public private(set) var foregroundGeneration: Int

    public init(isForeground: Bool = true) {
        self.isForeground = isForeground
        self.needsForegroundResync = !isForeground
        self.foregroundGeneration = 0
    }

    /// Marks that returning to active should trigger a fresh sync, without cancelling active
    /// polling yet (so Split View / transient system overlays keep updating smoothly).
    public mutating func handleWillResignActive() {
        needsForegroundResync = true
    }

    /// Pauses foreground polling immediately while backgrounded so views do not spin or sit
    /// on suspended sockets.
    public mutating func handleDidEnterBackground() {
        isForeground = false
        needsForegroundResync = true
    }

    /// Resumes foreground polling and bumps `foregroundGeneration` once so suspended sockets
    /// are cancelled and an immediate fresh sync runs.
    @discardableResult
    public mutating func handleWillEnterForeground() -> Bool {
        let shouldResync = !isForeground || needsForegroundResync
        isForeground = true
        needsForegroundResync = false
        if shouldResync {
            foregroundGeneration += 1
        }
        return shouldResync
    }

    /// Coalesces with an immediately preceding `handleWillEnterForeground()` while catching
    /// Stage Manager / Split View / app-switcher focus returns that never entered background.
    @discardableResult
    public mutating func handleDidBecomeActive() -> Bool {
        let shouldResync = !isForeground || needsForegroundResync
        isForeground = true
        needsForegroundResync = false
        if shouldResync {
            foregroundGeneration += 1
        }
        return shouldResync
    }
}

/// Decides whether an out-of-band `AgentQuestion` snapshot (pushed from the parent review
/// controller on foreground sync or polling) should replace the currently displayed thread
/// inside an open Ask AI sheet, preventing stale responses from clobbering a newer follow-up.
public enum QuestionSyncMerge {
    public static func shouldAdopt(current: AgentQuestion, incoming: AgentQuestion) -> Bool {
        guard current.id == incoming.id, current != incoming else {
            return false
        }

        let currentTs = ReviewSessionContinuity.parseISO8601EpochSec(current.updatedAt)
        let incomingTs = ReviewSessionContinuity.parseISO8601EpochSec(incoming.updatedAt)
        if let currentTs, let incomingTs {
            if incomingTs < currentTs {
                return false
            }
            if incomingTs > currentTs {
                return true
            }
        }

        if incoming.turns.count < current.turns.count {
            return false
        }
        if incoming.turns.count > current.turns.count {
            return true
        }

        let incomingByID = Dictionary(
            incoming.turns.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        var anyAdvanced = false
        for curTurn in current.turns {
            guard let incTurn = incomingByID[curTurn.id] else {
                if !curTurn.isQueued {
                    return false
                }
                continue
            }
            let curRank = turnLifecycleRank(curTurn.status)
            let incRank = turnLifecycleRank(incTurn.status)
            if incRank < curRank {
                return false
            }
            if incRank > curRank {
                anyAdvanced = true
            }
            let curHasAnswer = (curTurn.answer?.isEmpty == false)
            let incHasAnswer = (incTurn.answer?.isEmpty == false)
            if curHasAnswer && !incHasAnswer {
                return false
            }
            if !curHasAnswer && incHasAnswer {
                anyAdvanced = true
            }
            if curTurn.isRunning && incTurn.isRunning {
                if incTurn.progress.count < curTurn.progress.count {
                    return false
                }
                if incTurn.progress.count > curTurn.progress.count {
                    anyAdvanced = true
                }
            }
        }
        if anyAdvanced {
            return true
        }

        if incoming.completedAnswerCount < current.completedAnswerCount {
            return false
        }
        if incoming.completedAnswerCount > current.completedAnswerCount {
            return true
        }

        if current.isRunning && incoming.isRunning && incoming.progress.count < current.progress.count {
            return false
        }

        return true
    }

    private static func turnLifecycleRank(_ status: String) -> Int {
        switch status {
        case "queued": return 0
        case "running": return 1
        case "succeeded", "failed", "cancelled": return 2
        default: return 1
        }
    }
}

/// Pure-Swift staleness detection comparing a loaded `ReviewDetail` against a live server
/// `ReviewSummary` (from `GET /v1/reviews`) so external git rewrites, rebases, pushes,
/// or compare-ref updates trigger an in-place reader reload without feedback loops.
public enum ReviewDetailSync {
    private static func normalizedOptional(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Returns `true` when `summary` reflects a live server branch, compare-target, or push-metadata
    /// change compared to `detail`.
    /// - Note: `summary.commitCount == 0` is intentionally ignored for commit-count comparison because
    ///   `LoadReview` falls back to showing the latest 5 commits when a branch is 0 commits ahead of base.
    /// - Note: Decision counts (`approved`/`rejected`) are intentionally excluded because in-reader
    ///   decisions mutate local `ReviewState` without rewriting `ReviewDetail`.
    public static func needsReload(detail: ReviewDetail, summary: ReviewSummary) -> Bool {
        guard detail.id == summary.id else { return false }

        let summaryHead = summary.headSha.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summaryHead.isEmpty && summaryHead != detail.headSha {
            return true
        }
        if summary.commitCount > 0 && summary.commitCount != detail.commits.count {
            return true
        }
        if normalizedOptional(summary.compareRef) != normalizedOptional(detail.compareRef)
            || normalizedOptional(summary.compareSha) != normalizedOptional(detail.compareSha) {
            return true
        }
        if let push = detail.push {
            if normalizedOptional(summary.lastPushedSha) != normalizedOptional(push.lastPushedSha) {
                return true
            }
            let summaryPR = (summary.prNumber ?? 0) > 0 ? summary.prNumber : nil
            let detailPR = (push.prNumber ?? 0) > 0 ? push.prNumber : nil
            if summaryPR != detailPR {
                return true
            }
            if summaryPR != nil && normalizedOptional(summary.prState) != normalizedOptional(push.prState) {
                return true
            }
        }
        return false
    }
}
