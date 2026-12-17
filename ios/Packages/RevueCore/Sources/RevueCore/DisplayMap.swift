import Foundation

public enum RowKind: Equatable, Sendable {
    case commitHeader
    case commitBody
    case fileHeader(fileIndex: Int)
    case hunkHeader(fileIndex: Int, hunkIndex: Int)
    case code(fileIndex: Int, hunkIndex: Int, lineIndex: Int, diffKind: String)
}

public struct RenderToken: Equatable, Hashable, Sendable {
    public let id: String
    public let rowIndex: Int
    public let startCol: Int
    public let endCol: Int
    public let text: String
    public let spanKind: String
    public let answerable: Bool
    public let hasNonASCII: Bool
    public let fileIndex: Int
    public let lineNo: Int
    public let sourceCharStart: Int
    public let sourceCharEnd: Int

    public init(
        id: String,
        rowIndex: Int,
        startCol: Int,
        endCol: Int,
        text: String,
        spanKind: String,
        answerable: Bool,
        hasNonASCII: Bool,
        fileIndex: Int,
        lineNo: Int,
        sourceCharStart: Int,
        sourceCharEnd: Int
    ) {
        self.id = id
        self.rowIndex = rowIndex
        self.startCol = startCol
        self.endCol = endCol
        self.text = text
        self.spanKind = spanKind
        self.answerable = answerable
        self.hasNonASCII = hasNonASCII
        self.fileIndex = fileIndex
        self.lineNo = lineNo
        self.sourceCharStart = sourceCharStart
        self.sourceCharEnd = sourceCharEnd
    }
}

public enum RowDisclosure: Equatable, Sendable {
    case none
    case expanded
    case collapsed(hiddenLines: Int, hiddenHunks: Int)
}

public struct FileSection: Equatable, Sendable {
    public let fileIndex: Int
    public let path: String
    public let headerRowIndex: Int
    public let endRowIndexExclusive: Int
    public let collapsible: Bool

    public init(fileIndex: Int, path: String, headerRowIndex: Int, endRowIndexExclusive: Int, collapsible: Bool) {
        self.fileIndex = fileIndex
        self.path = path
        self.headerRowIndex = headerRowIndex
        self.endRowIndexExclusive = endRowIndexExclusive
        self.collapsible = collapsible
    }
}

/// One commit-pair section inside a `git range-diff` DisplayMap (e.g. `1: abc ! 1: def Subject`).
public struct RangeDiffPairSection: Equatable, Sendable {
    public let pairIndex: Int
    public let headerRowIndex: Int
    public let endRowIndexExclusive: Int
    public let title: String
    public let marker: String
    public let subject: String
    public let fileIndices: [Int]

    public init(
        pairIndex: Int,
        headerRowIndex: Int,
        endRowIndexExclusive: Int,
        title: String,
        marker: String,
        subject: String,
        fileIndices: [Int]
    ) {
        self.pairIndex = pairIndex
        self.headerRowIndex = headerRowIndex
        self.endRowIndexExclusive = endRowIndexExclusive
        self.title = title
        self.marker = marker
        self.subject = subject
        self.fileIndices = fileIndices
    }
}

/// Metadata for one `## <file>` section inside a `git range-diff` DisplayMap.
public struct RangeDiffFileSectionMeta: Equatable, Sendable {
    public let fileIndex: Int
    public let pairIndex: Int?
    public let pairTitle: String
    public let displayPath: String
    public let change: String
    public let addedLines: Int
    public let deletedLines: Int

    public init(
        fileIndex: Int,
        pairIndex: Int?,
        pairTitle: String,
        displayPath: String,
        change: String,
        addedLines: Int,
        deletedLines: Int
    ) {
        self.fileIndex = fileIndex
        self.pairIndex = pairIndex
        self.pairTitle = pairTitle
        self.displayPath = displayPath
        self.change = change
        self.addedLines = addedLines
        self.deletedLines = deletedLines
    }
}

public struct StickyFileHeaderLayout: Equatable, Sendable {
    public let rowIndex: Int
    public let fileIndex: Int
    /// Content-space top Y coordinate where the sticky header should be placed.
    public let topY: Double
    public let heightPt: Double

    public init(rowIndex: Int, fileIndex: Int, topY: Double, heightPt: Double) {
        self.rowIndex = rowIndex
        self.fileIndex = fileIndex
        self.topY = topY
        self.heightPt = heightPt
    }
}

public struct DisplayRow: Equatable, Sendable {
    public let index: Int
    public let kind: RowKind
    public let oldNo: Int?
    public let newNo: Int?
    public let isWrappedContinuation: Bool
    public let text: String
    public let heightPt: Double
    public let tokens: [RenderToken]
    public let hasEscapedInvisible: Bool
    public let disclosure: RowDisclosure
    public let contextControl: HunkContextControl?
    /// 1-based logical commit message line number for editable commit subject/body rows (nil for code/headers/range-diff).
    public let commitMessageLine: Int?

    public init(
        index: Int,
        kind: RowKind,
        oldNo: Int?,
        newNo: Int?,
        isWrappedContinuation: Bool,
        text: String,
        heightPt: Double,
        tokens: [RenderToken],
        hasEscapedInvisible: Bool,
        disclosure: RowDisclosure = .none,
        contextControl: HunkContextControl? = nil,
        commitMessageLine: Int? = nil
    ) {
        self.index = index
        self.kind = kind
        self.oldNo = oldNo
        self.newNo = newNo
        self.isWrappedContinuation = isWrappedContinuation
        self.text = text
        self.heightPt = heightPt
        self.tokens = tokens
        self.hasEscapedInvisible = hasEscapedInvisible
        self.disclosure = disclosure
        self.contextControl = contextControl
        self.commitMessageLine = commitMessageLine
    }
}

public struct GridMetrics: Equatable, Sendable {
    public let columns: Int
    public let cellWidthPt: Double
    public let rowHeightPt: Double
    public let fontSizePt: Double
    public let tabWidth: Int

    public init(
        codeWidthPt: Double,
        fontSizePt: Int,
        tabWidth: Int,
        narrowFont: Bool = true,
        measuredCellWidthPt: Double? = nil
    ) {
        self.fontSizePt = Double(fontSizePt)
        if let measured = measuredCellWidthPt, measured > 0 {
            self.cellWidthPt = max(1.0, measured)
        } else {
            // Iosevka Fixed is half an em wide; standard monospace is ~0.6 em.
            let ratio = narrowFont ? 0.5 : 0.6
            self.cellWidthPt = max(1.0, (Double(fontSizePt) * ratio * 2.0).rounded() / 2.0)
        }
        self.rowHeightPt = (Double(fontSizePt) * 1.46).rounded()
        self.columns = max(20, Int(floor(codeWidthPt / self.cellWidthPt)))
        self.tabWidth = max(1, tabWidth)
    }
}

/// DisplayMap flattens a Commit into wrapped monospace DisplayRows with O(1) prefix-sum heights.
public struct DisplayMap: Sendable {
    public let commitSHA: String
    public let metrics: GridMetrics
    public let rows: [DisplayRow]
    /// prefixY[i] is the top Y coordinate of row i; prefixY[rows.count] is total content height.
    public let prefixY: [Double]
    /// File indices currently collapsed in this DisplayMap (filtered to collapsible files).
    public let collapsedFiles: Set<Int>
    /// File indices in this DisplayMap that have diff body rows and can be collapsed/expanded.
    public let collapsibleFileIndices: Set<Int>
    /// Ordered file header sections in `rows` for O(log F) header lookups and sticky header layout.
    public let fileSections: [FileSection]
    /// Ordered commit-pair sections extracted when built via `buildRangeDiff`.
    public let rangeDiffPairs: [RangeDiffPairSection]
    /// Ordered metadata for `## <file>` banners extracted when built via `buildRangeDiff`.
    public let rangeDiffFileMeta: [RangeDiffFileSectionMeta]

