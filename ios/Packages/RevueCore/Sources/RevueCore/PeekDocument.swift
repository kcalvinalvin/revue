import Foundation

/// Scaled typography and header-row metrics for the peek/definitions pane across the full
/// supported reader text size range (`8...24 pt`), matching the active code text size.
public struct PeekTypographyMetrics: Equatable, Sendable {
    public let bodyFontSizePt: Double
    public let headerTitleFontSizePt: Double
    public let headerMetaFontSizePt: Double
    public let referencePathFontSizePt: Double
    public let referencePrefixFontSizePt: Double
    public let sourceFontSizePt: Double
    public let proseLineSpacingPt: Double
    public let codeLineSpacingPt: Double
    public let headerRowHeightPt: Double
    public let sourceRowHeightPt: Double

    public init(
        fontSizePt: Int,
        min minPt: Int = ReaderPreferences.supportedMinFontSizePt,
        max maxPt: Int = ReaderPreferences.supportedMaxFontSizePt
    ) {
        let body = Double(ReaderPreferences.clampFontSize(fontSizePt, min: minPt, max: maxPt))
        self.bodyFontSizePt = body
        self.headerTitleFontSizePt = Swift.min(28.0, Swift.max(10.0, (body * 1.15).rounded()))
        self.headerMetaFontSizePt = Swift.min(20.0, Swift.max(8.0, (body * 0.87).rounded()))
        self.referencePathFontSizePt = Swift.min(26.0, Swift.max(9.5, (body * 1.07).rounded()))
        self.referencePrefixFontSizePt = Swift.min(22.0, Swift.max(8.5, (body * 0.93).rounded()))
        self.sourceFontSizePt = Swift.min(17.0, Swift.max(8.0, (body * 0.78).rounded()))
        self.proseLineSpacingPt = Swift.max(1.5, ((body * 0.17) * 2.0).rounded() / 2.0)
        self.codeLineSpacingPt = Swift.max(1.0, ((body * 0.13) * 2.0).rounded() / 2.0)
        self.headerRowHeightPt = Swift.max(24.0, ceil(self.headerTitleFontSizePt * 1.5))
        self.sourceRowHeightPt = Swift.max(15.0, ceil(self.sourceFontSizePt * 1.5))
    }
}

public enum PeekRunStyle: Equatable, Sendable {
    case plain
    case muted
    case heading
    case divider
    case sectionHeader
    case gutterNumber(highlighted: Bool)
    case inlineCode
    case markdownLink
    case bold
    case syntax(kind: String, nonASCII: Bool)
}

public struct PeekRun: Equatable, Sendable {
    public let text: String
    public let style: PeekRunStyle

    public init(text: String, style: PeekRunStyle) {
        self.text = text
        self.style = style
    }
}

public struct PeekLine: Equatable, Sendable {
    public let runs: [PeekRun]
    public let isHighlightedLine: Bool
    public let isCodeLine: Bool

    public init(runs: [PeekRun], isHighlightedLine: Bool = false, isCodeLine: Bool = false) {
        self.runs = runs
        self.isHighlightedLine = isHighlightedLine
        self.isCodeLine = isCodeLine
    }

    public var plainText: String {
        runs.map(\.text).joined()
    }
}

/// Platform-independent styled document rendered inside the iOS peek pane.
public struct PeekDocument: Equatable, Sendable {
    public let lines: [PeekLine]

    public init(lines: [PeekLine]) {
        self.lines = lines
    }

    public var plainText: String {
        lines.map(\.plainText).joined(separator: "\n")
    }

    public static func plain(_ text: String, style: PeekRunStyle = .plain) -> PeekDocument {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return PeekDocument(lines: rawLines.map { sub in
            PeekLine(runs: [PeekRun(text: String(sub), style: style)])
        })
    }

