import Foundation

/// Direction in which tapping an expandable diff hunk/context bar reveals hidden source lines.
public enum ContextGapDirection: Equatable, Hashable, Sendable {
    /// Leading gap before original hunk 0 (expands upward toward line 1).
    case up
    /// Gap between two adjacent original hunks (expands downward from upper hunk and upward from lower hunk, merging when small).
    case both
    /// Trailing gap after the last original hunk (expands downward toward EOF).
    case down
}

/// Canonical identifier for a hidden context gap in a DiffFile, indexed against the ORIGINAL (unmerged) hunks
/// so merging earlier hunks never shifts later gap identifiers.
public struct ContextGapTarget: Equatable, Hashable, Sendable {
    public let fileIndex: Int
    /// 0 = before origHunk[0]; 1..<origHunks.count = between origHunk[gapIndex - 1] and origHunk[gapIndex];
    /// origHunks.count = trailing gap after origHunk.last.
    public let gapIndex: Int

    public init(fileIndex: Int, gapIndex: Int) {
        self.fileIndex = fileIndex
        self.gapIndex = gapIndex
    }
}

/// Interactive context-expansion metadata attached to an expandable `.hunkHeader` DisplayRow.
public struct HunkContextControl: Equatable, Sendable {
    public let target: ContextGapTarget
    public let direction: ContextGapDirection
    /// Remaining hidden lines in this gap, or `nil` for a trailing gap whose file length is not yet known.
    public let hiddenLines: Int?
    /// Number of lines the next tap will reveal (or `step` when `hiddenLines == nil`).
    public let nextRevealLines: Int
    /// True if the next tap will reveal all remaining lines in this gap (and merge hunks for `.both`).
    public let willCompleteGap: Bool
    /// True while the client is fetching lines for this gap from the server.
    public let isLoading: Bool

    public init(
        target: ContextGapTarget,
        direction: ContextGapDirection,
        hiddenLines: Int?,
        nextRevealLines: Int,
        willCompleteGap: Bool,
        isLoading: Bool = false
    ) {
        self.target = target
        self.direction = direction
        self.hiddenLines = hiddenLines
        self.nextRevealLines = nextRevealLines
        self.willCompleteGap = willCompleteGap
        self.isLoading = isLoading
    }

    public var badgeText: String {
        if isLoading {
            return "loading..."
        }
        if willCompleteGap, let hidden = hiddenLines, hidden > 0 {
            if direction == .both {
                return "all \(hidden)L"
            }
            return "+\(hidden)L"
        }
        return "+\(max(1, nextRevealLines))L"
    }
}

/// Tracks lines revealed from each side of an inter-hunk gap.
public struct InterHunkReveal: Equatable, Sendable {
    public var down: Int
    public var up: Int

    public init(down: Int = 0, up: Int = 0) {
        self.down = down
        self.up = up
    }
}

/// Per-file context expansion state anchored to the ORIGINAL hunks of a DiffFile.
public struct FileContextExpansionState: Equatable, Sendable {
    /// Gap 0 (before origHunk[0]): lines revealed upward above origHunk[0].
    public var leadingUpRevealed: Int
    /// Gaps 1..<origHunks.count: lines revealed downward from upper hunk and upward from lower hunk.
    public var interHunkRevealed: [Int: InterHunkReveal]
    /// Trailing gap (after last origHunk): lines revealed downward below the last hunk.
    public var trailingDownRevealed: Int
    /// Authoritative total line count of the new-side file once known from the server.
    public var knownTotalLines: Int?

    public init(
        leadingUpRevealed: Int = 0,
        interHunkRevealed: [Int: InterHunkReveal] = [:],
        trailingDownRevealed: Int = 0,
        knownTotalLines: Int? = nil
    ) {
        self.leadingUpRevealed = leadingUpRevealed
        self.interHunkRevealed = interHunkRevealed
        self.trailingDownRevealed = trailingDownRevealed
        self.knownTotalLines = knownTotalLines
    }

    public var hasRevealedContext: Bool {
        leadingUpRevealed > 0
            || trailingDownRevealed > 0
            || interHunkRevealed.values.contains(where: { $0.down > 0 || $0.up > 0 })
    }
}

/// Sparse in-memory cache of syntax-highlighted source lines for one `(sha, path)` file revision.
public struct CachedFileLines: Equatable, Sendable {
    /// 1-based line number -> syntax-highlighted DiffLine.
    public var linesByNumber: [Int: DiffLine]
    fileprivate var sectionsByNumber: [Int: String] = [:]
    /// Authoritative total line count of the file at this revision, if known.
    public var totalLines: Int?

    public init(linesByNumber: [Int: DiffLine] = [:], totalLines: Int? = nil) {
        self.linesByNumber = linesByNumber
        self.totalLines = totalLines
    }

