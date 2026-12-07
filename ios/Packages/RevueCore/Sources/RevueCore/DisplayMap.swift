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

    public var totalHeightPt: Double { prefixY.last ?? 0 }

    public static func build(commit: Commit, metrics: GridMetrics, cacheKey: String? = nil) -> DisplayMap {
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

        // Commit subject & body
        appendRow(
            kind: .commitHeader,
            text: "\(commit.shortSha)  \(commit.subject)",
            heightPt: metrics.rowHeightPt * 1.5
        )
        if !commit.body.isEmpty {
            for rawLine in commit.body.split(separator: "\n", omittingEmptySubsequences: false) {
                let sanitized = sanitizeVisible(String(rawLine))
                for seg in wrapPlainText(sanitized.text, maxColumns: metrics.columns) {
                    appendRow(kind: .commitBody, text: seg, escapedInvisible: sanitized.hadInvisible)
                }
            }
        }

        // Files & hunks
        for (fi, file) in commit.files.enumerated() {
            var header = "\(file.change.uppercased())  \(file.path)  (+\(file.added) -\(file.deleted))"
            if let old = file.oldPath, !old.isEmpty, old != file.path {
                header = "\(file.change.uppercased())  \(old) -> \(file.path)  (+\(file.added) -\(file.deleted))"
            }
            appendRow(kind: .fileHeader(fileIndex: fi), text: header, heightPt: metrics.rowHeightPt * 1.45)

            for (hi, hunk) in file.hunks.enumerated() {
                let sectionText = hunk.section.map { $0.isEmpty ? "" : "  \($0)" } ?? ""
                let hunkTitle = "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@\(sectionText)"
                appendRow(
                    kind: .hunkHeader(fileIndex: fi, hunkIndex: hi),
                    text: hunkTitle,
                    heightPt: metrics.rowHeightPt * 1.25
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
        }

        return DisplayMap(commitSHA: cacheKey ?? commit.sha, metrics: metrics, rows: rows, prefixY: prefixY)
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
        return DisplayMap(commitSHA: "\(file.sha):\(file.path)", metrics: metrics, rows: rows, prefixY: prefixY)
    }

    /// Builds a DisplayMap for plain `git range-diff` text with add/del/header row styling.
    public static func buildRangeDiff(
        title: String,
        subtitle: String,
        text: String,
        metrics: GridMetrics,
        cacheKey: String
    ) -> DisplayMap {
        var rows: [DisplayRow] = []
        var prefixY: [Double] = [0]

        func appendRow(
            kind: RowKind,
            lineNo: Int? = nil,
            isWrapped: Bool = false,
            text: String,
            heightPt: Double? = nil,
            escapedInvisible: Bool = false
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
                hasEscapedInvisible: escapedInvisible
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
            return DisplayMap(commitSHA: cacheKey, metrics: metrics, rows: rows, prefixY: prefixY)
        }

        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, rawSub) in rawLines.enumerated() {
            let raw = String(rawSub)
            let san = sanitizeVisible(raw)
            let trimmed = san.text.trimmingCharacters(in: .whitespaces)
            let isIndentedBody = san.text.hasPrefix("    ")
            let isPairHeader = !isIndentedBody && !trimmed.isEmpty
            let isFileBanner = isIndentedBody && trimmed.hasPrefix("## ")
            let isHunk = trimmed.hasPrefix("@@ ")
            let isAdd = isIndentedBody && san.text.dropFirst(4).hasPrefix("+")
            let isDel = isIndentedBody && san.text.dropFirst(4).hasPrefix("-")

            let wrapped = wrapPlainText(san.text, maxColumns: metrics.columns)
            for (wi, seg) in wrapped.enumerated() {
                let rowKind: RowKind
                let height: Double?
                if isPairHeader {
                    rowKind = .commitHeader
                    height = (wi == 0) ? metrics.rowHeightPt * 1.35 : nil
                } else if isFileBanner {
                    rowKind = .fileHeader(fileIndex: 0)
                    height = (wi == 0) ? metrics.rowHeightPt * 1.25 : nil
                } else if isHunk {
                    rowKind = .hunkHeader(fileIndex: 0, hunkIndex: 0)
                    height = (wi == 0) ? metrics.rowHeightPt * 1.2 : nil
                } else if isAdd {
                    rowKind = .code(fileIndex: 0, hunkIndex: 0, lineIndex: idx, diffKind: "add")
                    height = nil
                } else if isDel {
                    rowKind = .code(fileIndex: 0, hunkIndex: 0, lineIndex: idx, diffKind: "del")
                    height = nil
                } else {
                    rowKind = .code(fileIndex: 0, hunkIndex: 0, lineIndex: idx, diffKind: "context")
                    height = nil
                }
                appendRow(
                    kind: rowKind,
                    lineNo: wi == 0 ? (idx + 1) : nil,
                    isWrapped: wi > 0,
                    text: seg,
                    heightPt: height,
                    escapedInvisible: san.hadInvisible
                )
            }
        }

        return DisplayMap(commitSHA: cacheKey, metrics: metrics, rows: rows, prefixY: prefixY)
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
