import RevueCore
import SwiftUI
import UIKit

/// T3-Code-inspired split-pane Work Queue & Feature Sessions tab:
/// - Left pure-black sidebar with search, status/agent/repo dropdown pills, live Unsent draft row,
///   high-density flat thread list (repo monogram + 2-line title + relative time + agent glyph),
///   and flush-docked expandable Working/Queue status footer.
/// - Right obsidian pane hosting either the inline "New thread" composer canvas
///   ("What should we build in <repo>?") or the active session's thread view.
@MainActor
struct WorkQueueTabView: View {
    private static let lastRepoPathKey = "revue.workQueue.lastRepoPath"
    private static let lastAgentModelKey = "revue.workQueue.lastAgentModel"
    private static let lastAgentEffortKey = "revue.workQueue.lastAgentEffort"

    private enum QueueSelection: Hashable {
        case newThread
        case session(String)
    }

    @Binding var serverURL: String
    @Binding var activeBadgeCount: Int
    @Binding var isSidebarVisible: Bool
    var returnCodeTab: RevueWorkspaceTab = .reviews
    let onSelectTab: @MainActor (RevueWorkspaceTab) -> Void
    var isTabActive: Bool = true
    let onOpenReviewById: @MainActor (String) -> Void

    @Environment(\.scenePhase) private var scenePhase

    // Server data
    @State private var queuePaused: Bool
    @State private var sessions: [WorkSession]
    @State private var repos: [RepoInfo]
    @State private var availableBackends: [AgentBackendInfo]
    @State private var defaultBackend: String

    // Layout & sidebar navigation
    @State private var selection: QueueSelection = .newThread
    @State private var selectedFilter: WorkSessionFilter = .all
    @State private var selectedRepoPathFilter: String? = nil
    @State private var selectedBackendFilter: String? = nil
    @State private var isSearchVisible: Bool = false
    @State private var searchText: String = ""
    @State private var isWorkingDrawerExpanded: Bool = false

    // Loading / mutation status
    @State private var isLoading: Bool = false
    @State private var isLoadingRepos: Bool = false
    @State private var isTogglingPause: Bool = false
    @State private var busySessionID: String? = nil
    @State private var errorMessage: String? = nil
    @State private var sessionsVersion: Int = 0
    @State private var hasLoadedInitialData: Bool = false

    // Inline "New thread" draft state (kept at parent level so the sidebar Unsent row stays live)
    @State private var draftSelectedRepo: RepoInfo?
    @State private var draftWorkspaceMode: String = "worktree"
    @State private var draftAvailableRefs: [String]
    @State private var draftSelectedBaseRef: String
    @State private var isLoadingDraftRefs: Bool = false
    @State private var draftBranchName: String = ""
    @State private var draftTitleText: String = ""
    @State private var draftPromptText: String = ""
    @State private var draftBackend: String
    @State private var draftModel: String
    @State private var draftEffort: String
    @State private var hasInitializedDraftBackend: Bool
    @State private var draftStartMode: String = "queue"
    @State private var isSubmittingDraft: Bool = false
    @State private var draftSubmitError: String? = nil

