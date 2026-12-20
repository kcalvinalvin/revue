import RevueCore
import SwiftUI
import UIKit

/// Read-only AI question composer and live multi-turn Q&A reader for a code line,
/// commit message line, or whole commit, with in-chat redirection into write-and-fix commit edits.
@MainActor
struct AgentQuestionSheetView: View {
    private enum ChatComposerMode: String, Equatable {
        case ask
        case fix
    }

    private struct PendingFollowUpRecovery: Equatable {
        let questionId: String
        let baseTurnCount: Int
        let text: String
    }

    let reviewId: String
    let anchor: LineCommentAnchor?
    let initialQuestion: AgentQuestion?
    let existingQuestions: [AgentQuestion]
    let initialEditJobs: [AgentEditJob]
    let api: RevueAPIClient
    let availableBackends: [AgentBackendInfo]
    let initialBackend: String
    let getExpectedHeadSha: (@MainActor () -> String)?
    let getEditableBranchCommits: (@MainActor () -> (shas: Set<String>, keys: Set<String>)?)?
    let getRunningEditJob: (@MainActor () -> AgentEditJob?)?
    let onQuestionUpdated: @MainActor (AgentQuestion) -> Void
    let onQuestionDeleted: (@MainActor (String) -> Void)?
    let onEditJobStarted: (@MainActor (AgentEditJob) -> Void)?
    let onEditJobMutated: (@MainActor (AgentEditJob) -> Void)?
    let onCommentQueued: (@MainActor (LineComment) -> Void)?
    let onOpenInterdiff: (@MainActor (String) -> Void)?
    let onSwitchToFix: (@MainActor (LineCommentAnchor) -> Void)?
    let onActiveQuestionChanged: (@MainActor (String?) -> Void)?
    let onDismissed: (@MainActor () -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var appLifecycle = AppForegroundObserver.shared
    @ObservedObject private var liveBridge: QuestionSheetLiveBridge
    @StateObject private var speech = SpeechDictationController()

    @State private var activeQuestion: AgentQuestion?
    @State private var localExistingQuestions: [AgentQuestion]
    @State private var localEditJobs: [AgentEditJob]
    @State private var composerMode: ChatComposerMode = .ask
    @State private var questionText: String = ""
    @State private var followUpText: String = ""
    @State private var selectedBackend: String = "agy"
    @State private var selectedModel: String = ""
    @State private var selectedEffort: String = ""
    @State private var isSubmitting = false
    @State private var isCancelling = false
    @State private var busyJobActionID: String?
    @State private var submitError: String?
    @State private var queueFeedbackMessage: String?
    @State private var copiedTurnID: String?
    @State private var pollGeneration: Int = 0
    @State private var lastFlushedForegroundGeneration: Int
    @State private var pendingFollowUpRecovery: PendingFollowUpRecovery?
    @State private var isQueueTrayExpanded: Bool = true
    @State private var editingQueueItemID: String?
    @State private var editingQueueDraftText: String = ""
    @State private var editingQueueDraftBackend: String = "agy"
    @State private var editingQueueDraftModel: String = ""
    @State private var editingQueueDraftEffort: String = ""
    @State private var busyQueueItemID: String?
    @FocusState private var isComposerFocused: Bool
    @FocusState private var isFollowUpFocused: Bool

    private static let askBackendDefaultsKey = "revue.askAI.preferredBackend"
    private static let askModelDefaultsKey = "revue.askAI.preferredModel"
    private static let askEffortDefaultsKey = "revue.askAI.preferredEffort"

    private static let codeQuickChips = [
        "Explain what this does",
        "Why is this needed?",
        "Any bugs or edge cases?",
        "Is this thread-safe?",
        "Where is this called?",
        "Could this panic or fail?",
    ]

    private static let commitMessageQuickChips = [
        "Does this match the diff?",
        "What's missing here?",
        "Explain the motivation",
        "Any inaccurate claims?",
    ]

    private static let wholeCommitQuickChips = [
        "Summarize this commit",
        "Any bugs or edge cases?",
        "Why this approach?",
        "What tests cover this?",
        "Check error handling",
    ]

    private static let fixFromChatQuickChips = [
        "Fix the issue discussed above",
        "Apply the suggested fix",
        "Fix this and add a test",
        "Also update the commit message",
    ]

    init(
        reviewId: String,
        anchor: LineCommentAnchor?,
        initialQuestion: AgentQuestion? = nil,
        existingQuestions: [AgentQuestion] = [],
        initialEditJobs: [AgentEditJob] = [],
        liveBridge: QuestionSheetLiveBridge? = nil,
        api: RevueAPIClient,
        availableBackends: [AgentBackendInfo],
        initialBackend: String,
        getExpectedHeadSha: (@MainActor () -> String)? = nil,
        getEditableBranchCommits: (@MainActor () -> (shas: Set<String>, keys: Set<String>)?)? = nil,
        getRunningEditJob: (@MainActor () -> AgentEditJob?)? = nil,
        onQuestionUpdated: @escaping @MainActor (AgentQuestion) -> Void,
        onQuestionDeleted: (@MainActor (String) -> Void)? = nil,
        onEditJobStarted: (@MainActor (AgentEditJob) -> Void)? = nil,
        onEditJobMutated: (@MainActor (AgentEditJob) -> Void)? = nil,
        onCommentQueued: (@MainActor (LineComment) -> Void)? = nil,
        onOpenInterdiff: (@MainActor (String) -> Void)? = nil,
        onSwitchToFix: (@MainActor (LineCommentAnchor) -> Void)? = nil,
        onActiveQuestionChanged: (@MainActor (String?) -> Void)? = nil,
        onDismissed: (@MainActor () -> Void)? = nil
    ) {
        self.reviewId = reviewId
        self.anchor = anchor
        self.initialQuestion = initialQuestion
        self.existingQuestions = existingQuestions
        self.initialEditJobs = initialEditJobs
        self.api = api
        self.availableBackends = availableBackends
        self.initialBackend = initialBackend
        self.getExpectedHeadSha = getExpectedHeadSha
        self.getEditableBranchCommits = getEditableBranchCommits
        self.getRunningEditJob = getRunningEditJob
        self.onQuestionUpdated = onQuestionUpdated
        self.onQuestionDeleted = onQuestionDeleted
        self.onEditJobStarted = onEditJobStarted
        self.onEditJobMutated = onEditJobMutated
        self.onCommentQueued = onCommentQueued
        self.onOpenInterdiff = onOpenInterdiff
        self.onSwitchToFix = onSwitchToFix
        self.onActiveQuestionChanged = onActiveQuestionChanged
        self.onDismissed = onDismissed
        _liveBridge = ObservedObject(wrappedValue: liveBridge ?? QuestionSheetLiveBridge())
        _activeQuestion = State(initialValue: initialQuestion)
        _localExistingQuestions = State(initialValue: existingQuestions)
        _localEditJobs = State(initialValue: initialEditJobs)
        _lastFlushedForegroundGeneration = State(initialValue: AppForegroundObserver.shared.foregroundGeneration)

        let savedBackend = UserDefaults.standard.string(forKey: Self.askBackendDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let savedModel = UserDefaults.standard.string(forKey: Self.askModelDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let savedEffort = UserDefaults.standard.string(forKey: Self.askEffortDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let resolvedBackend: String
        let rawModel: String?
        let rawEffort: String?
        if let initialQuestion, !initialQuestion.backend.isEmpty {
            resolvedBackend = initialQuestion.backend
            rawModel = initialQuestion.turns.last?.model ?? initialQuestion.model
            rawEffort = initialQuestion.turns.last?.effort ?? initialQuestion.effort
        } else if !savedBackend.isEmpty,
                  availableBackends.isEmpty || availableBackends.contains(where: { $0.id.caseInsensitiveCompare(savedBackend) == .orderedSame && $0.available }) {
            resolvedBackend = savedBackend
            rawModel = savedModel
            rawEffort = savedEffort
        } else {
            resolvedBackend = initialBackend.isEmpty ? "agy" : initialBackend
            rawModel = nil
            rawEffort = nil
        }

        let norm = WorkSessionQueueHelper.normalizedSelection(
            backend: resolvedBackend,
            model: rawModel,
            effort: rawEffort,
            in: availableBackends
        )
        _selectedBackend = State(initialValue: resolvedBackend)
        _selectedModel = State(initialValue: norm.model)
        _selectedEffort = State(initialValue: norm.effort)
    }

    private var activeQuickChips: [String] {
        guard let anchor else { return Self.wholeCommitQuickChips }
        if anchor.isCommitMessage { return Self.commitMessageQuickChips }
        if anchor.isCommitLevel { return Self.wholeCommitQuickChips }
        return Self.codeQuickChips
    }

    private var contextualIdentifiers: [String] {
        anchor?.contextualIdentifiers ?? []
    }

    private var trimmedQuestion: String {
        questionText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedFollowUp: String {
        followUpText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var backendChoices: [AgentBackendInfo] {
        if !availableBackends.isEmpty {
            return availableBackends
        }
        return [
            AgentBackendInfo(id: "agy", name: "Antigravity (agy)", binary: "agy", available: true, isDefault: true),
            AgentBackendInfo(id: "claude", name: "Claude Code", binary: "claude", available: true, isDefault: false),
            AgentBackendInfo(id: "codex", name: "Codex CLI", binary: "codex", available: true, isDefault: false),
            AgentBackendInfo(id: "opencode", name: "OpenCode", binary: "opencode", available: true, isDefault: false),
        ]
    }

    private var fixBackendChoices: [AgentBackendInfo] {
        let writable = WorkSessionQueueHelper.writeCapableBackends(from: backendChoices)
        return writable.isEmpty ? backendChoices : writable
    }

    private var isSelectedBackendReadOnly: Bool {
        if let info = WorkSessionQueueHelper.backendInfo(for: selectedBackend, in: backendChoices) {
            return info.readOnly
        }
        return selectedBackend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "qwen"
    }

    private var effectiveFixBackend: String {
        if isSelectedBackendReadOnly {
            return WorkSessionQueueHelper.defaultWriteBackend(from: backendChoices, fallback: initialBackend)
        }
        return selectedBackend.isEmpty ? "agy" : selectedBackend
    }

    private var availableModelsForSelectedBackend: [AgentModelOption] {
        WorkSessionQueueHelper.modelOptions(for: selectedBackend, in: backendChoices)
    }

    private var availableEffortsForSelectedBackend: [String] {
        WorkSessionQueueHelper.availableEfforts(
            backend: selectedBackend,
            model: selectedModel,
            in: backendChoices
        )
    }

    private var activeEffortForSelectedBackend: String? {
        WorkSessionQueueHelper.effectiveEffort(
            backend: selectedBackend,
            model: selectedModel,
            effort: selectedEffort,
            in: backendChoices
        )
    }

    private func persistAskSelection(backend: String, model: String, effort: String) {
        let defaults = UserDefaults.standard
        defaults.set(backend, forKey: Self.askBackendDefaultsKey)
        if model.isEmpty {
            defaults.removeObject(forKey: Self.askModelDefaultsKey)
        } else {
            defaults.set(model, forKey: Self.askModelDefaultsKey)
        }
        if effort.isEmpty {
            defaults.removeObject(forKey: Self.askEffortDefaultsKey)
        } else {
            defaults.set(effort, forKey: Self.askEffortDefaultsKey)
        }
    }

    private func selectAskBackend(_ newBackend: String, persist: Bool = true) {
        let clean = newBackend.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let changed = clean.caseInsensitiveCompare(selectedBackend) != .orderedSame
        selectedBackend = clean
        if changed {
            if let info = WorkSessionQueueHelper.backendInfo(for: clean, in: backendChoices),
               let defModel = info.defaultModel, !defModel.isEmpty {
                let next = WorkSessionQueueHelper.selectModel(
                    backend: clean,
                    modelId: defModel,
                    currentEffort: info.defaultEffort,
                    in: backendChoices
                )
                selectedModel = next.model
                selectedEffort = next.effort
            } else {
                selectedModel = ""
                selectedEffort = ""
            }
        }
        if persist {
            persistAskSelection(backend: selectedBackend, model: selectedModel, effort: selectedEffort)
        }
    }

    private func selectAskModel(_ newModelId: String) {
        let next = WorkSessionQueueHelper.selectModel(
            backend: selectedBackend,
            modelId: newModelId,
            currentEffort: selectedEffort,
            in: backendChoices
        )
        selectedModel = next.model
        selectedEffort = next.effort
        persistAskSelection(backend: selectedBackend, model: selectedModel, effort: selectedEffort)
    }

    private func selectAskEffort(_ newEffort: String) {
        let next = WorkSessionQueueHelper.selectEffort(
            backend: selectedBackend,
            currentModel: selectedModel,
            newEffort: newEffort,
            in: backendChoices
        )
        selectedModel = next.model
        selectedEffort = next.effort
        persistAskSelection(backend: selectedBackend, model: selectedModel, effort: selectedEffort)
    }

    private func resolvedAskRequestModelAndEffort() -> (model: String?, effort: String?) {
        var pair = WorkSessionQueueHelper.requestModelAndEffort(
            backend: selectedBackend,
            model: selectedModel,
            effort: selectedEffort,
            in: backendChoices
        )
        if selectedBackend.lowercased() == "qwen",
           pair.effort == nil,
           let active = activeEffortForSelectedBackend {
            pair.effort = active
        }
        return pair
    }

    private var navigationTitleText: String {
        if activeQuestion != nil {
            return composerMode == .fix ? "Fix Commit (Write)" : "Ask AI (Read-Only)"
        }
        guard let anchor else { return "Ask AI" }
        if anchor.isCommitMessage { return "Ask About Commit Message" }
        if anchor.isCommitLevel { return "Ask About Commit" }
        return "Ask About Line"
    }

    private func linkedJobs(for q: AgentQuestion) -> [AgentEditJob] {
        QuestionThreadTimeline.linkedJobs(for: q, from: localEditJobs)
    }

    private var hasRunningLinkedJob: Bool {
        guard let q = activeQuestion else { return false }
        return linkedJobs(for: q).contains(where: \.isRunning)
    }

    private var activeRunningEditJob: AgentEditJob? {
        if let active = localEditJobs.first(where: \.isActivelyRunning) {
            return active
        }
        if let queued = AgentQueueHelper.orderedQueuedEdits(from: localEditJobs).first {
            return queued
        }
        return getRunningEditJob?()
    }

    private var canFixInitialAnchor: Bool {
        guard let anchor, !anchor.commitSha.isEmpty else { return false }
        if let getEditableBranchCommits {
            guard let branch = getEditableBranchCommits() else { return false }
            return QuestionThreadTimeline.isQuestionCommitEditable(
                targetSha: anchor.commitSha,
                commitKey: nil,
                branchCommitSHAs: branch.shas,
                branchCommitKeys: branch.keys,
                linkedJobs: localEditJobs
            )
        }
        return onSwitchToFix != nil && !anchor.isCommitLevel
    }

    private func canFixQuestion(_ q: AgentQuestion) -> Bool {
        if let getEditableBranchCommits {
            guard let branch = getEditableBranchCommits() else { return false }
            return QuestionThreadTimeline.isQuestionCommitEditable(
                targetSha: q.targetSha,
                commitKey: q.commitKey,
                branchCommitSHAs: branch.shas,
                branchCommitKeys: branch.keys,
                linkedJobs: localEditJobs
            )
        }
        return onSwitchToFix != nil && !q.isCommitLevel
    }

    private func currentBackendDisplayName() -> String {
        let targetId = (composerMode == .fix) ? effectiveFixBackend : selectedBackend
        let label = WorkSessionQueueHelper.shortBackendLabel(for: targetId)
        return label.isEmpty ? "agy" : label
    }

    var body: some View {
        NavigationStack {
            Group {
                if let q = activeQuestion {
                    conversationBody(q)
                } else {
                    composeBody
                }
            }
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        speech.stopRecording()
                        dismiss()
                    }
                }
                if let q = activeQuestion {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if canFixQuestion(q) {
                            if composerMode == .ask {
                                Button {
                                    switchComposerToFix()
                                } label: {
                                    Label("Fix", systemImage: "wand.and.stars")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .tint(.cyan)
                                .accessibilityIdentifier("revue.question.switchToFix")
                            } else {
                                Button {
                                    switchComposerToAsk()
                                } label: {
                                    Label("Ask", systemImage: "questionmark.bubble")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .tint(.indigo)
                                .accessibilityIdentifier("revue.question.switchToAsk")
                            }
                        }
                        if anchor != nil && !q.isRunning && !hasRunningLinkedJob {
                            Button {
                                speech.stopRecording()
                                activeQuestion = nil
                                composerMode = .ask
                                submitError = nil
                                queueFeedbackMessage = nil
                            } label: {
                                Image(systemName: "square.and.pencil")
                            }
                            .accessibilityLabel("New Question")
                            .accessibilityIdentifier("revue.question.newButton")
                        }
                    }
                }
            }
            .onAppear {
                onActiveQuestionChanged?(activeQuestion?.id)
                if liveBridge.syncVersion > 0 {
                    applyLiveBridgeSnapshot()
                }
            }
            .onChange(of: activeQuestion?.id) { _, newID in
                onActiveQuestionChanged?(newID)
                if pendingFollowUpRecovery?.questionId != newID {
                    pendingFollowUpRecovery = nil
                }
            }
            .onChange(of: liveBridge.syncVersion) { _, _ in
                applyLiveBridgeSnapshot()
            }
            .onDisappear {
                speech.stopRecording()
                onDismissed?()
            }
            .task(id: "\(activeQuestion?.id ?? ""):\(pollGeneration):\(appLifecycle.isForeground):\(appLifecycle.foregroundGeneration)") {
                guard appLifecycle.isForeground else { return }
                await syncAndPollActiveThread()
            }
        }
    }

    // MARK: - Compose New Question View

    private var composeBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let anchor {
                    anchorCard(anchor)
                }

                dictationButton(
                    titleIdle: "Dictate Question (Whisper)",
                    accessibilityId: "revue.question.dictateButton"
                ) { transcript in
                    let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleaned.isEmpty else { return }
                    let current = trimmedQuestion
                    if current.isEmpty {
                        questionText = cleaned
                    } else {
                        questionText = current + " " + cleaned
                    }
                }

                questionEditor
                quickChipStrip
                backendSelector

                if let submitError {
                    errorBanner(submitError)
                }

                if canFixInitialAnchor, let runningEdit = activeRunningEditJob {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "clock.arrow.2.circlepath")
                            .foregroundStyle(.cyan)
                            .padding(.top, 1)
                        Text("Edit running (\(runningEdit.backend) on \(runningEdit.targetShortSha)) — Queue Fix will run automatically when it finishes; Ask Only runs immediately.")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.cyan)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.cyan.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                if !localExistingQuestions.isEmpty {
                    existingQuestionsSection
                }
            }
            .padding(16)
        }
        .safeAreaInset(edge: .bottom) {
            composeActionBar
        }
    }