    /// Builds a styled document for a live LSP peek (hover markdown + syntax-colored definition snippet).
    public static func build(peek: PeekResponse, tabWidth: Int = 4) -> PeekDocument {
        let safeTabWidth = max(1, tabWidth)
        var out: [PeekLine] = []

        let hoverBlocks: [HoverBlock]
        if let serverBlocks = peek.hoverBlocks, !serverBlocks.isEmpty {
            hoverBlocks = serverBlocks
        } else if let rawHover = peek.hover, !rawHover.isEmpty {
            hoverBlocks = parseFallbackHoverBlocks(rawHover, defaultLanguage: peek.language)
        } else {
            hoverBlocks = []
        }

        for (blockIdx, block) in hoverBlocks.enumerated() {
            switch block.kind {
            case "code":
                let codeLines = block.lines ?? []
                guard !codeLines.isEmpty else { continue }
                if !out.isEmpty && !isSpacerOrDivider(out.last) {
                    out.append(PeekLine(runs: []))
                }
                let lang = block.language ?? peek.language
                for (li, lineText) in codeLines.enumerated() {
                    let spans: [SyntaxSpan]
                    if let serverSpans = block.spans, li < serverSpans.count {
                        spans = serverSpans[li]
                    } else {
                        spans = fallbackSyntaxSpans(for: lineText, languageHint: lang)
                    }
                    let runs = buildCodeRuns(text: lineText, spans: spans, tabWidth: safeTabWidth)
                    out.append(PeekLine(runs: runs, isHighlightedLine: false, isCodeLine: true))
                }

            case "divider":
                if !out.isEmpty && blockIdx + 1 < hoverBlocks.count && !isDivider(out.last) {
                    out.append(PeekLine(runs: [PeekRun(text: "────────────────────────────", style: .divider)]))
                }

            default:
                let textLines = block.lines ?? []
                guard !textLines.isEmpty else { continue }
                if !out.isEmpty && !isSpacerOrDivider(out.last) {
                    out.append(PeekLine(runs: []))
                }
                for rawLine in textLines {
                    if rawLine.trimmingCharacters(in: .whitespaces).isEmpty {
                        if let last = out.last, !last.runs.isEmpty {
                            out.append(PeekLine(runs: []))
                        }
                    } else {
                        out.append(PeekLine(runs: formatMarkdownProseLine(rawLine)))
                    }
                }
            }
        }

        if let def = peek.definition, let snippetLines = def.snippetLines, !snippetLines.isEmpty {
            if !out.isEmpty {
                if !isDivider(out.last) {
                    if let last = out.last, !last.runs.isEmpty {
                        out.append(PeekLine(runs: []))
                    }
                    out.append(PeekLine(runs: [PeekRun(text: "────────────────────────────", style: .divider)]))
                }
            }
            out.append(PeekLine(runs: [PeekRun(text: "\(def.path):\(def.line)", style: .sectionHeader)]))
            let langHint = languageHint(fromPath: def.path, fallback: peek.language)
            out.append(contentsOf: buildNumberedSnippetLines(
                lines: snippetLines,
                spansByLine: def.snippetSpans,
                startLine: def.snippetStartLine,
                targetLine: def.line,
                languageHint: langHint,
                tabWidth: safeTabWidth
            ))
        }

        return PeekDocument(lines: out)
    }

    /// Builds a styled document for one LSP reference call-site snippet.
    public static func build(referenceSite site: ReferenceSite, language: String = "", tabWidth: Int = 4) -> PeekDocument {
        let safeTabWidth = max(1, tabWidth)
        let lines = site.snippetLines ?? []
        guard !lines.isEmpty else {
            return PeekDocument(lines: [PeekLine(runs: [PeekRun(text: "\(site.path):\(site.line)", style: .sectionHeader)])])
        }
        let langHint = languageHint(fromPath: site.path, fallback: language)
        let rendered = buildNumberedSnippetLines(
            lines: lines,
            spansByLine: site.snippetSpans,
            startLine: site.snippetStartLine,
            targetLine: site.line,
            languageHint: langHint,
            tabWidth: safeTabWidth
        )
        return PeekDocument(lines: rendered)
    }

    /// Builds a syntax-colored single-line document from a DisplayRow (used by gutter line peek).
    public static func build(displayRow row: DisplayRow) -> PeekDocument {
        let scalars = Array(row.text.unicodeScalars)
        var trimStart = 0
        while trimStart < scalars.count && (scalars[trimStart] == " " || scalars[trimStart] == "\t") {
            trimStart += 1
        }
        var trimEnd = scalars.count
        while trimEnd > trimStart && (scalars[trimEnd - 1] == " " || scalars[trimEnd - 1] == "\t") {
            trimEnd -= 1
        }
        guard trimStart < trimEnd else {
            return PeekDocument(lines: [PeekLine(runs: [])])
        }

        let defaultStyle: PeekRunStyle
        switch row.kind {
        case .commitHeader, .fileHeader:
            defaultStyle = .sectionHeader
        case .hunkHeader:
            defaultStyle = .muted
        default:
            defaultStyle = .plain
        }

        var styles = Array(repeating: defaultStyle, count: scalars.count)
        for tok in row.tokens {
            let s = max(0, tok.startCol)
            let e = min(scalars.count, tok.endCol)
            guard s < e else { continue }
            let style: PeekRunStyle = (tok.spanKind == "plain" && !tok.hasNonASCII)
                ? .plain
                : .syntax(kind: tok.spanKind, nonASCII: tok.hasNonASCII)
            for idx in s..<e {
                styles[idx] = style
            }
        }

        var runs: [PeekRun] = []
        var curText = ""
        var curStyle = styles[trimStart]
        for idx in trimStart..<trimEnd {
            let st = styles[idx]
            if st != curStyle {
                if !curText.isEmpty {
                    runs.append(PeekRun(text: curText, style: curStyle))
                }
                curText = ""
                curStyle = st
            }
            curText.unicodeScalars.append(scalars[idx])
        }
        if !curText.isEmpty {
            runs.append(PeekRun(text: curText, style: curStyle))
        }
        return PeekDocument(lines: [PeekLine(runs: runs, isHighlightedLine: false, isCodeLine: true)])
    }

