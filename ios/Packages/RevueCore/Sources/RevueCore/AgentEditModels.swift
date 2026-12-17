import Foundation

// MARK: - Line Comments & Agent Commit Edit Wire Models

public struct AgentModelOption: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let efforts: [String]
    public let defaultEffort: String?

    public var supportsEffort: Bool {
        !efforts.isEmpty
    }

    public init(
        id: String,
        name: String,
        efforts: [String] = [],
        defaultEffort: String? = nil
    ) {
        self.id = id
        self.name = name
        self.efforts = efforts
        self.defaultEffort = defaultEffort
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? self.id
        self.efforts = try c.decodeIfPresent([String].self, forKey: .efforts) ?? []
        self.defaultEffort = try c.decodeIfPresent(String.self, forKey: .defaultEffort)
    }
}

public struct AgentBackendInfo: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let binary: String
    public let available: Bool
    public let isDefault: Bool
    public let readOnly: Bool
    public let defaultModel: String?
    public let defaultEffort: String?
    public let models: [AgentModelOption]

    public init(
        id: String,
        name: String,
        binary: String,
        available: Bool,
        isDefault: Bool,
        readOnly: Bool = false,
        defaultModel: String? = nil,
        defaultEffort: String? = nil,
        models: [AgentModelOption] = []
    ) {
        self.id = id
        self.name = name
        self.binary = binary
        self.available = available
        self.isDefault = isDefault
        self.readOnly = readOnly
        self.defaultModel = defaultModel
        self.defaultEffort = defaultEffort
        self.models = models
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? self.id
        self.binary = try c.decodeIfPresent(String.self, forKey: .binary) ?? self.id
        self.available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
        self.isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        self.readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        self.defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        self.defaultEffort = try c.decodeIfPresent(String.self, forKey: .defaultEffort)
        self.models = try c.decodeIfPresent([AgentModelOption].self, forKey: .models) ?? []
    }
}

public struct AgentBackendsResponse: Codable, Equatable, Sendable {
    public let defaultBackend: String
    public let backends: [AgentBackendInfo]

    public init(defaultBackend: String, backends: [AgentBackendInfo]) {
        self.defaultBackend = defaultBackend
        self.backends = backends
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.defaultBackend = try c.decodeIfPresent(String.self, forKey: .defaultBackend) ?? "agy"
        self.backends = try c.decodeIfPresent([AgentBackendInfo].self, forKey: .backends) ?? []
    }
}

public struct LineComment: Codable, Equatable, Identifiable, Sendable {
    public static let commitMessageFilePath = "COMMIT_MSG"
    public static let commitMessageSide = "commit_message"
    public static let commitSide = "commit"

    public let id: String
    public let reviewId: String
    public let commitSha: String
    public let commitKey: String
    public let filePath: String
    public let line: Int
    public let oldLine: Int?
    public let newLine: Int?
    public let side: String
    public let lineText: String?
    public let tokenText: String?
    public let body: String
    public let status: String // open, running, applied, failed, resolved
    public let jobId: String?
    public let createdAt: String
    public let updatedAt: String

    public init(
        id: String,
        reviewId: String,
        commitSha: String,
        commitKey: String,
        filePath: String,
        line: Int,
        oldLine: Int? = nil,
        newLine: Int? = nil,
        side: String,
        lineText: String? = nil,
        tokenText: String? = nil,
        body: String,
        status: String,
        jobId: String? = nil,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.reviewId = reviewId
        self.commitSha = commitSha
        self.commitKey = commitKey
        self.filePath = filePath
        self.line = line
        self.oldLine = oldLine
        self.newLine = newLine
        self.side = side
        self.lineText = lineText
        self.tokenText = tokenText
        self.body = body
        self.status = status
        self.jobId = jobId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isActionable: Bool {
        status == "open" || status == "failed"
    }

    public var isActive: Bool {
        status == "open" || status == "queued" || status == "running" || status == "failed"
    }

    public var isCommitMessage: Bool {
        side == Self.commitMessageSide
    }

    public var isCommitLevel: Bool {
        side == Self.commitSide || (filePath.isEmpty && !isCommitMessage)
    }

    public var displayLocation: String {
        if isCommitMessage {
            return line <= 1 ? "Commit Subject" : "Commit Message:\(line)"
        }
        if isCommitLevel {
            return "Whole Commit"
        }
        return "\(filePath):\(line)"
    }

    public var compactLocation: CompactLocation {
        AgentQueueHelper.compactLocation(
            filePath: filePath,
            line: line,
            isCommitMessage: isCommitMessage,
            isCommitLevel: isCommitLevel,
            commitShortSha: ""
        )
    }

    /// Returns whether this comment is anchored to the same line and diff side as `anchor`.
    public func matches(anchor: LineCommentAnchor) -> Bool {
        if anchor.isCommitLevel {
            return isCommitLevel
        }
        if isCommitLevel {
            return false
        }
        if anchor.isCommitMessage {
            guard isCommitMessage else { return false }
            let commentLine = positiveLine(newLine) ?? positiveLine(line)
            let anchorLine = positiveLine(anchor.newLine) ?? positiveLine(anchor.line)
            return commentLine != nil && commentLine == anchorLine
        }
        guard !isCommitMessage, filePath == anchor.filePath else { return false }
        guard let commentTarget = CodeLineSideTarget(side: side, line: line, oldLine: oldLine, newLine: newLine),
              let anchorTarget = CodeLineSideTarget(side: anchor.side, line: anchor.line, oldLine: anchor.oldLine, newLine: anchor.newLine) else {
            return false
        }
        return commentTarget == anchorTarget
    }
}

public struct LineCommentsResponse: Codable, Equatable, Sendable {
    public let comments: [LineComment]

    public init(comments: [LineComment]) {
        self.comments = comments
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.comments = try c.decodeIfPresent([LineComment].self, forKey: .comments) ?? []
    }
}

public struct AgentEditJob: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let reviewId: String
    public let repoPath: String
    public let branch: String
    public let backend: String
    public let model: String?
    public let targetSha: String
    public let targetShortSha: String
    public let targetSubject: String
    public let targetCommitKey: String?
    public let oldHeadSha: String
    public let newCommitSha: String?
    public let newShortSha: String?
    public let newHeadSha: String?
    public let backupRef: String?
    public let rebasedCommits: Int
    public let commentIds: [String]
    public let comments: [LineComment]
    public let sourceQuestionId: String?
    public let status: String // queued, running, succeeded, failed, cancelled, reverted
    public let stage: String?
    public let progress: [String]
    public let summary: String?
    public let diffStat: String?
    public let error: String?
    public let revertible: Bool
    public let queueOrder: Int
    public let queuePosition: Int
    public let threadOrder: Int
    public let createdAt: String
    public let updatedAt: String
    public let completedAt: String?

    public var isRunning: Bool {
        status == "queued" || status == "running"
    }

    public var isQueued: Bool {
        status == "queued"
    }

    public var isActivelyRunning: Bool {
        status == "running"
    }

    public var primaryInstruction: String {
        comments.first?.body ?? ""
    }

