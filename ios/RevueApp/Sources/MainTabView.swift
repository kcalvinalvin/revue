import RevueCore
import SwiftUI
import UIKit

@MainActor
struct MainTabView: View {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var workQueueStore: WorkQueueStore

    @State private var selectedTab: RevueWorkspaceTab = .reviews
    @State private var lastCodeTab: RevueWorkspaceTab = .reviews
    // Keep visited workspaces mounted to preserve reader position and drafts.
    @State private var mountedTabs: Set<RevueWorkspaceTab> = [.reviews]
    @State private var isSidebarVisible: Bool = true
    @State private var serverURL: String
    @State private var reviewsRefreshTick: Int = 0
    @State private var requestedReviewID: String? = nil

    // Option 1 Companion Thread Drawer / Split Pane state
    @State private var companionMode: CompanionThreadMode = .hidden
    @State private var companionSplitWidth: CGFloat? = nil
    @State private var activeReviewContext: ReviewContextSnapshot? = nil
    @State private var isReviewReaderVisible: Bool = false
    @State private var viewportWidth: CGFloat = 756

    init() {
        let initialURL = UserDefaults.standard.string(forKey: RevueAPIClient.serverURLDefaultsKey) ?? RevueAPIClient.defaultServerURL
        _serverURL = State(initialValue: initialURL)
        _workQueueStore = StateObject(wrappedValue: WorkQueueStore(initialURL: initialURL))
    }

    private var hasLinkedThreadForActiveReview: Bool {
        guard selectedTab == .reviews, let activeReviewContext else { return false }
        return workQueueStore.preferredLinkedSession(for: activeReviewContext) != nil
    }

    private var isThreadSurfaceActivelyVisible: Bool {
        selectedTab == .threads || (selectedTab.isCodeTab && companionMode.isExpandedSurface)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                CompanionThreadHost(
                    store: workQueueStore,
                    mode: $companionMode,
                    preferredSplitWidth: $companionSplitWidth,
                    isCodeTabActive: selectedTab.isCodeTab,
                    isCodeSidebarVisible: isSidebarVisible,
                    isReviewReaderVisible: selectedTab == .reviews && isReviewReaderVisible,
                    activeReviewContext: selectedTab == .reviews ? activeReviewContext : nil,
                    onOpenFullThreads: openFullThreadsFromCompanion,
                    onOpenReviewById: openReviewKeepingCompanion,
                    onSplitOpened: {
                        if isSidebarVisible {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isSidebarVisible = false
                            }
                        }
                    }
                ) {
                    ZStack {
                        ForEach(RevueWorkspaceTab.codeTabs) { tab in
                            if mountedTabs.contains(tab) {
                                codeWorkspace(tab)
                                    .opacity(selectedTab == tab ? 1 : 0)
                                    .allowsHitTesting(selectedTab == tab)
                                    .accessibilityHidden(selectedTab != tab)
                                    .zIndex(selectedTab == tab ? 1 : 0)
                            }
                        }
                    }
                }
                .opacity(selectedTab.isCodeTab ? 1 : 0)
                .allowsHitTesting(selectedTab.isCodeTab)
                .accessibilityHidden(!selectedTab.isCodeTab)
                .zIndex(selectedTab.isCodeTab ? 1 : 0)

