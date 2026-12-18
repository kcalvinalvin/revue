import Foundation

public struct ReviewFixture: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let repoName: String
    public let baseSha: String
    public let headSha: String
    public let commits: [Commit]

    public init(schemaVersion: Int, repoName: String, baseSha: String, headSha: String, commits: [Commit]) {
        self.schemaVersion = schemaVersion
        self.repoName = repoName
        self.baseSha = baseSha
        self.headSha = headSha
        self.commits = commits
    }
}

public struct Commit: Codable, Equatable, Sendable {
    public let sha: String
    public let shortSha: String
    public let subject: String
    public let body: String
    public let author: String
    public let authoredAt: String
    public let files: [DiffFile]

    public init(sha: String, shortSha: String, subject: String, body: String, author: String, authoredAt: String, files: [DiffFile]) {
        self.sha = sha
        self.shortSha = shortSha
        self.subject = subject
        self.body = body
        self.author = author
        self.authoredAt = authoredAt
        self.files = files
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sha = try c.decode(String.self, forKey: .sha)
        self.shortSha = try c.decode(String.self, forKey: .shortSha)
        self.subject = try c.decode(String.self, forKey: .subject)
        self.body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        self.author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        self.authoredAt = try c.decodeIfPresent(String.self, forKey: .authoredAt) ?? ""
        self.files = try c.decodeIfPresent([DiffFile].self, forKey: .files) ?? []
    }

    /// 1-based logical commit message lines matching `git show -s --format=%B`
    /// (line 1 = subject, line 2 = blank separator when body is present, line 3+ = body lines).
    public var commitMessageLines: [String] {
        if body.isEmpty {
            return [subject]
        }
        return [subject, ""] + body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// Full commit message combining subject and body with a blank separator line when body is non-empty.
    public var fullCommitMessage: String {
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return subject
        }
        return "\(subject)\n\n\(body)"
    }
}

public struct DiffFile: Codable, Equatable, Sendable {
    public let path: String
    public let oldPath: String?
    public let change: String
    public let language: String
    public let notes: [String]?
    public let added: Int
    public let deleted: Int
    public let hunks: [DiffHunk]

    public init(path: String, oldPath: String?, change: String, language: String, notes: [String]?, added: Int, deleted: Int, hunks: [DiffHunk]) {
        self.path = path
        self.oldPath = oldPath
        self.change = change
        self.language = language
        self.notes = notes
        self.added = added
        self.deleted = deleted
        self.hunks = hunks
    }
}

public struct DiffHunk: Codable, Equatable, Sendable {
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let section: String?
    public let lines: [DiffLine]

    public init(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, section: String?, lines: [DiffLine]) {
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.section = section
        self.lines = lines
    }
}

public struct DiffLine: Codable, Equatable, Sendable {
    public let kind: String // context, add, del, no_newline
    public let oldNo: Int?
    public let newNo: Int?
    public let text: String
    public let spans: [SyntaxSpan]?

    public init(kind: String, oldNo: Int?, newNo: Int?, text: String, spans: [SyntaxSpan]?) {
        self.kind = kind
        self.oldNo = oldNo
        self.newNo = newNo
        self.text = text
        self.spans = spans
    }
}

public struct SyntaxSpan: Codable, Equatable, Sendable {
    public let start: Int
    public let end: Int
    public let kind: String
    public let answerable: Bool?

    public init(start: Int, end: Int, kind: String, answerable: Bool?) {
        self.start = start
        self.end = end
        self.kind = kind
        self.answerable = answerable
    }

    public var isAnswerable: Bool { answerable ?? false }
}

// MARK: - Stage 2 Wire Models

