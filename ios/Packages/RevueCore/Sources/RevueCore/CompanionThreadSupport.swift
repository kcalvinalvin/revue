import Foundation

/// Presentation state for the Option 1 Companion Thread workspace that stays
/// docked over or alongside the Code (`Reviews` / `Files`) canvas.
public enum CompanionThreadMode: String, Equatable, Hashable, Sendable, CaseIterable {
    /// Completely hidden; reopen via top-bar Thread button or right-edge swipe.
    case hidden
    /// Collapsed to a compact floating dock pill above the bottom toolbar.
    case minimized
    /// Portrait split-sheet (~55% height) keeping live scrollable code visible above.
    case half
    /// Portrait expanded sheet (~90% height) for reading long replies or switching threads.
    case expanded
    /// Landscape / wide side-by-side split pane alongside the code canvas.
    case split

    public var isPresented: Bool {
        self != .hidden
    }

    public var isExpandedSurface: Bool {
        switch self {
        case .half, .expanded, .split:
            return true
        case .hidden, .minimized:
            return false
        }
    }

    public var isOverlaySheet: Bool {
        self == .half || self == .expanded
    }
}

/// Active target inside both the Companion Thread drawer and the full Threads workspace.
public enum CompanionThreadSelection: Hashable, Equatable, Sendable {
    case newThread
    case session(String)

    public var sessionID: String? {
        if case let .session(id) = self {
            return id
        }
        return nil
    }
}

/// Lightweight snapshot of the code review (or git repo) currently open in the Code workspace.
public struct ReviewContextSnapshot: Equatable, Hashable, Sendable {
    public let reviewId: String
    public let repoName: String
    public let repoPath: String
    public let branch: String
    public let baseRef: String

    public init(
        reviewId: String,
        repoName: String,
        repoPath: String,
        branch: String,
        baseRef: String = ""
    ) {
        self.reviewId = reviewId
        self.repoName = repoName
        self.repoPath = repoPath
        self.branch = branch
        self.baseRef = baseRef
    }

    public init(summary: ReviewSummary) {
        self.reviewId = summary.id
        self.repoName = summary.repoName
        self.repoPath = summary.repoPath
        self.branch = summary.branch
        self.baseRef = summary.baseRef
    }
}

/// Pure geometry, responsive breakpoints, and sheet detent physics for the Companion Thread UI.
public enum CompanionThreadLayout: Sendable {
    /// Width (pt) at or above which the Companion Thread docks side-by-side in landscape
    /// (iPad mini portrait is 756 pt -> overlay sheet; landscape is 1158 pt -> side-by-side split).
    public static let splitThreshold: Double = 900.0

    public static let minSplitPaneWidth: Double = 330.0
    public static let maxSplitPaneWidth: Double = 560.0
    public static let defaultSplitWidthFraction: Double = 0.41
    public static let maxSplitWidthFraction: Double = 0.54

    public static let halfSheetHeightFraction: Double = 0.55
    public static let minHalfSheetHeight: Double = 340.0
    public static let minVisibleCodeAboveHalfSheet: Double = 180.0
    public static let expandedTopClearance: Double = 52.0
    public static let minInteractiveSheetHeight: Double = 96.0

    public static let flickDownVelocityThreshold: Double = 520.0
    public static let flickUpVelocityThreshold: Double = -520.0
    public static let fullDismissDragThresholdFromExpanded: Double = 260.0

    public static func isSplitLayout(forWidth width: Double) -> Bool {
        width >= splitThreshold
    }

    public static func defaultOpenMode(forWidth width: Double) -> CompanionThreadMode {
        isSplitLayout(forWidth: width) ? .split : .half
    }

    public static func splitPaneWidth(
        forTotalWidth totalWidth: Double,
        preferredWidth: Double? = nil
    ) -> Double {
        let upper = max(minSplitPaneWidth, min(maxSplitPaneWidth, totalWidth * maxSplitWidthFraction))
        let base = preferredWidth ?? min(max(totalWidth * defaultSplitWidthFraction, 360.0), 500.0)
        return min(upper, max(minSplitPaneWidth, base))
    }

    public static func sheetHeight(
        forContainerHeight containerHeight: Double,
        mode: CompanionThreadMode
    ) -> Double {
        guard containerHeight > 0 else { return 0 }
        let safeCap = max(220.0, containerHeight - 24.0)
        switch mode {
        case .half:
            let preferred = max(minHalfSheetHeight, containerHeight * halfSheetHeightFraction)
            if containerHeight >= minHalfSheetHeight + minVisibleCodeAboveHalfSheet {
                let leavingCode = containerHeight - minVisibleCodeAboveHalfSheet
                return min(safeCap, min(preferred, leavingCode))
            }
            return min(safeCap, preferred)
        case .expanded:
            let expanded = max(minHalfSheetHeight, containerHeight - expandedTopClearance)
            return min(safeCap, expanded)
        case .hidden, .minimized, .split:
            return 0
        }
    }

