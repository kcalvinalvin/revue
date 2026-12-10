import Foundation

// MARK: - Push & GitHub Pull Request Wire Models

public struct PushRemoteTarget: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let url: String
    public let host: String
    public let githubRepo: String?
    public let allowed: Bool
    public let isTrackedUpstream: Bool
    public let isForkMatch: Bool
    public let isDefault: Bool
    public let remoteBranch: String
    public let remoteHeadSha: String?
    public let remoteShortSha: String?
    public let branchExists: Bool
    public let pushKind: String // new_branch, up_to_date, fast_forward, force_with_lease
    public let ahead: Int
    public let behind: Int
    public let branchUrl: String?
    public let compareUrl: String?

    public var id: String { name }

    public var displayRepoLabel: String {
        if let gh = githubRepo, !gh.isEmpty {
            return gh
        }
        return url
    }

    public var requiresForceWithLease: Bool {
        pushKind == "force_with_lease"
    }

    public var isUpToDate: Bool {
        pushKind == "up_to_date"
    }

    public init(
        name: String,
        url: String,
        host: String,
        githubRepo: String? = nil,
        allowed: Bool,
        isTrackedUpstream: Bool = false,
        isForkMatch: Bool = false,
        isDefault: Bool = false,
        remoteBranch: String,
        remoteHeadSha: String? = nil,
        remoteShortSha: String? = nil,
        branchExists: Bool = false,
        pushKind: String = "new_branch",
        ahead: Int = 0,
        behind: Int = 0,
        branchUrl: String? = nil,
        compareUrl: String? = nil
    ) {
        self.name = name
        self.url = url
        self.host = host
        self.githubRepo = githubRepo
        self.allowed = allowed
        self.isTrackedUpstream = isTrackedUpstream
        self.isForkMatch = isForkMatch
        self.isDefault = isDefault
        self.remoteBranch = remoteBranch
        self.remoteHeadSha = remoteHeadSha
        self.remoteShortSha = remoteShortSha
        self.branchExists = branchExists
        self.pushKind = pushKind
        self.ahead = ahead
        self.behind = behind
        self.branchUrl = branchUrl
        self.compareUrl = compareUrl
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.url = try c.decode(String.self, forKey: .url)
        self.host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        self.githubRepo = try c.decodeIfPresent(String.self, forKey: .githubRepo)
        self.allowed = try c.decodeIfPresent(Bool.self, forKey: .allowed) ?? false
        self.isTrackedUpstream = try c.decodeIfPresent(Bool.self, forKey: .isTrackedUpstream) ?? false
        self.isForkMatch = try c.decodeIfPresent(Bool.self, forKey: .isForkMatch) ?? false
        self.isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        self.remoteBranch = try c.decodeIfPresent(String.self, forKey: .remoteBranch) ?? ""
        self.remoteHeadSha = try c.decodeIfPresent(String.self, forKey: .remoteHeadSha)
        self.remoteShortSha = try c.decodeIfPresent(String.self, forKey: .remoteShortSha)
        self.branchExists = try c.decodeIfPresent(Bool.self, forKey: .branchExists) ?? false
        self.pushKind = try c.decodeIfPresent(String.self, forKey: .pushKind) ?? "new_branch"
        self.ahead = try c.decodeIfPresent(Int.self, forKey: .ahead) ?? 0
        self.behind = try c.decodeIfPresent(Int.self, forKey: .behind) ?? 0
        self.branchUrl = try c.decodeIfPresent(String.self, forKey: .branchUrl)
        self.compareUrl = try c.decodeIfPresent(String.self, forKey: .compareUrl)
    }
}

public struct PullRequestInfo: Codable, Equatable, Sendable {
    public let number: Int
    public let title: String
    public let url: String
    public let state: String // OPEN, MERGED, CLOSED
    public let isDraft: Bool
    public let baseRepo: String
    public let baseBranch: String
    public let headRef: String

    public var isOpen: Bool {
        state.uppercased() == "OPEN"
    }

