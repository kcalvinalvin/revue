import Foundation

// MARK: - Review Registration Wire Model

public struct RegisteredReviewEntry: Codable, Equatable, Sendable {
    public let id: String
    public let repoName: String
    public let repoPath: String
    public let branch: String
    public let baseRef: String
    public let updatedAt: String
    public let compareRef: String?
    public let compareSha: String?

    public init(
        id: String,
        repoName: String,
        repoPath: String,
        branch: String,
        baseRef: String,
        updatedAt: String = "",
        compareRef: String? = nil,
        compareSha: String? = nil
    ) {
        self.id = id
        self.repoName = repoName
        self.repoPath = repoPath
        self.branch = branch
        self.baseRef = baseRef
        self.updatedAt = updatedAt
        self.compareRef = compareRef
        self.compareSha = compareSha
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.repoName = try c.decodeIfPresent(String.self, forKey: .repoName) ?? ""
        self.repoPath = try c.decodeIfPresent(String.self, forKey: .repoPath) ?? ""
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch) ?? ""
        self.baseRef = try c.decodeIfPresent(String.self, forKey: .baseRef) ?? ""
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        self.compareRef = try c.decodeIfPresent(String.self, forKey: .compareRef)
        self.compareSha = try c.decodeIfPresent(String.self, forKey: .compareSha)
    }
}

// MARK: - Review Queue Filter & Scope Enums

public enum ReviewSidebarFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case queue
    case attention
    case done

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All"
        case .queue: return "Queue"
        case .attention: return "Active"
        case .done: return "Done"
        }
    }
}

public enum ReviewScopeFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case sentAndQueued
    case withCommits
    case unpushed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All branches"
        case .sentAndQueued: return "Sent & Queued"
        case .withCommits: return "With commits"
        case .unpushed: return "Unpushed"
        }
    }
}

// MARK: - Persistent Review Queue State

/// Per-server client state for the iPad Reviews Queue sidebar:
/// - `orderedIDs`: explicit user ordering for reviews in the Review Queue (`#1`, `#2`, ...)
/// - `pinnedIDs`: non-registered local branches explicitly added to the Review Queue
/// - `dismissedFromQueueIDs`: registered (`SENT`) branches removed from the queue (kept in All)
/// - `settledHeadByID`: reviews marked Done mapped to the `headSha` seen when settled;
///   if the branch HEAD advances or an agent starts working on it, the review auto-resurfaces.
public struct ReviewQueueState: Codable, Equatable, Sendable {
    public var orderedIDs: [String]
    public var pinnedIDs: Set<String>
    public var dismissedFromQueueIDs: Set<String>
    public var settledHeadByID: [String: String]

    public init(
        orderedIDs: [String] = [],
        pinnedIDs: Set<String> = [],
        dismissedFromQueueIDs: Set<String> = [],
        settledHeadByID: [String: String] = [:]
    ) {
        self.orderedIDs = orderedIDs
        self.pinnedIDs = pinnedIDs
        self.dismissedFromQueueIDs = dismissedFromQueueIDs
        self.settledHeadByID = settledHeadByID
    }

    public var isEmpty: Bool {
        orderedIDs.isEmpty
            && pinnedIDs.isEmpty
            && dismissedFromQueueIDs.isEmpty
            && settledHeadByID.isEmpty
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.orderedIDs = try c.decodeIfPresent([String].self, forKey: .orderedIDs) ?? []
        self.pinnedIDs = try c.decodeIfPresent(Set<String>.self, forKey: .pinnedIDs) ?? []
        self.dismissedFromQueueIDs = try c.decodeIfPresent(Set<String>.self, forKey: .dismissedFromQueueIDs) ?? []
        self.settledHeadByID = try c.decodeIfPresent([String: String].self, forKey: .settledHeadByID) ?? [:]
    }
}

