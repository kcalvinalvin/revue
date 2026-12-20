import RevueCore
import SwiftUI
import UIKit

/// T3-Code-style right-pane "New thread" composer workspace:
/// clean top bar with sidebar toggle & branch/repo capsule, centered
/// "What should we build in <repo>?" hero, workspace/branch selector row,
/// and rounded bottom composer card with backend picker, Queue/Now selector,
/// voice dictation, and blue circular send button.
@MainActor
struct T3NewThreadPane: View {
    let api: RevueAPIClient
    let serverURL: String
    let repos: [RepoInfo]
    let isLoadingRepos: Bool
    let availableBackends: [AgentBackendInfo]
    let queuePaused: Bool
    let activeCount: Int
    let queuedCount: Int
    let isSidebarVisible: Bool
    var isCompanionMode: Bool = false
    var isVisibleInTab: Bool = true
    var queueBadgeCount: Int = 0
    var returnCodeTab: RevueWorkspaceTab = .reviews
    var canLandscapeSplit: Bool = false
    var isLandscapeSplit: Bool = false
    var isCompactFlipToggle: Bool = false

    @Binding var selectedRepo: RepoInfo?
    @Binding var workspaceMode: String
    @Binding var availableRefs: [String]
    @Binding var selectedBaseRef: String
    @Binding var isLoadingRefs: Bool
    @Binding var branchName: String
    @Binding var titleText: String
    @Binding var promptText: String
    @Binding var selectedBackend: String
    @Binding var selectedModel: String
    @Binding var selectedEffort: String
    @Binding var startMode: String

