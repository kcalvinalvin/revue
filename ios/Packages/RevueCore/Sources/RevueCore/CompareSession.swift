import Foundation

/// Active view mode while comparing a review branch against an existing commit/ref.
public enum CompareViewMode: String, Equatable, Hashable, Sendable {
    case netDiff = "net"
    case perCommit = "commits"
    case rangeDiff = "range"
}

/// Compact color-coded summary badge for one compare commit category (e.g. "2 reworked").
public struct CompareSummaryBadge: Identifiable, Equatable, Sendable {
    public let id: String
    public let status: String
    public let label: String
    public let count: Int

    public init(status: String, label: String, count: Int) {
        self.id = status
        self.status = status
        self.label = label
        self.count = count
    }
}

/// Human-readable formatting helpers for Interdiff / Compare UI elements.
public enum ComparePresentation {
    /// Translates backend compare relation + method values into plain English (never exposing raw snake_case).
    public static func relationLabel(
        relation: String,
        baseMovedCommits: Int = 0,
        netDiffMethod: String = "",
        directOnly: Bool = false
    ) -> String {
        switch relation {
        case "identical":
            return "Identical to target"
        case "ancestor":
            return "New commits added after target"
        case "descendant":
            return "Branch is behind target"
        case "same_base_rework":
            return "Reworked on same base"
        case "rebased_rework":
            let baseTag = baseMovedCommits > 0
                ? "+\(baseMovedCommits) upstream"
                : "base moved"
            if directOnly {
                return "Rebased (\(baseTag), raw diff)"
            }
            if netDiffMethod == "conflict_fallback" {
                return "Rebased (\(baseTag), conflict fallback)"
            }
            if netDiffMethod == "merge_tree" {
                return "Rebased (\(baseTag) stripped)"
            }
            return "Rebased (\(baseTag))"
        case "unrelated":
            return "Direct diff (different bases)"
        default:
            return relation
                .replacingOccurrences(of: "_", with: " ")
                .capitalized
        }
    }

    /// Plain-English short badge label for a `CompareEntry.status`.
    public static func statusLabel(_ status: String) -> String {
        switch status {
        case "reworked": return "Reworked"
        case "new": return "New"
        case "dropped": return "Dropped"
        case "message_only": return "Msg Only"
        case "unchanged": return "Unchanged"
        default:
            return status
                .replacingOccurrences(of: "_", with: " ")
                .capitalized
        }
    }

    /// Compact label for the compare target ref/SHA without verbose repetition.
    public static func targetLabel(
        againstRef: String,
        againstSha: String,
        againstShortSha: String,
        includeSha: Bool = false
    ) -> String {
        let trimmed = againstRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = againstShortSha.isEmpty ? String(againstSha.prefix(8)) : againstShortSha
        if trimmed.isEmpty || (!againstSha.isEmpty && againstSha.hasPrefix(trimmed)) || trimmed == short {
            return short
        }
        if includeSha && !short.isEmpty {
            return "\(trimmed) (\(short))"
        }
        return trimmed
    }

    /// Non-zero commit breakdown items in display priority order.
    public static func summaryBadges(for summary: CompareSummary) -> [CompareSummaryBadge] {
        var out: [CompareSummaryBadge] = []
        if summary.reworked > 0 {
            out.append(CompareSummaryBadge(status: "reworked", label: "\(summary.reworked) reworked", count: summary.reworked))
        }
        if summary.new > 0 {
            out.append(CompareSummaryBadge(status: "new", label: "\(summary.new) new", count: summary.new))
        }
        if summary.messageOnly > 0 {
            out.append(CompareSummaryBadge(status: "message_only", label: "\(summary.messageOnly) msg", count: summary.messageOnly))
        }
        if summary.dropped > 0 {
            out.append(CompareSummaryBadge(status: "dropped", label: "\(summary.dropped) dropped", count: summary.dropped))
        }
        if summary.unchanged > 0 {
            out.append(CompareSummaryBadge(status: "unchanged", label: "\(summary.unchanged) unchanged", count: summary.unchanged))
        }
        return out
    }

    /// Compact human-readable relative time label for an ISO-8601 timestamp string.
    public static func relativeTimestamp(_ isoString: String?, now: Date = Date()) -> String? {
        guard let raw = isoString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let parsed = parseISO8601(raw)
        guard let date = parsed else { return nil }
        let delta = max(0, Int(now.timeIntervalSince(date)))
        if delta < 60 { return "just now" }
        if delta < 3600 { return "\(delta / 60)m ago" }
        if delta < 86400 { return "\(delta / 3600)h ago" }
        let days = delta / 86400
        if days == 1 { return "1d ago" }
        if days < 14 { return "\(days)d ago" }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        if let parts = parseISO8601Components(raw), parts.month >= 1 && parts.month <= 12 {
            let monthName = months[parts.month - 1]
            return days < 300 ? "\(monthName) \(parts.day)" : "\(monthName) \(parts.day), \(parts.year)"
        }
        return "\(days)d ago"
    }

