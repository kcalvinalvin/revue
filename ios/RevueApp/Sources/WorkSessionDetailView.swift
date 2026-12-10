import RevueCore
import SwiftUI
import UIKit

/// T3-Code-style thread detail screen for a WorkSession:
/// shows live turn progress, Markdown responses, commit/diff summaries,
/// a one-tap Review Branch action, a collapsible Queued follow-up tray,
/// and an always-unlocked bottom prompt composer with Whisper dictation.
@MainActor
struct WorkSessionDetailView: View {
    let initialSession: WorkSession
    let api: RevueAPIClient
    let availableBackends: [AgentBackendInfo]
    let onSessionChanged: @MainActor (WorkSession) -> Void
    let onSessionDeleted: @MainActor (String) -> Void
    let onOpenReview: @MainActor (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var speech = SpeechDictationController()

    @State private var session: WorkSession
    @State private var followUpText: String = ""
    @State private var selectedBackend: String = "agy"
    @State private var isSubmitting = false
    @State private var isMutating = false
    @State private var errorMessage: String?
    @State private var copiedTurnID: String?
    @State private var foregroundTick: Int = 0
    @State private var pollGeneration: Int = 0

    @State private var isQueueTrayExpanded: Bool = true
    @State private var editingTurnID: String?
    @State private var editingTurnDraftText: String = ""
    @State private var editingTurnDraftBackend: String = "agy"
    @State private var busyTurnID: String?
    @State private var showDeleteDialog = false
    @State private var showPushSheet = false
    @FocusState private var isComposerFocused: Bool

    init(
        initialSession: WorkSession,
        api: RevueAPIClient,
        availableBackends: [AgentBackendInfo],
        onSessionChanged: @escaping @MainActor (WorkSession) -> Void,
        onSessionDeleted: @escaping @MainActor (String) -> Void,
        onOpenReview: @escaping @MainActor (String) -> Void
    ) {
        self.initialSession = initialSession
        self.api = api
        self.availableBackends = availableBackends
        self.onSessionChanged = onSessionChanged
        self.onSessionDeleted = onSessionDeleted
        self.onOpenReview = onOpenReview
        _session = State(initialValue: initialSession)
        _selectedBackend = State(initialValue: initialSession.backend.isEmpty ? "agy" : initialSession.backend)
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

    private var trimmedFollowUp: String {
        followUpText.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let nonQueued = session.nonQueuedTurns
        let queued = session.queuedTurns
        let lastNonQueuedID = nonQueued.last?.id

        return timelineScrollView(nonQueued: nonQueued, lastNonQueuedID: lastNonQueuedID)
            .safeAreaInset(edge: .bottom) {
                bottomInsetArea(queued: queued)
            }
            .navigationTitle(session.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    toolbarTrailingItems
                }
            }
            .sheet(isPresented: $showPushSheet) {
                pushSheetContent
            }
            .confirmationDialog("Delete Session?", isPresented: $showDeleteDialog, titleVisibility: .visible) {
                deleteDialogButtons
            } message: {
                Text("Removing the worktree also unregisters this branch from Reviews, while keeping the git branch preserves commits in your repo.")
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    foregroundTick += 1
                }
            }
            .onDisappear {
                speech.stopRecording()
            }
            .task(id: "\(session.id):\(foregroundTick):\(pollGeneration)") {
                await syncAndPollSession()
            }
            .preferredColorScheme(.dark)
    }

