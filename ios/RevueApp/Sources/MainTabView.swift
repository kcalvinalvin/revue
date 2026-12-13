import RevueCore
import SwiftUI
import UIKit

@MainActor
struct MainTabView: View {
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: RevueWorkspaceTab = .reviews
    @State private var lastCodeTab: RevueWorkspaceTab = .reviews
    // Keep visited workspaces mounted to preserve reader position and drafts.
    @State private var mountedTabs: Set<RevueWorkspaceTab> = [.reviews]
    @State private var isSidebarVisible: Bool = true
    @State private var serverURL: String
    @State private var queueBadgeCount: Int
    @State private var reviewsRefreshTick: Int = 0
    @State private var requestedReviewID: String? = nil

    init() {
        let initialURL = UserDefaults.standard.string(forKey: RevueAPIClient.serverURLDefaultsKey) ?? RevueAPIClient.defaultServerURL
        _serverURL = State(initialValue: initialURL)
        let cachedBadge = LocalSnapshotCache.shared.loadWorkSessions(for: initialURL)
            .map { WorkSessionQueueHelper.activeBadgeCount(from: $0.sessions) } ?? 0
        _queueBadgeCount = State(initialValue: cachedBadge)
    }

    var body: some View {
        ZStack {
            ForEach(RevueWorkspaceTab.allCases) { tab in
                if mountedTabs.contains(tab) {
                    workspace(tab)
                        .opacity(selectedTab == tab ? 1 : 0)
                        .allowsHitTesting(selectedTab == tab)
                        .accessibilityHidden(selectedTab != tab)
                        .zIndex(selectedTab == tab ? 1 : 0)
                }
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
            queueBadgeCount = LocalSnapshotCache.shared.loadWorkSessions(for: newURL)
                .map { WorkSessionQueueHelper.activeBadgeCount(from: $0.sessions) } ?? 0
        }
        .task(id: "\(serverURL):\(scenePhase == .active):\(selectedTab.rawValue)") {
            guard scenePhase == .active, selectedTab != .threads else { return }
            let initialOK = await refreshQueueBadge()
            var consecutiveFailures = initialOK ? 0 : 1
            while !Task.isCancelled && queueBadgeCount > 0 {
                let delayNs = PollBackoffPolicy.delayNanoseconds(
                    baseNs: 5_000_000_000,
                    consecutiveFailures: consecutiveFailures,
                    maxNs: 30_000_000_000
                )
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, scenePhase == .active, selectedTab != .threads else {
                    break
                }
                if queueBadgeCount > 0 {
                    let ok = await refreshQueueBadge()
                    consecutiveFailures = ok ? 0 : (consecutiveFailures + 1)
                }
            }
        }
    }

    @ViewBuilder
    private func workspace(_ tab: RevueWorkspaceTab) -> some View {
        switch tab {
        case .reviews:
            InboxView(
                serverURL: $serverURL,
                requestedReviewID: $requestedReviewID,
                isSidebarVisible: $isSidebarVisible,
                queueBadgeCount: queueBadgeCount,
                onSelectTab: selectTab,
                isTabActive: selectedTab == .reviews,
                refreshTick: reviewsRefreshTick
            )
        case .files:
            FilesTabView(
                serverURL: $serverURL,
                isSidebarVisible: $isSidebarVisible,
                queueBadgeCount: queueBadgeCount,
                onSelectTab: selectTab,
                isTabActive: selectedTab == .files,
                onOpenReviewById: openReview
            )
        case .threads:
            WorkQueueTabView(
                serverURL: $serverURL,
                activeBadgeCount: $queueBadgeCount,
                isSidebarVisible: $isSidebarVisible,
                returnCodeTab: lastCodeTab,
                onSelectTab: selectTab,
                isTabActive: selectedTab == .threads,
                onOpenReviewById: openReview
            )
        }
    }

    private func openReview(_ reviewID: String) {
        requestedReviewID = reviewID
        selectTab(.reviews)
    }

    private func selectTab(_ nextTab: RevueWorkspaceTab) {
        if nextTab.isCodeTab {
            lastCodeTab = nextTab
        }
        guard selectedTab != nextTab else { return }
        mountedTabs.insert(nextTab)
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        selectedTab = nextTab
    }

    @discardableResult
    private func refreshQueueBadge() async -> Bool {
        let requestedURL = serverURL
        let client = RevueAPIClient(baseURLString: requestedURL)
        if let res = try? await client.listWorkSessions() {
            guard !Task.isCancelled, serverURL == requestedURL else { return false }
            LocalSnapshotCache.shared.saveWorkSessions(res, for: requestedURL)
            let nextCount = WorkSessionQueueHelper.activeBadgeCount(from: res.sessions)
            if queueBadgeCount != nextCount {
                queueBadgeCount = nextCount
            }
            return true
        }
        return false
    }
}
