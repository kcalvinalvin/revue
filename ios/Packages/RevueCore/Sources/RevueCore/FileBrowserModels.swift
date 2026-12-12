import Foundation

// MARK: - Filesystem Browser Wire Models

public struct BrowseRoot: Codable, Equatable, Identifiable, Hashable, Sendable {
    public let name: String
    public let path: String

    public var id: String { path }

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

public struct GitProjectInfo: Codable, Equatable, Hashable, Sendable {
    public let repoPath: String
    public let repoName: String
    public let displayName: String
    public let branch: String
    public let headSha: String
    public let shortHead: String
    public let defaultBaseRef: String
    public let commitCount: Int
    public let dirtyCount: Int
    public let isWorktree: Bool
    public let unborn: Bool
    public let reviewId: String
    public let registered: Bool
    public let hasReadme: String

    public var canOpenReview: Bool {
        !unborn && !headSha.isEmpty
    }

    public init(
        repoPath: String,
        repoName: String,
        displayName: String = "",
        branch: String = "",
        headSha: String = "",
        shortHead: String = "",
        defaultBaseRef: String = "",
        commitCount: Int = 0,
        dirtyCount: Int = 0,
        isWorktree: Bool = false,
        unborn: Bool = false,
        reviewId: String = "",
        registered: Bool = false,
        hasReadme: String = ""
    ) {
        self.repoPath = repoPath
        self.repoName = repoName
        self.displayName = displayName.isEmpty ? repoName : displayName
        self.branch = branch
        self.headSha = headSha
        self.shortHead = shortHead
        self.defaultBaseRef = defaultBaseRef
        self.commitCount = commitCount
        self.dirtyCount = dirtyCount
        self.isWorktree = isWorktree
        self.unborn = unborn
        self.reviewId = reviewId
        self.registered = registered
        self.hasReadme = hasReadme
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.repoPath = try c.decode(String.self, forKey: .repoPath)
        self.repoName = try c.decodeIfPresent(String.self, forKey: .repoName) ?? ""
        let rawDisplay = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        self.displayName = rawDisplay.isEmpty ? self.repoName : rawDisplay
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch) ?? ""
        self.headSha = try c.decodeIfPresent(String.self, forKey: .headSha) ?? ""
        self.shortHead = try c.decodeIfPresent(String.self, forKey: .shortHead) ?? ""
        self.defaultBaseRef = try c.decodeIfPresent(String.self, forKey: .defaultBaseRef) ?? ""
        self.commitCount = try c.decodeIfPresent(Int.self, forKey: .commitCount) ?? 0
        self.dirtyCount = try c.decodeIfPresent(Int.self, forKey: .dirtyCount) ?? 0
        self.isWorktree = try c.decodeIfPresent(Bool.self, forKey: .isWorktree) ?? false
        self.unborn = try c.decodeIfPresent(Bool.self, forKey: .unborn) ?? false
        self.reviewId = try c.decodeIfPresent(String.self, forKey: .reviewId) ?? ""
        self.registered = try c.decodeIfPresent(Bool.self, forKey: .registered) ?? false
        self.hasReadme = try c.decodeIfPresent(String.self, forKey: .hasReadme) ?? ""
    }
}

public struct FSEntry: Codable, Equatable, Identifiable, Hashable, Sendable {
    public let name: String
    public let path: String
    public let relativePath: String
    public let kind: String // "dir" or "file"
    public let isSymlink: Bool
    public let sizeBytes: Int64
    public let modifiedAt: String
    public let hidden: Bool
    public let language: String
    public let isImage: Bool
    public let isMarkdown: Bool
    public let isGitRepo: Bool
    public let gitBranch: String
    public let gitWorktree: Bool
    public let reviewId: String
    public let registered: Bool

    public var id: String { path }
    public var isDirectory: Bool { kind == "dir" }
    public var isFile: Bool { kind == "file" }

    public var fileExtension: String {
        guard isFile else { return "" }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let ext = parts.last, !ext.isEmpty else { return "" }
        return String(ext).lowercased()
    }