    private func anchorCard(_ anchor: LineCommentAnchor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(anchor.commitShortSha)
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.cyan.opacity(0.22))
                    .foregroundStyle(.cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                Text("READ-ONLY")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.indigo.opacity(0.24))
                    .foregroundStyle(.indigo)
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                if anchor.isCommitMessage {
                    Text("COMMIT MSG")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.22))
                        .foregroundStyle(.purple)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if anchor.isCommitLevel {
                    Text("WHOLE COMMIT")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.teal.opacity(0.22))
                        .foregroundStyle(.teal)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if anchor.side == "old" {
                    Text("DELETED LINE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.red.opacity(0.22))
                        .foregroundStyle(.red)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                if let token = anchor.tokenText, !token.isEmpty {
                    Text("token: \(token)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.20))
                        .foregroundStyle(.blue)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .lineLimit(1)
                }

                Spacer()
            }

            Text(anchor.displayLocation)
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)

            if !anchor.commitSubject.isEmpty && !anchor.isCommitLevel && !(anchor.isCommitMessage && anchor.line <= 1) {
                Text(anchor.commitSubject)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            if !anchor.contextLines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(anchor.contextLines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(line.lineNo > 0 ? String(format: "%4d", line.lineNo) : "    ")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(prefixSymbol(for: line.kind) + line.text)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(line.isTarget ? .primary : .secondary)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(snippetBackground(for: line))
                        .overlay(alignment: .leading) {
                            if line.isTarget {
                                Rectangle()
                                    .fill(Color.indigo)
                                    .frame(width: 3)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
            }

            Text("Never modifies files or git history — safe to ask anytime, even with uncommitted edits.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func dictationButton(
        titleIdle: String,
        accessibilityId: String,
        onTranscript: @escaping @MainActor (String) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isComposerFocused = false
                isFollowUpFocused = false
                speech.toggleRecording(api: api, contextualStrings: contextualIdentifiers) { transcript in
                    onTranscript(transcript)
                }
            } label: {
                HStack(spacing: 10) {
                    if speech.isTranscribing {
                        ProgressView()
                            .tint(.indigo)
                            .frame(width: 24, height: 24)
                    } else {
                        Image(systemName: (speech.isRecording || speech.isStarting) ? "stop.circle.fill" : "mic.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .symbolEffect(.pulse, isActive: speech.isRecording || speech.isStarting)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            speech.isRecording
                                ? "Listening — Tap to Transcribe"
                                : (speech.isTranscribing
                                    ? "Transcribing with Whisper..."
                                    : (speech.isStarting ? "Starting Microphone..." : titleIdle))
                        )
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                        if speech.isRecording {
                            Text("Speak naturally; tap again to transcribe with code symbols")
                                .font(.caption2)
                                .opacity(0.9)
                        } else if speech.isTranscribing {
                            Text("Tap to cancel")
                                .font(.caption2)
                                .opacity(0.85)
                        }
                    }

                    Spacer()

                    if speech.isRecording {
                        levelMeter
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(
                    speech.isRecording
                        ? Color.red.opacity(0.88)
                        : (speech.isTranscribing ? Color.indigo.opacity(0.14) : Color.indigo.opacity(0.22))
                )
                .foregroundStyle(speech.isRecording ? Color.white : Color.indigo)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(speech.isRecording ? Color.red : Color.indigo.opacity(0.5), lineWidth: 1.5)
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(accessibilityId)

            HStack(spacing: 8) {
                DictationAudioInputPickerMenu(
                    style: .sheetPill(accent: .indigo),
                    isDisabled: speech.isRecording || speech.isStarting,
                    activeRecordingInputName: speech.activeInputName,
                    accessibilityID: "revue.question.audioInputMenu"
                )
                Spacer(minLength: 4)
            }

            if let status = speech.statusMessage, !status.isEmpty {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            WhisperDownloadProgressStrip()
            if let err = speech.errorMessage, !err.isEmpty {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var levelMeter: some View {
        HStack(spacing: 3) {
            ForEach(0..<5, id: \.self) { idx in
                let threshold = Float(idx) * 0.18
                let active = speech.audioLevel > threshold
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white.opacity(active ? 1.0 : 0.3))
                    .frame(width: 4, height: CGFloat(8 + idx * 4))
            }
        }
    }

    private var questionEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Question")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !questionText.isEmpty {
                    Button("Clear") {
                        speech.stopRecording()
                        questionText = ""
                    }
                    .font(.caption)
                }
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $questionText)
                    .focused($isComposerFocused)
                    .font(.system(.body))
                    .frame(minHeight: 108, maxHeight: 180)
                    .padding(6)
                    .scrollContentBackground(.hidden)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(isComposerFocused ? Color.indigo : Color.secondary.opacity(0.3), lineWidth: 1)
                    )
                    .accessibilityIdentifier("revue.question.textEditor")

                if questionText.isEmpty {
                    Text(placeholderText)
                        .font(.system(.body))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var placeholderText: String {
        guard let anchor else {
            return "Tap Dictate above or ask a question about this commit..."
        }
        if anchor.isCommitMessage {
            return "Ask about this commit message or whether it matches the diff..."
        }
        if anchor.isCommitLevel {
            return "Tap Dictate above or ask anything about commit \(anchor.commitShortSha)..."
        }
        return "Tap Dictate above or ask a question about \(anchor.filePath):\(anchor.line)..."
    }

    private var quickChipStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(activeQuickChips, id: \.self) { chip in
                    Button(chip) {
                        speech.stopRecording()
                        if trimmedQuestion.isEmpty {
                            questionText = chip
                        } else {
                            let sep = questionText.hasSuffix(" ") ? "" : " "
                            questionText += sep + chip
                        }
                        isComposerFocused = true
                    }
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var backendSelector: some View {
        let backendBinding = Binding<String>(
            get: { selectedBackend },
            set: { selectAskBackend($0) }
        )
        let models = availableModelsForSelectedBackend
        let efforts = availableEffortsForSelectedBackend
        let currentEffort = activeEffortForSelectedBackend ?? efforts.first ?? ""

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Agent", systemImage: "questionmark.bubble")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Picker("Agent", selection: backendBinding) {
                    ForEach(backendChoices) { backend in
                        let label = backend.available ? backend.name : "\(backend.name) (missing)"
                        Text(label).tag(backend.id)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("revue.question.backendPicker")
            }

            if models.count > 1 {
                let resolvedModelId = WorkSessionQueueHelper.resolvedModelOption(
                    backend: selectedBackend,
                    model: selectedModel,
                    in: backendChoices
                )?.id ?? models.first?.id ?? ""
                let modelBinding = Binding<String>(
                    get: { resolvedModelId },
                    set: { selectAskModel($0) }
                )
                Divider()
                HStack {
                    Label("Model", systemImage: "cpu")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Picker("Model", selection: modelBinding) {
                        ForEach(models) { opt in
                            Text(opt.name).tag(opt.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("revue.question.modelPicker")
                }
            }

            if !efforts.isEmpty {
                let effortBinding = Binding<String>(
                    get: { currentEffort },
                    set: { selectAskEffort($0) }
                )
                Divider()
                HStack(spacing: 10) {
                    Label(
                        "Thinking",
                        systemImage: currentEffort == "off" ? "bolt.fill" : "brain"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(currentEffort == "off" ? Color.indigo : Color.primary)
                    Spacer(minLength: 8)
                    if efforts.count <= 4 {
                        Picker("Thinking", selection: effortBinding) {
                            ForEach(efforts, id: \.self) { eff in
                                Text(WorkSessionQueueHelper.shortEffortLabel(for: eff))
                                    .tag(eff)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 260)
                        .accessibilityIdentifier("revue.question.effortPicker")
                    } else {
                        Picker("Thinking", selection: effortBinding) {
                            ForEach(efforts, id: \.self) { eff in
                                Text(WorkSessionQueueHelper.shortEffortLabel(for: eff))
                                    .tag(eff)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("revue.question.effortPicker")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var existingQuestionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Previous Q&As")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                Text("\(localExistingQuestions.count)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(indigoAccentColor.opacity(0.20))
                    .foregroundStyle(indigoAccentColor)
                    .clipShape(Capsule(style: .continuous))
            }

            ForEach(Array(localExistingQuestions.enumerated()), id: \.element.id) { idx, item in
                let accent = questionStatusColor(for: item.status)
                let loc = item.compactLocation
                let isEmphasized = item.isRunning || item.status == "failed"

                Button {
                    speech.stopRecording()
                    activeQuestion = item
                    composerMode = .ask
                    let nextBackend = item.backend.isEmpty ? selectedBackend : item.backend
                    let nextModel = item.turns.last?.model ?? item.model
                    let nextEffort = item.turns.last?.effort ?? item.effort
                    let norm = WorkSessionQueueHelper.normalizedSelection(
                        backend: nextBackend,
                        model: nextModel,
                        effort: nextEffort,
                        in: backendChoices
                    )
                    selectedBackend = nextBackend
                    selectedModel = norm.model
                    selectedEffort = norm.effort
                    submitError = nil
                    queueFeedbackMessage = nil
                } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Text("#\(idx + 1)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.secondary.opacity(colorScheme == .dark ? 0.22 : 0.14))
                                .foregroundStyle(.secondary)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            statusBadge(for: item.status)
                            Spacer(minLength: 4)
                            if !item.editJobIds.isEmpty {
                                Text("\(item.editJobIds.count) fix\(item.editJobIds.count == 1 ? "" : "es")")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.cyan.opacity(0.2))
                                    .foregroundStyle(.cyan)
                                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                            if item.turns.count > 1 {
                                Text("\(item.turns.count) turns")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.secondary.opacity(colorScheme == .dark ? 0.20 : 0.12))
                                    .foregroundStyle(.secondary)
                                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }

                        HStack(spacing: 5) {
                            Text(loc.primary)
                                .font(.system(.caption2, design: .monospaced).weight(.bold))
                                .foregroundStyle(indigoAccentColor)
                                .lineLimit(1)
                            if let dir = loc.directory, !dir.isEmpty {
                                Text(dir)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }

                        Divider()
                            .opacity(colorScheme == .dark ? 0.45 : 0.6)

                        Text(item.activeOrLatestQuestionText)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if let ans = item.latestAnswerText, !ans.isEmpty {
                            compactPreviewLabel(AgentQueueHelper.compactPreviewText(ans))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 10)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        ZStack {
                            Color(uiColor: .secondarySystemBackground)
                            if isEmphasized {
                                accent.opacity(colorScheme == .dark ? 0.08 : 0.06)
                            }
                        }
                    )
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(accent.opacity(isEmphasized ? 0.95 : 0.72))
                            .frame(width: 3.5)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(
                                isEmphasized
                                    ? accent.opacity(0.50)
                                    : (colorScheme == .dark ? Color.white.opacity(0.13) : Color.black.opacity(0.10)),
                                lineWidth: isEmphasized ? 1.25 : 1
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var composeActionBar: some View {
        let willQueueFix = (activeRunningEditJob != nil)
        return HStack(spacing: 10) {
            if canFixInitialAnchor {
                Button {
                    submitFixInsteadOfAsk()
                } label: {
                    Label(
                        willQueueFix ? "Queue Fix" : "Fix Instead",
                        systemImage: willQueueFix ? "clock.arrow.2.circlepath" : "wand.and.stars"
                    )
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .frame(minWidth: 112)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(.cyan)
                .disabled(trimmedQuestion.isEmpty || isSubmitting || anchor == nil)
                .accessibilityIdentifier("revue.question.fixInsteadButton")
            }

            Button {
                submitNewQuestion()
            } label: {
                HStack(spacing: 8) {
                    if isSubmitting {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "questionmark.bubble.fill")
                    }
                    Text(isSubmitting ? "Starting..." : "Ask Agent (Read-Only)")
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.indigo)
            .disabled(trimmedQuestion.isEmpty || isSubmitting || anchor == nil)
            .accessibilityIdentifier("revue.question.submitButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - Live Multi-Turn Q&A & Escalated Fix Conversation View

    private func conversationBody(_ q: AgentQuestion) -> some View {
        let linked = linkedJobs(for: q)
        let timeline = QuestionThreadTimeline.buildNonQueued(question: q, allJobs: localEditJobs)
        let queuedItems = QuestionThreadTimeline.queuedItems(question: q, allJobs: localEditJobs)
        let lastNonQueuedTurnID = q.turns.last(where: { !$0.isQueued })?.id ?? q.id
        let allowFix = canFixQuestion(q)

        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    compactQuestionHeader(q, linkedJobs: linked)

                    ForEach(timeline) { item in
                        switch item {
                        case let .turn(idx, turn):
                            turnCard(
                                index: idx,
                                turn: turn,
                                isLast: turn.id == lastNonQueuedTurnID,
                                canFix: allowFix
                            )
                            .id(item.id)
                        case let .edit(idx, job):
                            editJobCard(index: idx, job: job)
                                .id(item.id)
                        }
                    }

                    if let submitError {
                        errorBanner(submitError)
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("revue.question.timelineBottom")
                }
                .padding(16)
            }
            .onChange(of: timeline.count) { _, _ in
                if let lastID = timeline.last?.id {
                    withAnimation {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
            .onChange(of: composerMode) { _, newMode in
                if newMode == .fix {
                    withAnimation {
                        proxy.scrollTo("revue.question.timelineBottom", anchor: .bottom)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if !queuedItems.isEmpty {
                    queuedTray(q, items: queuedItems)
                }
                followUpBar(q, queuedCount: queuedItems.count)
            }
        }
    }

    private func compactQuestionHeader(_ q: AgentQuestion, linkedJobs: [AgentEditJob]) -> some View {
        let hasRunningEdit = linkedJobs.contains(where: \.isRunning)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                statusBadge(for: q.status)
                Text(q.targetShortSha)
                    .font(.system(.caption2, design: .monospaced).weight(.bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.cyan.opacity(0.2))
                    .foregroundStyle(.cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                if !linkedJobs.isEmpty {
                    Text("Q&A → FIX (\(linkedJobs.count))")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.22))
                        .foregroundStyle(.cyan)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if composerMode == .fix {
                    Text("WRITE / FIX MODE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.22))
                        .foregroundStyle(.cyan)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else {
                    Text("READ-ONLY")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.indigo.opacity(0.2))
                        .foregroundStyle(.indigo)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Spacer()
                if !q.isRunning && !hasRunningEdit, onQuestionDeleted != nil {
                    Button(role: .destructive) {
                        deleteActiveQuestion(q)
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("revue.question.deleteButton")
                }
            }

            Text(q.displayLocation)
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .foregroundStyle(.primary)

            if let lineText = q.lineText, !lineText.isEmpty, !q.isCommitLevel {
                Text(lineText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.indigo.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else if !q.targetSubject.isEmpty {
                Text(q.targetSubject)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func turnCard(index: Int, turn: AgentQuestionTurn, isLast: Bool, canFix: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Question bubble
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Q\(index + 1)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.indigo.opacity(0.24))
                        .foregroundStyle(.indigo)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    Text(
                        WorkSessionQueueHelper.displayTurnAttribution(
                            backend: turn.backend,
                            model: turn.model,
                            effort: turn.effort,
                            in: backendChoices
                        )
                    )
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if turn.status != "succeeded" {
                        statusBadge(for: turn.status)
                    }
                }
                Text(turn.question)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.indigo.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            // Live progress while running
            if turn.isRunning {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(turn.latestProgressLine)
                            .font(.system(.footnote, design: .monospaced).weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Spacer()
                        Button(role: .destructive) {
                            cancelActiveQuestion()
                        } label: {
                            Label(isCancelling ? "Stopping..." : "Cancel", systemImage: "xmark.circle")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .disabled(isCancelling)
                        .accessibilityIdentifier("revue.question.cancelButton")
                    }

                    if turn.progress.count > 1 {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(turn.progress.suffix(5).enumerated()), id: \.offset) { _, line in
                                Text("› \(line)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }

                    Text("You can close this sheet and keep reading — the top banner will notify you when the answer is ready.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            // Answer block
            if let answer = turn.answer, !answer.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Label("Answer", systemImage: "text.bubble")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if canFix {
                            Button {
                                switchComposerToFix()
                            } label: {
                                Label("Fix This", systemImage: "wand.and.stars")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .tint(.cyan)
                            .controlSize(.small)
                            .accessibilityIdentifier("revue.question.answerFixButton.\(turn.id)")
                        }
                        Button {
                            UIPasteboard.general.string = answer
                            copiedTurnID = turn.id
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                if copiedTurnID == turn.id {
                                    copiedTurnID = nil
                                }
                            }
                        } label: {
                            Label(
                                copiedTurnID == turn.id ? "Copied" : "Copy",
                                systemImage: copiedTurnID == turn.id ? "checkmark" : "doc.on.doc"
                            )
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    MarkdownAnswerView(markdown: answer)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            // Error block
            if let err = turn.error, !err.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(err)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(turn.status == "cancelled" ? .orange : .red)
                    if isLast && !turn.isRunning {
                        Button {
                            composerMode = .ask
                            followUpText = turn.question
                            isFollowUpFocused = true
                        } label: {
                            Label("Retry Question", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((turn.status == "cancelled" ? Color.orange : Color.red).opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func editJobCard(index: Int, job: AgentEditJob) -> some View {
        let instruction = job.comments.first?.body ?? ""
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Label("FIX \(index + 1)", systemImage: "wand.and.stars")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.24))
                        .foregroundStyle(.cyan)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    editStatusBadge(for: job.status)
                    Text(job.backend)
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let newShort = job.newShortSha, !newShort.isEmpty {
                        Text("\(job.targetShortSha) → \(newShort)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.cyan)
                    } else {
                        Text(job.targetShortSha)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                if !instruction.isEmpty {
                    Text(instruction)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.cyan.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.cyan.opacity(0.35), lineWidth: 1)
            )

            if job.isRunning {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(job.latestProgressLine)
                            .font(.system(.footnote, design: .monospaced).weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Spacer()
                        let isStopping = (busyJobActionID == job.id) || (job.stage == "cancelling")
                        Button(role: .destructive) {
                            cancelLinkedEditJob(job)
                        } label: {
                            Label(isStopping ? "Stopping..." : "Cancel", systemImage: "xmark.circle")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .disabled(busyJobActionID != nil || job.stage == "cancelling")
                        .accessibilityIdentifier("revue.question.cancelFixButton.\(job.id)")
                    }

                    if job.progress.count > 1 {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(job.progress.suffix(5).enumerated()), id: \.offset) { _, line in
                                Text("› \(line)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }

                    Text("Applying edit to \(job.targetShortSha). You can close this sheet and keep reading — the top banner will notify you when it finishes.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            if (job.summary?.isEmpty == false) || (job.diffStat?.isEmpty == false) {
                VStack(alignment: .leading, spacing: 8) {
                    if let summary = job.summary, !summary.isEmpty {
                        HStack(spacing: 6) {
                            Label("Fix Applied", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.green)
                            if job.rebasedCommits > 0 {
                                Text("+\(job.rebasedCommits) rebased")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        Text(summary)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                    if let diffStat = job.diffStat, !diffStat.isEmpty {
                        Text(diffStat)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            if let err = job.error, !err.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(err)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(job.status == "cancelled" ? .orange : .red)
                    if !instruction.isEmpty && !job.isRunning {
                        Button {
                            composerMode = .fix
                            followUpText = instruction
                            isFollowUpFocused = true
                        } label: {
                            Label("Retry Fix", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(.cyan)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((job.status == "cancelled" ? Color.orange : Color.red).opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            if (job.status == "succeeded" && !job.oldHeadSha.isEmpty && onOpenInterdiff != nil) || job.revertible {
                HStack(spacing: 10) {
                    if job.status == "succeeded" && !job.oldHeadSha.isEmpty, let onOpenInterdiff {
                        Button {
                            speech.stopRecording()
                            onOpenInterdiff(job.oldHeadSha)
                            dismiss()
                        } label: {
                            Label("Interdiff", systemImage: "arrow.left.arrow.right")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(.cyan)
                        .controlSize(.small)
                        .accessibilityIdentifier("revue.question.fixInterdiffButton.\(job.id)")
                    }
                    if job.revertible {
                        Button(role: .destructive) {
                            revertLinkedEditJob(job)
                        } label: {
                            Label(
                                busyJobActionID == job.id ? "Reverting..." : "Revert Edit",
                                systemImage: "arrow.uturn.backward"
                            )
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busyJobActionID != nil)
                        .accessibilityIdentifier("revue.question.fixRevertButton.\(job.id)")
                    }
                    Spacer()
                }
            }
        }
    }

    // MARK: - T3-Code-Style Queued Tray

    private func queuedTray(_ q: AgentQuestion, items: [QueuedThreadItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isQueueTrayExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.2.circlepath")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(queuedAmberColor)
                    Text("Queued")
                        .font(.system(.caption, design: .rounded).weight(.bold))
                        .foregroundStyle(.primary)
                    Text("\(items.count)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(queuedAmberColor.opacity(0.22))
                        .foregroundStyle(queuedAmberColor)
                        .clipShape(Capsule(style: .continuous))
                    Text("Runs automatically in order")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: isQueueTrayExpanded ? "chevron.down" : "chevron.up")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("revue.question.queuedTrayHeader")

            if isQueueTrayExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                            queuedTrayRow(q, item: item, index: idx, allItems: items)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
                .frame(maxHeight: 224)
            }
        }
        .background(Color(uiColor: .secondarySystemBackground).opacity(0.97))
        .overlay(alignment: .top) {
            Divider()
        }
        .accessibilityIdentifier("revue.question.queuedTray")
    }

    private func queuedTrayRow(
        _ q: AgentQuestion,
        item: QueuedThreadItem,
        index: Int,
        allItems: [QueuedThreadItem]
    ) -> some View {
        let isEditingThis = (editingQueueItemID == item.id)
        let isBusyThis = (busyQueueItemID == item.id)
        let isFix = (item.itemKind == "edit")
        let isNext = (index == 0)
        let tintColor: Color = isFix ? .cyan : indigoAccentColor

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(isNext ? "#1 NEXT" : "#\(index + 1)")
                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(isNext ? queuedAmberColor : queuedAmberColor.opacity(0.20))
                    .foregroundStyle(isNext ? Color.black.opacity(0.88) : queuedAmberColor)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                Text(isFix ? "FIX" : "ASK")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(tintColor.opacity(0.22))
                    .foregroundStyle(tintColor)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                Text(item.backend)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)

                if let sha = item.targetShortSha, !sha.isEmpty {
                    Text(sha)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if isBusyThis {
                    ProgressView()
                        .controlSize(.mini)
                } else if !isEditingThis {
                    if allItems.count > 1 {
                        Button {
                            moveQueuedThreadItem(q, items: allItems, index: index, delta: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.caption2.weight(.bold))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.borderless)
                        .disabled(index == 0 || busyQueueItemID != nil)
                        .accessibilityLabel("Move Queued Item Up")

                        Button {
                            moveQueuedThreadItem(q, items: allItems, index: index, delta: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.bold))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.borderless)
                        .disabled(index + 1 >= allItems.count || busyQueueItemID != nil)
                        .accessibilityLabel("Move Queued Item Down")
                    }

                    if item.canEdit {
                        Button {
                            beginEditingQueueItem(item)
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption.weight(.semibold))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.borderless)
                        .disabled(busyQueueItemID != nil)
                        .accessibilityLabel("Edit Queued Item")
                    }

                    Button(role: .destructive) {
                        cancelQueuedThreadItem(q, item: item)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busyQueueItemID != nil)
                    .accessibilityLabel("Cancel Queued Item")
                }
            }

            Divider()
                .opacity(colorScheme == .dark ? 0.42 : 0.55)

            if isEditingThis {
                queuedItemInlineEditor(q, item: item, tint: tintColor)
            } else {
                Text(item.text)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ZStack {
                Color(uiColor: .tertiarySystemBackground)
                if isNext {
                    tintColor.opacity(colorScheme == .dark ? 0.08 : 0.05)
                }
            }
        )
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(tintColor.opacity(isNext ? 0.95 : 0.72))
                .frame(width: 3.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(tintColor.opacity(isNext ? 0.52 : 0.30), lineWidth: isNext ? 1.25 : 1)
        )
    }

    private func queuedItemInlineEditor(_ q: AgentQuestion, item: QueuedThreadItem, tint: Color) -> some View {
        let trimmedDraft = editingQueueDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Edit queued prompt...", text: $editingQueueDraftText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(tint.opacity(0.6), lineWidth: 1)
                )

            HStack(spacing: 8) {
                let draftBackendChoices = (item.itemKind == "edit") ? fixBackendChoices : backendChoices
                Menu {
                    ForEach(draftBackendChoices) { backend in
                        Button {
                            let changed = backend.id.caseInsensitiveCompare(editingQueueDraftBackend) != .orderedSame
                            editingQueueDraftBackend = backend.id
                            if changed {
                                if let defModel = backend.defaultModel, !defModel.isEmpty {
                                    let next = WorkSessionQueueHelper.selectModel(
                                        backend: backend.id,
                                        modelId: defModel,
                                        currentEffort: backend.defaultEffort,
                                        in: backendChoices
                                    )
                                    editingQueueDraftModel = next.model
                                    editingQueueDraftEffort = next.effort
                                } else {
                                    editingQueueDraftModel = ""
                                    editingQueueDraftEffort = ""
                                }
                            }
                        } label: {
                            let label = backend.available ? backend.name : "\(backend.name) (missing)"
                            if backend.id == editingQueueDraftBackend {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(WorkSessionQueueHelper.shortBackendLabel(for: editingQueueDraftBackend))
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .foregroundStyle(.secondary)
                    .clipShape(Capsule())
                }

                if item.itemKind == "turn" {
                    let draftEfforts = WorkSessionQueueHelper.availableEfforts(
                        backend: editingQueueDraftBackend,
                        model: editingQueueDraftModel,
                        in: backendChoices
                    )
                    let activeDraftEffort = WorkSessionQueueHelper.effectiveEffort(
                        backend: editingQueueDraftBackend,
                        model: editingQueueDraftModel,
                        effort: editingQueueDraftEffort,
                        in: backendChoices
                    )
                    if !draftEfforts.isEmpty, let activeDraftEffort {
                        Menu {
                            Section("Thinking") {
                                ForEach(draftEfforts, id: \.self) { eff in
                                    Button {
                                        let next = WorkSessionQueueHelper.selectEffort(
                                            backend: editingQueueDraftBackend,
                                            currentModel: editingQueueDraftModel,
                                            newEffort: eff,
                                            in: backendChoices
                                        )
                                        editingQueueDraftModel = next.model
                                        editingQueueDraftEffort = next.effort
                                    } label: {
                                        let title = WorkSessionQueueHelper.shortEffortLabel(for: eff)
                                        if eff == activeDraftEffort {
                                            Label(title, systemImage: "checkmark")
                                        } else {
                                            Text(title)
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: activeDraftEffort == "off" ? "bolt.fill" : "brain")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text(WorkSessionQueueHelper.shortEffortLabel(for: activeDraftEffort))
                                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 7.5, weight: .semibold))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color(uiColor: .secondarySystemBackground))
                            .foregroundStyle(.secondary)
                            .clipShape(Capsule())
                        }
                    }
                }

                Spacer()

                Button("Cancel") {
                    editingQueueItemID = nil
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Save") {
                    saveEditingQueueItem(q, item: item)
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.borderedProminent)
                .tint(item.itemKind == "edit" ? .cyan : .indigo)
                .controlSize(.small)
                .disabled(trimmedDraft.isEmpty || busyQueueItemID != nil)
            }
        }
    }

    private func followUpBar(_ q: AgentQuestion, queuedCount: Int) -> some View {
        let isFixMode = composerMode == .fix
        let allowFix = canFixQuestion(q)
        let runningEdit = activeRunningEditJob
        let accent: Color = isFixMode ? .cyan : .indigo
        let threadBusyForAsk = q.isRunning || hasRunningLinkedJob
        let repoBusyForFix = q.isRunning || (runningEdit != nil)
        let inputDisabled = isSubmitting
        let canSendAsk = !trimmedFollowUp.isEmpty && !isSubmitting
        let canSendFix = !trimmedFollowUp.isEmpty && !isSubmitting && allowFix
        let canQueueNote = !trimmedFollowUp.isEmpty && !isSubmitting && allowFix

        return VStack(spacing: 8) {
            if let feedback = queueFeedbackMessage, !feedback.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(feedback)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                    Spacer()
                }
                .padding(.horizontal, 16)
            }

            if let status = speech.statusMessage, !status.isEmpty {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
            WhisperDownloadProgressStrip(horizontalPadding: 16)
            if let err = speech.errorMessage, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }

            // Mode switcher row: Ask (Read-Only) <-> Fix Commit (Write) + compact Agent picker
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Button {
                        switchComposerToAsk()
                    } label: {
                        Label("Ask", systemImage: "questionmark.bubble")
                            .font(.system(.caption, design: .rounded).weight(.bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(composerMode == .ask ? Color.indigo.opacity(0.24) : Color.clear)
                            .foregroundStyle(composerMode == .ask ? Color.indigo : Color.secondary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("revue.question.modeAsk")

                    Button {
                        if allowFix {
                            switchComposerToFix()
                        } else {
                            submitError = "This commit cannot be edited from the current view (detached HEAD or not on the active branch)."
                        }
                    } label: {
                        Label("Fix Commit", systemImage: "wand.and.stars")
                            .font(.system(.caption, design: .rounded).weight(.bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(composerMode == .fix ? Color.cyan.opacity(0.24) : Color.clear)
                            .foregroundStyle(composerMode == .fix ? Color.cyan : (allowFix ? Color.secondary : Color.secondary.opacity(0.45)))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("revue.question.modeFix")
                }
                .padding(3)
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(Capsule())

                if queuedCount > 0 {
                    Text("+\(queuedCount) queued")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(accent.opacity(0.18))
                        .foregroundStyle(accent)
                        .clipShape(Capsule())
                }

                Spacer()

                DictationAudioInputPickerMenu(
                    style: .compactCapsule,
                    isDisabled: speech.isRecording || speech.isStarting,
                    activeRecordingInputName: speech.activeInputName,
                    accessibilityID: "revue.question.chatAudioInputMenu"
                )
                .layoutPriority(-1)

                let menuChoices = isFixMode ? fixBackendChoices : backendChoices
                let currentMenuBackend = isFixMode ? effectiveFixBackend : selectedBackend

                Menu {
                    ForEach(menuChoices) { backend in
                        Button {
                            selectAskBackend(backend.id, persist: !isFixMode)
                        } label: {
                            let label = backend.available ? backend.name : "\(backend.name) (missing)"
                            if backend.id.caseInsensitiveCompare(currentMenuBackend) == .orderedSame {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(currentBackendDisplayName())
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .foregroundStyle(.secondary)
                    .clipShape(Capsule())
                }
                .accessibilityIdentifier("revue.question.chatBackendMenu")

                if !isFixMode,
                   !availableEffortsForSelectedBackend.isEmpty,
                   let activeEff = activeEffortForSelectedBackend {
                    Menu {
                        Section("Thinking") {
                            ForEach(availableEffortsForSelectedBackend, id: \.self) { eff in
                                Button {
                                    selectAskEffort(eff)
                                } label: {
                                    let title = WorkSessionQueueHelper.shortEffortLabel(for: eff)
                                    if eff == activeEff {
                                        Label(title, systemImage: "checkmark")
                                    } else {
                                        Text(title)
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: activeEff == "off" ? "bolt.fill" : "brain")
                                .font(.system(size: 9, weight: .semibold))
                            Text(WorkSessionQueueHelper.shortEffortLabel(for: activeEff))
                                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            activeEff == "off"
                                ? Color.indigo.opacity(0.16)
                                : Color(uiColor: .secondarySystemBackground)
                        )
                        .foregroundStyle(activeEff == "off" ? Color.indigo : Color.secondary)
                        .clipShape(Capsule())
                    }
                    .accessibilityIdentifier("revue.question.chatEffortMenu")
                }
            }
            .padding(.horizontal, 16)

            if isFixMode {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: repoBusyForFix ? "clock.arrow.2.circlepath" : "wand.and.stars")
                            .font(.caption2)
                            .foregroundStyle(.cyan)
                        let ctxTurns = q.completedAnswerCount
                        let ctxSuffix = ctxTurns > 0
                            ? " · carries \(ctxTurns) Q&A turn\(ctxTurns == 1 ? "" : "s")"
                            : ""
                        Text("Writes to \(q.targetShortSha)\(ctxSuffix)")
                            .font(.system(size: 11, design: .monospaced).weight(.medium))
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 16)

                    if q.isRunning {
                        Text("Queues behind active Q&A turn — carries its answer and runs automatically.")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 16)
                    } else if let runningEdit {
                        Text("Queues behind \(runningEdit.backend) on \(runningEdit.targetShortSha) — runs automatically next.")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 16)
                    }

                    if trimmedFollowUp.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Self.fixFromChatQuickChips, id: \.self) { chip in
                                    Button(chip) {
                                        speech.stopRecording()
                                        followUpText = chip
                                        isFollowUpFocused = true
                                    }
                                    .font(.system(.caption2, design: .monospaced).weight(.medium))
                                    .buttonStyle(.bordered)
                                    .tint(.cyan)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    isFollowUpFocused = false
                    speech.toggleRecording(
                        api: api,
                        contextualStrings: contextualIdentifiers,
                        publishAudioLevel: false
                    ) { transcript in
                        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty else { return }
                        let current = trimmedFollowUp
                        if current.isEmpty {
                            followUpText = cleaned
                        } else {
                            followUpText = current + " " + cleaned
                        }
                    }
                } label: {
                    Group {
                        if speech.isTranscribing {
                            ProgressView()
                                .tint(accent)
                        } else {
                            Image(systemName: (speech.isRecording || speech.isStarting) ? "stop.circle.fill" : "mic.fill")
                                .font(.system(size: 18, weight: .semibold))
                        }
                    }
                    .frame(width: 36, height: 36)
                    .background(speech.isRecording ? Color.red.opacity(0.88) : accent.opacity(0.20))
                    .foregroundStyle(speech.isRecording ? .white : accent)
                    .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(inputDisabled)
                .contextMenu {
                    DictationAudioInputMenuItems(isDisabled: speech.isRecording || speech.isStarting)
                }
                .accessibilityIdentifier("revue.question.followUpMicButton")

                TextField(
                    isFixMode
                        ? (repoBusyForFix ? "Queue a fix for \(q.targetShortSha)..." : "Describe the fix for \(q.targetShortSha)...")
                        : (threadBusyForAsk ? "Queue a follow-up question..." : "Ask a follow-up question..."),
                    text: $followUpText,
                    axis: .vertical
                )
                .focused($isFollowUpFocused)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(isFollowUpFocused ? accent : Color.secondary.opacity(0.3), lineWidth: 1)
                )
                .disabled(inputDisabled)
                .accessibilityIdentifier("revue.question.followUpField")

                if isFixMode {
                    Button {
                        queueCommentFromQuestion(q)
                    } label: {
                        Image(systemName: "text.badge.plus")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canQueueNote)
                    .accessibilityLabel("Save Passive Fix Note")
                    .accessibilityIdentifier("revue.question.queueFixButton")

                    Button {
                        submitFixFromQuestion(q)
                    } label: {
                        HStack(spacing: 5) {
                            if isSubmitting {
                                ProgressView()
                                    .tint(.white)
                                    .controlSize(.small)
                            } else {
                                Image(systemName: repoBusyForFix ? "clock.arrow.2.circlepath" : "wand.and.stars")
                                    .font(.system(size: 13, weight: .bold))
                            }
                            Text(isSubmitting ? "..." : (repoBusyForFix ? "Queue Fix" : "Fix"))
                                .font(.system(.subheadline, design: .rounded).weight(.bold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .disabled(!canSendFix)
                    .accessibilityIdentifier("revue.question.fixSubmitButton")
                } else if threadBusyForAsk {
                    Button {
                        submitFollowUp(q)
                    } label: {
                        HStack(spacing: 5) {
                            if isSubmitting {
                                ProgressView()
                                    .tint(.white)
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "clock.arrow.2.circlepath")
                                    .font(.system(size: 13, weight: .bold))
                            }
                            Text(isSubmitting ? "..." : "Queue")
                                .font(.system(.subheadline, design: .rounded).weight(.bold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .disabled(!canSendAsk)
                    .accessibilityIdentifier("revue.question.followUpSendButton")
                } else {
                    Button {
                        submitFollowUp(q)
                    } label: {
                        if isSubmitting {
                            ProgressView()
                                .frame(width: 36, height: 36)
                        } else {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(canSendAsk ? Color.indigo : Color.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSendAsk)
                    .accessibilityIdentifier("revue.question.followUpSendButton")
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .padding(.top, 8)
        .background(.bar)
    }

    // MARK: - Actions & Polling

    private func switchComposerToFix() {
        submitError = nil
        queueFeedbackMessage = nil
        pendingFollowUpRecovery = nil
        withAnimation(.easeInOut(duration: 0.16)) {
            composerMode = .fix
        }
        isFollowUpFocused = true
    }

    private func switchComposerToAsk() {
        submitError = nil
        queueFeedbackMessage = nil
        withAnimation(.easeInOut(duration: 0.16)) {
            composerMode = .ask
        }
    }

    private func submitFixInsteadOfAsk() {
        let text = trimmedQuestion
        guard !text.isEmpty, let anchor else { return }
        speech.stopRecording()
        isComposerFocused = false
        isSubmitting = true
        submitError = nil
        let backend = effectiveFixBackend
        let rawHead = getExpectedHeadSha?() ?? ""
        let expectedHead = QuestionThreadTimeline.effectiveExpectedHeadSha(
            currentHeadSha: rawHead,
            linkedJobs: localEditJobs
        )
        Task {
            do {
                let job = try await RevueBackgroundTask.run(name: "RevueStartInlineEditFromAsk") {
                    try await api.startInlineEdit(
                        reviewId: reviewId,
                        expectedHeadSha: expectedHead,
                        backend: backend,
                        anchor: anchor,
                        instruction: text
                    )
                }
                upsertLocalEditJob(job)
                onEditJobStarted?(job)
                dismiss()
            } catch {
                submitError = error.localizedDescription
                isSubmitting = false
            }
        }
    }

    private func submitNewQuestion() {
        let text = trimmedQuestion
        guard !text.isEmpty, let anchor else { return }
        speech.stopRecording()
        isComposerFocused = false
        isSubmitting = true
        submitError = nil
        let backend = selectedBackend
        let reqModelEffort = resolvedAskRequestModelAndEffort()
        Task {
            defer { isSubmitting = false }
            do {
                let started = try await RevueBackgroundTask.run(name: "RevueStartQuestion") {
                    try await api.startQuestion(
                        reviewId: reviewId,
                        backend: backend,
                        model: reqModelEffort.model,
                        effort: reqModelEffort.effort,
                        anchor: anchor,
                        question: text
                    )
                }
                questionText = ""
                composerMode = .ask
                activeQuestion = started
                upsertLocalQuestion(started)
                // Persist immediately (before any next SwiftUI render frame) in case the user
                // switched apps while the POST completed inside RevueBackgroundTask.
                onActiveQuestionChanged?(started.id)
                onQuestionUpdated(started)
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func submitFollowUp(_ q: AgentQuestion) {
        let text = trimmedFollowUp
        guard !text.isEmpty else { return }
        speech.stopRecording()
        isFollowUpFocused = false
        isSubmitting = true
        submitError = nil
        queueFeedbackMessage = nil
        pendingFollowUpRecovery = nil
        let backend = selectedBackend
        let reqModelEffort = resolvedAskRequestModelAndEffort()
        let questionID = q.id
        let previousTurnCount = q.turns.count
        Task {
            defer { isSubmitting = false }
            do {
                let updated = try await RevueBackgroundTask.run(name: "RevueFollowUpQuestion") {
                    try await api.askFollowUp(
                        reviewId: reviewId,
                        questionId: questionID,
                        backend: backend,
                        model: reqModelEffort.model,
                        effort: reqModelEffort.effort,
                        question: text
                    )
                }
                followUpText = ""
                activeQuestion = updated
                upsertLocalQuestion(updated)
                onQuestionUpdated(updated)
                pollGeneration += 1
            } catch {
                // If the user switched apps immediately after tapping Send, revued may have
                // accepted the follow-up while the HTTP response socket was interrupted.
                if let latest = try? await api.getQuestion(reviewId: reviewId, questionId: questionID),
                   latest.turns.count > previousTurnCount,
                   latest.turns.dropFirst(previousTurnCount).contains(where: {
                       $0.question.trimmingCharacters(in: .whitespacesAndNewlines) == text
                   }) {
                    followUpText = ""
                    applyFetchedQuestion(latest)
                    pollGeneration += 1
                } else {
                    pendingFollowUpRecovery = PendingFollowUpRecovery(
                        questionId: questionID,
                        baseTurnCount: previousTurnCount,
                        text: text
                    )
                    submitError = error.localizedDescription
                }
            }
        }
    }

    private func submitFixFromQuestion(_ q: AgentQuestion) {
        let text = trimmedFollowUp
        guard !text.isEmpty else { return }
        speech.stopRecording()
        isFollowUpFocused = false
        isSubmitting = true
        submitError = nil
        queueFeedbackMessage = nil
        let backend = effectiveFixBackend
        let questionID = q.id
        let targetSha = q.targetSha
        let rawHead = getExpectedHeadSha?() ?? ""
        let expectedHead = QuestionThreadTimeline.effectiveExpectedHeadSha(
            currentHeadSha: rawHead,
            linkedJobs: localEditJobs
        )
        Task {
            defer { isSubmitting = false }
            do {
                let startedJob = try await RevueBackgroundTask.run(name: "RevueFixFromQuestion") {
                    try await api.fixFromQuestion(
                        reviewId: reviewId,
                        questionId: questionID,
                        commitSha: targetSha,
                        expectedHeadSha: expectedHead,
                        backend: backend,
                        instruction: text
                    )
                }
                followUpText = ""
                upsertLocalEditJob(startedJob)
                onEditJobStarted?(startedJob)
                if let refreshedJobs = try? await api.listEditJobs(reviewId: reviewId) {
                    localEditJobs = refreshedJobs
                }
                if let refreshedQ = try? await api.getQuestion(reviewId: reviewId, questionId: questionID) {
                    if activeQuestion?.id == refreshedQ.id {
                        activeQuestion = refreshedQ
                    }
                    upsertLocalQuestion(refreshedQ)
                    onQuestionUpdated(refreshedQ)
                }
                pollGeneration += 1
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func beginEditingQueueItem(_ item: QueuedThreadItem) {
        editingQueueItemID = item.id
        editingQueueDraftText = item.text
        let rawBackend = item.backend.isEmpty ? selectedBackend : item.backend
        if item.itemKind == "edit",
           WorkSessionQueueHelper.backendInfo(for: rawBackend, in: backendChoices)?.readOnly == true {
            editingQueueDraftBackend = WorkSessionQueueHelper.defaultWriteBackend(from: backendChoices, fallback: initialBackend)
            editingQueueDraftModel = ""
            editingQueueDraftEffort = ""
        } else {
            editingQueueDraftBackend = rawBackend
            let norm = WorkSessionQueueHelper.normalizedSelection(
                backend: rawBackend,
                model: item.model,
                effort: item.effort,
                in: backendChoices
            )
            editingQueueDraftModel = norm.model
            editingQueueDraftEffort = norm.effort
        }
        submitError = nil
    }

    private func saveEditingQueueItem(_ q: AgentQuestion, item: QueuedThreadItem) {
        let trimmed = editingQueueDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let draftBackend = editingQueueDraftBackend
        var draftReq = WorkSessionQueueHelper.requestModelAndEffort(
            backend: draftBackend,
            model: editingQueueDraftModel,
            effort: editingQueueDraftEffort,
            in: backendChoices
        )
        if draftBackend.lowercased() == "qwen",
           draftReq.effort == nil,
           let active = WorkSessionQueueHelper.effectiveEffort(
               backend: draftBackend,
               model: editingQueueDraftModel,
               effort: editingQueueDraftEffort,
               in: backendChoices
           ) {
            draftReq.effort = active
        }
        busyQueueItemID = item.id
        submitError = nil
        let qID = q.id
        Task {
            defer { busyQueueItemID = nil }
            do {
                switch item {
                case let .turn(turn):
                    let updated = try await api.updateQueuedQuestionTurn(
                        reviewId: reviewId,
                        questionId: qID,
                        turnId: turn.id,
                        question: trimmed,
                        backend: draftBackend,
                        model: draftReq.model,
                        effort: draftReq.effort
                    )
                    if activeQuestion?.id == updated.id {
                        activeQuestion = updated
                    }
                    upsertLocalQuestion(updated)
                    onQuestionUpdated(updated)
                case let .edit(job):
                    let updated = try await api.updateQueuedEdit(
                        reviewId: reviewId,
                        jobId: job.id,
                        instruction: trimmed,
                        backend: draftBackend
                    )
                    upsertLocalEditJob(updated)
                    onEditJobMutated?(updated)
                }
                editingQueueItemID = nil
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func cancelQueuedThreadItem(_ q: AgentQuestion, item: QueuedThreadItem) {
        busyQueueItemID = item.id
        submitError = nil
        let qID = q.id
        Task {
            defer { busyQueueItemID = nil }
            do {
                switch item {
                case let .turn(turn):
                    let updated = try await api.cancelQuestionTurn(
                        reviewId: reviewId,
                        questionId: qID,
                        turnId: turn.id
                    )
                    if activeQuestion?.id == updated.id {
                        activeQuestion = updated
                    }
                    upsertLocalQuestion(updated)
                    onQuestionUpdated(updated)
                case let .edit(job):
                    let cancelled = try await api.cancelEditJob(reviewId: reviewId, jobId: job.id)
                    upsertLocalEditJob(cancelled)
                    onEditJobMutated?(cancelled)
                }
                if editingQueueItemID == item.id {
                    editingQueueItemID = nil
                }
                if let refreshedJobs = try? await api.listEditJobs(reviewId: reviewId) {
                    localEditJobs = refreshedJobs
                }
                if let refreshedQ = try? await api.getQuestion(reviewId: reviewId, questionId: qID) {
                    if activeQuestion?.id == refreshedQ.id {
                        activeQuestion = refreshedQ
                    }
                    upsertLocalQuestion(refreshedQ)
                    onQuestionUpdated(refreshedQ)
                }
                pollGeneration += 1
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func moveQueuedThreadItem(_ q: AgentQuestion, items: [QueuedThreadItem], index: Int, delta: Int) {
        guard let target = AgentQueueHelper.reorderTarget(movingIndex: index, delta: delta, count: items.count) else {
            return
        }
        let moving = items[index]
        let beforeItem: QueuedThreadItem?
        switch target {
        case let .beforeIndex(bi):
            beforeItem = items[bi]
        case .end:
            beforeItem = nil
        }

        busyQueueItemID = moving.id
        submitError = nil
        let qID = q.id
        Task {
            defer { busyQueueItemID = nil }
            do {
                let res = try await api.reorderQuestionQueue(
                    reviewId: reviewId,
                    questionId: qID,
                    itemKind: moving.itemKind,
                    itemId: moving.itemId,
                    beforeKind: beforeItem?.itemKind,
                    beforeId: beforeItem?.itemId
                )
                let previousByID = Dictionary(localEditJobs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                localEditJobs = res.jobs
                if activeQuestion?.id == res.question.id {
                    activeQuestion = res.question
                }
                upsertLocalQuestion(res.question)
                onQuestionUpdated(res.question)
                for updatedJob in res.jobs where previousByID[updatedJob.id] != updatedJob {
                    onEditJobMutated?(updatedJob)
                }
                pollGeneration += 1
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func queueCommentFromQuestion(_ q: AgentQuestion) {
        let text = trimmedFollowUp
        guard !text.isEmpty else { return }
        speech.stopRecording()
        isFollowUpFocused = false
        isSubmitting = true
        submitError = nil
        queueFeedbackMessage = nil
        let targetAnchor = commentAnchor(for: q)
        let shortSha = q.targetShortSha
        Task {
            defer { isSubmitting = false }
            do {
                let created = try await api.createComment(
                    reviewId: reviewId,
                    anchor: targetAnchor,
                    body: text
                )
                followUpText = ""
                onCommentQueued?(created)
                let msg = "Queued fix comment on \(shortSha)"
                queueFeedbackMessage = msg
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_600_000_000)
                    if queueFeedbackMessage == msg {
                        queueFeedbackMessage = nil
                    }
                }
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func commentAnchor(for q: AgentQuestion) -> LineCommentAnchor {
        LineCommentAnchor(
            commitSha: q.targetSha,
            commitShortSha: q.targetShortSha,
            commitSubject: q.targetSubject,
            filePath: q.isCommitLevel ? "" : q.filePath,
            line: q.isCommitLevel ? 0 : q.line,
            oldLine: q.oldLine,
            newLine: q.newLine,
            side: q.isCommitLevel ? LineComment.commitSide : q.side,
            lineText: q.lineText ?? "",
            tokenText: q.tokenText,
            contextLines: [],
            contextualIdentifiers: contextualIdentifiers
        )
    }

    private func cancelLinkedEditJob(_ job: AgentEditJob) {
        guard job.isRunning else { return }
        busyJobActionID = job.id
        submitError = nil
        Task {
            defer { busyJobActionID = nil }
            do {
                let updated = try await api.cancelEditJob(reviewId: reviewId, jobId: job.id)
                upsertLocalEditJob(updated)
                onEditJobMutated?(updated)
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func revertLinkedEditJob(_ job: AgentEditJob) {
        guard job.revertible else { return }
        busyJobActionID = job.id
        submitError = nil
        let questionID = activeQuestion?.id
        Task {
            defer { busyJobActionID = nil }
            do {
                let reverted = try await api.revertEditJob(reviewId: reviewId, jobId: job.id)
                upsertLocalEditJob(reverted)
                onEditJobMutated?(reverted)
                if let refreshedJobs = try? await api.listEditJobs(reviewId: reviewId) {
                    localEditJobs = refreshedJobs
                }
                if let questionID,
                   let refreshedQ = try? await api.getQuestion(reviewId: reviewId, questionId: questionID) {
                    if activeQuestion?.id == refreshedQ.id {
                        activeQuestion = refreshedQ
                    }
                    upsertLocalQuestion(refreshedQ)
                    onQuestionUpdated(refreshedQ)
                }
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func cancelActiveQuestion() {
        guard let q = activeQuestion, q.isRunning else { return }
        isCancelling = true
        submitError = nil
        Task {
            defer { isCancelling = false }
            do {
                let updated = try await api.cancelQuestion(reviewId: reviewId, questionId: q.id)
                activeQuestion = updated
                upsertLocalQuestion(updated)
                onQuestionUpdated(updated)
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func deleteActiveQuestion(_ q: AgentQuestion) {
        Task {
            do {
                try await api.deleteQuestion(reviewId: reviewId, questionId: q.id)
                localExistingQuestions.removeAll(where: { $0.id == q.id })
                onQuestionDeleted?(q.id)
                dismiss()
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func upsertLocalQuestion(_ q: AgentQuestion) {
        if let idx = localExistingQuestions.firstIndex(where: { $0.id == q.id }) {
            localExistingQuestions[idx] = q
        } else {
            localExistingQuestions.insert(q, at: 0)
        }
    }

    private func upsertLocalEditJob(_ job: AgentEditJob) {
        if let idx = localEditJobs.firstIndex(where: { $0.id == job.id }) {
            localEditJobs[idx] = job
        } else {
            localEditJobs.insert(job, at: 0)
        }
    }

    private func reconcilePendingFollowUpRecovery(with latest: AgentQuestion) {
        guard let pending = pendingFollowUpRecovery,
              pending.questionId == latest.id,
              latest.turns.count > pending.baseTurnCount else {
            return
        }
        let matched = latest.turns.dropFirst(pending.baseTurnCount).contains {
            $0.question.trimmingCharacters(in: .whitespacesAndNewlines) == pending.text
        }
        guard matched else { return }
        pendingFollowUpRecovery = nil
        submitError = nil
        if trimmedFollowUp == pending.text {
            followUpText = ""
        }
    }

    private func applyLiveBridgeSnapshot() {
        let bridgedQuestionsByID = Dictionary(
            liveBridge.questions.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )

        if let cur = activeQuestion,
           let incoming = bridgedQuestionsByID[cur.id],
           QuestionSyncMerge.shouldAdopt(current: cur, incoming: incoming) {
            let becameRunning = !cur.isRunning && incoming.isRunning
            activeQuestion = incoming
            upsertLocalQuestion(incoming)
            reconcilePendingFollowUpRecovery(with: incoming)
            if becameRunning {
                pollGeneration += 1
            }
        }

        if !localExistingQuestions.isEmpty {
            var updatedList = localExistingQuestions
            var listChanged = false
            for idx in updatedList.indices {
                let existing = updatedList[idx]
                if let incoming = bridgedQuestionsByID[existing.id],
                   QuestionSyncMerge.shouldAdopt(current: existing, incoming: incoming) {
                    updatedList[idx] = incoming
                    listChanged = true
                }
            }
            if listChanged {
                localExistingQuestions = updatedList
            }
        }

        if !liveBridge.editJobs.isEmpty && liveBridge.editJobs != localEditJobs {
            let liveByID = Dictionary(liveBridge.editJobs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            let dropsLocalJob = localEditJobs.contains(where: { liveByID[$0.id] == nil })
            let regressesLocalJob = localEditJobs.contains { local in
                guard let live = liveByID[local.id] else { return false }
                if !local.isRunning && live.isRunning {
                    return true
                }
                if let localTs = ReviewSessionContinuity.parseISO8601EpochSec(local.updatedAt),
                   let liveTs = ReviewSessionContinuity.parseISO8601EpochSec(live.updatedAt),
                   liveTs < localTs {
                    return true
                }
                return false
            }
            if !dropsLocalJob && !regressesLocalJob {
                let hadRunning = localEditJobs.contains(where: \.isRunning)
                let nowRunning = liveBridge.editJobs.contains(where: \.isRunning)
                localEditJobs = liveBridge.editJobs
                if !hadRunning && nowRunning {
                    pollGeneration += 1
                }
            }
        }
    }

    private func applyFetchedQuestion(_ latest: AgentQuestion) {
        guard activeQuestion?.id == latest.id else { return }
        if latest != activeQuestion {
            activeQuestion = latest
            upsertLocalQuestion(latest)
            onQuestionUpdated(latest)
        }
        reconcilePendingFollowUpRecovery(with: latest)
    }

    @discardableResult
    private func applyFetchedEditJobs(_ latestJobs: [AgentEditJob]) -> Bool {
        let previousByID = Dictionary(localEditJobs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        if latestJobs != localEditJobs {
            localEditJobs = latestJobs
        }
        var anyJobCompleted = false
        for latestJob in latestJobs {
            if let prevJob = previousByID[latestJob.id] {
                if prevJob != latestJob {
                    onEditJobMutated?(latestJob)
                }
                if !latestJob.isRunning && prevJob.isRunning {
                    anyJobCompleted = true
                }
            } else if latestJob.isRunning {
                onEditJobMutated?(latestJob)
            }
        }
        return anyJobCompleted
    }

    private func syncAndPollActiveThread() async {
        let client = api
        let revID = reviewId

        let currentForegroundGen = appLifecycle.foregroundGeneration
        if currentForegroundGen != lastFlushedForegroundGeneration {
            lastFlushedForegroundGeneration = currentForegroundGen
            await RevueAPIClient.flushIdleConnections()
            guard !Task.isCancelled, appLifecycle.isForeground else { return }
        }

        var initialJobsTask: Task<Void, Never>?
        defer { initialJobsTask?.cancel() }

        if let initial = activeQuestion {
            // Perform an immediate question fetch on appear / foreground resume without blocking
            // behind listEditJobs, retrying briefly if Tailscale/iOS sockets are still waking up.
            let qID = initial.id
            let jobsTask = Task { @MainActor in
                guard let latestJobs = try? await client.listEditJobs(reviewId: revID),
                      !Task.isCancelled else {
                    return
                }
                let anyJobCompleted = applyFetchedEditJobs(latestJobs)
                if anyJobCompleted,
                   activeQuestion?.id == qID,
                   let refreshedQ = try? await client.getQuestion(reviewId: revID, questionId: qID),
                   !Task.isCancelled {
                    applyFetchedQuestion(refreshedQ)
                }
            }
            initialJobsTask = jobsTask

            let initialRetryDelaysNs: [UInt64] = [350_000_000, 900_000_000, 1_800_000_000]
            for attempt in 0...initialRetryDelaysNs.count {
                guard !Task.isCancelled, appLifecycle.isForeground else { return }
                do {
                    let latestQ = try await client.getQuestion(reviewId: revID, questionId: qID)
                    guard !Task.isCancelled else { return }
                    applyFetchedQuestion(latestQ)
                    break
                } catch {
                    guard !Task.isCancelled, appLifecycle.isForeground else { return }
                    if attempt < initialRetryDelaysNs.count {
                        try? await Task.sleep(nanoseconds: initialRetryDelaysNs[attempt])
                    }
                }
            }
            guard !Task.isCancelled, appLifecycle.isForeground else { return }

            let shouldEnterPollLoop = (activeQuestion?.isRunning == true) || localEditJobs.contains(where: \.isRunning)
            if !shouldEnterPollLoop {
                await jobsTask.value
                initialJobsTask = nil
            }
        } else if localEditJobs.contains(where: \.isRunning) {
            if let latestJobs = try? await client.listEditJobs(reviewId: revID), !Task.isCancelled {
                _ = applyFetchedEditJobs(latestJobs)
            }
        } else {
            return
        }

        var consecutiveFailures = 0
        while !Task.isCancelled {
            guard appLifecycle.isForeground else { return }
            let curQ = activeQuestion
            let hasInFlightJobs = localEditJobs.contains(where: \.isRunning)
            let qRunning = curQ?.isRunning ?? false
            guard qRunning || hasInFlightJobs else { return }

            let anyActive = (curQ?.isActivelyRunning == true) || localEditJobs.contains(where: \.isActivelyRunning)
            let isFastLocalQwenActive = curQ?.turns.contains(where: { $0.isActivelyRunning && $0.backend.lowercased() == "qwen" }) == true
            let baseNs: UInt64 = isFastLocalQwenActive ? 400_000_000 : (anyActive ? 1_200_000_000 : 2_500_000_000)
            let delayNs = PollBackoffPolicy.delayNanoseconds(
                baseNs: baseNs,
                consecutiveFailures: consecutiveFailures,
                maxNs: 12_000_000_000
            )
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, appLifecycle.isForeground else { return }

            var hadFailureThisTick = false
            if let curQ {
                do {
                    let latest = try await client.getQuestion(reviewId: revID, questionId: curQ.id)
                    guard !Task.isCancelled else { return }
                    applyFetchedQuestion(latest)
                } catch {
                    hadFailureThisTick = true
                }
            }

            if hasInFlightJobs || (activeQuestion?.isRunning == true) {
                initialJobsTask?.cancel()
                initialJobsTask = nil
                do {
                    let latestJobs = try await client.listEditJobs(reviewId: revID)
                    guard !Task.isCancelled else { return }
                    let anyJobCompleted = applyFetchedEditJobs(latestJobs)
                    if anyJobCompleted, let curQ = activeQuestion {
                        // Re-fetch the question after a job finishes so remapped targetSha & commitKey update immediately.
                        if let refreshedQ = try? await client.getQuestion(reviewId: revID, questionId: curQ.id),
                           !Task.isCancelled {
                            applyFetchedQuestion(refreshedQ)
                        }
                    }
                } catch {
                    hadFailureThisTick = true
                }
            }

            consecutiveFailures = hadFailureThisTick ? (consecutiveFailures + 1) : 0

            if let editingID = editingQueueItemID, let curQ = activeQuestion {
                let currentQueuedIDs = Set(QuestionThreadTimeline.queuedItems(question: curQ, allJobs: localEditJobs).map(\.id))
                if !currentQueuedIDs.contains(editingID) {
                    editingQueueItemID = nil
                }
            }
        }
    }

    // MARK: - Formatting Helpers

    private func errorBanner(_ message: String) -> some View {
        Text(message)
            .font(.system(.footnote, design: .monospaced))
            .foregroundStyle(.red)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var queuedAmberColor: Color {
        colorScheme == .dark
            ? Color(red: 1.0, green: 0.72, blue: 0.20)
            : Color(red: 0.76, green: 0.45, blue: 0.0)
    }

    private var indigoAccentColor: Color {
        colorScheme == .dark
            ? Color(red: 0.56, green: 0.60, blue: 1.0)
            : Color.indigo
    }

    private func questionStatusColor(for status: String) -> Color {
        switch status {
        case "running": return indigoAccentColor
        case "queued": return queuedAmberColor
        case "succeeded": return .green
        case "failed": return .red
        case "cancelled": return .secondary
        default: return .secondary
        }
    }

    @ViewBuilder
    private func compactPreviewLabel(_ text: String) -> some View {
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

    private func statusBadge(for status: String) -> some View {
        let color = questionStatusColor(for: status)
        return Text(status.uppercased())
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.2))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func editStatusBadge(for status: String) -> some View {
        let color: Color
        switch status {
        case "running": color = .cyan
        case "queued": color = queuedAmberColor
        case "succeeded": color = .green
        case "failed": color = .red
        case "cancelled": color = .secondary
        case "reverted": color = .purple
        default: color = .secondary
        }
        return Text(status.uppercased())
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.2))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func prefixSymbol(for kind: String) -> String {
        switch kind {
        case "add": return "+ "
        case "del": return "- "
        default: return "  "
        }
    }

    private func snippetBackground(for line: ContextSnippetLine) -> Color {
        if line.isTarget {
            return Color.indigo.opacity(0.16)
        }
        switch line.kind {
        case "add": return Color.green.opacity(0.10)
        case "del": return Color.red.opacity(0.10)
        default: return Color.clear
        }
    }
}

/// Lightweight native SwiftUI Markdown renderer that separates fenced code blocks
/// into monospaced scrollable blocks while preserving inline formatting in prose.
struct MarkdownAnswerView: View {
    let markdown: String

    private enum Segment: Identifiable {
        case prose(id: Int, text: String)
        case code(id: Int, language: String, body: String)

        var id: Int {
            switch self {
            case let .prose(id, _): return id
            case let .code(id, _, _): return id
            }
        }
    }

    private var segments: [Segment] {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var out: [Segment] = []
        var buf: [String] = []
        var inCode = false
        var codeLang = ""
        var nextID = 0

        func flushProse() {
            let text = buf.joined(separator: "\n").trimmingCharacters(in: .newlines)
            buf.removeAll(keepingCapacity: true)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.prose(id: nextID, text: text))
                nextID += 1
            }
        }

        func flushCode() {
            let body = buf.joined(separator: "\n")
            buf.removeAll(keepingCapacity: true)
            out.append(.code(id: nextID, language: codeLang, body: body))
            nextID += 1
            codeLang = ""
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    flushCode()
                    inCode = false
                } else {
                    flushProse()
                    inCode = true
                    codeLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                }
            } else {
                buf.append(line)
            }
        }
        if inCode {
            flushCode()
        } else {
            flushProse()
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(segments) { seg in
                switch seg {
                case let .prose(_, text):
                    proseText(text)
                case let .code(_, language, body):
                    VStack(alignment: .leading, spacing: 4) {
                        if !language.isEmpty {
                            Text(language)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        ScrollView(.horizontal, showsIndicators: true) {
                            Text(body)
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .tertiarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    @ViewBuilder
    private func proseText(_ text: String) -> some View {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Spacer().frame(height: 2)
                } else if trimmed.hasPrefix("### ") {
                    inlineMarkdownText(String(trimmed.dropFirst(4)))
                        .font(.subheadline.weight(.bold))
                } else if trimmed.hasPrefix("## ") {
                    inlineMarkdownText(String(trimmed.dropFirst(3)))
                        .font(.headline)
                } else if trimmed.hasPrefix("# ") {
                    inlineMarkdownText(String(trimmed.dropFirst(2)))
                        .font(.headline.weight(.bold))
                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                        inlineMarkdownText(String(trimmed.dropFirst(2)))
                            .font(.subheadline)
                    }
                    .padding(.leading, 4)
                } else {
                    inlineMarkdownText(rawLine)
                        .font(.subheadline)
                }
            }
        }
    }

    @ViewBuilder
    private func inlineMarkdownText(_ text: String) -> some View {
        if let attr = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            Text(attr)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(text)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