    public var canEditInQueue: Bool {
        isQueued && comments.count == 1
    }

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
        reviewId: String,
        repoPath: String,
        branch: String,
        backend: String,
        model: String? = nil,
        targetSha: String,
        targetShortSha: String,
        targetSubject: String,
        targetCommitKey: String? = nil,
        oldHeadSha: String,
        newCommitSha: String? = nil,
        newShortSha: String? = nil,
        newHeadSha: String? = nil,
        backupRef: String? = nil,
        rebasedCommits: Int = 0,
        commentIds: [String] = [],
        comments: [LineComment] = [],
        sourceQuestionId: String? = nil,
        status: String,
        stage: String? = nil,
        progress: [String] = [],
        summary: String? = nil,
        diffStat: String? = nil,
        error: String? = nil,
        revertible: Bool = false,
        queueOrder: Int = 0,
        queuePosition: Int = 0,
        threadOrder: Int = 0,
        createdAt: String,
        updatedAt: String,
        completedAt: String? = nil
    ) {
        self.id = id
        self.reviewId = reviewId
        self.repoPath = repoPath
        self.branch = branch
        self.backend = backend
        self.model = model
        self.targetSha = targetSha
        self.targetShortSha = targetShortSha
        self.targetSubject = targetSubject
        self.targetCommitKey = targetCommitKey
        self.oldHeadSha = oldHeadSha
        self.newCommitSha = newCommitSha
        self.newShortSha = newShortSha
        self.newHeadSha = newHeadSha
        self.backupRef = backupRef
        self.rebasedCommits = rebasedCommits
        self.commentIds = commentIds
        self.comments = comments
        self.sourceQuestionId = sourceQuestionId
        self.status = status
        self.stage = stage
        self.progress = progress
        self.summary = summary
        self.diffStat = diffStat
        self.error = error
        self.revertible = revertible
        self.queueOrder = queueOrder
        self.queuePosition = queuePosition
        self.threadOrder = threadOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.reviewId = try c.decode(String.self, forKey: .reviewId)
        self.repoPath = try c.decodeIfPresent(String.self, forKey: .repoPath) ?? ""
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch) ?? ""
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "agy"
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.targetSha = try c.decode(String.self, forKey: .targetSha)
        self.targetShortSha = try c.decodeIfPresent(String.self, forKey: .targetShortSha) ?? String(self.targetSha.prefix(10))
        self.targetSubject = try c.decodeIfPresent(String.self, forKey: .targetSubject) ?? ""
        self.targetCommitKey = try c.decodeIfPresent(String.self, forKey: .targetCommitKey)
        self.oldHeadSha = try c.decodeIfPresent(String.self, forKey: .oldHeadSha) ?? ""
        self.newCommitSha = try c.decodeIfPresent(String.self, forKey: .newCommitSha)
        self.newShortSha = try c.decodeIfPresent(String.self, forKey: .newShortSha)
        self.newHeadSha = try c.decodeIfPresent(String.self, forKey: .newHeadSha)
        self.backupRef = try c.decodeIfPresent(String.self, forKey: .backupRef)
        self.rebasedCommits = try c.decodeIfPresent(Int.self, forKey: .rebasedCommits) ?? 0
        self.commentIds = try c.decodeIfPresent([String].self, forKey: .commentIds) ?? []
        self.comments = try c.decodeIfPresent([LineComment].self, forKey: .comments) ?? []
        self.sourceQuestionId = try c.decodeIfPresent(String.self, forKey: .sourceQuestionId)
        self.status = try c.decode(String.self, forKey: .status)
        self.stage = try c.decodeIfPresent(String.self, forKey: .stage)
        self.progress = try c.decodeIfPresent([String].self, forKey: .progress) ?? []
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary)
        self.diffStat = try c.decodeIfPresent(String.self, forKey: .diffStat)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.revertible = try c.decodeIfPresent(Bool.self, forKey: .revertible) ?? false
        self.queueOrder = try c.decodeIfPresent(Int.self, forKey: .queueOrder) ?? 0
        self.queuePosition = try c.decodeIfPresent(Int.self, forKey: .queuePosition) ?? 0
        self.threadOrder = try c.decodeIfPresent(Int.self, forKey: .threadOrder) ?? 0
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        self.completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt)
    }
}

public struct AgentEditJobsResponse: Codable, Equatable, Sendable {
    public let jobs: [AgentEditJob]

    public init(jobs: [AgentEditJob]) {
        self.jobs = jobs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.jobs = try c.decodeIfPresent([AgentEditJob].self, forKey: .jobs) ?? []
    }
}

// MARK: - Read-Only AI Questions & Follow-Up Wire Models

public struct AgentQuestionTurn: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let question: String
    public let answer: String?
    public let backend: String
    public let model: String?
    public let effort: String?
    public let status: String // queued, running, succeeded, failed, cancelled
    public let stage: String?
    public let progress: [String]
    public let error: String?
    public let threadOrder: Int
    public let createdAt: String
    public let completedAt: String?

    public var isRunning: Bool {
        status == "running" || status == "queued"
    }

    public var isQueued: Bool {
        status == "queued"
    }

    public var isActivelyRunning: Bool {
        status == "running"
    }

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
        question: String,
        answer: String? = nil,
        backend: String,
        model: String? = nil,
        effort: String? = nil,
        status: String,
        stage: String? = nil,
        progress: [String] = [],
        error: String? = nil,
        threadOrder: Int = 0,
        createdAt: String,
        completedAt: String? = nil
    ) {
        self.id = id
        self.question = question
        self.answer = answer
        self.backend = backend
        self.model = model
        self.effort = effort
        self.status = status
        self.stage = stage
        self.progress = progress
        self.error = error
        self.threadOrder = threadOrder
        self.createdAt = createdAt
        self.completedAt = completedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        self.answer = try c.decodeIfPresent(String.self, forKey: .answer)
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "agy"
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.effort = try c.decodeIfPresent(String.self, forKey: .effort)
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "running"
        self.stage = try c.decodeIfPresent(String.self, forKey: .stage)
        self.progress = try c.decodeIfPresent([String].self, forKey: .progress) ?? []
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.threadOrder = try c.decodeIfPresent(Int.self, forKey: .threadOrder) ?? 0
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        self.completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt)
    }
}

public struct AgentQuestion: Codable, Equatable, Identifiable, Sendable {
    public static let commitSide = "commit"

    public let id: String
    public let reviewId: String
    public let repoPath: String
    public let branch: String
    public let backend: String
    public let model: String?
    public let effort: String?
    public let targetSha: String
    public let targetShortSha: String
    public let targetSubject: String
    public let commitKey: String?
    public let filePath: String
    public let line: Int
    public let oldLine: Int?
    public let newLine: Int?
    public let side: String // new, old, context, commit_message, commit
    public let lineText: String?
    public let tokenText: String?
    public let question: String
    public let answer: String?
    public let turns: [AgentQuestionTurn]
    public let editJobIds: [String]
    public let status: String // running, succeeded, failed, cancelled
    public let stage: String?
    public let progress: [String]
    public let error: String?
    public let createdAt: String
    public let updatedAt: String
    public let completedAt: String?

    public var isRunning: Bool {
        status == "running" || status == "queued" || turns.contains(where: \.isRunning)
    }

    public var isQueued: Bool {
        status == "queued"
    }

    public var isActivelyRunning: Bool {
        status == "running" || turns.contains(where: \.isActivelyRunning)
    }