    public static func clampedInteractiveSheetHeight(
        baseHeight: Double,
        dragTranslationY: Double,
        containerHeight: Double
    ) -> Double {
        let maxH = sheetHeight(forContainerHeight: containerHeight, mode: .expanded)
        let candidate = baseHeight - dragTranslationY
        return min(maxH, max(minInteractiveSheetHeight, candidate))
    }

    /// Resolves the target portrait detent when the user releases the sheet drag handle.
    public static func resolveSheetDragEnd(
        currentMode: CompanionThreadMode,
        dragTranslationY: Double,
        velocityY: Double,
        containerHeight: Double
    ) -> CompanionThreadMode {
        let halfH = sheetHeight(forContainerHeight: containerHeight, mode: .half)
        let expandedH = sheetHeight(forContainerHeight: containerHeight, mode: .expanded)
        let baseH = sheetHeight(forContainerHeight: containerHeight, mode: currentMode)

        if velocityY >= flickDownVelocityThreshold {
            if currentMode == .expanded && dragTranslationY < fullDismissDragThresholdFromExpanded {
                return .half
            }
            return .minimized
        }
        if velocityY <= flickUpVelocityThreshold {
            return .expanded
        }

        let projectedHeight = baseH - dragTranslationY
        let minimizeBoundary = halfH * 0.62
        let expandBoundary = (halfH + expandedH) * 0.52

        if projectedHeight < minimizeBoundary {
            return .minimized
        }
        if projectedHeight >= expandBoundary {
            return .expanded
        }
        return .half
    }

    /// Adapts an active Companion mode cleanly when rotating between portrait and landscape.
    public static func resolveModeForWidthChange(
        currentMode: CompanionThreadMode,
        newWidth: Double
    ) -> CompanionThreadMode {
        switch currentMode {
        case .hidden, .minimized:
            return currentMode
        case .half, .expanded:
            return isSplitLayout(forWidth: newWidth) ? .split : currentMode
        case .split:
            return isSplitLayout(forWidth: newWidth) ? .split : .half
        }
    }

    /// Mirror of `SidebarSwipePhysics.shouldBeginEdgeOpenPan` for right-edge swipe-to-open
    /// (inward motion has negative `dx`).
    public static func shouldBeginRightEdgeOpenPan(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double
    ) -> Bool {
        let travel = hypot(translationX, translationY)
        let speed = hypot(velocityX, velocityY)
        let dx: Double
        let dy: Double
        if travel >= SidebarSwipePhysics.directionTranslationMinDistancePt {
            dx = translationX
            dy = translationY
        } else if speed >= SidebarSwipePhysics.directionVelocityMinSpeedPtPerSec {
            dx = velocityX
            dy = velocityY
        } else {
            dx = translationX
            dy = translationY
        }
        if hypot(dx, dy) < 1.0 {
            return true
        }
        guard dx < 0 else { return false }
        return abs(dx) >= abs(dy) * SidebarSwipePhysics.edgeOpenHorizontalDominanceRatio
    }
}

/// Links open Reviews to matching Threads and formats inline code quotes for thread prompts.
public enum ThreadReviewLinker: Sendable {
    public static func normalizePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 1 else { return trimmed }
        var result = trimmed
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    /// Returns all work sessions matching the given open review, ordered by match strength
    /// (`reviewId` match > worktree path match > repo+branch match), then active/queued/recent.
    public static func linkedSessions(
        for context: ReviewContextSnapshot?,
        in sessions: [WorkSession]
    ) -> [WorkSession] {
        guard let context else { return [] }
        let reviewID = context.reviewId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normReviewPath = normalizePath(context.repoPath)
        let reviewBranch = context.branch.trimmingCharacters(in: .whitespacesAndNewlines)

        let scored: [(tier: Int, session: WorkSession)] = sessions.compactMap { sess in
            if !reviewID.isEmpty, let sRevID = sess.reviewId, !sRevID.isEmpty, sRevID == reviewID {
                return (0, sess)
            }
            if !normReviewPath.isEmpty, let wt = sess.worktreePath, !wt.isEmpty,
               normalizePath(wt) == normReviewPath {
                return (1, sess)
            }
            if !normReviewPath.isEmpty && !reviewBranch.isEmpty,
               normalizePath(sess.repoPath) == normReviewPath,
               let sBranch = sess.branch, sBranch == reviewBranch {
                return (2, sess)
            }
            return nil
        }

        return scored.sorted { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            let la = activityRank(lhs.session)
            let ra = activityRank(rhs.session)
            if la != ra { return la < ra }
            if lhs.session.settled != rhs.session.settled {
                return !lhs.session.settled && rhs.session.settled
            }
            if lhs.session.updatedAt != rhs.session.updatedAt {
                return lhs.session.updatedAt > rhs.session.updatedAt
            }
            return lhs.session.id < rhs.session.id
        }.map(\.session)
    }

    public static func preferredLinkedSession(
        for context: ReviewContextSnapshot?,
        in sessions: [WorkSession]
    ) -> WorkSession? {
        linkedSessions(for: context, in: sessions).first
    }

