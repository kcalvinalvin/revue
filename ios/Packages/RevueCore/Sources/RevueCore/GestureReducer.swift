import Foundation

/// Layout geometry computed purely from scene bounds + Tunables (SPEC.md §2, left rail default).
public struct LayoutMetrics: Equatable, Sendable {
    public let sceneWidth: Double
    public let sceneHeight: Double
    public let statusHeight: Double
    public let scopeHeight: Double
    public let railRect: Rect2D
    public let gutterRect: Rect2D
    public let codeRect: Rect2D
    public let stripRect: Rect2D
    public let readingLineY: Double // Relative to codeRect.minY

    public static func compute(sceneWidth: Double, sceneHeight: Double, tunables: Tunables) -> LayoutMetrics {
        let statusH = 32.0
        let scopeH = 28.0
        let topChrome = statusH + scopeH
        let stripH = tunables.stripHeightPt
        let railW = tunables.railWidthPt
        let gutterW = tunables.gutterWidthPt
        let inset = tunables.edgeInsetPt
        let contentHeight = max(120, sceneHeight - topChrome - stripH)

        let railRect: Rect2D
        let gutterRect: Rect2D
        let codeRect: Rect2D
        let stripRect: Rect2D

        switch tunables.railSide {
        case .left:
            // Left-hand holding default: [inset][rail 72][gutter 44][code remainder]
            railRect = Rect2D(x: inset, y: 0, width: railW, height: sceneHeight)
            let rightAreaX = inset + railW
            let rightAreaW = max(200, sceneWidth - rightAreaX)
            gutterRect = Rect2D(x: rightAreaX, y: topChrome, width: gutterW, height: contentHeight)
            codeRect = Rect2D(x: rightAreaX + gutterW, y: topChrome, width: max(120, rightAreaW - gutterW), height: contentHeight)
            stripRect = Rect2D(x: rightAreaX, y: topChrome + contentHeight, width: rightAreaW, height: stripH)
        case .right:
            let leftAreaW = max(200, sceneWidth - railW - inset)
            railRect = Rect2D(x: sceneWidth - railW - inset, y: 0, width: railW, height: sceneHeight)
            gutterRect = Rect2D(x: 0, y: topChrome, width: gutterW, height: contentHeight)
            codeRect = Rect2D(x: gutterW, y: topChrome, width: max(120, leftAreaW - gutterW), height: contentHeight)
            stripRect = Rect2D(x: 0, y: topChrome + contentHeight, width: leftAreaW, height: stripH)
        }

        let readingLineY: Double
        switch tunables.readingLineMode {
        case .top:
            readingLineY = 0
        case .thumbBand:
            // Reading line sits `thumbBandOffsetPt` above bottom of screen, clamped inside codeRect.
            let targetGlobalY = sceneHeight - tunables.thumbBandOffsetPt
            readingLineY = max(0, min(contentHeight * 0.65, targetGlobalY - topChrome))
        }

        return LayoutMetrics(
            sceneWidth: sceneWidth,
            sceneHeight: sceneHeight,
            statusHeight: statusH,
            scopeHeight: scopeH,
            railRect: railRect,
            gutterRect: gutterRect,
            codeRect: codeRect,
            stripRect: stripRect,
            readingLineY: readingLineY
        )
    }
}

public enum CommitDecision: String, Codable, Equatable, Sendable {
    case undecided
    case yes
    case no
}

public enum RailKey: Equatable, Sendable {
    case home
    case prev
    case back
    case next
    case restPad
    case map
}

public enum PaneState: Equatable, Sendable {
    case closed
    case token(PickResult)
    case line(rowIndex: Int, lineNo: Int)
}

public enum SurfaceScreen: Equatable, Sendable {
    case code
    case decisionCard(armedAtMs: Int64)
    case pushCard(pushPressedAtMs: Int64?, pushButtonPoint: Point2D?)
}

public enum ReducerEvent: Equatable, Sendable {
    case tapCode(point: Point2D, pressDurationMs: Int)
    case tapGutter(rowIndex: Int, lineNo: Int, pressDurationMs: Int)
    case tapFileHeader(fileIndex: Int, pressDurationMs: Int)
    case tapHunkContext(target: ContextGapTarget, pressDurationMs: Int)
    case setAllFilesCollapsed(collapsed: Bool)
    case tapOrChip
    case tapRailKey(RailKey, pressDurationMs: Int, nowMs: Int64)
    case stillPressLoupe(point: Point2D)
    case loupeMove(point: Point2D)
    case loupeEnd(point: Point2D)
    case loupeCancel
    case pinchFontSize(deltaSteps: Int)
    case setFontSize(pt: Int)
    case scrollCode(offsetY: Double)
    case tapDecisionButton(decision: CommitDecision, nowMs: Int64)
    case tapReturnToCode
    case tapUndoDecision
    case tapPushStart(point: Point2D, nowMs: Int64)
    case tapPushConfirm(point: Point2D, nowMs: Int64)
    case selectCommit(index: Int)
}

