import RevueCore
import SwiftUI
import UIKit

private struct DiveFrame: Sendable {
    let title: String
    let filePath: String
    let sha: String
    let fileContent: FileContent
    let savedScrollY: Double
}

private struct FileCacheKey: Hashable, Sendable {
    let sha: String
    let path: String
}

private struct ContextGapLoadingKey: Hashable, Sendable {
    let scopeKey: String
    let target: ContextGapTarget
}

private struct ActiveDiffContext: Sendable {
    let scopeKey: String
    let rawCommit: Commit
    let fileSHA: String
    let markExpandedNonAnswerable: Bool
}

private struct ToolbarChipSignature: Equatable, Sendable {
    let title: String?
    let symbol: String
    let bgKey: UInt64
    let fgKey: UInt64
    let bold: Bool
}

private struct SubBarButtonSignature: Equatable, Sendable {
    let title: String?
    let symbol: String?
    let imagePadding: CGFloat
    let bgKey: UInt64
    let fgKey: UInt64
    let truncateMiddle: Bool
}

private struct TopPushSignature: Equatable, Sendable {
    let isHidden: Bool
    let title: String?
    let symbol: String?
    let bgKey: UInt64
    let fgKey: UInt64
}

private struct StepperSignature: Equatable, Sendable {
    let title: String
    let symbol: String?
    let fgKey: UInt64
}

struct EmbeddedQueueMenuItem: Equatable, Sendable {
    let id: String
    let position: Int
    let repoName: String
    let branch: String
    let isCurrent: Bool
    let hasActiveAgents: Bool
}

/// Full-screen or split-pane embedded native iPadOS code review reader:
/// - Recycled opaque Core Text CodeCanvasView spanning full width by default
/// - Unified top bar + slide-over Commits & Files Navigator drawer + contextual Dive/Compare sub-bar
/// - Stable 3-zone docked bottom toolbar (Commit stepper, Files/Whole/Compare, Edits + optional Yes/No)
/// - Self-contained LSP Peek card with embedded action bar + live agent commit editing
/// - Optional one-handed thumb paging rail & reading guide line toggled in `Aa` Display settings
@MainActor
final class ReviewShellViewController: UIViewController, CodeCanvasDelegate, UIGestureRecognizerDelegate {
    private let target: SelectedReviewTarget
    private let api: RevueAPIClient
    private let onDismissToInbox: (@MainActor () -> Void)?
    private let embeddedInSplitView: Bool
    private var isSplitSidebarVisible: Bool
    private var isEmbeddedTabActive: Bool
    private var isVisibleOnScreen: Bool
    private var onToggleSplitSidebar: (@MainActor () -> Void)?
    private var onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)?
    private var onSelectReviewById: (@MainActor (String) -> Void)?
    private var onNextInQueue: (@MainActor () -> Void)?
    private var onMarkDoneAndNext: (@MainActor () -> Void)?
    private var onReviewMutated: (@MainActor () -> Void)?
    private var companionThreadMode: CompanionThreadMode = .hidden
    private var canLandscapeSplit: Bool = false
    private var hasLinkedThread: Bool = false
    private var hasUnsentThreadDraft: Bool = false
    private var onFlipToCode: (@MainActor () -> Void)?
    private var onFlipToThreads: (@MainActor () -> Void)?
    private var onToggleLandscapeSplit: (@MainActor () -> Void)?
    private var onOpenNewThreadHere: (@MainActor () -> Void)?
    private var onQuoteInThread: (@MainActor (String) -> Void)?
    private var embeddedQueueItems: [EmbeddedQueueMenuItem] = []
    private var queueBadgeCount: Int = 0
    private var appliedPreferencesVersion: Int = 0
    private var appliedObservedServerSummaryVersion: Int = 0
    private var appliedManualRefreshVersion: Int = 0
    private var lastQueueMenuSignature: String = ""
    private var lastTopFlipSignature: String = ""

    private var liveReviewID: String?
    private var liveDetail: ReviewDetail?
    private var fixture: ReviewFixture?
    private var preferences: ReaderPreferences
    private var serverTunables: Tunables = .default
    private var tunables: Tunables
    private var state: ReviewState
    private var displayMap: DisplayMap?
    private var layoutMetrics: LayoutMetrics

    // Stage 2 navigation & live LSP state
    private var diveStack: [DiveFrame] = []
    private var savedDiffScrollY: Double = 0
    private var activeComparison: CompareSessionState?
    private var compareTask: Task<Void, Never>?
    private var compareRequestToken: Int = 0
    private var lastScrolledStepperIndex: Int?
    private var currentPeek: PeekResponse?
    private var isLoadingPeek = false
    private var peekTask: Task<Void, Never>?
    private var currentRefs: ReferencesResponse?
    private var currentRefIndex: Int = 0
    private var showingRefsInPane = false
    private var lastPeekContentKey: String = ""
    private var lastPeekRenderSignature: String = ""

    // Stage 3 line comments, read-only AI questions, & live agent commit editing state
    private var availableBackends: [AgentBackendInfo] = []
    private var defaultAgentBackend: String = "agy"
    private var reviewComments: [LineComment] = []
    private var recentEditJobs: [AgentEditJob] = []
    private var trackedInFlightEditIDs: Set<String> = []
    private var handledTerminalEditJobStates: [String: String] = [:]
    private var bannerJob: AgentEditJob?
    private var bannerDismissedJobID: String?
    private var editPollTask: Task<Void, Never>?
    private var reviewQuestions: [AgentQuestion] = []
    private var bannerQuestion: AgentQuestion?
    private var bannerDismissedQuestionID: String?
    private var pollingQuestionID: String?
    private var questionPollTask: Task<Void, Never>?
    private var pendingRestoreCommitSha: String?
    private var pendingRestoreQuestionId: String?
    private var openQuestionSheetID: String?
    private var activeQuestionSheetBridge: QuestionSheetLiveBridge?
    private var foregroundSyncState = AppForegroundSyncState(isForeground: true)
    private var foregroundSyncTask: Task<Void, Never>?
    private var foregroundSyncToken: Int = 0
    private var manualRefreshTask: Task<Void, Never>?
    private var manualRefreshToken: Int = 0
    private var reviewReloadToken: Int = 0
    private var isLoadingInitialLiveReview: Bool = false
    private var isManualReviewRefreshInFlight: Bool = false
    private var focusingEditReloadCount: Int = 0
    private var pendingObservedServerSummary: ReviewSummary?

    // Inline diff hunk context expansion state (memory-only, per scope)
    private var displayedEffectiveScopeKey: String?
    private var displayedEffectiveCommit: Commit?
    private var fileLinesCache: [FileCacheKey: CachedFileLines] = [:]
    private var contextExpansionsByScope: [String: [Int: FileContextExpansionState]] = [:]
    private var loadingContextGaps: Set<ContextGapLoadingKey> = []

    // Chrome containers
    private let topBar = UIView()
    private let topBarDivider = UIView()
    private let inboxButton = UIButton(type: .system)
    private let splitSidebarButton = UIButton(type: .system)
    private let workspaceFlipPill = UIView()
    private let flipCodeButton = UIButton(type: .system)
    private let flipThreadsButton = UIButton(type: .system)
    private let flipThreadsDot = UIView()
    private let navigatorButton = UIButton(type: .system)
    private let commitTitleControl = UIControl()
    private let commitStatusDot = UIView()
    private let scopeLabel = UILabel()
    private let commitTitleChevron = UIImageView()
    private let topPushButton = UIButton(type: .system)
    private let topRefreshButton = UIButton(type: .system)
    private let topRefreshSpinner = UIActivityIndicatorView(style: .medium)
    private let topSplitButton = UIButton(type: .system)
    private let textSizeButton = UIButton(type: .system)

    // Contextual sub-bar (visible only in Dive / Whole-File or Compare Mode)
    private let contextSubBar = UIView()
    private let contextSubBarDivider = UIView()
    private let diveBackButton = UIButton(type: .system)
    private let diveDiffButton = UIButton(type: .system)
    private let divePathLabel = UILabel()
    private let compareModeControl = UISegmentedControl()
    private let compareDetailControl = UISegmentedControl(items: ["Interdiff", "Full"])
    private let compareMethodButton = UIButton(type: .system)
    private let compareTargetButton = UIButton(type: .system)
    private let compareDoneButton = UIButton(type: .system)
    private var compareModeOrder: [CompareViewMode] = []
    private var compareModeSignature: String = ""
    private var shouldShowCompareDetailControl = false
    private var shouldShowCompareMethodButton = false

    // Optional one-handed thumb paging rail (hidden by default; toggleable in Aa Display popover)
    private let railView = UIView()
    private let railDivider = UIView()
    private let mapButton = UIButton(type: .system)
    private let prevButton = UIButton(type: .system)
    private let backButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)

    private let codeCanvas = CodeCanvasView()

    // Draft B: Native docked 3-zone bottom toolbar (never morphs on Peek / Compare)
    private let stripView = UIView()
    private let stripDivider = UIView()
    private let commitStepperBox = UIView()
    private let prevCommitToolbarBtn = UIButton(type: .system)
    private let commitCounterToolbarBtn = UIButton(type: .system)
    private let nextCommitToolbarBtn = UIButton(type: .system)
    private let centerToolsStack = UIStackView()
    private let filesToolbarBtn = UIButton(type: .system)
    private let wholeFileToolbarBtn = UIButton(type: .system)
    private let compareToolbarBtn = UIButton(type: .system)
    private let rightToolsStack = UIStackView()
    private let askToolbarBtn = UIButton(type: .system)
    private let editsToolbarBtn = UIButton(type: .system)
    private let rejectToolbarBtn = UIButton(type: .system)
    private let approveToolbarBtn = UIButton(type: .system)
    private let pushToolbarBtn = UIButton(type: .system)

    // Self-contained Peek card (actions live directly in the card footer)
    private let peekPane = UIView()
    private let peekHeadButton = UIButton(type: .system)
    private let peekTextSizeBox = UIView()
    private let peekTextSizeDecreaseButton = UIButton(type: .system)
    private let peekTextSizeSep1 = UIView()
    private let peekTextSizeValueButton = UIButton(type: .system)
    private let peekTextSizeSep2 = UIView()
    private let peekTextSizeIncreaseButton = UIButton(type: .system)
    private let peekCloseButton = UIButton(type: .system)
    private let peekSourceLabel = UILabel()
    private let peekBodyText = UITextView()
    private let peekActionDivider = UIView()
    private let peekActionScroll = UIScrollView()
    private let peekActionStack = UIStackView()
    private var peekPinchGesture: UIPinchGestureRecognizer?
    private var cumulativePeekPinchScale: CGFloat = 1.0

    // Slide-over Navigator drawer (Commits + Files)
    private let navigatorBackdrop = UIView()
    private let navigatorContainer = UIView()
    private var navigatorHostVC: UIHostingController<ReviewNavigatorView>?
    private var isNavigatorOpen = false {
        didSet {
            navigatorClosePanGesture?.isEnabled = isNavigatorOpen
        }
    }
    private var navigatorActiveTab: NavigatorTab = .commits
    private var leftEdgePanGesture: UIScreenEdgePanGestureRecognizer?
    private var navigatorClosePanGesture: UIPanGestureRecognizer?
    private weak var lastNavigatorPanTouchView: UIView?
    private var isDraggingNavigatorClose = false
    private var navigatorCloseDragOffset: CGFloat = 0

    // Transient Undo toast above bottom toolbar
    private let undoToastView = UIView()
    private let undoToastLabel = UILabel()
    private let undoToastButton = UIButton(type: .system)
    private var undoToastTask: Task<Void, Never>?

    private let decisionCard = UIView()
    private let decisionTitleLabel = UILabel()
    private let decisionStatsLabel = UILabel()
    private let yesButton = UIButton(type: .system)
    private let noButton = UIButton(type: .system)
    private let backToCodeButton = UIButton(type: .system)

    private let pushCard = UIView()
    private let pushTitleLabel = UILabel()
    private let pushStartButton = UIButton(type: .system)
    private let pushConfirmButton = UIButton(type: .system)
    private let pushStatusLabel = UILabel()
    private let pushBackToCodeButton = UIButton(type: .system)

    private let loadingOverlay = UIActivityIndicatorView(style: .large)

    // Compact live agent edit banner (hidden when idle)
    private let agentBanner = UIView()
    private let agentSpinner = UIActivityIndicatorView(style: .medium)
    private let agentBannerLabel = UILabel()
    private let agentPrimaryBtn = UIButton(type: .system)
    private let agentSecondaryBtn = UIButton(type: .system)
    private let agentDismissBtn = UIButton(type: .system)

    // A17 Edge Gesture Audit overlay
    private var edgeAuditEnabled = false
    private let edgeAuditBanner = UILabel()
    private var edgeTouchLog: [String] = []

    private var railKeyDownAt: [ObjectIdentifier: CFTimeInterval] = [:]

    // Layout & chrome deduplication caches to prevent viewDidLayoutSubviews feedback loops
    private var hasAppliedInitialLayout = false
    private var needsFrameRelayout = false
    private var lastLayoutBoundsSize: CGSize = .zero
    private var lastLayoutSafeArea: UIEdgeInsets = .zero
    private var toolbarChipSignatures: [ObjectIdentifier: ToolbarChipSignature] = [:]
    private var subBarButtonSignatures: [ObjectIdentifier: SubBarButtonSignature] = [:]
    private var lastTopPushSignature: TopPushSignature?
    private var lastStepperSignature: StepperSignature?
    private var lastNextRailTitle: String?
    private var lastPeekActionSignature: String = ""
    private var lastBottomToolbarWidth: CGFloat = -1
    private var lastBottomToolbarVisibilityMask: Int = -1
    private var lastContextSubBarSignature: String = ""
    private var lastCompareMethodMenuSignature: String = ""
    private var lastAgentBannerSignature: String = ""

    init(
        target: SelectedReviewTarget = .bundledBTCD,
        serverURL: String? = nil,
        restoreCommitSha: String? = nil,
        restoreQuestionId: String? = nil,
        embeddedInSplitView: Bool = false,
        isSplitSidebarVisible: Bool = false,
        isTabActive: Bool = true,
        isVisibleOnScreen: Bool = true,
        queueItems: [EmbeddedQueueMenuItem] = [],
        queueBadgeCount: Int = 0,
        companionThreadMode: CompanionThreadMode = .hidden,
        canLandscapeSplit: Bool = false,
        hasLinkedThread: Bool = false,
        hasUnsentThreadDraft: Bool = false,
        preferencesVersion: Int = 0,
        observedServerSummaryVersion: Int = 0,
        manualRefreshVersion: Int = 0,
        onToggleSplitSidebar: (@MainActor () -> Void)? = nil,
        onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)? = nil,
        onFlipToCode: (@MainActor () -> Void)? = nil,
        onFlipToThreads: (@MainActor () -> Void)? = nil,
        onToggleLandscapeSplit: (@MainActor () -> Void)? = nil,
        onOpenNewThreadHere: (@MainActor () -> Void)? = nil,
        onQuoteInThread: (@MainActor (String) -> Void)? = nil,
        onSelectReviewById: (@MainActor (String) -> Void)? = nil,
        onNextInQueue: (@MainActor () -> Void)? = nil,
        onMarkDoneAndNext: (@MainActor () -> Void)? = nil,
        onReviewMutated: (@MainActor () -> Void)? = nil,
        onDismissToInbox: (@MainActor () -> Void)? = nil
    ) {
        let loadedPreferences = ReaderPreferencesStore.load()
        let initialTunables = loadedPreferences.applying(to: .default)
        self.target = target
        self.api = RevueAPIClient(baseURLString: serverURL)
        self.pendingRestoreCommitSha = restoreCommitSha
        self.pendingRestoreQuestionId = restoreQuestionId
        self.embeddedInSplitView = embeddedInSplitView
        self.isSplitSidebarVisible = isSplitSidebarVisible
        self.isEmbeddedTabActive = isTabActive
        self.isVisibleOnScreen = isVisibleOnScreen
        self.embeddedQueueItems = queueItems
        self.queueBadgeCount = queueBadgeCount
        self.companionThreadMode = companionThreadMode
        self.canLandscapeSplit = canLandscapeSplit
        self.hasLinkedThread = hasLinkedThread
        self.hasUnsentThreadDraft = hasUnsentThreadDraft
        self.appliedPreferencesVersion = preferencesVersion
        self.appliedObservedServerSummaryVersion = observedServerSummaryVersion
        self.appliedManualRefreshVersion = manualRefreshVersion
        self.onToggleSplitSidebar = onToggleSplitSidebar
        self.onSelectWorkspaceTab = onSelectWorkspaceTab
        self.onFlipToCode = onFlipToCode
        self.onFlipToThreads = onFlipToThreads
        self.onToggleLandscapeSplit = onToggleLandscapeSplit
        self.onOpenNewThreadHere = onOpenNewThreadHere
        self.onQuoteInThread = onQuoteInThread
        self.onSelectReviewById = onSelectReviewById
        self.onNextInQueue = onNextInQueue
        self.onMarkDoneAndNext = onMarkDoneAndNext
        self.onReviewMutated = onReviewMutated
        self.onDismissToInbox = onDismissToInbox
        self.preferences = loadedPreferences
        self.tunables = initialTunables
        self.state = ReviewState(commitCount: 1, tunables: initialTunables)
        self.layoutMetrics = LayoutMetrics.compute(
            sceneWidth: 756,
            sceneHeight: 1158,
            tunables: initialTunables,
            safeAreaTop: embeddedInSplitView ? 0 : 24,
            safeAreaBottom: embeddedInSplitView ? 0 : 20,
            topBarHeight: embeddedInSplitView ? 52 : 46,
            subBarHeight: 0,
            bottomBarHeight: 52,
            showRail: loadedPreferences.showThumbRail,
            fullWidthBars: true
        )
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        let loadedPreferences = ReaderPreferencesStore.load()
        let initialTunables = loadedPreferences.applying(to: .default)
        self.target = .bundledBTCD
        self.api = RevueAPIClient()
        self.embeddedInSplitView = false
        self.isSplitSidebarVisible = false
        self.isEmbeddedTabActive = true
        self.isVisibleOnScreen = true
        self.onDismissToInbox = nil
        self.preferences = loadedPreferences
        self.tunables = initialTunables
        self.state = ReviewState(commitCount: 1, tunables: initialTunables)
        self.layoutMetrics = LayoutMetrics.compute(
            sceneWidth: 756,
            sceneHeight: 1158,
            tunables: initialTunables,
            safeAreaTop: 24,
            safeAreaBottom: 20,
            topBarHeight: 46,
            subBarHeight: 0,
            bottomBarHeight: 52,
            showRail: loadedPreferences.showThumbRail,
            fullWidthBars: true
        )
        super.init(nibName: nil, bundle: nil)
    }

    // MARK: - iPadOS 27 System Edge Gesture Deferral (A17)
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    private func expectedSubBarHeight() -> Double {
        (!diveStack.isEmpty || activeComparison != nil) ? 44.0 : 0.0
    }

    private func computeCurrentLayoutMetrics(width: Double, height: Double) -> LayoutMetrics {
        let topSafe = embeddedInSplitView
            ? Double(view.safeAreaInsets.top)
            : max(20.0, Double(view.safeAreaInsets.top))
        let bottomSafe = Double(view.safeAreaInsets.bottom)
        return LayoutMetrics.compute(
            sceneWidth: width,
            sceneHeight: height,
            tunables: tunables,
            safeAreaTop: topSafe,
            safeAreaBottom: bottomSafe,
            topBarHeight: embeddedInSplitView ? 52.0 : 46.0,
            subBarHeight: expectedSubBarHeight(),
            bottomBarHeight: 52.0,
            showRail: preferences.showThumbRail,
            fullWidthBars: true
        )
    }

    /// Updates split-pane sidebar highlight, tab visibility polling, long-press Review Queue
    /// quick-switch menu, and live preferences when hosted inside the Reviews split workspace.
    func syncEmbeddedSplitState(
        isSidebarVisible: Bool,
        isTabActive: Bool,
        isVisibleOnScreen: Bool = true,
        queueItems: [EmbeddedQueueMenuItem],
        queueBadgeCount: Int = 0,
        companionThreadMode: CompanionThreadMode = .hidden,
        canLandscapeSplit: Bool = false,
        hasLinkedThread: Bool = false,
        hasUnsentThreadDraft: Bool = false,
        preferencesVersion: Int,
        observedServerSummary: ReviewSummary? = nil,
        observedServerSummaryVersion: Int = 0,
        manualRefreshVersion: Int = 0,
        onToggleSidebar: (@MainActor () -> Void)?,
        onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)? = nil,
        onFlipToCode: (@MainActor () -> Void)? = nil,
        onFlipToThreads: (@MainActor () -> Void)? = nil,
        onToggleLandscapeSplit: (@MainActor () -> Void)? = nil,
        onOpenNewThreadHere: (@MainActor () -> Void)? = nil,
        onQuoteInThread: (@MainActor (String) -> Void)? = nil,
        onSelectReviewById: (@MainActor (String) -> Void)?,
        onNextInQueue: (@MainActor () -> Void)?,
        onMarkDoneAndNext: (@MainActor () -> Void)?,
        onReviewMutated: (@MainActor () -> Void)?
    ) {
        let workspaceChanged = (self.onSelectWorkspaceTab == nil) != (onSelectWorkspaceTab == nil)
        let flipChanged = (self.companionThreadMode != companionThreadMode)
            || (self.canLandscapeSplit != canLandscapeSplit)
            || (self.hasLinkedThread != hasLinkedThread)
            || (self.hasUnsentThreadDraft != hasUnsentThreadDraft)
            || ((self.onFlipToThreads == nil) != (onFlipToThreads == nil))
            || ((self.onToggleLandscapeSplit == nil) != (onToggleLandscapeSplit == nil))
            || ((self.onOpenNewThreadHere == nil) != (onOpenNewThreadHere == nil))
            || (self.queueBadgeCount != queueBadgeCount)
        let quoteAvailabilityChanged = (self.onQuoteInThread == nil) != (onQuoteInThread == nil)
        self.onToggleSplitSidebar = onToggleSidebar
        self.onSelectWorkspaceTab = onSelectWorkspaceTab
        self.onFlipToCode = onFlipToCode
        self.onFlipToThreads = onFlipToThreads
        self.onToggleLandscapeSplit = onToggleLandscapeSplit
        self.onOpenNewThreadHere = onOpenNewThreadHere
        self.onQuoteInThread = onQuoteInThread
        self.onSelectReviewById = onSelectReviewById
        self.onNextInQueue = onNextInQueue
        self.onMarkDoneAndNext = onMarkDoneAndNext
        self.onReviewMutated = onReviewMutated
        self.companionThreadMode = companionThreadMode
        self.canLandscapeSplit = canLandscapeSplit
        self.hasLinkedThread = hasLinkedThread
        self.hasUnsentThreadDraft = hasUnsentThreadDraft

        if self.isSplitSidebarVisible != isSidebarVisible {
            self.isSplitSidebarVisible = isSidebarVisible
            updateSplitSidebarButtonAppearance()
        }
        if self.isVisibleOnScreen != isVisibleOnScreen {
            self.isVisibleOnScreen = isVisibleOnScreen
            if isViewLoaded && embeddedInSplitView {
                view.isHidden = !isVisibleOnScreen
            }
        }
        if self.isEmbeddedTabActive != isTabActive {
            self.isEmbeddedTabActive = isTabActive
            if isViewLoaded && embeddedInSplitView {
                view.isHidden = !self.isVisibleOnScreen
                view.isUserInteractionEnabled = isTabActive
            }
            if isTabActive {
                if isViewLoaded {
                    requestFrameRelayout()
                }
                if isViewLoaded && liveReviewID != nil && !isLoadingInitialLiveReview {
                    scheduleForegroundSync()
                }
            } else {
                editPollTask?.cancel()
                editPollTask = nil
                questionPollTask?.cancel()
                questionPollTask = nil
                pollingQuestionID = nil
                foregroundSyncToken += 1
                foregroundSyncTask?.cancel()
                foregroundSyncTask = nil
                manualRefreshToken += 1
                manualRefreshTask?.cancel()
                manualRefreshTask = nil
                pendingObservedServerSummary = nil
                setManualRefreshInFlight(false)
            }
        }
        let queueChanged = (self.embeddedQueueItems != queueItems)
            || (self.queueBadgeCount != queueBadgeCount)
            || workspaceChanged
        self.embeddedQueueItems = queueItems
        self.queueBadgeCount = queueBadgeCount
        if queueChanged || lastQueueMenuSignature.isEmpty {
            updateSplitSidebarQuickMenu()
        }
        if flipChanged || lastTopFlipSignature.isEmpty {
            updateWorkspaceFlipControlsAppearance(allowRelayout: isViewLoaded)
        }
        if quoteAvailabilityChanged && isViewLoaded && state.pane != .closed {
            updatePeekPane()
        }
        if preferencesVersion != appliedPreferencesVersion {
            appliedPreferencesVersion = preferencesVersion
            reloadSavedPreferencesLive()
        }
        if manualRefreshVersion != appliedManualRefreshVersion {
            appliedManualRefreshVersion = manualRefreshVersion
            if observedServerSummaryVersion != appliedObservedServerSummaryVersion {
                appliedObservedServerSummaryVersion = observedServerSummaryVersion
            }
            if isViewLoaded && liveReviewID != nil {
                triggerManualReviewRefresh()
            }
        } else if isEmbeddedTabActive && observedServerSummaryVersion != appliedObservedServerSummaryVersion {
            appliedObservedServerSummaryVersion = observedServerSummaryVersion
            if isViewLoaded,
               focusingEditReloadCount == 0,
               let reviewID = liveReviewID,
               let summary = observedServerSummary,
               summary.id == reviewID {
                if isLoadingInitialLiveReview {
                    pendingObservedServerSummary = summary
                } else if let detail = liveDetail {
                    if ReviewDetailSync.needsReload(detail: detail, summary: summary) {
                        if foregroundSyncTask != nil || isManualReviewRefreshInFlight {
                            pendingObservedServerSummary = summary
                        } else {
                            scheduleObservedSummarySync(reviewID: reviewID, summary: summary)
                        }
                    }
                } else if !isManualReviewRefreshInFlight {
                    scheduleForegroundSync()
                }
            }
        }
    }

    /// Cancels polling tasks and removes observers when torn down by SwiftUI split-view switching.
    func cleanupOnRemoval() {
        cancelBackgroundTasks()
        NotificationCenter.default.removeObserver(self)
    }

    private func reloadSavedPreferencesLive() {
        let updatedPrefs = ReaderPreferencesStore.load()
        let updatedTunables = updatedPrefs.applying(to: serverTunables)
        let themeChanged = (updatedTunables.theme != tunables.theme)
        let railChanged = (updatedPrefs.showThumbRail != preferences.showThumbRail)
            || (updatedTunables.railSide != tunables.railSide)
        let fontChanged = (updatedTunables.fontSizePt != state.fontSizePt)
            && (updatedPrefs.defaultFontSizePt != preferences.defaultFontSizePt)

        preferences = updatedPrefs
        tunables = updatedTunables
        if fontChanged {
            state.fontSizePt = updatedTunables.fontSizePt
        }
        guard isViewLoaded else { return }
        if themeChanged {
            applyThemeToChrome()
        }
        var restoredY: Double? = nil
        if railChanged || fontChanged {
            let oldMap = displayMap
            let oldPane = state.pane
            let oldScrollY = Double(codeCanvas.contentOffset.y)
            let layoutRestored = syncLayoutMetricsIfNeeded()
            if layoutRestored != nil {
                restoredY = layoutRestored
            } else if fontChanged {
                rebuildDisplayMap()
                if let oldMap {
                    restoredY = reanchorAfterDisplayMapRebuild(
                        oldMap: oldMap,
                        oldPane: oldPane,
                        oldScrollY: oldScrollY
                    )
                }
            }
            requestFrameRelayout()
        }
        refreshAllUI(targetScrollY: restoredY)
    }

    @discardableResult
    private func syncLayoutMetricsIfNeeded() -> Double? {
        let w = Double(view.bounds.width)
        let h = Double(view.bounds.height)
        guard w > 100 && h > 100 else { return nil }
        let updated = computeCurrentLayoutMetrics(width: w, height: h)
        if updated != layoutMetrics {
            let widthChanged = abs(updated.codeRect.width - layoutMetrics.codeRect.width) > 0.5
            layoutMetrics = updated
            applyLayoutFrames()
            if widthChanged {
                let priorMap = displayMap
                let priorPane = state.pane
                let oldScrollY = Double(codeCanvas.contentOffset.y)
                rebuildDisplayMap()
                if let oldMap = priorMap {
                    return reanchorAfterDisplayMapRebuild(
                        oldMap: oldMap,
                        oldPane: priorPane,
                        oldScrollY: oldScrollY
                    )
                }
            }
        }
        return nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        if embeddedInSplitView {
            view.isHidden = !isVisibleOnScreen
            view.isUserInteractionEnabled = isEmbeddedTabActive
        }
        foregroundSyncState = AppForegroundSyncState(isForeground: UIApplication.shared.applicationState != .background)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        switch target {
        case .bundledBTCD:
            loadBundledFixture()
            rebuildDisplayMap()
            refreshAllUI()
        case let .live(summary):
            liveReviewID = summary.id
            updateTopRefreshButtonAppearance()
            ReviewSessionStore.save(
                reviewId: summary.id,
                commitSha: pendingRestoreCommitSha,
                activeQuestionId: pendingRestoreQuestionId,
                serverURL: api.baseURLString
            )
            scopeLabel.text = "Loading \(summary.repoName) @ \(summary.branch)..."
            loadingOverlay.startAnimating()
            isLoadingInitialLiveReview = true
            Task { await loadLiveReview(id: summary.id) }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || isMovingFromParent || (parent?.isBeingDismissed == true) {
            cleanupOnRemoval()
        }
    }

    private func cancelBackgroundTasks() {
        editPollTask?.cancel()
        editPollTask = nil
        questionPollTask?.cancel()
        questionPollTask = nil
        pollingQuestionID = nil
        foregroundSyncToken += 1
        foregroundSyncTask?.cancel()
        foregroundSyncTask = nil
        manualRefreshToken += 1
        manualRefreshTask?.cancel()
        manualRefreshTask = nil
        pendingObservedServerSummary = nil
        setManualRefreshInFlight(false)
        peekTask?.cancel()
        peekTask = nil
        compareTask?.cancel()
        compareTask = nil
        undoToastTask?.cancel()
        undoToastTask = nil
    }

    @objc private func handleAppWillResignActive() {
        foregroundSyncState.handleWillResignActive()
    }

    @objc private func handleAppDidEnterBackground() {
        foregroundSyncState.handleDidEnterBackground()
        // Stop foreground polling loops while backgrounded; foreground resume restarts them.
        editPollTask?.cancel()
        editPollTask = nil
        questionPollTask?.cancel()
        questionPollTask = nil
        pollingQuestionID = nil
        foregroundSyncToken += 1
        foregroundSyncTask?.cancel()
        foregroundSyncTask = nil
        manualRefreshToken += 1
        manualRefreshTask?.cancel()
        manualRefreshTask = nil
        pendingObservedServerSummary = nil
        setManualRefreshInFlight(false)
    }

    @objc private func handleAppWillEnterForeground() {
        if foregroundSyncState.handleWillEnterForeground() {
            scheduleForegroundSync()
        }
    }

    @objc private func handleAppDidBecomeActive() {
        if foregroundSyncState.handleDidBecomeActive() {
            scheduleForegroundSync()
        }
    }

    private func scheduleForegroundSync() {
        guard let reviewID = liveReviewID, isEmbeddedTabActive, !isLoadingInitialLiveReview else { return }
        // Restart local polling loops immediately on foreground resume so we never wait
        // on a TCP/Tailscale socket that iOS suspended in the background.
        editPollTask?.cancel()
        editPollTask = nil
        questionPollTask?.cancel()
        questionPollTask = nil
        pollingQuestionID = nil

        foregroundSyncToken += 1
        let syncToken = foregroundSyncToken
        foregroundSyncTask?.cancel()
        foregroundSyncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.foregroundSyncToken == syncToken {
                    self.foregroundSyncTask = nil
                }
            }
            await self.syncAfterForegroundResume(reviewID: reviewID)
        }
    }

    private func scheduleObservedSummarySync(reviewID: String, summary: ReviewSummary) {
        guard isEmbeddedTabActive, !isLoadingInitialLiveReview else { return }
        foregroundSyncToken += 1
        let syncToken = foregroundSyncToken
        foregroundSyncTask?.cancel()
        foregroundSyncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.foregroundSyncToken == syncToken {
                    self.foregroundSyncTask = nil
                }
            }
            let hadRunningEdit = (self.bannerJob?.isRunning == true) || self.recentEditJobs.contains(where: \.isRunning)
            let hadRunningQuestion = (self.bannerQuestion?.isRunning == true) || self.reviewQuestions.contains(where: \.isRunning)
            await self.refreshAgentState(
                reviewID: reviewID,
                isInitialLoad: false,
                surfaceRecentCompletions: hadRunningEdit || hadRunningQuestion
            )
            guard !Task.isCancelled else { return }
            await self.reloadReviewAfterBranchMutation(
                notifyParentOnlyIfChanged: true,
                skipParentNotificationIfMatches: summary
            )
            guard !Task.isCancelled else { return }
            await self.drainPendingObservedSummaryIfNeeded()
        }
    }

    private func syncAfterForegroundResume(reviewID: String) async {
        await RevueAPIClient.flushIdleConnections()
        guard !Task.isCancelled else { return }

        if liveDetail == nil {
            if !isLoadingInitialLiveReview {
                loadingOverlay.startAnimating()
                await loadLiveReview(id: reviewID)
            }
            return
        }

        let hadRunningEdit = (bannerJob?.isRunning == true) || recentEditJobs.contains(where: \.isRunning)
        let hadRunningQuestion = (bannerQuestion?.isRunning == true) || reviewQuestions.contains(where: \.isRunning)

        await refreshAgentState(
            reviewID: reviewID,
            isInitialLoad: false,
            surfaceRecentCompletions: hadRunningEdit || hadRunningQuestion
        )
        guard !Task.isCancelled else { return }

        await reloadReviewAfterBranchMutation(
            notifyParentOnlyIfChanged: true
        )
        guard !Task.isCancelled else { return }
        await drainPendingObservedSummaryIfNeeded()
    }

    private func drainPendingObservedSummaryIfNeeded() async {
        guard let pending = pendingObservedServerSummary else { return }
        pendingObservedServerSummary = nil
        guard let detail = liveDetail,
              ReviewDetailSync.needsReload(detail: detail, summary: pending) else { return }
        await reloadReviewAfterBranchMutation(
            notifyParentOnlyIfChanged: true,
            skipParentNotificationIfMatches: pending
        )
    }

    @objc private func tapRefreshReview() {
        triggerManualReviewRefresh()
    }

    private func triggerManualReviewRefresh() {
        guard let reviewID = liveReviewID, !isLoadingInitialLiveReview else { return }

        foregroundSyncToken += 1
        foregroundSyncTask?.cancel()
        foregroundSyncTask = nil

        manualRefreshToken += 1
        let myToken = manualRefreshToken
        manualRefreshTask?.cancel()
        setManualRefreshInFlight(true)

        manualRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.manualRefreshToken == myToken {
                    self.setManualRefreshInFlight(false)
                    self.manualRefreshTask = nil
                }
            }

            await RevueAPIClient.flushIdleConnections()
            guard !Task.isCancelled else { return }

            if self.liveDetail == nil {
                self.loadingOverlay.startAnimating()
                await self.loadLiveReview(id: reviewID)
                return
            }

            let hadRunningEdit = (self.bannerJob?.isRunning == true) || self.recentEditJobs.contains(where: \.isRunning)
            let hadRunningQuestion = (self.bannerQuestion?.isRunning == true) || self.reviewQuestions.contains(where: \.isRunning)

            await self.refreshAgentState(
                reviewID: reviewID,
                isInitialLoad: false,
                surfaceRecentCompletions: hadRunningEdit || hadRunningQuestion
            )
            guard !Task.isCancelled else { return }

            await self.reloadReviewAfterBranchMutation(
                forceRefreshComparison: true,
                notifyParentOnlyIfChanged: true
            )
            guard !Task.isCancelled else { return }
            await self.drainPendingObservedSummaryIfNeeded()
        }
    }

    private func setManualRefreshInFlight(_ inFlight: Bool) {
        guard isManualReviewRefreshInFlight != inFlight else { return }
        isManualReviewRefreshInFlight = inFlight
        updateTopRefreshButtonAppearance()
        if isNavigatorOpen {
            refreshNavigatorDrawerContent()
        }
    }

    private func persistSessionContinuity() {
        guard let reviewID = liveReviewID else { return }
        let sha = activeCommitSHA()
        ReviewSessionStore.save(
            reviewId: reviewID,
            commitSha: sha.isEmpty ? nil : sha,
            activeQuestionId: openQuestionSheetID,
            serverURL: api.baseURLString
        )
    }

    private func requestFrameRelayout() {
        needsFrameRelayout = true
        view.setNeedsLayout()
    }

    private func rgbaKey(_ color: UIColor) -> UInt64 {
        let resolved = color.resolvedColor(with: traitCollection)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
            let ri = UInt64(max(0, min(65535, Int((r * 65535.0).rounded()))))
            let gi = UInt64(max(0, min(65535, Int((g * 65535.0).rounded()))))
            let bi = UInt64(max(0, min(65535, Int((b * 65535.0).rounded()))))
            let ai = UInt64(max(0, min(65535, Int((a * 65535.0).rounded()))))
            return (ri << 48) | (gi << 32) | (bi << 16) | ai
        }
        var white: CGFloat = 0
        if resolved.getWhite(&white, alpha: &a) {
            let wi = UInt64(max(0, min(65535, Int((white * 65535.0).rounded()))))
            let ai = UInt64(max(0, min(65535, Int((a * 65535.0).rounded()))))
            return (wi << 48) | (wi << 32) | (wi << 16) | ai
        }
        return UInt64(bitPattern: Int64(resolved.hash))
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        requestFrameRelayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let boundsSize = view.bounds.size
        let w = Double(boundsSize.width)
        let h = Double(boundsSize.height)
        guard w > 100 && h > 100 else { return }

        let newLayout = computeCurrentLayoutMetrics(width: w, height: h)
        let layoutChanged = !hasAppliedInitialLayout
            || newLayout != layoutMetrics
            || boundsSize != lastLayoutBoundsSize
            || view.safeAreaInsets != lastLayoutSafeArea
        let needsDisplayMap = (displayMap == nil) && (fixture != nil || activeComparison != nil || !diveStack.isEmpty)
        guard layoutChanged || needsFrameRelayout || needsDisplayMap else {
            return
        }

        let widthChanged = !hasAppliedInitialLayout
            || abs(newLayout.codeRect.width - layoutMetrics.codeRect.width) > 0.5
        layoutMetrics = newLayout
        lastLayoutBoundsSize = boundsSize
        lastLayoutSafeArea = view.safeAreaInsets
        hasAppliedInitialLayout = true
        needsFrameRelayout = false

        applyLayoutFrames()
        if widthChanged || needsDisplayMap {
            let priorMap = displayMap
            let priorPane = state.pane
            let oldScrollY = Double(codeCanvas.contentOffset.y)
            rebuildDisplayMap()
            var restoredScrollY: Double? = nil
            if widthChanged, let oldMap = priorMap {
                restoredScrollY = reanchorAfterDisplayMapRebuild(
                    oldMap: oldMap,
                    oldPane: priorPane,
                    oldScrollY: oldScrollY
                )
            }
            refreshAllUI(targetScrollY: restoredScrollY)
        } else if layoutChanged {
            refreshAllUI()
        }
    }

    private func loadLiveReview(id: String) async {
        isLoadingInitialLiveReview = true
        defer {
            isLoadingInitialLiveReview = false
            loadingOverlay.stopAnimating()
        }
        // Also pull live tunables if reachable, preserving saved local preferences
        if let remoteTunables = try? await api.fetchTunables() {
            serverTunables = remoteTunables
            preferences = ReaderPreferencesStore.load()
            tunables = preferences.applying(to: remoteTunables)
            let w = Double(view.bounds.width)
            let h = Double(view.bounds.height)
            if w > 100 && h > 100 {
                layoutMetrics = computeCurrentLayoutMetrics(width: w, height: h)
                applyLayoutFrames()
            }
            applyThemeToChrome()
        }
        do {
            let detail = try await api.loadReview(id: id)
            guard !Task.isCancelled else { return }
            reviewReloadToken += 1
            liveDetail = detail
            fixture = detail.asFixture
            var newState = ReviewState(commitCount: max(1, detail.commits.count), tunables: tunables)
            for (i, c) in detail.commits.enumerated() {
                if let d = CommitDecision(rawValue: c.decision) {
                    newState.decisions[i] = d
                }
            }
            // Restore saved commit if available, otherwise start on first undecided commit.
            if let savedSha = pendingRestoreCommitSha,
               let matchIdx = detail.commits.firstIndex(where: { $0.sha == savedSha }) {
                newState.commitIndex = matchIdx
                pendingRestoreCommitSha = nil
            } else if let firstPending = detail.commits.firstIndex(where: { $0.decision == "undecided" }) {
                newState.commitIndex = firstPending
            }
            state = newState
            rebuildDisplayMap()
            requestFrameRelayout()
            refreshAllUI()

            if let configuredCmp = detail.compareRef, !configuredCmp.isEmpty {
                await activateComparison(against: configuredCmp, directOnly: false, silentFallback: true)
            }
            await refreshAgentState(reviewID: id, isInitialLoad: true, surfaceRecentCompletions: true)
            persistSessionContinuity()
            await drainPendingObservedSummaryIfNeeded()
        } catch {
            guard !Task.isCancelled else { return }
            pendingObservedServerSummary = nil
            liveDetail = nil
            loadingContextGaps.removeAll()
            scopeLabel.text = "Failed to load review: \(error.localizedDescription)"
            loadBundledFixture()
            rebuildDisplayMap()
            refreshAllUI()
        }
    }

    private func loadBundledFixture() {
        if let url = Bundle.main.url(forResource: "btcd-12-commits", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(ReviewFixture.self, from: data),
           !decoded.commits.isEmpty {
            fixture = decoded
            state = ReviewState(commitCount: decoded.commits.count, tunables: tunables)
            return
        }
        let fallbackLine = DiffLine(kind: "add", oldNo: nil, newNo: 1, text: "func HelloRevue() { /* missing bundled fixture */ }", spans: nil)
        let fallbackCommit = Commit(
            sha: "0000000", shortSha: "0000000",
            subject: "Fallback fixture",
            body: "", author: "revue", authoredAt: "2026-12-06",
            files: [DiffFile(path: "main.go", oldPath: nil, change: "added", language: "go", notes: nil, added: 1, deleted: 0,
                             hunks: [DiffHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, section: nil, lines: [fallbackLine])])]
        )
        fixture = ReviewFixture(schemaVersion: 1, repoName: "fallback", baseSha: "0", headSha: "0", commits: [fallbackCommit])
        state = ReviewState(commitCount: 1, tunables: tunables)
    }

    private func buildUI() {
        let pal = ThemePalette.forName(tunables.theme)
        overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
        view.backgroundColor = pal.background
        view.clipsToBounds = true

        // MARK: Top Bar
        topBar.backgroundColor = pal.chromeBackground
        topBarDivider.backgroundColor = pal.border.withAlphaComponent(0.55)
        topBar.addSubview(topBarDivider)

        var inboxCfg = UIButton.Configuration.plain()
        inboxCfg.title = "Inbox"
        inboxCfg.image = UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        inboxCfg.imagePadding = 3
        inboxCfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 6)
        inboxCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
            return out
        }
        inboxButton.configuration = inboxCfg
        inboxButton.updateConfiguration()
        inboxButton.tintColor = pal.typeColor
        inboxButton.accessibilityIdentifier = "revue.inboxButton"
        inboxButton.addTarget(self, action: #selector(tapInbox), for: .touchUpInside)
        topBar.addSubview(inboxButton)

        configureTopIconButton(
            splitSidebarButton,
            symbolName: "sidebar.left",
            id: "revue.topBar.reviewsSidebar",
            action: #selector(tapToggleSplitSidebar)
        )
        splitSidebarButton.showsMenuAsPrimaryAction = false
        splitSidebarButton.isHidden = !embeddedInSplitView
        topBar.addSubview(splitSidebarButton)
        if embeddedInSplitView {
            updateSplitSidebarButtonAppearance()
            updateSplitSidebarQuickMenu()
        }

        configureTopIconButton(
            navigatorButton,
            symbolName: embeddedInSplitView ? "list.bullet" : "sidebar.left",
            id: "revue.topBar.navigator",
            action: #selector(tapToggleNavigator)
        )
        navigatorButton.accessibilityLabel = "Commits and Files"
        topBar.addSubview(navigatorButton)

        commitTitleControl.backgroundColor = pal.railButtonBackground.withAlphaComponent(0.85)
        commitTitleControl.layer.cornerRadius = 9
        commitTitleControl.layer.borderWidth = 1
        commitTitleControl.layer.borderColor = pal.border.withAlphaComponent(0.5).cgColor
        commitTitleControl.accessibilityIdentifier = "revue.topBar.commitPill"
        commitTitleControl.addTarget(self, action: #selector(tapCommitTitlePill), for: .touchUpInside)
        topBar.addSubview(commitTitleControl)

        commitStatusDot.layer.cornerRadius = 3.5
        commitStatusDot.isHidden = true
        commitStatusDot.isUserInteractionEnabled = false
        commitTitleControl.addSubview(commitStatusDot)

        scopeLabel.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        scopeLabel.textColor = pal.textPrimary
        scopeLabel.lineBreakMode = .byTruncatingTail
        scopeLabel.isUserInteractionEnabled = false
        scopeLabel.accessibilityIdentifier = "revue.scopeLabel"
        commitTitleControl.addSubview(scopeLabel)

        commitTitleChevron.image = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        commitTitleChevron.tintColor = pal.textMuted
        commitTitleChevron.contentMode = .scaleAspectFit
        commitTitleChevron.isUserInteractionEnabled = false
        commitTitleControl.addSubview(commitTitleChevron)

        topPushButton.accessibilityIdentifier = "revue.topBar.pushButton"
        topPushButton.accessibilityLabel = "Push to GitHub"
        topPushButton.addTarget(self, action: #selector(tapTopBarPush), for: .touchUpInside)
        topPushButton.isHidden = (liveReviewID == nil)
        topBar.addSubview(topPushButton)

        configureTopIconButton(
            topRefreshButton,
            symbolName: "arrow.clockwise",
            id: "revue.topBar.refreshButton",
            action: #selector(tapRefreshReview)
        )
        topRefreshButton.accessibilityLabel = "Refresh Review"
        topRefreshButton.isHidden = (liveReviewID == nil)
        topRefreshSpinner.color = pal.typeColor
        topRefreshSpinner.hidesWhenStopped = true
        topRefreshSpinner.isUserInteractionEnabled = false
        topRefreshSpinner.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
        topRefreshButton.addSubview(topRefreshSpinner)
        topBar.addSubview(topRefreshButton)

        workspaceFlipPill.accessibilityIdentifier = "revue.topBar.workspaceFlipToggle"
        workspaceFlipPill.layer.cornerRadius = 17
        workspaceFlipPill.layer.borderWidth = 1
        workspaceFlipPill.isHidden = (onFlipToThreads == nil)
        topBar.addSubview(workspaceFlipPill)

        flipCodeButton.accessibilityIdentifier = "revue.topBar.flipCode"
        flipCodeButton.accessibilityLabel = "Review"
        flipCodeButton.layer.cornerRadius = 14
        flipCodeButton.addTarget(self, action: #selector(tapFlipToCode), for: .touchUpInside)
        workspaceFlipPill.addSubview(flipCodeButton)

        flipThreadsButton.accessibilityIdentifier = "revue.topBar.flipThreads"
        flipThreadsButton.showsMenuAsPrimaryAction = false
        flipThreadsButton.layer.cornerRadius = 14
        flipThreadsButton.addTarget(self, action: #selector(tapFlipToThreads), for: .touchUpInside)
        workspaceFlipPill.addSubview(flipThreadsButton)

        flipThreadsDot.layer.cornerRadius = 3
        flipThreadsDot.isUserInteractionEnabled = false
        flipThreadsDot.isHidden = true
        flipThreadsButton.addSubview(flipThreadsDot)

        topSplitButton.accessibilityIdentifier = "revue.topBar.landscapeSplitButton"
        topSplitButton.layer.cornerRadius = 17
        topSplitButton.addTarget(self, action: #selector(tapToggleLandscapeSplit), for: .touchUpInside)
        topSplitButton.isHidden = true
        topBar.addSubview(topSplitButton)
        updateWorkspaceFlipControlsAppearance(allowRelayout: false)

        textSizeButton.setTitle("Aa", for: .normal)
        textSizeButton.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
        textSizeButton.setTitleColor(pal.textPrimary, for: .normal)
        textSizeButton.backgroundColor = pal.railButtonBackground
        textSizeButton.layer.cornerRadius = 8
        textSizeButton.accessibilityIdentifier = "revue.textSizeButton"
        textSizeButton.accessibilityLabel = "Display Settings"
        textSizeButton.addTarget(self, action: #selector(openTextSizePopover), for: .touchUpInside)
        topBar.addSubview(textSizeButton)
        view.addSubview(topBar)

        // MARK: Contextual Sub-Bar (Dive / Compare)
        contextSubBar.isHidden = true
        contextSubBar.accessibilityIdentifier = "revue.contextSubBar"
        contextSubBarDivider.backgroundColor = pal.border.withAlphaComponent(0.55)
        contextSubBar.addSubview(contextSubBarDivider)

        configureSubBarPillButton(
            diveBackButton,
            title: "Back",
            symbol: "chevron.left",
            id: "revue.subbar.diveBack",
            action: #selector(tapDiveBack)
        )
        contextSubBar.addSubview(diveBackButton)

        configureSubBarPillButton(
            diveDiffButton,
            title: "Diff",
            symbol: "arrow.uturn.backward",
            id: "revue.subbar.diveDiff",
            action: #selector(tapReturnToDiffFromDive)
        )
        contextSubBar.addSubview(diveDiffButton)

        divePathLabel.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        divePathLabel.textColor = pal.textPrimary
        divePathLabel.lineBreakMode = .byTruncatingMiddle
        contextSubBar.addSubview(divePathLabel)

        compareModeControl.apportionsSegmentWidthsByContent = true
        compareModeControl.addTarget(self, action: #selector(compareModeSegmentChanged(_:)), for: .valueChanged)
        compareModeControl.accessibilityIdentifier = "revue.subbar.compareMode"
        contextSubBar.addSubview(compareModeControl)

        compareDetailControl.apportionsSegmentWidthsByContent = true
        compareDetailControl.selectedSegmentIndex = 0
        compareDetailControl.addTarget(self, action: #selector(compareDetailSegmentChanged(_:)), for: .valueChanged)
        compareDetailControl.accessibilityIdentifier = "revue.subbar.compareDetail"
        compareDetailControl.isHidden = true
        contextSubBar.addSubview(compareDetailControl)

        configureSubBarPillButton(
            compareMethodButton,
            title: "Merge-tree",
            symbol: "chevron.down",
            id: "revue.subbar.compareMethod",
            action: #selector(tapCompareMethodFallback)
        )
        compareMethodButton.showsMenuAsPrimaryAction = true
        compareMethodButton.isHidden = true
        contextSubBar.addSubview(compareMethodButton)

        configureSubBarPillButton(
            compareTargetButton,
            title: "Target",
            symbol: "chevron.down",
            id: "revue.subbar.compareTarget",
            action: #selector(tapOpenComparePicker)
        )
        contextSubBar.addSubview(compareTargetButton)

        configureSubBarPillButton(
            compareDoneButton,
            title: "Exit",
            symbol: "xmark",
            id: "revue.subbar.compareDone",
            action: #selector(tapExitCompare)
        )
        contextSubBar.addSubview(compareDoneButton)
        view.addSubview(contextSubBar)

        // MARK: Code Canvas
        codeCanvas.canvasDelegate = self
        view.addSubview(codeCanvas)

        // MARK: Optional One-Hand Thumb Rail (hidden by default)
        railView.backgroundColor = pal.chromeBackground
        railView.isHidden = !preferences.showThumbRail
        railView.accessibilityIdentifier = "revue.rail"
        railDivider.backgroundColor = pal.border.withAlphaComponent(0.5)
        railView.addSubview(railDivider)
        view.addSubview(railView)

        configureRailButton(mapButton, title: "List", symbol: "sidebar.left", id: "revue.rail.map", action: #selector(tapMap(_:)))
        configureRailButton(prevButton, title: "Up", symbol: "chevron.up", id: "revue.rail.prev", action: #selector(tapPrev(_:)))
        configureRailButton(backButton, title: "Back", symbol: "arrow.uturn.left", id: "revue.rail.back", action: #selector(tapBack(_:)))
        configureRailButton(nextButton, title: "Next", symbol: "chevron.down", id: "revue.rail.next", action: #selector(tapNext(_:)))
        nextButton.backgroundColor = pal.typeColor.withAlphaComponent(0.22)

        // MARK: Draft B Docked 3-Zone Bottom Toolbar
        stripView.backgroundColor = pal.chromeBackground
        stripView.accessibilityIdentifier = "revue.strip"
        stripDivider.backgroundColor = pal.border.withAlphaComponent(0.55)
        stripView.addSubview(stripDivider)

        // Left zone: Commit Stepper
        commitStepperBox.backgroundColor = pal.railButtonBackground
        commitStepperBox.layer.cornerRadius = 10
        stripView.addSubview(commitStepperBox)

        configureStepperChevron(
            prevCommitToolbarBtn,
            symbol: "chevron.left",
            id: "revue.toolbar.prevCommit",
            action: #selector(tapPrevCommit)
        )
        commitStepperBox.addSubview(prevCommitToolbarBtn)

        var counterCfg = UIButton.Configuration.plain()
        counterCfg.imagePadding = 3
        counterCfg.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2)
        counterCfg.baseForegroundColor = pal.typeColor
        counterCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .bold)
            return out
        }
        commitCounterToolbarBtn.configuration = counterCfg
        commitCounterToolbarBtn.accessibilityIdentifier = "revue.toolbar.commitCounter"
        commitCounterToolbarBtn.addTarget(self, action: #selector(tapCommitStepperCenter), for: .touchUpInside)
        commitStepperBox.addSubview(commitCounterToolbarBtn)

        configureStepperChevron(
            nextCommitToolbarBtn,
            symbol: "chevron.right",
            id: "revue.toolbar.nextCommit",
            action: #selector(tapNextCommit)
        )
        commitStepperBox.addSubview(nextCommitToolbarBtn)

        // Center zone: Files, Whole File / Diff, Compare
        centerToolsStack.axis = .horizontal
        centerToolsStack.spacing = 6
        centerToolsStack.alignment = .fill
        centerToolsStack.distribution = .fill
        stripView.addSubview(centerToolsStack)

        configureToolbarChip(filesToolbarBtn, id: "revue.toolbar.files", action: #selector(tapOpenNavigatorFiles))
        configureToolbarChip(wholeFileToolbarBtn, id: "revue.toolbar.wholeFile", action: #selector(tapToolbarWholeOrDiff))
        configureToolbarChip(compareToolbarBtn, id: "revue.toolbar.compare", action: #selector(tapOpenComparePicker))
        centerToolsStack.addArrangedSubview(filesToolbarBtn)
        centerToolsStack.addArrangedSubview(wholeFileToolbarBtn)
        centerToolsStack.addArrangedSubview(compareToolbarBtn)

        // Right zone: Edits + Optional Approve / Reject / Push
        rightToolsStack.axis = .horizontal
        rightToolsStack.spacing = 6
        rightToolsStack.alignment = .fill
        rightToolsStack.distribution = .fill
        stripView.addSubview(rightToolsStack)

        configureToolbarChip(askToolbarBtn, id: "revue.toolbar.ask", action: #selector(tapAskCommit))
        configureToolbarChip(editsToolbarBtn, id: "revue.toolbar.edits", action: #selector(tapOpenAgentJobs))
        configureToolbarChip(rejectToolbarBtn, id: "revue.toolbar.reject", action: #selector(tapToolbarReject))
        configureToolbarChip(approveToolbarBtn, id: "revue.toolbar.approve", action: #selector(tapToolbarApprove))
        configureToolbarChip(pushToolbarBtn, id: "revue.toolbar.push", action: #selector(tapToolbarPush))
        rightToolsStack.addArrangedSubview(askToolbarBtn)
        rightToolsStack.addArrangedSubview(editsToolbarBtn)
        rightToolsStack.addArrangedSubview(rejectToolbarBtn)
        rightToolsStack.addArrangedSubview(approveToolbarBtn)
        rightToolsStack.addArrangedSubview(pushToolbarBtn)
        view.addSubview(stripView)

        // MARK: Self-Contained Peek Pane (with embedded footer action bar + close button)
        peekPane.backgroundColor = pal.paneBackground
        peekPane.layer.cornerRadius = 14
        peekPane.layer.borderWidth = 1.25
        peekPane.layer.borderColor = pal.pickHighlightStroke.withAlphaComponent(0.85).cgColor
        peekPane.layer.shadowColor = UIColor.black.cgColor
        peekPane.layer.shadowOpacity = 0.35
        peekPane.layer.shadowRadius = 16
        peekPane.layer.shadowOffset = CGSize(width: 0, height: 6)
        peekPane.isHidden = true
        peekPane.accessibilityIdentifier = "revue.peekPane"

        peekHeadButton.contentHorizontalAlignment = .left
        peekHeadButton.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 16, weight: .bold)
        peekHeadButton.setTitleColor(pal.textPrimary, for: .normal)
        peekHeadButton.titleLabel?.lineBreakMode = .byTruncatingTail
        peekHeadButton.accessibilityIdentifier = "revue.peekHead"
        peekHeadButton.addTarget(self, action: #selector(tapGoDive), for: .touchUpInside)
        peekPane.addSubview(peekHeadButton)

        peekTextSizeBox.backgroundColor = pal.railButtonBackground
        peekTextSizeBox.layer.cornerRadius = 8
        peekTextSizeBox.layer.borderWidth = 0.5
        peekTextSizeBox.layer.borderColor = pal.border.withAlphaComponent(0.45).cgColor
        peekTextSizeBox.accessibilityIdentifier = "revue.peek.textSizeBox"
        peekPane.addSubview(peekTextSizeBox)

        peekTextSizeDecreaseButton.setTitle("A−", for: .normal)
        peekTextSizeDecreaseButton.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        peekTextSizeDecreaseButton.setTitleColor(pal.textPrimary, for: .normal)
        peekTextSizeDecreaseButton.accessibilityIdentifier = "revue.peek.textSize.decrease"
        peekTextSizeDecreaseButton.accessibilityLabel = "Decrease Text Size"
        peekTextSizeDecreaseButton.addTarget(self, action: #selector(tapPeekTextSizeDecrease), for: .touchUpInside)
        peekTextSizeBox.addSubview(peekTextSizeDecreaseButton)

        peekTextSizeSep1.backgroundColor = pal.border.withAlphaComponent(0.45)
        peekTextSizeSep1.isUserInteractionEnabled = false
        peekTextSizeBox.addSubview(peekTextSizeSep1)

        peekTextSizeValueButton.setTitle("\(state.fontSizePt)pt", for: .normal)
        peekTextSizeValueButton.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        peekTextSizeValueButton.setTitleColor(pal.textMuted, for: .normal)
        peekTextSizeValueButton.accessibilityIdentifier = "revue.peek.textSize.value"
        peekTextSizeValueButton.accessibilityLabel = "Text Size \(state.fontSizePt) points"
        peekTextSizeValueButton.addTarget(self, action: #selector(tapPeekTextSizePopover), for: .touchUpInside)
        peekTextSizeBox.addSubview(peekTextSizeValueButton)

        peekTextSizeSep2.backgroundColor = pal.border.withAlphaComponent(0.45)
        peekTextSizeSep2.isUserInteractionEnabled = false
        peekTextSizeBox.addSubview(peekTextSizeSep2)

        peekTextSizeIncreaseButton.setTitle("A+", for: .normal)
        peekTextSizeIncreaseButton.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        peekTextSizeIncreaseButton.setTitleColor(pal.textPrimary, for: .normal)
        peekTextSizeIncreaseButton.accessibilityIdentifier = "revue.peek.textSize.increase"
        peekTextSizeIncreaseButton.accessibilityLabel = "Increase Text Size"
        peekTextSizeIncreaseButton.addTarget(self, action: #selector(tapPeekTextSizeIncrease), for: .touchUpInside)
        peekTextSizeBox.addSubview(peekTextSizeIncreaseButton)

        peekCloseButton.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)),
            for: .normal
        )
        peekCloseButton.tintColor = pal.textMuted
        peekCloseButton.backgroundColor = pal.railButtonBackground
        peekCloseButton.layer.cornerRadius = 14
        peekCloseButton.accessibilityIdentifier = "revue.peek.close"
        peekCloseButton.addTarget(self, action: #selector(tapClosePeek), for: .touchUpInside)
        peekPane.addSubview(peekCloseButton)

        let initialPeekTypo = currentPeekTypography()
        peekSourceLabel.font = PeekAttributedBuilder.sourceFont(fontFamily: tunables.fontFamily, typography: initialPeekTypo)
        peekSourceLabel.textColor = pal.typeColor
        peekSourceLabel.lineBreakMode = .byTruncatingMiddle
        peekPane.addSubview(peekSourceLabel)

        peekBodyText.backgroundColor = .clear
        peekBodyText.isEditable = false
        peekBodyText.isSelectable = false
        peekBodyText.font = UIFont.monospacedSystemFont(ofSize: CGFloat(initialPeekTypo.bodyFontSizePt), weight: .regular)
        peekBodyText.textColor = pal.textPrimary
        peekBodyText.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        peekBodyText.textContainer.lineFragmentPadding = 0
        peekBodyText.panGestureRecognizer.maximumNumberOfTouches = 1
        peekPane.addSubview(peekBodyText)

        let peekPinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePeekPinch(_:)))
        peekPinch.delegate = self
        peekPane.addGestureRecognizer(peekPinch)
        peekPinchGesture = peekPinch

        peekActionDivider.backgroundColor = pal.border.withAlphaComponent(0.55)
        peekPane.addSubview(peekActionDivider)

        peekActionScroll.showsHorizontalScrollIndicator = false
        peekActionScroll.alwaysBounceHorizontal = false
        peekActionScroll.backgroundColor = .clear
        peekActionScroll.panGestureRecognizer.maximumNumberOfTouches = 1
        peekPane.addSubview(peekActionScroll)

        peekActionStack.axis = .horizontal
        peekActionStack.spacing = 8
        peekActionStack.alignment = .center
        peekActionStack.distribution = .fill
        peekActionScroll.addSubview(peekActionStack)
        view.addSubview(peekPane)

        // MARK: Transient Undo Toast
        undoToastView.backgroundColor = pal.paneBackground
        undoToastView.layer.cornerRadius = 12
        undoToastView.layer.borderWidth = 1
        undoToastView.layer.borderColor = pal.border.cgColor
        undoToastView.layer.shadowColor = UIColor.black.cgColor
        undoToastView.layer.shadowOpacity = 0.3
        undoToastView.layer.shadowRadius = 10
        undoToastView.layer.shadowOffset = CGSize(width: 0, height: 4)
        undoToastView.isHidden = true
        undoToastView.accessibilityIdentifier = "revue.undoToast"

        undoToastLabel.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        undoToastLabel.textColor = pal.textPrimary
        undoToastView.addSubview(undoToastLabel)

        undoToastButton.setTitle("Undo", for: .normal)
        undoToastButton.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .bold)
        undoToastButton.setTitleColor(pal.typeColor, for: .normal)
        undoToastButton.accessibilityIdentifier = "revue.undoToast.button"
        undoToastButton.addTarget(self, action: #selector(tapUndo), for: .touchUpInside)
        undoToastView.addSubview(undoToastButton)
        view.addSubview(undoToastView)

        buildDecisionCard(palette: pal)
        view.addSubview(decisionCard)

        buildPushCard(palette: pal)
        view.addSubview(pushCard)

        loadingOverlay.color = pal.typeColor
        loadingOverlay.hidesWhenStopped = true
        view.addSubview(loadingOverlay)

        buildAgentBanner(palette: pal)
        view.addSubview(agentBanner)

        // MARK: Slide-Over Navigator Drawer Overlay
        navigatorBackdrop.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        navigatorBackdrop.alpha = 0
        navigatorBackdrop.isHidden = true
        let backdropTap = UITapGestureRecognizer(target: self, action: #selector(tapNavigatorBackdrop))
        navigatorBackdrop.addGestureRecognizer(backdropTap)
        view.addSubview(navigatorBackdrop)

        navigatorContainer.backgroundColor = pal.paneBackground
        navigatorContainer.layer.shadowColor = UIColor.black.cgColor
        navigatorContainer.layer.shadowOpacity = 0.42
        navigatorContainer.layer.shadowRadius = 20
        navigatorContainer.layer.shadowOffset = CGSize(width: 6, height: 0)
        navigatorContainer.isHidden = true
        view.addSubview(navigatorContainer)

        let navClosePan = UIPanGestureRecognizer(target: self, action: #selector(handleNavigatorClosePan(_:)))
        navClosePan.name = SidebarSwipeGestureNames.overlayClosePan
        navClosePan.maximumNumberOfTouches = 1
        navClosePan.cancelsTouchesInView = true
        navClosePan.delaysTouchesBegan = false
        navClosePan.delegate = self
        navClosePan.isEnabled = isNavigatorOpen
        view.addGestureRecognizer(navClosePan)
        navigatorClosePanGesture = navClosePan

        let edgePan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleLeftEdgeSwipe(_:)))
        edgePan.edges = .left
        edgePan.delegate = self
        view.addGestureRecognizer(edgePan)
        leftEdgePanGesture = edgePan

        edgeAuditBanner.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.92)
        edgeAuditBanner.textColor = .black
        edgeAuditBanner.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .bold)
        edgeAuditBanner.textAlignment = .center
        edgeAuditBanner.isHidden = true
        view.addSubview(edgeAuditBanner)
    }

    private func configureTopIconButton(_ btn: UIButton, symbolName: String, id: String, action: Selector) {
        let pal = ThemePalette.forName(tunables.theme)
        btn.setImage(
            UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)),
            for: .normal
        )
        btn.tintColor = pal.textPrimary
        btn.backgroundColor = pal.railButtonBackground
        btn.layer.cornerRadius = 8
        btn.accessibilityIdentifier = id
        btn.addTarget(self, action: action, for: .touchUpInside)
    }

    private func configureSubBarPillButton(_ btn: UIButton, title: String, symbol: String?, id: String, action: Selector) {
        let pal = ThemePalette.forName(tunables.theme)
        var cfg = UIButton.Configuration.filled()
        cfg.title = title
        if let symbol {
            cfg.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
            cfg.imagePadding = 4
        }
        cfg.cornerStyle = .medium
        cfg.baseBackgroundColor = pal.railButtonBackground.withAlphaComponent(0.85)
        cfg.baseForegroundColor = pal.textPrimary
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 9, bottom: 4, trailing: 9)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
            return out
        }
        cfg.titleLineBreakMode = .byTruncatingMiddle
        btn.configuration = cfg
        btn.updateConfiguration()
        btn.accessibilityIdentifier = id
        btn.addTarget(self, action: action, for: .touchUpInside)
    }

    private func configureStepperChevron(_ btn: UIButton, symbol: String, id: String, action: Selector) {
        let pal = ThemePalette.forName(tunables.theme)
        btn.setImage(
            UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)),
            for: .normal
        )
        btn.tintColor = pal.textPrimary
        btn.accessibilityIdentifier = id
        btn.addTarget(self, action: action, for: .touchUpInside)
    }

    private func configureToolbarChip(_ btn: UIButton, id: String, action: Selector) {
        var cfg = UIButton.Configuration.filled()
        cfg.cornerStyle = .medium
        cfg.imagePadding = 5
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        btn.configuration = cfg
        btn.accessibilityIdentifier = id
        btn.addTarget(self, action: action, for: .touchUpInside)
    }

    @discardableResult
    private func styleToolbarChip(
        _ btn: UIButton,
        title: String?,
        symbol: String,
        background: UIColor,
        foreground: UIColor,
        bold: Bool = false
    ) -> Bool {
        let sig = ToolbarChipSignature(
            title: title,
            symbol: symbol,
            bgKey: rgbaKey(background),
            fgKey: rgbaKey(foreground),
            bold: bold
        )
        let key = ObjectIdentifier(btn)
        let previous = toolbarChipSignatures[key]
        if previous == sig {
            return false
        }
        toolbarChipSignatures[key] = sig

        var cfg = btn.configuration ?? UIButton.Configuration.filled()
        cfg.title = title
        cfg.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: bold ? .bold : .semibold))
        cfg.imagePadding = (title?.isEmpty == false) ? 5 : 0
        cfg.baseBackgroundColor = background
        cfg.baseForegroundColor = foreground
        cfg.contentInsets = (title?.isEmpty == false)
            ? NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
            : NSDirectionalEdgeInsets(top: 6, leading: 9, bottom: 6, trailing: 9)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12.5, weight: bold ? .bold : .semibold)
            return out
        }
        btn.configuration = cfg
        btn.updateConfiguration()
        if previous?.title != title || previous?.symbol != symbol || previous?.bold != bold {
            btn.invalidateIntrinsicContentSize()
        }
        return true
    }

    @discardableResult
    private func applySubBarButtonConfig(
        _ btn: UIButton,
        title: String?,
        symbol: String? = nil,
        symbolPointSize: CGFloat = 10,
        symbolWeight: UIImage.SymbolWeight = .semibold,
        imagePadding: CGFloat = 4,
        background: UIColor,
        foreground: UIColor,
        truncateMiddle: Bool = false
    ) -> Bool {
        let sig = SubBarButtonSignature(
            title: title,
            symbol: symbol,
            imagePadding: imagePadding,
            bgKey: rgbaKey(background),
            fgKey: rgbaKey(foreground),
            truncateMiddle: truncateMiddle
        )
        let key = ObjectIdentifier(btn)
        if subBarButtonSignatures[key] == sig {
            return false
        }
        subBarButtonSignatures[key] = sig

        var cfg = btn.configuration ?? UIButton.Configuration.filled()
        cfg.title = title
        if let symbol {
            cfg.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: symbolWeight))
            cfg.imagePadding = imagePadding
        }
        if truncateMiddle {
            cfg.titleLineBreakMode = .byTruncatingMiddle
        }
        cfg.baseForegroundColor = foreground
        cfg.baseBackgroundColor = background
        btn.configuration = cfg
        btn.updateConfiguration()
        return true
    }

    private func configureRailButton(_ btn: UIButton, title: String, symbol: String, id: String, action: Selector) {
        let pal = ThemePalette.forName(tunables.theme)
        var cfg = UIButton.Configuration.plain()
        cfg.title = title
        cfg.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        cfg.imagePlacement = .top
        cfg.imagePadding = 3
        cfg.baseForegroundColor = pal.textPrimary
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 11, weight: .semibold)
            return out
        }
        btn.configuration = cfg
        btn.backgroundColor = pal.railButtonBackground
        btn.layer.cornerRadius = 10
        btn.accessibilityIdentifier = id
        btn.addTarget(self, action: #selector(railKeyTouchDown(_:)), for: .touchDown)
        btn.addTarget(self, action: #selector(railKeyTouchCancel(_:)), for: [.touchUpOutside, .touchCancel])
        btn.addTarget(self, action: action, for: .touchUpInside)
        railView.addSubview(btn)
    }

    private func buildDecisionCard(palette pal: ThemePalette) {
        decisionCard.backgroundColor = pal.background
        decisionCard.isHidden = true
        decisionCard.accessibilityIdentifier = "revue.decisionCard"

        decisionTitleLabel.font = UIFont.monospacedSystemFont(ofSize: 18, weight: .bold)
        decisionTitleLabel.textColor = pal.textPrimary
        decisionTitleLabel.numberOfLines = 3
        decisionCard.addSubview(decisionTitleLabel)

        decisionStatsLabel.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        decisionStatsLabel.textColor = pal.textMuted
        decisionStatsLabel.numberOfLines = 4
        decisionCard.addSubview(decisionStatsLabel)

        noButton.setTitle("No (Reject)", for: .normal)
        noButton.setTitleColor(.white, for: .normal)
        noButton.titleLabel?.font = UIFont.systemFont(ofSize: 20, weight: .bold)
        noButton.backgroundColor = UIColor.systemRed.withAlphaComponent(0.85)
        noButton.layer.cornerRadius = 14
        noButton.accessibilityIdentifier = "revue.decision.no"
        noButton.addTarget(self, action: #selector(tapDecisionNo), for: .touchUpInside)
        decisionCard.addSubview(noButton)

        yesButton.setTitle("Yes (Approve)", for: .normal)
        yesButton.setTitleColor(.white, for: .normal)
        yesButton.titleLabel?.font = UIFont.systemFont(ofSize: 20, weight: .bold)
        yesButton.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.85)
        yesButton.layer.cornerRadius = 14
        yesButton.accessibilityIdentifier = "revue.decision.yes"
        yesButton.addTarget(self, action: #selector(tapDecisionYes), for: .touchUpInside)
        decisionCard.addSubview(yesButton)

        backToCodeButton.setTitle("Return to Code", for: .normal)
        backToCodeButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        backToCodeButton.tintColor = pal.typeColor
        backToCodeButton.accessibilityIdentifier = "revue.decision.returnToCode"
        backToCodeButton.addTarget(self, action: #selector(tapReturnToCode), for: .touchUpInside)
        decisionCard.addSubview(backToCodeButton)
    }

    private func buildPushCard(palette pal: ThemePalette) {
        pushCard.backgroundColor = pal.background
        pushCard.isHidden = true
        pushCard.accessibilityIdentifier = "revue.pushCard"

        pushTitleLabel.font = UIFont.monospacedSystemFont(ofSize: 18, weight: .bold)
        pushTitleLabel.textColor = pal.textPrimary
        pushTitleLabel.numberOfLines = 5
        pushCard.addSubview(pushTitleLabel)

        pushStartButton.setTitle("Push Branch", for: .normal)
        pushStartButton.setTitleColor(.white, for: .normal)
        pushStartButton.titleLabel?.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        pushStartButton.backgroundColor = UIColor.systemBlue
        pushStartButton.layer.cornerRadius = 14
        pushStartButton.addTarget(self, action: #selector(tapPushStart), for: .touchUpInside)
        pushCard.addSubview(pushStartButton)

        pushConfirmButton.setTitle("Confirm Push", for: .normal)
        pushConfirmButton.setTitleColor(.white, for: .normal)
        pushConfirmButton.titleLabel?.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        pushConfirmButton.backgroundColor = UIColor.systemOrange
        pushConfirmButton.layer.cornerRadius = 14
        pushConfirmButton.isHidden = true
        pushConfirmButton.addTarget(self, action: #selector(tapPushConfirm), for: .touchUpInside)
        pushCard.addSubview(pushConfirmButton)

        pushStatusLabel.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pushStatusLabel.textColor = pal.textMuted
        pushStatusLabel.numberOfLines = 4
        pushCard.addSubview(pushStatusLabel)

        pushBackToCodeButton.setTitle("Cancel", for: .normal)
        pushBackToCodeButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        pushBackToCodeButton.tintColor = pal.typeColor
        pushBackToCodeButton.accessibilityIdentifier = "revue.push.cancel"
        pushBackToCodeButton.addTarget(self, action: #selector(tapReturnToCode), for: .touchUpInside)
        pushCard.addSubview(pushBackToCodeButton)
    }

    private func buildAgentBanner(palette pal: ThemePalette) {
        agentBanner.backgroundColor = pal.paneBackground
        agentBanner.layer.cornerRadius = 10
        agentBanner.layer.borderWidth = 1.25
        agentBanner.layer.borderColor = pal.pickHighlightStroke.cgColor
        agentBanner.isHidden = true
        agentBanner.accessibilityIdentifier = "revue.agentBanner"

        agentSpinner.color = pal.typeColor
        agentSpinner.hidesWhenStopped = true
        agentBanner.addSubview(agentSpinner)

        agentBannerLabel.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        agentBannerLabel.textColor = pal.textPrimary
        agentBannerLabel.lineBreakMode = .byTruncatingTail
        agentBannerLabel.numberOfLines = 1
        agentBannerLabel.accessibilityIdentifier = "revue.agentBanner.label"
        agentBanner.addSubview(agentBannerLabel)

        configureBannerButton(agentPrimaryBtn, id: "revue.agentBanner.primary", action: #selector(tapAgentBannerPrimary))
        configureBannerButton(agentSecondaryBtn, id: "revue.agentBanner.secondary", action: #selector(tapAgentBannerSecondary))

        agentDismissBtn.setTitle("×", for: .normal)
        agentDismissBtn.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .bold)
        agentDismissBtn.setTitleColor(pal.textMuted, for: .normal)
        agentDismissBtn.accessibilityIdentifier = "revue.agentBanner.dismiss"
        agentDismissBtn.addTarget(self, action: #selector(tapAgentBannerDismiss), for: .touchUpInside)
        agentBanner.addSubview(agentDismissBtn)
    }

    private func configureBannerButton(_ btn: UIButton, id: String, action: Selector) {
        let pal = ThemePalette.forName(tunables.theme)
        btn.titleLabel?.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
        btn.setTitleColor(pal.textPrimary, for: .normal)
        btn.backgroundColor = pal.railButtonBackground
        btn.layer.cornerRadius = 7
        btn.accessibilityIdentifier = id
        btn.addTarget(self, action: action, for: .touchUpInside)
        agentBanner.addSubview(btn)
    }

    private func applyLayoutFrames() {
        let m = layoutMetrics
        let hairline = 1.0 / max(1.0, traitCollection.displayScale)

        // MARK: Top Bar Frame
        topBar.frame = CGRect(x: m.topBarRect.x, y: m.topBarRect.y, width: m.topBarRect.width, height: m.topBarRect.height)
        topBarDivider.frame = CGRect(x: 0, y: topBar.bounds.height - hairline, width: topBar.bounds.width, height: hairline)

        let rowY = CGFloat(m.statusHeight)
        let rowH = CGFloat(m.scopeHeight)
        let btnH: CGFloat = 34
        let btnY = rowY + (rowH - btnH) * 0.5
        let padX: CGFloat = 12

        var leftX = padX
        if embeddedInSplitView {
            inboxButton.isHidden = true
            splitSidebarButton.isHidden = false
            let sideW: CGFloat = 36
            splitSidebarButton.frame = CGRect(x: leftX, y: btnY, width: sideW, height: btnH)
            splitSidebarButton.layer.cornerRadius = btnH * 0.5
            leftX += sideW + 8
        } else if onDismissToInbox != nil {
            splitSidebarButton.isHidden = true
            inboxButton.isHidden = false
            let inboxW = max(68, ceil(inboxButton.sizeThatFits(CGSize(width: 112, height: btnH)).width))
            inboxButton.frame = CGRect(x: leftX, y: btnY, width: inboxW, height: btnH)
            leftX += inboxW + 8
        } else {
            splitSidebarButton.isHidden = true
            inboxButton.isHidden = true
        }

        let compactFlip = CompanionThreadLayout.isCompactSwitcher(forWidth: Double(topBar.bounds.width))
        if onFlipToThreads != nil {
            workspaceFlipPill.isHidden = false
            updateWorkspaceFlipControlsAppearance(allowRelayout: false, compactOverride: compactFlip)
            let innerPad: CGFloat = 3
            let innerGap: CGFloat = 2
            let innerH: CGFloat = btnH - innerPad * 2
            let fittedCodeW = ceil(flipCodeButton.sizeThatFits(CGSize(width: 96, height: innerH)).width)
            let codeW: CGFloat = compactFlip ? max(32, fittedCodeW) : max(62, fittedCodeW)
            let showDot = !flipThreadsDot.isHidden
            let fittedThreadsW = ceil(flipThreadsButton.sizeThatFits(CGSize(width: 120, height: innerH)).width)
            let threadsW: CGFloat = compactFlip ? max(36, fittedThreadsW) : max(72, fittedThreadsW)
            let pillTotalW = innerPad + codeW + innerGap + threadsW + innerPad
            workspaceFlipPill.frame = CGRect(x: leftX, y: btnY, width: pillTotalW, height: btnH)
            workspaceFlipPill.layer.cornerRadius = btnH * 0.5
            flipCodeButton.frame = CGRect(x: innerPad, y: innerPad, width: codeW, height: innerH)
            flipCodeButton.layer.cornerRadius = innerH * 0.5
            flipThreadsButton.frame = CGRect(x: innerPad + codeW + innerGap, y: innerPad, width: threadsW, height: innerH)
            flipThreadsButton.layer.cornerRadius = innerH * 0.5
            if showDot {
                flipThreadsDot.frame = CGRect(x: threadsW - 11, y: (innerH - 6) * 0.5, width: 6, height: 6)
            }
            leftX += pillTotalW + 8
        } else {
            workspaceFlipPill.isHidden = true
        }

        let navW: CGFloat = 34
        navigatorButton.frame = CGRect(x: leftX, y: btnY, width: navW, height: btnH)
        leftX += navW + 8

        let displayW: CGFloat = 44
        let rightEdge = topBar.bounds.width - padX - displayW
        textSizeButton.frame = CGRect(x: rightEdge, y: btnY, width: displayW, height: btnH)

        var nextRightX = rightEdge
        if canLandscapeSplit && onToggleLandscapeSplit != nil {
            topSplitButton.isHidden = false
            let splitBtnW: CGFloat = 34
            let splitBtnX = nextRightX - 6 - splitBtnW
            topSplitButton.frame = CGRect(x: splitBtnX, y: btnY, width: splitBtnW, height: btnH)
            topSplitButton.layer.cornerRadius = btnH * 0.5
            nextRightX = splitBtnX
        } else {
            topSplitButton.isHidden = true
        }

        var pillRightEdge = nextRightX - 8
        if liveReviewID != nil {
            topRefreshButton.isHidden = false
            let refreshW: CGFloat = 34
            let refreshX = nextRightX - 6 - refreshW
            topRefreshButton.frame = CGRect(x: refreshX, y: btnY, width: refreshW, height: btnH)
            topRefreshSpinner.center = CGPoint(x: refreshW * 0.5, y: btnH * 0.5)

            topPushButton.isHidden = false
            updateTopPushButtonAppearance(allowRelayout: false)
            let compactPush = topBar.bounds.width < 600
            let fittedPushW = ceil(topPushButton.sizeThatFits(CGSize(width: 140, height: btnH)).width)
            let pushW = compactPush ? 36 : min(112, max(68, fittedPushW))
            let pushX = refreshX - 6 - pushW
            topPushButton.frame = CGRect(x: pushX, y: btnY, width: pushW, height: btnH)
            pillRightEdge = pushX - 8
        } else {
            topRefreshButton.isHidden = true
            topPushButton.isHidden = true
        }

        let pillX = leftX
        let pillW = max(90, pillRightEdge - pillX)
        commitTitleControl.frame = CGRect(x: pillX, y: btnY, width: pillW, height: btnH)

        let dotSize: CGFloat = 7
        let chevronW: CGFloat = 14
        let labelStartX: CGFloat = commitStatusDot.isHidden ? 10 : (10 + dotSize + 7)
        commitStatusDot.frame = CGRect(x: 10, y: (btnH - dotSize) * 0.5, width: dotSize, height: dotSize)
        commitTitleChevron.frame = CGRect(x: pillW - chevronW - 8, y: (btnH - chevronW) * 0.5, width: chevronW, height: chevronW)
        scopeLabel.frame = CGRect(
            x: labelStartX,
            y: 0,
            width: max(20, pillW - labelStartX - chevronW - 14),
            height: btnH
        )

        // MARK: Contextual Sub-Bar Frame
        let hasSubBar = m.subBarRect.height > 0.5
        contextSubBar.isHidden = !hasSubBar
        contextSubBar.frame = CGRect(x: m.subBarRect.x, y: m.subBarRect.y, width: m.subBarRect.width, height: m.subBarRect.height)
        contextSubBarDivider.frame = CGRect(x: 0, y: contextSubBar.bounds.height - hairline, width: contextSubBar.bounds.width, height: hairline)
        if hasSubBar {
            layoutContextSubBarContents()
        }

        // MARK: Code Canvas Frame
        codeCanvas.frame = CGRect(
            x: CGFloat(m.gutterRect.x),
            y: CGFloat(m.codeRect.y),
            width: CGFloat(m.gutterRect.width + m.codeRect.width),
            height: CGFloat(m.codeRect.height)
        )
        loadingOverlay.center = codeCanvas.center

        // MARK: Optional Thumb Rail Frame
        let showRail = preferences.showThumbRail && m.railRect.width > 1
        railView.isHidden = !showRail
        if showRail {
            railView.frame = CGRect(x: m.railRect.x, y: m.railRect.y, width: m.railRect.width, height: m.railRect.height)
            let divX = (tunables.railSide == .left) ? (railView.bounds.width - hairline) : 0
            railDivider.frame = CGRect(x: divX, y: 0, width: hairline, height: railView.bounds.height)

            let keyW: CGFloat = max(48, railView.bounds.width - 12)
            let keyX: CGFloat = (railView.bounds.width - keyW) * 0.5
            let gap: CGFloat = 10
            var y = railView.bounds.height - 24

            y -= 76
            nextButton.frame = CGRect(x: keyX, y: y, width: keyW, height: 76)
            y -= (gap + 56)
            backButton.frame = CGRect(x: keyX, y: y, width: keyW, height: 56)
            y -= (gap + 56)
            prevButton.frame = CGRect(x: keyX, y: y, width: keyW, height: 56)
            mapButton.frame = CGRect(x: keyX, y: 12, width: keyW, height: 52)
        }

        // MARK: Draft B Docked 3-Zone Bottom Toolbar Frame
        stripView.frame = CGRect(x: m.stripRect.x, y: m.stripRect.y, width: m.stripRect.width, height: m.stripRect.height)
        stripDivider.frame = CGRect(x: 0, y: 0, width: stripView.bounds.width, height: hairline)
        layoutBottomToolbarContents()

        // MARK: Decision & Push Cards
        decisionCard.frame = codeCanvas.frame
        let pad: CGFloat = 28
        let cw = decisionCard.bounds.width - pad * 2
        decisionTitleLabel.frame = CGRect(x: pad, y: 48, width: cw, height: 76)
        decisionStatsLabel.frame = CGRect(x: pad, y: 132, width: cw, height: 96)
        let btnW = min(220, (cw - 80) * 0.5)
        noButton.frame = CGRect(x: pad, y: 280, width: btnW, height: 110)
        yesButton.frame = CGRect(x: decisionCard.bounds.width - pad - btnW, y: 280, width: btnW, height: 110)
        backToCodeButton.frame = CGRect(x: pad, y: 430, width: cw, height: 48)

        pushCard.frame = codeCanvas.frame
        pushTitleLabel.frame = CGRect(x: pad, y: 48, width: cw, height: 130)
        pushStartButton.frame = CGRect(x: pad, y: 200, width: min(320, cw), height: 68)
        pushConfirmButton.frame = CGRect(x: pad, y: 470, width: min(320, cw), height: 68)
        pushStatusLabel.frame = CGRect(x: pad, y: 554, width: cw, height: 72)
        pushBackToCodeButton.frame = CGRect(x: pad, y: 290, width: 120, height: 44)

        edgeAuditBanner.frame = CGRect(x: m.topBarRect.x, y: m.codeRect.y, width: m.topBarRect.width, height: 28)
        layoutAgentBannerFrame()
        layoutUndoToastFrame()
        layoutNavigatorDrawerFrames()
    }

    private func layoutContextSubBarContents() {
        let w = contextSubBar.bounds.width
        let h = contextSubBar.bounds.height
        let padX: CGFloat = 10
        let itemH: CGFloat = 30
        let itemY = (h - itemH) * 0.5

        if !diveStack.isEmpty {
            compareModeControl.isHidden = true
            compareDetailControl.isHidden = true
            compareMethodButton.isHidden = true
            compareTargetButton.isHidden = true
            compareDoneButton.isHidden = true

            diveBackButton.isHidden = false
            let backW = max(72, diveBackButton.sizeThatFits(CGSize(width: 150, height: itemH)).width)
            diveBackButton.frame = CGRect(x: padX, y: itemY, width: backW, height: itemH)

            var leftX = padX + backW + 8
            if diveStack.count > 1 {
                diveDiffButton.isHidden = false
                let diffW = max(62, diveDiffButton.sizeThatFits(CGSize(width: 140, height: itemH)).width)
                diveDiffButton.frame = CGRect(x: leftX, y: itemY, width: diffW, height: itemH)
                leftX += diffW + 8
            } else {
                diveDiffButton.isHidden = true
            }

            divePathLabel.isHidden = false
            divePathLabel.frame = CGRect(x: leftX, y: 0, width: max(40, w - leftX - padX), height: h)
        } else if activeComparison != nil {
            diveBackButton.isHidden = true
            diveDiffButton.isHidden = true
            divePathLabel.isHidden = true

            compareModeControl.isHidden = false
            compareDoneButton.isHidden = false

            let exitFit = ceil(compareDoneButton.sizeThatFits(CGSize(width: 100, height: itemH)).width)
            let doneW = max(56, min(80, exitFit))
            let doneX = w - padX - doneW
            compareDoneButton.frame = CGRect(x: doneX, y: itemY, width: doneW, height: itemH)

            let segFit = ceil(compareModeControl.sizeThatFits(CGSize(width: 340, height: itemH)).width) + 8
            let segMaxW = max(140, min(300, w * 0.44))
            let segW = min(segMaxW, max(120, segFit))
            compareModeControl.frame = CGRect(x: padX, y: itemY, width: segW, height: itemH)

            var leftX = padX + segW + 8
            if shouldShowCompareDetailControl {
                let compactDetail = w < 640
                compareDetailControl.setTitle(compactDetail ? "Δ" : "Interdiff", forSegmentAt: 0)
                compareDetailControl.setTitle("Full", forSegmentAt: 1)
                let detailFit = ceil(compareDetailControl.sizeThatFits(CGSize(width: 170, height: itemH)).width) + 6
                let availForDetail = max(0, doneX - 8 - leftX)
                if availForDetail >= 74 {
                    compareDetailControl.isHidden = false
                    let detailW = min(availForDetail, max(74, detailFit))
                    compareDetailControl.frame = CGRect(x: leftX, y: itemY, width: detailW, height: itemH)
                    leftX += detailW + 8
                } else {
                    compareDetailControl.isHidden = true
                }
                compareMethodButton.isHidden = true
            } else if shouldShowCompareMethodButton {
                compareDetailControl.isHidden = true
                let methodFit = ceil(compareMethodButton.sizeThatFits(CGSize(width: 190, height: itemH)).width)
                let availForMethod = max(0, doneX - 8 - leftX)
                if availForMethod >= 72 {
                    compareMethodButton.isHidden = false
                    let methodW = min(availForMethod, min(176, max(72, methodFit)))
                    compareMethodButton.frame = CGRect(x: leftX, y: itemY, width: methodW, height: itemH)
                    leftX += methodW + 8
                } else {
                    compareMethodButton.isHidden = true
                }
            } else {
                compareDetailControl.isHidden = true
                compareMethodButton.isHidden = true
            }

            let targetMaxW = doneX - 8 - leftX
            if targetMaxW >= 68 {
                compareTargetButton.isHidden = false
                let targetFitW = ceil(compareTargetButton.sizeThatFits(CGSize(width: targetMaxW, height: itemH)).width)
                let targetW = min(targetMaxW, max(68, targetFitW))
                compareTargetButton.frame = CGRect(x: doneX - 8 - targetW, y: itemY, width: targetW, height: itemH)
            } else {
                compareTargetButton.isHidden = true
            }
        }
    }

    private func layoutBottomToolbarContents() {
        let w = stripView.bounds.width
        let barContentH = max(44, stripView.bounds.height - CGFloat(layoutMetrics.safeAreaBottom))
        let itemH: CGFloat = 34
        let itemY = (barContentH - itemH) * 0.5
        let padX: CGFloat = 12

        // Left Zone: Smart Stepper (Commits / Compare Commits / Net Files / Range Pairs)
        let chevW: CGFloat = 32
        let counterW: CGFloat = (activeComparison != nil && activeComparison?.mode != .perCommit) ? 76 : 62
        let stepperW = chevW * 2 + counterW
        commitStepperBox.frame = CGRect(x: padX, y: itemY, width: stepperW, height: itemH)
        prevCommitToolbarBtn.frame = CGRect(x: 0, y: 0, width: chevW, height: itemH)
        commitCounterToolbarBtn.frame = CGRect(x: chevW, y: 0, width: counterW, height: itemH)
        nextCommitToolbarBtn.frame = CGRect(x: chevW + counterW, y: 0, width: chevW, height: itemH)

        // Right Zone: Edits + Optional Approve / Reject / Push
        rightToolsStack.layoutIfNeeded()
        let rightSize = rightToolsStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let rightW = rightToolsStack.arrangedSubviews.allSatisfy(\.isHidden) ? 0 : min(w * 0.45, rightSize.width)
        let rightFrame = CGRect(x: w - padX - rightW, y: itemY, width: rightW, height: itemH)
        if rightToolsStack.frame != rightFrame {
            rightToolsStack.frame = rightFrame
        }

        // Center Zone: Files, Whole File / Diff, Compare
        centerToolsStack.layoutIfNeeded()
        let centerSize = centerToolsStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let minCenterX = padX + stepperW + 10
        let maxCenterRight = (rightW > 0 ? (w - padX - rightW - 10) : (w - padX))
        let availCenterW = max(0, maxCenterRight - minCenterX)
        let centerW = min(availCenterW, centerSize.width)
        let idealCenterX = (w - centerW) * 0.5
        let clampedCenterX = max(minCenterX, min(maxCenterRight - centerW, idealCenterX))
        let centerFrame = CGRect(x: clampedCenterX, y: itemY, width: centerW, height: itemH)
        if centerToolsStack.frame != centerFrame {
            centerToolsStack.frame = centerFrame
        }
        lastBottomToolbarWidth = w
    }

    private func layoutUndoToastFrame() {
        guard !undoToastView.isHidden else { return }
        let w = min(340, view.bounds.width - 24)
        let h: CGFloat = 40
        let x = (view.bounds.width - w) * 0.5
        let y = stripView.frame.minY - h - 10
        undoToastView.frame = CGRect(x: x, y: y, width: w, height: h)
        let undoW: CGFloat = 60
        undoToastButton.frame = CGRect(x: w - undoW - 8, y: 4, width: undoW, height: h - 8)
        undoToastLabel.frame = CGRect(x: 14, y: 4, width: max(40, w - undoW - 26), height: h - 8)
    }

    private func layoutNavigatorDrawerFrames() {
        let topY = CGFloat(layoutMetrics.statusHeight)
        let h = max(120, view.bounds.height - topY)
        navigatorBackdrop.frame = CGRect(x: 0, y: topY, width: view.bounds.width, height: h)
        let maxDrawerW = max(220, view.bounds.width - 24)
        let drawerW = min(340, min(maxDrawerW, max(280, view.bounds.width * 0.44)))
        let drawerX: CGFloat = isNavigatorOpen ? (isDraggingNavigatorClose ? navigatorCloseDragOffset : 0) : -drawerW
        navigatorContainer.frame = CGRect(x: drawerX, y: topY, width: drawerW, height: h)
        navigatorHostVC?.view.frame = navigatorContainer.bounds
    }

    private func layoutAgentBannerFrame() {
        let m = layoutMetrics
        let bannerW = max(200, CGFloat(m.gutterRect.width + m.codeRect.width) - 16)
        let bannerH: CGFloat = 40
        agentBanner.frame = CGRect(
            x: CGFloat(m.gutterRect.x) + 8,
            y: CGFloat(m.codeRect.y) + 6,
            width: bannerW,
            height: bannerH
        )

        var rightX = bannerW - 8
        if !agentDismissBtn.isHidden {
            let dismissW: CGFloat = 28
            rightX -= dismissW
            agentDismissBtn.frame = CGRect(x: rightX, y: 6, width: dismissW, height: 28)
            rightX -= 6
        }
        if !agentSecondaryBtn.isHidden {
            let w: CGFloat = 68
            rightX -= w
            agentSecondaryBtn.frame = CGRect(x: rightX, y: 6, width: w, height: 28)
            rightX -= 6
        }
        if !agentPrimaryBtn.isHidden {
            let w: CGFloat = 78
            rightX -= w
            agentPrimaryBtn.frame = CGRect(x: rightX, y: 6, width: w, height: 28)
            rightX -= 8
        }

        let leftX: CGFloat
        if agentSpinner.isAnimating {
            agentSpinner.frame = CGRect(x: 10, y: 10, width: 20, height: 20)
            leftX = 36
        } else {
            leftX = 12
        }
        agentBannerLabel.frame = CGRect(x: leftX, y: 6, width: max(40, rightX - leftX), height: 28)
    }

    private func currentMetrics() -> GridMetrics {
        let narrow = tunables.fontFamily.lowercased().contains("iosevka")
        let measured = CodeCanvasView.measuredCellWidth(
            fontName: tunables.fontFamily,
            size: CGFloat(state.fontSizePt)
        )
        return GridMetrics(
            codeWidthPt: layoutMetrics.codeRect.width,
            fontSizePt: state.fontSizePt,
            tabWidth: tunables.tabWidth,
            narrowFont: narrow,
            measuredCellWidthPt: measured
        )
    }

    private func branchCommitIndex(forSHA sha: String) -> Int? {
        guard !sha.isEmpty, let fixture else { return nil }
        return fixture.commits.firstIndex(where: { $0.sha == sha })
    }

    private func branchCommit(forSHA sha: String) -> Commit? {
        guard let idx = branchCommitIndex(forSHA: sha), let fixture else { return nil }
        return fixture.commits[idx]
    }

    private func hasBranchCommit(sha: String) -> Bool {
        branchCommitIndex(forSHA: sha) != nil
    }

    private func isShowingFullCompareCommit() -> Bool {
        guard let cmp = activeComparison,
              cmp.mode == .perCommit,
              let entry = cmp.currentEntry else {
            return false
        }
        return cmp.isShowingFullCommit(for: entry, hasBranchCommit: hasBranchCommit(sha: entry.commit.sha))
    }

    private func currentDiffContext() -> ActiveDiffContext? {
        guard diveStack.isEmpty else { return nil }
        if let cmp = activeComparison {
            let key = cmp.scopeKey(hasBranchCommit: { self.hasBranchCommit(sha: $0) })
            switch cmp.mode {
            case .netDiff:
                return ActiveDiffContext(
                    scopeKey: key,
                    rawCommit: cmp.response.netDiff,
                    fileSHA: cmp.response.headSha,
                    markExpandedNonAnswerable: false
                )
            case .perCommit:
                if let entry = cmp.currentEntry {
                    if cmp.isShowingFullCommit(for: entry, hasBranchCommit: hasBranchCommit(sha: entry.commit.sha)),
                       let fullCommit = branchCommit(forSHA: entry.commit.sha) {
                        return ActiveDiffContext(
                            scopeKey: key,
                            rawCommit: fullCommit,
                            fileSHA: fullCommit.sha,
                            markExpandedNonAnswerable: false
                        )
                    }
                    return ActiveDiffContext(
                        scopeKey: key,
                        rawCommit: entry.commit,
                        fileSHA: entry.commit.sha,
                        markExpandedNonAnswerable: !entry.decidable
                    )
                }
                return ActiveDiffContext(
                    scopeKey: key,
                    rawCommit: cmp.response.netDiff,
                    fileSHA: cmp.response.headSha,
                    markExpandedNonAnswerable: false
                )
            case .rangeDiff:
                return nil
            }
        }
        guard let fixture, !fixture.commits.isEmpty else { return nil }
        let commit = fixture.commits[min(state.commitIndex, fixture.commits.count - 1)]
        return ActiveDiffContext(
            scopeKey: commit.sha,
            rawCommit: commit,
            fileSHA: commit.sha,
            markExpandedNonAnswerable: false
        )
    }

    private func activeDisplayCommit() -> Commit? {
        if diveStack.isEmpty,
           let ctx = currentDiffContext(),
           displayedEffectiveScopeKey == ctx.scopeKey,
           let effective = displayedEffectiveCommit {
            return effective
        }
        if let cmp = activeComparison {
            switch cmp.mode {
            case .netDiff:
                return cmp.response.netDiff
            case .perCommit:
                guard let entry = cmp.currentEntry else { return nil }
                if cmp.isShowingFullCommit(for: entry, hasBranchCommit: hasBranchCommit(sha: entry.commit.sha)),
                   let fullCommit = branchCommit(forSHA: entry.commit.sha) {
                    return fullCommit
                }
                return entry.commit
            case .rangeDiff:
                return nil
            }
        }
        guard let fixture, !fixture.commits.isEmpty else { return nil }
        return fixture.commits[min(state.commitIndex, fixture.commits.count - 1)]
    }

    private func isCurrentViewDecidable() -> Bool {
        guard diveStack.isEmpty else { return false }
        if let cmp = activeComparison {
            guard cmp.mode == .perCommit,
                  let entry = cmp.currentEntry,
                  entry.decidable,
                  branchCommitIndex(forSHA: entry.commit.sha) != nil else {
                return false
            }
            return true
        }
        return fixture != nil
    }

    private func rebuildDisplayMap() {
        let metrics = currentMetrics()
        lastScrolledStepperIndex = nil
        if let topDive = diveStack.last {
            displayedEffectiveScopeKey = nil
            displayedEffectiveCommit = nil
            displayMap = DisplayMap.buildWholeFile(file: topDive.fileContent, metrics: metrics)
            return
        }
        if let cmp = activeComparison, cmp.mode == .rangeDiff {
            displayedEffectiveScopeKey = nil
            displayedEffectiveCommit = nil
            let r = cmp.response
            let relationText = ComparePresentation.relationLabel(
                relation: r.relation,
                baseMovedCommits: r.baseMovedCommits,
                netDiffMethod: r.netDiffMethod,
                directOnly: cmp.directOnly
            )
            let targetLabel = formatCompareTargetLabel(r, includeSha: true)
            let subtitle = "\(targetLabel) -> \(r.headShortSha) • \(relationText)"
            let key = cmp.scopeKey(forMode: .rangeDiff)
            displayMap = DisplayMap.buildRangeDiff(
                title: "git range-diff vs \(formatCompareTargetLabel(r, includeSha: false))",
                subtitle: subtitle,
                text: r.rangeDiffText ?? "",
                metrics: metrics,
                cacheKey: key,
                collapsedFiles: state.collapsedFiles(forScope: key)
            )
            return
        }
        guard let ctx = currentDiffContext() else {
            displayedEffectiveScopeKey = nil
            displayedEffectiveCommit = nil
            return
        }
        let canExpand = (liveReviewID != nil) && (liveDetail != nil) && !ctx.fileSHA.isEmpty
        var cachedByPath: [String: CachedFileLines] = [:]
        if canExpand {
            for f in ctx.rawCommit.files {
                if let cached = fileLinesCache[FileCacheKey(sha: ctx.fileSHA, path: f.path)] {
                    cachedByPath[f.path] = cached
                }
            }
        }
        let loadingForScope = Set(
            loadingContextGaps.compactMap { $0.scopeKey == ctx.scopeKey ? $0.target : nil }
        )
        let expanded = DiffContextExpander.expandCommit(
            ctx.rawCommit,
            expansionsByFile: contextExpansionsByScope[ctx.scopeKey] ?? [:],
            cachedLinesByPath: cachedByPath,
            contextExpansionEnabled: canExpand,
            loadingGaps: loadingForScope,
            markExpandedNonAnswerable: ctx.markExpandedNonAnswerable
        )
        displayedEffectiveScopeKey = ctx.scopeKey
        displayedEffectiveCommit = expanded.commit
        displayMap = DisplayMap.build(
            expanded: expanded,
            metrics: metrics,
            cacheKey: ctx.scopeKey,
            collapsedFiles: state.collapsedFiles(forScope: ctx.scopeKey)
        )
    }

    private func refreshAllUI(targetScrollY: Double? = nil) {
        let syncedScrollY = syncLayoutMetricsIfNeeded()
        let effectiveScrollY = targetScrollY ?? syncedScrollY
        guard let fixture, let map = displayMap else { return }
        let pal = ThemePalette.forName(tunables.theme)
        let fallbackCommit = fixture.commits[min(state.commitIndex, fixture.commits.count - 1)]
        let currentCommit = activeDisplayCommit() ?? fallbackCommit

        // MARK: Top Bar Commit Pill & Status Dot
        var statusDotColor: UIColor? = nil
        if let dive = diveStack.last {
            scopeLabel.text = "\(dive.filePath) • \(String(dive.sha.prefix(8)))"
        } else if let cmp = activeComparison {
            let r = cmp.response
            switch cmp.mode {
            case .netDiff:
                if cmp.isConflictFallback {
                    statusDotColor = .systemOrange
                } else if r.summary.netFiles > 0 {
                    statusDotColor = .systemIndigo
                } else {
                    statusDotColor = pal.textMuted
                }
                if r.summary.netFiles > 0 {
                    let filesWord = r.summary.netFiles == 1 ? "file" : "files"
                    scopeLabel.text = "All Changes • \(r.summary.netFiles) \(filesWord) (+\(r.summary.netAdded) -\(r.summary.netDeleted))"
                } else if r.summary.changedCommitCount > 0 {
                    let updatesWord = r.summary.changedCommitCount == 1 ? "update" : "updates"
                    scopeLabel.text = "All Changes • No code diff (\(r.summary.changedCommitCount) commit \(updatesWord))"
                } else {
                    scopeLabel.text = "All Changes • Identical to target"
                }
            case .perCommit:
                if let entry = cmp.currentEntry {
                    let showingFull = cmp.isShowingFullCommit(
                        for: entry,
                        hasBranchCommit: hasBranchCommit(sha: entry.commit.sha)
                    )
                    statusDotColor = showingFull ? pal.typeColor : compareEntryDotColor(for: entry.status, palette: pal)
                    var decPrefix = ""
                    if let idx = branchCommitIndex(forSHA: entry.commit.sha) {
                        switch state.decisions[idx] ?? .undecided {
                        case .yes: decPrefix = "✓ "
                        case .no: decPrefix = "✗ "
                        case .undecided: break
                        }
                    }
                    let tag = showingFull ? "Full" : ComparePresentation.statusLabel(entry.status)
                    scopeLabel.text = "\(decPrefix)\(tag) • \(entry.commit.shortSha) • \(entry.commit.subject)"
                } else {
                    statusDotColor = pal.textMuted
                    scopeLabel.text = "No changed commits"
                }
            case .rangeDiff:
                statusDotColor = .systemIndigo
                updateRangeDiffScopeLabel(map: map, response: r, scrollY: effectiveScrollY ?? state.scrollY)
            }
        } else {
            let dotDecision = state.decisions[state.commitIndex] ?? .undecided
            switch dotDecision {
            case .yes: statusDotColor = .systemGreen
            case .no: statusDotColor = .systemRed
            case .undecided: statusDotColor = nil
            }
            scopeLabel.text = "\(currentCommit.shortSha) • \(currentCommit.subject)"
        }

        if let dotColor = statusDotColor {
            commitStatusDot.isHidden = false
            commitStatusDot.backgroundColor = dotColor
        } else {
            commitStatusDot.isHidden = true
        }
        // Re-layout commit pill label padding when dot visibility changes
        let pillW = commitTitleControl.bounds.width
        let pillH = commitTitleControl.bounds.height
        if pillW > 20 && pillH > 10 {
            let dotSize: CGFloat = 7
            let chevronW: CGFloat = 14
            let labelStartX: CGFloat = commitStatusDot.isHidden ? 10 : (10 + dotSize + 7)
            let targetScopeFrame = CGRect(
                x: labelStartX,
                y: 0,
                width: max(20, pillW - labelStartX - chevronW - 14),
                height: pillH
            )
            if scopeLabel.frame != targetScopeFrame {
                scopeLabel.frame = targetScopeFrame
            }
        }

        updateTextSizeButtonAppearance()
        updateTopPushButtonAppearance()
        updateContextSubBar()

        // Optional thumb rail Next button label
        if preferences.showThumbRail {
            let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
            let nextTitle: String
            if state.screen != .code {
                nextTitle = "—"
            } else if !diveStack.isEmpty {
                nextTitle = "Down"
            } else if state.scrollY >= maxScroll - 2.0 {
                nextTitle = (preferences.showDecisionControls && isCurrentViewDecidable()) ? "Decide" : "End"
            } else {
                let remainingRows = max(1, Int(ceil((maxScroll - state.scrollY) / map.metrics.rowHeightPt)))
                nextTitle = "\(remainingRows)r"
            }
            if lastNextRailTitle != nextTitle {
                lastNextRailTitle = nextTitle
                var cfg = nextButton.configuration ?? UIButton.Configuration.plain()
                cfg.title = nextTitle
                nextButton.configuration = cfg
            }
        }

        let pickedToken: RenderToken?
        let selectedRowIndex: Int?
        switch state.pane {
        case let .token(pick):
            pickedToken = pick.primary
            selectedRowIndex = nil
        case let .line(rowIndex, _):
            pickedToken = nil
            selectedRowIndex = rowIndex
        case .closed:
            pickedToken = nil
            selectedRowIndex = nil
        }
        let activeCommitComments = commentsForCurrentCommit()
        let commentedRows = map.commentedRowIndices(
            for: activeCommitComments,
            in: diveStack.isEmpty ? activeDisplayCommit() : nil,
            diveFilePath: diveStack.last?.filePath
        )
        let activeCommitQuestions = questionsForCurrentCommit()
        let questionedRows = map.questionedRowIndices(
            for: activeCommitQuestions,
            in: diveStack.isEmpty ? activeDisplayCommit() : nil,
            diveFilePath: diveStack.last?.filePath
        )
        codeCanvas.configure(
            map: map,
            tunables: tunables,
            gutterWidth: CGFloat(layoutMetrics.gutterRect.width),
            readingLineY: CGFloat(layoutMetrics.readingLineY),
            pickedToken: pickedToken,
            commentedRows: commentedRows,
            questionedRows: questionedRows,
            selectedRowIndex: selectedRowIndex,
            stickyHeadersEnabled: diveStack.isEmpty && tunables.readingLineMode != .top,
            showReadingLine: preferences.showReadingGuide || preferences.showThumbRail,
            targetScrollOffsetY: effectiveScrollY.map { CGFloat($0) }
        )

        switch state.screen {
        case .code:
            decisionCard.isHidden = true
            pushCard.isHidden = true
            updatePeekPane()
        case .decisionCard:
            peekPane.isHidden = true
            pushCard.isHidden = true
            decisionCard.isHidden = false
            let added = currentCommit.files.reduce(0) { $0 + $1.added }
            let deleted = currentCommit.files.reduce(0) { $0 + $1.deleted }
            if let cmp = activeComparison, let entry = cmp.currentEntry {
                let statusTitle = ComparePresentation.statusLabel(entry.status)
                decisionTitleLabel.text = "\(statusTitle): \(entry.commit.subject)"
                decisionStatsLabel.text = "\(entry.commit.shortSha) vs \(cmp.response.againstShortSha) • \(currentCommit.files.count) files (+\(added) / -\(deleted))"
            } else {
                decisionTitleLabel.text = "Commit \(state.commitIndex + 1) of \(fixture.commits.count): \(currentCommit.subject)"
                decisionStatsLabel.text = "\(currentCommit.shortSha) • \(currentCommit.files.count) files (+\(added) / -\(deleted))"
            }
        case let .pushCard(pressedAt, _):
            peekPane.isHidden = true
            decisionCard.isHidden = true
            pushCard.isHidden = false
            let host = liveDetail?.push?.host ?? "github.com"
            let branch = liveDetail?.branch ?? "branch"
            let rewriteWarning = (liveDetail?.push?.rewrites == true) ? "\nWARNING: force pushes over remote branch" : ""
            pushTitleLabel.text = "All \(fixture.commits.count) commits approved!\nRepo: \(fixture.repoName) (\(branch))\nHead: \(fixture.headSha.prefix(12))\nHost: \(host)\(rewriteWarning)"
            pushConfirmButton.isHidden = (pressedAt == nil)
            if pressedAt == nil {
                pushStatusLabel.text = "Tap Push Branch, then confirm below."
            } else {
                pushStatusLabel.text = "Tap Confirm Push below to execute."
            }
        }

        stripView.backgroundColor = pal.chromeBackground
        updateBottomToolbar()
        updateAgentBanner()
        if isNavigatorOpen {
            refreshNavigatorDrawerContent()
        }
    }

    private func updateContextSubBar() {
        let isLight = tunables.theme.lowercased() == "light"
        let pal = ThemePalette.forName(tunables.theme)

        if let dive = diveStack.last {
            contextSubBar.isHidden = false
            contextSubBar.backgroundColor = isLight
                ? UIColor(red: 0.98, green: 0.94, blue: 0.84, alpha: 1.0)
                : UIColor(red: 0.21, green: 0.17, blue: 0.09, alpha: 1.0)

            let returnLabel = (activeComparison != nil) ? "Interdiff" : "Diff"
            let backTitle = diveStack.count > 1 ? "Back" : returnLabel
            let backChanged = applySubBarButtonConfig(
                diveBackButton,
                title: backTitle,
                background: pal.railButtonBackground.withAlphaComponent(0.9),
                foreground: pal.textPrimary
            )
            let diffChanged = applySubBarButtonConfig(
                diveDiffButton,
                title: returnLabel,
                background: pal.typeColor.withAlphaComponent(0.18),
                foreground: pal.typeColor
            )

            let depthTag = diveStack.count > 1 ? " (\(diveStack.count))" : ""
            let pathText = "\(dive.filePath) @ \(String(dive.sha.prefix(8)))\(depthTag)"
            divePathLabel.text = pathText
            divePathLabel.textColor = pal.textPrimary
            let subBarSig = "dive|\(Int(contextSubBar.bounds.width))|\(diveStack.count)|\(backTitle)|\(returnLabel)"
            if backChanged || diffChanged || subBarSig != lastContextSubBarSignature {
                lastContextSubBarSignature = subBarSig
                layoutContextSubBarContents()
            }
        } else if let cmp = activeComparison {
            contextSubBar.isHidden = false
            contextSubBar.backgroundColor = isLight
                ? UIColor(red: 0.90, green: 0.92, blue: 0.99, alpha: 1.0)
                : UIColor(red: 0.14, green: 0.16, blue: 0.27, alpha: 1.0)

            let r = cmp.response
            let modes = cmp.availableModes
            let commitCountBadge = r.summary.changedCommitCount > 0 ? r.summary.changedCommitCount : r.entries.count
            let commitsTitle = commitCountBadge > 0 ? "Commits (\(commitCountBadge))" : "Commits"
            let sig = modes.map(\.rawValue).joined(separator: ",")

            if compareModeControl.numberOfSegments == 0 || compareModeSignature != sig {
                compareModeControl.removeAllSegments()
                for (i, mode) in modes.enumerated() {
                    let title: String
                    switch mode {
                    case .netDiff: title = "Net"
                    case .perCommit: title = commitsTitle
                    case .rangeDiff: title = "Range"
                    }
                    compareModeControl.insertSegment(withTitle: title, at: i, animated: false)
                }
                compareModeOrder = modes
                compareModeSignature = sig
            } else if let commitSegIdx = compareModeOrder.firstIndex(of: .perCommit),
                      compareModeControl.titleForSegment(at: commitSegIdx) != commitsTitle {
                compareModeControl.setTitle(commitsTitle, forSegmentAt: commitSegIdx)
            }

            if let selectedSegIdx = compareModeOrder.firstIndex(of: cmp.mode) {
                if compareModeControl.selectedSegmentIndex != selectedSegIdx {
                    compareModeControl.selectedSegmentIndex = selectedSegIdx
                }
            } else if compareModeControl.numberOfSegments > 0 && compareModeControl.selectedSegmentIndex != 0 {
                compareModeControl.selectedSegmentIndex = 0
            }

            // Contextual middle control:
            // - In Per-Commit: [ Interdiff | Full ] for paired commits, or conflict badge on conflict_fallback
            // - In Net Diff: merge-tree / raw diff / conflict menu when base moved or directOnly enabled
            shouldShowCompareDetailControl = false
            shouldShowCompareMethodButton = false
            compareDetailControl.isHidden = true
            compareMethodButton.isHidden = true
            var methodChanged = false
            if cmp.mode == .perCommit, let entry = cmp.currentEntry {
                let hasBranch = hasBranchCommit(sha: entry.commit.sha)
                if cmp.canToggleFullCommit(for: entry, hasBranchCommit: hasBranch) {
                    shouldShowCompareDetailControl = true
                    compareDetailControl.isHidden = false
                    let isFull = cmp.isShowingFullCommit(for: entry, hasBranchCommit: hasBranch)
                    let desiredIdx = isFull ? 1 : 0
                    if compareDetailControl.selectedSegmentIndex != desiredIdx {
                        compareDetailControl.selectedSegmentIndex = desiredIdx
                    }
                } else if entry.interdiffMode == "conflict_fallback" {
                    shouldShowCompareMethodButton = true
                    compareMethodButton.isHidden = false
                    methodChanged = configureCompareConflictMethodButton(
                        title: "Conflict • Full",
                        note: entry.interdiffNote ?? "Merge-tree conflicted; showing full commit diff.",
                        palette: pal,
                        cmp: cmp
                    )
                }
            } else if cmp.mode == .netDiff && (r.baseMovedCommits > 0 || cmp.directOnly || cmp.isConflictFallback) {
                shouldShowCompareMethodButton = true
                compareMethodButton.isHidden = false
                methodChanged = configureNetDiffMethodButton(cmp: cmp, palette: pal)
            }

            let targetLabel = formatCompareTargetLabel(r, includeSha: false)
            let targetChanged = applySubBarButtonConfig(
                compareTargetButton,
                title: "vs \(targetLabel)",
                background: pal.railButtonBackground.withAlphaComponent(0.9),
                foreground: pal.textPrimary,
                truncateMiddle: true
            )
            let doneChanged = applySubBarButtonConfig(
                compareDoneButton,
                title: "Exit",
                symbol: "xmark",
                symbolPointSize: 10,
                symbolWeight: .bold,
                imagePadding: 4,
                background: UIColor.systemRed.withAlphaComponent(isLight ? 0.13 : 0.20),
                foreground: UIColor.systemRed
            )

            let subBarSig = "cmp|\(Int(contextSubBar.bounds.width))|\(sig)|\(commitsTitle)|\(cmp.mode.rawValue)|\(shouldShowCompareDetailControl)|\(shouldShowCompareMethodButton)|\(targetLabel)"
            if methodChanged || targetChanged || doneChanged || subBarSig != lastContextSubBarSignature {
                lastContextSubBarSignature = subBarSig
                layoutContextSubBarContents()
            }
        } else {
            contextSubBar.isHidden = true
            lastContextSubBarSignature = ""
        }
    }

    private func compareEntryDotColor(for status: String, palette pal: ThemePalette) -> UIColor {
        switch status {
        case "reworked": return .systemOrange
        case "new": return .systemGreen
        case "dropped": return .systemRed
        case "message_only": return .systemPurple
        default: return pal.textMuted
        }
    }

    private func updateRangeDiffScopeLabel(map: DisplayMap, response r: ReviewCompareResponse, scrollY: Double) {
        if let pos = map.activeRangeDiffPairPosition(atY: scrollY), pos < map.rangeDiffPairs.count {
            let pair = map.rangeDiffPairs[pos]
            let detail = pair.subject.isEmpty ? pair.title : pair.subject
            scopeLabel.text = "Range \(pos + 1)/\(map.rangeDiffPairs.count) • \(detail)"
        } else {
            scopeLabel.text = "Range-Diff • \(r.summary.reworked) reworked, \(r.summary.new) new"
        }
    }

    @discardableResult
    private func configureNetDiffMethodButton(cmp: CompareSessionState, palette pal: ThemePalette) -> Bool {
        let r = cmp.response
        let isConflict = cmp.isConflictFallback
        let title: String
        let symbol: String
        if isConflict {
            title = "Conflict • Raw"
            symbol = "exclamationmark.triangle.fill"
        } else if cmp.directOnly {
            title = "Raw diff"
            symbol = "chevron.down"
        } else {
            title = r.baseMovedCommits > 0 ? "Base +\(r.baseMovedCommits) stripped" : "Merge-tree"
            symbol = "chevron.down"
        }

        let changed = applySubBarButtonConfig(
            compareMethodButton,
            title: title,
            symbol: symbol,
            symbolPointSize: 10,
            symbolWeight: .semibold,
            imagePadding: 4,
            background: isConflict
                ? UIColor.systemOrange.withAlphaComponent(0.20)
                : pal.railButtonBackground.withAlphaComponent(0.9),
            foreground: isConflict ? UIColor.systemOrange : pal.textPrimary
        )

        let menuTitle: String
        if let note = r.netDiffNote, !note.isEmpty {
            menuTitle = note
        } else {
            menuTitle = ComparePresentation.relationLabel(
                relation: r.relation,
                baseMovedCommits: r.baseMovedCommits,
                netDiffMethod: r.netDiffMethod,
                directOnly: cmp.directOnly
            )
        }
        let menuSig = "net|\(menuTitle)|\(cmp.directOnly)|\(isConflict)|\(cmp.hasEntries)|\(cmp.hasRangeDiff)"
        if menuSig != lastCompareMethodMenuSignature {
            lastCompareMethodMenuSignature = menuSig
            var actions: [UIAction] = []
            actions.append(UIAction(
                title: "Strip upstream changes (merge-tree)",
                image: UIImage(systemName: "arrow.triangle.merge"),
                state: cmp.directOnly ? .off : .on
            ) { [weak self] _ in
                guard let self, let active = self.activeComparison, active.directOnly else { return }
                self.reloadComparison(against: active.response.againstRef, directOnly: false)
            })
            actions.append(UIAction(
                title: "Raw two-dot diff (include upstream)",
                image: UIImage(systemName: "arrow.left.arrow.right"),
                state: cmp.directOnly ? .on : .off
            ) { [weak self] _ in
                guard let self, let active = self.activeComparison, !active.directOnly else { return }
                self.reloadComparison(against: active.response.againstRef, directOnly: true)
            })
            if isConflict && cmp.hasEntries {
                actions.append(UIAction(
                    title: "Inspect Per-Commit Interdiffs",
                    image: UIImage(systemName: "list.bullet")
                ) { [weak self] _ in
                    self?.switchCompareMode(.perCommit)
                })
            }
            if isConflict && cmp.hasRangeDiff {
                actions.append(UIAction(
                    title: "Open git range-diff",
                    image: UIImage(systemName: "text.alignleft")
                ) { [weak self] _ in
                    self?.switchCompareMode(.rangeDiff)
                })
            }
            compareMethodButton.menu = UIMenu(title: menuTitle, children: actions)
        }
        return changed
    }

    @discardableResult
    private func configureCompareConflictMethodButton(
        title: String,
        note: String,
        palette pal: ThemePalette,
        cmp: CompareSessionState
    ) -> Bool {
        let changed = applySubBarButtonConfig(
            compareMethodButton,
            title: title,
            symbol: "exclamationmark.triangle.fill",
            symbolPointSize: 10,
            symbolWeight: .semibold,
            imagePadding: 4,
            background: UIColor.systemOrange.withAlphaComponent(0.20),
            foreground: UIColor.systemOrange
        )

        let menuSig = "conflict|\(note)|\(cmp.hasRangeDiff)"
        if menuSig != lastCompareMethodMenuSignature {
            lastCompareMethodMenuSignature = menuSig
            var actions: [UIAction] = []
            if cmp.hasRangeDiff {
                actions.append(UIAction(
                    title: "View in git range-diff",
                    image: UIImage(systemName: "text.alignleft")
                ) { [weak self] _ in
                    self?.switchCompareMode(.rangeDiff)
                })
            }
            actions.append(UIAction(
                title: "View Net Diff",
                image: UIImage(systemName: "arrow.left.arrow.right")
            ) { [weak self] _ in
                self?.switchCompareMode(.netDiff)
            })
            compareMethodButton.menu = UIMenu(title: note, children: actions)
        }
        return changed
    }

    private func currentPeekTypography() -> PeekTypographyMetrics {
        PeekTypographyMetrics(
            fontSizePt: state.fontSizePt,
            min: tunables.minFontSizePt,
            max: tunables.maxFontSizePt
        )
    }

    private func logicalTokenKey(for tok: RenderToken, in map: DisplayMap) -> String {
        let rowKindTag: String
        if tok.rowIndex >= 0 && tok.rowIndex < map.rows.count {
            rowKindTag = String(describing: map.rows[tok.rowIndex].kind)
        } else {
            rowKindTag = "f\(tok.fileIndex):l\(tok.lineNo)"
        }
        return "\(rowKindTag):\(tok.sourceCharStart)"
    }

    private func reanchorAfterDisplayMapRebuild(
        oldMap: DisplayMap,
        oldPane: PaneState,
        oldScrollY: Double
    ) -> Double? {
        guard let newMap = displayMap else { return nil }
        let anchor = oldMap.readingLineAnchor(scrollY: oldScrollY, readingLineY: layoutMetrics.readingLineY)
        if oldPane != .closed {
            let reanchored = DisplayMap.reanchorPane(oldPane, from: oldMap, to: newMap)
            state.pane = reanchored
            if reanchored == .closed {
                triggerLivePeekIfNeeded()
            }
        }
        if let paneScrollY = DisplayMap.scrollYPreservingPane(
            oldPane: oldPane,
            newPane: state.pane,
            oldMap: oldMap,
            newMap: newMap,
            oldScrollY: oldScrollY,
            viewportHeight: layoutMetrics.codeRect.height
        ) {
            state.scrollY = paneScrollY
            return paneScrollY
        }
        if let anchor {
            let y = newMap.scrollY(
                forAnchor: anchor,
                readingLineY: layoutMetrics.readingLineY,
                viewportHeight: layoutMetrics.codeRect.height
            )
            state.scrollY = y
            return y
        }
        return nil
    }

    private func setPeekHeader(_ attributedTitle: NSAttributedString) {
        peekHeadButton.setAttributedTitle(attributedTitle, for: .normal)
        peekHeadButton.accessibilityLabel = attributedTitle.string
    }

    private func setPeekBody(_ document: PeekDocument, contentKey: String) {
        let pal = ThemePalette.forName(tunables.theme)
        let typo = currentPeekTypography()
        let renderSig = "\(contentKey)|\(tunables.theme)|\(tunables.fontFamily)|\(Int(typo.bodyFontSizePt))|\(tunables.tabWidth)"
        guard renderSig != lastPeekRenderSignature else { return }

        let contentChanged = (contentKey != lastPeekContentKey)
        let priorOffset = peekBodyText.contentOffset
        peekBodyText.attributedText = PeekAttributedBuilder.build(
            document: document,
            palette: pal,
            fontFamily: tunables.fontFamily,
            typography: typo
        )
        lastPeekRenderSignature = renderSig
        if contentChanged {
            lastPeekContentKey = contentKey
            peekBodyText.setContentOffset(.zero, animated: false)
        } else {
            peekBodyText.setContentOffset(priorOffset, animated: false)
        }
    }

    private func updatePeekTextSizeControls() {
        let pal = ThemePalette.forName(tunables.theme)
        let canDecrease = state.fontSizePt > tunables.minFontSizePt
        let canIncrease = state.fontSizePt < tunables.maxFontSizePt
        let effectiveDefault = preferences.effectiveFontSize(for: serverTunables)
        let isUnsaved = (state.fontSizePt != effectiveDefault)

        peekTextSizeBox.backgroundColor = pal.railButtonBackground
        peekTextSizeBox.layer.borderColor = pal.border.withAlphaComponent(0.45).cgColor
        peekTextSizeSep1.backgroundColor = pal.border.withAlphaComponent(0.45)
        peekTextSizeSep2.backgroundColor = pal.border.withAlphaComponent(0.45)

        peekTextSizeDecreaseButton.isEnabled = canDecrease
        peekTextSizeDecreaseButton.alpha = canDecrease ? 1.0 : 0.35
        peekTextSizeDecreaseButton.setTitleColor(pal.textPrimary, for: .normal)

        peekTextSizeValueButton.setTitle("\(state.fontSizePt)pt", for: .normal)
        peekTextSizeValueButton.setTitleColor(isUnsaved ? pal.typeColor : pal.textMuted, for: .normal)
        peekTextSizeValueButton.accessibilityLabel = "Text Size \(state.fontSizePt) points"

        peekTextSizeIncreaseButton.isEnabled = canIncrease
        peekTextSizeIncreaseButton.alpha = canIncrease ? 1.0 : 0.35
        peekTextSizeIncreaseButton.setTitleColor(pal.textPrimary, for: .normal)
    }

    private func updatePeekPane() {
        guard let map = displayMap else {
            peekPane.isHidden = true
            lastPeekContentKey = ""
            lastPeekRenderSignature = ""
            return
        }
        let commit = activeDisplayCommit()
        let pal = ThemePalette.forName(tunables.theme)
        let typo = currentPeekTypography()
        peekSourceLabel.font = PeekAttributedBuilder.sourceFont(fontFamily: tunables.fontFamily, typography: typo)

        switch state.pane {
        case .closed:
            peekPane.isHidden = true
            lastPeekContentKey = ""
            lastPeekRenderSignature = ""
            lastPeekActionSignature = ""

        case let .token(pick):
            peekPane.isHidden = false
            let tok = pick.primary
            let tokKey = logicalTokenKey(for: tok, in: map)
            let filePath = commit.map { activeFilePath(for: tok, in: $0) } ?? (diveStack.last?.filePath ?? "")

            if showingRefsInPane, let refs = currentRefs, let sites = refs.sites, !sites.isEmpty {
                let idx = max(0, min(sites.count - 1, currentRefIndex))
                let site = sites[idx]
                let tag = site.inChange ? "in change" : "repo"
                setPeekHeader(PeekAttributedBuilder.referenceHeaderTitle(
                    index: idx,
                    total: sites.count,
                    path: site.path,
                    line: site.line,
                    palette: pal,
                    fontFamily: tunables.fontFamily,
                    typography: typo
                ))
                let goHint = !site.path.hasPrefix("/") ? " • tap header to Go" : ""
                peekSourceLabel.text = "\(refs.source) • \(tag) • \(refs.latencyMs) ms\(goHint)"
                let doc = PeekDocument.build(
                    referenceSite: site,
                    language: currentPeek?.language ?? "",
                    tabWidth: tunables.tabWidth
                )
                setPeekBody(doc, contentKey: "ref:\(tokKey):\(idx):\(site.path):\(site.line)")
            } else {
                setPeekHeader(PeekAttributedBuilder.tokenHeaderTitle(
                    token: tok,
                    palette: pal,
                    fontFamily: tunables.fontFamily,
                    typography: typo
                ))
                if isLoadingPeek {
                    peekSourceLabel.text = "Asking live LSP • \(filePath):\(tok.lineNo)..."
                    setPeekBody(PeekDocument.plain("", style: .muted), contentKey: "loading:\(tokKey)")
                } else if let peek = currentPeek, peek.found {
                    let goHint = (peek.definition?.inRepo == true) ? " • tap header to Go" : ""
                    peekSourceLabel.text = "\(peek.source) • \(peek.latencyMs) ms\(goHint)"
                    let doc = PeekDocument.build(peek: peek, tabWidth: tunables.tabWidth)
                    let defKey = peek.definition.map { "\($0.path):\($0.line)" } ?? ""
                    setPeekBody(doc, contentKey: "peek:\(tokKey):\(peek.source):\(defKey)")
                } else if liveReviewID != nil && tok.answerable {
                    let src = currentPeek?.source ?? "no answer"
                    peekSourceLabel.text = "\(src) • \(filePath):\(tok.lineNo)"
                    setPeekBody(
                        PeekDocument.plain("No definition or hover returned at this position.", style: .muted),
                        contentKey: "empty:\(tokKey):\(src)"
                    )
                } else if tok.answerable {
                    peekSourceLabel.text = "Bundled fixture • \(filePath):\(tok.lineNo) (open live branch for gopls/rust-analyzer)"
                    setPeekBody(
                        PeekDocument.plain("Token: \(tok.text)\nPick->paint: \(String(format: "%.2f ms", codeCanvas.lastPickToPaintMs))", style: .muted),
                        contentKey: "fixture:\(tokKey)"
                    )
                } else {
                    peekSourceLabel.text = "text only • \(filePath):\(tok.lineNo)"
                    setPeekBody(PeekDocument.plain("Use Ask AI, Fix, or Copy below.", style: .muted), contentKey: "copy:\(tokKey)")
                }
            }
            updatePeekTextSizeControls()
            rebuildPeekActionBar()
            positionPeekPane(avoidingContentY: pick.primaryGlyphRect.minY, rowHeight: map.metrics.rowHeightPt)

        case let .line(rowIndex, lineNo):
            peekPane.isHidden = false
            let selectedRow: DisplayRow? = (rowIndex >= 0 && rowIndex < map.rows.count) ? map.rows[rowIndex] : nil
            let isCommitMessageRow = (selectedRow?.commitMessageLine != nil)
            let lineAnchor = resolveAnchorForSelectedLine(rowIndex: rowIndex, tokenText: nil)
            let existingNotes = lineAnchor.map { commentsMatching(anchor: $0) } ?? []
            let existingQuestions = lineAnchor.map { questionsMatching(anchor: $0) } ?? []

            if isCommitMessageRow {
                let effectiveLine = selectedRow?.commitMessageLine ?? lineNo
                let headerText = (selectedRow?.kind == .commitHeader || effectiveLine <= 1)
                    ? "Commit Subject"
                    : "Commit Message • Line \(effectiveLine)"
                setPeekHeader(PeekAttributedBuilder.plainHeaderTitle(
                    headerText,
                    palette: pal,
                    fontFamily: tunables.fontFamily,
                    typography: typo
                ))
                if !existingNotes.isEmpty || !existingQuestions.isEmpty {
                    var parts: [String] = []
                    if !existingNotes.isEmpty {
                        parts.append("\(existingNotes.count) queued note\(existingNotes.count == 1 ? "" : "s")")
                    }
                    if !existingQuestions.isEmpty {
                        parts.append("\(existingQuestions.count) Q&A\(existingQuestions.count == 1 ? "" : "s")")
                    }
                    peekSourceLabel.text = "Commit message • " + parts.joined(separator: " • ")
                } else if liveReviewID != nil && canEditCurrentView() {
                    peekSourceLabel.text = "Commit message • Ask AI, edit directly, or Fix with AI"
                } else if liveReviewID != nil {
                    peekSourceLabel.text = "Commit message • tap Ask AI"
                } else {
                    peekSourceLabel.text = "Commit message"
                }
            } else {
                setPeekHeader(PeekAttributedBuilder.plainHeaderTitle(
                    "Line \(lineNo)",
                    palette: pal,
                    fontFamily: tunables.fontFamily,
                    typography: typo
                ))
                if !existingNotes.isEmpty || !existingQuestions.isEmpty {
                    var parts: [String] = []
                    if !existingNotes.isEmpty {
                        parts.append("\(existingNotes.count) queued note\(existingNotes.count == 1 ? "" : "s")")
                    }
                    if !existingQuestions.isEmpty {
                        parts.append("\(existingQuestions.count) Q&A\(existingQuestions.count == 1 ? "" : "s")")
                    }
                    peekSourceLabel.text = "Selected line • " + parts.joined(separator: " • ")
                } else if liveReviewID != nil && canEditCurrentView() {
                    peekSourceLabel.text = "Selected line • Ask AI or Fix with agent"
                } else if liveReviewID != nil {
                    peekSourceLabel.text = "Selected line • tap Ask AI"
                } else {
                    peekSourceLabel.text = "Selected line"
                }
            }

            var docLines: [PeekLine]
            if isCommitMessageRow {
                let displayText: String
                if let anchor = lineAnchor {
                    displayText = anchor.lineText
                } else {
                    displayText = selectedRow?.text ?? ""
                }
                if displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    docLines = PeekDocument.plain("(blank line)", style: .muted).lines
                } else {
                    let style: PeekRunStyle = (selectedRow?.kind == .commitHeader) ? .sectionHeader : .plain
                    docLines = PeekDocument.plain(displayText, style: style).lines
                }
            } else if let selectedRow {
                docLines = PeekDocument.build(displayRow: selectedRow).lines
            } else {
                docLines = []
            }
            if !existingNotes.isEmpty {
                docLines.append(PeekLine(runs: [PeekRun(text: "────────────────────────────", style: .divider)]))
                for note in existingNotes {
                    docLines.append(PeekLine(runs: [
                        PeekRun(text: "[\(note.status.uppercased())] ", style: .bold),
                        PeekRun(text: note.body, style: .plain),
                    ]))
                }
            }
            if !existingQuestions.isEmpty {
                docLines.append(PeekLine(runs: [PeekRun(text: "────────────────────────────", style: .divider)]))
                for q in existingQuestions.prefix(2) {
                    docLines.append(PeekLine(runs: [
                        PeekRun(text: "[Q&A] ", style: .bold),
                        PeekRun(text: q.latestQuestionText, style: .plain),
                    ]))
                    if q.isRunning {
                        docLines.append(PeekLine(runs: [
                            PeekRun(text: "  › \(q.latestProgressLine)", style: .muted),
                        ]))
                    } else if let ans = q.latestAnswerText, !ans.isEmpty {
                        let compact = ans
                            .replacingOccurrences(of: "\n", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let preview = compact.count > 140 ? String(compact.prefix(140)) + "…" : compact
                        docLines.append(PeekLine(runs: [
                            PeekRun(text: "  \(preview)", style: .muted),
                        ]))
                    }
                }
            }
            let noteSig = existingNotes.map { "\($0.id):\($0.status)" }.joined(separator: ",")
            let qSig = existingQuestions.map { "\($0.id):\($0.status):\($0.turns.count)" }.joined(separator: ",")
            let rowIdentity: String
            if isCommitMessageRow {
                rowIdentity = "msg:\(selectedRow?.commitMessageLine ?? lineNo)"
            } else if let kind = selectedRow?.kind {
                rowIdentity = "line:\(kind):\(lineNo)"
            } else {
                rowIdentity = "line:\(rowIndex):\(lineNo)"
            }
            setPeekBody(PeekDocument(lines: docLines), contentKey: "\(rowIdentity):\(noteSig):\(qSig)")
            updatePeekTextSizeControls()
            rebuildPeekActionBar()
            positionPeekPane(avoidingContentY: map.rowTopY(rowIndex), rowHeight: map.metrics.rowHeightPt)
        }
    }

    private func rebuildPeekActionBar() {
        let pal = ThemePalette.forName(tunables.theme)
        var actions: [(title: String, symbol: String?, id: String, selector: Selector, accent: Bool, tint: UIColor?)] = []
        switch state.pane {
        case .closed:
            for v in peekActionStack.arrangedSubviews {
                peekActionStack.removeArrangedSubview(v)
                v.removeFromSuperview()
            }
            lastPeekActionSignature = ""
            return
        case let .token(pick):
            if showingRefsInPane, let refs = currentRefs, (refs.sites?.isEmpty == false) {
                actions = [
                    ("Prev", "chevron.left", "revue.peek.prevRef", #selector(tapPrevRef), false, nil),
                    ("Next", "chevron.right", "revue.peek.nextRef", #selector(tapNextRef), false, nil),
                    ("Go", "arrow.up.right", "revue.peek.goRef", #selector(tapGoCurrentRef), true, nil),
                    ("Def", "doc.text.magnifyingglass", "revue.peek.backToDef", #selector(tapShowDefInPane), false, nil),
                ]
            } else {
                if currentPeek?.definition?.inRepo == true {
                    actions.append(("Go to Def", "arrow.up.right", "revue.peek.go", #selector(tapGoDive), true, nil))
                }
                if liveReviewID != nil && pick.primary.answerable {
                    let refsTitle = currentRefs.map { "Refs (\($0.count))" } ?? "Refs"
                    actions.append((refsTitle, "list.bullet.rectangle", "revue.peek.refs", #selector(tapRefs), false, nil))
                }
                if liveReviewID != nil, let tokenAnchor = activeSelectionAnchor() {
                    let existingTokenQs = questionsMatching(anchor: tokenAnchor)
                    let askTokenTitle = existingTokenQs.isEmpty ? "Ask AI" : "Q&A (\(existingTokenQs.count))"
                    actions.append((askTokenTitle, "questionmark.bubble", "revue.peek.askToken", #selector(tapAskSelectedLine), true, .systemIndigo))
                }
                if liveReviewID != nil && canEditCurrentView() {
                    actions.append(("Fix Line", "sparkles", "revue.peek.fixToken", #selector(tapFixSelectedLine), true, nil))
                }
                if onQuoteInThread != nil {
                    actions.append(("Quote", "text.quote", "revue.peek.quoteInThread", #selector(tapQuoteInThread), false, nil))
                }
                actions.append(("Copy", "doc.on.doc", "revue.peek.copy", #selector(tapCopy), false, nil))
                if let alt = pick.secondary {
                    actions.append(("or: \(alt.text)", nil, "revue.peek.orChip", #selector(tapOrChip), false, nil))
                }
            }
        case let .line(rowIndex, _):
            let isCommitMessageRow = (displayMap != nil && rowIndex >= 0 && rowIndex < displayMap!.rows.count && displayMap!.rows[rowIndex].commitMessageLine != nil)
            let lineAnchor = resolveAnchorForSelectedLine(rowIndex: rowIndex, tokenText: nil)
            let existingLineQs = lineAnchor.map { questionsMatching(anchor: $0) } ?? []
            let askTitle = existingLineQs.isEmpty ? "Ask AI" : "Q&A (\(existingLineQs.count))"
            if isCommitMessageRow {
                if liveReviewID != nil && lineAnchor != nil {
                    actions.append((askTitle, "questionmark.bubble", "revue.peek.askCommitMessage", #selector(tapAskSelectedLine), true, .systemIndigo))
                }
                if liveReviewID != nil && canEditCurrentView() {
                    actions.append(("Fix with AI", "sparkles", "revue.peek.fixCommitMessage", #selector(tapFixSelectedLine), true, nil))
                    actions.append(("Edit Message", "pencil", "revue.peek.editCommitMessage", #selector(tapEditCommitMessageDirectly), true, nil))
                }
                actions.append(("Copy", "doc.on.doc", "revue.peek.copy", #selector(tapCopy), false, nil))
            } else {
                if liveReviewID != nil && lineAnchor != nil {
                    actions.append((askTitle, "questionmark.bubble", "revue.peek.askLine", #selector(tapAskSelectedLine), true, .systemIndigo))
                }
                if liveReviewID != nil && canEditCurrentView() {
                    actions.append(("Fix Line", "sparkles", "revue.peek.fixLine", #selector(tapFixSelectedLine), true, nil))
                }
                if diveStack.isEmpty,
                   let map = displayMap,
                   let fi = map.fileIndex(forRowIndex: rowIndex),
                   map.collapsibleFileIndices.contains(fi) {
                    let isCollapsed = map.collapsedFiles.contains(fi)
                    actions.append((
                        isCollapsed ? "Expand File" : "Collapse File",
                        isCollapsed ? "chevron.down" : "chevron.right",
                        "revue.peek.toggleCollapseFile",
                        #selector(tapToggleCurrentLineFileCollapse),
                        false,
                        nil
                    ))
                }
                if let commit = activeDisplayCommit(), !commit.files.isEmpty, !activeCommitSHA().isEmpty {
                    actions.append(("Whole File", "doc.plaintext", "revue.peek.wholeFile", #selector(tapOpenWholeFile), false, nil))
                }
                if onQuoteInThread != nil {
                    actions.append(("Quote", "text.quote", "revue.peek.quoteInThread", #selector(tapQuoteInThread), false, nil))
                }
                actions.append(("Copy", "doc.on.doc", "revue.peek.copy", #selector(tapCopy), false, nil))
            }
        }

        let actionSig = "\(tunables.theme)|" + actions.map { item in
            let tintKey = item.tint.map { String(rgbaKey($0)) } ?? "def"
            return "\(item.id):\(item.title):\(item.symbol ?? ""):\(item.accent):\(tintKey)"
        }.joined(separator: ";")
        if actionSig == lastPeekActionSignature && peekActionStack.arrangedSubviews.count == actions.count {
            return
        }
        lastPeekActionSignature = actionSig

        for v in peekActionStack.arrangedSubviews {
            peekActionStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        for item in actions {
            let btn = UIButton(type: .system)
            var cfg = UIButton.Configuration.filled()
            cfg.title = item.title
            if let sym = item.symbol {
                cfg.image = UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold))
                cfg.imagePadding = 5
            }
            cfg.cornerStyle = .medium
            let accentColor = item.tint ?? pal.typeColor
            cfg.baseBackgroundColor = item.accent ? accentColor.withAlphaComponent(0.22) : pal.railButtonBackground
            cfg.baseForegroundColor = item.accent ? accentColor : pal.textPrimary
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = UIFont.systemFont(ofSize: 12.5, weight: item.accent ? .bold : .semibold)
                return out
            }
            btn.configuration = cfg
            btn.updateConfiguration()
            btn.accessibilityIdentifier = item.id
            btn.addTarget(self, action: item.selector, for: .touchUpInside)
            peekActionStack.addArrangedSubview(btn)
        }
    }

    private func positionPeekPane(avoidingContentY contentY: Double, rowHeight: Double) {
        let typo = currentPeekTypography()
        let localY = CGFloat(contentY) - codeCanvas.contentOffset.y
        let footerH: CGFloat = 44
        let paneH: CGFloat = min(332, max(190, codeCanvas.bounds.height * 0.45))
        let safeMargin = CGFloat(rowHeight) + 14.0
        let paneX = codeCanvas.frame.minX + 12
        let paneW = codeCanvas.frame.width - 24

        let paneTopMin = codeCanvas.frame.minY + (agentBanner.isHidden ? 8 : 54)
        let paneBottomMax = codeCanvas.frame.maxY - 8
        let paneY: CGFloat
        if localY > codeCanvas.bounds.height * 0.48 {
            let above = codeCanvas.frame.minY + localY - paneH - 12
            paneY = max(paneTopMin, min(paneBottomMax - paneH, above))
        } else {
            let below = codeCanvas.frame.minY + localY + safeMargin
            paneY = min(paneBottomMax - paneH, max(paneTopMin, below))
        }

        let hairline = 1.0 / max(1.0, traitCollection.displayScale)
        peekPane.frame = CGRect(x: paneX, y: paneY, width: paneW, height: paneH)

        let topPad: CGFloat = 10
        let compactHeader = paneW < 420
        let controlH: CGFloat = compactHeader ? 28 : 30
        let headerH = max(controlH, CGFloat(typo.headerRowHeightPt))
        let controlY = topPad + (headerH - controlH) * 0.5

        let closeSize: CGFloat = controlH
        let closeX = paneW - closeSize - 10
        peekCloseButton.frame = CGRect(x: closeX, y: controlY, width: closeSize, height: closeSize)
        peekCloseButton.layer.cornerRadius = closeSize * 0.5

        let showValueLabel = paneW >= 360
        let stepBtnW: CGFloat = compactHeader ? 30 : 34
        let valueBtnW: CGFloat = showValueLabel ? (compactHeader ? 36 : 42) : 0
        let boxW = stepBtnW * 2 + valueBtnW
        let boxX = closeX - 8 - boxW
        peekTextSizeBox.frame = CGRect(x: boxX, y: controlY, width: boxW, height: controlH)

        let sepH: CGFloat = 14
        let sepY = (controlH - sepH) * 0.5
        peekTextSizeDecreaseButton.frame = CGRect(x: 0, y: 0, width: stepBtnW, height: controlH)
        peekTextSizeSep1.frame = CGRect(x: stepBtnW, y: sepY, width: hairline, height: sepH)
        if showValueLabel {
            peekTextSizeValueButton.isHidden = false
            peekTextSizeSep2.isHidden = false
            peekTextSizeValueButton.frame = CGRect(x: stepBtnW, y: 0, width: valueBtnW, height: controlH)
            peekTextSizeSep2.frame = CGRect(x: stepBtnW + valueBtnW, y: sepY, width: hairline, height: sepH)
            peekTextSizeIncreaseButton.frame = CGRect(x: stepBtnW + valueBtnW, y: 0, width: stepBtnW, height: controlH)
        } else {
            peekTextSizeValueButton.isHidden = true
            peekTextSizeSep2.isHidden = true
            peekTextSizeIncreaseButton.frame = CGRect(x: stepBtnW, y: 0, width: stepBtnW, height: controlH)
        }

        peekHeadButton.frame = CGRect(x: 12, y: topPad, width: max(60, boxX - 20), height: headerH)

        let sourceY = topPad + headerH + 2
        let sourceH = CGFloat(typo.sourceRowHeightPt)
        peekSourceLabel.frame = CGRect(x: 12, y: sourceY, width: max(60, paneW - 24), height: sourceH)

        let dividerY = paneH - footerH
        let bodyY = sourceY + sourceH + 2
        peekBodyText.frame = CGRect(x: 12, y: bodyY, width: max(60, paneW - 24), height: max(40, dividerY - bodyY - 4))
        clampPeekBodyScrollOffsetIfNeeded()

        peekActionDivider.frame = CGRect(x: 0, y: dividerY, width: paneW, height: hairline)
        peekActionScroll.frame = CGRect(x: 0, y: dividerY + hairline, width: paneW, height: footerH - hairline)

        peekActionStack.layoutIfNeeded()
        let stackSize = peekActionStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let contentW = max(paneW - 20, stackSize.width)
        peekActionStack.frame = CGRect(x: 10, y: 0, width: stackSize.width, height: peekActionScroll.bounds.height)
        peekActionScroll.contentSize = CGSize(width: contentW + 20, height: peekActionScroll.bounds.height)
    }

    private func clampPeekBodyScrollOffsetIfNeeded() {
        let width = peekBodyText.bounds.width
        let height = peekBodyText.bounds.height
        guard width > 1 && height > 1 else { return }
        let fitted = peekBodyText.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let maxOffsetY = max(0, fitted.height - height)
        let currentY = peekBodyText.contentOffset.y
        let clampedY = max(0, min(maxOffsetY, currentY))
        if abs(clampedY - currentY) > 0.5 {
            peekBodyText.setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
        }
    }

    private func updateBottomToolbar() {
        let pal = ThemePalette.forName(tunables.theme)
        let effectiveBarW = stripView.bounds.width > 0 ? stripView.bounds.width : CGFloat(layoutMetrics.stripRect.width)
        let compactLabels = effectiveBarW < 620
        let compactDecisionLabels = compactLabels || (preferences.showDecisionControls && effectiveBarW < 780)
        var anyChanged = false

        // MARK: Left Zone — Smart Stepper (Commits / Compare Commits / Net Files / Range Pairs)
        if updateBottomStepperState(scrollY: state.scrollY) {
            anyChanged = true
        }

        // MARK: Center Zone — Files, Whole File / Diff, Compare
        let fileCount: Int
        if let cmp = activeComparison, cmp.mode == .rangeDiff {
            fileCount = displayMap?.rangeDiffFileMeta.count ?? 0
        } else {
            fileCount = activeDisplayCommit()?.files.count ?? 0
        }
        let showFileCount = !compactDecisionLabels && fileCount > 0
        let filesTitle: String? = compactLabels ? nil : (showFileCount ? "Files (\(fileCount))" : "Files")
        if styleToolbarChip(
            filesToolbarBtn,
            title: filesTitle,
            symbol: "doc.on.doc",
            background: pal.railButtonBackground,
            foreground: pal.textPrimary
        ) {
            anyChanged = true
        }
        filesToolbarBtn.isEnabled = fileCount > 0
        filesToolbarBtn.alpha = fileCount > 0 ? 1.0 : 0.4

        if !diveStack.isEmpty {
            let diveReturnTitle = (activeComparison != nil) ? "Interdiff" : "Diff"
            if styleToolbarChip(
                wholeFileToolbarBtn,
                title: compactLabels ? nil : diveReturnTitle,
                symbol: "arrow.uturn.backward",
                background: pal.typeColor.withAlphaComponent(0.22),
                foreground: pal.typeColor,
                bold: true
            ) {
                anyChanged = true
            }
            wholeFileToolbarBtn.isEnabled = true
            wholeFileToolbarBtn.alpha = 1.0
        } else {
            let canOpenFile = (liveReviewID != nil) && (activeDisplayCommit()?.files.isEmpty == false) && !activeCommitSHA().isEmpty
            if styleToolbarChip(
                wholeFileToolbarBtn,
                title: compactLabels ? nil : "Whole",
                symbol: "doc.plaintext",
                background: pal.railButtonBackground,
                foreground: pal.textPrimary
            ) {
                anyChanged = true
            }
            wholeFileToolbarBtn.isEnabled = canOpenFile
            wholeFileToolbarBtn.alpha = canOpenFile ? 1.0 : 0.4
        }

        let compareActive = (activeComparison != nil)
        let compareBg = compareActive ? UIColor.systemIndigo.withAlphaComponent(0.28) : pal.railButtonBackground
        let compareFg = compareActive ? UIColor.systemIndigo : pal.textPrimary
        if styleToolbarChip(
            compareToolbarBtn,
            title: compactLabels ? nil : "Compare",
            symbol: "arrow.left.arrow.right",
            background: compareBg,
            foreground: compareFg,
            bold: compareActive
        ) {
            anyChanged = true
        }

        // MARK: Right Zone — Ask AI + Agent Edits + Optional Approve / Reject / Push
        if liveReviewID != nil {
            askToolbarBtn.isHidden = false
            let qCount = questionsForCurrentCommit().count
            let isActivelyAsking = reviewQuestions.contains(where: \.isActivelyRunning) || (bannerQuestion?.isActivelyRunning == true)
            let queuedQTurns = reviewQuestions.reduce(0) { $0 + $1.queuedTurnCount }
            let askTitle: String?
            if compactLabels {
                askTitle = queuedQTurns > 0 ? "+\(queuedQTurns)" : (qCount > 0 ? "\(qCount)" : nil)
            } else if isActivelyAsking && queuedQTurns > 0 {
                askTitle = "Asking +\(queuedQTurns)"
            } else if isActivelyAsking {
                askTitle = "Asking…"
            } else if queuedQTurns > 0 {
                askTitle = "Ask (\(queuedQTurns))"
            } else if qCount > 0 && !compactDecisionLabels {
                askTitle = "Ask (\(qCount))"
            } else {
                askTitle = "Ask"
            }
            let askHighlight = isActivelyAsking || queuedQTurns > 0 || qCount > 0
            if styleToolbarChip(
                askToolbarBtn,
                title: askTitle,
                symbol: "questionmark.bubble",
                background: askHighlight ? UIColor.systemIndigo.withAlphaComponent(0.24) : pal.railButtonBackground,
                foreground: askHighlight ? UIColor.systemIndigo : pal.textPrimary,
                bold: askHighlight
            ) {
                anyChanged = true
            }

            editsToolbarBtn.isHidden = false
            let noteCount = queuedCommentCountForCurrentCommit()
            let queuedEditCount = recentEditJobs.filter(\.isQueued).count
            let isActivelyEditing = recentEditJobs.contains(where: \.isActivelyRunning) || (bannerJob?.isActivelyRunning == true)
            let editsTitle: String?
            if compactLabels {
                if queuedEditCount > 0 {
                    editsTitle = "+\(queuedEditCount)"
                } else {
                    editsTitle = noteCount > 0 ? "\(noteCount)" : nil
                }
            } else if isActivelyEditing && queuedEditCount > 0 {
                editsTitle = "Editing +\(queuedEditCount)"
            } else if isActivelyEditing {
                editsTitle = "Editing…"
            } else if queuedEditCount > 0 {
                editsTitle = "Queued (\(queuedEditCount))"
            } else if noteCount > 0 {
                editsTitle = "Notes \(noteCount)"
            } else {
                editsTitle = "Edits"
            }
            let highlight = isActivelyEditing || queuedEditCount > 0 || noteCount > 0
            if styleToolbarChip(
                editsToolbarBtn,
                title: editsTitle,
                symbol: "sparkles",
                background: highlight ? pal.typeColor.withAlphaComponent(0.22) : pal.railButtonBackground,
                foreground: highlight ? pal.typeColor : pal.textPrimary,
                bold: highlight
            ) {
                anyChanged = true
            }
        } else {
            askToolbarBtn.isHidden = true
            editsToolbarBtn.isHidden = true
        }

        let showDecisions = preferences.showDecisionControls && isCurrentViewDecidable()
        rejectToolbarBtn.isHidden = !showDecisions
        approveToolbarBtn.isHidden = !showDecisions
        if showDecisions {
            let curDec = currentCommitDecision()
            let isNo = (curDec == .no)
            let isYes = (curDec == .yes)
            if styleToolbarChip(
                rejectToolbarBtn,
                title: compactDecisionLabels ? nil : "No",
                symbol: "xmark",
                background: isNo ? UIColor.systemRed.withAlphaComponent(0.32) : pal.railButtonBackground,
                foreground: isNo ? UIColor.systemRed : pal.textMuted,
                bold: isNo
            ) {
                anyChanged = true
            }
            if styleToolbarChip(
                approveToolbarBtn,
                title: compactDecisionLabels ? nil : "Yes",
                symbol: "checkmark",
                background: isYes ? UIColor.systemGreen.withAlphaComponent(0.28) : pal.railButtonBackground,
                foreground: isYes ? UIColor.systemGreen : pal.textMuted,
                bold: isYes
            ) {
                anyChanged = true
            }
        }

        let showPush = preferences.showDecisionControls && state.allCommitsApproved && diveStack.isEmpty
        pushToolbarBtn.isHidden = !showPush
        if showPush {
            if styleToolbarChip(
                pushToolbarBtn,
                title: compactLabels ? nil : "Push",
                symbol: "arrow.up.circle.fill",
                background: UIColor.systemGreen.withAlphaComponent(0.26),
                foreground: UIColor.systemGreen,
                bold: true
            ) {
                anyChanged = true
            }
        }

        let visibilityMask =
            (askToolbarBtn.isHidden ? 0 : 1)
            | (editsToolbarBtn.isHidden ? 0 : 2)
            | (rejectToolbarBtn.isHidden ? 0 : 4)
            | (approveToolbarBtn.isHidden ? 0 : 8)
            | (pushToolbarBtn.isHidden ? 0 : 16)
            | ((activeComparison != nil && activeComparison?.mode != .perCommit) ? 32 : 0)
        if anyChanged || visibilityMask != lastBottomToolbarVisibilityMask || abs(stripView.bounds.width - lastBottomToolbarWidth) > 0.5 {
            lastBottomToolbarVisibilityMask = visibilityMask
            layoutBottomToolbarContents()
        }
    }

    @discardableResult
    private func updateBottomStepperState(scrollY: Double) -> Bool {
        let pal = ThemePalette.forName(tunables.theme)
        var canPrev = false
        var canNext = false
        let counterTitle: String
        var counterSymbol: String? = nil
        var accessibilityText: String = "Commits"

        if let cmp = activeComparison {
            switch cmp.mode {
            case .netDiff:
                let totalFiles = displayMap?.fileSections.count ?? cmp.response.netDiff.files.count
                if totalFiles > 0 {
                    let pos = min(totalFiles - 1, displayMap?.activeFileSectionPosition(atY: scrollY) ?? 0)
                    lastScrolledStepperIndex = pos
                    counterTitle = "\(pos + 1)/\(totalFiles)"
                    counterSymbol = "doc.text"
                    canPrev = pos > 0
                    canNext = pos + 1 < totalFiles
                    accessibilityText = "File \(pos + 1) of \(totalFiles)"
                } else {
                    lastScrolledStepperIndex = nil
                    counterTitle = "0 files"
                    accessibilityText = "No changed files"
                }
            case .rangeDiff:
                let totalPairs = displayMap?.rangeDiffPairs.count ?? 0
                if totalPairs > 0 {
                    let pos = min(totalPairs - 1, displayMap?.activeRangeDiffPairPosition(atY: scrollY) ?? 0)
                    lastScrolledStepperIndex = pos
                    counterTitle = "\(pos + 1)/\(totalPairs)"
                    counterSymbol = "list.bullet"
                    canPrev = pos > 0
                    canNext = pos + 1 < totalPairs
                    accessibilityText = "Range commit \(pos + 1) of \(totalPairs)"
                } else {
                    lastScrolledStepperIndex = nil
                    counterTitle = "Range"
                    accessibilityText = "Range diff"
                }
            case .perCommit:
                let total = max(1, cmp.visibleEntries.count)
                let idx = min(cmp.entryIndex, total - 1)
                lastScrolledStepperIndex = idx
                counterTitle = "\(idx + 1)/\(total)"
                canPrev = idx > 0
                canNext = idx + 1 < total
                accessibilityText = "Compare commit \(idx + 1) of \(total)"
            }
        } else if let fixture, !fixture.commits.isEmpty {
            let total = fixture.commits.count
            let idx = min(state.commitIndex, total - 1)
            lastScrolledStepperIndex = idx
            counterTitle = "\(idx + 1)/\(total)"
            canPrev = idx > 0
            canNext = idx + 1 < total
            accessibilityText = "Commit \(idx + 1) of \(total)"
        } else {
            lastScrolledStepperIndex = nil
            counterTitle = "1/1"
        }

        prevCommitToolbarBtn.isEnabled = canPrev && diveStack.isEmpty
        prevCommitToolbarBtn.alpha = prevCommitToolbarBtn.isEnabled ? 1.0 : 0.35
        prevCommitToolbarBtn.tintColor = pal.textPrimary
        nextCommitToolbarBtn.isEnabled = canNext && diveStack.isEmpty
        nextCommitToolbarBtn.alpha = nextCommitToolbarBtn.isEnabled ? 1.0 : 0.35
        nextCommitToolbarBtn.tintColor = pal.textPrimary

        let stepperSig = StepperSignature(
            title: counterTitle,
            symbol: counterSymbol,
            fgKey: rgbaKey(pal.typeColor)
        )
        let changed = (lastStepperSignature != stepperSig)
        if changed {
            lastStepperSignature = stepperSig
            var cfg = commitCounterToolbarBtn.configuration ?? UIButton.Configuration.plain()
            cfg.title = counterTitle
            if let sym = counterSymbol {
                cfg.image = UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
                cfg.imagePadding = 3
            } else {
                cfg.image = nil
                cfg.imagePadding = 0
            }
            cfg.baseForegroundColor = pal.typeColor
            commitCounterToolbarBtn.configuration = cfg
            commitCounterToolbarBtn.updateConfiguration()
        }
        commitCounterToolbarBtn.accessibilityLabel = accessibilityText
        return changed
    }

    private func currentCommitDecision() -> CommitDecision {
        if let cmp = activeComparison, cmp.mode == .perCommit,
           let entry = cmp.currentEntry,
           let idx = branchCommitIndex(forSHA: entry.commit.sha) {
            return state.decisions[idx] ?? .undecided
        }
        return state.decisions[state.commitIndex] ?? .undecided
    }

    private func activeFilePath(for tok: RenderToken, in commit: Commit) -> String {
        if let dive = diveStack.last {
            return dive.filePath
        }
        return (tok.fileIndex < commit.files.count) ? commit.files[tok.fileIndex].path : ""
    }

    private func activeCommitSHA() -> String {
        if let dive = diveStack.last {
            return dive.sha
        }
        if let cmp = activeComparison {
            switch cmp.mode {
            case .netDiff:
                return cmp.response.headSha
            case .perCommit:
                guard let entry = cmp.currentEntry, entry.decidable else { return "" }
                return entry.commit.sha
            case .rangeDiff:
                return ""
            }
        }
        guard let fixture, state.commitIndex < fixture.commits.count else { return "" }
        return fixture.commits[state.commitIndex].sha
    }

    private func triggerLivePeekIfNeeded() {
        peekTask?.cancel()
        currentPeek = nil
        currentRefs = nil
        showingRefsInPane = false

        guard let reviewID = liveReviewID,
              let commit = activeDisplayCommit(),
              case let .token(pick) = state.pane,
              pick.primary.answerable,
              pick.primary.lineNo > 0 else {
            isLoadingPeek = false
            return
        }

        let filePath = activeFilePath(for: pick.primary, in: commit)
        let sha = activeCommitSHA()
        guard !sha.isEmpty, !filePath.isEmpty else {
            isLoadingPeek = false
            return
        }
        let lineNo = pick.primary.lineNo
        let charCol = pick.primary.sourceCharStart
        let expectedFileIndex = pick.primary.fileIndex
        let expectedRowKind: RowKind? = displayMap.flatMap { map in
            (pick.primary.rowIndex >= 0 && pick.primary.rowIndex < map.rows.count)
                ? map.rows[pick.primary.rowIndex].kind
                : nil
        }
        let expectedDiveDepth = diveStack.count

        isLoadingPeek = true
        peekTask = Task { [weak self] in
            guard let self else { return }
            let matchesCurrentPick: @MainActor () -> Bool = {
                guard case let .token(cur) = self.state.pane,
                      cur.primary.fileIndex == expectedFileIndex,
                      cur.primary.lineNo == lineNo,
                      cur.primary.sourceCharStart == charCol,
                      self.diveStack.count == expectedDiveDepth,
                      self.activeCommitSHA() == sha else {
                    return false
                }
                if let expectedRowKind,
                   let map = self.displayMap,
                   cur.primary.rowIndex >= 0 && cur.primary.rowIndex < map.rows.count {
                    return map.rows[cur.primary.rowIndex].kind == expectedRowKind
                }
                return true
            }
            do {
                let res = try await self.api.askPeek(reviewId: reviewID, sha: sha, path: filePath, line: lineNo, character: charCol)
                guard !Task.isCancelled else { return }
                if matchesCurrentPick() {
                    self.isLoadingPeek = false
                    self.currentPeek = res
                    self.refreshAllUI()
                }
            } catch {
                guard !Task.isCancelled else { return }
                if matchesCurrentPick() {
                    self.isLoadingPeek = false
                    self.currentPeek = PeekResponse(found: false, source: "LSP error: \(error.localizedDescription)", language: "", hover: nil, definition: nil, latencyMs: 0)
                    self.refreshAllUI()
                }
            }
        }
    }

    private func diveInto(path: String, line: Int) {
        guard let reviewID = liveReviewID else { return }
        let sha = activeCommitSHA()
        guard !sha.isEmpty else { return }
        let priorScroll = Double(codeCanvas.contentOffset.y)
        if diveStack.isEmpty {
            savedDiffScrollY = priorScroll
        }

        loadingOverlay.startAnimating()
        Task { [weak self] in
            guard let self else { return }
            defer { self.loadingOverlay.stopAnimating() }
            do {
                let fc = try await self.api.readFile(reviewId: reviewID, sha: sha, path: path)
                let cacheKey = FileCacheKey(sha: sha, path: path)
                var cached = self.fileLinesCache[cacheKey] ?? CachedFileLines()
                cached.ingest(fc)
                self.fileLinesCache[cacheKey] = cached
                self.diveStack.append(DiveFrame(title: path, filePath: path, sha: sha, fileContent: fc, savedScrollY: priorScroll))
                self.state.pane = .closed
                self.state.screen = .code
                self.syncLayoutMetricsIfNeeded()
                self.rebuildDisplayMap()
                if let map = self.displayMap, let rowIdx = map.rowIndex(forLineNo: line) {
                    let targetY = max(0, map.rowTopY(rowIdx) - self.layoutMetrics.readingLineY)
                    self.state.scrollY = targetY
                    self.codeCanvas.setContentOffset(CGPoint(x: 0, y: CGFloat(targetY)), animated: false)
                } else {
                    self.state.scrollY = 0
                    self.codeCanvas.setContentOffset(.zero, animated: false)
                }
                self.refreshAllUI()
            } catch {
                let alert = UIAlertController(title: "Cannot open file", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    private func dispatch(_ event: ReducerEvent) {
        guard let map = displayMap else { return }
        let prevCommit = state.commitIndex
        let prevPane = state.pane
        let oldScrollY = Double(codeCanvas.contentOffset.y)
        let isPinchEvent: Bool
        if case .pinchFontSize = event {
            isPinchEvent = true
        } else {
            isPinchEvent = false
        }
        let isDirectDecision: Bool
        if case .toggleCommitDecision = event {
            isDirectDecision = true
        } else {
            isDirectDecision = false
        }

        // Special handling for Back / Home / Next while inside a `Go` dive stack or Compare Mode
        if case let .tapRailKey(key, pressMs, _) = event, pressMs <= tunables.restThresholdMs {
            if key == .back && state.screen == .code && state.pane == .closed && !diveStack.isEmpty {
                let popped = diveStack.removeLast()
                rebuildDisplayMap()
                let restoreY = diveStack.isEmpty ? savedDiffScrollY : popped.savedScrollY
                state.scrollY = restoreY
                refreshAllUI(targetScrollY: restoreY)
                return
            }
            if key == .home && !diveStack.isEmpty {
                diveStack.removeAll()
                state.pane = .closed
                state.screen = .code
                rebuildDisplayMap()
                state.scrollY = savedDiffScrollY
                refreshAllUI(targetScrollY: savedDiffScrollY)
                return
            }
            if key == .next && !diveStack.isEmpty && state.screen == .code {
                state.pane = .closed
                let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
                let step = max(120.0, layoutMetrics.codeRect.height - map.metrics.rowHeightPt * 2.0)
                let nextY = min(maxScroll, state.scrollY + step)
                state.scrollY = nextY
                codeCanvas.setContentOffset(CGPoint(x: 0, y: CGFloat(nextY)), animated: false)
                refreshAllUI()
                return
            }
            if key == .next && diveStack.isEmpty && state.screen == .code {
                let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
                if state.scrollY >= maxScroll - 2.0 {
                    if !preferences.showDecisionControls || !isCurrentViewDecidable() {
                        state.pane = .closed
                        refreshAllUI()
                        return
                    }
                    if let entry = activeComparison?.currentEntry,
                       let realIdx = branchCommitIndex(forSHA: entry.commit.sha) {
                        state.commitIndex = realIdx
                    }
                }
            }
        }

        let effect = GestureReducer.reduce(
            state: &state,
            event: event,
            map: map,
            layout: layoutMetrics,
            tunables: tunables
        )
        if activeComparison == nil && state.commitIndex != prevCommit {
            diveStack.removeAll()
            rebuildDisplayMap()
            codeCanvas.setContentOffset(.zero, animated: false)
            persistSessionContinuity()
        }
        if state.pane != prevPane {
            triggerLivePeekIfNeeded()
        }

        switch effect {
        case .none:
            break
        case let .scrollToY(y):
            codeCanvas.setContentOffset(CGPoint(x: 0, y: CGFloat(y)), animated: false)
        case let .fontSizeChanged(newSize):
            let oldPane = state.pane
            rebuildDisplayMap()
            let restoredY = reanchorAfterDisplayMapRebuild(
                oldMap: map,
                oldPane: oldPane,
                oldScrollY: oldScrollY
            )
            if isPinchEvent && preferences.autoSaveFontSize {
                saveDefaultFontSizePreference(newSize)
            }
            refreshAllUI(targetScrollY: restoredY)
            return
        case let .fileCollapseChanged(anchorFileIndex, _):
            rebuildDisplayMap()
            let restoredY: Double
            if let newMap = displayMap {
                restoredY = DisplayMap.scrollYAfterCollapseChange(
                    oldMap: map,
                    newMap: newMap,
                    oldScrollY: oldScrollY,
                    viewportHeight: layoutMetrics.codeRect.height,
                    anchorFileIndex: anchorFileIndex
                )
            } else {
                restoredY = oldScrollY
            }
            state.scrollY = restoredY
            refreshAllUI(targetScrollY: restoredY)
            return
        case let .expandHunkContext(target):
            expandHunkContext(target: target, oldMap: map, oldScrollY: oldScrollY)
            return
        case let .decisionRecorded(idx, dec):
            persistDecision(commitIndex: idx, decision: dec.rawValue)
            if isDirectDecision {
                showUndoToast(commitIndex: idx, decision: dec)
            } else if var cmp = activeComparison, cmp.mode == .perCommit, !state.allCommitsApproved {
                if let nextScrollY = cmp.stepEntry(
                    delta: 1,
                    preservingScrollY: oldScrollY,
                    hasBranchCommit: { self.hasBranchCommit(sha: $0) }
                ) {
                    activeComparison = cmp
                    diveStack.removeAll()
                    state.scrollY = nextScrollY
                    state.pane = .closed
                    state.screen = .code
                    rebuildDisplayMap()
                    codeCanvas.setContentOffset(CGPoint(x: 0, y: CGFloat(nextScrollY)), animated: false)
                } else {
                    state.scrollY = 0
                    state.pane = .closed
                    state.screen = .code
                    codeCanvas.setContentOffset(.zero, animated: false)
                }
            }
        case let .decisionUndone(idx):
            persistDecision(commitIndex: idx, decision: "undo")
            hideUndoToast()
            if !isDirectDecision,
               var cmp = activeComparison,
               cmp.mode == .perCommit,
               let fixture,
               idx >= 0 && idx < fixture.commits.count {
                let undoneSHA = fixture.commits[idx].sha
                if let entryIdx = cmp.visibleEntries.firstIndex(where: { $0.commit.sha == undoneSHA }) {
                    let restoredY = cmp.selectEntry(
                        at: entryIdx,
                        preservingScrollY: oldScrollY,
                        hasBranchCommit: { self.hasBranchCommit(sha: $0) }
                    )
                    activeComparison = cmp
                    diveStack.removeAll()
                    state.scrollY = restoredY
                    state.pane = .closed
                    state.screen = .code
                    rebuildDisplayMap()
                    codeCanvas.setContentOffset(CGPoint(x: 0, y: CGFloat(restoredY)), animated: false)
                }
            }
        case .pushConfirmed:
            executePush()
        case .openMap:
            presentNavigator(tab: .commits)
        }
        refreshAllUI()
    }

    private func persistDecision(commitIndex: Int, decision: String) {
        guard let reviewID = liveReviewID, let fixture, commitIndex < fixture.commits.count else { return }
        let sha = fixture.commits[commitIndex].sha
        let opId = UUID().uuidString
        Task { [weak self] in
            guard let self else { return }
            try? await self.api.decide(reviewId: reviewID, opId: opId, sha: sha, decision: decision)
            self.onReviewMutated?()
        }
    }

    private func executePush() {
        guard let reviewID = liveReviewID, let head = liveDetail?.headSha else {
            let alert = UIAlertController(title: "Push Confirmed (Offline Fixture)", message: "Two-tap safety check passed (>=600 ms, >=200 pt).", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        pushStatusLabel.text = "Pushing \(head.prefix(12))..."
        Task { [weak self] in
            guard let self else { return }
            do {
                let out = try await self.api.push(reviewId: reviewID, expectedHeadSha: head)
                let alert = UIAlertController(title: "Branch Pushed", message: out.isEmpty ? "git push --force-with-lease succeeded." : out, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Done", style: .default))
                self.present(alert, animated: true)
            } catch {
                let alert = UIAlertController(title: "Push Refused", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    // MARK: - CodeCanvasDelegate
    func codeCanvas(_ canvas: CodeCanvasView, didTapCodeAt contentPoint: Point2D, pressDurationMs: Int) {
        dispatch(.tapCode(point: contentPoint, pressDurationMs: pressDurationMs))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didTapGutterRow rowIndex: Int, lineNo: Int, pressDurationMs: Int) {
        dispatch(.tapGutter(rowIndex: rowIndex, lineNo: lineNo, pressDurationMs: pressDurationMs))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didTapFileHeader fileIndex: Int, pressDurationMs: Int) {
        dispatch(.tapFileHeader(fileIndex: fileIndex, pressDurationMs: pressDurationMs))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didTapHunkContext target: ContextGapTarget, pressDurationMs: Int) {
        dispatch(.tapHunkContext(target: target, pressDurationMs: pressDurationMs))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didStartLoupeAt contentPoint: Point2D) {
        dispatch(.stillPressLoupe(point: contentPoint))
        codeCanvas.updateLoupe(token: state.loupeToken, atContentPoint: contentPoint)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didMoveLoupeTo contentPoint: Point2D) {
        dispatch(.loupeMove(point: contentPoint))
        codeCanvas.updateLoupe(token: state.loupeToken, atContentPoint: contentPoint)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didEndLoupeAt contentPoint: Point2D) {
        dispatch(.loupeEnd(point: contentPoint))
        codeCanvas.updateLoupe(token: nil, atContentPoint: nil)
    }

    func codeCanvasDidCancelLoupe(_ canvas: CodeCanvasView) {
        dispatch(.loupeCancel)
        codeCanvas.updateLoupe(token: nil, atContentPoint: nil)
    }

    func codeCanvas(_ canvas: CodeCanvasView, didPinchStep deltaSteps: Int) {
        dispatch(.pinchFontSize(deltaSteps: deltaSteps))
    }

    func codeCanvas(_ canvas: CodeCanvasView, didScrollTo offsetY: Double) {
        let clampedY = max(0, offsetY)
        state.scrollY = clampedY
        codeCanvas.updateReadingLine(y: CGFloat(layoutMetrics.readingLineY))
        syncStepperOnScroll(offsetY: clampedY)
    }

    private func syncStepperOnScroll(offsetY: Double) {
        guard diveStack.isEmpty, let cmp = activeComparison, let map = displayMap else { return }
        switch cmp.mode {
        case .netDiff:
            guard let pos = map.activeFileSectionPosition(atY: offsetY), pos != lastScrolledStepperIndex else {
                return
            }
            updateBottomStepperState(scrollY: offsetY)
        case .rangeDiff:
            guard let pos = map.activeRangeDiffPairPosition(atY: offsetY), pos != lastScrolledStepperIndex else {
                return
            }
            updateBottomStepperState(scrollY: offsetY)
            updateRangeDiffScopeLabel(map: map, response: cmp.response, scrollY: offsetY)
        case .perCommit:
            break
        }
    }

    // MARK: - Actions
    private func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000.0) }
    private func consumeRailPressMs(for sender: UIButton) -> Int {
        guard let downAt = railKeyDownAt.removeValue(forKey: ObjectIdentifier(sender)) else {
            return 0
        }
        return max(0, Int((CACurrentMediaTime() - downAt) * 1000.0))
    }

    @objc private func tapInbox() {
        cleanupOnRemoval()
        onDismissToInbox?()
    }

    @objc private func tapToggleSplitSidebar() {
        onToggleSplitSidebar?()
    }

    @objc private func tapFlipToCode() {
        onFlipToCode?()
    }

    @objc private func tapFlipToThreads() {
        onFlipToThreads?()
    }

    @objc private func tapToggleLandscapeSplit() {
        onToggleLandscapeSplit?()
    }

    private func updateWorkspaceFlipControlsAppearance(
        allowRelayout: Bool = true,
        compactOverride: Bool? = nil
    ) {
        let isAvailable = (onFlipToThreads != nil)
        let isSplit = companionThreadMode.isSplit
        let showSplitBtn = canLandscapeSplit && (onToggleLandscapeSplit != nil)
        let compact = compactOverride ?? CompanionThreadLayout.isCompactSwitcher(
            forWidth: Double(topBar.bounds.width > 1 ? topBar.bounds.width : layoutMetrics.sceneWidth)
        )
        let sig = "\(tunables.theme)|avail=\(isAvailable)|split=\(isSplit)|canSplit=\(showSplitBtn)|compact=\(compact)|badge=\(queueBadgeCount)|linked=\(hasLinkedThread)|draft=\(hasUnsentThreadDraft)|new=\(onOpenNewThreadHere != nil)"
        guard sig != lastTopFlipSignature else { return }
        let previousThreadsTitle = flipThreadsButton.configuration?.title
        let wasFlipHidden = workspaceFlipPill.isHidden
        let wasSplitHidden = topSplitButton.isHidden
        lastTopFlipSignature = sig

        let pal = ThemePalette.forName(tunables.theme)
        let accentBlue = pal.typeColor
        let amberColor = UIColor(red: 0.96, green: 0.68, blue: 0.20, alpha: 1.0)

        if !isAvailable {
            workspaceFlipPill.isHidden = true
            flipThreadsButton.menu = nil
        } else {
            workspaceFlipPill.isHidden = false
            workspaceFlipPill.backgroundColor = pal.railButtonBackground
            workspaceFlipPill.layer.borderColor = pal.border.withAlphaComponent(0.55).cgColor

            // Left segment: Review (active when not in side-by-side split)
            let codeActive = !isSplit
            var codeCfg = UIButton.Configuration.plain()
            if compact {
                codeCfg.image = UIImage(
                    systemName: "doc.text.magnifyingglass",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
                )
                codeCfg.title = nil
                codeCfg.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 7, bottom: 2, trailing: 7)
            } else {
                codeCfg.image = nil
                codeCfg.title = "Review"
                codeCfg.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10)
                codeCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                    var out = incoming
                    out.font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
                    return out
                }
            }
            codeCfg.baseForegroundColor = codeActive ? pal.textPrimary : pal.textMuted
            flipCodeButton.configuration = codeCfg
            flipCodeButton.updateConfiguration()
            flipCodeButton.backgroundColor = codeActive ? accentBlue.withAlphaComponent(0.22) : .clear
            flipCodeButton.layer.borderWidth = codeActive ? 1 : 0
            flipCodeButton.layer.borderColor = codeActive ? accentBlue.withAlphaComponent(0.45).cgColor : nil

            // Right segment: Threads (+ optional badge or linked/draft dot)
            let showDot = (queueBadgeCount == 0) && (hasUnsentThreadDraft || hasLinkedThread)
            let highlighted = (queueBadgeCount > 0) || hasLinkedThread || hasUnsentThreadDraft
            var threadsCfg = UIButton.Configuration.plain()
            if compact {
                threadsCfg.image = UIImage(
                    systemName: "bubble.left.and.text.bubble.right",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
                )
                threadsCfg.title = queueBadgeCount > 0 ? "\(queueBadgeCount)" : nil
                threadsCfg.imagePadding = queueBadgeCount > 0 ? 3.5 : 0
                threadsCfg.contentInsets = NSDirectionalEdgeInsets(
                    top: 2,
                    leading: 8,
                    bottom: 2,
                    trailing: showDot ? 14 : 8
                )
                threadsCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                    var out = incoming
                    out.font = UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .bold)
                    return out
                }
            } else {
                threadsCfg.image = nil
                threadsCfg.title = queueBadgeCount > 0 ? "Threads \(queueBadgeCount)" : "Threads"
                threadsCfg.contentInsets = NSDirectionalEdgeInsets(
                    top: 2,
                    leading: 10,
                    bottom: 2,
                    trailing: showDot ? 16 : 10
                )
                threadsCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                    var out = incoming
                    out.font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
                    return out
                }
            }
            threadsCfg.baseForegroundColor = highlighted
                ? (hasUnsentThreadDraft && queueBadgeCount == 0 ? amberColor : accentBlue)
                : pal.textMuted
            flipThreadsButton.configuration = threadsCfg
            flipThreadsButton.updateConfiguration()
            flipThreadsButton.backgroundColor = .clear
            flipThreadsButton.layer.borderWidth = 0
            flipThreadsButton.layer.borderColor = nil
            flipThreadsButton.accessibilityLabel = queueBadgeCount > 0
                ? "Threads, \(queueBadgeCount) active"
                : "Threads"

            flipThreadsDot.isHidden = !showDot
            flipThreadsDot.backgroundColor = hasUnsentThreadDraft ? amberColor : accentBlue

            var menuItems: [UIAction] = []
            if onOpenNewThreadHere != nil {
                menuItems.append(UIAction(
                    title: "New Thread Here",
                    image: UIImage(systemName: "square.and.pencil")
                ) { [weak self] _ in
                    self?.onOpenNewThreadHere?()
                })
            }
            if showSplitBtn {
                menuItems.append(UIAction(
                    title: isSplit ? "Exit Side-by-Side Split" : "Side-by-Side Split",
                    image: UIImage(systemName: "rectangle.split.2x1")
                ) { [weak self] _ in
                    self?.onToggleLandscapeSplit?()
                })
            }
            flipThreadsButton.menu = menuItems.isEmpty ? nil : UIMenu(title: "Threads", children: menuItems)
        }

        // Optional landscape-only side-by-side split button
        if showSplitBtn {
            topSplitButton.isHidden = false
            var splitCfg = UIButton.Configuration.plain()
            splitCfg.image = UIImage(
                systemName: isSplit ? "rectangle.split.2x1.fill" : "rectangle.split.2x1",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
            )
            splitCfg.baseForegroundColor = isSplit ? accentBlue : pal.textPrimary
            splitCfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
            topSplitButton.configuration = splitCfg
            topSplitButton.updateConfiguration()
            topSplitButton.accessibilityLabel = isSplit
                ? "Exit Side-by-Side Split"
                : "Split Review and Thread Side-by-Side"
            if isSplit {
                topSplitButton.backgroundColor = accentBlue.withAlphaComponent(0.20)
                topSplitButton.layer.borderWidth = 1
                topSplitButton.layer.borderColor = accentBlue.withAlphaComponent(0.45).cgColor
            } else {
                topSplitButton.backgroundColor = pal.railButtonBackground
                topSplitButton.layer.borderWidth = 0
                topSplitButton.layer.borderColor = nil
            }
        } else {
            topSplitButton.isHidden = true
        }

        let nextThreadsTitle = flipThreadsButton.configuration?.title
        if allowRelayout && (
            previousThreadsTitle != nextThreadsTitle
                || wasFlipHidden != workspaceFlipPill.isHidden
                || wasSplitHidden != topSplitButton.isHidden
        ) {
            requestFrameRelayout()
        }
    }

    private func updateSplitSidebarButtonAppearance() {
        guard embeddedInSplitView else { return }
        let pal = ThemePalette.forName(tunables.theme)
        splitSidebarButton.accessibilityLabel = isSplitSidebarVisible ? "Hide Reviews Sidebar" : "Show Reviews Sidebar"
        if isSplitSidebarVisible {
            splitSidebarButton.tintColor = pal.typeColor
            splitSidebarButton.backgroundColor = pal.typeColor.withAlphaComponent(0.18)
            splitSidebarButton.layer.borderWidth = 1
            splitSidebarButton.layer.borderColor = pal.typeColor.withAlphaComponent(0.45).cgColor
        } else {
            splitSidebarButton.tintColor = pal.textPrimary
            splitSidebarButton.backgroundColor = pal.railButtonBackground
            splitSidebarButton.layer.borderWidth = 0
            splitSidebarButton.layer.borderColor = nil
        }
    }

    private func updateSplitSidebarQuickMenu() {
        guard embeddedInSplitView else { return }
        let isLiveReview = (target.liveSummary != nil)
        let hasWorkspaceSwitcher = (onSelectWorkspaceTab != nil)
        let sig = embeddedQueueItems
            .map { "\($0.id)|\($0.position)|\($0.isCurrent)|\($0.hasActiveAgents)|\($0.repoName)|\($0.branch)" }
            .joined(separator: ";") + "|live=\(isLiveReview)|ws=\(hasWorkspaceSwitcher)|q=\(queueBadgeCount)"
        guard sig != lastQueueMenuSignature else { return }
        lastQueueMenuSignature = sig

        var sections: [UIMenuElement] = []

        if hasWorkspaceSwitcher {
            let codeActions: [UIAction] = RevueWorkspaceTab.codeTabs.map { tab in
                let isCurrent = (tab == .reviews)
                return UIAction(
                    title: tab.title,
                    image: UIImage(systemName: tab.systemImage),
                    state: isCurrent ? .on : .off
                ) { [weak self] _ in
                    self?.onSelectWorkspaceTab?(tab)
                }
            }
            sections.append(UIMenu(title: "Revue", options: .displayInline, children: codeActions))

            let threadsTitle = queueBadgeCount > 0
                ? "\(RevueWorkspaceTab.threads.title) (\(queueBadgeCount))"
                : RevueWorkspaceTab.threads.title
            let threadsAction = UIAction(
                title: threadsTitle,
                image: UIImage(systemName: RevueWorkspaceTab.threads.systemImage)
            ) { [weak self] _ in
                self?.onSelectWorkspaceTab?(.threads)
            }
            sections.append(UIMenu(title: "", options: .displayInline, children: [threadsAction]))
        }

        var navActions: [UIAction] = []
        if embeddedQueueItems.count > 1 || (embeddedQueueItems.count == 1 && !embeddedQueueItems[0].isCurrent) {
            navActions.append(UIAction(
                title: "Next in Review Queue",
                image: UIImage(systemName: "arrow.right.circle")
            ) { [weak self] _ in
                self?.onNextInQueue?()
            })
        }
        if isLiveReview {
            navActions.append(UIAction(
                title: "Mark Done & Next",
                image: UIImage(systemName: "checkmark.circle")
            ) { [weak self] _ in
                self?.onMarkDoneAndNext?()
            })
        }
        if !navActions.isEmpty {
            sections.append(UIMenu(title: "", options: .displayInline, children: navActions))
        }

        if !embeddedQueueItems.isEmpty {
            let queueActions: [UIAction] = embeddedQueueItems.prefix(12).map { item in
                let subtitle = item.hasActiveAgents ? "\(item.branch) · AI active" : item.branch
                let action = UIAction(
                    title: "#\(item.position)  \(item.repoName)",
                    subtitle: subtitle,
                    image: item.isCurrent ? UIImage(systemName: "checkmark") : nil,
                    state: item.isCurrent ? .on : .off
                ) { [weak self] _ in
                    self?.onSelectReviewById?(item.id)
                }
                return action
            }
            sections.append(UIMenu(title: "Review Queue", options: .displayInline, children: queueActions))
        }

        if onDismissToInbox != nil {
            let overviewAction = UIAction(
                title: "Reviews Overview",
                image: UIImage(systemName: "square.grid.2x2")
            ) { [weak self] _ in
                self?.tapInbox()
            }
            sections.append(UIMenu(title: "", options: .displayInline, children: [overviewAction]))
        }

        splitSidebarButton.menu = sections.isEmpty
            ? nil
            : UIMenu(title: "Switch Review", children: sections)
    }
    @objc private func railKeyTouchDown(_ sender: UIButton) { railKeyDownAt[ObjectIdentifier(sender)] = CACurrentMediaTime() }
    @objc private func railKeyTouchCancel(_ sender: UIButton) { railKeyDownAt.removeValue(forKey: ObjectIdentifier(sender)) }
    @objc private func tapMap(_ sender: UIButton) { dispatch(.tapRailKey(.map, pressDurationMs: consumeRailPressMs(for: sender), nowMs: nowMs())) }
    @objc private func tapPrev(_ sender: UIButton) { dispatch(.tapRailKey(.prev, pressDurationMs: consumeRailPressMs(for: sender), nowMs: nowMs())) }
    @objc private func tapBack(_ sender: UIButton) { dispatch(.tapRailKey(.back, pressDurationMs: consumeRailPressMs(for: sender), nowMs: nowMs())) }
    @objc private func tapNext(_ sender: UIButton) { dispatch(.tapRailKey(.next, pressDurationMs: consumeRailPressMs(for: sender), nowMs: nowMs())) }
    @objc private func tapReturnToCode() { dispatch(.tapReturnToCode) }
    @objc private func tapOrChip() { dispatch(.tapOrChip) }
    @objc private func tapUndo() { dispatch(.tapUndoDecision) }
    @objc private func tapDecisionYes() { dispatch(.tapDecisionButton(decision: .yes, nowMs: nowMs())) }
    @objc private func tapDecisionNo() { dispatch(.tapDecisionButton(decision: .no, nowMs: nowMs())) }

    @objc private func tapClosePeek() {
        guard state.pane != .closed else { return }
        state.pane = .closed
        triggerLivePeekIfNeeded()
        refreshAllUI()
    }

    @objc private func tapPeekTextSizeDecrease() {
        adjustFontSizeFromPeek(delta: -1)
    }

    @objc private func tapPeekTextSizeIncrease() {
        adjustFontSizeFromPeek(delta: 1)
    }

    private func adjustFontSizeFromPeek(delta: Int) {
        let target = ReaderPreferences.clampFontSize(
            state.fontSizePt + delta,
            min: tunables.minFontSizePt,
            max: tunables.maxFontSizePt
        )
        guard target != state.fontSizePt else { return }
        dispatch(.setFontSize(pt: target))
        if preferences.autoSaveFontSize {
            saveDefaultFontSizePreference(state.fontSizePt)
            updateTextSizeButtonAppearance()
            updatePeekTextSizeControls()
        }
    }

    @objc private func tapPeekTextSizePopover() {
        presentTextSizePopover(from: peekTextSizeValueButton, permittedArrowDirections: [.up, .down])
    }

    @objc private func handlePeekPinch(_ gr: UIPinchGestureRecognizer) {
        switch gr.state {
        case .began:
            cumulativePeekPinchScale = 1.0
            for pan in [peekBodyText.panGestureRecognizer, peekActionScroll.panGestureRecognizer] {
                if pan.state == .began || pan.state == .changed {
                    pan.isEnabled = false
                    pan.isEnabled = true
                }
            }
        case .changed:
            cumulativePeekPinchScale *= gr.scale
            gr.scale = 1.0
            if cumulativePeekPinchScale >= 1.15 {
                cumulativePeekPinchScale = 1.0
                dispatch(.pinchFontSize(deltaSteps: 1))
            } else if cumulativePeekPinchScale <= 0.87 {
                cumulativePeekPinchScale = 1.0
                dispatch(.pinchFontSize(deltaSteps: -1))
            }
        case .ended, .cancelled, .failed:
            cumulativePeekPinchScale = 1.0
        default:
            break
        }
    }

    @objc private func tapToggleNavigator() {
        if isNavigatorOpen {
            dismissNavigator(animated: true)
        } else {
            presentNavigator(tab: navigatorActiveTab)
        }
    }

    @objc private func tapCommitTitlePill() {
        if let cmp = activeComparison, cmp.mode == .netDiff, !cmp.hasEntries {
            presentNavigator(tab: .files)
            return
        }
        presentNavigator(tab: .commits)
    }

    @objc private func tapOpenNavigatorCommits() {
        presentNavigator(tab: .commits)
    }

    @objc private func tapCommitStepperCenter() {
        if let cmp = activeComparison, cmp.mode == .netDiff,
           (displayMap?.fileSections.count ?? cmp.response.netDiff.files.count) > 0 {
            presentNavigator(tab: .files)
            return
        }
        presentNavigator(tab: .commits)
    }

    @objc private func tapOpenNavigatorFiles() {
        presentNavigator(tab: .files)
    }

    @objc private func tapNavigatorBackdrop() {
        dismissNavigator(animated: true)
    }

    @objc private func handleNavigatorClosePan(_ gr: UIPanGestureRecognizer) {
        let topY = CGFloat(layoutMetrics.statusHeight)
        let h = max(120, view.bounds.height - topY)
        let drawerW = navigatorContainer.bounds.width > 0 ? navigatorContainer.bounds.width : 310
        let translation = gr.translation(in: view)
        let velocity = gr.velocity(in: view)

        switch gr.state {
        case .began:
            guard isNavigatorOpen else { return }
            isDraggingNavigatorClose = true
            cancelCompetingNavigatorNonPanGestures(startingFrom: lastNavigatorPanTouchView, excluding: gr)
            let offset = CGFloat(
                SidebarSwipePhysics.clampedCloseOffset(
                    translationX: Double(translation.x),
                    sidebarWidth: Double(drawerW)
                )
            )
            navigatorCloseDragOffset = offset
            let progress = SidebarSwipePhysics.dismissProgress(
                dragOffset: Double(offset),
                sidebarWidth: Double(drawerW)
            )
            navigatorContainer.frame = CGRect(x: offset, y: topY, width: drawerW, height: h)
            navigatorBackdrop.alpha = CGFloat(1.0 - progress)

        case .changed:
            guard isNavigatorOpen, isDraggingNavigatorClose else { return }
            let offset = CGFloat(
                SidebarSwipePhysics.clampedCloseOffset(
                    translationX: Double(translation.x),
                    sidebarWidth: Double(drawerW)
                )
            )
            navigatorCloseDragOffset = offset
            let progress = SidebarSwipePhysics.dismissProgress(
                dragOffset: Double(offset),
                sidebarWidth: Double(drawerW)
            )
            navigatorContainer.frame = CGRect(x: offset, y: topY, width: drawerW, height: h)
            navigatorBackdrop.alpha = CGFloat(1.0 - progress)

        case .ended:
            let wasDragging = isDraggingNavigatorClose
            isDraggingNavigatorClose = false
            navigatorCloseDragOffset = 0
            lastNavigatorPanTouchView = nil
            guard wasDragging else { return }
            if SidebarSwipePhysics.shouldCommitClose(
                translationX: Double(translation.x),
                velocityX: Double(velocity.x),
                sidebarWidth: Double(drawerW)
            ) {
                dismissNavigator(animated: true)
            } else if isNavigatorOpen {
                UIView.animate(
                    withDuration: 0.22,
                    delay: 0,
                    usingSpringWithDamping: 0.9,
                    initialSpringVelocity: 0.2,
                    options: [.curveEaseOut, .beginFromCurrentState]
                ) {
                    self.navigatorBackdrop.alpha = 1
                    self.navigatorContainer.frame = CGRect(x: 0, y: topY, width: drawerW, height: h)
                }
            }

        case .cancelled, .failed:
            let wasDragging = isDraggingNavigatorClose
            isDraggingNavigatorClose = false
            navigatorCloseDragOffset = 0
            lastNavigatorPanTouchView = nil
            guard wasDragging else { return }
            if isNavigatorOpen {
                UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                    self.navigatorBackdrop.alpha = 1
                    self.navigatorContainer.frame = CGRect(x: 0, y: topY, width: drawerW, height: h)
                }
            }

        default:
            break
        }
    }

    private func isHorizontallyScrollable(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.isScrollEnabled else { return false }
        if scrollView.alwaysBounceHorizontal {
            return true
        }
        let visibleWidth = scrollView.bounds.width
            - scrollView.adjustedContentInset.left
            - scrollView.adjustedContentInset.right
        return visibleWidth > 0 && scrollView.contentSize.width > visibleWidth + 4
    }

    private func cancelCompetingNavigatorNonPanGestures(
        startingFrom startView: UIView?,
        excluding activeRecognizer: UIGestureRecognizer
    ) {
        var visited = Set<ObjectIdentifier>()
        var cursor = startView
        while let current = cursor {
            cancelNonPanGestures(on: current, excluding: activeRecognizer, visited: &visited)
            if current === view {
                break
            }
            cursor = current.superview
        }
        if let navRootView = navigatorHostVC?.view {
            cancelNonPanGestures(on: navRootView, excluding: activeRecognizer, visited: &visited)
        }
        cancelNonPanGestures(on: view, excluding: activeRecognizer, visited: &visited)
    }

    private func cancelNonPanGestures(
        on targetView: UIView,
        excluding activeRecognizer: UIGestureRecognizer,
        visited: inout Set<ObjectIdentifier>
    ) {
        guard let recognizers = targetView.gestureRecognizers else { return }
        for recognizer in recognizers {
            let id = ObjectIdentifier(recognizer)
            guard visited.insert(id).inserted else { continue }
            guard recognizer !== activeRecognizer, recognizer.isEnabled else { continue }
            // Mirror `shouldRecognizeSimultaneouslyWith`: standard UIKit gestures are already
            // failed by UIKit's exclusivity/failure rules, so only cancel simultaneous
            // non-standard recognizers (like SwiftUI's UIKitGestureRecognizer) and instant
            // touch-down press recognizers to prevent stray taps on finger-up.
            guard !(recognizer is UIPanGestureRecognizer),
                  !(recognizer is UITapGestureRecognizer),
                  !(recognizer is UISwipeGestureRecognizer),
                  !(recognizer is UIPinchGestureRecognizer),
                  !(recognizer is UIRotationGestureRecognizer),
                  !(recognizer is UIHoverGestureRecognizer) else {
                continue
            }
            if let longPress = recognizer as? UILongPressGestureRecognizer,
               longPress.minimumPressDuration > 0.05 {
                continue
            }
            let isParticipating = recognizer.numberOfTouches > 0
                || recognizer.state == .began
                || recognizer.state == .changed
            if isParticipating {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
        }
    }

    private func shouldYieldNavigatorPanToSubview(_ startView: UIView?) -> Bool {
        var cursor = startView
        while let current = cursor, current !== view {
            if current is UISlider || current is UISwitch || current is UISegmentedControl {
                return true
            }
            if (current is UITextField || current is UITextView) && current.isFirstResponder {
                return true
            }
            if let textView = current as? UITextView, textView.selectedRange.length > 0 {
                return true
            }
            if let scrollView = current as? UIScrollView, isHorizontallyScrollable(scrollView) {
                return true
            }
            cursor = current.superview
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if embeddedInSplitView && !isEmbeddedTabActive {
            return false
        }
        if presentedViewController != nil {
            return false
        }
        if gestureRecognizer === navigatorClosePanGesture {
            guard isNavigatorOpen, !navigatorContainer.isHidden else { return false }
            guard touch.location(in: view).y >= CGFloat(layoutMetrics.statusHeight) else { return false }
            guard !shouldYieldNavigatorPanToSubview(touch.view) else {
                return false
            }
            lastNavigatorPanTouchView = touch.view
            return true
        }
        if gestureRecognizer === leftEdgePanGesture {
            if embeddedInSplitView && isSplitSidebarVisible {
                return false
            }
            guard !preferences.showThumbRail,
                  !isNavigatorOpen,
                  !edgeAuditEnabled,
                  state.screen == .code else {
                return false
            }
            let edgeZone = max(44, view.safeAreaInsets.left + 44)
            return touch.location(in: view).x <= edgeZone
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if embeddedInSplitView && !isEmbeddedTabActive {
            return false
        }
        if gestureRecognizer === leftEdgePanGesture {
            if embeddedInSplitView && isSplitSidebarVisible {
                return false
            }
            return !preferences.showThumbRail && !isNavigatorOpen && !edgeAuditEnabled && state.screen == .code
        }
        if gestureRecognizer === navigatorClosePanGesture {
            guard isNavigatorOpen else { return false }
            let velocity = navigatorClosePanGesture?.velocity(in: view) ?? .zero
            let translation = navigatorClosePanGesture?.translation(in: view) ?? .zero
            return SidebarSwipePhysics.shouldBeginClosePan(
                translationX: Double(translation.x),
                translationY: Double(translation.y),
                velocityX: Double(velocity.x),
                velocityY: Double(velocity.y)
            )
        }
        if gestureRecognizer === peekPinchGesture {
            return !peekPane.isHidden && state.screen == .code
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if gestureRecognizer === navigatorClosePanGesture {
            guard isNavigatorOpen else { return false }
            if let scrollView = otherGestureRecognizer.view as? UIScrollView,
               otherGestureRecognizer === scrollView.panGestureRecognizer,
               scrollView.isDescendant(of: navigatorContainer) {
                return !isHorizontallyScrollable(scrollView)
            }
            if otherGestureRecognizer is UITapGestureRecognizer,
               let otherView = otherGestureRecognizer.view,
               otherView.isDescendant(of: view) {
                return true
            }
            return false
        }
        if gestureRecognizer === leftEdgePanGesture {
            guard !(embeddedInSplitView && isSplitSidebarVisible),
                  !preferences.showThumbRail,
                  !isNavigatorOpen,
                  !edgeAuditEnabled,
                  state.screen == .code,
                  let scrollView = otherGestureRecognizer.view as? UIScrollView,
                  otherGestureRecognizer === scrollView.panGestureRecognizer,
                  scrollView.isDescendant(of: view) else {
                return false
            }
            return true
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        let peekPans: [UIGestureRecognizer] = [
            peekBodyText.panGestureRecognizer,
            peekActionScroll.panGestureRecognizer,
        ]
        if gestureRecognizer === peekPinchGesture && peekPans.contains(where: { $0 === otherGestureRecognizer }) {
            return true
        }
        if otherGestureRecognizer === peekPinchGesture && peekPans.contains(where: { $0 === gestureRecognizer }) {
            return true
        }
        if gestureRecognizer === navigatorClosePanGesture && isNavigatorOpen {
            if otherGestureRecognizer is UIPanGestureRecognizer
                || otherGestureRecognizer is UITapGestureRecognizer
                || otherGestureRecognizer is UISwipeGestureRecognizer
                || otherGestureRecognizer is UIPinchGestureRecognizer
                || otherGestureRecognizer is UIRotationGestureRecognizer {
                return false
            }
            if let longPress = otherGestureRecognizer as? UILongPressGestureRecognizer,
               longPress.minimumPressDuration > 0.05 {
                return false
            }
            return true
        }
        return false
    }

    @objc private func handleLeftEdgeSwipe(_ gr: UIScreenEdgePanGestureRecognizer) {
        guard gr.state == .began,
              !preferences.showThumbRail,
              !isNavigatorOpen,
              !edgeAuditEnabled,
              state.screen == .code else {
            return
        }
        if embeddedInSplitView && !isSplitSidebarVisible {
            onToggleSplitSidebar?()
            return
        }
        presentNavigator(tab: navigatorActiveTab)
    }

    @objc private func tapDiveBack() {
        guard !diveStack.isEmpty else { return }
        let popped = diveStack.removeLast()
        state.pane = .closed
        state.screen = .code
        triggerLivePeekIfNeeded()
        syncLayoutMetricsIfNeeded()
        rebuildDisplayMap()
        let restoreY = diveStack.isEmpty ? savedDiffScrollY : popped.savedScrollY
        state.scrollY = restoreY
        refreshAllUI(targetScrollY: restoreY)
    }

    @objc private func tapReturnToDiffFromDive() {
        guard !diveStack.isEmpty else { return }
        diveStack.removeAll()
        state.pane = .closed
        state.screen = .code
        triggerLivePeekIfNeeded()
        syncLayoutMetricsIfNeeded()
        rebuildDisplayMap()
        state.scrollY = savedDiffScrollY
        refreshAllUI(targetScrollY: savedDiffScrollY)
    }

    @objc private func tapToolbarWholeOrDiff() {
        if !diveStack.isEmpty {
            tapReturnToDiffFromDive()
        } else {
            tapOpenWholeFile()
        }
    }

    @objc private func compareModeSegmentChanged(_ sender: UISegmentedControl) {
        let idx = sender.selectedSegmentIndex
        guard idx >= 0 && idx < compareModeOrder.count else { return }
        switchCompareMode(compareModeOrder[idx])
    }

    @objc private func compareDetailSegmentChanged(_ sender: UISegmentedControl) {
        setCompareFullCommitView(sender.selectedSegmentIndex == 1)
    }

    @objc private func tapCompareMethodFallback() {
        // Handled natively by compareMethodButton.menu (showsMenuAsPrimaryAction = true).
    }

    @objc private func tapToolbarReject() {
        syncCommitIndexForCompareDecisionIfNeeded()
        dispatch(.toggleCommitDecision(decision: .no))
    }

    @objc private func tapToolbarApprove() {
        syncCommitIndexForCompareDecisionIfNeeded()
        dispatch(.toggleCommitDecision(decision: .yes))
    }

    @objc private func tapToolbarPush() {
        if liveReviewID != nil {
            presentPushSheet()
        } else {
            dispatch(.openPushCard)
        }
    }

    @objc private func tapTopBarPush() {
        presentPushSheet()
    }

    private func presentPushSheet() {
        guard let reviewID = liveReviewID else {
            dispatch(.openPushCard)
            return
        }
        if state.pane != .closed {
            state.pane = .closed
            refreshAllUI()
        }
        let repo = liveDetail?.repoName ?? fixture?.repoName ?? "Repository"
        let branch = liveDetail?.branch ?? "HEAD"
        let sheet = PushBranchSheetView(
            reviewId: reviewID,
            repoName: repo,
            branchName: branch,
            api: api,
            onPushed: { [weak self] _ in
                self?.refreshLiveDetailAfterPush(reviewID: reviewID)
            },
            onPullRequestCreated: { [weak self] _ in
                self?.refreshLiveDetailAfterPush(reviewID: reviewID)
            },
            onUnregistered: nil
        )
        let host = UIHostingController(rootView: sheet)
        host.modalPresentationStyle = .pageSheet
        if let presentation = host.sheetPresentationController {
            presentation.detents = [.large()]
            presentation.prefersGrabberVisible = true
        }
        present(host, animated: true)
    }

    private func refreshLiveDetailAfterPush(reviewID: String) {
        Task { [weak self] in
            guard let self else { return }
            if self.liveDetail != nil {
                await self.reloadReviewAfterBranchMutation()
                return
            }
            await self.loadLiveReview(id: reviewID)
            self.onReviewMutated?()
        }
    }

    private func syncCommitIndexForCompareDecisionIfNeeded() {
        if let cmp = activeComparison,
           cmp.mode == .perCommit,
           let entry = cmp.currentEntry,
           let realIdx = branchCommitIndex(forSHA: entry.commit.sha) {
            state.commitIndex = realIdx
        }
    }

    private func showUndoToast(commitIndex: Int, decision: CommitDecision) {
        undoToastTask?.cancel()
        let shortSha = (fixture != nil && commitIndex < fixture!.commits.count)
            ? fixture!.commits[commitIndex].shortSha
            : "commit"
        let verb = (decision == .yes) ? "Approved" : "Rejected"
        undoToastLabel.text = "\(verb) \(shortSha)"
        undoToastView.isHidden = false
        undoToastView.alpha = 0
        view.bringSubviewToFront(undoToastView)
        layoutUndoToastFrame()
        UIView.animate(withDuration: 0.18) {
            self.undoToastView.alpha = 1
        }
        undoToastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.hideUndoToast()
        }
    }

    private func hideUndoToast() {
        undoToastTask?.cancel()
        undoToastTask = nil
        guard !undoToastView.isHidden else { return }
        UIView.animate(withDuration: 0.16, animations: {
            self.undoToastView.alpha = 0
        }, completion: { _ in
            if self.undoToastView.alpha < 0.05 {
                self.undoToastView.isHidden = true
            }
        })
    }

    @objc private func tapGoDive() {
        if showingRefsInPane {
            tapGoCurrentRef()
            return
        }
        guard let def = currentPeek?.definition, def.inRepo else { return }
        diveInto(path: def.path, line: def.line)
    }

    @objc private func tapRefs() {
        guard let reviewID = liveReviewID,
              let commit = activeDisplayCommit(),
              case let .token(pick) = state.pane else { return }
        let filePath = activeFilePath(for: pick.primary, in: commit)
        let sha = activeCommitSHA()
        guard !sha.isEmpty, !filePath.isEmpty else { return }
        let changedFiles = commit.files.map(\.path)

        isLoadingPeek = true
        refreshAllUI()
        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await self.api.askReferences(
                    reviewId: reviewID, sha: sha, path: filePath,
                    line: pick.primary.lineNo, character: pick.primary.sourceCharStart,
                    changedFiles: changedFiles
                )
                self.isLoadingPeek = false
                self.currentRefs = res
                self.currentRefIndex = 0
                self.showingRefsInPane = true
                self.refreshAllUI()
            } catch {
                self.isLoadingPeek = false
                self.refreshAllUI()
            }
        }
    }

    @objc private func tapPrevRef() {
        guard let count = currentRefs?.sites?.count, count > 0 else { return }
        currentRefIndex = (currentRefIndex - 1 + count) % count
        refreshAllUI()
    }

    @objc private func tapNextRef() {
        guard let count = currentRefs?.sites?.count, count > 0 else { return }
        currentRefIndex = (currentRefIndex + 1) % count
        refreshAllUI()
    }

    @objc private func tapGoCurrentRef() {
        guard let sites = currentRefs?.sites, !sites.isEmpty else { return }
        let site = sites[max(0, min(sites.count - 1, currentRefIndex))]
        diveInto(path: site.path, line: site.line)
    }

    @objc private func tapShowDefInPane() {
        showingRefsInPane = false
        refreshAllUI()
    }

    @objc private func tapToggleCurrentLineFileCollapse() {
        guard diveStack.isEmpty,
              case let .line(rowIndex, _) = state.pane,
              let map = displayMap,
              let fi = map.fileIndex(forRowIndex: rowIndex) else { return }
        dispatch(.tapFileHeader(fileIndex: fi, pressDurationMs: 0))
    }

    @objc private func tapOpenWholeFile() {
        guard let commit = activeDisplayCommit(), let map = displayMap, !commit.files.isEmpty else { return }
        let probeOffset = (preferences.showReadingGuide || preferences.showThumbRail)
            ? layoutMetrics.readingLineY
            : min(120.0, layoutMetrics.codeRect.height * 0.25)
        let probeY = Double(codeCanvas.contentOffset.y) + probeOffset
        if let rowIdx = map.rowIndex(atY: probeY) {
            let row = map.rows[rowIdx]
            let targetFileIdx: Int
            let targetLine: Int
            switch row.kind {
            case let .fileHeader(fi): targetFileIdx = fi; targetLine = 1
            case let .hunkHeader(fi, _): targetFileIdx = fi; targetLine = 1
            case let .code(fi, _, _, _): targetFileIdx = fi; targetLine = row.newNo ?? row.oldNo ?? 1
            default: targetFileIdx = 0; targetLine = 1
            }
            if targetFileIdx < commit.files.count {
                diveInto(path: commit.files[targetFileIdx].path, line: targetLine)
            }
        }
    }

    @objc private func tapPushStart() {
        let p = Point2D(x: Double(pushStartButton.center.x), y: Double(pushStartButton.center.y))
        dispatch(.tapPushStart(point: p, nowMs: nowMs()))
    }

    @objc private func tapPushConfirm() {
        let p = Point2D(x: Double(pushConfirmButton.center.x), y: Double(pushConfirmButton.center.y))
        dispatch(.tapPushConfirm(point: p, nowMs: nowMs()))
    }

    @objc private func tapPrevCommit() {
        if var cmp = activeComparison {
            switch cmp.mode {
            case .perCommit:
                let oldY = Double(codeCanvas.contentOffset.y)
                if let restoredY = cmp.stepEntry(
                    delta: -1,
                    preservingScrollY: oldY,
                    hasBranchCommit: { self.hasBranchCommit(sha: $0) }
                ) {
                    activeComparison = cmp
                    diveStack.removeAll()
                    state.scrollY = restoredY
                    state.pane = .closed
                    state.screen = .code
                    triggerLivePeekIfNeeded()
                    rebuildDisplayMap()
                    refreshAllUI(targetScrollY: restoredY)
                }
            case .netDiff:
                if let map = displayMap,
                   let pos = map.activeFileSectionPosition(atY: Double(codeCanvas.contentOffset.y)),
                   pos > 0 {
                    jumpToFile(fileIndex: map.fileSections[pos - 1].fileIndex)
                }
            case .rangeDiff:
                if let map = displayMap,
                   let pos = map.activeRangeDiffPairPosition(atY: Double(codeCanvas.contentOffset.y)),
                   pos > 0 {
                    jumpToRangeDiffPair(pairIndex: pos - 1)
                }
            }
            return
        }
        if state.commitIndex > 0 { dispatch(.selectCommit(index: state.commitIndex - 1)) }
    }

    @objc private func tapNextCommit() {
        if var cmp = activeComparison {
            switch cmp.mode {
            case .perCommit:
                let oldY = Double(codeCanvas.contentOffset.y)
                if let restoredY = cmp.stepEntry(
                    delta: 1,
                    preservingScrollY: oldY,
                    hasBranchCommit: { self.hasBranchCommit(sha: $0) }
                ) {
                    activeComparison = cmp
                    diveStack.removeAll()
                    state.scrollY = restoredY
                    state.pane = .closed
                    state.screen = .code
                    triggerLivePeekIfNeeded()
                    rebuildDisplayMap()
                    refreshAllUI(targetScrollY: restoredY)
                }
            case .netDiff:
                if let map = displayMap,
                   let pos = map.activeFileSectionPosition(atY: Double(codeCanvas.contentOffset.y)),
                   pos + 1 < map.fileSections.count {
                    jumpToFile(fileIndex: map.fileSections[pos + 1].fileIndex)
                }
            case .rangeDiff:
                if let map = displayMap,
                   let pos = map.activeRangeDiffPairPosition(atY: Double(codeCanvas.contentOffset.y)),
                   pos + 1 < map.rangeDiffPairs.count {
                    jumpToRangeDiffPair(pairIndex: pos + 1)
                }
            }
            return
        }
        if state.commitIndex + 1 < state.commitCount { dispatch(.selectCommit(index: state.commitIndex + 1)) }
    }

    // MARK: - Compare Against Existing Commit

    @objc private func tapOpenComparePicker() {
        guard let reviewID = liveReviewID else {
            let alert = UIAlertController(
                title: "Live Repo Required",
                message: "Open a live branch from Inbox connected to revued to diff against an existing commit, remote branch, or reflog tip.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        let picker = ComparePickerView(
            reviewId: reviewID,
            repoName: liveDetail?.repoName ?? fixture?.repoName ?? "repo",
            branch: liveDetail?.branch ?? "HEAD",
            api: api,
            activeSession: activeComparison,
            isLightTheme: tunables.theme.lowercased() == "light",
            onSelectTarget: { [weak self] againstRef, directOnly in
                self?.reloadComparison(against: againstRef, directOnly: directOnly)
            },
            onClearComparison: { [weak self] in
                self?.exitCompareMode()
            }
        )
        let host = UIHostingController(rootView: picker)
        host.modalPresentationStyle = .formSheet
        present(host, animated: true)
    }

    private func reloadComparison(against ref: String, directOnly: Bool) {
        compareTask?.cancel()
        compareTask = Task { [weak self] in
            await self?.activateComparison(against: ref, directOnly: directOnly, silentFallback: false)
        }
    }

    private func formatCompareTargetLabel(_ response: ReviewCompareResponse, includeSha: Bool = false) -> String {
        ComparePresentation.targetLabel(
            againstRef: response.againstRef,
            againstSha: response.againstSha,
            againstShortSha: response.againstShortSha,
            includeSha: includeSha
        )
    }

    private func activateComparison(against ref: String, directOnly: Bool, silentFallback: Bool) async {
        guard let reviewID = liveReviewID else { return }
        let priorBranchCommitIndex = activeComparison?.priorBranchCommitIndex ?? state.commitIndex
        let priorBranchScrollY = activeComparison?.priorBranchScrollY ?? (diveStack.isEmpty ? Double(codeCanvas.contentOffset.y) : savedDiffScrollY)

        compareRequestToken += 1
        let myToken = compareRequestToken
        loadingOverlay.startAnimating()
        defer {
            if compareRequestToken == myToken {
                loadingOverlay.stopAnimating()
            }
        }
        do {
            let resp = try await api.compareReview(reviewId: reviewID, against: ref, direct: directOnly)
            guard !Task.isCancelled, compareRequestToken == myToken else { return }

            // If HEAD moved since the review was opened (e.g. after amending/rebasing), refresh branch detail
            // so per-commit interdiff decisions and Push readiness bind to the live branch commits.
            if resp.headSha != liveDetail?.headSha, let refreshed = try? await api.loadReview(id: reviewID) {
                guard !Task.isCancelled, compareRequestToken == myToken else { return }
                reviewReloadToken += 1
                liveDetail = refreshed
                fixture = refreshed.asFixture
                let keepFontSize = state.fontSizePt
                let keepCollapsed = state.collapsedFilesByScope
                var refreshedState = ReviewState(commitCount: max(1, refreshed.commits.count), tunables: tunables)
                refreshedState.fontSizePt = keepFontSize
                refreshedState.collapsedFilesByScope = keepCollapsed
                for (i, c) in refreshed.commits.enumerated() {
                    if let d = CommitDecision(rawValue: c.decision) {
                        refreshedState.decisions[i] = d
                    }
                }
                if let firstPending = refreshed.commits.firstIndex(where: { $0.decision == "undecided" }) {
                    refreshedState.commitIndex = firstPending
                }
                state = refreshedState
                onReviewMutated?()
                persistSessionContinuity()
            }

            // Sync any server-side decisions onto branch state
            for entry in resp.entries where entry.decidable {
                if let decStr = entry.decision,
                   let dec = CommitDecision(rawValue: decStr),
                   let idx = branchCommitIndex(forSHA: entry.commit.sha) {
                    state.decisions[idx] = dec
                }
            }
            let clampedPriorIdx = min(priorBranchCommitIndex, max(0, (fixture?.commits.count ?? 1) - 1))
            activeComparison = CompareSessionState(
                response: resp,
                directOnly: directOnly,
                priorBranchCommitIndex: clampedPriorIdx,
                priorBranchScrollY: priorBranchScrollY
            )
            diveStack.removeAll()
            state.pane = .closed
            state.screen = .code
            state.scrollY = 0
            triggerLivePeekIfNeeded()
            rebuildDisplayMap()
            refreshAllUI(targetScrollY: 0)
        } catch {
            guard !Task.isCancelled else { return }
            if !silentFallback {
                let alert = UIAlertController(
                    title: "Compare Failed",
                    message: error.localizedDescription,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                present(alert, animated: true)
            }
        }
    }

    private func switchCompareMode(_ mode: CompareViewMode) {
        guard var cmp = activeComparison else { return }
        let oldY = diveStack.isEmpty ? Double(codeCanvas.contentOffset.y) : savedDiffScrollY
        let restoredY = cmp.switchMode(
            to: mode,
            preservingScrollY: oldY,
            hasBranchCommit: { self.hasBranchCommit(sha: $0) }
        )
        activeComparison = cmp
        diveStack.removeAll()
        state.pane = .closed
        state.screen = .code
        state.scrollY = restoredY
        triggerLivePeekIfNeeded()
        rebuildDisplayMap()
        refreshAllUI(targetScrollY: restoredY)
    }

    private func selectCompareEntry(at idx: Int) {
        guard var cmp = activeComparison else { return }
        let oldY = diveStack.isEmpty ? Double(codeCanvas.contentOffset.y) : savedDiffScrollY
        let restoredY = cmp.selectEntry(
            at: idx,
            preservingScrollY: oldY,
            hasBranchCommit: { self.hasBranchCommit(sha: $0) }
        )
        activeComparison = cmp
        diveStack.removeAll()
        state.pane = .closed
        state.screen = .code
        state.scrollY = restoredY
        triggerLivePeekIfNeeded()
        rebuildDisplayMap()
        refreshAllUI(targetScrollY: restoredY)
    }

    private func setCompareShowUnchanged(_ show: Bool) {
        guard var cmp = activeComparison else { return }
        let prevEntryId = cmp.currentEntry.map(CompareSessionState.entryIdentity)
        let oldY = diveStack.isEmpty ? Double(codeCanvas.contentOffset.y) : savedDiffScrollY
        cmp.saveScrollY(oldY, hasBranchCommit: { self.hasBranchCommit(sha: $0) })
        cmp.setShowUnchanged(show)
        let nextEntryId = cmp.currentEntry.map(CompareSessionState.entryIdentity)
        activeComparison = cmp

        if cmp.mode == .perCommit && prevEntryId != nextEntryId {
            let nextKey = cmp.scopeKey(hasBranchCommit: { self.hasBranchCommit(sha: $0) })
            let restoredY = cmp.scrollYByScope[nextKey] ?? 0
            diveStack.removeAll()
            state.pane = .closed
            state.screen = .code
            state.scrollY = restoredY
            triggerLivePeekIfNeeded()
            rebuildDisplayMap()
            refreshAllUI(targetScrollY: restoredY)
        } else {
            refreshAllUI()
        }
    }

    private func setCompareFullCommitView(_ showFull: Bool) {
        guard var cmp = activeComparison,
              cmp.mode == .perCommit,
              let entry = cmp.currentEntry else { return }
        let oldY = diveStack.isEmpty ? Double(codeCanvas.contentOffset.y) : savedDiffScrollY
        let restoredY = cmp.setFullCommitView(
            showFull,
            for: entry,
            preservingScrollY: oldY,
            hasBranchCommit: { self.hasBranchCommit(sha: $0) }
        )
        activeComparison = cmp
        diveStack.removeAll()
        state.pane = .closed
        state.screen = .code
        state.scrollY = restoredY
        triggerLivePeekIfNeeded()
        rebuildDisplayMap()
        refreshAllUI(targetScrollY: restoredY)
    }

    private func exitCompareMode() {
        compareTask?.cancel()
        let restore = activeComparison?.exitRestoreTarget(branchCommitIndexForSHA: { self.branchCommitIndex(forSHA: $0) })
        activeComparison = nil
        diveStack.removeAll()
        state.pane = .closed
        state.screen = .code
        if let restore, let fixture, !fixture.commits.isEmpty {
            state.commitIndex = max(0, min(fixture.commits.count - 1, restore.commitIndex))
            state.scrollY = max(0, restore.scrollY)
        } else {
            state.scrollY = 0
        }
        triggerLivePeekIfNeeded()
        rebuildDisplayMap()
        let maxScroll = max(0, (displayMap?.totalHeightPt ?? 0) - layoutMetrics.codeRect.height)
        let clampedY = max(0, min(maxScroll, state.scrollY))
        state.scrollY = clampedY
        refreshAllUI(targetScrollY: clampedY)
    }

    @objc private func tapExitCompare() {
        exitCompareMode()
    }

    @objc private func tapQuoteInThread() {
        let quote: String
        if let anchor = activeSelectionAnchor() {
            quote = ThreadReviewLinker.formatCodeQuote(
                filePath: anchor.filePath,
                line: anchor.line > 0 ? anchor.line : nil,
                symbol: anchor.tokenText
            )
        } else {
            switch state.pane {
            case let .token(pick):
                let row: DisplayRow? = (displayMap != nil && pick.primary.rowIndex >= 0 && pick.primary.rowIndex < displayMap!.rows.count)
                    ? displayMap!.rows[pick.primary.rowIndex]
                    : nil
                let path = diveStack.last?.filePath
                    ?? displayMap.flatMap { map in
                        map.fileIndex(forRowIndex: pick.primary.rowIndex)
                            .flatMap { fi in map.fileSections.first(where: { $0.fileIndex == fi })?.path }
                    }
                    ?? ""
                quote = ThreadReviewLinker.formatCodeQuote(
                    filePath: path,
                    line: row?.newNo ?? row?.oldNo,
                    symbol: pick.primary.text
                )
            case let .line(rowIdx, _):
                let row: DisplayRow? = (displayMap != nil && rowIdx >= 0 && rowIdx < displayMap!.rows.count)
                    ? displayMap!.rows[rowIdx]
                    : nil
                let path = diveStack.last?.filePath
                    ?? displayMap.flatMap { map in
                        map.fileIndex(forRowIndex: rowIdx)
                            .flatMap { fi in map.fileSections.first(where: { $0.fileIndex == fi })?.path }
                    }
                    ?? ""
                quote = ThreadReviewLinker.formatCodeQuote(
                    filePath: path,
                    line: row?.newNo ?? row?.oldNo,
                    symbol: nil
                )
            case .closed:
                quote = ""
            }
        }
        guard !quote.isEmpty else { return }
        tapClosePeek()
        onQuoteInThread?(quote)
    }

    @objc private func tapCopy() {
        let text: String?
        switch state.pane {
        case let .token(pick): text = pick.primary.text
        case let .line(rowIdx, _):
            if let anchor = resolveAnchorForSelectedLine(rowIndex: rowIdx, tokenText: nil), anchor.isCommitMessage {
                text = anchor.lineText
            } else if let map = displayMap, rowIdx >= 0 && rowIdx < map.rows.count {
                text = map.rows[rowIdx].text
            } else {
                text = nil
            }
        case .closed: text = nil
        }
        if let text {
            UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true])
        }
    }

    private func applyThemeToChrome() {
        let pal = ThemePalette.forName(tunables.theme)
        let style: UIUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
        overrideUserInterfaceStyle = style
        view.backgroundColor = pal.background

        topBar.backgroundColor = pal.chromeBackground
        topBarDivider.backgroundColor = pal.border.withAlphaComponent(0.55)
        inboxButton.tintColor = pal.typeColor
        updateSplitSidebarButtonAppearance()
        updateWorkspaceFlipControlsAppearance(allowRelayout: false)
        navigatorButton.tintColor = pal.textPrimary
        navigatorButton.backgroundColor = pal.railButtonBackground
        commitTitleControl.backgroundColor = pal.railButtonBackground.withAlphaComponent(0.85)
        commitTitleControl.layer.borderColor = pal.border.withAlphaComponent(0.5).cgColor
        scopeLabel.textColor = pal.textPrimary
        commitTitleChevron.tintColor = pal.textMuted
        textSizeButton.backgroundColor = pal.railButtonBackground

        contextSubBarDivider.backgroundColor = pal.border.withAlphaComponent(0.55)

        railView.backgroundColor = pal.chromeBackground
        railDivider.backgroundColor = pal.border.withAlphaComponent(0.5)
        for btn in [mapButton, prevButton, backButton] {
            btn.backgroundColor = pal.railButtonBackground
            var cfg = btn.configuration ?? UIButton.Configuration.plain()
            cfg.baseForegroundColor = pal.textPrimary
            btn.configuration = cfg
        }
        nextButton.backgroundColor = pal.typeColor.withAlphaComponent(0.22)
        var nextCfg = nextButton.configuration ?? UIButton.Configuration.plain()
        nextCfg.baseForegroundColor = pal.textPrimary
        nextButton.configuration = nextCfg

        stripView.backgroundColor = pal.chromeBackground
        stripDivider.backgroundColor = pal.border.withAlphaComponent(0.55)
        commitStepperBox.backgroundColor = pal.railButtonBackground

        peekPane.backgroundColor = pal.paneBackground
        peekPane.layer.borderColor = pal.pickHighlightStroke.withAlphaComponent(0.85).cgColor
        peekCloseButton.tintColor = pal.textMuted
        peekCloseButton.backgroundColor = pal.railButtonBackground
        peekSourceLabel.textColor = pal.typeColor
        peekActionDivider.backgroundColor = pal.border.withAlphaComponent(0.55)
        updatePeekTextSizeControls()
        if state.pane == .closed {
            peekBodyText.textColor = pal.textPrimary
        }

        undoToastView.backgroundColor = pal.paneBackground
        undoToastView.layer.borderColor = pal.border.cgColor
        undoToastLabel.textColor = pal.textPrimary
        undoToastButton.setTitleColor(pal.typeColor, for: .normal)

        navigatorContainer.backgroundColor = pal.paneBackground
        navigatorHostVC?.overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark

        decisionCard.backgroundColor = pal.background
        decisionTitleLabel.textColor = pal.textPrimary
        decisionStatsLabel.textColor = pal.textMuted
        backToCodeButton.tintColor = pal.typeColor

        pushCard.backgroundColor = pal.background
        pushTitleLabel.textColor = pal.textPrimary
        pushStatusLabel.textColor = pal.textMuted
        pushBackToCodeButton.tintColor = pal.typeColor

        agentBanner.backgroundColor = pal.paneBackground
        agentBannerLabel.textColor = pal.textPrimary
        agentSpinner.color = pal.typeColor
        agentDismissBtn.setTitleColor(pal.textMuted, for: .normal)
        for btn in [agentPrimaryBtn, agentSecondaryBtn] {
            btn.backgroundColor = pal.railButtonBackground
            btn.setTitleColor(pal.textPrimary, for: .normal)
        }

        toolbarChipSignatures.removeAll()
        subBarButtonSignatures.removeAll()
        lastTopPushSignature = nil
        lastStepperSignature = nil
        lastNextRailTitle = nil
        lastPeekActionSignature = ""
        lastContextSubBarSignature = ""
        lastAgentBannerSignature = ""

        updateTextSizeButtonAppearance()
        updateTopRefreshButtonAppearance()
        updateTopPushButtonAppearance()
        updateContextSubBar()
        updateBottomToolbar()
        updateAgentBanner()
    }

    private func updateTopRefreshButtonAppearance() {
        let pal = ThemePalette.forName(tunables.theme)
        topRefreshButton.isHidden = (liveReviewID == nil)
        topRefreshButton.tintColor = pal.textPrimary
        topRefreshButton.backgroundColor = pal.railButtonBackground
        topRefreshSpinner.color = pal.typeColor
        if isManualReviewRefreshInFlight {
            topRefreshButton.setImage(nil, for: .normal)
            topRefreshButton.isEnabled = false
            topRefreshSpinner.startAnimating()
        } else {
            topRefreshSpinner.stopAnimating()
            topRefreshButton.setImage(
                UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)),
                for: .normal
            )
            topRefreshButton.isEnabled = true
        }
    }

    private func updateTopPushButtonAppearance(allowRelayout: Bool = true) {
        guard liveReviewID != nil else {
            let hiddenSig = TopPushSignature(isHidden: true, title: nil, symbol: nil, bgKey: 0, fgKey: 0)
            if lastTopPushSignature != hiddenSig {
                lastTopPushSignature = hiddenSig
                topPushButton.isHidden = true
            }
            return
        }
        topPushButton.isHidden = false
        let pal = ThemePalette.forName(tunables.theme)
        let compact = topBar.bounds.width > 10 && topBar.bounds.width < 470
        let push = liveDetail?.push
        let isUpToDate = push?.isPushedUpToDate == true
        let hasPriorPush = (push?.lastPushedSha?.isEmpty == false)

        let title: String?
        let symbol: String
        let bg: UIColor
        let fg: UIColor
        if isUpToDate, let prNum = push?.prNumber, prNum > 0 {
            title = compact ? nil : "PR #\(prNum)"
            symbol = "arrow.triangle.pull"
            bg = UIColor.systemPurple.withAlphaComponent(0.24)
            fg = UIColor.systemPurple
        } else if isUpToDate {
            title = compact ? nil : "Pushed"
            symbol = "checkmark.circle.fill"
            bg = UIColor.systemGreen.withAlphaComponent(0.24)
            fg = UIColor.systemGreen
        } else if hasPriorPush {
            title = compact ? nil : "Re-push"
            symbol = "arrow.up.circle.fill"
            bg = UIColor.systemOrange.withAlphaComponent(0.24)
            fg = UIColor.systemOrange
        } else if state.allCommitsApproved {
            title = compact ? nil : "Push"
            symbol = "arrow.up.circle.fill"
            bg = UIColor.systemGreen.withAlphaComponent(0.24)
            fg = UIColor.systemGreen
        } else {
            title = compact ? nil : "Push"
            symbol = "arrow.up.circle.fill"
            bg = pal.typeColor.withAlphaComponent(0.20)
            fg = pal.typeColor
        }

        let sig = TopPushSignature(
            isHidden: false,
            title: title,
            symbol: symbol,
            bgKey: rgbaKey(bg),
            fgKey: rgbaKey(fg)
        )
        if lastTopPushSignature == sig {
            return
        }
        let previousTitle = lastTopPushSignature?.title ?? topPushButton.configuration?.title
        lastTopPushSignature = sig

        var cfg = topPushButton.configuration ?? UIButton.Configuration.filled()
        cfg.title = title
        cfg.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold))
        cfg.imagePadding = (title?.isEmpty == false) ? 4 : 0
        cfg.cornerStyle = .medium
        cfg.baseBackgroundColor = bg
        cfg.baseForegroundColor = fg
        cfg.contentInsets = (title?.isEmpty == false)
            ? NSDirectionalEdgeInsets(top: 4, leading: 9, bottom: 4, trailing: 9)
            : NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
            return out
        }
        topPushButton.configuration = cfg
        topPushButton.updateConfiguration()
        if allowRelayout && previousTitle != title {
            requestFrameRelayout()
        }
    }

    private func updateTextSizeButtonAppearance() {
        let pal = ThemePalette.forName(tunables.theme)
        let effectiveDefault = preferences.effectiveFontSize(for: serverTunables)
        let isUnsaved = (state.fontSizePt != effectiveDefault)
        textSizeButton.setTitle("Aa", for: .normal)
        textSizeButton.setTitleColor(isUnsaved ? pal.typeColor : pal.textPrimary, for: .normal)
    }

    private func saveDefaultFontSizePreference(_ savedPt: Int?) {
        let clamped = savedPt.map {
            ReaderPreferences.clampFontSize($0, min: tunables.minFontSizePt, max: tunables.maxFontSizePt)
        }
        preferences = ReaderPreferencesStore.update {
            $0.defaultFontSizePt = clamped
        }
        var updated = tunables
        updated.fontSizePt = serverTunables.fontSizePt
        tunables = preferences.applying(to: updated)
    }

    private func currentScopeHasExpandedContext() -> Bool {
        guard let ctx = currentDiffContext(),
              let perFile = contextExpansionsByScope[ctx.scopeKey] else {
            return false
        }
        return perFile.values.contains(where: { $0.hasRevealedContext })
    }

    @objc private func openTextSizePopover() {
        presentTextSizePopover(from: textSizeButton, permittedArrowDirections: .up)
    }

    private func presentTextSizePopover(
        from sourceView: UIView,
        permittedArrowDirections: UIPopoverArrowDirection
    ) {
        let map = displayMap
        let collapsibleCount = (diveStack.isEmpty && state.screen == .code) ? (map?.collapsibleFileIndices.count ?? 0) : 0
        let collapsedCount = (diveStack.isEmpty && state.screen == .code && map != nil)
            ? map!.collapsedFiles.intersection(map!.collapsibleFileIndices).count
            : 0
        let hasExpanded = diveStack.isEmpty && currentScopeHasExpandedContext()

        let popoverView = TextSizePopoverView(
            currentFontSizePt: state.fontSizePt,
            savedDefaultFontSizePt: preferences.defaultFontSizePt,
            autoSaveFontSize: preferences.autoSaveFontSize,
            columnsEstimate: displayMap?.metrics.columns ?? currentMetrics().columns,
            minFontSizePt: tunables.minFontSizePt,
            maxFontSizePt: tunables.maxFontSizePt,
            serverDefaultFontSizePt: serverTunables.fontSizePt,
            currentTheme: tunables.theme,
            showDecisionControls: preferences.showDecisionControls,
            showReadingGuide: preferences.showReadingGuide,
            showThumbRail: preferences.showThumbRail,
            railSide: tunables.railSide,
            collapsibleFileCount: collapsibleCount,
            collapsedFileCount: collapsedCount,
            hasExpandedContext: hasExpanded,
            onPreviewFontSize: { [weak self] targetPt in
                guard let self else { return 0 }
                self.dispatch(.setFontSize(pt: targetPt))
                return self.displayMap?.metrics.columns ?? self.currentMetrics().columns
            },
            onSaveDefaultFontSize: { [weak self] savedPt in
                guard let self else { return }
                self.saveDefaultFontSizePreference(savedPt)
                self.refreshAllUI()
            },
            onSetAutoSave: { [weak self] enabled in
                guard let self else { return }
                self.preferences = ReaderPreferencesStore.update { $0.autoSaveFontSize = enabled }
                self.refreshAllUI()
            },
            onSetTheme: { [weak self] newTheme in
                guard let self else { return }
                let normalized = ReaderPreferences.normalizeTheme(newTheme) ?? "molokai"
                self.preferences = ReaderPreferencesStore.update { $0.preferredTheme = normalized }
                self.tunables.theme = normalized
                self.applyThemeToChrome()
                self.presentedViewController?.overrideUserInterfaceStyle = (normalized == "light") ? .light : .dark
                self.refreshAllUI()
            },
            onSetShowDecisionControls: { [weak self] enabled in
                guard let self else { return }
                self.preferences = ReaderPreferencesStore.update { $0.showDecisionControls = enabled }
                self.refreshAllUI()
            },
            onSetShowReadingGuide: { [weak self] enabled in
                guard let self else { return }
                self.preferences = ReaderPreferencesStore.update { $0.showReadingGuide = enabled }
                self.refreshAllUI()
            },
            onSetShowThumbRail: { [weak self] enabled in
                guard let self else { return 0 }
                self.preferences = ReaderPreferencesStore.update { $0.showThumbRail = enabled }
                let restoredY = self.syncLayoutMetricsIfNeeded()
                self.requestFrameRelayout()
                self.refreshAllUI(targetScrollY: restoredY)
                return self.displayMap?.metrics.columns ?? self.currentMetrics().columns
            },
            onSetRailSide: { [weak self] side in
                guard let self else { return }
                self.preferences = ReaderPreferencesStore.update { $0.preferredRailSide = side }
                self.tunables.railSide = side
                self.requestFrameRelayout()
                self.refreshAllUI()
            },
            onCollapseAllFiles: { [weak self] collapsed in
                self?.dispatch(.setAllFilesCollapsed(collapsed: collapsed))
            },
            onResetExpandedContext: { [weak self] in
                self?.resetExpandedContextForCurrentScope()
            },
            onOpenDiagnostics: { [weak self] in
                guard let self else { return }
                if self.presentedViewController != nil {
                    self.dismiss(animated: true) { [weak self] in
                        self?.openStage1Lab()
                    }
                } else {
                    self.openStage1Lab()
                }
            }
        )
        let host = UIHostingController(rootView: popoverView)
        host.overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: 340, height: 560)
        if let pop = host.popoverPresentationController {
            pop.sourceView = sourceView
            pop.sourceRect = sourceView.bounds
            pop.permittedArrowDirections = permittedArrowDirections
        }
        present(host, animated: true)
    }

    private func resetExpandedContextForCurrentScope() {
        guard let ctx = currentDiffContext(), let oldMap = displayMap else { return }
        let oldScrollY = Double(codeCanvas.contentOffset.y)
        let anchor = oldMap.readingLineAnchor(scrollY: oldScrollY, readingLineY: layoutMetrics.readingLineY)
        contextExpansionsByScope.removeValue(forKey: ctx.scopeKey)
        state.pane = .closed
        triggerLivePeekIfNeeded()
        rebuildDisplayMap()
        let restoredY: Double
        if let newMap = displayMap, let anchor {
            restoredY = newMap.scrollY(
                forAnchor: anchor,
                readingLineY: layoutMetrics.readingLineY,
                viewportHeight: layoutMetrics.codeRect.height
            )
        } else {
            restoredY = 0
        }
        state.scrollY = restoredY
        refreshAllUI(targetScrollY: restoredY)
    }

    private func mergeExpansionGap(
        into existing: FileContextExpansionState,
        from planned: FileContextExpansionState,
        gapIndex: Int,
        origHunkCount: Int,
        file: DiffFile,
        knownTotalLines: Int?,
        autoBridgeTrailing: Bool = false
    ) -> FileContextExpansionState {
        var merged = existing
        if gapIndex == 0 {
            merged.leadingUpRevealed = max(merged.leadingUpRevealed, planned.leadingUpRevealed)
        } else if gapIndex > 0 && gapIndex < origHunkCount {
            if let plannedRev = planned.interHunkRevealed[gapIndex] {
                let prevRev = merged.interHunkRevealed[gapIndex] ?? InterHunkReveal()
                merged.interHunkRevealed[gapIndex] = InterHunkReveal(
                    down: max(prevRev.down, plannedRev.down),
                    up: max(prevRev.up, plannedRev.up)
                )
            }
        } else if gapIndex == origHunkCount {
            merged.trailingDownRevealed = max(merged.trailingDownRevealed, planned.trailingDownRevealed)
        }
        if let total = knownTotalLines ?? planned.knownTotalLines ?? merged.knownTotalLines {
            merged = DiffContextExpander.clampedState(
                merged,
                for: file,
                totalLines: total,
                autoBridgeTrailing: autoBridgeTrailing
            )
        }
        return merged
    }

    private func applyExpandedContext(
        scopeKey: String,
        file: DiffFile,
        plan: ContextExpandPlan,
        knownTotalLines: Int?,
        oldMap: DisplayMap,
        oldScrollY: Double
    ) {
        var perFile = contextExpansionsByScope[scopeKey] ?? [:]
        let existing = perFile[plan.target.fileIndex] ?? FileContextExpansionState()
        let merged = mergeExpansionGap(
            into: existing,
            from: plan.nextState,
            gapIndex: plan.target.gapIndex,
            origHunkCount: file.hunks.count,
            file: file,
            knownTotalLines: knownTotalLines,
            autoBridgeTrailing: plan.isTrailingProbe
        )
        perFile[plan.target.fileIndex] = merged
        contextExpansionsByScope[scopeKey] = perFile

        rebuildDisplayMap()
        let restoredY: Double
        if let newMap = displayMap {
            restoredY = DisplayMap.scrollYAfterContextExpansion(
                oldMap: oldMap,
                newMap: newMap,
                oldScrollY: oldScrollY,
                viewportHeight: layoutMetrics.codeRect.height,
                target: plan.target,
                direction: plan.direction,
                anchorNewLineNo: plan.anchorNewLineNo
            )
        } else {
            restoredY = oldScrollY
        }
        state.scrollY = restoredY
        refreshAllUI(targetScrollY: restoredY)
    }

    private func expandHunkContext(target: ContextGapTarget, oldMap: DisplayMap, oldScrollY: Double) {
        guard let reviewID = liveReviewID,
              liveDetail != nil,
              let ctx = currentDiffContext(),
              target.fileIndex >= 0 && target.fileIndex < ctx.rawCommit.files.count,
              !ctx.fileSHA.isEmpty else {
            refreshAllUI()
            return
        }
        let loadingKey = ContextGapLoadingKey(scopeKey: ctx.scopeKey, target: target)
        guard !loadingContextGaps.contains(loadingKey) else {
            return
        }

        let origFile = ctx.rawCommit.files[target.fileIndex]
        let cacheKey = FileCacheKey(sha: ctx.fileSHA, path: origFile.path)
        var curExp = contextExpansionsByScope[ctx.scopeKey]?[target.fileIndex] ?? FileContextExpansionState()
        if let cachedTotal = fileLinesCache[cacheKey]?.totalLines {
            curExp.knownTotalLines = cachedTotal
        }

        guard let plan = DiffContextExpander.planExpansion(
            file: origFile,
            fileIndex: target.fileIndex,
            state: curExp,
            gapIndex: target.gapIndex
        ) else {
            refreshAllUI()
            return
        }

        let cached = fileLinesCache[cacheKey] ?? CachedFileLines()
        let missingRequired = cached.missingRanges(for: plan.requiredLineRanges)
        let needsNetwork = !missingRequired.isEmpty || (plan.isTrailingProbe && cached.totalLines == nil)

        if !needsNetwork {
            applyExpandedContext(
                scopeKey: ctx.scopeKey,
                file: origFile,
                plan: plan,
                knownTotalLines: cached.totalLines,
                oldMap: oldMap,
                oldScrollY: oldScrollY
            )
            return
        }

        let missingFetch = cached.missingRanges(for: plan.fetchLineRanges)
        let rangesToFetch = missingFetch.isEmpty ? plan.fetchLineRanges : missingFetch
        loadingContextGaps.insert(loadingKey)
        rebuildDisplayMap()
        refreshAllUI()

        let scopeKey = ctx.scopeKey
        let fileSHA = ctx.fileSHA
        let filePath = origFile.path
        let apiClient = self.api

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.loadingContextGaps.remove(loadingKey)
            }
            do {
                let fetchedContents: [FileContent] = try await withThrowingTaskGroup(of: FileContent.self) { group in
                    for range in rangesToFetch {
                        group.addTask {
                            try await apiClient.readFile(
                                reviewId: reviewID,
                                sha: fileSHA,
                                path: filePath,
                                startLine: range.lowerBound,
                                endLine: range.upperBound
                            )
                        }
                    }
                    var out: [FileContent] = []
                    for try await fc in group {
                        out.append(fc)
                    }
                    return out
                }

                var updatedCache = self.fileLinesCache[cacheKey] ?? CachedFileLines()
                for fc in fetchedContents {
                    updatedCache.ingest(fc)
                }
                self.fileLinesCache[cacheKey] = updatedCache
                self.loadingContextGaps.remove(loadingKey)

                if self.currentDiffContext()?.scopeKey == scopeKey {
                    let liveOldMap = self.displayMap ?? oldMap
                    let liveOldScrollY = Double(self.codeCanvas.contentOffset.y)
                    self.applyExpandedContext(
                        scopeKey: scopeKey,
                        file: origFile,
                        plan: plan,
                        knownTotalLines: updatedCache.totalLines,
                        oldMap: liveOldMap,
                        oldScrollY: liveOldScrollY
                    )
                } else {
                    var perFile = self.contextExpansionsByScope[scopeKey] ?? [:]
                    let existing = perFile[plan.target.fileIndex] ?? FileContextExpansionState()
                    perFile[plan.target.fileIndex] = self.mergeExpansionGap(
                        into: existing,
                        from: plan.nextState,
                        gapIndex: plan.target.gapIndex,
                        origHunkCount: origFile.hunks.count,
                        file: origFile,
                        knownTotalLines: updatedCache.totalLines,
                        autoBridgeTrailing: plan.isTrailingProbe
                    )
                    self.contextExpansionsByScope[scopeKey] = perFile
                }
            } catch {
                self.loadingContextGaps.remove(loadingKey)
                let stillHere = (self.currentDiffContext()?.scopeKey == scopeKey)
                if stillHere {
                    self.rebuildDisplayMap()
                    self.refreshAllUI()
                }
                guard !(error is CancellationError),
                      stillHere,
                      self.presentedViewController == nil,
                      self.view.window != nil else {
                    return
                }
                let alert = UIAlertController(
                    title: "Cannot Expand Context",
                    message: error.localizedDescription,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    // MARK: - Slide-Over Navigator Drawer (Commits & Files)

    private func activeVisibleFileIndex() -> Int? {
        guard diveStack.isEmpty, let map = displayMap else { return nil }
        let probeY = Double(codeCanvas.contentOffset.y) + 24.0
        guard let rowIdx = map.rowIndex(atY: probeY) else { return nil }
        return map.fileIndex(forRowIndex: rowIdx)
    }

    private func buildNavigatorRootView(tab: NavigatorTab) -> ReviewNavigatorView {
        let repoName = liveDetail?.repoName ?? fixture?.repoName ?? "revue"
        let branchName = liveDetail?.branch ?? "HEAD"
        let isLight = (tunables.theme.lowercased() == "light")

        // Build commit items
        var commitItems: [NavigatorCommitItem] = []
        var compareHeader: NavigatorCompareHeader? = nil

        if let cmp = activeComparison {
            let r = cmp.response
            let badges = ComparePresentation.summaryBadges(for: r.summary)
            compareHeader = NavigatorCompareHeader(
                targetLabel: formatCompareTargetLabel(r, includeSha: false),
                relationLabel: ComparePresentation.relationLabel(
                    relation: r.relation,
                    baseMovedCommits: r.baseMovedCommits,
                    netDiffMethod: r.netDiffMethod,
                    directOnly: cmp.directOnly
                ),
                isConflictFallback: cmp.isConflictFallback,
                activeMode: cmp.mode,
                hasEntries: cmp.hasEntries,
                hasRangeDiff: cmp.hasRangeDiff,
                changedCount: r.summary.changedCommitCount,
                totalCommitCount: r.entries.count,
                unchangedCount: r.summary.unchanged,
                canFilterUnchanged: cmp.canFilterUnchanged,
                showingUnchanged: cmp.showUnchanged,
                summaryBadges: badges,
                netAdded: r.summary.netAdded,
                netDeleted: r.summary.netDeleted,
                netFiles: r.summary.netFiles
            )

            for (idx, entry) in cmp.visibleEntries.enumerated() {
                let dec: CommitDecision
                if let realIdx = branchCommitIndex(forSHA: entry.commit.sha) {
                    dec = state.decisions[realIdx] ?? .undecided
                } else {
                    dec = .undecided
                }
                let showingFull = cmp.isShowingFullCommit(
                    for: entry,
                    hasBranchCommit: hasBranchCommit(sha: entry.commit.sha)
                )
                let shownCommit = (showingFull ? branchCommit(forSHA: entry.commit.sha) : nil) ?? entry.commit
                let added = shownCommit.files.reduce(0) { $0 + $1.added }
                let deleted = shownCommit.files.reduce(0) { $0 + $1.deleted }
                let cmtCount = reviewComments.filter { $0.isActionable && $0.commitSha == entry.commit.sha }.count
                let selected = (cmp.mode == .perCommit) && (cmp.entryIndex == idx)

                let displayIndexLabel: String
                if let newIdx = entry.newIndex, newIdx > 0 {
                    if let oldIdx = entry.oldIndex, oldIdx > 0, oldIdx != newIdx {
                        displayIndexLabel = "\(oldIdx)→\(newIdx)"
                    } else {
                        displayIndexLabel = "#\(newIdx)"
                    }
                } else if let oldIdx = entry.oldIndex, oldIdx > 0 {
                    displayIndexLabel = "-\(oldIdx)"
                } else {
                    displayIndexLabel = "–"
                }

                let modeBadge: String?
                if entry.interdiffMode == "conflict_fallback" {
                    modeBadge = "FULL"
                } else if showingFull {
                    modeBadge = "FULL"
                } else {
                    modeBadge = nil
                }

                let emptyReason: String?
                if shownCommit.files.isEmpty {
                    if entry.status == "unchanged" {
                        emptyReason = "No delta"
                    } else if entry.status == "message_only" {
                        emptyReason = "Msg diff"
                    } else {
                        emptyReason = nil
                    }
                } else {
                    emptyReason = nil
                }

                commitItems.append(NavigatorCommitItem(
                    id: "cmp:\(idx):\(CompareSessionState.entryIdentity(entry))",
                    index: idx,
                    displayIndexLabel: displayIndexLabel,
                    shortSha: entry.commit.shortSha,
                    oldShortSha: entry.oldShortSha,
                    subject: entry.commit.subject,
                    fileCount: shownCommit.files.count,
                    added: added,
                    deleted: deleted,
                    decision: dec,
                    statusTag: entry.status,
                    statusDisplayLabel: ComparePresentation.statusLabel(entry.status),
                    modeBadge: modeBadge,
                    emptyReason: emptyReason,
                    commentCount: cmtCount,
                    isSelected: selected
                ))
            }
        } else if let fixture {
            for (idx, c) in fixture.commits.enumerated() {
                let added = c.files.reduce(0) { $0 + $1.added }
                let deleted = c.files.reduce(0) { $0 + $1.deleted }
                let commitKey = currentBranchCommitMeta(forSha: c.sha)?.commitKey
                let cmtCount = reviewComments.filter { item in
                    guard item.isActionable else { return false }
                    if item.commitSha == c.sha { return true }
                    if let commitKey, !commitKey.isEmpty, item.commitKey == commitKey { return true }
                    return false
                }.count
                commitItems.append(NavigatorCommitItem(
                    id: "cmt:\(idx):\(c.sha)",
                    index: idx,
                    displayIndexLabel: "\(idx + 1)",
                    shortSha: c.shortSha,
                    oldShortSha: nil,
                    subject: c.subject,
                    fileCount: c.files.count,
                    added: added,
                    deleted: deleted,
                    decision: state.decisions[idx] ?? .undecided,
                    statusTag: nil,
                    statusDisplayLabel: nil,
                    modeBadge: nil,
                    emptyReason: nil,
                    commentCount: cmtCount,
                    isSelected: (idx == state.commitIndex)
                ))
            }
        }

        // Build file items for active display commit OR Range-Diff sections
        var fileItems: [NavigatorFileItem] = []
        let activeFileIdx = activeVisibleFileIndex()
        let commitComments = commentsForCurrentCommit().filter(\.isActionable)
        var emptyFilesMessage: String? = nil
        var canOfferFullCommit = false

        if let cmp = activeComparison, cmp.mode == .rangeDiff, let map = displayMap {
            let scopeKey = map.commitSHA
            let collapsedSet = state.collapsedFiles(forScope: scopeKey)
            let collapsibleSet = map.collapsibleFileIndices
            for meta in map.rangeDiffFileMeta {
                let isCollapsible = diveStack.isEmpty && collapsibleSet.contains(meta.fileIndex)
                fileItems.append(NavigatorFileItem(
                    id: "rfile:\(meta.fileIndex):\(meta.displayPath)",
                    fileIndex: meta.fileIndex,
                    path: meta.displayPath,
                    subtitle: meta.pairTitle.isEmpty ? nil : meta.pairTitle,
                    oldPath: nil,
                    change: meta.change,
                    added: meta.addedLines,
                    deleted: meta.deletedLines,
                    isCollapsed: collapsedSet.contains(meta.fileIndex),
                    isCollapsible: isCollapsible,
                    commentCount: 0,
                    isActive: (activeFileIdx == meta.fileIndex)
                ))
            }
            if fileItems.isEmpty {
                emptyFilesMessage = "No file sections in this range-diff."
            }
        } else if let displayCommit = activeDisplayCommit() {
            let scopeKey = currentDiffContext()?.scopeKey ?? displayCommit.sha
            let collapsedSet = state.collapsedFiles(forScope: scopeKey)
            let collapsibleSet = displayMap?.collapsibleFileIndices ?? []
            for (fi, file) in displayCommit.files.enumerated() {
                let cCount = commitComments.filter { !$0.isCommitMessage && $0.filePath == file.path }.count
                let isCollapsible = diveStack.isEmpty && collapsibleSet.contains(fi)
                fileItems.append(NavigatorFileItem(
                    id: "file:\(fi):\(file.path)",
                    fileIndex: fi,
                    path: file.path,
                    subtitle: nil,
                    oldPath: file.oldPath,
                    change: file.change,
                    added: file.added,
                    deleted: file.deleted,
                    isCollapsed: collapsedSet.contains(fi),
                    isCollapsible: isCollapsible,
                    commentCount: cCount,
                    isActive: (activeFileIdx == fi)
                ))
            }
            if fileItems.isEmpty, let cmp = activeComparison, cmp.mode == .perCommit, let entry = cmp.currentEntry {
                let hasBranch = hasBranchCommit(sha: entry.commit.sha)
                if cmp.canToggleFullCommit(for: entry, hasBranchCommit: hasBranch),
                   !cmp.isShowingFullCommit(for: entry, hasBranchCommit: hasBranch) {
                    canOfferFullCommit = true
                    emptyFilesMessage = entry.status == "message_only"
                        ? "Only the commit message changed vs target."
                        : "No interdiff changes vs target."
                }
            }
        }

        let navPushTitle: String
        let navPushGreen: Bool
        if let push = liveDetail?.push, push.isPushedUpToDate {
            if let prNum = push.prNumber, prNum > 0 {
                navPushTitle = "Pushed • Open PR #\(prNum)"
            } else {
                navPushTitle = "Pushed — Open Push / PR"
            }
            navPushGreen = true
        } else if let push = liveDetail?.push, push.lastPushedSha?.isEmpty == false {
            navPushTitle = "Re-push Updated Branch..."
            navPushGreen = false
        } else if state.allCommitsApproved {
            navPushTitle = "All Commits Approved — Push to GitHub"
            navPushGreen = true
        } else {
            navPushTitle = "Push to GitHub..."
            navPushGreen = false
        }

        let navRefreshHandler: (@MainActor () -> Void)?
        if liveReviewID != nil {
            navRefreshHandler = { [weak self] in
                self?.triggerManualReviewRefresh()
            }
        } else {
            navRefreshHandler = nil
        }

        return ReviewNavigatorView(
            repoName: repoName,
            branchName: branchName,
            initialTab: tab,
            commits: commitItems,
            files: fileItems,
            compareHeader: compareHeader,
            emptyFilesMessage: emptyFilesMessage,
            canSwitchToFullCommitFromEmptyFiles: canOfferFullCommit,
            hasExpandedContext: diveStack.isEmpty && currentScopeHasExpandedContext(),
            showDecisionBadges: preferences.showDecisionControls,
            canPush: liveReviewID != nil || (state.allCommitsApproved && preferences.showDecisionControls),
            pushButtonTitle: navPushTitle,
            pushButtonAccentGreen: navPushGreen,
            isLightTheme: isLight,
            isRefreshing: isManualReviewRefreshInFlight,
            onSelectCommit: { [weak self] idx in
                guard let self else { return }
                if self.activeComparison != nil {
                    self.selectCompareEntry(at: idx)
                } else {
                    self.dispatch(.selectCommit(index: idx))
                }
            },
            onSelectFile: { [weak self] fileIndex in
                self?.jumpToFile(fileIndex: fileIndex)
            },
            onToggleFileCollapse: { [weak self] fileIndex in
                self?.dispatch(.tapFileHeader(fileIndex: fileIndex, pressDurationMs: 0))
            },
            onCollapseAllFiles: { [weak self] collapsed in
                self?.dispatch(.setAllFilesCollapsed(collapsed: collapsed))
            },
            onResetExpandedContext: { [weak self] in
                self?.resetExpandedContextForCurrentScope()
            },
            onSelectCompareNet: { [weak self] in
                self?.switchCompareMode(.netDiff)
            },
            onSelectCompareCommits: { [weak self] in
                self?.switchCompareMode(.perCommit)
            },
            onSelectCompareRange: { [weak self] in
                self?.switchCompareMode(.rangeDiff)
            },
            onSetShowUnchanged: { [weak self] show in
                self?.setCompareShowUnchanged(show)
            },
            onSwitchToFullCommit: { [weak self] in
                self?.setCompareFullCommitView(true)
            },
            onChangeCompareTarget: { [weak self] in
                self?.tapOpenComparePicker()
            },
            onExitCompare: { [weak self] in
                self?.exitCompareMode()
            },
            onOpenPush: { [weak self] in
                self?.presentPushSheet()
            },
            onRefresh: navRefreshHandler,
            onChangeTab: { [weak self] tab in
                self?.navigatorActiveTab = tab
            },
            onClose: { [weak self] in
                self?.dismissNavigator(animated: true)
            }
        )
    }

    private func refreshNavigatorDrawerContent() {
        let rootView = buildNavigatorRootView(tab: navigatorActiveTab)
        if let existing = navigatorHostVC {
            existing.rootView = rootView
            existing.overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
        } else {
            let host = UIHostingController(rootView: rootView)
            host.overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
            host.view.backgroundColor = .clear
            addChild(host)
            navigatorContainer.addSubview(host.view)
            host.didMove(toParent: self)
            navigatorHostVC = host
        }
        navigatorHostVC?.view.frame = navigatorContainer.bounds
    }

    private func presentNavigator(tab: NavigatorTab) {
        navigatorActiveTab = tab
        isDraggingNavigatorClose = false
        navigatorCloseDragOffset = 0
        lastNavigatorPanTouchView = nil
        if state.pane != .closed {
            state.pane = .closed
            peekPane.isHidden = true
            triggerLivePeekIfNeeded()
        }
        refreshNavigatorDrawerContent()

        view.bringSubviewToFront(navigatorBackdrop)
        view.bringSubviewToFront(navigatorContainer)
        navigatorBackdrop.isHidden = false
        navigatorContainer.isHidden = false

        let topY = CGFloat(layoutMetrics.statusHeight)
        let h = max(120, view.bounds.height - topY)
        let drawerW = min(340, max(280, view.bounds.width * 0.44))
        navigatorBackdrop.frame = CGRect(x: 0, y: topY, width: view.bounds.width, height: h)
        if !isNavigatorOpen {
            navigatorContainer.frame = CGRect(x: -drawerW, y: topY, width: drawerW, height: h)
            navigatorHostVC?.view.frame = navigatorContainer.bounds
        }
        isNavigatorOpen = true

        UIView.animate(
            withDuration: 0.24,
            delay: 0,
            usingSpringWithDamping: 0.92,
            initialSpringVelocity: 0.3,
            options: [.curveEaseOut, .beginFromCurrentState]
        ) {
            self.navigatorBackdrop.alpha = 1
            self.navigatorContainer.frame = CGRect(x: 0, y: topY, width: drawerW, height: h)
            self.navigatorHostVC?.view.frame = self.navigatorContainer.bounds
        }
    }

    private func dismissNavigator(animated: Bool) {
        guard isNavigatorOpen || !navigatorContainer.isHidden else { return }
        isNavigatorOpen = false
        isDraggingNavigatorClose = false
        navigatorCloseDragOffset = 0
        lastNavigatorPanTouchView = nil
        let topY = CGFloat(layoutMetrics.statusHeight)
        let h = max(120, view.bounds.height - topY)
        let drawerW = navigatorContainer.bounds.width > 0 ? navigatorContainer.bounds.width : 310

        let finish: @MainActor () -> Void = {
            self.navigatorBackdrop.isHidden = true
            self.navigatorContainer.isHidden = true
        }
        if animated {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseIn, .beginFromCurrentState], animations: {
                self.navigatorBackdrop.alpha = 0
                self.navigatorContainer.frame = CGRect(x: -drawerW, y: topY, width: drawerW, height: h)
            }, completion: { _ in
                if !self.isNavigatorOpen {
                    finish()
                }
            })
        } else {
            navigatorBackdrop.alpha = 0
            navigatorContainer.frame = CGRect(x: -drawerW, y: topY, width: drawerW, height: h)
            finish()
        }
    }

    private func jumpToFile(fileIndex: Int) {
        state.screen = .code
        state.pane = .closed
        triggerLivePeekIfNeeded()
        if !diveStack.isEmpty {
            diveStack.removeAll()
            syncLayoutMetricsIfNeeded()
            rebuildDisplayMap()
        }
        if let scopeKey = displayMap?.commitSHA ?? currentDiffContext()?.scopeKey,
           state.isFileCollapsed(fileIndex, inScope: scopeKey) {
            state.toggleFileCollapsed(fileIndex, inScope: scopeKey)
            rebuildDisplayMap()
        }
        guard let map = displayMap, let topY = map.fileHeaderTopY(forFileIndex: fileIndex) else {
            refreshAllUI()
            return
        }
        let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
        let clampedY = max(0, min(maxScroll, topY))
        state.scrollY = clampedY
        refreshAllUI(targetScrollY: clampedY)
    }

    private func jumpToRangeDiffPair(pairIndex: Int) {
        state.screen = .code
        state.pane = .closed
        triggerLivePeekIfNeeded()
        if !diveStack.isEmpty {
            diveStack.removeAll()
            syncLayoutMetricsIfNeeded()
            rebuildDisplayMap()
        }
        guard let map = displayMap, let topY = map.rangeDiffPairTopY(forPairIndex: pairIndex) else {
            refreshAllUI()
            return
        }
        let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
        let clampedY = max(0, min(maxScroll, topY))
        state.scrollY = clampedY
        refreshAllUI(targetScrollY: clampedY)
    }

    @objc private func openStage1Lab() {
        let diag = Stage1DiagnosticsView(
            fixture: fixture,
            tunables: tunables,
            activeFontSizePt: state.fontSizePt,
            savedDefaultFontSizePt: preferences.defaultFontSizePt,
            sceneBounds: view.bounds,
            safeAreaInsets: view.safeAreaInsets,
            displayScale: traitCollection.displayScale,
            edgeAuditEnabled: edgeAuditEnabled,
            edgeTouchLog: edgeTouchLog,
            onApplyTunables: { [weak self] updated in
                guard let self else { return }
                let oldMap = self.displayMap
                let oldPane = self.state.pane
                let oldScrollY = Double(self.codeCanvas.contentOffset.y)
                self.serverTunables = updated
                let effective = self.preferences.applying(to: updated)
                self.tunables = effective
                self.state.fontSizePt = effective.fontSizePt
                self.applyThemeToChrome()
                self.requestFrameRelayout()
                self.rebuildDisplayMap()
                let restoredY = oldMap.flatMap {
                    self.reanchorAfterDisplayMapRebuild(oldMap: $0, oldPane: oldPane, oldScrollY: oldScrollY)
                }
                self.refreshAllUI(targetScrollY: restoredY)
            },
            onToggleEdgeAudit: { [weak self] enabled in
                guard let self else { return }
                self.edgeAuditEnabled = enabled
                self.edgeAuditBanner.isHidden = !enabled
                self.edgeAuditBanner.text = "A17 Edge Audit ON — swipe/tap every edge; touches logged: \(self.edgeTouchLog.count)"
            }
        )
        let host = UIHostingController(rootView: diag)
        host.modalPresentationStyle = .formSheet
        present(host, animated: true)
    }

    // MARK: - Line Comments & Live Agent Commit Editing

    private func syncOpenQuestionSheetBridge() {
        activeQuestionSheetBridge?.publish(questions: reviewQuestions, editJobs: recentEditJobs)
    }

    private func refreshAgentState(
        reviewID: String,
        isInitialLoad: Bool = false,
        surfaceRecentCompletions: Bool = false
    ) async {
        let nowEpoch = Date().timeIntervalSince1970
        let client = api

        async let fetchedBackends = try? client.listAgentBackends()
        async let fetchedComments = try? client.listComments(reviewId: reviewID)
        async let fetchedJobs = try? client.listEditJobs(reviewId: reviewID)
        async let fetchedQuestions = try? client.listQuestions(reviewId: reviewID)

        let (resp, comments, jobs, initialQuestions) = await (
            fetchedBackends,
            fetchedComments,
            fetchedJobs,
            fetchedQuestions
        )
        guard !Task.isCancelled else { return }

        var questions = initialQuestions
        if questions == nil && !isInitialLoad && (surfaceRecentCompletions || openQuestionSheetID != nil) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            questions = try? await client.listQuestions(reviewId: reviewID)
            guard !Task.isCancelled else { return }
        }

        if let resp {
            availableBackends = resp.backends
            if !resp.defaultBackend.isEmpty {
                defaultAgentBackend = resp.defaultBackend
            }
        }
        if let comments {
            reviewComments = comments
        }
        if let jobs {
            recentEditJobs = jobs
            for j in jobs where j.isRunning {
                trackedInFlightEditIDs.insert(j.id)
            }
            if jobs.contains(where: \.isRunning) {
                bannerJob = AgentQueueHelper.preferredBannerJob(from: jobs, currentBanner: bannerJob, dismissedID: nil)
                bannerDismissedJobID = nil
                startPollingEditQueue()
            } else if let latest = jobs.first, latest.id != bannerDismissedJobID {
                let isSameBanner = (bannerJob?.id == latest.id)
                let finishedRecently = surfaceRecentCompletions && ReviewSessionContinuity.shouldSurfaceRecentCompletion(
                    status: latest.status,
                    completedAtISO: latest.completedAt,
                    updatedAtISO: latest.updatedAt,
                    nowEpochSec: nowEpoch
                )
                if (latest.status == "succeeded" || latest.status == "failed") && (isSameBanner || finishedRecently) {
                    bannerJob = latest
                }
            }
        } else if recentEditJobs.contains(where: \.isRunning), editPollTask == nil {
            startPollingEditQueue()
        }
        if let questions {
            reviewQuestions = questions
            if let runningQ = questions.first(where: \.isRunning) {
                bannerQuestion = runningQ
                bannerDismissedQuestionID = nil
                startPollingQuestion(questionId: runningQ.id)
            } else if let latestQ = questions.first, latestQ.id != bannerDismissedQuestionID {
                let isSameBanner = (bannerQuestion?.id == latestQ.id)
                let finishedRecently = surfaceRecentCompletions && ReviewSessionContinuity.shouldSurfaceRecentCompletion(
                    status: latestQ.status,
                    completedAtISO: latestQ.completedAt,
                    updatedAtISO: latestQ.updatedAt,
                    nowEpochSec: nowEpoch
                )
                if isSameBanner || finishedRecently {
                    bannerQuestion = latestQ
                }
            }
        } else if let runningQ = reviewQuestions.first(where: \.isRunning), questionPollTask == nil {
            startPollingQuestion(questionId: runningQ.id)
        }
        syncOpenQuestionSheetBridge()

        if isInitialLoad, let savedSha = pendingRestoreCommitSha {
            pendingRestoreCommitSha = nil
            if let detail = liveDetail,
               let resolvedIdx = ReviewSessionContinuity.resolveRestoredCommitIndex(
                   commitSHAs: detail.commits.map(\.sha),
                   savedCommitSha: savedSha,
                   recentEditJobs: recentEditJobs
               ),
               resolvedIdx != state.commitIndex {
                state.commitIndex = resolvedIdx
                rebuildDisplayMap()
            }
        }

        refreshAllUI()

        if isInitialLoad, let restoreQID = pendingRestoreQuestionId {
            pendingRestoreQuestionId = nil
            if presentedViewController == nil,
               let restoredQ = reviewQuestions.first(where: { $0.id == restoreQID }) {
                bannerQuestion = restoredQ
                bannerDismissedQuestionID = nil
                let qAnchor = anchorForQuestion(restoredQ)
                presentQuestionSheet(
                    anchor: qAnchor,
                    initialQuestion: restoredQ,
                    existingQuestions: questionsForCurrentCommit()
                )
            }
        }
    }

    private func canEditCurrentView() -> Bool {
        guard liveReviewID != nil else { return false }
        if !diveStack.isEmpty {
            return !activeCommitSHA().isEmpty
        }
        if let cmp = activeComparison {
            switch cmp.mode {
            case .perCommit:
                return cmp.currentEntry?.decidable == true && !activeCommitSHA().isEmpty
            case .netDiff, .rangeDiff:
                return false
            }
        }
        return !activeCommitSHA().isEmpty
    }

    private func currentBranchCommitMeta(forSha sha: String) -> CommitWithState? {
        guard !sha.isEmpty, let detail = liveDetail else { return nil }
        return detail.commits.first(where: { $0.sha == sha })
    }

    private func commentsForCurrentCommit() -> [LineComment] {
        let sha = activeCommitSHA()
        guard !sha.isEmpty else { return [] }
        let commitKey = currentBranchCommitMeta(forSha: sha)?.commitKey
        return reviewComments.filter { c in
            if c.commitSha == sha { return true }
            if let commitKey, !commitKey.isEmpty, c.commitKey == commitKey { return true }
            return false
        }
    }

    private func queuedCommentCountForCurrentCommit() -> Int {
        commentsForCurrentCommit().filter(\.isActionable).count
    }

    private func commentsMatching(anchor: LineCommentAnchor) -> [LineComment] {
        commentsForCurrentCommit().filter { c in
            c.isActive && c.matches(anchor: anchor)
        }
    }

    private func editableBranchCommitForCurrentView() -> Commit? {
        let sha = activeCommitSHA()
        if let liveMeta = currentBranchCommitMeta(forSha: sha) {
            return liveMeta.asCommit
        }
        if activeComparison == nil, let commit = activeDisplayCommit() {
            return commit
        }
        return nil
    }

    private func resolveAnchorForSelectedLine(rowIndex: Int, tokenText: String?) -> LineCommentAnchor? {
        guard let map = displayMap else { return nil }
        if let dive = diveStack.last {
            let subject = currentBranchCommitMeta(forSha: dive.sha)?.subject ?? ""
            return LineCommentAnchor.fromWholeFileRow(
                rowIndex: rowIndex,
                tokenText: tokenText,
                in: map,
                file: dive.fileContent,
                commitSubject: subject
            )
        }
        if rowIndex >= 0 && rowIndex < map.rows.count,
           let msgLine = map.rows[rowIndex].commitMessageLine {
            if activeComparison != nil && !isShowingFullCompareCommit() {
                // In Compare interdiff mode, `entry.commit.body` contains interdiff headers/notes rather than raw commit lines.
                // Anchor to the real branch commit metadata from liveDetail instead.
                guard let realCommit = editableBranchCommitForCurrentView() else { return nil }
                let rowText = map.rows[rowIndex].text.trimmingCharacters(in: .whitespacesAndNewlines)
                let realLines = realCommit.commitMessageLines
                var resolvedLine = 1
                if !rowText.isEmpty,
                   let matchIdx = realLines.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == rowText }) {
                    resolvedLine = matchIdx + 1
                }
                return LineCommentAnchor.fromCommitMessage(commit: realCommit, line: resolvedLine, in: map)
            }
            guard let commit = activeDisplayCommit() else { return nil }
            return LineCommentAnchor.fromCommitMessage(commit: commit, line: msgLine, in: map)
        }
        guard let commit = activeDisplayCommit() else { return nil }
        return LineCommentAnchor.fromDiffRow(
            rowIndex: rowIndex,
            tokenText: tokenText,
            in: map,
            commit: commit
        )
    }

    private func activeAskCommitSHA() -> String {
        let sha = activeCommitSHA()
        if !sha.isEmpty { return sha }
        if let cmp = activeComparison {
            switch cmp.mode {
            case .perCommit:
                if let entry = cmp.currentEntry, !entry.commit.sha.isEmpty {
                    return entry.commit.sha
                }
            case .netDiff, .rangeDiff:
                if !cmp.response.headSha.isEmpty {
                    return cmp.response.headSha
                }
            }
        }
        return liveDetail?.headSha ?? fixture?.headSha ?? ""
    }

    private func questionsForCurrentCommit() -> [AgentQuestion] {
        let sha = activeAskCommitSHA()
        guard !sha.isEmpty else { return reviewQuestions }
        let commitKey = currentBranchCommitMeta(forSha: sha)?.commitKey
        return reviewQuestions.filter { q in
            if q.targetSha == sha { return true }
            if let commitKey, !commitKey.isEmpty, let qKey = q.commitKey, !qKey.isEmpty, qKey == commitKey {
                return true
            }
            return false
        }
    }

    private func questionsMatching(anchor: LineCommentAnchor) -> [AgentQuestion] {
        questionsForCurrentCommit().filter { q in
            q.matches(anchor: anchor)
        }
    }

    private func commitAnchorForCurrentView() -> LineCommentAnchor? {
        if let dive = diveStack.last {
            if let meta = currentBranchCommitMeta(forSha: dive.sha) {
                return LineCommentAnchor.forCommit(meta.asCommit, in: displayMap)
            }
        }
        if let real = editableBranchCommitForCurrentView() {
            return LineCommentAnchor.forCommit(real, in: displayMap)
        }
        if let displayCommit = activeDisplayCommit(), !displayCommit.sha.isEmpty {
            return LineCommentAnchor.forCommit(displayCommit, in: displayMap)
        }
        let sha = activeAskCommitSHA()
        guard !sha.isEmpty else { return nil }
        if let meta = currentBranchCommitMeta(forSha: sha) {
            return LineCommentAnchor.forCommit(meta.asCommit, in: displayMap)
        }
        let fallback = Commit(
            sha: sha,
            shortSha: String(sha.prefix(10)),
            subject: liveDetail?.branch ?? "",
            body: "",
            author: "",
            authoredAt: "",
            files: []
        )
        return LineCommentAnchor.forCommit(fallback, in: displayMap)
    }

    private func activeSelectionAnchor() -> LineCommentAnchor? {
        switch state.pane {
        case let .line(rowIndex, _):
            return resolveAnchorForSelectedLine(rowIndex: rowIndex, tokenText: nil)
        case let .token(pick):
            return resolveAnchorForSelectedLine(rowIndex: pick.primary.rowIndex, tokenText: pick.primary.text)
        case .closed:
            return nil
        }
    }

    private func anchorForQuestion(_ q: AgentQuestion) -> LineCommentAnchor? {
        let resolvedMeta: CommitWithState? = liveDetail?.commits.first(where: { c in
            c.sha == q.targetSha || (q.commitKey?.isEmpty == false && c.commitKey == q.commitKey)
        })
        if q.isCommitLevel {
            if let resolvedMeta {
                return LineCommentAnchor.forCommit(resolvedMeta.asCommit, in: displayMap)
            }
            return commitAnchorForCurrentView()
        }
        let effectiveSha = resolvedMeta?.sha ?? q.targetSha
        let effectiveShort = resolvedMeta?.shortSha ?? q.targetShortSha
        let effectiveSubject = resolvedMeta?.subject ?? q.targetSubject
        let ids = commitAnchorForCurrentView()?.contextualIdentifiers ?? []
        let lineSnippet: [ContextSnippetLine] = {
            guard let text = q.lineText, !text.isEmpty else { return [] }
            return [ContextSnippetLine(
                id: "q:\(q.id)",
                lineNo: q.line,
                kind: q.side == "old" ? "del" : (q.side == "new" ? "add" : "context"),
                text: text,
                isTarget: true
            )]
        }()
        return LineCommentAnchor(
            commitSha: effectiveSha,
            commitShortSha: effectiveShort,
            commitSubject: effectiveSubject,
            filePath: q.filePath,
            line: q.line,
            oldLine: q.oldLine,
            newLine: q.newLine,
            side: q.side,
            lineText: q.lineText ?? "",
            tokenText: q.tokenText,
            contextLines: lineSnippet,
            contextualIdentifiers: ids
        )
    }

    @objc private func tapAskSelectedLine() {
        guard liveReviewID != nil else {
            let alert = UIAlertController(
                title: "Live Repo Required",
                message: "Open a live branch from Inbox connected to revued to ask read-only AI questions.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        guard let anchor = activeSelectionAnchor() else {
            tapAskCommit()
            return
        }
        let matching = questionsMatching(anchor: anchor)
        let openInitial = matching.first(where: \.isRunning) ?? matching.first
        presentQuestionSheet(anchor: anchor, initialQuestion: openInitial, existingQuestions: matching)
    }

    @objc private func tapAskCommit() {
        guard liveReviewID != nil else {
            let alert = UIAlertController(
                title: "Live Repo Required",
                message: "Open a live branch from Inbox connected to revued to ask read-only AI questions.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        let anchor = commitAnchorForCurrentView()
        let commitQs = questionsForCurrentCommit()
        let openInitial = commitQs.first(where: \.isRunning)
        presentQuestionSheet(anchor: anchor, initialQuestion: openInitial, existingQuestions: commitQs)
    }

    private func editableBranchCommits() -> (shas: Set<String>, keys: Set<String>)? {
        guard liveReviewID != nil else { return nil }
        if let detail = liveDetail {
            guard !detail.branch.isEmpty && detail.branch != "HEAD" else { return nil }
            let shas = Set(detail.commits.map(\.sha))
            let keys = Set(detail.commits.compactMap { $0.commitKey.isEmpty ? nil : $0.commitKey })
            return (shas: shas, keys: keys)
        }
        guard canEditCurrentView() else { return nil }
        let sha = activeCommitSHA()
        return sha.isEmpty ? nil : (shas: Set([sha]), keys: [])
    }

    private func canEditCommitOnBranch(sha: String, commitKey: String?) -> Bool {
        guard let branch = editableBranchCommits() else { return false }
        return QuestionThreadTimeline.isQuestionCommitEditable(
            targetSha: sha,
            commitKey: commitKey,
            branchCommitSHAs: branch.shas,
            branchCommitKeys: branch.keys,
            linkedJobs: recentEditJobs
        )
    }

    private func presentQuestionSheet(
        anchor: LineCommentAnchor?,
        initialQuestion: AgentQuestion?,
        existingQuestions: [AgentQuestion]
    ) {
        guard let reviewID = liveReviewID else { return }
        let initialBackend = preferences.preferredAgentBackend ?? defaultAgentBackend
        let allowSwitchToFix: Bool = {
            guard let anchor, !anchor.commitSha.isEmpty else { return false }
            return canEditCommitOnBranch(sha: anchor.commitSha, commitKey: nil)
        }()
        let switchToFixHandler: (@MainActor (LineCommentAnchor) -> Void)?
        if allowSwitchToFix {
            switchToFixHandler = { [weak self] fixAnchor in
                guard let self else { return }
                if self.presentedViewController != nil {
                    self.dismiss(animated: true) { [weak self] in
                        self?.presentLineEditComposer(for: fixAnchor)
                    }
                } else {
                    self.presentLineEditComposer(for: fixAnchor)
                }
            }
        } else {
            switchToFixHandler = nil
        }

        let liveBridge = QuestionSheetLiveBridge(questions: reviewQuestions, editJobs: recentEditJobs)
        activeQuestionSheetBridge = liveBridge
        openQuestionSheetID = initialQuestion?.id
        persistSessionContinuity()

        let sheet = AgentQuestionSheetView(
            reviewId: reviewID,
            anchor: anchor,
            initialQuestion: initialQuestion,
            existingQuestions: existingQuestions,
            initialEditJobs: recentEditJobs,
            liveBridge: liveBridge,
            api: api,
            availableBackends: availableBackends,
            initialBackend: initialBackend,
            getExpectedHeadSha: { [weak self] in
                self?.liveDetail?.headSha ?? self?.fixture?.headSha ?? ""
            },
            getEditableBranchCommits: { [weak self] in
                self?.editableBranchCommits()
            },
            getRunningEditJob: { [weak self] in
                guard let self else { return nil }
                if let active = self.recentEditJobs.first(where: \.isActivelyRunning) {
                    return active
                }
                if let queued = AgentQueueHelper.orderedQueuedEdits(from: self.recentEditJobs).first {
                    return queued
                }
                if let banner = self.bannerJob, banner.isRunning {
                    return banner
                }
                return nil
            },
            onQuestionUpdated: { [weak self] updated in
                self?.handleQuestionUpdated(updated)
            },
            onQuestionDeleted: { [weak self] deletedID in
                self?.handleQuestionDeleted(questionId: deletedID)
            },
            onEditJobStarted: { [weak self] job in
                self?.acceptStartedEditJob(job)
            },
            onEditJobMutated: { [weak self] job in
                self?.handleJobMutation(job)
            },
            onCommentQueued: { [weak self] created in
                guard let self else { return }
                self.reviewComments.append(created)
                self.refreshAllUI()
            },
            onOpenInterdiff: { [weak self] oldHeadSha in
                guard let self else { return }
                self.compareTask?.cancel()
                self.compareTask = Task { [weak self] in
                    await self?.activateComparison(against: oldHeadSha, directOnly: false, silentFallback: false)
                }
            },
            onSwitchToFix: switchToFixHandler,
            onActiveQuestionChanged: { [weak self] activeID in
                guard let self else { return }
                self.openQuestionSheetID = activeID
                self.persistSessionContinuity()
            },
            onDismissed: { [weak self] in
                guard let self else { return }
                if self.activeQuestionSheetBridge === liveBridge {
                    self.activeQuestionSheetBridge = nil
                    self.openQuestionSheetID = nil
                    self.persistSessionContinuity()
                }
            }
        )

        let host = UIHostingController(rootView: sheet)
        host.overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
        host.modalPresentationStyle = .formSheet
        host.preferredContentSize = CGSize(width: 600, height: 680)
        present(host, animated: true)
    }

    @objc private func tapFixSelectedLine() {
        guard liveReviewID != nil else {
            let alert = UIAlertController(
                title: "Live Repo Required",
                message: "Open a live branch from Inbox connected to revued to dictate comments and edit commits with an agent.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        guard let anchor = activeSelectionAnchor() else {
            let alert = UIAlertController(
                title: "Select a Line",
                message: "Tap a commit message line, gutter line number, or code token to edit that commit.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        presentLineEditComposer(for: anchor)
    }

    private func presentLineEditComposer(for anchor: LineCommentAnchor) {
        guard let reviewID = liveReviewID else { return }
        let expectedHead = QuestionThreadTimeline.effectiveExpectedHeadSha(
            currentHeadSha: liveDetail?.headSha ?? fixture?.headSha ?? "",
            linkedJobs: recentEditJobs
        )
        let initialBackend = preferences.preferredAgentBackend ?? defaultAgentBackend
        let existingLineNotes = commentsMatching(anchor: anchor)
        let inFlightJobs = recentEditJobs.filter(\.isRunning)
        let activeOrQueued = recentEditJobs.first(where: \.isActivelyRunning)
            ?? AgentQueueHelper.orderedQueuedEdits(from: recentEditJobs).first
            ?? (bannerJob?.isRunning == true ? bannerJob : nil)
        let queuedNotice: String? = activeOrQueued.map { job in
            if inFlightJobs.count > 1 {
                return "Edit queue busy (\(job.backend) on \(job.targetShortSha), \(inFlightJobs.count) in flight) — this edit will queue and run automatically in order."
            }
            return "An edit (\(job.backend) on \(job.targetShortSha)) is running — this edit will queue and run automatically right after it."
        }

        let composer = LineEditComposerView(
            anchor: anchor,
            existingLineComments: existingLineNotes,
            availableBackends: availableBackends,
            initialBackend: initialBackend,
            api: api,
            queuedNotice: queuedNotice,
            onFixNow: { [weak self] instruction, backend in
                guard let self else { return }
                let job = try await RevueBackgroundTask.run(name: "RevueStartInlineEdit") {
                    try await self.api.startInlineEdit(
                        reviewId: reviewID,
                        expectedHeadSha: expectedHead,
                        backend: backend,
                        anchor: anchor,
                        instruction: instruction
                    )
                }
                self.acceptStartedEditJob(job)
            },
            onQueueComment: { [weak self] instruction in
                guard let self else { return }
                let created = try await self.api.createComment(
                    reviewId: reviewID,
                    anchor: anchor,
                    body: instruction
                )
                self.reviewComments.append(created)
                self.state.pane = .closed
                self.triggerLivePeekIfNeeded()
                self.refreshAllUI()
            },
            onAskInstead: { [weak self] questionText, backend in
                guard let self else { return }
                let started = try await RevueBackgroundTask.run(name: "RevueStartQuestion") {
                    try await self.api.startQuestion(
                        reviewId: reviewID,
                        backend: backend,
                        anchor: anchor,
                        question: questionText
                    )
                }
                self.acceptStartedQuestion(started)
                let matching = self.questionsMatching(anchor: anchor)
                if self.presentedViewController != nil {
                    self.dismiss(animated: true) { [weak self] in
                        self?.presentQuestionSheet(anchor: anchor, initialQuestion: started, existingQuestions: matching)
                    }
                } else {
                    self.presentQuestionSheet(anchor: anchor, initialQuestion: started, existingQuestions: matching)
                }
            }
        )

        let host = UIHostingController(rootView: composer)
        host.overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
        host.modalPresentationStyle = .formSheet
        host.preferredContentSize = CGSize(width: 580, height: 660)
        present(host, animated: true)
    }

    @objc private func tapEditCommitMessageDirectly() {
        presentDirectCommitMessageEditor()
    }

    private func presentDirectCommitMessageEditor() {
        guard let reviewID = liveReviewID else {
            let alert = UIAlertController(
                title: "Live Repo Required",
                message: "Open a live branch from Inbox connected to revued to edit commit messages.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        guard canEditCurrentView(), let commit = editableBranchCommitForCurrentView() else {
            let alert = UIAlertController(
                title: "Commit Not Editable",
                message: "Switch to a branch commit to edit its commit message.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }

        let expectedHead = liveDetail?.headSha ?? fixture?.headSha ?? ""
        let running = recentEditJobs.first(where: \.isActivelyRunning) ?? (bannerJob?.isActivelyRunning == true ? bannerJob : nil)
        let disabledReason = running.map {
            "An edit (\($0.backend) on \($0.targetShortSha)) is currently running. Wait for it to finish or cancel it before editing the commit message directly."
        }
        let identifiers = LineCommentAnchor.fromCommitMessage(commit: commit, line: 1, in: displayMap).contextualIdentifiers

        let editor = CommitMessageEditorView(
            commitSha: commit.sha,
            commitShortSha: commit.shortSha,
            initialSubject: commit.subject,
            initialBody: commit.body,
            contextualIdentifiers: identifiers,
            api: api,
            isSubmittingDisabledReason: disabledReason,
            onSave: { [weak self] newMessage in
                guard let self else { return }
                let job = try await self.api.editCommitMessage(
                    reviewId: reviewID,
                    commitSha: commit.sha,
                    expectedHeadSha: expectedHead,
                    message: newMessage
                )
                self.upsertJob(job)
                self.bannerJob = job
                self.bannerDismissedJobID = nil
                self.state.pane = .closed
                self.triggerLivePeekIfNeeded()
                await self.handleEditJobFinished(job)
            }
        )

        let host = UIHostingController(rootView: editor)
        host.overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
        host.modalPresentationStyle = .formSheet
        host.preferredContentSize = CGSize(width: 600, height: 640)
        present(host, animated: true)
    }

    @objc private func tapOpenAgentJobs() {
        guard let reviewID = liveReviewID else { return }
        let initialBackend = preferences.preferredAgentBackend ?? defaultAgentBackend
        let editCommitMessageHandler: (@MainActor () -> Void)?
        if canEditCurrentView() {
            editCommitMessageHandler = { [weak self] in
                guard let self else { return }
                if self.presentedViewController != nil {
                    self.dismiss(animated: true) { [weak self] in
                        self?.presentDirectCommitMessageEditor()
                    }
                } else {
                    self.presentDirectCommitMessageEditor()
                }
            }
        } else {
            editCommitMessageHandler = nil
        }

        let sheet = AgentJobsSheetView(
            reviewId: reviewID,
            repoName: liveDetail?.repoName ?? fixture?.repoName ?? "repo",
            branch: liveDetail?.branch ?? "HEAD",
            getCurrentCommitSha: { [weak self] in
                self?.activeCommitSHA() ?? ""
            },
            getCurrentCommitKey: { [weak self] in
                guard let self else { return "" }
                let sha = self.activeCommitSHA()
                return self.currentBranchCommitMeta(forSha: sha)?.commitKey ?? ""
            },
            getExpectedHeadSha: { [weak self] in
                self?.liveDetail?.headSha ?? self?.fixture?.headSha ?? ""
            },
            api: api,
            availableBackends: availableBackends,
            initialBackend: initialBackend,
            onStartedBatchEdit: { [weak self] job in
                self?.acceptStartedEditJob(job)
            },
            onOpenInterdiff: { [weak self] oldHeadSha in
                guard let self else { return }
                self.compareTask?.cancel()
                self.compareTask = Task { [weak self] in
                    await self?.activateComparison(against: oldHeadSha, directOnly: false, silentFallback: false)
                }
            },
            onJobMutated: { [weak self] job in
                guard let self else { return }
                self.handleJobMutation(job)
            },
            onCommentsChanged: { [weak self] updated in
                guard let self else { return }
                self.reviewComments = updated
                self.refreshAllUI()
            },
            onEditCommitMessage: editCommitMessageHandler,
            onQuestionsChanged: { [weak self] updated in
                guard let self else { return }
                self.reviewQuestions = updated
                self.refreshAllUI()
            },
            onOpenQuestion: { [weak self] question in
                guard let self else { return }
                let qAnchor = self.anchorForQuestion(question)
                let commitQs = self.questionsForCurrentCommit()
                if self.presentedViewController != nil {
                    self.dismiss(animated: true) { [weak self] in
                        self?.presentQuestionSheet(anchor: qAnchor, initialQuestion: question, existingQuestions: commitQs)
                    }
                } else {
                    self.presentQuestionSheet(anchor: qAnchor, initialQuestion: question, existingQuestions: commitQs)
                }
            },
            onAskNewQuestion: { [weak self] in
                guard let self else { return }
                if self.presentedViewController != nil {
                    self.dismiss(animated: true) { [weak self] in
                        self?.tapAskCommit()
                    }
                } else {
                    self.tapAskCommit()
                }
            }
        )

        let host = UIHostingController(rootView: sheet)
        host.overrideUserInterfaceStyle = (tunables.theme.lowercased() == "light") ? .light : .dark
        host.modalPresentationStyle = .formSheet
        host.preferredContentSize = CGSize(width: 600, height: 680)
        present(host, animated: true)
    }

    private func acceptStartedEditJob(_ job: AgentEditJob) {
        upsertJob(job)
        if job.isRunning {
            trackedInFlightEditIDs.insert(job.id)
        }
        bannerJob = AgentQueueHelper.preferredBannerJob(
            from: recentEditJobs,
            currentBanner: job,
            dismissedID: nil
        ) ?? job
        bannerDismissedJobID = nil
        state.pane = .closed
        triggerLivePeekIfNeeded()
        refreshAllUI()
        startPollingEditQueue()
        if let reviewID = liveReviewID {
            Task { [weak self] in
                guard let self else { return }
                if let comments = try? await self.api.listComments(reviewId: reviewID) {
                    self.reviewComments = comments
                    self.refreshAllUI()
                }
            }
        }
    }

    private func upsertJob(_ job: AgentEditJob) {
        if let idx = recentEditJobs.firstIndex(where: { $0.id == job.id }) {
            recentEditJobs[idx] = job
        } else {
            recentEditJobs.insert(job, at: 0)
        }
    }

    private func startPollingEditQueue() {
        guard let reviewID = liveReviewID else { return }
        guard UIApplication.shared.applicationState != .background else { return }
        for j in recentEditJobs where j.isRunning {
            trackedInFlightEditIDs.insert(j.id)
        }
        editPollTask?.cancel()
        editPollTask = Task { [weak self] in
            var consecutiveFailures = 0
            while !Task.isCancelled {
                guard let self else { return }
                var baseDelayNs: UInt64 = 1_200_000_000
                do {
                    let latestJobs = try await self.api.listEditJobs(reviewId: reviewID)
                    guard !Task.isCancelled else { return }
                    consecutiveFailures = 0
                    for j in latestJobs where j.isRunning {
                        self.trackedInFlightEditIDs.insert(j.id)
                    }
                    let jobsChanged = (self.recentEditJobs != latestJobs)
                    self.recentEditJobs = latestJobs
                    if jobsChanged {
                        self.syncOpenQuestionSheetBridge()
                    }

                    let newlyFinished = latestJobs.filter { job in
                        !job.isRunning &&
                            self.trackedInFlightEditIDs.contains(job.id) &&
                            self.handledTerminalEditJobStates[job.id] != job.status
                    }
                    for finished in newlyFinished.reversed() {
                        guard !Task.isCancelled else { return }
                        self.trackedInFlightEditIDs.remove(finished.id)
                        await self.handleEditJobFinished(finished)
                    }
                    guard !Task.isCancelled else { return }

                    let prevBanner = self.bannerJob
                    self.bannerJob = AgentQueueHelper.preferredBannerJob(
                        from: self.recentEditJobs,
                        currentBanner: self.bannerJob,
                        dismissedID: self.bannerDismissedJobID
                    )
                    if jobsChanged || self.bannerJob != prevBanner {
                        self.updateAgentBanner()
                        self.updateBottomToolbar()
                    }

                    if !self.recentEditJobs.contains(where: \.isRunning) {
                        self.editPollTask = nil
                        return
                    }
                    let anyActive = self.recentEditJobs.contains(where: \.isActivelyRunning)
                    baseDelayNs = anyActive ? 1_200_000_000 : 2_500_000_000
                } catch {
                    consecutiveFailures += 1
                }
                let sleepNs = PollBackoffPolicy.delayNanoseconds(
                    baseNs: baseDelayNs,
                    consecutiveFailures: consecutiveFailures,
                    maxNs: 12_000_000_000
                )
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }

    private func handleEditJobFinished(_ job: AgentEditJob) async {
        guard let reviewID = liveReviewID else { return }
        trackedInFlightEditIDs.remove(job.id)
        if handledTerminalEditJobStates[job.id] == job.status {
            return
        }
        handledTerminalEditJobStates[job.id] = job.status

        if let comments = try? await api.listComments(reviewId: reviewID) {
            reviewComments = comments
        }
        if let jobs = try? await api.listEditJobs(reviewId: reviewID) {
            recentEditJobs = jobs
            if jobs.contains(where: \.isRunning) {
                bannerJob = AgentQueueHelper.preferredBannerJob(from: jobs, currentBanner: bannerJob, dismissedID: nil)
                bannerDismissedJobID = nil
            } else if let refreshed = jobs.first(where: { $0.id == job.id }) {
                bannerJob = refreshed
            }
        }
        if let questions = try? await api.listQuestions(reviewId: reviewID) {
            reviewQuestions = questions
            if let runningQ = questions.first(where: \.isRunning) {
                bannerQuestion = runningQ
                bannerDismissedQuestionID = nil
                if pollingQuestionID != runningQ.id || questionPollTask == nil {
                    startPollingQuestion(questionId: runningQ.id)
                }
            } else if let bannerQ = bannerQuestion,
                      let refreshedQ = questions.first(where: { $0.id == bannerQ.id }) {
                bannerQuestion = refreshedQ
            }
        }
        syncOpenQuestionSheetBridge()

        if job.status == "succeeded" {
            await reloadReviewAfterBranchMutation(focusing: job.backend == "direct" ? job : nil)
        } else {
            refreshAllUI()
        }
    }

    private func handleJobMutation(_ job: AgentEditJob) {
        upsertJob(job)
        if job.status == "reverted" {
            bannerJob = job
        } else {
            bannerJob = AgentQueueHelper.preferredBannerJob(
                from: recentEditJobs,
                currentBanner: job,
                dismissedID: bannerDismissedJobID
            ) ?? job
        }
        if job.status == "reverted" {
            guard handledTerminalEditJobStates[job.id] != "reverted" else {
                refreshAllUI()
                return
            }
            handledTerminalEditJobStates[job.id] = "reverted"
            bannerDismissedJobID = nil
            Task { [weak self] in
                guard let self else { return }
                await self.reloadReviewAfterBranchMutation(focusing: job)
                if let reviewID = self.liveReviewID {
                    if let comments = try? await self.api.listComments(reviewId: reviewID) {
                        self.reviewComments = comments
                    }
                    if let jobs = try? await self.api.listEditJobs(reviewId: reviewID) {
                        self.recentEditJobs = jobs
                        if jobs.contains(where: \.isRunning) {
                            self.bannerJob = AgentQueueHelper.preferredBannerJob(
                                from: jobs,
                                currentBanner: self.bannerJob,
                                dismissedID: nil
                            )
                            self.startPollingEditQueue()
                        } else if let refreshed = jobs.first(where: { $0.id == job.id }) {
                            self.bannerJob = refreshed
                        }
                    }
                    if let questions = try? await self.api.listQuestions(reviewId: reviewID) {
                        self.reviewQuestions = questions
                        if let bannerQ = self.bannerQuestion,
                           let refreshedQ = questions.first(where: { $0.id == bannerQ.id }) {
                            self.bannerQuestion = refreshedQ
                        }
                    }
                    self.syncOpenQuestionSheetBridge()
                    self.refreshAllUI()
                }
            }
        } else if !job.isRunning {
            Task { [weak self] in
                await self?.handleEditJobFinished(job)
            }
        } else {
            if editPollTask == nil {
                startPollingEditQueue()
            }
            updateAgentBanner()
            updateBottomToolbar()
        }
    }

    private func reloadReviewAfterBranchMutation(
        focusing job: AgentEditJob? = nil,
        forceRefreshComparison: Bool = false,
        notifyParentOnlyIfChanged: Bool = false,
        skipParentNotificationIfMatches: ReviewSummary? = nil
    ) async {
        guard let reviewID = liveReviewID, let previous = liveDetail else { return }
        if job == nil && focusingEditReloadCount > 0 {
            return
        }
        reviewReloadToken += 1
        let reloadToken = reviewReloadToken
        if job != nil {
            focusingEditReloadCount += 1
        }
        defer {
            if job != nil {
                focusingEditReloadCount = max(0, focusingEditReloadCount - 1)
            }
        }
        do {
            let detail = try await api.loadReview(id: reviewID)
            guard !Task.isCancelled, reviewReloadToken == reloadToken, !detail.commits.isEmpty else { return }

            let token = compareRequestToken
            var comparison: ReviewCompareResponse?
            if job == nil, let cmp = activeComparison,
               forceRefreshComparison || cmp.response.headSha != detail.headSha {
                comparison = try? await api.compareReview(
                    reviewId: reviewID, against: cmp.response.againstRef, direct: cmp.directOnly
                )
                guard !Task.isCancelled, reviewReloadToken == reloadToken else { return }
            }

            let detailChanged = (detail != previous)
            let comparisonChanged = (
                activeComparison != nil
                && token == compareRequestToken
                && comparison != nil
                && comparison != activeComparison?.response
            )
            if job == nil && !detailChanged && !comparisonChanged {
                return
            }

            func restoredIndex(_ index: Int) -> Int {
                let fallback = min(index, detail.commits.count - 1)
                guard previous.commits.indices.contains(index) else { return fallback }
                return ReviewSessionContinuity.resolveRestoredCommitIndex(
                    commits: detail.commits,
                    previous: previous.commits[index],
                    recentEditJobs: recentEditJobs
                ) ?? fallback
            }

            func mappedSHA(for oldSHA: String) -> String {
                if let prevIdx = previous.commits.firstIndex(where: { $0.sha == oldSHA }) {
                    return detail.commits[restoredIndex(prevIdx)].sha
                }
                if oldSHA == previous.headSha {
                    return detail.headSha
                }
                return oldSHA
            }

            // Refresh top whole-file dive frame if its commit SHA moved on the branch.
            var refreshedDiveFile: (index: Int, oldSha: String, newSha: String, content: FileContent)?
            if job == nil, !diveStack.isEmpty {
                let topIdx = diveStack.count - 1
                let topFrame = diveStack[topIdx]
                let targetSHA = mappedSHA(for: topFrame.sha)
                if targetSHA != topFrame.sha,
                   let updatedContent = try? await api.readFile(
                       reviewId: reviewID, sha: targetSHA, path: topFrame.filePath
                   ) {
                    guard !Task.isCancelled, reviewReloadToken == reloadToken else { return }
                    refreshedDiveFile = (index: topIdx, oldSha: topFrame.sha, newSha: targetSHA, content: updatedContent)
                }
            }

            // Expanded context belongs to a specific file revision.
            var expandedFile: FileContent?
            if job == nil, let ctx = currentDiffContext(), let map = displayMap,
               let row = map.rowIndex(atY: Double(codeCanvas.contentOffset.y) + layoutMetrics.readingLineY),
               let fi = map.fileIndex(forRowIndex: row),
               contextExpansionsByScope[ctx.scopeKey]?[fi]?.hasRevealedContext == true,
               let index = branchCommitIndex(forSHA: ctx.fileSHA) {
                let sha = detail.commits[restoredIndex(index)].sha
                if sha != ctx.fileSHA {
                    expandedFile = try? await api.readFile(
                        reviewId: reviewID, sha: sha, path: ctx.rawCommit.files[fi].path
                    )
                    guard !Task.isCancelled, reviewReloadToken == reloadToken else { return }
                }
            }

            // The reader can navigate while the refresh is in flight.
            let oldMap = displayMap
            let oldPane = state.pane
            let oldScrollY = Double(codeCanvas.contentOffset.y)
            var newState = ReviewState(commitCount: detail.commits.count, tunables: tunables)
            newState.fontSizePt = state.fontSizePt
            newState.collapsedFilesByScope = state.collapsedFilesByScope
            for (i, c) in detail.commits.enumerated() {
                if let d = CommitDecision(rawValue: c.decision) {
                    newState.decisions[i] = d
                }
            }
            newState.commitIndex = restoredIndex(state.commitIndex)
            if let job {
                activeComparison = nil
                diveStack.removeAll()
                let targetSha = job.status == "reverted" ? job.targetSha : job.newCommitSha
                if let index = detail.commits.firstIndex(where: { $0.sha == targetSha }) {
                    newState.commitIndex = index
                }
            } else if var cmp = activeComparison, let comparison,
                      token == compareRequestToken, comparison.headSha == detail.headSha {
                cmp.priorBranchCommitIndex = restoredIndex(cmp.priorBranchCommitIndex)
                var selectedSHA = cmp.currentEntry?.commit.sha
                if let sha = selectedSHA, let index = branchCommitIndex(forSHA: sha) {
                    selectedSHA = detail.commits[restoredIndex(index)].sha
                }
                cmp.refresh(comparison, selectedCommitSHA: selectedSHA)
                activeComparison = cmp
            }

            var didRefreshTopDive = false
            if job == nil, let refreshed = refreshedDiveFile,
               refreshed.index < diveStack.count,
               diveStack[refreshed.index].sha == refreshed.oldSha,
               diveStack[refreshed.index].filePath == refreshed.content.path {
                let existing = diveStack[refreshed.index]
                let key = FileCacheKey(sha: refreshed.newSha, path: refreshed.content.path)
                fileLinesCache[key, default: CachedFileLines()].ingest(refreshed.content)
                diveStack[refreshed.index] = DiveFrame(
                    title: existing.title,
                    filePath: existing.filePath,
                    sha: refreshed.newSha,
                    fileContent: refreshed.content,
                    savedScrollY: existing.savedScrollY
                )
                didRefreshTopDive = (refreshed.index == diveStack.count - 1)
            }

            liveDetail = detail
            fixture = detail.asFixture
            state = newState
            let shouldNotifyParent: Bool
            if notifyParentOnlyIfChanged {
                if !detailChanged {
                    shouldNotifyParent = false
                } else if let skipSummary = skipParentNotificationIfMatches,
                          !ReviewDetailSync.needsReload(detail: detail, summary: skipSummary) {
                    shouldNotifyParent = false
                } else {
                    shouldNotifyParent = true
                }
            } else {
                shouldNotifyParent = true
            }
            defer {
                if shouldNotifyParent {
                    onReviewMutated?()
                }
                persistSessionContinuity()
            }

            if job == nil, let oldMap {
                if didRefreshTopDive {
                    triggerLivePeekIfNeeded()
                    rebuildDisplayMap()
                    if let newMap = displayMap {
                        state.scrollY = DisplayMap.scrollYAfterReviewReload(
                            oldMap: oldMap, newMap: newMap, oldScrollY: oldScrollY,
                            readingLineY: layoutMetrics.readingLineY, viewportHeight: layoutMetrics.codeRect.height
                        )
                    }
                    refreshAllUI(targetScrollY: state.scrollY == oldScrollY ? nil : state.scrollY)
                    return
                }
                let context = currentDiffContext()
                let currentScopeKey: String?
                if let context {
                    currentScopeKey = context.scopeKey
                } else if let cmp = activeComparison, cmp.mode == .rangeDiff {
                    currentScopeKey = cmp.scopeKey(forMode: .rangeDiff)
                } else {
                    currentScopeKey = nil
                }
                if !diveStack.isEmpty || (currentScopeKey != nil && oldMap.commitSHA == currentScopeKey) {
                    state.pane = oldPane
                    state.scrollY = oldScrollY
                    refreshAllUI()
                    return
                }
                if let context, !oldMap.collapsedFiles.isEmpty || expandedFile != nil {
                    var oldIndices: [String: Int] = [:]
                    for section in oldMap.fileSections {
                        oldIndices[section.path] = section.fileIndex
                    }
                    var collapsed: Set<Int> = []
                    for (index, file) in context.rawCommit.files.enumerated() {
                        guard let oldIndex = oldIndices[file.path] else { continue }
                        if oldMap.collapsedFiles.contains(oldIndex) {
                            collapsed.insert(index)
                        }
                        if let expandedFile, expandedFile.sha == context.fileSHA, expandedFile.path == file.path,
                           let expansion = contextExpansionsByScope[oldMap.commitSHA]?[oldIndex] {
                            let key = FileCacheKey(sha: context.fileSHA, path: file.path)
                            fileLinesCache[key, default: CachedFileLines()].ingest(expandedFile)
                            contextExpansionsByScope[context.scopeKey, default: [:]][index] = expansion
                        }
                    }
                    state.collapsedFilesByScope[context.scopeKey] = collapsed
                }
                triggerLivePeekIfNeeded()
                rebuildDisplayMap()
                if let newMap = displayMap {
                    state.scrollY = DisplayMap.scrollYAfterReviewReload(
                        oldMap: oldMap, newMap: newMap, oldScrollY: oldScrollY,
                        readingLineY: layoutMetrics.readingLineY, viewportHeight: layoutMetrics.codeRect.height
                    )
                }
                refreshAllUI(targetScrollY: state.scrollY == oldScrollY ? nil : state.scrollY)
                return
            }

            rebuildDisplayMap()
            let focusComment = job?.comments.first
            let focusFilePath = focusComment?.isCommitLevel == true ? nil : focusComment?.filePath
            let focusLine = focusComment?.line
            let focusIsCommitMessage = focusComment?.isCommitMessage ?? (job?.backend == "direct")
            var targetY: Double = 0
            if let map = displayMap, focusIsCommitMessage {
                if let desiredLine = focusLine,
                   desiredLine > 1,
                   let msgRow = map.rowIndex(forCommitMessageLine: desiredLine) {
                    let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
                    targetY = max(0, min(maxScroll, map.rowTopY(msgRow) - layoutMetrics.readingLineY))
                } else {
                    targetY = 0
                }
            } else if let map = displayMap,
               let commit = activeDisplayCommit(),
               let focusFilePath,
               let fi = commit.files.firstIndex(where: { $0.path == focusFilePath }) {
                let desiredLine = focusLine ?? 1
                var bestRow: Int?
                var bestDist = Int.max
                for row in map.rows {
                    if case let .code(rfi, _, _, _) = row.kind, rfi == fi {
                        if let ln = row.newNo ?? row.oldNo {
                            let dist = abs(ln - desiredLine)
                            if dist < bestDist {
                                bestDist = dist
                                bestRow = row.index
                            }
                        }
                    }
                }
                if let targetRow = bestRow ?? map.fileHeaderRowIndex(forFileIndex: fi) {
                    let maxScroll = max(0, map.totalHeightPt - layoutMetrics.codeRect.height)
                    targetY = max(0, min(maxScroll, map.rowTopY(targetRow) - layoutMetrics.readingLineY))
                }
            }
            state.scrollY = targetY
            refreshAllUI(targetScrollY: targetY)
        } catch {
            refreshAllUI()
        }
    }

    private func acceptStartedQuestion(_ question: AgentQuestion) {
        upsertQuestion(question)
        bannerQuestion = question
        bannerDismissedQuestionID = nil
        state.pane = .closed
        triggerLivePeekIfNeeded()
        refreshAllUI()
        if question.isRunning {
            startPollingQuestion(questionId: question.id)
        }
    }

    private func handleQuestionUpdated(_ question: AgentQuestion) {
        let prev = reviewQuestions.first(where: { $0.id == question.id })
        let changed = (prev != question)
        let shouldRevealBanner = (bannerQuestion?.id != question.id) || (bannerQuestion?.status != question.status)
        upsertQuestion(question)
        bannerQuestion = question
        if shouldRevealBanner {
            bannerDismissedQuestionID = nil
        }
        if question.isRunning {
            if pollingQuestionID != question.id || questionPollTask == nil {
                startPollingQuestion(questionId: question.id)
            }
        } else if pollingQuestionID == question.id {
            questionPollTask?.cancel()
            questionPollTask = nil
            pollingQuestionID = nil
            if let nextRunning = reviewQuestions.first(where: \.isRunning) {
                bannerQuestion = nextRunning
                bannerDismissedQuestionID = nil
                startPollingQuestion(questionId: nextRunning.id)
            }
        }
        if changed {
            refreshAllUI()
        }
    }

    private func handleQuestionDeleted(questionId: String) {
        reviewQuestions.removeAll(where: { $0.id == questionId })
        if bannerQuestion?.id == questionId {
            bannerQuestion = nil
        }
        if pollingQuestionID == questionId {
            questionPollTask?.cancel()
            questionPollTask = nil
            pollingQuestionID = nil
        }
        refreshAllUI()
    }

    private func upsertQuestion(_ question: AgentQuestion) {
        if let idx = reviewQuestions.firstIndex(where: { $0.id == question.id }) {
            reviewQuestions[idx] = question
        } else {
            reviewQuestions.insert(question, at: 0)
        }
    }

    private func startPollingQuestion(questionId: String) {
        guard let reviewID = liveReviewID else { return }
        guard UIApplication.shared.applicationState != .background else { return }
        questionPollTask?.cancel()
        pollingQuestionID = questionId
        questionPollTask = Task { [weak self] in
            defer {
                if self?.pollingQuestionID == questionId {
                    self?.pollingQuestionID = nil
                    self?.questionPollTask = nil
                }
            }
            var consecutiveFailures = 0
            while !Task.isCancelled {
                guard let self else { return }
                var baseDelayNs: UInt64 = 1_200_000_000
                do {
                    let latest = try await self.api.getQuestion(reviewId: reviewID, questionId: questionId)
                    guard !Task.isCancelled else { return }
                    consecutiveFailures = 0
                    let prev = self.reviewQuestions.first(where: { $0.id == latest.id })
                    let prevBanner = self.bannerQuestion
                    self.upsertQuestion(latest)
                    self.bannerQuestion = latest
                    if prev != latest {
                        self.syncOpenQuestionSheetBridge()
                    }
                    if prev != latest || prevBanner != latest {
                        self.updateAgentBanner()
                        self.updateBottomToolbar()
                    }

                    if !latest.isRunning {
                        await self.handleQuestionFinished(latest)
                        return
                    }
                    baseDelayNs = latest.isActivelyRunning ? 1_200_000_000 : 2_500_000_000
                } catch {
                    consecutiveFailures += 1
                }
                let sleepNs = PollBackoffPolicy.delayNanoseconds(
                    baseNs: baseDelayNs,
                    consecutiveFailures: consecutiveFailures,
                    maxNs: 12_000_000_000
                )
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }

    private func handleQuestionFinished(_ question: AgentQuestion) async {
        guard let reviewID = liveReviewID else { return }
        if pollingQuestionID == question.id {
            pollingQuestionID = nil
            questionPollTask = nil
        }
        if let list = try? await api.listQuestions(reviewId: reviewID) {
            reviewQuestions = list
            if let refreshed = list.first(where: { $0.id == question.id }) {
                bannerQuestion = refreshed
            }
        }
        if let nextRunning = reviewQuestions.first(where: \.isRunning) {
            bannerQuestion = nextRunning
            bannerDismissedQuestionID = nil
            startPollingQuestion(questionId: nextRunning.id)
        }
        syncOpenQuestionSheetBridge()
        refreshAllUI()
    }

    private enum BannerDisplayItem {
        case edit(AgentEditJob)
        case question(AgentQuestion)
    }

    private func activeBannerItem() -> BannerDisplayItem? {
        let visibleJob: AgentEditJob? = {
            guard let job = bannerJob, job.id != bannerDismissedJobID else { return nil }
            return job
        }()
        let visibleQuestion: AgentQuestion? = {
            guard let q = bannerQuestion, q.id != bannerDismissedQuestionID else { return nil }
            return q
        }()

        if let job = visibleJob, job.isActivelyRunning {
            return .edit(job)
        }
        if let q = visibleQuestion, q.isActivelyRunning {
            return .question(q)
        }
        if let job = visibleJob, job.isQueued {
            return .edit(job)
        }
        if let q = visibleQuestion, q.isQueued {
            return .question(q)
        }
        if let job = visibleJob, let q = visibleQuestion {
            return q.updatedAt >= job.updatedAt ? .question(q) : .edit(job)
        }
        if let q = visibleQuestion {
            return .question(q)
        }
        if let job = visibleJob {
            return .edit(job)
        }
        return nil
    }

    private func updateAgentBanner() {
        guard state.screen == .code,
              let item = activeBannerItem() else {
            if lastAgentBannerSignature != "hidden" {
                lastAgentBannerSignature = "hidden"
                agentSpinner.stopAnimating()
                agentBanner.isHidden = true
            }
            return
        }

        let queuedCount = recentEditJobs.filter(\.isQueued).count
        let bannerSig: String
        switch item {
        case let .edit(job):
            bannerSig = "edit|\(tunables.theme)|\(job.id)|\(job.status)|\(job.latestProgressLine)|\(queuedCount)|\(job.newShortSha ?? "")|\(job.rebasedCommits)|\(job.revertible)|\(job.oldHeadSha.isEmpty)|\(job.error ?? "")"
        case let .question(q):
            bannerSig = "q|\(tunables.theme)|\(q.id)|\(q.status)|\(q.displayLocation)|\(q.latestProgressLine)|\(q.queuedTurnCount)|\(q.latestAnswerText?.prefix(80) ?? "")|\(q.error ?? "")"
        }
        if bannerSig == lastAgentBannerSignature && !agentBanner.isHidden {
            return
        }
        lastAgentBannerSignature = bannerSig

        let pal = ThemePalette.forName(tunables.theme)
        agentBanner.isHidden = false
        if let loadingIdx = view.subviews.firstIndex(of: loadingOverlay),
           let bannerIdx = view.subviews.firstIndex(of: agentBanner),
           bannerIdx < loadingIdx {
            view.insertSubview(agentBanner, aboveSubview: loadingOverlay)
        }

        switch item {
        case let .edit(job):
            if job.isActivelyRunning {
                agentBanner.layer.borderColor = pal.pickHighlightStroke.cgColor
                agentSpinner.startAnimating()
                let queueSuffix = queuedCount > 0 ? " (+\(queuedCount) queued)" : ""
                agentBannerLabel.text = "\(job.backend) • \(job.targetShortSha) • \(job.latestProgressLine)\(queueSuffix)"
                agentPrimaryBtn.setTitle(queuedCount > 0 ? "Queue" : "Log", for: .normal)
                agentPrimaryBtn.setTitleColor(pal.textPrimary, for: .normal)
                agentPrimaryBtn.isHidden = false
                agentSecondaryBtn.setTitle("Cancel", for: .normal)
                agentSecondaryBtn.setTitleColor(.systemOrange, for: .normal)
                agentSecondaryBtn.isHidden = false
                agentDismissBtn.isHidden = true
            } else if job.isQueued {
                agentBanner.layer.borderColor = pal.pickHighlightStroke.cgColor
                agentSpinner.startAnimating()
                let moreSuffix = queuedCount > 1 ? " (+\(queuedCount - 1) more)" : ""
                agentBannerLabel.text = "Queued • \(job.backend) • \(job.targetShortSha) • \(job.latestProgressLine)\(moreSuffix)"
                agentPrimaryBtn.setTitle("Queue", for: .normal)
                agentPrimaryBtn.setTitleColor(pal.textPrimary, for: .normal)
                agentPrimaryBtn.isHidden = false
                agentSecondaryBtn.setTitle("Cancel", for: .normal)
                agentSecondaryBtn.setTitleColor(.systemOrange, for: .normal)
                agentSecondaryBtn.isHidden = false
                agentDismissBtn.isHidden = true
            } else if job.status == "succeeded" {
                agentBanner.layer.borderColor = UIColor.systemGreen.cgColor
                agentSpinner.stopAnimating()
                let newShort = job.newShortSha ?? job.targetShortSha
                let rebaseNote = job.rebasedCommits > 0 ? " (+\(job.rebasedCommits) rebased)" : ""
                agentBannerLabel.text = "Edited \(job.targetShortSha) → \(newShort)\(rebaseNote)"
                agentPrimaryBtn.setTitle("Interdiff", for: .normal)
                agentPrimaryBtn.setTitleColor(pal.typeColor, for: .normal)
                agentPrimaryBtn.isHidden = job.oldHeadSha.isEmpty
                agentSecondaryBtn.setTitle("Revert", for: .normal)
                agentSecondaryBtn.setTitleColor(.systemRed, for: .normal)
                agentSecondaryBtn.isHidden = !job.revertible
                agentDismissBtn.isHidden = false
            } else if job.status == "reverted" {
                agentBanner.layer.borderColor = UIColor.systemPurple.cgColor
                agentSpinner.stopAnimating()
                agentBannerLabel.text = "Reverted edit back to \(String(job.oldHeadSha.prefix(10)))"
                agentPrimaryBtn.setTitle("Log", for: .normal)
                agentPrimaryBtn.setTitleColor(pal.textPrimary, for: .normal)
                agentPrimaryBtn.isHidden = false
                agentSecondaryBtn.isHidden = true
                agentDismissBtn.isHidden = false
            } else {
                agentBanner.layer.borderColor = UIColor.systemOrange.cgColor
                agentSpinner.stopAnimating()
                let reason = job.error ?? job.status
                agentBannerLabel.text = "\(job.status.capitalized): \(reason)"
                agentPrimaryBtn.setTitle("Details", for: .normal)
                agentPrimaryBtn.setTitleColor(pal.textPrimary, for: .normal)
                agentPrimaryBtn.isHidden = false
                agentSecondaryBtn.isHidden = true
                agentDismissBtn.isHidden = false
            }

        case let .question(q):
            if q.isRunning {
                agentBanner.layer.borderColor = UIColor.systemIndigo.cgColor
                agentSpinner.startAnimating()
                let prefix = q.isQueued ? "Queued Ask" : "Ask"
                let qSuffix: String
                if q.isQueued {
                    qSuffix = q.queuedTurnCount > 1 ? " (+\(q.queuedTurnCount - 1) more)" : ""
                } else {
                    qSuffix = q.queuedTurnCount > 0 ? " (+\(q.queuedTurnCount) queued)" : ""
                }
                agentBannerLabel.text = "\(prefix) • \(q.backend) • \(q.displayLocation) • \(q.latestProgressLine)\(qSuffix)"
                agentPrimaryBtn.setTitle("View", for: .normal)
                agentPrimaryBtn.setTitleColor(.systemIndigo, for: .normal)
                agentPrimaryBtn.isHidden = false
                agentSecondaryBtn.setTitle("Cancel", for: .normal)
                agentSecondaryBtn.setTitleColor(.systemOrange, for: .normal)
                agentSecondaryBtn.isHidden = false
                agentDismissBtn.isHidden = true
            } else if q.status == "succeeded" {
                agentBanner.layer.borderColor = UIColor.systemIndigo.cgColor
                agentSpinner.stopAnimating()
                let rawSnippet = (q.latestAnswerText ?? "Answer ready")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                agentBannerLabel.text = "Answer • \(q.displayLocation): \(rawSnippet)"
                agentPrimaryBtn.setTitle("Read", for: .normal)
                agentPrimaryBtn.setTitleColor(.systemIndigo, for: .normal)
                agentPrimaryBtn.isHidden = false
                agentSecondaryBtn.isHidden = true
                agentDismissBtn.isHidden = false
            } else {
                agentBanner.layer.borderColor = UIColor.systemOrange.cgColor
                agentSpinner.stopAnimating()
                let reason = q.error ?? q.status
                agentBannerLabel.text = "Ask \(q.status.capitalized): \(reason)"
                agentPrimaryBtn.setTitle("Details", for: .normal)
                agentPrimaryBtn.setTitleColor(pal.textPrimary, for: .normal)
                agentPrimaryBtn.isHidden = false
                agentSecondaryBtn.isHidden = true
                agentDismissBtn.isHidden = false
            }
        }
        layoutAgentBannerFrame()
    }

    @objc private func tapAgentBannerPrimary() {
        guard let item = activeBannerItem() else { return }
        switch item {
        case let .edit(job):
            if job.status == "succeeded" && !job.oldHeadSha.isEmpty {
                compareTask?.cancel()
                compareTask = Task { [weak self] in
                    await self?.activateComparison(against: job.oldHeadSha, directOnly: false, silentFallback: false)
                }
                return
            }
            tapOpenAgentJobs()
        case let .question(q):
            let qAnchor = anchorForQuestion(q)
            presentQuestionSheet(anchor: qAnchor, initialQuestion: q, existingQuestions: questionsForCurrentCommit())
        }
    }

    @objc private func tapAgentBannerSecondary() {
        guard let reviewID = liveReviewID, let item = activeBannerItem() else { return }
        switch item {
        case let .question(q):
            guard q.isRunning else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let updated = try await self.api.cancelQuestion(reviewId: reviewID, questionId: q.id)
                    self.handleQuestionUpdated(updated)
                    if let jobs = try? await self.api.listEditJobs(reviewId: reviewID) {
                        self.recentEditJobs = jobs
                        if jobs.contains(where: \.isRunning), self.editPollTask == nil {
                            self.startPollingEditQueue()
                        }
                        self.bannerJob = AgentQueueHelper.preferredBannerJob(
                            from: jobs,
                            currentBanner: self.bannerJob,
                            dismissedID: self.bannerDismissedJobID
                        )
                        self.updateAgentBanner()
                        self.updateBottomToolbar()
                    }
                } catch {
                    let alert = UIAlertController(title: "Cancel Failed", message: error.localizedDescription, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .default))
                    self.present(alert, animated: true)
                }
            }

        case let .edit(job):
            if job.isRunning {
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        let updated = try await self.api.cancelEditJob(reviewId: reviewID, jobId: job.id)
                        self.handleJobMutation(updated)
                    } catch {
                        let alert = UIAlertController(title: "Cancel Failed", message: error.localizedDescription, preferredStyle: .alert)
                        alert.addAction(UIAlertAction(title: "OK", style: .default))
                        self.present(alert, animated: true)
                    }
                }
                return
            }
            if job.revertible {
                let alert = UIAlertController(
                    title: "Revert Agent Edit?",
                    message: "Restore \(job.branch) back to \(String(job.oldHeadSha.prefix(10))) and reopen the comment?",
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
                alert.addAction(UIAlertAction(title: "Revert", style: .destructive) { [weak self] _ in
                    guard let self else { return }
                    Task { [weak self] in
                        guard let self else { return }
                        do {
                            let reverted = try await self.api.revertEditJob(reviewId: reviewID, jobId: job.id)
                            self.handleJobMutation(reverted)
                        } catch {
                            let errAlert = UIAlertController(title: "Revert Failed", message: error.localizedDescription, preferredStyle: .alert)
                            errAlert.addAction(UIAlertAction(title: "OK", style: .default))
                            self.present(errAlert, animated: true)
                        }
                    }
                })
                present(alert, animated: true)
            }
        }
    }

    @objc private func tapAgentBannerDismiss() {
        guard let item = activeBannerItem() else { return }
        switch item {
        case let .edit(job):
            bannerDismissedJobID = job.id
        case let .question(q):
            bannerDismissedQuestionID = q.id
        }
        updateAgentBanner()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if edgeAuditEnabled, let pt = touches.first?.location(in: view) {
            let edge: String
            if pt.x < 24 { edge = "LEFT" }
            else if pt.x > view.bounds.width - 24 { edge = "RIGHT" }
            else if pt.y < 36 { edge = "TOP" }
            else if pt.y > view.bounds.height - 36 { edge = "BOTTOM" }
            else { edge = "INNER" }
            let entry = String(format: "%@ (%.0f, %.0f)", edge, pt.x, pt.y)
            edgeTouchLog.append(entry)
            edgeAuditBanner.text = "A17 Edge Audit: \(entry) [total \(edgeTouchLog.count)]"
        }
        super.touchesBegan(touches, with: event)
    }
}
