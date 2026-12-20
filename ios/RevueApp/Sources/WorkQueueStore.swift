import Foundation
import RevueCore
import SwiftUI

/// Shared `@MainActor` store backing both the full-screen `Threads` tab (`WorkQueueTabView`)
/// and the Option 1 Companion Thread Drawer / Split Pane (`CompanionThreadOverlay`).
///
/// Keeping sessions, repos, active selection, New Thread draft fields, and per-session
/// follow-up drafts in one store ensures zero lost text or context when flipping between
/// the Code canvas, the Companion Drawer, and Full-Screen Threads.
@MainActor
final class WorkQueueStore: ObservableObject {
    private static let lastRepoPathKey = "revue.workQueue.lastRepoPath"
    private static let lastAgentModelKey = "revue.workQueue.lastAgentModel"
    private static let lastAgentEffortKey = "revue.workQueue.lastAgentEffort"

    // Connection
    @Published private(set) var serverURL: String

    // Server data
    @Published var queuePaused: Bool
    @Published var sessions: [WorkSession]
    @Published var repos: [RepoInfo]
    @Published var availableBackends: [AgentBackendInfo]
    @Published var defaultBackend: String
    @Published private(set) var activeBadgeCount: Int

    // Selection & per-session follow-up drafts
    @Published var selection: CompanionThreadSelection = .newThread
    @Published var followUpDrafts: [String: String] = [:]

    // Tracks whether the user explicitly chose a thread while viewing a given review so
    // reopening the Companion Drawer preserves their manual choice instead of snapping back.
    @Published var manualOverrideReviewID: String? = nil

    // Inline "New thread" draft state
    @Published var draftSelectedRepo: RepoInfo?
    @Published var draftWorkspaceMode: String = "worktree"
    @Published var draftAvailableRefs: [String]
    @Published var draftSelectedBaseRef: String
    @Published var isLoadingDraftRefs: Bool = false
    @Published var draftBranchName: String = ""
    @Published var draftTitleText: String = ""
    @Published var draftPromptText: String = ""
    @Published var draftBackend: String
    @Published var draftModel: String
    @Published var draftEffort: String
    @Published var hasInitializedDraftBackend: Bool
    @Published var draftStartMode: String = "queue"
    @Published var isSubmittingDraft: Bool = false
    @Published var draftSubmitError: String? = nil

    // Loading & mutation state
    @Published var isLoading: Bool = false
    @Published var isLoadingRepos: Bool = false
    @Published var isTogglingPause: Bool = false
    @Published var busySessionID: String? = nil
    @Published var errorMessage: String? = nil
    @Published private(set) var hasLoadedInitialData: Bool = false

    private var sessionsVersion: Int = 0
    private var pendingPreferredRepoContext: ReviewContextSnapshot? = nil

    init(initialURL: String) {
        self.serverURL = initialURL

        let cachedSessions = LocalSnapshotCache.shared.loadWorkSessions(for: initialURL)
        let cachedRepos = LocalSnapshotCache.shared.loadRepos(for: initialURL) ?? []
        let cachedBackends = LocalSnapshotCache.shared.loadAgentBackends(for: initialURL)

        self.queuePaused = cachedSessions?.queuePaused ?? false
        let initialSessions = cachedSessions?.sessions ?? []
        self.sessions = initialSessions
        self.repos = cachedRepos
        self.availableBackends = cachedBackends?.backends ?? []
        let resolvedDefaultBackend = cachedBackends?.defaultBackend ?? "agy"
        self.defaultBackend = resolvedDefaultBackend
        self.activeBadgeCount = WorkSessionQueueHelper.activeBadgeCount(from: initialSessions)

        let lastPath = UserDefaults.standard.string(forKey: Self.lastRepoPathKey)
        let initialRepo = cachedRepos.first(where: { $0.path == lastPath }) ?? cachedRepos.first
        self.draftSelectedRepo = initialRepo

        if let initialRepo,
           let cachedRefs = LocalSnapshotCache.shared.loadRepoRefs(for: initialURL, repoPath: initialRepo.path) {
            self.draftAvailableRefs = cachedRefs.refs
            self.draftSelectedBaseRef = cachedRefs.defaultBaseRef
        } else {
            self.draftAvailableRefs = []
            self.draftSelectedBaseRef = initialRepo?.defaultBaseRef ?? ""
        }

        let savedPrefBackend = ReaderPreferencesStore.load().preferredAgentBackend
        let resolvedInitialBackend: String
        if let savedPrefBackend, !savedPrefBackend.isEmpty {
            resolvedInitialBackend = savedPrefBackend
            self.draftBackend = savedPrefBackend
            self.hasInitializedDraftBackend = true
        } else if let cachedBackends {
            resolvedInitialBackend = cachedBackends.defaultBackend.isEmpty ? "agy" : cachedBackends.defaultBackend
            self.draftBackend = resolvedInitialBackend
            self.hasInitializedDraftBackend = true
        } else {
            resolvedInitialBackend = "agy"
            self.draftBackend = "agy"
            self.hasInitializedDraftBackend = false
        }

        let savedModel = UserDefaults.standard.string(forKey: Self.lastAgentModelKey) ?? ""
        let savedEffort = UserDefaults.standard.string(forKey: Self.lastAgentEffortKey) ?? ""
        let initialSelection = WorkSessionQueueHelper.normalizedSelection(
            backend: resolvedInitialBackend,
            model: savedModel,
            effort: savedEffort,
            in: cachedBackends?.backends ?? []
        )
        self.draftModel = initialSelection.model
        self.draftEffort = initialSelection.effort
    }