    private func timelineScrollView(nonQueued: [WorkSessionTurn], lastNonQueuedID: String?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sessionHeaderCard

                    if let errorMessage {
                        sessionErrorBanner(errorMessage)
                    }

                    if nonQueued.isEmpty && session.isQueued {
                        queuedPendingCard
                    }

                    ForEach(Array(nonQueued.enumerated()), id: \.element.id) { idx, turn in
                        turnCard(turn: turn, index: idx, isLast: turn.id == lastNonQueuedID)
                            .id(turn.id)
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("revue.session.timelineBottom")
                }
                .padding(16)
            }
            .background(canvasBackground.ignoresSafeArea())
            .onChange(of: nonQueued.count) { _, _ in
                if let lastID = nonQueued.last?.id {
                    withAnimation {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func sessionErrorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.orange)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func bottomInsetArea(queued: [WorkSessionTurn]) -> some View {
        VStack(spacing: 0) {
            if !queued.isEmpty {
                queuedTurnsTray(queued)
            }
            bottomComposerBar(queuedCount: queued.count)
        }
    }

    @ViewBuilder
    private var toolbarTrailingItems: some View {
        if session.canOpenReview, let revID = session.reviewId {
            if session.commitCount > 0 {
                Button {
                    showPushSheet = true
                } label: {
                    Label("Push", systemImage: "arrow.up.circle.fill")
                        .font(.caption.weight(.bold))
                }
                .tint(.green)
                .disabled(session.isActiveOrQueued)
                .accessibilityIdentifier("revue.session.toolbarPushButton")
            }

            Button {
                onOpenReview(revID)
            } label: {
                Label(
                    session.commitCount > 0 ? "Review (\(session.commitCount))" : "Review",
                    systemImage: "doc.text.magnifyingglass"
                )
                .font(.caption.weight(.bold))
            }
            .tint(.cyan)
            .accessibilityIdentifier("revue.session.toolbarReviewButton")
        }

        Menu {
            if session.isQueued {
                Button {
                    promoteSessionNow()
                } label: {
                    Label("Run Now", systemImage: "play.fill")
                }
            }
            if session.isActiveOrQueued {
                Button(role: .destructive) {
                    cancelSession()
                } label: {
                    Label("Cancel Session", systemImage: "xmark.circle")
                }
            } else {
                Button {
                    toggleSettled()
                } label: {
                    Label(
                        session.settled ? "Reopen Session" : "Settle Session",
                        systemImage: session.settled ? "arrow.uturn.left.circle" : "checkmark.circle"
                    )
                }
                Button(role: .destructive) {
                    showDeleteDialog = true
                } label: {
                    Label("Delete Session", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    @ViewBuilder
    private var pushSheetContent: some View {
        if let revID = session.reviewId {
            PushBranchSheetView(
                reviewId: revID,
                repoName: session.repoDisplayName,
                branchName: session.branch ?? "HEAD",
                api: api,
                onPushed: { _ in
                    foregroundTick += 1
                },
                onPullRequestCreated: { _ in
                    foregroundTick += 1
                },
                onUnregistered: nil
            )
        }
    }

    @ViewBuilder
    private var deleteDialogButtons: some View {
        if session.isWorktree && (session.worktreePath?.isEmpty == false) {
            Button("Delete Session & Remove Worktree", role: .destructive) {
                deleteSession(removeWorktree: true)
            }
        }
        Button("Delete Session (Keep Git Branch)", role: .destructive) {
            deleteSession(removeWorktree: false)
        }
        Button("Cancel", role: .cancel) {}
    }

    // MARK: - Header & Status

    private var sessionHeaderCard: some View {
        let accent = statusColor(for: session.status)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                statusBadge(for: session.status, position: session.queuePosition)

                Text(session.repoDisplayName)
                    .font(.system(.caption2, design: .monospaced).weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(Color.cyan.opacity(0.18))
                    .foregroundStyle(.cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .lineLimit(1)

                Text(session.backend)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(Color.white.opacity(0.08))
                    .foregroundStyle(.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                if session.settled {
                    Text("SETTLED")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.22))
                        .foregroundStyle(.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                Spacer()

                if session.isActivelyRunning || isMutating {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: session.isWorktree ? "arrow.triangle.branch" : "terminal")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(session.branchDisplayLabel)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !session.baseRef.isEmpty {
                    Text("from \(session.baseRef)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if let short = session.shortHead, !short.isEmpty {
                    Text(short)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if session.commitCount > 0 || (session.diffStat?.isEmpty == false) {
                HStack(spacing: 8) {
                    if session.commitCount > 0 {
                        Label(
                            "\(session.commitCount) commit\(session.commitCount == 1 ? "" : "s")",
                            systemImage: "checkmark.seal.fill"
                        )
                        .font(.system(.caption2, design: .monospaced).weight(.bold))
                        .foregroundStyle(.green)
                    }
                    if let stat = session.diffStat, !stat.isEmpty {
                        Text(stat)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
            }

            HStack(spacing: 8) {
                if session.canOpenReview, let revID = session.reviewId {
                    Button {
                        onOpenReview(revID)
                    } label: {
                        Label(
                            session.commitCount > 0 ? "Review Branch (\(session.commitCount))" : "Open Branch in Review",
                            systemImage: "doc.text.magnifyingglass"
                        )
                        .font(.system(.caption, design: .rounded).weight(.bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .controlSize(.small)
                    .accessibilityIdentifier("revue.session.openReviewButton")
                }

                if session.isQueued {
                    Button {
                        promoteSessionNow()
                    } label: {
                        Label("Run Now", systemImage: "play.fill")
                            .font(.system(.caption, design: .rounded).weight(.bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .controlSize(.small)
                    .disabled(isMutating)
                }

                if session.isActiveOrQueued {
                    Button(role: .destructive) {
                        cancelSession()
                    } label: {
                        Label("Cancel", systemImage: "xmark.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isMutating)
                } else {
                    Button {
                        toggleSettled()
                    } label: {
                        Label(
                            session.settled ? "Reopen" : "Settle",
                            systemImage: session.settled ? "arrow.uturn.left" : "checkmark"
                        )
                        .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isMutating)
                }

                Spacer()
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(accent.opacity(0.9))
                .frame(width: 4)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(accent.opacity(0.32), lineWidth: 1)
        )
    }

    private var queuedPendingCard: some View {
        let posText = session.queuePosition > 0 ? "#\(session.queuePosition) in Work Queue" : "Queued"
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "clock.arrow.2.circlepath")
                .font(.title3)
                .foregroundStyle(queuedAmberColor)
            VStack(alignment: .leading, spacing: 4) {
                Text(posText)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
                Text("This session will automatically create its branch/worktree and start when it reaches the front of the queue — or tap Run Now above. You can also edit or queue follow-up prompts below right now.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(queuedAmberColor.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(queuedAmberColor.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Turn Timeline Cards

    private func turnCard(turn: WorkSessionTurn, index: Int, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // User prompt bubble
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("TURN \(index + 1)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.22))
                        .foregroundStyle(.cyan)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    Text(turn.backend)
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if turn.status != "succeeded" {
                        statusBadge(for: turn.status, position: 0)
                    }
                }
                Text(turn.prompt)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.cyan.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.cyan.opacity(0.24), lineWidth: 1)
            )

            // Live progress while running
            if turn.isActivelyRunning {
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
                            cancelTurn(turn)
                        } label: {
                            Label("Cancel", systemImage: "xmark.circle")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busyTurnID != nil)
                    }

                    if turn.progress.count > 1 {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(turn.progress.suffix(6).enumerated()), id: \.offset) { _, line in
                                Text("› \(line)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }

                    Text("Running in a detached worker on revued — you can queue follow-ups below or switch apps safely.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            // Assistant response block
            if let resp = turn.response, !resp.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Label("Agent Output", systemImage: "sparkles")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = resp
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

                    MarkdownAnswerView(markdown: resp)

                    if turn.commitCount > 0 || (turn.diffStat?.isEmpty == false) {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                            if let short = turn.shortHead, !short.isEmpty {
                                Text(short)
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.green)
                            }
                            if let stat = turn.diffStat, !stat.isEmpty {
                                Text(stat)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(8)
                        .background(Color.green.opacity(0.10))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            // Error / cancelled block
            if (turn.error?.isEmpty == false) || turn.status == "cancelled" || turn.status == "failed" {
                let errText = (turn.error?.isEmpty == false)
                    ? (turn.error ?? "")
                    : (turn.status == "cancelled" ? "Cancelled by user" : "Turn failed")
                VStack(alignment: .leading, spacing: 6) {
                    Text(errText)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(turn.status == "cancelled" ? .orange : .red)
                    if isLast && !turn.isRunning {
                        Button {
                            followUpText = turn.prompt
                            isComposerFocused = true
                        } label: {
                            Label("Retry Prompt", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((turn.status == "cancelled" ? Color.orange : Color.red).opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    // MARK: - T3-Code-Style Queued Turns Tray

    private func queuedTurnsTray(_ items: [WorkSessionTurn]) -> some View {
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

            if isQueueTrayExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, turn in
                            queuedTurnRow(turn: turn, index: idx, allItems: items)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
                .frame(maxHeight: 224)
            }
        }
        .background(Color(red: 0.095, green: 0.105, blue: 0.128))
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private func queuedTurnRow(turn: WorkSessionTurn, index: Int, allItems: [WorkSessionTurn]) -> some View {
        let isEditing = (editingTurnID == turn.id)
        let isBusy = (busyTurnID == turn.id)
        let isNext = (index == 0)

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(isNext ? "#1 NEXT" : "#\(index + 1)")
                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(isNext ? queuedAmberColor : queuedAmberColor.opacity(0.20))
                    .foregroundStyle(isNext ? Color.black.opacity(0.88) : queuedAmberColor)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                Text(turn.backend)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer()

                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                } else if !isEditing {
                    if allItems.count > 1 {
                        Button {
                            moveQueuedTurn(allItems: allItems, index: index, delta: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.caption2.weight(.bold))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.borderless)
                        .disabled(index == 0 || busyTurnID != nil)

                        Button {
                            moveQueuedTurn(allItems: allItems, index: index, delta: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.bold))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.borderless)
                        .disabled(index + 1 >= allItems.count || busyTurnID != nil)
                    }

                    Button {
                        editingTurnID = turn.id
                        editingTurnDraftText = turn.prompt
                        editingTurnDraftBackend = turn.backend.isEmpty ? selectedBackend : turn.backend
                        errorMessage = nil
                    } label: {
                        Image(systemName: "pencil")
                            .font(.caption.weight(.semibold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busyTurnID != nil)

                    Button(role: .destructive) {
                        cancelTurn(turn)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busyTurnID != nil)
                }
            }

            Divider().opacity(0.4)

            if isEditing {
                queuedTurnInlineEditor(turn)
            } else {
                Text(turn.prompt)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(wellSurface)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(queuedAmberColor.opacity(isNext ? 0.95 : 0.72))
                .frame(width: 3.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(queuedAmberColor.opacity(isNext ? 0.50 : 0.28), lineWidth: isNext ? 1.25 : 1)
        )
    }

    private func queuedTurnInlineEditor(_ turn: WorkSessionTurn) -> some View {
        let trimmedDraft = editingTurnDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Edit queued prompt...", text: $editingTurnDraftText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(queuedAmberColor.opacity(0.6), lineWidth: 1)
                )

            HStack(spacing: 8) {
                Menu {
                    ForEach(backendChoices) { backend in
                        Button {
                            editingTurnDraftBackend = backend.id
                        } label: {
                            let label = backend.available ? backend.name : "\(backend.name) (missing)"
                            if backend.id == editingTurnDraftBackend {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(editingTurnDraftBackend)
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(cardSurface)
                    .foregroundStyle(.secondary)
                    .clipShape(Capsule())
                }

                Spacer()

                Button("Cancel") {
                    editingTurnID = nil
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Save") {
                    saveEditedTurn(turn)
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)
                .disabled(trimmedDraft.isEmpty || busyTurnID != nil)
            }
        }
    }

    // MARK: - Bottom Composer Bar

    private func bottomComposerBar(queuedCount: Int) -> some View {
        let willQueue = session.isActiveOrQueued
        let canSend = !trimmedFollowUp.isEmpty && !isSubmitting

        return VStack(spacing: 8) {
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

            HStack(spacing: 8) {
                if willQueue {
                    Label("Follow-ups queue in order", systemImage: "clock.arrow.2.circlepath")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(queuedAmberColor)
                } else {
                    Label("Continues on \(session.branchDisplayLabel)", systemImage: "arrow.triangle.branch")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if queuedCount > 0 {
                    Text("+\(queuedCount) queued")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(queuedAmberColor.opacity(0.20))
                        .foregroundStyle(queuedAmberColor)
                        .clipShape(Capsule())
                }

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
                        Text(selectedBackend)
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(cardSurface)
                    .foregroundStyle(.secondary)
                    .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 16)

            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    isComposerFocused = false
                    speech.toggleRecording(api: api, contextualStrings: [session.repoName, session.branchDisplayLabel]) { transcript in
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
                                .tint(.cyan)
                        } else {
                            Image(systemName: (speech.isRecording || speech.isStarting) ? "stop.circle.fill" : "mic.fill")
                                .font(.system(size: 18, weight: .semibold))
                        }
                    }
                    .frame(width: 36, height: 36)
                    .background(speech.isRecording ? Color.red.opacity(0.88) : Color.cyan.opacity(0.18))
                    .foregroundStyle(speech.isRecording ? Color.white : Color.cyan)
                    .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(isSubmitting)

                TextField(
                    willQueue ? "Queue a follow-up prompt..." : "Send a follow-up prompt on this branch...",
                    text: $followUpText,
                    axis: .vertical
                )
                .focused($isComposerFocused)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(isComposerFocused ? Color.cyan : Color.white.opacity(0.14), lineWidth: 1)
                )
                .disabled(isSubmitting)
                .accessibilityIdentifier("revue.session.followUpField")

                if willQueue {
                    Button {
                        submitFollowUp()
                    } label: {
                        HStack(spacing: 5) {
                            if isSubmitting {
                                ProgressView()
                                    .tint(.black)
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "clock.arrow.2.circlepath")
                                    .font(.system(size: 12.5, weight: .bold))
                            }
                            Text(isSubmitting ? "..." : "Queue")
                                .font(.system(.subheadline, design: .rounded).weight(.bold))
                        }
                        .foregroundStyle(Color.black.opacity(0.88))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(queuedAmberColor)
                    .disabled(!canSend)
                    .accessibilityIdentifier("revue.session.queueTurnButton")
                } else {
                    Button {
                        submitFollowUp()
                    } label: {
                        if isSubmitting {
                            ProgressView()
                                .frame(width: 36, height: 36)
                        } else {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(canSend ? Color.cyan : Color.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .accessibilityIdentifier("revue.session.sendTurnButton")
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .padding(.top, 8)
        .background(.bar)
    }

    // MARK: - Helpers & Actions

    private func statusColor(for status: String) -> Color {
        switch status {
        case "running": return .cyan
        case "queued": return queuedAmberColor
        case "completed", "succeeded": return .green
        case "failed": return .red
        case "cancelled": return .secondary
        default: return .secondary
        }
    }

    private func statusBadge(for status: String, position: Int) -> some View {
        let color = statusColor(for: status)
        let label: String
        if status == "queued" && position > 0 {
            label = position == 1 ? "#1 NEXT" : "QUEUED #\(position)"
        } else {
            label = status.uppercased()
        }
        return Text(label)
            .font(.system(size: 10, weight: .heavy, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.22))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func applyUpdated(_ updated: WorkSession) {
        session = updated
        onSessionChanged(updated)
    }

    private func submitFollowUp() {
        let prompt = trimmedFollowUp
        guard !prompt.isEmpty else { return }
        speech.stopRecording()
        isComposerFocused = false
        isSubmitting = true
        errorMessage = nil
        let sid = session.id
        let backend = selectedBackend
        Task {
            defer { isSubmitting = false }
            do {
                let updated = try await RevueBackgroundTask.run(name: "RevueSessionFollowUp") {
                    try await api.addWorkSessionTurn(sessionId: sid, prompt: prompt, backend: backend)
                }
                followUpText = ""
                applyUpdated(updated)
                pollGeneration += 1
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func saveEditedTurn(_ turn: WorkSessionTurn) {
        let trimmed = editingTurnDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        busyTurnID = turn.id
        errorMessage = nil
        let sid = session.id
        let tid = turn.id
        let backend = editingTurnDraftBackend
        Task {
            defer { busyTurnID = nil }
            do {
                let updated = try await api.updateQueuedWorkSessionTurn(
                    sessionId: sid,
                    turnId: tid,
                    prompt: trimmed,
                    backend: backend
                )
                editingTurnID = nil
                applyUpdated(updated)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func cancelTurn(_ turn: WorkSessionTurn) {
        busyTurnID = turn.id
        errorMessage = nil
        let sid = session.id
        let tid = turn.id
        Task {
            defer { busyTurnID = nil }
            do {
                let updated = try await api.cancelWorkSessionTurn(sessionId: sid, turnId: tid)
                if editingTurnID == tid {
                    editingTurnID = nil
                }
                applyUpdated(updated)
                pollGeneration += 1
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func moveQueuedTurn(allItems: [WorkSessionTurn], index: Int, delta: Int) {
        guard let target = AgentQueueHelper.reorderTarget(movingIndex: index, delta: delta, count: allItems.count) else {
            return
        }
        let moving = allItems[index]
        let beforeID: String?
        switch target {
        case let .beforeIndex(bi): beforeID = allItems[bi].id
        case .end: beforeID = nil
        }
        busyTurnID = moving.id
        errorMessage = nil
        let sid = session.id
        Task {
            defer { busyTurnID = nil }
            do {
                let updated = try await api.reorderWorkSessionTurns(
                    sessionId: sid,
                    turnId: moving.id,
                    beforeTurnId: beforeID
                )
                applyUpdated(updated)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func promoteSessionNow() {
        isMutating = true
        errorMessage = nil
        let sid = session.id
        Task {
            defer { isMutating = false }
            do {
                let updated = try await api.startQueuedWorkSession(sessionId: sid)
                applyUpdated(updated)
                pollGeneration += 1
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func cancelSession() {
        isMutating = true
        errorMessage = nil
        let sid = session.id
        Task {
            defer { isMutating = false }
            do {
                let updated = try await api.cancelWorkSession(sessionId: sid)
                applyUpdated(updated)
                pollGeneration += 1
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func toggleSettled() {
        isMutating = true
        errorMessage = nil
        let sid = session.id
        let nextSettled = !session.settled
        Task {
            defer { isMutating = false }
            do {
                let updated = try await api.setWorkSessionSettled(sessionId: sid, settled: nextSettled)
                applyUpdated(updated)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteSession(removeWorktree: Bool) {
        isMutating = true
        errorMessage = nil
        let sid = session.id
        Task {
            defer { isMutating = false }
            do {
                try await api.deleteWorkSession(sessionId: sid, removeWorktree: removeWorktree)
                onSessionDeleted(sid)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func syncAndPollSession() async {
        let sid = session.id
        do {
            let fresh = try await api.getWorkSession(sessionId: sid)
            guard !Task.isCancelled else { return }
            if fresh != session {
                applyUpdated(fresh)
            }
        } catch {
            if error.localizedDescription.contains("HTTP 404") {
                errorMessage = "This session was deleted."
                return
            }
        }
        while !Task.isCancelled {
            guard session.isActiveOrQueued else { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            do {
                let fresh = try await api.getWorkSession(sessionId: sid)
                guard !Task.isCancelled else { return }
                if fresh != session {
                    applyUpdated(fresh)
                }
            } catch {
                if error.localizedDescription.contains("HTTP 404") {
                    errorMessage = "This session was deleted."
                    return
                }
            }
        }
    }
}
