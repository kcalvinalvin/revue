import RevueCore
import SwiftUI
import UIKit

/// Dedicated T3-Code-inspired Work Queue & Feature Sessions tab on Revue's main menu.
/// Lets you queue new features/tasks on any local repository even before a branch exists,
/// manage FIFO queue order, monitor live detached runs, chat/queue follow-ups inside any
/// session, and jump straight into Revue's diff reader once commits land.
@MainActor
struct WorkQueueTabView: View {
    @Binding var serverURL: String
    @Binding var activeBadgeCount: Int
    var tabActivationTick: Int = 0
    let onOpenReviewById: @MainActor (String) -> Void

    @Environment(\.scenePhase) private var scenePhase

    @State private var queuePaused: Bool = false
    @State private var sessions: [WorkSession] = []
    @State private var repos: [RepoInfo] = []
    @State private var availableBackends: [AgentBackendInfo] = []
    @State private var defaultBackend: String = "agy"

    @State private var selectedFilter: WorkSessionFilter = .all
    @State private var searchText: String = ""
    @State private var isLoading = false
    @State private var isTogglingPause = false
    @State private var busySessionID: String?
    @State private var errorMessage: String?
    @State private var foregroundTick: Int = 0

    @State private var showNewSessionSheet = false
    @State private var selectedSessionForDetail: WorkSession?

    // Inline editing of a queued session right inside the Up Next card
    @State private var editingSessionID: String?
    @State private var editDraftTitle: String = ""
    @State private var editDraftPrompt: String = ""
    @State private var editDraftBranch: String = ""
    @State private var editDraftBackend: String = "agy"

    @State private var pendingDeleteSession: WorkSession?

    private var api: RevueAPIClient {
        RevueAPIClient(baseURLString: serverURL)
    }

    private var queuedAmberColor: Color {
        Color(red: 1.0, green: 0.72, blue: 0.20)
    }

    private var canvasBackground: Color {
        Color(red: 0.055, green: 0.062, blue: 0.078)
    }

    private var cardSurface: Color {
        Color(red: 0.11, green: 0.12, blue: 0.145)
    }

    private var wellSurface: Color {
        Color(red: 0.08, green: 0.088, blue: 0.105)
    }

    private var neutralBorder: Color {
        Color.white.opacity(0.12)
    }

    private var filteredSessions: [WorkSession] {
        WorkSessionQueueHelper.filtered(sessions, filter: selectedFilter, searchQuery: searchText)
    }