    public mutating func ingest(_ content: FileContent) {
        if let total = content.totalLines, total >= 0 {
            totalLines = total
        } else if content.startLine == nil && content.endLine == nil {
            // Legacy/full-file response with no slice bounds carries the entire file.
            totalLines = content.lines.count
        }
        var section: String?
        var lastLineNo: Int?
        for (idx, line) in content.lines.enumerated() {
            let lineNo = line.newNo ?? line.oldNo ?? ((content.startLine ?? 1) + idx)
            guard lineNo >= 1 else { continue }
            linesByNumber[lineNo] = line
            if let sections = content.sections {
                section = sections[lineNo] ?? section
                if let section {
                    sectionsByNumber[lineNo] = section
                }
            }
            lastLineNo = lineNo
        }
        if let sections = content.sections,
           let lastLineNo,
           let after = sections[lastLineNo + 1] {
            sectionsByNumber[lastLineNo + 1] = after
        }
    }

    /// Returns minimal contiguous 1-based line sub-ranges within `range` that are not yet cached.
    /// Any lines beyond `totalLines` (when known) are ignored so past-EOF probes do not re-fetch.
    public func missingRanges(for range: ClosedRange<Int>) -> [ClosedRange<Int>] {
        let lower = max(1, range.lowerBound)
        let upper: Int
        if let total = totalLines {
            upper = min(range.upperBound, total)
        } else {
            upper = range.upperBound
        }
        guard lower <= upper else { return [] }

        var missing: [ClosedRange<Int>] = []
        var runStart: Int? = nil
        for lineNo in lower...upper {
            if linesByNumber[lineNo] == nil {
                if runStart == nil {
                    runStart = lineNo
                }
            } else if let s = runStart {
                missing.append(s...(lineNo - 1))
                runStart = nil
            }
        }
        if let s = runStart {
            missing.append(s...upper)
        }
        return missing
    }

    /// Returns coalesced minimal missing ranges across multiple requested ranges.
    public func missingRanges(for ranges: [ClosedRange<Int>]) -> [ClosedRange<Int>] {
        var all: [ClosedRange<Int>] = []
        for r in ranges {
            all.append(contentsOf: missingRanges(for: r))
        }
        guard !all.isEmpty else { return [] }
        all.sort { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Int>] = [all[0]]
        for r in all.dropFirst() {
            let last = merged[merged.count - 1]
            if r.lowerBound <= last.upperBound + 1 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }
}

/// Planned expansion step produced before fetching any missing lines from the server.
public struct ContextExpandPlan: Equatable, Sendable {
    public let target: ContextGapTarget
    public let direction: ContextGapDirection
    public let nextState: FileContextExpansionState
    /// Exact 1-based inclusive line ranges required to materialize `nextState`.
    public let requiredLineRanges: [ClosedRange<Int>]
    /// Slightly wider fetch ranges (including prefetch) to make follow-up taps instant from cache.
    public let fetchLineRanges: [ClosedRange<Int>]
    /// True when tapping a trailing gap before `totalLines` is known.
    public let isTrailingProbe: Bool
    /// 1-based new-file line number used as a fallback scroll anchor if the tapped gap merges/disappears.
    public let anchorNewLineNo: Int?

    public init(
        target: ContextGapTarget,
        direction: ContextGapDirection,
        nextState: FileContextExpansionState,
        requiredLineRanges: [ClosedRange<Int>],
        fetchLineRanges: [ClosedRange<Int>],
        isTrailingProbe: Bool,
        anchorNewLineNo: Int?
    ) {
        self.target = target
        self.direction = direction
        self.nextState = nextState
        self.requiredLineRanges = requiredLineRanges
        self.fetchLineRanges = fetchLineRanges
        self.isTrailingProbe = isTrailingProbe
        self.anchorNewLineNo = anchorNewLineNo
    }
}

/// Materialized effective DiffFile alongside per-hunk and trailing context-expansion controls.
public struct ExpandedDiffFile: Equatable, Sendable {
    public let file: DiffFile
    /// Parallel to `file.hunks`: leading context-expand control for each effective hunk's `@@` header, or `nil` if non-expandable.
    public let hunkLeadingControls: [HunkContextControl?]
    /// Optional trailing context-expand control rendered after the last effective hunk.
    public let trailingControl: HunkContextControl?
    /// Formatted header text for the trailing context-expand row, when `trailingControl != nil`.
    public let trailingHeaderText: String?

