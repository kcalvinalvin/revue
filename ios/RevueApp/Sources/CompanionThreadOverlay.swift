import RevueCore
import SwiftUI
import UIKit

/// Hosts the Code workspace (`Reviews` / `Files`) with an optional landscape-only (`>= 900 pt`)
/// resizable side-by-side Thread Split Pane.
///
/// Portrait and narrow screens always use clean full-screen flipping (`[ Review | Threads ]`
/// top-bar toggle, top-bar swipe, or 2-finger swipe) with zero portrait bottom half-sheets
/// or floating mini-pills. Structural identity of `codeContent` is strictly invariant across
/// split toggles and rotations so `ReviewShellViewController` never remounts or loses state.
@MainActor
struct CompanionThreadHost<CodeContent: View>: View {
    @ObservedObject var store: WorkQueueStore
    @Binding var mode: CompanionThreadMode
    @Binding var preferredSplitWidth: CGFloat?
    let isCodeTabActive: Bool
    let activeReviewContext: ReviewContextSnapshot?
    let onOpenFullThreads: @MainActor () -> Void
    let onOpenReviewById: @MainActor (String) -> Void
    let onSplitOpened: @MainActor () -> Void
    let codeContent: CodeContent

    @Environment(\.scenePhase) private var scenePhase

    @State private var splitDividerStartWidth: CGFloat? = nil

    // Sheets for New Thread & queued edits directly inside the landscape split pane
    @State private var showRepoPickerSheet: Bool = false
    @State private var showBranchOptionsSheet: Bool = false
    @State private var editingQueuedSession: WorkSession? = nil

    init(
        store: WorkQueueStore,
        mode: Binding<CompanionThreadMode>,
        preferredSplitWidth: Binding<CGFloat?>,
        isCodeTabActive: Bool,
        activeReviewContext: ReviewContextSnapshot?,
        onOpenFullThreads: @escaping @MainActor () -> Void,
        onOpenReviewById: @escaping @MainActor (String) -> Void,
        onSplitOpened: @escaping @MainActor () -> Void,
        @ViewBuilder codeContent: @MainActor () -> CodeContent
    ) {
        self.store = store
        _mode = mode
        _preferredSplitWidth = preferredSplitWidth
        self.isCodeTabActive = isCodeTabActive
        self.activeReviewContext = activeReviewContext
        self.onOpenFullThreads = onOpenFullThreads
        self.onOpenReviewById = onOpenReviewById
        self.onSplitOpened = onSplitOpened
        self.codeContent = codeContent()
    }