    init(
        serverURL: Binding<String>,
        activeBadgeCount: Binding<Int>,
        isSidebarVisible: Binding<Bool>,
        returnCodeTab: RevueWorkspaceTab = .reviews,
        onSelectTab: @escaping @MainActor (RevueWorkspaceTab) -> Void,
        isTabActive: Bool = true,
        onOpenReviewById: @escaping @MainActor (String) -> Void
    ) {
        _serverURL = serverURL
        _activeBadgeCount = activeBadgeCount
        _isSidebarVisible = isSidebarVisible
        self.returnCodeTab = returnCodeTab
        self.onSelectTab = onSelectTab
        self.isTabActive = isTabActive
        self.onOpenReviewById = onOpenReviewById

        let initialURL = serverURL.wrappedValue
        let cachedSessions = LocalSnapshotCache.shared.loadWorkSessions(for: initialURL)
        let cachedRepos = LocalSnapshotCache.shared.loadRepos(for: initialURL) ?? []
        let cachedBackends = LocalSnapshotCache.shared.loadAgentBackends(for: initialURL)

        _queuePaused = State(initialValue: cachedSessions?.queuePaused ?? false)
        _sessions = State(initialValue: cachedSessions?.sessions ?? [])
        _repos = State(initialValue: cachedRepos)
        _availableBackends = State(initialValue: cachedBackends?.backends ?? [])
        let resolvedDefaultBackend = cachedBackends?.defaultBackend ?? "agy"
        _defaultBackend = State(initialValue: resolvedDefaultBackend)

        let lastPath = UserDefaults.standard.string(forKey: Self.lastRepoPathKey)
        let initialRepo = cachedRepos.first(where: { $0.path == lastPath }) ?? cachedRepos.first
        _draftSelectedRepo = State(initialValue: initialRepo)

        if let initialRepo,
           let cachedRefs = LocalSnapshotCache.shared.loadRepoRefs(for: initialURL, repoPath: initialRepo.path) {
            _draftAvailableRefs = State(initialValue: cachedRefs.refs)
            _draftSelectedBaseRef = State(initialValue: cachedRefs.defaultBaseRef)
        } else {
            _draftAvailableRefs = State(initialValue: [])
            _draftSelectedBaseRef = State(initialValue: initialRepo?.defaultBaseRef ?? "")
        }

        let savedPrefBackend = ReaderPreferencesStore.load().preferredAgentBackend
        let resolvedInitialBackend: String
        if let savedPrefBackend, !savedPrefBackend.isEmpty {
            resolvedInitialBackend = savedPrefBackend
            _draftBackend = State(initialValue: savedPrefBackend)
            _hasInitializedDraftBackend = State(initialValue: true)
        } else if let cachedBackends {
            resolvedInitialBackend = cachedBackends.defaultBackend.isEmpty ? "agy" : cachedBackends.defaultBackend
            _draftBackend = State(initialValue: resolvedInitialBackend)
            _hasInitializedDraftBackend = State(initialValue: true)
        } else {
            resolvedInitialBackend = "agy"
            _draftBackend = State(initialValue: "agy")
            _hasInitializedDraftBackend = State(initialValue: false)
        }

        let savedModel = UserDefaults.standard.string(forKey: Self.lastAgentModelKey) ?? ""
        let savedEffort = UserDefaults.standard.string(forKey: Self.lastAgentEffortKey) ?? ""
        let initialSelection = WorkSessionQueueHelper.normalizedSelection(
            backend: resolvedInitialBackend,
            model: savedModel,
            effort: savedEffort,
            in: cachedBackends?.backends ?? []
        )
        _draftModel = State(initialValue: initialSelection.model)
        _draftEffort = State(initialValue: initialSelection.effort)
    }

    // Sheets & confirmations
    @State private var showRepoPickerSheet: Bool = false
    @State private var showBranchOptionsSheet: Bool = false
    @State private var editingQueuedSession: WorkSession? = nil
    @State private var pendingDeleteSession: WorkSession? = nil

    @FocusState private var isSearchFocused: Bool

    private var api: RevueAPIClient {
        RevueAPIClient(baseURLString: serverURL)
    }

