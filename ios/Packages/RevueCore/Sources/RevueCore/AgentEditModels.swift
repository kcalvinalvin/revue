import Foundation

// MARK: - Line Comments & Agent Commit Edit Wire Models

public struct AgentBackendInfo: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let binary: String
    public let available: Bool
    public let isDefault: Bool
    public let defaultModel: String?

    public init(
        id: String,
        name: String,
        binary: String,
        available: Bool,
        isDefault: Bool,
        defaultModel: String? = nil
    ) {
        self.id = id
        self.name = name
        self.binary = binary
        self.available = available
        self.isDefault = isDefault
        self.defaultModel = defaultModel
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
        status == "open" || status == "running" || status == "failed"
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
    public let oldHeadSha: String
    public let newCommitSha: String?
    public let newShortSha: String?
    public let newHeadSha: String?
    public let backupRef: String?
    public let rebasedCommits: Int
    public let commentIds: [String]
    public let comments: [LineComment]
    public let status: String // queued, running, succeeded, failed, cancelled, reverted
    public let stage: String?
    public let progress: [String]
    public let summary: String?
    public let diffStat: String?
    public let error: String?
    public let revertible: Bool
    public let createdAt: String
    public let updatedAt: String
    public let completedAt: String?

    public var isRunning: Bool {
        status == "queued" || status == "running"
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
        oldHeadSha: String,
        newCommitSha: String? = nil,
        newShortSha: String? = nil,
        newHeadSha: String? = nil,
        backupRef: String? = nil,
        rebasedCommits: Int = 0,
        commentIds: [String] = [],
        comments: [LineComment] = [],
        status: String,
        stage: String? = nil,
        progress: [String] = [],
        summary: String? = nil,
        diffStat: String? = nil,
        error: String? = nil,
        revertible: Bool = false,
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
        self.oldHeadSha = oldHeadSha
        self.newCommitSha = newCommitSha
        self.newShortSha = newShortSha
        self.newHeadSha = newHeadSha
        self.backupRef = backupRef
        self.rebasedCommits = rebasedCommits
        self.commentIds = commentIds
        self.comments = comments
        self.status = status
        self.stage = stage
        self.progress = progress
        self.summary = summary
        self.diffStat = diffStat
        self.error = error
        self.revertible = revertible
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
        self.oldHeadSha = try c.decodeIfPresent(String.self, forKey: .oldHeadSha) ?? ""
        self.newCommitSha = try c.decodeIfPresent(String.self, forKey: .newCommitSha)
        self.newShortSha = try c.decodeIfPresent(String.self, forKey: .newShortSha)
        self.newHeadSha = try c.decodeIfPresent(String.self, forKey: .newHeadSha)
        self.backupRef = try c.decodeIfPresent(String.self, forKey: .backupRef)
        self.rebasedCommits = try c.decodeIfPresent(Int.self, forKey: .rebasedCommits) ?? 0
        self.commentIds = try c.decodeIfPresent([String].self, forKey: .commentIds) ?? []
        self.comments = try c.decodeIfPresent([LineComment].self, forKey: .comments) ?? []
        self.status = try c.decode(String.self, forKey: .status)
        self.stage = try c.decodeIfPresent(String.self, forKey: .stage)
        self.progress = try c.decodeIfPresent([String].self, forKey: .progress) ?? []
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary)
        self.diffStat = try c.decodeIfPresent(String.self, forKey: .diffStat)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.revertible = try c.decodeIfPresent(Bool.self, forKey: .revertible) ?? false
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

    /// Resolves a `LineCommentAnchor` from a selected display row in a commit diff.
    public static func fromDiffRow(
        rowIndex: Int,
        tokenText: String? = nil,
        in map: DisplayMap,
        commit: Commit
    ) -> LineCommentAnchor? {
        guard rowIndex >= 0 && rowIndex < map.rows.count else { return nil }
        let row = map.rows[rowIndex]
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
            oldLine: line.oldNo,
            newLine: line.newNo ?? lineNo,
            side: "new",
            lineText: line.text,
            tokenText: tokenText,
            contextLines: snippet,
            contextualIdentifiers: identifiers
        )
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

public extension DisplayMap {
    /// Returns the set of display row indices that currently have active line comments,
    /// so `CodeCanvasView` can paint gutter markers in O(1) per row.
    func commentedRowIndices(
        for comments: [LineComment],
        in commit: Commit?,
        diveFilePath: String? = nil
    ) -> Set<Int> {
        let active = comments.filter(\.isActive)
        guard !active.isEmpty else { return [] }

        var targetsByPath: [String: Set<Int>] = [:]
        for c in active {
            var set = targetsByPath[c.filePath] ?? []
            set.insert(c.line)
            if let n = c.newLine, n > 0 { set.insert(n) }
            if let o = c.oldLine, o > 0 { set.insert(o) }
            targetsByPath[c.filePath] = set
        }

        var matched: Set<Int> = []
        for row in rows {
            guard !row.isWrappedContinuation else { continue }
            guard case let .code(fi, _, _, _) = row.kind else { continue }
            let path: String?
            if let diveFilePath {
                path = diveFilePath
            } else if let commit, fi >= 0 && fi < commit.files.count {
                path = commit.files[fi].path
            } else {
                path = nil
            }
            guard let path, let lineSet = targetsByPath[path] else { continue }
            if let newNo = row.newNo, lineSet.contains(newNo) {
                matched.insert(row.index)
            } else if let oldNo = row.oldNo, lineSet.contains(oldNo) {
                matched.insert(row.index)
            }
        }
        return matched
    }
}
