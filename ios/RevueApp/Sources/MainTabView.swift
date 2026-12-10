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
    @State private var queueRefreshTick: Int = 0
    @State private var pendingReviewTarget: SelectedReviewTarget?
    @State private var openReviewError: String?

    var body: some View {
        TabView(selection: $selectedTab) {
            InboxView(serverURL: $serverURL, refreshTick: reviewsRefreshTick)
                .tabItem {
                    Label("Reviews", systemImage: "doc.text.magnifyingglass")
                }
                .tag(RootTab.reviews)

            WorkQueueTabView(
                serverURL: $serverURL,
                activeBadgeCount: $queueBadgeCount,
                tabActivationTick: queueRefreshTick,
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
            switch newTab {
            case .reviews:
                reviewsRefreshTick += 1
            case .queue:
                queueRefreshTick += 1
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task { await refreshQueueBadge() }
            }
        }
        .task(id: serverURL) {
            await refreshQueueBadge()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { break }
                if selectedTab == .reviews && queueBadgeCount > 0 {
                    await refreshQueueBadge()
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
                Task { await refreshQueueBadge() }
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

    private func refreshQueueBadge() async {
        let client = RevueAPIClient(baseURLString: serverURL)
        if let res = try? await client.listWorkSessions() {
            queueBadgeCount = WorkSessionQueueHelper.activeBadgeCount(from: res.sessions)
        }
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