    // MARK: - Snippet Builders

    private static func buildNumberedSnippetLines(
        lines: [String],
        spansByLine: [[SyntaxSpan]]?,
        startLine: Int,
        targetLine: Int,
        languageHint: String,
        tabWidth: Int
    ) -> [PeekLine] {
        let maxLineNo = max(1, startLine + lines.count - 1)
        let numWidth = max(4, String(maxLineNo).count)
        var out: [PeekLine] = []
        out.reserveCapacity(lines.count)

        for (offset, rawLine) in lines.enumerated() {
            let lineNo = startLine + offset
            let isTarget = (lineNo == targetLine)
            let marker = isTarget ? "▸" : " "
            let numStr = String(lineNo)
            let pad = String(repeating: " ", count: max(0, numWidth - numStr.count))
            let gutterRun = PeekRun(
                text: "\(marker)\(pad)\(numStr)  ",
                style: .gutterNumber(highlighted: isTarget)
            )

            let spans: [SyntaxSpan]
            if let spansByLine, offset < spansByLine.count {
                spans = spansByLine[offset]
            } else {
                spans = fallbackSyntaxSpans(for: rawLine, languageHint: languageHint)
            }
            let codeRuns = buildCodeRuns(text: rawLine, spans: spans, tabWidth: tabWidth)
            out.append(PeekLine(
                runs: [gutterRun] + codeRuns,
                isHighlightedLine: isTarget,
                isCodeLine: true
            ))
        }
        return out
    }

    private static func buildCodeRuns(text: String, spans: [SyntaxSpan], tabWidth: Int) -> [PeekRun] {
        let scalars = Array(text.unicodeScalars)
        guard !scalars.isEmpty else { return [] }

        let sortedSpans: [SyntaxSpan]
        if isSortedByStart(spans) {
            sortedSpans = spans
        } else {
            sortedSpans = spans.sorted { $0.start < $1.start }
        }

        var runs: [PeekRun] = []
        var curText = ""
        var curStyle: PeekRunStyle?
        var spanIdx = 0
        var col = 0

        func emit(_ piece: String, style: PeekRunStyle) {
            guard !piece.isEmpty else { return }
            if let active = curStyle, active == style {
                curText.append(piece)
            } else {
                if let active = curStyle, !curText.isEmpty {
                    runs.append(PeekRun(text: curText, style: active))
                }
                curText = piece
                curStyle = style
            }
        }

        for (i, sc) in scalars.enumerated() {
            while spanIdx < sortedSpans.count && sortedSpans[spanIdx].end <= i {
                spanIdx += 1
            }
            let activeSpan: SyntaxSpan? = (spanIdx < sortedSpans.count && sortedSpans[spanIdx].start <= i && i < sortedSpans[spanIdx].end)
                ? sortedSpans[spanIdx]
                : nil
            let kind = activeSpan?.kind ?? "plain"

            if sc == "\t" {
                let spaces = tabWidth - (col % tabWidth)
                emit(String(repeating: " ", count: spaces), style: .plain)
                col += spaces
            } else if isBidiOrInvisible(sc) {
                let escaped = String(format: "[U+%04X]", sc.value)
                emit(escaped, style: .syntax(kind: "bidi_escape", nonASCII: true))
                col += escaped.count
            } else {
                let nonASCII = sc.value > 0x7F
                let style: PeekRunStyle = (kind == "plain" && !nonASCII)
                    ? .plain
                    : .syntax(kind: kind, nonASCII: nonASCII)
                emit(String(sc), style: style)
                col += 1
            }
        }
        if let active = curStyle, !curText.isEmpty {
            runs.append(PeekRun(text: curText, style: active))
        }
        return runs
    }

    private static func isSortedByStart(_ spans: [SyntaxSpan]) -> Bool {
        guard spans.count > 1 else { return true }
        for i in 1..<spans.count {
            if spans[i].start < spans[i - 1].start { return false }
        }
        return true
    }

    private static func isDivider(_ line: PeekLine?) -> Bool {
        guard let line, line.runs.count == 1 else { return false }
        return line.runs[0].style == .divider
    }