public struct ReviewSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let repoName: String
    public let repoPath: String
    public let branch: String
    public let baseRef: String
    public let headSha: String
    public let shortHead: String
    public let commitCount: Int
    public let approved: Int
    public let rejected: Int
    public let pending: Int
    public let registered: Bool
    public let queuePosition: Int
    public let settled: Bool
    public let updatedAt: String
    public let compareRef: String?
    public let compareSha: String?
    public let runningEdits: Int
    public let runningQuestions: Int
    public let queuedEdits: Int
    public let queuedQuestions: Int
    public let lastPushedAt: String?
    public let lastPushedSha: String?
    public let lastPushedRemote: String?
    public let lastPushedBranch: String?
    public let lastPushedUrl: String?
    public let prNumber: Int?
    public let prUrl: String?
    public let prState: String?

    public var isPushedUpToDate: Bool {
        guard let pushed = lastPushedSha, !pushed.isEmpty else { return false }
        return pushed == headSha
    }

    public var needsRepush: Bool {
        guard let pushed = lastPushedSha, !pushed.isEmpty else { return false }
        return pushed != headSha
    }

    public var hasRunningAgents: Bool {
        runningEdits > 0 || runningQuestions > 0
    }

    public var hasQueuedAgents: Bool {
        queuedEdits > 0 || queuedQuestions > 0
    }

    public var hasActiveOrQueuedAgents: Bool {
        hasRunningAgents || hasQueuedAgents
    }

    public init(
        id: String,
        repoName: String,
        repoPath: String,
        branch: String,
        baseRef: String,
        headSha: String,
        shortHead: String,
        commitCount: Int,
        approved: Int,
        rejected: Int,
        pending: Int,
        registered: Bool,
        updatedAt: String,
        compareRef: String? = nil,
        compareSha: String? = nil,
        runningEdits: Int = 0,
        runningQuestions: Int = 0,
        queuedEdits: Int = 0,
        queuedQuestions: Int = 0,
        lastPushedAt: String? = nil,
        lastPushedSha: String? = nil,
        lastPushedRemote: String? = nil,
        lastPushedBranch: String? = nil,
        lastPushedUrl: String? = nil,
        prNumber: Int? = nil,
        prUrl: String? = nil,
        prState: String? = nil,
        queuePosition: Int = 0,
        settled: Bool = false
    ) {
        self.id = id
        self.repoName = repoName
        self.repoPath = repoPath
        self.branch = branch
        self.baseRef = baseRef
        self.headSha = headSha
        self.shortHead = shortHead
        self.commitCount = commitCount
        self.approved = approved
        self.rejected = rejected
        self.pending = pending
        self.registered = registered
        self.queuePosition = queuePosition
        self.settled = settled
        self.updatedAt = updatedAt
        self.compareRef = compareRef
        self.compareSha = compareSha
        self.runningEdits = runningEdits
        self.runningQuestions = runningQuestions
        self.queuedEdits = queuedEdits
        self.queuedQuestions = queuedQuestions
        self.lastPushedAt = lastPushedAt
        self.lastPushedSha = lastPushedSha
        self.lastPushedRemote = lastPushedRemote
        self.lastPushedBranch = lastPushedBranch
        self.lastPushedUrl = lastPushedUrl
        self.prNumber = prNumber
        self.prUrl = prUrl
        self.prState = prState
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.repoName = try c.decode(String.self, forKey: .repoName)
        self.repoPath = try c.decode(String.self, forKey: .repoPath)
        self.branch = try c.decode(String.self, forKey: .branch)
        self.baseRef = try c.decode(String.self, forKey: .baseRef)
        self.headSha = try c.decode(String.self, forKey: .headSha)
        self.shortHead = try c.decode(String.self, forKey: .shortHead)
        self.commitCount = try c.decodeIfPresent(Int.self, forKey: .commitCount) ?? 0
        self.approved = try c.decodeIfPresent(Int.self, forKey: .approved) ?? 0
        self.rejected = try c.decodeIfPresent(Int.self, forKey: .rejected) ?? 0
        self.pending = try c.decodeIfPresent(Int.self, forKey: .pending) ?? 0
        self.registered = try c.decodeIfPresent(Bool.self, forKey: .registered) ?? false
        self.queuePosition = try c.decodeIfPresent(Int.self, forKey: .queuePosition) ?? 0
        self.settled = try c.decodeIfPresent(Bool.self, forKey: .settled) ?? false
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        self.compareRef = try c.decodeIfPresent(String.self, forKey: .compareRef)
        self.compareSha = try c.decodeIfPresent(String.self, forKey: .compareSha)
        self.runningEdits = try c.decodeIfPresent(Int.self, forKey: .runningEdits) ?? 0
        self.runningQuestions = try c.decodeIfPresent(Int.self, forKey: .runningQuestions) ?? 0
        self.queuedEdits = try c.decodeIfPresent(Int.self, forKey: .queuedEdits) ?? 0
        self.queuedQuestions = try c.decodeIfPresent(Int.self, forKey: .queuedQuestions) ?? 0
        self.lastPushedAt = try c.decodeIfPresent(String.self, forKey: .lastPushedAt)
        self.lastPushedSha = try c.decodeIfPresent(String.self, forKey: .lastPushedSha)
        self.lastPushedRemote = try c.decodeIfPresent(String.self, forKey: .lastPushedRemote)
        self.lastPushedBranch = try c.decodeIfPresent(String.self, forKey: .lastPushedBranch)
        self.lastPushedUrl = try c.decodeIfPresent(String.self, forKey: .lastPushedUrl)
        self.prNumber = try c.decodeIfPresent(Int.self, forKey: .prNumber)
        self.prUrl = try c.decodeIfPresent(String.self, forKey: .prUrl)
        self.prState = try c.decodeIfPresent(String.self, forKey: .prState)
    }
}