/// Server-authoritative wire snapshot of the Review Queue state returned by `GET /v1/reviews`
/// and `/v1/reviews/queue*` endpoints so iPad, iPhone, and `revue status` always share identical
/// `#1, #2, ...` Review Queue numbers.
public struct ReviewQueueSnapshot: Codable, Equatable, Sendable {
    public let version: Int
    public let orderedIds: [String]
    public let pinnedIds: [String]
    public let dismissedFromQueueIds: [String]
    public let settledHeadById: [String: String]

    public init(
        version: Int = 0,
        orderedIds: [String] = [],
        pinnedIds: [String] = [],
        dismissedFromQueueIds: [String] = [],
        settledHeadById: [String: String] = [:]
    ) {
        self.version = version
        self.orderedIds = orderedIds
        self.pinnedIds = pinnedIds
        self.dismissedFromQueueIds = dismissedFromQueueIds
        self.settledHeadById = settledHeadById
    }

    public init(state: ReviewQueueState, version: Int = 0) {
        self.version = version
        self.orderedIds = state.orderedIDs
        self.pinnedIds = state.pinnedIDs.sorted()
        self.dismissedFromQueueIds = state.dismissedFromQueueIDs.sorted()
        self.settledHeadById = state.settledHeadByID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        self.orderedIds = try c.decodeIfPresent([String].self, forKey: .orderedIds) ?? []
        self.pinnedIds = try c.decodeIfPresent([String].self, forKey: .pinnedIds) ?? []
        self.dismissedFromQueueIds = try c.decodeIfPresent([String].self, forKey: .dismissedFromQueueIds) ?? []
        self.settledHeadById = try c.decodeIfPresent([String: String].self, forKey: .settledHeadById) ?? [:]
    }

    public var asQueueState: ReviewQueueState {
        ReviewQueueState(
            orderedIDs: orderedIds,
            pinnedIDs: Set(pinnedIds),
            dismissedFromQueueIDs: Set(dismissedFromQueueIds),
            settledHeadByID: settledHeadById
        )
    }
}

public struct ReviewQueuePutResponse: Codable, Equatable, Sendable {
    public let applied: Bool
    public let queue: ReviewQueueSnapshot

    public init(applied: Bool, queue: ReviewQueueSnapshot) {
        self.applied = applied
        self.queue = queue
    }
}

public struct ReviewQueueActionResponse: Codable, Equatable, Sendable {
    public let queue: ReviewQueueSnapshot

    public init(queue: ReviewQueueSnapshot) {
        self.queue = queue
    }
}

public struct ReviewQueueActionPayload: Codable, Equatable, Sendable {
    public let action: String
    public let reviewId: String
    public let atTop: Bool?
    public let delta: Int?
    public let headSha: String?
    public let currentQueueIds: [String]?

    public init(
        action: String,
        reviewId: String,
        atTop: Bool? = nil,
        delta: Int? = nil,
        headSha: String? = nil,
        currentQueueIds: [String]? = nil
    ) {
        self.action = action
        self.reviewId = reviewId
        self.atTop = atTop
        self.delta = delta
        self.headSha = headSha
        self.currentQueueIds = currentQueueIds
    }
}

public enum ReviewQueueSyncDecision: Equatable, Sendable {
    /// Server does not report queue state (older revued) or local optimistic edits are newer/in-flight.
    case keepLocal
    /// Server queue is uninitialized (`version == 0`) while this device has pre-existing local queue state.
    case migrateLocalToServer(ReviewQueueState)
    /// Adopt the authoritative server queue state.
    case adoptServer(ReviewQueueState)
}

// MARK: - Pure Review Queue Helpers

public enum ReviewQueueHelper {
    /// Returns whether a review is currently considered Done/Settled.
    /// Automatically resurfaces when agents start running/queuing on it or when `headSha` changes.
    public static func isSettled(_ review: ReviewSummary, state: ReviewQueueState) -> Bool {
        guard let settledHead = state.settledHeadByID[review.id] else {
            return false
        }
        if review.hasActiveOrQueuedAgents {
            return false
        }
        if !settledHead.isEmpty && !review.headSha.isEmpty && settledHead != review.headSha {
            return false
        }
        return true
    }

