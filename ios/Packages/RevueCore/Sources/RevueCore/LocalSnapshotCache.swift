import Foundation

/// Versioned, server-scoped disk cache envelope for instant cold-start hydration
/// followed by background live refresh (stale-while-revalidate).
public struct CachedSnapshot<Payload: Codable & Sendable>: Codable, Sendable {
    public static var currentSchemaVersion: Int { 1 }

    public let schemaVersion: Int
    public let serverURL: String
    public let cacheKey: String
    public let savedAtEpochSec: Double
    public let payload: Payload

    public init(
        schemaVersion: Int = CachedSnapshot<Payload>.currentSchemaVersion,
        serverURL: String,
        cacheKey: String,
        savedAtEpochSec: Double,
        payload: Payload
    ) {
        self.schemaVersion = schemaVersion
        self.serverURL = serverURL
        self.cacheKey = cacheKey
        self.savedAtEpochSec = savedAtEpochSec
        self.payload = payload
    }
}

extension CachedSnapshot: Equatable where Payload: Equatable {}

/// Thread-safe, disk- and memory-backed local cache for Revue's list views
/// (Reviews, Files directories, Work Queue sessions, discovered repos, repo refs,
/// and agent backends), strictly isolated per normalized `revued` server URL.
///
/// Designed for zero-frame cold-start display: views hydrate synchronously from
/// local storage on launch or navigation, then refresh asynchronously from `revued`
/// and atomically update the cached snapshot.
public final class LocalSnapshotCache: @unchecked Sendable {
    public static let shared = LocalSnapshotCache()
    public static let defaultMaxCachedDirectories = 64
    public static let defaultMaxCachedRepoRefs = 32
    public static let defaultMaxSnapshotAgeSec: Double = 30 * 24 * 60 * 60

    private let baseDirectory: URL
    private let maxCachedDirectories: Int
    private let maxCachedRepoRefs: Int
    private let maxSnapshotAgeSec: Double
    private let lock = NSLock()
    private var memoryEntries: [String: any Sendable] = [:]