public struct ReviewListResponse: Codable, Equatable, Sendable {
    public let reviews: [ReviewSummary]
    public let queue: ReviewQueueSnapshot?

    public init(reviews: [ReviewSummary], queue: ReviewQueueSnapshot? = nil) {
        self.reviews = reviews
        self.queue = queue
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.reviews = try c.decodeIfPresent([ReviewSummary].self, forKey: .reviews) ?? []
        self.queue = try c.decodeIfPresent(ReviewQueueSnapshot.self, forKey: .queue)
    }
}

public struct CommitWithState: Codable, Equatable, Sendable {
    public let sha: String
    public let shortSha: String
    public let subject: String
    public let body: String
    public let author: String
    public let authoredAt: String
    public let files: [DiffFile]
    public let commitKey: String
    public let decision: String

    public var asCommit: Commit {
        Commit(sha: sha, shortSha: shortSha, subject: subject, body: body, author: author, authoredAt: authoredAt, files: files)
    }
}

public struct PushInfo: Codable, Equatable, Sendable {
    public let remote: String
    public let remoteUrl: String
    public let host: String
    public let githubRepo: String?
    public let branch: String
    public let headSha: String
    public let rewrites: Bool
    public let allowed: Bool
    public let ready: Bool
    public let lastPushedAt: String?
    public let lastPushedSha: String?
    public let lastPushedRemote: String?
    public let lastPushedBranch: String?
    public let prNumber: Int?
    public let prUrl: String?
    public let prState: String?

    public var isPushedUpToDate: Bool {
        guard let pushed = lastPushedSha, !pushed.isEmpty else { return false }
        return pushed == headSha
    }

