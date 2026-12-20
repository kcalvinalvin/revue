import RevueCore
import SwiftUI
import UIKit

/// T3-Code-inspired split-pane Work Queue & Feature Sessions tab backed by the shared
/// `WorkQueueStore` (so threads, selection, and unsent drafts stay 100% synced with
/// the Companion Thread Drawer / Split Pane over Reviews & Files).
@MainActor
struct WorkQueueTabView: View {
    @ObservedObject var store: WorkQueueStore
    @Binding var isSidebarVisible: Bool
    var returnCodeTab: RevueWorkspaceTab = .reviews
    var activeReviewID: String? = nil
    var canLandscapeSplit: Bool = false
    var isLandscapeSplit: Bool = false
    var isCompactFlipToggle: Bool = false
    let onSelectTabFromSidebar: @MainActor (RevueWorkspaceTab) -> Void
    let onFlipToCode: @MainActor () -> Void
    let onFlipToThreads: @MainActor () -> Void
    let onToggleLandscapeSplit: @MainActor () -> Void
    var isTabActive: Bool = true
    let onOpenReviewById: @MainActor (String) -> Void

    @Environment(\.scenePhase) private var scenePhase

    // Sidebar filter & search state (local to full-screen Threads sidebar)
    @State private var selectedFilter: WorkSessionFilter = .all
    @State private var selectedRepoPathFilter: String? = nil
    @State private var selectedBackendFilter: String? = nil
    @State private var isSearchVisible: Bool = false
    @State private var searchText: String = ""
    @State private var isWorkingDrawerExpanded: Bool = false

    // Sheets & confirmations
    @State private var showRepoPickerSheet: Bool = false
    @State private var showBranchOptionsSheet: Bool = false
    @State private var editingQueuedSession: WorkSession? = nil
    @State private var pendingDeleteSession: WorkSession? = nil

    @FocusState private var isSearchFocused: Bool

    private var filteredSessions: [WorkSession] {
        WorkSessionQueueHelper.filtered(
            store.sessions,
            filter: selectedFilter,
            repoPath: selectedRepoPathFilter,
            backend: selectedBackendFilter,
            searchQuery: searchText
        )
    }

    private var runningSessions: [WorkSession] {
        WorkSessionQueueHelper.sortedRecentSessions(
            from: WorkSessionQueueHelper.runningSessions(from: filteredSessions)
        )
    }

    private var orderedQueuedSessions: [WorkSession] {
        WorkSessionQueueHelper.orderedQueuedSessions(from: filteredSessions)
    }

    private var readySessions: [WorkSession] {
        WorkSessionQueueHelper.readySessions(from: filteredSessions)
    }

    private var settledSessions: [WorkSession] {
        WorkSessionQueueHelper.settledSessions(from: filteredSessions)
    }

    private struct RepoFilterOption: Identifiable, Hashable {
        let path: String
        let displayName: String
        var id: String { path }
    }