    public var queuedTurns: [AgentQuestionTurn] {
        turns
            .enumerated()
            .filter { $0.element.isQueued }
            .sorted { lhs, rhs in
                let lo = lhs.element.threadOrder > 0 ? lhs.element.threadOrder : (lhs.offset + 1)
                let ro = rhs.element.threadOrder > 0 ? rhs.element.threadOrder : (rhs.offset + 1)
                if lo != ro { return lo < ro }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    public var queuedTurnCount: Int {
        queuedTurns.count
    }

    public var isCommitMessage: Bool {
        side == LineComment.commitMessageSide
    }

    public var isCommitLevel: Bool {
        side == Self.commitSide || (filePath.isEmpty && !isCommitMessage)
    }

    public var displayLocation: String {
        if isCommitMessage {
            return line <= 1 ? "Commit Subject" : "Commit Message:\(line)"
        }
        if isCommitLevel {
            return "Commit \(targetShortSha)"
        }
        if line > 0 {
            return "\(filePath):\(line)"
        }
        return filePath
    }

    public var compactLocation: CompactLocation {
        AgentQueueHelper.compactLocation(
            filePath: filePath,
            line: line,
            isCommitMessage: isCommitMessage,
            isCommitLevel: isCommitLevel,
            commitShortSha: targetShortSha
        )
    }

    /// Returns whether this Q&A thread is anchored to the same commit, commit-message line, or code line + side as `anchor`.
    public func matches(anchor: LineCommentAnchor) -> Bool {
        if anchor.isCommitLevel {
            return isCommitLevel
        }
        if anchor.isCommitMessage {
            guard isCommitMessage else { return false }
            let qLine = positiveLine(newLine) ?? positiveLine(line)
            let anchorLine = positiveLine(anchor.newLine) ?? positiveLine(anchor.line)
            return qLine != nil && qLine == anchorLine
        }
        guard !isCommitMessage, !isCommitLevel, filePath == anchor.filePath else { return false }
        guard let qTarget = CodeLineSideTarget(side: side, line: line, oldLine: oldLine, newLine: newLine),
              let anchorTarget = CodeLineSideTarget(side: anchor.side, line: anchor.line, oldLine: anchor.oldLine, newLine: anchor.newLine) else {
            return false
        }
        return qTarget == anchorTarget
    }

    public var latestProgressLine: String {
        if isQueued, let nextTurnLine = queuedTurns.first?.latestProgressLine, !nextTurnLine.isEmpty {
            return nextTurnLine
        }
        if let last = progress.last, !last.isEmpty {
            return last
        }
        if let stage, !stage.isEmpty {
            return stage
        }
        return status
    }

    public var latestQuestionText: String {
        if let last = turns.last?.question, !last.isEmpty {
            return last
        }
        return question
    }

    /// Returns the most relevant question prompt to display on summary cards:
    /// the actively running turn first, then the next queued turn in execution order,
    /// then the latest non-queued turn, falling back to `latestQuestionText`.
    public var activeOrLatestQuestionText: String {
        if let active = turns.last(where: { $0.isActivelyRunning && !$0.question.isEmpty }) {
            return active.question
        }
        if isQueued, let nextQueued = queuedTurns.first, !nextQueued.question.isEmpty {
            return nextQueued.question
        }
        if let lastCompleted = turns.last(where: { !$0.isQueued && !$0.question.isEmpty }) {
            return lastCompleted.question
        }
        return latestQuestionText
    }

    public var latestAnswerText: String? {
        if let lastAns = turns.last(where: { ($0.answer?.isEmpty == false) })?.answer {
            return lastAns
        }
        if let answer, !answer.isEmpty {
            return answer
        }
        return nil
    }

    public var completedAnswerCount: Int {
        let fromTurns = turns.filter { $0.status == "succeeded" && ($0.answer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) }.count
        if fromTurns > 0 {
            return fromTurns
        }
        return (answer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? 1 : 0
    }

    public var hasCompletedAnswer: Bool {
        completedAnswerCount > 0
    }

    public init(
        id: String,
        reviewId: String,
        repoPath: String = "",
        branch: String = "",
        backend: String = "agy",
        model: String? = nil,
        effort: String? = nil,
        targetSha: String,
        targetShortSha: String,
        targetSubject: String = "",
        commitKey: String? = nil,
        filePath: String = "",
        line: Int = 0,
        oldLine: Int? = nil,
        newLine: Int? = nil,
        side: String = AgentQuestion.commitSide,
        lineText: String? = nil,
        tokenText: String? = nil,
        question: String,
        answer: String? = nil,
        turns: [AgentQuestionTurn] = [],
        editJobIds: [String] = [],
        status: String,
        stage: String? = nil,
        progress: [String] = [],
        error: String? = nil,
        createdAt: String,
        updatedAt: String,
        completedAt: String? = nil
    ) {
        self.id = id
        self.reviewId = reviewId
        self.repoPath = repoPath
        self.branch = branch
        self.backend = backend
        self.model = model
        self.effort = effort
        self.targetSha = targetSha
        self.targetShortSha = targetShortSha
        self.targetSubject = targetSubject
        self.commitKey = commitKey
        self.filePath = filePath
        self.line = line
        self.oldLine = oldLine
        self.newLine = newLine
        self.side = side
        self.lineText = lineText
        self.tokenText = tokenText
        self.question = question
        self.answer = answer
        self.turns = turns
        self.editJobIds = editJobIds
        self.status = status
        self.stage = stage
        self.progress = progress
        self.error = error
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.reviewId = try c.decode(String.self, forKey: .reviewId)
        self.repoPath = try c.decodeIfPresent(String.self, forKey: .repoPath) ?? ""
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch) ?? ""
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "agy"
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.effort = try c.decodeIfPresent(String.self, forKey: .effort)
        self.targetSha = try c.decode(String.self, forKey: .targetSha)
        self.targetShortSha = try c.decodeIfPresent(String.self, forKey: .targetShortSha) ?? String(self.targetSha.prefix(10))
        self.targetSubject = try c.decodeIfPresent(String.self, forKey: .targetSubject) ?? ""
        self.commitKey = try c.decodeIfPresent(String.self, forKey: .commitKey)
        self.filePath = try c.decodeIfPresent(String.self, forKey: .filePath) ?? ""
        self.line = try c.decodeIfPresent(Int.self, forKey: .line) ?? 0
        self.oldLine = try c.decodeIfPresent(Int.self, forKey: .oldLine)
        self.newLine = try c.decodeIfPresent(Int.self, forKey: .newLine)
        self.side = try c.decodeIfPresent(String.self, forKey: .side) ?? (self.filePath.isEmpty ? Self.commitSide : "new")
        self.lineText = try c.decodeIfPresent(String.self, forKey: .lineText)
        self.tokenText = try c.decodeIfPresent(String.self, forKey: .tokenText)
        self.question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        self.answer = try c.decodeIfPresent(String.self, forKey: .answer)
        self.turns = try c.decodeIfPresent([AgentQuestionTurn].self, forKey: .turns) ?? []
        self.editJobIds = try c.decodeIfPresent([String].self, forKey: .editJobIds) ?? []
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "running"
        self.stage = try c.decodeIfPresent(String.self, forKey: .stage)
        self.progress = try c.decodeIfPresent([String].self, forKey: .progress) ?? []
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        self.updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        self.completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt)
    }
}

public struct AgentQuestionsResponse: Codable, Equatable, Sendable {
    public let questions: [AgentQuestion]

