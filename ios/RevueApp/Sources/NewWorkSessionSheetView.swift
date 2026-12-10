import RevueCore
import SwiftUI
import UIKit

/// T3-Code-style composer sheet for creating or queueing a brand-new feature session
/// on any local repository — automatically spinning up an isolated git worktree + branch.
@MainActor
struct NewWorkSessionSheetView: View {
    private static let lastRepoPathKey = "revue.workQueue.lastRepoPath"

    let api: RevueAPIClient
    let initialRepos: [RepoInfo]
    let availableBackends: [AgentBackendInfo]
    let initialBackend: String
    let queuePaused: Bool
    let activeCount: Int
    let queuedCount: Int
    let onCreated: @MainActor (WorkSession) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var speech = SpeechDictationController()

    @State private var repos: [RepoInfo]
    @State private var selectedRepo: RepoInfo?
    @State private var showRepoPicker = false
    @State private var repoSearchText = ""
    @State private var isLoadingRepos = false

    @State private var workspaceMode: String = "worktree"
    @State private var availableRefs: [String] = []
    @State private var selectedBaseRef: String = ""
    @State private var isLoadingRefs = false
    @State private var branchName: String = ""

    @State private var titleText: String = ""
    @State private var promptText: String = ""
    @State private var selectedBackend: String = "agy"

    @State private var submittingMode: String?
    @State private var submitError: String?
    @FocusState private var isPromptFocused: Bool

    private static let quickChips = [
        "Implement feature: ",
        "Add unit tests for ",
        "Investigate & fix ",
        "Refactor ",
        "Prototype & benchmark: ",
    ]

    init(
        api: RevueAPIClient,
        initialRepos: [RepoInfo],
        availableBackends: [AgentBackendInfo],
        initialBackend: String,
        queuePaused: Bool,
        activeCount: Int,
        queuedCount: Int,
        onCreated: @escaping @MainActor (WorkSession) -> Void
    ) {
        self.api = api
        self.initialRepos = initialRepos
        self.availableBackends = availableBackends
        self.initialBackend = initialBackend
        self.queuePaused = queuePaused
        self.activeCount = activeCount
        self.queuedCount = queuedCount
        self.onCreated = onCreated
        _repos = State(initialValue: initialRepos)

        let lastPath = UserDefaults.standard.string(forKey: Self.lastRepoPathKey)
        let preferredRepo = initialRepos.first(where: { $0.path == lastPath }) ?? initialRepos.first
        _selectedRepo = State(initialValue: preferredRepo)
        _selectedBaseRef = State(initialValue: preferredRepo?.defaultBaseRef ?? "")
        _selectedBackend = State(initialValue: initialBackend.isEmpty ? "agy" : initialBackend)
    }