    private var repoFilterOptions: [RepoFilterOption] {
        var seen = Set<String>()
        var result: [RepoFilterOption] = []
        for sess in store.sessions {
            if !sess.repoPath.isEmpty && seen.insert(sess.repoPath).inserted {
                result.append(RepoFilterOption(path: sess.repoPath, displayName: sess.repoDisplayName))
            }
        }
        for repo in store.repos {
            if !repo.path.isEmpty && seen.insert(repo.path).inserted {
                result.append(RepoFilterOption(path: repo.path, displayName: repo.displayName))
            }
        }
        return result.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var selectedRepoFilterLabel: String {
        guard let path = selectedRepoPathFilter else { return "All repos" }
        if let match = repoFilterOptions.first(where: { $0.path == path }) {
            return match.displayName
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private var selectedBackendFilterLabel: String {
        guard let backend = selectedBackendFilter else { return "All agents" }
        return WorkSessionQueueHelper.shortBackendLabel(for: backend)
    }

    private var selectedPrimaryFilterLabel: String {
        switch (selectedFilter, selectedBackendFilter) {
        case (.all, nil):
            return "All agents"
        case (.all, _):
            return selectedBackendFilterLabel
        case (_, nil):
            return selectedFilter.title
        case (_, _):
            return "\(selectedFilter.title) · \(selectedBackendFilterLabel)"
        }
    }

    private func sidebarFilterMenuTitle(for filter: WorkSessionFilter) -> String {
        switch filter {
        case .all:
            return "All Threads"
        case .active:
            return store.totalWorkingCount > 0 ? "Active & Queued (\(store.totalWorkingCount))" : "Active & Queued"
        case .ready:
            return store.totalReadyCount > 0 ? "Ready for Review (\(store.totalReadyCount))" : "Ready for Review"
        case .settled:
            return "Settled"
        }
    }

    private var shouldShowUnsentRow: Bool {
        switch selectedFilter {
        case .all:
            return store.selection == .newThread || !store.trimmedDraftPrompt.isEmpty
        case .active:
            return !store.trimmedDraftPrompt.isEmpty
        case .ready, .settled:
            return false
        }
    }

    // MARK: - Body

    var body: some View {
        splitShell
            .tint(T3QueuePalette.accentBlue)
            .preferredColorScheme(.dark)
            .sheet(isPresented: $showRepoPickerSheet) {
                repoPickerSheetContent
            }
            .sheet(isPresented: $showBranchOptionsSheet) {
                branchOptionsSheetContent
            }
            .sheet(item: $editingQueuedSession) { sess in
                queuedEditSheetContent(sess)
            }
            .confirmationDialog(
                "Delete Session?",
                isPresented: Binding(
                    get: { pendingDeleteSession != nil },
                    set: { if !$0 { pendingDeleteSession = nil } }
                ),
                titleVisibility: .visible
            ) {
                deleteConfirmationButtons
            } message: {
                Text("Removing the worktree also unregisters the branch from Reviews. Keeping the git branch preserves its commits in your repository.")
            }
            .task(id: "\(store.serverURL):\(isTabActive && scenePhase == .active)") {
                guard isTabActive && scenePhase == .active else { return }
                await store.refreshAll(silent: store.hasLoadedInitialData)
            }
            .onChange(of: isTabActive) { _, active in
                if !active {
                    isSearchFocused = false
                }
            }
    }

    private var splitShell: some View {
        T3SplitSidebarShell(
            isSidebarVisible: $isSidebarVisible,
            isTabActive: isTabActive,
            allowsEdgeOpen: true,
            onSidebarClosed: {
                isSearchFocused = false
            }
        ) { collapseAfterSelect in
            sidebarPane(collapseAfterSelect: collapseAfterSelect)
        } detail: {
            rightPane
        }
    }

    // MARK: - Left Sidebar

    private func sidebarPane(collapseAfterSelect: Bool) -> some View {
        VStack(spacing: 0) {
            T3UnifiedSidebarHeader(
                selectedTab: .threads,
                isLoading: store.isLoading && (!store.sessions.isEmpty || !store.repos.isEmpty),
                threadsBadgeCount: store.activeBadgeCount,
                hasUnsentThreadDraft: store.hasUnsentDraftForCurrentSelection,
                onTapBrand: {
                    store.selectManually(.newThread, forReviewID: activeReviewID ?? "__none__")
                },
                onSelectTab: onSelectTabFromSidebar
            ) {
                T3CircleIconButton(
                    systemImage: isSearchVisible ? "xmark" : "magnifyingglass",
                    size: 30,
                    isActive: isSearchVisible || !searchText.isEmpty
                ) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if isSearchVisible {
                            isSearchVisible = false
                            searchText = ""
                            isSearchFocused = false
                        } else {
                            isSearchVisible = true
                            isSearchFocused = true
                        }
                    }
                }
                .accessibilityLabel("Search Threads")

                T3CircleIconButton(
                    systemImage: "square.and.pencil",
                    size: 30,
                    isActive: store.selection == .newThread
                ) {
                    store.selectManually(.newThread, forReviewID: activeReviewID ?? "__none__")
                    if collapseAfterSelect {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isSidebarVisible = false
                        }
                    }
                }
                .accessibilityLabel("New Thread")
                .accessibilityIdentifier("revue.workQueue.newButton")
            }

            Spacer()
                .frame(height: 8)

            if isSearchVisible || !searchText.isEmpty {
                sidebarSearchBar
            }

            sidebarFilterPills

            if store.queuePaused {
                sidebarPausedStrip
            }

            if let errorMessage = store.errorMessage, !errorMessage.isEmpty {
                sidebarErrorStrip(errorMessage)
            }

            sidebarThreadList(collapseAfterSelect: collapseAfterSelect)
                .clipped()

            sidebarBottomDock
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3QueuePalette.sidebarBackground.ignoresSafeArea())
    }

