import RevueCore
import SwiftUI

/// Root tab shell giving Revue three cohesive T3-Code-style split-pane workspaces:
/// 1. Reviews — split-pane Review Queue sidebar + live code review reader
/// 2. Files — split-pane server directory & file browser with native code/Markdown/image viewing and one-tap Git project review
/// 3. Queue — split-pane Work Queue for starting/queuing new feature sessions
@MainActor
struct MainTabView: View {
    private enum RootTab: Hashable {
        case reviews
        case files
        case queue
    }

    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: RootTab = .reviews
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
        TabView(selection: $selectedTab) {
            InboxView(
                serverURL: $serverURL,
                requestedReviewID: $requestedReviewID,
                isTabActive: selectedTab == .reviews,
                refreshTick: reviewsRefreshTick
            )
            .tabItem {
                Label("Reviews", systemImage: "doc.text.magnifyingglass")
            }
            .tag(RootTab.reviews)

            FilesTabView(
                serverURL: $serverURL,
                isTabActive: selectedTab == .files,
                onOpenReviewById: { reviewID in
                    requestedReviewID = reviewID
                    selectedTab = .reviews
                }
            )
            .tabItem {
                Label("Files", systemImage: "folder.fill")
            }
            .tag(RootTab.files)

            WorkQueueTabView(
                serverURL: $serverURL,
                activeBadgeCount: $queueBadgeCount,
                isTabActive: selectedTab == .queue,
                onOpenReviewById: { reviewID in
                    requestedReviewID = reviewID
                    selectedTab = .reviews
                }
            )
            .tabItem {
                Label("Queue", systemImage: "square.stack.3d.up.fill")
            }
            .badge(queueBadgeCount)
            .tag(RootTab.queue)
        }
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
        .task(id: "\(serverURL):\(scenePhase == .active):\(selectedTab == .reviews)") {
            guard scenePhase == .active, selectedTab == .reviews else { return }
            let initialOK = await refreshQueueBadge()
            var consecutiveFailures = initialOK ? 0 : 1
            while !Task.isCancelled && queueBadgeCount > 0 {
                let delayNs = PollBackoffPolicy.delayNanoseconds(
                    baseNs: 5_000_000_000,
                    consecutiveFailures: consecutiveFailures,
                    maxNs: 30_000_000_000
                )
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, scenePhase == .active, selectedTab == .reviews else {
                    break
                }
                if queueBadgeCount > 0 {
                    let ok = await refreshQueueBadge()
                    consecutiveFailures = ok ? 0 : (consecutiveFailures + 1)
                }
            }
        }
    }

    @discardableResult
    private func refreshQueueBadge() async -> Bool {
        let requestedURL = serverURL
        let client = RevueAPIClient(baseURLString: requestedURL)
        if let res = try? await client.listWorkSessions() {
            LocalSnapshotCache.shared.saveWorkSessions(res, for: requestedURL)
            guard serverURL == requestedURL else { return false }
            let nextCount = WorkSessionQueueHelper.activeBadgeCount(from: res.sessions)
            if queueBadgeCount != nextCount {
                queueBadgeCount = nextCount
            }
            return true
        }
        return false
    }
}