    private static func isSpacerOrDivider(_ line: PeekLine?) -> Bool {
        guard let line else { return true }
        return line.runs.isEmpty || isDivider(line)
    }

    // MARK: - Inline Markdown Prose Formatting

    private static func formatMarkdownProseLine(_ rawLine: String) -> [PeekRun] {
        var content = rawLine
        var baseStyle: PeekRunStyle = .plain

        if let headingText = stripATXHeading(rawLine) {
            content = headingText
            baseStyle = .heading
        }

        let scalars = Array(content.unicodeScalars)
        var runs: [PeekRun] = []
        var curText = ""
        var curStyle: PeekRunStyle?

        func emit(_ piece: String, style: PeekRunStyle) {
            guard !piece.isEmpty else { return }
            if let active = curStyle, active == style {
                curText.append(piece)
            } else {
                if let active = curStyle, !curText.isEmpty {
                    runs.append(PeekRun(text: curText, style: active))
                }
                curText = piece
                curStyle = style
            }
        }

        var i = 0
        while i < scalars.count {
            let sc = scalars[i]

            if isBidiOrInvisible(sc) {
                emit(String(format: "[U+%04X]", sc.value), style: .syntax(kind: "bidi_escape", nonASCII: true))
                i += 1
                continue
            }

            // Backslash escape for ASCII punctuation (e.g. `\_`, `\<`, `\>`, `\*`)
            if sc == "\\" && i + 1 < scalars.count && isMarkdownEscapable(scalars[i + 1]) {
                emit(String(scalars[i + 1]), style: baseStyle)
                i += 2
                continue
            }

            // Markdown link: [label](destination) -> show cleaned label in .markdownLink
            if sc == "[", let parsed = parseMarkdownLink(scalars, from: i) {
                let cleanedLabel = cleanLinkLabel(parsed.label)
                if !cleanedLabel.isEmpty {
                    emitSanitized(cleanedLabel, style: .markdownLink, emit: emit)
                    i = parsed.nextIndex
                    continue
                }
            }

            // Inline code span: `...` or ``...``
            if sc == "`", let parsed = parseInlineCode(scalars, from: i) {
                emitSanitized(parsed.code, style: .inlineCode, emit: emit)
                i = parsed.nextIndex
                continue
            }

            // Bold span: **...**
            if baseStyle == .plain,
               sc == "*",
               i + 1 < scalars.count,
               scalars[i + 1] == "*",
               let parsed = parseBoldSpan(scalars, from: i) {
                emitSanitized(unescapeMarkdown(parsed.inner), style: .bold, emit: emit)
                i = parsed.nextIndex
                continue
            }

            emit(String(sc), style: baseStyle)
            i += 1
        }

        if let active = curStyle, !curText.isEmpty {
            runs.append(PeekRun(text: curText, style: active))
        }
        return runs
    }

    private static func emitSanitized(_ s: String, style: PeekRunStyle, emit: (String, PeekRunStyle) -> Void) {
        var buf = ""
        for sc in s.unicodeScalars {
            if isBidiOrInvisible(sc) {
                if !buf.isEmpty {
                    emit(buf, style)
                    buf = ""
                }
                emit(String(format: "[U+%04X]", sc.value), .syntax(kind: "bidi_escape", nonASCII: true))
            } else {
                buf.unicodeScalars.append(sc)
            }
        }
        if !buf.isEmpty {
            emit(buf, style)
        }
    }

    private static func stripATXHeading(_ line: String) -> String? {
        let scalars = Array(line.unicodeScalars)
        var i = 0
        while i < scalars.count && i < 3 && scalars[i] == " " {
            i += 1
        }
        let hashStart = i
        while i < scalars.count && scalars[i] == "#" {
            i += 1
        }
        let count = i - hashStart
        guard count >= 1 && count <= 6 else { return nil }
        guard i == scalars.count || scalars[i] == " " || scalars[i] == "\t" else { return nil }
        while i < scalars.count && (scalars[i] == " " || scalars[i] == "\t") {
            i += 1
        }
        var end = scalars.count
        while end > i && (scalars[end - 1] == " " || scalars[end - 1] == "\t") {
            end -= 1
        }
        // Optional closing `#` run preceded by whitespace
        var trailingHash = end
        while trailingHash > i && scalars[trailingHash - 1] == "#" {
            trailingHash -= 1
        }
        if trailingHash < end && (trailingHash == i || scalars[trailingHash - 1] == " " || scalars[trailingHash - 1] == "\t") {
            end = trailingHash
            while end > i && (scalars[end - 1] == " " || scalars[end - 1] == "\t") {
                end -= 1
            }
        }
        return String(String.UnicodeScalarView(scalars[i..<end]))
    }