    private var runningSessions: [WorkSession] {
        WorkSessionQueueHelper.runningSessions(from: filteredSessions)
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

    private var totalRunningCount: Int {
        WorkSessionQueueHelper.runningSessions(from: sessions).count
    }

    private var totalQueuedCount: Int {
        WorkSessionQueueHelper.orderedQueuedSessions(from: sessions).count
    }

    private var totalReadyCount: Int {
        WorkSessionQueueHelper.readySessions(from: sessions).count
    }

    private var totalSettledCount: Int {
        WorkSessionQueueHelper.settledSessions(from: sessions).count
    }

    private var hasActiveOrQueued: Bool {
        totalRunningCount > 0 || totalQueuedCount > 0
    }

    private var preferredInitialBackend: String {
        if let saved = ReaderPreferencesStore.load().preferredAgentBackend, !saved.isEmpty {
            return saved
        }
        return defaultBackend.isEmpty ? "agy" : defaultBackend
    }

    private var backendChoices: [AgentBackendInfo] {
        if !availableBackends.isEmpty { return availableBackends }
        return [
            AgentBackendInfo(id: "agy", name: "Antigravity (agy)", binary: "agy", available: true, isDefault: true),
            AgentBackendInfo(id: "claude", name: "Claude Code", binary: "claude", available: true, isDefault: false),
            AgentBackendInfo(id: "codex", name: "Codex CLI", binary: "codex", available: true, isDefault: false),
            AgentBackendInfo(id: "opencode", name: "OpenCode", binary: "opencode", available: true, isDefault: false),
        ]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    quickQueueDock
                    filterPillBar

                    if queuePaused {
                        pausedBanner
                    }

                    if let errorMessage {
                        errorBanner(errorMessage)
                    }

                    if isLoading && sessions.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading Work Queue from revued...")
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(cardSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else if filteredSessions.isEmpty {
                        emptyStateCard
                    } else {
                        if !runningSessions.isEmpty {
                            runningSection
                        }
                        if !orderedQueuedSessions.isEmpty {
                            queuedSection
                        }
                        if !readySessions.isEmpty {
                            readySection
                        }
                        if !settledSessions.isEmpty {
                            settledSection
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(canvasBackground.ignoresSafeArea())
            .refreshable {
                await refreshAll()
            }
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Filter by repo, branch, or prompt")
            .navigationTitle("Work Queue")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        toggleQueuePause()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: queuePaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text(queuePaused ? "Paused" : "Auto")
                                .font(.system(.caption, design: .rounded).weight(.bold))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(queuePaused ? queuedAmberColor.opacity(0.24) : Color.white.opacity(0.09))
                        .foregroundStyle(queuePaused ? queuedAmberColor : Color.secondary)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isTogglingPause)
                    .accessibilityIdentifier("revue.workQueue.pauseButton")
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task { await refreshAll() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityIdentifier("revue.workQueue.refreshButton")

                    Button {
                        showNewSessionSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .heavy))
                            Text("New")
                                .font(.system(.subheadline, design: .rounded).weight(.bold))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Color.cyan)
                        .foregroundStyle(Color.black.opacity(0.90))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("revue.workQueue.newButton")
                }
            }
            .navigationDestination(item: $selectedSessionForDetail) { sess in
                WorkSessionDetailView(
                    initialSession: sess,
                    api: api,
                    availableBackends: availableBackends,
                    onSessionChanged: { updated in
                        upsertSession(updated)
                    },
                    onSessionDeleted: { deletedID in
                        sessions.removeAll(where: { $0.id == deletedID })
                        updateBadgeCount()
                    },
                    onOpenReview: { reviewID in
                        onOpenReviewById(reviewID)
                    }
                )
            }
            .sheet(isPresented: $showNewSessionSheet) {
                NewWorkSessionSheetView(
                    api: api,
                    initialRepos: repos,
                    availableBackends: availableBackends,
                    initialBackend: preferredInitialBackend,
                    queuePaused: queuePaused,
                    activeCount: totalRunningCount,
                    queuedCount: totalQueuedCount
                ) { created in
                    upsertSession(created)
                    Task { await refreshSessions(silent: true) }
                }
            }
            .confirmationDialog(
                "Delete Session?",
                isPresented: Binding(
                    get: { pendingDeleteSession != nil },
                    set: { if !$0 { pendingDeleteSession = nil } }
                ),
                titleVisibility: .visible
            ) {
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
            } message: {
                Text("Removing the worktree also unregisters the branch from Reviews. Keeping the git branch preserves its commits in your repository.")
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    foregroundTick += 1
                }
            }
            .onChange(of: serverURL) { _, _ in
                foregroundTick += 1
            }
            .onChange(of: tabActivationTick) { _, _ in
                foregroundTick += 1
            }
            .task(id: foregroundTick) {
                await refreshAll(silent: foregroundTick > 0)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled else { break }
                    if hasActiveOrQueued {
                        await refreshSessions(silent: true)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Top Quick Queue Dock & Filter Pills

    private var quickQueueDock: some View {
        Button {
            showNewSessionSheet = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.cyan)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Queue a new feature or task")
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                        .foregroundStyle(.primary)
                    Text("Pick any repo · auto-creates a worktree + branch · runs in FIFO order or in parallel")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 6)

                Image(systemName: "mic.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.cyan)
                    .frame(width: 30, height: 30)
                    .background(Color.cyan.opacity(0.16))
                    .clipShape(Circle())
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                ZStack {
                    cardSurface
                    Color.cyan.opacity(0.05)
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.cyan.opacity(0.32), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("revue.workQueue.quickAddCard")
    }

    private var filterPillBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterPill(.all, count: totalRunningCount + totalQueuedCount + totalReadyCount)
                filterPill(.active, count: totalRunningCount + totalQueuedCount)
                filterPill(.ready, count: totalReadyCount)
                filterPill(.settled, count: totalSettledCount)
            }
        }
    }