    /// Returns whether a review belongs in the ordered Review Queue (`Up Next`).
    /// Registered (`SENT`) reviews are queued automatically unless dismissed or settled;
    /// local branches join when explicitly pinned.
    public static func isInQueue(_ review: ReviewSummary, state: ReviewQueueState) -> Bool {
        guard !isSettled(review, state: state) else { return false }
        if state.pinnedIDs.contains(review.id) {
            return true
        }
        if review.registered && !state.dismissedFromQueueIDs.contains(review.id) {
            return true
        }
        return false
    }

    /// Returns whether a review currently needs attention (active/queued AI work, re-push needed, or rejected commits).
    public static func needsAttention(_ review: ReviewSummary) -> Bool {
        review.hasActiveOrQueuedAgents || review.needsRepush || review.rejected > 0
    }

    /// Ordered Review Queue (`#1`, `#2`, ...), honoring explicit `state.orderedIDs` first
    /// and appending newly discovered queued reviews newest-updated first.
    public static func orderedQueue(
        from reviews: [ReviewSummary],
        state: ReviewQueueState
    ) -> [ReviewSummary] {
        let queued = reviews.filter { isInQueue($0, state: state) }
        let orderIndex = Dictionary(
            state.orderedIDs.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return queued.sorted { lhs, rhs in
            let li = orderIndex[lhs.id]
            let ri = orderIndex[rhs.id]
            switch (li, ri) {
            case let (a?, b?):
                if a != b { return a < b }
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                break
            }
            return compareRecency(lhs, rhs)
        }
    }

    /// Non-settled, non-queued branches that have commits ahead of base or active agents,
    /// sorted with active agents and most recently updated branches first.
    public static func activeBranches(
        from reviews: [ReviewSummary],
        state: ReviewQueueState
    ) -> [ReviewSummary] {
        reviews
            .filter { rev in
                !isSettled(rev, state: state)
                    && !isInQueue(rev, state: state)
                    && (rev.commitCount > 0 || rev.hasActiveOrQueuedAgents)
            }
            .sorted(by: compareRecency)
    }

    /// Non-settled, non-queued local repos sitting at 0 commits ahead (`HEAD explore`),
    /// sorted alphabetically by repo name.
    public static func idleLocalRepos(
        from reviews: [ReviewSummary],
        state: ReviewQueueState
    ) -> [ReviewSummary] {
        reviews
            .filter { rev in
                !isSettled(rev, state: state)
                    && !isInQueue(rev, state: state)
                    && rev.commitCount == 0
                    && !rev.hasActiveOrQueuedAgents
            }
            .sorted { lhs, rhs in
                let lLower = lhs.repoName.lowercased()
                let rLower = rhs.repoName.lowercased()
                if lLower != rLower { return lLower < rLower }
                if lhs.branch != rhs.branch { return lhs.branch < rhs.branch }
                return lhs.id < rhs.id
            }
    }

    /// Non-settled reviews currently running/queuing AI edits or questions, needing re-push, or having rejected commits.
    public static func attentionReviews(
        from reviews: [ReviewSummary],
        state: ReviewQueueState
    ) -> [ReviewSummary] {
        reviews
            .filter { !isSettled($0, state: state) && needsAttention($0) }
            .sorted { lhs, rhs in
                if lhs.hasRunningAgents != rhs.hasRunningAgents { return lhs.hasRunningAgents }
                if lhs.hasQueuedAgents != rhs.hasQueuedAgents { return lhs.hasQueuedAgents }
                if lhs.needsRepush != rhs.needsRepush { return lhs.needsRepush }
                if (lhs.rejected > 0) != (rhs.rejected > 0) { return lhs.rejected > 0 }
                return compareRecency(lhs, rhs)
            }
    }

    /// Done reviews: explicitly settled reviews plus non-queued branches that are already pushed up-to-date.
    public static func doneReviews(
        from reviews: [ReviewSummary],
        state: ReviewQueueState
    ) -> [ReviewSummary] {
        reviews
            .filter { rev in
                isSettled(rev, state: state)
                    || (!isInQueue(rev, state: state) && rev.isPushedUpToDate)
            }
            .sorted { lhs, rhs in
                let ls = isSettled(lhs, state: state)
                let rs = isSettled(rhs, state: state)
                if ls != rs { return ls }
                return compareRecency(lhs, rhs)
            }
    }

    /// Applies sidebar tab filter, scope dropdown filter, repo dropdown filter, and search query.
    public static func filtered(
        _ reviews: [ReviewSummary],
        state: ReviewQueueState,
        filter: ReviewSidebarFilter,
        scope: ReviewScopeFilter = .all,
        repoPath: String? = nil,
        searchQuery: String = ""
    ) -> [ReviewSummary] {
        let base: [ReviewSummary]
        switch filter {
        case .all:
            base = reviews.filter { !isSettled($0, state: state) }
        case .queue:
            base = orderedQueue(from: reviews, state: state)
        case .attention:
            base = attentionReviews(from: reviews, state: state)
        case .done:
            base = doneReviews(from: reviews, state: state)
        }

        let trimmedRepo = repoPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return base.filter { rev in
            switch scope {
            case .all:
                break
            case .sentAndQueued:
                if !(rev.registered || isInQueue(rev, state: state)) {
                    return false
                }
            case .withCommits:
                if rev.commitCount <= 0 {
                    return false
                }
            case .unpushed:
                if rev.isPushedUpToDate {
                    return false
                }
            }
            if !trimmedRepo.isEmpty && rev.repoPath != trimmedRepo {
                return false
            }
            return matchesSearch(rev, query: searchQuery)
        }
    }

    public static func matchesSearch(_ review: ReviewSummary, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        if review.repoName.lowercased().contains(trimmed) { return true }
        if review.branch.lowercased().contains(trimmed) { return true }
        if review.shortHead.lowercased().contains(trimmed) { return true }
        if review.headSha.lowercased().contains(trimmed) { return true }
        if review.baseRef.lowercased().contains(trimmed) { return true }
        if review.repoPath.lowercased().contains(trimmed) { return true }
        if let cmp = review.compareRef?.lowercased(), cmp.contains(trimmed) { return true }
        if let pr = review.prNumber, pr > 0 {
            if "#\(pr)".contains(trimmed) || "pr #\(pr)".contains(trimmed) || "pr\(pr)".contains(trimmed) {
                return true
            }
        }
        return false
    }

    // MARK: - Queue Mutations

    /// Adds `reviewID` to the Review Queue (clearing any settled/dismissed flags).
    /// Set `isRegistered: true` for server-registered (`SENT`) branches so unregistering them
    /// later removes them from the queue cleanly instead of leaving a stale local pin.
    public static func enqueue(
        reviewID: String,
        isRegistered: Bool = false,
        atTop: Bool = false,
        currentQueueIDs: [String],
        state: inout ReviewQueueState
    ) {
        let id = reviewID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        state.settledHeadByID.removeValue(forKey: id)
        state.dismissedFromQueueIDs.remove(id)
        if !isRegistered {
            state.pinnedIDs.insert(id)
        } else {
            state.pinnedIDs.remove(id)
        }

        let uniqueCurrent = deduplicated(currentQueueIDs)
        var merged = deduplicated(uniqueCurrent + state.orderedIDs)
        merged.removeAll(where: { $0 == id })
        if atTop {
            merged.insert(id, at: 0)
        } else {
            // Insert immediately after the currently visible queue items so it appears at the tail of the visible queue.
            let insertAt = min(uniqueCurrent.filter { $0 != id }.count, merged.count)
            merged.insert(id, at: insertAt)
        }
        state.orderedIDs = merged
    }

    /// Removes `reviewID` from the Review Queue without marking it Done or deleting git state.
    public static func dequeue(
        reviewID: String,
        isRegistered: Bool,
        state: inout ReviewQueueState
    ) {
        let id = reviewID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        state.pinnedIDs.remove(id)
        state.orderedIDs.removeAll(where: { $0 == id })
        if isRegistered {
            state.dismissedFromQueueIDs.insert(id)
        }
    }

    /// Reorders `reviewID` up (`delta = -1`) or down (`delta = +1`) inside the visible Review Queue.
    @discardableResult
    public static func moveInQueue(
        reviewID: String,
        delta: Int,
        currentQueueIDs: [String],
        state: inout ReviewQueueState
    ) -> Bool {
        let visible = deduplicated(currentQueueIDs)
        guard let idx = visible.firstIndex(of: reviewID) else { return false }
        let targetIdx = idx + delta
        guard targetIdx >= 0 && targetIdx < visible.count && targetIdx != idx else {
            return false
        }
        var updatedVisible = visible
        let moved = updatedVisible.remove(at: idx)
        updatedVisible.insert(moved, at: targetIdx)

        let visibleSet = Set(updatedVisible)
        let trailing = deduplicated(state.orderedIDs).filter { !visibleSet.contains($0) }
        state.orderedIDs = updatedVisible + trailing
        return true
    }

    /// Promotes `reviewID` to position `#1` in the Review Queue.
    public static func moveToTop(
        reviewID: String,
        currentQueueIDs: [String],
        state: inout ReviewQueueState
    ) {
        let id = reviewID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        var visible = deduplicated(currentQueueIDs)
        visible.removeAll(where: { $0 == id })
        visible.insert(id, at: 0)

        let visibleSet = Set(visible)
        let trailing = deduplicated(state.orderedIDs).filter { !visibleSet.contains($0) }
        state.orderedIDs = visible + trailing
    }

    /// Marks `review` Done/Settled at its current `headSha` and removes it from the active queue.
    public static func settle(
        review: ReviewSummary,
        state: inout ReviewQueueState
    ) {
        state.settledHeadByID[review.id] = review.headSha
        state.pinnedIDs.remove(review.id)
        state.dismissedFromQueueIDs.remove(review.id)
        state.orderedIDs.removeAll(where: { $0 == review.id })
    }

    /// Reopens a settled review, optionally placing it at `#1` in the Review Queue.
    public static func reopen(
        reviewID: String,
        isRegistered: Bool = false,
        enqueueAtTop: Bool = true,
        currentQueueIDs: [String],
        state: inout ReviewQueueState
    ) {
        let id = reviewID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        state.settledHeadByID.removeValue(forKey: id)
        state.dismissedFromQueueIDs.remove(id)
        if enqueueAtTop {
            enqueue(
                reviewID: id,
                isRegistered: isRegistered,
                atTop: true,
                currentQueueIDs: currentQueueIDs,
                state: &state
            )
        }
    }

    /// Removes all local queue/settled tracking for a review ID (e.g. after unregistering from Sent).
    public static func removeTracking(
        reviewID: String,
        state: inout ReviewQueueState
    ) {
        let id = reviewID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        state.orderedIDs.removeAll(where: { $0 == id })
        state.pinnedIDs.remove(id)
        state.dismissedFromQueueIDs.remove(id)
        state.settledHeadByID.removeValue(forKey: id)
    }

    // MARK: - Queue Stepping & Presentation Helpers

    /// 1-based queue position (`#1`, `#2`, ...) for `reviewID`, or `nil` if not in queue.
    public static func queuePosition(
        of reviewID: String,
        in orderedQueue: [ReviewSummary]
    ) -> Int? {
        guard let idx = orderedQueue.firstIndex(where: { $0.id == reviewID }) else {
            return nil
        }
        return idx + 1
    }

    /// Next review to open when stepping forward through the queue (wraps to `#1` at end when count > 1).
    public static func nextReview(
        after currentID: String?,
        in orderedQueue: [ReviewSummary]
    ) -> ReviewSummary? {
        guard !orderedQueue.isEmpty else { return nil }
        guard let currentID, let idx = orderedQueue.firstIndex(where: { $0.id == currentID }) else {
            return orderedQueue.first
        }
        if idx + 1 < orderedQueue.count {
            return orderedQueue[idx + 1]
        }
        if orderedQueue.count > 1 {
            return orderedQueue[0]
        }
        return nil
    }

    /// Next review to open right after marking `currentID` Done/Settled (never returns `currentID`).
    public static func nextReviewAfterSettling(
        currentID: String,
        in orderedQueue: [ReviewSummary]
    ) -> ReviewSummary? {
        guard !orderedQueue.isEmpty else { return nil }
        guard let idx = orderedQueue.firstIndex(where: { $0.id == currentID }) else {
            return orderedQueue.first(where: { $0.id != currentID })
        }
        if idx + 1 < orderedQueue.count {
            return orderedQueue[idx + 1]
        }
        if idx > 0 {
            return orderedQueue[idx - 1]
        }
        return nil
    }

    /// Previous review when stepping backward through the queue (wraps to last at start when count > 1).
    public static func previousReview(
        before currentID: String?,
        in orderedQueue: [ReviewSummary]
    ) -> ReviewSummary? {
        guard !orderedQueue.isEmpty else { return nil }
        guard let currentID, let idx = orderedQueue.firstIndex(where: { $0.id == currentID }) else {
            return orderedQueue.last
        }
        if idx > 0 {
            return orderedQueue[idx - 1]
        }
        if orderedQueue.count > 1 {
            return orderedQueue.last
        }
        return nil
    }

    /// Compact label for a compare ref or SHA in sidebar badges.
    public static func compactRefLabel(_ ref: String) -> String {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        let isHex = trimmed.count >= 20 && trimmed.allSatisfy { $0.isHexDigit }
        if isHex {
            return String(trimmed.prefix(8))
        }
        if trimmed.count > 18 {
            return String(trimmed.prefix(15)) + "..."
        }
        return trimmed
    }

    /// Reconciles a freshly fetched server queue snapshot against local state, guarding against
    /// stale refresh clobbering during in-flight local edits and triggering one-time migration
    /// from local UserDefaults when the server is still uninitialized (`version == 0`).
    public static func reconcileServerQueue(
        serverSnapshot: ReviewQueueSnapshot?,
        localState: ReviewQueueState,
        requestStartGeneration: Int,
        currentGeneration: Int,
        pendingSyncCount: Int
    ) -> ReviewQueueSyncDecision {
        guard let serverSnapshot else {
            return .keepLocal
        }
        guard requestStartGeneration == currentGeneration && pendingSyncCount == 0 else {
            return .keepLocal
        }
        if serverSnapshot.version == 0 && !localState.isEmpty {
            return .migrateLocalToServer(localState)
        }
        return .adoptServer(serverSnapshot.asQueueState)
    }

    // MARK: - Private Sorting Helpers

    private static func compareRecency(_ lhs: ReviewSummary, _ rhs: ReviewSummary) -> Bool {
        if lhs.hasRunningAgents != rhs.hasRunningAgents {
            return lhs.hasRunningAgents
        }
        if lhs.hasQueuedAgents != rhs.hasQueuedAgents {
            return lhs.hasQueuedAgents
        }
        let lDate = WorkSessionQueueHelper.parseISO8601(lhs.updatedAt)
        let rDate = WorkSessionQueueHelper.parseISO8601(rhs.updatedAt)
        switch (lDate, rDate) {
        case let (ld?, rd?):
            if ld != rd { return ld > rd }
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
        }
        if lhs.registered != rhs.registered {
            return lhs.registered
        }
        if (lhs.commitCount > 0) != (rhs.commitCount > 0) {
            return lhs.commitCount > 0
        }
        let lLower = lhs.repoName.lowercased()
        let rLower = rhs.repoName.lowercased()
        if lLower != rLower {
            return lLower < rLower
        }
        if lhs.branch != rhs.branch {
            return lhs.branch < rhs.branch
        }
        return lhs.id < rhs.id
    }

    private static func deduplicated(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        out.reserveCapacity(ids.count)
        for id in ids {
            if !id.isEmpty && seen.insert(id).inserted {
                out.append(id)
            }
        }
        return out
    }
}