    private static func isMarkdownEscapable(_ sc: UnicodeScalar) -> Bool {
        switch sc {
        case "\\", "`", "*", "_", "{", "}", "[", "]", "(", ")", "#", "+", "-", ".", "!", "<", ">", "&", "|", "~":
            return true
        default:
            return false
        }
    }

    private static func parseInlineCode(_ scalars: [UnicodeScalar], from start: Int) -> (code: String, nextIndex: Int)? {
        var k = 0
        while start + k < scalars.count && scalars[start + k] == "`" {
            k += 1
        }
        guard k > 0 else { return nil }
        var i = start + k
        while i < scalars.count {
            if scalars[i] == "`" {
                var run = 0
                while i + run < scalars.count && scalars[i + run] == "`" {
                    run += 1
                }
                if run == k {
                    let innerScalars = scalars[(start + k)..<i]
                    var s = String(String.UnicodeScalarView(innerScalars))
                    if s.count >= 2 && s.hasPrefix(" ") && s.hasSuffix(" ") && !s.allSatisfy({ $0 == " " }) {
                        s.removeFirst()
                        s.removeLast()
                    }
                    return (s, i + run)
                }
                i += run
                continue
            }
            i += 1
        }
        return nil
    }

    private static func parseMarkdownLink(_ scalars: [UnicodeScalar], from start: Int) -> (label: String, nextIndex: Int)? {
        guard start < scalars.count && scalars[start] == "[" else { return nil }
        var i = start + 1
        var bracketDepth = 1
        while i < scalars.count && bracketDepth > 0 {
            let sc = scalars[i]
            if sc == "\\" && i + 1 < scalars.count {
                i += 2
                continue
            }
            if sc == "`", let parsedCode = parseInlineCode(scalars, from: i) {
                i = parsedCode.nextIndex
                continue
            }
            if sc == "[" { bracketDepth += 1 }
            else if sc == "]" { bracketDepth -= 1 }
            if bracketDepth > 0 {
                i += 1
            }
        }
        guard bracketDepth == 0 else { return nil }
        let labelEnd = i
        let openParen = labelEnd + 1
        guard openParen < scalars.count && scalars[openParen] == "(" else { return nil }

        var j = openParen + 1
        var parenDepth = 1
        while j < scalars.count && parenDepth > 0 {
            let sc = scalars[j]
            if sc == "\\" && j + 1 < scalars.count {
                j += 2
                continue
            }
            if sc == "(" { parenDepth += 1 }
            else if sc == ")" { parenDepth -= 1 }
            if parenDepth > 0 {
                j += 1
            }
        }
        guard parenDepth == 0 else { return nil }
        let label = String(String.UnicodeScalarView(scalars[(start + 1)..<labelEnd]))
        return (label, j + 1)
    }

    private static func parseBoldSpan(_ scalars: [UnicodeScalar], from start: Int) -> (inner: String, nextIndex: Int)? {
        guard start + 3 < scalars.count && scalars[start] == "*" && scalars[start + 1] == "*" else { return nil }
        if scalars[start + 2] == " " || scalars[start + 2] == "*" { return nil }
        var i = start + 2
        while i + 1 < scalars.count {
            if scalars[i] == "\\" && i + 2 < scalars.count {
                i += 2
                continue
            }
            if scalars[i] == "*" && scalars[i + 1] == "*" {
                if i > start + 2 && scalars[i - 1] != " " {
                    let inner = String(String.UnicodeScalarView(scalars[(start + 2)..<i]))
                    return (inner, i + 2)
                }
                return nil
            }
            i += 1
        }
        return nil
    }

    private static func cleanLinkLabel(_ raw: String) -> String {
        let scalars = Array(raw.unicodeScalars)
        var out = ""
        var i = 0
        while i < scalars.count {
            if scalars[i] == "`", let parsed = parseInlineCode(scalars, from: i) {
                out.append(parsed.code)
                i = parsed.nextIndex
                continue
            }
            if scalars[i] == "\\" && i + 1 < scalars.count && isMarkdownEscapable(scalars[i + 1]) {
                out.unicodeScalars.append(scalars[i + 1])
                i += 2
                continue
            }
            out.unicodeScalars.append(scalars[i])
            i += 1
        }
        return out
    }

    private static func unescapeMarkdown(_ raw: String) -> String {
        let scalars = Array(raw.unicodeScalars)
        var out = ""
        var i = 0
        while i < scalars.count {
            if scalars[i] == "\\" && i + 1 < scalars.count && isMarkdownEscapable(scalars[i + 1]) {
                out.unicodeScalars.append(scalars[i + 1])
                i += 2
                continue
            }
            out.unicodeScalars.append(scalars[i])
            i += 1
        }
        return out
    }

    // MARK: - Client Fallback Hover Markdown Parser (for older servers without hoverBlocks)

