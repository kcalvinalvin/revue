import RevueCore
import SwiftUI
import UIKit

@MainActor
struct MainTabView: View {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var workQueueStore: WorkQueueStore

    @State private var selectedTab: RevueWorkspaceTab = .reviews
    @State private var lastCodeTab: RevueWorkspaceTab = .reviews
    // Keep visited workspaces mounted to preserve reader position, dive stack, and drafts.
    @State private var mountedTabs: Set<RevueWorkspaceTab> = [.reviews]
    @State private var sidebarState = WorkspaceSidebarPolicy.State(codeVisible: true, threadsVisible: false)
    @State private var serverURL: String
    @State private var reviewsRefreshTick: Int = 0
    @State private var requestedReviewID: String? = nil

    // Optional landscape-only (`>= 900 pt`) side-by-side split state
    @State private var companionMode: CompanionThreadMode = .hidden
    @State private var companionSplitWidth: CGFloat? = nil
    @State private var activeReviewContext: ReviewContextSnapshot? = nil
    @State private var viewportWidth: CGFloat = 744

    // Interactive 1:1 horizontal workspace flip state (top-bar swipe + 2-finger swipe anywhere)
    @State private var flipDragOrigin: WorkspaceFlipPhysics.FlipOrigin? = nil
    @State private var flipDragWasSplit: Bool = false
    @State private var flipDragOffset: CGFloat = 0
    @State private var isSettlingFlip: Bool = false
    @State private var pendingFlipTargetTab: RevueWorkspaceTab? = nil
    @State private var pendingFlipExitSplitOnly: Bool = false
    @State private var flipGeneration: UInt64 = 0

    init() {
        let initialURL = UserDefaults.standard.string(forKey: RevueAPIClient.serverURLDefaultsKey) ?? RevueAPIClient.defaultServerURL
        _serverURL = State(initialValue: initialURL)
        _workQueueStore = StateObject(wrappedValue: WorkQueueStore(initialURL: initialURL))
    }

    private var canLandscapeSplit: Bool {
        CompanionThreadLayout.isSplitLayout(forWidth: Double(viewportWidth))
    }

    private var isLandscapeSplitActive: Bool {
        selectedTab.isCodeTab && canLandscapeSplit && companionMode == .split
    }

    private var activeSidebarVisible: Bool {
        selectedTab == .threads ? sidebarState.threadsVisible : sidebarState.codeVisible
    }

    private var codeSidebarBinding: Binding<Bool> {
        Binding(
            get: { sidebarState.codeVisible },
            set: { sidebarState.codeVisible = $0 }
        )
    }

    private var threadsSidebarBinding: Binding<Bool> {
        Binding(
            get: { sidebarState.threadsVisible },
            set: { sidebarState.threadsVisible = $0 }
        )
    }

    private var hasLinkedThreadForActiveReview: Bool {
        guard let activeReviewContext else { return false }
        return workQueueStore.preferredLinkedSession(for: activeReviewContext) != nil
    }

    private var isThreadSurfaceActivelyVisible: Bool {
        selectedTab == .threads || isLandscapeSplitActive
    }

    private var isFlipVisualActive: Bool {
        flipDragOrigin != nil || isSettlingFlip
    }

    private var codeDetailWidth: CGFloat {
        let total = max(320, viewportWidth)
        if isLandscapeSplitActive {
            let splitW = CGFloat(
                CompanionThreadLayout.splitPaneWidth(
                    forTotalWidth: Double(total),
                    preferredWidth: companionSplitWidth.map { Double($0) }
                )
            )
            return max(280, total - splitW - 14)
        }
        if sidebarState.codeVisible && total >= T3SplitLayout.wideThreshold {
            return max(280, total - T3SplitLayout.sidebarWidth(for: total))
        }
        return total
    }