    public init(
        remote: String,
        remoteUrl: String,
        host: String,
        githubRepo: String? = nil,
        branch: String,
        headSha: String,
        rewrites: Bool,
        allowed: Bool,
        ready: Bool,
        lastPushedAt: String? = nil,
        lastPushedSha: String? = nil,
        lastPushedRemote: String? = nil,
        lastPushedBranch: String? = nil,
        prNumber: Int? = nil,
        prUrl: String? = nil,
        prState: String? = nil
    ) {
        self.remote = remote
        self.remoteUrl = remoteUrl
        self.host = host
        self.githubRepo = githubRepo
        self.branch = branch
        self.headSha = headSha
        self.rewrites = rewrites
        self.allowed = allowed
        self.ready = ready
        self.lastPushedAt = lastPushedAt
        self.lastPushedSha = lastPushedSha
        self.lastPushedRemote = lastPushedRemote
        self.lastPushedBranch = lastPushedBranch
        self.prNumber = prNumber
        self.prUrl = prUrl
        self.prState = prState
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.remote = try c.decode(String.self, forKey: .remote)
        self.remoteUrl = try c.decode(String.self, forKey: .remoteUrl)
        self.host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        self.githubRepo = try c.decodeIfPresent(String.self, forKey: .githubRepo)
        self.branch = try c.decode(String.self, forKey: .branch)
        self.headSha = try c.decode(String.self, forKey: .headSha)
        self.rewrites = try c.decodeIfPresent(Bool.self, forKey: .rewrites) ?? false
        self.allowed = try c.decodeIfPresent(Bool.self, forKey: .allowed) ?? false
        self.ready = try c.decodeIfPresent(Bool.self, forKey: .ready) ?? false
        self.lastPushedAt = try c.decodeIfPresent(String.self, forKey: .lastPushedAt)
        self.lastPushedSha = try c.decodeIfPresent(String.self, forKey: .lastPushedSha)
        self.lastPushedRemote = try c.decodeIfPresent(String.self, forKey: .lastPushedRemote)
        self.lastPushedBranch = try c.decodeIfPresent(String.self, forKey: .lastPushedBranch)
        self.prNumber = try c.decodeIfPresent(Int.self, forKey: .prNumber)
        self.prUrl = try c.decodeIfPresent(String.self, forKey: .prUrl)
        self.prState = try c.decodeIfPresent(String.self, forKey: .prState)
    }
}

public struct ReviewDetail: Codable, Equatable, Sendable {
    public let id: String
    public let schemaVersion: Int
    public let repoName: String
    public let repoPath: String
    public let branch: String
    public let baseSha: String
    public let headSha: String
    public let commits: [CommitWithState]
    public let push: PushInfo?
    public let compareRef: String?
    public let compareSha: String?

    public init(
        id: String,
        schemaVersion: Int,
        repoName: String,
        repoPath: String,
        branch: String,
        baseSha: String,
        headSha: String,
        commits: [CommitWithState],
        push: PushInfo?,
        compareRef: String? = nil,
        compareSha: String? = nil
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.repoName = repoName
        self.repoPath = repoPath
        self.branch = branch
        self.baseSha = baseSha
        self.headSha = headSha
        self.commits = commits
        self.push = push
        self.compareRef = compareRef
        self.compareSha = compareSha
    }

    public var asFixture: ReviewFixture {
        ReviewFixture(
            schemaVersion: schemaVersion,
            repoName: repoName,
            baseSha: baseSha,
            headSha: headSha,
            commits: commits.map(\.asCommit)
        )
    }
}

// MARK: - Commit Comparison / Interdiff Wire Models

public struct CompareTarget: Codable, Equatable, Identifiable, Sendable {
    public let ref: String
    public let sha: String
    public let shortSha: String
    public let label: String
    public let category: String // configured, remote, history, reflog, branch_commit, ref
    public let subject: String
    public let timestamp: String?

    public var id: String { "\(category):\(sha):\(ref)" }

    public init(
        ref: String,
        sha: String,
        shortSha: String,
        label: String,
        category: String,
        subject: String,
        timestamp: String? = nil
    ) {
        self.ref = ref
        self.sha = sha
        self.shortSha = shortSha
        self.label = label
        self.category = category
        self.subject = subject
        self.timestamp = timestamp
    }
}

public struct CompareTargetsResponse: Codable, Equatable, Sendable {
    public let reviewId: String
    public let branch: String
    public let headSha: String
    public let baseSha: String
    public let configuredRef: String?
    public let targets: [CompareTarget]

