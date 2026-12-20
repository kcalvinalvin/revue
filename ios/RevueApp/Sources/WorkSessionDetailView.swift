import RevueCore
import SwiftUI
import UIKit

/// T3-Code-style thread detail pane for a `WorkSession`:
/// matches `T3NewThreadPane`'s top bar, obsidian canvas, open Markdown output,
/// sleek queued follow-up tray, and rounded bottom prompt composer with voice dictation.
@MainActor
struct WorkSessionDetailView: View {
    let initialSession: WorkSession
    let syncedSession: WorkSession
    let api: RevueAPIClient
    let availableBackends: [AgentBackendInfo]
    @Binding var followUpText: String
    var embeddedInSplitView: Bool = true
    var isCompanionMode: Bool = false
    var isSidebarVisible: Bool = true
    var isVisibleInTab: Bool = true
    var queueBadgeCount: Int = 0
    var returnCodeTab: RevueWorkspaceTab = .reviews
    var canLandscapeSplit: Bool = false
    var isLandscapeSplit: Bool = false
    var isCompactFlipToggle: Bool = false
    var isQueuePaused: Bool = false
    var isQueueActionBusy: Bool = false
    var canMoveQueueUp: Bool = false
    var canMoveQueueDown: Bool = false
    var onToggleSidebar: (@MainActor () -> Void)? = nil
    var onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)? = nil
    var onFlipToCode: (@MainActor () -> Void)? = nil
    var onFlipToThreads: (@MainActor () -> Void)? = nil
    var onToggleLandscapeSplit: (@MainActor () -> Void)? = nil
    var onMoveQueueUp: (@MainActor () -> Void)? = nil
    var onMoveQueueDown: (@MainActor () -> Void)? = nil
    var onEditQueuedSession: (@MainActor (WorkSession) -> Void)? = nil
    let onSessionChanged: @MainActor (WorkSession) -> Void
    let onSessionDeleted: @MainActor (String) -> Void
    let onOpenReview: @MainActor (String) -> Void

    private struct PendingTurnRecovery: Equatable {
        let sessionId: String
        let baseTurnCount: Int
        let prompt: String
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appLifecycle = AppForegroundObserver.shared
    @StateObject private var speech = SpeechDictationController()

    @State private var session: WorkSession
    @State private var selectedBackend: String = "agy"
    @State private var selectedModel: String = ""
    @State private var selectedEffort: String = ""
    @State private var isSubmitting = false
    @State private var isMutating = false
    @State private var errorMessage: String?
    @State private var copiedTurnID: String?
    @State private var lastFlushedForegroundGeneration: Int
    @State private var pollGeneration: Int = 0
    @State private var pendingTurnRecovery: PendingTurnRecovery?

    @State private var isQueueTrayExpanded: Bool = true
    @State private var editingTurnID: String?
    @State private var editingTurnDraftText: String = ""
    @State private var editingTurnDraftBackend: String = "agy"
    @State private var editingTurnDraftModel: String = ""
    @State private var editingTurnDraftEffort: String = ""
    @State private var busyTurnID: String?
    @State private var showDeleteDialog = false
    @State private var showPushSheet = false
    @FocusState private var isComposerFocused: Bool

    init(
        initialSession: WorkSession,
        syncedSession: WorkSession? = nil,
        api: RevueAPIClient,
        availableBackends: [AgentBackendInfo],
        followUpText: Binding<String>,
        embeddedInSplitView: Bool = true,
        isCompanionMode: Bool = false,
        isSidebarVisible: Bool = true,
        isVisibleInTab: Bool = true,
        queueBadgeCount: Int = 0,
        returnCodeTab: RevueWorkspaceTab = .reviews,
        canLandscapeSplit: Bool = false,
        isLandscapeSplit: Bool = false,
        isCompactFlipToggle: Bool = false,
        isQueuePaused: Bool = false,
        isQueueActionBusy: Bool = false,
        canMoveQueueUp: Bool = false,
        canMoveQueueDown: Bool = false,
        onToggleSidebar: (@MainActor () -> Void)? = nil,
        onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)? = nil,
        onFlipToCode: (@MainActor () -> Void)? = nil,
        onFlipToThreads: (@MainActor () -> Void)? = nil,
        onToggleLandscapeSplit: (@MainActor () -> Void)? = nil,
        onMoveQueueUp: (@MainActor () -> Void)? = nil,
        onMoveQueueDown: (@MainActor () -> Void)? = nil,
        onEditQueuedSession: (@MainActor (WorkSession) -> Void)? = nil,
        onSessionChanged: @escaping @MainActor (WorkSession) -> Void,
        onSessionDeleted: @escaping @MainActor (String) -> Void,
        onOpenReview: @escaping @MainActor (String) -> Void
    ) {
        self.initialSession = initialSession
        self.syncedSession = syncedSession ?? initialSession
        self.api = api
        self.availableBackends = availableBackends
        _followUpText = followUpText
        self.embeddedInSplitView = embeddedInSplitView
        self.isCompanionMode = isCompanionMode
        self.isSidebarVisible = isSidebarVisible
        self.isVisibleInTab = isVisibleInTab
        self.queueBadgeCount = queueBadgeCount
        self.returnCodeTab = returnCodeTab
        self.canLandscapeSplit = canLandscapeSplit
        self.isLandscapeSplit = isLandscapeSplit
        self.isCompactFlipToggle = isCompactFlipToggle
        self.isQueuePaused = isQueuePaused
        self.isQueueActionBusy = isQueueActionBusy
        self.canMoveQueueUp = canMoveQueueUp
        self.canMoveQueueDown = canMoveQueueDown
        self.onToggleSidebar = onToggleSidebar
        self.onSelectWorkspaceTab = onSelectWorkspaceTab
        self.onFlipToCode = onFlipToCode
        self.onFlipToThreads = onFlipToThreads
        self.onToggleLandscapeSplit = onToggleLandscapeSplit
        self.onMoveQueueUp = onMoveQueueUp
        self.onMoveQueueDown = onMoveQueueDown
        self.onEditQueuedSession = onEditQueuedSession
        self.onSessionChanged = onSessionChanged
        self.onSessionDeleted = onSessionDeleted
        self.onOpenReview = onOpenReview
        _session = State(initialValue: initialSession)
        let seedBackend = initialSession.backend.isEmpty ? "agy" : initialSession.backend
        let rawSeedModel = initialSession.model ?? initialSession.turns.last?.model ?? ""
        let rawSeedEffort = initialSession.effort ?? initialSession.turns.last?.effort ?? ""
        let normalizedSeed = WorkSessionQueueHelper.normalizedSelection(
            backend: seedBackend,
            model: rawSeedModel,
            effort: rawSeedEffort,
            in: availableBackends
        )
        _selectedBackend = State(initialValue: seedBackend)
        _selectedModel = State(initialValue: normalizedSeed.model)
        _selectedEffort = State(initialValue: normalizedSeed.effort)
        _lastFlushedForegroundGeneration = State(initialValue: AppForegroundObserver.shared.foregroundGeneration)
    }

    private var trimmedFollowUp: String {
        followUpText.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private var subtitleLine: String {
        var parts = [session.repoDisplayName, session.branchDisplayLabel]
        if let short = session.shortHead, !short.isEmpty {
            parts.append(short)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let nonQueued = session.nonQueuedTurns
        let allQueued = session.queuedTurns
        // When a queued session hasn't started yet, Turn 1 is displayed in the timeline above,
        // so only subsequent follow-up turns belong in the bottom Queued tray.
        let trayQueued: [WorkSessionTurn] = (nonQueued.isEmpty && session.isQueued)
            ? Array(allQueued.dropFirst())
            : allQueued
        let lastNonQueuedID = nonQueued.last?.id

        return VStack(spacing: 0) {
            if !isCompanionMode {
                topHeaderBar
            }
            timelineScrollView(nonQueued: nonQueued, lastNonQueuedID: lastNonQueuedID)
            bottomDock(queued: trayQueued)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
        .sheet(isPresented: $showPushSheet) {
            pushSheetContent
        }
        .confirmationDialog("Delete Session?", isPresented: $showDeleteDialog, titleVisibility: .visible) {
            deleteDialogButtons
        } message: {
            Text("Removing the worktree also unregisters this branch from Reviews, while keeping the git branch preserves commits in your repo.")
        }
        .onChange(of: syncedSession) { _, incoming in
            let becameActive = !session.isActiveOrQueued && incoming.isActiveOrQueued
            if incoming != session {
                session = incoming
            }
            reconcilePendingTurnRecovery(with: incoming)
            if becameActive {
                pollGeneration += 1
            }
        }
        .onChange(of: availableBackends) { _, updatedBackends in
            let norm = WorkSessionQueueHelper.normalizedSelection(
                backend: selectedBackend,
                model: selectedModel,
                effort: selectedEffort,
                in: updatedBackends
            )
            if selectedModel != norm.model {
                selectedModel = norm.model
            }
            if selectedEffort != norm.effort {
                selectedEffort = norm.effort
            }
        }
        .onDisappear {
            speech.stopRecording()
        }
        .onChange(of: isVisibleInTab) { _, visible in
            if !visible {
                speech.stopRecording()
                isComposerFocused = false
            }
        }
        .task(id: "\(session.id):\(appLifecycle.foregroundGeneration):\(pollGeneration):\(isVisibleInTab && appLifecycle.isForeground):\(session.isQueued && !isQueuePaused)") {
            guard isVisibleInTab && appLifecycle.isForeground else { return }
            await syncAndPollSession()
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Top Header Bar

    private var topHeaderBar: some View {
        HStack(spacing: 8) {
            if let onToggleSidebar {
                T3SidebarToggleButton(
                    isSidebarVisible: isSidebarVisible,
                    showActiveHighlight: true,
                    activeTab: .threads,
                    queueBadgeCount: queueBadgeCount,
                    accessibilityLabel: isSidebarVisible ? "Hide Threads Sidebar" : "Show Threads Sidebar",
                    onToggleSidebar: onToggleSidebar,
                    onSelectWorkspaceTab: onSelectWorkspaceTab
                )
            }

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

            VStack(alignment: .leading, spacing: 1) {
                Text(session.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineLimit(1)

                Text(subtitleLine)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            headerActionCapsule
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private var headerActionCapsule: some View {
        HStack(spacing: 0) {
            if canLandscapeSplit, let onToggleLandscapeSplit {
                Button {
                    onToggleLandscapeSplit()
                } label: {
                    Image(systemName: isLandscapeSplit ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(isLandscapeSplit ? T3QueuePalette.accentBlue : T3QueuePalette.textPrimary)
                        .frame(width: 36, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isLandscapeSplit ? "Exit Side-by-Side Split" : "Split Review and Thread Side-by-Side")
                .accessibilityIdentifier("revue.topBar.landscapeSplitButton")

                Rectangle()
                    .fill(T3QueuePalette.hairline)
                    .frame(width: 1, height: 18)
            }

            if session.canOpenReview, let revID = session.reviewId {
                Button {
                    onOpenReview(revID)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 14, weight: .medium))
                        if session.commitCount > 0 {
                            Text("\(session.commitCount)")
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                        }
                    }
                    .foregroundStyle(T3QueuePalette.accentBlue)
                    .padding(.horizontal, 11)
                    .frame(height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("revue.session.toolbarReviewButton")

                if session.commitCount > 0 {
                    Rectangle()
                        .fill(T3QueuePalette.hairline)
                        .frame(width: 1, height: 18)

                    Button {
                        showPushSheet = true
                    } label: {
                        Image(systemName: "arrow.up.circle")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(
                                session.isActiveOrQueued
                                    ? T3QueuePalette.textTertiary
                                    : T3QueuePalette.readyGreen
                            )
                            .frame(width: 38, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(session.isActiveOrQueued)
                    .accessibilityIdentifier("revue.session.toolbarPushButton")
                }

                Rectangle()
                    .fill(T3QueuePalette.hairline)
                    .frame(width: 1, height: 18)
            }

            Menu {
                sessionOverflowMenuItems
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .frame(width: 38, height: 36)
                    .contentShape(Rectangle())
            }
        }
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var sessionOverflowMenuItems: some View {
        if session.isQueued {
            Button {
                promoteSessionNow()
            } label: {
                Label("Run Now", systemImage: "play.fill")
            }

            if let onEditQueuedSession {
                Button {
                    onEditQueuedSession(session)
                } label: {
                    Label("Edit Queued Prompt...", systemImage: "pencil")
                }
            }

            if canMoveQueueUp, let onMoveQueueUp {
                Button {
                    onMoveQueueUp()
                } label: {
                    Label("Move Up in Queue", systemImage: "arrow.up")
                }
            }

            if canMoveQueueDown, let onMoveQueueDown {
                Button {
                    onMoveQueueDown()
                } label: {
                    Label("Move Down in Queue", systemImage: "arrow.down")
                }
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
    }

    // MARK: - Timeline ScrollView

    private func timelineScrollView(nonQueued: [WorkSessionTurn], lastNonQueuedID: String?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    inlineStatusStrips

                    if let errorMessage, !errorMessage.isEmpty {
                        sessionErrorBanner(errorMessage)
                    } else if session.status == "failed",
                              let sessErr = session.error,
                              !sessErr.isEmpty,
                              nonQueued.allSatisfy({ ($0.error?.isEmpty ?? true) }) {
                        sessionErrorBanner(sessErr)
                    }

                    if nonQueued.isEmpty && session.isQueued {
                        queuedPendingEmptyCard
                    }

                    ForEach(Array(nonQueued.enumerated()), id: \.element.id) { _, turn in
                        turnThreadBlock(turn: turn, isLast: turn.id == lastNonQueuedID)
                            .id(turn.id)
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("revue.session.timelineBottom")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: nonQueued.count) { _, _ in
                if let lastID = nonQueued.last?.id {
                    withAnimation {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var inlineStatusStrips: some View {
        if session.isQueued {
            queuedStatusStrip
        }

        if session.canOpenReview, let revID = session.reviewId, session.commitCount > 0 {
            commitReadyStrip(reviewId: revID)
        }

        if session.settled {
            HStack(spacing: 8) {
                Image(systemName: "archivebox")
                    .font(.caption)
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Text("This thread is settled.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Spacer()
                Button("Reopen") {
                    toggleSettled()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(T3QueuePalette.accentBlue)
                .disabled(isMutating)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(T3QueuePalette.secondarySurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(T3QueuePalette.border, lineWidth: 1)
            )
        }
    }

    private var queuedStatusStrip: some View {
        let posText = session.queuePosition > 0 ? "#\(session.queuePosition) in queue" : "Queued"
        return HStack(spacing: 8) {
            Image(systemName: "clock.arrow.2.circlepath")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(T3QueuePalette.queuedAmber)

            Text(posText)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(T3QueuePalette.queuedAmber)

            Spacer(minLength: 4)

            if canMoveQueueUp, let onMoveQueueUp {
                Button {
                    onMoveQueueUp()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(
                            (isMutating || isQueueActionBusy) ? T3QueuePalette.textTertiary : T3QueuePalette.textPrimary
                        )
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.08))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(isMutating || isQueueActionBusy)
            }

            if canMoveQueueDown, let onMoveQueueDown {
                Button {
                    onMoveQueueDown()
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(
                            (isMutating || isQueueActionBusy) ? T3QueuePalette.textTertiary : T3QueuePalette.textPrimary
                        )
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.08))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(isMutating || isQueueActionBusy)
            }

            if let onEditQueuedSession {
                Button {
                    onEditQueuedSession(session)
                } label: {
                    Text("Edit")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.08))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isMutating || isQueueActionBusy)
            }

            Button {
                promoteSessionNow()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10))
                    Text("Run Now")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(T3QueuePalette.accentBlue)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isMutating || isQueueActionBusy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(T3QueuePalette.queuedAmber.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(T3QueuePalette.queuedAmber.opacity(0.32), lineWidth: 1)
        )
    }

    private func commitReadyStrip(reviewId: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(T3QueuePalette.readyGreen)

            Text("\(session.commitCount) commit\(session.commitCount == 1 ? "" : "s")")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(T3QueuePalette.textPrimary)

            if let stat = session.diffStat, !stat.isEmpty {
                Text(stat)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                onOpenReview(reviewId)
            } label: {
                HStack(spacing: 4) {
                    Text("Review")
                        .font(.system(size: 12, weight: .semibold))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .bold))
                }
                .foregroundStyle(T3QueuePalette.accentBlue)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(T3QueuePalette.accentBlue.opacity(0.14))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("revue.session.openReviewButton")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(T3QueuePalette.secondarySurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
    }

    private var queuedPendingEmptyCard: some View {
        let queuedBackend = session.nextQueuedTurn?.backend ?? session.backend
        let queuedModel = session.nextQueuedTurn?.model ?? session.model
        let queuedEffort = session.nextQueuedTurn?.effort ?? session.effort
        return VStack(alignment: .leading, spacing: 8) {
            Text(session.primaryPrompt)
                .font(.system(size: 15))
                .foregroundStyle(T3QueuePalette.textPrimary)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(T3QueuePalette.userBubbleSurface)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(T3QueuePalette.border, lineWidth: 1)
                )

            HStack(spacing: 6) {
                T3AgentBackendGlyph(backend: queuedBackend, size: 12)
                Text(
                    WorkSessionQueueHelper.displayTurnAttribution(
                        backend: queuedBackend,
                        model: queuedModel,
                        effort: queuedEffort,
                        in: backendChoices
                    )
                )
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(T3QueuePalette.textSecondary)
                .lineLimit(1)
            }
            .padding(.horizontal, 4)

            Text("Waiting in FIFO queue — will auto-create its workspace and start in order, or tap Run Now above.")
                .font(.system(size: 12.5))
                .foregroundStyle(T3QueuePalette.textSecondary)
                .padding(.horizontal, 4)
        }
    }

    private func sessionErrorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(T3QueuePalette.errorRed)
            Text(message)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(T3QueuePalette.errorRed)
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
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3QueuePalette.errorRed.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Turn Thread Block (Clean Chat Style)

    private func turnThreadBlock(turn: WorkSessionTurn, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // User prompt bubble
            HStack {
                Spacer(minLength: 28)
                Text(turn.prompt)
                    .font(.system(size: 15))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(T3QueuePalette.userBubbleSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(T3QueuePalette.border, lineWidth: 1)
                    )
            }

            // Live progress while running
            if turn.isActivelyRunning {
                runningTurnBlock(turn)
            }

            // Assistant open-canvas Markdown response
            if let resp = turn.response, !resp.isEmpty {
                assistantResponseBlock(turn: turn, response: resp)
            }

            // Error / cancelled block
            if (turn.error?.isEmpty == false) || turn.status == "cancelled" || turn.status == "failed" {
                turnErrorBlock(turn: turn, isLast: isLast)
            }
        }
    }

    private func runningTurnBlock(_ turn: WorkSessionTurn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                ProgressView()
                    .controlSize(.small)
                    .tint(T3QueuePalette.accentBlue)
                Text(turn.latestProgressLine)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineLimit(2)
                Spacer()
                Button {
                    cancelTurn(turn)
                } label: {
                    Text("Stop")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.errorRed)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(T3QueuePalette.errorRed.opacity(0.12))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(busyTurnID != nil)
            }

            if turn.progress.count > 1 {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(turn.progress.suffix(5).enumerated()), id: \.offset) { _, line in
                        Text("› \(line)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                            .lineLimit(2)
                    }
                }
                .padding(.leading, 22)
            }

            HStack(spacing: 5) {
                T3AgentBackendGlyph(backend: turn.backend, size: 11)
                Text(
                    WorkSessionQueueHelper.displayTurnAttribution(
                        backend: turn.backend,
                        model: turn.model,
                        effort: turn.effort,
                        in: backendChoices
                    )
                )
                .font(.system(size: 11))
                .foregroundStyle(T3QueuePalette.textSecondary)
                .lineLimit(1)
            }
            .padding(.leading, 22)
        }
        .padding(.vertical, 4)
    }

    private func assistantResponseBlock(turn: WorkSessionTurn, response: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            MarkdownAnswerView(markdown: response)

            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    T3AgentBackendGlyph(backend: turn.backend, size: 12)
                    Text(
                        WorkSessionQueueHelper.displayTurnAttribution(
                            backend: turn.backend,
                            model: turn.model,
                            effort: turn.effort,
                            in: backendChoices
                        )
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .lineLimit(1)
                }

                if turn.commitCount > 0 || (turn.diffStat?.isEmpty == false) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(T3QueuePalette.readyGreen)
                        if let short = turn.shortHead, !short.isEmpty {
                            Text(short)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(T3QueuePalette.readyGreen)
                        }
                        if let stat = turn.diffStat, !stat.isEmpty {
                            Text(stat)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(T3QueuePalette.textSecondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer()

                Button {
                    UIPasteboard.general.string = response
                    copiedTurnID = turn.id
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if copiedTurnID == turn.id {
                            copiedTurnID = nil
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedTurnID == turn.id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11))
                        Text(copiedTurnID == turn.id ? "Copied" : "Copy")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(T3QueuePalette.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
    }

    private func turnErrorBlock(turn: WorkSessionTurn, isLast: Bool) -> some View {
        let isCancelled = (turn.status == "cancelled")
        let tint = isCancelled ? T3QueuePalette.queuedAmber : T3QueuePalette.errorRed
        let errText = (turn.error?.isEmpty == false)
            ? (turn.error ?? "")
            : (isCancelled ? "Cancelled by user" : "Turn failed")

        return VStack(alignment: .leading, spacing: 8) {
            Text(errText)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(tint)

            if isLast && !turn.isRunning {
                Button {
                    followUpText = turn.prompt
                    isComposerFocused = true
                } label: {
                    Label("Retry Prompt", systemImage: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.08))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.11))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Bottom Dock: Queued Follow-Up Tray + Rounded Composer

    private func bottomDock(queued: [WorkSessionTurn]) -> some View {
        VStack(spacing: 8) {
            if !queued.isEmpty {
                queuedTurnsTray(queued)
            }
            bottomComposerSection(queuedCount: queued.count)
        }
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(T3QueuePalette.canvasBackground)
    }

    private func queuedTurnsTray(_ items: [WorkSessionTurn]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isQueueTrayExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.2.circlepath")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.queuedAmber)
                    Text("Queued")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                    Text("\(items.count)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.queuedAmber)
                    Spacer()
                    Image(systemName: isQueueTrayExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isQueueTrayExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, turn in
                            queuedTurnRow(turn: turn, index: idx, allItems: items)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
                .frame(maxHeight: 200)
            }
        }
        .background(T3QueuePalette.secondarySurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
        .padding(.horizontal, 14)
    }

    private func queuedTurnRow(turn: WorkSessionTurn, index: Int, allItems: [WorkSessionTurn]) -> some View {
        let isEditing = (editingTurnID == turn.id)
        let isBusy = (busyTurnID == turn.id)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("#\(index + 1)")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.queuedAmber)

                T3AgentBackendGlyph(backend: turn.backend, size: 12)

                if !isEditing {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(turn.prompt)
                            .font(.system(size: 12.5))
                            .foregroundStyle(T3QueuePalette.textPrimary)
                            .lineLimit(2)
                        if (turn.model?.isEmpty == false) || (turn.effort?.isEmpty == false) {
                            Text(
                                WorkSessionQueueHelper.displayTurnAttribution(
                                    backend: turn.backend,
                                    model: turn.model,
                                    effort: turn.effort,
                                    in: backendChoices
                                )
                            )
                            .font(.system(size: 10.5))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                            .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer()
                }

                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                } else if !isEditing {
                    queuedTurnRowControls(turn: turn, index: index, allItems: allItems)
                }
            }

            if isEditing {
                queuedTurnInlineEditor(turn)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func queuedTurnRowControls(
        turn: WorkSessionTurn,
        index: Int,
        allItems: [WorkSessionTurn]
    ) -> some View {
        HStack(spacing: 4) {
            if allItems.count > 1 {
                Button {
                    moveQueuedTurn(allItems: allItems, index: index, delta: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(index == 0 || busyTurnID != nil)

                Button {
                    moveQueuedTurn(allItems: allItems, index: index, delta: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(index + 1 >= allItems.count || busyTurnID != nil)
            }

            Button {
                editingTurnID = turn.id
                editingTurnDraftText = turn.prompt
                let turnBackend = turn.backend.isEmpty ? selectedBackend : turn.backend
                let norm = WorkSessionQueueHelper.normalizedSelection(
                    backend: turnBackend,
                    model: turn.model,
                    effort: turn.effort,
                    in: backendChoices
                )
                editingTurnDraftBackend = turnBackend
                editingTurnDraftModel = norm.model
                editingTurnDraftEffort = norm.effort
                errorMessage = nil
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(busyTurnID != nil)

            Button {
                cancelTurn(turn)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(T3QueuePalette.errorRed.opacity(0.9))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(busyTurnID != nil)
        }
    }

    private func queuedTurnInlineEditor(_ turn: WorkSessionTurn) -> some View {
        let trimmedDraft = editingTurnDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Edit queued prompt...", text: $editingTurnDraftText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(T3QueuePalette.secondarySurface)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(T3QueuePalette.queuedAmber.opacity(0.55), lineWidth: 1)
                )

            HStack(spacing: 8) {
                T3AgentModelMenu(
                    backendChoices: backendChoices,
                    selectedBackend: $editingTurnDraftBackend,
                    selectedModel: $editingTurnDraftModel,
                    selectedEffort: $editingTurnDraftEffort,
                    compact: true
                )
                T3AgentEffortMenu(
                    backendChoices: backendChoices,
                    selectedBackend: editingTurnDraftBackend,
                    selectedModel: $editingTurnDraftModel,
                    selectedEffort: $editingTurnDraftEffort,
                    compact: true
                )

                Spacer(minLength: 4)

                Button("Cancel") {
                    editingTurnID = nil
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(T3QueuePalette.textSecondary)

                Button("Save") {
                    saveEditedTurn(turn)
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(T3QueuePalette.accentBlue)
                .disabled(trimmedDraft.isEmpty || busyTurnID != nil)
            }
        }
    }

    private func bottomComposerSection(queuedCount: Int) -> some View {
        let willQueue = session.isActiveOrQueued
        let canSend = !trimmedFollowUp.isEmpty && !isSubmitting

        return VStack(spacing: 8) {
            composerDictationFeedback
            composerContextLine(willQueue: willQueue, queuedCount: queuedCount)
            composerRoundedCard(willQueue: willQueue, canSend: canSend)
        }
    }

    @ViewBuilder
    private var composerDictationFeedback: some View {
        if let status = speech.statusMessage, !status.isEmpty {
            HStack(spacing: 8) {
                if speech.isRecording {
                    composerRecordingMeter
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
    }

    private var composerRecordingMeter: some View {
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

    private func composerContextLine(willQueue: Bool, queuedCount: Int) -> some View {
        HStack(spacing: 8) {
            if willQueue {
                HStack(spacing: 5) {
                    Image(systemName: "clock.arrow.2.circlepath")
                        .font(.system(size: 11))
                    Text("Follow-ups queue in order")
                        .font(.system(size: 12))
                }
                .foregroundStyle(T3QueuePalette.queuedAmber)
            } else {
                HStack(spacing: 5) {
                    Image(systemName: session.isWorktree ? "arrow.triangle.branch" : "folder")
                        .font(.system(size: 11))
                    Text(session.branchDisplayLabel)
                        .font(.system(size: 12))
                        .lineLimit(1)
                }
                .foregroundStyle(T3QueuePalette.textSecondary)
            }

            if queuedCount > 0 {
                Text("+\(queuedCount) queued")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.queuedAmber)
            }

            Spacer(minLength: 4)

            DictationAudioInputPickerMenu(
                style: .t3Inline,
                isDisabled: speech.isRecording || speech.isStarting,
                activeRecordingInputName: speech.activeInputName,
                accessibilityID: "revue.session.audioInputMenu"
            )
            .layoutPriority(-1)
        }
        .padding(.horizontal, 18)
    }

    private func composerRoundedCard(willQueue: Bool, canSend: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(
                willQueue ? "Queue a follow-up..." : "Ask a follow-up or request changes...",
                text: $followUpText,
                axis: .vertical
            )
            .focused($isComposerFocused)
            .lineLimit(1...5)
            .textFieldStyle(.plain)
            .font(.system(size: 15))
            .foregroundStyle(T3QueuePalette.textPrimary)
            .disabled(isSubmitting)
            .accessibilityIdentifier("revue.session.followUpField")

            HStack(spacing: 8) {
                T3AgentModelMenu(
                    backendChoices: backendChoices,
                    selectedBackend: $selectedBackend,
                    selectedModel: $selectedModel,
                    selectedEffort: $selectedEffort,
                    accessibilityID: "revue.session.backendPicker"
                )
                T3AgentEffortMenu(
                    backendChoices: backendChoices,
                    selectedBackend: selectedBackend,
                    selectedModel: $selectedModel,
                    selectedEffort: $selectedEffort,
                    accessibilityID: "revue.session.effortPicker"
                )
                Spacer(minLength: 4)
                composerMicButton
                composerSendButton(willQueue: willQueue, canSend: canSend)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 13)
        .padding(.bottom, 10)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    isComposerFocused ? T3QueuePalette.focusedBorder : T3QueuePalette.border,
                    lineWidth: 1
                )
        )
        .padding(.horizontal, 14)
    }

    private var composerMicButton: some View {
        Button {
            isComposerFocused = false
            speech.toggleRecording(
                api: api,
                contextualStrings: [session.repoName, session.branchDisplayLabel]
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
    }

    private func composerSendButton(willQueue: Bool, canSend: Bool) -> some View {
        Button {
            submitFollowUp()
        } label: {
            Group {
                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: willQueue ? "clock.arrow.2.circlepath" : "arrow.up")
                        .font(.system(size: willQueue ? 13.5 : 15, weight: .bold))
                        .foregroundStyle(
                            canSend
                                ? (willQueue ? Color.black.opacity(0.9) : Color.white)
                                : T3QueuePalette.textTertiary
                        )
                }
            }
            .frame(width: 34, height: 34)
            .background(
                canSend
                    ? (willQueue ? T3QueuePalette.queuedAmber : T3QueuePalette.accentBlue)
                    : Color.white.opacity(0.08)
            )
            .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .accessibilityIdentifier(
            willQueue ? "revue.session.queueTurnButton" : "revue.session.sendTurnButton"
        )
    }

    // MARK: - Sheets & Dialogs

    @ViewBuilder
    private var pushSheetContent: some View {
        if let revID = session.reviewId {
            PushBranchSheetView(
                reviewId: revID,
                repoName: session.repoDisplayName,
                branchName: session.branch ?? "HEAD",
                api: api,
                onPushed: { _ in
                    pollGeneration += 1
                },
                onPullRequestCreated: { _ in
                    pollGeneration += 1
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

    // MARK: - Actions & Polling

    private func reconcilePendingTurnRecovery(with updated: WorkSession) {
        guard let pending = pendingTurnRecovery else { return }
        if pending.sessionId != updated.id {
            pendingTurnRecovery = nil
            return
        }
        guard updated.turns.count > pending.baseTurnCount,
              updated.turns.dropFirst(pending.baseTurnCount).contains(where: {
                  $0.prompt.trimmingCharacters(in: .whitespacesAndNewlines) == pending.prompt
              }) else {
            return
        }
        pendingTurnRecovery = nil
        errorMessage = nil
        if trimmedFollowUp == pending.prompt {
            followUpText = ""
        }
    }

    private func applyUpdated(_ updated: WorkSession) {
        session = updated
        onSessionChanged(updated)
        reconcilePendingTurnRecovery(with: updated)
    }

    private func submitFollowUp() {
        let prompt = trimmedFollowUp
        guard !prompt.isEmpty else { return }
        speech.stopRecording()
        isComposerFocused = false
        isSubmitting = true
        errorMessage = nil
        pendingTurnRecovery = nil
        let sid = session.id
        let backend = selectedBackend
        let modelAndEffort = WorkSessionQueueHelper.requestModelAndEffort(
            backend: backend,
            model: selectedModel,
            effort: selectedEffort,
            in: backendChoices
        )
        let model = modelAndEffort.model
        let effort = modelAndEffort.effort
        let previousTurnCount = session.turns.count
        Task {
            defer { isSubmitting = false }
            do {
                let updated = try await RevueBackgroundTask.run(name: "RevueSessionFollowUp") {
                    try await api.addWorkSessionTurn(
                        sessionId: sid,
                        prompt: prompt,
                        backend: backend,
                        model: model,
                        effort: effort
                    )
                }
                followUpText = ""
                applyUpdated(updated)
                pollGeneration += 1
            } catch {
                if let latest = try? await api.getWorkSession(sessionId: sid),
                   latest.turns.count > previousTurnCount,
                   latest.turns.dropFirst(previousTurnCount).contains(where: {
                       $0.prompt.trimmingCharacters(in: .whitespacesAndNewlines) == prompt
                   }) {
                    followUpText = ""
                    applyUpdated(latest)
                    pollGeneration += 1
                } else {
                    pendingTurnRecovery = PendingTurnRecovery(
                        sessionId: sid,
                        baseTurnCount: previousTurnCount,
                        prompt: prompt
                    )
                    errorMessage = error.localizedDescription
                }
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
        let norm = WorkSessionQueueHelper.normalizedSelection(
            backend: backend,
            model: editingTurnDraftModel,
            effort: editingTurnDraftEffort,
            in: backendChoices
        )
        // Send explicit "" when clearing model/effort so PATCH resets prior overrides on revued.
        let model: String? = norm.model
        let effort: String? = norm.effort
        Task {
            defer { busyTurnID = nil }
            do {
                let updated = try await api.updateQueuedWorkSessionTurn(
                    sessionId: sid,
                    turnId: tid,
                    prompt: trimmed,
                    backend: backend,
                    model: model,
                    effort: effort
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
                if !embeddedInSplitView {
                    dismiss()
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func syncAndPollSession() async {
        let sid = session.id
        let currentGen = appLifecycle.foregroundGeneration
        if currentGen != lastFlushedForegroundGeneration {
            lastFlushedForegroundGeneration = currentGen
            await RevueAPIClient.flushIdleConnections()
            guard !Task.isCancelled, appLifecycle.isForeground else { return }
        }

        var consecutiveFailures = 0
        let initialRetryDelaysNs: [UInt64] = [350_000_000, 900_000_000, 1_800_000_000]
        for attempt in 0...initialRetryDelaysNs.count {
            guard !Task.isCancelled, appLifecycle.isForeground else { return }
            do {
                let fresh = try await api.getWorkSession(sessionId: sid)
                guard !Task.isCancelled else { return }
                consecutiveFailures = 0
                if fresh != session {
                    applyUpdated(fresh)
                }
                break
            } catch {
                if error.localizedDescription.contains("HTTP 404") {
                    errorMessage = "This session was deleted."
                    return
                }
                consecutiveFailures += 1
                guard !Task.isCancelled, appLifecycle.isForeground else { return }
                if attempt < initialRetryDelaysNs.count {
                    try? await Task.sleep(nanoseconds: initialRetryDelaysNs[attempt])
                }
            }
        }
        while !Task.isCancelled {
            guard appLifecycle.isForeground else { return }
            let shouldKeepPolling = session.isActivelyRunning || (session.isQueued && !isQueuePaused)
            guard shouldKeepPolling else { return }
            let baseNs: UInt64 = session.isActivelyRunning ? 1_200_000_000 : 2_500_000_000
            let delayNs = PollBackoffPolicy.delayNanoseconds(
                baseNs: baseNs,
                consecutiveFailures: consecutiveFailures,
                maxNs: 15_000_000_000
            )
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, appLifecycle.isForeground else { return }
            do {
                let fresh = try await api.getWorkSession(sessionId: sid)
                guard !Task.isCancelled else { return }
                consecutiveFailures = 0
                if fresh != session {
                    applyUpdated(fresh)
                }
            } catch {
                if error.localizedDescription.contains("HTTP 404") {
                    errorMessage = "This session was deleted."
                    return
                }
                consecutiveFailures += 1
            }
        }
    }
}