    public init(
        file: DiffFile,
        hunkLeadingControls: [HunkContextControl?],
        trailingControl: HunkContextControl?,
        trailingHeaderText: String?
    ) {
        self.file = file
        self.hunkLeadingControls = hunkLeadingControls
        self.trailingControl = trailingControl
        self.trailingHeaderText = trailingHeaderText
    }
}

/// Materialized effective Commit plus all context-expansion controls indexed by file index.
public struct ExpandedCommitResult: Equatable, Sendable {
    public let commit: Commit
    public let hunkLeadingControlsByFile: [[HunkContextControl?]]
    public let trailingControlsByFile: [HunkContextControl?]
    public let trailingHeaderTextByFile: [String?]

    public init(
        commit: Commit,
        hunkLeadingControlsByFile: [[HunkContextControl?]],
        trailingControlsByFile: [HunkContextControl?],
        trailingHeaderTextByFile: [String?]
    ) {
        self.commit = commit
        self.hunkLeadingControlsByFile = hunkLeadingControlsByFile
        self.trailingControlsByFile = trailingControlsByFile
        self.trailingHeaderTextByFile = trailingHeaderTextByFile
    }
}

/// Pure-Swift diff context planner and hunk-merging expander.
public enum DiffContextExpander {
    public static let defaultStep: Int = 20
    public static let autoBridgeMargin: Int = 4
    public static let defaultPrefetchLines: Int = 40

    /// Returns true if `file` has hidden source lines that can be fetched from the new-side file revision.
    public static func isFileExpandable(_ file: DiffFile) -> Bool {
        guard !file.hunks.isEmpty else { return false }
        let change = file.change.lowercased()
        if change == "added" || change == "deleted" {
            return false
        }
        if let notes = file.notes {
            for note in notes {
                let lower = note.lowercased()
                if lower == "binary" || lower == "symlink" || lower == "submodule" {
                    return false
                }
            }
        }
        // Empty new file (e.g. modified to 0 bytes) has no new-side lines to expand.
        if file.hunks.allSatisfy({ $0.newStart <= 0 && $0.newCount == 0 }) {
            return false
        }
        return true
    }

    /// Returns true when the last hunk definitively terminates the new-side file because
    /// the final line is a `\ No newline at end of file` marker attached to a new/context line.
    public static func lastHunkEndsAtNewEOF(_ file: DiffFile) -> Bool {
        guard let last = file.hunks.last, last.lines.count >= 2 else { return false }
        let tail = last.lines[last.lines.count - 1]
        let prev = last.lines[last.lines.count - 2]
        return tail.kind == "no_newline" && (prev.kind == "add" || prev.kind == "context")
    }

    /// Clamps any speculative expansion counts in `state` once `totalLines` of the file is known.
    /// When `autoBridgeTrailing` is true (e.g. resolving a first trailing probe after prefetching),
    /// a tiny remaining sliver `<= autoBridgeMargin` is bridged automatically to avoid a 1-4 line stub.
    public static func clampedState(
        _ state: FileContextExpansionState,
        for file: DiffFile,
        totalLines: Int,
        autoBridgeTrailing: Bool = false,
        autoBridgeMargin: Int = autoBridgeMargin
    ) -> FileContextExpansionState {
        var next = state
        let safeTotal = max(0, totalLines)
        next.knownTotalLines = safeTotal
        guard let first = file.hunks.first, let last = file.hunks.last else {
            next.leadingUpRevealed = 0
            next.trailingDownRevealed = 0
            next.interHunkRevealed = [:]
            return next
        }
        let maxLeading = max(0, first.newStart - 1)
        next.leadingUpRevealed = max(0, min(maxLeading, next.leadingUpRevealed))

        let afterNewStart = last.newStart + last.newCount
        let maxTrailing = lastHunkEndsAtNewEOF(file) ? 0 : max(0, safeTotal - (afterNewStart - 1))
        var clampedTrailing = max(0, min(maxTrailing, next.trailingDownRevealed))
        if autoBridgeTrailing && clampedTrailing > 0 {
            let remaining = maxTrailing - clampedTrailing
            if remaining > 0 && remaining <= max(0, autoBridgeMargin) {
                clampedTrailing = maxTrailing
            }
        }
        next.trailingDownRevealed = clampedTrailing
        return next
    }