    public init(
        name: String,
        path: String,
        relativePath: String = "",
        kind: String,
        isSymlink: Bool = false,
        sizeBytes: Int64 = 0,
        modifiedAt: String = "",
        hidden: Bool = false,
        language: String = "",
        isImage: Bool = false,
        isMarkdown: Bool = false,
        isGitRepo: Bool = false,
        gitBranch: String = "",
        gitWorktree: Bool = false,
        reviewId: String = "",
        registered: Bool = false
    ) {
        self.name = name
        self.path = path
        self.relativePath = relativePath
        self.kind = kind
        self.isSymlink = isSymlink
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.hidden = hidden
        self.language = language
        self.isImage = isImage
        self.isMarkdown = isMarkdown
        self.isGitRepo = isGitRepo
        self.gitBranch = gitBranch
        self.gitWorktree = gitWorktree
        self.reviewId = reviewId
        self.registered = registered
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.path = try c.decode(String.self, forKey: .path)
        self.relativePath = try c.decodeIfPresent(String.self, forKey: .relativePath) ?? ""
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "file"
        self.isSymlink = try c.decodeIfPresent(Bool.self, forKey: .isSymlink) ?? false
        self.sizeBytes = try c.decodeIfPresent(Int64.self, forKey: .sizeBytes) ?? 0
        self.modifiedAt = try c.decodeIfPresent(String.self, forKey: .modifiedAt) ?? ""
        self.hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""
        self.isImage = try c.decodeIfPresent(Bool.self, forKey: .isImage) ?? false
        self.isMarkdown = try c.decodeIfPresent(Bool.self, forKey: .isMarkdown) ?? false
        self.isGitRepo = try c.decodeIfPresent(Bool.self, forKey: .isGitRepo) ?? false
        self.gitBranch = try c.decodeIfPresent(String.self, forKey: .gitBranch) ?? ""
        self.gitWorktree = try c.decodeIfPresent(Bool.self, forKey: .gitWorktree) ?? false
        self.reviewId = try c.decodeIfPresent(String.self, forKey: .reviewId) ?? ""
        self.registered = try c.decodeIfPresent(Bool.self, forKey: .registered) ?? false
    }
}

public struct DirectoryListing: Codable, Equatable, Sendable {
    public let roots: [BrowseRoot]
    public let rootPath: String
    public let path: String
    public let parentPath: String?
    public let relativePath: String
    public let gitProject: GitProjectInfo?
    public let isGitProjectRoot: Bool
    public let entries: [FSEntry]
    public let totalEntries: Int
    public let truncated: Bool

    public init(
        roots: [BrowseRoot] = [],
        rootPath: String,
        path: String,
        parentPath: String? = nil,
        relativePath: String = "",
        gitProject: GitProjectInfo? = nil,
        isGitProjectRoot: Bool = false,
        entries: [FSEntry] = [],
        totalEntries: Int = 0,
        truncated: Bool = false
    ) {
        self.roots = roots
        self.rootPath = rootPath
        self.path = path
        self.parentPath = parentPath
        self.relativePath = relativePath
        self.gitProject = gitProject
        self.isGitProjectRoot = isGitProjectRoot
        self.entries = entries
        self.totalEntries = totalEntries
        self.truncated = truncated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.roots = try c.decodeIfPresent([BrowseRoot].self, forKey: .roots) ?? []
        self.rootPath = try c.decodeIfPresent(String.self, forKey: .rootPath) ?? ""
        self.path = try c.decode(String.self, forKey: .path)
        let rawParent = try c.decodeIfPresent(String.self, forKey: .parentPath)
        self.parentPath = (rawParent?.isEmpty == false) ? rawParent : nil
        self.relativePath = try c.decodeIfPresent(String.self, forKey: .relativePath) ?? ""
        self.gitProject = try c.decodeIfPresent(GitProjectInfo.self, forKey: .gitProject)
        self.isGitProjectRoot = try c.decodeIfPresent(Bool.self, forKey: .isGitProjectRoot) ?? false
        self.entries = try c.decodeIfPresent([FSEntry].self, forKey: .entries) ?? []
        self.totalEntries = try c.decodeIfPresent(Int.self, forKey: .totalEntries) ?? self.entries.count
        self.truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }
}

public struct FSFileContent: Codable, Equatable, Sendable {
    public let path: String
    public let name: String
    public let relativePath: String
    public let language: String
    public let mimeType: String
    public let sizeBytes: Int64
    public let modifiedAt: String
    public let isBinary: Bool
    public let isImage: Bool
    public let isMarkdown: Bool
    public let truncated: Bool
    public let totalLines: Int
    public let startLine: Int?
    public let endLine: Int?
    public let lines: [DiffLine]
    public let rawText: String?
    public let gitProject: GitProjectInfo?
    public let repoRelPath: String