    public init(
        number: Int,
        title: String,
        url: String,
        state: String,
        isDraft: Bool = false,
        baseRepo: String = "",
        baseBranch: String = "",
        headRef: String = ""
    ) {
        self.number = number
        self.title = title
        self.url = url
        self.state = state
        self.isDraft = isDraft
        self.baseRepo = baseRepo
        self.baseBranch = baseBranch
        self.headRef = headRef
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.number = try c.decodeIfPresent(Int.self, forKey: .number) ?? 0
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        self.state = try c.decodeIfPresent(String.self, forKey: .state) ?? "OPEN"
        self.isDraft = try c.decodeIfPresent(Bool.self, forKey: .isDraft) ?? false
        self.baseRepo = try c.decodeIfPresent(String.self, forKey: .baseRepo) ?? ""
        self.baseBranch = try c.decodeIfPresent(String.self, forKey: .baseBranch) ?? ""
        self.headRef = try c.decodeIfPresent(String.self, forKey: .headRef) ?? ""
    }
}

public struct PushCommitSummary: Codable, Equatable, Identifiable, Sendable {
    public let sha: String
    public let shortSha: String
    public let subject: String
    public let decision: String

    public var id: String { sha }

    public init(sha: String, shortSha: String, subject: String, decision: String) {
        self.sha = sha
        self.shortSha = shortSha
        self.subject = subject
        self.decision = decision
    }
}

public struct PushStatus: Codable, Equatable, Sendable {
    public let reviewId: String
    public let repoName: String
    public let branch: String
    public let baseRef: String
    public let baseSha: String
    public let headSha: String
    public let shortHead: String
    public let registered: Bool
    public let isDetachedHead: Bool
    public let isDefaultBranch: Bool
    public let commitCount: Int
    public let approved: Int
    public let rejected: Int
    public let pending: Int
    public let allApproved: Bool
    public let worktreeDirty: Bool
    public let dirtyFiles: [String]
    public let activeAgentEdits: Int
    public let commits: [PushCommitSummary]
    public let githubUser: String?
    public let ghAvailable: Bool
    public let upstreamRepo: String?
    public let upstreamBaseBranch: String?
    public let defaultRemote: String
    public let defaultSetUpstream: Bool
    public let remotes: [PushRemoteTarget]
    public let pullRequest: PullRequestInfo?
    public let suggestedPrTitle: String?
    public let suggestedPrBody: String?
    public let lastPushedAt: String?
    public let lastPushedSha: String?
    public let lastPushedRemote: String?
    public let lastPushedBranch: String?
    public let lastPushedUrl: String?
    public let warnings: [String]

    public var isPushedUpToDate: Bool {
        guard let pushed = lastPushedSha, !pushed.isEmpty else { return false }
        return pushed == headSha
    }