    /// Computes the next expansion state and line ranges to fetch for tapping `gapIndex` in `file`.
    public static func planExpansion(
        file: DiffFile,
        fileIndex: Int,
        state: FileContextExpansionState,
        gapIndex: Int,
        step: Int = defaultStep,
        autoBridgeMargin: Int = autoBridgeMargin,
        prefetchLines: Int = defaultPrefetchLines
    ) -> ContextExpandPlan? {
        guard isFileExpandable(file), !file.hunks.isEmpty else { return nil }
        let effStep = max(1, step)
        let effMargin = max(0, autoBridgeMargin)
        let effPrefetch = max(0, prefetchLines)
        let target = ContextGapTarget(fileIndex: fileIndex, gapIndex: gapIndex)
        let origHunks = file.hunks

        // Gap 0: leading lines before original hunk 0 (expands upward toward line 1).
        if gapIndex == 0 {
            let first = origHunks[0]
            guard first.newStart > 1, first.newCount > 0 else { return nil }
            let totalGap = first.newStart - 1
            let already = max(0, min(totalGap, state.leadingUpRevealed))
            let remaining = totalGap - already
            guard remaining > 0 else { return nil }

            let reveal = (remaining <= effStep + effMargin) ? remaining : effStep
            let nextUp = already + reveal
            var nextState = state
            nextState.leadingUpRevealed = nextUp

            let reqStart = first.newStart - nextUp
            let reqEnd = first.newStart - already - 1
            let fetchStart = max(1, reqStart - effPrefetch)
            return ContextExpandPlan(
                target: target,
                direction: .up,
                nextState: nextState,
                requiredLineRanges: [reqStart...reqEnd],
                fetchLineRanges: [fetchStart...reqEnd],
                isTrailingProbe: false,
                anchorNewLineNo: reqStart
            )
        }

        // Gaps 1..<origHunks.count: between origHunk[gapIndex - 1] and origHunk[gapIndex].
        if gapIndex > 0 && gapIndex < origHunks.count {
            let prev = origHunks[gapIndex - 1]
            let cur = origHunks[gapIndex]
            guard prev.newCount > 0 || prev.newStart > 0, cur.newCount > 0 else { return nil }
            let gapStartNew = prev.newStart + prev.newCount
            let gapEndNew = cur.newStart
            let totalGap = gapEndNew - gapStartNew
            guard totalGap > 0 else { return nil }

            let curRev = state.interHunkRevealed[gapIndex] ?? InterHunkReveal()
            let curDown = max(0, min(totalGap, curRev.down))
            let curUp = max(0, min(totalGap - curDown, curRev.up))
            let remaining = totalGap - curDown - curUp
            guard remaining > 0 else { return nil }

            var nextState = state
            if remaining <= effStep + effMargin {
                // Bridge the entire remaining gap so the two hunks merge seamlessly.
                nextState.interHunkRevealed[gapIndex] = InterHunkReveal(down: totalGap - curUp, up: curUp)
                let reqStart = gapStartNew + curDown
                let reqEnd = gapEndNew - curUp - 1
                return ContextExpandPlan(
                    target: target,
                    direction: .both,
                    nextState: nextState,
                    requiredLineRanges: [reqStart...reqEnd],
                    fetchLineRanges: [reqStart...reqEnd],
                    isTrailingProbe: false,
                    anchorNewLineNo: reqStart
                )
            } else {
                let addDown = max(1, effStep / 2)
                let addUp = max(1, effStep - addDown)
                let nextDown = curDown + addDown
                let nextUp = curUp + addUp
                nextState.interHunkRevealed[gapIndex] = InterHunkReveal(down: nextDown, up: nextUp)

                let downReq = (gapStartNew + curDown)...(gapStartNew + nextDown - 1)
                let upReq = (gapEndNew - nextUp)...(gapEndNew - curUp - 1)

                let halfPrefetch = effPrefetch / 2
                let downFetchEnd = min(gapEndNew - curUp - 1, downReq.upperBound + halfPrefetch)
                let upFetchStart = max(gapStartNew + curDown, upReq.lowerBound - halfPrefetch)
                let fetchRanges: [ClosedRange<Int>]
                if downFetchEnd + 1 >= upFetchStart {
                    fetchRanges = [downReq.lowerBound...upReq.upperBound]
                } else {
                    fetchRanges = [downReq.lowerBound...downFetchEnd, upFetchStart...upReq.upperBound]
                }
                return ContextExpandPlan(
                    target: target,
                    direction: .both,
                    nextState: nextState,
                    requiredLineRanges: [downReq, upReq],
                    fetchLineRanges: fetchRanges,
                    isTrailingProbe: false,
                    anchorNewLineNo: upReq.lowerBound
                )
            }
        }

        // Trailing gap: after the last original hunk (expands downward toward EOF).
        if gapIndex == origHunks.count {
            guard !lastHunkEndsAtNewEOF(file) else { return nil }
            let last = origHunks[origHunks.count - 1]
            guard last.newCount > 0 || last.newStart > 0 else { return nil }
            let afterNewStart = last.newStart + last.newCount
            let already = max(0, state.trailingDownRevealed)

            var nextState = state
            if let total = state.knownTotalLines {
                let maxTrailing = max(0, total - (afterNewStart - 1))
                let clampedAlready = min(maxTrailing, already)
                let remaining = maxTrailing - clampedAlready
                guard remaining > 0 else { return nil }
                let reveal = (remaining <= effStep + effMargin) ? remaining : effStep
                let nextDown = clampedAlready + reveal
                nextState.trailingDownRevealed = nextDown

                let reqStart = afterNewStart + clampedAlready
                let reqEnd = afterNewStart + nextDown - 1
                let fetchEnd = min(total, reqEnd + effPrefetch)
                return ContextExpandPlan(
                    target: target,
                    direction: .down,
                    nextState: nextState,
                    requiredLineRanges: [reqStart...reqEnd],
                    fetchLineRanges: [reqStart...fetchEnd],
                    isTrailingProbe: false,
                    anchorNewLineNo: reqStart
                )
            } else {
                let nextDown = already + effStep
                nextState.trailingDownRevealed = nextDown
                let reqStart = afterNewStart + already
                let reqEnd = afterNewStart + nextDown - 1
                let fetchEnd = reqEnd + effPrefetch
                return ContextExpandPlan(
                    target: target,
                    direction: .down,
                    nextState: nextState,
                    requiredLineRanges: [reqStart...reqEnd],
                    fetchLineRanges: [reqStart...fetchEnd],
                    isTrailingProbe: true,
                    anchorNewLineNo: reqStart
                )
            }
        }

        return nil
    }

