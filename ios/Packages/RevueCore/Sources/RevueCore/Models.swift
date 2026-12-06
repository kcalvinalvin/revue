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
}

public struct DiffHunk: Codable, Equatable, Sendable {
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let section: String?
    public let lines: [DiffLine]
}

public struct DiffLine: Codable, Equatable, Sendable {
    public let kind: String // context, add, del, no_newline
    public let oldNo: Int?
    public let newNo: Int?
    public let text: String
    public let spans: [SyntaxSpan]?
}

public struct SyntaxSpan: Codable, Equatable, Sendable {
    public let start: Int
    public let end: Int
    public let kind: String
    public let answerable: Bool?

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
    public let updatedAt: String
}

public struct ReviewListResponse: Codable, Equatable, Sendable {
    public let reviews: [ReviewSummary]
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
    public let branch: String
    public let headSha: String
    public let rewrites: Bool
    public let allowed: Bool
    public let ready: Bool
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

public struct FileContent: Codable, Equatable, Sendable {
    public let path: String
    public let sha: String
    public let language: String
    public let lines: [DiffLine]
}

public struct DefinitionTarget: Codable, Equatable, Sendable {
    public let path: String
    public let absolutePath: String?
    public let inRepo: Bool
    public let line: Int
    public let character: Int
    public let snippetStartLine: Int
    public let snippetLines: [String]?
}

public struct PeekResponse: Codable, Equatable, Sendable {
    public let found: Bool
    public let source: String
    public let language: String
    public let hover: String?
    public let definition: DefinitionTarget?
    public let latencyMs: Int64
}

public struct ReferenceSite: Codable, Equatable, Sendable {
    public let path: String
    public let inChange: Bool
    public let line: Int
    public let character: Int
    public let snippetStartLine: Int
    public let snippetLines: [String]?
}

public struct ReferencesResponse: Codable, Equatable, Sendable {
    public let source: String
    public let count: Int
    public let sites: [ReferenceSite]?
    public let latencyMs: Int64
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
        minFontSizePt: 12,
        maxFontSizePt: 20,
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
