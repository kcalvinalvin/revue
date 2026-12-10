import Foundation

// MARK: - Repository Discovery Wire Models

public struct RepoInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let displayName: String
    public let path: String
    public let currentBranch: String
    public let defaultBaseRef: String
    public let shortHead: String
    public let registered: Bool

    public init(
        id: String,
        name: String,
        displayName: String,
        path: String,
        currentBranch: String,
        defaultBaseRef: String,
        shortHead: String,
        registered: Bool = false
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.path = path
        self.currentBranch = currentBranch
        self.defaultBaseRef = defaultBaseRef
        self.shortHead = shortHead
        self.registered = registered
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? self.name
        self.path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        self.currentBranch = try c.decodeIfPresent(String.self, forKey: .currentBranch) ?? "HEAD"
        self.defaultBaseRef = try c.decodeIfPresent(String.self, forKey: .defaultBaseRef) ?? "HEAD"
        self.shortHead = try c.decodeIfPresent(String.self, forKey: .shortHead) ?? ""
        self.registered = try c.decodeIfPresent(Bool.self, forKey: .registered) ?? false
    }
}

public struct RepoListResponse: Codable, Equatable, Sendable {
    public let repos: [RepoInfo]

    public init(repos: [RepoInfo]) {
        self.repos = repos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.repos = try c.decodeIfPresent([RepoInfo].self, forKey: .repos) ?? []
    }
}

public struct RepoRefsResponse: Codable, Equatable, Sendable {
    public let repo: RepoInfo
    public let defaultBaseRef: String
    public let refs: [String]

    public init(repo: RepoInfo, defaultBaseRef: String, refs: [String]) {
        self.repo = repo
        self.defaultBaseRef = defaultBaseRef
        self.refs = refs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.repo = try c.decode(RepoInfo.self, forKey: .repo)
        self.defaultBaseRef = try c.decodeIfPresent(String.self, forKey: .defaultBaseRef) ?? self.repo.defaultBaseRef
        self.refs = try c.decodeIfPresent([String].self, forKey: .refs) ?? []
    }
}

// MARK: - Standalone Feature / Work Queue Session Models

public struct WorkSessionTurn: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let prompt: String
    public let response: String?
    public let summary: String?
    public let backend: String
    public let model: String?
    public let status: String // queued, running, succeeded, failed, cancelled
    public let stage: String?
    public let progress: [String]
    public let error: String?
    public let turnOrder: Int
    public let headSha: String?
    public let shortHead: String?
    public let commitCount: Int
    public let diffStat: String?
    public let createdAt: String
    public let completedAt: String?

    public var isQueued: Bool { status == "queued" }
    public var isActivelyRunning: Bool { status == "running" }
    public var isRunning: Bool { status == "running" || status == "queued" }

    public var latestProgressLine: String {
        if let last = progress.last, !last.isEmpty {
            return last
        }
        if let stage, !stage.isEmpty {
            return stage
        }
        return status
    }

    public init(
        id: String,
        prompt: String,
        response: String? = nil,
        summary: String? = nil,
        backend: String = "agy",
        model: String? = nil,
        status: String,
        stage: String? = nil,
        progress: [String] = [],
        error: String? = nil,
        turnOrder: Int = 0,
        headSha: String? = nil,
        shortHead: String? = nil,
        commitCount: Int = 0,
        diffStat: String? = nil,
        createdAt: String,
        completedAt: String? = nil
    ) {
        self.id = id
        self.prompt = prompt
        self.response = response
        self.summary = summary
        self.backend = backend
        self.model = model
        self.status = status
        self.stage = stage
        self.progress = progress
        self.error = error
        self.turnOrder = turnOrder
        self.headSha = headSha
        self.shortHead = shortHead
        self.commitCount = commitCount
        self.diffStat = diffStat
        self.createdAt = createdAt
        self.completedAt = completedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        self.response = try c.decodeIfPresent(String.self, forKey: .response)
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary)
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "agy"
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "queued"
        self.stage = try c.decodeIfPresent(String.self, forKey: .stage)
        self.progress = try c.decodeIfPresent([String].self, forKey: .progress) ?? []
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.turnOrder = try c.decodeIfPresent(Int.self, forKey: .turnOrder) ?? 0
        self.headSha = try c.decodeIfPresent(String.self, forKey: .headSha)
        self.shortHead = try c.decodeIfPresent(String.self, forKey: .shortHead)
        self.commitCount = try c.decodeIfPresent(Int.self, forKey: .commitCount) ?? 0
        self.diffStat = try c.decodeIfPresent(String.self, forKey: .diffStat)
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        self.completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt)
    }
}