    /// Chooses which thread to focus when opening the Companion Thread drawer over a review.
    /// Never clobbers an unsent New Thread draft or an explicit manual selection made during
    /// the current review, while automatically surfacing the linked branch thread on fresh opens.
    public static func recommendedSelectionOnOpen(
        currentSelection: CompanionThreadSelection,
        hasManualOverrideForCurrentReview: Bool,
        activeReview: ReviewContextSnapshot?,
        sessions: [WorkSession],
        hasUnsentNewThreadDraft: Bool
    ) -> CompanionThreadSelection {
        if hasUnsentNewThreadDraft && currentSelection == .newThread {
            return .newThread
        }
        if hasManualOverrideForCurrentReview {
            if case let .session(sid) = currentSelection,
               sessions.contains(where: { $0.id == sid }) {
                return currentSelection
            }
            if currentSelection == .newThread {
                return .newThread
            }
        }
        if let linked = preferredLinkedSession(for: activeReview, in: sessions) {
            return .session(linked.id)
        }
        if case let .session(sid) = currentSelection,
           sessions.contains(where: { $0.id == sid }) {
            return currentSelection
        }
        if let active = sessions.first(where: \.isActivelyRunning)
            ?? sessions.first(where: { !$0.settled })
            ?? sessions.first {
            return .session(active.id)
        }
        return .newThread
    }

    /// Chooses which thread receives a `Quote` from the Code Peek card:
    /// - When the Companion Thread is already open or minimized, keep targeting the thread the user
    ///   is actively working in (`currentSelection`).
    /// - When the Companion Thread is hidden, auto-link to the current review's linked thread
    ///   (falling back to a New Thread pre-filled for this review) instead of silently pasting
    ///   into a stale thread from a different repo.
    public static func resolveQuoteTarget(
        currentSelection: CompanionThreadSelection,
        isCompanionPresented: Bool,
        hasManualOverrideForCurrentReview: Bool,
        activeReview: ReviewContextSnapshot?,
        sessions: [WorkSession],
        hasUnsentNewThreadDraft: Bool
    ) -> CompanionThreadSelection {
        if isCompanionPresented {
            switch currentSelection {
            case let .session(sid) where sessions.contains(where: { $0.id == sid }):
                return .session(sid)
            case .newThread:
                return .newThread
            default:
                break
            }
        }
        if hasUnsentNewThreadDraft && currentSelection == .newThread {
            return .newThread
        }
        if hasManualOverrideForCurrentReview {
            if case let .session(sid) = currentSelection,
               sessions.contains(where: { $0.id == sid }) {
                return currentSelection
            }
            if currentSelection == .newThread {
                return .newThread
            }
        }
        if let linked = preferredLinkedSession(for: activeReview, in: sessions) {
            return .session(linked.id)
        }
        return .newThread
    }

    /// Formats a compact, unambiguous inline code reference to paste into a thread composer.
    public static func formatCodeQuote(
        filePath: String,
        line: Int?,
        symbol: String?
    ) -> String {
        let cleanPath = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSymbol = symbol?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let location: String
        if !cleanPath.isEmpty {
            if let line, line > 0 {
                location = "`\(cleanPath):\(line)`"
            } else {
                location = "`\(cleanPath)`"
            }
        } else {
            location = ""
        }

        if !location.isEmpty && !cleanSymbol.isEmpty {
            return "\(location) (`\(cleanSymbol)`)"
        }
        if !location.isEmpty {
            return location
        }
        if !cleanSymbol.isEmpty {
            return "`\(cleanSymbol)`"
        }
        return ""
    }

    /// Appends a formatted code quote onto an existing prompt draft cleanly.
    public static func appendCodeQuote(_ quote: String, to existingDraft: String) -> String {
        let cleanQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuote.isEmpty else { return existingDraft }
        if existingDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(cleanQuote) "
        }
        if let last = existingDraft.last, last.isWhitespace || last.isNewline {
            return existingDraft + "\(cleanQuote) "
        }
        return existingDraft + " \(cleanQuote) "
    }

    private static func activityRank(_ session: WorkSession) -> Int {
        if session.isActivelyRunning { return 0 }
        if session.isQueued { return 1 }
        return 2
    }
}

/// Lossless switching policy when jumping from a Thread (or Files) to a Review.
/// Ensures an already-open review is never torn down and recreated.
public enum CompanionReviewSwitchPolicy: Sendable {
    public enum ReviewSwitchAction: Equatable, Sendable {
        /// The requested review is already mounted; keep the existing view controller intact
        /// (preserving scroll offset, dive stack, compare mode, and peek card) and refresh silently.
        case keepMountedAndRefresh
        /// The requested review is already in the local reviews list; switch immediately with zero
        /// network delay and refresh in the background.
        case selectImmediatelyThenRefresh(String)
        /// Review is not in the local list yet (e.g. freshly created worktree); fetch first, then select.
        case fetchThenSelect
    }

    public static func action(
        requestedReviewID: String,
        activeReviewID: String?,
        availableReviewIDs: [String]
    ) -> ReviewSwitchAction {
        if let activeReviewID, activeReviewID == requestedReviewID {
            return .keepMountedAndRefresh
        }
        if availableReviewIDs.contains(requestedReviewID) {
            return .selectImmediatelyThenRefresh(requestedReviewID)
        }
        return .fetchThenSelect
    }
}