    private var trimmedPrompt: String {
        promptText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedTitle: String {
        titleText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedBranch: String {
        branchName.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private var isSubmitting: Bool {
        submittingMode != nil
    }

    private var canSubmit: Bool {
        selectedRepo != nil && !trimmedPrompt.isEmpty && !isSubmitting
    }

    private var autoBranchPlaceholder: String {
        let seed = trimmedTitle.isEmpty ? trimmedPrompt : trimmedTitle
        return "auto: \(WorkSessionQueueHelper.autoBranchPreview(from: seed))"
    }

    private var queueBehaviorHint: String {
        if queuePaused {
            return "Queue is paused — Add to Queue will stage as #\(queuedCount + 1) until resumed; Start Now launches immediately."
        }
        if activeCount > 0 {
            if workspaceMode == "local" {
                return "\(activeCount) active session\(activeCount == 1 ? "" : "s") — Add to Queue schedules as #\(queuedCount + 1) in FIFO order; Start Now runs in the local checkout (or queues if that repo is busy)."
            }
            return "\(activeCount) active session\(activeCount == 1 ? "" : "s") — Add to Queue schedules as #\(queuedCount + 1) in FIFO order; Start Now runs in parallel in its own worktree."
        }
        return "Add to Queue starts automatically when the queue is clear, or tap Start Now to launch immediately."
    }

    private var filteredPickerRepos: [RepoInfo] {
        let q = repoSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return repos }
        return repos.filter {
            $0.displayName.lowercased().contains(q)
                || $0.name.lowercased().contains(q)
                || $0.currentBranch.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    repoSelectorCard
                    workspaceSection
                    dictationSection
                    promptEditorSection
                    quickChipStrip
                    titleFieldSection
                    backendSelectorCard
                    queueHintBanner

                    if let submitError {
                        Text(submitError)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.red)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .padding(16)
            }
            .background(Color(red: 0.06, green: 0.07, blue: 0.085).ignoresSafeArea())
            .safeAreaInset(edge: .bottom) {
                bottomActionBar
            }
            .navigationTitle("New Feature / Queue Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        speech.stopRecording()
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showRepoPicker) {
                repoPickerSheet
            }
            .task {
                if repos.isEmpty {
                    await loadRepos()
                }
                if let repo = selectedRepo {
                    await loadRefs(for: repo)
                }
            }
            .onDisappear {
                speech.stopRecording()
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Sections

    private var repoSelectorCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("REPOSITORY")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)

            Button {
                showRepoPicker = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.cyan)
                        .frame(width: 30, height: 30)
                        .background(Color.cyan.opacity(0.16))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        if let repo = selectedRepo {
                            HStack(spacing: 6) {
                                Text(repo.displayName)
                                    .font(.system(.subheadline, design: .monospaced).weight(.bold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if repo.registered {
                                    Text("ACTIVE")
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.cyan.opacity(0.2))
                                        .foregroundStyle(.cyan)
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                }
                            }
                            Text("HEAD: \(repo.currentBranch) (\(repo.shortHead))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        } else if isLoadingRepos {
                            Text("Discovering repositories...")
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Select a repository...")
                                .font(.system(.subheadline, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(red: 0.115, green: 0.125, blue: 0.15))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("revue.newSession.repoPickerButton")
        }
    }

    private var workspaceSection: some View {
        let isWorktree = (workspaceMode == "worktree")
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("WORKSPACE & BRANCH")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 3) {
                    Button {
                        workspaceMode = "worktree"
                    } label: {
                        Label("New Worktree", systemImage: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(isWorktree ? Color.cyan.opacity(0.24) : Color.clear)
                            .foregroundStyle(isWorktree ? Color.cyan : Color.secondary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        workspaceMode = "local"
                    } label: {
                        Label("Local", systemImage: "terminal")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(!isWorktree ? Color.indigo.opacity(0.26) : Color.clear)
                            .foregroundStyle(!isWorktree ? Color.indigo : Color.secondary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(3)
                .background(Color(red: 0.115, green: 0.125, blue: 0.15))
                .clipShape(Capsule())
            }

            if isWorktree {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Label("Base", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .foregroundStyle(.secondary)

                        Spacer()

                        if isLoadingRefs {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Menu {
                                ForEach(availableRefs, id: \.self) { ref in
                                    Button {
                                        selectedBaseRef = ref
                                    } label: {
                                        if ref == selectedBaseRef {
                                            Label(ref, systemImage: "checkmark")
                                        } else {
                                            Text(ref)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(selectedBaseRef.isEmpty ? (selectedRepo?.defaultBaseRef ?? "main") : selectedBaseRef)
                                        .font(.system(.caption, design: .monospaced).weight(.bold))
                                        .foregroundStyle(.cyan)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.cyan.opacity(0.8))
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color.cyan.opacity(0.14))
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                        }
                    }

                    Divider().opacity(0.35)

                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField(autoBranchPlaceholder, text: $branchName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.caption, design: .monospaced))
                            .accessibilityIdentifier("revue.newSession.branchField")
                        if !branchName.isEmpty {
                            Button {
                                branchName = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Text("Creates an isolated git worktree + branch so your main checkout stays untouched, and registers it automatically in Reviews.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(Color(red: 0.115, green: 0.125, blue: 0.15))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.white.opacity(0.10), lineWidth: 1)
                )
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.indigo)
                    Text("Runs directly in \(selectedRepo?.displayName ?? "repo") on its checked-out branch (\(selectedRepo?.currentBranch ?? "HEAD")).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.indigo.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private var dictationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isPromptFocused = false
                let hints = selectedRepo.map { [$0.name, $0.currentBranch] } ?? []
                speech.toggleRecording(api: api, contextualStrings: hints) { transcript in
                    let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleaned.isEmpty else { return }
                    let current = trimmedPrompt
                    if current.isEmpty {
                        promptText = cleaned
                    } else {
                        promptText = current + " " + cleaned
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    if speech.isTranscribing {
                        ProgressView()
                            .tint(.cyan)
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
                                    : (speech.isStarting ? "Starting Microphone..." : "Dictate Feature / Task (Whisper)"))
                        )
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                        if speech.isRecording {
                            Text("Describe the feature or task; tap again to transcribe")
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
                        : (speech.isTranscribing ? Color.cyan.opacity(0.14) : Color.cyan.opacity(0.20))
                )
                .foregroundStyle(speech.isRecording ? Color.white : Color.cyan)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(speech.isRecording ? Color.red : Color.cyan.opacity(0.45), lineWidth: 1.5)
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("revue.newSession.dictateButton")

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

    private var promptEditorSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("PROMPT / SPECIFICATION")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                if !promptText.isEmpty {
                    Button("Clear") {
                        speech.stopRecording()
                        promptText = ""
                    }
                    .font(.caption)
                }
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $promptText)
                    .focused($isPromptFocused)
                    .font(.system(.body))
                    .frame(minHeight: 126, maxHeight: 210)
                    .padding(8)
                    .scrollContentBackground(.hidden)
                    .background(Color(red: 0.115, green: 0.125, blue: 0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(isPromptFocused ? Color.cyan : Color.white.opacity(0.12), lineWidth: 1)
                    )
                    .accessibilityIdentifier("revue.newSession.promptEditor")

                if promptText.isEmpty {
                    Text("Describe the new feature, bug fix, or experiment to build on a fresh branch...")
                        .font(.system(.body))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 16)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var quickChipStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Self.quickChips, id: \.self) { chip in
                    Button(chip.trimmingCharacters(in: .whitespaces)) {
                        speech.stopRecording()
                        if trimmedPrompt.isEmpty {
                            promptText = chip
                        } else {
                            let sep = promptText.hasSuffix(" ") ? "" : " "
                            promptText += sep + chip
                        }
                        isPromptFocused = true
                    }
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var titleFieldSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("TITLE (OPTIONAL)")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            TextField("Auto-generated from your prompt", text: $titleText)
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(red: 0.115, green: 0.125, blue: 0.15))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.white.opacity(0.10), lineWidth: 1)
                )
                .accessibilityIdentifier("revue.newSession.titleField")
        }
    }

    private var backendSelectorCard: some View {
        HStack {
            Label("Agent CLI", systemImage: "sparkles")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Picker("Agent", selection: $selectedBackend) {
                ForEach(backendChoices) { backend in
                    let label = backend.available ? backend.name : "\(backend.name) (missing)"
                    Text(label).tag(backend.id)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("revue.newSession.backendPicker")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(red: 0.115, green: 0.125, blue: 0.15))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    private var queueHintBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: queuePaused ? "pause.circle.fill" : "clock.arrow.2.circlepath")
                .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.20))
                .padding(.top, 1)
            Text(queueBehaviorHint)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(red: 1.0, green: 0.72, blue: 0.20).opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var bottomActionBar: some View {
        let queueTint = Color(red: 1.0, green: 0.72, blue: 0.20)
        let queueBtnLabel: String = (submittingMode == "queue") ? "Queueing..." : "Add to Queue"
        let startBtnLabel: String = (submittingMode == "now") ? "Starting..." : "Start Now"

        return HStack(spacing: 10) {
            Button {
                submit(startMode: "queue")
            } label: {
                HStack(spacing: 6) {
                    if submittingMode == "queue" {
                        ProgressView()
                            .tint(queueTint)
                    } else {
                        Image(systemName: "clock.arrow.2.circlepath")
                    }
                    Text(queueBtnLabel)
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
            }
            .buttonStyle(.bordered)
            .tint(queueTint)
            .disabled(!canSubmit)
            .accessibilityIdentifier("revue.newSession.addToQueueButton")

            Button {
                submit(startMode: "now")
            } label: {
                HStack(spacing: 6) {
                    if submittingMode == "now" {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "play.fill")
                    }
                    Text(startBtnLabel)
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .disabled(!canSubmit)
            .accessibilityIdentifier("revue.newSession.startNowButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - Searchable Repo Picker Sheet

    private var repoPickerSheet: some View {
        NavigationStack {
            List {
                if filteredPickerRepos.isEmpty {
                    Text(isLoadingRepos ? "Loading repositories..." : "No matching repositories found.")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredPickerRepos) { repo in
                        Button {
                            selectedRepo = repo
                            UserDefaults.standard.set(repo.path, forKey: Self.lastRepoPathKey)
                            selectedBaseRef = repo.defaultBaseRef
                            showRepoPicker = false
                            Task { await loadRefs(for: repo) }
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(repo.displayName)
                                            .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                            .foregroundStyle(.primary)
                                        if repo.registered {
                                            Text("INBOX")
                                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(Color.cyan.opacity(0.22))
                                                .foregroundStyle(.cyan)
                                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                        }
                                    }
                                    Text("branch: \(repo.currentBranch) · base: \(repo.defaultBaseRef)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selectedRepo?.path == repo.path {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.cyan)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .searchable(text: $repoSearchText, prompt: "Filter repositories")
            .navigationTitle("Choose Repository")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showRepoPicker = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await loadRepos() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Networking

    private func loadRepos() async {
        isLoadingRepos = true
        defer { isLoadingRepos = false }
        do {
            let fetched = try await api.listRepos()
            repos = fetched
            if selectedRepo == nil {
                let lastPath = UserDefaults.standard.string(forKey: Self.lastRepoPathKey)
                let match = fetched.first(where: { $0.path == lastPath }) ?? fetched.first
                selectedRepo = match
                if let match {
                    selectedBaseRef = match.defaultBaseRef
                    await loadRefs(for: match)
                }
            }
        } catch {
            submitError = error.localizedDescription
        }
    }

    private func loadRefs(for repo: RepoInfo) async {
        let requestedPath = repo.path
        isLoadingRefs = true
        defer {
            if selectedRepo?.path == requestedPath {
                isLoadingRefs = false
            }
        }
        do {
            let res = try await api.listRepoRefs(repoPath: requestedPath)
            guard selectedRepo?.path == requestedPath else { return }
            availableRefs = res.refs
            if selectedBaseRef.isEmpty || !res.refs.contains(selectedBaseRef) {
                selectedBaseRef = res.defaultBaseRef
            }
        } catch {
            guard selectedRepo?.path == requestedPath else { return }
            availableRefs = [repo.defaultBaseRef]
            if selectedBaseRef.isEmpty {
                selectedBaseRef = repo.defaultBaseRef
            }
        }
    }

    private func submit(startMode: String) {
        guard let repo = selectedRepo, !trimmedPrompt.isEmpty else { return }
        speech.stopRecording()
        isPromptFocused = false
        submittingMode = startMode
        submitError = nil

        let repoPath = repo.path
        let titleArg = trimmedTitle.isEmpty ? nil : trimmedTitle
        let promptArg = trimmedPrompt
        let baseArg = selectedBaseRef.isEmpty ? nil : selectedBaseRef
        let branchArg = (workspaceMode == "worktree" && !trimmedBranch.isEmpty) ? trimmedBranch : nil
        let modeArg = workspaceMode
        let backendArg = selectedBackend

        UserDefaults.standard.set(repoPath, forKey: Self.lastRepoPathKey)

        Task {
            do {
                let created = try await RevueBackgroundTask.run(name: "RevueCreateWorkSession") {
                    try await api.createWorkSession(
                        repoPath: repoPath,
                        title: titleArg,
                        prompt: promptArg,
                        baseRef: baseArg,
                        branch: branchArg,
                        workspaceMode: modeArg,
                        backend: backendArg,
                        startMode: startMode
                    )
                }
                onCreated(created)
                dismiss()
            } catch {
                submitError = error.localizedDescription
                submittingMode = nil
            }
        }
    }
}