    private struct ISO8601Parts {
        let year: Int
        let month: Int
        let day: Int
        let date: Date
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        parseISO8601Components(raw)?.date
    }

    /// Pure-Swift RFC3339 / git `%aI` / `%cI` parser (`YYYY-MM-DDTHH:MM:SS[.fff](Z|±HH:MM|±HHMM)`).
    private static func parseISO8601Components(_ raw: String) -> ISO8601Parts? {
        let bytes = Array(raw.utf8)
        guard bytes.count >= 19 else { return nil }
        func digits(_ start: Int, _ count: Int) -> Int? {
            guard start >= 0 && start + count <= bytes.count else { return nil }
            var val = 0
            for i in start..<(start + count) {
                let b = bytes[i]
                guard b >= 48 && b <= 57 else { return nil }
                val = val * 10 + Int(b - 48)
            }
            return val
        }
        guard bytes[4] == 45, bytes[7] == 45,
              (bytes[10] == 84 || bytes[10] == 116 || bytes[10] == 32),
              bytes[13] == 58, bytes[16] == 58,
              let year = digits(0, 4),
              let month = digits(5, 2), (1...12).contains(month),
              let day = digits(8, 2), (1...31).contains(day),
              let hour = digits(11, 2), (0...23).contains(hour),
              let minute = digits(14, 2), (0...59).contains(minute),
              let second = digits(17, 2), (0...60).contains(second) else {
            return nil
        }

        var idx = 19
        if idx < bytes.count && bytes[idx] == 46 { // fractional seconds
            idx += 1
            while idx < bytes.count && bytes[idx] >= 48 && bytes[idx] <= 57 {
                idx += 1
            }
        }

        var tzOffsetSeconds = 0
        if idx < bytes.count {
            let tzByte = bytes[idx]
            if tzByte == 90 || tzByte == 122 { // 'Z' or 'z'
                tzOffsetSeconds = 0
            } else if tzByte == 43 || tzByte == 45 { // '+' or '-'
                let sign = (tzByte == 43) ? 1 : -1
                idx += 1
                guard let tzH = digits(idx, 2) else { return nil }
                idx += 2
                if idx < bytes.count && bytes[idx] == 58 { idx += 1 }
                let tzM = digits(idx, 2) ?? 0
                tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
            } else {
                return nil
            }
        }

        // Howard Hinnant civil-to-days algorithm (days since 1970-01-01).
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mAdj = month + (month > 2 ? -3 : 9)
        let doy = (153 * mAdj + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let daysSinceEpoch = era * 146097 + doe - 719468

        let epochSeconds = Int64(daysSinceEpoch) * 86400
            + Int64(hour) * 3600
            + Int64(minute) * 60
            + Int64(second)
            - Int64(tzOffsetSeconds)
        return ISO8601Parts(year: year, month: month, day: day, date: Date(timeIntervalSince1970: TimeInterval(epochSeconds)))
    }
}

/// Pure navigation and state manager for an active Compare / Interdiff session.
/// Preserves per-mode scroll offsets, selected commit, unchanged-commit filter,
/// and per-commit Interdiff vs Full Commit toggles across mode switches.
public struct CompareSessionState: Equatable, Sendable {
    public var response: ReviewCompareResponse
    public var mode: CompareViewMode
    public var entryIndex: Int
    public var showUnchanged: Bool
    public var directOnly: Bool
    public var fullCommitViewSHAs: Set<String>
    public var scrollYByScope: [String: Double]
    public var priorBranchCommitIndex: Int
    public var priorBranchScrollY: Double

    public init(
        response: ReviewCompareResponse,
        directOnly: Bool = false,
        priorBranchCommitIndex: Int = 0,
        priorBranchScrollY: Double = 0
    ) {
        self.response = response
        self.mode = Self.defaultInitialMode(for: response)
        self.entryIndex = 0
        self.showUnchanged = false
        self.directOnly = directOnly
        self.fullCommitViewSHAs = []
        self.scrollYByScope = [:]
        self.priorBranchCommitIndex = max(0, priorBranchCommitIndex)
        self.priorBranchScrollY = max(0, priorBranchScrollY)
    }

    /// Defaults to Net Diff unless there are no net code changes while commit-level updates exist
    /// (e.g. commit message edits, splits/reorders, or canceling edits).
    public static func defaultInitialMode(for response: ReviewCompareResponse) -> CompareViewMode {
        if response.netDiff.files.isEmpty && response.summary.changedCommitCount > 0 && !response.entries.isEmpty {
            return .perCommit
        }
        return .netDiff
    }

