import RevueCore
import SwiftUI

/// Root tab shell giving Revue two top-level views on the main screen:
/// 1. Reviews — live branches & local repos inbox
/// 2. Queue — T3-Code-style Work Queue for starting/queuing new features without an existing branch
@MainActor
struct MainTabView: View {
    private enum RootTab: Hashable {
        case reviews
        case queue
    }

    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: RootTab = .reviews
    @State private var serverURL: String = UserDefaults.standard.string(forKey: RevueAPIClient.serverURLDefaultsKey) ?? RevueAPIClient.defaultServerURL
    @State private var queueBadgeCount: Int = 0
    @State private var reviewsRefreshTick: Int = 0
    @State private var pendingReviewTarget: SelectedReviewTarget?
    @State private var isInboxReviewOpen: Bool = false
    @State private var openReviewError: String?

    private var isAnyReviewCoverOpen: Bool {
        pendingReviewTarget != nil || isInboxReviewOpen
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            InboxView(
                serverURL: $serverURL,
                refreshTick: reviewsRefreshTick,
                onReviewOpenChanged: { isOpen in
                    isInboxReviewOpen = isOpen
                }
            )
                .tabItem {
                    Label("Reviews", systemImage: "doc.text.magnifyingglass")
                }
                .tag(RootTab.reviews)

            WorkQueueTabView(
                serverURL: $serverURL,
                activeBadgeCount: $queueBadgeCount,
                isTabActive: selectedTab == .queue && !isAnyReviewCoverOpen,
                onOpenReviewById: { reviewID in
                    openReview(reviewId: reviewID)
                }
            )
            .tabItem {
                Label("Queue", systemImage: "square.stack.3d.up.fill")
            }
            .badge(queueBadgeCount)
            .tag(RootTab.queue)
        }
        .tint(.cyan)
        .preferredColorScheme(.dark)
        .onChange(of: selectedTab) { _, newTab in
            if newTab == .reviews {
                reviewsRefreshTick += 1
            }
        }
        .task(id: "\(serverURL):\(scenePhase == .active):\(selectedTab == .reviews):\(!isAnyReviewCoverOpen)") {
            guard scenePhase == .active, !isAnyReviewCoverOpen, selectedTab == .reviews else { return }
            let initialOK = await refreshQueueBadge()
            var consecutiveFailures = initialOK ? 0 : 1
            while !Task.isCancelled && queueBadgeCount > 0 {
                let delayNs = PollBackoffPolicy.delayNanoseconds(
                    baseNs: 5_000_000_000,
                    consecutiveFailures: consecutiveFailures,
                    maxNs: 30_000_000_000
                )
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, scenePhase == .active, selectedTab == .reviews, !isAnyReviewCoverOpen else {
                    break
                }
                if queueBadgeCount > 0 {
                    let ok = await refreshQueueBadge()
                    consecutiveFailures = ok ? 0 : (consecutiveFailures + 1)
                }
            }
        }
        .fullScreenCover(item: $pendingReviewTarget) { target in
            ReviewReaderCover(
                target: target,
                serverURL: serverURL,
                restoreCommitSha: nil,
                restoreQuestionId: nil
            ) {
                ReviewSessionStore.clear()
                pendingReviewTarget = nil
                reviewsRefreshTick += 1
            }
            .ignoresSafeArea()
        }
        .alert(
            "Unable to Open Branch",
            isPresented: Binding(
                get: { openReviewError != nil },
                set: { if !$0 { openReviewError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { openReviewError = nil }
        } message: {
            Text(openReviewError ?? "")
        }
    }

    @discardableResult
    private func refreshQueueBadge() async -> Bool {
        let client = RevueAPIClient(baseURLString: serverURL)
        if let res = try? await client.listWorkSessions() {
            let nextCount = WorkSessionQueueHelper.activeBadgeCount(from: res.sessions)
            if queueBadgeCount != nextCount {
                queueBadgeCount = nextCount
            }
            return true
        }
        return false
    }

    private func openReview(reviewId: String) {
        let client = RevueAPIClient(baseURLString: serverURL)
        Task {
            do {
                let list = try await client.listReviews()
                if let match = list.first(where: { $0.id == reviewId }) {
                    pendingReviewTarget = .live(match)
                } else {
                    openReviewError = "Review branch \(reviewId) is not registered yet. Wait for the worktree to initialize and try again."
                }
            } catch {
                openReviewError = error.localizedDescription
            }
        }
    }
}
