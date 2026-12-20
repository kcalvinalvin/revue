import Foundation

/// Optional side-by-side split state in landscape (`>= 900 pt`).
/// Portrait and narrow screens always use clean full-screen flipping between Code and Threads
/// (no cramped bottom half-sheet or floating mini-pill).
public enum CompanionThreadMode: String, Equatable, Hashable, Sendable, CaseIterable {
    /// Standard full-screen mode (either Code or Threads occupies the full detail pane).
    case hidden
    /// Landscape / wide side-by-side split pane displaying Code on the left and Thread on the right.
    case split

    public var isSplit: Bool {
        self == .split
    }
}

/// Active target inside the Threads workspace (both full-screen and landscape split).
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

/// Pure geometry and responsive breakpoints for optional landscape split and top-bar switcher sizing.
public enum CompanionThreadLayout: Sendable {
    /// Width (pt) at or above which side-by-side Code + Thread split is offered
    /// (iPad mini portrait is 744 pt -> full-screen flip only; landscape is 1133 pt -> optional split).
    public static let splitThreshold: Double = 900.0

    /// Detail top-bar width below which the `[ Review | Threads ]` toggle automatically switches
    /// to compact icon+badge mode so titles and commit pills never get cramped (e.g. portrait with sidebar open).
    public static let compactSwitcherWidthThreshold: Double = 560.0

    public static let minSplitPaneWidth: Double = 330.0
    public static let maxSplitPaneWidth: Double = 560.0
    public static let defaultSplitWidthFraction: Double = 0.42
    public static let maxSplitWidthFraction: Double = 0.54

    public static func isSplitLayout(forWidth width: Double) -> Bool {
        width >= splitThreshold
    }

    public static func isCompactSwitcher(forWidth width: Double) -> Bool {
        width < compactSwitcherWidthThreshold
    }

    public static func splitPaneWidth(
        forTotalWidth totalWidth: Double,
        preferredWidth: Double? = nil
    ) -> Double {
        let upper = max(minSplitPaneWidth, min(maxSplitPaneWidth, totalWidth * maxSplitWidthFraction))
        let base = preferredWidth ?? min(max(totalWidth * defaultSplitWidthFraction, 360.0), 500.0)
        return min(upper, max(minSplitPaneWidth, base))
    }

    /// Exits landscape split cleanly when rotating to a narrow/portrait width `< 900 pt`.
    public static func resolveModeForWidthChange(
        currentMode: CompanionThreadMode,
        newWidth: Double
    ) -> CompanionThreadMode {
        switch currentMode {
        case .hidden:
            return .hidden
        case .split:
            return isSplitLayout(forWidth: newWidth) ? .split : .hidden
        }
    }
}

/// Pure-Swift gesture physics for seamless 1:1 interactive horizontal flipping between Code
/// (left page) and Threads (right page) via either top-bar horizontal swipe or 2-finger swipe anywhere.
public enum WorkspaceFlipPhysics: Sendable {
    public enum FlipOrigin: Equatable, Hashable, Sendable {
        /// Currently viewing Code (`Reviews` or `Files`); swiping left (`dx < 0`) pulls Threads in.
        case code
        /// Currently viewing `Threads`; swiping right (`dx > 0`) pulls Code back in.
        case threads
    }

    public enum FlipOutcome: Equatable, Hashable, Sendable {
        case stay
        case flipToThreads
        case flipToCode
    }

    /// Top-bar height band (below top safe area) eligible for 1-finger horizontal flip dragging.
    public static let topBarBandHeightPt: Double = 58.0
    /// Leading/trailing safe exclusions in the top bar so left-edge sidebar swipe & buttons never collide.
    public static let topBarLeadingExclusionPt: Double = 48.0
    public static let topBarTrailingExclusionPt: Double = 20.0

    public static let topBarMinTranslationPt: Double = 14.0
    public static let topBarMinVelocityPtPerSec: Double = 260.0
    public static let topBarHorizontalDominanceRatio: Double = 1.35