public struct WorkSession: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let repoPath: String
    public let repoName: String
    public let repoDisplayName: String
    public let workspaceMode: String // "worktree" or "local"
    public let baseRef: String
    public let baseSha: String?
    public let branch: String?
    public let worktreePath: String?
    public let reviewId: String?
    public let backend: String
    public let model: String?
    public let status: String // queued, running, completed, failed, cancelled
    public let settled: Bool
    public let stage: String?
    public let queueOrder: Int
    public let queuePosition: Int
    public let progress: [String]
    public let turns: [WorkSessionTurn]
    public let commitCount: Int
    public let headSha: String?
    public let shortHead: String?
    public let diffStat: String?
    public let error: String?
    public let createdAt: String
    public let updatedAt: String
    public let completedAt: String?

    public var isQueued: Bool { status == "queued" }
    public var isActivelyRunning: Bool { status == "running" }
    public var isActiveOrQueued: Bool { isActivelyRunning || isQueued }
    public var isWorktree: Bool { workspaceMode != "local" }

    public var primaryPrompt: String {
        turns.first?.prompt ?? title
    }

    public var hasStartedWorkspace: Bool {
        if let wt = worktreePath, !wt.isEmpty { return true }
        if let head = headSha, !head.isEmpty { return true }
        return turns.contains(where: { !$0.isQueued })
    }

    public var nonQueuedTurns: [WorkSessionTurn] {
        turns
            .enumerated()
            .filter { !$0.element.isQueued }
            .sorted { lhs, rhs in
                let lo = lhs.element.turnOrder > 0 ? lhs.element.turnOrder : (lhs.offset + 1)
                let ro = rhs.element.turnOrder > 0 ? rhs.element.turnOrder : (rhs.offset + 1)
                if lo != ro { return lo < ro }
                if let lc = lhs.element.completedAt, let rc = rhs.element.completedAt, lc != rc {
                    return lc < rc
                }
                if lhs.element.createdAt != rhs.element.createdAt {
                    return lhs.element.createdAt < rhs.element.createdAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    public var queuedTurns: [WorkSessionTurn] {
        turns
            .enumerated()
            .filter { $0.element.isQueued }
            .sorted { lhs, rhs in
                let lo = lhs.element.turnOrder > 0 ? lhs.element.turnOrder : (lhs.offset + 1)
                let ro = rhs.element.turnOrder > 0 ? rhs.element.turnOrder : (rhs.offset + 1)
                if lo != ro { return lo < ro }
                if lhs.element.createdAt != rhs.element.createdAt {
                    return lhs.element.createdAt < rhs.element.createdAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    public var nextQueuedTurn: WorkSessionTurn? {
        queuedTurns.first
    }

    public var queuedDisplayPrompt: String {
        nextQueuedTurn?.prompt ?? primaryPrompt
    }

    public var queuedFollowUpCount: Int {
        // When a session itself is queued, Turn 1 is its initial prompt; only turns after it are follow-ups.
        if isQueued {
            return max(0, queuedTurns.count - 1)
        }
        return queuedTurns.count
    }

    public var latestProgressLine: String {
        if let active = turns.last(where: \.isActivelyRunning) {
            return active.latestProgressLine
        }
        if let last = progress.last, !last.isEmpty {
            return last
        }
        if let stage, !stage.isEmpty {
            return stage
        }
        return status
    }

    public var latestSummaryText: String? {
        if let lastResp = turns.last(where: { ($0.summary?.isEmpty == false) || ($0.response?.isEmpty == false) }) {
            if let s = lastResp.summary, !s.isEmpty { return s }
            if let r = lastResp.response, !r.isEmpty { return r }
        }
        return nil
    }

    public var branchDisplayLabel: String {
        if let branch, !branch.isEmpty {
            return branch
        }
        return isWorktree ? "auto branch" : "local checkout"
    }

    public var canOpenReview: Bool {
        guard let reviewId, !reviewId.isEmpty else { return false }
        return commitCount > 0 || (headSha?.isEmpty == false)
    }

    public init(
        id: String,
        title: String,
        repoPath: String,
        repoName: String,
        repoDisplayName: String = "",
        workspaceMode: String = "worktree",
        baseRef: String = "main",
        baseSha: String? = nil,
        branch: String? = nil,
        worktreePath: String? = nil,
        reviewId: String? = nil,
        backend: String = "agy",
        model: String? = nil,
        status: String,
        settled: Bool = false,
        stage: String? = nil,
        queueOrder: Int = 0,
        queuePosition: Int = 0,
        progress: [String] = [],
        turns: [WorkSessionTurn] = [],
        commitCount: Int = 0,
        headSha: String? = nil,
        shortHead: String? = nil,
        diffStat: String? = nil,
        error: String? = nil,
        createdAt: String,
        updatedAt: String,
        completedAt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.repoPath = repoPath
        self.repoName = repoName
        self.repoDisplayName = repoDisplayName.isEmpty ? repoName : repoDisplayName
        self.workspaceMode = workspaceMode
        self.baseRef = baseRef
        self.baseSha = baseSha
        self.branch = branch
        self.worktreePath = worktreePath
        self.reviewId = reviewId
        self.backend = backend
        self.model = model
        self.status = status
        self.settled = settled
        self.stage = stage
        self.queueOrder = queueOrder
        self.queuePosition = queuePosition
        self.progress = progress
        self.turns = turns
        self.commitCount = commitCount
        self.headSha = headSha
        self.shortHead = shortHead
        self.diffStat = diffStat
        self.error = error
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Untitled Session"
        self.repoPath = try c.decodeIfPresent(String.self, forKey: .repoPath) ?? ""
        self.repoName = try c.decodeIfPresent(String.self, forKey: .repoName) ?? ""
        let disp = try c.decodeIfPresent(String.self, forKey: .repoDisplayName)
        self.repoDisplayName = (disp?.isEmpty == false) ? disp! : self.repoName
        self.workspaceMode = try c.decodeIfPresent(String.self, forKey: .workspaceMode) ?? "worktree"
        self.baseRef = try c.decodeIfPresent(String.self, forKey: .baseRef) ?? ""
        self.baseSha = try c.decodeIfPresent(String.self, forKey: .baseSha)
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch)
        self.worktreePath = try c.decodeIfPresent(String.self, forKey: .worktreePath)
        self.reviewId = try c.decodeIfPresent(String.self, forKey: .reviewId)
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "agy"
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "queued"
        self.settled = try c.decodeIfPresent(Bool.self, forKey: .settled) ?? false
        self.stage = try c.decodeIfPresent(String.self, forKey: .stage)
        self.queueOrder = try c.decodeIfPresent(Int.self, forKey: .queueOrder) ?? 0
        self.queuePosition = try c.decodeIfPresent(Int.self, forKey: .queuePosition) ?? 0
        self.progress = try c.decodeIfPresent([String].self, forKey: .progress) ?? []
        self.turns = try c.decodeIfPresent([WorkSessionTurn].self, forKey: .turns) ?? []
        self.commitCount = try c.decodeIfPresent(Int.self, forKey: .commitCount) ?? 0
        self.headSha = try c.decodeIfPresent(String.self, forKey: .headSha)
        self.shortHead = try c.decodeIfPresent(String.self, forKey: .shortHead)
        self.diffStat = try c.decodeIfPresent(String.self, forKey: .diffStat)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        self.completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt)
    }
}

public struct WorkSessionsResponse: Codable, Equatable, Sendable {
    public let queuePaused: Bool
    public let sessions: [WorkSession]

    public init(queuePaused: Bool = false, sessions: [WorkSession] = []) {
        self.queuePaused = queuePaused
        self.sessions = sessions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.queuePaused = try c.decodeIfPresent(Bool.self, forKey: .queuePaused) ?? false
        self.sessions = try c.decodeIfPresent([WorkSession].self, forKey: .sessions) ?? []
    }
}

// MARK: - Work Queue Partitioning & Formatting Helpers

public enum WorkSessionFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case active
    case ready
    case settled

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All"
        case .active: return "Active"
        case .ready: return "Ready"
        case .settled: return "Settled"
        }
    }
}