    public init(
        baseDirectory: URL? = nil,
        maxCachedDirectories: Int = LocalSnapshotCache.defaultMaxCachedDirectories,
        maxCachedRepoRefs: Int = LocalSnapshotCache.defaultMaxCachedRepoRefs,
        maxSnapshotAgeSec: Double = LocalSnapshotCache.defaultMaxSnapshotAgeSec
    ) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.baseDirectory = root.appendingPathComponent("RevueLocalCache/v1", isDirectory: true)
        }
        self.maxCachedDirectories = max(1, maxCachedDirectories)
        self.maxCachedRepoRefs = max(1, maxCachedRepoRefs)
        self.maxSnapshotAgeSec = max(60, maxSnapshotAgeSec)
    }

    // MARK: - Deterministic Keys

    /// Deterministic 128-bit hex digest (dual salted FNV-1a) stable across app launches and platforms.
    public static func stableHashHex(_ input: String) -> String {
        let bytes = Array(input.utf8)
        var h1: UInt64 = 14_695_981_039_346_656_037
        for b in bytes {
            h1 ^= UInt64(b)
            h1 = h1 &* 1_099_511_628_211
        }

        var h2: UInt64 = 14_695_981_039_346_656_037 ^ 0x9E37_79B9_7F4A_7C15
        for b in bytes.reversed() {
            h2 ^= UInt64(b)
            h2 = h2 &* 1_099_511_628_211
        }
        h2 ^= UInt64(bytes.count)
        h2 = h2 &* 1_099_511_628_211

        return hexString(h1) + hexString(h2)
    }

    public static func normalizeDirectoryPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed == "/" { return "/" }
        var normalized = trimmed
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    public static func directoryCacheKey(path: String, showHidden: Bool) -> String {
        "\(normalizeDirectoryPath(path))\u{0}\(showHidden ? "1" : "0")"
    }

    // MARK: - Reviews

    public func loadReviewsSnapshot(
        for serverURL: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) -> CachedSnapshot<[ReviewSummary]>? {
        loadSnapshot(
            [ReviewSummary].self,
            serverURL: serverURL,
            relativeSubpath: "reviews.json",
            cacheKey: "reviews",
            nowEpochSec: nowEpochSec
        )
    }

    public func loadReviews(
        for serverURL: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) -> [ReviewSummary]? {
        loadReviewsSnapshot(for: serverURL, nowEpochSec: nowEpochSec)?.payload
    }

    public func saveReviews(
        _ reviews: [ReviewSummary],
        for serverURL: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) {
        saveSnapshot(
            reviews,
            serverURL: serverURL,
            relativeSubpath: "reviews.json",
            cacheKey: "reviews",
            nowEpochSec: nowEpochSec
        )
    }

    // MARK: - Discovered Repositories

    public func loadRepos(
        for serverURL: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) -> [RepoInfo]? {
        loadSnapshot(
            [RepoInfo].self,
            serverURL: serverURL,
            relativeSubpath: "repos.json",
            cacheKey: "repos",
            nowEpochSec: nowEpochSec
        )?.payload
    }

    public func saveRepos(
        _ repos: [RepoInfo],
        for serverURL: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) {
        saveSnapshot(
            repos,
            serverURL: serverURL,
            relativeSubpath: "repos.json",
            cacheKey: "repos",
            nowEpochSec: nowEpochSec
        )
    }

    // MARK: - Work Queue Sessions

    public func loadWorkSessions(
        for serverURL: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) -> WorkSessionsResponse? {
        loadSnapshot(
            WorkSessionsResponse.self,
            serverURL: serverURL,
            relativeSubpath: "sessions.json",
            cacheKey: "sessions",
            nowEpochSec: nowEpochSec
        )?.payload
    }

    public func saveWorkSessions(
        _ response: WorkSessionsResponse,
        for serverURL: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) {
        saveSnapshot(
            response,
            serverURL: serverURL,
            relativeSubpath: "sessions.json",
            cacheKey: "sessions",
            nowEpochSec: nowEpochSec
        )
    }

    // MARK: - Agent Backends

    public func loadAgentBackends(
        for serverURL: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) -> AgentBackendsResponse? {
        loadSnapshot(
            AgentBackendsResponse.self,
            serverURL: serverURL,
            relativeSubpath: "backends.json",
            cacheKey: "backends",
            nowEpochSec: nowEpochSec
        )?.payload
    }

    public func saveAgentBackends(
        _ response: AgentBackendsResponse,
        for serverURL: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) {
        saveSnapshot(
            response,
            serverURL: serverURL,
            relativeSubpath: "backends.json",
            cacheKey: "backends",
            nowEpochSec: nowEpochSec
        )
    }

    // MARK: - Filesystem Directory Listings

    public func loadDirectoryListing(
        for serverURL: String,
        path: String,
        showHidden: Bool,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) -> DirectoryListing? {
        let key = Self.directoryCacheKey(path: path, showHidden: showHidden)
        let subpath = "fs_dirs/\(Self.stableHashHex(key)).json"
        return loadSnapshot(
            DirectoryListing.self,
            serverURL: serverURL,
            relativeSubpath: subpath,
            cacheKey: key,
            nowEpochSec: nowEpochSec
        )?.payload
    }

    public func saveDirectoryListing(
        _ listing: DirectoryListing,
        for serverURL: String,
        requestedPath: String? = nil,
        showHidden: Bool,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) {
        let canonicalPath = Self.normalizeDirectoryPath(listing.path)
        let canonicalKey = Self.directoryCacheKey(path: canonicalPath, showHidden: showHidden)
        let canonicalSubpath = "fs_dirs/\(Self.stableHashHex(canonicalKey)).json"
        saveSnapshot(
            listing,
            serverURL: serverURL,
            relativeSubpath: canonicalSubpath,
            cacheKey: canonicalKey,
            nowEpochSec: nowEpochSec,
            pruneDirectorySubpath: "fs_dirs",
            maxFilesInDirectory: maxCachedDirectories
        )

        if let requestedPath {
            let normRequested = Self.normalizeDirectoryPath(requestedPath)
            if normRequested != canonicalPath {
                let aliasKey = Self.directoryCacheKey(path: normRequested, showHidden: showHidden)
                let aliasSubpath = "fs_dirs/\(Self.stableHashHex(aliasKey)).json"
                saveSnapshot(
                    listing,
                    serverURL: serverURL,
                    relativeSubpath: aliasSubpath,
                    cacheKey: aliasKey,
                    nowEpochSec: nowEpochSec,
                    pruneDirectorySubpath: "fs_dirs",
                    maxFilesInDirectory: maxCachedDirectories
                )
            }
        }
    }

    public func removeDirectoryListing(
        for serverURL: String,
        path: String,
        showHidden: Bool
    ) {
        let key = Self.directoryCacheKey(path: path, showHidden: showHidden)
        let subpath = "fs_dirs/\(Self.stableHashHex(key)).json"
        removeEntry(serverURL: serverURL, relativeSubpath: subpath)
    }

    // MARK: - Repository Base Refs

    public func loadRepoRefs(
        for serverURL: String,
        repoPath: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) -> RepoRefsResponse? {
        let cleanRepo = Self.normalizeDirectoryPath(repoPath)
        guard !cleanRepo.isEmpty else { return nil }
        let subpath = "repo_refs/\(Self.stableHashHex(cleanRepo)).json"
        return loadSnapshot(
            RepoRefsResponse.self,
            serverURL: serverURL,
            relativeSubpath: subpath,
            cacheKey: cleanRepo,
            nowEpochSec: nowEpochSec
        )?.payload
    }

    public func saveRepoRefs(
        _ response: RepoRefsResponse,
        for serverURL: String,
        repoPath: String,
        nowEpochSec: Double = Date().timeIntervalSince1970
    ) {
        let cleanRepo = Self.normalizeDirectoryPath(repoPath)
        guard !cleanRepo.isEmpty else { return }
        let subpath = "repo_refs/\(Self.stableHashHex(cleanRepo)).json"
        saveSnapshot(
            response,
            serverURL: serverURL,
            relativeSubpath: subpath,
            cacheKey: cleanRepo,
            nowEpochSec: nowEpochSec,
            pruneDirectorySubpath: "repo_refs",
            maxFilesInDirectory: maxCachedRepoRefs
        )
    }

    // MARK: - Maintenance

    public func clear(for serverURL: String) {
        let normalizedServer = ReviewSessionContinuity.normalizeServerURL(serverURL)
        guard !normalizedServer.isEmpty else { return }
        let serverDirName = Self.stableHashHex(normalizedServer)
        let prefix = serverDirName + "/"

        lock.lock()
        defer { lock.unlock() }
        memoryEntries = memoryEntries.filter { !$0.key.hasPrefix(prefix) }
        let dirURL = baseDirectory.appendingPathComponent(serverDirName, isDirectory: true)
        try? FileManager.default.removeItem(at: dirURL)
    }

    public func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        memoryEntries.removeAll()
        try? FileManager.default.removeItem(at: baseDirectory)
    }

    // MARK: - Internal Storage Engine

    private func loadSnapshot<T: Codable & Sendable>(
        _ type: T.Type,
        serverURL: String,
        relativeSubpath: String,
        cacheKey: String,
        nowEpochSec: Double
    ) -> CachedSnapshot<T>? {
        let normalizedServer = ReviewSessionContinuity.normalizeServerURL(serverURL)
        guard !normalizedServer.isEmpty else { return nil }
        let serverDirName = Self.stableHashHex(normalizedServer)
        let memKey = "\(serverDirName)/\(relativeSubpath)"
        let fileURL = baseDirectory
            .appendingPathComponent(serverDirName, isDirectory: true)
            .appendingPathComponent(relativeSubpath, isDirectory: false)

        lock.lock()
        defer { lock.unlock() }

        if let cached = memoryEntries[memKey] as? CachedSnapshot<T> {
            if isValid(cached, expectedServer: normalizedServer, expectedKey: cacheKey, nowEpochSec: nowEpochSec) {
                return cached
            }
            memoryEntries.removeValue(forKey: memKey)
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }

        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        guard let decoded = try? JSONDecoder().decode(CachedSnapshot<T>.self, from: data) else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        guard isValid(decoded, expectedServer: normalizedServer, expectedKey: cacheKey, nowEpochSec: nowEpochSec) else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }

        memoryEntries[memKey] = decoded
        return decoded
    }

    private func saveSnapshot<T: Codable & Sendable>(
        _ payload: T,
        serverURL: String,
        relativeSubpath: String,
        cacheKey: String,
        nowEpochSec: Double,
        pruneDirectorySubpath: String? = nil,
        maxFilesInDirectory: Int? = nil
    ) {
        let normalizedServer = ReviewSessionContinuity.normalizeServerURL(serverURL)
        guard !normalizedServer.isEmpty else { return }
        let serverDirName = Self.stableHashHex(normalizedServer)
        let memKey = "\(serverDirName)/\(relativeSubpath)"
        let snapshot = CachedSnapshot(
            schemaVersion: CachedSnapshot<T>.currentSchemaVersion,
            serverURL: normalizedServer,
            cacheKey: cacheKey,
            savedAtEpochSec: nowEpochSec,
            payload: payload
        )
        guard let encoded = try? JSONEncoder().encode(snapshot) else {
            return
        }

        let serverDirURL = baseDirectory.appendingPathComponent(serverDirName, isDirectory: true)
        let fileURL = serverDirURL.appendingPathComponent(relativeSubpath, isDirectory: false)

        lock.lock()
        defer { lock.unlock() }

        memoryEntries[memKey] = snapshot

        let parentDir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try encoded.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: nowEpochSec)],
                ofItemAtPath: fileURL.path
            )
        } catch {
            return
        }

        if let pruneSubpath = pruneDirectorySubpath, let cap = maxFilesInDirectory {
            let pruneDir = serverDirURL.appendingPathComponent(pruneSubpath, isDirectory: true)
            pruneDirectoryLocked(
                pruneDir,
                serverDirName: serverDirName,
                pruneSubpath: pruneSubpath,
                maxFiles: cap,
                keepFileName: fileURL.lastPathComponent
            )
        }
    }

    private func removeEntry(serverURL: String, relativeSubpath: String) {
        let normalizedServer = ReviewSessionContinuity.normalizeServerURL(serverURL)
        guard !normalizedServer.isEmpty else { return }
        let serverDirName = Self.stableHashHex(normalizedServer)
        let memKey = "\(serverDirName)/\(relativeSubpath)"
        let fileURL = baseDirectory
            .appendingPathComponent(serverDirName, isDirectory: true)
            .appendingPathComponent(relativeSubpath, isDirectory: false)

        lock.lock()
        defer { lock.unlock() }
        memoryEntries.removeValue(forKey: memKey)
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func isValid<T: Codable & Sendable>(
        _ snapshot: CachedSnapshot<T>,
        expectedServer: String,
        expectedKey: String,
        nowEpochSec: Double
    ) -> Bool {
        guard snapshot.schemaVersion == CachedSnapshot<T>.currentSchemaVersion else {
            return false
        }
        guard snapshot.serverURL == expectedServer, snapshot.cacheKey == expectedKey else {
            return false
        }
        let age = nowEpochSec - snapshot.savedAtEpochSec
        return age <= maxSnapshotAgeSec
    }

    private func pruneDirectoryLocked(
        _ directoryURL: URL,
        serverDirName: String,
        pruneSubpath: String,
        maxFiles: Int,
        keepFileName: String
    ) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let jsonFiles = files.filter { $0.pathExtension == "json" }
        guard jsonFiles.count > maxFiles else { return }

        let dated: [(url: URL, modTime: TimeInterval)] = jsonFiles.map { url in
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let modDate = attrs?[.modificationDate] as? Date
            return (url, modDate?.timeIntervalSince1970 ?? 0)
        }
        let sortedOldestFirst = dated.sorted { lhs, rhs in
            if lhs.modTime != rhs.modTime {
                return lhs.modTime < rhs.modTime
            }
            return lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }

        var remaining = jsonFiles.count
        for item in sortedOldestFirst {
            if remaining <= maxFiles { break }
            let name = item.url.lastPathComponent
            if name == keepFileName { continue }
            try? fm.removeItem(at: item.url)
            let memKey = "\(serverDirName)/\(pruneSubpath)/\(name)"
            memoryEntries.removeValue(forKey: memKey)
            remaining -= 1
        }
    }

    private static func hexString(_ value: UInt64) -> String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8](repeating: 48, count: 16)
        var v = value
        for i in stride(from: 15, through: 0, by: -1) {
            out[i] = digits[Int(v & 0x0F)]
            v >>= 4
        }
        return String(decoding: out, as: UTF8.self)
    }
}