    public static let twoFingerMinTranslationPt: Double = 14.0
    public static let twoFingerMinVelocityPtPerSec: Double = 240.0
    public static let twoFingerHorizontalDominanceRatio: Double = 1.45
    /// Maximum inter-finger span change allowed before classifying the 2-finger gesture as a pinch/zoom.
    public static let twoFingerMaxPinchSpanDeltaPt: Double = 22.0
    public static let twoFingerMaxPinchToPanRatio: Double = 0.45

    /// Distance fraction or flick speed required to commit the workspace flip on release.
    public static let commitDistanceFraction: Double = 0.22
    public static let commitVelocityThresholdPtPerSec: Double = 420.0
    public static let cancelOppositeVelocityThresholdPtPerSec: Double = 320.0

    /// Returns whether a 1-finger horizontal pan starting in the top bar should begin flipping.
    public static func shouldBeginTopBarFlip(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double,
        origin: FlipOrigin,
        isSplit: Bool
    ) -> Bool {
        let travel = hypot(translationX, translationY)
        let speed = hypot(velocityX, velocityY)
        guard travel >= topBarMinTranslationPt || speed >= topBarMinVelocityPtPerSec else {
            return false
        }

        let dx = abs(translationX) >= 4.0 ? translationX : velocityX
        let dy = abs(translationX) >= 4.0 ? translationY : velocityY
        guard abs(dx) >= abs(dy) * topBarHorizontalDominanceRatio else {
            return false
        }

        return isDirectionAllowed(dx: dx, origin: origin, isSplit: isSplit)
    }

    /// Returns whether a 2-finger horizontal pan anywhere on screen should begin flipping,
    /// cleanly rejecting 2-finger pinch-to-zoom and 2-finger vertical scrolling.
    public static func shouldBeginTwoFingerFlip(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double,
        finger0DeltaX: Double,
        finger0DeltaY: Double,
        finger1DeltaX: Double,
        finger1DeltaY: Double,
        initialSpan: Double,
        currentSpan: Double,
        origin: FlipOrigin,
        isSplit: Bool
    ) -> Bool {
        let travel = hypot(translationX, translationY)
        let speed = hypot(velocityX, velocityY)
        guard travel >= twoFingerMinTranslationPt || speed >= twoFingerMinVelocityPtPerSec else {
            return false
        }

        let dx = abs(translationX) >= 4.0 ? translationX : velocityX
        let dy = abs(translationX) >= 4.0 ? translationY : velocityY
        guard abs(dx) >= abs(dy) * twoFingerHorizontalDominanceRatio else {
            return false
        }

        // Reject pinch-in / pinch-out: both fingers must move in the same horizontal direction,
        // and the inter-finger distance must stay roughly constant relative to horizontal travel.
        let spanDelta = abs(currentSpan - initialSpan)
        if spanDelta > twoFingerMaxPinchSpanDeltaPt && spanDelta > abs(dx) * twoFingerMaxPinchToPanRatio {
            return false
        }
        let f0Significant = abs(finger0DeltaX) >= 4.0
        let f1Significant = abs(finger1DeltaX) >= 4.0
        if f0Significant && f1Significant && (finger0DeltaX * finger1DeltaX < 0) {
            return false
        }
        // Reject when either finger is moving strongly vertically relative to horizontal travel.
        let maxFingerY = max(abs(finger0DeltaY), abs(finger1DeltaY))
        if maxFingerY > abs(dx) * 1.15 && maxFingerY > 18.0 {
            return false
        }

        return isDirectionAllowed(dx: dx, origin: origin, isSplit: isSplit)
    }

    /// Clamps interactive 1:1 horizontal slide offset for the active flip gesture.
    public static func clampedFlipOffset(
        translationX: Double,
        containerWidth: Double,
        origin: FlipOrigin,
        isSplit: Bool
    ) -> Double {
        let width = max(1.0, containerWidth)
        if isSplit {
            return min(width, max(-width, translationX))
        }
        switch origin {
        case .code:
            // Dragging left (negative) reveals Threads from the right; disallow positive over-drag.
            return min(0.0, max(-width, translationX))
        case .threads:
            // Dragging right (positive) reveals Code from the left; disallow negative over-drag.
            return max(0.0, min(width, translationX))
        }
    }

