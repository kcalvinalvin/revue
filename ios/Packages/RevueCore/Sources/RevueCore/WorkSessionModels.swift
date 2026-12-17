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
    public let effort: String?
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
        effort: String? = nil,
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
        self.effort = effort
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
        self.effort = try c.decodeIfPresent(String.self, forKey: .effort)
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
    public let effort: String?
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
        effort: String? = nil,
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
        self.effort = effort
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
        self.effort = try c.decodeIfPresent(String.self, forKey: .effort)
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
        sortedRecentSessions(from: sessions.filter { !$0.isActivelyRunning && !$0.isQueued && !$0.settled })
    }

    public static func settledSessions(from sessions: [WorkSession]) -> [WorkSession] {
        sortedRecentSessions(from: sessions.filter { !$0.isActivelyRunning && !$0.isQueued && $0.settled })
    }

    public static func sortedRecentSessions(from sessions: [WorkSession]) -> [WorkSession] {
        sessions.sorted { lhs, rhs in
            let lt = lhs.updatedAt.isEmpty ? lhs.createdAt : lhs.updatedAt
            let rt = rhs.updatedAt.isEmpty ? rhs.createdAt : rhs.updatedAt
            if let ld = parseISO8601(lt), let rd = parseISO8601(rt), ld != rd {
                return ld > rd
            }
            if lt != rt { return lt > rt }
            if let lc = parseISO8601(lhs.createdAt), let rc = parseISO8601(rhs.createdAt), lc != rc {
                return lc > rc
            }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id < rhs.id
        }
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
        filtered(
            sessions,
            filter: filter,
            repoPath: nil,
            backend: nil,
            searchQuery: searchQuery
        )
    }

    public static func filtered(
        _ sessions: [WorkSession],
        filter: WorkSessionFilter,
        repoPath: String?,
        backend: String?,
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

        let trimmedRepo = repoPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedBackend = backend?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        return base.filter { sess in
            if !trimmedRepo.isEmpty && sess.repoPath != trimmedRepo {
                return false
            }
            if !trimmedBackend.isEmpty && sess.backend.lowercased() != trimmedBackend {
                return false
            }
            return matchesSearch(sess, query: searchQuery)
        }
    }

    /// Generates a crisp 2-letter uppercase monogram for a repository (e.g. `bitcoin-projects` -> `BP`, `utreexod` -> `UT`).
    public static func repoMonogram(from name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "RQ" }
        let leaf = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        let separators = CharacterSet(charactersIn: "-_. ")
        let parts = leaf
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if parts.count >= 2,
           let first = parts[0].first,
           let second = parts[1].first {
            return String([first, second]).uppercased()
        }

        let alnum = leaf.filter { $0.isLetter || $0.isNumber }
        if alnum.count >= 2 {
            return String(alnum.prefix(2)).uppercased()
        }
        if let single = alnum.first {
            return String(single).uppercased()
        }
        return "RQ"
    }

    /// Stable FNV-1a bucket index for assigning a consistent accent tint to each repository across launches.
    public static func repoAccentIndex(for key: String, paletteCount: Int) -> Int {
        guard paletteCount > 0 else { return 0 }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in key.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return Int(hash % UInt64(paletteCount))
    }

    /// Parses an RFC-3339 / ISO-8601 timestamp string (with or without fractional seconds or timezone offset) into a `Date`.
    public static func parseISO8601(_ timestamp: String) -> Date? {
        let s = timestamp.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(s.utf8)
        // Minimum length: "YYYY-MM-DDTHH:MM:SSZ" = 20 bytes
        guard bytes.count >= 19 else { return nil }
        guard bytes[4] == 45, bytes[7] == 45, // '-'
              (bytes[10] == 84 || bytes[10] == 116 || bytes[10] == 32), // 'T', 't', ' '
              bytes[13] == 58, bytes[16] == 58 else { // ':'
            return nil
        }

        func parseDigits(_ start: Int, _ count: Int) -> Int? {
            guard start + count <= bytes.count else { return nil }
            var acc = 0
            for i in start..<(start + count) {
                let b = bytes[i]
                guard b >= 48 && b <= 57 else { return nil }
                acc = acc * 10 + Int(b - 48)
            }
            return acc
        }

        guard let year = parseDigits(0, 4),
              let month = parseDigits(5, 2), (1...12).contains(month),
              let day = parseDigits(8, 2), (1...31).contains(day),
              let hour = parseDigits(11, 2), (0...23).contains(hour),
              let minute = parseDigits(14, 2), (0...59).contains(minute),
              let second = parseDigits(17, 2), (0...60).contains(second) else {
            return nil
        }

        var idx = 19
        var fractionalSeconds: Double = 0
        if idx < bytes.count && bytes[idx] == 46 { // '.'
            idx += 1
            var scale = 0.1
            var digitCount = 0
            while idx < bytes.count, bytes[idx] >= 48 && bytes[idx] <= 57 {
                fractionalSeconds += Double(bytes[idx] - 48) * scale
                scale *= 0.1
                idx += 1
                digitCount += 1
            }
            guard digitCount > 0 else { return nil }
        }

        var tzOffsetSeconds = 0
        if idx < bytes.count {
            let tz = bytes[idx]
            if tz == 90 || tz == 122 { // 'Z' or 'z'
                idx += 1
            } else if tz == 43 || tz == 45 { // '+' or '-'
                let sign = (tz == 43) ? 1 : -1
                idx += 1
                guard let tzH = parseDigits(idx, 2), tzH <= 23 else { return nil }
                idx += 2
                if idx < bytes.count && bytes[idx] == 58 { // optional ':'
                    idx += 1
                }
                guard let tzM = parseDigits(idx, 2), tzM <= 59 else { return nil }
                idx += 2
                tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
            } else {
                return nil
            }
        }
        guard idx == bytes.count else { return nil }

        // Howard Hinnant's civil-from-days / days-from-civil algorithm (days since 1970-01-01 UTC).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mPrime = month + (month > 2 ? -3 : 9)
        let doy = (153 * mPrime + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let daysSinceEpoch = era * 146_097 + doe - 719_468

        let secsSinceEpoch = Double(daysSinceEpoch) * 86_400.0
            + Double(hour * 3600 + minute * 60 + second - tzOffsetSeconds)
            + fractionalSeconds
        return Date(timeIntervalSince1970: secsSinceEpoch)
    }

    /// Formats a T3-Code-style ultra-compact relative timestamp (`now`, `29m`, `1h`, `3d`, `2mo`, `1y`).
    public static func compactRelativeTime(from isoTimestamp: String, now: Date = Date()) -> String {
        guard let date = parseISO8601(isoTimestamp) else { return "" }
        let delta = max(0, Int(now.timeIntervalSince(date)))
        if delta < 60 { return "now" }
        let minutes = delta / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 30 { return "\(days)d" }
        let months = days / 30
        if months < 12 { return "\(months)mo" }
        let years = max(1, days / 365)
        return "\(years)y"
    }

    /// Extracts a short friendly host label from a revued server URL (e.g. `https://nixos.tailnet.ts.net:9443` -> `nixos`).
    public static func hostLabel(from serverURL: String) -> String {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URL(string: trimmed)?.host, !host.isEmpty else {
            return "revued"
        }
        if host == "127.0.0.1" || host == "::1" || host.lowercased() == "localhost" {
            return "localhost"
        }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            return host
        }
        if let first = host.split(separator: ".").first, !first.isEmpty {
            return String(first)
        }
        return host
    }

    /// Short display label for an agent backend ID inside compact T3 composer controls.
    public static func shortBackendLabel(for backendId: String) -> String {
        switch backendId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "agy": return "Antigravity"
        case "qwen": return "Qwen"
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "opencode": return "OpenCode"
        case "": return "Agent"
        default: return backendId
        }
    }

    /// Filters a backend list down to write-capable backends (excluding read-only Q&A backends like `qwen`).
    public static func writeCapableBackends(from backends: [AgentBackendInfo]) -> [AgentBackendInfo] {
        backends.filter { !$0.readOnly }
    }

    /// Resolves the best write-capable backend ID when escalating from a read-only backend (e.g. `qwen`) to Fix Commit.
    public static func defaultWriteBackend(from backends: [AgentBackendInfo], fallback: String = "agy") -> String {
        let writable = writeCapableBackends(from: backends)
        if let def = writable.first(where: { $0.isDefault && $0.available }) {
            return def.id
        }
        if let avail = writable.first(where: \.available) {
            return avail.id
        }
        if let first = writable.first {
            return first.id
        }
        let cleanFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleanFallback.isEmpty || cleanFallback.lowercased() == "qwen") ? "agy" : cleanFallback
    }

    public static let supportedEffortOrder: [String] = ["off", "low", "medium", "high", "xhigh", "max"]

    /// Short display label for a reasoning/thinking effort level (`Off`, `Low`, `Medium`, `High`, `XHigh`, `Max`).
    public static func shortEffortLabel(for effort: String) -> String {
        switch effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none": return "Off"
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "XHigh"
        case "max": return "Max"
        case "": return "Auto"
        default:
            let cleaned = effort.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.prefix(1).uppercased() + cleaned.dropFirst()
        }
    }

    public static func backendInfo(for backendId: String, in backends: [AgentBackendInfo]) -> AgentBackendInfo? {
        let needle = backendId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        return backends.first { $0.id.lowercased() == needle }
    }

    public static func modelOptions(for backendId: String, in backends: [AgentBackendInfo]) -> [AgentModelOption] {
        backendInfo(for: backendId, in: backends)?.models ?? []
    }

    public static func splitLegacyModelEffort(_ rawModel: String?) -> (baseModel: String, effort: String?) {
        let trimmed = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty,
              let dashIdx = trimmed.lastIndex(of: "-"),
              dashIdx > trimmed.startIndex,
              dashIdx < trimmed.index(before: trimmed.endIndex) else {
            return (trimmed, nil)
        }
        let suffix = String(trimmed[trimmed.index(after: dashIdx)...]).lowercased()
        guard suffix != "off" && supportedEffortOrder.contains(suffix) else {
            return (trimmed, nil)
        }
        return (String(trimmed[..<dashIdx]), suffix)
    }

    public static func resolvedModelOption(
        backend: String,
        model: String?,
        in backends: [AgentBackendInfo]
    ) -> AgentModelOption? {
        guard let info = backendInfo(for: backend, in: backends), !info.models.isEmpty else {
            return nil
        }
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let candidate = trimmed.isEmpty ? (info.defaultModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : trimmed
        guard !candidate.isEmpty else { return nil }

        if let exact = info.models.first(where: {
            $0.id.caseInsensitiveCompare(candidate) == .orderedSame
                || $0.name.caseInsensitiveCompare(candidate) == .orderedSame
        }) {
            return exact
        }
        let split = splitLegacyModelEffort(candidate)
        if split.effort != nil,
           let baseMatch = info.models.first(where: { $0.id.caseInsensitiveCompare(split.baseModel) == .orderedSame }) {
            return baseMatch
        }
        return nil
    }

    public static func isModelSelected(
        _ option: AgentModelOption,
        backend: String = "agy",
        selectedBackend: String,
        selectedModel: String?,
        in backends: [AgentBackendInfo]
    ) -> Bool {
        guard selectedBackend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == backend.lowercased() else {
            return false
        }
        guard let resolved = resolvedModelOption(backend: selectedBackend, model: selectedModel, in: backends) else {
            let trimmed = selectedModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !trimmed.isEmpty && trimmed.caseInsensitiveCompare(option.id) == .orderedSame
        }
        return resolved.id.caseInsensitiveCompare(option.id) == .orderedSame
    }

    public static func availableEfforts(
        backend: String,
        model: String?,
        in backends: [AgentBackendInfo]
    ) -> [String] {
        resolvedModelOption(backend: backend, model: model, in: backends)?.efforts ?? []
    }

    /// Returns the currently active effort level to display for the selected model, or `nil` when
    /// the selected model does not support reasoning effort levels.
    public static func effectiveEffort(
        backend: String,
        model: String?,
        effort: String?,
        in backends: [AgentBackendInfo]
    ) -> String? {
        guard let resolved = resolvedModelOption(backend: backend, model: model, in: backends),
              !resolved.efforts.isEmpty else {
            return nil
        }
        let cleanEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !cleanEffort.isEmpty && resolved.efforts.contains(cleanEffort) {
            return cleanEffort
        }
        let cleanModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleanEffort.isEmpty, !cleanModel.isEmpty {
            let split = splitLegacyModelEffort(cleanModel)
            if let suff = split.effort, resolved.efforts.contains(suff) {
                return suff
            }
        }
        if cleanModel.isEmpty,
           let backendDef = backendInfo(for: backend, in: backends)?.defaultEffort?.lowercased(),
           resolved.efforts.contains(backendDef) {
            return backendDef
        }
        if let modelDef = resolved.defaultEffort?.lowercased(), resolved.efforts.contains(modelDef) {
            return modelDef
        }
        if resolved.efforts.contains("high") {
            return "high"
        }
        return resolved.efforts.first
    }

    /// Reconciles `(model, effort)` when the user selects a specific model option in the composer.
    public static func selectModel(
        backend: String,
        modelId: String,
        currentEffort: String?,
        in backends: [AgentBackendInfo]
    ) -> (model: String, effort: String) {
        let cleanModel = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            return ("", "")
        }
        guard let resolved = resolvedModelOption(backend: backend, model: cleanModel, in: backends) else {
            return (cleanModel, "")
        }
        guard !resolved.efforts.isEmpty else {
            return (resolved.id, "")
        }
        let prev = currentEffort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !prev.isEmpty && resolved.efforts.contains(prev) {
            return (resolved.id, prev)
        }
        if (prev == "xhigh" || prev == "max") && resolved.efforts.contains("high") {
            return (resolved.id, "high")
        }
        if let def = resolved.defaultEffort?.lowercased(), resolved.efforts.contains(def) {
            return (resolved.id, def)
        }
        if resolved.efforts.contains("high") {
            return (resolved.id, "high")
        }
        return (resolved.id, resolved.efforts.first ?? "")
    }

    /// Reconciles `(model, effort)` when the user selects a reasoning effort level.
    /// Materializes the resolved model ID if `currentModel` was empty (server default) so `--effort`
    /// is always paired with an explicit effort-capable model.
    public static func selectEffort(
        backend: String,
        currentModel: String?,
        newEffort: String,
        in backends: [AgentBackendInfo]
    ) -> (model: String, effort: String) {
        let cleanEffort = newEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanModel = currentModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let resolved = resolvedModelOption(backend: backend, model: cleanModel, in: backends) else {
            return (cleanModel, cleanEffort)
        }
        guard !resolved.efforts.isEmpty else {
            return (resolved.id, "")
        }
        if resolved.efforts.contains(cleanEffort) {
            return (resolved.id, cleanEffort)
        }
        let fallback = resolved.defaultEffort?.lowercased() ?? resolved.efforts.first ?? ""
        return (resolved.id, fallback)
    }

    /// Normalizes a persisted or in-progress `(model, effort)` pair against the live backend catalog.
    /// Preserves values untouched while the catalog has not yet been fetched so cold starts never wipe user choices.
    public static func normalizedSelection(
        backend: String,
        model: String?,
        effort: String?,
        in backends: [AgentBackendInfo]
    ) -> (model: String, effort: String) {
        let cleanBackend = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        let models = modelOptions(for: cleanBackend, in: backends)
        let supportsModelEffort = (cleanBackend == "agy" || cleanBackend == "qwen" || models.contains(where: \.supportsEffort))
        if !supportsModelEffort {
            return (cleanModel, "")
        }
        if models.isEmpty {
            return (cleanModel, cleanEffort)
        }

        if !cleanModel.isEmpty {
            guard let resolved = resolvedModelOption(backend: cleanBackend, model: cleanModel, in: backends) else {
                return (cleanModel, cleanEffort)
            }
            guard !resolved.efforts.isEmpty else {
                return (resolved.id, "")
            }
            if !cleanEffort.isEmpty && resolved.efforts.contains(cleanEffort) {
                return (resolved.id, cleanEffort)
            }
            if cleanEffort.isEmpty {
                let split = splitLegacyModelEffort(cleanModel)
                if let suff = split.effort, resolved.efforts.contains(suff) {
                    return (resolved.id, suff)
                }
                return (resolved.id, "")
            }
            if (cleanEffort == "xhigh" || cleanEffort == "max") && resolved.efforts.contains("high") {
                return (resolved.id, "high")
            }
            let fallback = resolved.defaultEffort?.lowercased() ?? resolved.efforts.first ?? ""
            return (resolved.id, fallback)
        }

        // Inheriting server default model.
        if cleanEffort.isEmpty {
            return ("", "")
        }
        if let resolved = resolvedModelOption(backend: cleanBackend, model: nil, in: backends),
           !resolved.efforts.isEmpty,
           resolved.efforts.contains(cleanEffort) {
            return (resolved.id, cleanEffort)
        }
        return ("", "")
    }

    /// Produces optional request payload values `(model, effort)` for creating a session or follow-up turn.
    public static func requestModelAndEffort(
        backend: String,
        model: String?,
        effort: String?,
        in backends: [AgentBackendInfo]
    ) -> (model: String?, effort: String?) {
        let norm = normalizedSelection(backend: backend, model: model, effort: effort, in: backends)
        return (
            norm.model.isEmpty ? nil : norm.model,
            norm.effort.isEmpty ? nil : norm.effort
        )
    }

    /// Compact label for the composer model/backend selector button (reflects live server default when unset).
    public static func displayModelLabel(
        backend: String,
        model: String?,
        in backends: [AgentBackendInfo]
    ) -> String {
        let cleanBackend = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let opt = resolvedModelOption(backend: cleanBackend, model: cleanModel, in: backends) {
            return opt.name
        }
        if !cleanModel.isEmpty {
            return cleanModel
        }
        return shortBackendLabel(for: cleanBackend)
    }

    /// Compact attribution label for a recorded thread turn (uses only the turn's recorded model/effort).
    public static func displayTurnAttribution(
        backend: String,
        model: String?,
        effort: String?,
        in backends: [AgentBackendInfo]
    ) -> String {
        let cleanBackend = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        if cleanBackend == "agy" || cleanBackend == "qwen" {
            if cleanModel.isEmpty && cleanEffort.isEmpty {
                return shortBackendLabel(for: cleanBackend)
            }
            var modelLabel = shortBackendLabel(for: cleanBackend)
            var resolvedEffort = cleanEffort
            if !cleanModel.isEmpty {
                if let opt = resolvedModelOption(backend: cleanBackend, model: cleanModel, in: backends) {
                    modelLabel = opt.name
                } else {
                    let split = splitLegacyModelEffort(cleanModel)
                    modelLabel = split.baseModel
                }
                if resolvedEffort.isEmpty {
                    let split = splitLegacyModelEffort(cleanModel)
                    if let suff = split.effort {
                        resolvedEffort = suff
                    }
                }
            }
            if !resolvedEffort.isEmpty {
                return "\(modelLabel) · \(shortEffortLabel(for: resolvedEffort))"
            }
            return modelLabel
        }

        let base = shortBackendLabel(for: cleanBackend)
        if !cleanModel.isEmpty {
            return "\(base) · \(cleanModel)"
        }
        return base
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
