import RevueCore
import SwiftUI
import UIKit

@MainActor
struct AgentJobsSheetView: View {
    let reviewId: String
    let repoName: String
    let branch: String
    let getCurrentCommitSha: @MainActor () -> String
    let getCurrentCommitKey: @MainActor () -> String
    let getExpectedHeadSha: @MainActor () -> String
    let api: RevueAPIClient
    let availableBackends: [AgentBackendInfo]
    let initialBackend: String
    let onStartedBatchEdit: @MainActor (AgentEditJob) -> Void
    let onOpenInterdiff: @MainActor (String) -> Void
    let onJobMutated: @MainActor (AgentEditJob) -> Void
    let onCommentsChanged: @MainActor ([LineComment]) -> Void
    let onEditCommitMessage: (@MainActor () -> Void)?
    let onQuestionsChanged: (@MainActor ([AgentQuestion]) -> Void)?
    let onOpenQuestion: (@MainActor (AgentQuestion) -> Void)?
    let onAskNewQuestion: (@MainActor () -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var appLifecycle = AppForegroundObserver.shared

    @State private var comments: [LineComment] = []
    @State private var jobs: [AgentEditJob] = []
    @State private var questions: [AgentQuestion] = []
    @State private var selectedBackend: String = "agy"
    @State private var isLoading = false
    @State private var hasLoadedInitialData = false
    @State private var lastFlushedForegroundGeneration: Int
    @State private var busyActionID: String?
    @State private var errorMessage: String?
    @State private var editingQueuedJobID: String?
    @State private var editingQueuedJobText: String = ""
    @State private var editingQueuedJobBackend: String = "agy"

    init(
        reviewId: String,
        repoName: String,
        branch: String,
        getCurrentCommitSha: @escaping @MainActor () -> String,
        getCurrentCommitKey: @escaping @MainActor () -> String,
        getExpectedHeadSha: @escaping @MainActor () -> String,
        api: RevueAPIClient,
        availableBackends: [AgentBackendInfo],
        initialBackend: String,
        onStartedBatchEdit: @escaping @MainActor (AgentEditJob) -> Void,
        onOpenInterdiff: @escaping @MainActor (String) -> Void,
        onJobMutated: @escaping @MainActor (AgentEditJob) -> Void,
        onCommentsChanged: @escaping @MainActor ([LineComment]) -> Void,
        onEditCommitMessage: (@MainActor () -> Void)? = nil,
        onQuestionsChanged: (@MainActor ([AgentQuestion]) -> Void)? = nil,
        onOpenQuestion: (@MainActor (AgentQuestion) -> Void)? = nil,
        onAskNewQuestion: (@MainActor () -> Void)? = nil
    ) {
        self.reviewId = reviewId
        self.repoName = repoName
        self.branch = branch
        self.getCurrentCommitSha = getCurrentCommitSha
        self.getCurrentCommitKey = getCurrentCommitKey
        self.getExpectedHeadSha = getExpectedHeadSha
        self.api = api
        self.availableBackends = availableBackends
        self.initialBackend = initialBackend
        self.onStartedBatchEdit = onStartedBatchEdit
        self.onOpenInterdiff = onOpenInterdiff
        self.onJobMutated = onJobMutated
        self.onCommentsChanged = onCommentsChanged
        self.onEditCommitMessage = onEditCommitMessage
        self.onQuestionsChanged = onQuestionsChanged
        self.onOpenQuestion = onOpenQuestion
        self.onAskNewQuestion = onAskNewQuestion
        _selectedBackend = State(initialValue: initialBackend.isEmpty ? "agy" : initialBackend)
        _lastFlushedForegroundGeneration = State(initialValue: AppForegroundObserver.shared.foregroundGeneration)
    }

    // MARK: - Derived State

    private var isDark: Bool { colorScheme == .dark }

    private var currentCommitSha: String { getCurrentCommitSha() }
    private var currentCommitKey: String { getCurrentCommitKey() }
    private var currentCommitShortSha: String {
        let sha = currentCommitSha
        return sha.isEmpty ? "HEAD" : String(sha.prefix(10))
    }

    private func commentBelongsToCurrentCommit(_ c: LineComment) -> Bool {
        let sha = currentCommitSha
        if sha.isEmpty { return true }
        if c.commitSha == sha { return true }
        let key = currentCommitKey
        if !key.isEmpty && c.commitKey == key { return true }
        return false
    }

    private var queuedCommentsForCommit: [LineComment] {
        comments.filter { $0.isActionable && commentBelongsToCurrentCommit($0) }
    }

    private var otherOpenComments: [LineComment] {
        comments.filter { $0.isActionable && !commentBelongsToCurrentCommit($0) }
    }

    private var hasRunningJob: Bool {
        jobs.contains(where: \.isRunning)
    }

    private var hasActivelyRunningJob: Bool {
        jobs.contains(where: \.isActivelyRunning)
    }

    private var activeRunningJobs: [AgentEditJob] {
        AgentQueueHelper.activeRunningEdits(from: jobs)
    }

    private var orderedQueuedJobs: [AgentEditJob] {
        AgentQueueHelper.orderedQueuedEdits(from: jobs)
    }

    private var historyJobs: [AgentEditJob] {
        AgentQueueHelper.historyEdits(from: jobs)
    }

    private var runningQuestionCount: Int {
        questions.filter(\.isActivelyRunning).count
    }

    private var queuedQuestionTurnCount: Int {
        questions.reduce(0) { $0 + $1.queuedTurnCount }
    }

    private var hasRunningActivity: Bool {
        hasRunningJob || questions.contains(where: \.isRunning)
    }

    private var totalOpenNotesCount: Int {
        queuedCommentsForCommit.count + otherOpenComments.count
    }

    private var showLiveSummaryStrip: Bool {
        !activeRunningJobs.isEmpty
            || !orderedQueuedJobs.isEmpty
            || runningQuestionCount > 0
            || queuedQuestionTurnCount > 0
            || totalOpenNotesCount > 0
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

    // MARK: - Visual Palette

    private var sheetCanvasBackground: Color {
        isDark
            ? Color(red: 0.075, green: 0.08, blue: 0.092)
            : Color(uiColor: .systemGroupedBackground)
    }

    private var cardSurfaceBackground: Color {
        isDark
            ? Color(red: 0.135, green: 0.143, blue: 0.16)
            : Color(uiColor: .secondarySystemGroupedBackground)
    }

    private var cardWellBackground: Color {
        isDark
            ? Color(red: 0.095, green: 0.10, blue: 0.115)
            : Color(uiColor: .tertiarySystemGroupedBackground)
    }

    private var neutralCardBorder: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.11)
    }