    public init(questions: [AgentQuestion]) {
        self.questions = questions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.questions = try c.decodeIfPresent([AgentQuestion].self, forKey: .questions) ?? []
    }
}

public struct ReorderQuestionQueueResponse: Codable, Equatable, Sendable {
    public let question: AgentQuestion
    public let jobs: [AgentEditJob]

    public init(question: AgentQuestion, jobs: [AgentEditJob]) {
        self.question = question
        self.jobs = jobs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.question = try c.decode(AgentQuestion.self, forKey: .question)
        self.jobs = try c.decodeIfPresent([AgentEditJob].self, forKey: .jobs) ?? []
    }
}

/// One queued Ask turn or queued Fix edit waiting inside a Q&A thread's T3-style queue tray.
public enum QueuedThreadItem: Equatable, Identifiable, Sendable {
    case turn(AgentQuestionTurn)
    case edit(AgentEditJob)

    public var id: String {
        switch self {
        case let .turn(t): return "turn:\(t.id)"
        case let .edit(j): return "edit:\(j.id)"
        }
    }

    public var itemKind: String {
        switch self {
        case .turn: return "turn"
        case .edit: return "edit"
        }
    }

    public var itemId: String {
        switch self {
        case let .turn(t): return t.id
        case let .edit(j): return j.id
        }
    }

    public var backend: String {
        switch self {
        case let .turn(t): return t.backend
        case let .edit(j): return j.backend
        }
    }

    public var model: String? {
        switch self {
        case let .turn(t): return t.model
        case let .edit(j): return j.model
        }
    }

    public var effort: String? {
        switch self {
        case let .turn(t): return t.effort
        case .edit: return nil
        }
    }

    public var text: String {
        switch self {
        case let .turn(t): return t.question
        case let .edit(j): return j.primaryInstruction
        }
    }

    public var targetShortSha: String? {
        switch self {
        case .turn: return nil
        case let .edit(j): return j.targetShortSha
        }
    }

    public var canEdit: Bool {
        switch self {
        case .turn: return true
        case let .edit(j): return j.canEditInQueue
        }
    }

    public var threadOrder: Int {
        switch self {
        case let .turn(t): return t.threadOrder
        case let .edit(j): return j.threadOrder
        }
    }

    public var createdAt: String {
        switch self {
        case let .turn(t): return t.createdAt
        case let .edit(j): return j.createdAt
        }
    }
}

/// One chronological entry rendered inside a Q&A thread that may escalate into write-and-fix edits.
public enum QuestionThreadTimelineItem: Equatable, Identifiable, Sendable {
    case turn(index: Int, turn: AgentQuestionTurn)
    case edit(index: Int, job: AgentEditJob)

    public var id: String {
        switch self {
        case let .turn(_, turn): return "turn:\(turn.id)"
        case let .edit(_, job): return "edit:\(job.id)"
        }
    }

    public var createdAt: String {
        switch self {
        case let .turn(_, turn): return turn.createdAt
        case let .edit(_, job): return job.createdAt
        }
    }

    public var threadOrder: Int {
        switch self {
        case let .turn(_, turn): return turn.threadOrder
        case let .edit(_, job): return job.threadOrder
        }
    }
}

/// Pure helpers for combining read-only Q&A turns with write-and-fix jobs escalated from the same thread.
public enum QuestionThreadTimeline {
    public static let defaultFixInstruction = "Fix the issue identified in the Q&A discussion above."

    /// Returns unique edit jobs belonging to `question`, sorted oldest-to-newest.
    public static func linkedJobs(for question: AgentQuestion, from allJobs: [AgentEditJob]) -> [AgentEditJob] {
        let linkedIDs = Set(question.editJobIds)
        var seen: Set<String> = []
        var matched: [AgentEditJob] = []
        for job in allJobs {
            guard !seen.contains(job.id) else { continue }
            if job.sourceQuestionId == question.id || linkedIDs.contains(job.id) {
                seen.insert(job.id)
                matched.append(job)
            }
        }
        return matched.sorted { lhs, rhs in
            compareTimestamps(lhs.createdAt, rhs.createdAt, fallbackOrder: lhs.id < rhs.id)
        }
    }

    /// Merges a question's turns and any linked fix jobs into a single chronological chat timeline.
    public static func build(question: AgentQuestion, allJobs: [AgentEditJob]) -> [QuestionThreadTimelineItem] {
        let turns: [AgentQuestionTurn] = question.turns.isEmpty
            ? [AgentQuestionTurn(
                id: question.id,
                question: question.question,
                answer: question.answer,
                backend: question.backend,
                model: question.model,
                effort: question.effort,
                status: question.status,
                stage: question.stage,
                progress: question.progress,
                error: question.error,
                createdAt: question.createdAt,
                completedAt: question.completedAt
            )]
            : question.turns

        let edits = linkedJobs(for: question, from: allJobs)

        struct TaggedEntry {
            let item: QuestionThreadTimelineItem
            let kindRank: Int // 0 = turn, 1 = edit (turns sort before edits on exact tie)
            let seq: Int
        }

        var entries: [TaggedEntry] = []
        entries.reserveCapacity(turns.count + edits.count)
        for (idx, t) in turns.enumerated() {
            entries.append(TaggedEntry(item: .turn(index: idx, turn: t), kindRank: 0, seq: idx))
        }
        for (idx, j) in edits.enumerated() {
            entries.append(TaggedEntry(item: .edit(index: idx, job: j), kindRank: 1, seq: idx))
        }

        entries.sort { lhs, rhs in
            let lOrd = lhs.item.threadOrder
            let rOrd = rhs.item.threadOrder
            if lOrd > 0 && rOrd > 0 && lOrd != rOrd {
                return lOrd < rOrd
            }
            let lEpoch = ReviewSessionContinuity.parseISO8601EpochSec(lhs.item.createdAt)
            let rEpoch = ReviewSessionContinuity.parseISO8601EpochSec(rhs.item.createdAt)
            if let lEpoch, let rEpoch, lEpoch != rEpoch {
                return lEpoch < rEpoch
            }
            if lhs.item.createdAt != rhs.item.createdAt {
                return lhs.item.createdAt < rhs.item.createdAt
            }
            if lhs.kindRank != rhs.kindRank {
                return lhs.kindRank < rhs.kindRank
            }
            return lhs.seq < rhs.seq
        }
        return entries.map(\.item)
    }

    /// Builds the active + completed chronological chat timeline, excluding queued items shown in the queue tray.
    public static func buildNonQueued(question: AgentQuestion, allJobs: [AgentEditJob]) -> [QuestionThreadTimelineItem] {
        build(question: question, allJobs: allJobs).filter { item in
            switch item {
            case let .turn(_, turn): return !turn.isQueued
            case let .edit(_, job): return !job.isQueued
            }
        }
    }