    private var threadsDetailWidth: CGFloat {
        let total = max(320, viewportWidth)
        if sidebarState.threadsVisible && total >= T3SplitLayout.wideThreshold {
            return max(280, total - T3SplitLayout.sidebarWidth(for: total))
        }
        return total
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let isFlippingSides = isFlipVisualActive && !(flipDragWasSplit && flipDragOffset > 0)
            let codeVisibleNow = selectedTab.isCodeTab || isFlippingSides
            let threadsVisibleNow = (selectedTab == .threads) || isFlippingSides
            let codeSlideX = resolvedCodeSlideOffset(containerWidth: width, isFlippingSides: isFlippingSides)
            let threadsSlideX = resolvedThreadsSlideOffset(containerWidth: width, isFlippingSides: isFlippingSides)

            ZStack {
                CompanionThreadHost(
                    store: workQueueStore,
                    mode: $companionMode,
                    preferredSplitWidth: $companionSplitWidth,
                    isCodeTabActive: selectedTab.isCodeTab,
                    activeReviewContext: selectedTab == .reviews ? activeReviewContext : nil,
                    onOpenFullThreads: openFullThreadsFromSplit,
                    onOpenReviewById: openReviewKeepingSplit,
                    onSplitOpened: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            sidebarState = WorkspaceSidebarPolicy.onLandscapeSplitOpened(current: sidebarState)
                        }
                    }
                ) {
                    ZStack {
                        ForEach(RevueWorkspaceTab.codeTabs) { tab in
                            if mountedTabs.contains(tab) {
                                let isActiveCodeTab = (selectedTab == tab) || (!selectedTab.isCodeTab && lastCodeTab == tab)
                                codeWorkspace(tab, isVisibleOnScreen: codeVisibleNow && isActiveCodeTab)
                                    .opacity(isActiveCodeTab ? 1 : 0)
                                    .allowsHitTesting(selectedTab == tab && !isFlipVisualActive)
                                    .accessibilityHidden(selectedTab != tab)
                                    .zIndex(isActiveCodeTab ? 1 : 0)
                            }
                        }
                    }
                }
                .offset(x: codeSlideX)
                .opacity(codeVisibleNow ? 1 : 0)
                .allowsHitTesting(selectedTab.isCodeTab && !isFlipVisualActive)
                .accessibilityHidden(!selectedTab.isCodeTab)
                .zIndex(selectedTab.isCodeTab ? 1 : 0)