    private var wellBorderColor: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.06)
    }

    private var queuedAmberColor: Color {
        isDark
            ? Color(red: 1.0, green: 0.72, blue: 0.20)
            : Color(red: 0.76, green: 0.45, blue: 0.0)
    }

    private var indigoAccentColor: Color {
        isDark
            ? Color(red: 0.56, green: 0.60, blue: 1.0)
            : Color.indigo
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if showLiveSummaryStrip {
                        liveSummaryStrip
                    }

                    if let errorMessage {
                        errorCard(errorMessage)
                    }

                    if !activeRunningJobs.isEmpty {
                        runningEditsSection
                    }

                    if !orderedQueuedJobs.isEmpty {
                        queuedEditsSection
                    }

                    if let onEditCommitMessage, !currentCommitSha.isEmpty {
                        commitMessageSection(onEditCommitMessage)
                    }

                    if !queuedCommentsForCommit.isEmpty {
                        savedNotesForCommitSection
                    }

                    if !otherOpenComments.isEmpty {
                        otherSavedNotesSection
                    }

                    if onAskNewQuestion != nil || !questions.isEmpty {
                        questionsSection
                    }

                    editHistorySection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(sheetCanvasBackground.ignoresSafeArea())
            .refreshable {
                await refreshData()
            }
            .navigationTitle("Agent Edits & Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await refreshData() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: "\(appLifecycle.isForeground):\(appLifecycle.foregroundGeneration)") {
                guard appLifecycle.isForeground else { return }
                let currentGen = appLifecycle.foregroundGeneration
                if currentGen != lastFlushedForegroundGeneration {
                    lastFlushedForegroundGeneration = currentGen
                    await RevueAPIClient.flushIdleConnections()
                    guard !Task.isCancelled, appLifecycle.isForeground else { return }
                }
                let retryDelaysNs: [UInt64] = [350_000_000, 900_000_000]
                for attempt in 0...retryDelaysNs.count {
                    guard !Task.isCancelled, appLifecycle.isForeground else { return }
                    let ok = await refreshData(silent: hasLoadedInitialData)
                    if ok && !Task.isCancelled {
                        hasLoadedInitialData = true
                        return
                    }
                    if attempt < retryDelaysNs.count {
                        try? await Task.sleep(nanoseconds: retryDelaysNs[attempt])
                    }
                }
            }
            .task(id: "\(appLifecycle.isForeground):\(appLifecycle.foregroundGeneration):\(hasRunningActivity)") {
                guard appLifecycle.isForeground && hasRunningActivity else { return }
                var consecutiveFailures = 0
                while !Task.isCancelled {
                    let anyActive = hasActivelyRunningJob || runningQuestionCount > 0
                    let baseNs: UInt64 = anyActive ? 1_200_000_000 : 2_500_000_000
                    let delayNs = PollBackoffPolicy.delayNanoseconds(
                        baseNs: baseNs,
                        consecutiveFailures: consecutiveFailures,
                        maxNs: 12_000_000_000
                    )
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled, appLifecycle.isForeground, hasRunningActivity else { break }
                    let ok = await refreshData(silent: true)
                    consecutiveFailures = ok ? 0 : (consecutiveFailures + 1)
                }
            }
        }
    }

    // MARK: - Top Summary Strip & Error Banner

    private var liveSummaryStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if !activeRunningJobs.isEmpty {
                    summaryChip(
                        icon: "bolt.fill",
                        label: "\(activeRunningJobs.count) Running Edit\(activeRunningJobs.count == 1 ? "" : "s")",
                        tint: .cyan
                    )
                }
                if !orderedQueuedJobs.isEmpty {
                    summaryChip(
                        icon: "clock.arrow.2.circlepath",
                        label: "\(orderedQueuedJobs.count) Queued Edit\(orderedQueuedJobs.count == 1 ? "" : "s")",
                        tint: queuedAmberColor
                    )
                }
                if runningQuestionCount > 0 {
                    summaryChip(
                        icon: "sparkles",
                        label: "\(runningQuestionCount) Running Q&A",
                        tint: indigoAccentColor
                    )
                }
                if queuedQuestionTurnCount > 0 {
                    summaryChip(
                        icon: "text.badge.plus",
                        label: "\(queuedQuestionTurnCount) Queued Q&A Turn\(queuedQuestionTurnCount == 1 ? "" : "s")",
                        tint: queuedAmberColor
                    )
                }
                if totalOpenNotesCount > 0 {
                    summaryChip(
                        icon: "note.text",
                        label: "\(totalOpenNotesCount) Saved Note\(totalOpenNotesCount == 1 ? "" : "s")",
                        tint: .teal
                    )
                }
            }
        }
    }

    private func summaryChip(icon: String, label: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
            Text(label)
                .font(.system(size: 11, weight: .bold, design: .rounded))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(tint.opacity(isDark ? 0.18 : 0.13))
        .foregroundStyle(tint)
        .clipShape(Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .stroke(tint.opacity(0.38), lineWidth: 1)
        )
    }

    private func errorCard(_ message: String) -> some View {
        itemCard(accent: .orange, emphasized: true) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                Text(message)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Sections

    private var runningEditsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Running Edit",
                icon: "bolt.fill",
                tint: .cyan,
                count: activeRunningJobs.count,
                subtitle: "Active now"
            )
            VStack(spacing: 12) {
                ForEach(Array(activeRunningJobs.enumerated()), id: \.element.id) { idx, job in
                    jobCard(job, index: activeRunningJobs.count > 1 ? idx : nil, emphasized: true)
                }
            }
        }
    }

    private var queuedEditsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Queued Edits",
                icon: "list.number",
                tint: queuedAmberColor,
                count: orderedQueuedJobs.count,
                subtitle: "Runs in order"
            )
            VStack(spacing: 12) {
                ForEach(Array(orderedQueuedJobs.enumerated()), id: \.element.id) { idx, job in
                    queuedJobCard(job, index: idx, allQueued: orderedQueuedJobs)
                }
            }
        }
    }

    private func commitMessageSection(_ onEditCommitMessage: @escaping @MainActor () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Commit Message",
                icon: "text.alignleft",
                tint: .purple,
                subtitle: currentCommitShortSha
            )
            Button {
                onEditCommitMessage()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "pencil")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.purple)
                        .frame(width: 28, height: 28)
                        .background(Color.purple.opacity(isDark ? 0.22 : 0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text("Edit Commit Message Directly")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(cardSurfaceBackground)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(neutralCardBorder, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(hasActivelyRunningJob || busyActionID != nil)
            .opacity((hasActivelyRunningJob || busyActionID != nil) ? 0.55 : 1.0)
            .accessibilityIdentifier("revue.jobs.editCommitMessageButton")
        }
    }

    private var savedNotesForCommitSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Saved Notes on \(currentCommitShortSha)",
                icon: "note.text",
                tint: .cyan,
                count: queuedCommentsForCommit.count,
                subtitle: "Ready to send"
            )

            VStack(spacing: 10) {
                ForEach(Array(queuedCommentsForCommit.enumerated()), id: \.element.id) { idx, cmt in
                    commentCard(cmt, index: idx)
                }
            }

            // Dedicated dispatch control card visually separated from individual notes.
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Agent", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Picker("Agent", selection: $selectedBackend) {
                        ForEach(backendChoices) { b in
                            Text(b.available ? b.name : "\(b.name) (missing)").tag(b.id)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Button {
                    runBatchFix()
                } label: {
                    HStack(spacing: 8) {
                        if busyActionID == "batch" {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: hasRunningJob ? "clock.arrow.2.circlepath" : "wand.and.stars")
                        }
                        Text(
                            hasRunningJob
                                ? "Queue All \(queuedCommentsForCommit.count) on \(currentCommitShortSha)"
                                : "Fix All \(queuedCommentsForCommit.count) on \(currentCommitShortSha)"
                        )
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .disabled(busyActionID != nil)
                .accessibilityIdentifier("revue.jobs.fixAllButton")
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                ZStack {
                    cardSurfaceBackground
                    Color.cyan.opacity(isDark ? 0.06 : 0.04)
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.cyan.opacity(0.32), lineWidth: 1)
            )
        }
    }

    private var otherSavedNotesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Saved Notes on Other Commits",
                icon: "note.text",
                tint: .secondary,
                count: otherOpenComments.count
            )
            VStack(spacing: 10) {
                ForEach(Array(otherOpenComments.enumerated()), id: \.element.id) { idx, cmt in
                    commentCard(cmt, index: idx)
                }
            }
        }
    }

    private var questionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Read-Only Q&A",
                icon: "questionmark.bubble.fill",
                tint: indigoAccentColor,
                count: questions.count,
                activeCount: runningQuestionCount
            )

            if let onAskNewQuestion {
                Button {
                    onAskNewQuestion()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "plus.bubble.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(indigoAccentColor)
                            .frame(width: 28, height: 28)
                            .background(indigoAccentColor.opacity(isDark ? 0.22 : 0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        Text("Ask About Commit \(currentCommitShortSha)")
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .foregroundStyle(indigoAccentColor)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(indigoAccentColor.opacity(0.7))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(indigoAccentColor.opacity(isDark ? 0.11 : 0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(indigoAccentColor.opacity(isDark ? 0.40 : 0.30), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("revue.jobs.askCommitButton")
            }

            if !questions.isEmpty {
                VStack(spacing: 12) {
                    ForEach(Array(questions.enumerated()), id: \.element.id) { idx, q in
                        questionCard(q, index: idx)
                    }
                }
            }
        }
    }

    private var editHistorySection: some View {
        let hasActiveOrQueued = !activeRunningJobs.isEmpty || !orderedQueuedJobs.isEmpty
        let emptyCopy: String
        if !orderedQueuedJobs.isEmpty {
            emptyCopy = "Queued edits above will run automatically in order."
        } else if !activeRunningJobs.isEmpty {
            emptyCopy = "Active edit is shown above. Completed edits will appear here."
        } else {
            emptyCopy = "No agent edits yet. Tap any commit message line, gutter line number, or code token to edit directly or with an agent."
        }
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: hasActiveOrQueued ? "Edit History" : "Agent Commit Edits",
                icon: "wand.and.stars",
                tint: .secondary,
                count: historyJobs.count,
                subtitle: "\(repoName) @ \(branch)"
            )

            if isLoading && jobs.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Loading edit activity...")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(cardSurfaceBackground)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(neutralCardBorder, lineWidth: 1)
                )
            } else if historyJobs.isEmpty {
                Text(emptyCopy)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardSurfaceBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(neutralCardBorder, lineWidth: 1)
                    )
            } else {
                VStack(spacing: 12) {
                    ForEach(Array(historyJobs.enumerated()), id: \.element.id) { idx, job in
                        jobCard(
                            job,
                            index: historyJobs.count > 1 ? idx : nil,
                            emphasized: job.status == "failed"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Section & Card Chrome Helpers

    private func sectionHeader(
        title: String,
        icon: String,
        tint: Color,
        count: Int? = nil,
        subtitle: String? = nil,
        activeCount: Int = 0
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(tint)

            Text(title)
                .font(.system(.subheadline, design: .rounded).weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let count {
                Text("\(count)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(tint.opacity(isDark ? 0.22 : 0.14))
                    .foregroundStyle(tint)
                    .clipShape(Capsule(style: .continuous))
            }

            if activeCount > 0 {
                Text("\(activeCount) running")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.cyan.opacity(0.22))
                    .foregroundStyle(.cyan)
                    .clipShape(Capsule(style: .continuous))
            }

            Spacer(minLength: 6)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 2)
    }

    private func itemCard<Content: View>(
        accent: Color,
        emphasized: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                ZStack {
                    cardSurfaceBackground
                    if emphasized {
                        accent.opacity(isDark ? 0.08 : 0.06)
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
                    .stroke(
                        emphasized ? accent.opacity(isDark ? 0.55 : 0.45) : neutralCardBorder,
                        lineWidth: emphasized ? 1.25 : 1
                    )
            )
    }

    private func indexChip(_ index: Int, accent: Color, emphasized: Bool = false) -> some View {
        Text("#\(index + 1)")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(emphasized ? accent.opacity(0.24) : Color.secondary.opacity(isDark ? 0.22 : 0.14))
            .foregroundStyle(emphasized ? accent : Color.secondary)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func compactLocationLabel(
        _ loc: CompactLocation,
        icon: String,
        accent: Color
    ) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accent.opacity(0.9))

            VStack(alignment: .leading, spacing: 1) {
                Text(loc.primary)
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let dir = loc.directory, !dir.isEmpty {
                    Text(dir)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
        }
    }

    // MARK: - Q&A Card

    private func questionCard(_ q: AgentQuestion, index: Int) -> some View {
        let accent = statusColor(for: q.status)
        let isEmphasized = q.isRunning || q.status == "failed"
        let linkedCount = q.editJobIds.count
        let hasRunningLinked = jobs.contains { job in
            job.isRunning && (job.sourceQuestionId == q.id || q.editJobIds.contains(job.id))
        }
        let anchorIcon: String
        if q.isCommitMessage {
            anchorIcon = "text.alignleft"
        } else if q.isCommitLevel {
            anchorIcon = "square.stack"
        } else {
            anchorIcon = "doc.text"
        }

        let deleteDisabled = (busyActionID != nil || hasRunningLinked)

        return itemCard(accent: accent, emphasized: isEmphasized) {
            VStack(alignment: .leading, spacing: 9) {
                // Header strip: distinct item number, status badge, metadata pills (tappable to open), and isolated delete button.
                HStack(spacing: 6) {
                    Button {
                        onOpenQuestion?(q)
                    } label: {
                        HStack(spacing: 6) {
                            indexChip(index, accent: accent, emphasized: isEmphasized)
                            statusBadge(for: q.status)

                            Spacer(minLength: 4)

                            if q.isRunning {
                                if q.isActivelyRunning && q.queuedTurnCount > 0 {
                                    Text("+\(q.queuedTurnCount) queued")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(queuedAmberColor.opacity(0.22))
                                        .foregroundStyle(queuedAmberColor)
                                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                } else if q.isQueued && q.queuedTurnCount > 1 {
                                    Text("+\(q.queuedTurnCount - 1) more")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(queuedAmberColor.opacity(0.22))
                                        .foregroundStyle(queuedAmberColor)
                                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                }
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                if hasRunningLinked {
                                    Text("FIXING")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.cyan.opacity(0.22))
                                        .foregroundStyle(.cyan)
                                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                } else if linkedCount > 0 {
                                    Text("\(linkedCount) fix\(linkedCount == 1 ? "" : "es")")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.cyan.opacity(0.18))
                                        .foregroundStyle(.cyan)
                                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                }
                                if q.turns.count > 1 {
                                    Text("\(q.turns.count) turns")
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(isDark ? 0.20 : 0.12))
                                        .foregroundStyle(.secondary)
                                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if !q.isRunning {
                        Button(role: .destructive) {
                            deleteQuestion(q)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 11.5, weight: .semibold))
                                .frame(width: 28, height: 28)
                                .background(Color.red.opacity(isDark ? 0.14 : 0.09))
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.borderless)
                        .disabled(deleteDisabled)
                        .opacity(deleteDisabled ? 0.4 : 1.0)
                        .accessibilityLabel("Delete Q&A")
                    }
                }

                // Tappable card body: location anchor + divider + question + answer/progress well.
                Button {
                    onOpenQuestion?(q)
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            compactLocationLabel(
                                q.compactLocation,
                                icon: anchorIcon,
                                accent: indigoAccentColor
                            )
                            Spacer(minLength: 6)
                            if onOpenQuestion != nil {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        Divider()
                            .opacity(isDark ? 0.45 : 0.6)

                        Text(q.activeOrLatestQuestionText)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)

                        if q.isRunning {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("› \(q.latestProgressLine)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(q.isQueued ? queuedAmberColor : Color.cyan)
                                    .lineLimit(2)

                                if q.isActivelyRunning, let nextQueued = q.queuedTurns.first {
                                    HStack(spacing: 5) {
                                        Image(systemName: "clock.arrow.2.circlepath")
                                            .font(.system(size: 10, weight: .bold))
                                        Text("Next queued: \(nextQueued.question)")
                                            .font(.system(size: 11, weight: .medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(queuedAmberColor)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(cardWellBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke((q.isQueued ? queuedAmberColor : Color.cyan).opacity(0.25), lineWidth: 1)
                            )
                        } else if let ans = q.latestAnswerText, !ans.isEmpty {
                            inlineMarkdownPreview(AgentQueueHelper.compactPreviewText(ans))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(cardWellBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(wellBorderColor, lineWidth: 1)
                                )
                        } else if let err = q.error, !err.isEmpty {
                            Text(err)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.red)
                                .lineLimit(2)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.red.opacity(isDark ? 0.14 : 0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Saved Note Card

    private func commentCard(_ cmt: LineComment, index: Int) -> some View {
        let accent: Color = cmt.isCommitMessage ? .purple : .cyan
        let anchorIcon: String
        if cmt.isCommitMessage {
            anchorIcon = "text.alignleft"
        } else if cmt.isCommitLevel {
            anchorIcon = "square.stack"
        } else {
            anchorIcon = "doc.text"
        }

        return itemCard(accent: accent, emphasized: false) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    indexChip(index, accent: accent, emphasized: false)
                    Text("NOTE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(accent.opacity(0.20))
                        .foregroundStyle(accent)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                    Spacer(minLength: 4)

                    Text(String(cmt.commitSha.prefix(8)))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)

                    let deleteDisabled = (cmt.status == "running" || busyActionID != nil)
                    Button(role: .destructive) {
                        deleteComment(cmt)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .background(Color.red.opacity(isDark ? 0.14 : 0.09))
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.borderless)
                    .disabled(deleteDisabled)
                    .opacity(deleteDisabled ? 0.4 : 1.0)
                    .accessibilityLabel("Delete Saved Note")
                }

                compactLocationLabel(cmt.compactLocation, icon: anchorIcon, accent: accent)

                Divider()
                    .opacity(isDark ? 0.45 : 0.6)

                if let lineText = cmt.lineText, !lineText.isEmpty {
                    Text(lineText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(cardWellBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(wellBorderColor, lineWidth: 1)
                        )
                }

                Text(cmt.body)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Queued Edit Card

    private func queuedJobCard(_ job: AgentEditJob, index: Int, allQueued: [AgentEditJob]) -> some View {
        let isEditingThis = (editingQueuedJobID == job.id)
        let isNext = (index == 0)
        let posLabel = isNext ? "#1 NEXT" : "#\(index + 1)"

        return itemCard(accent: queuedAmberColor, emphasized: isNext) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Text(posLabel)
                        .font(.system(size: 10.5, weight: .heavy, design: .monospaced))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(isNext ? queuedAmberColor : queuedAmberColor.opacity(0.22))
                        .foregroundStyle(isNext ? Color.black.opacity(0.88) : queuedAmberColor)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                    statusBadge(for: job.status)

                    Text(job.backend)
                        .font(.system(.caption2, design: .monospaced).weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(isDark ? 0.22 : 0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                    if let srcQID = job.sourceQuestionId, !srcQID.isEmpty {
                        Text("FROM Q&A")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(indigoAccentColor.opacity(0.20))
                            .foregroundStyle(indigoAccentColor)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }

                    if job.comments.count > 1 {
                        Text("\(job.comments.count) NOTES")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.cyan.opacity(0.18))
                            .foregroundStyle(.cyan)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }

                    Spacer(minLength: 4)

                    if busyActionID == job.id {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                HStack(spacing: 6) {
                    Text(job.targetShortSha)
                        .font(.system(.caption, design: .monospaced).weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if !job.targetSubject.isEmpty {
                        Text(job.targetSubject)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Divider()
                    .opacity(isDark ? 0.45 : 0.6)

                if isEditingThis {
                    queuedJobInlineEditor(job)
                } else {
                    if !job.comments.isEmpty {
                        jobCommentsBlock(job.comments)
                    }

                    Text("› \(job.latestProgressLine)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(cardWellBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(wellBorderColor, lineWidth: 1)
                        )

                    HStack(spacing: 8) {
                        if allQueued.count > 1 {
                            Button {
                                moveQueuedJob(allQueued: allQueued, index: index, delta: -1)
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.caption.weight(.bold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(index == 0 || busyActionID != nil)
                            .accessibilityLabel("Move Queued Edit Up")

                            Button {
                                moveQueuedJob(allQueued: allQueued, index: index, delta: 1)
                            } label: {
                                Image(systemName: "arrow.down")
                                    .font(.caption.weight(.bold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(index + 1 >= allQueued.count || busyActionID != nil)
                            .accessibilityLabel("Move Queued Edit Down")
                        }

                        if job.canEditInQueue {
                            Button {
                                editingQueuedJobID = job.id
                                editingQueuedJobText = job.primaryInstruction
                                editingQueuedJobBackend = job.backend.isEmpty ? selectedBackend : job.backend
                                errorMessage = nil
                            } label: {
                                Label("Edit", systemImage: "pencil")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(busyActionID != nil)
                        }

                        if let srcQID = job.sourceQuestionId,
                           !srcQID.isEmpty,
                           let linkedQuestion = questions.first(where: { $0.id == srcQID }),
                           let onOpenQuestion {
                            Button {
                                onOpenQuestion(linkedQuestion)
                            } label: {
                                Label("Q&A", systemImage: "questionmark.bubble")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .tint(indigoAccentColor)
                            .controlSize(.small)
                        }

                        Spacer()

                        Button(role: .destructive) {
                            cancelJob(job)
                        } label: {
                            Label("Cancel", systemImage: "xmark.circle")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busyActionID != nil)
                    }
                }
            }
        }
    }

    private func queuedJobInlineEditor(_ job: AgentEditJob) -> some View {
        let trimmed = editingQueuedJobText.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            TextField("Edit queued instruction...", text: $editingQueuedJobText, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(cardWellBackground)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(queuedAmberColor.opacity(0.6), lineWidth: 1)
                )

            HStack(spacing: 8) {
                Menu {
                    ForEach(backendChoices) { backend in
                        Button {
                            editingQueuedJobBackend = backend.id
                        } label: {
                            let label = backend.available ? backend.name : "\(backend.name) (missing)"
                            if backend.id == editingQueuedJobBackend {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(editingQueuedJobBackend)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(cardWellBackground)
                    .clipShape(Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(neutralCardBorder, lineWidth: 1)
                    )
                }

                Spacer()

                Button("Cancel") {
                    editingQueuedJobID = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Save") {
                    saveQueuedJobEdit(job)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)
                .disabled(trimmed.isEmpty || busyActionID != nil)
            }
        }
    }

    // MARK: - Active & Historical Edit Job Card

    private func jobCard(_ job: AgentEditJob, index: Int?, emphasized: Bool) -> some View {
        let accent = statusColor(for: job.status)
        return itemCard(accent: accent, emphasized: emphasized) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    if let index {
                        indexChip(index, accent: accent, emphasized: emphasized)
                    }
                    statusBadge(for: job.status)

                    Text(job.backend)
                        .font(.system(.caption2, design: .monospaced).weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(isDark ? 0.22 : 0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                    if let srcQID = job.sourceQuestionId, !srcQID.isEmpty {
                        Text("FROM Q&A")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(indigoAccentColor.opacity(0.20))
                            .foregroundStyle(indigoAccentColor)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }

                    if job.comments.count > 1 {
                        Text("\(job.comments.count) NOTES")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.cyan.opacity(0.18))
                            .foregroundStyle(.cyan)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }

                    Spacer(minLength: 4)

                    if job.isRunning {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                HStack(spacing: 6) {
                    if let newShort = job.newShortSha, !newShort.isEmpty {
                        Text("\(job.targetShortSha) → \(newShort)")
                            .font(.system(.caption, design: .monospaced).weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    } else {
                        Text(job.targetShortSha)
                            .font(.system(.caption, design: .monospaced).weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if !job.targetSubject.isEmpty {
                        Text(job.targetSubject)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                if !job.comments.isEmpty
                    || (job.summary?.isEmpty == false)
                    || (job.diffStat?.isEmpty == false)
                    || (job.error?.isEmpty == false)
                    || !job.progress.isEmpty
                    || hasJobActionButtons(job) {
                    Divider()
                        .opacity(isDark ? 0.45 : 0.6)
                }

                if !job.comments.isEmpty {
                    jobCommentsBlock(job.comments)
                }

                if let summary = job.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.green.opacity(isDark ? 0.13 : 0.09))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.green.opacity(0.28), lineWidth: 1)
                        )
                }

                if let diffStat = job.diffStat, !diffStat.isEmpty {
                    Text(diffStat)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                if let err = job.error, !err.isEmpty {
                    Text(err)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.red)
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(isDark ? 0.14 : 0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.red.opacity(0.30), lineWidth: 1)
                        )
                }

                if !job.progress.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(job.progress.suffix(6).enumerated()), id: \.offset) { _, line in
                            Text("› \(line)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardWellBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(wellBorderColor, lineWidth: 1)
                    )
                }

                if hasJobActionButtons(job) {
                    HStack(spacing: 8) {
                        if job.isRunning {
                            Button(role: .destructive) {
                                cancelJob(job)
                            } label: {
                                Label("Cancel", systemImage: "xmark.circle")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(busyActionID != nil)
                        }

                        if job.status == "succeeded" && !job.oldHeadSha.isEmpty {
                            Button {
                                onOpenInterdiff(job.oldHeadSha)
                                dismiss()
                            } label: {
                                Label("Interdiff", systemImage: "arrow.left.arrow.right")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .tint(.cyan)
                            .controlSize(.small)
                        }

                        if let srcQID = job.sourceQuestionId,
                           !srcQID.isEmpty,
                           let linkedQuestion = questions.first(where: { $0.id == srcQID }),
                           let onOpenQuestion {
                            Button {
                                onOpenQuestion(linkedQuestion)
                            } label: {
                                Label("Q&A", systemImage: "questionmark.bubble")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .tint(indigoAccentColor)
                            .controlSize(.small)
                        }

                        Spacer()

                        if job.revertible {
                            Button(role: .destructive) {
                                revertJob(job)
                            } label: {
                                Label(busyActionID == job.id ? "Reverting..." : "Revert Edit", systemImage: "arrow.uturn.backward")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(busyActionID != nil)
                        }
                    }
                }
            }
        }
    }

    private func hasJobActionButtons(_ job: AgentEditJob) -> Bool {
        if job.isRunning || job.revertible { return true }
        if job.status == "succeeded" && !job.oldHeadSha.isEmpty { return true }
        if let srcQID = job.sourceQuestionId,
           !srcQID.isEmpty,
           onOpenQuestion != nil,
           questions.contains(where: { $0.id == srcQID }) {
            return true
        }
        return false
    }

    private func jobCommentsBlock(_ jobComments: [LineComment]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(jobComments) { c in
                let loc = c.compactLocation
                let tagAccent: Color = c.isCommitMessage ? .purple : .cyan
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(loc.primary)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(tagAccent)
                            .lineLimit(1)
                        if let dir = loc.directory, !dir.isEmpty {
                            Text(dir)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                    Text(c.body)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
            }
        }
    }

    // MARK: - Status & Formatting Helpers

    private func statusColor(for status: String) -> Color {
        switch status {
        case "running": return .cyan
        case "queued": return queuedAmberColor
        case "succeeded": return .green
        case "failed": return .red
        case "cancelled": return .secondary
        case "reverted": return .purple
        default: return .secondary
        }
    }

    private func statusBadge(for status: String) -> some View {
        let color = statusColor(for: status)
        return Text(status.uppercased())
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.20))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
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

    @discardableResult
    private func refreshData(silent: Bool = false) async -> Bool {
        if !silent {
            isLoading = true
        }
        defer { isLoading = false }
        do {
            async let fetchedComments = api.listComments(reviewId: reviewId)
            async let fetchedJobs = api.listEditJobs(reviewId: reviewId)
            async let fetchedQuestions: [AgentQuestion]? = try? api.listQuestions(reviewId: reviewId)
            let (cList, jList, qListOpt) = try await (fetchedComments, fetchedJobs, fetchedQuestions)
            let commentsChanged = (comments != cList)
            let jobsChanged = (jobs != jList)
            let questionsChanged = (qListOpt != nil && questions != qListOpt)
            if commentsChanged {
                comments = cList
            }
            if jobsChanged {
                jobs = jList
            }
            if let qList = qListOpt, questionsChanged {
                questions = qList
            }
            if let editingID = editingQueuedJobID,
               !jList.contains(where: { $0.id == editingID && $0.isQueued }) {
                editingQueuedJobID = nil
            }
            if commentsChanged {
                onCommentsChanged(cList)
            }
            if let qList = qListOpt, questionsChanged {
                onQuestionsChanged?(qList)
            }
            if !silent && errorMessage != nil {
                errorMessage = nil
            }
            return true
        } catch {
            if !silent {
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    private func deleteQuestion(_ q: AgentQuestion) {
        busyActionID = q.id
        errorMessage = nil
        Task {
            defer { busyActionID = nil }
            do {
                try await api.deleteQuestion(reviewId: reviewId, questionId: q.id)
                await refreshData(silent: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteComment(_ cmt: LineComment) {
        busyActionID = cmt.id
        errorMessage = nil
        Task {
            defer { busyActionID = nil }
            do {
                try await api.deleteComment(reviewId: reviewId, commentId: cmt.id)
                await refreshData(silent: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func runBatchFix() {
        let ids = queuedCommentsForCommit.map(\.id)
        guard !ids.isEmpty else { return }
        let targetSha = currentCommitSha.isEmpty ? queuedCommentsForCommit[0].commitSha : currentCommitSha
        let expectedHead = QuestionThreadTimeline.effectiveExpectedHeadSha(
            currentHeadSha: getExpectedHeadSha(),
            linkedJobs: jobs
        )
        busyActionID = "batch"
        errorMessage = nil
        let backend = selectedBackend
        Task {
            defer { busyActionID = nil }
            do {
                let job = try await RevueBackgroundTask.run(name: "RevueStartBatchEdit") {
                    try await api.startBatchEdit(
                        reviewId: reviewId,
                        commitSha: targetSha,
                        expectedHeadSha: expectedHead,
                        backend: backend,
                        commentIds: ids
                    )
                }
                onStartedBatchEdit(job)
                await refreshData(silent: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func cancelJob(_ job: AgentEditJob) {
        busyActionID = job.id
        errorMessage = nil
        Task {
            defer { busyActionID = nil }
            do {
                let updated = try await api.cancelEditJob(reviewId: reviewId, jobId: job.id)
                onJobMutated(updated)
                await refreshData(silent: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func revertJob(_ job: AgentEditJob) {
        busyActionID = job.id
        errorMessage = nil
        Task {
            defer { busyActionID = nil }
            do {
                let updated = try await api.revertEditJob(reviewId: reviewId, jobId: job.id)
                onJobMutated(updated)
                await refreshData(silent: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func saveQueuedJobEdit(_ job: AgentEditJob) {
        let trimmed = editingQueuedJobText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let backend = editingQueuedJobBackend
        busyActionID = job.id
        errorMessage = nil
        Task {
            defer { busyActionID = nil }
            do {
                let updated = try await api.updateQueuedEdit(
                    reviewId: reviewId,
                    jobId: job.id,
                    instruction: trimmed,
                    backend: backend
                )
                editingQueuedJobID = nil
                onJobMutated(updated)
                await refreshData(silent: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func moveQueuedJob(allQueued: [AgentEditJob], index: Int, delta: Int) {
        guard let target = AgentQueueHelper.reorderTarget(movingIndex: index, delta: delta, count: allQueued.count) else {
            return
        }
        let moving = allQueued[index]
        let beforeJobId: String?
        switch target {
        case let .beforeIndex(bi):
            beforeJobId = allQueued[bi].id
        case .end:
            beforeJobId = nil
        }
        busyActionID = moving.id
        errorMessage = nil
        Task {
            defer { busyActionID = nil }
            do {
                let previousByID = Dictionary(jobs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                let updatedJobs = try await api.reorderQueuedEdits(
                    reviewId: reviewId,
                    jobId: moving.id,
                    beforeJobId: beforeJobId
                )
                jobs = updatedJobs
                for updatedJob in updatedJobs where previousByID[updatedJob.id] != updatedJob {
                    onJobMutated(updatedJob)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