    private func filterPill(_ filter: WorkSessionFilter, count: Int) -> some View {
        let isSelected = (selectedFilter == filter)
        let accent: Color
        switch filter {
        case .all: accent = .cyan
        case .active: accent = queuedAmberColor
        case .ready: accent = .green
        case .settled: accent = .secondary
        }
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                selectedFilter = filter
            }
        } label: {
            HStack(spacing: 6) {
                Text(filter.title)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(isSelected ? accent.opacity(0.28) : Color.white.opacity(0.08))
                    .foregroundStyle(isSelected ? accent : Color.secondary)
                    .clipShape(Capsule())
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(isSelected ? accent.opacity(0.16) : cardSurface)
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(isSelected ? accent.opacity(0.55) : neutralBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var pausedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(queuedAmberColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Queue Auto-Drain Paused")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(queuedAmberColor)
                Text("New queued items stay in Up Next until you resume or tap Run Now on an item.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                toggleQueuePause()
            } label: {
                Text("Resume")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.black.opacity(0.88))
            }
            .buttonStyle(.borderedProminent)
            .tint(queuedAmberColor)
            .controlSize(.small)
            .disabled(isTogglingPause)
        }
        .padding(12)
        .background(queuedAmberColor.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(queuedAmberColor.opacity(0.38), lineWidth: 1)
        )
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.orange)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var emptyStateCard: some View {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !trimmedQuery.isEmpty
        let title: String
        let subtitle: String
        if isSearching {
            title = "No matching sessions"
            subtitle = "No sessions matched \"\(trimmedQuery)\" in \(selectedFilter.title)."
        } else {
            switch selectedFilter {
            case .all:
                title = "No features in your Work Queue yet"
                subtitle = "Tap + New above to dictate or type a feature for any repo. Revue will create a clean git worktree + branch, run your agent, and send the branch straight to Reviews."
            case .active:
                title = "No active or queued items"
                subtitle = "Queue new features to run automatically in FIFO order, or launch them in parallel worktrees."
            case .ready:
                title = "Nothing waiting for review"
                subtitle = "Finished feature sessions will appear here with a one-tap Review button."
            case .settled:
                title = "No settled sessions"
                subtitle = "Use Settle on finished sessions to archive them cleanly out of your active list."
            }
        }

        return VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            if isSearching {
                Button {
                    searchText = ""
                } label: {
                    Label("Clear Search", systemImage: "xmark.circle")
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                }
                .buttonStyle(.bordered)
                .tint(.cyan)
                .controlSize(.small)
            } else if selectedFilter != .settled {
                Button {
                    showNewSessionSheet = true
                } label: {
                    Label("Queue New Feature", systemImage: "plus")
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(neutralBorder, lineWidth: 1)
        )
    }

    // MARK: - Sections

    private var runningSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Running Now",
                icon: "bolt.fill",
                tint: .cyan,
                count: runningSessions.count,
                subtitle: "Detached workers"
            )
            VStack(spacing: 12) {
                ForEach(runningSessions) { sess in
                    runningSessionCard(sess)
                }
            }
        }
    }

    private var queuedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Up Next — Queue",
                icon: "list.number",
                tint: queuedAmberColor,
                count: orderedQueuedSessions.count,
                subtitle: queuePaused ? "Paused" : "Runs in order"
            )
            VStack(spacing: 12) {
                ForEach(Array(orderedQueuedSessions.enumerated()), id: \.element.id) { idx, sess in
                    queuedSessionCard(sess, index: idx, allQueued: orderedQueuedSessions)
                }
            }
        }
    }

    private var readySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Ready to Review",
                icon: "checkmark.seal.fill",
                tint: .green,
                count: readySessions.count
            )
            VStack(spacing: 12) {
                ForEach(readySessions) { sess in
                    completedSessionCard(sess)
                }
            }
        }
    }

    private var settledSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Settled",
                icon: "archivebox",
                tint: .secondary,
                count: settledSessions.count
            )
            VStack(spacing: 12) {
                ForEach(settledSessions) { sess in
                    completedSessionCard(sess)
                }
            }
        }
    }

    // MARK: - Cards

    private func runningSessionCard(_ sess: WorkSession) -> some View {
        let isBusy = (busySessionID == sess.id)
        let followUps = sess.queuedFollowUpCount

        return styledCard(accent: .cyan, emphasized: true) {
            VStack(alignment: .leading, spacing: 9) {
                Button {
                    selectedSessionForDetail = sess
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            statusPill("RUNNING", color: .cyan)
                            repoPill(sess.repoDisplayName)
                            backendPill(sess.backend)
                            if followUps > 0 {
                                statusPill("+\(followUps) QUEUED", color: queuedAmberColor)
                            }
                            Spacer(minLength: 4)
                            ProgressView()
                                .controlSize(.small)
                        }

                        Text(sess.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        branchRow(sess)

                        Text("› \(sess.latestProgressLine)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.cyan)
                            .lineLimit(2)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(wellSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: 8) {
                    Button {
                        selectedSessionForDetail = sess
                    } label: {
                        Label("Open Thread", systemImage: "bubble.left.and.bubble.right")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.cyan)
                    .controlSize(.small)

                    if sess.canOpenReview, let revID = sess.reviewId {
                        Button {
                            onOpenReviewById(revID)
                        } label: {
                            Label("Review", systemImage: "doc.text.magnifyingglass")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Spacer()

                    Button(role: .destructive) {
                        cancelSession(sess)
                    } label: {
                        Label(isBusy ? "Stopping..." : "Cancel", systemImage: "xmark.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busySessionID != nil)
                }
            }
        }
    }

    private func queuedSessionCard(_ sess: WorkSession, index: Int, allQueued: [WorkSession]) -> some View {
        let displayPos = sess.queuePosition > 0 ? sess.queuePosition : (index + 1)
        let isNext = (displayPos == 1)
        let isEditing = (editingSessionID == sess.id)
        let isBusy = (busySessionID == sess.id)
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let posLabel = isNext ? "#1 NEXT" : "#\(displayPos)"
        let followUps = sess.queuedFollowUpCount
        let previewPrompt = sess.queuedDisplayPrompt

        return styledCard(accent: queuedAmberColor, emphasized: isNext) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Text(posLabel)
                        .font(.system(size: 10.5, weight: .heavy, design: .monospaced))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(isNext ? queuedAmberColor : queuedAmberColor.opacity(0.22))
                        .foregroundStyle(isNext ? Color.black.opacity(0.88) : queuedAmberColor)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                    repoPill(sess.repoDisplayName)
                    backendPill(sess.nextQueuedTurn?.backend ?? sess.backend)

                    if followUps > 0 {
                        statusPill("+\(followUps) TURNS", color: .indigo)
                    }

                    Spacer(minLength: 4)

                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if isEditing {
                    queuedSessionInlineEditor(sess)
                } else {
                    Button {
                        selectedSessionForDetail = sess
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(sess.title)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            branchRow(sess)

                            if previewPrompt != sess.title {
                                Text(previewPrompt)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Divider().opacity(0.42)

                    HStack(spacing: 7) {
                        if !isSearching && allQueued.count > 1 {
                            Button {
                                moveQueuedSession(allQueued: allQueued, index: index, delta: -1)
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.caption.weight(.bold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(index == 0 || busySessionID != nil)
                            .accessibilityLabel("Move Up")

                            Button {
                                moveQueuedSession(allQueued: allQueued, index: index, delta: 1)
                            } label: {
                                Image(systemName: "arrow.down")
                                    .font(.caption.weight(.bold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(index + 1 >= allQueued.count || busySessionID != nil)
                            .accessibilityLabel("Move Down")
                        }

                        Button {
                            promoteSessionNow(sess)
                        } label: {
                            Label("Run Now", systemImage: "play.fill")
                                .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.bordered)
                        .tint(.cyan)
                        .controlSize(.small)
                        .disabled(busySessionID != nil)

                        Button {
                            beginEditingQueuedSession(sess)
                        } label: {
                            Label("Edit", systemImage: "pencil")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busySessionID != nil)

                        Spacer()

                        Button(role: .destructive) {
                            cancelSession(sess)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busySessionID != nil)
                        .accessibilityLabel("Cancel Queued Session")
                    }
                }
            }
        }
    }

    private func queuedSessionInlineEditor(_ sess: WorkSession) -> some View {
        let trimmedPrompt = editDraftPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            TextField("Title (optional)", text: $editDraftTitle)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(wellSurface)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(neutralBorder, lineWidth: 1)
                )

            TextField("Prompt...", text: $editDraftPrompt, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(wellSurface)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(queuedAmberColor.opacity(0.6), lineWidth: 1)
                )

            if sess.isWorktree && !sess.hasStartedWorkspace {
                TextField("Branch (blank = auto)", text: $editDraftBranch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.caption, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(wellSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(neutralBorder, lineWidth: 1)
                    )
            }

            HStack(spacing: 8) {
                Menu {
                    ForEach(backendChoices) { backend in
                        Button {
                            editDraftBackend = backend.id
                        } label: {
                            let label = backend.available ? backend.name : "\(backend.name) (missing)"
                            if backend.id == editDraftBackend {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(editDraftBackend)
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(wellSurface)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(neutralBorder, lineWidth: 1))
                }

                Spacer()

                Button("Cancel") {
                    editingSessionID = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Save") {
                    saveEditedQueuedSession(sess)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)
                .disabled(trimmedPrompt.isEmpty || busySessionID != nil)
            }
        }
    }

    private func completedSessionCard(_ sess: WorkSession) -> some View {
        let accent: Color
        let badgeLabel: String
        if sess.settled {
            accent = .secondary
            badgeLabel = "SETTLED"
        } else if sess.status == "completed" {
            accent = .green
            badgeLabel = sess.commitCount > 0 ? "READY" : "COMPLETED"
        } else if sess.status == "failed" {
            accent = .red
            badgeLabel = "FAILED"
        } else {
            accent = .secondary
            badgeLabel = sess.status.uppercased()
        }

        return styledCard(accent: accent, emphasized: sess.status == "failed" && !sess.settled) {
            VStack(alignment: .leading, spacing: 9) {
                Button {
                    selectedSessionForDetail = sess
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            statusPill(badgeLabel, color: accent)
                            repoPill(sess.repoDisplayName)
                            backendPill(sess.backend)
                            Spacer(minLength: 4)
                            if sess.commitCount > 0 {
                                Text("\(sess.commitCount) commit\(sess.commitCount == 1 ? "" : "s")")
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.green)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }

                        Text(sess.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        branchRow(sess)

                        if let err = sess.error, !err.isEmpty, sess.status == "failed" {
                            Text(err)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.red)
                                .lineLimit(2)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.red.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        } else if let summary = sess.latestSummaryText, !summary.isEmpty {
                            inlineMarkdownPreview(AgentQueueHelper.compactPreviewText(summary))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(wellSurface)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: 8) {
                    if sess.canOpenReview, let revID = sess.reviewId {
                        Button {
                            onOpenReviewById(revID)
                        } label: {
                            Label(
                                sess.commitCount > 0 ? "Review (\(sess.commitCount))" : "Review",
                                systemImage: "doc.text.magnifyingglass"
                            )
                            .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .controlSize(.small)
                    }

                    Button {
                        selectedSessionForDetail = sess
                    } label: {
                        Label("Thread", systemImage: "bubble.left.and.bubble.right")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        toggleSettled(sess)
                    } label: {
                        Label(
                            sess.settled ? "Reopen" : "Settle",
                            systemImage: sess.settled ? "arrow.uturn.left" : "checkmark"
                        )
                        .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busySessionID != nil)

                    Spacer()

                    Button(role: .destructive) {
                        pendingDeleteSession = sess
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busySessionID != nil)
                }
            }
        }
    }

    // MARK: - Card Primitives

    private func sectionHeader(
        title: String,
        icon: String,
        tint: Color,
        count: Int,
        subtitle: String? = nil
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(.subheadline, design: .rounded).weight(.bold))
                .foregroundStyle(.primary)
            Text("\(count)")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(tint.opacity(0.20))
                .foregroundStyle(tint)
                .clipShape(Capsule())
            Spacer()
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 2)
    }

    private func styledCard<Content: View>(
        accent: Color,
        emphasized: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.leading, 15)
            .padding(.trailing, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                ZStack {
                    cardSurface
                    if emphasized {
                        accent.opacity(0.06)
                    }
                }
            )
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(accent.opacity(emphasized ? 0.95 : 0.72))
                    .frame(width: 4)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(emphasized ? accent.opacity(0.48) : neutralBorder, lineWidth: emphasized ? 1.25 : 1)
            )
    }

    private func statusPill(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .heavy, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.20))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func repoPill(_ displayName: String) -> some View {
        Text(displayName)
            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.cyan.opacity(0.15))
            .foregroundStyle(.cyan)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .lineLimit(1)
    }

    private func backendPill(_ backend: String) -> some View {
        Text(backend)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.08))
            .foregroundStyle(.secondary)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func branchRow(_ sess: WorkSession) -> some View {
        HStack(spacing: 5) {
            Image(systemName: sess.isWorktree ? "arrow.triangle.branch" : "terminal")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(sess.branchDisplayLabel)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if !sess.baseRef.isEmpty {
                Text("← \(sess.baseRef)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
            if let stat = sess.diffStat, !stat.isEmpty {
                Text(stat)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func inlineMarkdownPreview(_ text: String) -> some View {
        if let attr = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            Text(attr)
        } else {
            Text(text)
        }
    }

    // MARK: - Networking & Mutations

    private func updateBadgeCount() {
        activeBadgeCount = WorkSessionQueueHelper.activeBadgeCount(from: sessions)
    }

    private func upsertSession(_ updated: WorkSession) {
        if let idx = sessions.firstIndex(where: { $0.id == updated.id }) {
            sessions[idx] = updated
        } else {
            sessions.insert(updated, at: 0)
        }
        updateBadgeCount()
    }

    private func refreshAll(silent: Bool = false) async {
        if !silent {
            isLoading = true
        }
        defer { isLoading = false }

        let client = api
        async let fetchedSessions = client.listWorkSessions()
        async let fetchedRepos = try? client.listRepos()
        async let fetchedBackends = try? client.listAgentBackends()

        do {
            let sessRes = try await fetchedSessions
            let repoList = await fetchedRepos
            let backendRes = await fetchedBackends

            queuePaused = sessRes.queuePaused
            sessions = sessRes.sessions
            if let repoList {
                repos = repoList
            }
            if let backendRes {
                availableBackends = backendRes.backends
                defaultBackend = backendRes.defaultBackend
            }
            if let editID = editingSessionID,
               !sessions.contains(where: { $0.id == editID && $0.isQueued }) {
                editingSessionID = nil
            }
            updateBadgeCount()
            if !silent {
                errorMessage = nil
            }
        } catch {
            if !silent {
                errorMessage = "Offline or unreachable: \(error.localizedDescription)"
            }
        }
    }

    private func refreshSessions(silent: Bool = true) async {
        do {
            let res = try await api.listWorkSessions()
            queuePaused = res.queuePaused
            sessions = res.sessions
            if let editID = editingSessionID,
               !sessions.contains(where: { $0.id == editID && $0.isQueued }) {
                editingSessionID = nil
            }
            updateBadgeCount()
            if !silent {
                errorMessage = nil
            }
        } catch {
            if !silent {
                errorMessage = error.localizedDescription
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
                queuePaused = res.queuePaused
                sessions = res.sessions
                updateBadgeCount()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func beginEditingQueuedSession(_ sess: WorkSession) {
        editingSessionID = sess.id
        editDraftTitle = sess.title
        editDraftPrompt = sess.queuedDisplayPrompt
        editDraftBranch = sess.branch ?? ""
        let targetBackend = sess.nextQueuedTurn?.backend ?? sess.backend
        editDraftBackend = targetBackend.isEmpty ? preferredInitialBackend : targetBackend
        errorMessage = nil
    }

    private func saveEditedQueuedSession(_ sess: WorkSession) {
        let prompt = editDraftPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        let title = editDraftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = editDraftBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let canEditBranch = sess.isWorktree && !sess.hasStartedWorkspace
        let backend = editDraftBackend
        busySessionID = sess.id
        errorMessage = nil
        Task {
            defer { busySessionID = nil }
            do {
                let updated = try await api.updateQueuedWorkSession(
                    sessionId: sess.id,
                    title: title,
                    prompt: prompt,
                    branch: canEditBranch ? branch : nil,
                    backend: backend
                )
                editingSessionID = nil
                upsertSession(updated)
            } catch {
                errorMessage = error.localizedDescription
            }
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
                queuePaused = res.queuePaused
                sessions = res.sessions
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
                sessions.removeAll(where: { $0.id == sess.id })
                updateBadgeCount()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