    /// Returns all queued Ask turns and queued linked Fix jobs for `question` in exact execution order.
    public static func queuedItems(question: AgentQuestion, allJobs: [AgentEditJob]) -> [QueuedThreadItem] {
        struct Tagged {
            let item: QueuedThreadItem
            let order: Int
            let seq: Int
        }
        var out: [Tagged] = []
        for (idx, t) in question.turns.enumerated() where t.isQueued {
            let ord = t.threadOrder > 0 ? t.threadOrder : (idx + 1)
            out.append(Tagged(item: .turn(t), order: ord, seq: idx))
        }
        for (idx, j) in linkedJobs(for: question, from: allJobs).enumerated() where j.isQueued {
            let ord = j.threadOrder > 0 ? j.threadOrder : (1_000_000 + idx)
            out.append(Tagged(item: .edit(j), order: ord, seq: 1000 + idx))
        }
        out.sort { lhs, rhs in
            if lhs.order != rhs.order {
                return lhs.order < rhs.order
            }
            return compareTimestamps(lhs.item.createdAt, rhs.item.createdAt, fallbackOrder: lhs.seq < rhs.seq)
        }
        return out.map(\.item)
    }

    /// Resolves the freshest branch HEAD SHA for chained edits launched from the same open chat sheet,
    /// avoiding a transient 409 mismatch if a prior linked edit just landed before the parent reloaded.
    public static func effectiveExpectedHeadSha(
        currentHeadSha: String,
        linkedJobs: [AgentEditJob]
    ) -> String {
        let trimmed = currentHeadSha.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let succeeded = linkedJobs
            .filter { $0.status == "succeeded" && ($0.newHeadSha?.isEmpty == false) }
            .sorted { compareTimestamps($0.createdAt, $1.createdAt, fallbackOrder: $0.id < $1.id) }
        var tracked = trimmed
        for _ in 0..<8 {
            if let next = succeeded.first(where: { $0.oldHeadSha == tracked }),
               let nextHead = next.newHeadSha,
               !nextHead.isEmpty,
               nextHead != tracked {
                tracked = nextHead
            } else {
                break
            }
        }
        return tracked
    }

    /// Returns whether `targetSha`/`commitKey` corresponds to an editable commit on the branch,
    /// walking recent succeeded/reverted linked edit rewrites so open chat sheets never get stuck
    /// disabled during the brief window before the parent review controller reloads `liveDetail`.
    public static func isQuestionCommitEditable(
        targetSha: String,
        commitKey: String?,
        branchCommitSHAs: Set<String>,
        branchCommitKeys: Set<String>,
        linkedJobs: [AgentEditJob]
    ) -> Bool {
        let trimmedSha = targetSha.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSha.isEmpty && branchCommitSHAs.contains(trimmedSha) {
            return true
        }
        if let commitKey, !commitKey.isEmpty, branchCommitKeys.contains(commitKey) {
            return true
        }
        guard !trimmedSha.isEmpty, !branchCommitSHAs.isEmpty else {
            return false
        }
        var reachable = branchCommitSHAs
        var changed = true
        var hops = 0
        while changed && hops < 8 {
            changed = false
            hops += 1
            for job in linkedJobs {
                if job.status == "succeeded",
                   let nextSha = job.newCommitSha,
                   !nextSha.isEmpty,
                   reachable.contains(job.targetSha),
                   !reachable.contains(nextSha) {
                    reachable.insert(nextSha)
                    changed = true
                } else if job.status == "reverted",
                          let prevNewSha = job.newCommitSha,
                          !prevNewSha.isEmpty,
                          reachable.contains(prevNewSha),
                          !reachable.contains(job.targetSha) {
                    reachable.insert(job.targetSha)
                    changed = true
                }
            }
            if reachable.contains(trimmedSha) {
                return true
            }
        }
        return reachable.contains(trimmedSha)
    }

    private static func compareTimestamps(_ lhs: String, _ rhs: String, fallbackOrder: Bool) -> Bool {
        let lEpoch = ReviewSessionContinuity.parseISO8601EpochSec(lhs)
        let rEpoch = ReviewSessionContinuity.parseISO8601EpochSec(rhs)
        if let lEpoch, let rEpoch, lEpoch != rEpoch {
            return lEpoch < rEpoch
        }
        if lhs != rhs {
            return lhs < rhs
        }
        return fallbackOrder
    }
}

/// Split location label that highlights the filename + line while keeping the directory prefix secondary.
public struct CompactLocation: Equatable, Sendable {
    public let primary: String
    public let directory: String?

