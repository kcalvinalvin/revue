import RevueCore
import SwiftUI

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
    @Environment(\.scenePhase) private var scenePhase

    @State private var comments: [LineComment] = []
    @State private var jobs: [AgentEditJob] = []
    @State private var questions: [AgentQuestion] = []
    @State private var selectedBackend: String = "agy"
    @State private var isLoading = false
    @State private var busyActionID: String?
    @State private var errorMessage: String?
    @State private var foregroundTick: Int = 0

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
    }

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

    private var hasRunningActivity: Bool {
        hasRunningJob || questions.contains(where: \.isRunning)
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
            List {
                if let errorMessage {
                    Section("Error") {
                        Text(errorMessage)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.orange)
                    }
                }

                if let onEditCommitMessage, !currentCommitSha.isEmpty {
                    Section("Commit Message (\(currentCommitShortSha))") {
                        Button {
                            onEditCommitMessage()
                        } label: {
                            Label("Edit Commit Message Directly", systemImage: "pencil")
                                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        }
                        .disabled(hasRunningJob || busyActionID != nil)
                        .accessibilityIdentifier("revue.jobs.editCommitMessageButton")
                    }
                }

                if !queuedCommentsForCommit.isEmpty {
                    Section("Queued Comments on \(currentCommitShortSha) (\(queuedCommentsForCommit.count))") {
                        ForEach(queuedCommentsForCommit) { cmt in
                            commentRow(cmt)
                        }

                        HStack {
                            Label("Agent", systemImage: "sparkles")
                                .font(.subheadline)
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
                                    Image(systemName: "wand.and.stars")
                                }
                                Text("Fix All \(queuedCommentsForCommit.count) on \(currentCommitShortSha)")
                                    .font(.system(.subheadline, design: .rounded).weight(.bold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .disabled(hasRunningJob || busyActionID != nil)
                        .accessibilityIdentifier("revue.jobs.fixAllButton")
                    }
                }

                if !otherOpenComments.isEmpty {
                    Section("Queued Comments on Other Commits (\(otherOpenComments.count))") {
                        ForEach(otherOpenComments) { cmt in
                            commentRow(cmt)
                        }
                    }
                }

                if onAskNewQuestion != nil || !questions.isEmpty {
                    Section("Read-Only Q&A (\(questions.count))") {
                        if let onAskNewQuestion {
                            Button {
                                onAskNewQuestion()
                            } label: {
                                Label("Ask About Commit \(currentCommitShortSha)", systemImage: "questionmark.bubble")
                                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                    .foregroundStyle(.indigo)
                            }
                            .accessibilityIdentifier("revue.jobs.askCommitButton")
                        }

                        ForEach(questions) { q in
                            questionRow(q)
                        }
                    }
                }

                Section("Agent Commit Edits (\(repoName) @ \(branch))") {
                    if isLoading && jobs.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading edit activity...")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    } else if jobs.isEmpty {
                        Text("No agent edits yet. Tap any commit message line, gutter line number, or code token to edit directly or with an agent.")
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(jobs) { job in
                            jobRow(job)
                        }
                    }
                }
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
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    foregroundTick += 1
                }
            }
            .task(id: foregroundTick) {
                await refreshData(silent: foregroundTick > 0)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled else { break }
                    if hasRunningActivity {
                        await refreshData(silent: true)
                    }
                }
            }
        }
    }

    private func questionRow(_ q: AgentQuestion) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                statusBadge(for: q.status)
                Text(q.displayLocation)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.indigo)
                    .lineLimit(1)
                Spacer()
                if q.isRunning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    let linkedCount = q.editJobIds.count
                    let hasRunningLinked = jobs.contains { job in
                        job.isRunning && (job.sourceQuestionId == q.id || q.editJobIds.contains(job.id))
                    }
                    if hasRunningLinked {
                        Text("FIXING")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.cyan.opacity(0.22))
                            .foregroundStyle(.cyan)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    } else if linkedCount > 0 {
                        Text("\(linkedCount) fix\(linkedCount == 1 ? "" : "es")")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.cyan.opacity(0.18))
                            .foregroundStyle(.cyan)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    if q.turns.count > 1 {
                        Text("\(q.turns.count) turns")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Button(role: .destructive) {
                        deleteQuestion(q)
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busyActionID != nil || hasRunningLinked)
                }
            }

            Button {
                onOpenQuestion?(q)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(q.latestQuestionText)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if q.isRunning {
                        Text("› \(q.latestProgressLine)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else if let ans = q.latestAnswerText, !ans.isEmpty {
                        Text(ans)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    } else if let err = q.error, !err.isEmpty {
                        Text(err)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
    }

    private func commentRow(_ cmt: LineComment) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(cmt.displayLocation)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(cmt.isCommitMessage ? .purple : .cyan)
                    .lineLimit(1)
                Spacer()
                Text(String(cmt.commitSha.prefix(8)))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                Button(role: .destructive) {
                    deleteComment(cmt)
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(cmt.status == "running" || busyActionID != nil)
            }
            if let lineText = cmt.lineText, !lineText.isEmpty {
                Text(lineText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(cmt.body)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
        .padding(.vertical, 2)
    }

    private func jobRow(_ job: AgentEditJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                statusBadge(for: job.status)
                Text(job.backend)
                    .font(.system(.caption2, design: .monospaced).weight(.bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.18))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                if let srcQID = job.sourceQuestionId, !srcQID.isEmpty {
                    Text("FROM Q&A")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.indigo.opacity(0.20))
                        .foregroundStyle(.indigo)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                if let newShort = job.newShortSha, !newShort.isEmpty {
                    Text("\(job.targetShortSha) → \(newShort)")
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.primary)
                } else {
                    Text(job.targetShortSha)
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.primary)
                }
                Spacer()
                if job.isRunning {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if !job.targetSubject.isEmpty {
                Text(job.targetSubject)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            if !job.comments.isEmpty {
                ForEach(job.comments) { c in
                    Text("• \(c.displayLocation) — \(c.body)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                }
            }

            if let summary = job.summary, !summary.isEmpty {
                Text(summary)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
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
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            if !job.progress.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(job.progress.suffix(6).enumerated()), id: \.offset) { _, line in
                        Text("› \(line)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }

            HStack(spacing: 10) {
                if job.isRunning {
                    Button(role: .destructive) {
                        cancelJob(job)
                    } label: {
                        Label("Cancel", systemImage: "xmark.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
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
                    .tint(.indigo)
                }

                if job.revertible {
                    Button(role: .destructive) {
                        revertJob(job)
                    } label: {
                        Label(busyActionID == job.id ? "Reverting..." : "Revert Edit", systemImage: "arrow.uturn.backward")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .disabled(busyActionID != nil)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func statusBadge(for status: String) -> some View {
        let color: Color
        switch status {
        case "running", "queued": color = .cyan
        case "succeeded": color = .green
        case "failed": color = .red
        case "cancelled": color = .orange
        case "reverted": color = .purple
        default: color = .secondary
        }
        return Text(status.uppercased())
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.2))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func refreshData(silent: Bool = false) async {
        if !silent {
            isLoading = true
        }
        defer { isLoading = false }
        do {
            async let fetchedComments = api.listComments(reviewId: reviewId)
            async let fetchedJobs = api.listEditJobs(reviewId: reviewId)
            async let fetchedQuestions = (try? api.listQuestions(reviewId: reviewId)) ?? []
            let (cList, jList, qList) = try await (fetchedComments, fetchedJobs, fetchedQuestions)
            comments = cList
            jobs = jList
            questions = qList
            onCommentsChanged(cList)
            onQuestionsChanged?(qList)
            if !silent {
                errorMessage = nil
            }
        } catch {
            if !silent {
                errorMessage = error.localizedDescription
            }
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
        let expectedHead = getExpectedHeadSha()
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
}