    private var sidebarSearchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(T3QueuePalette.textTertiary)
            TextField("Filter by repo, branch, or prompt", text: $searchText)
                .focused($isSearchFocused)
                .font(.system(size: 13.5))
                .foregroundStyle(T3QueuePalette.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(T3QueuePalette.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(T3QueuePalette.secondarySurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 9)
    }

    private var sidebarFilterPills: some View {
        HStack(spacing: 7) {
            Menu {
                Section("Status") {
                    ForEach(WorkSessionFilter.allCases) { filter in
                        Button {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                selectedFilter = filter
                            }
                        } label: {
                            let title = sidebarFilterMenuTitle(for: filter)
                            if selectedFilter == filter {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
                Section("Agent") {
                    Button {
                        selectedBackendFilter = nil
                    } label: {
                        if selectedBackendFilter == nil {
                            Label("All agents", systemImage: "checkmark")
                        } else {
                            Text("All agents")
                        }
                    }
                    ForEach(store.backendChoices) { backend in
                        Button {
                            selectedBackendFilter = backend.id
                        } label: {
                            if selectedBackendFilter == backend.id {
                                Label(backend.name, systemImage: "checkmark")
                            } else {
                                Text(backend.name)
                            }
                        }
                    }
                }
                Divider()
                Button {
                    store.toggleQueuePause()
                } label: {
                    Label(
                        store.queuePaused ? "Resume Queue Auto-Drain" : "Pause Queue Auto-Drain",
                        systemImage: store.queuePaused ? "play.fill" : "pause.fill"
                    )
                }
                Button {
                    Task { await store.refreshAll(forceRefreshBackends: true) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            } label: {
                T3FilterChipLabel(
                    title: selectedPrimaryFilterLabel,
                    isFiltered: selectedFilter != .all || selectedBackendFilter != nil
                )
            }
            .layoutPriority(1)

            Menu {
                Button {
                    selectedRepoPathFilter = nil
                } label: {
                    if selectedRepoPathFilter == nil {
                        Label("All repos", systemImage: "checkmark")
                    } else {
                        Text("All repos")
                    }
                }
                if !repoFilterOptions.isEmpty {
                    Divider()
                    ForEach(repoFilterOptions) { opt in
                        Button {
                            selectedRepoPathFilter = opt.path
                        } label: {
                            if selectedRepoPathFilter == opt.path {
                                Label(opt.displayName, systemImage: "checkmark")
                            } else {
                                Text(opt.displayName)
                            }
                        }
                    }
                }
            } label: {
                T3FilterChipLabel(
                    title: selectedRepoFilterLabel,
                    isFiltered: selectedRepoPathFilter != nil
                )
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var sidebarPausedStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(T3QueuePalette.queuedAmber)
            Text("Auto-drain paused")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(T3QueuePalette.queuedAmber)
            Spacer()
            Button("Resume") {
                store.toggleQueuePause()
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(T3QueuePalette.queuedAmber)
            .disabled(store.isTogglingPause)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(T3QueuePalette.queuedAmber.opacity(0.11))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func sidebarErrorStrip(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(T3QueuePalette.errorRed)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(T3QueuePalette.errorRed)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                store.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(T3QueuePalette.errorRed.opacity(0.11))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func sidebarThreadList(collapseAfterSelect: Bool) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if shouldShowUnsentRow {
                    sidebarSectionLabel("Unsent")
                    unsentDraftRow(collapseAfterSelect: collapseAfterSelect)
                }

                if store.isLoading && store.sessions.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading threads...")
                            .font(.system(size: 13))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                } else if filteredSessions.isEmpty {
                    sidebarEmptyState
                } else {
                    sidebarSessionGroups(collapseAfterSelect: collapseAfterSelect)
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await store.refreshAll(forceRefreshBackends: true)
        }
    }

    @ViewBuilder
    private func sidebarSessionGroups(collapseAfterSelect: Bool) -> some View {
        let hasWorkingGroups = !runningSessions.isEmpty || !orderedQueuedSessions.isEmpty
        let hasHistoryGroups = !readySessions.isEmpty || !settledSessions.isEmpty

        if !runningSessions.isEmpty {
            if selectedFilter == .all && (hasHistoryGroups || !orderedQueuedSessions.isEmpty) {
                sidebarSectionLabel("Working")
            }
            ForEach(runningSessions) { sess in
                sidebarSessionRow(sess, queueIndex: nil, collapseAfterSelect: collapseAfterSelect)
            }
        }

        if !orderedQueuedSessions.isEmpty {
            sidebarSectionLabel(store.queuePaused ? "Queued · Paused" : "Up Next")
            ForEach(Array(orderedQueuedSessions.enumerated()), id: \.element.id) { idx, sess in
                sidebarSessionRow(sess, queueIndex: idx, collapseAfterSelect: collapseAfterSelect)
            }
        }

        if !readySessions.isEmpty {
            if selectedFilter == .all && hasWorkingGroups {
                sidebarSectionLabel("Recent")
            }
            ForEach(readySessions) { sess in
                sidebarSessionRow(sess, queueIndex: nil, collapseAfterSelect: collapseAfterSelect)
            }
        }

        if !settledSessions.isEmpty {
            if selectedFilter == .settled {
                sidebarSectionLabel("Settled")
            }
            ForEach(settledSessions) { sess in
                sidebarSessionRow(sess, queueIndex: nil, collapseAfterSelect: collapseAfterSelect)
            }
        }
    }

    private func sidebarSectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(T3QueuePalette.textSecondary)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }

    private func unsentDraftRow(collapseAfterSelect: Bool) -> some View {
        let isSelected = (store.selection == .newThread)
        let repoName = store.draftSelectedRepo?.displayName ?? "Revue"
        let repoKey = store.draftSelectedRepo?.path ?? "new-thread"
        let title = store.trimmedDraftPrompt.isEmpty ? "New thread" : store.trimmedDraftPrompt

        return Button {
            store.selectManually(.newThread, forReviewID: activeReviewID ?? "__none__")
            if collapseAfterSelect {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isSidebarVisible = false
                }
            }
        } label: {
            HStack(alignment: .top, spacing: 9) {
                T3RepoMonogramBadge(name: repoName, colorKey: repoKey, size: 20)
                    .padding(.top, 1)

                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Draft")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(T3QueuePalette.textPrimary)
                .padding(.top, 1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? T3QueuePalette.elevatedSurface : Color.clear)
            )
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("revue.workQueue.quickAddCard")
    }

    private func sidebarSessionRow(
        _ sess: WorkSession,
        queueIndex: Int?,
        collapseAfterSelect: Bool
    ) -> some View {
        let isSelected = (store.selection == .session(sess.id))
        let timestamp = WorkSessionQueueHelper.compactRelativeTime(
            from: sess.updatedAt.isEmpty ? sess.createdAt : sess.updatedAt
        )
        let displayPos = sess.queuePosition > 0 ? sess.queuePosition : ((queueIndex ?? 0) + 1)
        let isBusy = (store.busySessionID == sess.id)
        let showInlineQueueActions = sess.isQueued && selectedFilter == .active
        let displayBackend = sess.isQueued ? (sess.nextQueuedTurn?.backend ?? sess.backend) : sess.backend
        let hasDraft = !(store.followUpText(for: sess.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                store.selectManually(.session(sess.id), forReviewID: activeReviewID ?? "__none__")
                if collapseAfterSelect {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isSidebarVisible = false
                    }
                }
            } label: {
                HStack(alignment: .top, spacing: 9) {
                    T3RepoMonogramBadge(
                        name: sess.repoDisplayName,
                        colorKey: sess.repoPath,
                        size: 20
                    )
                    .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(sess.title)
                            .font(.system(size: 13.5, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(
                                sess.settled ? T3QueuePalette.textSecondary : T3QueuePalette.textPrimary
                            )
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        sidebarRowSubline(sess, hasDraft: hasDraft)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .trailing, spacing: 7) {
                        if sess.isQueued {
                            Text("#\(displayPos)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(T3QueuePalette.queuedAmber)
                        } else if !timestamp.isEmpty {
                            Text(timestamp)
                                .font(.system(size: 11.5, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(T3QueuePalette.textSecondary)
                        }

                        if sess.isActivelyRunning || isBusy {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(T3QueuePalette.accentBlue)
                                .frame(width: 15, height: 15)
                        } else {
                            T3AgentBackendGlyph(backend: displayBackend, size: 15)
                        }
                    }
                    .padding(.top, 1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showInlineQueueActions, let queueIndex {
                sidebarInlineQueueControls(sess: sess, index: queueIndex)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isSelected ? T3QueuePalette.elevatedSurface : Color.clear)
        )
        .padding(.horizontal, 8)
        .contextMenu {
            sidebarRowContextMenu(sess: sess)
        }
    }

    @ViewBuilder
    private func sidebarRowSubline(_ sess: WorkSession, hasDraft: Bool) -> some View {
        if hasDraft {
            Text("Draft reply")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(T3QueuePalette.accentBlue)
                .lineLimit(1)
        } else if sess.status == "failed", let err = sess.error, !err.isEmpty {
            Text(err)
                .font(.system(size: 11.5))
                .foregroundStyle(T3QueuePalette.errorRed)
                .lineLimit(1)
        } else if sess.isActivelyRunning {
            Text(sess.latestProgressLine)
                .font(.system(size: 11.5))
                .foregroundStyle(T3QueuePalette.accentBlue)
                .lineLimit(1)
        } else if sess.isQueued && sess.queuedFollowUpCount > 0 {
            Text("+\(sess.queuedFollowUpCount) queued follow-up\(sess.queuedFollowUpCount == 1 ? "" : "s")")
                .font(.system(size: 11))
                .foregroundStyle(T3QueuePalette.queuedAmber.opacity(0.85))
                .lineLimit(1)
        } else if !sess.settled && sess.commitCount > 0 {
            HStack(spacing: 4) {
                Circle()
                    .fill(T3QueuePalette.readyGreen)
                    .frame(width: 5, height: 5)
                Text("\(sess.commitCount) commit\(sess.commitCount == 1 ? "" : "s")")
                    .font(.system(size: 11))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .lineLimit(1)
            }
        }
    }

    private func sidebarInlineQueueControls(sess: WorkSession, index: Int) -> some View {
        let canReorder = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && selectedRepoPathFilter == nil
            && selectedBackendFilter == nil
            && orderedQueuedSessions.count > 1

        return HStack(spacing: 6) {
            if canReorder {
                Button {
                    store.moveQueuedSession(allQueued: orderedQueuedSessions, index: index, delta: -1)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10.5, weight: .bold))
                        .frame(width: 24, height: 22)
                        .background(Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(index == 0 || store.busySessionID != nil)

                Button {
                    store.moveQueuedSession(allQueued: orderedQueuedSessions, index: index, delta: 1)
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10.5, weight: .bold))
                        .frame(width: 24, height: 22)
                        .background(Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(index + 1 >= orderedQueuedSessions.count || store.busySessionID != nil)
            }

            Button {
                store.promoteSessionNow(sess)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 9))
                    Text("Run")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(T3QueuePalette.accentBlue)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(T3QueuePalette.accentBlue.opacity(0.14))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(store.busySessionID != nil)

            Button {
                editingQueuedSession = sess
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .frame(width: 24, height: 22)
                    .background(Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(store.busySessionID != nil)

            Spacer()

            Button {
                store.cancelSession(sess)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(T3QueuePalette.errorRed.opacity(0.9))
                    .frame(width: 24, height: 22)
                    .background(T3QueuePalette.errorRed.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(store.busySessionID != nil)
        }
        .padding(.leading, 39)
        .padding(.trailing, 10)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func sidebarRowContextMenu(sess: WorkSession) -> some View {
        if sess.canOpenReview, let revID = sess.reviewId {
            Button {
                onOpenReviewById(revID)
            } label: {
                Label("Open in Reviews", systemImage: "doc.text.magnifyingglass")
            }
        }

        if canLandscapeSplit {
            Button {
                store.selectManually(.session(sess.id), forReviewID: activeReviewID ?? "__none__")
                if !isLandscapeSplit {
                    onToggleLandscapeSplit()
                }
            } label: {
                Label("Split Alongside Code", systemImage: "rectangle.split.2x1")
            }
        }

        if sess.isQueued {
            Button {
                store.promoteSessionNow(sess)
            } label: {
                Label("Run Now", systemImage: "play.fill")
            }

            Button {
                editingQueuedSession = sess
            } label: {
                Label("Edit Queued Prompt...", systemImage: "pencil")
            }

            if let globalIndex = store.allOrderedQueuedSessions.firstIndex(where: { $0.id == sess.id }),
               store.allOrderedQueuedSessions.count > 1 {
                if globalIndex > 0 {
                    Button {
                        store.moveQueuedSession(allQueued: store.allOrderedQueuedSessions, index: globalIndex, delta: -1)
                    } label: {
                        Label("Move Up in Queue", systemImage: "arrow.up")
                    }
                }
                if globalIndex + 1 < store.allOrderedQueuedSessions.count {
                    Button {
                        store.moveQueuedSession(allQueued: store.allOrderedQueuedSessions, index: globalIndex, delta: 1)
                    } label: {
                        Label("Move Down in Queue", systemImage: "arrow.down")
                    }
                }
            }
        }

        if sess.isActiveOrQueued {
            Button(role: .destructive) {
                store.cancelSession(sess)
            } label: {
                Label("Cancel", systemImage: "xmark.circle")
            }
        } else {
            Button {
                store.toggleSettled(sess)
            } label: {
                Label(
                    sess.settled ? "Reopen" : "Settle",
                    systemImage: sess.settled ? "arrow.uturn.left" : "checkmark.circle"
                )
            }

            Button(role: .destructive) {
                pendingDeleteSession = sess
            } label: {
                Label("Delete...", systemImage: "trash")
            }
        }
    }

    private var sidebarEmptyState: some View {
        let hasScopeFilters = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || selectedRepoPathFilter != nil
            || selectedBackendFilter != nil
        let hasAnyFilters = hasScopeFilters || selectedFilter != .all
        return VStack(alignment: .leading, spacing: 8) {
            Text(hasScopeFilters ? "No matching threads" : emptyFilterTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(T3QueuePalette.textSecondary)

            if hasAnyFilters {
                Button(hasScopeFilters ? "Clear filters" : "Show All Threads") {
                    searchText = ""
                    selectedRepoPathFilter = nil
                    selectedBackendFilter = nil
                    selectedFilter = .all
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(T3QueuePalette.accentBlue)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 18)
    }

    private var emptyFilterTitle: String {
        switch selectedFilter {
        case .all: return "No threads yet. Compose one on the right."
        case .active: return "No active threads."
        case .ready: return "No branches ready for review."
        case .settled: return "No settled threads."
        }
    }

    // MARK: - Sidebar Bottom Working Dock

    private var sidebarBottomDock: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 1)

            if isWorkingDrawerExpanded {
                workingQuickTray
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            workingFooterRow
        }
        .clipped()
        .background {
            T3QueuePalette.sidebarBackground
                .ignoresSafeArea(.container, edges: .bottom)
        }
        .animation(.easeInOut(duration: 0.16), value: isWorkingDrawerExpanded)
    }

    private var workingFooterRow: some View {
        Button {
            isWorkingDrawerExpanded.toggle()
        } label: {
            HStack(spacing: 6) {
                if store.totalRunningCount > 0 {
                    Circle()
                        .fill(T3QueuePalette.accentBlue)
                        .frame(width: 6, height: 6)
                } else if store.queuePaused {
                    Circle()
                        .fill(T3QueuePalette.queuedAmber)
                        .frame(width: 6, height: 6)
                }

                Text(store.queuePaused ? "Paused" : "Working")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(store.queuePaused ? T3QueuePalette.queuedAmber : T3QueuePalette.textSecondary)

                Spacer()

                Text("\(store.totalWorkingCount)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(T3QueuePalette.textSecondary)

                Image(systemName: isWorkingDrawerExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textTertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var workingQuickTray: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(store.totalRunningCount) running · \(store.totalQueuedCount) queued")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Spacer()
                Button {
                    Task { await store.refreshAll(forceRefreshBackends: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("revue.workQueue.refreshButton")
            }

            HStack(spacing: 8) {
                Button {
                    store.toggleQueuePause()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: store.queuePaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10.5, weight: .bold))
                        Text(store.queuePaused ? "Resume" : "Pause Queue")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(store.queuePaused ? T3QueuePalette.queuedAmber : T3QueuePalette.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        store.queuePaused
                            ? T3QueuePalette.queuedAmber.opacity(0.16)
                            : Color.white.opacity(0.08)
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(store.isTogglingPause)
                .accessibilityIdentifier("revue.workQueue.pauseButton")

                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        selectedFilter = (selectedFilter == .active) ? .all : .active
                    }
                    isWorkingDrawerExpanded = false
                } label: {
                    Text(selectedFilter == .active ? "Show All" : "Show Active")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.accentBlue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(T3QueuePalette.accentBlue.opacity(0.14))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Spacer()
            }
        }
        .padding(12)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
        .padding(.horizontal, 10)
    }

    // MARK: - Right Main Pane

    @ViewBuilder
    private var rightPane: some View {
        if let activeSession = store.selectedSession {
            detailPane(for: activeSession)
        } else {
            newThreadPane
        }
    }

    private var newThreadPane: some View {
        T3NewThreadPane(
            api: store.api,
            serverURL: store.serverURL,
            repos: store.repos,
            isLoadingRepos: store.isLoadingRepos,
            availableBackends: store.availableBackends,
            queuePaused: store.queuePaused,
            activeCount: store.totalRunningCount,
            queuedCount: store.totalQueuedCount,
            isSidebarVisible: isSidebarVisible,
            isCompanionMode: false,
            isVisibleInTab: isTabActive,
            queueBadgeCount: store.activeBadgeCount,
            returnCodeTab: returnCodeTab,
            canLandscapeSplit: canLandscapeSplit,
            isLandscapeSplit: isLandscapeSplit,
            isCompactFlipToggle: isCompactFlipToggle,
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
            onToggleSidebar: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isSidebarVisible.toggle()
                }
            },
            onSelectWorkspaceTab: onSelectTabFromSidebar,
            onFlipToCode: onFlipToCode,
            onFlipToThreads: onFlipToThreads,
            onToggleLandscapeSplit: onToggleLandscapeSplit,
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

    private func detailPane(for sess: WorkSession) -> some View {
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
            isCompanionMode: false,
            isSidebarVisible: isSidebarVisible,
            isVisibleInTab: isTabActive,
            queueBadgeCount: store.activeBadgeCount,
            returnCodeTab: returnCodeTab,
            canLandscapeSplit: canLandscapeSplit,
            isLandscapeSplit: isLandscapeSplit,
            isCompactFlipToggle: isCompactFlipToggle,
            isQueuePaused: store.queuePaused,
            isQueueActionBusy: store.busySessionID != nil,
            canMoveQueueUp: canUp,
            canMoveQueueDown: canDown,
            onToggleSidebar: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isSidebarVisible.toggle()
                }
            },
            onSelectWorkspaceTab: onSelectTabFromSidebar,
            onFlipToCode: onFlipToCode,
            onFlipToThreads: onFlipToThreads,
            onToggleLandscapeSplit: onToggleLandscapeSplit,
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

    // MARK: - Sheets & Dialogs

    private var repoPickerSheetContent: some View {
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

    private var branchOptionsSheetContent: some View {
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

    private func queuedEditSheetContent(_ sess: WorkSession) -> some View {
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

    @ViewBuilder
    private var deleteConfirmationButtons: some View {
        if let target = pendingDeleteSession {
            if target.isWorktree && (target.worktreePath?.isEmpty == false) {
                Button("Delete Session & Remove Worktree", role: .destructive) {
                    store.deleteSession(target, removeWorktree: true)
                    pendingDeleteSession = nil
                }
            }
            Button("Delete Session (Keep Git Branch)", role: .destructive) {
                store.deleteSession(target, removeWorktree: false)
                pendingDeleteSession = nil
            }
        }
        Button("Cancel", role: .cancel) {
            pendingDeleteSession = nil
        }
    }
}