public enum WorkSessionQueueHelper {
    public static func runningSessions(from sessions: [WorkSession]) -> [WorkSession] {
        sessions.filter(\.isActivelyRunning)
    }

    public static func orderedQueuedSessions(from sessions: [WorkSession]) -> [WorkSession] {
        sessions.filter(\.isQueued).sorted { lhs, rhs in
            let lp = lhs.queuePosition > 0 ? lhs.queuePosition : Int.max
            let rp = rhs.queuePosition > 0 ? rhs.queuePosition : Int.max
            if lp != rp { return lp < rp }
            let lo = lhs.queueOrder > 0 ? lhs.queueOrder : Int.max
            let ro = rhs.queueOrder > 0 ? rhs.queueOrder : Int.max
            if lo != ro { return lo < ro }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
    }

    public static func readySessions(from sessions: [WorkSession]) -> [WorkSession] {
        sessions.filter { !$0.isActivelyRunning && !$0.isQueued && !$0.settled }
    }

    public static func settledSessions(from sessions: [WorkSession]) -> [WorkSession] {
        sessions.filter { !$0.isActivelyRunning && !$0.isQueued && $0.settled }
    }

    public static func activeBadgeCount(from sessions: [WorkSession]) -> Int {
        sessions.reduce(0) { acc, sess in
            if sess.isActivelyRunning || sess.isQueued {
                return acc + 1
            }
            return acc
        }
    }

    public static func matchesSearch(_ session: WorkSession, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        if session.title.lowercased().contains(q) { return true }
        if session.repoDisplayName.lowercased().contains(q) { return true }
        if session.repoName.lowercased().contains(q) { return true }
        if let b = session.branch?.lowercased(), b.contains(q) { return true }
        if session.primaryPrompt.lowercased().contains(q) { return true }
        return false
    }

    public static func filtered(
        _ sessions: [WorkSession],
        filter: WorkSessionFilter,
        searchQuery: String = ""
    ) -> [WorkSession] {
        let base: [WorkSession]
        switch filter {
        case .all:
            base = sessions.filter { !$0.settled }
        case .active:
            base = sessions.filter(\.isActiveOrQueued)
        case .ready:
            base = readySessions(from: sessions)
        case .settled:
            base = settledSessions(from: sessions)
        }
        return base.filter { matchesSearch($0, query: searchQuery) }
    }

    /// Generates a friendly preview of the auto-created git branch slug matching revued's `sanitizeBranchSlug`.
    public static func autoBranchPreview(from promptOrTitle: String) -> String {
        var slug = ""
        var lastDash = false
        for scalar in promptOrTitle.lowercased().unicodeScalars {
            let v = scalar.value
            if (v >= 97 && v <= 122) || (v >= 48 && v <= 57) {
                slug.unicodeScalars.append(scalar)
                lastDash = false
            } else if !lastDash && !slug.isEmpty {
                slug.append("-")
                lastDash = true
            }
            if slug.count >= 32 {
                break
            }
        }
        let cleaned = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return "revue/\(cleaned.isEmpty ? "feature" : cleaned)"
    }
}