    public init(
        commitSHA: String,
        metrics: GridMetrics,
        rows: [DisplayRow],
        prefixY: [Double],
        collapsedFiles: Set<Int>,
        collapsibleFileIndices: Set<Int>,
        fileSections: [FileSection],
        rangeDiffPairs: [RangeDiffPairSection] = [],
        rangeDiffFileMeta: [RangeDiffFileSectionMeta] = []
    ) {
        self.commitSHA = commitSHA
        self.metrics = metrics
        self.rows = rows
        self.prefixY = prefixY
        self.collapsedFiles = collapsedFiles
        self.collapsibleFileIndices = collapsibleFileIndices
        self.fileSections = fileSections
        self.rangeDiffPairs = rangeDiffPairs
        self.rangeDiffFileMeta = rangeDiffFileMeta
    }

    public var totalHeightPt: Double { prefixY.last ?? 0 }
    public var contentHeightPt: Double { totalHeightPt + 160 }

    public static func build(
        expanded: ExpandedCommitResult,
        metrics: GridMetrics,
        cacheKey: String? = nil,
        collapsedFiles: Set<Int> = []
    ) -> DisplayMap {
        build(
            commit: expanded.commit,
            metrics: metrics,
            cacheKey: cacheKey,
            collapsedFiles: collapsedFiles,
            hunkLeadingControlsByFile: expanded.hunkLeadingControlsByFile,
            trailingControlsByFile: expanded.trailingControlsByFile,
            trailingHeaderTextByFile: expanded.trailingHeaderTextByFile
        )
    }

    public static func build(
        commit: Commit,
        metrics: GridMetrics,
        cacheKey: String? = nil,
        collapsedFiles: Set<Int> = [],
        hunkLeadingControlsByFile: [[HunkContextControl?]]? = nil,
        trailingControlsByFile: [HunkContextControl?]? = nil,
        trailingHeaderTextByFile: [String?]? = nil
    ) -> DisplayMap {
        var rows: [DisplayRow] = []
        var prefixY: [Double] = [0]
        var collapsibleIndices: Set<Int> = []
        var effectiveCollapsed: Set<Int> = []
        var fileSections: [FileSection] = []

        func appendRow(
            kind: RowKind,
            oldNo: Int? = nil,
            newNo: Int? = nil,
            isWrapped: Bool = false,
            text: String,
            heightPt: Double? = nil,
            tokens: [RenderToken] = [],
            escapedInvisible: Bool = false,
            disclosure: RowDisclosure = .none,
            contextControl: HunkContextControl? = nil,
            commitMessageLine: Int? = nil
        ) {
            let h = heightPt ?? metrics.rowHeightPt
            let idx = rows.count
            rows.append(DisplayRow(
                index: idx,
                kind: kind,
                oldNo: oldNo,
                newNo: newNo,
                isWrappedContinuation: isWrapped,
                text: text,
                heightPt: h,
                tokens: tokens,
                hasEscapedInvisible: escapedInvisible,
                disclosure: disclosure,
                contextControl: contextControl,
                commitMessageLine: commitMessageLine
            ))
            prefixY.append((prefixY.last ?? 0) + h)
        }

        // Commit subject & body
        appendRow(
            kind: .commitHeader,
            text: "\(commit.shortSha)  \(commit.subject)",
            heightPt: metrics.rowHeightPt * 1.5,
            commitMessageLine: 1
        )
        if !commit.body.isEmpty {
            for (bodyIdx, rawLine) in commit.body.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let sanitized = sanitizeVisible(String(rawLine))
                let wrapped = wrapPlainText(sanitized.text, maxColumns: metrics.columns)
                let msgLineNo = bodyIdx + 3 // Line 1 = subject, line 2 = blank separator, line 3+ = body
                for (segIdx, seg) in wrapped.enumerated() {
                    appendRow(
                        kind: .commitBody,
                        isWrapped: segIdx > 0,
                        text: seg,
                        escapedInvisible: sanitized.hadInvisible,
                        commitMessageLine: msgLineNo
                    )
                }
            }
        }

        // Files & hunks
        let fileHeaderHeight = max(36.0, metrics.rowHeightPt * 1.5)
        for (fi, file) in commit.files.enumerated() {
            var header = "\(file.change.uppercased())  \(file.path)  (+\(file.added) -\(file.deleted))"
            if let old = file.oldPath, !old.isEmpty, old != file.path {
                header = "\(file.change.uppercased())  \(old) -> \(file.path)  (+\(file.added) -\(file.deleted))"
            }

            let isCollapsible = !file.hunks.isEmpty
            let isCollapsed = isCollapsible && collapsedFiles.contains(fi)
            if isCollapsible {
                collapsibleIndices.insert(fi)
            }
            if isCollapsed {
                effectiveCollapsed.insert(fi)
            }

            let disclosure: RowDisclosure
            if !isCollapsible {
                disclosure = .none
            } else if isCollapsed {
                let totalLines = file.hunks.reduce(0) { $0 + $1.lines.count }
                disclosure = .collapsed(hiddenLines: totalLines, hiddenHunks: file.hunks.count)
            } else {
                disclosure = .expanded
            }

            let headerRowIdx = rows.count
            appendRow(
                kind: .fileHeader(fileIndex: fi),
                text: header,
                heightPt: fileHeaderHeight,
                disclosure: disclosure
            )

            if !isCollapsed {
                let expandableHunkHeight = max(28.0, metrics.rowHeightPt * 1.35)
                let plainHunkHeight = metrics.rowHeightPt * 1.25
                let fileLeadingControls: [HunkContextControl?]? = (hunkLeadingControlsByFile != nil && fi < hunkLeadingControlsByFile!.count)
                    ? hunkLeadingControlsByFile![fi]
                    : nil

                for (hi, hunk) in file.hunks.enumerated() {
                    let sectionText = hunk.section.map { $0.isEmpty ? "" : "  \($0)" } ?? ""
                    let hunkTitle = "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@\(sectionText)"
                    let leadingControl: HunkContextControl? = (fileLeadingControls != nil && hi < fileLeadingControls!.count)
                        ? fileLeadingControls![hi]
                        : nil
                    appendRow(
                        kind: .hunkHeader(fileIndex: fi, hunkIndex: hi),
                        text: hunkTitle,
                        heightPt: (leadingControl != nil) ? expandableHunkHeight : plainHunkHeight,
                        contextControl: leadingControl
                    )

                    for (li, line) in hunk.lines.enumerated() {
                        let wrapped = layoutCodeLine(
                            line: line,
                            fileIndex: fi,
                            hunkIndex: hi,
                            lineIndex: li,
                            baseRowIndex: rows.count,
                            metrics: metrics
                        )
                        for item in wrapped {
                            appendRow(
                                kind: .code(fileIndex: fi, hunkIndex: hi, lineIndex: li, diffKind: line.kind),
                                oldNo: item.isWrapped ? nil : line.oldNo,
                                newNo: item.isWrapped ? nil : line.newNo,
                                isWrapped: item.isWrapped,
                                text: item.text,
                                tokens: item.tokens,
                                escapedInvisible: item.hadInvisible
                            )
                        }
                    }
                }

                if let trailingControls = trailingControlsByFile,
                   fi < trailingControls.count,
                   let trailingCtrl = trailingControls[fi] {
                    let trailingText: String
                    if let texts = trailingHeaderTextByFile, fi < texts.count, let t = texts[fi], !t.isEmpty {
                        trailingText = t
                    } else {
                        trailingText = "@@ ... @@  more context below"
                    }
                    appendRow(
                        kind: .hunkHeader(fileIndex: fi, hunkIndex: file.hunks.count),
                        text: trailingText,
                        heightPt: expandableHunkHeight,
                        contextControl: trailingCtrl
                    )
                }
            }

            fileSections.append(FileSection(
                fileIndex: fi,
                path: file.path,
                headerRowIndex: headerRowIdx,
                endRowIndexExclusive: rows.count,
                collapsible: isCollapsible
            ))
        }