    public init(
        reviewId: String,
        repoName: String,
        branch: String,
        baseRef: String,
        baseSha: String,
        headSha: String,
        shortHead: String,
        registered: Bool = false,
        isDetachedHead: Bool = false,
        isDefaultBranch: Bool = false,
        commitCount: Int = 0,
        approved: Int = 0,
        rejected: Int = 0,
        pending: Int = 0,
        allApproved: Bool = false,
        worktreeDirty: Bool = false,
        dirtyFiles: [String] = [],
        activeAgentEdits: Int = 0,
        commits: [PushCommitSummary] = [],
        githubUser: String? = nil,
        ghAvailable: Bool = false,
        upstreamRepo: String? = nil,
        upstreamBaseBranch: String? = nil,
        defaultRemote: String = "",
        defaultSetUpstream: Bool = true,
        remotes: [PushRemoteTarget] = [],
        pullRequest: PullRequestInfo? = nil,
        suggestedPrTitle: String? = nil,
        suggestedPrBody: String? = nil,
        lastPushedAt: String? = nil,
        lastPushedSha: String? = nil,
        lastPushedRemote: String? = nil,
        lastPushedBranch: String? = nil,
        lastPushedUrl: String? = nil,
        warnings: [String] = []
    ) {
        self.reviewId = reviewId
        self.repoName = repoName
        self.branch = branch
        self.baseRef = baseRef
        self.baseSha = baseSha
        self.headSha = headSha
        self.shortHead = shortHead
        self.registered = registered
        self.isDetachedHead = isDetachedHead
        self.isDefaultBranch = isDefaultBranch
        self.commitCount = commitCount
        self.approved = approved
        self.rejected = rejected
        self.pending = pending
        self.allApproved = allApproved
        self.worktreeDirty = worktreeDirty
        self.dirtyFiles = dirtyFiles
        self.activeAgentEdits = activeAgentEdits
        self.commits = commits
        self.githubUser = githubUser
        self.ghAvailable = ghAvailable
        self.upstreamRepo = upstreamRepo
        self.upstreamBaseBranch = upstreamBaseBranch
        self.defaultRemote = defaultRemote
        self.defaultSetUpstream = defaultSetUpstream
        self.remotes = remotes
        self.pullRequest = pullRequest
        self.suggestedPrTitle = suggestedPrTitle
        self.suggestedPrBody = suggestedPrBody
        self.lastPushedAt = lastPushedAt
        self.lastPushedSha = lastPushedSha
        self.lastPushedRemote = lastPushedRemote
        self.lastPushedBranch = lastPushedBranch
        self.lastPushedUrl = lastPushedUrl
        self.warnings = warnings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.reviewId = try c.decode(String.self, forKey: .reviewId)
        self.repoName = try c.decode(String.self, forKey: .repoName)
        self.branch = try c.decode(String.self, forKey: .branch)
        self.baseRef = try c.decodeIfPresent(String.self, forKey: .baseRef) ?? ""
        self.baseSha = try c.decodeIfPresent(String.self, forKey: .baseSha) ?? ""
        self.headSha = try c.decode(String.self, forKey: .headSha)
        self.shortHead = try c.decodeIfPresent(String.self, forKey: .shortHead) ?? String(headSha.prefix(10))
        self.registered = try c.decodeIfPresent(Bool.self, forKey: .registered) ?? false
        self.isDetachedHead = try c.decodeIfPresent(Bool.self, forKey: .isDetachedHead) ?? false
        self.isDefaultBranch = try c.decodeIfPresent(Bool.self, forKey: .isDefaultBranch) ?? false
        self.commitCount = try c.decodeIfPresent(Int.self, forKey: .commitCount) ?? 0
        self.approved = try c.decodeIfPresent(Int.self, forKey: .approved) ?? 0
        self.rejected = try c.decodeIfPresent(Int.self, forKey: .rejected) ?? 0
        self.pending = try c.decodeIfPresent(Int.self, forKey: .pending) ?? 0
        self.allApproved = try c.decodeIfPresent(Bool.self, forKey: .allApproved) ?? false
        self.worktreeDirty = try c.decodeIfPresent(Bool.self, forKey: .worktreeDirty) ?? false
        self.dirtyFiles = try c.decodeIfPresent([String].self, forKey: .dirtyFiles) ?? []
        self.activeAgentEdits = try c.decodeIfPresent(Int.self, forKey: .activeAgentEdits) ?? 0
        self.commits = try c.decodeIfPresent([PushCommitSummary].self, forKey: .commits) ?? []
        self.githubUser = try c.decodeIfPresent(String.self, forKey: .githubUser)
        self.ghAvailable = try c.decodeIfPresent(Bool.self, forKey: .ghAvailable) ?? false
        self.upstreamRepo = try c.decodeIfPresent(String.self, forKey: .upstreamRepo)
        self.upstreamBaseBranch = try c.decodeIfPresent(String.self, forKey: .upstreamBaseBranch)
        self.defaultRemote = try c.decodeIfPresent(String.self, forKey: .defaultRemote) ?? ""
        self.defaultSetUpstream = try c.decodeIfPresent(Bool.self, forKey: .defaultSetUpstream) ?? true
        self.remotes = try c.decodeIfPresent([PushRemoteTarget].self, forKey: .remotes) ?? []
        self.pullRequest = try c.decodeIfPresent(PullRequestInfo.self, forKey: .pullRequest)
        self.suggestedPrTitle = try c.decodeIfPresent(String.self, forKey: .suggestedPrTitle)
        self.suggestedPrBody = try c.decodeIfPresent(String.self, forKey: .suggestedPrBody)
        self.lastPushedAt = try c.decodeIfPresent(String.self, forKey: .lastPushedAt)
        self.lastPushedSha = try c.decodeIfPresent(String.self, forKey: .lastPushedSha)
        self.lastPushedRemote = try c.decodeIfPresent(String.self, forKey: .lastPushedRemote)
        self.lastPushedBranch = try c.decodeIfPresent(String.self, forKey: .lastPushedBranch)
        self.lastPushedUrl = try c.decodeIfPresent(String.self, forKey: .lastPushedUrl)
        self.warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }
}