    public var asFileContent: FileContent {
        let displayPath = relativePath.isEmpty ? name : relativePath
        let revLabel: String
        if let gp = gitProject, !gp.branch.isEmpty {
            revLabel = gp.branch
        } else {
            revLabel = "working"
        }
        return FileContent(
            path: displayPath,
            sha: revLabel,
            language: language,
            lines: lines,
            totalLines: totalLines,
            startLine: startLine,
            endLine: endLine
        )
    }

    public init(
        path: String,
        name: String,
        relativePath: String = "",
        language: String = "text",
        mimeType: String = "text/plain",
        sizeBytes: Int64 = 0,
        modifiedAt: String = "",
        isBinary: Bool = false,
        isImage: Bool = false,
        isMarkdown: Bool = false,
        truncated: Bool = false,
        totalLines: Int = 0,
        startLine: Int? = nil,
        endLine: Int? = nil,
        lines: [DiffLine] = [],
        rawText: String? = nil,
        gitProject: GitProjectInfo? = nil,
        repoRelPath: String = ""
    ) {
        self.path = path
        self.name = name
        self.relativePath = relativePath
        self.language = language
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.isBinary = isBinary
        self.isImage = isImage
        self.isMarkdown = isMarkdown
        self.truncated = truncated
        self.totalLines = totalLines
        self.startLine = startLine
        self.endLine = endLine
        self.lines = lines
        self.rawText = rawText
        self.gitProject = gitProject
        self.repoRelPath = repoRelPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.path = try c.decode(String.self, forKey: .path)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.relativePath = try c.decodeIfPresent(String.self, forKey: .relativePath) ?? ""
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? "text"
        self.mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType) ?? "text/plain"
        self.sizeBytes = try c.decodeIfPresent(Int64.self, forKey: .sizeBytes) ?? 0
        self.modifiedAt = try c.decodeIfPresent(String.self, forKey: .modifiedAt) ?? ""
        self.isBinary = try c.decodeIfPresent(Bool.self, forKey: .isBinary) ?? false
        self.isImage = try c.decodeIfPresent(Bool.self, forKey: .isImage) ?? false
        self.isMarkdown = try c.decodeIfPresent(Bool.self, forKey: .isMarkdown) ?? false
        self.truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        self.totalLines = try c.decodeIfPresent(Int.self, forKey: .totalLines) ?? 0
        self.startLine = try c.decodeIfPresent(Int.self, forKey: .startLine)
        self.endLine = try c.decodeIfPresent(Int.self, forKey: .endLine)
        self.lines = try c.decodeIfPresent([DiffLine].self, forKey: .lines) ?? []
        let raw = try c.decodeIfPresent(String.self, forKey: .rawText)
        self.rawText = (raw?.isEmpty == false) ? raw : nil
        self.gitProject = try c.decodeIfPresent(GitProjectInfo.self, forKey: .gitProject)
        self.repoRelPath = try c.decodeIfPresent(String.self, forKey: .repoRelPath) ?? ""
    }
}

public struct FSSearchResponse: Codable, Equatable, Sendable {
    public let rootPath: String
    public let query: String
    public let results: [FSEntry]
    public let truncated: Bool

    public init(rootPath: String, query: String, results: [FSEntry], truncated: Bool = false) {
        self.rootPath = rootPath
        self.query = query
        self.results = results
        self.truncated = truncated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.rootPath = try c.decodeIfPresent(String.self, forKey: .rootPath) ?? ""
        self.query = try c.decodeIfPresent(String.self, forKey: .query) ?? ""
        self.results = try c.decodeIfPresent([FSEntry].self, forKey: .results) ?? []
        self.truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }
}

// MARK: - Filter, Sort, Breadcrumb & Markdown Render Helpers

public enum FileBrowserFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case gitProjects
    case folders
    case files

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All"
        case .gitProjects: return "Git Repos"
        case .folders: return "Folders"
        case .files: return "Files"
        }
    }
}

public enum FileBrowserSort: String, CaseIterable, Identifiable, Sendable {
    case name
    case modified
    case size

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .name: return "Name"
        case .modified: return "Modified"
        case .size: return "Size"
        }
    }
}

public struct BreadcrumbSegment: Equatable, Identifiable, Hashable, Sendable {
    public let title: String
    public let path: String
    public let isRoot: Bool

    public var id: String { path }

    public init(title: String, path: String, isRoot: Bool) {
        self.title = title
        self.path = path
        self.isRoot = isRoot
    }
}