public enum ReducerEffect: Equatable, Sendable {
    case none
    case scrollToY(Double)
    case fontSizeChanged(Int)
    case fileCollapseChanged(anchorFileIndex: Int?, collapsed: Bool)
    case expandHunkContext(target: ContextGapTarget)
    case decisionRecorded(commitIndex: Int, decision: CommitDecision)
    case decisionUndone(commitIndex: Int)
    case pushConfirmed
    case openMap
}

public struct ReviewState: Equatable, Sendable {
    public var commitIndex: Int
    public var commitCount: Int
    public var fontSizePt: Int
    public var scrollY: Double
    public var screen: SurfaceScreen
    public var pane: PaneState
    public var loupeToken: RenderToken?
    public var decisions: [Int: CommitDecision]
    public var lastDecidedCommit: Int?
    public var collapsedFilesByScope: [String: Set<Int>]

    public init(commitCount: Int, tunables: Tunables = .default) {
        self.commitIndex = 0
        self.commitCount = max(1, commitCount)
        self.fontSizePt = tunables.fontSizePt
        self.scrollY = 0
        self.screen = .code
        self.pane = .closed
        self.loupeToken = nil
        self.decisions = [:]
        self.lastDecidedCommit = nil
        self.collapsedFilesByScope = [:]
    }

    public var allCommitsApproved: Bool {
        commitCount > 0 && (0..<commitCount).allSatisfy { decisions[$0] == .yes }
    }

    public func collapsedFiles(forScope scopeKey: String) -> Set<Int> {
        collapsedFilesByScope[scopeKey] ?? []
    }

    public func isFileCollapsed(_ fileIndex: Int, inScope scopeKey: String) -> Bool {
        collapsedFilesByScope[scopeKey]?.contains(fileIndex) ?? false
    }

    @discardableResult
    public mutating func toggleFileCollapsed(_ fileIndex: Int, inScope scopeKey: String) -> Bool {
        var set = collapsedFilesByScope[scopeKey] ?? []
        let nowCollapsed: Bool
        if set.contains(fileIndex) {
            set.remove(fileIndex)
            nowCollapsed = false
        } else {
            set.insert(fileIndex)
            nowCollapsed = true
        }
        if set.isEmpty {
            collapsedFilesByScope.removeValue(forKey: scopeKey)
        } else {
            collapsedFilesByScope[scopeKey] = set
        }
        return nowCollapsed
    }

    public mutating func setCollapsedFiles(_ files: Set<Int>, forScope scopeKey: String) {
        if files.isEmpty {
            collapsedFilesByScope.removeValue(forKey: scopeKey)
        } else {
            collapsedFilesByScope[scopeKey] = files
        }
    }
}