    public var hasEntries: Bool {
        !response.entries.isEmpty
    }

    public var hasRangeDiff: Bool {
        response.rangeDiffText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    public var availableModes: [CompareViewMode] {
        var modes: [CompareViewMode] = [.netDiff]
        if hasEntries {
            modes.append(.perCommit)
        }
        if hasRangeDiff {
            modes.append(.rangeDiff)
        }
        return modes
    }

    /// True only when both changed and unchanged commits exist so filtering is meaningful.
    public var canFilterUnchanged: Bool {
        response.summary.unchanged > 0 && response.summary.changedCommitCount > 0
    }

    /// Entries shown in the Commits tab and stepped in Per-Commit mode.
    /// Consistent across all active modes (`netDiff`, `perCommit`, `rangeDiff`).
    public var visibleEntries: [CompareEntry] {
        if !canFilterUnchanged || showUnchanged {
            return response.entries
        }
        return response.entries.filter { $0.status != "unchanged" }
    }

    public var currentEntry: CompareEntry? {
        let list = visibleEntries
        guard entryIndex >= 0 && entryIndex < list.count else { return nil }
        return list[entryIndex]
    }

    public var canStepPrevEntry: Bool {
        mode == .perCommit && entryIndex > 0 && !visibleEntries.isEmpty
    }

    public var canStepNextEntry: Bool {
        mode == .perCommit && (entryIndex + 1) < visibleEntries.count
    }

    public var isConflictFallback: Bool {
        response.netDiffMethod == "conflict_fallback"
    }

    public static func entryIdentity(_ entry: CompareEntry) -> String {
        "\(entry.status):\(entry.commit.sha):\(entry.oldSha ?? ""):\(entry.oldIndex ?? -1):\(entry.newIndex ?? -1)"
    }

    /// Whether a commit entry can flip between its Interdiff and its full branch commit diff.
    /// Excluded when the entry already shows the full commit (`new`, `full_commit`, `conflict_fallback`)
    /// or does not exist on the current branch (`dropped`).
    public func canToggleFullCommit(for entry: CompareEntry, hasBranchCommit: Bool) -> Bool {
        guard hasBranchCommit else { return false }
        guard entry.status == "reworked" || entry.status == "message_only" || entry.status == "unchanged" else {
            return false
        }
        if entry.interdiffMode == "full_commit" || entry.interdiffMode == "conflict_fallback" {
            return false
        }
        return true
    }

    public func isShowingFullCommit(for entry: CompareEntry, hasBranchCommit: Bool) -> Bool {
        canToggleFullCommit(for: entry, hasBranchCommit: hasBranchCommit) &&
            fullCommitViewSHAs.contains(entry.commit.sha)
    }

    public func scopeKey(
        forMode targetMode: CompareViewMode? = nil,
        hasBranchCommit: (String) -> Bool = { _ in false }
    ) -> String {
        let effectiveMode = targetMode ?? mode
        switch effectiveMode {
        case .netDiff:
            return "compare:net:\(response.againstSha):\(response.headSha):\(response.netDiffMethod):\(directOnly)"
        case .rangeDiff:
            return "compare:range:\(response.againstSha):\(response.headSha)"
        case .perCommit:
            if let entry = currentEntry {
                if isShowingFullCommit(for: entry, hasBranchCommit: hasBranchCommit(entry.commit.sha)) {
                    return "compare:full:\(response.againstSha):\(entry.commit.sha)"
                }
                return "compare:entry:\(response.againstSha):\(entry.status):\(entry.commit.sha):\(entry.interdiffMode ?? "")"
            }
            return "compare:empty:\(response.againstSha):\(response.headSha)"
        }
    }

    public mutating func saveScrollY(_ scrollY: Double, hasBranchCommit: (String) -> Bool = { _ in false }) {
        let key = scopeKey(hasBranchCommit: hasBranchCommit)
        scrollYByScope[key] = max(0, scrollY)
    }

    /// Switches between `netDiff`, `perCommit`, and `rangeDiff` while preserving
    /// `entryIndex`, `showUnchanged`, and per-scope scroll position.
    @discardableResult
    public mutating func switchMode(
        to newMode: CompareViewMode,
        preservingScrollY currentScrollY: Double,
        hasBranchCommit: (String) -> Bool = { _ in false }
    ) -> Double {
        saveScrollY(currentScrollY, hasBranchCommit: hasBranchCommit)
        let effectiveMode = availableModes.contains(newMode) ? newMode : .netDiff
        mode = effectiveMode
        clampEntryIndex()
        let nextKey = scopeKey(hasBranchCommit: hasBranchCommit)
        return scrollYByScope[nextKey] ?? 0
    }

    /// Selects a specific entry from `visibleEntries` and activates `.perCommit` mode,
    /// returning the saved scroll position for that entry (or 0).
    @discardableResult
    public mutating func selectEntry(
        at index: Int,
        preservingScrollY currentScrollY: Double,
        hasBranchCommit: (String) -> Bool = { _ in false }
    ) -> Double {
        saveScrollY(currentScrollY, hasBranchCommit: hasBranchCommit)
        guard hasEntries else {
            mode = .netDiff
            return scrollYByScope[scopeKey(hasBranchCommit: hasBranchCommit)] ?? 0
        }
        mode = .perCommit
        let count = visibleEntries.count
        entryIndex = count > 0 ? max(0, min(count - 1, index)) : 0
        let nextKey = scopeKey(hasBranchCommit: hasBranchCommit)
        return scrollYByScope[nextKey] ?? 0
    }

    /// Steps to the previous (`delta < 0`) or next (`delta > 0`) entry in `.perCommit` mode.
    public mutating func stepEntry(
        delta: Int,
        preservingScrollY currentScrollY: Double,
        hasBranchCommit: (String) -> Bool = { _ in false }
    ) -> Double? {
        guard mode == .perCommit else { return nil }
        let target = entryIndex + delta
        guard target >= 0 && target < visibleEntries.count else { return nil }
        return selectEntry(at: target, preservingScrollY: currentScrollY, hasBranchCommit: hasBranchCommit)
    }

    public mutating func refresh(_ updated: ReviewCompareResponse, selectedCommitSHA: String?) {
        let previous = currentEntry
        response = updated
        if !availableModes.contains(mode) {
            mode = Self.defaultInitialMode(for: response)
        }
        if mode == .perCommit, canFilterUnchanged,
           response.entries.contains(where: { $0.commit.sha == selectedCommitSHA && $0.status == "unchanged" }) {
            showUnchanged = true
        }
        guard let previous,
              let index = visibleEntries.firstIndex(where: { $0.commit.sha == selectedCommitSHA }) else {
            clampEntryIndex()
            return
        }
        entryIndex = index
        if let selectedCommitSHA, fullCommitViewSHAs.contains(previous.commit.sha) {
            fullCommitViewSHAs.insert(selectedCommitSHA)
        }
    }

    /// Toggles whether unchanged commits appear in `visibleEntries`.
    /// Preserves the currently selected commit (if still visible) and never changes `mode`.
    public mutating func setShowUnchanged(_ show: Bool) {
        let previouslySelectedId = currentEntry.map(Self.entryIdentity)
        showUnchanged = show
        let updatedList = visibleEntries
        if let prevId = previouslySelectedId,
           let matchedIdx = updatedList.firstIndex(where: { Self.entryIdentity($0) == prevId }) {
            entryIndex = matchedIdx
        } else {
            clampEntryIndex()
        }
    }

    /// Switches the current commit entry between Interdiff and Full Commit view.
    @discardableResult
    public mutating func setFullCommitView(
        _ showFull: Bool,
        for entry: CompareEntry,
        preservingScrollY currentScrollY: Double,
        hasBranchCommit: (String) -> Bool
    ) -> Double {
        saveScrollY(currentScrollY, hasBranchCommit: hasBranchCommit)
        if showFull && canToggleFullCommit(for: entry, hasBranchCommit: hasBranchCommit(entry.commit.sha)) {
            fullCommitViewSHAs.insert(entry.commit.sha)
        } else {
            fullCommitViewSHAs.remove(entry.commit.sha)
        }
        let nextKey = scopeKey(hasBranchCommit: hasBranchCommit)
        return scrollYByScope[nextKey] ?? 0
    }

    /// Computes where to land when exiting Compare Mode:
    /// - If inspecting a specific branch commit in `.perCommit`, stays on that branch commit.
    /// - Otherwise returns to the exact branch commit and scroll offset active before Compare Mode started.
    public func exitRestoreTarget(
        branchCommitIndexForSHA: (String) -> Int?
    ) -> (commitIndex: Int, scrollY: Double) {
        if mode == .perCommit,
           let entry = currentEntry,
           let realIdx = branchCommitIndexForSHA(entry.commit.sha) {
            if realIdx == priorBranchCommitIndex {
                return (realIdx, priorBranchScrollY)
            }
            return (realIdx, 0)
        }
        return (priorBranchCommitIndex, priorBranchScrollY)
    }

    private mutating func clampEntryIndex() {
        let count = visibleEntries.count
        if count == 0 {
            entryIndex = 0
        } else {
            entryIndex = max(0, min(count - 1, entryIndex))
        }
    }
}