public struct PushResult: Codable, Equatable, Sendable {
    public let status: String // pushed, up_to_date
    public let remote: String
    public let remoteUrl: String
    public let githubRepo: String?
    public let branch: String
    public let remoteBranch: String
    public let headSha: String
    public let shortHead: String
    public let previousRemoteSha: String?
    public let forceWithLease: Bool
    public let setUpstream: Bool
    public let output: String
    public let branchUrl: String?
    public let compareUrl: String?
    public let pullRequest: PullRequestInfo?
    public let pushedAt: String

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pushed"
        self.remote = try c.decodeIfPresent(String.self, forKey: .remote) ?? ""
        self.remoteUrl = try c.decodeIfPresent(String.self, forKey: .remoteUrl) ?? ""
        self.githubRepo = try c.decodeIfPresent(String.self, forKey: .githubRepo)
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch) ?? ""
        self.remoteBranch = try c.decodeIfPresent(String.self, forKey: .remoteBranch) ?? ""
        self.headSha = try c.decodeIfPresent(String.self, forKey: .headSha) ?? ""
        self.shortHead = try c.decodeIfPresent(String.self, forKey: .shortHead) ?? String(headSha.prefix(10))
        self.previousRemoteSha = try c.decodeIfPresent(String.self, forKey: .previousRemoteSha)
        self.forceWithLease = try c.decodeIfPresent(Bool.self, forKey: .forceWithLease) ?? false
        self.setUpstream = try c.decodeIfPresent(Bool.self, forKey: .setUpstream) ?? false
        self.output = try c.decodeIfPresent(String.self, forKey: .output) ?? ""
        self.branchUrl = try c.decodeIfPresent(String.self, forKey: .branchUrl)
        self.compareUrl = try c.decodeIfPresent(String.self, forKey: .compareUrl)
        self.pullRequest = try c.decodeIfPresent(PullRequestInfo.self, forKey: .pullRequest)
        self.pushedAt = try c.decodeIfPresent(String.self, forKey: .pushedAt) ?? ""
    }
}

// MARK: - Pure Push Presentation & Safety Helpers

public enum PushWorkflowHelper {
    /// Human-readable label for a remote's push kind.
    public static func pushKindLabel(_ remote: PushRemoteTarget) -> String {
        switch remote.pushKind {
        case "up_to_date":
            return "Up to Date"
        case "fast_forward":
            return remote.ahead > 0 ? "Fast-Forward (+\(remote.ahead))" : "Fast-Forward"
        case "force_with_lease":
            if remote.ahead > 0 && remote.behind > 0 {
                return "Force Push (+\(remote.ahead) / -\(remote.behind))"
            }
            return "Force Push (--force-with-lease)"
        default:
            return "New Remote Branch"
        }
    }

    /// Client-side branch name sanity check mirroring server validation.
    public static func validateRemoteBranchName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Remote branch name is required."
        }
        if trimmed == "HEAD" {
            return "Branch name cannot be HEAD."
        }
        if trimmed.hasPrefix("-") {
            return "Branch name cannot start with '-'."
        }
        if trimmed.contains("..") || trimmed.contains(":") || trimmed.contains("@{") || trimmed.hasPrefix("/") || trimmed.hasSuffix("/") || trimmed.hasSuffix(".lock") {
            return "Branch name contains invalid git ref characters."
        }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return "Branch name cannot contain whitespace."
        }
        return nil
    }

    /// Returns whether a push action can be initiated given current status, selected remote, branch, and overrides.
    public static func blockingReason(
        status: PushStatus,
        selectedRemote: PushRemoteTarget?,
        remoteBranch: String,
        allowRejected: Bool
    ) -> String? {
        if status.activeAgentEdits > 0 {
            return "An agent edit or work session is currently running on this checkout. Wait for it to finish before pushing."
        }
        guard let remote = selectedRemote else {
            return "No git remote is configured for this repository."
        }
        if !remote.allowed {
            return "Remote host '\(remote.host)' is not allowed by the push allowlist."
        }
        if let branchErr = validateRemoteBranchName(remoteBranch) {
            return branchErr
        }
        if status.rejected > 0 && !allowRejected {
            return "\(status.rejected) commit\(status.rejected == 1 ? "" : "s") marked Rejected. Enable override or fix first."
        }
        return nil
    }

    /// Returns true if a remote branch name is a common protected default branch.
    public static func isDefaultBranch(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "main" || lower == "master"
    }
}