    public init(
        reviewId: String,
        branch: String,
        headSha: String,
        baseSha: String,
        configuredRef: String? = nil,
        targets: [CompareTarget]
    ) {
        self.reviewId = reviewId
        self.branch = branch
        self.headSha = headSha
        self.baseSha = baseSha
        self.configuredRef = configuredRef
        self.targets = targets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.reviewId = try c.decode(String.self, forKey: .reviewId)
        self.branch = try c.decode(String.self, forKey: .branch)
        self.headSha = try c.decode(String.self, forKey: .headSha)
        self.baseSha = try c.decodeIfPresent(String.self, forKey: .baseSha) ?? ""
        self.configuredRef = try c.decodeIfPresent(String.self, forKey: .configuredRef)
        self.targets = try c.decodeIfPresent([CompareTarget].self, forKey: .targets) ?? []
    }
}

public struct CompareSummary: Codable, Equatable, Sendable {
    public let unchanged: Int
    public let messageOnly: Int
    public let reworked: Int
    public let new: Int
    public let dropped: Int
    public let netFiles: Int
    public let netAdded: Int
    public let netDeleted: Int

    public init(
        unchanged: Int,
        messageOnly: Int,
        reworked: Int,
        new: Int,
        dropped: Int,
        netFiles: Int,
        netAdded: Int,
        netDeleted: Int
    ) {
        self.unchanged = unchanged
        self.messageOnly = messageOnly
        self.reworked = reworked
        self.new = new
        self.dropped = dropped
        self.netFiles = netFiles
        self.netAdded = netAdded
        self.netDeleted = netDeleted
    }

    public var changedCommitCount: Int {
        reworked + new + messageOnly + dropped
    }
}

public struct CompareEntry: Codable, Equatable, Sendable {
    public let status: String // unchanged, message_only, reworked, new, dropped
    public let oldIndex: Int?
    public let newIndex: Int?
    public let oldSha: String?
    public let oldShortSha: String?
    public let oldSubject: String?
    public let interdiffMode: String?
    public let interdiffNote: String?
    public let messageDiff: String?
    public let decidable: Bool
    public let commitKey: String?
    public let decision: String?
    public let commit: Commit

    public init(
        status: String,
        oldIndex: Int? = nil,
        newIndex: Int? = nil,
        oldSha: String? = nil,
        oldShortSha: String? = nil,
        oldSubject: String? = nil,
        interdiffMode: String? = nil,
        interdiffNote: String? = nil,
        messageDiff: String? = nil,
        decidable: Bool,
        commitKey: String? = nil,
        decision: String? = nil,
        commit: Commit
    ) {
        self.status = status
        self.oldIndex = oldIndex
        self.newIndex = newIndex
        self.oldSha = oldSha
        self.oldShortSha = oldShortSha
        self.oldSubject = oldSubject
        self.interdiffMode = interdiffMode
        self.interdiffNote = interdiffNote
        self.messageDiff = messageDiff
        self.decidable = decidable
        self.commitKey = commitKey
        self.decision = decision
        self.commit = commit
    }
}

public struct ReviewCompareResponse: Codable, Equatable, Sendable {
    public let reviewId: String
    public let repoName: String
    public let branch: String
    public let againstRef: String
    public let againstSha: String
    public let againstShortSha: String
    public let againstSubject: String
    public let headSha: String
    public let headShortSha: String
    public let oldBaseSha: String
    public let newBaseSha: String
    public let relation: String
    public let baseMovedCommits: Int
    public let netDiffMethod: String
    public let netDiffNote: String?
    public let conflictFiles: [String]?
    public let netDiff: Commit
    public let entries: [CompareEntry]
    public let rangeDiffText: String?
    public let summary: CompareSummary
    public let push: PushInfo?

