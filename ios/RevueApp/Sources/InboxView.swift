import CoreText
import RevueCore
import SwiftUI
import UIKit

enum SelectedReviewTarget: Identifiable, Equatable, Sendable {
    case live(ReviewSummary)
    case bundledBTCD

    var id: String {
        switch self {
        case let .live(summary): return summary.id
        case .bundledBTCD: return "bundled-btcd-12"
        }
    }

    var liveSummary: ReviewSummary? {
        switch self {
        case let .live(summary): return summary
        case .bundledBTCD: return nil
        }
    }
}

/// T3-Code-style split-pane Reviews & Review Queue workspace:
/// - Pure-black collapsible left sidebar with inline search, view/scope/repo filter pills,
///   ordered Review Queue (`#1`, `#2`, ...) with inline reorder & Done controls,
///   monogram branch rows, and flush-docked expandable Review Queue footer.
/// - Right pane directly hosting the native `ReviewShellViewController` code reader
///   (or the obsidian Review Overview canvas when no review is selected), so switching
///   between reviews is always a single tap without dismissing full-screen modals.
@MainActor
struct InboxView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var whisperEngine = LocalWhisperEngine.shared
    @ObservedObject private var audioInputManager = DictationAudioInputManager.shared

    @Binding var serverURL: String
    @Binding var requestedReviewID: String?
    @Binding var isSidebarVisible: Bool
    var queueBadgeCount: Int = 0
    var companionMode: CompanionThreadMode = .hidden
    var hasLinkedThreadForActiveReview: Bool = false
    var hasUnsentThreadDraft: Bool = false
    let onSelectTab: @MainActor (RevueWorkspaceTab) -> Void
    var onToggleCompanionThread: (@MainActor () -> Void)? = nil
    var onOpenNewCompanionThread: (@MainActor () -> Void)? = nil
    var onQuoteInThread: (@MainActor (String) -> Void)? = nil
    var onActiveReviewContextChanged: (@MainActor (ReviewContextSnapshot?, Bool) -> Void)? = nil
    var isTabActive: Bool = true
    var refreshTick: Int = 0

    // Server & persistent queue state
    @State private var reviews: [ReviewSummary]
    @State private var queueState: ReviewQueueState
    @State private var queueMutationGeneration: Int = 0
    @State private var pendingQueueSyncCount: Int = 0
    @State private var hasSyncedServerQueue: Bool = false
    @State private var queueSyncTail: Task<Void, Never>? = nil
    @State private var hasLoadedInitialData: Bool = false
    @State private var isLoading: Bool = false
    @State private var activeVisibleRefreshCount: Int = 0
    @State private var refreshRequestID: Int = 0
    @State private var appliedRefreshRequestID: Int = 0
    @State private var errorMessage: String? = nil

    init(
        serverURL: Binding<String>,
        requestedReviewID: Binding<String?>,
        isSidebarVisible: Binding<Bool>,
        queueBadgeCount: Int = 0,
        companionMode: CompanionThreadMode = .hidden,
        hasLinkedThreadForActiveReview: Bool = false,
        hasUnsentThreadDraft: Bool = false,
        onSelectTab: @escaping @MainActor (RevueWorkspaceTab) -> Void,
        onToggleCompanionThread: (@MainActor () -> Void)? = nil,
        onOpenNewCompanionThread: (@MainActor () -> Void)? = nil,
        onQuoteInThread: (@MainActor (String) -> Void)? = nil,
        onActiveReviewContextChanged: (@MainActor (ReviewContextSnapshot?, Bool) -> Void)? = nil,
        isTabActive: Bool = true,
        refreshTick: Int = 0
    ) {
        _serverURL = serverURL
        _requestedReviewID = requestedReviewID
        _isSidebarVisible = isSidebarVisible
        self.queueBadgeCount = queueBadgeCount
        self.companionMode = companionMode
        self.hasLinkedThreadForActiveReview = hasLinkedThreadForActiveReview
        self.hasUnsentThreadDraft = hasUnsentThreadDraft
        self.onSelectTab = onSelectTab
        self.onToggleCompanionThread = onToggleCompanionThread
        self.onOpenNewCompanionThread = onOpenNewCompanionThread
        self.onQuoteInThread = onQuoteInThread
        self.onActiveReviewContextChanged = onActiveReviewContextChanged
        self.isTabActive = isTabActive
        self.refreshTick = refreshTick
        let initialURL = serverURL.wrappedValue
        _reviews = State(initialValue: LocalSnapshotCache.shared.loadReviews(for: initialURL) ?? [])
        _queueState = State(initialValue: ReviewQueueStore.load(for: initialURL))
    }

    // Selection & split-pane sidebar state
    @State private var activeTarget: SelectedReviewTarget? = nil
    @State private var selectedFilter: ReviewSidebarFilter = .all
    @State private var selectedScope: ReviewScopeFilter = .all
    @State private var selectedRepoPathFilter: String? = nil
    @State private var isSearchVisible: Bool = false
    @State private var searchText: String = ""
    @State private var isQueueDrawerExpanded: Bool = false
    @State private var isLocalReposExpanded: Bool = false

    // Session continuity & sheets
    @State private var pendingRestoreCommitSha: String? = nil
    @State private var pendingRestoreQuestionId: String? = nil
    @State private var hasAttemptedSessionRestore: Bool = false
    @State private var pushSheetReview: ReviewSummary? = nil
    @State private var showAddBranchSheet: Bool = false
    @State private var showSettings: Bool = false
    @State private var openReviewError: String? = nil
    @State private var preferencesVersion: Int = 0
    @State private var activeReviewReloadNonce: Int = 0
    @State private var activeReviewRefreshVersion: Int = 0
    @State private var latestServerReviewsVersion: Int = 0
    @State private var latestServerActiveSummary: ReviewSummary? = nil

    // Settings sheet draft state
    @State private var draftServerURL: String = ""
    @State private var draftFontSizePt: Int = Tunables.default.fontSizePt
    @State private var draftSliderValue: Double = Double(Tunables.default.fontSizePt)
    @State private var draftHasExplicitFontSize: Bool = false
    @State private var draftAutoSaveFontSize: Bool = true
    @State private var draftAgentBackend: String = ""
    @State private var draftTheme: String = "molokai"
    @State private var draftShowDecisionControls: Bool = false
    @State private var draftShowReadingGuide: Bool = false
    @State private var draftShowThumbRail: Bool = false
    @State private var draftRailSide: RailSide? = nil
    @State private var draftDictationBackendMode: DictationBackendMode = .onDeviceWhisper
    @State private var draftLocalWhisperModel: LocalWhisperModel = .defaultModel
    @State private var draftAudioInput: DictationAudioInputSelection? = nil
    @State private var savedDefaultFontSizePt: Int? = ReaderPreferencesStore.load().defaultFontSizePt
    @State private var savedDictationBackendMode: DictationBackendMode = ReaderPreferencesStore.load().dictationBackendMode
    @State private var savedLocalWhisperModel: LocalWhisperModel = ReaderPreferencesStore.load().localWhisperModel

    @FocusState private var isSearchFocused: Bool

    private static let fontSizePresets = [10, 11, 12, 13, 15]

    private struct RepoFilterOption: Identifiable, Hashable {
        let path: String
        let displayName: String
        var id: String { path }
    }

    private var api: RevueAPIClient {
        RevueAPIClient(baseURLString: serverURL)
    }

    private var allQueuedReviews: [ReviewSummary] {
        ReviewQueueHelper.orderedQueue(from: reviews, state: queueState)
    }

    private var allAttentionReviews: [ReviewSummary] {
        ReviewQueueHelper.attentionReviews(from: reviews, state: queueState)
    }

    private var allActiveBranches: [ReviewSummary] {
        ReviewQueueHelper.activeBranches(from: reviews, state: queueState)
    }

    private var filteredReviews: [ReviewSummary] {
        ReviewQueueHelper.filtered(
            reviews,
            state: queueState,
            filter: selectedFilter,
            scope: selectedScope,
            repoPath: selectedRepoPathFilter,
            searchQuery: searchText
        )
    }

    private var filteredQueuedReviews: [ReviewSummary] {
        ReviewQueueHelper.orderedQueue(from: filteredReviews, state: queueState)
    }

    private var filteredActiveBranches: [ReviewSummary] {
        ReviewQueueHelper.activeBranches(from: filteredReviews, state: queueState)
    }

    private var filteredIdleLocalRepos: [ReviewSummary] {
        ReviewQueueHelper.idleLocalRepos(from: filteredReviews, state: queueState)
    }

    private var filteredAttentionReviews: [ReviewSummary] {
        ReviewQueueHelper.attentionReviews(from: filteredReviews, state: queueState)
    }

    private var filteredDoneReviews: [ReviewSummary] {
        ReviewQueueHelper.doneReviews(from: filteredReviews, state: queueState)
    }

    private var totalQueuedCount: Int {
        allQueuedReviews.count
    }

    private var totalAttentionCount: Int {
        allAttentionReviews.count
    }

    private var activeLiveReviewSummary: ReviewSummary? {
        guard let currentID = activeTarget?.liveSummary?.id else { return nil }
        return reviews.first(where: { $0.id == currentID }) ?? activeTarget?.liveSummary
    }

    private var hasAnyFiltersActive: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || selectedRepoPathFilter != nil
            || selectedScope != .all
    }

    private var canReorderVisibleQueue: Bool {
        !hasAnyFiltersActive && filteredQueuedReviews.count > 1
    }

    private var shouldPollReviews: Bool {
        reviews.contains(where: \.hasActiveOrQueuedAgents)
    }

    private var repoFilterOptions: [RepoFilterOption] {
        var seen = Set<String>()
        var result: [RepoFilterOption] = []
        for rev in reviews {
            if !rev.repoPath.isEmpty && seen.insert(rev.repoPath).inserted {
                result.append(RepoFilterOption(path: rev.repoPath, displayName: rev.repoName))
            }
        }
        return result.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var selectedPrimaryFilterChipTitle: String {
        switch (selectedFilter, selectedScope) {
        case (.all, .all):
            return selectedScope.title
        case (.all, _):
            return selectedScope.title
        case (_, .all):
            return selectedFilter.title
        case (_, _):
            return "\(selectedFilter.title) · \(selectedScope.title)"
        }
    }

    private func sidebarFilterMenuTitle(for filter: ReviewSidebarFilter) -> String {
        switch filter {
        case .all:
            return "All Reviews"
        case .queue:
            return totalQueuedCount > 0 ? "Review Queue (\(totalQueuedCount))" : "Review Queue"
        case .attention:
            return totalAttentionCount > 0 ? "Needs Attention (\(totalAttentionCount))" : "Needs Attention"
        case .done:
            return "Done & Pushed"
        }
    }

    private var selectedRepoFilterLabel: String {
        guard let path = selectedRepoPathFilter else { return "All repos" }
        if let match = repoFilterOptions.first(where: { $0.path == path }) {
            return match.displayName
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private var embeddedQueueMenuItems: [EmbeddedQueueMenuItem] {
        let currentID = activeTarget?.liveSummary?.id
        return allQueuedReviews.enumerated().map { idx, rev in
            EmbeddedQueueMenuItem(
                id: rev.id,
                position: idx + 1,
                repoName: rev.repoName,
                branch: rev.branch,
                isCurrent: rev.id == currentID,
                hasActiveAgents: rev.hasActiveOrQueuedAgents
            )
        }
    }

    // MARK: - Body

    var body: some View {
        splitShell
            .tint(T3QueuePalette.accentBlue)
            .preferredColorScheme(.dark)
            .sheet(isPresented: $showSettings) {
                settingsSheetContent
            }
            .sheet(isPresented: $showAddBranchSheet) {
                AddReviewBranchSheetView(api: api) { entry, shouldOpen in
                    handleRegisteredBranch(entry, openImmediately: shouldOpen)
                }
            }
            .sheet(item: $pushSheetReview) { rev in
                PushBranchSheetView(
                    reviewId: rev.id,
                    repoName: rev.repoName,
                    branchName: rev.branch,
                    api: api,
                    onPushed: { _ in
                        Task { await refreshInbox(silent: true) }
                    },
                    onPullRequestCreated: { _ in
                        Task { await refreshInbox(silent: true) }
                    },
                    onUnregistered: {
                        handleReviewUnregistered(rev.id)
                    }
                )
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
            .task(id: serverURL) {
                let currentURL = serverURL
                queueSyncTail?.cancel()
                queueSyncTail = nil
                pendingQueueSyncCount = 0
                hasSyncedServerQueue = false
                queueState = ReviewQueueStore.load(for: currentURL)
                let prefs = ReaderPreferencesStore.load()
                savedDefaultFontSizePt = prefs.defaultFontSizePt
                savedDictationBackendMode = prefs.dictationBackendMode
                savedLocalWhisperModel = prefs.localWhisperModel

                if let cached = LocalSnapshotCache.shared.loadReviews(for: currentURL) {
                    if reviews != cached {
                        reviews = cached
                    }
                    restoreSavedSessionIfNeeded(from: cached, isCached: true)
                } else if !hasLoadedInitialData {
                    reviews = []
                }

                let ok = await refreshInbox(silent: hasLoadedInitialData)
                if ok && !Task.isCancelled && serverURL == currentURL {
                    hasLoadedInitialData = true
                }
            }
            .task(id: "\(serverURL):\(isTabActive && scenePhase == .active):\(shouldPollReviews)") {
                guard isTabActive && scenePhase == .active && shouldPollReviews else { return }
                var consecutiveFailures = 0
                while !Task.isCancelled {
                    let delayNs = PollBackoffPolicy.delayNanoseconds(
                        baseNs: 5_000_000_000,
                        consecutiveFailures: consecutiveFailures,
                        maxNs: 30_000_000_000
                    )
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled, isTabActive, scenePhase == .active, shouldPollReviews else { break }
                    let ok = await refreshInbox(silent: true)
                    consecutiveFailures = ok ? 0 : (consecutiveFailures + 1)
                }
            }
            .task(id: requestedReviewID) {
                guard let reqID = requestedReviewID, !reqID.isEmpty else { return }
                await openRequestedReview(id: reqID)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active && isTabActive {
                    Task { await refreshInbox(silent: true) }
                }
            }
            .onChange(of: refreshTick) { _, _ in
                if isTabActive {
                    Task { await refreshInbox(silent: true) }
                }
            }
            .onChange(of: isTabActive) { _, active in
                if !active {
                    isSearchFocused = false
                }
            }
            .onAppear {
                notifyActiveReviewContext()
            }
            .onChange(of: activeTarget) { _, _ in
                notifyActiveReviewContext()
            }
            .onChange(of: activeLiveReviewSummary) { _, _ in
                notifyActiveReviewContext()
            }
    }

    // MARK: - Responsive Split-Pane Shell

    private var splitShell: some View {
        T3SplitSidebarShell(
            isSidebarVisible: $isSidebarVisible,
            isTabActive: isTabActive,
            allowsEdgeOpen: activeTarget == nil,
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
            T3CodeSidebarTopBar(
                isLoading: isLoading && !reviews.isEmpty,
                threadsBadgeCount: queueBadgeCount,
                onTapBrand: {
                    hasAttemptedSessionRestore = true
                    ReviewSessionStore.clear()
                    activeTarget = nil
                    latestServerActiveSummary = nil
                },
                onOpenThreads: {
                    onSelectTab(.threads)
                }
            )

            T3CodeSectionBar(
                selectedTab: .reviews,
                onSelectTab: onSelectTab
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
                .accessibilityLabel("Search Reviews")

                T3CircleIconButton(
                    systemImage: "plus",
                    size: 30
                ) {
                    showAddBranchSheet = true
                }
                .accessibilityLabel("Add Branch to Review Queue")
                .accessibilityIdentifier("revue.reviews.addBranchButton")

                T3CircleIconButton(
                    systemImage: "gearshape",
                    size: 30
                ) {
                    loadSettingsDraft()
                    showSettings = true
                }
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("revue.inbox.settingsButton")
            }

            if isSearchVisible || !searchText.isEmpty {
                sidebarSearchBar
            }

            sidebarFilterPills

            if let errorMessage, !errorMessage.isEmpty {
                sidebarErrorStrip(errorMessage)
            }

            sidebarReviewList(collapseAfterSelect: collapseAfterSelect)
                .clipped()

            sidebarBottomDock(collapseAfterSelect: collapseAfterSelect)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3QueuePalette.sidebarBackground.ignoresSafeArea())
    }

    private var sidebarSearchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(T3QueuePalette.textTertiary)
            TextField("Filter by repo, branch, PR, or SHA", text: $searchText)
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
                Section("View") {
                    ForEach(ReviewSidebarFilter.allCases) { filter in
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
                Section("Branches") {
                    ForEach(ReviewScopeFilter.allCases) { scope in
                        Button {
                            selectedScope = scope
                        } label: {
                            if selectedScope == scope {
                                Label(scope.title, systemImage: "checkmark")
                            } else {
                                Text(scope.title)
                            }
                        }
                    }
                }
                Divider()
                Button {
                    Task { await refreshInbox() }
                } label: {
                    Label("Refresh Reviews", systemImage: "arrow.clockwise")
                }
                Button {
                    openBundledBTCD(collapseAfterSelect: false)
                } label: {
                    Label("Open Offline btcd Fixture", systemImage: "doc.text.magnifyingglass")
                }
            } label: {
                T3FilterChipLabel(
                    title: selectedPrimaryFilterChipTitle,
                    isFiltered: selectedFilter != .all || selectedScope != .all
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

    private func sidebarReviewList(collapseAfterSelect: Bool) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if isLoading && reviews.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Connecting to revued...")
                            .font(.system(size: 13))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                } else if filteredReviews.isEmpty {
                    sidebarEmptyState
                } else {
                    sidebarReviewGroups(collapseAfterSelect: collapseAfterSelect)
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await refreshInbox()
        }
    }

    @ViewBuilder
    private func sidebarReviewGroups(collapseAfterSelect: Bool) -> some View {
        switch selectedFilter {
        case .all:
            allFilterGroups(collapseAfterSelect: collapseAfterSelect)
        case .queue:
            queueFilterGroups(collapseAfterSelect: collapseAfterSelect)
        case .attention:
            sidebarSectionLabel("Needs Attention")
            ForEach(filteredAttentionReviews) { rev in
                sidebarReviewRow(
                    rev,
                    queueIndex: ReviewQueueHelper.queuePosition(of: rev.id, in: allQueuedReviews).map { $0 - 1 },
                    showInlineQueueControls: false,
                    collapseAfterSelect: collapseAfterSelect
                )
            }
        case .done:
            sidebarSectionLabel("Done & Pushed")
            ForEach(filteredDoneReviews) { rev in
                sidebarReviewRow(
                    rev,
                    queueIndex: nil,
                    showInlineQueueControls: false,
                    collapseAfterSelect: collapseAfterSelect
                )
            }
        }
    }

    @ViewBuilder
    private func allFilterGroups(collapseAfterSelect: Bool) -> some View {
        if !filteredQueuedReviews.isEmpty {
            sidebarSectionLabel("Review Queue")
            ForEach(filteredQueuedReviews) { rev in
                sidebarReviewRow(
                    rev,
                    queueIndex: ReviewQueueHelper.queuePosition(of: rev.id, in: allQueuedReviews).map { $0 - 1 },
                    showInlineQueueControls: false,
                    collapseAfterSelect: collapseAfterSelect
                )
            }
        }

        if !filteredActiveBranches.isEmpty {
            sidebarSectionLabel("Active Branches")
            ForEach(filteredActiveBranches) { rev in
                sidebarReviewRow(
                    rev,
                    queueIndex: nil,
                    showInlineQueueControls: false,
                    collapseAfterSelect: collapseAfterSelect
                )
            }
        }

        if !filteredIdleLocalRepos.isEmpty {
            let autoExpand = hasAnyFiltersActive || (filteredQueuedReviews.isEmpty && filteredActiveBranches.isEmpty)
            let isExpanded = autoExpand || isLocalReposExpanded
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isLocalReposExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text("Local Repos (\(filteredIdleLocalRepos.count))")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                    Spacer()
                    if !autoExpand {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(T3QueuePalette.textTertiary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(autoExpand)

            if isExpanded {
                ForEach(filteredIdleLocalRepos) { rev in
                    sidebarReviewRow(
                        rev,
                        queueIndex: nil,
                        showInlineQueueControls: false,
                        collapseAfterSelect: collapseAfterSelect
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func queueFilterGroups(collapseAfterSelect: Bool) -> some View {
        HStack(spacing: 6) {
            Text("Up Next · \(filteredQueuedReviews.count)")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(T3QueuePalette.textSecondary)
            Spacer()
            Button("Show All") {
                withAnimation(.easeInOut(duration: 0.14)) {
                    selectedFilter = .all
                }
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(T3QueuePalette.accentBlue)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)

        ForEach(filteredQueuedReviews) { rev in
            sidebarReviewRow(
                rev,
                queueIndex: ReviewQueueHelper.queuePosition(of: rev.id, in: allQueuedReviews).map { $0 - 1 },
                showInlineQueueControls: true,
                collapseAfterSelect: collapseAfterSelect
            )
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

    private func sidebarReviewRow(
        _ rev: ReviewSummary,
        queueIndex: Int?,
        showInlineQueueControls: Bool,
        collapseAfterSelect: Bool
    ) -> some View {
        let isSelected = (activeTarget?.id == rev.id)
        let isQueued = ReviewQueueHelper.isInQueue(rev, state: queueState)
        let isSettled = ReviewQueueHelper.isSettled(rev, state: queueState)
        let displayPos: Int? = queueIndex.map { $0 + 1 }
        let timestamp = WorkSessionQueueHelper.compactRelativeTime(from: rev.updatedAt)
        let showQuickEnqueueButton = !isQueued && !isSettled

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 2) {
                Button {
                    selectReview(rev, collapseAfterSelect: collapseAfterSelect)
                } label: {
                    HStack(alignment: .top, spacing: 9) {
                        T3RepoMonogramBadge(
                            name: rev.repoName,
                            colorKey: rev.repoPath,
                            size: 20
                        )
                        .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 2.5) {
                            Text(rev.repoName)
                                .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(
                                    isSettled ? T3QueuePalette.textSecondary : T3QueuePalette.textPrimary
                                )
                                .lineLimit(1)

                            Text(branchSubtitle(for: rev))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(T3QueuePalette.textSecondary)
                                .lineLimit(1)

                            sidebarRowStatusLine(rev)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .trailing, spacing: 6) {
                            if let displayPos, isQueued {
                                Text("#\(displayPos)")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(isSelected ? T3QueuePalette.accentBlue : T3QueuePalette.queuedAmber)
                            } else if !timestamp.isEmpty {
                                Text(timestamp)
                                    .font(.system(size: 11.5, weight: .regular))
                                    .monospacedDigit()
                                    .foregroundStyle(T3QueuePalette.textSecondary)
                            }

                            sidebarRowStatusGlyph(rev, isSettled: isSettled)
                        }
                        .padding(.top, 1)
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, showQuickEnqueueButton ? 4 : 10)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showQuickEnqueueButton {
                    Button {
                        enqueueReview(rev, atTop: false)
                    } label: {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(T3QueuePalette.textTertiary)
                            .frame(width: 28, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                    .accessibilityLabel("Add \(rev.repoName) to Review Queue")
                }
            }

            if showInlineQueueControls, let queueIndex {
                sidebarInlineQueueControls(rev: rev, index: queueIndex)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isSelected ? T3QueuePalette.elevatedSurface : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isSelected ? T3QueuePalette.accentBlue.opacity(0.38) : Color.clear, lineWidth: 1)
        )
        .padding(.horizontal, 8)
        .contextMenu {
            sidebarRowContextMenu(rev: rev, isQueued: isQueued, isSettled: isSettled)
        }
    }

    private func branchSubtitle(for rev: ReviewSummary) -> String {
        if let cmp = rev.compareRef, !cmp.isEmpty {
            return "\(rev.branch) · vs \(ReviewQueueHelper.compactRefLabel(cmp))"
        }
        return rev.branch
    }

    @ViewBuilder
    private func sidebarRowStatusLine(_ rev: ReviewSummary) -> some View {
        if rev.runningEdits > 0 || rev.queuedEdits > 0 {
            Text(Self.editBadgeLabel(running: rev.runningEdits, queued: rev.queuedEdits))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.teal)
                .lineLimit(1)
        } else if rev.runningQuestions > 0 || rev.queuedQuestions > 0 {
            Text(Self.askBadgeLabel(running: rev.runningQuestions, queued: rev.queuedQuestions))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(T3QueuePalette.accentBlue)
                .lineLimit(1)
        } else if rev.needsRepush {
            HStack(spacing: 4) {
                Circle()
                    .fill(T3QueuePalette.queuedAmber)
                    .frame(width: 5, height: 5)
                Text("Re-push · \(rev.commitCount)c")
                    .font(.system(size: 11))
                    .foregroundStyle(T3QueuePalette.queuedAmber)
                    .lineLimit(1)
            }
        } else if let pr = rev.prNumber, pr > 0 {
            HStack(spacing: 4) {
                Circle()
                    .fill(rev.isPushedUpToDate ? T3QueuePalette.readyGreen : Color.purple)
                    .frame(width: 5, height: 5)
                Text(rev.isPushedUpToDate ? "PR #\(pr) · Pushed" : "PR #\(pr) · \(rev.commitCount)c")
                    .font(.system(size: 11))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .lineLimit(1)
            }
        } else if rev.commitCount > 0 {
            HStack(spacing: 4) {
                Circle()
                    .fill(commitProgressDotColor(rev))
                    .frame(width: 5, height: 5)
                Text(commitProgressLabel(rev))
                    .font(.system(size: 11))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .lineLimit(1)
            }
        } else {
            Text("HEAD explore")
                .font(.system(size: 11))
                .foregroundStyle(T3QueuePalette.textTertiary)
                .lineLimit(1)
        }
    }

    private func commitProgressDotColor(_ rev: ReviewSummary) -> Color {
        if rev.rejected > 0 { return T3QueuePalette.errorRed }
        if rev.isPushedUpToDate || (rev.commitCount > 0 && rev.approved == rev.commitCount) {
            return T3QueuePalette.readyGreen
        }
        if rev.registered { return T3QueuePalette.accentBlue }
        return T3QueuePalette.textTertiary
    }

    private func commitProgressLabel(_ rev: ReviewSummary) -> String {
        if rev.approved > 0 || rev.rejected > 0 {
            return "\(rev.commitCount)c · ✓\(rev.approved) ✗\(rev.rejected) •\(rev.pending)"
        }
        if rev.isPushedUpToDate {
            return "\(rev.commitCount)c · Pushed"
        }
        let suffix = rev.commitCount == 1 ? "commit" : "commits"
        return "\(rev.commitCount) \(suffix)"
    }

    @ViewBuilder
    private func sidebarRowStatusGlyph(_ rev: ReviewSummary, isSettled: Bool) -> some View {
        if rev.hasRunningAgents {
            ProgressView()
                .controlSize(.mini)
                .tint(T3QueuePalette.accentBlue)
                .frame(width: 15, height: 15)
        } else if isSettled {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(T3QueuePalette.textTertiary)
        } else if rev.needsRepush {
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(T3QueuePalette.queuedAmber)
        } else if rev.isPushedUpToDate {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(T3QueuePalette.readyGreen)
        } else if rev.registered {
            Image(systemName: "paperplane.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(Color.cyan.opacity(0.85))
        }
    }

    private func sidebarInlineQueueControls(rev: ReviewSummary, index: Int) -> some View {
        HStack(spacing: 6) {
            if canReorderVisibleQueue {
                Button {
                    moveReviewInQueue(rev, delta: -1)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .frame(width: 24, height: 22)
                        .background(Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(index == 0)
                .opacity(index == 0 ? 0.35 : 1.0)

                Button {
                    moveReviewInQueue(rev, delta: 1)
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .frame(width: 24, height: 22)
                        .background(Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(index + 1 >= allQueuedReviews.count)
                .opacity(index + 1 >= allQueuedReviews.count ? 0.35 : 1.0)
            }

            if index > 0 {
                Button {
                    promoteReviewToTop(rev)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.to.line")
                            .font(.system(size: 9, weight: .bold))
                        Text("Top")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(T3QueuePalette.accentBlue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(T3QueuePalette.accentBlue.opacity(0.14))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                markReviewDone(rev, advanceIfCurrent: true)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9.5, weight: .bold))
                    Text("Done")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(T3QueuePalette.readyGreen)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(T3QueuePalette.readyGreen.opacity(0.14))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                dequeueReview(rev)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .frame(width: 24, height: 22)
                    .background(Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove from Review Queue")
        }
        .padding(.leading, 39)
        .padding(.trailing, 10)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func sidebarRowContextMenu(
        rev: ReviewSummary,
        isQueued: Bool,
        isSettled: Bool
    ) -> some View {
        if isQueued {
            if let pos = ReviewQueueHelper.queuePosition(of: rev.id, in: allQueuedReviews) {
                if pos > 1 {
                    Button {
                        promoteReviewToTop(rev)
                    } label: {
                        Label("Move to Top (#1)", systemImage: "arrow.up.to.line")
                    }
                    Button {
                        moveReviewInQueue(rev, delta: -1)
                    } label: {
                        Label("Move Up in Queue", systemImage: "arrow.up")
                    }
                }
                if pos < allQueuedReviews.count {
                    Button {
                        moveReviewInQueue(rev, delta: 1)
                    } label: {
                        Label("Move Down in Queue", systemImage: "arrow.down")
                    }
                }
            }
            Button {
                dequeueReview(rev)
            } label: {
                Label("Remove from Queue", systemImage: "minus.circle")
            }
        } else {
            Button {
                enqueueReview(rev, atTop: true)
            } label: {
                Label("Review Next (#1 in Queue)", systemImage: "text.insert")
            }
            Button {
                enqueueReview(rev, atTop: false)
            } label: {
                Label("Add to Review Queue", systemImage: "plus.circle")
            }
        }

        Divider()

        if isSettled {
            Button {
                reopenReview(rev, enqueueAtTop: true)
            } label: {
                Label("Reopen in Queue", systemImage: "arrow.uturn.left")
            }
        } else {
            Button {
                markReviewDone(rev, advanceIfCurrent: true)
            } label: {
                Label("Mark Done (Settle)", systemImage: "checkmark.circle")
            }
        }

        Divider()

        Button {
            pushSheetReview = rev
        } label: {
            Label("Push to GitHub...", systemImage: "arrow.up.circle.fill")
        }

        if let prURLStr = rev.prUrl, let prURL = URL(string: prURLStr) {
            Button {
                UIApplication.shared.open(prURL)
            } label: {
                Label(Self.openPRMenuLabel(number: rev.prNumber), systemImage: "arrow.up.right.square")
            }
        }

        if rev.registered {
            Button(role: .destructive) {
                Task { await unregisterReview(rev.id) }
            } label: {
                Label("Remove from Sent", systemImage: "trash")
            }
        }
    }

    private var sidebarEmptyState: some View {
        let hasFilters = hasAnyFiltersActive || selectedFilter != .all
        return VStack(alignment: .leading, spacing: 8) {
            Text(hasAnyFiltersActive ? "No matching reviews" : emptyFilterTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(T3QueuePalette.textSecondary)

            if hasFilters {
                Button(hasAnyFiltersActive ? "Clear filters" : "Show All Reviews") {
                    searchText = ""
                    selectedRepoPathFilter = nil
                    selectedScope = .all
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
        case .all: return "No live reviews loaded. Pull to refresh or tap + to add a branch."
        case .queue: return "Review Queue is empty. Tap + or long-press any branch to add it."
        case .attention: return "No running agents or branches needing attention."
        case .done: return "No completed or pushed reviews yet."
        }
    }

    // MARK: - Sidebar Bottom Queue Dock

    private func sidebarBottomDock(collapseAfterSelect: Bool) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 1)

            if isQueueDrawerExpanded {
                reviewQueueQuickTray(collapseAfterSelect: collapseAfterSelect)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            queueFooterRow
        }
        .clipped()
        .background {
            T3QueuePalette.sidebarBackground
                .ignoresSafeArea(.container, edges: .bottom)
        }
        .animation(.easeInOut(duration: 0.16), value: isQueueDrawerExpanded)
    }

    private var queueFooterRow: some View {
        Button {
            isQueueDrawerExpanded.toggle()
        } label: {
            HStack(spacing: 6) {
                if totalAttentionCount > 0 {
                    Circle()
                        .fill(T3QueuePalette.accentBlue)
                        .frame(width: 6, height: 6)
                } else if totalQueuedCount > 0 {
                    Circle()
                        .fill(T3QueuePalette.queuedAmber)
                        .frame(width: 6, height: 6)
                }

                Text("Review Queue")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3QueuePalette.textSecondary)

                Spacer()

                Text("\(totalQueuedCount)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(T3QueuePalette.textSecondary)

                Image(systemName: isQueueDrawerExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textTertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func reviewQueueQuickTray(collapseAfterSelect: Bool) -> some View {
        let canAdvance = ReviewQueueHelper.nextReview(
            after: activeTarget?.liveSummary?.id,
            in: allQueuedReviews
        ) != nil
        let activeLive = activeLiveReviewSummary

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(totalQueuedCount) queued · \(reviews.count) total")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Spacer()
                Button {
                    Task { await refreshInbox() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("revue.reviews.refreshButton")
            }

            HStack(spacing: 7) {
                if canAdvance {
                    Button {
                        openNextInQueue(collapseAfterSelect: collapseAfterSelect)
                        isQueueDrawerExpanded = false
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .bold))
                            Text("Next")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(T3QueuePalette.accentBlue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(T3QueuePalette.accentBlue.opacity(0.15))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("revue.reviews.nextInQueueButton")
                }

                if let activeLive {
                    Button {
                        markReviewDone(activeLive, advanceIfCurrent: true, collapseAfterSelect: collapseAfterSelect)
                        isQueueDrawerExpanded = false
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                            Text("Done → Next")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(T3QueuePalette.readyGreen)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(T3QueuePalette.readyGreen.opacity(0.15))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            selectedFilter = (selectedFilter == .queue) ? .all : .queue
                        }
                        isQueueDrawerExpanded = false
                    } label: {
                        Text(selectedFilter == .queue ? "Show All" : "Manage Queue")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(T3QueuePalette.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.08))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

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
        if let target = activeTarget {
            ReviewReaderCover(
                target: target,
                serverURL: serverURL,
                restoreCommitSha: pendingRestoreCommitSha,
                restoreQuestionId: pendingRestoreQuestionId,
                embeddedInSplitView: true,
                isSidebarVisible: isSidebarVisible,
                isTabActive: isTabActive,
                queueItems: embeddedQueueMenuItems,
                queueBadgeCount: queueBadgeCount,
                companionThreadMode: companionMode,
                hasLinkedThread: hasLinkedThreadForActiveReview,
                hasUnsentThreadDraft: hasUnsentThreadDraft,
                preferencesVersion: preferencesVersion,
                observedServerSummary: (latestServerActiveSummary?.id == target.id) ? latestServerActiveSummary : nil,
                observedServerSummaryVersion: (latestServerActiveSummary?.id == target.id) ? latestServerReviewsVersion : 0,
                manualRefreshVersion: activeReviewRefreshVersion,
                onToggleSidebar: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isSidebarVisible.toggle()
                    }
                },
                onSelectWorkspaceTab: onSelectTab,
                onToggleCompanionThread: onToggleCompanionThread,
                onOpenNewCompanionThread: onOpenNewCompanionThread,
                onQuoteInThread: onQuoteInThread,
                onSelectReviewById: { revID in
                    if let match = reviews.first(where: { $0.id == revID }) {
                        selectReview(match, collapseAfterSelect: false)
                    }
                },
                onNextInQueue: {
                    openNextInQueue(collapseAfterSelect: false)
                },
                onMarkDoneAndNext: {
                    if let current = activeLiveReviewSummary {
                        markReviewDone(current, advanceIfCurrent: true)
                    }
                },
                onReviewMutated: {
                    Task { await refreshInbox(silent: true) }
                },
                onDismiss: {
                    ReviewSessionStore.clear()
                    pendingRestoreCommitSha = nil
                    pendingRestoreQuestionId = nil
                    activeTarget = nil
                    latestServerActiveSummary = nil
                    reloadSavedPreferenceBadges()
                    Task { await refreshInbox(silent: true) }
                }
            )
            .clipped()
            .id("\(serverURL):\(target.id):\(activeReviewReloadNonce)")
        } else {
            ReviewOverviewPane(
                serverURL: serverURL,
                isSidebarVisible: isSidebarVisible,
                isLoading: isLoading,
                errorMessage: errorMessage,
                queuedReviews: allQueuedReviews,
                activeBranches: allActiveBranches,
                totalReviewCount: reviews.count,
                queueBadgeCount: queueBadgeCount,
                companionMode: companionMode,
                hasUnsentThreadDraft: hasUnsentThreadDraft,
                showWhisperBanner: shouldShowInboxWhisperBanner,
                localWhisperModel: savedLocalWhisperModel,
                whisperEngine: whisperEngine,
                onToggleSidebar: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isSidebarVisible.toggle()
                    }
                },
                onSelectWorkspaceTab: onSelectTab,
                onToggleCompanionThread: onToggleCompanionThread,
                onOpenNewCompanionThread: onOpenNewCompanionThread,
                onSelectReview: { rev in
                    selectReview(rev, collapseAfterSelect: false)
                },
                onOpenBundledBTCD: {
                    openBundledBTCD(collapseAfterSelect: false)
                },
                onOpenAddBranch: {
                    showAddBranchSheet = true
                },
                onOpenSettings: {
                    loadSettingsDraft()
                    showSettings = true
                },
                onRefresh: {
                    Task { await refreshInbox() }
                }
            )
        }
    }

    // MARK: - Queue Actions & Selection

    private func persistQueueState() {
        ReviewQueueStore.save(queueState, for: serverURL)
    }

    private func selectReview(
        _ rev: ReviewSummary,
        collapseAfterSelect: Bool,
        refreshIfAlreadySelected: Bool = true
    ) {
        hasAttemptedSessionRestore = true
        pendingRestoreCommitSha = nil
        pendingRestoreQuestionId = nil
        let isReselectingCurrent = (activeTarget?.id == rev.id)
        activeTarget = .live(rev)
        if isReselectingCurrent {
            if refreshIfAlreadySelected {
                activeReviewRefreshVersion += 1
                Task { await refreshInbox(silent: true) }
            }
        } else {
            latestServerActiveSummary = nil
        }
        if collapseAfterSelect {
            withAnimation(.easeInOut(duration: 0.2)) {
                isSidebarVisible = false
            }
        }
    }

    private func openBundledBTCD(collapseAfterSelect: Bool) {
        hasAttemptedSessionRestore = true
        pendingRestoreCommitSha = nil
        pendingRestoreQuestionId = nil
        activeTarget = .bundledBTCD
        latestServerActiveSummary = nil
        if collapseAfterSelect {
            withAnimation(.easeInOut(duration: 0.2)) {
                isSidebarVisible = false
            }
        }
    }

    private func enqueueReview(_ rev: ReviewSummary, atTop: Bool) {
        let preState = queueState
        let currentIDs = allQueuedReviews.map(\.id)
        ReviewQueueHelper.enqueue(
            reviewID: rev.id,
            isRegistered: rev.registered,
            atTop: atTop,
            currentQueueIDs: currentIDs,
            state: &queueState
        )
        persistQueueState()
        syncQueueActionToServer(
            preMutationState: preState,
            action: ReviewQueueActionPayload(
                action: "enqueue",
                reviewId: rev.id,
                atTop: atTop,
                currentQueueIds: currentIDs
            )
        )
    }

    private func dequeueReview(_ rev: ReviewSummary) {
        let preState = queueState
        ReviewQueueHelper.dequeue(
            reviewID: rev.id,
            isRegistered: rev.registered,
            state: &queueState
        )
        persistQueueState()
        syncQueueActionToServer(
            preMutationState: preState,
            action: ReviewQueueActionPayload(
                action: "dequeue",
                reviewId: rev.id
            )
        )
    }

    private func moveReviewInQueue(_ rev: ReviewSummary, delta: Int) {
        let preState = queueState
        let currentIDs = allQueuedReviews.map(\.id)
        if ReviewQueueHelper.moveInQueue(
            reviewID: rev.id,
            delta: delta,
            currentQueueIDs: currentIDs,
            state: &queueState
        ) {
            persistQueueState()
            syncQueueActionToServer(
                preMutationState: preState,
                action: ReviewQueueActionPayload(
                    action: "move",
                    reviewId: rev.id,
                    delta: delta,
                    currentQueueIds: currentIDs
                )
            )
        }
    }

    private func promoteReviewToTop(_ rev: ReviewSummary) {
        let preState = queueState
        let currentIDs = allQueuedReviews.map(\.id)
        ReviewQueueHelper.moveToTop(
            reviewID: rev.id,
            currentQueueIDs: currentIDs,
            state: &queueState
        )
        persistQueueState()
        syncQueueActionToServer(
            preMutationState: preState,
            action: ReviewQueueActionPayload(
                action: "move_to_top",
                reviewId: rev.id,
                currentQueueIds: currentIDs
            )
        )
    }

    private func markReviewDone(
        _ rev: ReviewSummary,
        advanceIfCurrent: Bool,
        collapseAfterSelect: Bool = false
    ) {
        let preState = queueState
        let wasCurrent = (activeTarget?.id == rev.id)
        let nextTarget = wasCurrent
            ? ReviewQueueHelper.nextReviewAfterSettling(currentID: rev.id, in: allQueuedReviews)
            : nil

        ReviewQueueHelper.settle(review: rev, state: &queueState)
        persistQueueState()
        syncQueueActionToServer(
            preMutationState: preState,
            action: ReviewQueueActionPayload(
                action: "settle",
                reviewId: rev.id,
                headSha: rev.headSha
            )
        )

        if advanceIfCurrent && wasCurrent {
            if let nextTarget {
                selectReview(nextTarget, collapseAfterSelect: collapseAfterSelect)
            } else {
                ReviewSessionStore.clear()
                activeTarget = nil
                latestServerActiveSummary = nil
            }
        }
    }

    private func reopenReview(_ rev: ReviewSummary, enqueueAtTop: Bool) {
        let preState = queueState
        let currentIDs = allQueuedReviews.map(\.id)
        ReviewQueueHelper.reopen(
            reviewID: rev.id,
            isRegistered: rev.registered,
            enqueueAtTop: enqueueAtTop,
            currentQueueIDs: currentIDs,
            state: &queueState
        )
        persistQueueState()
        syncQueueActionToServer(
            preMutationState: preState,
            action: ReviewQueueActionPayload(
                action: "reopen",
                reviewId: rev.id,
                atTop: enqueueAtTop,
                currentQueueIds: enqueueAtTop ? currentIDs : nil
            )
        )
    }

    private func syncQueueActionToServer(
        preMutationState: ReviewQueueState,
        action: ReviewQueueActionPayload
    ) {
        queueMutationGeneration += 1
        let myGeneration = queueMutationGeneration
        pendingQueueSyncCount += 1
        let targetURL = serverURL
        let shouldSeedIfUninitialized = !hasSyncedServerQueue && !preMutationState.isEmpty
        let previousTask = queueSyncTail
        let client = RevueAPIClient(baseURLString: targetURL)

        queueSyncTail = Task { @MainActor in
            await previousTask?.value
            defer {
                if serverURL == targetURL {
                    pendingQueueSyncCount = max(0, pendingQueueSyncCount - 1)
                }
            }
            guard !Task.isCancelled, serverURL == targetURL else { return }
            do {
                if shouldSeedIfUninitialized && !hasSyncedServerQueue {
                    _ = try await client.putReviewQueue(preMutationState, onlyIfUninitialized: true)
                    guard !Task.isCancelled, serverURL == targetURL else { return }
                    hasSyncedServerQueue = true
                }
                let updated = try await client.applyReviewQueueAction(action)
                guard !Task.isCancelled, serverURL == targetURL else { return }
                hasSyncedServerQueue = true
                if pendingQueueSyncCount <= 1 && myGeneration == queueMutationGeneration {
                    let serverState = updated.asQueueState
                    if queueState != serverState {
                        queueState = serverState
                    }
                    ReviewQueueStore.save(serverState, for: targetURL)
                }
            } catch {
                // Keep optimistic local queueState cached in UserDefaults; next refresh reconciles with server.
            }
        }
    }

    private func migrateLocalQueueToServer(_ localState: ReviewQueueState, for targetURL: String) {
        queueMutationGeneration += 1
        let myGeneration = queueMutationGeneration
        pendingQueueSyncCount += 1
        let previousTask = queueSyncTail
        let client = RevueAPIClient(baseURLString: targetURL)

        queueSyncTail = Task { @MainActor in
            await previousTask?.value
            defer {
                if serverURL == targetURL {
                    pendingQueueSyncCount = max(0, pendingQueueSyncCount - 1)
                }
            }
            guard !Task.isCancelled, serverURL == targetURL else { return }
            do {
                let res = try await client.putReviewQueue(localState, onlyIfUninitialized: true)
                guard !Task.isCancelled, serverURL == targetURL else { return }
                hasSyncedServerQueue = true
                if pendingQueueSyncCount <= 1 && myGeneration == queueMutationGeneration {
                    let serverState = res.queue.asQueueState
                    if queueState != serverState {
                        queueState = serverState
                    }
                    ReviewQueueStore.save(serverState, for: targetURL)
                }
            } catch {
                // Retry automatically on next refresh while server remains uninitialized.
            }
        }
    }

    private func openNextInQueue(collapseAfterSelect: Bool) {
        guard let next = ReviewQueueHelper.nextReview(
            after: activeTarget?.liveSummary?.id,
            in: allQueuedReviews
        ) else {
            return
        }
        selectReview(next, collapseAfterSelect: collapseAfterSelect)
    }

    private func handleRegisteredBranch(_ entry: RegisteredReviewEntry, openImmediately: Bool) {
        queueMutationGeneration += 1
        let currentIDs = allQueuedReviews.map(\.id)
        ReviewQueueHelper.enqueue(
            reviewID: entry.id,
            isRegistered: true,
            atTop: true,
            currentQueueIDs: currentIDs,
            state: &queueState
        )
        persistQueueState()
        Task {
            await refreshInbox(silent: true)
            if openImmediately, let match = reviews.first(where: { $0.id == entry.id }) {
                selectReview(match, collapseAfterSelect: false)
            }
        }
    }

    private func notifyActiveReviewContext() {
        let snapshot = activeLiveReviewSummary.map { ReviewContextSnapshot(summary: $0) }
        onActiveReviewContextChanged?(snapshot, activeTarget != nil)
    }

    private func ensureReviewQueuedIfNeeded(_ match: ReviewSummary) {
        if ReviewQueueHelper.isSettled(match, state: queueState) {
            reopenReview(match, enqueueAtTop: true)
        } else if !ReviewQueueHelper.isInQueue(match, state: queueState) {
            enqueueReview(match, atTop: true)
        }
    }

    private func openRequestedReview(id reviewID: String) async {
        defer {
            if requestedReviewID == reviewID {
                requestedReviewID = nil
            }
        }
        let action = CompanionReviewSwitchPolicy.action(
            requestedReviewID: reviewID,
            activeReviewID: activeTarget?.liveSummary?.id,
            availableReviewIDs: reviews.map(\.id)
        )
        switch action {
        case .keepMountedAndRefresh:
            if let match = reviews.first(where: { $0.id == reviewID }) {
                ensureReviewQueuedIfNeeded(match)
            }
            // Keep the mounted ReviewShellViewController intact (preserving scroll offset,
            // dive stack, compare mode, and peek card) and trigger a non-destructive refresh.
            activeReviewRefreshVersion += 1
            Task { await refreshInbox(silent: true) }

        case let .selectImmediatelyThenRefresh(matchID):
            if let match = reviews.first(where: { $0.id == matchID }) {
                ensureReviewQueuedIfNeeded(match)
                selectReview(match, collapseAfterSelect: false, refreshIfAlreadySelected: false)
            }
            Task { await refreshInbox(silent: true) }

        case .fetchThenSelect:
            let ok = await refreshInbox(silent: true)
            if let match = reviews.first(where: { $0.id == reviewID }) {
                ensureReviewQueuedIfNeeded(match)
                if activeTarget?.id == match.id {
                    activeReviewRefreshVersion += 1
                } else {
                    selectReview(match, collapseAfterSelect: false, refreshIfAlreadySelected: false)
                }
            } else if ok {
                openReviewError = "Review branch \(reviewID) is not registered yet. Wait for the worktree to initialize and try again."
            } else {
                openReviewError = errorMessage ?? "Unable to reach revued to open branch \(reviewID)."
            }
        }
    }

    // MARK: - Networking

    @discardableResult
    private func refreshInbox(silent: Bool = false) async -> Bool {
        refreshRequestID += 1
        let reqID = refreshRequestID
        let requestedURL = serverURL
        let startQueueGeneration = queueMutationGeneration
        if !silent {
            activeVisibleRefreshCount += 1
            isLoading = true
        }
        defer {
            if !silent {
                activeVisibleRefreshCount = max(0, activeVisibleRefreshCount - 1)
                isLoading = activeVisibleRefreshCount > 0
            }
        }
        let client = RevueAPIClient(baseURLString: requestedURL)
        do {
            let response = try await client.listReviewsWithQueue()
            let list = response.reviews
            guard !Task.isCancelled, serverURL == requestedURL else {
                return false
            }
            if reqID > appliedRefreshRequestID {
                appliedRefreshRequestID = reqID
                latestServerReviewsVersion += 1
                LocalSnapshotCache.shared.saveReviews(list, for: requestedURL)
                if reviews != list {
                    reviews = list
                }
                switch ReviewQueueHelper.reconcileServerQueue(
                    serverSnapshot: response.queue,
                    localState: queueState,
                    requestStartGeneration: startQueueGeneration,
                    currentGeneration: queueMutationGeneration,
                    pendingSyncCount: pendingQueueSyncCount
                ) {
                case .keepLocal:
                    break
                case let .migrateLocalToServer(localToSeed):
                    migrateLocalQueueToServer(localToSeed, for: requestedURL)
                case let .adoptServer(serverState):
                    hasSyncedServerQueue = true
                    if queueState != serverState {
                        queueState = serverState
                    }
                    ReviewQueueStore.save(serverState, for: requestedURL)
                }
                if case let .live(openSummary) = activeTarget {
                    if let updated = list.first(where: { $0.id == openSummary.id }) {
                        if updated != openSummary {
                            activeTarget = .live(updated)
                        }
                        latestServerActiveSummary = updated
                    } else {
                        ReviewSessionStore.clear()
                        activeTarget = nil
                        latestServerActiveSummary = nil
                    }
                } else {
                    latestServerActiveSummary = nil
                }
                if errorMessage != nil {
                    errorMessage = nil
                }
                restoreSavedSessionIfNeeded(from: list, isCached: false)
            }
            return true
        } catch {
            guard !Task.isCancelled, serverURL == requestedURL else {
                return false
            }
            if !silent && reqID >= appliedRefreshRequestID {
                if reviews.isEmpty {
                    errorMessage = "Offline or unreachable: \(error.localizedDescription)"
                } else {
                    errorMessage = "Showing cached list — offline: \(error.localizedDescription)"
                }
            }
            return false
        }
    }

    private func handleReviewUnregistered(_ id: String) {
        queueMutationGeneration += 1
        let next = (activeTarget?.id == id)
            ? ReviewQueueHelper.nextReviewAfterSettling(currentID: id, in: allQueuedReviews)
            : nil
        ReviewQueueHelper.removeTracking(reviewID: id, state: &queueState)
        persistQueueState()
        if activeTarget?.id == id {
            if let next {
                selectReview(next, collapseAfterSelect: false)
            } else {
                ReviewSessionStore.clear()
                activeTarget = nil
                latestServerActiveSummary = nil
            }
        }
        Task { await refreshInbox(silent: true) }
    }

    private func unregisterReview(_ id: String) async {
        do {
            try await api.unregisterReview(reviewId: id)
            handleReviewUnregistered(id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func restoreSavedSessionIfNeeded(from list: [ReviewSummary], isCached: Bool = false) {
        guard !hasAttemptedSessionRestore, activeTarget == nil, requestedReviewID == nil else { return }
        guard let snap = ReviewSessionStore.load(),
              ReviewSessionContinuity.isRestorable(
                  snapshot: snap,
                  currentServerURL: serverURL,
                  nowEpochSec: Date().timeIntervalSince1970
              ) else {
            hasAttemptedSessionRestore = true
            return
        }
        guard let match = list.first(where: { $0.id == snap.reviewId }) else {
            if !isCached {
                hasAttemptedSessionRestore = true
            }
            return
        }
        hasAttemptedSessionRestore = true
        pendingRestoreCommitSha = snap.commitSha
        pendingRestoreQuestionId = snap.activeQuestionId
        activeTarget = .live(match)
    }

    private func reloadSavedPreferenceBadges() {
        let reloaded = ReaderPreferencesStore.load()
        savedDefaultFontSizePt = reloaded.defaultFontSizePt
        savedDictationBackendMode = reloaded.dictationBackendMode
        savedLocalWhisperModel = reloaded.localWhisperModel
    }

    // MARK: - Settings Sheet

    private var settingsSheetContent: some View {
        NavigationStack {
            Form {
                settingsTextSizeSection
                settingsAgentSection
                settingsWhisperSection
                settingsLayoutSection
                settingsServerSection
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveSettingsDraft()
                    }
                    .accessibilityIdentifier("revue.settings.saveButton")
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showSettings = false }
                }
            }
        }
    }

    private var settingsTextSizeSection: some View {
        Section {
            Stepper {
                HStack {
                    Text("Code Text Size")
                    Spacer()
                    Text("\(draftFontSizePt) pt")
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.cyan)
                    if !draftHasExplicitFontSize {
                        Text("(default)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } onIncrement: {
                if draftFontSizePt < ReaderPreferences.supportedMaxFontSizePt {
                    setDraftFontSize(draftFontSizePt + 1, explicit: true)
                }
            } onDecrement: {
                if draftFontSizePt > ReaderPreferences.supportedMinFontSizePt {
                    setDraftFontSize(draftFontSizePt - 1, explicit: true)
                }
            }
            .accessibilityIdentifier("revue.settings.fontSizeStepper")

            Slider(
                value: $draftSliderValue,
                in: Double(ReaderPreferences.supportedMinFontSizePt)...Double(ReaderPreferences.supportedMaxFontSizePt),
                step: 1
            )
            .onChange(of: draftSliderValue) { _, newValue in
                let rounded = Int(newValue.rounded())
                if rounded != draftFontSizePt {
                    draftFontSizePt = rounded
                    draftHasExplicitFontSize = true
                }
            }
            .accessibilityIdentifier("revue.settings.fontSizeSlider")

            HStack(spacing: 8) {
                ForEach(Self.fontSizePresets, id: \.self) { sizePt in
                    if draftFontSizePt == sizePt {
                        Button("\(sizePt)pt") {
                            setDraftFontSize(sizePt, explicit: true)
                        }
                        .font(.system(.footnote, design: .monospaced).weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                    } else {
                        Button("\(sizePt)pt") {
                            setDraftFontSize(sizePt, explicit: true)
                        }
                        .font(.system(.footnote, design: .monospaced))
                        .frame(maxWidth: .infinity)
                        .buttonStyle(.bordered)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("func checkBlockHeader(header *wire.BlockHeader) error {")
                Text("    if header.Timestamp.After(maxAllowedTime) {")
                Text("        return ruleError(ErrTimeTooNew, \"future\")")
            }
            .font(Font(CodeCanvasView.resolveFont(name: Tunables.default.fontFamily, size: CGFloat(draftFontSizePt))))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(uiColor: ThemePalette.molokai.background))
            .foregroundStyle(Color(uiColor: ThemePalette.molokai.textPrimary))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Toggle("Auto-save pinch-to-zoom as default", isOn: $draftAutoSaveFontSize)
                .accessibilityIdentifier("revue.settings.autoSaveToggle")

            if draftHasExplicitFontSize {
                Button("Reset to Server Default (\(Tunables.default.fontSizePt) pt)", role: .destructive) {
                    setDraftFontSize(Tunables.default.fontSizePt, explicit: false)
                }
                .accessibilityIdentifier("revue.settings.resetFontSize")
            }
        } header: {
            Text("Default Text Size")
        } footer: {
            Text("Used whenever you open a review. When auto-save is on, pinching to resize inside a diff updates your saved default automatically.")
        }
    }

    private var settingsAgentSection: some View {
        Section {
            Picker("Default Agent CLI", selection: $draftAgentBackend) {
                Text("Server Default (agy)").tag("")
                Text("Antigravity (agy)").tag("agy")
                Text("Claude Code (claude)").tag("claude")
                Text("Codex CLI (codex)").tag("codex")
                Text("OpenCode (opencode)").tag("opencode")
            }
            .accessibilityIdentifier("revue.settings.agentBackendPicker")
        } header: {
            Text("In-App Agent Commit Edits")
        } footer: {
            Text("Used when you dictate or type a line edit inside Revue. You can also override the agent per edit in the composer.")
        }
    }

    private var settingsWhisperSection: some View {
        Section {
            Picker("Transcription Engine", selection: $draftDictationBackendMode) {
                ForEach(DictationBackendMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .accessibilityIdentifier("revue.settings.dictationModePicker")

            if draftDictationBackendMode == .onDeviceWhisper {
                Picker("On-Device Model", selection: $draftLocalWhisperModel) {
                    ForEach(LocalWhisperModel.allCases) { model in
                        Text(model.displayName).tag(model)
                    }
                }
                .accessibilityIdentifier("revue.settings.localWhisperModelPicker")

                settingsWhisperModelStatusRow(for: draftLocalWhisperModel)
            }

            settingsAudioInputControls
        } header: {
            Text("Voice Dictation (Whisper)")
        } footer: {
            Text("On-Device Whisper downloads the CoreML model once and transcribes locally on your iPad Neural Engine without server round-trip latency. Choose a specific microphone (Built-In, Bluetooth, USB, or wired headset) or leave Automatic to follow iPadOS.")
        }
    }

    private var draftAudioInputResolution: DictationAudioInputResolution {
        DictationAudioInputResolver.resolve(
            preference: draftAudioInput,
            available: audioInputManager.availableInputs,
            activeRoute: audioInputManager.activeRouteInput
        )
    }

    private var draftAudioInputPortBinding: Binding<String> {
        Binding(
            get: {
                switch draftAudioInputResolution {
                case .systemDefault:
                    return ""
                case let .matched(port, _):
                    return port.uid
                case let .unavailableFallback(requested, _):
                    return requested.uid
                }
            },
            set: { newUID in
                if newUID.isEmpty {
                    draftAudioInput = nil
                    return
                }
                if let port = audioInputManager.availableInputs.first(where: { $0.uid == newUID }) {
                    let preservedSource: DictationAudioInputDataSource?
                    if case let .matched(matchedPort, matchedDS) = DictationAudioInputResolver.resolve(
                        preference: draftAudioInput,
                        available: [port]
                    ), matchedPort.uid == port.uid {
                        preservedSource = matchedDS
                    } else {
                        preservedSource = nil
                    }
                    draftAudioInput = port.asSelection(dataSource: preservedSource)
                } else if let existing = draftAudioInput, existing.uid == newUID {
                    draftAudioInput = existing
                }
            }
        )
    }

    private func draftAudioInputDataSourceBinding(
        for port: DictationAudioInputDescriptor
    ) -> Binding<Int?> {
        Binding(
            get: {
                if case let .matched(matchedPort, ds) = draftAudioInputResolution,
                   matchedPort.uid == port.uid {
                    return ds?.id
                }
                return nil
            },
            set: { newID in
                let chosen = newID.flatMap { id in
                    port.dataSources.first(where: { $0.id == id })
                }
                draftAudioInput = port.asSelection(dataSource: chosen)
            }
        )
    }

    @ViewBuilder
    private var settingsAudioInputControls: some View {
        let resolution = draftAudioInputResolution
        let autoLabel: String = {
            if let predicted = DictationAudioInputResolver.predictedSystemDefault(
                from: audioInputManager.availableInputs,
                activeRoute: audioInputManager.activeRouteInput
            ) {
                return "Automatic (\(predicted.name))"
            }
            return "Automatic (System Default)"
        }()

        Picker("Audio Input", selection: draftAudioInputPortBinding) {
            Text(autoLabel).tag("")
            ForEach(audioInputManager.availableInputs) { input in
                Text(input.settingsDisplayLabel).tag(input.uid)
            }
            if case let .unavailableFallback(requested, _) = resolution {
                Text("\(requested.name) (Disconnected)").tag(requested.uid)
            }
        }
        .accessibilityIdentifier("revue.settings.dictationAudioInputPicker")

        if case let .matched(matchedPort, _) = resolution, matchedPort.dataSources.count > 1 {
            Picker("Microphone Capsule", selection: draftAudioInputDataSourceBinding(for: matchedPort)) {
                Text("Automatic").tag(Optional<Int>.none)
                ForEach(matchedPort.dataSources) { source in
                    Text(source.name).tag(Optional<Int>.some(source.id))
                }
            }
            .accessibilityIdentifier("revue.settings.dictationAudioCapsulePicker")
        }

        HStack(spacing: 8) {
            switch resolution {
            case let .systemDefault(predicted):
                Image(systemName: predicted?.kind.sfSymbolName ?? "mic")
                    .foregroundStyle(.secondary)
                Text(
                    predicted.map { "Uses system default (currently \($0.name))." }
                        ?? "Uses iPadOS system default microphone."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            case let .matched(port, dataSource):
                Image(systemName: port.kind.sfSymbolName)
                    .foregroundStyle(.cyan)
                Text(
                    dataSource.map { "Using \(port.name) (\($0.name))." }
                        ?? "Using \(port.name) (\(port.kind.kindLabel))."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            case let .unavailableFallback(requested, fallback):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("\(requested.displayName) is disconnected — will fall back to \(fallback?.name ?? "System Default") until reconnected.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Spacer(minLength: 4)

            Button {
                audioInputManager.refreshAvailableInputs(probeMode: .forceWhenIdle)
            } label: {
                if audioInputManager.isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(.borderless)
            .fixedSize()
            .accessibilityIdentifier("revue.settings.refreshAudioInputsButton")
        }
    }

    private var settingsLayoutSection: some View {
        Section("Reader Layout & Controls") {
            Picker("Theme", selection: $draftTheme) {
                Text("Molokai (Dark)").tag("molokai")
                Text("Light").tag("light")
            }
            Toggle("Show Approve / Reject buttons", isOn: $draftShowDecisionControls)
            Toggle("Show reading guide line", isOn: $draftShowReadingGuide)
            Toggle("Show one-hand paging rail", isOn: $draftShowThumbRail)
        }
    }

    private var settingsServerSection: some View {
        Section("revued Tailscale Endpoint") {
            TextField("https://nixos.capybara-banana.ts.net:9443", text: $draftServerURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.body, design: .monospaced))
        }
    }

    private func setDraftFontSize(_ sizePt: Int, explicit: Bool) {
        let clamped = ReaderPreferences.clampFontSize(sizePt)
        draftFontSizePt = clamped
        draftSliderValue = Double(clamped)
        draftHasExplicitFontSize = explicit
    }

    private func loadSettingsDraft() {
        draftServerURL = serverURL
        let prefs = ReaderPreferencesStore.load()
        savedDefaultFontSizePt = prefs.defaultFontSizePt
        let initialPt = prefs.defaultFontSizePt ?? Tunables.default.fontSizePt
        draftFontSizePt = initialPt
        draftSliderValue = Double(initialPt)
        draftHasExplicitFontSize = (prefs.defaultFontSizePt != nil)
        draftAutoSaveFontSize = prefs.autoSaveFontSize
        draftAgentBackend = prefs.preferredAgentBackend ?? ""
        draftTheme = prefs.preferredTheme ?? Tunables.default.theme
        draftShowDecisionControls = prefs.showDecisionControls
        draftShowReadingGuide = prefs.showReadingGuide
        draftShowThumbRail = prefs.showThumbRail
        draftRailSide = prefs.preferredRailSide
        draftDictationBackendMode = prefs.dictationBackendMode
        draftLocalWhisperModel = prefs.localWhisperModel
        draftAudioInput = prefs.dictationAudioInput
        audioInputManager.refreshAvailableInputs(probeMode: .ifEmpty)
        Task { await whisperEngine.refreshInventory() }
    }

    private func saveSettingsDraft() {
        let trimmedURL = draftServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverChanged = (!trimmedURL.isEmpty && trimmedURL != serverURL)
        if !trimmedURL.isEmpty {
            serverURL = trimmedURL
            UserDefaults.standard.set(serverURL, forKey: RevueAPIClient.serverURLDefaultsKey)
        }

        let updatedPreferences = ReaderPreferences(
            defaultFontSizePt: draftHasExplicitFontSize ? draftFontSizePt : nil,
            autoSaveFontSize: draftAutoSaveFontSize,
            preferredAgentBackend: draftAgentBackend.isEmpty ? nil : draftAgentBackend,
            preferredTheme: draftTheme,
            showThumbRail: draftShowThumbRail,
            preferredRailSide: draftRailSide,
            showReadingGuide: draftShowReadingGuide,
            showDecisionControls: draftShowDecisionControls,
            dictationBackendMode: draftDictationBackendMode,
            localWhisperModel: draftLocalWhisperModel,
            dictationAudioInput: draftAudioInput
        )
        ReaderPreferencesStore.save(updatedPreferences)
        audioInputManager.syncFromPreferences()
        savedDefaultFontSizePt = updatedPreferences.defaultFontSizePt
        savedDictationBackendMode = updatedPreferences.dictationBackendMode
        savedLocalWhisperModel = updatedPreferences.localWhisperModel
        preferencesVersion += 1
        showSettings = false

        if updatedPreferences.dictationBackendMode == .serverWhisper {
            whisperEngine.unloadModel()
        } else if let activeModel = whisperEngine.phase.activeModel,
                  activeModel != updatedPreferences.localWhisperModel {
            whisperEngine.unloadModel()
        }

        if serverChanged {
            activeTarget = nil
            latestServerActiveSummary = nil
            pendingRestoreCommitSha = nil
            pendingRestoreQuestionId = nil
            hasAttemptedSessionRestore = false
            hasLoadedInitialData = false
            appliedRefreshRequestID = refreshRequestID
            latestServerReviewsVersion = 0
            errorMessage = nil
            queueSyncTail?.cancel()
            queueSyncTail = nil
            pendingQueueSyncCount = 0
            hasSyncedServerQueue = false
            queueMutationGeneration += 1
            queueState = ReviewQueueStore.load(for: serverURL)
            reviews = LocalSnapshotCache.shared.loadReviews(for: serverURL) ?? []
        }
    }

    private var shouldShowInboxWhisperBanner: Bool {
        guard savedDictationBackendMode == .onDeviceWhisper else { return false }
        if !whisperEngine.isDownloaded(savedLocalWhisperModel) {
            return true
        }
        switch whisperEngine.phase {
        case let .downloading(active, _) where active == savedLocalWhisperModel,
             let .specializing(active) where active == savedLocalWhisperModel,
             let .failed(active, _) where active == savedLocalWhisperModel:
            return true
        default:
            return false
        }
    }

    @ViewBuilder
    private func settingsWhisperModelStatusRow(for model: LocalWhisperModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if case let .ready(active) = whisperEngine.phase, active == model {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if case let .failed(active, _) = whisperEngine.phase, active == model {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else if !(whisperEngine.phase.isBusy && whisperEngine.phase.activeModel == model) && whisperEngine.crashRecord(for: model) != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else if whisperEngine.isDownloaded(model) {
                    Image(systemName: "internaldrive.fill")
                        .foregroundStyle(.cyan)
                } else {
                    Image(systemName: "icloud.and.arrow.down")
                        .foregroundStyle(.secondary)
                }
                Text(whisperEngine.statusSummary(for: model))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if case let .downloading(active, progress) = whisperEngine.phase, active == model {
                ProgressView(value: progress)
                    .tint(.cyan)
            } else if case let .specializing(active) = whisperEngine.phase, active == model {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Compiling CoreML model for iPad Neural Engine...")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if case let .loading(active) = whisperEngine.phase, active == model {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading model into memory...")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }

        if case let .downloading(active, _) = whisperEngine.phase, active == model {
            Button("Cancel Download", role: .destructive) {
                whisperEngine.cancelActivePreparation()
            }
            .accessibilityIdentifier("revue.settings.cancelWhisperDownloadButton")
        } else if case let .specializing(active) = whisperEngine.phase, active == model {
            Button("Cancel", role: .destructive) {
                whisperEngine.cancelActivePreparation()
            }
        } else if case let .loading(active) = whisperEngine.phase, active == model {
            Button("Cancel Loading", role: .destructive) {
                whisperEngine.cancelActivePreparation()
            }
        } else if whisperEngine.isDownloaded(model) {
            if !whisperEngine.isReady(model) {
                Button(whisperEngine.crashRecord(for: model) != nil ? "Retry \(model.shortName) on iPad" : "Load into Memory Now") {
                    whisperEngine.startDownloadAndLoad(model: model)
                }
                .tint(.cyan)
            }
            Button("Delete \(model.shortName) from iPad", role: .destructive) {
                Task { await whisperEngine.deleteDownloadedModel(model) }
            }
            .accessibilityIdentifier("revue.settings.deleteWhisperModelButton")
        } else {
            Button {
                whisperEngine.startDownloadAndLoad(model: model)
            } label: {
                Label("Download \(model.shortName) (\(model.approxSizeLabel))", systemImage: "arrow.down.circle.fill")
            }
            .tint(.cyan)
            .accessibilityIdentifier("revue.settings.downloadWhisperModelButton")
        }
    }

    // MARK: - Static Badge Labels

    private static func askBadgeLabel(running: Int, queued: Int) -> String {
        if running > 0 && queued > 0 {
            return "Asking (+\(queued) queued)"
        }
        if running > 1 {
            return "Asking (\(running))"
        }
        if running > 0 {
            return "Asking..."
        }
        return "Ask queued (\(queued))"
    }

    private static func openPRMenuLabel(number: Int?) -> String {
        if let num = number, num > 0 {
            return "Open PR #\(num) on GitHub"
        }
        return "Open Pull Request on GitHub"
    }

    private static func editBadgeLabel(running: Int, queued: Int) -> String {
        if running > 0 && queued > 0 {
            return "Editing (+\(queued) queued)"
        }
        if running > 0 {
            return "Editing..."
        }
        return "Edit queued (\(queued))"
    }
}

// MARK: - Embedded UIKit Review Reader Bridge

@MainActor
struct ReviewReaderCover: UIViewControllerRepresentable {
    let target: SelectedReviewTarget
    let serverURL: String
    let restoreCommitSha: String?
    let restoreQuestionId: String?
    var embeddedInSplitView: Bool = false
    var isSidebarVisible: Bool = false
    var isTabActive: Bool = true
    var queueItems: [EmbeddedQueueMenuItem] = []
    var queueBadgeCount: Int = 0
    var companionThreadMode: CompanionThreadMode = .hidden
    var hasLinkedThread: Bool = false
    var hasUnsentThreadDraft: Bool = false
    var preferencesVersion: Int = 0
    var observedServerSummary: ReviewSummary? = nil
    var observedServerSummaryVersion: Int = 0
    var manualRefreshVersion: Int = 0
    var onToggleSidebar: (@MainActor () -> Void)? = nil
    var onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)? = nil
    var onToggleCompanionThread: (@MainActor () -> Void)? = nil
    var onOpenNewCompanionThread: (@MainActor () -> Void)? = nil
    var onQuoteInThread: (@MainActor (String) -> Void)? = nil
    var onSelectReviewById: (@MainActor (String) -> Void)? = nil
    var onNextInQueue: (@MainActor () -> Void)? = nil
    var onMarkDoneAndNext: (@MainActor () -> Void)? = nil
    var onReviewMutated: (@MainActor () -> Void)? = nil
    let onDismiss: @MainActor () -> Void

    func makeUIViewController(context: Context) -> ReviewShellViewController {
        ReviewShellViewController(
            target: target,
            serverURL: serverURL,
            restoreCommitSha: restoreCommitSha,
            restoreQuestionId: restoreQuestionId,
            embeddedInSplitView: embeddedInSplitView,
            isSplitSidebarVisible: isSidebarVisible,
            isTabActive: isTabActive,
            queueItems: queueItems,
            queueBadgeCount: queueBadgeCount,
            companionThreadMode: companionThreadMode,
            hasLinkedThread: hasLinkedThread,
            hasUnsentThreadDraft: hasUnsentThreadDraft,
            preferencesVersion: preferencesVersion,
            observedServerSummaryVersion: observedServerSummaryVersion,
            manualRefreshVersion: manualRefreshVersion,
            onToggleSplitSidebar: onToggleSidebar,
            onSelectWorkspaceTab: onSelectWorkspaceTab,
            onToggleCompanionThread: onToggleCompanionThread,
            onOpenNewCompanionThread: onOpenNewCompanionThread,
            onQuoteInThread: onQuoteInThread,
            onSelectReviewById: onSelectReviewById,
            onNextInQueue: onNextInQueue,
            onMarkDoneAndNext: onMarkDoneAndNext,
            onReviewMutated: onReviewMutated,
            onDismissToInbox: onDismiss
        )
    }

    func updateUIViewController(_ uiViewController: ReviewShellViewController, context: Context) {
        uiViewController.syncEmbeddedSplitState(
            isSidebarVisible: isSidebarVisible,
            isTabActive: isTabActive,
            queueItems: queueItems,
            queueBadgeCount: queueBadgeCount,
            companionThreadMode: companionThreadMode,
            hasLinkedThread: hasLinkedThread,
            hasUnsentThreadDraft: hasUnsentThreadDraft,
            preferencesVersion: preferencesVersion,
            observedServerSummary: observedServerSummary,
            observedServerSummaryVersion: observedServerSummaryVersion,
            manualRefreshVersion: manualRefreshVersion,
            onToggleSidebar: onToggleSidebar,
            onSelectWorkspaceTab: onSelectWorkspaceTab,
            onToggleCompanionThread: onToggleCompanionThread,
            onOpenNewCompanionThread: onOpenNewCompanionThread,
            onQuoteInThread: onQuoteInThread,
            onSelectReviewById: onSelectReviewById,
            onNextInQueue: onNextInQueue,
            onMarkDoneAndNext: onMarkDoneAndNext,
            onReviewMutated: onReviewMutated
        )
    }

    static func dismantleUIViewController(_ uiViewController: ReviewShellViewController, coordinator: ()) {
        uiViewController.cleanupOnRemoval()
    }
}