public enum MarkdownBlockKind: Equatable, Sendable {
    case heading(level: Int, text: String)
    case codeFence(language: String, code: String)
    case bulletItem(text: String)
    case numberedItem(prefix: String, text: String)
    case blockquote(text: String)
    case thematicBreak
    case paragraph(text: String)
}

public struct MarkdownBlock: Equatable, Identifiable, Sendable {
    public let id: Int
    public let kind: MarkdownBlockKind

    public init(id: Int, kind: MarkdownBlockKind) {
        self.id = id
        self.kind = kind
    }
}

public enum FileBrowserHelper {
    /// Builds clickable breadcrumb segments from `rootPath` down to `currentPath`.
    public static func breadcrumbs(
        rootPath: String,
        rootName: String,
        currentPath: String
    ) -> [BreadcrumbSegment] {
        let cleanRoot = normalizePath(rootPath)
        let cleanCurrent = normalizePath(currentPath)
        let displayRoot = rootName.isEmpty ? lastPathComponent(cleanRoot) : rootName
        guard !cleanRoot.isEmpty else {
            return cleanCurrent.isEmpty ? [] : [BreadcrumbSegment(title: lastPathComponent(cleanCurrent), path: cleanCurrent, isRoot: true)]
        }

        var result = [BreadcrumbSegment(title: displayRoot, path: cleanRoot, isRoot: true)]
        guard cleanCurrent != cleanRoot else { return result }

        let prefix = cleanRoot == "/" ? "/" : (cleanRoot + "/")
        guard cleanCurrent.hasPrefix(prefix) else {
            return result
        }
        let remainder = String(cleanCurrent.dropFirst(prefix.count))
        var running = cleanRoot
        for part in remainder.split(separator: "/") {
            let seg = String(part)
            running = (running == "/") ? ("/" + seg) : (running + "/" + seg)
            result.append(BreadcrumbSegment(title: seg, path: running, isRoot: false))
        }
        return result
    }