    var body: some View {
        GeometryReader { geo in
            let totalWidth = geo.size.width
            let canSplit = CompanionThreadLayout.isSplitLayout(forWidth: Double(totalWidth))
            let isSplitActive = isCodeTabActive && canSplit && mode == .split
            let splitWidth = CGFloat(
                CompanionThreadLayout.splitPaneWidth(
                    forTotalWidth: Double(totalWidth),
                    preferredWidth: preferredSplitWidth.map { Double($0) }
                )
            )

            HStack(spacing: 0) {
                codeContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isSplitActive {
                    splitResizeDivider(totalWidth: totalWidth, currentWidth: splitWidth)

                    splitThreadPanel
                        .frame(width: splitWidth)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(response: 0.26, dampingFraction: 0.90), value: isSplitActive)
            .onChange(of: totalWidth) { _, newWidth in
                let adapted = CompanionThreadLayout.resolveModeForWidthChange(
                    currentMode: mode,
                    newWidth: Double(newWidth)
                )
                if adapted != mode {
                    mode = adapted
                }
            }
            .onChange(of: mode) { oldMode, newMode in
                if newMode == .split && oldMode != .split {
                    onSplitOpened()
                }
                if oldMode == .split && newMode != .split {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder),
                        to: nil,
                        from: nil,
                        for: nil
                    )
                }
            }
        }
        .sheet(isPresented: $showRepoPickerSheet) {
            T3RepoPickerSheet(
                repos: store.repos,
                isLoading: store.isLoadingRepos,
                selectedRepoPath: store.draftSelectedRepo?.path,
                onSelect: { repo in
                    store.selectDraftRepo(repo)
                },
                onRefresh: {
                    Task { await store.loadReposOnly() }
                }
            )
        }
        .sheet(isPresented: $showBranchOptionsSheet) {
            T3BranchOptionsSheet(
                repo: store.draftSelectedRepo,
                availableRefs: store.draftAvailableRefs,
                isLoadingRefs: store.isLoadingDraftRefs,
                promptSeed: store.draftPromptText,
                workspaceMode: $store.draftWorkspaceMode,
                selectedBaseRef: $store.draftSelectedBaseRef,
                branchName: $store.draftBranchName,
                titleText: $store.draftTitleText
            )
        }
        .sheet(item: $editingQueuedSession) { sess in
            T3QueuedSessionEditSheet(
                session: sess,
                availableBackends: store.availableBackends
            ) { title, prompt, branch, backend, model, effort in
                await store.saveEditedQueuedSession(
                    sess,
                    title: title,
                    prompt: prompt,
                    branch: branch,
                    backend: backend,
                    model: model,
                    effort: effort
                )
            }
        }
        .task(id: "\(store.serverURL):\(isCodeTabActive && mode == .split && scenePhase == .active)") {
            guard isCodeTabActive && mode == .split && scenePhase == .active else { return }
            await store.refreshAll(silent: store.hasLoadedInitialData)
        }
    }

    // MARK: - Landscape Resizable Divider

    private func splitResizeDivider(totalWidth: CGFloat, currentWidth: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(width: 1)
                .ignoresSafeArea()

            Capsule()
                .fill(Color.white.opacity(0.22))
                .frame(width: 3.5, height: 34)
        }
        .frame(width: 14)
        .frame(maxHeight: .infinity)
        .background(T3QueuePalette.canvasBackground)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    if splitDividerStartWidth == nil {
                        splitDividerStartWidth = currentWidth
                    }
                    let start = splitDividerStartWidth ?? currentWidth
                    let proposed = Double(start - value.translation.width)
                    let clamped = CompanionThreadLayout.splitPaneWidth(
                        forTotalWidth: Double(totalWidth),
                        preferredWidth: proposed
                    )
                    preferredSplitWidth = CGFloat(clamped)
                }
                .onEnded { _ in
                    splitDividerStartWidth = nil
                }
        )
        .accessibilityLabel("Resize Thread Split Pane")
    }

    // MARK: - Landscape Split Thread Panel

    private var splitThreadPanel: some View {
        let linkedSessions = store.linkedSessions(for: activeReviewContext)
        let preferredLinked = linkedSessions.first
        let activeSession = store.selectedSession
        let isShowingLinked = activeSession != nil
            && linkedSessions.contains(where: { $0.id == activeSession?.id })
        let shouldShowLinkedBanner: Bool = {
            guard let linked = preferredLinked else { return false }
            if let activeSession, activeSession.id == linked.id {
                return false
            }
            return true
        }()

        return VStack(spacing: 0) {
            splitHeader(
                linkedSessions: linkedSessions,
                isShowingLinked: isShowingLinked
            )

            if shouldShowLinkedBanner, let linked = preferredLinked {
                linkedThreadHintStrip(linked: linked)
            }

            if let activeSession {
                splitDetailBody(for: activeSession)
            } else {
                splitNewThreadBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3QueuePalette.canvasBackground)
        .accessibilityIdentifier("revue.splitThread.panel")
    }

    private func splitHeader(
        linkedSessions: [WorkSession],
        isShowingLinked: Bool
    ) -> some View {
        let activeSession = store.selectedSession
        let linkedIDs = Set(linkedSessions.map(\.id))
        let recentSessions = store.recentSessionsForSwitcher(excludingLinked: linkedIDs, limit: 12)
        let activeReviewID = activeReviewContext?.reviewId

        return HStack(spacing: 8) {
            Menu {
                if !linkedSessions.isEmpty {
                    Section("Linked to This Review") {
                        ForEach(linkedSessions) { sess in
                            threadSwitcherMenuItem(sess, isLinked: true, activeReviewID: activeReviewID)
                        }
                    }
                }

                if !recentSessions.isEmpty {
                    Section(linkedSessions.isEmpty ? "Threads" : "Other Threads") {
                        ForEach(recentSessions) { sess in
                            threadSwitcherMenuItem(sess, isLinked: false, activeReviewID: activeReviewID)
                        }
                    }
                }

                Divider()

                Button {
                    store.prepareNewThread(for: activeReviewContext)
                } label: {
                    let repoSuffix = activeReviewContext.map { " (\($0.repoName))" } ?? ""
                    if store.selection == .newThread {
                        Label("New Thread\(repoSuffix)", systemImage: "checkmark")
                    } else {
                        Label("New Thread\(repoSuffix)", systemImage: "square.and.pencil")
                    }
                }

                Button {
                    onOpenFullThreads()
                } label: {
                    Label("Open Full Threads", systemImage: "arrow.up.left.and.arrow.down.right")
                }
            } label: {
                HStack(spacing: 7) {
                    if let activeSession {
                        if activeSession.isActivelyRunning {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(T3QueuePalette.accentBlue)
                                .frame(width: 18, height: 18)
                        } else {
                            T3RepoMonogramBadge(
                                name: activeSession.repoDisplayName,
                                colorKey: activeSession.repoPath,
                                size: 19
                            )
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Text(activeSession.title)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(T3QueuePalette.textPrimary)
                                    .lineLimit(1)

                                if isShowingLinked {
                                    Image(systemName: "link")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(T3QueuePalette.accentBlue)
                                }
                            }

                            Text("\(activeSession.repoDisplayName) · \(activeSession.branchDisplayLabel)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(T3QueuePalette.textSecondary)
                                .lineLimit(1)
                        }
                    } else {
                        T3RepoMonogramBadge(
                            name: store.draftSelectedRepo?.displayName ?? "Revue",
                            colorKey: store.draftSelectedRepo?.path ?? "new-thread",
                            size: 19
                        )

                        VStack(alignment: .leading, spacing: 1) {
                            Text("New thread")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(T3QueuePalette.textPrimary)
                                .lineLimit(1)

                            Text(store.draftSelectedRepo?.displayName ?? "Choose repository")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(T3QueuePalette.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textTertiary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(T3QueuePalette.elevatedSurface)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(T3QueuePalette.border, lineWidth: 1)
                )
            }
            .accessibilityIdentifier("revue.splitThread.threadPicker")

            Spacer(minLength: 4)

            if let activeSession,
               activeSession.canOpenReview,
               let revID = activeSession.reviewId,
               revID != activeReviewContext?.reviewId {
                Button {
                    onOpenReviewById(revID)
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 12, weight: .semibold))
                        if activeSession.commitCount > 0 {
                            Text("\(activeSession.commitCount)")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                        }
                    }
                    .foregroundStyle(T3QueuePalette.accentBlue)
                    .padding(.horizontal, 8)
                    .frame(height: 30)
                    .background(T3QueuePalette.accentBlue.opacity(0.14))
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .stroke(T3QueuePalette.accentBlue.opacity(0.35), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Thread's Branch in Review")
                .accessibilityIdentifier("revue.splitThread.openLinkedReviewButton")
            }

            T3CircleIconButton(
                systemImage: "arrow.up.left.and.arrow.down.right",
                size: 30
            ) {
                onOpenFullThreads()
            }
            .accessibilityLabel("Expand to Full Threads")
            .accessibilityIdentifier("revue.splitThread.expandFullButton")

            T3CircleIconButton(
                systemImage: "xmark",
                size: 30
            ) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    mode = .hidden
                }
            }
            .accessibilityLabel("Close Split Pane")
            .accessibilityIdentifier("revue.splitThread.closeButton")
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 8)
        .background {
            T3QueuePalette.sidebarBackground.opacity(0.92)
                .ignoresSafeArea(.container, edges: .top)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private func threadSwitcherMenuItem(
        _ sess: WorkSession,
        isLinked: Bool,
        activeReviewID: String?
    ) -> some View {
        let isSelected = (store.selection == .session(sess.id))
        let statusTag: String = {
            if sess.isActivelyRunning { return "Running" }
            if sess.isQueued { return "Queued" }
            if sess.commitCount > 0 { return "\(sess.commitCount)c" }
            return sess.settled ? "Settled" : "Ready"
        }()
        let labelText = "\(sess.title) · \(sess.repoDisplayName) (\(statusTag))"
        return Button {
            store.selectManually(.session(sess.id), forReviewID: activeReviewID ?? "__none__")
        } label: {
            if isSelected {
                Label(labelText, systemImage: "checkmark")
            } else if isLinked {
                Label(labelText, systemImage: "link")
            } else {
                Text(labelText)
            }
        }
    }

    private func linkedThreadHintStrip(linked: WorkSession) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "link")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(T3QueuePalette.accentBlue)

            Text("Linked thread: \(linked.title)")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(T3QueuePalette.textSecondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                store.selectManually(
                    .session(linked.id),
                    forReviewID: activeReviewContext?.reviewId ?? "__none__"
                )
            } label: {
                Text("Switch")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.accentBlue)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(T3QueuePalette.accentBlue.opacity(0.15))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("revue.splitThread.switchLinkedButton")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(T3QueuePalette.accentBlue.opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private var splitNewThreadBody: some View {
        T3NewThreadPane(
            api: store.api,
            serverURL: store.serverURL,
            repos: store.repos,
            isLoadingRepos: store.isLoadingRepos,
            availableBackends: store.availableBackends,
            queuePaused: store.queuePaused,
            activeCount: store.totalRunningCount,
            queuedCount: store.totalQueuedCount,
            isSidebarVisible: false,
            isCompanionMode: true,
            isVisibleInTab: isCodeTabActive && mode == .split,
            queueBadgeCount: store.activeBadgeCount,
            selectedRepo: $store.draftSelectedRepo,
            workspaceMode: $store.draftWorkspaceMode,
            availableRefs: $store.draftAvailableRefs,
            selectedBaseRef: $store.draftSelectedBaseRef,
            isLoadingRefs: $store.isLoadingDraftRefs,
            branchName: $store.draftBranchName,
            titleText: $store.draftTitleText,
            promptText: $store.draftPromptText,
            selectedBackend: $store.draftBackend,
            selectedModel: $store.draftModel,
            selectedEffort: $store.draftEffort,
            startMode: $store.draftStartMode,
            isSubmitting: store.isSubmittingDraft,
            submitError: store.draftSubmitError,
            onToggleSidebar: {},
            onSelectWorkspaceTab: nil,
            onModelSelectionChanged: { backend, model, effort in
                store.persistDraftModelSelection(backend: backend, model: model, effort: effort)
            },
            onOpenRepoPicker: {
                showRepoPickerSheet = true
            },
            onOpenBranchOptions: {
                showBranchOptionsSheet = true
            },
            onRefreshRepos: {
                Task { await store.refreshAll(forceRefreshBackends: true) }
            },
            onSubmit: {
                store.submitNewThread()
            }
        )
    }

    private func splitDetailBody(for sess: WorkSession) -> some View {
        let queueIdx = store.allOrderedQueuedSessions.firstIndex(where: { $0.id == sess.id })
        let canUp = (queueIdx ?? 0) > 0
        let canDown: Bool = {
            guard let queueIdx else { return false }
            return queueIdx + 1 < store.allOrderedQueuedSessions.count
        }()

        let moveUpHandler: (@MainActor () -> Void)?
        if let queueIdx, canUp {
            let snapshot = store.allOrderedQueuedSessions
            moveUpHandler = {
                store.moveQueuedSession(allQueued: snapshot, index: queueIdx, delta: -1)
            }
        } else {
            moveUpHandler = nil
        }

        let moveDownHandler: (@MainActor () -> Void)?
        if let queueIdx, canDown {
            let snapshot = store.allOrderedQueuedSessions
            moveDownHandler = {
                store.moveQueuedSession(allQueued: snapshot, index: queueIdx, delta: 1)
            }
        } else {
            moveDownHandler = nil
        }

        return WorkSessionDetailView(
            initialSession: sess,
            syncedSession: sess,
            api: store.api,
            availableBackends: store.availableBackends,
            followUpText: $store[followUpDraft: sess.id],
            embeddedInSplitView: true,
            isCompanionMode: true,
            isSidebarVisible: false,
            isVisibleInTab: isCodeTabActive && mode == .split,
            queueBadgeCount: store.activeBadgeCount,
            isQueuePaused: store.queuePaused,
            isQueueActionBusy: store.busySessionID != nil,
            canMoveQueueUp: canUp,
            canMoveQueueDown: canDown,
            onToggleSidebar: nil,
            onSelectWorkspaceTab: nil,
            onMoveQueueUp: moveUpHandler,
            onMoveQueueDown: moveDownHandler,
            onEditQueuedSession: { target in
                editingQueuedSession = target
            },
            onSessionChanged: { updated in
                store.upsertSession(updated)
            },
            onSessionDeleted: { deletedID in
                store.handleSessionDeleted(deletedID)
            },
            onOpenReview: { reviewID in
                onOpenReviewById(reviewID)
            }
        )
        .id(sess.id)
    }
}

// MARK: - Interactive Workspace Flip Gesture Bridge (Top-Bar Swipe + 2-Finger Swipe Anywhere)

/// Attaches two non-conflicting UIKit pan gestures to the root workspace host view so users can
/// glide 1:1 between Code (Reviews/Files) and Full Threads without fighting 1-finger scrolling,
/// pinch-to-zoom, left-edge Navigator/Sidebar swipes, or iPadOS right-edge system gestures:
/// 1. **Top-Bar Horizontal Swipe (1 finger)**: Drag left/right anywhere along the 52pt detail top bar.
/// 2. **2-Finger Horizontal Swipe Anywhere**: Parallel 2-finger flick left/right anywhere on screen.
@MainActor
struct WorkspaceFlipGestureBridge: UIViewRepresentable {
    let origin: WorkspaceFlipPhysics.FlipOrigin
    let isSplit: Bool
    let isSidebarVisible: Bool
    let containerWidth: CGFloat
    let onFlipBegan: @MainActor (WorkspaceFlipPhysics.FlipOrigin, Bool) -> Void
    let onFlipChanged: @MainActor (CGFloat) -> Void
    let onFlipEnded: @MainActor (CGFloat, CGFloat, WorkspaceFlipPhysics.FlipOrigin, Bool) -> Void
    let onFlipCancelled: @MainActor () -> Void

    func makeUIView(context: Context) -> WorkspaceFlipAnchorView {
        let view = WorkspaceFlipAnchorView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        sync(view)
        return view
    }

    func updateUIView(_ uiView: WorkspaceFlipAnchorView, context: Context) {
        sync(uiView)
    }

    static func dismantleUIView(_ uiView: WorkspaceFlipAnchorView, coordinator: ()) {
        uiView.detachGestures()
    }

    private func sync(_ view: WorkspaceFlipAnchorView) {
        view.currentOrigin = origin
        view.isSplit = isSplit
        view.isSidebarVisible = isSidebarVisible
        view.containerWidth = containerWidth
        view.onFlipBegan = onFlipBegan
        view.onFlipChanged = onFlipChanged
        view.onFlipEnded = onFlipEnded
        view.onFlipCancelled = onFlipCancelled
        view.attachGesturesIfNeeded()
        view.syncEnabledState()
    }
}

@MainActor
final class WorkspaceFlipAnchorView: UIView {
    struct TrackedTouch {
        let id: ObjectIdentifier
        weak var touch: UITouch?
        let startPoint: CGPoint
    }

    var currentOrigin: WorkspaceFlipPhysics.FlipOrigin = .code
    var isSplit: Bool = false
    var isSidebarVisible: Bool = false
    var containerWidth: CGFloat = 744

    var onFlipBegan: (@MainActor (WorkspaceFlipPhysics.FlipOrigin, Bool) -> Void)?
    var onFlipChanged: (@MainActor (CGFloat) -> Void)?
    var onFlipEnded: (@MainActor (CGFloat, CGFloat, WorkspaceFlipPhysics.FlipOrigin, Bool) -> Void)?
    var onFlipCancelled: (@MainActor () -> Void)?

    private weak var attachedHostView: UIView?
    private var gestureDelegate: WorkspaceFlipGestureDelegate?

    fileprivate let topBarFlipGesture: UIPanGestureRecognizer
    fileprivate let twoFingerFlipGesture: UIPanGestureRecognizer

    // Tracking state for active flip drag
    private var isTrackingTopBarFlip: Bool = false
    private var isTrackingTwoFingerFlip: Bool = false
    private var dragOriginSnapshot: WorkspaceFlipPhysics.FlipOrigin = .code
    private var dragSplitSnapshot: Bool = false

    fileprivate weak var lastTopBarTouchView: UIView?
    fileprivate var topBarStartX: CGFloat?

    fileprivate var trackedTwoFingerTouches: [TrackedTouch] = []
    fileprivate var twoFingerTouchViews: [WeakViewBox] = []
    private var lastTwoFingerTranslationX: CGFloat = 0
    private var lastTwoFingerVelocityX: CGFloat = 0

    struct WeakViewBox {
        weak var view: UIView?
    }

    override init(frame: CGRect) {
        topBarFlipGesture = UIPanGestureRecognizer()
        twoFingerFlipGesture = UIPanGestureRecognizer()
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false

        let delegate = WorkspaceFlipGestureDelegate(anchorView: self)
        gestureDelegate = delegate

        topBarFlipGesture.name = "revue.workspaceFlip.topBar"
        topBarFlipGesture.addTarget(self, action: #selector(handleTopBarFlip(_:)))
        topBarFlipGesture.minimumNumberOfTouches = 1
        topBarFlipGesture.maximumNumberOfTouches = 1
        topBarFlipGesture.cancelsTouchesInView = true
        topBarFlipGesture.delaysTouchesBegan = false
        topBarFlipGesture.delegate = delegate
        topBarFlipGesture.isEnabled = false

        twoFingerFlipGesture.name = "revue.workspaceFlip.twoFinger"
        twoFingerFlipGesture.addTarget(self, action: #selector(handleTwoFingerFlip(_:)))
        twoFingerFlipGesture.minimumNumberOfTouches = 2
        twoFingerFlipGesture.maximumNumberOfTouches = 2
        twoFingerFlipGesture.cancelsTouchesInView = true
        twoFingerFlipGesture.delaysTouchesBegan = false
        twoFingerFlipGesture.delegate = delegate
        twoFingerFlipGesture.isEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        attachGesturesIfNeeded()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detachGestures()
        } else {
            attachGesturesIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if attachedHostView == nil, window != nil {
            attachGesturesIfNeeded()
        }
    }

    func attachGesturesIfNeeded() {
        guard window != nil else { return }
        guard let targetHost = findHostView() else { return }
        if attachedHostView === targetHost {
            syncEnabledState()
            return
        }
        detachGestures()
        targetHost.addGestureRecognizer(topBarFlipGesture)
        targetHost.addGestureRecognizer(twoFingerFlipGesture)
        attachedHostView = targetHost
        syncEnabledState()
    }

    func detachGestures() {
        resetTopBarTracking()
        resetTwoFingerTracking()
        if let host = attachedHostView {
            host.removeGestureRecognizer(topBarFlipGesture)
            host.removeGestureRecognizer(twoFingerFlipGesture)
        }
        attachedHostView = nil
        syncEnabledState()
    }

    func syncEnabledState() {
        let hasHost = (attachedHostView != nil)
        // Top-bar flip yields when sidebar is open so left-drag cleanly closes sidebar.
        let enableTopBar = hasHost && !isSidebarVisible
        if topBarFlipGesture.isEnabled != enableTopBar {
            topBarFlipGesture.isEnabled = enableTopBar
        }
        let enableTwoFinger = hasHost
        if twoFingerFlipGesture.isEnabled != enableTwoFinger {
            twoFingerFlipGesture.isEnabled = enableTwoFinger
        }
    }

    fileprivate var hostView: UIView? {
        attachedHostView
    }

    fileprivate func pruneEndedTwoFingerTouches() {
        trackedTwoFingerTouches.removeAll { entry in
            guard let touch = entry.touch else { return true }
            return touch.phase == .ended || touch.phase == .cancelled
        }
        twoFingerTouchViews.removeAll { $0.view == nil }
    }

    fileprivate func recordTwoFingerTouch(_ touch: UITouch, in hostView: UIView) {
        pruneEndedTwoFingerTouches()
        let id = ObjectIdentifier(touch)
        if !trackedTwoFingerTouches.contains(where: { $0.id == id }) {
            // Re-base any already-active first finger to its current position at the instant
            // the second finger lands so prior 1-finger scrolling never pollutes 2-finger deltas
            // or initial pinch span.
            trackedTwoFingerTouches = trackedTwoFingerTouches.compactMap { entry in
                guard let existing = entry.touch,
                      existing.phase != .ended,
                      existing.phase != .cancelled else {
                    return nil
                }
                return TrackedTouch(
                    id: entry.id,
                    touch: existing,
                    startPoint: existing.location(in: hostView)
                )
            }
            if trackedTwoFingerTouches.count >= 4 {
                trackedTwoFingerTouches.removeFirst()
            }
            trackedTwoFingerTouches.append(
                TrackedTouch(id: id, touch: touch, startPoint: touch.location(in: hostView))
            )
        }
        if let v = touch.view {
            if twoFingerTouchViews.count >= 4 {
                twoFingerTouchViews.removeFirst()
            }
            twoFingerTouchViews.append(WeakViewBox(view: v))
        }
    }

    fileprivate func activeTwoFingerTouchPair(in hostView: UIView) -> (
        f0Start: CGPoint, f0Cur: CGPoint, f1Start: CGPoint, f1Cur: CGPoint
    )? {
        pruneEndedTwoFingerTouches()
        let active: [(start: CGPoint, cur: CGPoint)] = trackedTwoFingerTouches.compactMap { entry in
            guard let touch = entry.touch,
                  touch.phase != .ended,
                  touch.phase != .cancelled else {
                return nil
            }
            return (entry.startPoint, touch.location(in: hostView))
        }
        guard active.count >= 2 else { return nil }
        return (active[0].start, active[0].cur, active[1].start, active[1].cur)
    }

    fileprivate func hasActiveModalPresentation() -> Bool {
        var responder: UIResponder? = attachedHostView?.next
        while let current = responder {
            if let vc = current as? UIViewController,
               let presented = vc.presentedViewController,
               !presented.isBeingDismissed {
                return true
            }
            responder = current.next
        }
        if let rootVC = window?.rootViewController, Self.hasPresentedModal(in: rootVC) {
            return true
        }
        return false
    }

    fileprivate func shouldYieldTopBarTouch(_ startView: UIView?) -> Bool {
        var cursor = startView
        while let view = cursor, view !== attachedHostView {
            if view is UISlider || view is UISwitch || view is UISegmentedControl {
                return true
            }
            if (view is UITextField || view is UITextView) && view.isFirstResponder {
                return true
            }
            cursor = view.superview
        }
        return false
    }

    private func cancelCompetingGestures(
        startingFrom startViews: [UIView?],
        upTo rootView: UIView,
        excluding activeRecognizer: UIGestureRecognizer,
        includeScrollAndPinch: Bool
    ) {
        var visited = Set<ObjectIdentifier>()
        for startView in startViews {
            var cursor = startView
            while let view = cursor {
                cancelGestures(
                    on: view,
                    excluding: activeRecognizer,
                    includeScrollAndPinch: includeScrollAndPinch,
                    visited: &visited
                )
                if view === rootView {
                    break
                }
                cursor = view.superview
            }
        }
        cancelGestures(
            on: rootView,
            excluding: activeRecognizer,
            includeScrollAndPinch: includeScrollAndPinch,
            visited: &visited
        )
    }

    private func cancelGestures(
        on view: UIView,
        excluding activeRecognizer: UIGestureRecognizer,
        includeScrollAndPinch: Bool,
        visited: inout Set<ObjectIdentifier>
    ) {
        guard let recognizers = view.gestureRecognizers else { return }
        for recognizer in recognizers {
            let id = ObjectIdentifier(recognizer)
            guard visited.insert(id).inserted else { continue }
            guard recognizer !== activeRecognizer,
                  recognizer !== topBarFlipGesture,
                  recognizer !== twoFingerFlipGesture,
                  recognizer.isEnabled else {
                continue
            }

            if includeScrollAndPinch {
                if let scrollView = recognizer.view as? UIScrollView,
                   recognizer === scrollView.panGestureRecognizer {
                    let isParticipating = recognizer.numberOfTouches > 0
                        || recognizer.state == .began
                        || recognizer.state == .changed
                    if isParticipating {
                        recognizer.isEnabled = false
                        recognizer.isEnabled = true
                    }
                    continue
                }
                if recognizer is UIPinchGestureRecognizer {
                    let isParticipating = recognizer.numberOfTouches > 0
                        || recognizer.state == .began
                        || recognizer.state == .changed
                    if isParticipating {
                        recognizer.isEnabled = false
                        recognizer.isEnabled = true
                    }
                    continue
                }
            }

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

    private static func hasPresentedModal(in vc: UIViewController) -> Bool {
        if let presented = vc.presentedViewController, !presented.isBeingDismissed {
            return true
        }
        for child in vc.children {
            if hasPresentedModal(in: child) {
                return true
            }
        }
        return false
    }

    private static func isRepresentableWrapper(_ view: UIView) -> Bool {
        let name = String(describing: type(of: view))
        return name.contains("PlatformViewHost") || name.contains("ViewRepresentable")
    }

    private func findHostView() -> UIView? {
        var cursor = superview
        var hostingFallback: UIView?
        while let view = cursor {
            if !Self.isRepresentableWrapper(view) {
                if view.next is UIViewController {
                    return view
                }
                if hostingFallback == nil {
                    let className = String(describing: type(of: view))
                    if className.contains("HostingView") {
                        hostingFallback = view
                    }
                }
            }
            cursor = view.superview
        }
        if let rootView = window?.rootViewController?.view,
           rootView !== self,
           !Self.isRepresentableWrapper(rootView),
           isDescendant(of: rootView) {
            return rootView
        }
        return hostingFallback
    }

    private func resetTopBarTracking() {
        isTrackingTopBarFlip = false
        lastTopBarTouchView = nil
        topBarStartX = nil
    }

    private func resetTwoFingerTracking() {
        isTrackingTwoFingerFlip = false
        trackedTwoFingerTouches.removeAll()
        twoFingerTouchViews.removeAll()
        lastTwoFingerTranslationX = 0
        lastTwoFingerVelocityX = 0
    }

    // MARK: - Gesture Handlers

    @objc private func handleTopBarFlip(_ gr: UIPanGestureRecognizer) {
        guard let host = attachedHostView else { return }
        var translation = gr.translation(in: host)
        let velocity = gr.velocity(in: host)
        let width = max(1, containerWidth > 1 ? containerWidth : host.bounds.width)

        switch gr.state {
        case .began:
            isTrackingTopBarFlip = true
            dragOriginSnapshot = currentOrigin
            dragSplitSnapshot = isSplit
            if gr.numberOfTouches > 0, let startX = topBarStartX {
                let rawX = gr.location(in: host).x - startX
                if abs(translation.x) < 1 && abs(rawX) > 1 {
                    translation.x = rawX
                    gr.setTranslation(translation, in: host)
                }
            }
            cancelCompetingGestures(
                startingFrom: [lastTopBarTouchView],
                upTo: host,
                excluding: gr,
                includeScrollAndPinch: false
            )
            onFlipBegan?(dragOriginSnapshot, dragSplitSnapshot)
            let clamped = CGFloat(
                WorkspaceFlipPhysics.clampedFlipOffset(
                    translationX: Double(translation.x),
                    containerWidth: Double(width),
                    origin: dragOriginSnapshot,
                    isSplit: dragSplitSnapshot
                )
            )
            onFlipChanged?(clamped)

        case .changed:
            guard isTrackingTopBarFlip else { return }
            let clamped = CGFloat(
                WorkspaceFlipPhysics.clampedFlipOffset(
                    translationX: Double(translation.x),
                    containerWidth: Double(width),
                    origin: dragOriginSnapshot,
                    isSplit: dragSplitSnapshot
                )
            )
            onFlipChanged?(clamped)

        case .ended:
            let wasTracking = isTrackingTopBarFlip
            let originSnap = dragOriginSnapshot
            let splitSnap = dragSplitSnapshot
            resetTopBarTracking()
            guard wasTracking else { return }
            onFlipEnded?(translation.x, velocity.x, originSnap, splitSnap)

        case .cancelled, .failed:
            let wasTracking = isTrackingTopBarFlip
            resetTopBarTracking()
            guard wasTracking else { return }
            onFlipCancelled?()

        default:
            break
        }
    }

    @objc private func handleTwoFingerFlip(_ gr: UIPanGestureRecognizer) {
        guard let host = attachedHostView else { return }
        var translation = gr.translation(in: host)
        let velocity = gr.velocity(in: host)
        let width = max(1, containerWidth > 1 ? containerWidth : host.bounds.width)

        switch gr.state {
        case .began:
            isTrackingTwoFingerFlip = true
            dragOriginSnapshot = currentOrigin
            dragSplitSnapshot = isSplit
            if abs(translation.x) < 1, let pair = activeTwoFingerTouchPair(in: host) {
                let rawAvgX = ((pair.f0Cur.x - pair.f0Start.x) + (pair.f1Cur.x - pair.f1Start.x)) * 0.5
                if abs(rawAvgX) > 1 {
                    translation.x = rawAvgX
                    gr.setTranslation(translation, in: host)
                }
            }
            lastTwoFingerTranslationX = translation.x
            lastTwoFingerVelocityX = velocity.x
            cancelCompetingGestures(
                startingFrom: twoFingerTouchViews.map(\.view),
                upTo: host,
                excluding: gr,
                includeScrollAndPinch: true
            )
            onFlipBegan?(dragOriginSnapshot, dragSplitSnapshot)
            let clamped = CGFloat(
                WorkspaceFlipPhysics.clampedFlipOffset(
                    translationX: Double(translation.x),
                    containerWidth: Double(width),
                    origin: dragOriginSnapshot,
                    isSplit: dragSplitSnapshot
                )
            )
            onFlipChanged?(clamped)

        case .changed:
            guard isTrackingTwoFingerFlip else { return }
            // Preserve the last stable 2-finger metrics so lifting one finger slightly before the
            // other never introduces a centroid jump right before `.ended`.
            if gr.numberOfTouches >= 2 {
                lastTwoFingerTranslationX = translation.x
                lastTwoFingerVelocityX = velocity.x
            }
            let effectiveX = gr.numberOfTouches >= 2 ? translation.x : lastTwoFingerTranslationX
            let clamped = CGFloat(
                WorkspaceFlipPhysics.clampedFlipOffset(
                    translationX: Double(effectiveX),
                    containerWidth: Double(width),
                    origin: dragOriginSnapshot,
                    isSplit: dragSplitSnapshot
                )
            )
            onFlipChanged?(clamped)

        case .ended:
            let wasTracking = isTrackingTwoFingerFlip
            let originSnap = dragOriginSnapshot
            let splitSnap = dragSplitSnapshot
            let finalX = gr.numberOfTouches >= 2 ? translation.x : lastTwoFingerTranslationX
            let finalVX = gr.numberOfTouches >= 2 ? velocity.x : lastTwoFingerVelocityX
            resetTwoFingerTracking()
            guard wasTracking else { return }
            onFlipEnded?(finalX, finalVX, originSnap, splitSnap)

        case .cancelled, .failed:
            let wasTracking = isTrackingTwoFingerFlip
            resetTwoFingerTracking()
            guard wasTracking else { return }
            onFlipCancelled?()

        default:
            break
        }
    }
}

@MainActor
private final class WorkspaceFlipGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    private weak var anchorView: WorkspaceFlipAnchorView?

    init(anchorView: WorkspaceFlipAnchorView) {
        self.anchorView = anchorView
        super.init()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let anchor = anchorView,
              let hostView = anchor.hostView,
              hostView.window != nil,
              hostView.bounds.width > 1,
              hostView.bounds.height > 1 else {
            return false
        }
        if anchor.hasActiveModalPresentation() {
            return false
        }

        if gestureRecognizer === anchor.topBarFlipGesture {
            guard !anchor.isSidebarVisible else { return false }
            let pt = touch.location(in: hostView)
            let topMinY = hostView.safeAreaInsets.top
            let topMaxY = topMinY + CGFloat(WorkspaceFlipPhysics.topBarBandHeightPt)
            guard pt.y >= topMinY && pt.y <= topMaxY else { return false }
            let minX = hostView.safeAreaInsets.left + CGFloat(WorkspaceFlipPhysics.topBarLeadingExclusionPt)
            let maxX = hostView.bounds.width - hostView.safeAreaInsets.right - CGFloat(WorkspaceFlipPhysics.topBarTrailingExclusionPt)
            guard pt.x >= minX && pt.x <= maxX else { return false }
            guard !anchor.shouldYieldTopBarTouch(touch.view) else { return false }
            anchor.lastTopBarTouchView = touch.view
            anchor.topBarStartX = pt.x
            return true
        }

        if gestureRecognizer === anchor.twoFingerFlipGesture {
            anchor.recordTwoFingerTouch(touch, in: hostView)
            return true
        }

        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let anchor = anchorView,
              let hostView = anchor.hostView else {
            return false
        }

        if gestureRecognizer === anchor.topBarFlipGesture {
            guard !anchor.isSidebarVisible else { return false }
            let translation = anchor.topBarFlipGesture.translation(in: hostView)
            let velocity = anchor.topBarFlipGesture.velocity(in: hostView)
            return WorkspaceFlipPhysics.shouldBeginTopBarFlip(
                translationX: Double(translation.x),
                translationY: Double(translation.y),
                velocityX: Double(velocity.x),
                velocityY: Double(velocity.y),
                origin: anchor.currentOrigin,
                isSplit: anchor.isSplit
            )
        }

        if gestureRecognizer === anchor.twoFingerFlipGesture {
            guard anchor.twoFingerFlipGesture.numberOfTouches == 2 else { return false }
            let translation = anchor.twoFingerFlipGesture.translation(in: hostView)
            let velocity = anchor.twoFingerFlipGesture.velocity(in: hostView)
            if let pair = anchor.activeTwoFingerTouchPair(in: hostView) {
                let dx0 = Double(pair.f0Cur.x - pair.f0Start.x)
                let dy0 = Double(pair.f0Cur.y - pair.f0Start.y)
                let dx1 = Double(pair.f1Cur.x - pair.f1Start.x)
                let dy1 = Double(pair.f1Cur.y - pair.f1Start.y)
                let initialSpan = hypot(
                    Double(pair.f1Start.x - pair.f0Start.x),
                    Double(pair.f1Start.y - pair.f0Start.y)
                )
                let currentSpan = hypot(
                    Double(pair.f1Cur.x - pair.f0Cur.x),
                    Double(pair.f1Cur.y - pair.f0Cur.y)
                )
                return WorkspaceFlipPhysics.shouldBeginTwoFingerFlip(
                    translationX: Double(translation.x),
                    translationY: Double(translation.y),
                    velocityX: Double(velocity.x),
                    velocityY: Double(velocity.y),
                    finger0DeltaX: dx0,
                    finger0DeltaY: dy0,
                    finger1DeltaX: dx1,
                    finger1DeltaY: dy1,
                    initialSpan: initialSpan,
                    currentSpan: currentSpan,
                    origin: anchor.currentOrigin,
                    isSplit: anchor.isSplit
                )
            }
            return WorkspaceFlipPhysics.shouldBeginTopBarFlip(
                translationX: Double(translation.x),
                translationY: Double(translation.y),
                velocityX: Double(velocity.x),
                velocityY: Double(velocity.y),
                origin: anchor.currentOrigin,
                isSplit: anchor.isSplit
            )
        }

        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let anchor = anchorView,
              let hostView = anchor.hostView,
              otherGestureRecognizer.isEnabled else {
            return false
        }
        // Always yield to the Review Navigator slide-over close pan when that drawer is open.
        if otherGestureRecognizer.name == SidebarSwipeGestureNames.overlayClosePan,
           let otherView = otherGestureRecognizer.view,
           otherView !== hostView,
           otherView.isDescendant(of: hostView) {
            return true
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let anchor = anchorView,
              gestureRecognizer.isEnabled,
              let hostView = anchor.hostView,
              let window = hostView.window else {
            return false
        }
        // Only require taps inside the top bar to defer to topBarFlipGesture; NEVER delay
        // code canvas taps or 1-finger scroll views.
        if gestureRecognizer === anchor.topBarFlipGesture,
           !anchor.isSidebarVisible,
           otherGestureRecognizer is UITapGestureRecognizer,
           let otherView = otherGestureRecognizer.view,
           otherView.window === window,
           otherView.isDescendant(of: hostView) {
            let otherFrame = otherView.convert(otherView.bounds, to: hostView)
            let topMaxY = hostView.safeAreaInsets.top + CGFloat(WorkspaceFlipPhysics.topBarBandHeightPt)
            return otherFrame.minY <= topMaxY
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let anchor = anchorView,
              gestureRecognizer.isEnabled else {
            return false
        }
        if otherGestureRecognizer === anchor.topBarFlipGesture
            || otherGestureRecognizer === anchor.twoFingerFlipGesture {
            return false
        }

        if gestureRecognizer === anchor.topBarFlipGesture {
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

        if gestureRecognizer === anchor.twoFingerFlipGesture {
            // Allow 1-finger scrolling & pinch recognizers to start unimpeded; once two parallel
            // fingers confirm a horizontal flip in `.began`, we explicitly cancel competing scroll/pinch.
            if let scrollView = otherGestureRecognizer.view as? UIScrollView,
               otherGestureRecognizer === scrollView.panGestureRecognizer {
                return true
            }
            if otherGestureRecognizer is UIPinchGestureRecognizer {
                return true
            }
            if otherGestureRecognizer is UIPanGestureRecognizer
                || otherGestureRecognizer is UITapGestureRecognizer
                || otherGestureRecognizer is UISwipeGestureRecognizer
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
}