        return DisplayMap(
            commitSHA: cacheKey ?? commit.sha,
            metrics: metrics,
            rows: rows,
            prefixY: prefixY,
            collapsedFiles: effectiveCollapsed,
            collapsibleFileIndices: collapsibleIndices,
            fileSections: fileSections
        )
    }

    public func rowTopY(_ rowIndex: Int) -> Double {
        guard rowIndex >= 0 && rowIndex < rows.count else { return 0 }
        return prefixY[rowIndex]
    }

    public func rowIndex(atY y: Double) -> Int? {
        guard !rows.isEmpty else { return nil }
        if y < 0 { return 0 }
        if y >= totalHeightPt { return rows.count - 1 }
        var lo = 0
        var hi = rows.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let top = prefixY[mid]
            let bot = prefixY[mid + 1]
            if y < top {
                hi = mid - 1
            } else if y >= bot {
                lo = mid + 1
            } else {
                return mid
            }
        }
        return max(0, min(rows.count - 1, lo))
    }

    /// Returns the row index only when `y` falls strictly within `[0, totalHeightPt)`.
    /// Does not clamp taps above the first row or in blank padding below the last row.
    public func exactRowIndex(atY y: Double) -> Int? {
        guard !rows.isEmpty, y >= 0, y < totalHeightPt else { return nil }
        return rowIndex(atY: y)
    }

    public func visibleRowRange(minY: Double, maxY: Double) -> Range<Int> {
        guard !rows.isEmpty else { return 0..<0 }
        let start = rowIndex(atY: max(0, minY)) ?? 0
        let end = rowIndex(atY: max(0, maxY)) ?? (rows.count - 1)
        return start..<min(rows.count, end + 1)
    }

    /// Builds a DisplayMap for a whole file (used by `Go` dive and `View: Whole File`).
    public static func buildWholeFile(file: FileContent, metrics: GridMetrics) -> DisplayMap {
        var rows: [DisplayRow] = []
        var prefixY: [Double] = [0]

        func appendRow(
            kind: RowKind,
            oldNo: Int? = nil,
            newNo: Int? = nil,
            isWrapped: Bool = false,
            text: String,
            heightPt: Double? = nil,
            tokens: [RenderToken] = [],
            escapedInvisible: Bool = false
        ) {
            let h = heightPt ?? metrics.rowHeightPt
            let idx = rows.count
            rows.append(DisplayRow(
                index: idx,
                kind: kind,
                oldNo: oldNo,
                newNo: newNo,
                isWrappedContinuation: isWrapped,
                text: text,
                heightPt: h,
                tokens: tokens,
                hasEscapedInvisible: escapedInvisible
            ))
            prefixY.append((prefixY.last ?? 0) + h)
        }

        appendRow(
            kind: .fileHeader(fileIndex: 0),
            text: "FILE  \(file.path)  @ \(String(file.sha.prefix(10)))  (\(file.lines.count) lines)",
            heightPt: metrics.rowHeightPt * 1.45
        )
        for (li, line) in file.lines.enumerated() {
            let wrapped = layoutCodeLine(
                line: line,
                fileIndex: 0,
                hunkIndex: 0,
                lineIndex: li,
                baseRowIndex: rows.count,
                metrics: metrics
            )
            for item in wrapped {
                appendRow(
                    kind: .code(fileIndex: 0, hunkIndex: 0, lineIndex: li, diffKind: "context"),
                    oldNo: item.isWrapped ? nil : line.oldNo,
                    newNo: item.isWrapped ? nil : line.newNo,
                    isWrapped: item.isWrapped,
                    text: item.text,
                    tokens: item.tokens,
                    escapedInvisible: item.hadInvisible
                )
            }
        }
        return DisplayMap(
            commitSHA: "\(file.sha):\(file.path)",
            metrics: metrics,
            rows: rows,
            prefixY: prefixY,
            collapsedFiles: [],
            collapsibleFileIndices: [],
            fileSections: []
        )
    }

    /// Builds a DisplayMap for plain `git range-diff` text with add/del/header row styling and collapsible file banners.
    public static func buildRangeDiff(
        title: String,
        subtitle: String,
        text: String,
        metrics: GridMetrics,
        cacheKey: String,
        collapsedFiles: Set<Int> = []
    ) -> DisplayMap {
        var rows: [DisplayRow] = []
        var prefixY: [Double] = [0]
        var collapsibleIndices: Set<Int> = []
        var effectiveCollapsed: Set<Int> = []
        var fileSections: [FileSection] = []

        func appendRow(
            kind: RowKind,
            lineNo: Int? = nil,
            isWrapped: Bool = false,
            text: String,
            heightPt: Double? = nil,
            escapedInvisible: Bool = false,
            disclosure: RowDisclosure = .none
        ) {
            let h = heightPt ?? metrics.rowHeightPt
            let idx = rows.count
            rows.append(DisplayRow(
                index: idx,
                kind: kind,
                oldNo: nil,
                newNo: lineNo,
                isWrappedContinuation: isWrapped,
                text: text,
                heightPt: h,
                tokens: [],
                hasEscapedInvisible: escapedInvisible,
                disclosure: disclosure
            ))
            prefixY.append((prefixY.last ?? 0) + h)
        }

        appendRow(kind: .commitHeader, text: title, heightPt: metrics.rowHeightPt * 1.5)
        if !subtitle.isEmpty {
            let san = sanitizeVisible(subtitle)
            for seg in wrapPlainText(san.text, maxColumns: metrics.columns) {
                appendRow(kind: .commitBody, text: seg, escapedInvisible: san.hadInvisible)
            }
        }

        let bodyText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if bodyText.isEmpty {
            appendRow(kind: .commitBody, text: "(No git range-diff output available for this comparison.)")
            return DisplayMap(
                commitSHA: cacheKey,
                metrics: metrics,
                rows: rows,
                prefixY: prefixY,
                collapsedFiles: [],
                collapsibleFileIndices: [],
                fileSections: []
            )
        }

        struct ClassifiedLine {
            let rawIdx: Int
            let text: String
            let trimmed: String
            let hadInvisible: Bool
            let isPairHeader: Bool
            let isFileBanner: Bool
            let isHunk: Bool
            let isAdd: Bool
            let isDel: Bool
        }

        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let classified: [ClassifiedLine] = rawLines.enumerated().map { idx, rawSub in
            let san = sanitizeVisible(String(rawSub))
            let trimmed = san.text.trimmingCharacters(in: .whitespaces)
            let isIndentedBody = san.text.hasPrefix("    ")
            return ClassifiedLine(
                rawIdx: idx,
                text: san.text,
                trimmed: trimmed,
                hadInvisible: san.hadInvisible,
                isPairHeader: !isIndentedBody && !trimmed.isEmpty,
                isFileBanner: isIndentedBody && trimmed.hasPrefix("## "),
                isHunk: trimmed.hasPrefix("@@ "),
                isAdd: isIndentedBody && san.text.dropFirst(4).hasPrefix("+"),
                isDel: isIndentedBody && san.text.dropFirst(4).hasPrefix("-")
            )
        }

        let fileHeaderHeight = max(36.0, metrics.rowHeightPt * 1.45)
        var nextFileIndex = 0
        var activeFileIndex: Int? = nil
        var activeSectionHeaderIdx: Int? = nil
        var activeSectionCollapsible = false
        var activeFileCollapsed = false
        var activeHunkIndex = 0

        var rangeDiffPairs: [RangeDiffPairSection] = []
        var rangeDiffFileMeta: [RangeDiffFileSectionMeta] = []
        var activePairIndex: Int? = nil
        var activePairHeaderIdx: Int? = nil
        var activePairTitle: String = ""
        var activePairMarker: String = ""
        var activePairSubject: String = ""
        var activePairFileIndices: [Int] = []

        func closeActiveFileSectionIfNeeded() {
            if let fi = activeFileIndex, let headerIdx = activeSectionHeaderIdx {
                fileSections.append(FileSection(
                    fileIndex: fi,
                    path: rangeDiffFileMeta[fi].displayPath,
                    headerRowIndex: headerIdx,
                    endRowIndexExclusive: rows.count,
                    collapsible: activeSectionCollapsible
                ))
            }
            activeFileIndex = nil
            activeSectionHeaderIdx = nil
            activeSectionCollapsible = false
            activeFileCollapsed = false
            activeHunkIndex = 0
        }

        func closeActivePairSectionIfNeeded() {
            if let pi = activePairIndex, let headerIdx = activePairHeaderIdx {
                rangeDiffPairs.append(RangeDiffPairSection(
                    pairIndex: pi,
                    headerRowIndex: headerIdx,
                    endRowIndexExclusive: rows.count,
                    title: activePairTitle,
                    marker: activePairMarker,
                    subject: activePairSubject,
                    fileIndices: activePairFileIndices
                ))
            }
            activePairIndex = nil
            activePairHeaderIdx = nil
            activePairTitle = ""
            activePairMarker = ""
            activePairSubject = ""
            activePairFileIndices = []
        }

        for i in 0..<classified.count {
            let item = classified[i]

            if item.isPairHeader {
                closeActiveFileSectionIfNeeded()
                closeActivePairSectionIfNeeded()
                let pairHeaderRowIdx = rows.count
                let parsedPair = parseRangeDiffPairHeader(item.text)
                activePairIndex = rangeDiffPairs.count
                activePairHeaderIdx = pairHeaderRowIdx
                activePairTitle = item.trimmed
                activePairMarker = parsedPair.marker
                activePairSubject = parsedPair.subject
                activePairFileIndices = []

                let wrapped = wrapPlainText(item.text, maxColumns: metrics.columns)
                for (wi, seg) in wrapped.enumerated() {
                    appendRow(
                        kind: .commitHeader,
                        lineNo: wi == 0 ? (item.rawIdx + 1) : nil,
                        isWrapped: wi > 0,
                        text: seg,
                        heightPt: (wi == 0) ? metrics.rowHeightPt * 1.35 : nil,
                        escapedInvisible: item.hadInvisible
                    )
                }
                continue
            }

            if item.isFileBanner {
                closeActiveFileSectionIfNeeded()
                let fi = nextFileIndex
                nextFileIndex += 1

                var hiddenBodyLines = 0
                var hiddenHunks = 0
                var addedLines = 0
                var deletedLines = 0
                var j = i + 1
                while j < classified.count && !classified[j].isPairHeader && !classified[j].isFileBanner {
                    if classified[j].isHunk {
                        hiddenHunks += 1
                    } else if classified[j].text.hasPrefix("    ") || !classified[j].trimmed.isEmpty {
                        hiddenBodyLines += 1
                        if classified[j].isAdd {
                            addedLines += 1
                        } else if classified[j].isDel {
                            deletedLines += 1
                        }
                    }
                    j += 1
                }
                let totalSectionItems = hiddenBodyLines + hiddenHunks
                let isCollapsible = totalSectionItems > 0
                let isCollapsed = isCollapsible && collapsedFiles.contains(fi)
                if isCollapsible {
                    collapsibleIndices.insert(fi)
                }
                if isCollapsed {
                    effectiveCollapsed.insert(fi)
                }

                let parsedBanner = parseRangeDiffFileBanner(item.trimmed)
                if activePairIndex != nil {
                    activePairFileIndices.append(fi)
                }
                rangeDiffFileMeta.append(RangeDiffFileSectionMeta(
                    fileIndex: fi,
                    pairIndex: activePairIndex,
                    pairTitle: activePairSubject.isEmpty ? activePairTitle : activePairSubject,
                    displayPath: parsedBanner.path,
                    change: parsedBanner.change,
                    addedLines: addedLines,
                    deletedLines: deletedLines
                ))

                let disclosure: RowDisclosure
                if !isCollapsible {
                    disclosure = .none
                } else if isCollapsed {
                    disclosure = .collapsed(hiddenLines: hiddenBodyLines > 0 ? hiddenBodyLines : totalSectionItems, hiddenHunks: hiddenHunks)
                } else {
                    disclosure = .expanded
                }

                let headerIdx = rows.count
                appendRow(
                    kind: .fileHeader(fileIndex: fi),
                    lineNo: nil,
                    isWrapped: false,
                    text: item.trimmed,
                    heightPt: fileHeaderHeight,
                    escapedInvisible: item.hadInvisible,
                    disclosure: disclosure
                )
                activeFileIndex = fi
                activeSectionHeaderIdx = headerIdx
                activeSectionCollapsible = isCollapsible
                activeFileCollapsed = isCollapsed
                activeHunkIndex = 0
                continue
            }

            if activeFileCollapsed {
                continue
            }

            let ownerFile = activeFileIndex ?? -1
            let wrapped = wrapPlainText(item.text, maxColumns: metrics.columns)
            let hunkIdxForRow = activeHunkIndex
            if item.isHunk {
                activeHunkIndex += 1
            }
            for (wi, seg) in wrapped.enumerated() {
                let rowKind: RowKind
                let height: Double?
                if item.isHunk {
                    rowKind = .hunkHeader(fileIndex: ownerFile, hunkIndex: hunkIdxForRow)
                    height = (wi == 0) ? metrics.rowHeightPt * 1.2 : nil
                } else if item.isAdd {
                    rowKind = .code(fileIndex: ownerFile, hunkIndex: max(0, activeHunkIndex - 1), lineIndex: item.rawIdx, diffKind: "add")
                    height = nil
                } else if item.isDel {
                    rowKind = .code(fileIndex: ownerFile, hunkIndex: max(0, activeHunkIndex - 1), lineIndex: item.rawIdx, diffKind: "del")
                    height = nil
                } else {
                    rowKind = .code(fileIndex: ownerFile, hunkIndex: max(0, activeHunkIndex - 1), lineIndex: item.rawIdx, diffKind: "context")
                    height = nil
                }
                appendRow(
                    kind: rowKind,
                    lineNo: wi == 0 ? (item.rawIdx + 1) : nil,
                    isWrapped: wi > 0,
                    text: seg,
                    heightPt: height,
                    escapedInvisible: item.hadInvisible
                )
            }
        }
        closeActiveFileSectionIfNeeded()
        closeActivePairSectionIfNeeded()

        return DisplayMap(
            commitSHA: cacheKey,
            metrics: metrics,
            rows: rows,
            prefixY: prefixY,
            collapsedFiles: effectiveCollapsed,
            collapsibleFileIndices: collapsibleIndices,
            fileSections: fileSections,
            rangeDiffPairs: rangeDiffPairs,
            rangeDiffFileMeta: rangeDiffFileMeta
        )
    }

    private static func parseRangeDiffPairHeader(_ raw: String) -> (marker: String, subject: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        var idx = trimmed.startIndex
        var tokens: [(text: String, endIndex: String.Index)] = []
        while idx < trimmed.endIndex && tokens.count < 5 {
            while idx < trimmed.endIndex && trimmed[idx].isWhitespace {
                idx = trimmed.index(after: idx)
            }
            guard idx < trimmed.endIndex else { break }
            let start = idx
            while idx < trimmed.endIndex && !trimmed[idx].isWhitespace {
                idx = trimmed.index(after: idx)
            }
            tokens.append((String(trimmed[start..<idx]), idx))
        }
        if tokens.count == 5,
           ["=", "!", "<", ">"].contains(tokens[2].text),
           tokens[0].text.hasSuffix(":"),
           tokens[3].text.hasSuffix(":") {
            let remainder = trimmed[tokens[4].endIndex...].trimmingCharacters(in: .whitespaces)
            return (tokens[2].text, remainder)
        }
        return ("", trimmed)
    }

    private static func parseRangeDiffFileBanner(_ trimmed: String) -> (path: String, change: String) {
        var inner = trimmed
        if inner.hasPrefix("## ") {
            inner = String(inner.dropFirst(3))
        }
        if inner.hasSuffix(" ##") {
            inner = String(inner.dropLast(3))
        } else if inner.hasSuffix("##") {
            inner = String(inner.dropLast(2))
        }
        inner = inner.trimmingCharacters(in: .whitespaces)

        if inner.hasSuffix(" (new)") {
            return (String(inner.dropLast(6)).trimmingCharacters(in: .whitespaces), "added")
        }
        if inner.hasSuffix(" (deleted)") {
            return (String(inner.dropLast(10)).trimmingCharacters(in: .whitespaces), "deleted")
        }
        if inner.contains(" => ") {
            return (inner, "renamed")
        }
        if inner.caseInsensitiveCompare("Metadata") == .orderedSame ||
            inner.caseInsensitiveCompare("Commit message") == .orderedSame {
            return (inner, "meta")
        }
        return (inner, "modified")
    }

    /// Returns the file index associated with `rowIndex`, if the row belongs to a file section.
    public func fileIndex(forRowIndex rowIndex: Int) -> Int? {
        guard rowIndex >= 0 && rowIndex < rows.count else { return nil }
        switch rows[rowIndex].kind {
        case let .fileHeader(fi), let .hunkHeader(fi, _), let .code(fi, _, _, _):
            return fi >= 0 ? fi : nil
        case .commitHeader, .commitBody:
            return nil
        }
    }

    /// Returns the display row index of the `.fileHeader` for `fileIndex`, if present.
    public func fileHeaderRowIndex(forFileIndex fileIndex: Int) -> Int? {
        var lo = 0
        var hi = fileSections.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let cur = fileSections[mid].fileIndex
            if cur == fileIndex {
                return fileSections[mid].headerRowIndex
            } else if cur < fileIndex {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return nil
    }

    /// Returns the top content Y coordinate of the `.fileHeader` for `fileIndex`, if present.
    public func fileHeaderTopY(forFileIndex fileIndex: Int) -> Double? {
        guard let idx = fileHeaderRowIndex(forFileIndex: fileIndex) else { return nil }
        return rowTopY(idx)
    }

    /// Returns the 0-based position in `fileSections` currently at or above `y + 24pt` (clamped to `0` above the first file).
    /// Useful for stepping `< 1/N >` across files in Net Diff mode.
    public func activeFileSectionPosition(atY y: Double) -> Int? {
        guard !fileSections.isEmpty else { return nil }
        let probeY = max(0, y) + 24.0
        var lo = 0
        var hi = fileSections.count - 1
        var best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            let topY = prefixY[fileSections[mid].headerRowIndex]
            if topY <= probeY {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best
    }

    /// Returns the top content Y coordinate of the Range-Diff commit pair header at `pairIndex`.
    public func rangeDiffPairTopY(forPairIndex pairIndex: Int) -> Double? {
        guard pairIndex >= 0 && pairIndex < rangeDiffPairs.count else { return nil }
        return rowTopY(rangeDiffPairs[pairIndex].headerRowIndex)
    }

    /// Returns the 0-based position in `rangeDiffPairs` currently at or above `y + 24pt` (clamped to `0` above the first pair).
    public func activeRangeDiffPairPosition(atY y: Double) -> Int? {
        guard !rangeDiffPairs.isEmpty else { return nil }
        let probeY = max(0, y) + 24.0
        var lo = 0
        var hi = rangeDiffPairs.count - 1
        var best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            let topY = prefixY[rangeDiffPairs[mid].headerRowIndex]
            if topY <= probeY {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best
    }

    /// Computes the sticky file header pinned at the top of the viewport while scrolled inside an expanded diff file.
    /// Returns `nil` when at/above the file header, when the file is collapsed, or outside a collapsible file section.
    public func stickyFileHeader(forScrollY scrollY: Double) -> StickyFileHeaderLayout? {
        guard scrollY > 0.5, !fileSections.isEmpty else { return nil }
        var lo = 0
        var hi = fileSections.count - 1
        var candidate: FileSection?
        while lo <= hi {
            let mid = (lo + hi) / 2
            let section = fileSections[mid]
            let topY = prefixY[section.headerRowIndex]
            if topY < scrollY - 0.5 {
                candidate = section
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard let section = candidate, section.collapsible else { return nil }
        let headerRow = rows[section.headerRowIndex]
        guard headerRow.disclosure == .expanded else { return nil }

        let sectionBottomY = prefixY[section.endRowIndexExclusive]
        guard scrollY < sectionBottomY - 0.5 else { return nil }

        let headerH = headerRow.heightPt
        let stickyTopY = min(scrollY, sectionBottomY - headerH)
        return StickyFileHeaderLayout(
            rowIndex: section.headerRowIndex,
            fileIndex: section.fileIndex,
            topY: stickyTopY,
            heightPt: headerH
        )
    }

    /// Computes the target scroll offset after collapsing/expanding one or all files:
    /// - On-screen file header stays pinned at its exact screen Y under the user's finger.
    /// - Off-screen file header (collapsed via sticky header or line strip) lands cleanly at the top of the viewport.
    /// - Always clamped to `[0, maxScroll]`.
    public static func scrollYAfterCollapseChange(
        oldMap: DisplayMap,
        newMap: DisplayMap,
        oldScrollY: Double,
        viewportHeight: Double,
        anchorFileIndex: Int?
    ) -> Double {
        let maxScroll = max(0, newMap.totalHeightPt - viewportHeight)

        func anchoredScroll(forFileIndex fi: Int) -> Double? {
            guard let oldTopY = oldMap.fileHeaderTopY(forFileIndex: fi),
                  let newTopY = newMap.fileHeaderTopY(forFileIndex: fi) else {
                return nil
            }
            if oldTopY < oldScrollY - 0.5 {
                return max(0, min(maxScroll, newTopY))
            }
            let screenOffset = oldTopY - oldScrollY
            return max(0, min(maxScroll, newTopY - screenOffset))
        }

        if let fi = anchorFileIndex, let y = anchoredScroll(forFileIndex: fi) {
            return y
        }

        if oldScrollY <= 1.0 {
            return 0
        }

        if let sticky = oldMap.stickyFileHeader(forScrollY: oldScrollY),
           let y = anchoredScroll(forFileIndex: sticky.fileIndex) {
            return y
        }
        if let topRowIdx = oldMap.rowIndex(atY: oldScrollY),
           let fi = oldMap.fileIndex(forRowIndex: topRowIdx),
           let y = anchoredScroll(forFileIndex: fi) {
            return y
        }

        return max(0, min(maxScroll, oldScrollY))
    }

    /// Finds the first display row corresponding to a 1-based line number (for `Go` dive scroll landing).
    public func rowIndex(forLineNo targetLine: Int) -> Int? {
        for r in rows {
            if r.newNo == targetLine || r.oldNo == targetLine {
                return r.index
            }
        }
        return nil
    }

    /// Finds the first non-wrapped commit header/body row for 1-based commit message line `targetLine`.
    public func rowIndex(forCommitMessageLine targetLine: Int) -> Int? {
        for r in rows {
            guard !r.isWrappedContinuation else { continue }
            if r.commitMessageLine == targetLine {
                return r.index
            }
        }
        return nil
    }

    /// Finds the display row index of the expandable hunk/context row matching `target`.
    public func hunkHeaderRowIndex(for target: ContextGapTarget) -> Int? {
        rows.firstIndex(where: { $0.contextControl?.target == target })
    }

    /// Returns the expandable hunk/context DisplayRow matching `target`.
    public func hunkHeaderRow(for target: ContextGapTarget) -> DisplayRow? {
        guard let idx = hunkHeaderRowIndex(for: target) else { return nil }
        return rows[idx]
    }

    /// Finds the first non-wrapped `.code` row in `fileIndex` matching 1-based `newNo`.
    public func rowIndex(inFile fileIndex: Int, forNewLineNo targetLine: Int) -> Int? {
        for r in rows {
            guard !r.isWrappedContinuation else { continue }
            if case let .code(fi, _, _, _) = r.kind, fi == fileIndex, r.newNo == targetLine {
                return r.index
            }
        }
        return nil
    }

    /// Computes a smooth, predictable scroll offset after expanding diff hunk context:
    /// - `.up` (leading gap): keeps the `@@` row pinned under the user's finger (nudging up only if near viewport bottom)
    ///   so newly revealed context lines unfold cleanly directly below the tapped bar.
    /// - `.both` (inter-hunk gap): pins the `@@` row at its exact screen Y so upper lines expand upward and lower lines
    ///   expand downward around the user's finger; if the hunks merge cleanly, anchors to the first newly bridged line.
    /// - `.down` (trailing gap): keeps the last line above the bar steady (nudging gently if near viewport bottom)
    ///   so newly revealed lines appear immediately below.
    public static func scrollYAfterContextExpansion(
        oldMap: DisplayMap,
        newMap: DisplayMap,
        oldScrollY: Double,
        viewportHeight: Double,
        target: ContextGapTarget,
        direction: ContextGapDirection,
        anchorNewLineNo: Int?
    ) -> Double {
        let maxScroll = max(0, newMap.totalHeightPt - viewportHeight)
        guard let oldRowIdx = oldMap.hunkHeaderRowIndex(for: target) else {
            return max(0, min(maxScroll, oldScrollY))
        }
        let oldTopY = oldMap.rowTopY(oldRowIdx)
        let oldScreenY = oldTopY - oldScrollY

        switch direction {
        case .up:
            let desiredScreenY = min(oldScreenY, viewportHeight * 0.55)
            if let newRowIdx = newMap.hunkHeaderRowIndex(for: target) {
                let newTopY = newMap.rowTopY(newRowIdx)
                return max(0, min(maxScroll, newTopY - desiredScreenY))
            }
            if let hunk0Idx = newMap.rows.firstIndex(where: { $0.kind == .hunkHeader(fileIndex: target.fileIndex, hunkIndex: 0) }) {
                let newTopY = newMap.rowTopY(hunk0Idx)
                return max(0, min(maxScroll, newTopY - desiredScreenY))
            }
            return max(0, min(maxScroll, oldScrollY))

        case .both:
            if let newRowIdx = newMap.hunkHeaderRowIndex(for: target) {
                let newTopY = newMap.rowTopY(newRowIdx)
                return max(0, min(maxScroll, newTopY - oldScreenY))
            }
            if let anchorLine = anchorNewLineNo,
               let newLineRowIdx = newMap.rowIndex(inFile: target.fileIndex, forNewLineNo: anchorLine) {
                let newTopY = newMap.rowTopY(newLineRowIdx)
                let desiredScreenY = min(oldScreenY, viewportHeight * 0.55)
                return max(0, min(maxScroll, newTopY - desiredScreenY))
            }
            return max(0, min(maxScroll, oldScrollY))

        case .down:
            if let anchorLine = anchorNewLineNo,
               let newLineRowIdx = newMap.rowIndex(inFile: target.fileIndex, forNewLineNo: anchorLine) {
                let newTopY = newMap.rowTopY(newLineRowIdx)
                let desiredScreenY = min(oldScreenY, viewportHeight * 0.65)
                return max(0, min(maxScroll, newTopY - desiredScreenY))
            }
            return max(0, min(maxScroll, oldScrollY))
        }
    }

    /// File and hunk indices can change when an agent rewrites a commit.
    public static func scrollYAfterReviewReload(
        oldMap: DisplayMap,
        newMap: DisplayMap,
        oldScrollY: Double,
        readingLineY: Double,
        viewportHeight: Double
    ) -> Double {
        let maxScroll = max(0, newMap.contentHeightPt - viewportHeight)
        let fallback = max(0, min(maxScroll, oldScrollY))
        guard let index = oldMap.exactRowIndex(atY: oldScrollY + readingLineY) else { return fallback }

        let file: FileSection
        let newFile: FileSection
        if let fi = oldMap.fileIndex(forRowIndex: index),
           let matchedOld = oldMap.fileSections.first(where: { $0.fileIndex == fi }),
           let matchedNew = newMap.fileSections.filter({ $0.path == matchedOld.path }).min(by: {
               abs($0.fileIndex - fi) < abs($1.fileIndex - fi)
           }) {
            file = matchedOld
            newFile = matchedNew
        } else if oldMap.fileSections.isEmpty,
                  newMap.fileSections.isEmpty,
                  !oldMap.rows.isEmpty,
                  !newMap.rows.isEmpty,
                  case .fileHeader(0) = oldMap.rows[0].kind,
                  case .fileHeader(0) = newMap.rows[0].kind {
            file = FileSection(
                fileIndex: 0,
                path: "",
                headerRowIndex: 0,
                endRowIndexExclusive: oldMap.rows.count,
                collapsible: false
            )
            newFile = FileSection(
                fileIndex: 0,
                path: "",
                headerRowIndex: 0,
                endRowIndexExclusive: newMap.rows.count,
                collapsible: false
            )
        } else {
            return fallback
        }

        func pinnedScroll(from oldIndex: Int, to newIndex: Int) -> Double {
            let screenY = oldMap.rowTopY(oldIndex) - oldScrollY
            return max(0, min(maxScroll, newMap.rowTopY(newIndex) - screenY))
        }

        if index == file.headerRowIndex {
            return pinnedScroll(from: index, to: newFile.headerRowIndex)
        }
        let visible = oldMap.visibleRowRange(minY: oldScrollY, maxY: oldScrollY + viewportHeight)
        let oldRows = oldMap.rows[file.headerRowIndex..<file.endRowIndexExclusive]
        let newRows = newMap.rows[newFile.headerRowIndex..<newFile.endRowIndexExclusive]
        let visibleRows = visible.clamped(to: oldRows.indices)
        let visibleText = Set(oldRows[visibleRows].map(\.text))
        var oldCounts: [String: Int] = [:]
        for row in oldRows where visibleText.contains(row.text) {
            oldCounts[row.text, default: 0] += 1
        }
        let byText = Dictionary(grouping: newRows.filter { visibleText.contains($0.text) }, by: \.text)

        // An edit can leave just one occurrence of a repeated line elsewhere
        // in the file. Prefer nearby code that is unique in both revisions.
        var nearest: Double?
        for i in visibleRows.sorted(by: { abs($0 - index) < abs($1 - index) }) {
            let row = oldRows[i]
            guard case let .code(_, _, _, kind) = row.kind, !row.text.isEmpty,
                  let matches = byText[row.text] else { continue }
            let sameSide = matches.filter {
                guard case let .code(_, _, _, otherKind) = $0.kind else { return false }
                return (kind == "del") == (otherKind == "del")
            }
            if oldCounts[row.text] == 1 && sameSide.count == 1 {
                return pinnedScroll(from: i, to: sameSide[0].index)
            }
            if nearest == nil, let line = row.newNo ?? row.oldNo,
               let match = sameSide.min(by: {
                   abs(($0.newNo ?? $0.oldNo ?? 0) - line) < abs(($1.newNo ?? $1.oldNo ?? 0) - line)
               }) {
                nearest = pinnedScroll(from: i, to: match.index)
            }
        }
        if let nearest { return nearest }
        let offset = min(index - file.headerRowIndex, newRows.count - 1)
        return pinnedScroll(from: index, to: newFile.headerRowIndex + offset)
    }

    /// Captures the logical line sitting at the reading line so a font-size relayout keeps it pinned.
    public func readingLineAnchor(scrollY: Double, readingLineY: Double) -> ReadingLineAnchor? {
        guard !rows.isEmpty else { return nil }
        if scrollY <= 1.0 {
            return ReadingLineAnchor(kind: rows[0].kind, commitBodyOccurrence: 0, atTop: true, fallbackProgress: 0)
        }
        let probeY = max(0, scrollY + readingLineY)
        guard let idx = rowIndex(atY: probeY) else { return nil }
        let row = rows[idx]
        let bodyOccurrence: Int
        if row.kind == .commitBody {
            bodyOccurrence = rows[0..<idx].reduce(into: 0) { count, item in
                if item.kind == .commitBody { count += 1 }
            }
        } else {
            bodyOccurrence = 0
        }
        let progress = totalHeightPt > 0 ? max(0, min(1, probeY / totalHeightPt)) : 0
        return ReadingLineAnchor(
            kind: row.kind,
            commitBodyOccurrence: bodyOccurrence,
            atTop: false,
            fallbackProgress: progress
        )
    }

    /// Restores the scroll offset that places a previously captured reading-line anchor back at `readingLineY`.
    public func scrollY(forAnchor anchor: ReadingLineAnchor, readingLineY: Double, viewportHeight: Double) -> Double {
        guard !rows.isEmpty else { return 0 }
        let maxScroll = max(0, totalHeightPt - viewportHeight)
        if anchor.atTop {
            return 0
        }

        let matchedIndex: Int?
        if anchor.kind == .commitBody {
            var seen = 0
            var found: Int?
            var lastBody: Int?
            for row in rows where row.kind == .commitBody {
                lastBody = row.index
                if seen == anchor.commitBodyOccurrence {
                    found = row.index
                    break
                }
                seen += 1
            }
            matchedIndex = found ?? lastBody
        } else {
            matchedIndex = rows.firstIndex(where: { $0.kind == anchor.kind })
        }

        let targetAnchorY: Double
        if let idx = matchedIndex {
            targetAnchorY = rowTopY(idx)
        } else {
            targetAnchorY = anchor.fallbackProgress * totalHeightPt
        }
        return max(0, min(maxScroll, targetAnchorY - readingLineY))
    }

    /// Returns the display row index anchored by an open `PaneState`, or `nil` when closed.
    public static func paneRowIndex(_ pane: PaneState) -> Int? {
        switch pane {
        case .closed:
            return nil
        case let .token(pick):
            return pick.primary.rowIndex
        case let .line(rowIndex, _):
            return rowIndex
        }
    }

    /// Re-anchors an open `PaneState` after a `DisplayMap` rebuild (such as a text size or
    /// viewport width change) so the peek/definitions pane stays open on the same token or
    /// logical line with updated row indices and glyph rects.
    public static func reanchorPane(
        _ pane: PaneState,
        from oldMap: DisplayMap,
        to newMap: DisplayMap
    ) -> PaneState {
        switch pane {
        case .closed:
            return .closed

        case let .line(oldRowIndex, lineNo):
            guard oldRowIndex >= 0 && oldRowIndex < oldMap.rows.count else {
                return .closed
            }
            let oldRow = oldMap.rows[oldRowIndex]
            if let msgLine = oldRow.commitMessageLine {
                if let exact = newMap.rows.first(where: {
                    !$0.isWrappedContinuation && $0.commitMessageLine == msgLine && $0.kind == oldRow.kind
                }) {
                    return .line(rowIndex: exact.index, lineNo: lineNo)
                }
                if let fallback = newMap.rows.first(where: { $0.commitMessageLine == msgLine }) {
                    return .line(rowIndex: fallback.index, lineNo: lineNo)
                }
                return .closed
            }
            if let exact = newMap.rows.first(where: { !$0.isWrappedContinuation && $0.kind == oldRow.kind }) {
                return .line(rowIndex: exact.index, lineNo: lineNo)
            }
            if let fallback = newMap.rows.first(where: { $0.kind == oldRow.kind }) {
                return .line(rowIndex: fallback.index, lineNo: lineNo)
            }
            return .closed

        case let .token(pick):
            guard let newPrimary = matchToken(pick.primary, from: oldMap, to: newMap) else {
                return .closed
            }
            let newSecondary = pick.secondary
                .flatMap { matchToken($0, from: oldMap, to: newMap) }
                .flatMap { $0.id == newPrimary.id ? nil : $0 }
            let newRect = TokenPicker.glyphRect(for: newPrimary, in: newMap)
            return .token(PickResult(
                primary: newPrimary,
                secondary: newSecondary,
                primaryGlyphRect: newRect
            ))
        }
    }

    /// Computes a scroll offset after a layout rebuild that pins an on-screen open pane's
    /// target row at its prior screen Y so the definitions/peek pane stays steady while resizing.
    /// Returns `nil` when `oldPane` is closed, cannot be matched, or was scrolled off-screen.
    public static func scrollYPreservingPane(
        oldPane: PaneState,
        newPane: PaneState,
        oldMap: DisplayMap,
        newMap: DisplayMap,
        oldScrollY: Double,
        viewportHeight: Double
    ) -> Double? {
        guard let oldRowIdx = paneRowIndex(oldPane),
              let newRowIdx = paneRowIndex(newPane),
              oldRowIdx >= 0 && oldRowIdx < oldMap.rows.count,
              newRowIdx >= 0 && newRowIdx < newMap.rows.count else {
            return nil
        }
        let oldScreenY = oldMap.rowTopY(oldRowIdx) - oldScrollY
        let oldRowH = oldMap.rows[oldRowIdx].heightPt
        guard oldScreenY >= -oldRowH && oldScreenY <= viewportHeight else {
            return nil
        }
        let newTopY = newMap.rowTopY(newRowIdx)
        let maxScroll = max(0, newMap.totalHeightPt - viewportHeight)
        return max(0, min(maxScroll, newTopY - oldScreenY))
    }

    private static func matchToken(
        _ oldToken: RenderToken,
        from oldMap: DisplayMap,
        to newMap: DisplayMap
    ) -> RenderToken? {
        let candidateRows: [DisplayRow]
        if oldToken.rowIndex >= 0 && oldToken.rowIndex < oldMap.rows.count {
            let oldKind = oldMap.rows[oldToken.rowIndex].kind
            let sameKind = newMap.rows.filter { $0.kind == oldKind }
            if !sameKind.isEmpty {
                candidateRows = sameKind
            } else {
                candidateRows = newMap.rows.filter { row in
                    row.tokens.contains(where: { $0.fileIndex == oldToken.fileIndex && $0.lineNo == oldToken.lineNo })
                }
            }
        } else {
            candidateRows = newMap.rows.filter { row in
                row.tokens.contains(where: { $0.fileIndex == oldToken.fileIndex && $0.lineNo == oldToken.lineNo })
            }
        }

        let candidates = candidateRows.flatMap(\.tokens)
        guard !candidates.isEmpty else { return nil }

        if let exact = candidates.first(where: {
            $0.sourceCharStart == oldToken.sourceCharStart
                && $0.sourceCharEnd == oldToken.sourceCharEnd
                && $0.text == oldToken.text
        }) {
            return exact
        }

        if let sameStart = candidates.first(where: { $0.sourceCharStart == oldToken.sourceCharStart }) {
            return sameStart
        }

        var bestOverlapToken: RenderToken?
        var bestOverlapLen = 0
        for tok in candidates {
            let lo = max(tok.sourceCharStart, oldToken.sourceCharStart)
            let hi = min(tok.sourceCharEnd, oldToken.sourceCharEnd)
            let overlap = hi - lo
            if overlap > bestOverlapLen
                || (overlap > 0 && overlap == bestOverlapLen && tok.answerable && bestOverlapToken?.answerable == false) {
                bestOverlapLen = overlap
                bestOverlapToken = tok
            }
        }
        if let bestOverlapToken {
            return bestOverlapToken
        }

        return candidates.first(where: { $0.text == oldToken.text })
    }
}

/// Identifies the logical row sitting at the reading line across DisplayMap rebuilds.
public struct ReadingLineAnchor: Equatable, Sendable {
    public let kind: RowKind
    public let commitBodyOccurrence: Int
    public let atTop: Bool
    public let fallbackProgress: Double

    public init(kind: RowKind, commitBodyOccurrence: Int = 0, atTop: Bool = false, fallbackProgress: Double = 0) {
        self.kind = kind
        self.commitBodyOccurrence = commitBodyOccurrence
        self.atTop = atTop
        self.fallbackProgress = fallbackProgress
    }
}

private struct WrappedCodeRow {
    let text: String
    let isWrapped: Bool
    let tokens: [RenderToken]
    let hadInvisible: Bool
}

private struct ExpandedCell {
    let char: Character
    let sourceScalarIndex: Int
    let spanKind: String
    let answerable: Bool
    let isNonASCII: Bool
}

private func layoutCodeLine(
    line: DiffLine,
    fileIndex: Int,
    hunkIndex: Int,
    lineIndex: Int,
    baseRowIndex: Int,
    metrics: GridMetrics
) -> [WrappedCodeRow] {
    let scalars = Array(line.text.unicodeScalars)
    let spans = line.spans ?? []

    // Map each source unicode scalar to its Chroma span kind/answerable flag.
    var spanIdx = 0
    var cells: [ExpandedCell] = []
    cells.reserveCapacity(scalars.count + 8)
    var hadInvisible = false
    var col = 0
    var leadingIndentCols = 0
    var seenNonSpace = false

    for (i, sc) in scalars.enumerated() {
        while spanIdx < spans.count && spans[spanIdx].end <= i {
            spanIdx += 1
        }
        let activeSpan: SyntaxSpan? = (spanIdx < spans.count && spans[spanIdx].start <= i && i < spans[spanIdx].end) ? spans[spanIdx] : nil
        let kind = activeSpan?.kind ?? "plain"
        let ans = activeSpan?.isAnswerable ?? false

        if sc == "\t" {
            let spaces = metrics.tabWidth - (col % metrics.tabWidth)
            for _ in 0..<spaces {
                cells.append(ExpandedCell(char: " ", sourceScalarIndex: i, spanKind: "plain", answerable: false, isNonASCII: false))
                col += 1
                if !seenNonSpace { leadingIndentCols += 1 }
            }
        } else if isBidiOrInvisible(sc) {
            hadInvisible = true
            seenNonSpace = true
            let escaped = String(format: "[U+%04X]", sc.value)
            for ch in escaped {
                cells.append(ExpandedCell(char: ch, sourceScalarIndex: i, spanKind: "bidi_escape", answerable: false, isNonASCII: true))
                col += 1
            }
        } else {
            let ch = Character(sc)
            if !seenNonSpace {
                if sc == " " {
                    leadingIndentCols += 1
                } else {
                    seenNonSpace = true
                }
            }
            cells.append(ExpandedCell(
                char: ch,
                sourceScalarIndex: i,
                spanKind: kind,
                answerable: ans,
                isNonASCII: sc.value > 0x7F
            ))
            col += 1
        }
    }

    if cells.isEmpty {
        return [WrappedCodeRow(text: "", isWrapped: false, tokens: [], hadInvisible: false)]
    }

    let maxCols = metrics.columns
    let hangingIndent = min(maxCols / 3, leadingIndentCols + 2)
    let effectiveLineNo = line.newNo ?? line.oldNo ?? 0

    var out: [WrappedCodeRow] = []
    var cursor = 0
    var segNum = 0

    while cursor < cells.count {
        let isWrap = segNum > 0
        let indentCols = isWrap ? hangingIndent : 0
        let avail = max(8, maxCols - indentCols)
        let end = min(cells.count, cursor + avail)
        let slice = Array(cells[cursor..<end])

        var rowString = String(repeating: " ", count: indentCols)
        rowString.reserveCapacity(indentCols + slice.count)
        for c in slice {
            rowString.append(c.char)
        }

        let rowIdx = baseRowIndex + segNum
        let tokens = extractTokens(
            slice: slice,
            colOffset: indentCols,
            rowIndex: rowIdx,
            fileIndex: fileIndex,
            hunkIndex: hunkIndex,
            lineIndex: lineIndex,
            lineNo: effectiveLineNo
        )

        out.append(WrappedCodeRow(
            text: rowString,
            isWrapped: isWrap,
            tokens: tokens,
            hadInvisible: hadInvisible
        ))
        cursor = end
        segNum += 1
    }

    return out
}

/// Groups contiguous word/span runs in a visual row into pickable RenderTokens.
private func extractTokens(
    slice: [ExpandedCell],
    colOffset: Int,
    rowIndex: Int,
    fileIndex: Int,
    hunkIndex: Int,
    lineIndex: Int,
    lineNo: Int
) -> [RenderToken] {
    var tokens: [RenderToken] = []
    var i = 0
    while i < slice.count {
        let c = slice[i]
        if c.char == " " {
            i += 1
            continue
        }

        if isTokenWordChar(c.char) || c.spanKind == "bidi_escape" {
            let start = i
            var text = ""
            var kind = c.spanKind
            var ans = c.answerable
            var nonASCII = c.isNonASCII
            let srcStart = c.sourceScalarIndex
            var srcEnd = c.sourceScalarIndex + 1

            while i < slice.count && (isTokenWordChar(slice[i].char) || slice[i].spanKind == "bidi_escape") {
                if slice[i].spanKind != kind && slice[i].spanKind != "plain" && kind == "plain" {
                    kind = slice[i].spanKind
                }
                if slice[i].answerable { ans = true }
                if slice[i].isNonASCII { nonASCII = true }
                text.append(slice[i].char)
                srcEnd = slice[i].sourceScalarIndex + 1
                i += 1
            }

            let tokID = "f\(fileIndex):h\(hunkIndex):l\(lineIndex):r\(rowIndex):c\(colOffset + start)"
            tokens.append(RenderToken(
                id: tokID,
                rowIndex: rowIndex,
                startCol: colOffset + start,
                endCol: colOffset + i,
                text: text,
                spanKind: kind,
                answerable: ans,
                hasNonASCII: nonASCII,
                fileIndex: fileIndex,
                lineNo: lineNo,
                sourceCharStart: srcStart,
                sourceCharEnd: srcEnd
            ))
        } else {
            // Non-word punctuation/operator span for syntax painting (still pickable as text-only fallback)
            let start = i
            var text = ""
            let kind = c.spanKind
            var nonASCII = c.isNonASCII
            let srcStart = c.sourceScalarIndex
            var srcEnd = c.sourceScalarIndex + 1
            while i < slice.count && slice[i].char != " " && !isTokenWordChar(slice[i].char) && slice[i].spanKind == kind {
                if slice[i].isNonASCII { nonASCII = true }
                text.append(slice[i].char)
                srcEnd = slice[i].sourceScalarIndex + 1
                i += 1
            }
            let tokID = "f\(fileIndex):h\(hunkIndex):l\(lineIndex):r\(rowIndex):p\(colOffset + start)"
            tokens.append(RenderToken(
                id: tokID,
                rowIndex: rowIndex,
                startCol: colOffset + start,
                endCol: colOffset + i,
                text: text,
                spanKind: kind,
                answerable: false,
                hasNonASCII: nonASCII,
                fileIndex: fileIndex,
                lineNo: lineNo,
                sourceCharStart: srcStart,
                sourceCharEnd: srcEnd
            ))
        }
    }
    return tokens
}

private func isTokenWordChar(_ ch: Character) -> Bool {
    guard let sc = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
        return true // multi-scalar grapheme cluster
    }
    return CharacterSet.alphanumerics.contains(sc) || sc == "_"
}

public func isBidiOrInvisible(_ sc: UnicodeScalar) -> Bool {
    switch sc.value {
    case 0x061C,          // Arabic Letter Mark
         0x200B...0x200F, // ZWSP, ZWNJ, ZWJ, LRM, RLM
         0x202A...0x202E, // LRE, RLE, PDF, LRO, RLO
         0x2066...0x2069, // LRI, RLI, FSI, PDI
         0xFEFF:          // BOM / ZWNBSP
        return true
    default:
        return false
    }
}

private func sanitizeVisible(_ s: String) -> (text: String, hadInvisible: Bool) {
    var out = ""
    var had = false
    for sc in s.unicodeScalars {
        if isBidiOrInvisible(sc) {
            had = true
            out += String(format: "[U+%04X]", sc.value)
        } else {
            out.unicodeScalars.append(sc)
        }
    }
    return (out, had)
}

private func wrapPlainText(_ text: String, maxColumns: Int) -> [String] {
    guard text.count > maxColumns else { return [text] }
    var res: [String] = []
    var start = text.startIndex
    while start < text.endIndex {
        let end = text.index(start, offsetBy: maxColumns, limitedBy: text.endIndex) ?? text.endIndex
        res.append(String(text[start..<end]))
        start = end
    }
    return res
}