/// Pure gesture & navigation reducer enforcing SPEC.md safety invariants.
public enum GestureReducer {
    public static func reduce(
        state: inout ReviewState,
        event: ReducerEvent,
        map: DisplayMap,
        layout: LayoutMetrics,
        tunables: Tunables
    ) -> ReducerEffect {
        switch event {
        case let .tapCode(point, pressDurationMs):
            guard state.screen == .code else { return .none }
            // Rest rule: a still contact longer than restThresholdMs is ignored.
            if pressDurationMs > tunables.restThresholdMs {
                return .none
            }
            if let rowIdx = map.exactRowIndex(atY: point.y) {
                if case let .fileHeader(fileIndex) = map.rows[rowIdx].kind {
                    if map.rows[rowIdx].disclosure != .none {
                        let nowCollapsed = state.toggleFileCollapsed(fileIndex, inScope: map.commitSHA)
                        state.pane = .closed
                        state.loupeToken = nil
                        return .fileCollapseChanged(anchorFileIndex: fileIndex, collapsed: nowCollapsed)
                    }
                    state.pane = .closed
                    return .none
                }
                if case .hunkHeader = map.rows[rowIdx].kind {
                    state.pane = .closed
                    state.loupeToken = nil
                    if let control = map.rows[rowIdx].contextControl, !control.isLoading {
                        return .expandHunkContext(target: control.target)
                    }
                    return .none
                }
            }
            let current: RenderToken?
            if case let .token(existing) = state.pane {
                current = existing.primary
            } else {
                current = nil
            }
            if let picked = TokenPicker.pick(at: point, in: map, tunables: tunables, currentlyPicked: current) {
                // Tapping exact glyphs of already-picked token closes the pane (interaction.md §4).
                if let cur = current, cur.id == picked.primary.id {
                    state.pane = .closed
                } else {
                    state.pane = .token(picked)
                }
            } else {
                state.pane = .closed
            }
            return .none

        case let .tapGutter(rowIndex, lineNo, pressDurationMs):
            guard state.screen == .code else { return .none }
            if rowIndex >= 0 && rowIndex < map.rows.count {
                if case let .fileHeader(fileIndex) = map.rows[rowIndex].kind,
                   map.rows[rowIndex].disclosure != .none {
                    if pressDurationMs > tunables.restThresholdMs {
                        return .none
                    }
                    let nowCollapsed = state.toggleFileCollapsed(fileIndex, inScope: map.commitSHA)
                    state.pane = .closed
                    state.loupeToken = nil
                    return .fileCollapseChanged(anchorFileIndex: fileIndex, collapsed: nowCollapsed)
                }
                if case .hunkHeader = map.rows[rowIndex].kind {
                    if pressDurationMs > tunables.restThresholdMs {
                        return .none
                    }
                    state.pane = .closed
                    state.loupeToken = nil
                    if let control = map.rows[rowIndex].contextControl, !control.isLoading {
                        return .expandHunkContext(target: control.target)
                    }
                    return .none
                }
            }
            if pressDurationMs > tunables.gutterMaxPressMs {
                return .none
            }
            state.pane = .line(rowIndex: rowIndex, lineNo: lineNo)
            return .none

        case let .tapFileHeader(fileIndex, pressDurationMs):
            guard state.screen == .code else { return .none }
            if pressDurationMs > tunables.restThresholdMs {
                return .none
            }
            guard map.collapsibleFileIndices.contains(fileIndex) else {
                return .none
            }
            let nowCollapsed = state.toggleFileCollapsed(fileIndex, inScope: map.commitSHA)
            state.pane = .closed
            state.loupeToken = nil
            return .fileCollapseChanged(anchorFileIndex: fileIndex, collapsed: nowCollapsed)

        case let .tapHunkContext(target, pressDurationMs):
            guard state.screen == .code else { return .none }
            if pressDurationMs > tunables.restThresholdMs {
                return .none
            }
            guard let row = map.hunkHeaderRow(for: target),
                  let control = row.contextControl,
                  !control.isLoading else {
                return .none
            }
            state.pane = .closed
            state.loupeToken = nil
            return .expandHunkContext(target: target)

        case let .setAllFilesCollapsed(collapsed):
            guard state.screen == .code, !map.collapsibleFileIndices.isEmpty else { return .none }
            let target: Set<Int> = collapsed ? map.collapsibleFileIndices : []
            if state.collapsedFiles(forScope: map.commitSHA) == target {
                return .none
            }
            state.setCollapsedFiles(target, forScope: map.commitSHA)
            state.pane = .closed
            state.loupeToken = nil
            return .fileCollapseChanged(anchorFileIndex: nil, collapsed: collapsed)

        case .tapOrChip:
            guard state.screen == .code else { return .none }
            if case let .token(pick) = state.pane, let alt = pick.secondary {
                let g = TokenPicker.glyphRect(for: alt, in: map)
                state.pane = .token(PickResult(primary: alt, secondary: pick.primary, primaryGlyphRect: g))
            }
            return .none

        case let .stillPressLoupe(point):
            guard state.screen == .code else { return .none }
            state.loupeToken = TokenPicker.loupeCandidate(at: point, in: map, tunables: tunables, previous: nil)
            return .none

        case let .loupeMove(point):
            guard state.screen == .code else { return .none }
            state.loupeToken = TokenPicker.loupeCandidate(at: point, in: map, tunables: tunables, previous: state.loupeToken)
            return .none

        case let .loupeEnd(point):
            guard state.screen == .code else { return .none }
            let finalTok = TokenPicker.loupeCandidate(at: point, in: map, tunables: tunables, previous: state.loupeToken)
            state.loupeToken = nil
            if let tok = finalTok {
                let g = TokenPicker.glyphRect(for: tok, in: map)
                state.pane = .token(PickResult(primary: tok, secondary: nil, primaryGlyphRect: g))
            }
            return .none

        case .loupeCancel:
            state.loupeToken = nil
            return .none

        case let .pinchFontSize(deltaSteps):
            guard state.screen == .code, deltaSteps != 0 else { return .none }
            let next = max(tunables.minFontSizePt, min(tunables.maxFontSizePt, state.fontSizePt + deltaSteps))
            if next != state.fontSizePt {
                state.fontSizePt = next
                state.pane = .closed
                return .fontSizeChanged(next)
            }
            return .none

        case let .setFontSize(pt):
            let next = max(tunables.minFontSizePt, min(tunables.maxFontSizePt, pt))
            if next != state.fontSizePt {
                state.fontSizePt = next
                state.pane = .closed
                return .fontSizeChanged(next)
            }
            return .none

        case let .scrollCode(offsetY):
            guard state.screen == .code else { return .none }
            state.scrollY = max(0, offsetY)
            return .none

        case let .tapRailKey(key, pressDurationMs, nowMs):
            if pressDurationMs > tunables.restThresholdMs {
                return .none
            }
            switch key {
            case .restPad:
                return .none
            case .map:
                return .openMap
            case .back:
                // Back never lands on a decision card; closes pane or returns from card to code.
                if state.screen != .code {
                    state.screen = .code
                    return .none
                }
                if state.pane != .closed {
                    state.pane = .closed
                    return .none
                }
                return .none
            case .home:
                state.screen = .code
                state.pane = .closed
                state.scrollY = 0
                return .scrollToY(0)
            case .prev:
                if state.screen != .code {
                    state.screen = .code
                    return .none
                }
                state.pane = .closed
                let bandRows = max(4.0, floor((layout.codeRect.height - layout.readingLineY) / map.metrics.rowHeightPt) - 2.0)
                let step = bandRows * map.metrics.rowHeightPt
                let target = max(0, state.scrollY - step)
                state.scrollY = target
                return .scrollToY(target)
            case .next:
                // Next slot is blank/inert on the decision card and push card so rapid Next can NEVER decide.
                guard state.screen == .code else { return .none }
                state.pane = .closed
                let maxScroll = max(0, map.totalHeightPt - layout.codeRect.height)
                if state.scrollY >= maxScroll - 2.0 {
                    // Reached end of commit: transition to the dedicated code-free decision card.
                    state.screen = .decisionCard(armedAtMs: nowMs + Int64(tunables.decisionArmDelayMs))
                    return .none
                }
                let bandRows = max(4.0, floor((layout.codeRect.height - layout.readingLineY) / map.metrics.rowHeightPt) - 2.0)
                let step = bandRows * map.metrics.rowHeightPt
                let target = min(maxScroll, state.scrollY + step)
                state.scrollY = target
                return .scrollToY(target)
            }

        case let .tapDecisionButton(decision, nowMs):
            guard decision == .yes || decision == .no else { return .none }
            guard case let .decisionCard(armedAtMs) = state.screen else { return .none }
            guard nowMs >= armedAtMs else { return .none }

            let decidedIdx = state.commitIndex
            state.decisions[decidedIdx] = decision
            state.lastDecidedCommit = decidedIdx

            if state.allCommitsApproved {
                state.screen = .pushCard(pushPressedAtMs: nil, pushButtonPoint: nil)
            } else if state.commitIndex + 1 < state.commitCount {
                state.commitIndex += 1
                state.scrollY = 0
                state.pane = .closed
                state.screen = .code
            } else {
                state.screen = .code
            }
            return .decisionRecorded(commitIndex: decidedIdx, decision: decision)

        case .tapReturnToCode:
            guard state.screen != .code else { return .none }
            state.screen = .code
            return .none

        case .tapUndoDecision:
            guard let idx = state.lastDecidedCommit else { return .none }
            state.decisions[idx] = .undecided
            state.lastDecidedCommit = nil
            state.commitIndex = idx
            state.screen = .code
            state.pane = .closed
            return .decisionUndone(commitIndex: idx)

        case let .tapPushStart(point, nowMs):
            guard case .pushCard = state.screen, state.allCommitsApproved else { return .none }
            state.screen = .pushCard(pushPressedAtMs: nowMs, pushButtonPoint: point)
            return .none

        case let .tapPushConfirm(point, nowMs):
            guard case let .pushCard(pressedAt, pushPoint) = state.screen,
                  let t0 = pressedAt,
                  let p0 = pushPoint,
                  state.allCommitsApproved else {
                return .none
            }
            // Enforce two-tap safety: >= confirmDelayMs (600 ms) AND >= confirmMinDistancePt (200 pt apart).
            guard (nowMs - t0) >= Int64(tunables.confirmDelayMs),
                  p0.distance(to: point) >= tunables.confirmMinDistancePt else {
                return .none
            }
            state.screen = .code
            state.lastDecidedCommit = nil // Undo never passes a push.
            return .pushConfirmed

        case let .selectCommit(index):
            guard index >= 0 && index < state.commitCount else { return .none }
            state.commitIndex = index
            state.scrollY = 0
            state.pane = .closed
            state.screen = .code
            return .scrollToY(0)
        }
    }
}