    private static func parseFallbackHoverBlocks(_ md: String, defaultLanguage: String) -> [HoverBlock] {
        let rawLines = md.split(separator: "\n", omittingEmptySubsequences: false).map { sub -> String in
            var s = String(sub)
            if s.hasSuffix("\r") { s.removeLast() }
            return s
        }
        var blocks: [HoverBlock] = []
        var textBuf: [String] = []
        var codeBuf: [String] = []
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLen = 0
        var fenceLang = ""

        func flushText() {
            var start = 0
            while start < textBuf.count && textBuf[start].trimmingCharacters(in: .whitespaces).isEmpty { start += 1 }
            var end = textBuf.count
            while end > start && textBuf[end - 1].trimmingCharacters(in: .whitespaces).isEmpty { end -= 1 }
            guard start < end else {
                textBuf.removeAll(keepingCapacity: true)
                return
            }
            var cleaned: [String] = []
            var prevBlank = false
            for ln in textBuf[start..<end] {
                let blank = ln.trimmingCharacters(in: .whitespaces).isEmpty
                if blank && prevBlank { continue }
                cleaned.append(blank ? "" : ln)
                prevBlank = blank
            }
            blocks.append(HoverBlock(kind: "text", lines: cleaned))
            textBuf.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            guard codeBuf.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
                codeBuf.removeAll(keepingCapacity: true)
                return
            }
            let effectiveLang = fenceLang.isEmpty ? defaultLanguage : fenceLang
            blocks.append(HoverBlock(kind: "code", language: effectiveLang, lines: codeBuf, spans: nil))
            codeBuf.removeAll(keepingCapacity: true)
        }

        for line in rawLines {
            if inFence {
                if isFallbackClosingFence(line, char: fenceChar, minLen: fenceLen) {
                    flushCode()
                    inFence = false
                    fenceLang = ""
                    continue
                }
                codeBuf.append(line)
                continue
            }

            if let fence = parseFallbackOpeningFence(line) {
                flushText()
                inFence = true
                fenceChar = fence.char
                fenceLen = fence.length
                fenceLang = fence.lang
                codeBuf.removeAll(keepingCapacity: true)
                continue
            }

            if isFallbackDivider(line) {
                flushText()
                if let last = blocks.last, last.kind != "divider" {
                    blocks.append(HoverBlock(kind: "divider"))
                }
                continue
            }

            textBuf.append(line)
        }

        if inFence {
            flushCode()
        } else {
            flushText()
        }