    public init(
        reviewId: String,
        repoName: String,
        branch: String,
        againstRef: String,
        againstSha: String,
        againstShortSha: String,
        againstSubject: String,
        headSha: String,
        headShortSha: String,
        oldBaseSha: String,
        newBaseSha: String,
        relation: String,
        baseMovedCommits: Int,
        netDiffMethod: String,
        netDiffNote: String? = nil,
        conflictFiles: [String]? = nil,
        netDiff: Commit,
        entries: [CompareEntry],
        rangeDiffText: String? = nil,
        summary: CompareSummary,
        push: PushInfo? = nil
    ) {
        self.reviewId = reviewId
        self.repoName = repoName
        self.branch = branch
        self.againstRef = againstRef
        self.againstSha = againstSha
        self.againstShortSha = againstShortSha
        self.againstSubject = againstSubject
        self.headSha = headSha
        self.headShortSha = headShortSha
        self.oldBaseSha = oldBaseSha
        self.newBaseSha = newBaseSha
        self.relation = relation
        self.baseMovedCommits = baseMovedCommits
        self.netDiffMethod = netDiffMethod
        self.netDiffNote = netDiffNote
        self.conflictFiles = conflictFiles
        self.netDiff = netDiff
        self.entries = entries
        self.rangeDiffText = rangeDiffText
        self.summary = summary
        self.push = push
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.reviewId = try c.decode(String.self, forKey: .reviewId)
        self.repoName = try c.decode(String.self, forKey: .repoName)
        self.branch = try c.decode(String.self, forKey: .branch)
        self.againstRef = try c.decode(String.self, forKey: .againstRef)
        self.againstSha = try c.decode(String.self, forKey: .againstSha)
        self.againstShortSha = try c.decode(String.self, forKey: .againstShortSha)
        self.againstSubject = try c.decodeIfPresent(String.self, forKey: .againstSubject) ?? ""
        self.headSha = try c.decode(String.self, forKey: .headSha)
        self.headShortSha = try c.decode(String.self, forKey: .headShortSha)
        self.oldBaseSha = try c.decodeIfPresent(String.self, forKey: .oldBaseSha) ?? ""
        self.newBaseSha = try c.decodeIfPresent(String.self, forKey: .newBaseSha) ?? ""
        self.relation = try c.decode(String.self, forKey: .relation)
        self.baseMovedCommits = try c.decodeIfPresent(Int.self, forKey: .baseMovedCommits) ?? 0
        self.netDiffMethod = try c.decode(String.self, forKey: .netDiffMethod)
        self.netDiffNote = try c.decodeIfPresent(String.self, forKey: .netDiffNote)
        self.conflictFiles = try c.decodeIfPresent([String].self, forKey: .conflictFiles)
        self.netDiff = try c.decode(Commit.self, forKey: .netDiff)
        self.entries = try c.decodeIfPresent([CompareEntry].self, forKey: .entries) ?? []
        self.rangeDiffText = try c.decodeIfPresent(String.self, forKey: .rangeDiffText)
        self.summary = try c.decode(CompareSummary.self, forKey: .summary)
        self.push = try c.decodeIfPresent(PushInfo.self, forKey: .push)
    }
}

public struct FileContent: Codable, Equatable, Sendable {
    public let path: String
    public let sha: String
    public let language: String
    public let lines: [DiffLine]
    public let totalLines: Int?
    public let startLine: Int?
    public let endLine: Int?
    public let sections: [Int: String]?

    public init(
        path: String,
        sha: String,
        language: String,
        lines: [DiffLine],
        totalLines: Int? = nil,
        startLine: Int? = nil,
        endLine: Int? = nil,
        sections: [Int: String]? = nil
    ) {
        self.path = path
        self.sha = sha
        self.language = language
        self.lines = lines
        self.totalLines = totalLines
        self.startLine = startLine
        self.endLine = endLine
        self.sections = sections
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.path = try c.decode(String.self, forKey: .path)
        self.sha = try c.decode(String.self, forKey: .sha)
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""
        self.lines = try c.decodeIfPresent([DiffLine].self, forKey: .lines) ?? []
        self.totalLines = try c.decodeIfPresent(Int.self, forKey: .totalLines)
        self.startLine = try c.decodeIfPresent(Int.self, forKey: .startLine)
        self.endLine = try c.decodeIfPresent(Int.self, forKey: .endLine)
        self.sections = try c.decodeIfPresent([Int: String].self, forKey: .sections)
    }
}

