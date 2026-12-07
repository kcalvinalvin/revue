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
            switch nextRand() % 8 {
            case 0: ev = .tapCode(point: Point2D(x: x, y: y), pressDurationMs: dur)
            case 1: ev = .tapGutter(rowIndex: 0, lineNo: 1, pressDurationMs: dur)
            case 2: ev = .stillPressLoupe(point: Point2D(x: x, y: y))
            case 3: ev = .loupeMove(point: Point2D(x: x, y: y))
            case 4: ev = .loupeEnd(point: Point2D(x: x, y: y))
            case 5: ev = .scrollCode(offsetY: y)
            case 6: ev = .pinchFontSize(deltaSteps: (step % 2 == 0) ? 1 : -1)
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

        // Open a line pane, then change font size -> closes stale pane and emits fontSizeChanged
        state.pane = .line(rowIndex: 2, lineNo: 10)
        let eff = GestureReducer.reduce(state: &state, event: .setFontSize(pt: 9), map: map11, layout: layout, tunables: t)
        XCTAssertEqual(eff, .fontSizeChanged(9))
        XCTAssertEqual(state.fontSizePt, 9)
        XCTAssertEqual(state.pane, .closed)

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
    ]
}
