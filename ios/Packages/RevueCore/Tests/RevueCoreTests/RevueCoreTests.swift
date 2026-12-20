import Foundation
import XCTest
@testable import RevueCore

final class RevueCoreTests: XCTestCase {
    private func loadBTCDFixture() throws -> ReviewFixture {
        // Resolve fixtures/btcd-12-commits.json relative to this test file.
        let fileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = fileURL
            .deletingLastPathComponent() // RevueCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // RevueCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // revue
        let fixtureURL = repoRoot.appendingPathComponent("fixtures/btcd-12-commits.json")
        let data = try Data(contentsOf: fixtureURL)
        return try JSONDecoder().decode(ReviewFixture.self, from: data)
    }

    func testLeftHandPortraitLayoutMetrics() {
        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        XCTAssertEqual(layout.railRect.minX, 0, accuracy: 0.01)
        XCTAssertEqual(layout.railRect.width, 72, accuracy: 0.01)
        XCTAssertEqual(layout.gutterRect.minX, 72, accuracy: 0.01)
        XCTAssertEqual(layout.codeRect.minX, 116, accuracy: 0.01)
        XCTAssertEqual(layout.codeRect.width, 640, accuracy: 0.01)
        XCTAssertEqual(layout.stripRect.minX, 72, accuracy: 0.01)
        XCTAssertEqual(layout.stripRect.height, 72, accuracy: 0.01)
        XCTAssertGreaterThan(layout.readingLineY, 0)

        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)
        XCTAssertEqual(metrics.columns, 85)
    }

    func testBTCDFixtureDecodeAndCenterGlyphPickingProperty() throws {
        let fixture = try loadBTCDFixture()
        XCTAssertEqual(fixture.commits.count, 12)

        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)

        var checkedAnswerableTokens = 0
        for commit in fixture.commits.prefix(4) {
            let map = DisplayMap.build(commit: commit, metrics: metrics)
            XCTAssertGreaterThan(map.rows.count, 5)
            for row in map.rows {
                for tok in row.tokens where tok.answerable {
                    let rect = TokenPicker.glyphRect(for: tok, in: map)
                    let center = Point2D(x: rect.midX, y: rect.midY)
                    let picked = TokenPicker.pick(at: center, in: map, tunables: t)
                    XCTAssertEqual(picked?.primary.id, tok.id, "Center of '\(tok.text)' must pick itself")
                    checkedAnswerableTokens += 1
                    if checkedAnswerableTokens >= 400 { break }
                }
                if checkedAnswerableTokens >= 400 { break }
            }
            if checkedAnswerableTokens >= 400 { break }
        }
        XCTAssertGreaterThanOrEqual(checkedAnswerableTokens, 200)
    }

    func testNearMissSnapsToAnswerableNameAndOffersOrChip() {
        let line = DiffLine(
            kind: "add",
            oldNo: nil,
            newNo: 10,
            text: "\treturn sum + 42",
            spans: [
                SyntaxSpan(start: 1, end: 7, kind: "keyword", answerable: false),
                SyntaxSpan(start: 8, end: 11, kind: "ident", answerable: true),
                SyntaxSpan(start: 14, end: 16, kind: "number", answerable: false),
            ]
        )
        let commit = Commit(
            sha: "abc", shortSha: "abc", subject: "test", body: "", author: "a", authoredAt: "2026",
            files: [DiffFile(path: "a.go", oldPath: nil, change: "modified", language: "go", notes: nil, added: 1, deleted: 0,
                             hunks: [DiffHunk(oldStart: 10, oldCount: 0, newStart: 10, newCount: 1, section: nil, lines: [line])])]
        )
        let t = Tunables.default
        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4)
        let map = DisplayMap.build(commit: commit, metrics: metrics)
        let codeRow = map.rows.first(where: {
            if case .code = $0.kind { return true }
            return false
        })!
        let returnTok = codeRow.tokens.first(where: { $0.text == "return" })!
        let sumTok = codeRow.tokens.first(where: { $0.text == "sum" })!

        // Tap right edge of `return` (within 24 pt of answerable `sum`): `sum` wins, `return` is the "or" chip!
        let returnRect = TokenPicker.glyphRect(for: returnTok, in: map)
        let tapPoint = Point2D(x: returnRect.maxX - 1.0, y: returnRect.midY)
        let pick = TokenPicker.pick(at: tapPoint, in: map, tunables: t)
        XCTAssertEqual(pick?.primary.id, sumTok.id)
        XCTAssertEqual(pick?.secondary?.id, returnTok.id)

        // Rule 5: re-tapping outside `sum`'s glyphs while `sum` is picked must pick a different token (`return`).
        let retap = TokenPicker.pick(at: tapPoint, in: map, tunables: t, currentlyPicked: sumTok)
        XCTAssertEqual(retap?.primary.id, returnTok.id)
    }

    func testBidiControlEscapingAndNonASCIIFlag() {
        let trojan = "if accessLevel != \"\u{202E}user\" { return \u{03B1} }"
        let line = DiffLine(kind: "add", oldNo: nil, newNo: 1, text: trojan, spans: nil)
        let commit = Commit(
            sha: "1", shortSha: "1", subject: "bidi", body: "", author: "a", authoredAt: "2026",
            files: [DiffFile(path: "b.go", oldPath: nil, change: "modified", language: "go", notes: nil, added: 1, deleted: 0,
                             hunks: [DiffHunk(oldStart: 1, oldCount: 0, newStart: 1, newCount: 1, section: nil, lines: [line])])]
        )
        let map = DisplayMap.build(commit: commit, metrics: GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4))
        let codeRow = map.rows.last!
        XCTAssertTrue(codeRow.hasEscapedInvisible)
        XCTAssertTrue(codeRow.text.contains("[U+202E]"))
        XCTAssertTrue(codeRow.tokens.contains(where: { $0.hasNonASCII }))
    }

    func testNoCodeGestureSequenceCanDecideOrPush() throws {
        let fixture = try loadBTCDFixture()
        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)
        let map = DisplayMap.build(commit: fixture.commits[0], metrics: metrics)

        var state = ReviewState(commitCount: fixture.commits.count, tunables: t)
        // Deterministic LCG fuzz over 5,000 gestures on code/gutter/loupe/scroll/pinch/Next/Back/Home
        var seed: UInt64 = 0xDEADBEEF12345678
        func nextRand() -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return seed >> 32
        }

        for step in 0..<5000 {
            let x = Double(nextRand() % 640)
            let y = Double(nextRand() % UInt64(max(1, Int(map.totalHeightPt))))
            let dur = Int(nextRand() % 2000)
            let ev: ReducerEvent
            switch nextRand() % 9 {
            case 0: ev = .tapCode(point: Point2D(x: x, y: y), pressDurationMs: dur)
            case 1: ev = .tapGutter(rowIndex: 0, lineNo: 1, pressDurationMs: dur)
            case 2: ev = .stillPressLoupe(point: Point2D(x: x, y: y))
            case 3: ev = .loupeMove(point: Point2D(x: x, y: y))
            case 4: ev = .loupeEnd(point: Point2D(x: x, y: y))
            case 5: ev = .scrollCode(offsetY: y)
            case 6: ev = .pinchFontSize(deltaSteps: (step % 2 == 0) ? 1 : -1)
            case 7: ev = .tapHunkContext(target: ContextGapTarget(fileIndex: 0, gapIndex: 0), pressDurationMs: dur)
            default: ev = .tapRailKey(.next, pressDurationMs: 100, nowMs: Int64(step * 100))
            }
            let eff = GestureReducer.reduce(state: &state, event: ev, map: map, layout: layout, tunables: t)
            switch eff {
            case .decisionRecorded, .pushConfirmed:
                XCTFail("Safety violation: code/rail gesture \(ev) triggered \(eff)")
            default:
                break
            }
        }
        XCTAssertTrue(state.decisions.isEmpty)
    }

    func testDecisionArmingDelayAndTwoTapPushConfirm() throws {
        let fixture = try loadBTCDFixture()
        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)
        let map = DisplayMap.build(commit: fixture.commits[0], metrics: metrics)

        var state = ReviewState(commitCount: 1, tunables: t)
        // Jump to bottom and press Next to open decision card at t=1000ms (arms at 1400ms)
        state.scrollY = map.totalHeightPt
        _ = GestureReducer.reduce(state: &state, event: .tapRailKey(.next, pressDurationMs: 80, nowMs: 1000), map: map, layout: layout, tunables: t)
        XCTAssertEqual(state.screen, .decisionCard(armedAtMs: 1400))

        // Premature tap at 1200ms ignored
        let early = GestureReducer.reduce(state: &state, event: .tapDecisionButton(decision: .yes, nowMs: 1200), map: map, layout: layout, tunables: t)
        XCTAssertEqual(early, .none)

        // Armed tap at 1450ms approves single commit -> transitions to Push card
        let ok = GestureReducer.reduce(state: &state, event: .tapDecisionButton(decision: .yes, nowMs: 1450), map: map, layout: layout, tunables: t)
        XCTAssertEqual(ok, .decisionRecorded(commitIndex: 0, decision: .yes))
        XCTAssertEqual(state.screen, .pushCard(pushPressedAtMs: nil, pushButtonPoint: nil))

        // Push start at (200, 900), t=2000ms
        _ = GestureReducer.reduce(state: &state, event: .tapPushStart(point: Point2D(x: 200, y: 900), nowMs: 2000), map: map, layout: layout, tunables: t)

        // Too soon (2300ms) -> rejected
        XCTAssertEqual(
            GestureReducer.reduce(state: &state, event: .tapPushConfirm(point: Point2D(x: 500, y: 400), nowMs: 2300), map: map, layout: layout, tunables: t),
            .none
        )
        // Too close (< 200 pt) -> rejected
        XCTAssertEqual(
            GestureReducer.reduce(state: &state, event: .tapPushConfirm(point: Point2D(x: 250, y: 900), nowMs: 2800), map: map, layout: layout, tunables: t),
            .none
        )
        // Valid: >= 600ms and >= 200 pt apart -> push confirmed
        XCTAssertEqual(
            GestureReducer.reduce(state: &state, event: .tapPushConfirm(point: Point2D(x: 500, y: 400), nowMs: 2800), map: map, layout: layout, tunables: t),
            .pushConfirmed
        )
    }

    func testPickSpeedBenchmarkOnBTCDFixture() throws {
        let fixture = try loadBTCDFixture()
        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)
        // Pick largest commit in the 12-commit btcd branch
        let largest = fixture.commits.max(by: { a, b in
            a.files.reduce(0) { $0 + $1.added + $1.deleted } < b.files.reduce(0) { $0 + $1.added + $1.deleted }
        })!
        let map = DisplayMap.build(commit: largest, metrics: metrics)

        let totalH = max(1.0, map.totalHeightPt)
        var durationsUs: [Double] = []
        durationsUs.reserveCapacity(5000)

        for i in 0..<5000 {
            let pt = Point2D(x: Double((i * 37) % 600), y: Double(i) / 5000.0 * totalH)
            let t0 = Date().timeIntervalSinceReferenceDate
            _ = TokenPicker.pick(at: pt, in: map, tunables: t)
            let dtUs = (Date().timeIntervalSinceReferenceDate - t0) * 1_000_000.0
            durationsUs.append(dtUs)
        }
        durationsUs.sort()
        let p50 = durationsUs[2500]
        let p99 = durationsUs[4950]
        print(String(format: "[A5a-linux] 5000 picks on %d rows: p50=%.1f us, p99=%.1f us", map.rows.count, p50, p99))
        // Budget on device is < 1000 us (1 ms) at p99; assert generously in debug build on Linux (< 5000 us).
        XCTAssertLessThan(p99, 5000.0)
    }

    func testWholeFileDisplayMapAndLineLookup() {
        let lines = (1...50).map { n in
            DiffLine(kind: "context", oldNo: n, newNo: n, text: "func Fn\(n)() int { return \(n) }", spans: [
                SyntaxSpan(start: 0, end: 4, kind: "keyword", answerable: false),
                SyntaxSpan(start: 5, end: 7 + String(n).count, kind: "func", answerable: true),
            ])
        }
        let fc = FileContent(path: "pkg/demo.go", sha: "deadbeef123456", language: "go", lines: lines)
        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4)
        let map = DisplayMap.buildWholeFile(file: fc, metrics: metrics)
        XCTAssertEqual(map.rows.count, 51) // 1 file header + 50 lines
        XCTAssertEqual(map.rowIndex(forLineNo: 25), 25)
        let row25 = map.rows[25]
        XCTAssertTrue(row25.tokens.contains(where: { $0.text == "Fn25" && $0.answerable }))
    }

    func testReaderPreferencesOverrideAndLegacyServerBounds() throws {
        // Default preferences inherit base/server font size
        var server = Tunables.default
        server.fontSizePt = 14
        server.minFontSizePt = 12
        server.maxFontSizePt = 20

        let inherited = ReaderPreferences.default.applying(to: server)
        XCTAssertEqual(inherited.fontSizePt, 14)
        XCTAssertEqual(inherited.minFontSizePt, ReaderPreferences.supportedMinFontSizePt)
        XCTAssertEqual(inherited.maxFontSizePt, ReaderPreferences.supportedMaxFontSizePt)

        // Saved default wins over server tunables and is not clamped up by legacy 12pt server min
        let prefs = ReaderPreferences(defaultFontSizePt: 10, autoSaveFontSize: true)
        let merged = prefs.applying(to: server)
        XCTAssertEqual(merged.fontSizePt, 10)
        XCTAssertEqual(merged.minFontSizePt, 8)
        XCTAssertEqual(merged.maxFontSizePt, 24)

        // Out-of-range values clamp cleanly
        let clampedLow = ReaderPreferences(defaultFontSizePt: 2, autoSaveFontSize: false)
        XCTAssertEqual(clampedLow.defaultFontSizePt, ReaderPreferences.supportedMinFontSizePt)
        let clampedHigh = ReaderPreferences(defaultFontSizePt: 99, autoSaveFontSize: false)
        XCTAssertEqual(clampedHigh.defaultFontSizePt, ReaderPreferences.supportedMaxFontSizePt)

        // Codable round-trip
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(ReaderPreferences.self, from: data)
        XCTAssertEqual(decoded, prefs)
    }

    func testSetFontSizeAndReadingLineAnchorPreservation() throws {
        let fixture = try loadBTCDFixture()
        let prefs = ReaderPreferences(defaultFontSizePt: 11, autoSaveFontSize: true)
        let t = prefs.applying(to: .default)
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let map11 = DisplayMap.build(
            commit: fixture.commits[0],
            metrics: GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)
        )

        var state = ReviewState(commitCount: fixture.commits.count, tunables: t)
        XCTAssertEqual(state.fontSizePt, 11)

        // Open a line pane, then change font size -> keeps pane open for live re-anchoring and emits fontSizeChanged
        state.pane = .line(rowIndex: 2, lineNo: 10)
        let eff = GestureReducer.reduce(state: &state, event: .setFontSize(pt: 9), map: map11, layout: layout, tunables: t)
        XCTAssertEqual(eff, .fontSizeChanged(9))
        XCTAssertEqual(state.fontSizePt, 9)
        XCTAssertEqual(state.pane, .line(rowIndex: 2, lineNo: 10))

        // Repeated same size is a no-op
        let noop = GestureReducer.reduce(state: &state, event: .setFontSize(pt: 9), map: map11, layout: layout, tunables: t)
        XCTAssertEqual(noop, .none)

        // Clamped below minFontSizePt
        let lowEff = GestureReducer.reduce(state: &state, event: .setFontSize(pt: 1), map: map11, layout: layout, tunables: t)
        XCTAssertEqual(lowEff, .fontSizeChanged(8))
        XCTAssertEqual(state.fontSizePt, 8)

        // Reading-line anchor keeps logical code line pinned when resizing from 15pt to 10pt
        let map15 = DisplayMap.build(
            commit: fixture.commits[0],
            metrics: GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: 15, tabWidth: t.tabWidth)
        )
        let map10 = DisplayMap.build(
            commit: fixture.commits[0],
            metrics: GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: 10, tabWidth: t.tabWidth)
        )
        // Top stays at 0
        let topAnchor = try XCTUnwrap(map15.readingLineAnchor(scrollY: 0, readingLineY: layout.readingLineY))
        XCTAssertEqual(map10.scrollY(forAnchor: topAnchor, readingLineY: layout.readingLineY, viewportHeight: layout.codeRect.height), 0, accuracy: 0.01)

        // Mid-diff code line stays anchored near readingLineY
        if let midRow = map15.rows.dropFirst(map15.rows.count / 2).first(where: {
            if case .code = $0.kind { return !$0.isWrappedContinuation }
            return false
        }) {
            let startScrollY = max(2.0, map15.rowTopY(midRow.index) - layout.readingLineY)
            let anchor = try XCTUnwrap(map15.readingLineAnchor(scrollY: startScrollY, readingLineY: layout.readingLineY))
            let newScrollY = map10.scrollY(forAnchor: anchor, readingLineY: layout.readingLineY, viewportHeight: layout.codeRect.height)
            let landedIdx = try XCTUnwrap(map10.rowIndex(atY: newScrollY + layout.readingLineY))
            if newScrollY > 0 && newScrollY < max(0, map10.totalHeightPt - layout.codeRect.height) - 1 {
                XCTAssertEqual(map10.rows[landedIdx].kind, anchor.kind)
            }
        }

        // Measured cell width override updates columns accurately
        let measured = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4, narrowFont: true, measuredCellWidthPt: 9.0)
        XCTAssertEqual(measured.cellWidthPt, 9.0, accuracy: 0.001)
        XCTAssertEqual(measured.columns, 71)
    }

    func testCompareModelsDecodeNullArraysAndRangeDiffDisplayMap() throws {
        let json = """
        {
          "reviewId": "rev_1234",
          "repoName": "btcd",
          "branch": "feat",
          "againstRef": "origin/feat",
          "againstSha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "againstShortSha": "aaaaaaa",
          "againstSubject": "orig commit",
          "headSha": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "headShortSha": "bbbbbbb",
          "oldBaseSha": "1111111111111111111111111111111111111111",
          "newBaseSha": "2222222222222222222222222222222222222222",
          "relation": "rebased_rework",
          "baseMovedCommits": 3,
          "netDiffMethod": "merge_tree",
          "netDiffNote": "Rebased cleanly",
          "netDiff": {
            "sha": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "shortSha": "aaaaaaa..bbbbbbb",
            "subject": "Diff vs origin/feat",
            "body": "ok",
            "author": "Calvin",
            "authoredAt": "2026-12-07",
            "files": null
          },
          "entries": null,
          "rangeDiffText": " 1:  aaaaaaa =  1:  ccccccc unchanged\\n 2:  ddddddd !  2:  bbbbbbb reworked\\n    ## beta.go ##\\n    @@ -1,3 +1,3 @@\\n    -old line\\n    +new line\\n",
          "summary": {
            "unchanged": 1,
            "messageOnly": 0,
            "reworked": 1,
            "new": 0,
            "dropped": 0,
            "netFiles": 0,
            "netAdded": 0,
            "netDeleted": 0
          }
        }
        """
        let resp = try JSONDecoder().decode(ReviewCompareResponse.self, from: Data(json.utf8))
        XCTAssertEqual(resp.relation, "rebased_rework")
        XCTAssertEqual(resp.baseMovedCommits, 3)
        XCTAssertTrue(resp.netDiff.files.isEmpty)
        XCTAssertTrue(resp.entries.isEmpty)
        XCTAssertEqual(resp.summary.changedCommitCount, 1)

        // Verify cacheKey overrides commitSHA so CodeCanvasView invalidates layers cleanly
        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4)
        let netMap = DisplayMap.build(commit: resp.netDiff, metrics: metrics, cacheKey: "compare:net:1")
        XCTAssertEqual(netMap.commitSHA, "compare:net:1")

        let rangeMap = DisplayMap.buildRangeDiff(
            title: "Range-Diff vs origin/feat",
            subtitle: "rebased (+3)",
            text: resp.rangeDiffText ?? "",
            metrics: metrics,
            cacheKey: "compare:range:1"
        )
        XCTAssertEqual(rangeMap.commitSHA, "compare:range:1")
        XCTAssertTrue(rangeMap.rows.contains(where: { $0.kind == .fileHeader(fileIndex: 0) && $0.text.contains("beta.go") }))
        XCTAssertTrue(rangeMap.rows.contains(where: {
            if case .code(_, _, _, let dk) = $0.kind, dk == "add" { return $0.text.contains("+new line") }
            return false
        }))
        XCTAssertTrue(rangeMap.rows.contains(where: {
            if case .code(_, _, _, let dk) = $0.kind, dk == "del" { return $0.text.contains("-old line") }
            return false
        }))
    }

    func testMeasuredCellWidthMatchesRenderedLineAndRightmostTokens() {
        let importLine = DiffLine(
            kind: "context",
            oldNo: 26,
            newNo: 26,
            text: "\tldberrors \"github.com/syndtr/goleveldb/leveldb/errors\"",
            spans: [
                SyntaxSpan(start: 1, end: 10, kind: "ident", answerable: true),
                SyntaxSpan(start: 11, end: 54, kind: "string", answerable: false),
            ]
        )
        let blankLine = DiffLine(kind: "context", oldNo: 27, newNo: 27, text: ")", spans: [
            SyntaxSpan(start: 0, end: 1, kind: "punct", answerable: false),
        ])
        let commentLine = DiffLine(kind: "context", oldNo: 28, newNo: 28, text: "", spans: nil)
        let callLine = DiffLine(
            kind: "add",
            oldNo: nil,
            newNo: 32,
            text: "\tdatabaseHandle, err := database.Create(dbType, dbPath, blockDataNet)",
            spans: [
                SyntaxSpan(start: 1, end: 15, kind: "ident", answerable: true),
                SyntaxSpan(start: 17, end: 20, kind: "ident", answerable: true),
                SyntaxSpan(start: 24, end: 32, kind: "ident", answerable: true),
                SyntaxSpan(start: 33, end: 39, kind: "func", answerable: true),
                SyntaxSpan(start: 40, end: 46, kind: "ident", answerable: true),
                SyntaxSpan(start: 48, end: 54, kind: "ident", answerable: true),
                SyntaxSpan(start: 56, end: 68, kind: "ident", answerable: true),
            ]
        )
        let commit = Commit(
            sha: "ffldb1", shortSha: "ffldb1", subject: "test", body: "", author: "a", authoredAt: "2026",
            files: [DiffFile(path: "database/ffldb/whitebox_test.go", oldPath: nil, change: "modified", language: "go", notes: nil, added: 1, deleted: 0,
                             hunks: [DiffHunk(oldStart: 26, oldCount: 3, newStart: 26, newCount: 4, section: nil, lines: [importLine, blankLine, commentLine, callLine])])]
        )

        // Menlo 15pt actual advance width (~9.03076pt) on 640pt code column yields 70 columns, not 85.
        let menlo15Advance = 15.0 * (1233.0 / 2048.0)
        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4, narrowFont: true, measuredCellWidthPt: menlo15Advance)
        XCTAssertEqual(metrics.columns, 70)

        let map = DisplayMap.build(commit: commit, metrics: metrics)
        let t = Tunables.default

        let importRow = map.rows.first(where: { $0.newNo == 26 })!
        let githubTok = importRow.tokens.first(where: { $0.text == "github" })!
        let githubRect = TokenPicker.glyphRect(for: githubTok, in: map)
        XCTAssertEqual(githubTok.startCol, 15)
        XCTAssertEqual(githubTok.endCol, 21)
        XCTAssertEqual(githubRect.minX, 15.0 * menlo15Advance, accuracy: 0.001)
        XCTAssertEqual(githubRect.width, 6.0 * menlo15Advance, accuracy: 0.001)

        // Tapping the rightmost token (`errors`) at its actual rendered Menlo position must hit it cleanly.
        let errorsTok = importRow.tokens.first(where: { $0.text == "errors" })!
        let errorsRect = TokenPicker.glyphRect(for: errorsTok, in: map)
        let pickedErrors = TokenPicker.pick(at: Point2D(x: errorsRect.midX, y: errorsRect.midY), in: map, tunables: t)
        XCTAssertEqual(pickedErrors?.primary.id, errorsTok.id)

        // Long call line (72 visual cols > 70 cols) wraps cleanly instead of clipping, and its rightmost token is pickable.
        let callRow = map.rows.first(where: { $0.newNo == 32 })!
        let dbPathTok = callRow.tokens.first(where: { $0.text == "dbPath" })!
        let dbPathRect = TokenPicker.glyphRect(for: dbPathTok, in: map)
        let pickedDbPath = TokenPicker.pick(at: Point2D(x: dbPathRect.midX, y: dbPathRect.midY), in: map, tunables: t)
        XCTAssertEqual(pickedDbPath?.primary.id, dbPathTok.id)

        let blockPrefixTok = callRow.tokens.first(where: { $0.text.hasPrefix("blockData") })!
        XCTAssertTrue(blockPrefixTok.answerable)
        XCTAssertEqual(blockPrefixTok.sourceCharStart, 56)
        let blockRect = TokenPicker.glyphRect(for: blockPrefixTok, in: map)
        let pickedBlock = TokenPicker.pick(at: Point2D(x: blockRect.midX, y: blockRect.midY), in: map, tunables: t)
        XCTAssertEqual(pickedBlock?.primary.id, blockPrefixTok.id)
    }

    func testOverlappingHitBoxesPreferCloserTokenAndExactGlyphRetapClosesNonAnswerable() {
        let line = DiffLine(
            kind: "context",
            oldNo: 10,
            newNo: 10,
            text: "a b\tldberrors \"github\"",
            spans: [
                SyntaxSpan(start: 0, end: 1, kind: "ident", answerable: true),
                SyntaxSpan(start: 2, end: 3, kind: "ident", answerable: true),
                SyntaxSpan(start: 4, end: 13, kind: "ident", answerable: true),
                SyntaxSpan(start: 14, end: 22, kind: "string", answerable: false),
            ]
        )
        let commit = Commit(
            sha: "tok1", shortSha: "tok1", subject: "test", body: "", author: "a", authoredAt: "2026",
            files: [DiffFile(path: "a.go", oldPath: nil, change: "modified", language: "go", notes: nil, added: 1, deleted: 0,
                             hunks: [DiffHunk(oldStart: 10, oldCount: 1, newStart: 10, newCount: 1, section: nil, lines: [line])])]
        )
        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: 15, tabWidth: 4, narrowFont: false, measuredCellWidthPt: 9.0)
        let map = DisplayMap.build(commit: commit, metrics: metrics)
        let row = map.rows.first(where: { $0.newNo == 10 })!

        let tokA = row.tokens.first(where: { $0.text == "a" })!
        let tokB = row.tokens.first(where: { $0.text == "b" })!
        let rectA = TokenPicker.glyphRect(for: tokA, in: map)
        let rectB = TokenPicker.glyphRect(for: tokB, in: map)

        // Point inside the 1-space gap between `a` and `b`, much closer to `b` than `a`, must pick `b`.
        let nearB = Point2D(x: rectB.minX - 1.5, y: rectB.midY)
        XCTAssertEqual(TokenPicker.pick(at: nearB, in: map, tunables: t)?.primary.id, tokB.id)
        let nearA = Point2D(x: rectA.maxX + 1.5, y: rectA.midY)
        XCTAssertEqual(TokenPicker.pick(at: nearA, in: map, tunables: t)?.primary.id, tokA.id)

        // Tapping exact glyphs of an already-picked non-answerable token (`github`) within 24pt of `ldberrors`
        // must still return `github` so GestureReducer toggles the pane closed instead of jumping to `ldberrors`.
        let githubTok = row.tokens.first(where: { $0.text == "github" })!
        let githubRect = TokenPicker.glyphRect(for: githubTok, in: map)
        let leftOfGithub = Point2D(x: githubRect.minX + 2.0, y: githubRect.midY)
        let retap = TokenPicker.pick(at: leftOfGithub, in: map, tunables: t, currentlyPicked: githubTok)
        XCTAssertEqual(retap?.primary.id, githubTok.id)

        var state = ReviewState(commitCount: 1, tunables: t)
        state.pane = .token(PickResult(primary: githubTok, secondary: nil, primaryGlyphRect: githubRect))
        _ = GestureReducer.reduce(state: &state, event: .tapCode(point: leftOfGithub, pressDurationMs: 60), map: map, layout: layout, tunables: t)
        XCTAssertEqual(state.pane, .closed)
    }

    func testLoupeCancelClearsLoupeWithoutPickingAndRestRuleEnforced() {
        let line = DiffLine(
            kind: "add",
            oldNo: nil,
            newNo: 1,
            text: "\tdbPath := t.TempDir()",
            spans: [
                SyntaxSpan(start: 1, end: 7, kind: "ident", answerable: true),
                SyntaxSpan(start: 11, end: 12, kind: "ident", answerable: true),
                SyntaxSpan(start: 13, end: 20, kind: "func", answerable: true),
            ]
        )
        let commit = Commit(
            sha: "loupe1", shortSha: "loupe1", subject: "test", body: "", author: "a", authoredAt: "2026",
            files: [DiffFile(path: "a.go", oldPath: nil, change: "modified", language: "go", notes: nil, added: 1, deleted: 0,
                             hunks: [DiffHunk(oldStart: 1, oldCount: 0, newStart: 1, newCount: 1, section: nil, lines: [line])])]
        )
        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: 15, tabWidth: 4, narrowFont: false, measuredCellWidthPt: 9.0)
        let map = DisplayMap.build(commit: commit, metrics: metrics)
        let row = map.rows.first(where: { $0.newNo == 1 })!
        let tempDir = row.tokens.first(where: { $0.text == "TempDir" })!
        let rect = TokenPicker.glyphRect(for: tempDir, in: map)
        let center = Point2D(x: rect.midX, y: rect.midY)

        var state = ReviewState(commitCount: 1, tunables: t)

        // Starting loupe sets loupeToken, cancelling clears it without opening pane.
        _ = GestureReducer.reduce(state: &state, event: .stillPressLoupe(point: center), map: map, layout: layout, tunables: t)
        XCTAssertEqual(state.loupeToken?.id, tempDir.id)
        XCTAssertEqual(state.pane, .closed)

        _ = GestureReducer.reduce(state: &state, event: .loupeCancel, map: map, layout: layout, tunables: t)
        XCTAssertNil(state.loupeToken)
        XCTAssertEqual(state.pane, .closed)

        // Resting touch (> restThresholdMs) is ignored; normal quick tap (60ms) picks cleanly.
        _ = GestureReducer.reduce(state: &state, event: .tapCode(point: center, pressDurationMs: t.restThresholdMs + 100), map: map, layout: layout, tunables: t)
        XCTAssertEqual(state.pane, .closed)

        _ = GestureReducer.reduce(state: &state, event: .tapCode(point: center, pressDurationMs: 60), map: map, layout: layout, tunables: t)
        if case let .token(pick) = state.pane {
            XCTAssertEqual(pick.primary.id, tempDir.id)
        } else {
            XCTFail("Expected quick tap to pick TempDir")
        }
    }

    func testReturnToCodeDismissesDecisionAndPushCardsWithoutRestDelay() throws {
        let fixture = try loadBTCDFixture()
        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)
        let map = DisplayMap.build(commit: fixture.commits[0], metrics: metrics)

        var state = ReviewState(commitCount: fixture.commits.count, tunables: t)
        let bottomScroll = max(0, map.totalHeightPt - layout.codeRect.height)
        state.scrollY = bottomScroll

        // Reach decision card via rail Next button
        _ = GestureReducer.reduce(state: &state, event: .tapRailKey(.next, pressDurationMs: 80, nowMs: 1000), map: map, layout: layout, tunables: t)
        XCTAssertEqual(state.screen, .decisionCard(armedAtMs: 1400))

        // Resting press on rail Back (> restThresholdMs) is ignored, keeping the decision card open
        let ignored = GestureReducer.reduce(state: &state, event: .tapRailKey(.back, pressDurationMs: t.restThresholdMs + 100, nowMs: 3000), map: map, layout: layout, tunables: t)
        XCTAssertEqual(ignored, .none)
        XCTAssertEqual(state.screen, .decisionCard(armedAtMs: 1400))

        // Dedicated "Return to Code" action dismisses decision card immediately, preserving commit & scroll position
        let eff = GestureReducer.reduce(state: &state, event: .tapReturnToCode, map: map, layout: layout, tunables: t)
        XCTAssertEqual(eff, .none)
        XCTAssertEqual(state.screen, .code)
        XCTAssertEqual(state.commitIndex, 0)
        XCTAssertEqual(state.scrollY, bottomScroll, accuracy: 0.01)
        XCTAssertTrue(state.decisions.isEmpty)

        // Calling tapReturnToCode while already on code screen does not close an open pane
        state.pane = .line(rowIndex: 2, lineNo: 10)
        _ = GestureReducer.reduce(state: &state, event: .tapReturnToCode, map: map, layout: layout, tunables: t)
        XCTAssertEqual(state.screen, .code)
        XCTAssertEqual(state.pane, .line(rowIndex: 2, lineNo: 10))

        // Also returns from pushCard cleanly
        state.screen = .pushCard(pushPressedAtMs: nil, pushButtonPoint: nil)
        _ = GestureReducer.reduce(state: &state, event: .tapReturnToCode, map: map, layout: layout, tunables: t)
        XCTAssertEqual(state.screen, .code)
    }

    func testPeekModelsDecodeHoverBlocksNullSpansAndLegacyPayload() throws {
        // New server payload with hoverBlocks and snippetSpans (including defensive null row).
        let modernJSON = """
        {
          "found": true,
          "source": "gopls at f627d54f",
          "language": "go",
          "hover": "```go\\nfunc (rw *sync.RWMutex) RLock()\\n```",
          "hoverBlocks": [
            {
              "kind": "code",
              "language": "go",
              "lines": ["func (rw *sync.RWMutex) RLock()", ""],
              "spans": [
                [{"start": 0, "end": 4, "kind": "keyword"}, {"start": 24, "end": 29, "kind": "func", "answerable": true}],
                null
              ]
            }
          ],
          "definition": {
            "path": "sync/rwmutex.go",
            "inRepo": false,
            "line": 67,
            "character": 20,
            "snippetStartLine": 66,
            "snippetLines": ["", "func (rw *RWMutex) RLock() {"],
            "snippetSpans": [null, [{"start": 0, "end": 4, "kind": "keyword"}, {"start": 19, "end": 24, "kind": "func"}]]
          },
          "latencyMs": 4
        }
        """
        let decoded = try JSONDecoder().decode(PeekResponse.self, from: Data(modernJSON.utf8))
        XCTAssertEqual(decoded.hoverBlocks?.count, 1)
        XCTAssertEqual(decoded.hoverBlocks?[0].spans?.count, 2)
        XCTAssertEqual(decoded.hoverBlocks?[0].spans?[1], [])
        XCTAssertEqual(decoded.definition?.snippetSpans?.count, 2)
        XCTAssertEqual(decoded.definition?.snippetSpans?[0], [])
        XCTAssertEqual(decoded.definition?.snippetSpans?[1].first?.kind, "keyword")

        // Legacy server payload without hoverBlocks or snippetSpans still decodes cleanly.
        let legacyJSON = """
        {
          "found": true,
          "source": "gopls at f627d54f",
          "language": "go",
          "hover": "```go\\nfunc RLock()\\n```",
          "definition": {
            "path": "sync/rwmutex.go",
            "inRepo": false,
            "line": 67,
            "character": 0,
            "snippetStartLine": 67,
            "snippetLines": ["func (rw *RWMutex) RLock() {"]
          },
          "latencyMs": 3
        }
        """
        let legacy = try JSONDecoder().decode(PeekResponse.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.hoverBlocks)
        XCTAssertNil(legacy.definition?.snippetSpans)
    }

    func testPeekDocumentColorsGoplsHoverAndDefinitionSnippet() {
        let peek = PeekResponse(
            found: true,
            source: "gopls at f627d54f",
            language: "go",
            hover: "raw fallback unused when hoverBlocks present",
            hoverBlocks: [
                HoverBlock(
                    kind: "code",
                    language: "go",
                    lines: ["func (rw *sync.RWMutex) RLock()"],
                    spans: [[
                        SyntaxSpan(start: 0, end: 4, kind: "keyword", answerable: false),
                        SyntaxSpan(start: 9, end: 10, kind: "operator", answerable: false),
                        SyntaxSpan(start: 24, end: 29, kind: "func", answerable: true),
                    ]]
                ),
                HoverBlock(kind: "divider"),
                HoverBlock(
                    kind: "text",
                    lines: [
                        "### method `RLock`",
                        "See [RWMutex](file:///nix/store/gh3yzw1/share/go/src/sync/rwmutex.go#39,6) for **read** locks when n \\< m.",
                        "[`(sync.RWMutex).RLock` on pkg.go.dev](https://pkg.go.dev/sync#RWMutex.RLock)",
                    ]
                ),
            ],
            definition: DefinitionTarget(
                path: "sync/rwmutex.go",
                absolutePath: "/nix/store/gh3yzw1/share/go/src/sync/rwmutex.go",
                inRepo: false,
                line: 67,
                character: 20,
                snippetStartLine: 66,
                snippetLines: [
                    "// RLock locks rw.",
                    "func (rw *RWMutex) RLock() {",
                    "\tif race.Enabled { // \u{202E}bidi",
                ],
                snippetSpans: [
                    [SyntaxSpan(start: 0, end: 18, kind: "comment", answerable: false)],
                    [
                        SyntaxSpan(start: 0, end: 4, kind: "keyword", answerable: false),
                        SyntaxSpan(start: 9, end: 10, kind: "operator", answerable: false),
                        SyntaxSpan(start: 19, end: 24, kind: "func", answerable: true),
                    ],
                    [
                        SyntaxSpan(start: 1, end: 3, kind: "keyword", answerable: false),
                        SyntaxSpan(start: 19, end: 27, kind: "comment", answerable: false),
                    ],
                ]
            ),
            latencyMs: 4
        )

        let doc = PeekDocument.build(peek: peek, tabWidth: 4)
        let fullText = doc.plainText
        XCTAssertFalse(fullText.contains("```"), "Raw markdown fences must not appear")
        XCTAssertFalse(fullText.contains("file:///nix/store"), "Raw file:// markdown link targets must be stripped from prose")
        XCTAssertTrue(fullText.contains("See RWMutex for read locks when n < m."))
        XCTAssertTrue(fullText.contains("(sync.RWMutex).RLock on pkg.go.dev"))

        // Hover code block has syntax styles
        let sigLine = doc.lines[0]
        XCTAssertTrue(sigLine.isCodeLine)
        XCTAssertTrue(sigLine.runs.contains(PeekRun(text: "func", style: .syntax(kind: "keyword", nonASCII: false))))
        XCTAssertTrue(sigLine.runs.contains(PeekRun(text: "*", style: .syntax(kind: "operator", nonASCII: false))))
        XCTAssertTrue(sigLine.runs.contains(PeekRun(text: "RLock", style: .syntax(kind: "func", nonASCII: false))))

        // Prose heading, inline code, link, and bold styles
        let headingLine = doc.lines.first(where: { $0.plainText.contains("method RLock") })!
        XCTAssertTrue(headingLine.runs.contains(PeekRun(text: "method ", style: .heading)))
        XCTAssertTrue(headingLine.runs.contains(PeekRun(text: "RLock", style: .inlineCode)))

        let docLine = doc.lines.first(where: { $0.plainText.contains("See RWMutex") })!
        XCTAssertTrue(docLine.runs.contains(PeekRun(text: "RWMutex", style: .markdownLink)))
        XCTAssertTrue(docLine.runs.contains(PeekRun(text: "read", style: .bold)))

        // Definition section header + highlighted target line + syntax colors + tab expansion + bidi escape
        XCTAssertTrue(doc.lines.contains(where: { $0.runs == [PeekRun(text: "sync/rwmutex.go:67", style: .sectionHeader)] }))
        let targetDefLine = doc.lines.first(where: { $0.isHighlightedLine })!
        XCTAssertEqual(targetDefLine.runs.first, PeekRun(text: "▸  67  ", style: .gutterNumber(highlighted: true)))
        XCTAssertTrue(targetDefLine.runs.contains(PeekRun(text: "func", style: .syntax(kind: "keyword", nonASCII: false))))
        XCTAssertTrue(targetDefLine.runs.contains(PeekRun(text: "RLock", style: .syntax(kind: "func", nonASCII: false))))

        let bodyLine = doc.lines.last!
        XCTAssertFalse(bodyLine.plainText.contains("\t"), "Tabs must be expanded cleanly")
        XCTAssertTrue(bodyLine.plainText.contains("    if race.Enabled"))
        XCTAssertTrue(bodyLine.runs.contains(PeekRun(text: "[U+202E]", style: .syntax(kind: "bidi_escape", nonASCII: true))))
    }

    func testPeekDocumentFallbackHighlightingReferencesAndGutterLine() {
        // Legacy server response (no hoverBlocks, no snippetSpans): client parses markdown & colors fallback syntax.
        let legacyPeek = PeekResponse(
            found: true,
            source: "rust-analyzer at deadbeef",
            language: "rust",
            hover: "```no_run,rust\npub fn read<'a, 'b>(x: &'a str, y: &'b str) -> usize // get\n```\n\nSee [``foo`bar``](https://example.com) and `'x'`.\n\n```plaintext\nfunc plainOnly()\n```",
            hoverBlocks: nil,
            definition: DefinitionTarget(
                path: "src/lib.rs",
                absolutePath: nil,
                inRepo: true,
                line: 10,
                character: 7,
                snippetStartLine: 10,
                snippetLines: ["pub fn read(&self) -> usize { 42 }"],
                snippetSpans: nil
            ),
            latencyMs: 6
        )

        let doc = PeekDocument.build(peek: legacyPeek, tabWidth: 4)
        XCTAssertFalse(doc.plainText.contains("```"))
        let rustSig = doc.lines[0]
        XCTAssertTrue(rustSig.runs.contains(PeekRun(text: "pub", style: .syntax(kind: "keyword", nonASCII: false))))
        XCTAssertTrue(rustSig.runs.contains(PeekRun(text: "fn", style: .syntax(kind: "keyword", nonASCII: false))))
        XCTAssertTrue(rustSig.runs.contains(PeekRun(text: "'a", style: .syntax(kind: "type", nonASCII: false))))
        XCTAssertTrue(rustSig.runs.contains(PeekRun(text: "'b", style: .syntax(kind: "type", nonASCII: false))))
        XCTAssertFalse(rustSig.runs.contains(where: { $0.style == .syntax(kind: "string", nonASCII: false) }),
                       "Adjacent lifetimes <'a, 'b> must not be misparsed as a single-quoted string")
        XCTAssertTrue(rustSig.runs.contains(PeekRun(text: "// get", style: .syntax(kind: "comment", nonASCII: false))))

        // Double-backtick inline code inside markdown link unwraps cleanly
        let linkProse = doc.lines.first(where: { $0.plainText.contains("foo`bar") })!
        XCTAssertTrue(linkProse.runs.contains(PeekRun(text: "foo`bar", style: .markdownLink)))
        XCTAssertFalse(linkProse.plainText.contains("https://example.com"))

        // Explicit plaintext block must stay plain (not highlighted as Rust).
        let plainCodeLine = doc.lines.first(where: { $0.plainText == "func plainOnly()" })!
        XCTAssertEqual(plainCodeLine.runs, [PeekRun(text: "func plainOnly()", style: .plain)])

        // Definition line fallback colors number 42 and keyword pub/fn.
        let defLine = doc.lines.first(where: { $0.isHighlightedLine })!
        XCTAssertTrue(defLine.runs.contains(PeekRun(text: "42", style: .syntax(kind: "number", nonASCII: false))))

        // Reference site snippet highlighting
        let refSite = ReferenceSite(
            path: "calc.go",
            inChange: true,
            line: 9,
            character: 8,
            snippetStartLine: 8,
            snippetLines: ["func Caller() int {", "\treturn Sum(1, 2)"],
            snippetSpans: [
                [SyntaxSpan(start: 0, end: 4, kind: "keyword", answerable: false)],
                [
                    SyntaxSpan(start: 1, end: 7, kind: "keyword", answerable: false),
                    SyntaxSpan(start: 8, end: 11, kind: "func", answerable: true),
                ],
            ]
        )
        let refDoc = PeekDocument.build(referenceSite: refSite, language: "go", tabWidth: 4)
        XCTAssertEqual(refDoc.lines.count, 2)
        XCTAssertFalse(refDoc.lines[0].isHighlightedLine)
        XCTAssertTrue(refDoc.lines[1].isHighlightedLine)
        XCTAssertTrue(refDoc.lines[1].runs.contains(PeekRun(text: "return", style: .syntax(kind: "keyword", nonASCII: false))))
        XCTAssertTrue(refDoc.lines[1].runs.contains(PeekRun(text: "Sum", style: .syntax(kind: "func", nonASCII: false))))

        // Gutter line peek preserves DisplayRow token colors
        let diffLine = DiffLine(
            kind: "add",
            oldNo: nil,
            newNo: 10,
            text: "\treturn sum + 42",
            spans: [
                SyntaxSpan(start: 1, end: 7, kind: "keyword", answerable: false),
                SyntaxSpan(start: 8, end: 11, kind: "ident", answerable: true),
                SyntaxSpan(start: 14, end: 16, kind: "number", answerable: false),
            ]
        )
        let commit = Commit(
            sha: "abc", shortSha: "abc", subject: "test", body: "", author: "a", authoredAt: "2026",
            files: [DiffFile(path: "a.go", oldPath: nil, change: "modified", language: "go", notes: nil, added: 1, deleted: 0,
                             hunks: [DiffHunk(oldStart: 10, oldCount: 0, newStart: 10, newCount: 1, section: nil, lines: [diffLine])])]
        )
        let map = DisplayMap.build(commit: commit, metrics: GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4))
        let codeRow = map.rows.first(where: {
            if case .code = $0.kind { return true }
            return false
        })!
        let lineDoc = PeekDocument.build(displayRow: codeRow)
        XCTAssertEqual(lineDoc.plainText, "return sum + 42")
        XCTAssertTrue(lineDoc.lines[0].runs.contains(PeekRun(text: "return", style: .syntax(kind: "keyword", nonASCII: false))))
        XCTAssertTrue(lineDoc.lines[0].runs.contains(PeekRun(text: "42", style: .syntax(kind: "number", nonASCII: false))))
    }

    func testCollapseAndExpandFileDiffRowsAndDisclosure() throws {
        func makeLines(prefix: String, count: Int, startNo: Int) -> [DiffLine] {
            (0..<count).map { i in
                let no = startNo + i
                return DiffLine(
                    kind: (i % 2 == 0) ? "add" : "context",
                    oldNo: (i % 2 == 0) ? nil : no,
                    newNo: no,
                    text: "\t\(prefix)Val\(i) := compute(\(i))",
                    spans: [
                        SyntaxSpan(start: 1, end: 1 + prefix.count + 3 + String(i).count, kind: "ident", answerable: true),
                    ]
                )
            }
        }

        let commit = Commit(
            sha: "collapse_sha_1",
            shortSha: "collap1",
            subject: "Multi-file collapse test",
            body: "Body line",
            author: "calvin",
            authoredAt: "2026-12-07",
            files: [
                DiffFile(
                    path: "pkg/first.go",
                    oldPath: nil,
                    change: "modified",
                    language: "go",
                    notes: nil,
                    added: 3,
                    deleted: 0,
                    hunks: [
                        DiffHunk(oldStart: 1, oldCount: 2, newStart: 1, newCount: 3, section: "func A()", lines: makeLines(prefix: "a", count: 3, startNo: 1)),
                        DiffHunk(oldStart: 20, oldCount: 1, newStart: 21, newCount: 2, section: "func B()", lines: makeLines(prefix: "b", count: 2, startNo: 21)),
                    ]
                ),
                DiffFile(
                    path: "assets/logo.png",
                    oldPath: "assets/old_logo.png",
                    change: "renamed",
                    language: "",
                    notes: ["binary"],
                    added: 0,
                    deleted: 0,
                    hunks: []
                ),
                DiffFile(
                    path: "pkg/last.go",
                    oldPath: nil,
                    change: "added",
                    language: "go",
                    notes: nil,
                    added: 3,
                    deleted: 0,
                    hunks: [
                        DiffHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: 3, section: nil, lines: makeLines(prefix: "c", count: 3, startNo: 1)),
                    ]
                ),
            ]
        )

        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)
        let expandedMap = DisplayMap.build(commit: commit, metrics: metrics)

        XCTAssertEqual(expandedMap.collapsibleFileIndices, Set([0, 2]))
        XCTAssertTrue(expandedMap.collapsedFiles.isEmpty)

        let file0Idx = try XCTUnwrap(expandedMap.fileHeaderRowIndex(forFileIndex: 0))
        let file1Idx = try XCTUnwrap(expandedMap.fileHeaderRowIndex(forFileIndex: 1))
        let file2Idx = try XCTUnwrap(expandedMap.fileHeaderRowIndex(forFileIndex: 2))
        XCTAssertEqual(expandedMap.rows[file0Idx].disclosure, .expanded)
        XCTAssertEqual(expandedMap.rows[file1Idx].disclosure, .none)
        XCTAssertEqual(expandedMap.rows[file2Idx].disclosure, .expanded)

        var state = ReviewState(commitCount: 1, tunables: t)
        state.pane = .line(rowIndex: file0Idx + 2, lineNo: 1)

        // Resting press on file header (> restThresholdMs) is ignored
        let restEff = GestureReducer.reduce(
            state: &state,
            event: .tapFileHeader(fileIndex: 0, pressDurationMs: t.restThresholdMs + 100),
            map: expandedMap,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(restEff, .none)
        XCTAssertFalse(state.isFileCollapsed(0, inScope: commit.sha))

        // Tapping directly on file 0 header via tapCode collapses file 0 and closes the open pane
        let file0MidY = expandedMap.rowTopY(file0Idx) + expandedMap.rows[file0Idx].heightPt * 0.5
        let collapseEff = GestureReducer.reduce(
            state: &state,
            event: .tapCode(point: Point2D(x: 120, y: file0MidY), pressDurationMs: 60),
            map: expandedMap,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(collapseEff, .fileCollapseChanged(anchorFileIndex: 0, collapsed: true))
        XCTAssertEqual(state.pane, .closed)
        XCTAssertTrue(state.isFileCollapsed(0, inScope: commit.sha))

        let collapsedMap = DisplayMap.build(
            commit: commit,
            metrics: metrics,
            collapsedFiles: state.collapsedFiles(forScope: commit.sha)
        )
        XCTAssertEqual(collapsedMap.collapsedFiles, Set([0]))
        XCTAssertLessThan(collapsedMap.rows.count, expandedMap.rows.count)
        XCTAssertLessThan(collapsedMap.totalHeightPt, expandedMap.totalHeightPt)

        let cFile0Idx = try XCTUnwrap(collapsedMap.fileHeaderRowIndex(forFileIndex: 0))
        XCTAssertEqual(collapsedMap.rows[cFile0Idx].disclosure, .collapsed(hiddenLines: 5, hiddenHunks: 2))
        XCTAssertFalse(collapsedMap.rows.contains(where: {
            if case .hunkHeader(0, _) = $0.kind { return true }
            if case .code(0, _, _, _) = $0.kind { return true }
            return false
        }), "Collapsed file 0 must omit all of its hunk headers and code rows")
        XCTAssertTrue(collapsedMap.rows.contains(where: {
            if case .code(2, _, _, _) = $0.kind { return true }
            return false
        }), "Expanded file 2 rows must remain visible")

        // Tapping non-collapsible file 1 closes pane rather than collapsing or snapping to file 2 tokens
        let cFile1Idx = try XCTUnwrap(collapsedMap.fileHeaderRowIndex(forFileIndex: 1))
        state.pane = .line(rowIndex: cFile1Idx, lineNo: 0)
        let file1MidY = collapsedMap.rowTopY(cFile1Idx) + collapsedMap.rows[cFile1Idx].heightPt * 0.5
        let nonCollapsibleEff = GestureReducer.reduce(
            state: &state,
            event: .tapCode(point: Point2D(x: 80, y: file1MidY), pressDurationMs: 50),
            map: collapsedMap,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(nonCollapsibleEff, .none)
        XCTAssertEqual(state.pane, .closed)
        XCTAssertFalse(state.isFileCollapsed(1, inScope: commit.sha))

        // Collapse last file (file 2), then tap blank space well below totalHeightPt -> must NOT toggle file 2 back open
        let collapse2 = GestureReducer.reduce(
            state: &state,
            event: .tapFileHeader(fileIndex: 2, pressDurationMs: 50),
            map: collapsedMap,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(collapse2, .fileCollapseChanged(anchorFileIndex: 2, collapsed: true))
        let bothCollapsedMap = DisplayMap.build(
            commit: commit,
            metrics: metrics,
            collapsedFiles: state.collapsedFiles(forScope: commit.sha)
        )
        XCTAssertEqual(bothCollapsedMap.exactRowIndex(atY: bothCollapsedMap.totalHeightPt + 80), nil)
        let blankTapEff = GestureReducer.reduce(
            state: &state,
            event: .tapCode(point: Point2D(x: 100, y: bothCollapsedMap.totalHeightPt + 80), pressDurationMs: 50),
            map: bothCollapsedMap,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(blankTapEff, .none)
        XCTAssertTrue(state.isFileCollapsed(2, inScope: commit.sha))

        // Tapping gutter chevron on collapsed file 0 expands it back
        let expand0 = GestureReducer.reduce(
            state: &state,
            event: .tapGutter(rowIndex: cFile0Idx, lineNo: 0, pressDurationMs: 80),
            map: bothCollapsedMap,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(expand0, .fileCollapseChanged(anchorFileIndex: 0, collapsed: false))
        XCTAssertFalse(state.isFileCollapsed(0, inScope: commit.sha))

        // Whole-file DisplayMap is never collapsible
        let wholeFile = FileContent(
            path: "pkg/first.go",
            sha: "abc",
            language: "go",
            lines: makeLines(prefix: "w", count: 5, startNo: 1)
        )
        let wholeMap = DisplayMap.buildWholeFile(file: wholeFile, metrics: metrics)
        XCTAssertTrue(wholeMap.collapsibleFileIndices.isEmpty)
        XCTAssertEqual(wholeMap.rows[0].disclosure, .none)
        XCTAssertEqual(
            GestureReducer.reduce(state: &state, event: .tapFileHeader(fileIndex: 0, pressDurationMs: 40), map: wholeMap, layout: layout, tunables: t),
            .none
        )
    }

    func testCollapseAllExpandAllAndPerScopePersistence() throws {
        let fixture = try loadBTCDFixture()
        let multiFileCommits = fixture.commits.filter { c in
            c.files.filter({ !$0.hunks.isEmpty }).count >= 2
        }
        XCTAssertGreaterThanOrEqual(multiFileCommits.count, 2)
        let commitA = multiFileCommits[0]
        let commitB = multiFileCommits[1]

        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)
        let mapA = DisplayMap.build(commit: commitA, metrics: metrics)
        let mapB = DisplayMap.build(commit: commitB, metrics: metrics)

        var state = ReviewState(commitCount: fixture.commits.count, tunables: t)

        // Collapse first collapsible file in commit A
        let firstA = try XCTUnwrap(mapA.collapsibleFileIndices.min())
        _ = GestureReducer.reduce(
            state: &state,
            event: .tapFileHeader(fileIndex: firstA, pressDurationMs: 50),
            map: mapA,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(state.collapsedFiles(forScope: commitA.sha), Set([firstA]))
        XCTAssertTrue(state.collapsedFiles(forScope: commitB.sha).isEmpty)

        // Collapse all files in commit B; repeated collapse-all is a no-op
        let collapseAllB = GestureReducer.reduce(
            state: &state,
            event: .setAllFilesCollapsed(collapsed: true),
            map: mapB,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(collapseAllB, .fileCollapseChanged(anchorFileIndex: nil, collapsed: true))
        XCTAssertEqual(state.collapsedFiles(forScope: commitB.sha), mapB.collapsibleFileIndices)

        let repeatCollapseB = GestureReducer.reduce(
            state: &state,
            event: .setAllFilesCollapsed(collapsed: true),
            map: mapB,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(repeatCollapseB, .none)

        // Commit A retains its own independent collapsed state
        XCTAssertEqual(state.collapsedFiles(forScope: commitA.sha), Set([firstA]))

        // Expand all files in commit B clears commit B without affecting commit A
        let expandAllB = GestureReducer.reduce(
            state: &state,
            event: .setAllFilesCollapsed(collapsed: false),
            map: mapB,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(expandAllB, .fileCollapseChanged(anchorFileIndex: nil, collapsed: false))
        XCTAssertTrue(state.collapsedFiles(forScope: commitB.sha).isEmpty)
        XCTAssertEqual(state.collapsedFiles(forScope: commitA.sha), Set([firstA]))
    }

    func testStickyFileHeaderLayoutAndScrollAnchoringOnCollapse() throws {
        func makeFile(path: String, lineCount: Int) -> DiffFile {
            let lines = (1...lineCount).map { n in
                DiffLine(kind: "add", oldNo: nil, newNo: n, text: "line \(n) in \(path)", spans: nil)
            }
            return DiffFile(
                path: path,
                oldPath: nil,
                change: "modified",
                language: "go",
                notes: nil,
                added: lineCount,
                deleted: 0,
                hunks: [DiffHunk(oldStart: 1, oldCount: 0, newStart: 1, newCount: lineCount, section: nil, lines: lines)]
            )
        }

        let commit = Commit(
            sha: "sticky_sha",
            shortSha: "sticky1",
            subject: "Sticky header & anchor test",
            body: "",
            author: "calvin",
            authoredAt: "2026-12-07",
            files: [
                makeFile(path: "a.go", lineCount: 40),
                makeFile(path: "b.go", lineCount: 40),
                makeFile(path: "c.go", lineCount: 40),
            ]
        )

        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4)
        let viewportH = 600.0
        let mapAllOpen = DisplayMap.build(commit: commit, metrics: metrics)

        let f0Top = try XCTUnwrap(mapAllOpen.fileHeaderTopY(forFileIndex: 0))
        let f1Top = try XCTUnwrap(mapAllOpen.fileHeaderTopY(forFileIndex: 1))
        let f2Top = try XCTUnwrap(mapAllOpen.fileHeaderTopY(forFileIndex: 2))
        let f0HeaderH = mapAllOpen.rows[try XCTUnwrap(mapAllOpen.fileHeaderRowIndex(forFileIndex: 0))].heightPt

        // At top and at exact file 0 header: no sticky header needed
        XCTAssertNil(mapAllOpen.stickyFileHeader(forScrollY: 0))
        XCTAssertNil(mapAllOpen.stickyFileHeader(forScrollY: f0Top))

        // Mid-way through file 0: sticky pins file 0 right at scrollY
        let midF0 = f0Top + 200
        let stickyMid = try XCTUnwrap(mapAllOpen.stickyFileHeader(forScrollY: midF0))
        XCTAssertEqual(stickyMid.fileIndex, 0)
        XCTAssertEqual(stickyMid.topY, midF0, accuracy: 0.01)

        // Approaching file 1 header: sticky pushes up smoothly so it kisses file 1 top without overlap
        let nearF1 = f1Top - 12
        let stickyPush = try XCTUnwrap(mapAllOpen.stickyFileHeader(forScrollY: nearF1))
        XCTAssertEqual(stickyPush.fileIndex, 0)
        XCTAssertEqual(stickyPush.topY, f1Top - f0HeaderH, accuracy: 0.01)

        // Scroll anchor case 1: collapsing file 0 via sticky header (while scrolled mid-way into file 0)
        // lands file 0's collapsed header cleanly at the top of the viewport.
        let mapF0Collapsed = DisplayMap.build(commit: commit, metrics: metrics, collapsedFiles: [0])
        let scrollAfterStickyCollapse = DisplayMap.scrollYAfterCollapseChange(
            oldMap: mapAllOpen,
            newMap: mapF0Collapsed,
            oldScrollY: midF0,
            viewportHeight: viewportH,
            anchorFileIndex: 0
        )
        XCTAssertEqual(scrollAfterStickyCollapse, f0Top, accuracy: 0.01)

        // Collapsed file 0 never produces a sticky header
        XCTAssertNil(mapF0Collapsed.stickyFileHeader(forScrollY: f0Top + 10))

        // Scroll anchor case 2: tapping on-screen file 1 header keeps it pinned at exact same screen Y
        let oldScrollShowingF1 = f1Top - 150
        let mapF1Collapsed = DisplayMap.build(commit: commit, metrics: metrics, collapsedFiles: [1])
        let scrollAfterInlineCollapse = DisplayMap.scrollYAfterCollapseChange(
            oldMap: mapAllOpen,
            newMap: mapF1Collapsed,
            oldScrollY: oldScrollShowingF1,
            viewportHeight: viewportH,
            anchorFileIndex: 1
        )
        let newF1Top = try XCTUnwrap(mapF1Collapsed.fileHeaderTopY(forFileIndex: 1))
        XCTAssertEqual(newF1Top - scrollAfterInlineCollapse, 150, accuracy: 0.01)

        // Expanding file 1 back keeps it pinned at the exact same screen Y
        let scrollAfterInlineExpand = DisplayMap.scrollYAfterCollapseChange(
            oldMap: mapF1Collapsed,
            newMap: mapAllOpen,
            oldScrollY: scrollAfterInlineCollapse,
            viewportHeight: viewportH,
            anchorFileIndex: 1
        )
        XCTAssertEqual(f1Top - scrollAfterInlineExpand, 150, accuracy: 0.01)

        // Scroll anchor case 3: collapsing file 2 while scrolled near bottom clamps to valid maxScroll
        let nearBottom = max(0, mapAllOpen.totalHeightPt - viewportH)
        let mapF2Collapsed = DisplayMap.build(commit: commit, metrics: metrics, collapsedFiles: [2])
        let scrollAfterBottomCollapse = DisplayMap.scrollYAfterCollapseChange(
            oldMap: mapAllOpen,
            newMap: mapF2Collapsed,
            oldScrollY: nearBottom,
            viewportHeight: viewportH,
            anchorFileIndex: 2
        )
        XCTAssertLessThanOrEqual(scrollAfterBottomCollapse, max(0, mapF2Collapsed.totalHeightPt - viewportH) + 0.01)
        XCTAssertGreaterThanOrEqual(scrollAfterBottomCollapse, 0)
        XCTAssertGreaterThan(f2Top, f1Top)
    }

    func testReviewReloadPreservesVisibleCode() throws {
        func file(_ path: String, _ text: [String]) -> DiffFile {
            let lines = text.enumerated().map { i, line in
                DiffLine(kind: "add", oldNo: nil, newNo: i + 1, text: line, spans: nil)
            }
            return DiffFile(
                path: path, oldPath: nil, change: "added", language: "go", notes: nil, added: lines.count, deleted: 0,
                hunks: [DiffHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: lines.count, section: nil, lines: lines)]
            )
        }
        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4)
        var lines = (1...40).map { "line \($0)" }
        lines[1] = "return nil"
        lines[24] = "return nil"
        let before = Commit(sha: "a", shortSha: "a", subject: "Before", body: "", author: "", authoredAt: "",
                            files: [file("b.go", lines)])
        let oldMap = DisplayMap.build(commit: before, metrics: metrics)
        let row = try XCTUnwrap(oldMap.rowIndex(inFile: 0, forNewLineNo: 20))
        let oldY = oldMap.rowTopY(row) - 97.5

        var updated = ["inserted"] + lines
        updated[25] = "edited"
        let after = Commit(sha: "b", shortSha: "b", subject: "After", body: "", author: "", authoredAt: "",
                           files: [file("a.go", lines), file("b.go", updated)])
        let newMap = DisplayMap.build(commit: after, metrics: metrics)
        let newRow = try XCTUnwrap(newMap.rowIndex(inFile: 1, forNewLineNo: 21))
        for readingLine in [row, row + 5] {
            let restored = DisplayMap.scrollYAfterReviewReload(
                oldMap: oldMap, newMap: newMap, oldScrollY: oldY,
                readingLineY: oldMap.rowTopY(readingLine) - oldY + 2, viewportHeight: 300
            )
            XCTAssertEqual(newMap.rowTopY(newRow) - restored, 97.5, accuracy: 0.01)
        }

        let bottom = DisplayMap.scrollYAfterReviewReload(
            oldMap: oldMap, newMap: newMap, oldScrollY: oldMap.contentHeightPt - 300,
            readingLineY: 100, viewportHeight: 300
        )
        XCTAssertEqual(bottom, newMap.contentHeightPt - 300, accuracy: 0.01)
    }

    func testRangeDiffPerFileCollapseAndStickyHeader() throws {
        let rangeDiff = """
         1:  aaaaaaa !  1:  bbbbbbb reworked commit
            @@ Metadata
            Author: Calvin
            ## alpha.go ##
            @@ -1,2 +1,2 @@
            -old alpha
            +new alpha
            ## beta.go ##
            @@ -5,2 +5,2 @@
            -old beta
            +new beta
         2:  ccccccc =  2:  ddddddd unchanged commit
        """
        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4)
        let openMap = DisplayMap.buildRangeDiff(
            title: "Range-Diff",
            subtitle: "rebased",
            text: rangeDiff,
            metrics: metrics,
            cacheKey: "range:test"
        )
        XCTAssertEqual(openMap.collapsibleFileIndices, Set([0, 1]))
        let alphaIdx = try XCTUnwrap(openMap.fileHeaderRowIndex(forFileIndex: 0))
        let betaIdx = try XCTUnwrap(openMap.fileHeaderRowIndex(forFileIndex: 1))
        XCTAssertTrue(openMap.rows[alphaIdx].text.contains("alpha.go"))
        XCTAssertTrue(openMap.rows[betaIdx].text.contains("beta.go"))

        let alphaCollapsed = DisplayMap.buildRangeDiff(
            title: "Range-Diff",
            subtitle: "rebased",
            text: rangeDiff,
            metrics: metrics,
            cacheKey: "range:test",
            collapsedFiles: [0]
        )
        let cAlphaIdx = try XCTUnwrap(alphaCollapsed.fileHeaderRowIndex(forFileIndex: 0))
        XCTAssertEqual(alphaCollapsed.rows[cAlphaIdx].disclosure, .collapsed(hiddenLines: 2, hiddenHunks: 1))
        XCTAssertTrue(alphaCollapsed.rows.contains(where: { $0.text.contains("Author: Calvin") }), "Metadata before first file banner stays visible")
        XCTAssertFalse(alphaCollapsed.rows.contains(where: { $0.text.contains("new alpha") }), "Collapsed alpha.go diff lines must be hidden")
        XCTAssertTrue(alphaCollapsed.rows.contains(where: { $0.text.contains("new beta") }), "Expanded beta.go diff lines must remain visible")

        // Sticky header for beta.go must NOT bleed into commit 2's pair header
        let commit2RowIdx = try XCTUnwrap(openMap.rows.firstIndex(where: { $0.text.contains("unchanged commit") }))
        XCTAssertNil(openMap.stickyFileHeader(forScrollY: openMap.rowTopY(commit2RowIdx) + 5))
    }

    func testAgentEditModelsDecodeNullFieldsAndAnchorExtraction() throws {
        let jobJSON = """
        {
          "id": "edit_abc123",
          "reviewId": "rev_1",
          "repoPath": "/repo",
          "branch": "feat/x",
          "backend": "agy",
          "targetSha": "11111111112222222222",
          "targetShortSha": "1111111111",
          "targetSubject": "feat: verify block",
          "oldHeadSha": "33333333334444444444",
          "status": "running",
          "progress": null,
          "commentIds": null,
          "comments": null,
          "revertible": false,
          "createdAt": "2026-12-08T00:00:00Z",
          "updatedAt": "2026-12-08T00:00:01Z"
        }
        """
        let job = try JSONDecoder().decode(AgentEditJob.self, from: Data(jobJSON.utf8))
        XCTAssertEqual(job.backend, "agy")
        XCTAssertTrue(job.isRunning)
        XCTAssertEqual(job.progress, [])
        XCTAssertEqual(job.comments, [])

        let lines = [
            DiffLine(kind: "context", oldNo: 10, newNo: 10, text: "func VerifyHeader(h *BlockHeader) error {", spans: [
                SyntaxSpan(start: 5, end: 17, kind: "func", answerable: true),
                SyntaxSpan(start: 21, end: 32, kind: "type", answerable: true),
            ]),
            DiffLine(kind: "del", oldNo: 11, newNo: nil, text: "\tif h.Nonce == 0 { return errOld }", spans: nil),
            DiffLine(kind: "add", oldNo: nil, newNo: 11, text: "\tif h.Timestamp.After(maxAllowedTime) { return ErrTimeTooNew }", spans: [
                SyntaxSpan(start: 6, end: 15, kind: "ident", answerable: true),
                SyntaxSpan(start: 22, end: 36, kind: "ident", answerable: true),
                SyntaxSpan(start: 47, end: 60, kind: "ident", answerable: true),
            ]),
        ]
        let commit = Commit(
            sha: "abcdef0123456789",
            shortSha: "abcdef0123",
            subject: "check header timestamp",
            body: "",
            author: "calvin",
            authoredAt: "2026-12-08",
            files: [DiffFile(
                path: "blockchain/validate.go",
                oldPath: nil,
                change: "modified",
                language: "go",
                notes: nil,
                added: 1,
                deleted: 1,
                hunks: [DiffHunk(oldStart: 10, oldCount: 2, newStart: 10, newCount: 2, section: "VerifyHeader", lines: lines)]
            )]
        )
        let map = DisplayMap.build(commit: commit, metrics: GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4))

        let addRow = try XCTUnwrap(map.rows.first(where: {
            if case .code(_, _, _, "add") = $0.kind { return true }
            return false
        }))
        let addAnchor = try XCTUnwrap(LineCommentAnchor.fromDiffRow(rowIndex: addRow.index, tokenText: "maxAllowedTime", in: map, commit: commit))
        XCTAssertEqual(addAnchor.filePath, "blockchain/validate.go")
        XCTAssertEqual(addAnchor.line, 11)
        XCTAssertEqual(addAnchor.side, "new")
        XCTAssertEqual(addAnchor.tokenText, "maxAllowedTime")
        XCTAssertEqual(addAnchor.contextLines.count, 3)
        XCTAssertTrue(addAnchor.contextualIdentifiers.contains("maxAllowedTime"))
        XCTAssertTrue(addAnchor.contextualIdentifiers.contains("VerifyHeader"))
        XCTAssertTrue(addAnchor.contextualIdentifiers.contains("validate.go"))

        let delRow = try XCTUnwrap(map.rows.first(where: {
            if case .code(_, _, _, "del") = $0.kind { return true }
            return false
        }))
        let delAnchor = try XCTUnwrap(LineCommentAnchor.fromDiffRow(rowIndex: delRow.index, in: map, commit: commit))
        XCTAssertEqual(delAnchor.side, "old")
        XCTAssertEqual(delAnchor.oldLine, 11)
        XCTAssertNil(delAnchor.newLine)

        let openComment = LineComment(
            id: "cmt_1",
            reviewId: "rev_1",
            commitSha: commit.sha,
            commitKey: "k1",
            filePath: "blockchain/validate.go",
            line: 11,
            oldLine: nil,
            newLine: 11,
            side: "new",
            lineText: addAnchor.lineText,
            tokenText: "maxAllowedTime",
            body: "Use adjustedTime instead",
            status: "open",
            createdAt: "2026-12-08T00:00:00Z",
            updatedAt: "2026-12-08T00:00:00Z"
        )
        let appliedComment = LineComment(
            id: "cmt_2",
            reviewId: "rev_1",
            commitSha: commit.sha,
            commitKey: "k1",
            filePath: "blockchain/validate.go",
            line: 10,
            oldLine: 10,
            newLine: 10,
            side: "context",
            body: "Already applied",
            status: "applied",
            createdAt: "2026-12-08T00:00:00Z",
            updatedAt: "2026-12-08T00:00:00Z"
        )
        let marked = map.commentedRowIndices(for: [openComment, appliedComment], in: commit)
        XCTAssertTrue(marked.contains(addRow.index))
        XCTAssertFalse(marked.contains(where: { map.rows[$0].newNo == 10 }))
    }

    func testDiffContextExpansionLeadingInterHunkMergeAndTrailingEOF() throws {
        // Construct a 100-line source file and a modified diff with 2 hunks:
        // - Hunk 0: old 45..50 (6 lines) -> new 45..52 (8 lines, +2 net delta)
        // - Inter-hunk gap: new 53..81 (29 hidden lines; old 51..79)
        // - Hunk 1: old 80..85 (6 lines) -> new 82..87 (6 lines)
        // - Trailing gap: new 88..100 (13 hidden lines; old 86..98)
        let sections = [
            1: "",
            16: "func readBlock()",
            41: "func fetchUndoBlock()",
            68: "func writeBlock()",
            79: "func storeUndoBlock()",
        ]
        let fullLines: [DiffLine] = (1...100).map { n in
            if let section = sections[n + 1] {
                return DiffLine(kind: "context", oldNo: n, newNo: n, text: section, spans: nil)
            }
            return DiffLine(
                kind: "context",
                oldNo: n,
                newNo: n,
                text: "\tval\(n) := fetchBlock(\(n))",
                spans: [
                    SyntaxSpan(start: 1, end: 4 + String(n).count, kind: "ident", answerable: true),
                    SyntaxSpan(start: 8 + String(n).count, end: 18 + String(n).count, kind: "func", answerable: true),
                ]
            )
        }
        func sliceFile(_ range: ClosedRange<Int>) -> FileContent {
            let lo = max(1, range.lowerBound)
            let hi = min(100, range.upperBound)
            let slice = (lo <= hi) ? Array(fullLines[(lo - 1)...(hi - 1)]) : []
            return FileContent(
                path: "blockchain/indexers/flat.go",
                sha: "deadbeef1234",
                language: "go",
                lines: slice,
                totalLines: 100,
                startLine: slice.isEmpty ? nil : lo,
                endLine: slice.isEmpty ? nil : hi,
                sections: sections.filter { range.contains($0.key) }
            )
        }

        let hunk0Lines: [DiffLine] = [
            DiffLine(kind: "context", oldNo: 45, newNo: 45, text: fullLines[44].text, spans: fullLines[44].spans),
            DiffLine(kind: "context", oldNo: 46, newNo: 46, text: fullLines[45].text, spans: fullLines[45].spans),
            DiffLine(kind: "context", oldNo: 47, newNo: 47, text: fullLines[46].text, spans: fullLines[46].spans),
            DiffLine(kind: "add", oldNo: nil, newNo: 48, text: "\tif undoBytes == nil {", spans: nil),
            DiffLine(kind: "add", oldNo: nil, newNo: 49, text: "\t\treturn nil, nil, errMissing", spans: nil),
            DiffLine(kind: "context", oldNo: 48, newNo: 50, text: fullLines[49].text, spans: fullLines[49].spans),
            DiffLine(kind: "context", oldNo: 49, newNo: 51, text: fullLines[50].text, spans: fullLines[50].spans),
            DiffLine(kind: "context", oldNo: 50, newNo: 52, text: fullLines[51].text, spans: fullLines[51].spans),
        ]
        let hunk1Lines: [DiffLine] = (0..<6).map { i in
            let oldN = 80 + i
            let newN = 82 + i
            return DiffLine(kind: "context", oldNo: oldN, newNo: newN, text: fullLines[newN - 1].text, spans: fullLines[newN - 1].spans)
        }

        let modFile = DiffFile(
            path: "blockchain/indexers/flat.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 2,
            deleted: 0,
            hunks: [
                DiffHunk(oldStart: 45, oldCount: 6, newStart: 45, newCount: 8, section: "func fetchUndoBlock()", lines: hunk0Lines),
                DiffHunk(oldStart: 80, oldCount: 6, newStart: 82, newCount: 6, section: "func storeUndoBlock()", lines: hunk1Lines),
            ]
        )
        let addedFile = DiffFile(
            path: "new.go",
            oldPath: nil,
            change: "added",
            language: "go",
            notes: nil,
            added: 1,
            deleted: 0,
            hunks: [DiffHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, section: nil, lines: [
                DiffLine(kind: "add", oldNo: nil, newNo: 1, text: "package p", spans: nil),
            ])]
        )
        let deletedFile = DiffFile(
            path: "old.go",
            oldPath: nil,
            change: "deleted",
            language: "go",
            notes: nil,
            added: 0,
            deleted: 1,
            hunks: [DiffHunk(oldStart: 1, oldCount: 1, newStart: 0, newCount: 0, section: nil, lines: [
                DiffLine(kind: "del", oldNo: 1, newNo: nil, text: "package old", spans: nil),
            ])]
        )
        let binaryFile = DiffFile(
            path: "icon.png",
            oldPath: nil,
            change: "modified",
            language: "",
            notes: ["binary"],
            added: 0,
            deleted: 0,
            hunks: []
        )

        XCTAssertTrue(DiffContextExpander.isFileExpandable(modFile))
        XCTAssertFalse(DiffContextExpander.isFileExpandable(addedFile))
        XCTAssertFalse(DiffContextExpander.isFileExpandable(deletedFile))
        XCTAssertFalse(DiffContextExpander.isFileExpandable(binaryFile))

        let commit = Commit(
            sha: "deadbeef1234",
            shortSha: "deadbeef",
            subject: "fix undo block",
            body: "",
            author: "calvin",
            authoredAt: "2026-12-08",
            files: [modFile, addedFile, deletedFile, binaryFile]
        )
        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4)

        // Offline mode (contextExpansionEnabled == false): no controls and no trailing bar
        let offlineExpanded = DiffContextExpander.expandCommit(commit, contextExpansionEnabled: false)
        XCTAssertNil(offlineExpanded.hunkLeadingControlsByFile[0][0])
        XCTAssertNil(offlineExpanded.hunkLeadingControlsByFile[0][1])
        XCTAssertNil(offlineExpanded.trailingControlsByFile[0])

        // Live mode initial state: leading (.up), inter-hunk (.both), and trailing (.down) controls on modFile only
        let initExpanded = DiffContextExpander.expandCommit(commit, contextExpansionEnabled: true)
        let c0 = try XCTUnwrap(initExpanded.hunkLeadingControlsByFile[0][0])
        XCTAssertEqual(c0.target, ContextGapTarget(fileIndex: 0, gapIndex: 0))
        XCTAssertEqual(c0.direction, .up)
        XCTAssertEqual(c0.hiddenLines, 44)
        XCTAssertEqual(c0.nextRevealLines, 20)
        XCTAssertFalse(c0.willCompleteGap)
        XCTAssertEqual(c0.badgeText, "+20L")

        let c1 = try XCTUnwrap(initExpanded.hunkLeadingControlsByFile[0][1])
        XCTAssertEqual(c1.target, ContextGapTarget(fileIndex: 0, gapIndex: 1))
        XCTAssertEqual(c1.direction, .both)
        XCTAssertEqual(c1.hiddenLines, 29)
        XCTAssertEqual(c1.badgeText, "+20L")

        let cTail = try XCTUnwrap(initExpanded.trailingControlsByFile[0])
        XCTAssertEqual(cTail.target, ContextGapTarget(fileIndex: 0, gapIndex: 2))
        XCTAssertEqual(cTail.direction, .down)
        XCTAssertNil(cTail.hiddenLines)
        XCTAssertEqual(cTail.badgeText, "+20L")
        XCTAssertNil(initExpanded.trailingControlsByFile[1])
        XCTAssertNil(initExpanded.trailingControlsByFile[2])
        XCTAssertNil(initExpanded.trailingControlsByFile[3])

        // 1. Expand Gap 0 (leading) once -> reveals lines 25..44 with prefetch 1..44
        var expState = FileContextExpansionState()
        var cache = CachedFileLines()
        let leadPlan1 = try XCTUnwrap(DiffContextExpander.planExpansion(file: modFile, fileIndex: 0, state: expState, gapIndex: 0))
        XCTAssertEqual(leadPlan1.requiredLineRanges, [25...44])
        XCTAssertEqual(leadPlan1.fetchLineRanges, [1...44])
        for r in leadPlan1.fetchLineRanges { cache.ingest(sliceFile(r)) }
        expState = leadPlan1.nextState
        expState.knownTotalLines = cache.totalLines

        let afterLead1 = DiffContextExpander.expandFile(
            modFile,
            fileIndex: 0,
            expansion: expState,
            cachedLines: cache,
            contextExpansionEnabled: true
        )
        XCTAssertEqual(afterLead1.file.hunks[0].oldStart, 25)
        XCTAssertEqual(afterLead1.file.hunks[0].newStart, 25)
        XCTAssertEqual(afterLead1.file.hunks[0].section, "func readBlock()")
        XCTAssertEqual(afterLead1.file.hunks[1].section, "func storeUndoBlock()")
        XCTAssertEqual(afterLead1.file.hunks[0].newCount, 28)
        XCTAssertEqual(afterLead1.file.hunks[0].lines.first?.newNo, 25)
        XCTAssertEqual(afterLead1.file.hunks[0].lines.first?.oldNo, 25)
        XCTAssertEqual(afterLead1.hunkLeadingControls[0]?.hiddenLines, 24)
        XCTAssertEqual(afterLead1.hunkLeadingControls[0]?.willCompleteGap, true)
        XCTAssertEqual(afterLead1.hunkLeadingControls[0]?.badgeText, "+24L")

        // 2. Tap Gap 0 again -> already cached via prefetch (0 missing ranges!), auto-bridges remaining 24 lines to line 1
        let leadPlan2 = try XCTUnwrap(DiffContextExpander.planExpansion(file: modFile, fileIndex: 0, state: expState, gapIndex: 0))
        XCTAssertEqual(leadPlan2.requiredLineRanges, [1...24])
        XCTAssertTrue(cache.missingRanges(for: leadPlan2.requiredLineRanges).isEmpty, "Prefetch should satisfy tap 2 with zero network")
        expState = leadPlan2.nextState
        let afterLead2 = DiffContextExpander.expandFile(
            modFile,
            fileIndex: 0,
            expansion: expState,
            cachedLines: cache,
            contextExpansionEnabled: true
        )
        XCTAssertEqual(afterLead2.file.hunks[0].oldStart, 1)
        XCTAssertEqual(afterLead2.file.hunks[0].newStart, 1)
        XCTAssertNil(afterLead2.file.hunks[0].section)
        XCTAssertNil(afterLead2.hunkLeadingControls[0], "No control remains once leading context reaches line 1")

        // 3. Expand Gap 1 (inter-hunk, 29 hidden lines): tap 1 reveals 10 down (53..62) and 10 up (72..81), leaving 9
        let midPlan1 = try XCTUnwrap(DiffContextExpander.planExpansion(file: modFile, fileIndex: 0, state: expState, gapIndex: 1))
        XCTAssertEqual(midPlan1.direction, .both)
        XCTAssertEqual(midPlan1.requiredLineRanges, [53...62, 72...81])
        for r in midPlan1.fetchLineRanges { cache.ingest(sliceFile(r)) }
        expState = midPlan1.nextState

        let afterMid1 = DiffContextExpander.expandFile(
            modFile,
            fileIndex: 0,
            expansion: expState,
            cachedLines: cache,
            contextExpansionEnabled: true
        )
        XCTAssertEqual(afterMid1.file.hunks.count, 2)
        // Check exact oldNo = newNo - 2 delta on downward & upward expanded context lines!
        XCTAssertEqual(afterMid1.file.hunks[0].lines.last?.newNo, 62)
        XCTAssertEqual(afterMid1.file.hunks[0].lines.last?.oldNo, 60)
        XCTAssertEqual(afterMid1.file.hunks[1].lines.first?.newNo, 72)
        XCTAssertEqual(afterMid1.file.hunks[1].lines.first?.oldNo, 70)
        XCTAssertEqual(afterMid1.file.hunks[1].oldStart, 70)
        XCTAssertEqual(afterMid1.file.hunks[1].newStart, 72)
        XCTAssertEqual(afterMid1.file.hunks[1].section, "func writeBlock()")
        let midCtrl = try XCTUnwrap(afterMid1.hunkLeadingControls[1])
        XCTAssertEqual(midCtrl.target, ContextGapTarget(fileIndex: 0, gapIndex: 1))
        XCTAssertEqual(midCtrl.hiddenLines, 9)
        XCTAssertTrue(midCtrl.willCompleteGap)
        XCTAssertEqual(midCtrl.badgeText, "all 9L")

        // 4. Tap Gap 1 again -> bridges remaining 9 lines (63..71) and MERGES Hunk 0 + Hunk 1 into ONE hunk!
        let midPlan2 = try XCTUnwrap(DiffContextExpander.planExpansion(file: modFile, fileIndex: 0, state: expState, gapIndex: 1))
        XCTAssertEqual(midPlan2.requiredLineRanges, [63...71])
        for r in midPlan2.fetchLineRanges { cache.ingest(sliceFile(r)) }
        expState = midPlan2.nextState

        let afterMerge = DiffContextExpander.expandCommit(
            commit,
            expansionsByFile: [0: expState],
            cachedLinesByPath: [modFile.path: cache],
            contextExpansionEnabled: true
        )
        XCTAssertEqual(afterMerge.commit.files[0].hunks.count, 1, "Bridged hunks must merge into one continuous hunk")
        XCTAssertEqual(afterMerge.commit.files[0].hunks[0].newStart, 1)
        XCTAssertEqual(afterMerge.commit.files[0].hunks[0].newCount, 87)
        // Trailing control STILL preserves canonical gapIndex == 2 (original hunk count) after the merge!
        let postMergeTail = try XCTUnwrap(afterMerge.trailingControlsByFile[0])
        XCTAssertEqual(postMergeTail.target, ContextGapTarget(fileIndex: 0, gapIndex: 2))
        XCTAssertEqual(postMergeTail.hiddenLines, 13)
        XCTAssertTrue(postMergeTail.willCompleteGap)
        XCTAssertEqual(postMergeTail.badgeText, "+13L")

        // Verify newly expanded context line supports token picking and LineCommentAnchor extraction
        let mergedMap = DisplayMap.build(expanded: afterMerge, metrics: metrics)
        let row65Idx = try XCTUnwrap(mergedMap.rowIndex(inFile: 0, forNewLineNo: 65))
        let row65 = mergedMap.rows[row65Idx]
        XCTAssertEqual(row65.oldNo, 63)
        XCTAssertEqual(row65.newNo, 65)
        XCTAssertTrue(row65.tokens.contains(where: { $0.text == "fetchBlock" && $0.answerable }))
        let anchor65 = try XCTUnwrap(LineCommentAnchor.fromDiffRow(rowIndex: row65Idx, tokenText: "fetchBlock", in: mergedMap, commit: afterMerge.commit))
        XCTAssertEqual(anchor65.line, 65)
        XCTAssertEqual(anchor65.oldLine, 63)
        XCTAssertEqual(anchor65.newLine, 65)
        XCTAssertEqual(anchor65.side, "context")

        // 5. Expand trailing gap (gapIndex 2) -> reveals lines 88..100 and removes trailing bar at EOF!
        let tailPlan = try XCTUnwrap(DiffContextExpander.planExpansion(file: modFile, fileIndex: 0, state: expState, gapIndex: 2))
        XCTAssertEqual(tailPlan.requiredLineRanges, [88...100])
        for r in tailPlan.fetchLineRanges { cache.ingest(sliceFile(r)) }
        expState = tailPlan.nextState

        let afterEOF = DiffContextExpander.expandCommit(
            commit,
            expansionsByFile: [0: expState],
            cachedLinesByPath: [modFile.path: cache],
            contextExpansionEnabled: true
        )
        XCTAssertEqual(afterEOF.commit.files[0].hunks[0].newCount, 100)
        XCTAssertEqual(afterEOF.commit.files[0].hunks[0].lines.last?.newNo, 100)
        XCTAssertEqual(afterEOF.commit.files[0].hunks[0].lines.last?.oldNo, 98)
        XCTAssertNil(afterEOF.trailingControlsByFile[0], "Trailing control must disappear once EOF is reached")

        // 6. First trailing probe with a <=4-line sliver (23 trailing lines) auto-bridges cleanly to EOF
        let probeFile = DiffFile(
            path: "probe.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 0,
            deleted: 0,
            hunks: [DiffHunk(oldStart: 70, oldCount: 8, newStart: 70, newCount: 8, section: nil, lines: Array(fullLines[69..<77]))]
        )
        let probePlan = try XCTUnwrap(DiffContextExpander.planExpansion(file: probeFile, fileIndex: 0, state: FileContextExpansionState(), gapIndex: 1))
        XCTAssertTrue(probePlan.isTrailingProbe)
        XCTAssertEqual(probePlan.nextState.trailingDownRevealed, 20)
        let bridged = DiffContextExpander.clampedState(probePlan.nextState, for: probeFile, totalLines: 100, autoBridgeTrailing: true)
        XCTAssertEqual(bridged.trailingDownRevealed, 23, "23 remaining lines (3-line sliver after 20) must auto-bridge to EOF")

        // 7. File whose last hunk ends with '\ No newline at end of file' on a new/context line suppresses trailing bar
        let noNewlineFile = DiffFile(
            path: "no_nl.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 1,
            deleted: 1,
            hunks: [DiffHunk(oldStart: 10, oldCount: 1, newStart: 10, newCount: 1, section: nil, lines: [
                DiffLine(kind: "del", oldNo: 10, newNo: nil, text: "old", spans: nil),
                DiffLine(kind: "no_newline", oldNo: nil, newNo: nil, text: "\\ No newline at end of file", spans: nil),
                DiffLine(kind: "add", oldNo: nil, newNo: 10, text: "new", spans: nil),
                DiffLine(kind: "no_newline", oldNo: nil, newNo: nil, text: "\\ No newline at end of file", spans: nil),
            ])]
        )
        XCTAssertTrue(DiffContextExpander.lastHunkEndsAtNewEOF(noNewlineFile))
        let noNLExpanded = DiffContextExpander.expandFile(noNewlineFile, fileIndex: 0, contextExpansionEnabled: true)
        XCTAssertNotNil(noNLExpanded.hunkLeadingControls[0], "Leading lines 1..9 are still expandable")
        XCTAssertNil(noNLExpanded.trailingControl, "Trailing bar must not appear when new side ends with no_newline")
    }

    func testHunkContextTapGestureSafetyAndScrollAnchoring() throws {
        let fullLines: [DiffLine] = (1...120).map { n in
            DiffLine(
                kind: "context",
                oldNo: n,
                newNo: n,
                text: "\titem\(n) := compute(\(n))",
                spans: [SyntaxSpan(start: 1, end: 5 + String(n).count, kind: "ident", answerable: true)]
            )
        }
        var cache = CachedFileLines()
        cache.ingest(FileContent(path: "a.go", sha: "s1", language: "go", lines: fullLines, totalLines: 120, startLine: 1, endLine: 120))

        let file = DiffFile(
            path: "a.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 0,
            deleted: 0,
            hunks: [
                DiffHunk(oldStart: 40, oldCount: 5, newStart: 40, newCount: 5, section: "func first()", lines: Array(fullLines[39..<44])),
                DiffHunk(oldStart: 95, oldCount: 5, newStart: 95, newCount: 5, section: "func second()", lines: Array(fullLines[94..<99])),
            ]
        )
        let commit = Commit(sha: "s1", shortSha: "s1", subject: "test", body: "", author: "c", authoredAt: "2026", files: [file])
        let t = Tunables.default
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let metrics = GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: t.fontSizePt, tabWidth: t.tabWidth)

        let expanded0 = DiffContextExpander.expandCommit(commit, cachedLinesByPath: ["a.go": cache], contextExpansionEnabled: true)
        let map0 = DisplayMap.build(expanded: expanded0, metrics: metrics)

        let gap0Target = ContextGapTarget(fileIndex: 0, gapIndex: 0)
        let gap1Target = ContextGapTarget(fileIndex: 0, gapIndex: 1)
        let gap0RowIdx = try XCTUnwrap(map0.hunkHeaderRowIndex(for: gap0Target))
        let gap0MidY = map0.rowTopY(gap0RowIdx) + map0.rows[gap0RowIdx].heightPt * 0.5

        var state = ReviewState(commitCount: 1, tunables: t)
        state.pane = .line(rowIndex: gap0RowIdx + 1, lineNo: 40)

        // Resting press (> restThresholdMs) on hunk header is ignored
        let restEff = GestureReducer.reduce(
            state: &state,
            event: .tapHunkContext(target: gap0Target, pressDurationMs: t.restThresholdMs + 100),
            map: map0,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(restEff, .none)

        // Tapping directly on the expandable `@@` row via tapCode closes open pane and emits expandHunkContext
        // (never snapping 24pt away to the code token on line 40 below!)
        let codeTapEff = GestureReducer.reduce(
            state: &state,
            event: .tapCode(point: Point2D(x: 80, y: gap0MidY), pressDurationMs: 60),
            map: map0,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(codeTapEff, .expandHunkContext(target: gap0Target))
        XCTAssertEqual(state.pane, .closed)

        // Tapping the gutter chevron of the hunk header also emits expandHunkContext
        let gutterTapEff = GestureReducer.reduce(
            state: &state,
            event: .tapGutter(rowIndex: gap0RowIdx, lineNo: 0, pressDurationMs: 60),
            map: map0,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(gutterTapEff, .expandHunkContext(target: gap0Target))

        // While loading, tapping the same gap is a clean no-op
        let loadingExpanded = DiffContextExpander.expandCommit(
            commit,
            cachedLinesByPath: ["a.go": cache],
            contextExpansionEnabled: true,
            loadingGaps: [gap0Target]
        )
        let loadingMap = DisplayMap.build(expanded: loadingExpanded, metrics: metrics)
        XCTAssertEqual(loadingMap.hunkHeaderRow(for: gap0Target)?.contextControl?.badgeText, "loading...")
        let loadingTap = GestureReducer.reduce(
            state: &state,
            event: .tapHunkContext(target: gap0Target, pressDurationMs: 50),
            map: loadingMap,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(loadingTap, .none)

        // Non-expandable hunk header (offline mode) closes pane cleanly instead of snapping to adjacent code tokens
        let offlineMap = DisplayMap.build(commit: commit, metrics: metrics)
        let offlineHunkIdx = try XCTUnwrap(offlineMap.rows.firstIndex(where: { $0.kind == .hunkHeader(fileIndex: 0, hunkIndex: 0) }))
        let offlineMidY = offlineMap.rowTopY(offlineHunkIdx) + offlineMap.rows[offlineHunkIdx].heightPt * 0.5
        state.pane = .line(rowIndex: offlineHunkIdx + 1, lineNo: 40)
        let offlineTap = GestureReducer.reduce(
            state: &state,
            event: .tapCode(point: Point2D(x: 40, y: offlineMidY), pressDurationMs: 50),
            map: offlineMap,
            layout: layout,
            tunables: t
        )
        XCTAssertEqual(offlineTap, .none)
        XCTAssertEqual(state.pane, .closed)

        // Scroll anchoring: expanding inter-hunk gap (.both) keeps the tapped `@@` row pinned at exact screen Y
        // (while 10 lines expand upward above it and 10 lines expand downward below it!)
        let viewportH = 400.0
        let planMid = try XCTUnwrap(DiffContextExpander.planExpansion(file: file, fileIndex: 0, state: FileContextExpansionState(), gapIndex: 1))
        let expandedMid = DiffContextExpander.expandCommit(
            commit,
            expansionsByFile: [0: planMid.nextState],
            cachedLinesByPath: ["a.go": cache],
            contextExpansionEnabled: true
        )
        let mapMid = DisplayMap.build(expanded: expandedMid, metrics: metrics)
        XCTAssertEqual(expandedMid.commit.files[0].hunks[1].section, "func second()")
        let oldGap1Idx = try XCTUnwrap(map0.hunkHeaderRowIndex(for: gap1Target))
        let newGap1Idx = try XCTUnwrap(mapMid.hunkHeaderRowIndex(for: gap1Target))
        let oldGap1Top = map0.rowTopY(oldGap1Idx)
        let newGap1Top = mapMid.rowTopY(newGap1Idx)
        XCTAssertGreaterThan(newGap1Top, oldGap1Top, "10 lines inserted above inter-hunk @@ row must shift it down")

        let oldScroll = max(0, oldGap1Top - 180)
        let oldScreenY = oldGap1Top - oldScroll
        let anchoredScroll = DisplayMap.scrollYAfterContextExpansion(
            oldMap: map0,
            newMap: mapMid,
            oldScrollY: oldScroll,
            viewportHeight: viewportH,
            target: gap1Target,
            direction: .both,
            anchorNewLineNo: planMid.anchorNewLineNo
        )
        XCTAssertEqual(newGap1Top - anchoredScroll, oldScreenY, accuracy: 0.01)

        // Scroll anchoring: expanding leading gap (.up) near top keeps `@@` row pinned right under finger
        let planLead = try XCTUnwrap(DiffContextExpander.planExpansion(file: file, fileIndex: 0, state: FileContextExpansionState(), gapIndex: 0))
        let expandedLead = DiffContextExpander.expandCommit(
            commit,
            expansionsByFile: [0: planLead.nextState],
            cachedLinesByPath: ["a.go": cache],
            contextExpansionEnabled: true
        )
        let mapLead = DisplayMap.build(expanded: expandedLead, metrics: metrics)
        let leadAnchored = DisplayMap.scrollYAfterContextExpansion(
            oldMap: map0,
            newMap: mapLead,
            oldScrollY: 0,
            viewportHeight: viewportH,
            target: gap0Target,
            direction: .up,
            anchorNewLineNo: planLead.anchorNewLineNo
        )
        XCTAssertEqual(leadAnchored, 0, accuracy: 0.01)
    }

    func testFullWidthDockLayoutAndOptionalRailWithSubBar() {
        let t = Tunables.default
        let full = LayoutMetrics.compute(
            sceneWidth: 756,
            sceneHeight: 1158,
            tunables: t,
            safeAreaTop: 24,
            safeAreaBottom: 20,
            topBarHeight: 46,
            subBarHeight: 40,
            bottomBarHeight: 52,
            showRail: false,
            fullWidthBars: true
        )
        XCTAssertEqual(full.railRect.width, 0, accuracy: 0.01)
        XCTAssertEqual(full.topBarRect, Rect2D(x: 0, y: 0, width: 756, height: 70))
        XCTAssertEqual(full.subBarRect, Rect2D(x: 0, y: 70, width: 756, height: 40))
        XCTAssertEqual(full.gutterRect.minX, 0, accuracy: 0.01)
        XCTAssertEqual(full.codeRect.minX, 44, accuracy: 0.01)
        XCTAssertEqual(full.codeRect.width, 712, accuracy: 0.01)
        XCTAssertEqual(full.codeRect.minY, 110, accuracy: 0.01)
        XCTAssertEqual(full.stripRect, Rect2D(x: 0, y: 1086, width: 756, height: 72))
        XCTAssertEqual(full.safeAreaBottom, 20, accuracy: 0.01)

        // With optional thumb rail enabled in fullWidthBars mode, top & bottom bars stay full width (no bottom-left L-gap)
        let withRail = LayoutMetrics.compute(
            sceneWidth: 756,
            sceneHeight: 1158,
            tunables: t,
            safeAreaTop: 24,
            safeAreaBottom: 20,
            topBarHeight: 46,
            subBarHeight: 0,
            bottomBarHeight: 52,
            showRail: true,
            fullWidthBars: true
        )
        XCTAssertEqual(withRail.topBarRect.width, 756, accuracy: 0.01)
        XCTAssertEqual(withRail.stripRect.minX, 0, accuracy: 0.01)
        XCTAssertEqual(withRail.stripRect.width, 756, accuracy: 0.01)
        XCTAssertEqual(withRail.railRect.minY, 70, accuracy: 0.01)
        XCTAssertEqual(withRail.railRect.maxY, withRail.stripRect.minY, accuracy: 0.01)
        XCTAssertEqual(withRail.codeRect.width, 640, accuracy: 0.01)
    }

    func testExtendedReaderPreferencesAndDirectDecisionToggle() throws {
        // Legacy JSON missing newly added chrome preferences decodes cleanly with safe defaults
        let legacyJSON = #"{"defaultFontSizePt":13,"autoSaveFontSize":false,"preferredAgentBackend":"claude"}"#
        let decodedLegacy = try JSONDecoder().decode(ReaderPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.defaultFontSizePt, 13)
        XCTAssertFalse(decodedLegacy.autoSaveFontSize)
        XCTAssertEqual(decodedLegacy.preferredAgentBackend, "claude")
        XCTAssertNil(decodedLegacy.preferredTheme)
        XCTAssertFalse(decodedLegacy.showThumbRail)
        XCTAssertFalse(decodedLegacy.showReadingGuide)
        XCTAssertFalse(decodedLegacy.showDecisionControls)

        // Full preferences apply theme and railSide onto server tunables
        let custom = ReaderPreferences(
            defaultFontSizePt: 14,
            autoSaveFontSize: true,
            preferredAgentBackend: "agy",
            preferredTheme: "light",
            showThumbRail: true,
            preferredRailSide: .right,
            showReadingGuide: true,
            showDecisionControls: true
        )
        let applied = custom.applying(to: .default)
        XCTAssertEqual(applied.fontSizePt, 14)
        XCTAssertEqual(applied.theme, "light")
        XCTAssertEqual(applied.railSide, .right)

        // Direct toolbar decision toggle does not hijack screen into full-screen decisionCard
        let line = DiffLine(kind: "add", oldNo: nil, newNo: 1, text: "var x = 1", spans: nil)
        let commit = Commit(
            sha: "abc", shortSha: "abc", subject: "test", body: "", author: "a", authoredAt: "2026",
            files: [DiffFile(path: "a.go", oldPath: nil, change: "added", language: "go", notes: nil, added: 1, deleted: 0,
                             hunks: [DiffHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, section: nil, lines: [line])])]
        )
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: applied, showRail: false, fullWidthBars: true)
        let map = DisplayMap.build(commit: commit, metrics: GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: 14, tabWidth: 4))
        var state = ReviewState(commitCount: 1, tunables: applied)

        // Cannot open push card before approval
        XCTAssertEqual(GestureReducer.reduce(state: &state, event: .openPushCard, map: map, layout: layout, tunables: applied), .none)
        XCTAssertEqual(state.screen, .code)

        // Approve toggles on cleanly while staying on .code
        let rec = GestureReducer.reduce(state: &state, event: .toggleCommitDecision(decision: .yes), map: map, layout: layout, tunables: applied)
        XCTAssertEqual(rec, .decisionRecorded(commitIndex: 0, decision: .yes))
        XCTAssertEqual(state.screen, .code)
        XCTAssertTrue(state.allCommitsApproved)

        // Now openPushCard transitions cleanly into two-tap Push card
        _ = GestureReducer.reduce(state: &state, event: .openPushCard, map: map, layout: layout, tunables: applied)
        XCTAssertEqual(state.screen, .pushCard(pushPressedAtMs: nil, pushButtonPoint: nil))

        // Return to code and tap Yes again -> toggles back to undecided
        _ = GestureReducer.reduce(state: &state, event: .tapReturnToCode, map: map, layout: layout, tunables: applied)
        let undone = GestureReducer.reduce(state: &state, event: .toggleCommitDecision(decision: .yes), map: map, layout: layout, tunables: applied)
        XCTAssertEqual(undone, .decisionUndone(commitIndex: 0))
        XCTAssertEqual(state.decisions[0], .undecided)
        XCTAssertFalse(state.allCommitsApproved)
    }

    func testCommitMessageTapSelectionAnchorIdentifiersMarkersAndWrapping() {
        let longBodyLine = "Furthermore, Forest.Undo does not verify prevRoots, so falling through to deserializeUndoBlock without validating the deleted leaf count would silently corrupt the forest."
        let commitBody = """
        emptyUndoBlock was previously defined as serializeUndoBlock(&utreexo.Proof{}, nil).

        \(longBodyLine)
        """
        let codeLine = DiffLine(
            kind: "add",
            oldNo: nil,
            newNo: 42,
            text: "func fetchUndoBlock() error { return nil }",
            spans: [SyntaxSpan(start: 5, end: 19, kind: "func", answerable: true)]
        )
        let commit = Commit(
            sha: "1e72233e00000000000000000000000000000001",
            shortSha: "1e72233e",
            subject: "indexers: fix pruned flat undo sentinel collision",
            body: commitBody,
            author: "Calvin",
            authoredAt: "2026-12-08",
            files: [
                DiffFile(
                    path: "indexers/flatutreexoproofindex.go",
                    oldPath: nil,
                    change: "modified",
                    language: "go",
                    notes: nil,
                    added: 1,
                    deleted: 0,
                    hunks: [
                        DiffHunk(oldStart: 42, oldCount: 0, newStart: 42, newCount: 1, section: nil, lines: [codeLine])
                    ]
                )
            ]
        )

        // Force narrow columns so `longBodyLine` wraps across multiple visual rows.
        let metrics = GridMetrics(codeWidthPt: 340, fontSizePt: 14, tabWidth: 4)
        let map = DisplayMap.build(commit: commit, metrics: metrics)

        XCTAssertEqual(map.rows[0].kind, .commitHeader)
        XCTAssertEqual(map.rows[0].commitMessageLine, 1)

        // Line 1 = subject, line 2 = separator, line 3 = first body line, line 4 = blank, line 5 = longBodyLine.
        let line5Rows = map.rows.filter { $0.commitMessageLine == 5 }
        XCTAssertGreaterThanOrEqual(line5Rows.count, 2, "Expected long commit body line to wrap onto >= 2 rows")
        XCTAssertFalse(line5Rows[0].isWrappedContinuation)
        XCTAssertTrue(line5Rows[1].isWrappedContinuation)
        XCTAssertEqual(map.rowIndex(forCommitMessageLine: 5), line5Rows[0].index)

        // Tapping directly on the wrapped second visual segment of line 5 selects commit message line 5!
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: .default)
        var state = ReviewState(commitCount: 1, tunables: .default)
        let wrappedRow = line5Rows[1]
        let tapPoint = Point2D(x: 90, y: map.rowTopY(wrappedRow.index) + wrappedRow.heightPt * 0.5)

        // Resting touch longer than restThresholdMs must be ignored.
        _ = GestureReducer.reduce(
            state: &state,
            event: .tapCode(point: tapPoint, pressDurationMs: Tunables.default.restThresholdMs + 100),
            map: map,
            layout: layout,
            tunables: .default
        )
        XCTAssertEqual(state.pane, .closed)
        XCTAssertEqual(state.screen, .code)

        // Normal tap selects the commit message line; tapping it again closes the pane.
        let effect = GestureReducer.reduce(
            state: &state,
            event: .tapCode(point: tapPoint, pressDurationMs: 60),
            map: map,
            layout: layout,
            tunables: .default
        )
        XCTAssertEqual(effect, .none)
        XCTAssertEqual(state.pane, .line(rowIndex: wrappedRow.index, lineNo: 5))
        XCTAssertEqual(state.screen, .code)

        _ = GestureReducer.reduce(
            state: &state,
            event: .tapCode(point: tapPoint, pressDurationMs: 60),
            map: map,
            layout: layout,
            tunables: .default
        )
        XCTAssertEqual(state.pane, .closed)

        // Anchor extraction from the wrapped continuation row must return the FULL unwrapped commit line & speech hints.
        let anchor = LineCommentAnchor.fromDiffRow(rowIndex: wrappedRow.index, in: map, commit: commit)
        XCTAssertNotNil(anchor)
        XCTAssertTrue(anchor?.isCommitMessage == true)
        XCTAssertEqual(anchor?.filePath, LineComment.commitMessageFilePath)
        XCTAssertEqual(anchor?.side, LineComment.commitMessageSide)
        XCTAssertEqual(anchor?.line, 5)
        XCTAssertEqual(anchor?.lineText, longBodyLine)
        XCTAssertEqual(anchor?.displayLocation, "Commit Message · Line 5")
        XCTAssertTrue(anchor?.contextualIdentifiers.contains("Forest.Undo") == true)
        XCTAssertTrue(anchor?.contextualIdentifiers.contains("prevRoots") == true)
        XCTAssertTrue(anchor?.contextualIdentifiers.contains("emptyUndoBlock") == true)
        XCTAssertTrue(anchor?.contextualIdentifiers.contains("fetchUndoBlock") == true)

        // Active commit-message comment highlights ONLY the first non-wrapped row for line 5 (not continuations or code rows).
        let msgComment = LineComment(
            id: "cmt_msg1",
            reviewId: "rev_1",
            commitSha: commit.sha,
            commitKey: "k1",
            filePath: LineComment.commitMessageFilePath,
            line: 5,
            oldLine: nil,
            newLine: 5,
            side: LineComment.commitMessageSide,
            lineText: longBodyLine,
            tokenText: nil,
            body: "Clarify prevRoots check",
            status: "open",
            createdAt: "2026-12-08T00:00:00Z",
            updatedAt: "2026-12-08T00:00:00Z"
        )
        XCTAssertTrue(msgComment.isCommitMessage)
        XCTAssertEqual(msgComment.displayLocation, "Commit Message:5")
        let markers = map.commentedRowIndices(for: [msgComment], in: commit)
        XCTAssertEqual(markers, Set([line5Rows[0].index]))

        // Range-diff rows must never expose editable commitMessageLine metadata.
        let rangeMap = DisplayMap.buildRangeDiff(
            title: "git range-diff",
            subtitle: "old -> new",
            text: "1: abc ! 1: def subject\n    @@ Metadata @@",
            metrics: metrics,
            cacheKey: "range"
        )
        XCTAssertTrue(rangeMap.rows.allSatisfy { $0.commitMessageLine == nil })

        // CommitMessageFormatter combines and wraps prose to 72 columns while preserving bullets/indents/trailers.
        let combined = CommitMessageFormatter.combine(subject: "  fix: header  ", body: "\nBody line\n")
        XCTAssertEqual(combined, "fix: header\n\nBody line")
        XCTAssertEqual(CommitMessageFormatter.combine(subject: "fix: header", body: "   \n "), "fix: header")

        let wrapped = CommitMessageFormatter.wrapBody(
            """
            \(longBodyLine)

            - keep bullet line intact even if it happens to be slightly longer than seventy-two characters
              indented code block stays untouched
            Signed-off-by: Calvin Kim <calvin@kcalvinalvin.info>
            """,
            width: 72
        )
        let wrappedLines = wrapped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertTrue(wrappedLines[0].count <= 72)
        XCTAssertTrue(wrapped.contains("- keep bullet line intact"))
        XCTAssertTrue(wrapped.contains("  indented code block stays untouched"))
        XCTAssertTrue(wrapped.contains("Signed-off-by: Calvin Kim <calvin@kcalvinalvin.info>"))
    }

    func testAgentQuestionModelsDecodeAnchorsAndRowMarkers() throws {
        // 1. Decode defensive JSON with null turns/progress and commit-level defaults.
        let json = """
        {
          "questions": [
            {
              "id": "ask_01",
              "reviewId": "rev_1",
              "targetSha": "abcdef1234567890",
              "question": "Summarize this commit",
              "status": "running",
              "turns": null,
              "progress": null
            },
            {
              "id": "ask_02",
              "reviewId": "rev_1",
              "backend": "claude",
              "targetSha": "abcdef1234567890",
              "targetShortSha": "abcdef1234",
              "filePath": "alpha.go",
              "line": 12,
              "side": "new",
              "question": "Why check nil?",
              "answer": "Initial answer",
              "status": "succeeded",
              "turns": [
                {
                  "id": "turn_1",
                  "question": "Why check nil?",
                  "answer": "Because caller passes nil in tests.",
                  "backend": "claude",
                  "status": "succeeded",
                  "createdAt": "2026-12-08T00:00:00Z"
                },
                {
                  "id": "turn_2",
                  "question": "Can we simplify?",
                  "answer": "Yes, guard at entry.",
                  "backend": "claude",
                  "status": "succeeded",
                  "createdAt": "2026-12-08T00:01:00Z"
                }
              ],
              "createdAt": "2026-12-08T00:00:00Z",
              "updatedAt": "2026-12-08T00:01:00Z"
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(AgentQuestionsResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.questions.count, 2)

        let qCommit = decoded.questions[0]
        XCTAssertTrue(qCommit.isCommitLevel)
        XCTAssertFalse(qCommit.isCommitMessage)
        XCTAssertTrue(qCommit.isRunning)
        XCTAssertEqual(qCommit.displayLocation, "Commit abcdef1234")
        XCTAssertEqual(qCommit.latestQuestionText, "Summarize this commit")

        let qLine = decoded.questions[1]
        XCTAssertFalse(qLine.isCommitLevel)
        XCTAssertEqual(qLine.displayLocation, "alpha.go:12")
        XCTAssertEqual(qLine.latestQuestionText, "Can we simplify?")
        XCTAssertEqual(qLine.latestAnswerText, "Yes, guard at entry.")

        // 2. LineCommentAnchor.forCommit + DisplayMap.questionedRowIndices
        let commit = Commit(
            sha: "abcdef1234567890",
            shortSha: "abcdef1234",
            subject: "feat: validate AccumulatorRoots",
            body: "Ensures AccumulatorRoots stay consistent.",
            author: "alice",
            authoredAt: "2026-12-08",
            files: [
                DiffFile(
                    path: "alpha.go",
                    oldPath: nil,
                    change: "modified",
                    language: "go",
                    notes: nil,
                    added: 1,
                    deleted: 0,
                    hunks: [
                        DiffHunk(
                            oldStart: 11,
                            oldCount: 1,
                            newStart: 11,
                            newCount: 2,
                            section: "func Alpha()",
                            lines: [
                                DiffLine(kind: "context", oldNo: 11, newNo: 11, text: "func Alpha(x *int) int {", spans: nil),
                                DiffLine(kind: "add", oldNo: nil, newNo: 12, text: "\tif x == nil { return 0 }", spans: nil),
                            ]
                        )
                    ]
                )
            ]
        )
        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 14, tabWidth: 4)
        let map = DisplayMap.build(commit: commit, metrics: metrics)

        let commitAnchor = LineCommentAnchor.forCommit(commit, in: map)
        XCTAssertTrue(commitAnchor.isCommitLevel)
        XCTAssertEqual(commitAnchor.displayLocation, "Whole Commit · abcdef1234")
        XCTAssertTrue(commitAnchor.contextualIdentifiers.contains("AccumulatorRoots"))

        let qMsg = AgentQuestion(
            id: "ask_03",
            reviewId: "rev_1",
            targetSha: commit.sha,
            targetShortSha: commit.shortSha,
            filePath: LineComment.commitMessageFilePath,
            line: 1,
            side: LineComment.commitMessageSide,
            question: "Does subject match?",
            status: "succeeded",
            createdAt: "2026-12-08T00:00:00Z",
            updatedAt: "2026-12-08T00:00:00Z"
        )
        let marked = map.questionedRowIndices(for: [qCommit, qLine, qMsg], in: commit)
        let line12Row = map.rows.first(where: { $0.newNo == 12 })?.index
        let msgRow1 = map.rowIndex(forCommitMessageLine: 1)
        XCTAssertNotNil(line12Row)
        XCTAssertNotNil(msgRow1)
        XCTAssertEqual(marked, Set([line12Row!, msgRow1!]))
    }

    func testPeekTypographyScalingAndPaneReanchorAcrossFontSizes() throws {
        // 1. PeekTypographyMetrics honors full 8..24 pt range (no legacy 13..16 pt clamp) and scales monotonically.
        var prev: PeekTypographyMetrics? = nil
        for pt in ReaderPreferences.supportedMinFontSizePt...ReaderPreferences.supportedMaxFontSizePt {
            let m = PeekTypographyMetrics(fontSizePt: pt)
            XCTAssertEqual(m.bodyFontSizePt, Double(pt), accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(m.headerRowHeightPt, m.headerTitleFontSizePt)
            XCTAssertGreaterThanOrEqual(m.sourceRowHeightPt, m.sourceFontSizePt)
            if let p = prev {
                XCTAssertGreaterThanOrEqual(m.bodyFontSizePt, p.bodyFontSizePt)
                XCTAssertGreaterThanOrEqual(m.headerTitleFontSizePt, p.headerTitleFontSizePt)
                XCTAssertGreaterThanOrEqual(m.headerMetaFontSizePt, p.headerMetaFontSizePt)
                XCTAssertGreaterThanOrEqual(m.referencePathFontSizePt, p.referencePathFontSizePt)
                XCTAssertGreaterThanOrEqual(m.referencePrefixFontSizePt, p.referencePrefixFontSizePt)
                XCTAssertGreaterThanOrEqual(m.sourceFontSizePt, p.sourceFontSizePt)
                XCTAssertGreaterThanOrEqual(m.headerRowHeightPt, p.headerRowHeightPt)
                XCTAssertGreaterThanOrEqual(m.sourceRowHeightPt, p.sourceRowHeightPt)
            }
            prev = m
        }
        let m10 = PeekTypographyMetrics(fontSizePt: 10)
        XCTAssertEqual(m10.bodyFontSizePt, 10.0, accuracy: 0.001)
        XCTAssertLessThan(m10.headerTitleFontSizePt, 15.0)
        let m22 = PeekTypographyMetrics(fontSizePt: 22)
        XCTAssertEqual(m22.bodyFontSizePt, 22.0, accuracy: 0.001)
        XCTAssertGreaterThan(m22.headerTitleFontSizePt, 22.0)
        XCTAssertEqual(PeekTypographyMetrics(fontSizePt: 2).bodyFontSizePt, Double(ReaderPreferences.supportedMinFontSizePt))
        XCTAssertEqual(PeekTypographyMetrics(fontSizePt: 40).bodyFontSizePt, Double(ReaderPreferences.supportedMaxFontSizePt))

        // 2. GestureReducer preserves an open token definition pane across both pinch and explicit font-size changes.
        let fixture = try loadBTCDFixture()
        let t = ReaderPreferences(defaultFontSizePt: 10, autoSaveFontSize: true).applying(to: .default)
        let layout = LayoutMetrics.compute(sceneWidth: 756, sceneHeight: 1158, tunables: t)
        let map10 = DisplayMap.build(
            commit: fixture.commits[0],
            metrics: GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: 10, tabWidth: t.tabWidth)
        )
        let map20 = DisplayMap.build(
            commit: fixture.commits[0],
            metrics: GridMetrics(codeWidthPt: layout.codeRect.width, fontSizePt: 20, tabWidth: t.tabWidth)
        )

        // Pick an answerable token deep enough in the diff that wrapping shifts row indices between 10pt and 20pt.
        let targetRow10 = try XCTUnwrap(map10.rows.dropFirst(map10.rows.count / 3).first(where: { row in
            if case .code = row.kind {
                return row.tokens.contains(where: \.answerable)
            }
            return false
        }))
        let primary10 = try XCTUnwrap(targetRow10.tokens.first(where: \.answerable))
        let secondary10 = targetRow10.tokens.first(where: { $0.id != primary10.id })
        let initialPane: PaneState = .token(PickResult(
            primary: primary10,
            secondary: secondary10,
            primaryGlyphRect: TokenPicker.glyphRect(for: primary10, in: map10)
        ))

        var state = ReviewState(commitCount: fixture.commits.count, tunables: t)
        state.pane = initialPane
        let pinchEff = GestureReducer.reduce(state: &state, event: .pinchFontSize(deltaSteps: 1), map: map10, layout: layout, tunables: t)
        XCTAssertEqual(pinchEff, .fontSizeChanged(11))
        XCTAssertEqual(state.fontSizePt, 11)
        XCTAssertEqual(state.pane, initialPane)

        let setEff = GestureReducer.reduce(state: &state, event: .setFontSize(pt: 20), map: map10, layout: layout, tunables: t)
        XCTAssertEqual(setEff, .fontSizeChanged(20))
        XCTAssertEqual(state.fontSizePt, 20)
        XCTAssertEqual(state.pane, initialPane)

        // 3. DisplayMap.reanchorPane resolves the token to its new rowIndex, id, and glyphRect in map20.
        let reanchored20 = DisplayMap.reanchorPane(initialPane, from: map10, to: map20)
        guard case let .token(pick20) = reanchored20 else {
            XCTFail("Expected token pane to remain open after re-anchoring to 20pt")
            return
        }
        XCTAssertEqual(pick20.primary.fileIndex, primary10.fileIndex)
        XCTAssertEqual(pick20.primary.lineNo, primary10.lineNo)
        XCTAssertEqual(pick20.primary.sourceCharStart, primary10.sourceCharStart)
        XCTAssertEqual(pick20.primary.text, primary10.text)
        XCTAssertEqual(pick20.primaryGlyphRect, TokenPicker.glyphRect(for: pick20.primary, in: map20))
        XCTAssertEqual(map20.rows[pick20.primary.rowIndex].kind, targetRow10.kind)
        if let sec10 = secondary10 {
            XCTAssertEqual(pick20.secondary?.sourceCharStart, sec10.sourceCharStart)
        }

        // 4. scrollYPreservingPane keeps an on-screen picked row at the same screen Y across relayout.
        let desiredScreenY = 340.0
        let oldScrollY = max(0, map10.rowTopY(primary10.rowIndex) - desiredScreenY)
        let actualOldScreenY = map10.rowTopY(primary10.rowIndex) - oldScrollY
        let newScrollY = try XCTUnwrap(DisplayMap.scrollYPreservingPane(
            oldPane: initialPane,
            newPane: reanchored20,
            oldMap: map10,
            newMap: map20,
            oldScrollY: oldScrollY,
            viewportHeight: layout.codeRect.height
        ))
        let newMaxScroll = max(0, map20.totalHeightPt - layout.codeRect.height)
        if newScrollY > 0 && newScrollY < newMaxScroll {
            let newScreenY = map20.rowTopY(pick20.primary.rowIndex) - newScrollY
            XCTAssertEqual(newScreenY, actualOldScreenY, accuracy: 0.01)
        }

        // Off-screen open pane returns nil so callers fall back to readingLineAnchor.
        let offScreenScroll = map10.rowTopY(primary10.rowIndex) + 600.0
        XCTAssertNil(DisplayMap.scrollYPreservingPane(
            oldPane: initialPane,
            newPane: reanchored20,
            oldMap: map10,
            newMap: map20,
            oldScrollY: offScreenScroll,
            viewportHeight: layout.codeRect.height
        ))

        // 5. Commit message and code line panes also re-anchor across wrapping changes.
        let longLine = "func veryLongFunctionNameToVerifyTokenSplittingAcrossWrappedRows(argumentAlpha int, argumentBeta int) error {"
        let syntheticCommit = Commit(
            sha: "abc1234",
            shortSha: "abc1234",
            subject: "subject line",
            body: "first body paragraph line that wraps when text gets much larger on narrow screens\nsecond body line",
            author: "tester",
            authoredAt: "2026-12-08",
            files: [
                DiffFile(
                    path: "pkg/long.go",
                    oldPath: nil,
                    change: "modified",
                    language: "go",
                    notes: nil,
                    added: 1,
                    deleted: 0,
                    hunks: [
                        DiffHunk(oldStart: 1, oldCount: 0, newStart: 1, newCount: 1, section: nil, lines: [
                            DiffLine(kind: "add", oldNo: nil, newNo: 1, text: longLine, spans: [
                                SyntaxSpan(start: 0, end: 4, kind: "keyword", answerable: false),
                                SyntaxSpan(start: 5, end: 64, kind: "func", answerable: true),
                            ])
                        ])
                    ]
                )
            ]
        )
        let wideMap = DisplayMap.build(commit: syntheticCommit, metrics: GridMetrics(codeWidthPt: 700, fontSizePt: 10, tabWidth: 4))
        let narrowMap = DisplayMap.build(commit: syntheticCommit, metrics: GridMetrics(codeWidthPt: 260, fontSizePt: 22, tabWidth: 4))

        let wideFnRow = try XCTUnwrap(wideMap.rows.first(where: { $0.newNo == 1 }))
        let wideFnTok = try XCTUnwrap(wideFnRow.tokens.first(where: \.answerable))
        let wideTokPane: PaneState = .token(PickResult(
            primary: wideFnTok,
            secondary: nil,
            primaryGlyphRect: TokenPicker.glyphRect(for: wideFnTok, in: wideMap)
        ))
        let splitReanchored = DisplayMap.reanchorPane(wideTokPane, from: wideMap, to: narrowMap)
        guard case let .token(splitPick) = splitReanchored else {
            XCTFail("Expected split wrapped identifier to stay anchored")
            return
        }
        XCTAssertEqual(splitPick.primary.sourceCharStart, wideFnTok.sourceCharStart)
        XCTAssertEqual(narrowMap.rows[splitPick.primary.rowIndex].kind, wideFnRow.kind)

        let bodyLineRow = try XCTUnwrap(wideMap.rows.first(where: { $0.commitMessageLine == 4 }))
        let reanchoredMsg = DisplayMap.reanchorPane(.line(rowIndex: bodyLineRow.index, lineNo: 4), from: wideMap, to: narrowMap)
        guard case let .line(newMsgRowIdx, newMsgLineNo) = reanchoredMsg else {
            XCTFail("Expected commit message line pane to stay anchored")
            return
        }
        XCTAssertEqual(newMsgLineNo, 4)
        XCTAssertEqual(narrowMap.rows[newMsgRowIdx].commitMessageLine, 4)
        XCTAssertFalse(narrowMap.rows[newMsgRowIdx].isWrappedContinuation)

        // 6. Deleted vs added lines sharing the same line number and column stay distinct across re-anchoring.
        let replacedCommit = Commit(
            sha: "def5678",
            shortSha: "def5678",
            subject: "replace call",
            body: "",
            author: "tester",
            authoredAt: "2026-12-08",
            files: [
                DiffFile(
                    path: "pkg/call.go",
                    oldPath: nil,
                    change: "modified",
                    language: "go",
                    notes: nil,
                    added: 1,
                    deleted: 1,
                    hunks: [
                        DiffHunk(oldStart: 42, oldCount: 1, newStart: 42, newCount: 1, section: nil, lines: [
                            DiffLine(kind: "del", oldNo: 42, newNo: nil, text: "return oldFunc(val)", spans: [
                                SyntaxSpan(start: 0, end: 6, kind: "keyword", answerable: false),
                                SyntaxSpan(start: 7, end: 14, kind: "func", answerable: true),
                            ]),
                            DiffLine(kind: "add", oldNo: nil, newNo: 42, text: "return newFunc(val)", spans: [
                                SyntaxSpan(start: 0, end: 6, kind: "keyword", answerable: false),
                                SyntaxSpan(start: 7, end: 14, kind: "func", answerable: true),
                            ]),
                        ])
                    ]
                )
            ]
        )
        let repSmall = DisplayMap.build(commit: replacedCommit, metrics: GridMetrics(codeWidthPt: 600, fontSizePt: 10, tabWidth: 4))
        let repLarge = DisplayMap.build(commit: replacedCommit, metrics: GridMetrics(codeWidthPt: 260, fontSizePt: 22, tabWidth: 4))
        let delRow = try XCTUnwrap(repSmall.rows.first(where: { $0.oldNo == 42 }))
        let addRow = try XCTUnwrap(repSmall.rows.first(where: { $0.newNo == 42 }))
        let delTok = try XCTUnwrap(delRow.tokens.first(where: { $0.text == "oldFunc" }))
        let addTok = try XCTUnwrap(addRow.tokens.first(where: { $0.text == "newFunc" }))

        let delReanchored = DisplayMap.reanchorPane(
            .token(PickResult(primary: delTok, secondary: nil, primaryGlyphRect: TokenPicker.glyphRect(for: delTok, in: repSmall))),
            from: repSmall,
            to: repLarge
        )
        let addReanchored = DisplayMap.reanchorPane(
            .token(PickResult(primary: addTok, secondary: nil, primaryGlyphRect: TokenPicker.glyphRect(for: addTok, in: repSmall))),
            from: repSmall,
            to: repLarge
        )
        guard case let .token(delPick) = delReanchored, case let .token(addPick) = addReanchored else {
            XCTFail("Expected both del and add tokens at line 42 to re-anchor")
            return
        }
        XCTAssertEqual(delPick.primary.text, "oldFunc")
        XCTAssertEqual(addPick.primary.text, "newFunc")
        XCTAssertNotEqual(repLarge.rows[delPick.primary.rowIndex].kind, repLarge.rows[addPick.primary.rowIndex].kind)
    }

    func testCompareSessionNavigationStateAndPresentation() throws {
        // 1. Presentation helpers translate snake_case relations/statuses cleanly.
        XCTAssertEqual(
            ComparePresentation.relationLabel(relation: "same_base_rework", baseMovedCommits: 0, netDiffMethod: "direct"),
            "Reworked on same base"
        )
        XCTAssertEqual(
            ComparePresentation.relationLabel(relation: "rebased_rework", baseMovedCommits: 12, netDiffMethod: "merge_tree"),
            "Rebased (+12 upstream stripped)"
        )
        XCTAssertEqual(
            ComparePresentation.relationLabel(relation: "rebased_rework", baseMovedCommits: 4, netDiffMethod: "conflict_fallback"),
            "Rebased (+4 upstream, conflict fallback)"
        )
        XCTAssertEqual(
            ComparePresentation.relationLabel(relation: "rebased_rework", baseMovedCommits: 4, netDiffMethod: "direct", directOnly: true),
            "Rebased (+4 upstream, raw diff)"
        )
        XCTAssertEqual(ComparePresentation.statusLabel("message_only"), "Msg Only")
        XCTAssertEqual(ComparePresentation.statusLabel("reworked"), "Reworked")
        XCTAssertEqual(
            ComparePresentation.targetLabel(againstRef: "origin/feat-foo", againstSha: "abcdef1234567890", againstShortSha: "abcdef12", includeSha: false),
            "origin/feat-foo"
        )
        XCTAssertEqual(
            ComparePresentation.targetLabel(againstRef: "origin/feat-foo", againstSha: "abcdef1234567890", againstShortSha: "abcdef12", includeSha: true),
            "origin/feat-foo (abcdef12)"
        )
        XCTAssertEqual(
            ComparePresentation.targetLabel(againstRef: "abcdef1234567890", againstSha: "abcdef1234567890", againstShortSha: "abcdef12", includeSha: true),
            "abcdef12"
        )
        // 2026-12-08T12:00:00Z == 1796731200 seconds since 1970-01-01T00:00:00Z
        let now = Date(timeIntervalSince1970: 1_796_731_200)
        XCTAssertEqual(ComparePresentation.relativeTimestamp("2026-12-08T11:55:00Z", now: now), "5m ago")
        XCTAssertEqual(ComparePresentation.relativeTimestamp("2026-12-08T18:00:00+09:00", now: now), "3h ago")
        XCTAssertEqual(ComparePresentation.relativeTimestamp("2026-12-05T12:00:00Z", now: now), "3d ago")
        XCTAssertEqual(ComparePresentation.relativeTimestamp("2026-11-10T12:00:00Z", now: now), "Nov 10")

        // 2. CompareSessionState preserves mode, selected commit, showUnchanged, full-commit toggle, and scroll offsets.
        let dummyFile = DiffFile(
            path: "a.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 2,
            deleted: 1,
            hunks: [DiffHunk(oldStart: 1, oldCount: 1, newStart: 1, newCount: 2, section: nil, lines: [
                DiffLine(kind: "add", oldNo: nil, newNo: 1, text: "x := 1", spans: nil),
            ])]
        )
        let makeCommit: (String, String, [DiffFile]) -> Commit = { sha, subj, files in
            Commit(sha: sha, shortSha: String(sha.prefix(8)), subject: subj, body: "", author: "dev", authoredAt: "2026-12-08", files: files)
        }
        let unchangedEntry = CompareEntry(
            status: "unchanged",
            oldIndex: 1,
            newIndex: 1,
            oldSha: "11111111aaaa",
            oldShortSha: "11111111",
            oldSubject: "Keep setup",
            interdiffMode: "none",
            decidable: true,
            commit: makeCommit("11111111bbbb", "Keep setup", [])
        )
        let reworkedEntry = CompareEntry(
            status: "reworked",
            oldIndex: 2,
            newIndex: 2,
            oldSha: "22222222aaaa",
            oldShortSha: "22222222",
            oldSubject: "Fix check",
            interdiffMode: "merge_tree",
            decidable: true,
            commit: makeCommit("22222222bbbb", "Fix check", [dummyFile])
        )
        let newEntry = CompareEntry(
            status: "new",
            oldIndex: nil,
            newIndex: 3,
            interdiffMode: "full_commit",
            decidable: true,
            commit: makeCommit("33333333bbbb", "Add test", [dummyFile])
        )
        let conflictEntry = CompareEntry(
            status: "reworked",
            oldIndex: 4,
            newIndex: 4,
            oldSha: "44444444aaaa",
            oldShortSha: "44444444",
            interdiffMode: "conflict_fallback",
            decidable: true,
            commit: makeCommit("44444444bbbb", "Conflict commit", [dummyFile])
        )
        let droppedEntry = CompareEntry(
            status: "dropped",
            oldIndex: 5,
            newIndex: nil,
            oldSha: "55555555aaaa",
            oldShortSha: "55555555",
            interdiffMode: "dropped_diff",
            decidable: false,
            commit: makeCommit("55555555aaaa", "Old debug", [dummyFile])
        )

        let resp = ReviewCompareResponse(
            reviewId: "rev-1",
            repoName: "btcd",
            branch: "feat",
            againstRef: "origin/feat",
            againstSha: "aaaa00001111",
            againstShortSha: "aaaa0000",
            againstSubject: "Old tip",
            headSha: "bbbb00002222",
            headShortSha: "bbbb0000",
            oldBaseSha: "00001111",
            newBaseSha: "00002222",
            relation: "rebased_rework",
            baseMovedCommits: 5,
            netDiffMethod: "merge_tree",
            netDiff: makeCommit("bbbb00002222", "Diff vs origin/feat", [dummyFile]),
            entries: [unchangedEntry, reworkedEntry, newEntry, conflictEntry, droppedEntry],
            rangeDiffText: "1: 22222222 ! 2: 22222222 Fix check\n    ## a.go ##\n    @@ -1 +1 @@\n    +x := 1\n",
            summary: CompareSummary(unchanged: 1, messageOnly: 0, reworked: 2, new: 1, dropped: 1, netFiles: 1, netAdded: 2, netDeleted: 1)
        )

        let branchSHAs: Set<String> = ["11111111bbbb", "22222222bbbb", "33333333bbbb", "44444444bbbb"]
        let hasBranch: (String) -> Bool = { branchSHAs.contains($0) }

        var session = CompareSessionState(
            response: resp,
            directOnly: false,
            priorBranchCommitIndex: 1,
            priorBranchScrollY: 245.0
        )
        XCTAssertEqual(session.mode, .netDiff)
        XCTAssertEqual(session.availableModes, [.netDiff, .perCommit, .rangeDiff])
        XCTAssertTrue(session.canFilterUnchanged)
        XCTAssertEqual(session.visibleEntries.count, 4) // unchanged hidden initially

        // Switch from Net (scroll 180) -> Commits -> step to commit #2 (newEntry) -> back to Net -> back to Commits.
        XCTAssertEqual(session.switchMode(to: .perCommit, preservingScrollY: 180.0, hasBranchCommit: hasBranch), 0.0)
        XCTAssertEqual(session.currentEntry?.commit.sha, "22222222bbbb")
        XCTAssertEqual(session.stepEntry(delta: 1, preservingScrollY: 95.0, hasBranchCommit: hasBranch), 0.0)
        XCTAssertEqual(session.currentEntry?.commit.sha, "33333333bbbb")

        // Bouncing to Net restores Net's 180pt scroll and does NOT reset entryIndex!
        XCTAssertEqual(session.switchMode(to: .netDiff, preservingScrollY: 310.0, hasBranchCommit: hasBranch), 180.0)
        // Toggling showUnchanged while in Net NEVER changes mode and preserves selected commit identity!
        session.setShowUnchanged(true)
        XCTAssertEqual(session.mode, .netDiff)
        XCTAssertEqual(session.visibleEntries.count, 5)
        XCTAssertEqual(session.currentEntry?.commit.sha, "33333333bbbb")

        // Switching back to Commits restores newEntry and its 310pt scroll!
        XCTAssertEqual(session.switchMode(to: .perCommit, preservingScrollY: 180.0, hasBranchCommit: hasBranch), 310.0)
        XCTAssertEqual(session.currentEntry?.commit.sha, "33333333bbbb")
        XCTAssertTrue(session.showUnchanged)

        // Full Commit toggle rules:
        XCTAssertTrue(session.canToggleFullCommit(for: reworkedEntry, hasBranchCommit: true))
        XCTAssertTrue(session.canToggleFullCommit(for: unchangedEntry, hasBranchCommit: true))
        XCTAssertFalse(session.canToggleFullCommit(for: newEntry, hasBranchCommit: true))
        XCTAssertFalse(session.canToggleFullCommit(for: conflictEntry, hasBranchCommit: true))
        XCTAssertFalse(session.canToggleFullCommit(for: droppedEntry, hasBranchCommit: false))

        // Select reworkedEntry, toggle Full Commit on & off preserving scroll offsets separately.
        _ = session.selectEntry(at: 1, preservingScrollY: 310.0, hasBranchCommit: hasBranch)
        XCTAssertEqual(session.currentEntry?.commit.sha, "22222222bbbb")
        XCTAssertEqual(session.setFullCommitView(true, for: reworkedEntry, preservingScrollY: 120.0, hasBranchCommit: hasBranch), 0.0)
        XCTAssertTrue(session.isShowingFullCommit(for: reworkedEntry, hasBranchCommit: true))
        var refreshed = session
        refreshed.setShowUnchanged(false)
        refreshed.refresh(resp, selectedCommitSHA: unchangedEntry.commit.sha)
        XCTAssertEqual(refreshed.mode, .perCommit)
        XCTAssertEqual(refreshed.currentEntry, unchangedEntry)
        XCTAssertTrue(refreshed.isShowingFullCommit(for: unchangedEntry, hasBranchCommit: true))
        XCTAssertEqual(session.setFullCommitView(false, for: reworkedEntry, preservingScrollY: 420.0, hasBranchCommit: hasBranch), 120.0)
        XCTAssertFalse(session.isShowingFullCommit(for: reworkedEntry, hasBranchCommit: true))

        // Exit restore: in .perCommit on a live commit lands on that commit; in .netDiff returns to prior commit + scroll.
        let branchOrder = ["11111111bbbb", "22222222bbbb", "33333333bbbb", "44444444bbbb"]
        let exitFromCommit = session.exitRestoreTarget { branchOrder.firstIndex(of: $0) }
        XCTAssertEqual(exitFromCommit.commitIndex, 1)
        XCTAssertEqual(exitFromCommit.scrollY, 245.0, accuracy: 0.01)

        _ = session.selectEntry(at: 2, preservingScrollY: 0, hasBranchCommit: hasBranch)
        let exitFromOtherCommit = session.exitRestoreTarget { branchOrder.firstIndex(of: $0) }
        XCTAssertEqual(exitFromOtherCommit.commitIndex, 2)
        XCTAssertEqual(exitFromOtherCommit.scrollY, 0.0, accuracy: 0.01)

        _ = session.switchMode(to: .netDiff, preservingScrollY: 0, hasBranchCommit: hasBranch)
        let exitFromNet = session.exitRestoreTarget { branchOrder.firstIndex(of: $0) }
        XCTAssertEqual(exitFromNet.commitIndex, 1)
        XCTAssertEqual(exitFromNet.scrollY, 245.0, accuracy: 0.01)

        // 3. Edge cases: all-unchanged hides unchanged filter; empty netDiff with changed commits starts in .perCommit; empty entries omits .perCommit.
        let allUnchangedResp = ReviewCompareResponse(
            reviewId: "rev-2",
            repoName: "btcd",
            branch: "feat",
            againstRef: "HEAD",
            againstSha: "aaaa",
            againstShortSha: "aaaa",
            againstSubject: "Same",
            headSha: "aaaa",
            headShortSha: "aaaa",
            oldBaseSha: "0000",
            newBaseSha: "0000",
            relation: "identical",
            baseMovedCommits: 0,
            netDiffMethod: "identical",
            netDiff: makeCommit("aaaa", "Identical", []),
            entries: [unchangedEntry],
            rangeDiffText: nil,
            summary: CompareSummary(unchanged: 1, messageOnly: 0, reworked: 0, new: 0, dropped: 0, netFiles: 0, netAdded: 0, netDeleted: 0)
        )
        let allUnchangedSession = CompareSessionState(response: allUnchangedResp)
        XCTAssertFalse(allUnchangedSession.canFilterUnchanged)
        XCTAssertEqual(allUnchangedSession.visibleEntries.count, 1)
        XCTAssertEqual(allUnchangedSession.availableModes, [.netDiff, .perCommit])

        let noEntriesResp = ReviewCompareResponse(
            reviewId: "rev-3",
            repoName: "btcd",
            branch: "feat",
            againstRef: "other",
            againstSha: "cccc",
            againstShortSha: "cccc",
            againstSubject: "Other",
            headSha: "dddd",
            headShortSha: "dddd",
            oldBaseSha: "",
            newBaseSha: "",
            relation: "unrelated",
            baseMovedCommits: 0,
            netDiffMethod: "direct",
            netDiff: makeCommit("dddd", "Diff vs other", [dummyFile]),
            entries: [],
            rangeDiffText: nil,
            summary: CompareSummary(unchanged: 0, messageOnly: 0, reworked: 0, new: 0, dropped: 0, netFiles: 1, netAdded: 2, netDeleted: 1)
        )
        let noEntriesSession = CompareSessionState(response: noEntriesResp)
        XCTAssertEqual(noEntriesSession.availableModes, [.netDiff])

        let emptyNetWithMsgOnly = ReviewCompareResponse(
            reviewId: "rev-4",
            repoName: "btcd",
            branch: "feat",
            againstRef: "origin/feat",
            againstSha: "eeee",
            againstShortSha: "eeee",
            againstSubject: "Old",
            headSha: "ffff",
            headShortSha: "ffff",
            oldBaseSha: "0000",
            newBaseSha: "0000",
            relation: "same_base_rework",
            baseMovedCommits: 0,
            netDiffMethod: "direct",
            netDiff: makeCommit("ffff", "Diff vs origin/feat", []),
            entries: [reworkedEntry],
            rangeDiffText: nil,
            summary: CompareSummary(unchanged: 0, messageOnly: 0, reworked: 1, new: 0, dropped: 0, netFiles: 0, netAdded: 0, netDeleted: 0)
        )
        XCTAssertEqual(CompareSessionState.defaultInitialMode(for: emptyNetWithMsgOnly), .perCommit)
    }

    func testRangeDiffPairAndFileSectionNavigation() throws {
        let rangeText = """
        1:  11111111 = 1:  11111111 Keep baseline unchanged
        2:  22222222 ! 2:  33333333 Fix header timestamp check
            ## Commit message ##
            @@
            -    Old explanation
            +    Clearer explanation
            ## blockchain/validate.go ##
            @@ -10,2 +10,3 @@
             func checkHeader() {
            -    return false
            +    return true
            +    // validated
        -:  -------- > 3:  44444444 Add regression unit test
            ## blockchain/validate_test.go (new) ##
            @@ -0,0 +1,2 @@
            +func TestHeader() {}
        """

        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4)
        let map = DisplayMap.buildRangeDiff(
            title: "git range-diff vs origin/feat",
            subtitle: "origin/feat -> 44444444",
            text: rangeText,
            metrics: metrics,
            cacheKey: "compare:range:old:new"
        )

        XCTAssertEqual(map.rangeDiffPairs.count, 3)
        XCTAssertEqual(map.rangeDiffPairs[0].marker, "=")
        XCTAssertEqual(map.rangeDiffPairs[0].subject, "Keep baseline unchanged")
        XCTAssertEqual(map.rangeDiffPairs[0].fileIndices, [])

        XCTAssertEqual(map.rangeDiffPairs[1].marker, "!")
        XCTAssertEqual(map.rangeDiffPairs[1].subject, "Fix header timestamp check")
        XCTAssertEqual(map.rangeDiffPairs[1].fileIndices, [0, 1])

        XCTAssertEqual(map.rangeDiffPairs[2].marker, ">")
        XCTAssertEqual(map.rangeDiffPairs[2].subject, "Add regression unit test")
        XCTAssertEqual(map.rangeDiffPairs[2].fileIndices, [2])

        XCTAssertEqual(map.rangeDiffFileMeta.count, 3)
        XCTAssertEqual(map.rangeDiffFileMeta[0].displayPath, "Commit message")
        XCTAssertEqual(map.rangeDiffFileMeta[0].change, "meta")
        XCTAssertEqual(map.rangeDiffFileMeta[0].pairIndex, 1)
        XCTAssertEqual(map.rangeDiffFileMeta[0].addedLines, 1)
        XCTAssertEqual(map.rangeDiffFileMeta[0].deletedLines, 1)

        XCTAssertEqual(map.rangeDiffFileMeta[1].displayPath, "blockchain/validate.go")
        XCTAssertEqual(map.rangeDiffFileMeta[1].change, "modified")
        XCTAssertEqual(map.rangeDiffFileMeta[1].addedLines, 2)
        XCTAssertEqual(map.rangeDiffFileMeta[1].deletedLines, 1)

        XCTAssertEqual(map.rangeDiffFileMeta[2].displayPath, "blockchain/validate_test.go")
        XCTAssertEqual(map.rangeDiffFileMeta[2].change, "added")
        XCTAssertEqual(map.rangeDiffFileMeta[2].pairIndex, 2)
        XCTAssertEqual(map.rangeDiffFileMeta[2].addedLines, 1)
        XCTAssertEqual(map.rangeDiffFileMeta[2].deletedLines, 0)

        // Pair position & file position binary search across scroll offsets.
        XCTAssertEqual(map.activeRangeDiffPairPosition(atY: 0), 0)
        let pair1Top = try XCTUnwrap(map.rangeDiffPairTopY(forPairIndex: 1))
        let pair2Top = try XCTUnwrap(map.rangeDiffPairTopY(forPairIndex: 2))
        XCTAssertGreaterThan(pair2Top, pair1Top)
        XCTAssertEqual(map.activeRangeDiffPairPosition(atY: pair1Top), 1)
        XCTAssertEqual(map.activeRangeDiffPairPosition(atY: pair2Top), 2)

        XCTAssertEqual(map.activeFileSectionPosition(atY: 0), 0)
        let file1Top = try XCTUnwrap(map.fileHeaderTopY(forFileIndex: 1))
        let file2Top = try XCTUnwrap(map.fileHeaderTopY(forFileIndex: 2))
        XCTAssertEqual(map.activeFileSectionPosition(atY: file1Top), 1)
        XCTAssertEqual(map.activeFileSectionPosition(atY: file2Top), 2)
    }

    func testSideAwareLineMarkersAndAnchorMatchingAvoidOldNewCollisions() throws {
        // Reproduces a hunk where old/new line numbers shift by +7:
        // - context line: old 1140 -> new 1141
        // - deleted line: old 1141 -> nil
        // - added lines:  nil      -> new 1142..1148 (includes 1143)
        // - context line: old 1142 -> new 1149
        // - context line: old 1143 -> new 1150  (oldNo collides with added line 1143!)
        let filePath = "blockchain/indexers/flatutreexoproofindex.go"
        let commit = Commit(
            sha: "1111222233334444",
            shortSha: "1111222233",
            subject: "indexers: check deleted leaf count",
            body: "",
            author: "alice",
            authoredAt: "2026-12-09",
            files: [
                DiffFile(
                    path: filePath,
                    oldPath: nil,
                    change: "modified",
                    language: "go",
                    notes: nil,
                    added: 7,
                    deleted: 1,
                    hunks: [
                        DiffHunk(
                            oldStart: 1140,
                            oldCount: 4,
                            newStart: 1141,
                            newCount: 10,
                            section: "func buildProof()",
                            lines: [
                                DiffLine(kind: "context", oldNo: 1140, newNo: 1141, text: "", spans: nil),
                                DiffLine(kind: "del", oldNo: 1141, newNo: nil, text: "\t_, outCount, _, outskip := blockchain.Dedupe()", spans: nil),
                                DiffLine(kind: "add", oldNo: nil, newNo: 1142, text: "\tinCount, outCount, inskip, outskip := blockchain.Dedupe()", spans: nil),
                                DiffLine(kind: "add", oldNo: nil, newNo: 1143, text: "\texpectedDels := inCount - len(block.Transactions())", spans: nil),
                                DiffLine(kind: "add", oldNo: nil, newNo: 1144, text: "\tif len(delHashes) != expectedDels {", spans: nil),
                                DiffLine(kind: "add", oldNo: nil, newNo: 1145, text: "\t\treturn nil, nil, nil, nil, fmt.Errorf(\"mismatch\")", spans: nil),
                                DiffLine(kind: "add", oldNo: nil, newNo: 1146, text: "\t\t\"height %d: expected %d\",", spans: nil),
                                DiffLine(kind: "add", oldNo: nil, newNo: 1147, text: "\t\tblock.Height(), expectedDels)", spans: nil),
                                DiffLine(kind: "add", oldNo: nil, newNo: 1148, text: "\t}", spans: nil),
                                DiffLine(kind: "context", oldNo: 1142, newNo: 1149, text: "\tadds := blockchain.BlockToAddLeaves(block, outskip)", spans: nil),
                                DiffLine(kind: "context", oldNo: 1143, newNo: 1150, text: "\tfor _, add := range adds {", spans: nil),
                            ]
                        )
                    ]
                )
            ]
        )

        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 14, tabWidth: 4)
        let map = DisplayMap.build(commit: commit, metrics: metrics)

        let ctx1141Row = try XCTUnwrap(map.rows.first(where: {
            if case .code(_, _, _, "context") = $0.kind { return $0.newNo == 1141 }
            return false
        }))
        let del1141Row = try XCTUnwrap(map.rows.first(where: {
            if case .code(_, _, _, "del") = $0.kind { return $0.oldNo == 1141 }
            return false
        }))
        let add1143Row = try XCTUnwrap(map.rows.first(where: {
            if case .code(_, _, _, "add") = $0.kind { return $0.newNo == 1143 }
            return false
        }))
        let ctx1150Row = try XCTUnwrap(map.rows.first(where: {
            if case .code(_, _, _, "context") = $0.kind { return $0.newNo == 1150 }
            return false
        }))

        let ctx1141Anchor = try XCTUnwrap(LineCommentAnchor.fromDiffRow(rowIndex: ctx1141Row.index, in: map, commit: commit))
        let del1141Anchor = try XCTUnwrap(LineCommentAnchor.fromDiffRow(rowIndex: del1141Row.index, in: map, commit: commit))
        let add1143Anchor = try XCTUnwrap(LineCommentAnchor.fromDiffRow(rowIndex: add1143Row.index, in: map, commit: commit))
        let ctx1150Anchor = try XCTUnwrap(LineCommentAnchor.fromDiffRow(rowIndex: ctx1150Row.index, in: map, commit: commit))

        func makeQuestion(id: String, anchor: LineCommentAnchor) -> AgentQuestion {
            AgentQuestion(
                id: id,
                reviewId: "rev_1",
                targetSha: commit.sha,
                targetShortSha: commit.shortSha,
                filePath: anchor.filePath,
                line: anchor.line,
                oldLine: anchor.oldLine,
                newLine: anchor.newLine,
                side: anchor.side,
                question: "Why?",
                status: "succeeded",
                createdAt: "2026-12-09T00:00:00Z",
                updatedAt: "2026-12-09T00:00:00Z"
            )
        }

        func makeComment(id: String, anchor: LineCommentAnchor) -> LineComment {
            LineComment(
                id: id,
                reviewId: "rev_1",
                commitSha: commit.sha,
                commitKey: "k1",
                filePath: anchor.filePath,
                line: anchor.line,
                oldLine: anchor.oldLine,
                newLine: anchor.newLine,
                side: anchor.side,
                body: "Check this",
                status: "open",
                createdAt: "2026-12-09T00:00:00Z",
                updatedAt: "2026-12-09T00:00:00Z"
            )
        }

        // 1. Question/comment on added line 1143 must mark ONLY added row 1143, NOT context row 1150 (whose oldNo is 1143).
        let qAdd1143 = makeQuestion(id: "q_add_1143", anchor: add1143Anchor)
        let cAdd1143 = makeComment(id: "c_add_1143", anchor: add1143Anchor)
        XCTAssertEqual(map.questionedRowIndices(for: [qAdd1143], in: commit), Set([add1143Row.index]))
        XCTAssertEqual(map.commentedRowIndices(for: [cAdd1143], in: commit), Set([add1143Row.index]))
        XCTAssertTrue(qAdd1143.matches(anchor: add1143Anchor))
        XCTAssertFalse(qAdd1143.matches(anchor: ctx1150Anchor))
        XCTAssertTrue(cAdd1143.matches(anchor: add1143Anchor))
        XCTAssertFalse(cAdd1143.matches(anchor: ctx1150Anchor))

        // 2. Question/comment on context line 1150 (oldLine=1143, newLine=1150) must mark ONLY context row 1150, NOT added row 1143.
        let qCtx1150 = makeQuestion(id: "q_ctx_1150", anchor: ctx1150Anchor)
        let cCtx1150 = makeComment(id: "c_ctx_1150", anchor: ctx1150Anchor)
        XCTAssertEqual(map.questionedRowIndices(for: [qCtx1150], in: commit), Set([ctx1150Row.index]))
        XCTAssertEqual(map.commentedRowIndices(for: [cCtx1150], in: commit), Set([ctx1150Row.index]))
        XCTAssertTrue(qCtx1150.matches(anchor: ctx1150Anchor))
        XCTAssertFalse(qCtx1150.matches(anchor: add1143Anchor))
        XCTAssertTrue(cCtx1150.matches(anchor: ctx1150Anchor))
        XCTAssertFalse(cCtx1150.matches(anchor: add1143Anchor))

        // 3. Question/comment on deleted line 1141 must mark ONLY deleted row 1141, NOT context row 1141 (newNo=1141).
        let qDel1141 = makeQuestion(id: "q_del_1141", anchor: del1141Anchor)
        let cDel1141 = makeComment(id: "c_del_1141", anchor: del1141Anchor)
        XCTAssertEqual(map.questionedRowIndices(for: [qDel1141], in: commit), Set([del1141Row.index]))
        XCTAssertEqual(map.commentedRowIndices(for: [cDel1141], in: commit), Set([del1141Row.index]))
        XCTAssertTrue(qDel1141.matches(anchor: del1141Anchor))
        XCTAssertFalse(qDel1141.matches(anchor: ctx1141Anchor))
        XCTAssertTrue(cDel1141.matches(anchor: del1141Anchor))
        XCTAssertFalse(cDel1141.matches(anchor: ctx1141Anchor))

        // 4. Question/comment on context line 1141 must mark ONLY context row 1141, NOT deleted row 1141.
        let qCtx1141 = makeQuestion(id: "q_ctx_1141", anchor: ctx1141Anchor)
        let cCtx1141 = makeComment(id: "c_ctx_1141", anchor: ctx1141Anchor)
        XCTAssertEqual(map.questionedRowIndices(for: [qCtx1141], in: commit), Set([ctx1141Row.index]))
        XCTAssertEqual(map.commentedRowIndices(for: [cCtx1141], in: commit), Set([ctx1141Row.index]))
        XCTAssertTrue(qCtx1141.matches(anchor: ctx1141Anchor))
        XCTAssertFalse(qCtx1141.matches(anchor: del1141Anchor))
        XCTAssertTrue(cCtx1141.matches(anchor: ctx1141Anchor))
        XCTAssertFalse(cCtx1141.matches(anchor: del1141Anchor))

        // 5. Whole-file dive (post-commit view): new & context anchors match their new line, while deleted ("old") anchors never match.
        let wholeFile = FileContent(
            path: filePath,
            sha: commit.sha,
            language: "go",
            lines: [
                DiffLine(kind: "context", oldNo: 1141, newNo: 1141, text: "", spans: nil),
                DiffLine(kind: "context", oldNo: 1143, newNo: 1143, text: "\texpectedDels := inCount - len(block.Transactions())", spans: nil),
                DiffLine(kind: "context", oldNo: 1150, newNo: 1150, text: "\tfor _, add := range adds {", spans: nil),
            ]
        )
        let diveMap = DisplayMap.buildWholeFile(file: wholeFile, metrics: metrics)
        let dive1141Row = try XCTUnwrap(diveMap.rows.first(where: { $0.newNo == 1141 }))
        let dive1143Row = try XCTUnwrap(diveMap.rows.first(where: { $0.newNo == 1143 }))
        let dive1150Row = try XCTUnwrap(diveMap.rows.first(where: { $0.newNo == 1150 }))

        let dive1141Anchor = try XCTUnwrap(LineCommentAnchor.fromWholeFileRow(rowIndex: dive1141Row.index, in: diveMap, file: wholeFile, commitSubject: commit.subject))
        let dive1150Anchor = try XCTUnwrap(LineCommentAnchor.fromWholeFileRow(rowIndex: dive1150Row.index, in: diveMap, file: wholeFile, commitSubject: commit.subject))
        XCTAssertNil(dive1150Anchor.oldLine)
        XCTAssertEqual(dive1150Anchor.side, "new")

        // Diff context line 1150 matches whole-file line 1150 (and not 1143).
        XCTAssertEqual(diveMap.questionedRowIndices(for: [qCtx1150], in: nil, diveFilePath: filePath), Set([dive1150Row.index]))
        XCTAssertTrue(qCtx1150.matches(anchor: dive1150Anchor))

        // Whole-file question on line 1150 matches diff context line 1150 (and not added line 1143).
        let qDive1150 = makeQuestion(id: "q_dive_1150", anchor: dive1150Anchor)
        XCTAssertEqual(map.questionedRowIndices(for: [qDive1150], in: commit), Set([ctx1150Row.index]))
        XCTAssertTrue(qDive1150.matches(anchor: ctx1150Anchor))
        XCTAssertFalse(qDive1150.matches(anchor: add1143Anchor))

        // Diff added line 1143 matches whole-file line 1143.
        XCTAssertEqual(diveMap.questionedRowIndices(for: [qAdd1143], in: nil, diveFilePath: filePath), Set([dive1143Row.index]))

        // Diff deleted line 1141 must NOT match whole-file line 1141.
        XCTAssertTrue(diveMap.questionedRowIndices(for: [qDel1141], in: nil, diveFilePath: filePath).isEmpty)
        XCTAssertTrue(diveMap.commentedRowIndices(for: [cDel1141], in: nil, diveFilePath: filePath).isEmpty)
        XCTAssertFalse(qDel1141.matches(anchor: dive1141Anchor))
        XCTAssertFalse(cDel1141.matches(anchor: dive1141Anchor))

        // 6. Legacy/fallback side inference, zero line values, and commit-level/message isolation.
        let legacyOldQ = AgentQuestion(
            id: "q_legacy_old",
            reviewId: "rev_1",
            targetSha: commit.sha,
            targetShortSha: commit.shortSha,
            filePath: filePath,
            line: 1141,
            oldLine: 1141,
            newLine: 0,
            side: "",
            question: "Legacy old side",
            status: "succeeded",
            createdAt: "2026-12-09T00:00:00Z",
            updatedAt: "2026-12-09T00:00:00Z"
        )
        XCTAssertEqual(map.questionedRowIndices(for: [legacyOldQ], in: commit), Set([del1141Row.index]))
        XCTAssertTrue(legacyOldQ.matches(anchor: del1141Anchor))
        XCTAssertFalse(legacyOldQ.matches(anchor: ctx1141Anchor))

        let commitAnchor = LineCommentAnchor.forCommit(commit, in: map)
        let msgAnchor = LineCommentAnchor.fromCommitMessage(commit: commit, line: 1, in: map)
        let qCommit = AgentQuestion(
            id: "q_commit",
            reviewId: "rev_1",
            targetSha: commit.sha,
            targetShortSha: commit.shortSha,
            side: AgentQuestion.commitSide,
            question: "Whole commit?",
            status: "succeeded",
            createdAt: "2026-12-09T00:00:00Z",
            updatedAt: "2026-12-09T00:00:00Z"
        )
        let qMsg = AgentQuestion(
            id: "q_msg",
            reviewId: "rev_1",
            targetSha: commit.sha,
            targetShortSha: commit.shortSha,
            filePath: LineComment.commitMessageFilePath,
            line: 1,
            newLine: 1,
            side: LineComment.commitMessageSide,
            question: "Subject?",
            status: "succeeded",
            createdAt: "2026-12-09T00:00:00Z",
            updatedAt: "2026-12-09T00:00:00Z"
        )
        XCTAssertTrue(qCommit.matches(anchor: commitAnchor))
        XCTAssertFalse(qCommit.matches(anchor: add1143Anchor))
        XCTAssertFalse(qCommit.matches(anchor: msgAnchor))
        XCTAssertTrue(qMsg.matches(anchor: msgAnchor))
        XCTAssertFalse(qMsg.matches(anchor: commitAnchor))
        XCTAssertFalse(qMsg.matches(anchor: add1143Anchor))
        XCTAssertFalse(cAdd1143.matches(anchor: commitAnchor))
        XCTAssertFalse(cAdd1143.matches(anchor: msgAnchor))
    }

    func testSessionContinuityAndReviewSummaryRunningAgentCounts() throws {
        // 1. Legacy ReviewSummary payload without runningEdits / runningQuestions decodes cleanly to 0.
        let legacyJSON = """
        {
          "id": "rev_1",
          "repoName": "btcd",
          "repoPath": "/repo/btcd",
          "branch": "fix/undo",
          "baseRef": "main",
          "headSha": "aaaa1111",
          "shortHead": "aaaa1111",
          "commitCount": 3,
          "approved": 1,
          "rejected": 0,
          "pending": 2,
          "registered": true,
          "updatedAt": "2026-12-09T06:46:26Z"
        }
        """
        let legacySummary = try JSONDecoder().decode(ReviewSummary.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacySummary.runningEdits, 0)
        XCTAssertEqual(legacySummary.runningQuestions, 0)
        XCTAssertFalse(legacySummary.hasRunningAgents)

        // 2. Enriched ReviewSummary payload with running agent counts decodes accurately.
        let activeJSON = """
        {
          "id": "rev_2",
          "repoName": "btcd",
          "repoPath": "/repo/btcd",
          "branch": "fix/undo",
          "baseRef": "main",
          "headSha": "bbbb2222",
          "shortHead": "bbbb2222",
          "commitCount": 3,
          "approved": 1,
          "rejected": 0,
          "pending": 2,
          "registered": true,
          "updatedAt": "2026-12-09T06:46:26Z",
          "runningEdits": 1,
          "runningQuestions": 2
        }
        """
        let activeSummary = try JSONDecoder().decode(ReviewSummary.self, from: Data(activeJSON.utf8))
        XCTAssertEqual(activeSummary.runningEdits, 1)
        XCTAssertEqual(activeSummary.runningQuestions, 2)
        XCTAssertTrue(activeSummary.hasRunningAgents)

        // 3. ReviewSessionContinuity server URL normalization & age checks.
        let snap = ReviewSessionSnapshot(
            reviewId: "rev_2",
            commitSha: "sha_orig",
            activeQuestionId: "ask_123",
            serverURL: "https://nixos.capybara-banana.ts.net:9443/",
            updatedAtEpochSec: 1_800_000_000
        )
        XCTAssertTrue(ReviewSessionContinuity.isRestorable(
            snapshot: snap,
            currentServerURL: "https://NIXOS.capybara-banana.ts.net:9443",
            nowEpochSec: 1_800_003_600
        ))
        XCTAssertFalse(ReviewSessionContinuity.isRestorable(
            snapshot: snap,
            currentServerURL: "https://other.ts.net:9443",
            nowEpochSec: 1_800_003_600
        ))
        XCTAssertFalse(ReviewSessionContinuity.isRestorable(
            snapshot: snap,
            currentServerURL: "https://nixos.capybara-banana.ts.net:9443",
            nowEpochSec: 1_800_000_000 + ReviewSessionContinuity.defaultMaxRestoreAgeSec + 10
        ))

        // 4. Commit resolution follows chained succeeded edits completed while app was closed.
        let edit1 = AgentEditJob(
            id: "job_1",
            reviewId: "rev_2",
            repoPath: "/repo/btcd",
            branch: "fix/undo",
            backend: "agy",
            targetSha: "sha_orig",
            targetShortSha: "sha_orig",
            targetSubject: "orig",
            oldHeadSha: "head_0",
            newCommitSha: "sha_mid",
            newShortSha: "sha_mid",
            newHeadSha: "head_1",
            status: "succeeded",
            createdAt: "2026-12-09T06:40:00Z",
            updatedAt: "2026-12-09T06:41:00Z"
        )
        let edit2 = AgentEditJob(
            id: "job_2",
            reviewId: "rev_2",
            repoPath: "/repo/btcd",
            branch: "fix/undo",
            backend: "agy",
            targetSha: "sha_mid",
            targetShortSha: "sha_mid",
            targetSubject: "mid",
            oldHeadSha: "head_1",
            newCommitSha: "sha_final",
            newShortSha: "sha_final",
            newHeadSha: "head_2",
            status: "succeeded",
            createdAt: "2026-12-09T06:42:00Z",
            updatedAt: "2026-12-09T06:43:00Z"
        )
        XCTAssertEqual(
            ReviewSessionContinuity.resolveRestoredCommitIndex(
                commitSHAs: ["sha_base", "sha_final", "sha_tip"],
                savedCommitSha: "sha_orig",
                recentEditJobs: [edit2, edit1]
            ),
            1
        )
        XCTAssertEqual(
            ReviewSessionContinuity.resolveRestoredCommitIndex(
                commitSHAs: ["sha_base", "sha_orig", "sha_tip"],
                savedCommitSha: "sha_orig",
                recentEditJobs: []
            ),
            1
        )
        XCTAssertNil(
            ReviewSessionContinuity.resolveRestoredCommitIndex(
                commitSHAs: ["sha_base", "sha_other"],
                savedCommitSha: "sha_unknown",
                recentEditJobs: [edit1]
            )
        )

        func commit(_ sha: String, key: String) -> CommitWithState {
            CommitWithState(sha: sha, shortSha: sha, subject: "", body: "", author: "", authoredAt: "",
                            files: [], commitKey: key, decision: "undecided")
        }
        let commits = [commit("sha_final", key: "edited"), commit("rebased", key: "tip")]
        XCTAssertEqual(ReviewSessionContinuity.resolveRestoredCommitIndex(
            commits: commits, previous: commit("sha_tip", key: "tip"), recentEditJobs: [edit2, edit1]
        ), 1)

        // 5. Recent completion banner window check.
        let nowEpoch = try XCTUnwrap(ReviewSessionContinuity.parseISO8601EpochSec("2026-12-09T07:00:00Z"))
        XCTAssertTrue(ReviewSessionContinuity.shouldSurfaceRecentCompletion(
            status: "succeeded",
            completedAtISO: "2026-12-09T06:50:00Z",
            updatedAtISO: nil,
            nowEpochSec: nowEpoch
        ))
        XCTAssertFalse(ReviewSessionContinuity.shouldSurfaceRecentCompletion(
            status: "succeeded",
            completedAtISO: "2026-12-09T05:00:00Z",
            updatedAtISO: nil,
            nowEpochSec: nowEpoch
        ))
        XCTAssertFalse(ReviewSessionContinuity.shouldSurfaceRecentCompletion(
            status: "cancelled",
            completedAtISO: "2026-12-09T06:59:00Z",
            updatedAtISO: nil,
            nowEpochSec: nowEpoch
        ))
    }

    func testQuestionToFixTimelineWholeCommitCommentsAndChainedHeadResolution() throws {
        // 1. Decode AgentQuestion.editJobIds and AgentEditJob.sourceQuestionId (plus defensive null/missing).
        let qJSON = """
        {
          "id": "ask_99",
          "reviewId": "rev_1",
          "backend": "agy",
          "targetSha": "sha_new",
          "targetShortSha": "sha_new",
          "side": "commit",
          "question": "Any bug here?",
          "answer": "Yes, return 42.",
          "turns": [
            {
              "id": "turn_1",
              "question": "Any bug here?",
              "answer": "Yes, return 42.",
              "backend": "agy",
              "status": "succeeded",
              "createdAt": "2026-12-09T07:00:00Z"
            },
            {
              "id": "turn_2",
              "question": "Did the fix handle edge cases?",
              "answer": "Looks clean now.",
              "backend": "agy",
              "status": "succeeded",
              "createdAt": "2026-12-09T07:05:00Z"
            }
          ],
          "editJobIds": ["edit_1"],
          "status": "succeeded",
          "createdAt": "2026-12-09T07:00:00Z",
          "updatedAt": "2026-12-09T07:05:00Z"
        }
        """
        let q = try JSONDecoder().decode(AgentQuestion.self, from: Data(qJSON.utf8))
        XCTAssertEqual(q.editJobIds, ["edit_1"])
        XCTAssertTrue(q.hasCompletedAnswer)
        XCTAssertEqual(q.completedAnswerCount, 2)

        let jobJSON = """
        {
          "id": "edit_1",
          "reviewId": "rev_1",
          "backend": "agy",
          "targetSha": "sha_old",
          "targetShortSha": "sha_old",
          "oldHeadSha": "head_1",
          "newCommitSha": "sha_new",
          "newShortSha": "sha_new",
          "newHeadSha": "head_2",
          "sourceQuestionId": "ask_99",
          "comments": [
            {
              "id": "cmt_1",
              "reviewId": "rev_1",
              "commitSha": "sha_old",
              "commitKey": "key_1",
              "filePath": "",
              "line": 0,
              "side": "commit",
              "body": "Fix return value to 42",
              "status": "applied",
              "createdAt": "2026-12-09T07:02:00Z",
              "updatedAt": "2026-12-09T07:02:00Z"
            }
          ],
          "status": "succeeded",
          "summary": "Updated Alpha to return 42.",
          "revertible": true,
          "createdAt": "2026-12-09T07:02:00Z",
          "updatedAt": "2026-12-09T07:03:00Z"
        }
        """
        let job1 = try JSONDecoder().decode(AgentEditJob.self, from: Data(jobJSON.utf8))
        XCTAssertEqual(job1.sourceQuestionId, "ask_99")
        XCTAssertEqual(job1.comments.count, 1)
        XCTAssertTrue(job1.comments[0].isCommitLevel)
        XCTAssertEqual(job1.comments[0].displayLocation, "Whole Commit")

        // 2. Whole-commit comments match commit-level anchors and never emit bogus gutter row markers.
        let commit = Commit(
            sha: "sha_old",
            shortSha: "sha_old",
            subject: "demo",
            body: "",
            author: "alice",
            authoredAt: "2026-12-09",
            files: [
                DiffFile(
                    path: "alpha.go",
                    oldPath: nil,
                    change: "modified",
                    language: "go",
                    notes: nil,
                    added: 1,
                    deleted: 0,
                    hunks: [
                        DiffHunk(oldStart: 1, oldCount: 0, newStart: 1, newCount: 1, section: nil, lines: [
                            DiffLine(kind: "add", oldNo: nil, newNo: 1, text: "func Alpha() int { return 10 }", spans: nil)
                        ])
                    ]
                )
            ]
        )
        let metrics = GridMetrics(codeWidthPt: 600, fontSizePt: 14, tabWidth: 4)
        let map = DisplayMap.build(commit: commit, metrics: metrics)
        let commitAnchor = LineCommentAnchor.forCommit(commit, in: map)
        let openWholeCommitComment = LineComment(
            id: "cmt_open",
            reviewId: "rev_1",
            commitSha: "sha_old",
            commitKey: "key_1",
            filePath: "",
            line: 0,
            side: LineComment.commitSide,
            body: "Whole commit note",
            status: "open",
            createdAt: "2026-12-09T07:00:00Z",
            updatedAt: "2026-12-09T07:00:00Z"
        )
        XCTAssertTrue(openWholeCommitComment.matches(anchor: commitAnchor))
        XCTAssertTrue(map.commentedRowIndices(for: [openWholeCommitComment], in: commit).isEmpty)

        // 3. Interleaved timeline merges Q1 -> Fix 1 -> Q2 -> Fix 2 chronologically and excludes unrelated jobs.
        let job2 = AgentEditJob(
            id: "edit_2",
            reviewId: "rev_1",
            repoPath: "/repo",
            branch: "feat",
            backend: "claude",
            targetSha: "sha_new",
            targetShortSha: "sha_new",
            targetSubject: "demo",
            oldHeadSha: "head_2",
            newCommitSha: "sha_new2",
            newShortSha: "sha_new2",
            newHeadSha: "head_3",
            sourceQuestionId: "ask_99",
            status: "succeeded",
            createdAt: "2026-12-09T07:06:00Z",
            updatedAt: "2026-12-09T07:07:00Z"
        )
        let unrelatedJob = AgentEditJob(
            id: "edit_other",
            reviewId: "rev_1",
            repoPath: "/repo",
            branch: "feat",
            backend: "agy",
            targetSha: "sha_old",
            targetShortSha: "sha_old",
            targetSubject: "demo",
            oldHeadSha: "head_1",
            sourceQuestionId: "ask_other",
            status: "succeeded",
            createdAt: "2026-12-09T07:01:00Z",
            updatedAt: "2026-12-09T07:01:00Z"
        )

        let timeline = QuestionThreadTimeline.build(question: q, allJobs: [job2, unrelatedJob, job1, job1])
        XCTAssertEqual(timeline.map(\.id), ["turn:turn_1", "edit:edit_1", "turn:turn_2", "edit:edit_2"])

        // 4. Chained expected head resolution tracks head_1 -> head_2 -> head_3 seamlessly.
        XCTAssertEqual(
            QuestionThreadTimeline.effectiveExpectedHeadSha(currentHeadSha: "head_1", linkedJobs: [job2, job1]),
            "head_3"
        )
        XCTAssertEqual(
            QuestionThreadTimeline.effectiveExpectedHeadSha(currentHeadSha: "head_3", linkedJobs: [job2, job1]),
            "head_3"
        )

        // 5. Commit editability tracks rewrite chains (succeeded and reverted) before liveDetail reloads.
        XCTAssertTrue(
            QuestionThreadTimeline.isQuestionCommitEditable(
                targetSha: "sha_new2",
                commitKey: "key_new2",
                branchCommitSHAs: Set(["sha_old"]),
                branchCommitKeys: Set(["key_old"]),
                linkedJobs: [job1, job2]
            )
        )
        let revertedJob2 = AgentEditJob(
            id: "edit_2",
            reviewId: "rev_1",
            repoPath: "/repo",
            branch: "feat",
            backend: "claude",
            targetSha: "sha_new",
            targetShortSha: "sha_new",
            targetSubject: "demo",
            oldHeadSha: "head_2",
            newCommitSha: "sha_new2",
            newShortSha: "sha_new2",
            newHeadSha: "head_3",
            sourceQuestionId: "ask_99",
            status: "reverted",
            createdAt: "2026-12-09T07:06:00Z",
            updatedAt: "2026-12-09T07:08:00Z"
        )
        XCTAssertTrue(
            QuestionThreadTimeline.isQuestionCommitEditable(
                targetSha: "sha_new",
                commitKey: nil,
                branchCommitSHAs: Set(["sha_new2"]),
                branchCommitKeys: [],
                linkedJobs: [revertedJob2]
            )
        )
        XCTAssertFalse(
            QuestionThreadTimeline.isQuestionCommitEditable(
                targetSha: "sha_foreign",
                commitKey: nil,
                branchCommitSHAs: Set(["sha_old"]),
                branchCommitKeys: Set(["key_old"]),
                linkedJobs: [job1, job2]
            )
        )
    }

    func testSessionQueueModelsTimelinePartitioningBannerPriorityAndReorderMath() throws {
        // 1. ReviewSummary decodes queuedEdits & queuedQuestions with backward-compatible 0 defaults.
        let summaryJSON = """
        {
          "id": "rev_q",
          "repoName": "revue",
          "repoPath": "/tmp/revue",
          "branch": "feat/queue",
          "baseRef": "main",
          "headSha": "abc1234567890",
          "shortHead": "abc1234567",
          "commitCount": 2,
          "approved": 0,
          "rejected": 0,
          "pending": 2,
          "registered": true,
          "updatedAt": "2026-12-09T08:00:00Z",
          "runningEdits": 1,
          "runningQuestions": 1,
          "queuedEdits": 3,
          "queuedQuestions": 2
        }
        """
        let summary = try JSONDecoder().decode(ReviewSummary.self, from: Data(summaryJSON.utf8))
        XCTAssertEqual(summary.runningEdits, 1)
        XCTAssertEqual(summary.runningQuestions, 1)
        XCTAssertEqual(summary.queuedEdits, 3)
        XCTAssertEqual(summary.queuedQuestions, 2)
        XCTAssertTrue(summary.hasRunningAgents)
        XCTAssertTrue(summary.hasQueuedAgents)
        XCTAssertTrue(summary.hasActiveOrQueuedAgents)

        // 2. LineComment status "queued" stays active for gutter markers but is NOT actionable as a passive note.
        let queuedComment = LineComment(
            id: "cmt_q",
            reviewId: "rev_q",
            commitSha: "sha_1",
            commitKey: "key_1",
            filePath: "alpha.go",
            line: 4,
            side: "new",
            body: "Fix alpha",
            status: "queued",
            jobId: "edit_q1",
            createdAt: "2026-12-09T08:01:00Z",
            updatedAt: "2026-12-09T08:01:00Z"
        )
        XCTAssertTrue(queuedComment.isActive)
        XCTAssertFalse(queuedComment.isActionable)

        // 3. Mixed thread queue separates running/completed items from queued Ask + Fix items ordered by threadOrder.
        let q = AgentQuestion(
            id: "ask_q",
            reviewId: "rev_q",
            targetSha: "sha_1",
            targetShortSha: "sha_1",
            question: "Q1 running",
            turns: [
                AgentQuestionTurn(id: "t1", question: "Q1 running", backend: "agy", status: "running", threadOrder: 1, createdAt: "2026-12-09T08:00:00Z"),
                AgentQuestionTurn(id: "t2", question: "Q2 queued after fix", backend: "claude", status: "queued", threadOrder: 3, createdAt: "2026-12-09T08:02:00Z"),
                AgentQuestionTurn(id: "t3", question: "Q3 queued before fix", backend: "agy", status: "queued", threadOrder: 2, createdAt: "2026-12-09T08:03:00Z"),
            ],
            editJobIds: ["edit_q2"],
            status: "running",
            createdAt: "2026-12-09T08:00:00Z",
            updatedAt: "2026-12-09T08:03:00Z"
        )

        let runningEdit = AgentEditJob(
            id: "edit_run",
            reviewId: "rev_q",
            repoPath: "/tmp/revue",
            branch: "feat/queue",
            backend: "agy",
            targetSha: "sha_1",
            targetShortSha: "sha_1",
            targetSubject: "commit 1",
            oldHeadSha: "head_1",
            status: "running",
            createdAt: "2026-12-09T08:00:10Z",
            updatedAt: "2026-12-09T08:00:10Z"
        )
        let queuedEdit1 = AgentEditJob(
            id: "edit_q1",
            reviewId: "rev_q",
            repoPath: "/tmp/revue",
            branch: "feat/queue",
            backend: "agy",
            targetSha: "sha_2",
            targetShortSha: "sha_2",
            targetSubject: "commit 2",
            oldHeadSha: "head_1",
            comments: [queuedComment],
            status: "queued",
            queueOrder: 1,
            queuePosition: 1,
            createdAt: "2026-12-09T08:01:00Z",
            updatedAt: "2026-12-09T08:01:00Z"
        )
        let queuedLinkedFix = AgentEditJob(
            id: "edit_q2",
            reviewId: "rev_q",
            repoPath: "/tmp/revue",
            branch: "feat/queue",
            backend: "claude",
            targetSha: "sha_1",
            targetShortSha: "sha_1",
            targetSubject: "commit 1",
            oldHeadSha: "head_1",
            comments: [queuedComment],
            sourceQuestionId: "ask_q",
            status: "queued",
            queueOrder: 2,
            queuePosition: 2,
            threadOrder: 4,
            createdAt: "2026-12-09T08:01:30Z",
            updatedAt: "2026-12-09T08:01:30Z"
        )

        let nonQueuedTimeline = QuestionThreadTimeline.buildNonQueued(question: q, allJobs: [queuedLinkedFix, runningEdit])
        XCTAssertEqual(nonQueuedTimeline.map(\.id), ["turn:t1"])

        let queuedTray = QuestionThreadTimeline.queuedItems(question: q, allJobs: [queuedLinkedFix, runningEdit, queuedEdit1])
        XCTAssertEqual(queuedTray.map(\.id), ["turn:t3", "turn:t2", "edit:edit_q2"])
        XCTAssertEqual(queuedTray[2].itemKind, "edit")
        XCTAssertTrue(queuedTray[2].canEdit)
        XCTAssertEqual(q.queuedTurnCount, 2)

        // 4. Repo queue ordering & banner preference (running > queued #1 > recent terminal).
        let orderedEdits = AgentQueueHelper.orderedQueuedEdits(from: [queuedLinkedFix, runningEdit, queuedEdit1])
        XCTAssertEqual(orderedEdits.map(\.id), ["edit_q1", "edit_q2"])
        XCTAssertEqual(AgentQueueHelper.nonQueuedEdits(from: [queuedLinkedFix, runningEdit, queuedEdit1]).map(\.id), ["edit_run"])

        let bannerWithRunning = AgentQueueHelper.preferredBannerJob(
            from: [queuedLinkedFix, queuedEdit1, runningEdit],
            currentBanner: queuedEdit1,
            dismissedID: nil
        )
        XCTAssertEqual(bannerWithRunning?.id, "edit_run")

        let bannerOnlyQueued = AgentQueueHelper.preferredBannerJob(
            from: [queuedLinkedFix, queuedEdit1],
            currentBanner: nil,
            dismissedID: nil
        )
        XCTAssertEqual(bannerOnlyQueued?.id, "edit_q1")

        // 5. Reorder index math for up/down moves across a 4-item queue [0, 1, 2, 3].
        XCTAssertNil(AgentQueueHelper.reorderTarget(movingIndex: 0, delta: -1, count: 4))
        XCTAssertEqual(AgentQueueHelper.reorderTarget(movingIndex: 1, delta: -1, count: 4), .beforeIndex(0))
        XCTAssertEqual(AgentQueueHelper.reorderTarget(movingIndex: 3, delta: -1, count: 4), .beforeIndex(2))
        XCTAssertEqual(AgentQueueHelper.reorderTarget(movingIndex: 0, delta: 1, count: 4), .beforeIndex(2))
        XCTAssertEqual(AgentQueueHelper.reorderTarget(movingIndex: 1, delta: 1, count: 4), .beforeIndex(3))
        XCTAssertEqual(AgentQueueHelper.reorderTarget(movingIndex: 2, delta: 1, count: 4), .end)
        XCTAssertNil(AgentQueueHelper.reorderTarget(movingIndex: 3, delta: 1, count: 4))

        // 6. Queued question latestProgressLine surfaces next queued turn progress instead of stale "Answer ready",
        //    and completed reordered timeline items render by threadOrder instead of original createdAt.
        let queuedQ = AgentQuestion(
            id: "ask_reordered",
            reviewId: "rev_q",
            targetSha: "sha_1",
            targetShortSha: "sha_1",
            question: "Q1 done",
            turns: [
                AgentQuestionTurn(id: "tr1", question: "Q1 done", answer: "A1", backend: "agy", status: "succeeded", threadOrder: 1, createdAt: "2026-12-09T08:00:00Z"),
                AgentQuestionTurn(id: "tr2", question: "Q2 moved before fix", answer: "A2", backend: "agy", status: "succeeded", threadOrder: 2, createdAt: "2026-12-09T08:02:00Z"),
                AgentQuestionTurn(id: "tr3", question: "Q3 waiting on fix", backend: "agy", status: "queued", progress: ["Queued — waiting for linked fix edit to finish..."], threadOrder: 4, createdAt: "2026-12-09T08:03:00Z"),
            ],
            editJobIds: ["edit_reordered"],
            status: "queued",
            progress: ["Answer ready"],
            createdAt: "2026-12-09T08:00:00Z",
            updatedAt: "2026-12-09T08:03:00Z"
        )
        XCTAssertEqual(queuedQ.latestProgressLine, "Queued — waiting for linked fix edit to finish...")

        let reorderedFix = AgentEditJob(
            id: "edit_reordered",
            reviewId: "rev_q",
            repoPath: "/tmp/revue",
            branch: "feat/queue",
            backend: "agy",
            targetSha: "sha_1",
            targetShortSha: "sha_1",
            targetSubject: "commit 1",
            oldHeadSha: "head_1",
            sourceQuestionId: "ask_reordered",
            status: "succeeded",
            threadOrder: 3,
            createdAt: "2026-12-09T08:01:00Z", // earlier createdAt than tr2, but higher threadOrder!
            updatedAt: "2026-12-09T08:02:30Z"
        )
        let reorderedTimeline = QuestionThreadTimeline.buildNonQueued(question: queuedQ, allJobs: [reorderedFix])
        XCTAssertEqual(reorderedTimeline.map(\.id), ["turn:tr1", "turn:tr2", "edit:edit_reordered"])
    }

    func testQueuePartitioningCompactLocationsAndPreviewFormatting() {
        let running = AgentEditJob(
            id: "j_run",
            reviewId: "rev_1",
            repoPath: "/tmp/repo",
            branch: "main",
            backend: "agy",
            targetSha: "aaa111",
            targetShortSha: "aaa111",
            targetSubject: "run",
            oldHeadSha: "head_0",
            status: "running",
            createdAt: "2026-12-09T09:00:00Z",
            updatedAt: "2026-12-09T09:00:00Z"
        )
        let queued = AgentEditJob(
            id: "j_q",
            reviewId: "rev_1",
            repoPath: "/tmp/repo",
            branch: "main",
            backend: "claude",
            targetSha: "aaa111",
            targetShortSha: "aaa111",
            targetSubject: "queued",
            oldHeadSha: "head_0",
            status: "queued",
            queueOrder: 1,
            queuePosition: 1,
            createdAt: "2026-12-09T09:01:00Z",
            updatedAt: "2026-12-09T09:01:00Z"
        )
        let done = AgentEditJob(
            id: "j_done",
            reviewId: "rev_1",
            repoPath: "/tmp/repo",
            branch: "main",
            backend: "agy",
            targetSha: "aaa111",
            targetShortSha: "aaa111",
            targetSubject: "done",
            oldHeadSha: "head_0",
            status: "succeeded",
            createdAt: "2026-12-09T08:50:00Z",
            updatedAt: "2026-12-09T08:55:00Z"
        )
        let all = [queued, running, done]
        XCTAssertEqual(AgentQueueHelper.activeRunningEdits(from: all).map(\.id), ["j_run"])
        XCTAssertEqual(AgentQueueHelper.orderedQueuedEdits(from: all).map(\.id), ["j_q"])
        XCTAssertEqual(AgentQueueHelper.historyEdits(from: all).map(\.id), ["j_done"])

        let fileComment = LineComment(
            id: "c1",
            reviewId: "rev_1",
            commitSha: "de2f977c0f1234",
            commitKey: "k1",
            filePath: "blockchain/indexers/flatutreexoproofindex.go",
            line: 442,
            side: "new",
            body: "check off-by-one",
            status: "open",
            createdAt: "2026-12-09T09:00:00Z",
            updatedAt: "2026-12-09T09:00:00Z"
        )
        XCTAssertEqual(
            fileComment.compactLocation,
            CompactLocation(primary: "flatutreexoproofindex.go:442", directory: "blockchain/indexers")
        )

        let rootFileLoc = AgentQueueHelper.compactLocation(
            filePath: "README.md",
            line: 12,
            isCommitMessage: false,
            isCommitLevel: false,
            commitShortSha: "de2f977c0f"
        )
        XCTAssertEqual(rootFileLoc, CompactLocation(primary: "README.md:12", directory: nil))

        let commitMsgLoc = AgentQueueHelper.compactLocation(
            filePath: LineComment.commitMessageFilePath,
            line: 1,
            isCommitMessage: true,
            isCommitLevel: false,
            commitShortSha: "de2f977c0f"
        )
        XCTAssertEqual(commitMsgLoc, CompactLocation(primary: "Commit Subject", directory: nil))

        let wholeCommitQ = AgentQuestion(
            id: "q_commit",
            reviewId: "rev_1",
            targetSha: "de2f977c0f1234",
            targetShortSha: "de2f977c0f",
            side: AgentQuestion.commitSide,
            question: "What does this commit change?",
            status: "succeeded",
            createdAt: "2026-12-09T09:00:00Z",
            updatedAt: "2026-12-09T09:00:00Z"
        )
        XCTAssertEqual(wholeCommitQ.compactLocation, CompactLocation(primary: "Commit de2f977c0f", directory: nil))

        let markdownAnswer = """
        ### Summary
        ---

        ```go
        ignoredCode()
        ```

        - **Yes — it does trigger the empty-block panic bug**, though `ttlState` is archival-only.
        > Additional context here.
        """
        XCTAssertEqual(
            AgentQueueHelper.compactPreviewText(markdownAnswer),
            "Summary: **Yes — it does trigger the empty-block panic bug**, though `ttlState` is archival-only. Additional context here."
        )

        let codeOnlyAnswer = """
        ```go
        if height == 0 { return 0 }
        return height - 1
        ```
        """
        XCTAssertEqual(
            AgentQueueHelper.compactPreviewText(codeOnlyAnswer),
            "if height == 0 { return 0 } return height - 1"
        )

        // Running Q&A with a queued follow-up must surface the actively running turn as headline (no duplicate with "Next queued").
        let runningWithQueued = AgentQuestion(
            id: "q_run_queued",
            reviewId: "rev_1",
            targetSha: "de2f977c0f1234",
            targetShortSha: "de2f977c0f",
            question: "Why the negative one?",
            turns: [
                AgentQuestionTurn(id: "t1", question: "Why the negative one?", backend: "agy", status: "running", threadOrder: 1, createdAt: "2026-12-09T09:00:00Z"),
                AgentQuestionTurn(id: "t2", question: "Also check height 0", backend: "agy", status: "queued", threadOrder: 2, createdAt: "2026-12-09T09:00:10Z"),
            ],
            status: "running",
            createdAt: "2026-12-09T09:00:00Z",
            updatedAt: "2026-12-09T09:00:10Z"
        )
        XCTAssertEqual(runningWithQueued.activeOrLatestQuestionText, "Why the negative one?")
        XCTAssertEqual(runningWithQueued.queuedTurns.first?.question, "Also check height 0")

        // Queued Q&A with reordered queued turns surfaces the first turn in execution order (threadOrder).
        let queuedReordered = AgentQuestion(
            id: "q_queued_reordered",
            reviewId: "rev_1",
            targetSha: "de2f977c0f1234",
            targetShortSha: "de2f977c0f",
            question: "Initial question",
            turns: [
                AgentQuestionTurn(id: "t1", question: "Initial question", answer: "Done", backend: "agy", status: "succeeded", threadOrder: 1, createdAt: "2026-12-09T09:00:00Z"),
                AgentQuestionTurn(id: "t2", question: "Second queued", backend: "agy", status: "queued", threadOrder: 3, createdAt: "2026-12-09T09:00:10Z"),
                AgentQuestionTurn(id: "t3", question: "First queued after reorder", backend: "agy", status: "queued", threadOrder: 2, createdAt: "2026-12-09T09:00:20Z"),
            ],
            status: "queued",
            createdAt: "2026-12-09T09:00:00Z",
            updatedAt: "2026-12-09T09:00:20Z"
        )
        XCTAssertEqual(queuedReordered.activeOrLatestQuestionText, "First queued after reorder")
    }

    func testDictationPreferencesDefaultsAndWhisperPromptCleanup() throws {
        // Default ReaderPreferences select on-device Large v3 Turbo Whisper.
        let defaults = ReaderPreferences.default
        XCTAssertEqual(defaults.dictationBackendMode, .onDeviceWhisper)
        XCTAssertEqual(defaults.localWhisperModel, .largeV3Turbo)

        // Legacy persisted JSON without dictation keys decodes cleanly to on-device Large v3 Turbo.
        let legacyJSON = #"{"autoSaveFontSize":true,"showThumbRail":false}"#
        let decodedLegacy = try JSONDecoder().decode(ReaderPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.dictationBackendMode, .onDeviceWhisper)
        XCTAssertEqual(decodedLegacy.localWhisperModel, .largeV3Turbo)

        // Round-trip explicit server mode + small.en model.
        let custom = ReaderPreferences(
            dictationBackendMode: .serverWhisper,
            localWhisperModel: .smallEn
        )
        let encoded = try JSONEncoder().encode(custom)
        let roundTripped = try JSONDecoder().decode(ReaderPreferences.self, from: encoded)
        XCTAssertEqual(roundTripped.dictationBackendMode, .serverWhisper)
        XCTAssertEqual(roundTripped.localWhisperModel, .smallEn)

        // Unknown raw strings safely fall back to defaults.
        XCTAssertEqual(DictationBackendMode.normalized("bogus"), .onDeviceWhisper)
        XCTAssertEqual(LocalWhisperModel.normalized("nonexistent_model"), .largeV3Turbo)

        // Prompt builder deduplicates case-insensitively, drops 1-char/oversized hints, and respects cap.
        let prompt = WhisperTranscriptHelper.buildPrompt(
            freeform: "Reviewing\nbtcd\tconsensus",
            hints: [
                "x",
                "BlockHeader",
                "blockheader",
                "CheckBlockSanity",
                String(repeating: "a", count: 65),
                "SpendJournal\n",
            ]
        )
        XCTAssertEqual(prompt, "Reviewing btcd consensus. BlockHeader, CheckBlockSanity, SpendJournal")

        let manyHints = (0..<60).map { "VeryLongIdentifierSymbolName_\($0)" }
        let cappedPrompt = WhisperTranscriptHelper.buildPrompt(hints: manyHints)
        XCTAssertLessThanOrEqual(cappedPrompt.count, WhisperTranscriptHelper.maxPromptChars)
        XCTAssertFalse(cappedPrompt.hasSuffix(","))

        // On-device prompt uses tighter character/hint caps while prioritizing earlier symbols.
        let onDevicePrompt = WhisperTranscriptHelper.buildOnDevicePrompt(hints: manyHints)
        XCTAssertLessThanOrEqual(onDevicePrompt.count, WhisperTranscriptHelper.maxOnDevicePromptChars)
        XCTAssertFalse(onDevicePrompt.hasSuffix(","))
        XCTAssertTrue(onDevicePrompt.contains("VeryLongIdentifierSymbolName_0"))
        XCTAssertLessThan(onDevicePrompt.count, cappedPrompt.count)

        // On-device transcription timeouts are strictly bounded for short, long, and non-finite clips.
        XCTAssertEqual(WhisperTranscriptHelper.localTranscriptionTimeoutSeconds(audioDurationSec: 0.5), 18.0, accuracy: 0.001)
        XCTAssertEqual(WhisperTranscriptHelper.localTranscriptionTimeoutSeconds(audioDurationSec: 4.0), 22.0, accuracy: 0.001)
        XCTAssertEqual(WhisperTranscriptHelper.localTranscriptionTimeoutSeconds(audioDurationSec: 120.0), 120.0, accuracy: 0.001)
        XCTAssertEqual(WhisperTranscriptHelper.localTranscriptionTimeoutSeconds(audioDurationSec: .nan), 18.0, accuracy: 0.001)
        XCTAssertEqual(WhisperTranscriptHelper.localTranscriptionTimeoutSeconds(audioDurationSec: -5.0), 18.0, accuracy: 0.001)

        // Transcript cleaner strips Whisper special tags, silence placeholders, and extra whitespace.
        XCTAssertEqual(WhisperTranscriptHelper.cleanTranscript("  [BLANK_AUDIO]  "), "")
        XCTAssertEqual(WhisperTranscriptHelper.cleanTranscript("(silence)"), "")
        XCTAssertEqual(
            WhisperTranscriptHelper.cleanTranscript("<|startoftranscript|><|en|><|0.00|>  Fix   checkBlockHeader\nplease <|endoftext|>"),
            "Fix checkBlockHeader please"
        )
    }

    func testLocalWhisperLifecyclePolicyPrewarmSignatureAndCrashGuard() throws {
        let os26 = "Version 26.5 (Build 23F123)"
        let os27 = "Version 27.0 (Build 24A100)"

        // Prewarm signature is keyed on OS version alone (ignores CFBundleVersion bumps).
        XCTAssertEqual(LocalWhisperLifecyclePolicy.prewarmSignature(osVersion: "  \(os26)\n"), os26)
        XCTAssertTrue(LocalWhisperLifecyclePolicy.needsPrewarm(storedSignature: nil, currentOSSignature: os26))
        XCTAssertTrue(LocalWhisperLifecyclePolicy.needsPrewarm(storedSignature: "", currentOSSignature: os26))
        XCTAssertFalse(LocalWhisperLifecyclePolicy.needsPrewarm(storedSignature: os26, currentOSSignature: os26))
        // Legacy "<osVersion>|<buildVersion>" entries on the same OS version do not force re-prewarm.
        XCTAssertFalse(LocalWhisperLifecyclePolicy.needsPrewarm(storedSignature: "\(os26)|142", currentOSSignature: os26))
        // Upgrading iPadOS invalidates both modern and legacy prewarm signatures.
        XCTAssertTrue(LocalWhisperLifecyclePolicy.needsPrewarm(storedSignature: os26, currentOSSignature: os27))
        XCTAssertTrue(LocalWhisperLifecyclePolicy.needsPrewarm(storedSignature: "\(os26)|142", currentOSSignature: os27))

        // In-flight CoreML breadcrumbs round-trip cleanly and reject malformed strings.
        let crumb = LocalWhisperLifecyclePolicy.encodeInFlightBreadcrumb(osSignature: os27, operation: .prewarm)
        let parsed = LocalWhisperLifecyclePolicy.parseInFlightBreadcrumb(crumb)
        XCTAssertEqual(parsed?.osSignature, os27)
        XCTAssertEqual(parsed?.operation, .prewarm)
        XCTAssertNil(LocalWhisperLifecyclePolicy.parseInFlightBreadcrumb(nil))
        XCTAssertNil(LocalWhisperLifecyclePolicy.parseInFlightBreadcrumb("no-delimiter"))
        XCTAssertNil(LocalWhisperLifecyclePolicy.parseInFlightBreadcrumb("\(os27)|unknown_op"))

        // Crash record blocks auto-load on the same OS version and unblocks after an OS upgrade.
        let crash = LocalWhisperCrashRecord(osSignature: os27, operation: .prewarm, count: 1)
        let encodedCrash = try JSONEncoder().encode(crash)
        let decodedCrash = try JSONDecoder().decode(LocalWhisperCrashRecord.self, from: encodedCrash)
        XCTAssertEqual(decodedCrash, crash)
        XCTAssertTrue(LocalWhisperLifecyclePolicy.isAutoLoadBlocked(crashRecord: crash, currentOSSignature: os27))
        XCTAssertFalse(LocalWhisperLifecyclePolicy.isAutoLoadBlocked(crashRecord: crash, currentOSSignature: os26))
        XCTAssertFalse(LocalWhisperLifecyclePolicy.isAutoLoadBlocked(crashRecord: nil, currentOSSignature: os27))

        // Memory-warning cooldown blocks automatic warmup for 5 minutes and expires afterward.
        XCTAssertFalse(LocalWhisperLifecyclePolicy.isMemoryWarningCooldownActive(lastWarningUptime: nil, nowUptime: 1000))
        XCTAssertTrue(LocalWhisperLifecyclePolicy.isMemoryWarningCooldownActive(lastWarningUptime: 1000, nowUptime: 1050))
        XCTAssertFalse(LocalWhisperLifecyclePolicy.isMemoryWarningCooldownActive(lastWarningUptime: 1000, nowUptime: 1301))

        // Auto-warmup gate enforces foreground, thermal state, crash guard, and memory-warning cooldown.
        XCTAssertTrue(
            LocalWhisperLifecyclePolicy.shouldAllowAutoWarmup(
                isForeground: true,
                isCriticalThermal: false,
                crashRecord: nil,
                currentOSSignature: os27,
                lastMemoryWarningUptime: nil,
                nowUptime: 1000
            )
        )
        XCTAssertFalse(
            LocalWhisperLifecyclePolicy.shouldAllowAutoWarmup(
                isForeground: false,
                isCriticalThermal: false,
                crashRecord: nil,
                currentOSSignature: os27,
                lastMemoryWarningUptime: nil,
                nowUptime: 1000
            )
        )
        XCTAssertFalse(
            LocalWhisperLifecyclePolicy.shouldAllowAutoWarmup(
                isForeground: true,
                isCriticalThermal: true,
                crashRecord: nil,
                currentOSSignature: os27,
                lastMemoryWarningUptime: nil,
                nowUptime: 1000
            )
        )
        XCTAssertFalse(
            LocalWhisperLifecyclePolicy.shouldAllowAutoWarmup(
                isForeground: true,
                isCriticalThermal: false,
                crashRecord: crash,
                currentOSSignature: os27,
                lastMemoryWarningUptime: nil,
                nowUptime: 1000
            )
        )
        XCTAssertFalse(
            LocalWhisperLifecyclePolicy.shouldAllowAutoWarmup(
                isForeground: true,
                isCriticalThermal: false,
                crashRecord: nil,
                currentOSSignature: os27,
                lastMemoryWarningUptime: 900,
                nowUptime: 1000
            )
        )
    }

    func testWorkSessionModelsDecodePartitionOrderAndBranchPreview() throws {
        let json = """
        {
          "queuePaused": true,
          "sessions": [
            {
              "id": "sess_q2",
              "title": "Second feature",
              "repoPath": "/repos/utreexod",
              "repoName": "utreexod",
              "repoDisplayName": "utreexod/utreexod",
              "workspaceMode": "worktree",
              "baseRef": "origin/main",
              "backend": "claude",
              "status": "queued",
              "queueOrder": 5,
              "queuePosition": 2,
              "turns": [
                {"id": "st_1", "prompt": "Add metrics", "backend": "claude", "status": "queued", "turnOrder": 1, "createdAt": "2026-12-10T06:00:00Z"},
                {"id": "st_2", "prompt": "Add docs", "backend": "claude", "status": "queued", "turnOrder": 2, "createdAt": "2026-12-10T06:01:00Z"}
              ],
              "createdAt": "2026-12-10T06:00:00Z",
              "updatedAt": "2026-12-10T06:01:00Z"
            },
            {
              "id": "sess_q1",
              "title": "First feature",
              "repoPath": "/repos/btcd",
              "repoName": "btcd",
              "status": "queued",
              "queueOrder": 2,
              "queuePosition": 1,
              "turns": [
                {"id": "st_a", "prompt": "Rate limit peers", "backend": "agy", "status": "queued", "turnOrder": 1, "createdAt": "2026-12-10T05:59:00Z"}
              ],
              "createdAt": "2026-12-10T05:59:00Z",
              "updatedAt": "2026-12-10T05:59:00Z"
            },
            {
              "id": "sess_run",
              "title": "Active feature",
              "repoPath": "/repos/revue",
              "repoName": "revue",
              "branch": "revue/queue-tab",
              "reviewId": "rev_123",
              "status": "running",
              "turns": [
                {"id": "st_r1", "prompt": "Build queue tab", "backend": "agy", "status": "running", "progress": ["agy writing swift"], "turnOrder": 1, "createdAt": "2026-12-10T05:50:00Z"},
                {"id": "st_r2", "prompt": "Add search", "backend": "agy", "status": "queued", "turnOrder": 2, "createdAt": "2026-12-10T05:55:00Z"}
              ],
              "createdAt": "2026-12-10T05:50:00Z",
              "updatedAt": "2026-12-10T05:55:00Z"
            },
            {
              "id": "sess_done",
              "title": "Completed feature",
              "repoPath": "/repos/revue",
              "repoName": "revue",
              "branch": "feat/done",
              "reviewId": "rev_done",
              "status": "completed",
              "commitCount": 2,
              "headSha": "abcdef123456",
              "shortHead": "abcdef1234",
              "turns": [],
              "createdAt": "2026-12-10T04:00:00Z",
              "updatedAt": "2026-12-10T04:10:00Z"
            },
            {
              "id": "sess_settled",
              "title": "Old settled feature",
              "repoPath": "/repos/revue",
              "repoName": "revue",
              "status": "completed",
              "settled": true,
              "turns": [],
              "createdAt": "2026-12-09T04:00:00Z",
              "updatedAt": "2026-12-09T04:10:00Z"
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(WorkSessionsResponse.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.queuePaused)
        XCTAssertEqual(decoded.sessions.count, 5)

        let running = WorkSessionQueueHelper.runningSessions(from: decoded.sessions)
        XCTAssertEqual(running.map(\.id), ["sess_run"])
        XCTAssertEqual(running[0].latestProgressLine, "agy writing swift")
        XCTAssertEqual(running[0].queuedFollowUpCount, 1)

        let queued = WorkSessionQueueHelper.orderedQueuedSessions(from: decoded.sessions)
        XCTAssertEqual(queued.map(\.id), ["sess_q1", "sess_q2"])
        XCTAssertEqual(queued[0].queuedFollowUpCount, 0)
        XCTAssertEqual(queued[1].queuedFollowUpCount, 1)

        let ready = WorkSessionQueueHelper.readySessions(from: decoded.sessions)
        XCTAssertEqual(ready.map(\.id), ["sess_done"])
        XCTAssertTrue(ready[0].canOpenReview)

        let settled = WorkSessionQueueHelper.settledSessions(from: decoded.sessions)
        XCTAssertEqual(settled.map(\.id), ["sess_settled"])

        XCTAssertEqual(WorkSessionQueueHelper.activeBadgeCount(from: decoded.sessions), 3)
        XCTAssertEqual(WorkSessionQueueHelper.filtered(decoded.sessions, filter: .all).count, 4)
        XCTAssertEqual(WorkSessionQueueHelper.filtered(decoded.sessions, filter: .all, searchQuery: "utreexo").map(\.id), ["sess_q2"])
        XCTAssertEqual(WorkSessionQueueHelper.autoBranchPreview(from: "Add Per-Peer Rate Limiter!"), "revue/add-per-peer-rate-limiter")
        XCTAssertEqual(WorkSessionQueueHelper.autoBranchPreview(from: "   "), "revue/feature")

        // Reordered completed turns sort by turnOrder (execution order), and re-queued sessions expose
        // hasStartedWorkspace + nextQueuedTurn + queuedDisplayPrompt accurately.
        let reorderedSess = WorkSession(
            id: "sess_reordered",
            title: "Multi-turn session",
            repoPath: "/repos/demo",
            repoName: "demo",
            worktreePath: "/state/session-worktrees/sess_reordered",
            status: "queued",
            turns: [
                WorkSessionTurn(id: "t1", prompt: "First", status: "succeeded", turnOrder: 1, createdAt: "2026-12-10T01:00:00Z", completedAt: "2026-12-10T01:01:00Z"),
                WorkSessionTurn(id: "t2", prompt: "Ran third", status: "succeeded", turnOrder: 3, createdAt: "2026-12-10T01:02:00Z", completedAt: "2026-12-10T01:04:00Z"),
                WorkSessionTurn(id: "t3", prompt: "Ran second", status: "succeeded", turnOrder: 2, createdAt: "2026-12-10T01:03:00Z", completedAt: "2026-12-10T01:03:30Z"),
                WorkSessionTurn(id: "t4", prompt: "Waiting follow-up", backend: "claude", status: "queued", turnOrder: 4, createdAt: "2026-12-10T01:05:00Z"),
            ],
            createdAt: "2026-12-10T01:00:00Z",
            updatedAt: "2026-12-10T01:05:00Z"
        )
        XCTAssertTrue(reorderedSess.hasStartedWorkspace)
        XCTAssertFalse(queued[0].hasStartedWorkspace)
        XCTAssertEqual(reorderedSess.nonQueuedTurns.map(\.id), ["t1", "t3", "t2"])
        XCTAssertEqual(reorderedSess.nextQueuedTurn?.id, "t4")
        XCTAssertEqual(reorderedSess.queuedDisplayPrompt, "Waiting follow-up")

        // Repo/backend scoped filtering & T3 sidebar presentation helpers.
        let repoFiltered = WorkSessionQueueHelper.filtered(
            decoded.sessions,
            filter: .all,
            repoPath: "/repos/revue",
            backend: nil,
            searchQuery: ""
        )
        XCTAssertEqual(repoFiltered.map(\.id), ["sess_run", "sess_done"])

        let backendFiltered = WorkSessionQueueHelper.filtered(
            decoded.sessions,
            filter: .all,
            repoPath: nil,
            backend: "claude",
            searchQuery: ""
        )
        XCTAssertEqual(backendFiltered.map(\.id), ["sess_q2"])

        XCTAssertEqual(WorkSessionQueueHelper.repoMonogram(from: "bitcoin-projects"), "BP")
        XCTAssertEqual(WorkSessionQueueHelper.repoMonogram(from: "utreexo/utreexod"), "UT")
        XCTAssertEqual(WorkSessionQueueHelper.repoMonogram(from: "mapo-review"), "MR")
        XCTAssertEqual(WorkSessionQueueHelper.repoMonogram(from: "revue"), "RE")
        XCTAssertEqual(WorkSessionQueueHelper.repoMonogram(from: "   "), "RQ")

        let idxA = WorkSessionQueueHelper.repoAccentIndex(for: "/repos/btcd", paletteCount: 6)
        let idxB = WorkSessionQueueHelper.repoAccentIndex(for: "/repos/btcd", paletteCount: 6)
        XCTAssertEqual(idxA, idxB)
        XCTAssertTrue((0..<6).contains(idxA))

        let refNow = WorkSessionQueueHelper.parseISO8601("2026-12-10T17:21:00Z")!
        XCTAssertEqual(WorkSessionQueueHelper.compactRelativeTime(from: "2026-12-10T17:20:30Z", now: refNow), "now")
        XCTAssertEqual(WorkSessionQueueHelper.compactRelativeTime(from: "2026-12-10T16:52:00Z", now: refNow), "29m")
        XCTAssertEqual(WorkSessionQueueHelper.compactRelativeTime(from: "2026-12-10T16:20:59.123Z", now: refNow), "1h")
        XCTAssertEqual(WorkSessionQueueHelper.compactRelativeTime(from: "2026-12-11T01:21:00+09:00", now: refNow), "1h")
        XCTAssertEqual(WorkSessionQueueHelper.compactRelativeTime(from: "2026-12-07T17:21:00Z", now: refNow), "3d")
        XCTAssertEqual(WorkSessionQueueHelper.compactRelativeTime(from: "invalid", now: refNow), "")

        XCTAssertEqual(WorkSessionQueueHelper.hostLabel(from: "https://nixos.capybara-banana.ts.net:9443"), "nixos")
        XCTAssertEqual(WorkSessionQueueHelper.hostLabel(from: "http://127.0.0.1:9443"), "localhost")
        XCTAssertEqual(WorkSessionQueueHelper.shortBackendLabel(for: "agy"), "Antigravity")
        XCTAssertEqual(WorkSessionQueueHelper.shortBackendLabel(for: "claude"), "Claude")
        XCTAssertEqual(WorkSessionQueueHelper.shortBackendLabel(for: "codex"), "Codex")

        // Recent session sorting must use chronological Date comparison (not raw string order)
        // so fractional seconds and timezone offsets sort accurately.
        let sWhole = WorkSession(
            id: "s_whole", title: "Whole", repoPath: "/r", repoName: "r", status: "completed",
            createdAt: "2026-12-10T17:21:00Z", updatedAt: "2026-12-10T17:21:00Z"
        )
        let sFracNewer = WorkSession(
            id: "s_frac", title: "Fractional newer", repoPath: "/r", repoName: "r", status: "completed",
            createdAt: "2026-12-10T17:21:00.500Z", updatedAt: "2026-12-10T17:21:00.500Z"
        )
        let sOffsetOlder = WorkSession(
            id: "s_offset", title: "Offset older", repoPath: "/r", repoName: "r", status: "completed",
            createdAt: "2026-12-11T02:20:00+09:00", updatedAt: "2026-12-11T02:20:00+09:00"
        )
        let sortedMixed = WorkSessionQueueHelper.sortedRecentSessions(from: [sOffsetOlder, sWhole, sFracNewer])
        XCTAssertEqual(sortedMixed.map(\.id), ["s_frac", "s_whole", "s_offset"])
    }

    func testPushModelsDecodeValidationAndBlockingRules() throws {
        let statusJSON = """
        {
          "reviewId": "rev_e836f62ad13b15ad",
          "repoName": "utreexod-flatutreexo-pruned-fixes",
          "branch": "2026-12-08-fix-flatutreexo-pruned-bugs",
          "baseRef": "origin/main",
          "baseSha": "6b7da567",
          "headSha": "e9ae0226e949fdedcf65896a41049e19918428ec",
          "shortHead": "e9ae0226e9",
          "registered": true,
          "commitCount": 3,
          "approved": 0,
          "rejected": 0,
          "pending": 3,
          "allApproved": false,
          "commits": [
            {"sha": "ad95a4b8", "shortSha": "ad95a4b8", "subject": "fix 1", "decision": "undecided"}
          ],
          "githubUser": "kcalvinalvin",
          "ghAvailable": true,
          "upstreamRepo": "utreexo/utreexod",
          "upstreamBaseBranch": "main",
          "defaultRemote": "calvin",
          "remotes": [
            {
              "name": "calvin",
              "url": "git@github.com:kcalvinalvin/utreexod.git",
              "host": "github.com",
              "githubRepo": "kcalvinalvin/utreexod",
              "allowed": true,
              "isForkMatch": true,
              "isDefault": true,
              "remoteBranch": "2026-12-08-fix-flatutreexo-pruned-bugs",
              "branchExists": false,
              "pushKind": "new_branch",
              "compareUrl": "https://github.com/utreexo/utreexod/compare/main...kcalvinalvin:utreexod:2026-12-08-fix-flatutreexo-pruned-bugs?expand=1"
            }
          ],
          "suggestedPrTitle": "Fix flatutreexo pruned bugs"
        }
        """
        let status = try JSONDecoder().decode(PushStatus.self, from: Data(statusJSON.utf8))
        XCTAssertEqual(status.defaultRemote, "calvin")
        XCTAssertTrue(status.defaultSetUpstream)
        XCTAssertEqual(status.remotes.first?.displayRepoLabel, "kcalvinalvin/utreexod")

        let noUpstreamJSON = """
        {"reviewId":"r","repoName":"r","branch":"main","headSha":"abc","defaultSetUpstream":false}
        """
        let noUp = try JSONDecoder().decode(PushStatus.self, from: Data(noUpstreamJSON.utf8))
        XCTAssertFalse(noUp.defaultSetUpstream)
        XCTAssertEqual(PushWorkflowHelper.pushKindLabel(status.remotes[0]), "New Remote Branch")
        XCTAssertNil(PushWorkflowHelper.blockingReason(
            status: status,
            selectedRemote: status.remotes.first,
            remoteBranch: status.branch,
            allowRejected: false
        ))

        // Flag-injection & invalid branch names rejected client-side.
        XCTAssertNotNil(PushWorkflowHelper.validateRemoteBranchName("--delete"))
        XCTAssertNotNil(PushWorkflowHelper.validateRemoteBranchName("a..b"))
        XCTAssertNotNil(PushWorkflowHelper.validateRemoteBranchName("HEAD"))
        XCTAssertNil(PushWorkflowHelper.validateRemoteBranchName("fix/pruned-bugs"))
        XCTAssertTrue(PushWorkflowHelper.isDefaultBranch("main"))
        XCTAssertFalse(PushWorkflowHelper.isDefaultBranch("2026-12-08-fix-flatutreexo-pruned-bugs"))

        // Active agent edits or rejected commits block pushing unless overridden.
        let busyStatus = PushStatus(
            reviewId: "rev_1", repoName: "r", branch: "feat", baseRef: "origin/main",
            baseSha: "aaa", headSha: "bbb", shortHead: "bbb", activeAgentEdits: 1, remotes: status.remotes
        )
        XCTAssertNotNil(PushWorkflowHelper.blockingReason(
            status: busyStatus, selectedRemote: status.remotes.first, remoteBranch: "feat", allowRejected: true
        ))

        let rejStatus = PushStatus(
            reviewId: "rev_1", repoName: "r", branch: "feat", baseRef: "origin/main",
            baseSha: "aaa", headSha: "bbb", shortHead: "bbb", rejected: 1, remotes: status.remotes
        )
        XCTAssertNotNil(PushWorkflowHelper.blockingReason(
            status: rejStatus, selectedRemote: status.remotes.first, remoteBranch: "feat", allowRejected: false
        ))
        XCTAssertNil(PushWorkflowHelper.blockingReason(
            status: rejStatus, selectedRemote: status.remotes.first, remoteBranch: "feat", allowRejected: true
        ))

        // Summary pushed / needsRepush helpers.
        let pushedSummary = ReviewSummary(
            id: "rev_1", repoName: "r", repoPath: "/tmp/r", branch: "feat", baseRef: "origin/main",
            headSha: "abc123", shortHead: "abc123", commitCount: 1, approved: 1, rejected: 0, pending: 0,
            registered: true, updatedAt: "", lastPushedSha: "abc123", prNumber: 470, prUrl: "https://github.com/utreexo/utreexod/pull/470", prState: "OPEN"
        )
        XCTAssertTrue(pushedSummary.isPushedUpToDate)
        XCTAssertFalse(pushedSummary.needsRepush)

        let staleSummary = ReviewSummary(
            id: "rev_1", repoName: "r", repoPath: "/tmp/r", branch: "feat", baseRef: "origin/main",
            headSha: "def456", shortHead: "def456", commitCount: 1, approved: 0, rejected: 0, pending: 1,
            registered: true, updatedAt: "", lastPushedSha: "abc123"
        )
        XCTAssertFalse(staleSummary.isPushedUpToDate)
        XCTAssertTrue(staleSummary.needsRepush)
    }

    func testPollBackoffPolicyDoublesAndCapsSafely() {
        let base: UInt64 = 1_200_000_000
        let maxDelay: UInt64 = 12_000_000_000

        XCTAssertEqual(PollBackoffPolicy.delayNanoseconds(baseNs: base, consecutiveFailures: 0, maxNs: maxDelay), base)
        XCTAssertEqual(PollBackoffPolicy.delayNanoseconds(baseNs: base, consecutiveFailures: -3, maxNs: maxDelay), base)
        XCTAssertEqual(PollBackoffPolicy.delayNanoseconds(baseNs: base, consecutiveFailures: 1, maxNs: maxDelay), 2_400_000_000)
        XCTAssertEqual(PollBackoffPolicy.delayNanoseconds(baseNs: base, consecutiveFailures: 2, maxNs: maxDelay), 4_800_000_000)
        XCTAssertEqual(PollBackoffPolicy.delayNanoseconds(baseNs: base, consecutiveFailures: 3, maxNs: maxDelay), 9_600_000_000)
        XCTAssertEqual(PollBackoffPolicy.delayNanoseconds(baseNs: base, consecutiveFailures: 4, maxNs: maxDelay), maxDelay)
        XCTAssertEqual(PollBackoffPolicy.delayNanoseconds(baseNs: base, consecutiveFailures: 50, maxNs: maxDelay), maxDelay)
        // Clamps tiny base and handles overflow cleanly.
        XCTAssertEqual(PollBackoffPolicy.delayNanoseconds(baseNs: 0, consecutiveFailures: 0, maxNs: 500_000_000), 100_000_000)
        XCTAssertEqual(PollBackoffPolicy.delayNanoseconds(baseNs: UInt64.max / 2, consecutiveFailures: 5, maxNs: UInt64.max), UInt64.max)
    }

    func testAppForegroundSyncStateCoalescesBackgroundAndStageManagerSwitches() {
        var state = AppForegroundSyncState(isForeground: true)
        XCTAssertTrue(state.isForeground)
        XCTAssertFalse(state.needsForegroundResync)
        XCTAssertEqual(state.foregroundGeneration, 0)

        // Already active with no resign/background -> didBecomeActive is a no-op.
        XCTAssertFalse(state.handleDidBecomeActive())
        XCTAssertEqual(state.foregroundGeneration, 0)

        // Full-screen app switch: resign -> background -> foreground -> active.
        state.handleWillResignActive()
        XCTAssertTrue(state.isForeground)
        XCTAssertTrue(state.needsForegroundResync)

        state.handleDidEnterBackground()
        XCTAssertFalse(state.isForeground)
        XCTAssertTrue(state.needsForegroundResync)

        XCTAssertTrue(state.handleWillEnterForeground())
        XCTAssertTrue(state.isForeground)
        XCTAssertFalse(state.needsForegroundResync)
        XCTAssertEqual(state.foregroundGeneration, 1)

        // Immediately following didBecomeActive coalesces instead of cancelling the fresh sync.
        XCTAssertFalse(state.handleDidBecomeActive())
        XCTAssertEqual(state.foregroundGeneration, 1)

        // Stage Manager / Split View focus switch: resign -> active without entering background.
        state.handleWillResignActive()
        XCTAssertTrue(state.isForeground)
        XCTAssertTrue(state.handleDidBecomeActive())
        XCTAssertEqual(state.foregroundGeneration, 2)
        XCTAssertFalse(state.needsForegroundResync)

        // Initialized while backgrounded resumes cleanly on first foreground/active signal.
        var bgState = AppForegroundSyncState(isForeground: false)
        XCTAssertFalse(bgState.isForeground)
        XCTAssertTrue(bgState.needsForegroundResync)
        XCTAssertTrue(bgState.handleDidBecomeActive())
        XCTAssertTrue(bgState.isForeground)
        XCTAssertEqual(bgState.foregroundGeneration, 1)
    }

    func testQuestionSyncMergeAdoptsFresherAndRejectsStaleSnapshots() {
        let turn1Done = AgentQuestionTurn(
            id: "t1", question: "q1", answer: "a1", backend: "agy",
            status: "succeeded", createdAt: "2026-12-11T07:00:00Z", completedAt: "2026-12-11T07:00:10Z"
        )
        let turn2Running = AgentQuestionTurn(
            id: "t2", question: "be concise", answer: nil, backend: "agy",
            status: "running", stage: "running", progress: ["Asking agy...", "Thinking..."],
            createdAt: "2026-12-11T07:01:00Z"
        )
        let turn2Done = AgentQuestionTurn(
            id: "t2", question: "be concise", answer: "short answer", backend: "agy",
            status: "succeeded", stage: "done", progress: ["Asking agy...", "Done"],
            createdAt: "2026-12-11T07:01:00Z", completedAt: "2026-12-11T07:01:20Z"
        )

        func makeQuestion(
            id: String = "q1",
            targetSha: String = "abc1234",
            turns: [AgentQuestionTurn],
            status: String,
            progress: [String] = [],
            updatedAt: String
        ) -> AgentQuestion {
            AgentQuestion(
                id: id,
                reviewId: "rev1",
                targetSha: targetSha,
                targetShortSha: String(targetSha.prefix(7)),
                question: "q1",
                answer: turns.last(where: { $0.answer != nil })?.answer,
                turns: turns,
                status: status,
                progress: progress,
                createdAt: "2026-12-11T07:00:00Z",
                updatedAt: updatedAt
            )
        }

        let qBeforeFollowUp = makeQuestion(
            turns: [turn1Done],
            status: "succeeded",
            updatedAt: "2026-12-11T07:00:10Z"
        )
        let qRunning = makeQuestion(
            turns: [turn1Done, turn2Running],
            status: "running",
            progress: ["Asking agy...", "Thinking..."],
            updatedAt: "2026-12-11T07:01:00Z"
        )
        let qDoneLater = makeQuestion(
            turns: [turn1Done, turn2Done],
            status: "succeeded",
            progress: ["Asking agy...", "Done"],
            updatedAt: "2026-12-11T07:01:20Z"
        )
        let qDoneSameSecond = makeQuestion(
            turns: [turn1Done, turn2Done],
            status: "succeeded",
            progress: ["Asking agy...", "Done"],
            updatedAt: "2026-12-11T07:01:00Z"
        )
        let qStaleSameSecondBeforeFollowUp = makeQuestion(
            turns: [turn1Done],
            status: "succeeded",
            updatedAt: "2026-12-11T07:01:00Z"
        )
        let qRunningLessProgressSameSecond = makeQuestion(
            turns: [turn1Done, turn2Running],
            status: "running",
            progress: ["Asking agy..."],
            updatedAt: "2026-12-11T07:01:00Z"
        )
        let turn2LessProgress = AgentQuestionTurn(
            id: "t2", question: "be concise", answer: nil, backend: "agy",
            status: "running", stage: "running", progress: ["Asking agy..."],
            createdAt: "2026-12-11T07:01:00Z"
        )
        let qRunningLessTurnProgressSameSecond = makeQuestion(
            turns: [turn1Done, turn2LessProgress],
            status: "running",
            progress: ["Asking agy...", "Thinking..."],
            updatedAt: "2026-12-11T07:01:00Z"
        )
        let qRemappedSha = makeQuestion(
            targetSha: "def5678",
            turns: [turn1Done, turn2Done],
            status: "succeeded",
            progress: ["Asking agy...", "Done"],
            updatedAt: "2026-12-11T07:01:20Z"
        )
        let qOtherID = makeQuestion(
            id: "q2",
            turns: [turn1Done, turn2Done],
            status: "succeeded",
            updatedAt: "2026-12-11T07:05:00Z"
        )

        // Reject identical and mismatched IDs.
        XCTAssertFalse(QuestionSyncMerge.shouldAdopt(current: qRunning, incoming: qRunning))
        XCTAssertFalse(QuestionSyncMerge.shouldAdopt(current: qRunning, incoming: qOtherID))

        // Adopt newer completion (both later second and same second).
        XCTAssertTrue(QuestionSyncMerge.shouldAdopt(current: qRunning, incoming: qDoneLater))
        XCTAssertTrue(QuestionSyncMerge.shouldAdopt(current: qRunning, incoming: qDoneSameSecond))

        // Reject stale snapshots from before a follow-up (older second or same second).
        XCTAssertFalse(QuestionSyncMerge.shouldAdopt(current: qRunning, incoming: qBeforeFollowUp))
        XCTAssertFalse(QuestionSyncMerge.shouldAdopt(current: qRunning, incoming: qStaleSameSecondBeforeFollowUp))

        // Reject same-second regression from completed back to running or backwards progress.
        XCTAssertFalse(QuestionSyncMerge.shouldAdopt(current: qDoneSameSecond, incoming: qRunning))
        XCTAssertFalse(QuestionSyncMerge.shouldAdopt(current: qRunning, incoming: qRunningLessProgressSameSecond))
        XCTAssertFalse(QuestionSyncMerge.shouldAdopt(current: qRunning, incoming: qRunningLessTurnProgressSameSecond))

        // Adopt same-second progress growth and post-edit targetSha remap.
        XCTAssertTrue(QuestionSyncMerge.shouldAdopt(current: qRunningLessProgressSameSecond, incoming: qRunning))
        XCTAssertTrue(QuestionSyncMerge.shouldAdopt(current: qRunningLessTurnProgressSameSecond, incoming: qRunning))
        XCTAssertTrue(QuestionSyncMerge.shouldAdopt(current: qDoneLater, incoming: qRemappedSha))
    }

    func testReviewQueueOrderingEnqueuingReorderingSettlingAndAutoResurface() throws {
        let revSentOld = ReviewSummary(
            id: "rev_sent_old",
            repoName: "btcd-pr-2709",
            repoPath: "/repos/btcd-pr-2709",
            branch: "pr-2709",
            baseRef: "master",
            headSha: "aaaa1111bbbb2222cccc3333dddd4444eeee5555",
            shortHead: "aaaa1111",
            commitCount: 1,
            approved: 0,
            rejected: 0,
            pending: 1,
            registered: true,
            updatedAt: "2026-12-08T07:09:51Z"
        )
        let revSentNew = ReviewSummary(
            id: "rev_sent_new",
            repoName: "btcd-tip-bridge",
            repoPath: "/repos/btcd-tip-bridge",
            branch: "2026-12-09-tip-bridge",
            baseRef: "master",
            headSha: "bbbb1111cccc2222dddd3333eeee4444ffff5555",
            shortHead: "bbbb1111",
            commitCount: 5,
            approved: 2,
            rejected: 0,
            pending: 3,
            registered: true,
            updatedAt: "2026-12-10T07:51:59Z",
            prNumber: 42,
            prUrl: "https://github.com/example/btcd/pull/42"
        )
        let revLocalActive = ReviewSummary(
            id: "rev_local_active",
            repoName: "utreexo-l0",
            repoPath: "/repos/utreexo-l0",
            branch: "2026-12-06-l0-slices",
            baseRef: "main",
            headSha: "cccc1111",
            shortHead: "cccc1111",
            commitCount: 8,
            approved: 0,
            rejected: 0,
            pending: 8,
            registered: false,
            updatedAt: "2026-12-09T18:04:10Z",
            runningEdits: 1
        )
        let revLocalIdle = ReviewSummary(
            id: "rev_local_idle",
            repoName: "bips",
            repoPath: "/repos/bips",
            branch: "master",
            baseRef: "master",
            headSha: "dddd1111",
            shortHead: "dddd1111",
            commitCount: 0,
            approved: 0,
            rejected: 0,
            pending: 0,
            registered: false,
            updatedAt: "2026-11-01T10:00:00Z"
        )
        let revPushed = ReviewSummary(
            id: "rev_pushed",
            repoName: "revue",
            repoPath: "/repos/revue",
            branch: "feat/split",
            baseRef: "main",
            headSha: "eeee1111",
            shortHead: "eeee1111",
            commitCount: 2,
            approved: 2,
            rejected: 0,
            pending: 0,
            registered: false,
            updatedAt: "2026-12-11T09:00:00Z",
            lastPushedSha: "eeee1111"
        )

        let all = [revSentOld, revSentNew, revLocalActive, revLocalIdle, revPushed]
        var state = ReviewQueueState()

        // Default queue auto-populates registered reviews newest-first.
        let initialQueue = ReviewQueueHelper.orderedQueue(from: all, state: state)
        XCTAssertEqual(initialQueue.map(\.id), ["rev_sent_new", "rev_sent_old"])
        XCTAssertEqual(ReviewQueueHelper.activeBranches(from: all, state: state).map(\.id), ["rev_local_active", "rev_pushed"])
        XCTAssertEqual(ReviewQueueHelper.idleLocalRepos(from: all, state: state).map(\.id), ["rev_local_idle"])
        XCTAssertEqual(ReviewQueueHelper.attentionReviews(from: all, state: state).map(\.id), ["rev_local_active"])
        XCTAssertEqual(ReviewQueueHelper.doneReviews(from: all, state: state).map(\.id), ["rev_pushed"])

        // Pin local branch at top of queue and reorder down.
        ReviewQueueHelper.enqueue(
            reviewID: "rev_local_active",
            atTop: true,
            currentQueueIDs: initialQueue.map(\.id),
            state: &state
        )
        let afterPin = ReviewQueueHelper.orderedQueue(from: all, state: state)
        XCTAssertEqual(afterPin.map(\.id), ["rev_local_active", "rev_sent_new", "rev_sent_old"])
        XCTAssertEqual(ReviewQueueHelper.queuePosition(of: "rev_sent_new", in: afterPin), 2)

        XCTAssertTrue(
            ReviewQueueHelper.moveInQueue(
                reviewID: "rev_local_active",
                delta: 1,
                currentQueueIDs: afterPin.map(\.id),
                state: &state
            )
        )
        let afterMove = ReviewQueueHelper.orderedQueue(from: all, state: state)
        XCTAssertEqual(afterMove.map(\.id), ["rev_sent_new", "rev_local_active", "rev_sent_old"])

        // Stepping forward/backward wraps cleanly.
        XCTAssertEqual(ReviewQueueHelper.nextReview(after: "rev_sent_new", in: afterMove)?.id, "rev_local_active")
        XCTAssertEqual(ReviewQueueHelper.nextReview(after: "rev_sent_old", in: afterMove)?.id, "rev_sent_new")
        XCTAssertEqual(ReviewQueueHelper.previousReview(before: "rev_sent_new", in: afterMove)?.id, "rev_sent_old")
        XCTAssertEqual(ReviewQueueHelper.nextReviewAfterSettling(currentID: "rev_sent_old", in: afterMove)?.id, "rev_local_active")

        // Settling moves review to Done and removes it from Queue/All.
        ReviewQueueHelper.settle(review: revSentNew, state: &state)
        XCTAssertTrue(ReviewQueueHelper.isSettled(revSentNew, state: state))
        XCTAssertFalse(ReviewQueueHelper.isInQueue(revSentNew, state: state))
        XCTAssertEqual(ReviewQueueHelper.orderedQueue(from: all, state: state).map(\.id), ["rev_local_active", "rev_sent_old"])
        XCTAssertEqual(ReviewQueueHelper.doneReviews(from: all, state: state).map(\.id), ["rev_sent_new", "rev_pushed"])

        // Auto-resurface when HEAD advances on a settled review.
        let revSentNewUpdatedHead = ReviewSummary(
            id: revSentNew.id,
            repoName: revSentNew.repoName,
            repoPath: revSentNew.repoPath,
            branch: revSentNew.branch,
            baseRef: revSentNew.baseRef,
            headSha: "9999888877776666555544443333222211110000",
            shortHead: "99998888",
            commitCount: 6,
            approved: 2,
            rejected: 0,
            pending: 4,
            registered: true,
            updatedAt: "2026-12-12T01:00:00Z"
        )
        XCTAssertFalse(ReviewQueueHelper.isSettled(revSentNewUpdatedHead, state: state))
        XCTAssertTrue(ReviewQueueHelper.isInQueue(revSentNewUpdatedHead, state: state))

        // Auto-resurface when an agent starts running on a settled review even before HEAD moves.
        let revSentNewAsking = ReviewSummary(
            id: revSentNew.id,
            repoName: revSentNew.repoName,
            repoPath: revSentNew.repoPath,
            branch: revSentNew.branch,
            baseRef: revSentNew.baseRef,
            headSha: revSentNew.headSha,
            shortHead: revSentNew.shortHead,
            commitCount: revSentNew.commitCount,
            approved: revSentNew.approved,
            rejected: revSentNew.rejected,
            pending: revSentNew.pending,
            registered: true,
            updatedAt: revSentNew.updatedAt,
            runningQuestions: 1
        )
        XCTAssertFalse(ReviewQueueHelper.isSettled(revSentNewAsking, state: state))

        // Dequeue a registered review keeps it in All (not settled), out of Queue.
        ReviewQueueHelper.dequeue(reviewID: "rev_sent_old", isRegistered: true, state: &state)
        XCTAssertFalse(ReviewQueueHelper.isInQueue(revSentOld, state: state))
        XCTAssertFalse(ReviewQueueHelper.isSettled(revSentOld, state: state))

        // Reopening a registered review places it at #1 without leaving a stale local pin.
        ReviewQueueHelper.reopen(
            reviewID: revSentNew.id,
            isRegistered: true,
            enqueueAtTop: true,
            currentQueueIDs: ["rev_local_active"],
            state: &state
        )
        XCTAssertFalse(state.pinnedIDs.contains(revSentNew.id))
        XCTAssertEqual(ReviewQueueHelper.orderedQueue(from: all, state: state).first?.id, revSentNew.id)

        // Removing tracking clears all local queue/settled state for an unregistered branch.
        ReviewQueueHelper.removeTracking(reviewID: "rev_local_active", state: &state)
        XCTAssertFalse(state.pinnedIDs.contains("rev_local_active"))
        XCTAssertFalse(state.orderedIDs.contains("rev_local_active"))

        // Search and scope filtering.
        let searchPR = ReviewQueueHelper.filtered(
            all,
            state: ReviewQueueState(),
            filter: .all,
            scope: .sentAndQueued,
            repoPath: nil,
            searchQuery: "pr #42"
        )
        XCTAssertEqual(searchPR.map(\.id), ["rev_sent_new"])

        // Round-trip persistence of ReviewQueueState & decoding of RegisteredReviewEntry.
        let encoded = try JSONEncoder().encode(state)
        let decodedState = try JSONDecoder().decode(ReviewQueueState.self, from: encoded)
        XCTAssertEqual(decodedState, state)

        let regJSON = #"{"id":"rev_abc","repoName":"btcd","repoPath":"/repos/btcd","branch":"feat/x","baseRef":"master","updatedAt":"2026-12-12T00:00:00Z"}"#
        let entry = try JSONDecoder().decode(RegisteredReviewEntry.self, from: Data(regJSON.utf8))
        XCTAssertEqual(entry.id, "rev_abc")
        XCTAssertEqual(entry.branch, "feat/x")
        XCTAssertEqual(ReviewQueueHelper.compactRefLabel("0123456789abcdef0123456789abcdef01234567"), "01234567")
        XCTAssertEqual(ReviewQueueHelper.compactRefLabel("origin/very-long-feature-branch-name"), "origin/very-lon...")
    }

    func testFileBrowserModelsBreadcrumbsFilteringSortingAndMarkdownBlocks() throws {
        // 1. Decode DirectoryListing + GitProjectInfo + FSEntry + FSFileContent JSON from revued
        let listJSON = """
        {
          "roots": [{"name": "bitcoin-projects", "path": "/home/calvin/bitcoin-projects"}],
          "rootPath": "/home/calvin/bitcoin-projects",
          "path": "/home/calvin/bitcoin-projects/btcd3",
          "parentPath": "/home/calvin/bitcoin-projects",
          "relativePath": "btcd3",
          "entries": [
            {
              "name": "fast-index-block-ids",
              "path": "/home/calvin/bitcoin-projects/btcd3/fast-index-block-ids",
              "relativePath": "btcd3/fast-index-block-ids",
              "kind": "dir",
              "modifiedAt": "2026-12-10T10:00:00Z",
              "isGitRepo": true,
              "gitBranch": "2026-10-26-addrindex-fast-builds",
              "gitWorktree": true,
              "reviewId": "rev_1234",
              "registered": true
            },
            {
              "name": "notes",
              "path": "/home/calvin/bitcoin-projects/btcd3/notes",
              "relativePath": "btcd3/notes",
              "kind": "dir",
              "modifiedAt": "2026-12-11T10:00:00Z"
            },
            {
              "name": "shell.nix",
              "path": "/home/calvin/bitcoin-projects/btcd3/shell.nix",
              "relativePath": "btcd3/shell.nix",
              "kind": "file",
              "sizeBytes": 1536,
              "modifiedAt": "2026-12-12T08:00:00Z",
              "language": "nix"
            }
          ],
          "totalEntries": 3
        }
        """
        let listing = try JSONDecoder().decode(DirectoryListing.self, from: Data(listJSON.utf8))
        XCTAssertEqual(listing.roots.count, 1)
        XCTAssertEqual(listing.parentPath, "/home/calvin/bitcoin-projects")
        XCTAssertEqual(listing.entries.count, 3)
        XCTAssertTrue(listing.entries[0].isGitRepo)
        XCTAssertTrue(listing.entries[0].gitWorktree)
        XCTAssertTrue(listing.entries[0].registered)

        // 2. Breadcrumb construction
        let crumbs = FileBrowserHelper.breadcrumbs(
            rootPath: "/home/calvin/bitcoin-projects",
            rootName: "bitcoin-projects",
            currentPath: "/home/calvin/bitcoin-projects/btcd3/fast-index-block-ids/blockchain"
        )
        XCTAssertEqual(crumbs.map(\.title), ["bitcoin-projects", "btcd3", "fast-index-block-ids", "blockchain"])
        XCTAssertEqual(crumbs.last?.path, "/home/calvin/bitcoin-projects/btcd3/fast-index-block-ids/blockchain")
        XCTAssertTrue(crumbs[0].isRoot)
        XCTAssertFalse(crumbs[1].isRoot)

        // 3. Filtering & Sorting
        let gitOnly = FileBrowserHelper.filteredAndSorted(
            entries: listing.entries,
            filter: .gitProjects,
            sort: .name,
            searchQuery: ""
        )
        XCTAssertEqual(gitOnly.map(\.name), ["fast-index-block-ids"])

        let byModified = FileBrowserHelper.filteredAndSorted(
            entries: listing.entries,
            filter: .all,
            sort: .modified,
            searchQuery: ""
        )
        XCTAssertEqual(byModified.map(\.name), ["shell.nix", "notes", "fast-index-block-ids"])

        let byBranchQuery = FileBrowserHelper.filteredAndSorted(
            entries: listing.entries,
            filter: .all,
            sort: .name,
            searchQuery: "addrindex"
        )
        XCTAssertEqual(byBranchQuery.map(\.name), ["fast-index-block-ids"])

        // 4. Byte formatting & symbol mapping
        XCTAssertEqual(FileBrowserHelper.formatByteSize(0), "0 B")
        XCTAssertEqual(FileBrowserHelper.formatByteSize(512), "512 B")
        XCTAssertEqual(FileBrowserHelper.formatByteSize(1536), "1.5 KB")
        XCTAssertEqual(FileBrowserHelper.formatByteSize(2 * 1024 * 1024), "2 MB")
        XCTAssertEqual(FileBrowserHelper.symbolName(for: listing.entries[0]), "arrow.triangle.branch")
        XCTAssertEqual(FileBrowserHelper.symbolName(for: listing.entries[1]), "folder.fill")
        XCTAssertEqual(FileBrowserHelper.symbolName(for: listing.entries[2]), "curlybraces")

        // 5. FSFileContent -> FileContent bridge & in-file line search
        let file = FSFileContent(
            path: "/home/calvin/bitcoin-projects/revue/README.md",
            name: "README.md",
            relativePath: "revue/README.md",
            language: "markdown",
            sizeBytes: 120,
            isMarkdown: true,
            totalLines: 3,
            startLine: 1,
            endLine: 3,
            lines: [
                DiffLine(kind: "context", oldNo: 1, newNo: 1, text: "# Revue", spans: nil),
                DiffLine(kind: "context", oldNo: 2, newNo: 2, text: "Touch-first reader", spans: nil),
                DiffLine(kind: "context", oldNo: 3, newNo: 3, text: "Revue Files tab", spans: nil),
            ],
            rawText: "# Title\n\nIntro paragraph\nsecond line.\n\n- Bullet A\n1. Step one\n\n> Quoted note\n\n```go\nfunc main() {}\n```\n\n---",
            gitProject: GitProjectInfo(repoPath: "/home/calvin/bitcoin-projects/revue", repoName: "revue", branch: "main", headSha: "abcdef1234", shortHead: "abcdef1234")
        )
        let whole = file.asFileContent
        XCTAssertEqual(whole.path, "revue/README.md")
        XCTAssertEqual(whole.sha, "main")
        XCTAssertEqual(whole.lines.count, 3)

        let matches = FileBrowserHelper.matchingLineNumbers(in: file.lines, query: "revue")
        XCTAssertEqual(matches, [1, 3])

        // 6. Markdown block parser
        let blocks = FileBrowserHelper.markdownBlocks(from: file.rawText ?? "")
        XCTAssertEqual(blocks.map(\.kind), [
            .heading(level: 1, text: "Title"),
            .paragraph(text: "Intro paragraph second line."),
            .bulletItem(text: "Bullet A"),
            .numberedItem(prefix: "1.", text: "Step one"),
            .blockquote(text: "Quoted note"),
            .codeFence(language: "go", code: "func main() {}"),
            .thematicBreak,
        ])
    }

    func testLocalSnapshotCachePersistenceServerIsolationExpiryAndDirectoryPruning() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("revue-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let now: Double = 1_765_000_000
        let serverA = "https://nixos.example.ts.net:9443/"
        let serverANorm = "HTTPS://NIXOS.EXAMPLE.TS.NET:9443"
        let serverB = "https://other.example.ts.net:9443"

        let cache1 = LocalSnapshotCache(
            baseDirectory: tmpDir,
            maxCachedDirectories: 3,
            maxCachedRepoRefs: 2,
            maxSnapshotAgeSec: 3600
        )

        // 1. Reviews persistence across cold restarts (new cache instance reading disk) + URL normalization
        let rev1 = ReviewSummary(
            id: "rev_1",
            repoName: "btcd",
            repoPath: "/repos/btcd",
            branch: "feat/cache",
            baseRef: "master",
            headSha: "aaa111222333",
            shortHead: "aaa1112223",
            commitCount: 3,
            approved: 1,
            rejected: 0,
            pending: 2,
            registered: true,
            updatedAt: "2026-12-12T00:00:00Z"
        )
        cache1.saveReviews([rev1], for: serverA, nowEpochSec: now)

        let coldCache = LocalSnapshotCache(
            baseDirectory: tmpDir,
            maxCachedDirectories: 3,
            maxCachedRepoRefs: 2,
            maxSnapshotAgeSec: 3600
        )
        XCTAssertEqual(coldCache.loadReviews(for: serverANorm, nowEpochSec: now + 60), [rev1])
        XCTAssertNil(coldCache.loadReviews(for: serverB, nowEpochSec: now + 60))
        // Expired snapshot returns nil and cleans up
        XCTAssertNil(coldCache.loadReviews(for: serverA, nowEpochSec: now + 3601))
        XCTAssertNil(coldCache.loadReviews(for: serverA, nowEpochSec: now + 10))

        // 2. Repos, Work Sessions, Backends, and Repo Refs persistence
        let repo = RepoInfo(
            id: "repo_1",
            name: "revue",
            displayName: "revue",
            path: "/repos/revue",
            currentBranch: "main",
            defaultBaseRef: "origin/main",
            shortHead: "1234567890",
            registered: true
        )
        cache1.saveRepos([repo], for: serverA, nowEpochSec: now)
        let sessionsResp = WorkSessionsResponse(
            queuePaused: true,
            sessions: [
                WorkSession(
                    id: "sess_1",
                    title: "Cache locally",
                    repoPath: "/repos/revue",
                    repoName: "revue",
                    status: "queued",
                    createdAt: "2026-12-12T00:00:00Z",
                    updatedAt: "2026-12-12T00:01:00Z"
                ),
            ]
        )
        cache1.saveWorkSessions(sessionsResp, for: serverA, nowEpochSec: now)
        let backendsResp = AgentBackendsResponse(
            defaultBackend: "agy",
            backends: [
                AgentBackendInfo(id: "agy", name: "Antigravity", binary: "agy", available: true, isDefault: true),
            ]
        )
        cache1.saveAgentBackends(backendsResp, for: serverA, nowEpochSec: now)

        let refsA = RepoRefsResponse(repo: repo, defaultBaseRef: "origin/main", refs: ["origin/main", "main"])
        let repoB = RepoInfo(id: "repo_2", name: "btcd", displayName: "btcd", path: "/repos/btcd", currentBranch: "master", defaultBaseRef: "origin/master", shortHead: "abcdef0123")
        let repoC = RepoInfo(id: "repo_3", name: "utreexo", displayName: "utreexo", path: "/repos/utreexo", currentBranch: "main", defaultBaseRef: "origin/main", shortHead: "fedcba9876")
        cache1.saveRepoRefs(refsA, for: serverA, repoPath: "/repos/revue", nowEpochSec: now)
        cache1.saveRepoRefs(RepoRefsResponse(repo: repoB, defaultBaseRef: "origin/master", refs: ["origin/master"]), for: serverA, repoPath: "/repos/btcd", nowEpochSec: now + 10)
        cache1.saveRepoRefs(RepoRefsResponse(repo: repoC, defaultBaseRef: "origin/main", refs: ["origin/main"]), for: serverA, repoPath: "/repos/utreexo", nowEpochSec: now + 20)

        let coldCache2 = LocalSnapshotCache(
            baseDirectory: tmpDir,
            maxCachedDirectories: 3,
            maxCachedRepoRefs: 2,
            maxSnapshotAgeSec: 3600
        )
        XCTAssertEqual(coldCache2.loadRepos(for: serverA, nowEpochSec: now + 30), [repo])
        XCTAssertEqual(coldCache2.loadWorkSessions(for: serverA, nowEpochSec: now + 30), sessionsResp)
        XCTAssertEqual(coldCache2.loadAgentBackends(for: serverA, nowEpochSec: now + 30), backendsResp)
        // Oldest repo refs (/repos/revue) evicted by cap=2; newest two retained
        XCTAssertNil(coldCache2.loadRepoRefs(for: serverA, repoPath: "/repos/revue", nowEpochSec: now + 30))
        XCTAssertEqual(coldCache2.loadRepoRefs(for: serverA, repoPath: "/repos/btcd", nowEpochSec: now + 30)?.defaultBaseRef, "origin/master")
        XCTAssertEqual(coldCache2.loadRepoRefs(for: serverA, repoPath: "/repos/utreexo", nowEpochSec: now + 30)?.defaultBaseRef, "origin/main")

        // 3. Directory listings: default-root alias, showHidden isolation, LRU pruning, and removal
        let rootListing = DirectoryListing(
            roots: [BrowseRoot(name: "projects", path: "/projects")],
            rootPath: "/projects",
            path: "/projects",
            entries: [FSEntry(name: "revue", path: "/projects/revue", kind: "dir", isGitRepo: true, gitBranch: "main")],
            totalEntries: 1
        )
        cache1.saveDirectoryListing(rootListing, for: serverA, requestedPath: "", showHidden: false, nowEpochSec: now)
        XCTAssertEqual(coldCache2.loadDirectoryListing(for: serverA, path: "", showHidden: false, nowEpochSec: now + 5), rootListing)
        XCTAssertEqual(coldCache2.loadDirectoryListing(for: serverA, path: "/projects/", showHidden: false, nowEpochSec: now + 5), rootListing)
        XCTAssertNil(coldCache2.loadDirectoryListing(for: serverA, path: "/projects", showHidden: true, nowEpochSec: now + 5))

        // Saving additional directories prunes oldest beyond maxCachedDirectories=3
        let d2 = DirectoryListing(rootPath: "/projects", path: "/projects/a", totalEntries: 0)
        let d3 = DirectoryListing(rootPath: "/projects", path: "/projects/b", totalEntries: 0)
        cache1.saveDirectoryListing(d2, for: serverA, showHidden: false, nowEpochSec: now + 10)
        cache1.saveDirectoryListing(d3, for: serverA, showHidden: false, nowEpochSec: now + 20)
        let coldCache3 = LocalSnapshotCache(baseDirectory: tmpDir, maxCachedDirectories: 3, maxSnapshotAgeSec: 3600)
        XCTAssertEqual(coldCache3.loadDirectoryListing(for: serverA, path: "/projects/a", showHidden: false, nowEpochSec: now + 25), d2)
        XCTAssertEqual(coldCache3.loadDirectoryListing(for: serverA, path: "/projects/b", showHidden: false, nowEpochSec: now + 25), d3)
        // Explicit removal works cleanly
        coldCache3.removeDirectoryListing(for: serverA, path: "/projects/a", showHidden: false)
        XCTAssertNil(coldCache3.loadDirectoryListing(for: serverA, path: "/projects/a", showHidden: false, nowEpochSec: now + 25))

        // 4. Corrupt JSON on disk is silently dropped instead of crashing
        let serverHash = LocalSnapshotCache.stableHashHex(ReviewSessionContinuity.normalizeServerURL(serverB))
        let corruptURL = tmpDir.appendingPathComponent(serverHash, isDirectory: true).appendingPathComponent("reviews.json")
        try FileManager.default.createDirectory(at: corruptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{not-valid-json".utf8).write(to: corruptURL)
        XCTAssertNil(coldCache3.loadReviews(for: serverB, nowEpochSec: now + 25))
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptURL.path))

        // 5. Clear server isolation
        cache1.saveReviews([rev1], for: serverB, nowEpochSec: now)
        cache1.clear(for: serverA)
        XCTAssertNil(cache1.loadRepos(for: serverA, nowEpochSec: now + 30))
        XCTAssertEqual(cache1.loadReviews(for: serverB, nowEpochSec: now + 30), [rev1])
    }

    func testInterHunkSectionSuppressesVisibleUpperHeadingAndPreservesHiddenHeadings() throws {
        // 1. Verify FileContent JSON decoding with string-keyed section map (matching Go map[int]string)
        // including the trailing `endLine + 1` section boundary.
        let rawJSON = """
        {
          "path": "pkg/recovery_test.go",
          "sha": "abc123",
          "language": "go",
          "totalLines": 100,
          "startLine": 55,
          "endLine": 64,
          "lines": [
            {"kind":"context","oldNo":55,"newNo":55,"text":"\\t}"},
            {"kind":"context","oldNo":56,"newNo":56,"text":"}"},
            {"kind":"context","oldNo":57,"newNo":57,"text":""},
            {"kind":"context","oldNo":58,"newNo":58,"text":"// FuncA doc"},
            {"kind":"context","oldNo":59,"newNo":59,"text":"// line 2"},
            {"kind":"context","oldNo":60,"newNo":60,"text":"// line 3"},
            {"kind":"context","oldNo":61,"newNo":61,"text":"// line 4"},
            {"kind":"context","oldNo":62,"newNo":62,"text":"// line 5"},
            {"kind":"context","oldNo":63,"newNo":63,"text":"// line 6"},
            {"kind":"context","oldNo":64,"newNo":64,"text":"func FuncA() {"}
          ],
          "sections": {
            "55": "func Prev() {",
            "65": "func FuncA() {"
          }
        }
        """
        let decoded = try JSONDecoder().decode(FileContent.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.sections, [55: "func Prev() {", 65: "func FuncA() {"])

        // 2. Inter-hunk `.both` expansion reveals `func FuncA() {` on the exact last line of downLines
        // (line 64, no prefetch beyond 64): Hunk 1's header must omit `func FuncA() {` immediately.
        let sectionsMap: [Int: String] = [
            1: "",
            11: "func Big() {",
            46: "func Prev() {",
            65: "func FuncA() {",
        ]
        func sectionAt(_ lineNo: Int) -> String {
            var active = ""
            for key in sectionsMap.keys.sorted() where key <= lineNo {
                active = sectionsMap[key]!
            }
            return active
        }
        let allLines: [DiffLine] = (1...120).map { n in
            if let heading = sectionsMap[n + 1], !heading.isEmpty {
                return DiffLine(kind: "context", oldNo: n, newNo: n, text: heading, spans: nil)
            }
            return DiffLine(kind: "context", oldNo: n, newNo: n, text: "\tstep(\(n))", spans: nil)
        }
        func makeSlice(_ range: ClosedRange<Int>, includeAfterBoundary: Bool = true) -> FileContent {
            let lo = max(1, range.lowerBound)
            let hi = min(120, range.upperBound)
            let endSec = (includeAfterBoundary && hi < 120) ? (hi + 1) : hi
            var secs: [Int: String] = [lo: sectionAt(lo), endSec: sectionAt(endSec)]
            for (k, v) in sectionsMap where k > lo && k < endSec {
                secs[k] = v
            }
            return FileContent(
                path: "pkg/recovery_test.go",
                sha: "abc123",
                language: "go",
                lines: Array(allLines[(lo - 1)...(hi - 1)]),
                totalLines: 120,
                startLine: lo,
                endLine: hi,
                sections: secs
            )
        }

        // Hunk 0: lines 49..54 (inside func Prev(), which starts at line 45)
        // Gap 1: lines 55..87 (33 hidden lines; line 64 is `func FuncA() {`)
        // Hunk 1: lines 88..93 (inside func FuncA())
        let gapFile = DiffFile(
            path: "pkg/recovery_test.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 0,
            deleted: 0,
            hunks: [
                DiffHunk(oldStart: 49, oldCount: 6, newStart: 49, newCount: 6, section: "func Prev() {", lines: Array(allLines[48..<54])),
                DiffHunk(oldStart: 88, oldCount: 6, newStart: 88, newCount: 6, section: "func FuncA() {", lines: Array(allLines[87..<93])),
            ]
        )

        // Before tap: `func FuncA() {` (line 64) is hidden inside 55..87, so Hunk 1 shows it.
        let beforeTap = DiffContextExpander.expandFile(gapFile, fileIndex: 0, contextExpansionEnabled: true)
        XCTAssertEqual(beforeTap.file.hunks[1].section, "func FuncA() {")

        // Tap 1 on Gap 1 with zero prefetch (exact boundary fetch 55..64 + 78..87):
        // line 64 (`func FuncA() {`) is now visible directly above the @@ bar -> Hunk 1 must omit it.
        var cache = CachedFileLines()
        cache.ingest(decoded)
        cache.ingest(makeSlice(78...87))
        let plan1 = try XCTUnwrap(DiffContextExpander.planExpansion(file: gapFile, fileIndex: 0, state: FileContextExpansionState(), gapIndex: 1, prefetchLines: 0))
        let afterTap1 = DiffContextExpander.expandFile(
            gapFile,
            fileIndex: 0,
            expansion: plan1.nextState,
            cachedLines: cache,
            contextExpansionEnabled: true
        )
        XCTAssertEqual(afterTap1.file.hunks.count, 2)
        XCTAssertEqual(afterTap1.file.hunks[0].lines.last?.newNo, 64)
        XCTAssertEqual(afterTap1.file.hunks[1].newStart, 78)
        XCTAssertNil(afterTap1.file.hunks[1].section, "FuncA is now visible right above the inter-hunk bar")

        // Also verify against an older server that omitted the `endLine + 1` section key.
        var legacyCache = CachedFileLines()
        legacyCache.ingest(makeSlice(55...64, includeAfterBoundary: false))
        legacyCache.ingest(makeSlice(78...87, includeAfterBoundary: false))
        let afterTap1Legacy = DiffContextExpander.expandFile(
            gapFile,
            fileIndex: 0,
            expansion: plan1.nextState,
            cachedLines: legacyCache,
            contextExpansionEnabled: true
        )
        XCTAssertNil(afterTap1Legacy.file.hunks[1].section, "Fallback should also omit FuncA when visible on the upper boundary")

        // 3. Two hunks inside `func Big() {` (line 10):
        //    - While `func Big() {` is hidden above Hunk 0 (lines 20..25), Hunk 1 (lines 38..43) KEEPS `func Big() {`.
        //    - Once Gap 0 expands upward to line 1 (bringing line 10 into Hunk 0), Hunk 1 omits `func Big() {`.
        let bigFile = DiffFile(
            path: "pkg/big.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 0,
            deleted: 0,
            hunks: [
                DiffHunk(oldStart: 20, oldCount: 6, newStart: 20, newCount: 6, section: "func Big() {", lines: Array(allLines[19..<25])),
                DiffHunk(oldStart: 38, oldCount: 6, newStart: 38, newCount: 6, section: "func Big() {", lines: Array(allLines[37..<43])),
            ]
        )
        var bigCache = CachedFileLines()
        bigCache.ingest(makeSlice(1...45))
        let bigUnexpanded = DiffContextExpander.expandFile(bigFile, fileIndex: 0, cachedLines: bigCache, contextExpansionEnabled: true)
        XCTAssertEqual(bigUnexpanded.file.hunks[0].section, "func Big() {")
        XCTAssertEqual(bigUnexpanded.file.hunks[1].section, "func Big() {", "Big is still hidden above Hunk 0")

        let bigLeadExpanded = DiffContextExpander.expandFile(
            bigFile,
            fileIndex: 0,
            expansion: FileContextExpansionState(leadingUpRevealed: 19),
            cachedLines: bigCache,
            contextExpansionEnabled: true
        )
        XCTAssertNil(bigLeadExpanded.file.hunks[0].section)
        XCTAssertNil(bigLeadExpanded.file.hunks[1].section, "Big is now visible in Hunk 0 directly above Hunk 1")

        // 4. Unexpanded inter-hunk gap where Hunk 0 already ends with `func FuncA() {` (line 64):
        //    Hunk 1 (lines 70..75) must omit the redundant `func FuncA() {` even before any network fetch.
        let unexpandedVisibleFile = DiffFile(
            path: "pkg/recovery_test.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 0,
            deleted: 0,
            hunks: [
                DiffHunk(oldStart: 60, oldCount: 5, newStart: 60, newCount: 5, section: "func Prev() {", lines: Array(allLines[59..<64])),
                DiffHunk(oldStart: 70, oldCount: 6, newStart: 70, newCount: 6, section: "func FuncA() {", lines: Array(allLines[69..<75])),
            ]
        )
        let unexpandedVisible = DiffContextExpander.expandFile(unexpandedVisibleFile, fileIndex: 0, contextExpansionEnabled: true)
        XCTAssertEqual(unexpandedVisible.file.hunks[0].section, "func Prev() {")
        XCTAssertNil(unexpandedVisible.file.hunks[1].section)

        // 5. Three-hunk chain inside `func FuncA() {`:
        //    - Hunk 0 contains `func FuncA() {` (lines 60..65)
        //    - Hunk 1 (lines 75..80) omits `func FuncA() {` because Hunk 0 contains it
        //    - Hunk 2 (lines 95..100) KEEPS `func FuncA() {` while Gap 1 is still unmerged (Hunk 1 does not contain line 64)
        //    - Once Gap 1 bridges (merging Hunk 0 + Hunk 1), Hunk 2 omits `func FuncA() {` too.
        let threeHunkFile = DiffFile(
            path: "pkg/recovery_test.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 0,
            deleted: 0,
            hunks: [
                DiffHunk(oldStart: 60, oldCount: 6, newStart: 60, newCount: 6, section: "func Prev() {", lines: Array(allLines[59..<65])),
                DiffHunk(oldStart: 75, oldCount: 6, newStart: 75, newCount: 6, section: "func FuncA() {", lines: Array(allLines[74..<80])),
                DiffHunk(oldStart: 95, oldCount: 6, newStart: 95, newCount: 6, section: "func FuncA() {", lines: Array(allLines[94..<100])),
            ]
        )
        var threeCache = CachedFileLines()
        threeCache.ingest(makeSlice(60...105))
        let threeBeforeMerge = DiffContextExpander.expandFile(threeHunkFile, fileIndex: 0, cachedLines: threeCache, contextExpansionEnabled: true)
        XCTAssertEqual(threeBeforeMerge.file.hunks.count, 3)
        XCTAssertNil(threeBeforeMerge.file.hunks[1].section)
        XCTAssertEqual(threeBeforeMerge.file.hunks[2].section, "func FuncA() {", "Hunk 1 did not contain FuncA; Hunk 2 keeps it")

        let threeAfterMerge = DiffContextExpander.expandFile(
            threeHunkFile,
            fileIndex: 0,
            expansion: FileContextExpansionState(interHunkRevealed: [1: InterHunkReveal(down: 9, up: 0)]),
            cachedLines: threeCache,
            contextExpansionEnabled: true
        )
        XCTAssertEqual(threeAfterMerge.file.hunks.count, 2)
        XCTAssertNil(threeAfterMerge.file.hunks[1].section, "Merged upper hunk now contains FuncA directly above Hunk 2")

        // 6. Renamed function in Hunk 0 (`OldName` -> `FuncA`): unexpanded Hunk 1 still has old-file
        //    section `"func OldName() {"`, while Gap 2 expands with new-file sections `"func FuncA() {"`.
        //    Hunk 2 must KEEP `"func FuncA() {"` because `FuncA` is back in Hunk 0 (not in Hunk 1).
        let renamedFile = DiffFile(
            path: "pkg/recovery_test.go",
            oldPath: nil,
            change: "modified",
            language: "go",
            notes: nil,
            added: 1,
            deleted: 1,
            hunks: [
                DiffHunk(oldStart: 63, oldCount: 3, newStart: 63, newCount: 3, section: "func Prev() {", lines: [
                    allLines[62],
                    DiffLine(kind: "del", oldNo: 64, newNo: nil, text: "func OldName() {", spans: nil),
                    DiffLine(kind: "add", oldNo: nil, newNo: 64, text: "func FuncA() {", spans: nil),
                    allLines[64],
                ]),
                DiffHunk(oldStart: 75, oldCount: 6, newStart: 75, newCount: 6, section: "func OldName() {", lines: Array(allLines[74..<80])),
                DiffHunk(oldStart: 110, oldCount: 6, newStart: 110, newCount: 6, section: "func OldName() {", lines: Array(allLines[109..<115])),
            ]
        )
        var renamedCache = CachedFileLines()
        renamedCache.ingest(makeSlice(81...90))
        renamedCache.ingest(makeSlice(100...109))
        let renamedExpanded = DiffContextExpander.expandFile(
            renamedFile,
            fileIndex: 0,
            expansion: FileContextExpansionState(interHunkRevealed: [2: InterHunkReveal(down: 10, up: 10)]),
            cachedLines: renamedCache,
            contextExpansionEnabled: true
        )
        XCTAssertEqual(renamedExpanded.file.hunks.count, 3)
        XCTAssertEqual(
            renamedExpanded.file.hunks[2].section,
            "func FuncA() {",
            "Old-file section on unexpanded Hunk 1 must not trigger a false transition for Hunk 2"
        )
    }

    func testSidebarSwipePhysicsDirectionThresholdsAndCommitDecisions() {
        // Horizontal leftward swipes (including natural ~25° thumb arcs) lock in as close pans
        XCTAssertTrue(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: -24, translationY: 3, velocityX: -400, velocityY: 40
        ))
        XCTAssertTrue(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: -40, translationY: 16, velocityX: -220, velocityY: 100
        ))

        // Vertical scrolls, 45° diagonals, rightward drags, and stationary touches must NOT lock close pan
        XCTAssertFalse(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: -10, translationY: 90, velocityX: -40, velocityY: 500
        ))
        XCTAssertFalse(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: -50, translationY: 50, velocityX: -200, velocityY: 200
        ))
        XCTAssertFalse(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: 40, translationY: 2, velocityX: 300, velocityY: 10
        ))
        XCTAssertFalse(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: 0, translationY: 0, velocityX: 0, velocityY: 0
        ))

        // Slow drags with near-zero velocity fall back to translation vector
        XCTAssertTrue(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: -14, translationY: 2, velocityX: -5, velocityY: 1
        ))
        XCTAssertFalse(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: -6, translationY: 14, velocityX: -2, velocityY: 6
        ))

        // Steady horizontal leftward drag must not be rejected by 1-frame vertical velocity jitter
        XCTAssertTrue(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: -12, translationY: 2, velocityX: -18, velocityY: 30
        ))
        // Zero-translation synthetic fast flick still falls back to velocity
        XCTAssertTrue(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: 0, translationY: 0, velocityX: -360, velocityY: 20
        ))
        // Natural ~40° thumb arc locks close pan while exact 45° diagonal stays rejected
        XCTAssertTrue(SidebarSwipePhysics.shouldBeginClosePan(
            translationX: -24, translationY: 20, velocityX: -240, velocityY: 200
        ))

        // Left-edge open pan allows rightward swipes and near-zero initial deltas, rejects vertical/leftward
        XCTAssertTrue(SidebarSwipePhysics.shouldBeginEdgeOpenPan(
            translationX: 18, translationY: 4, velocityX: 320, velocityY: 30
        ))
        XCTAssertTrue(SidebarSwipePhysics.shouldBeginEdgeOpenPan(
            translationX: 0, translationY: 0, velocityX: 0, velocityY: 0
        ))
        XCTAssertFalse(SidebarSwipePhysics.shouldBeginEdgeOpenPan(
            translationX: 5, translationY: 40, velocityX: 30, velocityY: 300
        ))
        XCTAssertFalse(SidebarSwipePhysics.shouldBeginEdgeOpenPan(
            translationX: -20, translationY: 0, velocityX: -200, velocityY: 0
        ))

        // Clamping and dismiss progress
        XCTAssertEqual(SidebarSwipePhysics.clampedCloseOffset(translationX: 40, sidebarWidth: 272), 0)
        XCTAssertEqual(SidebarSwipePhysics.clampedCloseOffset(translationX: -100, sidebarWidth: 272), -100)
        XCTAssertEqual(SidebarSwipePhysics.clampedCloseOffset(translationX: -400, sidebarWidth: 272), -272)
        XCTAssertEqual(SidebarSwipePhysics.dismissProgress(dragOffset: 0, sidebarWidth: 272), 0, accuracy: 0.0001)
        XCTAssertEqual(SidebarSwipePhysics.dismissProgress(dragOffset: -136, sidebarWidth: 272), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SidebarSwipePhysics.dismissProgress(dragOffset: -300, sidebarWidth: 272), 1.0, accuracy: 0.0001)
        XCTAssertEqual(SidebarSwipePhysics.dismissProgress(dragOffset: -50, sidebarWidth: 0), 0, accuracy: 0.0001)

        // Close distance threshold clamps safely for narrow and wide sidebars
        XCTAssertEqual(SidebarSwipePhysics.closeDistanceThreshold(forSidebarWidth: 160), 56, accuracy: 0.0001)
        XCTAssertEqual(SidebarSwipePhysics.closeDistanceThreshold(forSidebarWidth: 272), 76.16, accuracy: 0.01)
        XCTAssertEqual(SidebarSwipePhysics.closeDistanceThreshold(forSidebarWidth: 332), 92.96, accuracy: 0.01)
        XCTAssertEqual(SidebarSwipePhysics.closeDistanceThreshold(forSidebarWidth: 420), 96, accuracy: 0.0001)

        // Commit vs snap-back decisions (iPad mini portrait width = 272pt, threshold ~76.16pt)
        XCTAssertTrue(SidebarSwipePhysics.shouldCommitClose(
            translationX: -28, velocityX: -450, sidebarWidth: 272
        ), "Brisk leftward flick should close sidebar")
        XCTAssertTrue(SidebarSwipePhysics.shouldCommitClose(
            translationX: -50, velocityX: -220, sidebarWidth: 272
        ), "Medium swipe whose projected resting offset crosses threshold should close")
        XCTAssertTrue(SidebarSwipePhysics.shouldCommitClose(
            translationX: -84, velocityX: 0, sidebarWidth: 272
        ), "Slow deliberate drag past distance threshold should close")
        XCTAssertFalse(SidebarSwipePhysics.shouldCommitClose(
            translationX: -25, velocityX: -40, sidebarWidth: 272
        ), "Small nudge should snap back open")
        XCTAssertFalse(SidebarSwipePhysics.shouldCommitClose(
            translationX: -12, velocityX: -500, sidebarWidth: 272
        ), "Micro-jitter below minimum flick travel should not close")
        XCTAssertFalse(SidebarSwipePhysics.shouldCommitClose(
            translationX: -110, velocityX: 300, sidebarWidth: 272
        ), "Explicit rightward reversal flick should cancel close and snap open")
    }

    func testAntigravityModelAndEffortDecodingSelectionClampingAndAttribution() throws {
        // 1. Decode new AgentBackendsResponse with models & defaultEffort, plus legacy payload without them.
        let newBackendsJSON = """
        {
          "defaultBackend": "agy",
          "backends": [
            {
              "id": "agy",
              "name": "Antigravity (agy)",
              "binary": "/usr/bin/agy",
              "available": true,
              "isDefault": true,
              "defaultModel": "gemini-pro-orchestrator-neon",
              "models": [
                {"id": "gemini-4-neon", "name": "Gemini 4 Neon", "efforts": ["low", "medium", "high", "xhigh"], "defaultEffort": "high"},
                {"id": "gemini-4-carbon", "name": "Gemini 4 Carbon", "efforts": ["low", "medium", "high"], "defaultEffort": "medium"},
                {"id": "gemini-4-hydrogen", "name": "Gemini 4 Hydrogen", "efforts": ["low", "medium", "high", "xhigh"], "defaultEffort": "high"},
                {"id": "gemini-pro-orchestrator-neon", "name": "Orchestrator (Neon)"},
                {"id": "claude-opus-5-5", "name": "Claude Opus 5.5", "efforts": ["low", "medium", "high"], "defaultEffort": "high"}
              ]
            },
            {
              "id": "claude",
              "name": "Claude Code",
              "binary": "/usr/bin/claude",
              "available": true,
              "isDefault": false
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(AgentBackendsResponse.self, from: Data(newBackendsJSON.utf8))
        let backends = decoded.backends
        XCTAssertEqual(backends.count, 2)
        XCTAssertEqual(backends[0].models.count, 5)
        XCTAssertEqual(backends[0].defaultModel, "gemini-pro-orchestrator-neon")
        XCTAssertTrue(backends[0].models[0].supportsEffort)
        XCTAssertFalse(backends[0].models[3].supportsEffort)

        let legacyBackendsJSON = """
        {
          "defaultBackend": "agy",
          "backends": [
            {"id": "agy", "name": "Antigravity (agy)", "binary": "agy", "available": true, "isDefault": true}
          ]
        }
        """
        let legacyDecoded = try JSONDecoder().decode(AgentBackendsResponse.self, from: Data(legacyBackendsJSON.utf8))
        XCTAssertEqual(legacyDecoded.backends.first?.models, [])
        XCTAssertNil(legacyDecoded.backends.first?.defaultEffort)

        // 2. Decode WorkSession & WorkSessionTurn with effort (and legacy JSON without effort).
        let sessionJSON = """
        {
          "id": "sess_effort",
          "title": "Add model picker",
          "repoPath": "/repos/revue",
          "repoName": "revue",
          "backend": "agy",
          "model": "gemini-4-neon",
          "effort": "xhigh",
          "status": "completed",
          "turns": [
            {
              "id": "sturn_1",
              "prompt": "Implement picker",
              "backend": "agy",
              "model": "gemini-4-neon",
              "effort": "xhigh",
              "status": "succeeded",
              "createdAt": "2026-12-13T07:00:00Z"
            }
          ],
          "createdAt": "2026-12-13T07:00:00Z",
          "updatedAt": "2026-12-13T07:01:00Z"
        }
        """
        let sess = try JSONDecoder().decode(WorkSession.self, from: Data(sessionJSON.utf8))
        XCTAssertEqual(sess.model, "gemini-4-neon")
        XCTAssertEqual(sess.effort, "xhigh")
        XCTAssertEqual(sess.turns.first?.effort, "xhigh")

        // 3. Server default display & selection checkmarks (Orchestrator (Neon) has no efforts).
        XCTAssertEqual(WorkSessionQueueHelper.displayModelLabel(backend: "agy", model: "", in: backends), "Orchestrator (Neon)")
        XCTAssertTrue(WorkSessionQueueHelper.isModelSelected(backends[0].models[3], selectedBackend: "agy", selectedModel: "", in: backends))
        XCTAssertFalse(WorkSessionQueueHelper.isModelSelected(backends[0].models[0], selectedBackend: "agy", selectedModel: "", in: backends))
        XCTAssertEqual(WorkSessionQueueHelper.availableEfforts(backend: "agy", model: "", in: backends), [])
        XCTAssertNil(WorkSessionQueueHelper.effectiveEffort(backend: "agy", model: "", effort: "", in: backends))

        // 4. Switching models reconciles effort cleanly:
        //    - From Orchestrator -> Neon picks Neon's defaultEffort ("high")
        let pickedNeon = WorkSessionQueueHelper.selectModel(backend: "agy", modelId: "gemini-4-neon", currentEffort: "", in: backends)
        XCTAssertEqual(pickedNeon.model, "gemini-4-neon")
        XCTAssertEqual(pickedNeon.effort, "high")

        //    - Setting effort to xhigh on Neon -> switching to Hydrogen preserves xhigh
        let pickedHydro = WorkSessionQueueHelper.selectModel(backend: "agy", modelId: "gemini-4-hydrogen", currentEffort: "xhigh", in: backends)
        XCTAssertEqual(pickedHydro.model, "gemini-4-hydrogen")
        XCTAssertEqual(pickedHydro.effort, "xhigh")

        //    - Switching from xhigh to Carbon (no xhigh) clamps down to high
        let pickedCarbon = WorkSessionQueueHelper.selectModel(backend: "agy", modelId: "gemini-4-carbon", currentEffort: "xhigh", in: backends)
        XCTAssertEqual(pickedCarbon.model, "gemini-4-carbon")
        XCTAssertEqual(pickedCarbon.effort, "high")

        //    - Switching to Orchestrator clears effort completely
        let pickedOrch = WorkSessionQueueHelper.selectModel(backend: "agy", modelId: "gemini-pro-orchestrator-neon", currentEffort: "xhigh", in: backends)
        XCTAssertEqual(pickedOrch.model, "gemini-pro-orchestrator-neon")
        XCTAssertEqual(pickedOrch.effort, "")

        // 5. Selecting effort on a server-default effort-capable model materializes the explicit model ID.
        let neonDefaultBackends = [
            AgentBackendInfo(
                id: "agy",
                name: "Antigravity (agy)",
                binary: "agy",
                available: true,
                isDefault: true,
                defaultModel: "gemini-4-neon",
                defaultEffort: "high",
                models: backends[0].models
            ),
        ]
        let effSel = WorkSessionQueueHelper.selectEffort(backend: "agy", currentModel: "", newEffort: "xhigh", in: neonDefaultBackends)
        XCTAssertEqual(effSel.model, "gemini-4-neon")
        XCTAssertEqual(effSel.effort, "xhigh")

        // 6. Cold-start normalization preserves persisted model/effort when catalog is not yet loaded.
        let coldNorm = WorkSessionQueueHelper.normalizedSelection(backend: "agy", model: "gemini-4-neon", effort: "xhigh", in: [])
        XCTAssertEqual(coldNorm.model, "gemini-4-neon")
        XCTAssertEqual(coldNorm.effort, "xhigh")

        //    Once catalog loads, legacy suffixed model splits cleanly, and non-agy clears effort.
        let legacyNorm = WorkSessionQueueHelper.normalizedSelection(backend: "agy", model: "gemini-4-neon-xhigh", effort: "", in: backends)
        XCTAssertEqual(legacyNorm.model, "gemini-4-neon")
        XCTAssertEqual(legacyNorm.effort, "xhigh")

        let claudeNorm = WorkSessionQueueHelper.normalizedSelection(backend: "claude", model: "", effort: "xhigh", in: backends)
        XCTAssertEqual(claudeNorm.model, "")
        XCTAssertEqual(claudeNorm.effort, "")

        // 7. Request payload and historical turn attribution vs composer display label.
        let reqPair = WorkSessionQueueHelper.requestModelAndEffort(backend: "agy", model: "gemini-4-neon", effort: "xhigh", in: backends)
        XCTAssertEqual(reqPair.model, "gemini-4-neon")
        XCTAssertEqual(reqPair.effort, "xhigh")
        let defaultReq = WorkSessionQueueHelper.requestModelAndEffort(backend: "agy", model: "", effort: "", in: backends)
        XCTAssertNil(defaultReq.model)
        XCTAssertNil(defaultReq.effort)

        XCTAssertEqual(
            WorkSessionQueueHelper.displayTurnAttribution(backend: "agy", model: "gemini-4-neon", effort: "xhigh", in: backends),
            "Gemini 4 Neon · XHigh"
        )
        XCTAssertEqual(
            WorkSessionQueueHelper.displayTurnAttribution(backend: "agy", model: "gemini-pro-orchestrator-neon", effort: nil, in: backends),
            "Orchestrator (Neon)"
        )
        // Historical turn with no recorded model/effort stays "Antigravity" (never inherits current server default).
        XCTAssertEqual(
            WorkSessionQueueHelper.displayTurnAttribution(backend: "agy", model: nil, effort: nil, in: backends),
            "Antigravity"
        )
        XCTAssertEqual(
            WorkSessionQueueHelper.displayTurnAttribution(backend: "agy", model: "gemini-4-carbon-low", effort: nil, in: backends),
            "Gemini 4 Carbon · Low"
        )
        XCTAssertEqual(WorkSessionQueueHelper.shortEffortLabel(for: "xhigh"), "XHigh")

        // 8. LocalSnapshotCache round-trips AgentBackendsResponse including models & defaultEffort.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("revue-models-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let cache = LocalSnapshotCache(baseDirectory: tmpDir)
        cache.saveAgentBackends(decoded, for: "https://revue.local:9443")
        let reloaded = LocalSnapshotCache(baseDirectory: tmpDir).loadAgentBackends(for: "https://revue.local:9443")
        XCTAssertEqual(reloaded, decoded)
    }

    func testQwenLocalReadOnlyBackendAndThinkingEffortControls() throws {
        let json = """
        {
          "defaultBackend": "agy",
          "backends": [
            {
              "id": "agy",
              "name": "Antigravity (agy)",
              "binary": "/usr/bin/agy",
              "available": true,
              "isDefault": true,
              "defaultModel": "gemini-4-neon",
              "defaultEffort": "high",
              "models": [
                {"id": "gemini-4-neon", "name": "Gemini 4 Neon", "efforts": ["low", "medium", "high", "xhigh"], "defaultEffort": "high"}
              ]
            },
            {
              "id": "qwen",
              "name": "Qwen Local",
              "binary": "http://127.0.0.1:8000",
              "available": true,
              "isDefault": false,
              "readOnly": true,
              "defaultModel": "qwen4-35b-a3b-uncensored",
              "defaultEffort": "off",
              "models": [
                {"id": "qwen4-35b-a3b-uncensored", "name": "Qwen4 35B-A3B", "efforts": ["off", "low", "high", "xhigh"], "defaultEffort": "off"}
              ]
            },
            {
              "id": "claude",
              "name": "Claude Code",
              "binary": "/usr/bin/claude",
              "available": true,
              "isDefault": false
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(AgentBackendsResponse.self, from: Data(json.utf8))
        let backends = decoded.backends
        XCTAssertEqual(backends.count, 3)

        let qwen = try XCTUnwrap(WorkSessionQueueHelper.backendInfo(for: "qwen", in: backends))
        XCTAssertTrue(qwen.readOnly)
        XCTAssertTrue(qwen.available)
        XCTAssertEqual(qwen.defaultEffort, "off")
        XCTAssertEqual(qwen.models.first?.efforts, ["off", "low", "high", "xhigh"])

        // Write-capable filtering excludes read-only Qwen and resolves default write backend to agy.
        let writable = WorkSessionQueueHelper.writeCapableBackends(from: backends)
        XCTAssertEqual(writable.map(\.id), ["agy", "claude"])
        XCTAssertEqual(WorkSessionQueueHelper.defaultWriteBackend(from: backends), "agy")

        // Thinking effort selection and request payloads for Qwen (including explicit "off").
        XCTAssertEqual(
            WorkSessionQueueHelper.effectiveEffort(backend: "qwen", model: "", effort: "", in: backends),
            "off"
        )
        let selOff = WorkSessionQueueHelper.selectEffort(backend: "qwen", currentModel: "", newEffort: "off", in: backends)
        XCTAssertEqual(selOff.model, "qwen4-35b-a3b-uncensored")
        XCTAssertEqual(selOff.effort, "off")
        let reqOff = WorkSessionQueueHelper.requestModelAndEffort(backend: "qwen", model: selOff.model, effort: selOff.effort, in: backends)
        XCTAssertEqual(reqOff.model, "qwen4-35b-a3b-uncensored")
        XCTAssertEqual(reqOff.effort, "off")

        let selHigh = WorkSessionQueueHelper.selectEffort(backend: "qwen", currentModel: selOff.model, newEffort: "high", in: backends)
        XCTAssertEqual(selHigh.effort, "high")
        XCTAssertEqual(
            WorkSessionQueueHelper.displayTurnAttribution(backend: "qwen", model: selHigh.model, effort: selHigh.effort, in: backends),
            "Qwen4 35B-A3B · High"
        )
        XCTAssertEqual(
            WorkSessionQueueHelper.displayTurnAttribution(backend: "qwen", model: selOff.model, effort: "off", in: backends),
            "Qwen4 35B-A3B · Off"
        )
        XCTAssertEqual(WorkSessionQueueHelper.shortEffortLabel(for: "off"), "Off")
        XCTAssertEqual(WorkSessionQueueHelper.shortBackendLabel(for: "qwen"), "Qwen")

        // AgentQuestion + AgentQuestionTurn decode effort cleanly.
        let qJSON = """
        {
          "id": "q_1",
          "reviewId": "rev_1",
          "backend": "qwen",
          "model": "qwen4-35b-a3b-uncensored",
          "effort": "low",
          "targetSha": "abcdef1234567890",
          "targetShortSha": "abcdef1234",
          "side": "commit",
          "question": "Explain this diff",
          "status": "succeeded",
          "turns": [
            {
              "id": "t_1",
              "question": "Explain this diff",
              "answer": "It updates config.",
              "backend": "qwen",
              "model": "qwen4-35b-a3b-uncensored",
              "effort": "low",
              "status": "succeeded",
              "createdAt": "2026-12-17T03:00:00Z"
            }
          ],
          "createdAt": "2026-12-17T03:00:00Z",
          "updatedAt": "2026-12-17T03:00:01Z"
        }
        """
        let q = try JSONDecoder().decode(AgentQuestion.self, from: Data(qJSON.utf8))
        XCTAssertEqual(q.backend, "qwen")
        XCTAssertEqual(q.effort, "low")
        XCTAssertEqual(q.turns.first?.effort, "low")
    }

    func testReviewDetailSyncDetectsExternalChangesWithoutFeedbackLoops() {
        func makeCommit(_ sha: String, key: String, subject: String, decision: String = "undecided") -> CommitWithState {
            CommitWithState(
                sha: sha, shortSha: String(sha.prefix(8)), subject: subject, body: "",
                author: "Calvin", authoredAt: "2026-12-17T03:00:00Z",
                files: [], commitKey: key, decision: decision
            )
        }

        let basePush = PushInfo(
            remote: "origin",
            remoteUrl: "git@github.com:utreexo/utreexo.git",
            host: "github.com",
            branch: "utreexo-proof-hardening",
            headSha: "head_v1",
            rewrites: false,
            allowed: true,
            ready: false,
            lastPushedSha: "pushed_v1",
            prNumber: 42,
            prState: "OPEN"
        )
        let detail = ReviewDetail(
            id: "rev_6b78c0bad5b5dcb0",
            schemaVersion: 2,
            repoName: "utreexo",
            repoPath: "/repo/utreexo",
            branch: "utreexo-proof-hardening",
            baseSha: "base_1",
            headSha: "head_v1",
            commits: [
                makeCommit("c1", key: "k1", subject: "prove: prevent loops"),
                makeCommit("c2", key: "k2", subject: "prove: validate targets"),
                makeCommit("c3", key: "k3", subject: "forest: reject duplicate delete"),
            ],
            push: basePush,
            compareRef: "origin/master",
            compareSha: "cmp_1"
        )
        func makeSummary(
            id: String = "rev_6b78c0bad5b5dcb0",
            headSha: String = "head_v1",
            commitCount: Int = 3,
            approved: Int = 0,
            rejected: Int = 0,
            compareRef: String? = "origin/master",
            compareSha: String? = "cmp_1",
            lastPushedSha: String? = "pushed_v1",
            prNumber: Int? = 42,
            prState: String? = "OPEN"
        ) -> ReviewSummary {
            ReviewSummary(
                id: id,
                repoName: "utreexo",
                repoPath: "/repo/utreexo",
                branch: "utreexo-proof-hardening",
                baseRef: "master",
                headSha: headSha,
                shortHead: String(headSha.prefix(8)),
                commitCount: commitCount,
                approved: approved,
                rejected: rejected,
                pending: max(0, commitCount - approved - rejected),
                registered: true,
                updatedAt: "2026-12-17T03:00:00Z",
                compareRef: compareRef,
                compareSha: compareSha,
                lastPushedSha: lastPushedSha,
                prNumber: prNumber,
                prState: prState
            )
        }

        // Matching summary does not trigger a reload.
        XCTAssertFalse(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary()))
        // Different review ID never triggers a reload.
        XCTAssertFalse(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(id: "rev_other", headSha: "head_v2")))
        // External git amend / rebase changes headSha -> triggers reload.
        XCTAssertTrue(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(headSha: "head_v2")))
        // Moving baseRef changes commitCount (> 0) even if headSha stayed the same -> triggers reload.
        XCTAssertTrue(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(commitCount: 4)))
        // Idle local repo fallback (summary.commitCount == 0 while LoadReview displays 5 commits) must NOT loop.
        XCTAssertFalse(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(commitCount: 0)))
        // Local in-reader decisions update ReviewState without mutating ReviewDetail -> must NOT trigger reload.
        XCTAssertFalse(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(approved: 2, rejected: 1)))
        // Compare target change -> triggers reload; whitespace/empty normalizes to nil.
        XCTAssertTrue(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(compareRef: "v1.0")))
        XCTAssertTrue(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(compareSha: "cmp_2")))
        let detailNoCompare = ReviewDetail(
            id: detail.id, schemaVersion: 2, repoName: detail.repoName, repoPath: detail.repoPath,
            branch: detail.branch, baseSha: detail.baseSha, headSha: detail.headSha,
            commits: detail.commits, push: nil, compareRef: nil, compareSha: nil
        )
        XCTAssertFalse(ReviewDetailSync.needsReload(
            detail: detailNoCompare,
            summary: makeSummary(compareRef: "  ", compareSha: "", lastPushedSha: "pushed_v1", prNumber: 42, prState: "OPEN")
        ))
        // Push / PR metadata changes trigger reload when detail has push info.
        XCTAssertTrue(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(lastPushedSha: "head_v1")))
        XCTAssertTrue(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(prNumber: 43)))
        XCTAssertTrue(ReviewDetailSync.needsReload(detail: detail, summary: makeSummary(prState: "MERGED")))

        // External amend + reorder: SHA & commitKey both changed, unique subject restores exact commit.
        let amendedAndReordered = [
            makeCommit("new_c0", key: "k0", subject: "prove: prep"),
            makeCommit("new_c1", key: "k1", subject: "prove: prevent loops"),
            makeCommit("new_c2", key: "k2_amended", subject: "prove: validate targets"),
            makeCommit("new_c3", key: "k3", subject: "forest: reject duplicate delete"),
        ]
        XCTAssertEqual(
            ReviewSessionContinuity.resolveRestoredCommitIndex(
                commits: amendedAndReordered,
                previous: detail.commits[1],
                recentEditJobs: []
            ),
            2
        )

        // Ambiguous duplicate subjects return nil rather than guessing the wrong commit.
        let duplicateSubjects = [
            makeCommit("x1", key: "kx1", subject: "wip"),
            makeCommit("x2", key: "kx2", subject: "wip"),
        ]
        XCTAssertNil(
            ReviewSessionContinuity.resolveRestoredCommitIndex(
                commits: duplicateSubjects,
                previous: makeCommit("old_wip", key: "k_old", subject: "wip"),
                recentEditJobs: []
            )
        )

        // Empty commitKey must not match another unrelated empty commitKey.
        let emptyKeyCommits = [
            makeCommit("e1", key: "", subject: "first"),
            makeCommit("e2", key: "", subject: "second"),
        ]
        XCTAssertNil(
            ReviewSessionContinuity.resolveRestoredCommitIndex(
                commits: emptyKeyCommits,
                previous: makeCommit("old_e", key: "", subject: "third"),
                recentEditJobs: []
            )
        )
    }

    func testWholeFileReviewReloadPreservesVisibleCode() throws {
        func makeFile(sha: String, texts: [String]) -> FileContent {
            let lines = texts.enumerated().map { idx, text in
                DiffLine(kind: "context", oldNo: idx + 1, newNo: idx + 1, text: text, spans: nil)
            }
            return FileContent(
                path: "prove.go",
                sha: sha,
                language: "go",
                lines: lines,
                totalLines: lines.count
            )
        }

        let metrics = GridMetrics(codeWidthPt: 640, fontSizePt: 15, tabWidth: 4)
        var oldLines = (1...50).map { "line \($0)" }
        oldLines[24] = "func verifyTargetsInPlace(targets []uint64) error {"
        let oldMap = DisplayMap.buildWholeFile(file: makeFile(sha: "old_sha", texts: oldLines), metrics: metrics)

        let targetRow = try XCTUnwrap(oldMap.rowIndex(forLineNo: 25))
        let oldScrollY = oldMap.rowTopY(targetRow) - 110.0

        // Remove 4 lines above line 25 (e.g. deleting checkTargets helper) and verify visible code stays pinned.
        let newLines = Array(oldLines.dropFirst(4))
        let newMap = DisplayMap.buildWholeFile(file: makeFile(sha: "new_sha", texts: newLines), metrics: metrics)
        let newTargetRow = try XCTUnwrap(newMap.rowIndex(forLineNo: 21))

        let restoredY = DisplayMap.scrollYAfterReviewReload(
            oldMap: oldMap,
            newMap: newMap,
            oldScrollY: oldScrollY,
            readingLineY: 112.0,
            viewportHeight: 360.0
        )
        XCTAssertEqual(newMap.rowTopY(newTargetRow) - restoredY, 110.0, accuracy: 0.01)
    }

    func testReviewQueueServerSyncMigrationAndParity() throws {
        // 1. Decode enhanced GET /v1/reviews payload with queue snapshot, queuePosition, and settled.
        let responseJSON = """
        {
          "reviews": [
            {
              "id": "rev_ckpt",
              "repoName": "utreexod-netsync-checkpoint",
              "repoPath": "/repos/utreexod-netsync-checkpoint",
              "branch": "2026-12-18-netsync-internal-checkpoint",
              "baseRef": "8d1878f770",
              "headSha": "1cc4da98cc",
              "shortHead": "1cc4da98cc",
              "commitCount": 2,
              "approved": 0,
              "rejected": 0,
              "pending": 2,
              "registered": true,
              "queuePosition": 1,
              "updatedAt": "2026-12-18T07:52:36Z"
            },
            {
              "id": "rev_deep",
              "repoName": "utreexod-netsync-deep",
              "repoPath": "/repos/utreexod-netsync-deep",
              "branch": "netsync-deep-internal",
              "baseRef": "8d1878f770",
              "headSha": "cc4fea029f",
              "shortHead": "cc4fea029f",
              "commitCount": 5,
              "approved": 0,
              "rejected": 0,
              "pending": 5,
              "registered": true,
              "queuePosition": 2,
              "updatedAt": "2026-12-18T03:56:04Z"
            },
            {
              "id": "rev_done",
              "repoName": "btcd-done",
              "repoPath": "/repos/btcd-done",
              "branch": "done-branch",
              "baseRef": "master",
              "headSha": "deadbeef00",
              "shortHead": "deadbeef00",
              "commitCount": 1,
              "approved": 1,
              "rejected": 0,
              "pending": 0,
              "registered": true,
              "settled": true,
              "updatedAt": "2026-12-18T01:00:00Z"
            }
          ],
          "queue": {
            "version": 3,
            "orderedIds": ["rev_ckpt", "rev_deep"],
            "pinnedIds": [],
            "dismissedFromQueueIds": [],
            "settledHeadById": {"rev_done": "deadbeef00"}
          }
        }
        """
        let decoded = try JSONDecoder().decode(ReviewListResponse.self, from: Data(responseJSON.utf8))
        XCTAssertEqual(decoded.reviews.count, 3)
        XCTAssertEqual(decoded.reviews[0].queuePosition, 1)
        XCTAssertEqual(decoded.reviews[1].queuePosition, 2)
        XCTAssertEqual(decoded.reviews[2].queuePosition, 0)
        XCTAssertTrue(decoded.reviews[2].settled)
        let snapshot = try XCTUnwrap(decoded.queue)
        XCTAssertEqual(snapshot.version, 3)
        let queueState = snapshot.asQueueState
        let mobileOrdered = ReviewQueueHelper.orderedQueue(from: decoded.reviews, state: queueState)
        XCTAssertEqual(mobileOrdered.map(\.id), ["rev_ckpt", "rev_deep"])
        for (idx, rev) in mobileOrdered.enumerated() {
            XCTAssertEqual(rev.queuePosition, idx + 1)
        }
        XCTAssertTrue(ReviewQueueHelper.isSettled(decoded.reviews[2], state: queueState))

        // 2. Legacy server response without queue / queuePosition / settled decodes cleanly.
        let legacyJSON = """
        {
          "reviews": [
            {
              "id": "rev_old",
              "repoName": "btcd",
              "repoPath": "/repos/btcd",
              "branch": "main",
              "baseRef": "origin/main",
              "headSha": "abc123",
              "shortHead": "abc123",
              "registered": true,
              "updatedAt": "2026-12-17T00:00:00Z"
            }
          ]
        }
        """
        let legacyDecoded = try JSONDecoder().decode(ReviewListResponse.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacyDecoded.queue)
        XCTAssertEqual(legacyDecoded.reviews.first?.queuePosition, 0)
        XCTAssertEqual(legacyDecoded.reviews.first?.settled, false)

        // 3. Reconcile policy: legacy server keeps local state.
        let localNonEmpty = ReviewQueueState(orderedIDs: ["rev_deep", "rev_ckpt"])
        XCTAssertEqual(
            ReviewQueueHelper.reconcileServerQueue(
                serverSnapshot: nil,
                localState: localNonEmpty,
                requestStartGeneration: 1,
                currentGeneration: 1,
                pendingSyncCount: 0
            ),
            .keepLocal
        )

        // 4. Reconcile policy: uninitialized server (version 0) migrates existing non-empty local state.
        XCTAssertEqual(
            ReviewQueueHelper.reconcileServerQueue(
                serverSnapshot: ReviewQueueSnapshot(version: 0),
                localState: localNonEmpty,
                requestStartGeneration: 1,
                currentGeneration: 1,
                pendingSyncCount: 0
            ),
            .migrateLocalToServer(localNonEmpty)
        )

        // 5. Reconcile policy: uninitialized server with empty local state adopts cleanly without migration PUT.
        XCTAssertEqual(
            ReviewQueueHelper.reconcileServerQueue(
                serverSnapshot: ReviewQueueSnapshot(version: 0),
                localState: ReviewQueueState(),
                requestStartGeneration: 1,
                currentGeneration: 1,
                pendingSyncCount: 0
            ),
            .adoptServer(ReviewQueueState())
        )

        // 6. Reconcile policy: initialized server (version > 0) overrides local state when idle.
        XCTAssertEqual(
            ReviewQueueHelper.reconcileServerQueue(
                serverSnapshot: snapshot,
                localState: localNonEmpty,
                requestStartGeneration: 2,
                currentGeneration: 2,
                pendingSyncCount: 0
            ),
            .adoptServer(queueState)
        )

        // 7. Reconcile policy: stale refresh during in-flight local mutation never clobbers optimistic UI.
        XCTAssertEqual(
            ReviewQueueHelper.reconcileServerQueue(
                serverSnapshot: snapshot,
                localState: localNonEmpty,
                requestStartGeneration: 2,
                currentGeneration: 3,
                pendingSyncCount: 0
            ),
            .keepLocal
        )
        XCTAssertEqual(
            ReviewQueueHelper.reconcileServerQueue(
                serverSnapshot: snapshot,
                localState: localNonEmpty,
                requestStartGeneration: 3,
                currentGeneration: 3,
                pendingSyncCount: 1
            ),
            .keepLocal
        )

        // 8. Timezone & deterministic lowercased tie-break parity with Go server.
        let tzA = ReviewSummary(id: "a", repoName: "repo-a", repoPath: "/a", branch: "main", baseRef: "main", headSha: "1", shortHead: "1", commitCount: 1, approved: 0, rejected: 0, pending: 1, registered: true, updatedAt: "2026-12-18T03:56:04Z")
        let tzB = ReviewSummary(id: "b", repoName: "repo-b", repoPath: "/b", branch: "main", baseRef: "main", headSha: "2", shortHead: "2", commitCount: 1, approved: 0, rejected: 0, pending: 1, registered: true, updatedAt: "2026-12-18T14:10:07+09:00")
        let tzC = ReviewSummary(id: "c", repoName: "repo-c", repoPath: "/c", branch: "main", baseRef: "main", headSha: "3", shortHead: "3", commitCount: 1, approved: 0, rejected: 0, pending: 1, registered: true, updatedAt: "2026-12-18T07:52:36Z")
        XCTAssertEqual(
            ReviewQueueHelper.orderedQueue(from: [tzA, tzB, tzC], state: ReviewQueueState()).map(\.id),
            ["c", "b", "a"]
        )
    }

    func testDictationAudioInputSelectionPersistenceResolutionAndRoutingPolicy() throws {
        // 1. Default preferences use Automatic (nil) and legacy JSON decodes cleanly.
        XCTAssertNil(ReaderPreferences.default.dictationAudioInput)
        let legacyJSON = #"{"autoSaveFontSize":true,"dictationBackendMode":"local_whisper"}"#
        let decodedLegacy = try JSONDecoder().decode(ReaderPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.dictationAudioInput)

        // Empty UID is rejected; unknown kind decodes safely to .other.
        XCTAssertNil(DictationAudioInputSelection(uid: "   ", name: "Empty"))
        let unknownKindJSON = #"{"uid":"usb-1","name":"Custom Mic","kind":"future_transport"}"#
        let decodedUnknownKind = try JSONDecoder().decode(
            DictationAudioInputSelection.self,
            from: Data(unknownKindJSON.utf8)
        )
        XCTAssertEqual(decodedUnknownKind.kind, .other)
        XCTAssertEqual(decodedUnknownKind.name, "Custom Mic")

        // Round-trip ReaderPreferences with explicit audio input + capsule data source.
        let frontDS = DictationAudioInputDataSource(id: 101, name: "Front")
        let backDS = DictationAudioInputDataSource(id: 102, name: "Back")
        let builtIn = DictationAudioInputDescriptor(
            uid: "Built-In Microphone",
            name: "iPad Microphone",
            kind: .builtInMic,
            dataSources: [frontDS, backDS],
            selectedDataSourceID: 101
        )
        let airPods = DictationAudioInputDescriptor(
            uid: "AA:BB:CC:DD:EE:FF-tacl",
            name: "Calvin's AirPods Pro",
            kind: .bluetoothHFP
        )
        let usbMic = DictationAudioInputDescriptor(
            uid: "AppleUSBAudioEngine:RODE:NT-USB:1",
            name: "RØDE NT-USB Mini",
            kind: .usbAudio
        )
        let headset = DictationAudioInputDescriptor(
            uid: "Wired Headset",
            name: "Headset Microphone",
            kind: .headsetMic
        )

        let builtInFrontPref = try XCTUnwrap(builtIn.asSelection(dataSource: frontDS))
        let prefs = ReaderPreferences(
            dictationBackendMode: .onDeviceWhisper,
            localWhisperModel: .largeV3Turbo,
            dictationAudioInput: builtInFrontPref
        )
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(ReaderPreferences.self, from: encoded)
        XCTAssertEqual(decoded.dictationAudioInput, builtInFrontPref)
        XCTAssertEqual(decoded.dictationAudioInput?.displayName, "iPad Microphone (Front)")

        // 2. Sorting deduplicates UIDs and orders Built-In -> USB -> Wired -> Bluetooth.
        let sorted = DictationAudioInputResolver.sortedInputs([airPods, headset, usbMic, builtIn, airPods])
        XCTAssertEqual(sorted.map(\.uid), [builtIn.uid, usbMic.uid, headset.uid, airPods.uid])
        XCTAssertEqual(builtIn.settingsDisplayLabel, "iPad Microphone")
        XCTAssertEqual(airPods.settingsDisplayLabel, "Calvin's AirPods Pro (Bluetooth)")
        XCTAssertEqual(usbMic.settingsDisplayLabel, "RØDE NT-USB Mini")

        // 3. Bluetooth HFP policy: Automatic and Bluetooth enable HFP; explicit Built-In/USB skip HFP.
        XCTAssertTrue(DictationAudioInputResolver.shouldEnableBluetoothHFPForRecording(preference: nil))
        XCTAssertTrue(DictationAudioInputResolver.shouldEnableBluetoothHFPForRecording(preference: airPods.asSelection()))
        XCTAssertFalse(DictationAudioInputResolver.shouldEnableBluetoothHFPForRecording(preference: builtIn.asSelection()))
        XCTAssertFalse(DictationAudioInputResolver.shouldEnableBluetoothHFPForRecording(preference: usbMic.asSelection()))
        XCTAssertFalse(DictationAudioInputResolver.shouldEnableBluetoothHFPForRecording(preference: headset.asSelection()))

        // 4. Resolution cases: Automatic, exact UID + capsule, USB UID rotation fallback, Built-In fallback, offline fallback.
        let autoRes = DictationAudioInputResolver.resolve(
            preference: nil,
            available: sorted,
            activeRoute: airPods
        )
        XCTAssertEqual(autoRes, .systemDefault(predicted: airPods))

        let exactRes = DictationAudioInputResolver.resolve(
            preference: builtInFrontPref,
            available: sorted
        )
        XCTAssertEqual(exactRes, .matched(port: builtIn, dataSource: frontDS))
        XCTAssertTrue(DictationAudioInputResolver.isPortSelected(builtIn, dataSourceID: 101, preference: builtInFrontPref, available: sorted))
        XCTAssertFalse(DictationAudioInputResolver.isPortSelected(builtIn, dataSourceID: 102, preference: builtInFrontPref, available: sorted))
        XCTAssertFalse(DictationAudioInputResolver.isPortSelectedWithAutomaticDataSource(builtIn, preference: builtInFrontPref, available: sorted))

        let builtInAutoCapsule = try XCTUnwrap(builtIn.asSelection(dataSource: nil))
        XCTAssertTrue(DictationAudioInputResolver.isPortSelectedWithAutomaticDataSource(builtIn, preference: builtInAutoCapsule, available: sorted))

        // USB hub port changed UID, still matches by kind + name.
        let rotatedUSBPref = try XCTUnwrap(DictationAudioInputSelection(
            uid: "AppleUSBAudioEngine:RODE:NT-USB:999",
            name: "røde nt-usb mini",
            kind: .usbAudio
        ))
        XCTAssertEqual(
            DictationAudioInputResolver.resolve(preference: rotatedUSBPref, available: sorted),
            .matched(port: usbMic, dataSource: nil)
        )

        // Built-in mic UID/name changes across OS still resolve to available built-in mic.
        let legacyBuiltInPref = try XCTUnwrap(DictationAudioInputSelection(
            uid: "LegacyBuiltInUID",
            name: "Built-In Microphone",
            kind: .builtInMic,
            dataSourceID: 999,
            dataSourceName: "Back"
        ))
        XCTAssertEqual(
            DictationAudioInputResolver.resolve(preference: legacyBuiltInPref, available: sorted),
            .matched(port: builtIn, dataSource: backDS)
        )

        // Disconnected Bluetooth headset produces unavailableFallback without dropping saved identity.
        let availableWithoutAirPods = [builtIn]
        let airPodsPref = try XCTUnwrap(airPods.asSelection())
        XCTAssertEqual(
            DictationAudioInputResolver.resolve(preference: airPodsPref, available: availableWithoutAirPods),
            .unavailableFallback(requested: airPodsPref, fallback: builtIn)
        )

        // 5. Compact label, symbol, and listening status formatting.
        XCTAssertEqual(
            DictationAudioInputResolver.compactButtonLabel(
                preference: nil,
                available: [builtIn],
                activeRoute: builtIn
            ),
            "Auto (iPad Mic)"
        )
        XCTAssertEqual(
            DictationAudioInputResolver.compactButtonLabel(
                preference: builtInFrontPref,
                available: sorted
            ),
            "iPad Mic · Front"
        )
        XCTAssertEqual(
            DictationAudioInputResolver.compactButtonLabel(
                preference: airPodsPref,
                available: availableWithoutAirPods
            ),
            "Calvin's AirPods Pro (Off)"
        )
        XCTAssertEqual(
            DictationAudioInputResolver.compactButtonLabel(
                preference: airPodsPref,
                available: availableWithoutAirPods,
                activeRecordingInputName: "iPad Microphone"
            ),
            "iPad Microphone"
        )
        XCTAssertEqual(
            DictationAudioInputResolver.buttonSymbolName(preference: airPodsPref, available: sorted),
            "headphones"
        )
        XCTAssertEqual(
            DictationAudioInputResolver.buttonSymbolName(preference: airPodsPref, available: availableWithoutAirPods),
            "exclamationmark.triangle"
        )
        XCTAssertEqual(
            DictationAudioInputResolver.listeningStatusMessage(
                activeInputName: "iPad Microphone",
                fallbackFromName: "Calvin's AirPods Pro",
                backendDetail: "on-device Large v3 Turbo"
            ),
            "Listening via iPad Microphone (Calvin's AirPods Pro unavailable — on-device Large v3 Turbo)..."
        )
        XCTAssertEqual(
            DictationAudioInputResolver.listeningStatusMessage(
                activeInputName: "Calvin's AirPods Pro",
                fallbackFromName: nil,
                backendDetail: "server Whisper, 8 code symbols"
            ),
            "Listening via Calvin's AirPods Pro (server Whisper, 8 code symbols)..."
        )
        XCTAssertEqual(
            DictationAudioInputResolver.listeningStatusMessage(
                activeInputName: nil,
                fallbackFromName: nil,
                backendDetail: "server Whisper"
            ),
            "Listening (server Whisper)..."
        )

        // 6. Merging non-Bluetooth recording snapshots preserves previously discovered Bluetooth ports,
        // while full snapshots (includesBluetoothHFP == true) replace removed Bluetooth ports cleanly.
        let preservedDuringBuiltInRecording = DictationAudioInputResolver.mergeDiscoveredInputs(
            previous: sorted,
            fresh: [builtIn],
            snapshotIncludesBluetoothHFP: false
        )
        XCTAssertEqual(preservedDuringBuiltInRecording.map(\.uid), [builtIn.uid, airPods.uid])

        let clearedWhenBluetoothDisconnected = DictationAudioInputResolver.mergeDiscoveredInputs(
            previous: sorted,
            fresh: [builtIn],
            snapshotIncludesBluetoothHFP: true
        )
        XCTAssertEqual(clearedWhenBluetoothDisconnected.map(\.uid), [builtIn.uid])
    }

    func testCompanionThreadLayoutBreakpointsDetentsRotationAndRightEdgeSwipe() {
        // 1. iPad mini portrait (756 x 1158) uses overlay sheet; landscape (1158 x 756) uses side-by-side split.
        XCTAssertFalse(CompanionThreadLayout.isSplitLayout(forWidth: 756))
        XCTAssertEqual(CompanionThreadLayout.defaultOpenMode(forWidth: 756), .half)
        XCTAssertTrue(CompanionThreadLayout.isSplitLayout(forWidth: 1158))
        XCTAssertEqual(CompanionThreadLayout.defaultOpenMode(forWidth: 1158), .split)

        // 2. Portrait half-sheet leaves at least minVisibleCodeAboveHalfSheet of live code above it.
        let portraitH = 1158.0
        let halfH = CompanionThreadLayout.sheetHeight(forContainerHeight: portraitH, mode: .half)
        let expandedH = CompanionThreadLayout.sheetHeight(forContainerHeight: portraitH, mode: .expanded)
        XCTAssertGreaterThanOrEqual(halfH, CompanionThreadLayout.minHalfSheetHeight)
        XCTAssertGreaterThanOrEqual(portraitH - halfH, CompanionThreadLayout.minVisibleCodeAboveHalfSheet)
        XCTAssertGreaterThan(expandedH, halfH + 200)
        // Tight container (e.g. Slide Over / compact height with keyboard up) keeps at least minHalfSheetHeight.
        let tightHalfH = CompanionThreadLayout.sheetHeight(forContainerHeight: 460, mode: .half)
        XCTAssertGreaterThanOrEqual(tightHalfH, CompanionThreadLayout.minHalfSheetHeight)
        XCTAssertLessThanOrEqual(tightHalfH, 460 - 24)
        XCTAssertEqual(CompanionThreadLayout.sheetHeight(forContainerHeight: portraitH, mode: .minimized), 0)
        XCTAssertEqual(CompanionThreadLayout.sheetHeight(forContainerHeight: portraitH, mode: .split), 0)

        // 3. Landscape split pane width clamping guarantees code always keeps >= 46% width.
        let defaultSplit = CompanionThreadLayout.splitPaneWidth(forTotalWidth: 1158)
        XCTAssertGreaterThanOrEqual(defaultSplit, CompanionThreadLayout.minSplitPaneWidth)
        XCTAssertLessThanOrEqual(defaultSplit, 500)
        XCTAssertEqual(
            CompanionThreadLayout.splitPaneWidth(forTotalWidth: 1158, preferredWidth: 120),
            CompanionThreadLayout.minSplitPaneWidth
        )
        XCTAssertLessThanOrEqual(
            CompanionThreadLayout.splitPaneWidth(forTotalWidth: 920, preferredWidth: 800),
            920 * CompanionThreadLayout.maxSplitWidthFraction + 0.01
        )

        // 4. Rotation smoothly adapts .half/.expanded <-> .split while preserving .hidden & .minimized.
        XCTAssertEqual(CompanionThreadLayout.resolveModeForWidthChange(currentMode: .half, newWidth: 1158), .split)
        XCTAssertEqual(CompanionThreadLayout.resolveModeForWidthChange(currentMode: .expanded, newWidth: 1158), .split)
        XCTAssertEqual(CompanionThreadLayout.resolveModeForWidthChange(currentMode: .split, newWidth: 756), .half)
        XCTAssertEqual(CompanionThreadLayout.resolveModeForWidthChange(currentMode: .minimized, newWidth: 1158), .minimized)
        XCTAssertEqual(CompanionThreadLayout.resolveModeForWidthChange(currentMode: .hidden, newWidth: 1158), .hidden)

        // 5. Portrait drag-handle detent snap physics.
        XCTAssertEqual(
            CompanionThreadLayout.resolveSheetDragEnd(
                currentMode: .half,
                dragTranslationY: 40,
                velocityY: 650,
                containerHeight: portraitH
            ),
            .minimized
        )
        XCTAssertEqual(
            CompanionThreadLayout.resolveSheetDragEnd(
                currentMode: .expanded,
                dragTranslationY: 80,
                velocityY: 650,
                containerHeight: portraitH
            ),
            .half
        )
        XCTAssertEqual(
            CompanionThreadLayout.resolveSheetDragEnd(
                currentMode: .expanded,
                dragTranslationY: 340,
                velocityY: 700,
                containerHeight: portraitH
            ),
            .minimized
        )
        XCTAssertEqual(
            CompanionThreadLayout.resolveSheetDragEnd(
                currentMode: .half,
                dragTranslationY: -60,
                velocityY: -650,
                containerHeight: portraitH
            ),
            .expanded
        )
        XCTAssertEqual(
            CompanionThreadLayout.resolveSheetDragEnd(
                currentMode: .half,
                dragTranslationY: 15,
                velocityY: 10,
                containerHeight: portraitH
            ),
            .half
        )

        // 6. Right-edge inward pan accepts leftward horizontal drags and rejects rightward/vertical drags.
        XCTAssertTrue(CompanionThreadLayout.shouldBeginRightEdgeOpenPan(
            translationX: 0, translationY: 0, velocityX: 0, velocityY: 0
        ))
        XCTAssertTrue(CompanionThreadLayout.shouldBeginRightEdgeOpenPan(
            translationX: -24, translationY: 8, velocityX: -300, velocityY: 40
        ))
        XCTAssertFalse(CompanionThreadLayout.shouldBeginRightEdgeOpenPan(
            translationX: 20, translationY: 2, velocityX: 250, velocityY: 0
        ))
        XCTAssertFalse(CompanionThreadLayout.shouldBeginRightEdgeOpenPan(
            translationX: -8, translationY: 32, velocityX: -60, velocityY: 280
        ))
    }

    func testThreadReviewLinkerPrioritySelectionQuoteFormattingAndLosslessSwitchPolicy() {
        func makeSession(
            id: String,
            repoPath: String,
            worktreePath: String? = nil,
            branch: String? = nil,
            reviewId: String? = nil,
            status: String = "completed",
            settled: Bool = false,
            updatedAt: String = "2026-12-20T09:00:00Z"
        ) -> WorkSession {
            WorkSession(
                id: id,
                title: "Session \(id)",
                repoPath: repoPath,
                repoName: "utreexod",
                repoDisplayName: "utreexod",
                workspaceMode: worktreePath == nil ? "local" : "worktree",
                baseRef: "origin/master",
                branch: branch,
                worktreePath: worktreePath,
                reviewId: reviewId,
                backend: "agy",
                status: status,
                settled: settled,
                createdAt: "2026-12-20T08:00:00Z",
                updatedAt: updatedAt
            )
        }

        let review = ReviewContextSnapshot(
            reviewId: "rev-42",
            repoName: "utreexod",
            repoPath: "/home/calvin/utreexod/",
            branch: "feat/fast-sync",
            baseRef: "origin/master"
        )

        let branchMatch = makeSession(
            id: "s-branch",
            repoPath: "/home/calvin/utreexod",
            branch: "feat/fast-sync",
            status: "running",
            updatedAt: "2026-12-20T09:30:00Z"
        )
        let worktreeMatch = makeSession(
            id: "s-wt",
            repoPath: "/home/calvin/other",
            worktreePath: "/home/calvin/utreexod",
            branch: "other",
            updatedAt: "2026-12-20T09:10:00Z"
        )
        let exactCompleted = makeSession(
            id: "s-exact-done",
            repoPath: "/home/calvin/utreexod",
            reviewId: "rev-42",
            status: "completed",
            updatedAt: "2026-12-20T09:20:00Z"
        )
        let exactRunning = makeSession(
            id: "s-exact-run",
            repoPath: "/home/calvin/utreexod",
            reviewId: "rev-42",
            status: "running",
            updatedAt: "2026-12-20T09:05:00Z"
        )
        let unrelated = makeSession(
            id: "s-unrelated",
            repoPath: "/home/calvin/btcd",
            branch: "other",
            reviewId: "rev-99",
            status: "running",
            updatedAt: "2026-12-20T09:40:00Z"
        )

        let all = [unrelated, branchMatch, worktreeMatch, exactCompleted, exactRunning]
        let linked = ThreadReviewLinker.linkedSessions(for: review, in: all)
        XCTAssertEqual(linked.map(\.id), ["s-exact-run", "s-exact-done", "s-wt", "s-branch"])
        XCTAssertEqual(ThreadReviewLinker.preferredLinkedSession(for: review, in: all)?.id, "s-exact-run")

        // Recommended selection on open:
        // a) Never clobbers an unsent New Thread draft.
        XCTAssertEqual(
            ThreadReviewLinker.recommendedSelectionOnOpen(
                currentSelection: .newThread,
                hasManualOverrideForCurrentReview: false,
                activeReview: review,
                sessions: all,
                hasUnsentNewThreadDraft: true
            ),
            .newThread
        )
        // b) Auto-selects linked session on fresh open.
        XCTAssertEqual(
            ThreadReviewLinker.recommendedSelectionOnOpen(
                currentSelection: .session("s-unrelated"),
                hasManualOverrideForCurrentReview: false,
                activeReview: review,
                sessions: all,
                hasUnsentNewThreadDraft: false
            ),
            .session("s-exact-run")
        )
        // c) Respects explicit manual selection made while staying on the same review.
        XCTAssertEqual(
            ThreadReviewLinker.recommendedSelectionOnOpen(
                currentSelection: .session("s-unrelated"),
                hasManualOverrideForCurrentReview: true,
                activeReview: review,
                sessions: all,
                hasUnsentNewThreadDraft: false
            ),
            .session("s-unrelated")
        )

        // d) Quote targeting: when drawer is hidden, auto-links to active review instead of pasting
        //    into a stale unrelated thread; when already presented (open/minimized), targets active thread.
        XCTAssertEqual(
            ThreadReviewLinker.resolveQuoteTarget(
                currentSelection: .session("s-unrelated"),
                isCompanionPresented: false,
                hasManualOverrideForCurrentReview: false,
                activeReview: review,
                sessions: all,
                hasUnsentNewThreadDraft: false
            ),
            .session("s-exact-run")
        )
        XCTAssertEqual(
            ThreadReviewLinker.resolveQuoteTarget(
                currentSelection: .session("s-unrelated"),
                isCompanionPresented: true,
                hasManualOverrideForCurrentReview: false,
                activeReview: review,
                sessions: all,
                hasUnsentNewThreadDraft: false
            ),
            .session("s-unrelated")
        )
        // When drawer is hidden and active review has no linked thread, start a fresh New Thread for that review
        // instead of silently quoting into an unrelated repo's thread.
        let unlinkedReview = ReviewContextSnapshot(
            reviewId: "rev-unlinked",
            repoName: "secp256k1",
            repoPath: "/home/calvin/secp256k1",
            branch: "main"
        )
        XCTAssertEqual(
            ThreadReviewLinker.resolveQuoteTarget(
                currentSelection: .session("s-unrelated"),
                isCompanionPresented: false,
                hasManualOverrideForCurrentReview: false,
                activeReview: unlinkedReview,
                sessions: all,
                hasUnsentNewThreadDraft: false
            ),
            .newThread
        )

        // Code quote formatting and appending.
        XCTAssertEqual(
            ThreadReviewLinker.formatCodeQuote(filePath: "blockchain/process.go", line: 412, symbol: "checkBlockSanity"),
            "`blockchain/process.go:412` (`checkBlockSanity`)"
        )
        XCTAssertEqual(
            ThreadReviewLinker.formatCodeQuote(filePath: "blockchain/process.go", line: 412, symbol: nil),
            "`blockchain/process.go:412`"
        )
        XCTAssertEqual(
            ThreadReviewLinker.formatCodeQuote(filePath: "", line: nil, symbol: "checkBlockSanity"),
            "`checkBlockSanity`"
        )
        XCTAssertEqual(
            ThreadReviewLinker.appendCodeQuote("`foo.go:10`", to: ""),
            "`foo.go:10` "
        )
        XCTAssertEqual(
            ThreadReviewLinker.appendCodeQuote("`bar.go:22`", to: "Check `foo.go:10`"),
            "Check `foo.go:10` `bar.go:22` "
        )
        XCTAssertEqual(
            ThreadReviewLinker.appendCodeQuote("`bar.go:22`", to: "Check "),
            "Check `bar.go:22` "
        )

        // Lossless review switching policy: never tears down already-open review.
        XCTAssertEqual(
            CompanionReviewSwitchPolicy.action(
                requestedReviewID: "rev-42",
                activeReviewID: "rev-42",
                availableReviewIDs: ["rev-42", "rev-99"]
            ),
            .keepMountedAndRefresh
        )
        XCTAssertEqual(
            CompanionReviewSwitchPolicy.action(
                requestedReviewID: "rev-99",
                activeReviewID: "rev-42",
                availableReviewIDs: ["rev-42", "rev-99"]
            ),
            .selectImmediatelyThenRefresh("rev-99")
        )
        XCTAssertEqual(
            CompanionReviewSwitchPolicy.action(
                requestedReviewID: "rev-new",
                activeReviewID: "rev-42",
                availableReviewIDs: ["rev-42", "rev-99"]
            ),
            .fetchThenSelect
        )
    }

    static var allTests = [
        ("testLeftHandPortraitLayoutMetrics", testLeftHandPortraitLayoutMetrics),
        ("testBTCDFixtureDecodeAndCenterGlyphPickingProperty", testBTCDFixtureDecodeAndCenterGlyphPickingProperty),
        ("testNearMissSnapsToAnswerableNameAndOffersOrChip", testNearMissSnapsToAnswerableNameAndOffersOrChip),
        ("testBidiControlEscapingAndNonASCIIFlag", testBidiControlEscapingAndNonASCIIFlag),
        ("testNoCodeGestureSequenceCanDecideOrPush", testNoCodeGestureSequenceCanDecideOrPush),
        ("testDecisionArmingDelayAndTwoTapPushConfirm", testDecisionArmingDelayAndTwoTapPushConfirm),
        ("testPickSpeedBenchmarkOnBTCDFixture", testPickSpeedBenchmarkOnBTCDFixture),
        ("testWholeFileDisplayMapAndLineLookup", testWholeFileDisplayMapAndLineLookup),
        ("testReaderPreferencesOverrideAndLegacyServerBounds", testReaderPreferencesOverrideAndLegacyServerBounds),
        ("testSetFontSizeAndReadingLineAnchorPreservation", testSetFontSizeAndReadingLineAnchorPreservation),
        ("testCompareModelsDecodeNullArraysAndRangeDiffDisplayMap", testCompareModelsDecodeNullArraysAndRangeDiffDisplayMap),
        ("testMeasuredCellWidthMatchesRenderedLineAndRightmostTokens", testMeasuredCellWidthMatchesRenderedLineAndRightmostTokens),
        ("testOverlappingHitBoxesPreferCloserTokenAndExactGlyphRetapClosesNonAnswerable", testOverlappingHitBoxesPreferCloserTokenAndExactGlyphRetapClosesNonAnswerable),
        ("testLoupeCancelClearsLoupeWithoutPickingAndRestRuleEnforced", testLoupeCancelClearsLoupeWithoutPickingAndRestRuleEnforced),
        ("testReturnToCodeDismissesDecisionAndPushCardsWithoutRestDelay", testReturnToCodeDismissesDecisionAndPushCardsWithoutRestDelay),
        ("testPeekModelsDecodeHoverBlocksNullSpansAndLegacyPayload", testPeekModelsDecodeHoverBlocksNullSpansAndLegacyPayload),
        ("testPeekDocumentColorsGoplsHoverAndDefinitionSnippet", testPeekDocumentColorsGoplsHoverAndDefinitionSnippet),
        ("testPeekDocumentFallbackHighlightingReferencesAndGutterLine", testPeekDocumentFallbackHighlightingReferencesAndGutterLine),
        ("testCollapseAndExpandFileDiffRowsAndDisclosure", testCollapseAndExpandFileDiffRowsAndDisclosure),
        ("testCollapseAllExpandAllAndPerScopePersistence", testCollapseAllExpandAllAndPerScopePersistence),
        ("testStickyFileHeaderLayoutAndScrollAnchoringOnCollapse", testStickyFileHeaderLayoutAndScrollAnchoringOnCollapse),
        ("testReviewReloadPreservesVisibleCode", testReviewReloadPreservesVisibleCode),
        ("testRangeDiffPerFileCollapseAndStickyHeader", testRangeDiffPerFileCollapseAndStickyHeader),
        ("testAgentEditModelsDecodeNullFieldsAndAnchorExtraction", testAgentEditModelsDecodeNullFieldsAndAnchorExtraction),
        ("testDiffContextExpansionLeadingInterHunkMergeAndTrailingEOF", testDiffContextExpansionLeadingInterHunkMergeAndTrailingEOF),
        ("testHunkContextTapGestureSafetyAndScrollAnchoring", testHunkContextTapGestureSafetyAndScrollAnchoring),
        ("testFullWidthDockLayoutAndOptionalRailWithSubBar", testFullWidthDockLayoutAndOptionalRailWithSubBar),
        ("testExtendedReaderPreferencesAndDirectDecisionToggle", testExtendedReaderPreferencesAndDirectDecisionToggle),
        ("testCommitMessageTapSelectionAnchorIdentifiersMarkersAndWrapping", testCommitMessageTapSelectionAnchorIdentifiersMarkersAndWrapping),
        ("testAgentQuestionModelsDecodeAnchorsAndRowMarkers", testAgentQuestionModelsDecodeAnchorsAndRowMarkers),
        ("testPeekTypographyScalingAndPaneReanchorAcrossFontSizes", testPeekTypographyScalingAndPaneReanchorAcrossFontSizes),
        ("testCompareSessionNavigationStateAndPresentation", testCompareSessionNavigationStateAndPresentation),
        ("testRangeDiffPairAndFileSectionNavigation", testRangeDiffPairAndFileSectionNavigation),
        ("testSideAwareLineMarkersAndAnchorMatchingAvoidOldNewCollisions", testSideAwareLineMarkersAndAnchorMatchingAvoidOldNewCollisions),
        ("testSessionContinuityAndReviewSummaryRunningAgentCounts", testSessionContinuityAndReviewSummaryRunningAgentCounts),
        ("testQuestionToFixTimelineWholeCommitCommentsAndChainedHeadResolution", testQuestionToFixTimelineWholeCommitCommentsAndChainedHeadResolution),
        ("testSessionQueueModelsTimelinePartitioningBannerPriorityAndReorderMath", testSessionQueueModelsTimelinePartitioningBannerPriorityAndReorderMath),
        ("testQueuePartitioningCompactLocationsAndPreviewFormatting", testQueuePartitioningCompactLocationsAndPreviewFormatting),
        ("testDictationPreferencesDefaultsAndWhisperPromptCleanup", testDictationPreferencesDefaultsAndWhisperPromptCleanup),
        ("testLocalWhisperLifecyclePolicyPrewarmSignatureAndCrashGuard", testLocalWhisperLifecyclePolicyPrewarmSignatureAndCrashGuard),
        ("testWorkSessionModelsDecodePartitionOrderAndBranchPreview", testWorkSessionModelsDecodePartitionOrderAndBranchPreview),
        ("testPushModelsDecodeValidationAndBlockingRules", testPushModelsDecodeValidationAndBlockingRules),
        ("testPollBackoffPolicyDoublesAndCapsSafely", testPollBackoffPolicyDoublesAndCapsSafely),
        ("testAppForegroundSyncStateCoalescesBackgroundAndStageManagerSwitches", testAppForegroundSyncStateCoalescesBackgroundAndStageManagerSwitches),
        ("testQuestionSyncMergeAdoptsFresherAndRejectsStaleSnapshots", testQuestionSyncMergeAdoptsFresherAndRejectsStaleSnapshots),
        ("testReviewQueueOrderingEnqueuingReorderingSettlingAndAutoResurface", testReviewQueueOrderingEnqueuingReorderingSettlingAndAutoResurface),
        ("testFileBrowserModelsBreadcrumbsFilteringSortingAndMarkdownBlocks", testFileBrowserModelsBreadcrumbsFilteringSortingAndMarkdownBlocks),
        ("testLocalSnapshotCachePersistenceServerIsolationExpiryAndDirectoryPruning", testLocalSnapshotCachePersistenceServerIsolationExpiryAndDirectoryPruning),
        ("testInterHunkSectionSuppressesVisibleUpperHeadingAndPreservesHiddenHeadings", testInterHunkSectionSuppressesVisibleUpperHeadingAndPreservesHiddenHeadings),
        ("testSidebarSwipePhysicsDirectionThresholdsAndCommitDecisions", testSidebarSwipePhysicsDirectionThresholdsAndCommitDecisions),
        ("testAntigravityModelAndEffortDecodingSelectionClampingAndAttribution", testAntigravityModelAndEffortDecodingSelectionClampingAndAttribution),
        ("testQwenLocalReadOnlyBackendAndThinkingEffortControls", testQwenLocalReadOnlyBackendAndThinkingEffortControls),
        ("testReviewDetailSyncDetectsExternalChangesWithoutFeedbackLoops", testReviewDetailSyncDetectsExternalChangesWithoutFeedbackLoops),
        ("testWholeFileReviewReloadPreservesVisibleCode", testWholeFileReviewReloadPreservesVisibleCode),
        ("testReviewQueueServerSyncMigrationAndParity", testReviewQueueServerSyncMigrationAndParity),
        ("testDictationAudioInputSelectionPersistenceResolutionAndRoutingPolicy", testDictationAudioInputSelectionPersistenceResolutionAndRoutingPolicy),
        ("testCompanionThreadLayoutBreakpointsDetentsRotationAndRightEdgeSwipe", testCompanionThreadLayoutBreakpointsDetentsRotationAndRightEdgeSwipe),
        ("testThreadReviewLinkerPrioritySelectionQuoteFormattingAndLosslessSwitchPolicy", testThreadReviewLinkerPrioritySelectionQuoteFormattingAndLosslessSwitchPolicy),
    ]
}