public struct HoverBlock: Codable, Equatable, Sendable {
    public let kind: String // "code", "text", "divider"
    public let language: String?
    public let lines: [String]?
    public let spans: [[SyntaxSpan]]?

    public init(kind: String, language: String? = nil, lines: [String]? = nil, spans: [[SyntaxSpan]]? = nil) {
        self.kind = kind
        self.language = language
        self.lines = lines
        self.spans = spans
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decode(String.self, forKey: .kind)
        self.language = try c.decodeIfPresent(String.self, forKey: .language)
        self.lines = try c.decodeIfPresent([String].self, forKey: .lines)
        if let rawSpans = try c.decodeIfPresent([[SyntaxSpan]?].self, forKey: .spans) {
            self.spans = rawSpans.map { $0 ?? [] }
        } else {
            self.spans = nil
        }
    }
}

public struct DefinitionTarget: Codable, Equatable, Sendable {
    public let path: String
    public let absolutePath: String?
    public let inRepo: Bool
    public let line: Int
    public let character: Int
    public let snippetStartLine: Int
    public let snippetLines: [String]?
    public let snippetSpans: [[SyntaxSpan]]?

    public init(
        path: String,
        absolutePath: String?,
        inRepo: Bool,
        line: Int,
        character: Int,
        snippetStartLine: Int,
        snippetLines: [String]?,
        snippetSpans: [[SyntaxSpan]]? = nil
    ) {
        self.path = path
        self.absolutePath = absolutePath
        self.inRepo = inRepo
        self.line = line
        self.character = character
        self.snippetStartLine = snippetStartLine
        self.snippetLines = snippetLines
        self.snippetSpans = snippetSpans
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.path = try c.decode(String.self, forKey: .path)
        self.absolutePath = try c.decodeIfPresent(String.self, forKey: .absolutePath)
        self.inRepo = try c.decode(Bool.self, forKey: .inRepo)
        self.line = try c.decode(Int.self, forKey: .line)
        self.character = try c.decode(Int.self, forKey: .character)
        self.snippetStartLine = try c.decode(Int.self, forKey: .snippetStartLine)
        self.snippetLines = try c.decodeIfPresent([String].self, forKey: .snippetLines)
        if let rawSpans = try c.decodeIfPresent([[SyntaxSpan]?].self, forKey: .snippetSpans) {
            self.snippetSpans = rawSpans.map { $0 ?? [] }
        } else {
            self.snippetSpans = nil
        }
    }
}

public struct PeekResponse: Codable, Equatable, Sendable {
    public let found: Bool
    public let source: String
    public let language: String
    public let hover: String?
    public let hoverBlocks: [HoverBlock]?
    public let definition: DefinitionTarget?
    public let latencyMs: Int64

    public init(
        found: Bool,
        source: String,
        language: String,
        hover: String?,
        hoverBlocks: [HoverBlock]? = nil,
        definition: DefinitionTarget?,
        latencyMs: Int64
    ) {
        self.found = found
        self.source = source
        self.language = language
        self.hover = hover
        self.hoverBlocks = hoverBlocks
        self.definition = definition
        self.latencyMs = latencyMs
    }
}

public struct ReferenceSite: Codable, Equatable, Sendable {
    public let path: String
    public let inChange: Bool
    public let line: Int
    public let character: Int
    public let snippetStartLine: Int
    public let snippetLines: [String]?
    public let snippetSpans: [[SyntaxSpan]]?