    /// Materializes expanded hunks and context-expansion controls for one `DiffFile`.
    public static func expandFile(
        _ file: DiffFile,
        fileIndex: Int,
        expansion: FileContextExpansionState = FileContextExpansionState(),
        cachedLines: CachedFileLines? = nil,
        contextExpansionEnabled: Bool = false,
        loadingGaps: Set<ContextGapTarget> = [],
        markExpandedNonAnswerable: Bool = false,
        step: Int = defaultStep,
        autoBridgeMargin: Int = autoBridgeMargin
    ) -> ExpandedDiffFile {
        let origHunks = file.hunks
        guard !origHunks.isEmpty else {
            return ExpandedDiffFile(
                file: file,
                hunkLeadingControls: [],
                trailingControl: nil,
                trailingHeaderText: nil
            )
        }

        let expandable = contextExpansionEnabled && isFileExpandable(file)
        let effStep = max(1, step)
        let effMargin = max(0, autoBridgeMargin)
        let knownTotal = cachedLines?.totalLines ?? expansion.knownTotalLines

        func section(for hunk: DiffHunk, startingAt line: Int) -> String? {
            guard line != hunk.newStart else { return hunk.section }
            guard line > 1 else { return nil }
            guard let section = cachedLines?.sectionsByNumber[line] else { return hunk.section }
            return section.isEmpty ? nil : section
        }

        func lineMatchesSection(_ text: String, section: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == section {
                return true
            }
            // Git truncates hunk headers at <= 80 UTF-8 bytes on a scalar boundary.
            if text.utf8.count > 80 && section.utf8.count >= 60 && trimmed.hasPrefix(section) {
                return true
            }
            return false
        }

        func visibleUpperBlockContainsSection(
            _ candidate: String,
            upperLines: [DiffLine],
            upperNewStart: Int,
            downStartNew: Int?
        ) -> Bool {
            guard !candidate.isEmpty else { return false }
            guard let upperNewEnd = upperLines.last(where: { $0.newNo != nil })?.newNo,
                  upperNewEnd >= 1 else {
                return false
            }
            if let afterUpper = cachedLines?.sectionsByNumber[upperNewEnd + 1] {
                guard afterUpper == candidate else {
                    // A newer heading begins inside the hidden gap below upperNewEnd.
                    return false
                }
                // Compare only new-file sections (never mixing an unexpanded old-file
                // `hunk.section` with new-file `HunkSections`) so renamed headings in an
                // earlier hunk cannot trigger a false transition.
                let atUpperStart = (upperNewStart == 1) ? "" : cachedLines?.sectionsByNumber[upperNewStart]
                if let atUpperStart, atUpperStart != candidate {
                    return true
                }
                if let downStartNew,
                   let atDownStart = cachedLines?.sectionsByNumber[downStartNew],
                   atDownStart != candidate {
                    return true
                }
                // Either `upperNewStart` is not cached (upper hunk was not expanded upward)
                // or the same heading appeared before and inside the upper block (e.g. `var (`):
                // hide only when a matching visible heading line is inside the upper block.
                return upperLines.contains { line in
                    line.kind != "del" && line.kind != "no_newline" && lineMatchesSection(line.text, section: candidate)
                }
            }

            // Fallback when `upperNewEnd + 1` is not cached (unexpanded gap or older server).
            guard let matchIdx = upperLines.lastIndex(where: { line in
                line.kind != "del" && line.kind != "no_newline" && lineMatchesSection(line.text, section: candidate)
            }) else {
                return false
            }
            if let atUpperEnd = cachedLines?.sectionsByNumber[upperNewEnd],
               let matchLineNo = upperLines[matchIdx].newNo,
               matchLineNo < upperNewEnd,
               atUpperEnd != candidate {
                return false
            }
            return true
        }

        func makeContextLine(newNo: Int, delta: Int, allowOldNo: Bool) -> DiffLine? {
            guard let cached = cachedLines?.linesByNumber[newNo] else { return nil }
            let oldNo: Int? = allowOldNo ? ((newNo - delta >= 1) ? (newNo - delta) : nil) : nil
            let spans: [SyntaxSpan]?
            if markExpandedNonAnswerable, let rawSpans = cached.spans {
                spans = rawSpans.map {
                    SyntaxSpan(start: $0.start, end: $0.end, kind: $0.kind, answerable: false)
                }
            } else {
                spans = cached.spans
            }
            return DiffLine(kind: "context", oldNo: oldNo, newNo: newNo, text: cached.text, spans: spans)
        }

        func collectContiguousUp(below exclusiveUpper: Int, count: Int, delta: Int, allowOldNo: Bool, minLine: Int = 1) -> [DiffLine] {
            guard count > 0, exclusiveUpper > minLine else { return [] }
            let targetStart = max(minLine, exclusiveUpper - count)
            var rev: [DiffLine] = []
            rev.reserveCapacity(exclusiveUpper - targetStart)
            var lineNo = exclusiveUpper - 1
            while lineNo >= targetStart {
                guard let line = makeContextLine(newNo: lineNo, delta: delta, allowOldNo: allowOldNo) else {
                    break
                }
                rev.append(line)
                lineNo -= 1
            }
            return rev.reversed()
        }

        func collectContiguousDown(from inclusiveStart: Int, count: Int, delta: Int, allowOldNo: Bool, maxLine: Int? = nil) -> [DiffLine] {
            guard count > 0 else { return [] }
            let rawEnd = inclusiveStart + count - 1
            let upper = maxLine.map { min(rawEnd, $0) } ?? rawEnd
            guard inclusiveStart <= upper else { return [] }
            var out: [DiffLine] = []
            out.reserveCapacity(upper - inclusiveStart + 1)
            for lineNo in inclusiveStart...upper {
                guard let line = makeContextLine(newNo: lineNo, delta: delta, allowOldNo: allowOldNo) else {
                    break
                }
                out.append(line)
            }
            return out
        }

        func makeControl(gapIndex: Int, direction: ContextGapDirection, hiddenLines: Int?) -> HunkContextControl? {
            guard expandable else { return nil }
            let target = ContextGapTarget(fileIndex: fileIndex, gapIndex: gapIndex)
            let isLoading = loadingGaps.contains(target)
            if let hidden = hiddenLines {
                guard hidden > 0 else { return nil }
                let willComplete = hidden <= effStep + effMargin
                let reveal = willComplete ? hidden : effStep
                return HunkContextControl(
                    target: target,
                    direction: direction,
                    hiddenLines: hidden,
                    nextRevealLines: reveal,
                    willCompleteGap: willComplete,
                    isLoading: isLoading
                )
            } else {
                return HunkContextControl(
                    target: target,
                    direction: direction,
                    hiddenLines: nil,
                    nextRevealLines: effStep,
                    willCompleteGap: false,
                    isLoading: isLoading
                )
            }
        }

        // Build effective hunks, merging adjacent hunks whenever their inter-hunk gap becomes 0.
        var effectiveHunks: [DiffHunk] = []
        var leadingControls: [HunkContextControl?] = []
        effectiveHunks.reserveCapacity(origHunks.count)
        leadingControls.reserveCapacity(origHunks.count)

        // Start with original hunk 0 + any leading context revealed above it.
        let first = origHunks[0]
        let firstAllowOld = (first.oldStart > 0 || first.oldCount > 0)
        let firstDelta = firstAllowOld ? (first.newStart - first.oldStart) : 0
        let firstTotalGap = (first.newStart > 1 && first.newCount > 0) ? (first.newStart - 1) : 0
        let requestedLead = min(firstTotalGap, max(0, expansion.leadingUpRevealed))
        let leadingLines = (firstTotalGap > 0)
            ? collectContiguousUp(below: first.newStart, count: requestedLead, delta: firstDelta, allowOldNo: firstAllowOld)
            : []
        let leadCount = leadingLines.count
        let remainingLead = max(0, firstTotalGap - leadCount)

        var activeOldStart = firstAllowOld ? max(1, first.oldStart - leadCount) : first.oldStart
        var activeOldCount = first.oldCount + (firstAllowOld ? leadCount : 0)
        var activeNewStart = first.newStart - leadCount
        var activeNewCount = first.newCount + leadCount
        var activeSection = section(for: first, startingAt: activeNewStart)
        var activeLines = leadingLines + first.lines
        var activeLeadingControl = makeControl(gapIndex: 0, direction: .up, hiddenLines: remainingLead)

        if origHunks.count > 1 {
            for g in 1..<origHunks.count {
                let prev = origHunks[g - 1]
                let cur = origHunks[g]
                let gapStartNew = prev.newStart + prev.newCount
                let gapEndNew = cur.newStart
                let totalGap = gapEndNew - gapStartNew
                let allowOld = (cur.oldStart > 0 || cur.oldCount > 0)
                let delta = allowOld ? (cur.newStart - cur.oldStart) : 0

                if totalGap > 0 {
                    let rev = expansion.interHunkRevealed[g] ?? InterHunkReveal()
                    let reqDown = max(0, min(totalGap, rev.down))
                    let reqUp = max(0, min(totalGap - reqDown, rev.up))

                    let downLines = collectContiguousDown(
                        from: gapStartNew,
                        count: reqDown,
                        delta: delta,
                        allowOldNo: allowOld,
                        maxLine: gapEndNew - 1
                    )
                    let minUpLine = gapStartNew + downLines.count
                    let upLines = collectContiguousUp(
                        below: gapEndNew,
                        count: reqUp,
                        delta: delta,
                        allowOldNo: allowOld,
                        minLine: minUpLine
                    )
                    let revealedCount = downLines.count + upLines.count
                    let remaining = max(0, totalGap - revealedCount)

                    if remaining == 0 {
                        // Seamlessly bridge origHunk[g - 1] and origHunk[g] into one continuous hunk!
                        activeLines.append(contentsOf: downLines)
                        activeLines.append(contentsOf: upLines)
                        activeLines.append(contentsOf: cur.lines)
                        activeOldCount += (allowOld ? revealedCount : 0) + cur.oldCount
                        activeNewCount += revealedCount + cur.newCount
                        continue
                    }

                    // Append any downward lines onto the active hunk before flushing it.
                    if !downLines.isEmpty {
                        activeLines.append(contentsOf: downLines)
                        if allowOld { activeOldCount += downLines.count }
                        activeNewCount += downLines.count
                    }

                    effectiveHunks.append(DiffHunk(
                        oldStart: activeOldStart,
                        oldCount: activeOldCount,
                        newStart: activeNewStart,
                        newCount: activeNewCount,
                        section: activeSection,
                        lines: activeLines
                    ))
                    leadingControls.append(activeLeadingControl)

                    let upperLines = activeLines
                    let upperNewStart = activeNewStart
                    let downStartNew: Int? = downLines.isEmpty ? nil : gapStartNew

                    // Start the next effective hunk with any upward lines prepended.
                    let upCount = upLines.count
                    activeOldStart = allowOld ? max(1, cur.oldStart - upCount) : cur.oldStart
                    activeOldCount = cur.oldCount + (allowOld ? upCount : 0)
                    activeNewStart = cur.newStart - upCount
                    activeNewCount = cur.newCount + upCount
                    let rawLowerSection = section(for: cur, startingAt: activeNewStart)
                    if let candidate = rawLowerSection,
                       visibleUpperBlockContainsSection(
                           candidate,
                           upperLines: upperLines,
                           upperNewStart: upperNewStart,
                           downStartNew: downStartNew
                       ) {
                        activeSection = nil
                    } else {
                        activeSection = rawLowerSection
                    }
                    activeLines = upLines + cur.lines
                    activeLeadingControl = makeControl(gapIndex: g, direction: .both, hiddenLines: remaining)
                } else {
                    // No positive gap between prev and cur (e.g. adjacent/synthetic hunks): emit separately as non-expandable.
                    effectiveHunks.append(DiffHunk(
                        oldStart: activeOldStart,
                        oldCount: activeOldCount,
                        newStart: activeNewStart,
                        newCount: activeNewCount,
                        section: activeSection,
                        lines: activeLines
                    ))
                    leadingControls.append(activeLeadingControl)

                    activeOldStart = cur.oldStart
                    activeOldCount = cur.oldCount
                    activeNewStart = cur.newStart
                    activeNewCount = cur.newCount
                    activeSection = cur.section
                    activeLines = cur.lines
                    activeLeadingControl = nil
                }
            }
        }

        // Trailing gap after the last original hunk.
        let last = origHunks[origHunks.count - 1]
        let afterNewStart = last.newStart + last.newCount
        let lastAllowOld = (last.oldStart > 0 || last.oldCount > 0)
        let lastAfterOld = (last.oldCount == 0 && last.oldStart > 0)
            ? (last.oldStart + 1)
            : (last.oldStart + last.oldCount)
        let lastDelta = lastAllowOld ? (afterNewStart - lastAfterOld) : 0
        let tailLines = collectContiguousDown(
            from: afterNewStart,
            count: max(0, expansion.trailingDownRevealed),
            delta: lastDelta,
            allowOldNo: lastAllowOld,
            maxLine: knownTotal
        )
        if !tailLines.isEmpty {
            activeLines.append(contentsOf: tailLines)
            if lastAllowOld { activeOldCount += tailLines.count }
            activeNewCount += tailLines.count
        }

        effectiveHunks.append(DiffHunk(
            oldStart: activeOldStart,
            oldCount: activeOldCount,
            newStart: activeNewStart,
            newCount: activeNewCount,
            section: activeSection,
            lines: activeLines
        ))
        leadingControls.append(activeLeadingControl)

        let trailingControl: HunkContextControl?
        let trailingHeaderText: String?
        if expandable && !lastHunkEndsAtNewEOF(file) && (last.newCount > 0 || last.newStart > 0) {
            let nextTailStart = afterNewStart + tailLines.count
            if let total = knownTotal {
                let remaining = max(0, total - (nextTailStart - 1))
                trailingControl = makeControl(gapIndex: origHunks.count, direction: .down, hiddenLines: remaining)
                if trailingControl != nil {
                    trailingHeaderText = "@@ +\(nextTailStart)..\(total) @@  \(remaining) hidden \(remaining == 1 ? "line" : "lines") below"
                } else {
                    trailingHeaderText = nil
                }
            } else {
                trailingControl = makeControl(gapIndex: origHunks.count, direction: .down, hiddenLines: nil)
                trailingHeaderText = "@@ +\(nextTailStart)... @@  more context below"
            }
        } else {
            trailingControl = nil
            trailingHeaderText = nil
        }

        let effectiveFile = DiffFile(
            path: file.path,
            oldPath: file.oldPath,
            change: file.change,
            language: file.language,
            notes: file.notes,
            added: file.added,
            deleted: file.deleted,
            hunks: effectiveHunks
        )
        return ExpandedDiffFile(
            file: effectiveFile,
            hunkLeadingControls: leadingControls,
            trailingControl: trailingControl,
            trailingHeaderText: trailingHeaderText
        )
    }