    let isSubmitting: Bool
    let submitError: String?
    let onToggleSidebar: @MainActor () -> Void
    var onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)? = nil
    var onFlipToCode: (@MainActor () -> Void)? = nil
    var onFlipToThreads: (@MainActor () -> Void)? = nil
    var onToggleLandscapeSplit: (@MainActor () -> Void)? = nil
    var onModelSelectionChanged: (@MainActor (String, String, String) -> Void)? = nil
    let onOpenRepoPicker: @MainActor () -> Void
    let onOpenBranchOptions: @MainActor () -> Void
    let onRefreshRepos: @MainActor () -> Void
    let onSubmit: @MainActor () -> Void

    @StateObject private var speech = SpeechDictationController()
    @FocusState private var isPromptFocused: Bool

    private static let quickTemplates = [
        "Implement feature: ",
        "Add unit tests for ",
        "Investigate & fix ",
        "Refactor ",
        "Prototype & benchmark: ",
    ]

    private var trimmedPrompt: String {
        promptText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedBranch: String {
        branchName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedTitle: String {
        titleText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        selectedRepo != nil && !trimmedPrompt.isEmpty && !isSubmitting
    }

    private var hostLabel: String {
        WorkSessionQueueHelper.hostLabel(from: serverURL)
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

    private var workspaceControlLabel: String {
        workspaceMode == "local" ? "Current checkout" : "New worktree"
    }

    private var branchControlLabel: String {
        if workspaceMode == "local" {
            return selectedRepo?.currentBranch ?? "HEAD"
        }
        if !trimmedBranch.isEmpty {
            return trimmedBranch
        }
        if !selectedBaseRef.isEmpty {
            return selectedBaseRef
        }
        if let def = selectedRepo?.defaultBaseRef, !def.isEmpty {
            return def
        }
        return "Choose branch"
    }

    private var startModeShortLabel: String {
        startMode == "now" ? "Now" : "Queue"
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isCompanionMode {
                topHeaderBar
            }
            if isCompanionMode {
                companionHeroArea
            } else {
                centerHeroArea
            }
            bottomComposerSection
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
        .onDisappear {
            speech.stopRecording()
        }
        .onChange(of: isVisibleInTab) { _, visible in
            if !visible {
                speech.stopRecording()
                isPromptFocused = false
            }
        }
    }

    // MARK: - Top Header Bar

    private var topHeaderBar: some View {
        HStack(spacing: 8) {
            T3SidebarToggleButton(
                isSidebarVisible: isSidebarVisible,
                showActiveHighlight: true,
                activeTab: .threads,
                queueBadgeCount: queueBadgeCount,
                accessibilityLabel: isSidebarVisible ? "Hide Threads Sidebar" : "Show Threads Sidebar",
                onToggleSidebar: onToggleSidebar,
                onSelectWorkspaceTab: onSelectWorkspaceTab
            )
            .accessibilityIdentifier("revue.workQueue.sidebarToggle")

            if let onFlipToCode, let onFlipToThreads {
                T3WorkspaceFlipToggle(
                    activeTab: .threads,
                    codeTab: returnCodeTab,
                    isLandscapeSplit: isLandscapeSplit,
                    canLandscapeSplit: canLandscapeSplit,
                    compact: isCompactFlipToggle,
                    threadsBadgeCount: queueBadgeCount,
                    hasLinkedThread: false,
                    hasUnsentThreadDraft: false,
                    onSelectCode: onFlipToCode,
                    onSelectThreads: onFlipToThreads,
                    onToggleLandscapeSplit: onToggleLandscapeSplit
                )
            }

            Text("New thread")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(T3QueuePalette.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 6)

            HStack(spacing: 0) {
                if canLandscapeSplit, let onToggleLandscapeSplit {
                    Button {
                        onToggleLandscapeSplit()
                    } label: {
                        Image(systemName: isLandscapeSplit ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(isLandscapeSplit ? T3QueuePalette.accentBlue : T3QueuePalette.textPrimary)
                            .frame(width: 38, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isLandscapeSplit ? "Exit Side-by-Side Split" : "Split Review and Thread Side-by-Side")
                    .accessibilityIdentifier("revue.topBar.landscapeSplitButton")

                    Rectangle()
                        .fill(T3QueuePalette.hairline)
                        .frame(width: 1, height: 18)
                }

                Button {
                    onOpenBranchOptions()
                } label: {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(
                            (!trimmedBranch.isEmpty || !trimmedTitle.isEmpty)
                                ? T3QueuePalette.accentBlue
                                : T3QueuePalette.textPrimary
                        )
                        .frame(width: 40, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Branch and Title Options")

                Rectangle()
                    .fill(T3QueuePalette.hairline)
                    .frame(width: 1, height: 18)

                Button {
                    onOpenRepoPicker()
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .frame(width: 40, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Choose Repository")
                .accessibilityIdentifier("revue.newSession.repoPickerButton")
            }
            .background(T3QueuePalette.elevatedSurface)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(T3QueuePalette.border, lineWidth: 1)
            )
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    // MARK: - Companion Compact Hero

    private var companionHeroArea: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button {
                        onOpenRepoPicker()
                    } label: {
                        HStack(spacing: 6) {
                            T3RepoMonogramBadge(
                                name: selectedRepo?.displayName ?? "Revue",
                                colorKey: selectedRepo?.path ?? "new-thread",
                                size: 20
                            )
                            Text(selectedRepo?.displayName ?? (isLoadingRepos ? "Loading..." : "Select repo"))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(T3QueuePalette.textPrimary)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(T3QueuePalette.textTertiary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(T3QueuePalette.elevatedSurface)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(T3QueuePalette.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Button {
                        onOpenBranchOptions()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 11, weight: .semibold))
                            Text(branchControlLabel)
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .lineLimit(1)
                        }
                        .foregroundStyle(
                            (!trimmedBranch.isEmpty || !trimmedTitle.isEmpty)
                                ? T3QueuePalette.accentBlue
                                : T3QueuePalette.textSecondary
                        )
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(T3QueuePalette.elevatedSurface)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(T3QueuePalette.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)
                }

                if !trimmedTitle.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "tag")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(trimmedTitle)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Button {
                            titleText = ""
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        .buttonStyle(.plain)
                    }
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(T3QueuePalette.elevatedSurface)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(T3QueuePalette.border, lineWidth: 1))
                }

                if let submitError, !submitError.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(T3QueuePalette.errorRed)
                        Text(submitError)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.errorRed)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(T3QueuePalette.errorRed.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                Text("Queue a new thread while keeping your code right beside you, or tap Quote in any code peek card.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Center Hero

    private var centerHeroArea: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 12) {
                    Spacer(minLength: 12)

                    VStack(spacing: 4) {
                        Text("What should we build")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(T3QueuePalette.textPrimary)
                            .multilineTextAlignment(.center)

                        HStack(spacing: 6) {
                            Text("in")
                                .font(.system(size: 22, weight: .medium))
                                .foregroundStyle(T3QueuePalette.textPrimary)
                                .fixedSize()

                            Button {
                                onOpenRepoPicker()
                            } label: {
                                HStack(spacing: 2) {
                                    Text(selectedRepo?.displayName ?? (isLoadingRepos ? "loading..." : "select repo"))
                                        .font(.system(size: 22, weight: .semibold))
                                        .foregroundStyle(T3QueuePalette.textPrimary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.70)
                                        .overlay(alignment: .bottom) {
                                            Rectangle()
                                                .fill(T3QueuePalette.textPrimary.opacity(0.85))
                                                .frame(height: 1.5)
                                                .offset(y: 2)
                                        }
                                    Text("?")
                                        .font(.system(size: 22, weight: .medium))
                                        .foregroundStyle(T3QueuePalette.textPrimary)
                                        .fixedSize()
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)

                    Button {
                        onRefreshRepos()
                    } label: {
                        HStack(spacing: 5) {
                            if isLoadingRepos {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(T3QueuePalette.textSecondary)
                            } else {
                                Image(systemName: "desktopcomputer")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            Text("on \(hostLabel)")
                                .font(.system(size: 13, weight: .regular))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(T3QueuePalette.textSecondary)
                    }
                    .buttonStyle(.plain)

                    if !trimmedTitle.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "tag")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(trimmedTitle)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                            Button {
                                titleText = ""
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .bold))
                            }
                            .buttonStyle(.plain)
                        }
                        .foregroundStyle(T3QueuePalette.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(T3QueuePalette.elevatedSurface)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(T3QueuePalette.border, lineWidth: 1))
                        .padding(.top, 4)
                    }

                    if let submitError, !submitError.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(T3QueuePalette.errorRed)
                            Text(submitError)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(T3QueuePalette.errorRed)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(T3QueuePalette.errorRed.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.horizontal, 24)
                        .padding(.top, 6)
                    }

                    Spacer(minLength: 12)
                }
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Bottom Controls & Rounded Composer Card

    private var bottomComposerSection: some View {
        VStack(spacing: 8) {
            if let status = speech.statusMessage, !status.isEmpty {
                HStack(spacing: 8) {
                    if speech.isRecording {
                        recordingMeter
                    }
                    Text(status)
                        .font(.system(size: 11.5))
                        .foregroundStyle(speech.isRecording ? T3QueuePalette.errorRed : T3QueuePalette.textSecondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 18)
            }

            if let err = speech.errorMessage, !err.isEmpty {
                Text(err)
                    .font(.system(size: 11.5))
                    .foregroundStyle(T3QueuePalette.queuedAmber)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
            }

            preComposerContextRow
            roundedComposerCard
        }
        .padding(.bottom, 10)
    }

    private var preComposerContextRow: some View {
        HStack(spacing: 14) {
            Menu {
                Button {
                    workspaceMode = "worktree"
                } label: {
                    if workspaceMode != "local" {
                        Label("New worktree (isolated branch)", systemImage: "checkmark")
                    } else {
                        Text("New worktree (isolated branch)")
                    }
                }
                Button {
                    workspaceMode = "local"
                } label: {
                    if workspaceMode == "local" {
                        Label("Current checkout (local)", systemImage: "checkmark")
                    } else {
                        Text("Current checkout (local)")
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: workspaceMode == "local" ? "folder" : "folder.badge.plus")
                        .font(.system(size: 12.5, weight: .medium))
                    Text(workspaceControlLabel)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(T3QueuePalette.textSecondary)
            }

            Button {
                onOpenBranchOptions()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 12, weight: .medium))
                    if isLoadingRefs {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Text(branchControlLabel)
                            .font(.system(size: 13, weight: .regular))
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundStyle(
                    !trimmedBranch.isEmpty ? T3QueuePalette.textPrimary : T3QueuePalette.textTertiary
                )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            DictationAudioInputPickerMenu(
                style: .t3Inline,
                isDisabled: speech.isRecording || speech.isStarting,
                activeRecordingInputName: speech.activeInputName,
                accessibilityID: "revue.newSession.audioInputMenu"
            )
            .layoutPriority(-1)
        }
        .padding(.horizontal, 18)
    }

    private var roundedComposerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(
                "Describe a feature or task...",
                text: $promptText,
                axis: .vertical
            )
            .focused($isPromptFocused)
            .lineLimit(1...6)
            .textFieldStyle(.plain)
            .font(.system(size: 15.5))
            .foregroundStyle(T3QueuePalette.textPrimary)
            .disabled(isSubmitting)
            .accessibilityIdentifier("revue.newSession.promptEditor")

            composerBottomToolbar
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    isPromptFocused ? T3QueuePalette.focusedBorder : T3QueuePalette.border,
                    lineWidth: 1
                )
        )
        .padding(.horizontal, 14)
    }

    private var queueModeMenuTitle: String {
        if queuePaused {
            return "Queue (Paused · #\(queuedCount + 1))"
        }
        if activeCount > 0 {
            return "Queue (#\(queuedCount + 1) in FIFO)"
        }
        return "Queue (Auto)"
    }

    private var composerBottomToolbar: some View {
        HStack(spacing: 8) {
            composerPlusMenu
            T3AgentModelMenu(
                backendChoices: backendChoices,
                selectedBackend: $selectedBackend,
                selectedModel: $selectedModel,
                selectedEffort: $selectedEffort,
                accessibilityID: "revue.newSession.backendPicker",
                onSelectionChanged: onModelSelectionChanged
            )
            T3AgentEffortMenu(
                backendChoices: backendChoices,
                selectedBackend: selectedBackend,
                selectedModel: $selectedModel,
                selectedEffort: $selectedEffort,
                accessibilityID: "revue.newSession.effortPicker",
                onSelectionChanged: onModelSelectionChanged
            )
            Spacer(minLength: 4)
            composerStartModeMenu
            composerMicButton
            composerSendButton
        }
    }

    private var composerPlusMenu: some View {
        Menu {
            Section("Quick templates") {
                ForEach(Self.quickTemplates, id: \.self) { template in
                    Button(template.trimmingCharacters(in: .whitespaces)) {
                        speech.stopRecording()
                        if trimmedPrompt.isEmpty {
                            promptText = template
                        } else {
                            let sep = promptText.hasSuffix(" ") ? "" : " "
                            promptText += sep + template
                        }
                        isPromptFocused = true
                    }
                }
            }
            Section("Thread options") {
                Button {
                    onOpenBranchOptions()
                } label: {
                    Label("Branch & Title Options...", systemImage: "arrow.triangle.branch")
                }
                Button {
                    onOpenRepoPicker()
                } label: {
                    Label("Choose Repository...", systemImage: "folder")
                }
                if !promptText.isEmpty {
                    Button(role: .destructive) {
                        speech.stopRecording()
                        promptText = ""
                    } label: {
                        Label("Clear Draft", systemImage: "trash")
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(T3QueuePalette.textPrimary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
    }

    private var composerStartModeMenu: some View {
        Menu {
            Button {
                startMode = "queue"
            } label: {
                if startMode != "now" {
                    Label(queueModeMenuTitle, systemImage: "checkmark")
                } else {
                    Text(queueModeMenuTitle)
                }
            }
            Button {
                startMode = "now"
            } label: {
                if startMode == "now" {
                    Label("Run Now (Parallel)", systemImage: "checkmark")
                } else {
                    Text("Run Now (Parallel)")
                }
            }
        } label: {
            HStack(spacing: 3) {
                if startMode != "now" && (queuePaused || activeCount > 0) {
                    Circle()
                        .fill(T3QueuePalette.queuedAmber)
                        .frame(width: 6, height: 6)
                }
                Text(startModeShortLabel)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textTertiary)
            }
            .padding(.vertical, 4)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var composerMicButton: some View {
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
            Group {
                if speech.isTranscribing {
                    ProgressView()
                        .controlSize(.small)
                        .tint(T3QueuePalette.textPrimary)
                } else {
                    Image(systemName: (speech.isRecording || speech.isStarting) ? "stop.fill" : "mic")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(
                            (speech.isRecording || speech.isStarting)
                                ? Color.white
                                : T3QueuePalette.textPrimary
                        )
                }
            }
            .frame(width: 34, height: 34)
            .background(
                (speech.isRecording || speech.isStarting)
                    ? T3QueuePalette.errorRed
                    : Color.clear
            )
            .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isSubmitting)
        .contextMenu {
            DictationAudioInputMenuItems(isDisabled: speech.isRecording || speech.isStarting)
        }
        .accessibilityIdentifier("revue.newSession.dictateButton")
    }

    private var composerSendButton: some View {
        Button {
            speech.stopRecording()
            isPromptFocused = false
            onSubmit()
        } label: {
            Group {
                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(canSubmit ? Color.white : T3QueuePalette.textTertiary)
                }
            }
            .frame(width: 34, height: 34)
            .background(canSubmit ? T3QueuePalette.accentBlue : Color.white.opacity(0.08))
            .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
        .accessibilityIdentifier(
            startMode == "now"
                ? "revue.newSession.startNowButton"
                : "revue.newSession.addToQueueButton"
        )
    }

    private var recordingMeter: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<4, id: \.self) { idx in
                let threshold = Float(idx) * 0.22
                let active = speech.audioLevel > threshold
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(T3QueuePalette.errorRed.opacity(active ? 1.0 : 0.3))
                    .frame(width: 3, height: CGFloat(6 + idx * 3))
            }
        }
    }
}

// MARK: - Searchable Repository Picker Sheet

@MainActor
struct T3RepoPickerSheet: View {
    let repos: [RepoInfo]
    let isLoading: Bool
    let selectedRepoPath: String?
    let onSelect: @MainActor (RepoInfo) -> Void
    let onRefresh: @MainActor () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var filteredRepos: [RepoInfo] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return repos }
        return repos.filter {
            $0.displayName.lowercased().contains(q)
                || $0.name.lowercased().contains(q)
                || $0.currentBranch.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if filteredRepos.isEmpty {
                    Text(isLoading ? "Loading repositories..." : "No matching repositories found.")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                        .listRowBackground(T3QueuePalette.canvasBackground)
                } else {
                    ForEach(filteredRepos) { repo in
                        Button {
                            onSelect(repo)
                            dismiss()
                        } label: {
                            HStack(spacing: 10) {
                                T3RepoMonogramBadge(name: repo.displayName, colorKey: repo.path, size: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(repo.displayName)
                                            .font(.system(size: 14.5, weight: .semibold))
                                            .foregroundStyle(T3QueuePalette.textPrimary)
                                        if repo.registered {
                                            Text("INBOX")
                                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(T3QueuePalette.accentBlue.opacity(0.20))
                                                .foregroundStyle(T3QueuePalette.accentBlue)
                                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                        }
                                    }
                                    Text("\(repo.currentBranch) · base \(repo.defaultBaseRef)")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(T3QueuePalette.textSecondary)
                                }
                                Spacer()
                                if selectedRepoPath == repo.path {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(T3QueuePalette.accentBlue)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                        .listRowBackground(T3QueuePalette.canvasBackground)
                        .listRowSeparatorTint(T3QueuePalette.hairline)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
            .searchable(text: $searchText, prompt: "Filter repositories")
            .navigationTitle("Choose Repository")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Branch, Base Ref & Title Options Sheet

@MainActor
struct T3BranchOptionsSheet: View {
    let repo: RepoInfo?
    let availableRefs: [String]
    let isLoadingRefs: Bool
    let promptSeed: String

    @Binding var workspaceMode: String
    @Binding var selectedBaseRef: String
    @Binding var branchName: String
    @Binding var titleText: String

    @Environment(\.dismiss) private var dismiss

    private var autoBranchPlaceholder: String {
        let seed = titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? promptSeed : titleText
        return "auto: \(WorkSessionQueueHelper.autoBranchPreview(from: seed))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Workspace") {
                    Picker("Mode", selection: $workspaceMode) {
                        Text("New Worktree (isolated branch)").tag("worktree")
                        Text("Current Checkout (local)").tag("local")
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .listRowBackground(T3QueuePalette.elevatedSurface)

                if workspaceMode != "local" {
                    Section("Branch") {
                        HStack {
                            Text("Base ref")
                                .foregroundStyle(T3QueuePalette.textSecondary)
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
                                    HStack(spacing: 4) {
                                        Text(selectedBaseRef.isEmpty ? (repo?.defaultBaseRef ?? "main") : selectedBaseRef)
                                            .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                            .foregroundStyle(T3QueuePalette.accentBlue)
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.caption2)
                                            .foregroundStyle(T3QueuePalette.accentBlue)
                                    }
                                }
                            }
                        }

                        TextField(autoBranchPlaceholder, text: $branchName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.subheadline, design: .monospaced))
                            .accessibilityIdentifier("revue.newSession.branchField")
                    }
                    .listRowBackground(T3QueuePalette.elevatedSurface)
                }

                Section("Thread Title (Optional)") {
                    TextField("Auto-generated from your prompt", text: $titleText)
                        .accessibilityIdentifier("revue.newSession.titleField")
                }
                .listRowBackground(T3QueuePalette.elevatedSurface)
            }
            .scrollContentBackground(.hidden)
            .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
            .navigationTitle("Branch & Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Queued Session Edit Sheet

@MainActor
struct T3QueuedSessionEditSheet: View {
    let session: WorkSession
    let availableBackends: [AgentBackendInfo]
    let onSave: @MainActor (String, String, String?, String, String?, String?) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var prompt: String
    @State private var branch: String
    @State private var backend: String
    @State private var model: String
    @State private var effort: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        session: WorkSession,
        availableBackends: [AgentBackendInfo],
        onSave: @escaping @MainActor (String, String, String?, String, String?, String?) async -> String?
    ) {
        self.session = session
        self.availableBackends = availableBackends
        self.onSave = onSave
        _title = State(initialValue: session.title)
        _prompt = State(initialValue: session.queuedDisplayPrompt)
        _branch = State(initialValue: session.branch ?? "")
        let initialBackend = session.nextQueuedTurn?.backend ?? session.backend
        let resolvedBackend = initialBackend.isEmpty ? "agy" : initialBackend
        let rawModel = session.nextQueuedTurn?.model ?? session.model ?? ""
        let rawEffort = session.nextQueuedTurn?.effort ?? session.effort ?? ""
        let normalized = WorkSessionQueueHelper.normalizedSelection(
            backend: resolvedBackend,
            model: rawModel,
            effort: rawEffort,
            in: availableBackends
        )
        _backend = State(initialValue: resolvedBackend)
        _model = State(initialValue: normalized.model)
        _effort = State(initialValue: normalized.effort)
    }

    private var canEditBranch: Bool {
        session.isWorktree && !session.hasStartedWorkspace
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

    private var availableModelsForBackend: [AgentModelOption] {
        WorkSessionQueueHelper.modelOptions(for: backend, in: backendChoices)
    }

    private var availableEffortsForSelection: [String] {
        WorkSessionQueueHelper.availableEfforts(backend: backend, model: model, in: backendChoices)
    }

    private var defaultModelOptionLabel: String {
        if let def = WorkSessionQueueHelper.resolvedModelOption(backend: backend, model: nil, in: backendChoices) {
            return "Server Default (\(def.name))"
        }
        return "Server Default"
    }

    private var trimmedPrompt: String {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Title (optional)", text: $title)
                }
                .listRowBackground(T3QueuePalette.elevatedSurface)

                Section("Prompt") {
                    TextEditor(text: $prompt)
                        .frame(minHeight: 120)
                        .scrollContentBackground(.hidden)
                }
                .listRowBackground(T3QueuePalette.elevatedSurface)

                if canEditBranch {
                    Section("Branch") {
                        TextField("Blank = auto-generated", text: $branch)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.subheadline, design: .monospaced))
                    }
                    .listRowBackground(T3QueuePalette.elevatedSurface)
                }

                Section("Agent") {
                    Picker("Backend", selection: $backend) {
                        ForEach(backendChoices) { item in
                            Text(item.available ? item.name : "\(item.name) (missing)")
                                .tag(item.id)
                        }
                    }

                    if !availableModelsForBackend.isEmpty {
                        Picker("Model", selection: $model) {
                            Text(defaultModelOptionLabel).tag("")
                            if !model.isEmpty && !availableModelsForBackend.contains(where: { $0.id == model }) {
                                Text(model).tag(model)
                            }
                            ForEach(availableModelsForBackend) { opt in
                                Text(opt.name).tag(opt.id)
                            }
                        }

                        if !availableEffortsForSelection.isEmpty {
                            Picker("Effort", selection: $effort) {
                                Text("Default").tag("")
                                if !effort.isEmpty && !availableEffortsForSelection.contains(effort) {
                                    Text(WorkSessionQueueHelper.shortEffortLabel(for: effort)).tag(effort)
                                }
                                ForEach(availableEffortsForSelection, id: \.self) { eff in
                                    Text(WorkSessionQueueHelper.shortEffortLabel(for: eff)).tag(eff)
                                }
                            }
                        }
                    }
                }
                .listRowBackground(T3QueuePalette.elevatedSurface)

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.errorRed)
                    }
                    .listRowBackground(T3QueuePalette.errorRed.opacity(0.12))
                }
            }
            .scrollContentBackground(.hidden)
            .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
            .navigationTitle("Edit Queued Thread")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: backend) { _, _ in
                model = ""
                effort = ""
            }
            .onChange(of: model) { _, newModel in
                if newModel.isEmpty {
                    effort = ""
                } else {
                    let next = WorkSessionQueueHelper.selectModel(
                        backend: backend,
                        modelId: newModel,
                        currentEffort: effort,
                        in: backendChoices
                    )
                    effort = next.effort
                }
            }
            .onChange(of: effort) { _, newEffort in
                guard !newEffort.isEmpty, model.isEmpty else { return }
                let next = WorkSessionQueueHelper.selectEffort(
                    backend: backend,
                    currentModel: model,
                    newEffort: newEffort,
                    in: backendChoices
                )
                if !next.model.isEmpty {
                    model = next.model
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Saving..." : "Save") {
                        save()
                    }
                    .disabled(trimmedPrompt.isEmpty || isSaving)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = trimmedPrompt
        let cleanBranch: String? = canEditBranch ? branch.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let chosenBackend = backend
        let normalized = WorkSessionQueueHelper.normalizedSelection(
            backend: chosenBackend,
            model: model,
            effort: effort,
            in: backendChoices
        )
        // Pass explicit "" when clearing model/effort so PATCH resets stored overrides on revued.
        let chosenModel: String? = normalized.model
        let chosenEffort: String? = normalized.effort
        Task {
            defer { isSaving = false }
            if let err = await onSave(cleanTitle, cleanPrompt, cleanBranch, chosenBackend, chosenModel, chosenEffort) {
                errorMessage = err
            } else {
                dismiss()
            }
        }
    }
}