                if mountedTabs.contains(.threads) {
                    WorkQueueTabView(
                        store: workQueueStore,
                        isSidebarVisible: threadsSidebarBinding,
                        returnCodeTab: lastCodeTab,
                        activeReviewID: activeReviewContext?.reviewId,
                        canLandscapeSplit: canLandscapeSplit,
                        isLandscapeSplit: isLandscapeSplitActive,
                        isCompactFlipToggle: CompanionThreadLayout.isCompactSwitcher(forWidth: Double(threadsDetailWidth)),
                        onSelectTabFromSidebar: selectTabFromSidebar,
                        onFlipToCode: flipToCode,
                        onFlipToThreads: flipToThreads,
                        onToggleLandscapeSplit: toggleLandscapeSplit,
                        isTabActive: selectedTab == .threads,
                        onOpenReviewById: openReviewFromThread
                    )
                    .offset(x: threadsSlideX)
                    .opacity(threadsVisibleNow ? 1 : 0)
                    .allowsHitTesting(selectedTab == .threads && !isFlipVisualActive)
                    .accessibilityHidden(selectedTab != .threads)
                    .zIndex(selectedTab == .threads ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .background(
                WorkspaceFlipGestureBridge(
                    origin: selectedTab == .threads ? .threads : .code,
                    isSplit: isLandscapeSplitActive,
                    isSidebarVisible: activeSidebarVisible,
                    containerWidth: width,
                    onFlipBegan: { origin, wasSplit in
                        handleFlipDragBegan(origin: origin, wasSplit: wasSplit)
                    },
                    onFlipChanged: { offset in
                        handleFlipDragChanged(offset: offset)
                    },
                    onFlipEnded: { translationX, velocityX, origin, wasSplit in
                        handleFlipDragEnded(
                            translationX: translationX,
                            velocityX: velocityX,
                            origin: origin,
                            wasSplit: wasSplit,
                            containerWidth: width
                        )
                    },
                    onFlipCancelled: {
                        handleFlipDragCancelled()
                    }
                )
                .ignoresSafeArea()
            )
            .onAppear {
                viewportWidth = geo.size.width
            }
            .onChange(of: geo.size.width) { _, newWidth in
                viewportWidth = newWidth
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
        .tint(T3QueuePalette.accentBlue)
        .preferredColorScheme(.dark)
        .onChange(of: selectedTab) { _, newTab in
            if newTab == .reviews {
                reviewsRefreshTick += 1
            }
        }
        .onChange(of: serverURL) { _, newURL in
            workQueueStore.setServerURL(newURL)
        }
        .task(id: "\(serverURL):\(scenePhase == .active):\(isThreadSurfaceActivelyVisible):\(workQueueStore.shouldPollQueue)") {
            guard scenePhase == .active else { return }
            let initialOK = await workQueueStore.refreshSessions(silent: true)
            var consecutiveFailures = initialOK ? 0 : 1
            while !Task.isCancelled && scenePhase == .active {
                let activePoll = isThreadSurfaceActivelyVisible && workQueueStore.shouldPollQueue
                let badgePoll = !isThreadSurfaceActivelyVisible && workQueueStore.activeBadgeCount > 0
                guard activePoll || badgePoll else { break }

                let baseNs: UInt64
                let maxNs: UInt64
                if activePoll {
                    baseNs = workQueueStore.totalRunningCount > 0 ? 2_000_000_000 : 3_000_000_000
                    maxNs = 15_000_000_000
                } else {
                    baseNs = 5_000_000_000
                    maxNs = 30_000_000_000
                }
                let delayNs = PollBackoffPolicy.delayNanoseconds(
                    baseNs: baseNs,
                    consecutiveFailures: consecutiveFailures,
                    maxNs: maxNs
                )
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, scenePhase == .active else { break }
                let ok = await workQueueStore.refreshSessions(silent: true)
                consecutiveFailures = ok ? 0 : (consecutiveFailures + 1)
            }
        }
    }

    @ViewBuilder
    private func codeWorkspace(_ tab: RevueWorkspaceTab, isVisibleOnScreen: Bool) -> some View {
        let compactFlip = CompanionThreadLayout.isCompactSwitcher(forWidth: Double(codeDetailWidth))
        switch tab {
        case .reviews:
            InboxView(
                serverURL: $serverURL,
                requestedReviewID: $requestedReviewID,
                isSidebarVisible: codeSidebarBinding,
                queueBadgeCount: workQueueStore.activeBadgeCount,
                companionMode: companionMode,
                canLandscapeSplit: canLandscapeSplit,
                isCompactFlipToggle: compactFlip,
                hasLinkedThreadForActiveReview: hasLinkedThreadForActiveReview,
                hasUnsentThreadDraft: workQueueStore.hasUnsentDraftForCurrentSelection,
                onSelectTabFromSidebar: selectTabFromSidebar,
                onFlipToCode: flipToCode,
                onFlipToThreads: flipToThreads,
                onToggleLandscapeSplit: toggleLandscapeSplit,
                onOpenNewThreadHere: openNewThreadFromCode,
                onQuoteInThread: quoteInThread,
                onActiveReviewContextChanged: { snapshot, _ in
                    activeReviewContext = snapshot
                },
                isTabActive: selectedTab == .reviews,
                isVisibleOnScreen: isVisibleOnScreen,
                refreshTick: reviewsRefreshTick
            )
        case .files:
            FilesTabView(
                serverURL: $serverURL,
                isSidebarVisible: codeSidebarBinding,
                queueBadgeCount: workQueueStore.activeBadgeCount,
                companionMode: companionMode,
                canLandscapeSplit: canLandscapeSplit,
                isCompactFlipToggle: compactFlip,
                hasUnsentThreadDraft: workQueueStore.hasUnsentDraftForCurrentSelection,
                onSelectTabFromSidebar: selectTabFromSidebar,
                onFlipToCode: flipToCode,
                onFlipToThreads: flipToThreads,
                onToggleLandscapeSplit: toggleLandscapeSplit,
                onOpenNewThreadHere: openNewThreadFromCode,
                isTabActive: selectedTab == .files,
                onOpenReviewById: openReviewKeepingSplit
            )
        case .threads:
            EmptyView()
        }
    }

    // MARK: - Slide Offsets During 1:1 Interactive Flip

    private func resolvedCodeSlideOffset(containerWidth: CGFloat, isFlippingSides: Bool) -> CGFloat {
        guard isFlippingSides, let origin = flipDragOrigin else { return 0 }
        switch origin {
        case .code:
            return flipDragOffset
        case .threads:
            return -containerWidth + flipDragOffset
        }
    }

    private func resolvedThreadsSlideOffset(containerWidth: CGFloat, isFlippingSides: Bool) -> CGFloat {
        guard isFlippingSides, let origin = flipDragOrigin else { return 0 }
        switch origin {
        case .code:
            return containerWidth + flipDragOffset
        case .threads:
            return flipDragOffset
        }
    }

    // MARK: - Interactive 1:1 Flip Drag Handlers

    private func finalizePendingFlipIfNeeded() {
        guard flipDragOrigin != nil || isSettlingFlip else { return }
        flipGeneration &+= 1
        if pendingFlipExitSplitOnly {
            companionMode = .hidden
        } else if let target = pendingFlipTargetTab {
            if target.isCodeTab {
                lastCodeTab = target
            }
            mountedTabs.insert(target)
            companionMode = .hidden
            selectedTab = target
        }
        pendingFlipTargetTab = nil
        pendingFlipExitSplitOnly = false
        flipDragOrigin = nil
        flipDragWasSplit = false
        flipDragOffset = 0
        isSettlingFlip = false
    }

    private func handleFlipDragBegan(origin: WorkspaceFlipPhysics.FlipOrigin, wasSplit: Bool) {
        finalizePendingFlipIfNeeded()
        dismissKeyboard()
        flipGeneration &+= 1
        flipDragOrigin = origin
        flipDragWasSplit = wasSplit
        flipDragOffset = 0
        isSettlingFlip = false

        // Pre-mount & link the incoming workspace before the first drag frame so it slides in live.
        switch origin {
        case .code:
            mountedTabs.insert(.threads)
            if selectedTab == .reviews && !wasSplit {
                workQueueStore.selectForCompanionOpen(activeReview: activeReviewContext)
            }
            sidebarState = WorkspaceSidebarPolicy.onFlipToThreads(current: sidebarState)
        case .threads:
            let targetCode = lastCodeTab.isCodeTab ? lastCodeTab : .reviews
            mountedTabs.insert(targetCode)
            sidebarState = WorkspaceSidebarPolicy.onFlipToCode(current: sidebarState)
        }
    }

    private func handleFlipDragChanged(offset: CGFloat) {
        guard flipDragOrigin != nil else { return }
        flipDragOffset = offset
    }

    private func handleFlipDragEnded(
        translationX: CGFloat,
        velocityX: CGFloat,
        origin: WorkspaceFlipPhysics.FlipOrigin,
        wasSplit: Bool,
        containerWidth: CGFloat
    ) {
        let outcome = WorkspaceFlipPhysics.resolveFlipEnd(
            translationX: Double(translationX),
            velocityX: Double(velocityX),
            containerWidth: Double(containerWidth),
            origin: origin,
            isSplit: wasSplit
        )

        let gen = flipGeneration &+ 1
        flipGeneration = gen

        switch outcome {
        case .stay:
            pendingFlipTargetTab = nil
            pendingFlipExitSplitOnly = false
            isSettlingFlip = true
            withAnimation(.spring(response: 0.24, dampingFraction: 0.90)) {
                flipDragOffset = 0
            }
            scheduleFlipSettleCleanup(generation: gen)

        case .flipToThreads:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            mountedTabs.insert(.threads)
            sidebarState = WorkspaceSidebarPolicy.onFlipToThreads(current: sidebarState)
            pendingFlipTargetTab = .threads
            pendingFlipExitSplitOnly = false
            isSettlingFlip = true
            withAnimation(.spring(response: 0.23, dampingFraction: 0.92)) {
                flipDragOffset = -containerWidth
            }
            scheduleFlipSettleCleanup(generation: gen)

        case .flipToCode:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if wasSplit {
                pendingFlipTargetTab = nil
                pendingFlipExitSplitOnly = true
                isSettlingFlip = false
                flipDragOrigin = nil
                flipDragWasSplit = false
                flipDragOffset = 0
                withAnimation(.spring(response: 0.26, dampingFraction: 0.90)) {
                    companionMode = .hidden
                }
                pendingFlipExitSplitOnly = false
                return
            }

            let targetCode = lastCodeTab.isCodeTab ? lastCodeTab : .reviews
            mountedTabs.insert(targetCode)
            autoOpenLinkedReviewIfOverviewEmpty(targetCode: targetCode)
            pendingFlipTargetTab = targetCode
            pendingFlipExitSplitOnly = false
            isSettlingFlip = true
            withAnimation(.spring(response: 0.23, dampingFraction: 0.92)) {
                flipDragOffset = containerWidth
            }
            scheduleFlipSettleCleanup(generation: gen)
        }
    }

    private func handleFlipDragCancelled() {
        guard flipDragOrigin != nil else { return }
        let gen = flipGeneration &+ 1
        flipGeneration = gen
        pendingFlipTargetTab = nil
        pendingFlipExitSplitOnly = false
        isSettlingFlip = true
        withAnimation(.spring(response: 0.24, dampingFraction: 0.90)) {
            flipDragOffset = 0
        }
        scheduleFlipSettleCleanup(generation: gen)
    }

    private func scheduleFlipSettleCleanup(generation: UInt64) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 245_000_000)
            guard flipGeneration == generation else { return }
            if pendingFlipExitSplitOnly {
                companionMode = .hidden
            } else if let target = pendingFlipTargetTab {
                if target.isCodeTab {
                    lastCodeTab = target
                }
                mountedTabs.insert(target)
                companionMode = .hidden
                selectedTab = target
            }
            pendingFlipTargetTab = nil
            pendingFlipExitSplitOnly = false
            flipDragOrigin = nil
            flipDragWasSplit = false
            flipDragOffset = 0
            isSettlingFlip = false
        }
    }

    // MARK: - Unified Navigation & Seamless Flipping

    /// Tapping `Reviews`, `Threads`, or `Files` inside the unified sidebar keeps the sidebar
    /// seamlessly open in place with zero jump or flicker.
    private func selectTabFromSidebar(_ nextTab: RevueWorkspaceTab) {
        finalizePendingFlipIfNeeded()
        if nextTab.isCodeTab {
            lastCodeTab = nextTab
        }
        mountedTabs.insert(nextTab)
        sidebarState = WorkspaceSidebarPolicy.onSidebarTabTapped(
            targetIsThreads: nextTab == .threads,
            current: sidebarState
        )
        if nextTab == .threads {
            companionMode = .hidden
        }
        guard selectedTab != nextTab else { return }
        dismissKeyboard()
        selectedTab = nextTab
    }

    /// 1-tap flip to the Code workspace (`Reviews` or `Files`) from the fixed `[ Review | Threads ]` toggle.
    private func flipToCode() {
        finalizePendingFlipIfNeeded()
        if isLandscapeSplitActive {
            dismissKeyboard()
            withAnimation(.spring(response: 0.26, dampingFraction: 0.90)) {
                companionMode = .hidden
            }
            return
        }
        let targetCode = lastCodeTab.isCodeTab ? lastCodeTab : .reviews
        guard selectedTab != targetCode else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        dismissKeyboard()
        mountedTabs.insert(targetCode)
        sidebarState = WorkspaceSidebarPolicy.onFlipToCode(current: sidebarState)
        autoOpenLinkedReviewIfOverviewEmpty(targetCode: targetCode)
        selectedTab = targetCode
    }

    /// 1-tap flip to the real full-screen Threads workspace from the fixed `[ Review | Threads ]` toggle.
    private func flipToThreads() {
        finalizePendingFlipIfNeeded()
        if isLandscapeSplitActive {
            openFullThreadsFromSplit()
            return
        }
        guard selectedTab != .threads else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        dismissKeyboard()
        if selectedTab == .reviews {
            workQueueStore.selectForCompanionOpen(activeReview: activeReviewContext)
        }
        mountedTabs.insert(.threads)
        sidebarState = WorkspaceSidebarPolicy.onFlipToThreads(current: sidebarState)
        companionMode = .hidden
        selectedTab = .threads
    }

    /// Optional landscape-only (`>= 900 pt`) side-by-side split toggle (`◫`).
    private func toggleLandscapeSplit() {
        finalizePendingFlipIfNeeded()
        guard canLandscapeSplit else {
            // On narrow/portrait viewports, just flip straight to the other workspace.
            if selectedTab == .threads {
                flipToCode()
            } else {
                flipToThreads()
            }
            return
        }
        dismissKeyboard()
        if isLandscapeSplitActive {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.90)) {
                companionMode = .hidden
            }
            return
        }
        if selectedTab == .reviews {
            workQueueStore.selectForCompanionOpen(activeReview: activeReviewContext)
        }
        let targetCode = lastCodeTab.isCodeTab ? lastCodeTab : .reviews
        mountedTabs.insert(targetCode)
        if selectedTab == .threads {
            autoOpenLinkedReviewIfOverviewEmpty(targetCode: targetCode)
        }
        withAnimation(.spring(response: 0.26, dampingFraction: 0.90)) {
            sidebarState = WorkspaceSidebarPolicy.onLandscapeSplitOpened(current: sidebarState)
            selectedTab = targetCode
            companionMode = .split
        }
    }

    private func openFullThreadsFromSplit() {
        finalizePendingFlipIfNeeded()
        dismissKeyboard()
        mountedTabs.insert(.threads)
        sidebarState = WorkspaceSidebarPolicy.onFlipToThreads(current: sidebarState)
        companionMode = .hidden
        selectedTab = .threads
    }

    private func openNewThreadFromCode() {
        finalizePendingFlipIfNeeded()
        let context = (selectedTab == .reviews) ? activeReviewContext : nil
        workQueueStore.prepareNewThread(for: context)
        if isLandscapeSplitActive {
            return
        }
        dismissKeyboard()
        mountedTabs.insert(.threads)
        sidebarState = WorkspaceSidebarPolicy.onFlipToThreads(current: sidebarState)
        companionMode = .hidden
        selectedTab = .threads
    }

    private func quoteInThread(_ quote: String) {
        finalizePendingFlipIfNeeded()
        let context = (selectedTab == .reviews) ? activeReviewContext : nil
        workQueueStore.insertCodeQuote(
            quote,
            activeReview: context,
            isCompanionPresented: isLandscapeSplitActive
        )
        if isLandscapeSplitActive {
            return
        }
        dismissKeyboard()
        mountedTabs.insert(.threads)
        sidebarState = WorkspaceSidebarPolicy.onFlipToThreads(current: sidebarState)
        companionMode = .hidden
        selectedTab = .threads
    }

    /// Opens a review directly from a Thread's blue Review badge without wiping an already-open
    /// review and without popping the Reviews sidebar over the code.
    private func openReviewFromThread(_ reviewID: String) {
        finalizePendingFlipIfNeeded()
        dismissKeyboard()
        requestedReviewID = reviewID
        mountedTabs.insert(.reviews)
        lastCodeTab = .reviews
        sidebarState = WorkspaceSidebarPolicy.onOpenReviewFromThread(current: sidebarState)
        companionMode = .hidden
        selectedTab = .reviews
    }

    /// Opens a review from Files or from inside the Landscape Split pane while preserving split.
    private func openReviewKeepingSplit(_ reviewID: String) {
        finalizePendingFlipIfNeeded()
        requestedReviewID = reviewID
        mountedTabs.insert(.reviews)
        lastCodeTab = .reviews
        if isLandscapeSplitActive {
            sidebarState = WorkspaceSidebarPolicy.onOpenReviewFromThread(current: sidebarState)
        }
        selectedTab = .reviews
    }

    /// When flipping from a Thread that already has commits to Reviews while no review is open yet,
    /// jump straight into that thread's diff instead of landing on an empty overview.
    private func autoOpenLinkedReviewIfOverviewEmpty(targetCode: RevueWorkspaceTab) {
        guard targetCode == .reviews,
              activeReviewContext == nil,
              let sess = workQueueStore.selectedSession,
              sess.canOpenReview,
              let revID = sess.reviewId,
              !revID.isEmpty else {
            return
        }
        requestedReviewID = revID
        sidebarState = WorkspaceSidebarPolicy.onOpenReviewFromThread(current: sidebarState)
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}