    /// Materializes an entire Commit with all per-file context expansions applied.
    public static func expandCommit(
        _ commit: Commit,
        expansionsByFile: [Int: FileContextExpansionState] = [:],
        cachedLinesByPath: [String: CachedFileLines] = [:],
        contextExpansionEnabled: Bool = false,
        loadingGaps: Set<ContextGapTarget> = [],
        markExpandedNonAnswerable: Bool = false,
        step: Int = defaultStep,
        autoBridgeMargin: Int = autoBridgeMargin
    ) -> ExpandedCommitResult {
        var expandedFiles: [DiffFile] = []
        var leadingByFile: [[HunkContextControl?]] = []
        var trailingByFile: [HunkContextControl?] = []
        var trailingTextByFile: [String?] = []

        expandedFiles.reserveCapacity(commit.files.count)
        leadingByFile.reserveCapacity(commit.files.count)
        trailingByFile.reserveCapacity(commit.files.count)
        trailingTextByFile.reserveCapacity(commit.files.count)

        for (fi, file) in commit.files.enumerated() {
            let exp = expansionsByFile[fi] ?? FileContextExpansionState()
            let cached = cachedLinesByPath[file.path]
            let res = expandFile(
                file,
                fileIndex: fi,
                expansion: exp,
                cachedLines: cached,
                contextExpansionEnabled: contextExpansionEnabled,
                loadingGaps: loadingGaps,
                markExpandedNonAnswerable: markExpandedNonAnswerable,
                step: step,
                autoBridgeMargin: autoBridgeMargin
            )
            expandedFiles.append(res.file)
            leadingByFile.append(res.hunkLeadingControls)
            trailingByFile.append(res.trailingControl)
            trailingTextByFile.append(res.trailingHeaderText)
        }

        let expandedCommit = Commit(
            sha: commit.sha,
            shortSha: commit.shortSha,
            subject: commit.subject,
            body: commit.body,
            author: commit.author,
            authoredAt: commit.authoredAt,
            files: expandedFiles
        )
        return ExpandedCommitResult(
            commit: expandedCommit,
            hunkLeadingControlsByFile: leadingByFile,
            trailingControlsByFile: trailingByFile,
            trailingHeaderTextByFile: trailingTextByFile
        )
    }
}