    /// Filters and sorts a directory's entries deterministically.
    public static func filteredAndSorted(
        entries: [FSEntry],
        filter: FileBrowserFilter,
        sort: FileBrowserSort,
        searchQuery: String
    ) -> [FSEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = entries.filter { entry in
            switch filter {
            case .all:
                break
            case .gitProjects:
                if !entry.isGitRepo { return false }
            case .folders:
                if !entry.isDirectory { return false }
            case .files:
                if !entry.isFile { return false }
            }

            if !q.isEmpty {
                let matchesName = entry.name.lowercased().contains(q)
                let matchesRel = entry.relativePath.lowercased().contains(q)
                let matchesBranch = entry.gitBranch.lowercased().contains(q)
                let matchesLang = entry.language.lowercased().contains(q)
                if !matchesName && !matchesRel && !matchesBranch && !matchesLang {
                    return false
                }
            }
            return true
        }

        return filtered.sorted { lhs, rhs in
            switch sort {
            case .name:
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory
                }
                let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.path < rhs.path

            case .modified:
                if lhs.modifiedAt != rhs.modifiedAt {
                    return lhs.modifiedAt > rhs.modifiedAt
                }
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending

            case .size:
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory
                }
                if !lhs.isDirectory && lhs.sizeBytes != rhs.sizeBytes {
                    return lhs.sizeBytes > rhs.sizeBytes
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    /// Human-readable compact byte size string (`0 B`, `940 B`, `14.2 KB`, `2.4 MB`, `1.2 GB`).
    public static func formatByteSize(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 B" }
        if bytes < 1024 { return "\(bytes) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1024.0
        var unitIdx = 0
        while value >= 1024.0 && unitIdx + 1 < units.count {
            value /= 1024.0
            unitIdx += 1
        }
        if value >= 100 {
            return "\(Int(value.rounded())) \(units[unitIdx])"
        }
        let tenths = (value * 10.0).rounded() / 10.0
        if tenths == floor(tenths) {
            return "\(Int(tenths)) \(units[unitIdx])"
        }
        return String(format: "%.1f %@", tenths, units[unitIdx])
    }

    /// SF Symbol name tailored to an entry's kind and file extension.
    public static func symbolName(for entry: FSEntry) -> String {
        if entry.isGitRepo {
            return "arrow.triangle.branch"
        }
        if entry.isDirectory {
            return "folder.fill"
        }
        if entry.isImage {
            return "photo.fill"
        }
        if entry.isMarkdown {
            return "doc.richtext"
        }
        switch entry.fileExtension {
        case "go", "swift", "rs", "py", "c", "cc", "cpp", "cxx", "h", "hpp", "js", "jsx", "ts", "tsx", "lean", "zig", "java", "kt", "rb":
            return "chevron.left.forwardslash.chevron.right"
        case "json", "yaml", "yml", "toml", "xml", "plist", "nix", "ini", "conf":
            return "curlybraces"
        case "sh", "bash", "zsh", "fish":
            return "terminal"
        case "pdf":
            return "doc.fill"
        default:
            return "doc.text"
        }
    }

    /// Case-insensitive in-file search returning 1-based line numbers matching `query`.
    public static func matchingLineNumbers(in lines: [DiffLine], query: String) -> [Int] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        var matches: [Int] = []
        for (idx, line) in lines.enumerated() {
            if line.text.lowercased().contains(q) {
                matches.append(line.newNo ?? line.oldNo ?? (idx + 1))
            }
        }
        return matches
    }

    /// Lightweight block-level Markdown parser for readable native rendering on iPad.
    public static func markdownBlocks(from rawText: String) -> [MarkdownBlock] {
        let normalized = rawText.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var nextID = 0
        var i = 0

        func emit(_ kind: MarkdownBlockKind) {
            blocks.append(MarkdownBlock(id: nextID, kind: kind))
            nextID += 1
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block (``` or ~~~)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fenceChar = trimmed.first == "~" ? "~~~" : "```"
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                i += 1
                var codeLines: [String] = []
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fenceChar) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                emit(.codeFence(language: lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                emit(.thematicBreak)
                i += 1
                continue
            }

            // ATX heading (# ... ######)
            if let (level, headingText) = parseHeading(trimmed) {
                emit(.heading(level: level, text: headingText))
                i += 1
                continue
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qt.hasPrefix(">") else { break }
                    var content = String(qt.dropFirst())
                    if content.hasPrefix(" ") {
                        content.removeFirst()
                    }
                    quoteLines.append(content)
                    i += 1
                }
                emit(.blockquote(text: quoteLines.joined(separator: "\n")))
                continue
            }

            // Bullet list item
            if let bullet = parseBulletItem(trimmed) {
                emit(.bulletItem(text: bullet))
                i += 1
                continue
            }

            // Numbered list item
            if let (prefix, text) = parseNumberedItem(trimmed) {
                emit(.numberedItem(prefix: prefix, text: text))
                i += 1
                continue
            }

            // Paragraph: collect contiguous non-blank, non-special lines
            var paraLines: [String] = []
            while i < lines.count {
                let pt = lines[i].trimmingCharacters(in: .whitespaces)
                if pt.isEmpty
                    || pt.hasPrefix("```")
                    || pt.hasPrefix("~~~")
                    || pt.hasPrefix(">")
                    || isThematicBreak(pt)
                    || parseHeading(pt) != nil
                    || parseBulletItem(pt) != nil
                    || parseNumberedItem(pt) != nil {
                    break
                }
                paraLines.append(pt)
                i += 1
            }
            if !paraLines.isEmpty {
                emit(.paragraph(text: paraLines.joined(separator: " ")))
            }
        }

        return blocks
    }

    private static func normalizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed == "/" { return "/" }
        var s = trimmed
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    private static func lastPathComponent(_ path: String) -> String {
        let norm = normalizePath(path)
        if norm == "/" { return "/" }
        return norm.split(separator: "/").last.map(String.init) ?? norm
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3 else { return false }
        let first = compact.first
        return (first == "-" || first == "*" || first == "_") && compact.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (Int, String)? {
        var level = 0
        for ch in trimmed {
            if ch == "#" {
                level += 1
            } else {
                break
            }
        }
        guard level >= 1 && level <= 6 else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (level, text)
    }

    private static func parseBulletItem(_ trimmed: String) -> String? {
        for marker in ["- ", "* ", "+ "] {
            if trimmed.hasPrefix(marker) {
                return String(trimmed.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func parseNumberedItem(_ trimmed: String) -> (String, String)? {
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx].isNumber {
            idx = trimmed.index(after: idx)
        }
        guard idx > trimmed.startIndex, idx < trimmed.endIndex else { return nil }
        let delim = trimmed[idx]
        guard delim == "." || delim == ")" else { return nil }
        let afterDelim = trimmed.index(after: idx)
        guard afterDelim < trimmed.endIndex, trimmed[afterDelim] == " " else { return nil }
        let prefix = String(trimmed[..<afterDelim])
        let text = String(trimmed[trimmed.index(after: afterDelim)...]).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (prefix, text)
    }
}
