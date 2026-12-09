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
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var speech = SpeechDictationController()

    @State private var activeQuestion: AgentQuestion?
    @State private var localExistingQuestions: [AgentQuestion]
    @State private var localEditJobs: [AgentEditJob]
    @State private var composerMode: ChatComposerMode = .ask
    @State private var questionText: String = ""
    @State private var followUpText: String = ""
    @State private var selectedBackend: String = "agy"
    @State private var isSubmitting = false
    @State private var isCancelling = false
    @State private var busyJobActionID: String?
    @State private var submitError: String?
    @State private var queueFeedbackMessage: String?
    @State private var copiedTurnID: String?
    @State private var foregroundTick: Int = 0
    @State private var pollGeneration: Int = 0
    @FocusState private var isComposerFocused: Bool
    @FocusState private var isFollowUpFocused: Bool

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
        _activeQuestion = State(initialValue: initialQuestion)
        _localExistingQuestions = State(initialValue: existingQuestions)
        _localEditJobs = State(initialValue: initialEditJobs)
        let preferred = initialQuestion?.backend ?? initialBackend
        _selectedBackend = State(initialValue: preferred.isEmpty ? "agy" : preferred)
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
        if let local = localEditJobs.first(where: \.isRunning) {
            return local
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
        if let match = backendChoices.first(where: { $0.id == selectedBackend }) {
            return match.id
        }
        return selectedBackend.isEmpty ? "agy" : selectedBackend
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
            }
            .onChange(of: activeQuestion?.id) { _, newID in
                onActiveQuestionChanged?(newID)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    foregroundTick += 1
                }
            }
            .onDisappear {
                speech.stopRecording()
                onDismissed?()
            }
            .task(id: "\(activeQuestion?.id ?? ""):\(foregroundTick):\(pollGeneration)") {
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
                    Text("Edit running (\(runningEdit.backend) on \(runningEdit.targetShortSha)) — Fix Instead will unlock when it finishes; Ask Only is available now.")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.orange)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.12))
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

            if let status = speech.statusMessage, !status.isEmpty {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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
        HStack {
            Label("Agent", systemImage: "questionmark.bubble")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Picker("Agent", selection: $selectedBackend) {
                ForEach(backendChoices) { backend in
                    let label = backend.available ? backend.name : "\(backend.name) (missing)"
                    Text(label).tag(backend.id)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("revue.question.backendPicker")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var existingQuestionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Previous Q&As (\(localExistingQuestions.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(localExistingQuestions) { item in
                Button {
                    speech.stopRecording()
                    activeQuestion = item
                    composerMode = .ask
                    selectedBackend = item.backend.isEmpty ? selectedBackend : item.backend
                    submitError = nil
                    queueFeedbackMessage = nil
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            statusBadge(for: item.status)
                            Text(item.displayLocation)
                                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                .foregroundStyle(.indigo)
                                .lineLimit(1)
                            Spacer()
                            if !item.editJobIds.isEmpty {
                                Text("\(item.editJobIds.count) fix\(item.editJobIds.count == 1 ? "" : "es")")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.cyan.opacity(0.2))
                                    .foregroundStyle(.cyan)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                            if item.turns.count > 1 {
                                Text("\(item.turns.count) turns")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Text(item.latestQuestionText)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if let ans = item.latestAnswerText, !ans.isEmpty {
                            Text(ans)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var composeActionBar: some View {
        HStack(spacing: 10) {
            if canFixInitialAnchor {
                Button {
                    submitFixInsteadOfAsk()
                } label: {
                    Label("Fix Instead", systemImage: "wand.and.stars")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .frame(minWidth: 112)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(.cyan)
                .disabled(trimmedQuestion.isEmpty || isSubmitting || anchor == nil || activeRunningEditJob != nil)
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
        let timeline = QuestionThreadTimeline.build(question: q, allJobs: localEditJobs)
        let lastTurnID = q.turns.last?.id ?? q.id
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
                                isLast: turn.id == lastTurnID,
                                canFix: allowFix && !q.isRunning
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
            followUpBar(q)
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
                    Text(turn.backend)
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

    private func followUpBar(_ q: AgentQuestion) -> some View {
        let isFixMode = composerMode == .fix
        let allowFix = canFixQuestion(q)
        let runningEdit = activeRunningEditJob
        let accent: Color = isFixMode ? .cyan : .indigo
        let inputDisabled = q.isRunning || isSubmitting
        let canSendAsk = !trimmedFollowUp.isEmpty && !q.isRunning && !isSubmitting
        let canSendFix = !trimmedFollowUp.isEmpty && !q.isRunning && !isSubmitting && allowFix && runningEdit == nil
        let canQueueFix = !trimmedFollowUp.isEmpty && !isSubmitting && allowFix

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

                Spacer()

                Menu {
                    ForEach(backendChoices) { backend in
                        Button {
                            selectedBackend = backend.id
                        } label: {
                            let label = backend.available ? backend.name : "\(backend.name) (missing)"
                            if backend.id == selectedBackend {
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
            }
            .padding(.horizontal, 16)

            if isFixMode {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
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

                    if let runningEdit {
                        Text("Edit running (\(runningEdit.backend) on \(runningEdit.targetShortSha)) — wait, cancel it, or Queue.")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 16)
                    }

                    if trimmedFollowUp.isEmpty && !q.isRunning {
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
                    speech.toggleRecording(api: api, contextualStrings: contextualIdentifiers) { transcript in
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
                .accessibilityIdentifier("revue.question.followUpMicButton")

                TextField(
                    isFixMode ? "Describe the fix for \(q.targetShortSha)..." : "Ask a follow-up question...",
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
                    .disabled(!canQueueFix)
                    .accessibilityLabel("Queue Fix Comment")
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
                                Image(systemName: "wand.and.stars")
                                    .font(.system(size: 13, weight: .bold))
                            }
                            Text(isSubmitting ? "..." : "Fix")
                                .font(.system(.subheadline, design: .rounded).weight(.bold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .disabled(!canSendFix)
                    .accessibilityIdentifier("revue.question.fixSubmitButton")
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
        let backend = selectedBackend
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
        Task {
            defer { isSubmitting = false }
            do {
                let started = try await RevueBackgroundTask.run(name: "RevueStartQuestion") {
                    try await api.startQuestion(
                        reviewId: reviewId,
                        backend: backend,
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
        guard !text.isEmpty, !q.isRunning else { return }
        speech.stopRecording()
        isFollowUpFocused = false
        isSubmitting = true
        submitError = nil
        queueFeedbackMessage = nil
        let backend = selectedBackend
        let questionID = q.id
        Task {
            defer { isSubmitting = false }
            do {
                let updated = try await RevueBackgroundTask.run(name: "RevueFollowUpQuestion") {
                    try await api.askFollowUp(
                        reviewId: reviewId,
                        questionId: questionID,
                        backend: backend,
                        question: text
                    )
                }
                followUpText = ""
                activeQuestion = updated
                upsertLocalQuestion(updated)
                onQuestionUpdated(updated)
                pollGeneration += 1
            } catch {
                submitError = error.localizedDescription
            }
        }
    }

    private func submitFixFromQuestion(_ q: AgentQuestion) {
        let text = trimmedFollowUp
        guard !text.isEmpty, !q.isRunning else { return }
        speech.stopRecording()
        isFollowUpFocused = false
        isSubmitting = true
        submitError = nil
        queueFeedbackMessage = nil
        let backend = selectedBackend
        let questionID = q.id
        let targetSha = q.targetSha
        let rawHead = getExpectedHeadSha?() ?? ""
        let expectedHead = QuestionThreadTimeline.effectiveExpectedHeadSha(
            currentHeadSha: rawHead,
            linkedJobs: linkedJobs(for: q)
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

    private func syncAndPollActiveThread() async {
        let client = api
        let revID = reviewId

        if let initial = activeQuestion {
            // Always perform an immediate fetch on appear / foreground resume so answers and
            // linked fixes completed while Revue was backgrounded appear instantly.
            let qID = initial.id
            async let fetchedQ = try? client.getQuestion(reviewId: revID, questionId: qID)
            async let fetchedJobs = try? client.listEditJobs(reviewId: revID)
            let (latestQ, latestJobs) = await (fetchedQ, fetchedJobs)
            guard !Task.isCancelled else { return }

            if let latestJobs {
                localEditJobs = latestJobs
            }
            if let latestQ, activeQuestion?.id == latestQ.id && latestQ != activeQuestion {
                activeQuestion = latestQ
                upsertLocalQuestion(latestQ)
                onQuestionUpdated(latestQ)
            }
        } else if localEditJobs.contains(where: \.isRunning) {
            if let latestJobs = try? await client.listEditJobs(reviewId: revID), !Task.isCancelled {
                localEditJobs = latestJobs
            }
        } else {
            return
        }

        while !Task.isCancelled {
            let curQ = activeQuestion
            let runningJobs = localEditJobs.filter(\.isRunning)
            let qRunning = curQ?.isRunning ?? false
            guard qRunning || !runningJobs.isEmpty else { return }

            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }

            if let curQ, curQ.isRunning {
                do {
                    let latest = try await client.getQuestion(reviewId: revID, questionId: curQ.id)
                    guard !Task.isCancelled else { return }
                    if activeQuestion?.id == latest.id && latest != activeQuestion {
                        activeQuestion = latest
                        upsertLocalQuestion(latest)
                        onQuestionUpdated(latest)
                    }
                } catch {
                    // Tolerate transient tailnet hiccups while polling.
                }
            }

            var anyJobCompleted = false
            for running in runningJobs {
                do {
                    let latestJob = try await client.getEditJob(reviewId: revID, jobId: running.id)
                    guard !Task.isCancelled else { return }
                    let prevJob = localEditJobs.first(where: { $0.id == latestJob.id })
                    if prevJob != latestJob {
                        upsertLocalEditJob(latestJob)
                        onEditJobMutated?(latestJob)
                    }
                    if !latestJob.isRunning {
                        anyJobCompleted = true
                    }
                } catch {
                    // Tolerate transient tailnet hiccups while polling.
                }
            }

            if anyJobCompleted {
                // Re-fetch the question and full job list so remapped targetSha and revertible flags stay exact.
                if let refreshedJobs = try? await client.listEditJobs(reviewId: revID), !Task.isCancelled {
                    localEditJobs = refreshedJobs
                }
                if let curQ,
                   let refreshedQ = try? await client.getQuestion(reviewId: revID, questionId: curQ.id),
                   !Task.isCancelled {
                    if activeQuestion?.id == refreshedQ.id && refreshedQ != activeQuestion {
                        activeQuestion = refreshedQ
                        upsertLocalQuestion(refreshedQ)
                        onQuestionUpdated(refreshedQ)
                    }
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

    private func statusBadge(for status: String) -> some View {
        let color: Color
        switch status {
        case "running", "queued": color = .indigo
        case "succeeded": color = .green
        case "failed": color = .red
        case "cancelled": color = .orange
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

    private func editStatusBadge(for status: String) -> some View {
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
private struct MarkdownAnswerView: View {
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