                if mountedTabs.contains(.threads) {
                    WorkQueueTabView(
                        store: workQueueStore,
                        isSidebarVisible: $isSidebarVisible,
                        returnCodeTab: lastCodeTab,
                        onSelectTab: selectTab,
                        onDockOverCode: dockThreadOverCode,
                        isTabActive: selectedTab == .threads,
                        onOpenReviewById: openReviewFromThread
                    )
                    .opacity(selectedTab == .threads ? 1 : 0)
                    .allowsHitTesting(selectedTab == .threads)
                    .accessibilityHidden(selectedTab != .threads)
                    .zIndex(selectedTab == .threads ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    private func codeWorkspace(_ tab: RevueWorkspaceTab) -> some View {
        switch tab {
        case .reviews:
            InboxView(
                serverURL: $serverURL,
                requestedReviewID: $requestedReviewID,
                isSidebarVisible: $isSidebarVisible,
                queueBadgeCount: workQueueStore.activeBadgeCount,
                companionMode: companionMode,
                hasLinkedThreadForActiveReview: hasLinkedThreadForActiveReview,
                hasUnsentThreadDraft: workQueueStore.hasUnsentDraftForCurrentSelection,
                onSelectTab: selectTab,
                onToggleCompanionThread: toggleCompanionThread,
                onOpenNewCompanionThread: openNewCompanionThread,
                onQuoteInThread: quoteInCompanionThread,
                onActiveReviewContextChanged: { snapshot, readerVisible in
                    activeReviewContext = snapshot
                    isReviewReaderVisible = readerVisible
                },
                isTabActive: selectedTab == .reviews,
                refreshTick: reviewsRefreshTick
            )
        case .files:
            FilesTabView(
                serverURL: $serverURL,
                isSidebarVisible: $isSidebarVisible,
                queueBadgeCount: workQueueStore.activeBadgeCount,
                companionMode: companionMode,
                hasUnsentThreadDraft: workQueueStore.hasUnsentDraftForCurrentSelection,
                onSelectTab: selectTab,
                onToggleCompanionThread: toggleCompanionThread,
                onOpenNewCompanionThread: openNewCompanionThread,
                isTabActive: selectedTab == .files,
                onOpenReviewById: openReviewKeepingCompanion
            )
        case .threads:
            EmptyView()
        }
    }

    // MARK: - Companion Thread & Tab Coordination

    private func toggleCompanionThread() {
        if companionMode.isExpandedSurface {
            dismissKeyboard()
            withAnimation(.spring(response: 0.26, dampingFraction: 0.90)) {
                companionMode = .hidden
            }
            return
        }
        if !companionMode.isPresented {
            let context = (selectedTab == .reviews) ? activeReviewContext : nil
            workQueueStore.selectForCompanionOpen(activeReview: context)
        }
        openCompanionDrawer()
    }

    private func openNewCompanionThread() {
        let context = (selectedTab == .reviews) ? activeReviewContext : nil
        workQueueStore.prepareNewThread(for: context)
        openCompanionDrawer()
    }

    private func quoteInCompanionThread(_ quote: String) {
        let context = (selectedTab == .reviews) ? activeReviewContext : nil
        workQueueStore.insertCodeQuote(
            quote,
            activeReview: context,
            isCompanionPresented: companionMode.isPresented
        )
        openCompanionDrawer()
    }

    private func openCompanionDrawer() {
        let nextMode = CompanionThreadLayout.defaultOpenMode(forWidth: Double(viewportWidth))
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            if isSidebarVisible {
                isSidebarVisible = false
            }
            companionMode = nextMode
        }
    }

    private func openFullThreadsFromCompanion() {
        dismissKeyboard()
        companionMode = .hidden
        selectTab(.threads)
    }

    private func dockThreadOverCode() {
        dismissKeyboard()
        let nextMode = CompanionThreadLayout.defaultOpenMode(forWidth: Double(viewportWidth))
        let targetTab = lastCodeTab.isCodeTab ? lastCodeTab : .reviews
        mountedTabs.insert(targetTab)
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            isSidebarVisible = false
            selectedTab = targetTab
            companionMode = nextMode
        }
    }

    /// Opens a review from the full-screen `Threads` tab without wiping an already-open review
    /// and without popping the Reviews sidebar over the code. Docks the active thread as a
    /// side-by-side split pane in landscape or a 1-tap restore mini-pill in portrait.
    private func openReviewFromThread(_ reviewID: String) {
        dismissKeyboard()
        requestedReviewID = reviewID
        mountedTabs.insert(.reviews)
        lastCodeTab = .reviews
        let nextCompanion: CompanionThreadMode = CompanionThreadLayout.isSplitLayout(forWidth: Double(viewportWidth))
            ? .split
            : .minimized
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            isSidebarVisible = false
            selectedTab = .reviews
            companionMode = nextCompanion
        }
    }

    /// Opens a review from Files or from inside the Companion Drawer while preserving
    /// whatever Companion Drawer state the user currently has open.
    private func openReviewKeepingCompanion(_ reviewID: String) {
        requestedReviewID = reviewID
        selectTab(.reviews)
    }

    private func selectTab(_ nextTab: RevueWorkspaceTab) {
        if nextTab.isCodeTab {
            lastCodeTab = nextTab
        }
        guard selectedTab != nextTab else { return }
        mountedTabs.insert(nextTab)
        dismissKeyboard()
        selectedTab = nextTab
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