    /// Decides whether releasing an interactive flip drag commits the workspace transition or snaps back.
    public static func resolveFlipEnd(
        translationX: Double,
        velocityX: Double,
        containerWidth: Double,
        origin: FlipOrigin,
        isSplit: Bool
    ) -> FlipOutcome {
        let width = max(1.0, containerWidth)
        let threshold = width * commitDistanceFraction

        if isSplit {
            if translationX <= -threshold || (velocityX <= -commitVelocityThresholdPtPerSec && translationX <= -12.0) {
                if velocityX >= cancelOppositeVelocityThresholdPtPerSec {
                    return .stay
                }
                return .flipToThreads
            }
            if translationX >= threshold || (velocityX >= commitVelocityThresholdPtPerSec && translationX >= 12.0) {
                if velocityX <= -cancelOppositeVelocityThresholdPtPerSec {
                    return .stay
                }
                return .flipToCode
            }
            return .stay
        }

        switch origin {
        case .code:
            if velocityX >= cancelOppositeVelocityThresholdPtPerSec {
                return .stay
            }
            if translationX <= -threshold || (velocityX <= -commitVelocityThresholdPtPerSec && translationX <= -12.0) {
                return .flipToThreads
            }
            return .stay
        case .threads:
            if velocityX <= -cancelOppositeVelocityThresholdPtPerSec {
                return .stay
            }
            if translationX >= threshold || (velocityX >= commitVelocityThresholdPtPerSec && translationX >= 12.0) {
                return .flipToCode
            }
            return .stay
        }
    }

    private static func isDirectionAllowed(dx: Double, origin: FlipOrigin, isSplit: Bool) -> Bool {
        if isSplit {
            return abs(dx) > 0.5
        }
        switch origin {
        case .code:
            return dx < 0
        case .threads:
            return dx > 0
        }
    }
}

/// Pure-Swift sidebar visibility policy ensuring the unified sidebar stays seamlessly open when
/// tapping sidebar section tabs (`Reviews | Threads | Files`), while flipping via the top-bar
/// `[ Review | Threads ]` toggle or swipe gestures never pops an unwanted sidebar over code or chat.
public enum WorkspaceSidebarPolicy: Sendable {
    public struct State: Equatable, Hashable, Sendable {
        public var codeVisible: Bool
        public var threadsVisible: Bool

        public init(codeVisible: Bool = true, threadsVisible: Bool = false) {
            self.codeVisible = codeVisible
            self.threadsVisible = threadsVisible
        }
    }

    /// Tapping a section tab (`Reviews`, `Threads`, `Files`) *inside* the open unified sidebar
    /// keeps the sidebar pinned open in place so browsing across sections feels like one sidebar.
    public static func onSidebarTabTapped(targetIsThreads: Bool, current: State) -> State {
        var next = current
        if targetIsThreads {
            next.threadsVisible = true
        } else {
            next.codeVisible = true
        }
        return next
    }

    /// Flipping Code -> Threads via top-bar toggle or swipe gesture:
    /// when reading full-screen (`!codeVisible`), keep Threads full-screen (`threadsVisible = false`)
    /// so back-and-forth flipping stays distraction-free.
    public static func onFlipToThreads(current: State) -> State {
        var next = current
        if !current.codeVisible {
            next.threadsVisible = false
        }
        return next
    }

    /// Flipping Threads -> Code via top-bar toggle or swipe gesture:
    /// preserves the user's Code sidebar state (so having browsed Threads with sidebar open never
    /// dumps the Reviews sidebar on top of an open diff).
    public static func onFlipToCode(current: State) -> State {
        current
    }

    /// Jumping directly from a Thread's `Open Review` button always opens the code diff unobstructed.
    public static func onOpenReviewFromThread(current: State) -> State {
        var next = current
        next.codeVisible = false
        return next
    }

    /// Opening landscape side-by-side split collapses sidebars so Code and Thread get full width.
    public static func onLandscapeSplitOpened(current: State) -> State {
        State(codeVisible: false, threadsVisible: false)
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

    /// Chooses which thread to focus when flipping to Threads from a review.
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
    /// - When side-by-side split is already open, keep targeting the thread visible beside code.
    /// - Otherwise, auto-link to the current review's linked thread (falling back to a New Thread
    ///   pre-filled for this review) instead of silently pasting into a stale thread from another repo.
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