    public init(primary: String, directory: String? = nil) {
        self.primary = primary
        self.directory = directory
    }
}

/// Pure helpers for ordering, partitioning, and moving queued agent edit jobs and thread queue items.
public enum AgentQueueHelper {
    /// Returns queued edit jobs sorted in exact FIFO execution order (position 1, 2, ...).
    public static func orderedQueuedEdits(from jobs: [AgentEditJob]) -> [AgentEditJob] {
        jobs.filter(\.isQueued).sorted { lhs, rhs in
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

    /// Returns actively running edit jobs (currently executing on the server).
    public static func activeRunningEdits(from jobs: [AgentEditJob]) -> [AgentEditJob] {
        jobs.filter(\.isActivelyRunning)
    }

    /// Returns completed, failed, cancelled, or reverted edit jobs (neither queued nor actively running).
    public static func historyEdits(from jobs: [AgentEditJob]) -> [AgentEditJob] {
        jobs.filter { !$0.isQueued && !$0.isActivelyRunning }
    }

    /// Returns running and completed/failed/cancelled/reverted edit jobs (excluding queued items).
    public static func nonQueuedEdits(from jobs: [AgentEditJob]) -> [AgentEditJob] {
        jobs.filter { !$0.isQueued }
    }

    /// Splits a comment or question anchor into a prominent primary label (basename:line or commit anchor)
    /// and an optional muted parent directory prefix so adjacent cards in the same directory stay easy to tell apart.
    public static func compactLocation(
        filePath: String,
        line: Int,
        isCommitMessage: Bool,
        isCommitLevel: Bool,
        commitShortSha: String
    ) -> CompactLocation {
        if isCommitMessage {
            return CompactLocation(primary: line <= 1 ? "Commit Subject" : "Commit Message:\(line)")
        }
        if isCommitLevel {
            let sha = commitShortSha.trimmingCharacters(in: .whitespacesAndNewlines)
            return CompactLocation(primary: sha.isEmpty ? "Whole Commit" : "Commit \(sha)")
        }
        var cleaned = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty else {
            return CompactLocation(primary: line > 0 ? "Line \(line)" : "Whole Commit")
        }
        let filename: String
        let directory: String?
        if let slash = cleaned.lastIndex(of: "/") {
            let dirPart = String(cleaned[..<slash])
            let basePart = String(cleaned[cleaned.index(after: slash)...])
            filename = basePart.isEmpty ? cleaned : basePart
            directory = dirPart.isEmpty ? nil : dirPart
        } else {
            filename = cleaned
            directory = nil
        }
        let primary = line > 0 ? "\(filename):\(line)" : filename
        return CompactLocation(primary: primary, directory: directory)
    }

    /// Condenses a multi-line Markdown answer into a clean single-paragraph preview string
    /// while preserving inline Markdown (bold, inline code, italics) for SwiftUI AttributedString rendering.
    public static func compactPreviewText(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var collected: [String] = []
        var fallbackCodeLines: [String] = []
        var inCodeFence = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("```") {
                inCodeFence.toggle()
                continue
            }
            if trimmed.isEmpty {
                continue
            }
            if inCodeFence {
                if fallbackCodeLines.count < 2 {
                    fallbackCodeLines.append(trimmed)
                }
                continue
            }
            // Skip Markdown horizontal rules ("---", "***", "___").
            let compactRule = trimmed.replacingOccurrences(of: " ", with: "")
            if compactRule.count >= 3,
               let firstChar = compactRule.first,
               (firstChar == "-" || firstChar == "*" || firstChar == "_"),
               compactRule.allSatisfy({ $0 == firstChar }) {
                continue
            }

            var cleaned = trimmed
            var wasHeading = false
            // Strip leading Markdown heading markers (e.g. "### Summary" -> "Summary:").
            if cleaned.hasPrefix("#") {
                var idx = cleaned.startIndex
                while idx < cleaned.endIndex && cleaned[idx] == "#" {
                    idx = cleaned.index(after: idx)
                }
                if idx < cleaned.endIndex && cleaned[idx] == " " {
                    cleaned = String(cleaned[cleaned.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                    wasHeading = !cleaned.isEmpty
                }
            } else if cleaned.hasPrefix("> ") {
                cleaned = String(cleaned.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if cleaned.hasPrefix("- ") || cleaned.hasPrefix("* ") {
                cleaned = String(cleaned.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }

            if wasHeading,
               let lastChar = cleaned.last,
               !":.!?—–".contains(lastChar) {
                cleaned += ":"
            }

            if !cleaned.isEmpty {
                collected.append(cleaned)
                if collected.count >= 4 {
                    break
                }
            }
        }

        if !collected.isEmpty {
            return collected.joined(separator: " ")
        }
        if !fallbackCodeLines.isEmpty {
            return fallbackCodeLines.joined(separator: " ")
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Selects the highest-priority edit job to surface in the top status banner:
    /// actively running first, then next queued job, then non-dismissed recent terminal job.
    public static func preferredBannerJob(
        from jobs: [AgentEditJob],
        currentBanner: AgentEditJob?,
        dismissedID: String?
    ) -> AgentEditJob? {
        if let active = jobs.first(where: \.isActivelyRunning) {
            return active
        }
        if let nextQueued = orderedQueuedEdits(from: jobs).first {
            return nextQueued
        }
        if let currentBanner,
           currentBanner.id != dismissedID,
           let refreshed = jobs.first(where: { $0.id == currentBanner.id }) {
            return refreshed
        }
        if let latest = jobs.first, latest.id != dismissedID {
            return latest
        }
        return nil
    }

    /// Destination slot when reordering a queued item up or down.
    public enum ReorderTarget: Equatable, Sendable {
        case beforeIndex(Int)
        case end
    }

    /// Computes the destination slot for moving item at `index` up (`delta = -1`) or down (`delta = +1`)
    /// within a list of `count` queued items. Returns `nil` when the requested move is out of bounds.
    public static func reorderTarget(movingIndex index: Int, delta: Int, count: Int) -> ReorderTarget? {
        guard count > 1, index >= 0, index < count else { return nil }
        if delta < 0 {
            guard index > 0 else { return nil }
            return .beforeIndex(index - 1)
        }
        if delta > 0 {
            guard index + 1 < count else { return nil }
            if index + 2 < count {
                return .beforeIndex(index + 2)
            }
            return .end
        }
        return nil
    }
}

// MARK: - Line Anchor & Speech Recognition Vocabulary Extraction

public struct ContextSnippetLine: Equatable, Identifiable, Sendable {
    public let id: String
    public let lineNo: Int
    public let kind: String // add, del, context
    public let text: String
    public let isTarget: Bool

    public init(id: String, lineNo: Int, kind: String, text: String, isTarget: Bool) {
        self.id = id
        self.lineNo = lineNo
        self.kind = kind
        self.text = text
        self.isTarget = isTarget
    }
}

/// Complete line target passed into the iPad comment & agent edit composer.
public struct LineCommentAnchor: Equatable, Sendable {
    public let commitSha: String
    public let commitShortSha: String
    public let commitSubject: String
    public let filePath: String
    public let line: Int
    public let oldLine: Int?
    public let newLine: Int?
    public let side: String // new, old, context
    public let lineText: String
    public let tokenText: String?
    public let contextLines: [ContextSnippetLine]
    public let contextualIdentifiers: [String]

    public init(
        commitSha: String,
        commitShortSha: String,
        commitSubject: String,
        filePath: String,
        line: Int,
        oldLine: Int?,
        newLine: Int?,
        side: String,
        lineText: String,
        tokenText: String?,
        contextLines: [ContextSnippetLine],
        contextualIdentifiers: [String]
    ) {
        self.commitSha = commitSha
        self.commitShortSha = commitShortSha
        self.commitSubject = commitSubject
        self.filePath = filePath
        self.line = line
        self.oldLine = oldLine
        self.newLine = newLine
        self.side = side
        self.lineText = lineText
        self.tokenText = tokenText
        self.contextLines = contextLines
        self.contextualIdentifiers = contextualIdentifiers
    }

    public var isCommitMessage: Bool {
        side == LineComment.commitMessageSide
    }

    public var isCommitLevel: Bool {
        side == AgentQuestion.commitSide || (filePath.isEmpty && !isCommitMessage)
    }

    public var displayLocation: String {
        if isCommitMessage {
            return line <= 1 ? "Commit Subject" : "Commit Message · Line \(line)"
        }
        if isCommitLevel {
            return "Whole Commit · \(commitShortSha)"
        }
        return "\(filePath):\(line)"
    }

    /// Resolves a whole-commit `LineCommentAnchor` for asking read-only AI questions about an entire commit.
    public static func forCommit(
        _ commit: Commit,
        in map: DisplayMap? = nil
    ) -> LineCommentAnchor {
        var snippet: [ContextSnippetLine] = []
        let msgLines = commit.commitMessageLines
        for (idx, text) in msgLines.prefix(4).enumerated() {
            snippet.append(ContextSnippetLine(
                id: "commit-msg:\(idx + 1)",
                lineNo: idx + 1,
                kind: "context",
                text: text,
                isTarget: idx == 0
            ))
        }
        let identifiers = collectCommitMessageIdentifiers(commit: commit, in: map)
        return LineCommentAnchor(
            commitSha: commit.sha,
            commitShortSha: commit.shortSha,
            commitSubject: commit.subject,
            filePath: "",
            line: 0,
            oldLine: nil,
            newLine: nil,
            side: AgentQuestion.commitSide,
            lineText: commit.subject,
            tokenText: nil,
            contextLines: snippet,
            contextualIdentifiers: identifiers
        )
    }

    /// Resolves a `LineCommentAnchor` anchored to a specific 1-based line in `commit`'s commit message.
    public static func fromCommitMessage(
        commit: Commit,
        line targetLine: Int = 1,
        in map: DisplayMap? = nil
    ) -> LineCommentAnchor {
        let allLines = commit.commitMessageLines
        let clampedLine = max(1, min(allLines.count, targetLine))
        let lo = max(1, clampedLine - 2)
        let hi = min(allLines.count, clampedLine + 2)
        var snippet: [ContextSnippetLine] = []
        for ln in lo...hi {
            snippet.append(ContextSnippetLine(
                id: "msg:\(ln)",
                lineNo: ln,
                kind: "context",
                text: allLines[ln - 1],
                isTarget: ln == clampedLine
            ))
        }
        let identifiers = collectCommitMessageIdentifiers(commit: commit, in: map)
        return LineCommentAnchor(
            commitSha: commit.sha,
            commitShortSha: commit.shortSha,
            commitSubject: commit.subject,
            filePath: LineComment.commitMessageFilePath,
            line: clampedLine,
            oldLine: nil,
            newLine: clampedLine,
            side: LineComment.commitMessageSide,
            lineText: allLines[clampedLine - 1],
            tokenText: nil,
            contextLines: snippet,
            contextualIdentifiers: identifiers
        )
    }

    /// Resolves a `LineCommentAnchor` from a selected display row in a commit diff (code line or commit message line).
    public static func fromDiffRow(
        rowIndex: Int,
        tokenText: String? = nil,
        in map: DisplayMap,
        commit: Commit
    ) -> LineCommentAnchor? {
        guard rowIndex >= 0 && rowIndex < map.rows.count else { return nil }
        let row = map.rows[rowIndex]
        if let msgLine = row.commitMessageLine {
            return fromCommitMessage(commit: commit, line: msgLine, in: map)
        }
        guard case let .code(fi, hi, li, diffKind) = row.kind,
              fi >= 0 && fi < commit.files.count,
              hi >= 0 && hi < commit.files[fi].hunks.count,
              li >= 0 && li < commit.files[fi].hunks[hi].lines.count else {
            return nil
        }

        let file = commit.files[fi]
        let hunk = file.hunks[hi]
        let diffLine = hunk.lines[li]
        let lineNo = diffLine.newNo ?? diffLine.oldNo ?? row.newNo ?? row.oldNo ?? 0
        guard lineNo >= 1 else { return nil }

        let side: String
        switch diffKind {
        case "del": side = "old"
        case "add": side = "new"
        default: side = (diffLine.newNo != nil) ? "context" : "old"
        }

        let lo = max(0, li - 2)
        let hiIdx = min(hunk.lines.count - 1, li + 2)
        var snippet: [ContextSnippetLine] = []
        for idx in lo...hiIdx {
            let item = hunk.lines[idx]
            let no = item.newNo ?? item.oldNo ?? 0
            snippet.append(ContextSnippetLine(
                id: "\(fi):\(hi):\(idx)",
                lineNo: no,
                kind: item.kind,
                text: item.text,
                isTarget: idx == li
            ))
        }

        let identifiers = collectContextualIdentifiers(
            aroundRowIndex: rowIndex,
            in: map,
            filePath: file.path,
            tokenText: tokenText
        )

        return LineCommentAnchor(
            commitSha: commit.sha,
            commitShortSha: commit.shortSha,
            commitSubject: commit.subject,
            filePath: file.path,
            line: lineNo,
            oldLine: diffLine.oldNo,
            newLine: diffLine.newNo,
            side: side,
            lineText: diffLine.text,
            tokenText: tokenText,
            contextLines: snippet,
            contextualIdentifiers: identifiers
        )
    }

    /// Resolves a `LineCommentAnchor` from a selected display row in whole-file dive mode.
    public static func fromWholeFileRow(
        rowIndex: Int,
        tokenText: String? = nil,
        in map: DisplayMap,
        file: FileContent,
        commitSubject: String
    ) -> LineCommentAnchor? {
        guard rowIndex >= 0 && rowIndex < map.rows.count else { return nil }
        let row = map.rows[rowIndex]
        guard case let .code(_, _, li, _) = row.kind,
              li >= 0 && li < file.lines.count else {
            return nil
        }

        let line = file.lines[li]
        let lineNo = line.newNo ?? line.oldNo ?? (li + 1)
        guard lineNo >= 1 else { return nil }

        let lo = max(0, li - 2)
        let hiIdx = min(file.lines.count - 1, li + 2)
        var snippet: [ContextSnippetLine] = []
        for idx in lo...hiIdx {
            let item = file.lines[idx]
            let no = item.newNo ?? item.oldNo ?? (idx + 1)
            snippet.append(ContextSnippetLine(
                id: "file:\(idx)",
                lineNo: no,
                kind: "context",
                text: item.text,
                isTarget: idx == li
            ))
        }

        let identifiers = collectContextualIdentifiers(
            aroundRowIndex: rowIndex,
            in: map,
            filePath: file.path,
            tokenText: tokenText
        )

        return LineCommentAnchor(
            commitSha: file.sha,
            commitShortSha: String(file.sha.prefix(10)),
            commitSubject: commitSubject,
            filePath: file.path,
            line: lineNo,
            oldLine: nil,
            newLine: line.newNo ?? lineNo,
            side: "new",
            lineText: line.text,
            tokenText: tokenText,
            contextLines: snippet,
            contextualIdentifiers: identifiers
        )
    }

    private static func collectCommitMessageIdentifiers(
        commit: Commit,
        in map: DisplayMap?
    ) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        func add(_ s: String) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 64, !seen.contains(trimmed) else { return }
            seen.insert(trimmed)
            out.append(trimmed)
        }

        // Extract code-like identifiers from commit subject & body (camelCase, snake_case, dotted symbols, etc.).
        let fullText = commit.fullCommitMessage
        var current = ""
        func flushWord() {
            guard !current.isEmpty else { return }
            let word = current.trimmingCharacters(in: CharacterSet(charactersIn: "._"))
            current = ""
            guard word.count >= 2 else { return }
            let hasUpperAfterFirst = word.dropFirst().contains(where: { $0.isUppercase })
            let hasSep = word.contains("_") || word.contains(".")
            let hasDigit = word.contains(where: { $0.isNumber })
            if hasUpperAfterFirst || hasSep || hasDigit {
                add(word)
                if word.contains(".") {
                    for part in word.split(separator: ".") {
                        add(String(part))
                    }
                }
            }
        }
        for ch in fullText {
            if ch.isLetter || ch.isNumber || ch == "_" || ch == "." {
                current.append(ch)
            } else {
                flushWord()
            }
        }
        flushWord()

        for file in commit.files {
            let url = URL(fileURLWithPath: file.path)
            add(url.lastPathComponent)
            add(url.deletingPathExtension().lastPathComponent)
            if out.count >= 80 { return out }
        }

        if let map {
            for row in map.rows {
                for tok in row.tokens {
                    if tok.answerable || tok.spanKind == "type" || tok.spanKind == "func" || tok.spanKind == "ident" {
                        add(tok.text)
                        if out.count >= 80 { return out }
                    }
                }
            }
        }
        return out
    }

    private static func collectContextualIdentifiers(
        aroundRowIndex rowIndex: Int,
        in map: DisplayMap,
        filePath: String,
        tokenText: String?
    ) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        func add(_ s: String) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 64, !seen.contains(trimmed) else { return }
            seen.insert(trimmed)
            out.append(trimmed)
        }

        if let tokenText {
            add(tokenText)
        }
        // Add file basename components so spoken file references transcribe accurately.
        let fileURL = URL(fileURLWithPath: filePath)
        add(fileURL.lastPathComponent)
        add(fileURL.deletingPathExtension().lastPathComponent)

        let lo = max(0, rowIndex - 25)
        let hi = min(map.rows.count - 1, rowIndex + 25)
        if lo <= hi {
            for r in lo...hi {
                for tok in map.rows[r].tokens {
                    if tok.answerable || tok.spanKind == "type" || tok.spanKind == "func" || tok.spanKind == "ident" {
                        add(tok.text)
                        if out.count >= 80 {
                            return out
                        }
                    }
                }
            }
        }
        return out
    }
}

private func positiveLine(_ line: Int?) -> Int? {
    guard let line, line > 0 else { return nil }
    return line
}

private enum CodeLineSideTarget: Equatable {
    case old(Int)
    case new(Int)

    init?(side: String, line: Int, oldLine: Int?, newLine: Int?) {
        let normalizedSide = side.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let validOld = positiveLine(oldLine)
        let validNew = positiveLine(newLine)
        let validLine = positiveLine(line)

        let isOldSide: Bool
        switch normalizedSide {
        case "old", "del", "delete":
            isOldSide = true
        case "new", "add", "context":
            isOldSide = false
        default:
            isOldSide = (validNew == nil && validOld != nil)
        }

        if isOldSide {
            guard let target = validOld ?? validLine else { return nil }
            self = .old(target)
        } else {
            guard let target = validNew ?? validLine else { return nil }
            self = .new(target)
        }
    }
}

private struct FileLineMarkerTargets {
    var oldLines: Set<Int> = []
    var newLines: Set<Int> = []

    mutating func insert(_ target: CodeLineSideTarget) {
        switch target {
        case let .old(line):
            oldLines.insert(line)
        case let .new(line):
            newLines.insert(line)
        }
    }
}

public extension DisplayMap {
    /// Returns the set of display row indices that currently have active line comments,
    /// so `CodeCanvasView` can paint gutter markers in O(1) per row.
    func commentedRowIndices(
        for comments: [LineComment],
        in commit: Commit?,
        diveFilePath: String? = nil
    ) -> Set<Int> {
        let active = comments.filter { $0.isActive && !$0.isCommitLevel }
        guard !active.isEmpty else { return [] }

        var targetsByPath: [String: FileLineMarkerTargets] = [:]
        var commitMsgLines: Set<Int> = []
        for c in active {
            if c.isCommitMessage {
                if let msgLine = positiveLine(c.newLine) ?? positiveLine(c.line) {
                    commitMsgLines.insert(msgLine)
                }
                continue
            }
            guard let target = CodeLineSideTarget(side: c.side, line: c.line, oldLine: c.oldLine, newLine: c.newLine) else {
                continue
            }
            var targets = targetsByPath[c.filePath] ?? FileLineMarkerTargets()
            targets.insert(target)
            targetsByPath[c.filePath] = targets
        }

        return matchingRowIndices(
            targetsByPath: targetsByPath,
            commitMsgLines: commitMsgLines,
            in: commit,
            diveFilePath: diveFilePath
        )
    }

    /// Returns the set of display row indices that have anchored read-only Q&A threads,
    /// so `CodeCanvasView` can render subtle question gutter indicators.
    func questionedRowIndices(
        for questions: [AgentQuestion],
        in commit: Commit?,
        diveFilePath: String? = nil
    ) -> Set<Int> {
        let anchored = questions.filter { !$0.isCommitLevel }
        guard !anchored.isEmpty else { return [] }

        var targetsByPath: [String: FileLineMarkerTargets] = [:]
        var commitMsgLines: Set<Int> = []
        for q in anchored {
            if q.isCommitMessage {
                if let msgLine = positiveLine(q.newLine) ?? positiveLine(q.line) {
                    commitMsgLines.insert(msgLine)
                }
                continue
            }
            guard let target = CodeLineSideTarget(side: q.side, line: q.line, oldLine: q.oldLine, newLine: q.newLine) else {
                continue
            }
            var targets = targetsByPath[q.filePath] ?? FileLineMarkerTargets()
            targets.insert(target)
            targetsByPath[q.filePath] = targets
        }

        return matchingRowIndices(
            targetsByPath: targetsByPath,
            commitMsgLines: commitMsgLines,
            in: commit,
            diveFilePath: diveFilePath
        )
    }

    private func matchingRowIndices(
        targetsByPath: [String: FileLineMarkerTargets],
        commitMsgLines: Set<Int>,
        in commit: Commit?,
        diveFilePath: String?
    ) -> Set<Int> {
        guard !targetsByPath.isEmpty || !commitMsgLines.isEmpty else { return [] }
        var matched: Set<Int> = []
        for row in rows {
            guard !row.isWrappedContinuation else { continue }
            if diveFilePath == nil, let msgLine = row.commitMessageLine {
                if commitMsgLines.contains(msgLine) {
                    matched.insert(row.index)
                }
                continue
            }
            guard case let .code(fi, _, _, diffKind) = row.kind else { continue }
            let path: String?
            if let diveFilePath {
                path = diveFilePath
            } else if let commit, fi >= 0 && fi < commit.files.count {
                path = commit.files[fi].path
            } else {
                path = nil
            }
            guard let path, let targets = targetsByPath[path] else { continue }

            if diveFilePath != nil {
                // Whole-file dive shows the post-commit ("new") file; deleted ("old") lines do not exist here.
                if let lineNo = positiveLine(row.newNo) ?? positiveLine(row.oldNo), targets.newLines.contains(lineNo) {
                    matched.insert(row.index)
                }
            } else if diffKind == "del" {
                if let oldNo = positiveLine(row.oldNo), targets.oldLines.contains(oldNo) {
                    matched.insert(row.index)
                }
            } else if let newNo = positiveLine(row.newNo) {
                if targets.newLines.contains(newNo) {
                    matched.insert(row.index)
                }
            } else if let oldNo = positiveLine(row.oldNo) {
                if targets.oldLines.contains(oldNo) {
                    matched.insert(row.index)
                }
            }
        }
        return matched
    }
}

/// Pure helpers for composing and wrapping Git commit messages cleanly.
public enum CommitMessageFormatter {
    /// Combines a single-line subject and optional body into a clean Git commit message string.
    public static func combine(subject: String, body: String) -> String {
        let cleanSubject = subject
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBody = body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .newlines)
        if normalizedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cleanSubject
        }
        return "\(cleanSubject)\n\n\(normalizedBody)"
    }

    /// Word-wraps prose paragraphs in a commit body to `width` columns while preserving
    /// blank lines, indented blocks, bullet/numbered list items, and trailer lines.
    public static func wrapBody(_ body: String, width: Int = 72) -> String {
        let maxW = max(20, width)
        let lines = body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var out: [String] = []
        var para: [String] = []

        func flushParagraph() {
            guard !para.isEmpty else { return }
            let joined = para.joined(separator: " ")
            let words = joined.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            para.removeAll(keepingCapacity: true)
            guard !words.isEmpty else { return }
            var current = words[0]
            for w in words.dropFirst() {
                if current.count + 1 + w.count <= maxW {
                    current += " " + w
                } else {
                    out.append(current)
                    current = w
                }
            }
            out.append(current)
        }

        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                out.append("")
                continue
            }
            let isIndented = raw.hasPrefix(" ") || raw.hasPrefix("\t")
            let isBullet = trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("> ")
            let isTrailer = isCommitTrailerLine(trimmed)
            if isIndented || isBullet || isTrailer {
                flushParagraph()
                out.append(raw)
                continue
            }
            para.append(trimmed)
        }
        flushParagraph()
        return out.joined(separator: "\n")
    }

    private static func isCommitTrailerLine(_ trimmed: String) -> Bool {
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let key = trimmed[..<colon]
        guard !key.isEmpty, key.count <= 32 else { return false }
        guard key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return false }
        let afterColon = trimmed.index(after: colon)
        return afterColon < trimmed.endIndex && trimmed[afterColon] == " "
    }
}