    // MARK: - Derived Properties

    var api: RevueAPIClient {
        RevueAPIClient(baseURLString: serverURL)
    }

    var trimmedDraftPrompt: String {
        draftPromptText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var selectedSession: WorkSession? {
        guard case let .session(sid) = selection else { return nil }
        return sessions.first(where: { $0.id == sid })
    }

    var allOrderedQueuedSessions: [WorkSession] {
        WorkSessionQueueHelper.orderedQueuedSessions(from: sessions)
    }

    var totalRunningCount: Int {
        WorkSessionQueueHelper.runningSessions(from: sessions).count
    }

    var totalQueuedCount: Int {
        allOrderedQueuedSessions.count
    }

    var totalReadyCount: Int {
        WorkSessionQueueHelper.readySessions(from: sessions).count
    }

    var totalWorkingCount: Int {
        totalRunningCount + totalQueuedCount
    }

    var hasActiveOrQueued: Bool {
        totalWorkingCount > 0
    }

    var shouldPollQueue: Bool {
        totalRunningCount > 0 || (totalQueuedCount > 0 && !queuePaused)
    }

    var preferredInitialBackend: String {
        if let saved = ReaderPreferencesStore.load().preferredAgentBackend, !saved.isEmpty {
            return saved
        }
        return defaultBackend.isEmpty ? "agy" : defaultBackend
    }

    var backendChoices: [AgentBackendInfo] {
        let writable = WorkSessionQueueHelper.writeCapableBackends(from: availableBackends)
        if !writable.isEmpty { return writable }
        return [
            AgentBackendInfo(id: "agy", name: "Antigravity (agy)", binary: "agy", available: true, isDefault: true),
            AgentBackendInfo(id: "claude", name: "Claude Code", binary: "claude", available: true, isDefault: false),
            AgentBackendInfo(id: "codex", name: "Codex CLI", binary: "codex", available: true, isDefault: false),
            AgentBackendInfo(id: "opencode", name: "OpenCode", binary: "opencode", available: true, isDefault: false),
        ]
    }

    var hasUnsentDraftForCurrentSelection: Bool {
        switch selection {
        case .newThread:
            return !trimmedDraftPrompt.isEmpty
        case let .session(sid):
            let draft = followUpDrafts[sid]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !draft.isEmpty
        }
    }

    func followUpText(for sessionID: String) -> String {
        followUpDrafts[sessionID] ?? ""
    }

    func setFollowUpText(_ text: String, for sessionID: String) {
        if text.isEmpty {
            if followUpDrafts[sessionID] != nil {
                followUpDrafts.removeValue(forKey: sessionID)
            }
        } else if followUpDrafts[sessionID] != text {
            followUpDrafts[sessionID] = text
        }
    }

    subscript(followUpDraft sessionID: String) -> String {
        get { followUpDrafts[sessionID] ?? "" }
        set { setFollowUpText(newValue, for: sessionID) }
    }

    func linkedSessions(for context: ReviewContextSnapshot?) -> [WorkSession] {
        ThreadReviewLinker.linkedSessions(for: context, in: sessions)
    }

    func preferredLinkedSession(for context: ReviewContextSnapshot?) -> WorkSession? {
        ThreadReviewLinker.preferredLinkedSession(for: context, in: sessions)
    }

    func recentSessionsForSwitcher(excludingLinked linkedIDs: Set<String>, limit: Int = 12) -> [WorkSession] {
        let running = WorkSessionQueueHelper.sortedRecentSessions(
            from: WorkSessionQueueHelper.runningSessions(from: sessions)
        )
        let queued = allOrderedQueuedSessions
        let ready = WorkSessionQueueHelper.readySessions(from: sessions)
        let settled = WorkSessionQueueHelper.settledSessions(from: sessions)

        var seen = linkedIDs
        var out: [WorkSession] = []
        for list in [running, queued, ready, settled] {
            for sess in list {
                if seen.insert(sess.id).inserted {
                    out.append(sess)
                    if out.count >= limit {
                        return out
                    }
                }
            }
        }
        return out
    }

    // MARK: - Selection, Review Linking & Code Quoting

    func selectManually(_ nextSelection: CompanionThreadSelection, forReviewID reviewID: String?) {
        selection = nextSelection
        manualOverrideReviewID = reviewID
    }

    /// Selects the most contextually relevant thread when opening the Companion Thread drawer
    /// over a code review, while preserving unsent drafts and explicit per-review picks.
    func selectForCompanionOpen(activeReview: ReviewContextSnapshot?) {
        let hasOverride = (activeReview != nil && manualOverrideReviewID == activeReview?.reviewId)
            || (activeReview == nil && manualOverrideReviewID == "__none__")
        let next = ThreadReviewLinker.recommendedSelectionOnOpen(
            currentSelection: selection,
            hasManualOverrideForCurrentReview: hasOverride,
            activeReview: activeReview,
            sessions: sessions,
            hasUnsentNewThreadDraft: !trimmedDraftPrompt.isEmpty
        )
        selection = next
    }

    /// Switches to `New Thread` and pre-selects the repo matching the currently open review if known.
    func prepareNewThread(for context: ReviewContextSnapshot?) {
        selection = .newThread
        manualOverrideReviewID = context?.reviewId ?? "__none__"
        guard let context else {
            pendingPreferredRepoContext = nil
            return
        }
        if let matchingRepo = findMatchingRepo(for: context, in: repos) {
            pendingPreferredRepoContext = nil
            selectDraftRepo(
                matchingRepo,
                preferredBaseRef: context.baseRef.isEmpty ? nil : context.baseRef
            )
        } else {
            pendingPreferredRepoContext = context
        }
    }

    private func findMatchingRepo(for context: ReviewContextSnapshot, in repoList: [RepoInfo]) -> RepoInfo? {
        let normContextPath = ThreadReviewLinker.normalizePath(context.repoPath)
        return repoList.first(where: {
            ThreadReviewLinker.normalizePath($0.path) == normContextPath
        }) ?? repoList.first(where: {
            $0.name.caseInsensitiveCompare(context.repoName) == .orderedSame
                || $0.displayName.caseInsensitiveCompare(context.repoName) == .orderedSame
        })
    }

    /// Inserts a formatted code reference into the active thread's composer (or New Thread draft),
    /// auto-linking to the open review's branch thread when the Companion Drawer is currently hidden.
    func insertCodeQuote(
        _ quote: String,
        activeReview: ReviewContextSnapshot?,
        isCompanionPresented: Bool
    ) {
        let cleanQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuote.isEmpty else { return }

        let hasOverride = (activeReview != nil && manualOverrideReviewID == activeReview?.reviewId)
            || (activeReview == nil && manualOverrideReviewID == "__none__")
        let target = ThreadReviewLinker.resolveQuoteTarget(
            currentSelection: selection,
            isCompanionPresented: isCompanionPresented,
            hasManualOverrideForCurrentReview: hasOverride,
            activeReview: activeReview,
            sessions: sessions,
            hasUnsentNewThreadDraft: !trimmedDraftPrompt.isEmpty
        )

        if target == .newThread && !isCompanionPresented && trimmedDraftPrompt.isEmpty {
            prepareNewThread(for: activeReview)
        } else {
            selection = target
        }

        switch target {
        case let .session(sid):
            let updated = ThreadReviewLinker.appendCodeQuote(cleanQuote, to: followUpText(for: sid))
            setFollowUpText(updated, for: sid)
        case .newThread:
            draftPromptText = ThreadReviewLinker.appendCodeQuote(cleanQuote, to: draftPromptText)
        }
    }

    func selectDraftRepo(_ repo: RepoInfo, preferredBaseRef: String? = nil) {
        let isSameRepo = (draftSelectedRepo?.path == repo.path)
        draftSelectedRepo = repo
        UserDefaults.standard.set(repo.path, forKey: Self.lastRepoPathKey)
        if !isSameRepo {
            draftAvailableRefs = []
        }
        if let preferredBaseRef, !preferredBaseRef.isEmpty {
            draftSelectedBaseRef = preferredBaseRef
        } else if !isSameRepo || draftSelectedBaseRef.isEmpty {
            draftSelectedBaseRef = repo.defaultBaseRef
        }
        if !isSameRepo || draftAvailableRefs.isEmpty {
            Task { await loadDraftRefs(for: repo) }
        }
    }

    // MARK: - Server URL Switching

    func setServerURL(_ newURL: String) {
        guard serverURL != newURL else { return }
        serverURL = newURL
        hasLoadedInitialData = false
        errorMessage = nil
        selection = .newThread
        followUpDrafts = [:]
        manualOverrideReviewID = nil
        pendingPreferredRepoContext = nil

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

    // MARK: - Mutations & Networking

    func updateBadgeCount() {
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

    func upsertSession(_ updated: WorkSession) {
        sessionsVersion += 1
        if let idx = sessions.firstIndex(where: { $0.id == updated.id }) {
            sessions[idx] = updated
        } else {
            sessions.insert(updated, at: 0)
        }
        persistCachedSessions()
        updateBadgeCount()
    }

    func handleSessionDeleted(_ deletedID: String) {
        sessionsVersion += 1
        sessions.removeAll(where: { $0.id == deletedID })
        followUpDrafts.removeValue(forKey: deletedID)
        if selection == .session(deletedID) {
            selection = .newThread
        }
        persistCachedSessions()
        updateBadgeCount()
    }

    @discardableResult
    func refreshAll(silent: Bool = false, forceRefreshBackends: Bool = false) async -> Bool {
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
            hasLoadedInitialData = true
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

    func loadReposOnly() async {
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
        if let pendingContext = pendingPreferredRepoContext,
           selection == .newThread,
           let matched = findMatchingRepo(for: pendingContext, in: fetchedRepos) {
            pendingPreferredRepoContext = nil
            draftSelectedRepo = matched
            UserDefaults.standard.set(matched.path, forKey: Self.lastRepoPathKey)
            draftSelectedBaseRef = pendingContext.baseRef.isEmpty ? matched.defaultBaseRef : pendingContext.baseRef
            await loadDraftRefs(for: matched)
            return
        }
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

    func loadDraftRefs(for repo: RepoInfo) async {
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
    func refreshSessions(silent: Bool = true) async -> Bool {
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

    func persistDraftModelSelection(backend: String, model: String, effort: String) {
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

    func submitNewThread() {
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

    func toggleQueuePause() {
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

    func saveEditedQueuedSession(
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

    func moveQueuedSession(allQueued: [WorkSession], index: Int, delta: Int) {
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

    func promoteSessionNow(_ sess: WorkSession) {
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

    func cancelSession(_ sess: WorkSession) {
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

    func toggleSettled(_ sess: WorkSession) {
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

    func deleteSession(_ sess: WorkSession, removeWorktree: Bool) {
        busySessionID = sess.id
        errorMessage = nil
        Task {
            defer { busySessionID = nil }
            do {
                try await api.deleteWorkSession(sessionId: sess.id, removeWorktree: removeWorktree)
                handleSessionDeleted(sess.id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