    private var trimmedDraftPrompt: String {
        draftPromptText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredSessions: [WorkSession] {
        WorkSessionQueueHelper.filtered(
            sessions,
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

    private var allOrderedQueuedSessions: [WorkSession] {
        WorkSessionQueueHelper.orderedQueuedSessions(from: sessions)
    }

    private var readySessions: [WorkSession] {
        WorkSessionQueueHelper.readySessions(from: filteredSessions)
    }

    private var settledSessions: [WorkSession] {
        WorkSessionQueueHelper.settledSessions(from: filteredSessions)
    }

    private var totalRunningCount: Int {
        WorkSessionQueueHelper.runningSessions(from: sessions).count
    }

    private var totalQueuedCount: Int {
        allOrderedQueuedSessions.count
    }

    private var totalReadyCount: Int {
        WorkSessionQueueHelper.readySessions(from: sessions).count
    }

    private var totalWorkingCount: Int {
        totalRunningCount + totalQueuedCount
    }

    private var hasActiveOrQueued: Bool {
        totalWorkingCount > 0
    }

    private var shouldPollQueue: Bool {
        totalRunningCount > 0 || (totalQueuedCount > 0 && !queuePaused)
    }

    private var preferredInitialBackend: String {
        if let saved = ReaderPreferencesStore.load().preferredAgentBackend, !saved.isEmpty {
            return saved
        }
        return defaultBackend.isEmpty ? "agy" : defaultBackend
    }

    private var backendChoices: [AgentBackendInfo] {
        let writable = WorkSessionQueueHelper.writeCapableBackends(from: availableBackends)
        if !writable.isEmpty { return writable }
        return [
            AgentBackendInfo(id: "agy", name: "Antigravity (agy)", binary: "agy", available: true, isDefault: true),
            AgentBackendInfo(id: "claude", name: "Claude Code", binary: "claude", available: true, isDefault: false),
            AgentBackendInfo(id: "codex", name: "Codex CLI", binary: "codex", available: true, isDefault: false),
            AgentBackendInfo(id: "opencode", name: "OpenCode", binary: "opencode", available: true, isDefault: false),
        ]
    }

    private struct RepoFilterOption: Identifiable, Hashable {
        let path: String
        let displayName: String
        var id: String { path }
    }

    private var repoFilterOptions: [RepoFilterOption] {
        var seen = Set<String>()
        var result: [RepoFilterOption] = []
        for sess in sessions {
            if !sess.repoPath.isEmpty && seen.insert(sess.repoPath).inserted {
                result.append(RepoFilterOption(path: sess.repoPath, displayName: sess.repoDisplayName))
            }
        }
        for repo in repos {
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
            return totalWorkingCount > 0 ? "Active & Queued (\(totalWorkingCount))" : "Active & Queued"
        case .ready:
            return totalReadyCount > 0 ? "Ready for Review (\(totalReadyCount))" : "Ready for Review"
        case .settled:
            return "Settled"
        }
    }

    private var selectedSession: WorkSession? {
        guard case let .session(sid) = selection else { return nil }
        return sessions.first(where: { $0.id == sid })
    }

    private var shouldShowUnsentRow: Bool {
        switch selectedFilter {
        case .all:
            return selection == .newThread || !trimmedDraftPrompt.isEmpty
        case .active:
            return !trimmedDraftPrompt.isEmpty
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
            .onChange(of: serverURL) { _, newURL in
                hasLoadedInitialData = false
                errorMessage = nil
                selection = .newThread
                let cachedSessions = LocalSnapshotCache.shared.loadWorkSessions(for: newURL)
                let cachedRepos = LocalSnapshotCache.shared.loadRepos(for: newURL) ?? []
                let cachedBackends = LocalSnapshotCache.shared.loadAgentBackends(for: newURL)
                queuePaused = cachedSessions?.queuePaused ?? false
                sessions = cachedSessions?.sessions ?? []
                repos = cachedRepos
                availableBackends = cachedBackends?.backends ?? []
                defaultBackend = cachedBackends?.defaultBackend ?? "agy"
                let norm = WorkSessionQueueHelper.normalizedSelection(
                    backend: draftBackend,
                    model: draftModel,
                    effort: draftEffort,
                    in: cachedBackends?.backends ?? []
                )
                draftModel = norm.model
                draftEffort = norm.effort
                let lastPath = UserDefaults.standard.string(forKey: Self.lastRepoPathKey)
                let preferred = cachedRepos.first(where: { $0.path == lastPath }) ?? cachedRepos.first
                draftSelectedRepo = preferred
                if let preferred,
                   let cachedRefs = LocalSnapshotCache.shared.loadRepoRefs(for: newURL, repoPath: preferred.path) {
                    draftAvailableRefs = cachedRefs.refs
                    draftSelectedBaseRef = cachedRefs.defaultBaseRef
                } else {
                    draftAvailableRefs = []
                    draftSelectedBaseRef = preferred?.defaultBaseRef ?? ""
                }
                updateBadgeCount()
            }
            .task(id: "\(serverURL):\(isTabActive && scenePhase == .active)") {
                guard isTabActive && scenePhase == .active else { return }
                let requestedURL = serverURL
                let ok = await refreshAll(silent: hasLoadedInitialData)
                if ok && !Task.isCancelled && serverURL == requestedURL {
                    hasLoadedInitialData = true
                }
            }
            .task(id: "\(serverURL):\(isTabActive && scenePhase == .active):\(shouldPollQueue)") {
                guard isTabActive && scenePhase == .active && shouldPollQueue else { return }
                var consecutiveFailures = 0
                while !Task.isCancelled {
                    let baseNs: UInt64 = totalRunningCount > 0 ? 2_000_000_000 : 3_000_000_000
                    let delayNs = PollBackoffPolicy.delayNanoseconds(
                        baseNs: baseNs,
                        consecutiveFailures: consecutiveFailures,
                        maxNs: 15_000_000_000
                    )
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled, isTabActive, scenePhase == .active, shouldPollQueue else { break }
                    let ok = await refreshSessions(silent: true)
                    consecutiveFailures = ok ? 0 : (consecutiveFailures + 1)
                }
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
            T3ThreadsSidebarTopBar(
                returnCodeTab: returnCodeTab,
                isLoading: isLoading && (!sessions.isEmpty || !repos.isEmpty),
                onBackToRevue: {
                    onSelectTab(returnCodeTab)
                },
                onSelectCodeTab: { tab in
                    onSelectTab(tab)
                },
                onTapTitle: {
                    selection = .newThread
                }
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
                    isActive: selection == .newThread
                ) {
                    selection = .newThread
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

            if queuePaused {
                sidebarPausedStrip
            }

            if let errorMessage, !errorMessage.isEmpty {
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
                    ForEach(backendChoices) { backend in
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
                    toggleQueuePause()
                } label: {
                    Label(
                        queuePaused ? "Resume Queue Auto-Drain" : "Pause Queue Auto-Drain",
                        systemImage: queuePaused ? "play.fill" : "pause.fill"
                    )
                }
                Button {
                    Task { await refreshAll(forceRefreshBackends: true) }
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
                toggleQueuePause()
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(T3QueuePalette.queuedAmber)
            .disabled(isTogglingPause)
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
                errorMessage = nil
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

                if isLoading && sessions.isEmpty {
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
            await refreshAll(forceRefreshBackends: true)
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
            sidebarSectionLabel(queuePaused ? "Queued · Paused" : "Up Next")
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
        let isSelected = (selection == .newThread)
        let repoName = draftSelectedRepo?.displayName ?? "Revue"
        let repoKey = draftSelectedRepo?.path ?? "new-thread"
        let title = trimmedDraftPrompt.isEmpty ? "New thread" : trimmedDraftPrompt

        return Button {
            selection = .newThread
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
        let isSelected = (selection == .session(sess.id))
        let timestamp = WorkSessionQueueHelper.compactRelativeTime(
            from: sess.updatedAt.isEmpty ? sess.createdAt : sess.updatedAt
        )
        let displayPos = sess.queuePosition > 0 ? sess.queuePosition : ((queueIndex ?? 0) + 1)
        let isBusy = (busySessionID == sess.id)
        let showInlineQueueActions = sess.isQueued && selectedFilter == .active
        let displayBackend = sess.isQueued ? (sess.nextQueuedTurn?.backend ?? sess.backend) : sess.backend

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                selection = .session(sess.id)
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

                        sidebarRowSubline(sess)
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
    private func sidebarRowSubline(_ sess: WorkSession) -> some View {
        if sess.status == "failed", let err = sess.error, !err.isEmpty {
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
                    moveQueuedSession(allQueued: orderedQueuedSessions, index: index, delta: -1)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10.5, weight: .bold))
                        .frame(width: 24, height: 22)
                        .background(Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(index == 0 || busySessionID != nil)

                Button {
                    moveQueuedSession(allQueued: orderedQueuedSessions, index: index, delta: 1)
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10.5, weight: .bold))
                        .frame(width: 24, height: 22)
                        .background(Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(index + 1 >= orderedQueuedSessions.count || busySessionID != nil)
            }

            Button {
                promoteSessionNow(sess)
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
            .disabled(busySessionID != nil)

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
            .disabled(busySessionID != nil)

            Spacer()

            Button {
                cancelSession(sess)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(T3QueuePalette.errorRed.opacity(0.9))
                    .frame(width: 24, height: 22)
                    .background(T3QueuePalette.errorRed.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(busySessionID != nil)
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

        if sess.isQueued {
            Button {
                promoteSessionNow(sess)
            } label: {
                Label("Run Now", systemImage: "play.fill")
            }

            Button {
                editingQueuedSession = sess
            } label: {
                Label("Edit Queued Prompt...", systemImage: "pencil")
            }

            if let globalIndex = allOrderedQueuedSessions.firstIndex(where: { $0.id == sess.id }),
               allOrderedQueuedSessions.count > 1 {
                if globalIndex > 0 {
                    Button {
                        moveQueuedSession(allQueued: allOrderedQueuedSessions, index: globalIndex, delta: -1)
                    } label: {
                        Label("Move Up in Queue", systemImage: "arrow.up")
                    }
                }
                if globalIndex + 1 < allOrderedQueuedSessions.count {
                    Button {
                        moveQueuedSession(allQueued: allOrderedQueuedSessions, index: globalIndex, delta: 1)
                    } label: {
                        Label("Move Down in Queue", systemImage: "arrow.down")
                    }
                }
            }
        }

        if sess.isActiveOrQueued {
            Button(role: .destructive) {
                cancelSession(sess)
            } label: {
                Label("Cancel", systemImage: "xmark.circle")
            }
        } else {
            Button {
                toggleSettled(sess)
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
                if totalRunningCount > 0 {
                    Circle()
                        .fill(T3QueuePalette.accentBlue)
                        .frame(width: 6, height: 6)
                } else if queuePaused {
                    Circle()
                        .fill(T3QueuePalette.queuedAmber)
                        .frame(width: 6, height: 6)
                }

                Text(queuePaused ? "Paused" : "Working")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(queuePaused ? T3QueuePalette.queuedAmber : T3QueuePalette.textSecondary)

                Spacer()

                Text("\(totalWorkingCount)")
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
                Text("\(totalRunningCount) running · \(totalQueuedCount) queued")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Spacer()
                Button {
                    Task { await refreshAll(forceRefreshBackends: true) }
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
                    toggleQueuePause()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: queuePaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10.5, weight: .bold))
                        Text(queuePaused ? "Resume" : "Pause Queue")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(queuePaused ? T3QueuePalette.queuedAmber : T3QueuePalette.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        queuePaused
                            ? T3QueuePalette.queuedAmber.opacity(0.16)
                            : Color.white.opacity(0.08)
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isTogglingPause)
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
        if let activeSession = selectedSession {
            detailPane(for: activeSession)
        } else {
            newThreadPane
        }
    }

    private var newThreadPane: some View {
        T3NewThreadPane(
            api: api,
            serverURL: serverURL,
            repos: repos,
            isLoadingRepos: isLoadingRepos,
            availableBackends: availableBackends,
            queuePaused: queuePaused,
            activeCount: totalRunningCount,
            queuedCount: totalQueuedCount,
            isSidebarVisible: isSidebarVisible,
            isVisibleInTab: isTabActive,
            queueBadgeCount: activeBadgeCount,
            selectedRepo: $draftSelectedRepo,
            workspaceMode: $draftWorkspaceMode,
            availableRefs: $draftAvailableRefs,
            selectedBaseRef: $draftSelectedBaseRef,
            isLoadingRefs: $isLoadingDraftRefs,
            branchName: $draftBranchName,
            titleText: $draftTitleText,
            promptText: $draftPromptText,
            selectedBackend: $draftBackend,
            selectedModel: $draftModel,
            selectedEffort: $draftEffort,
            startMode: $draftStartMode,
            isSubmitting: isSubmittingDraft,
            submitError: draftSubmitError,
            onToggleSidebar: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isSidebarVisible.toggle()
                }
            },
            onSelectWorkspaceTab: onSelectTab,
            onModelSelectionChanged: { backend, model, effort in
                persistDraftModelSelection(backend: backend, model: model, effort: effort)
            },
            onOpenRepoPicker: {
                showRepoPickerSheet = true
            },
            onOpenBranchOptions: {
                showBranchOptionsSheet = true
            },
            onRefreshRepos: {
                Task { await refreshAll(forceRefreshBackends: true) }
            },
            onSubmit: {
                submitNewThread()
            }
        )
    }

    private func detailPane(for sess: WorkSession) -> some View {
        let queueIdx = allOrderedQueuedSessions.firstIndex(where: { $0.id == sess.id })
        let canUp = (queueIdx ?? 0) > 0
        let canDown: Bool = {
            guard let queueIdx else { return false }
            return queueIdx + 1 < allOrderedQueuedSessions.count
        }()

        let moveUpHandler: (@MainActor () -> Void)?
        if let queueIdx, canUp {
            let snapshot = allOrderedQueuedSessions
            moveUpHandler = {
                moveQueuedSession(allQueued: snapshot, index: queueIdx, delta: -1)
            }
        } else {
            moveUpHandler = nil
        }

        let moveDownHandler: (@MainActor () -> Void)?
        if let queueIdx, canDown {
            let snapshot = allOrderedQueuedSessions
            moveDownHandler = {
                moveQueuedSession(allQueued: snapshot, index: queueIdx, delta: 1)
            }
        } else {
            moveDownHandler = nil
        }

        return WorkSessionDetailView(
            initialSession: sess,
            syncedSession: sess,
            api: api,
            availableBackends: availableBackends,
            embeddedInSplitView: true,
            isSidebarVisible: isSidebarVisible,
            isVisibleInTab: isTabActive,
            queueBadgeCount: activeBadgeCount,
            isQueuePaused: queuePaused,
            isQueueActionBusy: busySessionID != nil,
            canMoveQueueUp: canUp,
            canMoveQueueDown: canDown,
            onToggleSidebar: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isSidebarVisible.toggle()
                }
            },
            onSelectWorkspaceTab: onSelectTab,
            onMoveQueueUp: moveUpHandler,
            onMoveQueueDown: moveDownHandler,
            onEditQueuedSession: { target in
                editingQueuedSession = target
            },
            onSessionChanged: { updated in
                upsertSession(updated)
            },
            onSessionDeleted: { deletedID in
                sessionsVersion += 1
                sessions.removeAll(where: { $0.id == deletedID })
                if selection == .session(deletedID) {
                    selection = .newThread
                }
                persistCachedSessions()
                updateBadgeCount()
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
            repos: repos,
            isLoading: isLoadingRepos,
            selectedRepoPath: draftSelectedRepo?.path,
            onSelect: { repo in
                draftSelectedRepo = repo
                UserDefaults.standard.set(repo.path, forKey: Self.lastRepoPathKey)
                draftAvailableRefs = []
                draftSelectedBaseRef = repo.defaultBaseRef
                Task { await loadDraftRefs(for: repo) }
            },
            onRefresh: {
                Task { await loadReposOnly() }
            }
        )
    }

    private var branchOptionsSheetContent: some View {
        T3BranchOptionsSheet(
            repo: draftSelectedRepo,
            availableRefs: draftAvailableRefs,
            isLoadingRefs: isLoadingDraftRefs,
            promptSeed: draftPromptText,
            workspaceMode: $draftWorkspaceMode,
            selectedBaseRef: $draftSelectedBaseRef,
            branchName: $draftBranchName,
            titleText: $draftTitleText
        )
    }

    private func queuedEditSheetContent(_ sess: WorkSession) -> some View {
        T3QueuedSessionEditSheet(
            session: sess,
            availableBackends: availableBackends
        ) { title, prompt, branch, backend, model, effort in
            await saveEditedQueuedSession(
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
                    deleteSession(target, removeWorktree: true)
                }
            }
            Button("Delete Session (Keep Git Branch)", role: .destructive) {
                deleteSession(target, removeWorktree: false)
            }
        }
        Button("Cancel", role: .cancel) {
            pendingDeleteSession = nil
        }
    }

    // MARK: - Networking & Mutations

    private func updateBadgeCount() {
        let next = WorkSessionQueueHelper.activeBadgeCount(from: sessions)
        if activeBadgeCount != next {
            activeBadgeCount = next
        }
    }

    private func persistCachedSessions() {
        LocalSnapshotCache.shared.saveWorkSessions(
            WorkSessionsResponse(queuePaused: queuePaused, sessions: sessions),
            for: serverURL
        )
    }

    private func upsertSession(_ updated: WorkSession) {
        sessionsVersion += 1
        if let idx = sessions.firstIndex(where: { $0.id == updated.id }) {
            sessions[idx] = updated
        } else {
            sessions.insert(updated, at: 0)
        }
        persistCachedSessions()
        updateBadgeCount()
    }

    @discardableResult
    private func refreshAll(silent: Bool = false, forceRefreshBackends: Bool = false) async -> Bool {
        if !silent {
            isLoading = true
            isLoadingRepos = true
        }
        defer {
            isLoading = false
            isLoadingRepos = false
        }

        let requestedURL = serverURL
        let startVersion = sessionsVersion
        let client = RevueAPIClient(baseURLString: requestedURL)
        async let fetchedSessions = client.listWorkSessions()
        async let fetchedRepos = try? client.listRepos()
        async let fetchedBackends = try? client.listAgentBackends(refresh: forceRefreshBackends)

        do {
            let sessRes = try await fetchedSessions
            let repoList = await fetchedRepos
            let backendRes = await fetchedBackends

            guard !Task.isCancelled, serverURL == requestedURL else { return false }

            if let repoList {
                LocalSnapshotCache.shared.saveRepos(repoList, for: requestedURL)
                if repos != repoList {
                    repos = repoList
                }
                await syncDraftSelectedRepoIfNeeded(from: repoList, forceRefreshRefs: !hasLoadedInitialData)
            }

            if let backendRes {
                LocalSnapshotCache.shared.saveAgentBackends(backendRes, for: requestedURL)
                if availableBackends != backendRes.backends {
                    availableBackends = backendRes.backends
                }
                defaultBackend = backendRes.defaultBackend
                if !hasInitializedDraftBackend {
                    draftBackend = preferredInitialBackend
                    hasInitializedDraftBackend = true
                }
                let norm = WorkSessionQueueHelper.normalizedSelection(
                    backend: draftBackend,
                    model: draftModel,
                    effort: draftEffort,
                    in: backendRes.backends
                )
                if draftModel != norm.model {
                    draftModel = norm.model
                }
                if draftEffort != norm.effort {
                    draftEffort = norm.effort
                }
            }

            // Do not overwrite newer local mutations (e.g. a just-created session) with an older snapshot.
            if sessionsVersion == startVersion {
                LocalSnapshotCache.shared.saveWorkSessions(sessRes, for: requestedURL)
                queuePaused = sessRes.queuePaused
                if sessions != sessRes.sessions {
                    sessions = sessRes.sessions
                }
                if case let .session(sid) = selection,
                   !sessions.contains(where: { $0.id == sid }) {
                    selection = .newThread
                }
                updateBadgeCount()
            }

            if errorMessage != nil {
                errorMessage = nil
            }
            return true
        } catch {
            guard !Task.isCancelled, serverURL == requestedURL else { return false }
            if !silent {
                if sessions.isEmpty && repos.isEmpty {
                    errorMessage = "Offline or unreachable: \(error.localizedDescription)"
                } else {
                    errorMessage = "Showing cached threads — offline: \(error.localizedDescription)"
                }
            }
            return false
        }
    }

    private func loadReposOnly() async {
        isLoadingRepos = true
        defer { isLoadingRepos = false }
        let requestedURL = serverURL
        do {
            let fetched = try await RevueAPIClient(baseURLString: requestedURL).listRepos()
            guard serverURL == requestedURL else { return }
            LocalSnapshotCache.shared.saveRepos(fetched, for: requestedURL)
            repos = fetched
            await syncDraftSelectedRepoIfNeeded(from: fetched)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncDraftSelectedRepoIfNeeded(from fetchedRepos: [RepoInfo], forceRefreshRefs: Bool = false) async {
        guard !fetchedRepos.isEmpty else { return }
        if let current = draftSelectedRepo,
           let refreshed = fetchedRepos.first(where: { $0.path == current.path }) {
            let headChanged = refreshed.shortHead != current.shortHead
            draftSelectedRepo = refreshed
            if draftAvailableRefs.isEmpty || forceRefreshRefs || headChanged {
                await loadDraftRefs(for: refreshed)
            }
            return
        }
        let lastPath = UserDefaults.standard.string(forKey: Self.lastRepoPathKey)
        let preferred = fetchedRepos.first(where: { $0.path == lastPath }) ?? fetchedRepos.first
        draftSelectedRepo = preferred
        if let preferred {
            draftSelectedBaseRef = preferred.defaultBaseRef
            await loadDraftRefs(for: preferred)
        }
    }

    private func loadDraftRefs(for repo: RepoInfo) async {
        let requestedPath = repo.path
        let requestedURL = serverURL
        if let cached = LocalSnapshotCache.shared.loadRepoRefs(for: requestedURL, repoPath: requestedPath) {
            if draftAvailableRefs != cached.refs {
                draftAvailableRefs = cached.refs
            }
            if draftSelectedBaseRef.isEmpty || !cached.refs.contains(draftSelectedBaseRef) {
                draftSelectedBaseRef = cached.defaultBaseRef
            }
        }
        let showSpinner = draftAvailableRefs.isEmpty
        if showSpinner {
            isLoadingDraftRefs = true
        }
        defer {
            if showSpinner && draftSelectedRepo?.path == requestedPath {
                isLoadingDraftRefs = false
            }
        }
        do {
            let res = try await RevueAPIClient(baseURLString: requestedURL).listRepoRefs(repoPath: requestedPath)
            guard serverURL == requestedURL, draftSelectedRepo?.path == requestedPath else { return }
            LocalSnapshotCache.shared.saveRepoRefs(res, for: requestedURL, repoPath: requestedPath)
            draftAvailableRefs = res.refs
            if draftSelectedBaseRef.isEmpty || !res.refs.contains(draftSelectedBaseRef) {
                draftSelectedBaseRef = res.defaultBaseRef
            }
        } catch {
            guard serverURL == requestedURL, draftSelectedRepo?.path == requestedPath else { return }
            if draftAvailableRefs.isEmpty {
                draftAvailableRefs = [repo.defaultBaseRef]
            }
            if draftSelectedBaseRef.isEmpty {
                draftSelectedBaseRef = repo.defaultBaseRef
            }
        }
    }

    @discardableResult
    private func refreshSessions(silent: Bool = true) async -> Bool {
        let requestedURL = serverURL
        let startVersion = sessionsVersion
        do {
            let res = try await RevueAPIClient(baseURLString: requestedURL).listWorkSessions()
            guard !Task.isCancelled, serverURL == requestedURL, sessionsVersion == startVersion else { return true }
            LocalSnapshotCache.shared.saveWorkSessions(res, for: requestedURL)
            if queuePaused != res.queuePaused {
                queuePaused = res.queuePaused
            }
            if sessions != res.sessions {
                sessions = res.sessions
            }
            if case let .session(sid) = selection,
               !sessions.contains(where: { $0.id == sid }) {
                selection = .newThread
            }
            updateBadgeCount()
            if errorMessage != nil {
                errorMessage = nil
            }
            return true
        } catch {
            guard serverURL == requestedURL else { return false }
            if !silent {
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    private func persistDraftModelSelection(backend: String, model: String, effort: String) {
        if backend.lowercased() == "agy" {
            let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if cleanModel.isEmpty {
                UserDefaults.standard.removeObject(forKey: Self.lastAgentModelKey)
            } else {
                UserDefaults.standard.set(cleanModel, forKey: Self.lastAgentModelKey)
            }
            if cleanEffort.isEmpty {
                UserDefaults.standard.removeObject(forKey: Self.lastAgentEffortKey)
            } else {
                UserDefaults.standard.set(cleanEffort, forKey: Self.lastAgentEffortKey)
            }
        }
    }

    private func submitNewThread() {
        guard let repo = draftSelectedRepo, !trimmedDraftPrompt.isEmpty, !isSubmittingDraft else {
            return
        }
        isSubmittingDraft = true
        draftSubmitError = nil

        let client = api
        let repoPath = repo.path
        let cleanTitle = draftTitleText.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleArg = cleanTitle.isEmpty ? nil : cleanTitle
        let promptArg = trimmedDraftPrompt
        let baseArg = draftSelectedBaseRef.isEmpty ? nil : draftSelectedBaseRef
        let cleanBranch = draftBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
        let branchArg = (draftWorkspaceMode == "worktree" && !cleanBranch.isEmpty) ? cleanBranch : nil
        let modeArg = draftWorkspaceMode
        let backendArg = draftBackend
        let modelAndEffort = WorkSessionQueueHelper.requestModelAndEffort(
            backend: backendArg,
            model: draftModel,
            effort: draftEffort,
            in: availableBackends
        )
        let modelArg = modelAndEffort.model
        let effortArg = modelAndEffort.effort
        let startModeArg = draftStartMode

        UserDefaults.standard.set(repoPath, forKey: Self.lastRepoPathKey)
        persistDraftModelSelection(backend: backendArg, model: draftModel, effort: draftEffort)

        Task {
            defer { isSubmittingDraft = false }
            do {
                let created = try await RevueBackgroundTask.run(name: "RevueCreateWorkSession") {
                    try await client.createWorkSession(
                        repoPath: repoPath,
                        title: titleArg,
                        prompt: promptArg,
                        baseRef: baseArg,
                        branch: branchArg,
                        workspaceMode: modeArg,
                        backend: backendArg,
                        model: modelArg,
                        effort: effortArg,
                        startMode: startModeArg
                    )
                }
                draftPromptText = ""
                draftTitleText = ""
                draftBranchName = ""
                draftSubmitError = nil
                upsertSession(created)
                selection = .session(created.id)
                Task { await refreshSessions(silent: true) }
            } catch {
                draftSubmitError = error.localizedDescription
            }
        }
    }

    private func toggleQueuePause() {
        isTogglingPause = true
        errorMessage = nil
        let nextPaused = !queuePaused
        Task {
            defer { isTogglingPause = false }
            do {
                let res = try await api.setWorkQueuePaused(nextPaused)
                sessionsVersion += 1
                queuePaused = res.queuePaused
                sessions = res.sessions
                persistCachedSessions()
                updateBadgeCount()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func saveEditedQueuedSession(
        _ sess: WorkSession,
        title: String,
        prompt: String,
        branch: String?,
        backend: String,
        model: String?,
        effort: String?
    ) async -> String? {
        busySessionID = sess.id
        errorMessage = nil
        defer { busySessionID = nil }
        do {
            let updated = try await api.updateQueuedWorkSession(
                sessionId: sess.id,
                title: title,
                prompt: prompt,
                branch: branch,
                backend: backend,
                model: model,
                effort: effort
            )
            upsertSession(updated)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func moveQueuedSession(allQueued: [WorkSession], index: Int, delta: Int) {
        guard let target = AgentQueueHelper.reorderTarget(movingIndex: index, delta: delta, count: allQueued.count) else {
            return
        }
        let moving = allQueued[index]
        let beforeID: String?
        switch target {
        case let .beforeIndex(bi): beforeID = allQueued[bi].id
        case .end: beforeID = nil
        }
        busySessionID = moving.id
        errorMessage = nil
        Task {
            defer { busySessionID = nil }
            do {
                let res = try await api.reorderWorkSessions(sessionId: moving.id, beforeSessionId: beforeID)
                sessionsVersion += 1
                queuePaused = res.queuePaused
                sessions = res.sessions
                persistCachedSessions()
                updateBadgeCount()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func promoteSessionNow(_ sess: WorkSession) {
        busySessionID = sess.id
        errorMessage = nil
        Task {
            defer { busySessionID = nil }
            do {
                let updated = try await api.startQueuedWorkSession(sessionId: sess.id)
                upsertSession(updated)
                await refreshSessions(silent: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func cancelSession(_ sess: WorkSession) {
        busySessionID = sess.id
        errorMessage = nil
        Task {
            defer { busySessionID = nil }
            do {
                let updated = try await api.cancelWorkSession(sessionId: sess.id)
                upsertSession(updated)
                await refreshSessions(silent: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func toggleSettled(_ sess: WorkSession) {
        busySessionID = sess.id
        errorMessage = nil
        Task {
            defer { busySessionID = nil }
            do {
                let updated = try await api.setWorkSessionSettled(sessionId: sess.id, settled: !sess.settled)
                upsertSession(updated)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteSession(_ sess: WorkSession, removeWorktree: Bool) {
        pendingDeleteSession = nil
        busySessionID = sess.id
        errorMessage = nil
        Task {
            defer { busySessionID = nil }
            do {
                try await api.deleteWorkSession(sessionId: sess.id, removeWorktree: removeWorktree)
                sessionsVersion += 1
                sessions.removeAll(where: { $0.id == sess.id })
                if selection == .session(sess.id) {
                    selection = .newThread
                }
                persistCachedSessions()
                updateBadgeCount()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