        while blocks.first?.kind == "divider" { blocks.removeFirst() }
        while blocks.last?.kind == "divider" { blocks.removeLast() }
        return blocks
    }

    private static func parseFallbackOpeningFence(_ line: String) -> (char: Character, length: Int, lang: String)? {
        let chars = Array(line)
        var i = 0
        while i < chars.count && i < 3 && chars[i] == " " { i += 1 }
        guard i < chars.count && (chars[i] == "`" || chars[i] == "~") else { return nil }
        let ch = chars[i]
        let start = i
        while i < chars.count && chars[i] == ch { i += 1 }
        let count = i - start
        guard count >= 3 else { return nil }
        let rest = String(chars[i...]).trimmingCharacters(in: .whitespaces)
        if ch == "`" && rest.contains("`") { return nil }
        let firstField = rest.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        var langToken = ""
        for part in firstField.split(separator: ",") {
            let tok = part.lowercased()
            switch tok {
            case "text", "plaintext", "txt":
                langToken = "text"
            case "go", "golang", "rust", "rs", "python", "py", "cpp", "c++", "c", "lean", "lean4", "swift":
                langToken = tok
            default:
                continue
            }
            break
        }
        return (ch, count, langToken)
    }

    private static func isFallbackClosingFence(_ line: String, char: Character, minLen: Int) -> Bool {
        let chars = Array(line)
        var i = 0
        while i < chars.count && i < 3 && chars[i] == " " { i += 1 }
        let start = i
        while i < chars.count && chars[i] == char { i += 1 }
        guard i - start >= minLen else { return false }
        return String(chars[i...]).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func isFallbackDivider(_ line: String) -> Bool {
        let chars = Array(line)
        var i = 0
        while i < chars.count && i < 3 && chars[i] == " " { i += 1 }
        if i < chars.count && (chars[i] == " " || chars[i] == "\t") { return false }
        let trimmed = String(chars[i...]).trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3 else { return false }
        var ruleChar: Character?
        var count = 0
        for ch in trimmed {
            if ch == " " || ch == "\t" { continue }
            guard ch == "-" || ch == "*" || ch == "_" else { return false }
            if let existing = ruleChar, existing != ch { return false }
            ruleChar = ch
            count += 1
        }
        return count >= 3
    }

    // MARK: - Lightweight Fallback Syntax Tokenizer (only used if server spans are absent)

    private static func languageHint(fromPath path: String, fallback: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "go": return "go"
        case "rs": return "rust"
        case "py": return "python"
        case "c", "h", "cc", "cpp", "cxx", "hh", "hpp": return "cpp"
        case "lean": return "lean"
        case "swift": return "swift"
        case "txt", "text": return "text"
        default: return fallback.lowercased()
        }
    }

    private static let fallbackKeywords: Set<String> = [
        // Go
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
        "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range",
        "return", "select", "struct", "switch", "type", "var",
        // Rust
        "as", "async", "await", "crate", "dyn", "enum", "extern", "fn", "impl", "in", "let",
        "loop", "match", "mod", "move", "mut", "pub", "ref", "self", "static", "super",
        "trait", "unsafe", "use", "where", "while",
        // C/C++
        "auto", "class", "constexpr", "delete", "do", "explicit", "friend", "inline", "namespace",
        "new", "noexcept", "operator", "private", "protected", "public", "sizeof", "template",
        "this", "throw", "try", "catch", "typedef", "typename", "union", "using", "virtual", "volatile",
        // Python
        "and", "assert", "def", "del", "elif", "except", "finally", "from", "global", "is",
        "lambda", "nonlocal", "not", "or", "pass", "raise", "with", "yield",
        // Lean
        "theorem", "lemma", "structure", "inductive", "abbrev", "axiom", "by", "have", "show",
        "fun", "forall", "open", "section", "end", "variable", "universe", "instance",
    ]

    private static let fallbackTypes: Set<String> = [
        // Go
        "any", "bool", "byte", "comparable", "complex64", "complex128", "error", "float32", "float64",
        "int", "int8", "int16", "int32", "int64", "rune", "string", "uint", "uint8", "uint16",
        "uint32", "uint64", "uintptr", "nil", "true", "false", "iota",
        "append", "cap", "clear", "close", "copy", "len", "make", "max", "min", "panic", "recover",
        // Rust
        "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64", "u128", "usize",
        "f32", "f64", "char", "str", "Self", "Option", "Result", "Some", "None", "Ok", "Err",
        "Vec", "String", "Box", "Arc", "Rc",
        // C/C++ / Python / Lean
        "void", "short", "long", "double", "float", "unsigned", "signed", "size_t", "uint8_t",
        "uint16_t", "uint32_t", "uint64_t", "int32_t", "int64_t", "nullptr", "NULL",
        "True", "False", "dict", "list", "set", "tuple", "bytes", "object",
        "Nat", "Int", "Bool", "Prop", "Type", "Sort",
    ]

    static func fallbackSyntaxSpans(for line: String, languageHint rawLang: String) -> [SyntaxSpan] {
        let lang = rawLang.lowercased()
        if lang == "text" || lang == "plaintext" || lang == "txt" {
            return []
        }
        let scalars = Array(line.unicodeScalars)
        let n = scalars.count
        var spans: [SyntaxSpan] = []
        var i = 0

        let isPython = (lang == "python" || lang == "py")
        let isLean = (lang == "lean" || lang == "lean4")

        while i < n {
            let sc = scalars[i]
            if sc == " " || sc == "\t" {
                i += 1
                continue
            }

            // Line comments
            if (!isPython && !isLean && sc == "/" && i + 1 < n && scalars[i + 1] == "/") ||
                (isPython && sc == "#") ||
                (isLean && sc == "-" && i + 1 < n && scalars[i + 1] == "-") {
                spans.append(SyntaxSpan(start: i, end: n, kind: "comment", answerable: false))
                break
            }

            // Inline block comment /* ... */
            if !isPython && sc == "/" && i + 1 < n && scalars[i + 1] == "*" {
                let start = i
                i += 2
                while i + 1 < n && !(scalars[i] == "*" && scalars[i + 1] == "/") {
                    i += 1
                }
                i = (i + 1 < n) ? (i + 2) : n
                spans.append(SyntaxSpan(start: start, end: i, kind: "comment", answerable: false))
                continue
            }

            // Double-quoted or backtick strings
            if sc == "\"" || sc == "`" {
                let quote = sc
                let start = i
                i += 1
                while i < n {
                    if quote == "\"" && scalars[i] == "\\" && i + 1 < n {
                        i += 2
                        continue
                    }
                    if scalars[i] == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
                spans.append(SyntaxSpan(start: start, end: i, kind: "string", answerable: false))
                continue
            }

            // Single-quoted char/string (avoid swallowing Rust lifetimes like `<'a, 'b>` or `'_`)
            if sc == "'" {
                let start = i
                if isPython {
                    var j = i + 1
                    while j < n {
                        if scalars[j] == "\\" && j + 1 < n {
                            j += 2
                            continue
                        }
                        if scalars[j] == "'" {
                            j += 1
                            break
                        }
                        j += 1
                    }
                    spans.append(SyntaxSpan(start: start, end: j, kind: "string", answerable: false))
                    i = j
                    continue
                }
                // Non-Python character literal: `'x'` or `'\n'` / `'\u{...}'`
                if i + 2 < n && scalars[i + 1] != "\\" && scalars[i + 1] != "'" && scalars[i + 2] == "'" {
                    spans.append(SyntaxSpan(start: start, end: i + 3, kind: "string", answerable: false))
                    i += 3
                    continue
                }
                if i + 2 < n && scalars[i + 1] == "\\" {
                    var j = i + 2
                    if j < n { j += 1 }
                    var foundClose = false
                    while j < n && (j - start) <= 12 {
                        if scalars[j] == "'" {
                            foundClose = true
                            j += 1
                            break
                        }
                        if scalars[j] == " " || scalars[j] == "\t" {
                            break
                        }
                        j += 1
                    }
                    if foundClose {
                        spans.append(SyntaxSpan(start: start, end: j, kind: "string", answerable: false))
                        i = j
                        continue
                    }
                }
                // Rust lifetime `'a` / `'_` / `'static`
                if i + 1 < n && (isIdentStart(scalars[i + 1]) || scalars[i + 1] == "_") {
                    var k = i + 1
                    while k < n && isIdentContinue(scalars[k]) { k += 1 }
                    spans.append(SyntaxSpan(start: start, end: k, kind: "type", answerable: false))
                    i = k
                    continue
                }
            }

            // Numbers
            if isDigit(sc) {
                let start = i
                i += 1
                while i < n && (isIdentContinue(scalars[i]) || (scalars[i] == "." && i + 1 < n && isDigit(scalars[i + 1]))) {
                    i += 1
                }
                spans.append(SyntaxSpan(start: start, end: i, kind: "number", answerable: false))
                continue
            }

            // Identifiers / keywords / types / functions
            if isIdentStart(sc) {
                let start = i
                i += 1
                while i < n && isIdentContinue(scalars[i]) {
                    i += 1
                }
                let word = String(String.UnicodeScalarView(scalars[start..<i]))
                if fallbackKeywords.contains(word) {
                    spans.append(SyntaxSpan(start: start, end: i, kind: "keyword", answerable: false))
                } else if fallbackTypes.contains(word) {
                    spans.append(SyntaxSpan(start: start, end: i, kind: "type", answerable: true))
                } else if i < n && scalars[i] == "(" {
                    spans.append(SyntaxSpan(start: start, end: i, kind: "func", answerable: true))
                } else {
                    spans.append(SyntaxSpan(start: start, end: i, kind: "ident", answerable: true))
                }
                continue
            }

            // Operators
            if isOperatorChar(sc) {
                let start = i
                i += 1
                while i < n && isOperatorChar(scalars[i]) {
                    // Don't consume comment starters as part of an operator run.
                    if !isPython && !isLean && scalars[i] == "/" && i + 1 < n && (scalars[i + 1] == "/" || scalars[i + 1] == "*") {
                        break
                    }
                    if isLean && scalars[i] == "-" && i + 1 < n && scalars[i + 1] == "-" {
                        break
                    }
                    i += 1
                }
                spans.append(SyntaxSpan(start: start, end: i, kind: "operator", answerable: false))
                continue
            }

            // Punctuation
            if isPunctChar(sc) {
                let start = i
                i += 1
                while i < n && isPunctChar(scalars[i]) {
                    i += 1
                }
                spans.append(SyntaxSpan(start: start, end: i, kind: "punct", answerable: false))
                continue
            }

            i += 1
        }
        return spans
    }

    private static func isDigit(_ sc: UnicodeScalar) -> Bool {
        sc.value >= 48 && sc.value <= 57
    }

    private static func isIdentStart(_ sc: UnicodeScalar) -> Bool {
        let v = sc.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 95
    }

    private static func isIdentContinue(_ sc: UnicodeScalar) -> Bool {
        isIdentStart(sc) || isDigit(sc)
    }

    private static func isOperatorChar(_ sc: UnicodeScalar) -> Bool {
        switch sc {
        case "*", "&", "+", "-", "=", ":", "!", "<", ">", "|", "^", "%", "/", "~":
            return true
        default:
            return false
        }
    }

    private static func isPunctChar(_ sc: UnicodeScalar) -> Bool {
        switch sc {
        case "(", ")", "{", "}", "[", "]", ".", ",", ";", "?":
            return true
        default:
            return false
        }
    }
}