    public init(
        path: String,
        inChange: Bool,
        line: Int,
        character: Int,
        snippetStartLine: Int,
        snippetLines: [String]?,
        snippetSpans: [[SyntaxSpan]]? = nil
    ) {
        self.path = path
        self.inChange = inChange
        self.line = line
        self.character = character
        self.snippetStartLine = snippetStartLine
        self.snippetLines = snippetLines
        self.snippetSpans = snippetSpans
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.path = try c.decode(String.self, forKey: .path)
        self.inChange = try c.decode(Bool.self, forKey: .inChange)
        self.line = try c.decode(Int.self, forKey: .line)
        self.character = try c.decode(Int.self, forKey: .character)
        self.snippetStartLine = try c.decode(Int.self, forKey: .snippetStartLine)
        self.snippetLines = try c.decodeIfPresent([String].self, forKey: .snippetLines)
        if let rawSpans = try c.decodeIfPresent([[SyntaxSpan]?].self, forKey: .snippetSpans) {
            self.snippetSpans = rawSpans.map { $0 ?? [] }
        } else {
            self.snippetSpans = nil
        }
    }
}

public struct ReferencesResponse: Codable, Equatable, Sendable {
    public let source: String
    public let count: Int
    public let sites: [ReferenceSite]?
    public let latencyMs: Int64

    public init(source: String, count: Int, sites: [ReferenceSite]?, latencyMs: Int64) {
        self.source = source
        self.count = count
        self.sites = sites
        self.latencyMs = latencyMs
    }
}

public enum RailSide: String, Codable, Equatable, Sendable {
    case left
    case right
}

public enum ReadingLineMode: String, Codable, Equatable, Sendable {
    case thumbBand = "thumb_band"
    case top
}

public struct Tunables: Codable, Equatable, Sendable {
    public var version: Int
    public var railSide: RailSide
    public var fontFamily: String
    public var fontSizePt: Int
    public var minFontSizePt: Int
    public var maxFontSizePt: Int
    public var tabWidth: Int
    public var readingLineMode: ReadingLineMode
    public var thumbBandOffsetPt: Double
    public var hitBoxMinCells: Int
    public var nameSnapRadiusPt: Double
    public var loupeDelayMs: Int
    public var loupeHysteresisPt: Double
    public var loupeCancelRadiusPt: Double
    public var restThresholdMs: Int
    public var gutterMaxPressMs: Int
    public var decisionArmDelayMs: Int
    public var confirmDelayMs: Int
    public var confirmMinDistancePt: Double
    public var railWidthPt: Double
    public var gutterWidthPt: Double
    public var stripHeightPt: Double
    public var railBottomEmptyPt: Double
    public var edgeInsetPt: Double
    public var theme: String

    public static let `default` = Tunables(
        version: 1,
        railSide: .left,
        fontFamily: "Iosevka Fixed",
        fontSizePt: 15,
        minFontSizePt: ReaderPreferences.supportedMinFontSizePt,
        maxFontSizePt: ReaderPreferences.supportedMaxFontSizePt,
        tabWidth: 4,
        readingLineMode: .thumbBand,
        thumbBandOffsetPt: 545,
        hitBoxMinCells: 3,
        nameSnapRadiusPt: 24,
        loupeDelayMs: 300,
        loupeHysteresisPt: 6,
        loupeCancelRadiusPt: 24,
        restThresholdMs: 1500,
        gutterMaxPressMs: 400,
        decisionArmDelayMs: 400,
        confirmDelayMs: 600,
        confirmMinDistancePt: 200,
        railWidthPt: 72,
        gutterWidthPt: 44,
        stripHeightPt: 72,
        railBottomEmptyPt: 150,
        edgeInsetPt: 0,
        theme: "molokai"
    )
}

public struct Point2D: Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public func distance(to other: Point2D) -> Double {
        let dx = x - other.x
        let dy = y - other.y
        return (dx * dx + dy * dy).squareRoot()
    }
}

public struct Rect2D: Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midX: Double { x + width * 0.5 }
    public var midY: Double { y + height * 0.5 }

    public func contains(_ p: Point2D) -> Bool {
        p.x >= minX && p.x <= maxX && p.y >= minY && p.y <= maxY
    }

    public func distance(to p: Point2D) -> Double {
        let dx = max(minX - p.x, 0, p.x - maxX)
        let dy = max(minY - p.y, 0, p.y - maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}
