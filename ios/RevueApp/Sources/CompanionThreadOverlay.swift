import RevueCore
import SwiftUI
import UIKit

/// Reusable compact top-bar button for toggling the Option 1 Companion Thread Drawer / Split Pane
/// from Reviews Overview, Files Overview, and File Reader top bars.
@MainActor
struct T3CompanionThreadToggleButton: View {
    let companionMode: CompanionThreadMode
    let badgeCount: Int
    let hasLinkedThread: Bool
    let hasUnsentDraft: Bool
    let onTap: @MainActor () -> Void
    var onOpenFullThreads: (@MainActor () -> Void)? = nil
    var onNewThread: (@MainActor () -> Void)? = nil

    private var isOpen: Bool {
        companionMode.isExpandedSurface
    }

    private var isMinimized: Bool {
        companionMode == .minimized
    }

    private var showAccentDot: Bool {
        badgeCount == 0 && (hasLinkedThread || hasUnsentDraft || isMinimized)
    }

    var body: some View {
        let button = Button {
            onTap()
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: isOpen
                    ? "bubble.left.and.text.bubble.right.fill"
                    : "bubble.left.and.text.bubble.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(
                        (isOpen || hasLinkedThread || badgeCount > 0)
                            ? T3QueuePalette.accentBlue
                            : T3QueuePalette.textPrimary
                    )

                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.black.opacity(0.92))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(T3QueuePalette.accentBlue)
                        .clipShape(Capsule())
                } else if showAccentDot {
                    Circle()
                        .fill(hasUnsentDraft ? T3QueuePalette.queuedAmber : T3QueuePalette.accentBlue)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, (badgeCount > 0 || showAccentDot) ? 9 : 0)
            .frame(minWidth: 34, minHeight: 34)
            .background(
                isOpen
                    ? T3QueuePalette.accentBlue.opacity(0.18)
                    : T3QueuePalette.elevatedSurface
            )
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(
                        isOpen
                            ? T3QueuePalette.accentBlue.opacity(0.45)
                            : T3QueuePalette.border,
                        lineWidth: 1
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isOpen ? "Hide Thread Drawer" : "Open Thread Drawer")
        .accessibilityIdentifier("revue.topBar.companionThreadButton")

        if onOpenFullThreads != nil || onNewThread != nil {
            button.contextMenu {
                Button {
                    onTap()
                } label: {
                    Label(
                        isOpen ? "Hide Thread Drawer" : "Show Thread Drawer",
                        systemImage: isOpen ? "chevron.down.circle" : "rectangle.righthalf.inset.filled"
                    )
                }
                if let onNewThread {
                    Button {
                        onNewThread()
                    } label: {
                        Label("New Thread Here", systemImage: "square.and.pencil")
                    }
                }
                if let onOpenFullThreads {
                    Button {
                        onOpenFullThreads()
                    } label: {
                        Label("Open Full Threads", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                }
            }
        } else {
            button
        }
    }
}

/// Hosts the Code workspace (`Reviews` / `Files`) with an always-available Option 1
/// Companion Thread surface:
/// - **Landscape / wide (`>= 900 pt`)**: Resizable side-by-side Split Pane alongside live code.
/// - **Portrait (`< 900 pt`)**: Draggable bottom Split Sheet (`.half` keeps top ~45% of code
///   live and scrollable; `.expanded` gives near-full reading height; `.minimized` collapses
///   to an unobtrusive floating pill above the bottom toolbar).
/// - **Right-edge swipe**: Pulls the Companion Thread open from anywhere in Code without
///   interfering with left-edge Sidebar or Navigator swipes.
///
/// Structural identity of `codeContent` is strictly invariant across all modes and rotations,
/// so `ReviewShellViewController` never remounts or loses scroll/dive/peek state.
@MainActor
struct CompanionThreadHost<CodeContent: View>: View {
    @ObservedObject var store: WorkQueueStore
    @Binding var mode: CompanionThreadMode
    @Binding var preferredSplitWidth: CGFloat?
    let isCodeTabActive: Bool
    let isCodeSidebarVisible: Bool
    let isReviewReaderVisible: Bool
    let activeReviewContext: ReviewContextSnapshot?
    let onOpenFullThreads: @MainActor () -> Void
    let onOpenReviewById: @MainActor (String) -> Void
    let onSplitOpened: @MainActor () -> Void
    let codeContent: CodeContent

    @Environment(\.scenePhase) private var scenePhase

    @State private var sheetDragTranslationY: CGFloat = 0
    @State private var isDraggingSheet: Bool = false
    @State private var splitDividerStartWidth: CGFloat? = nil
    @State private var lastContainerWidth: CGFloat = 0

    // Sheets for New Thread & queued edits directly inside Companion Drawer
    @State private var showRepoPickerSheet: Bool = false
    @State private var showBranchOptionsSheet: Bool = false
    @State private var editingQueuedSession: WorkSession? = nil

    init(
        store: WorkQueueStore,
        mode: Binding<CompanionThreadMode>,
        preferredSplitWidth: Binding<CGFloat?>,
        isCodeTabActive: Bool,
        isCodeSidebarVisible: Bool,
        isReviewReaderVisible: Bool,
        activeReviewContext: ReviewContextSnapshot?,
        onOpenFullThreads: @escaping @MainActor () -> Void,
        onOpenReviewById: @escaping @MainActor (String) -> Void,
        onSplitOpened: @escaping @MainActor () -> Void,
        @ViewBuilder codeContent: @MainActor () -> CodeContent
    ) {
        self.store = store
        _mode = mode
        _preferredSplitWidth = preferredSplitWidth
        self.isCodeTabActive = isCodeTabActive
        self.isCodeSidebarVisible = isCodeSidebarVisible
        self.isReviewReaderVisible = isReviewReaderVisible
        self.activeReviewContext = activeReviewContext
        self.onOpenFullThreads = onOpenFullThreads
        self.onOpenReviewById = onOpenReviewById
        self.onSplitOpened = onSplitOpened
        self.codeContent = codeContent()
    }

    var body: some View {
        GeometryReader { geo in
            let totalWidth = geo.size.width
            let totalHeight = geo.size.height
            let canSplit = CompanionThreadLayout.isSplitLayout(forWidth: Double(totalWidth))
            let isSplitActive = isCodeTabActive && canSplit && mode == .split
            let isPortraitSheetActive = isCodeTabActive && !canSplit && mode.isOverlaySheet
            let isMiniPillActive = isCodeTabActive && mode == .minimized
            let splitWidth = CGFloat(
                CompanionThreadLayout.splitPaneWidth(
                    forTotalWidth: Double(totalWidth),
                    preferredWidth: preferredSplitWidth.map { Double($0) }
                )
            )

            ZStack(alignment: .bottom) {
                HStack(spacing: 0) {
                    codeContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea(.keyboard, edges: isPortraitSheetActive ? .bottom : [])

                    if isSplitActive {
                        splitResizeDivider(totalWidth: totalWidth, currentWidth: splitWidth)

                        companionPanel(
                            isSplit: true,
                            containerHeight: totalHeight
                        )
                        .frame(width: splitWidth)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isPortraitSheetActive {
                    if mode == .expanded {
                        Color.black.opacity(0.32)
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    mode = .half
                                }
                            }
                            .transition(.opacity)
                    }

                    let baseH = CGFloat(
                        CompanionThreadLayout.sheetHeight(
                            forContainerHeight: Double(totalHeight),
                            mode: mode
                        )
                    )
                    let activeHeight: CGFloat = isDraggingSheet
                        ? CGFloat(
                            CompanionThreadLayout.clampedInteractiveSheetHeight(
                                baseHeight: Double(baseH),
                                dragTranslationY: Double(sheetDragTranslationY),
                                containerHeight: Double(totalHeight)
                            )
                        )
                        : baseH

                    companionPanel(
                        isSplit: false,
                        containerHeight: totalHeight
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: activeHeight)
                    .clipShape(
                        UnevenRoundedRectangle(
                            topLeadingRadius: 20,
                            bottomLeadingRadius: 0,
                            bottomTrailingRadius: 0,
                            topTrailingRadius: 20,
                            style: .continuous
                        )
                    )
                    .background {
                        UnevenRoundedRectangle(
                            topLeadingRadius: 20,
                            bottomLeadingRadius: 0,
                            bottomTrailingRadius: 0,
                            topTrailingRadius: 20,
                            style: .continuous
                        )
                        .fill(T3QueuePalette.canvasBackground)
                        .ignoresSafeArea(.container, edges: .bottom)
                    }
                    .overlay(alignment: .top) {
                        UnevenRoundedRectangle(
                            topLeadingRadius: 20,
                            bottomLeadingRadius: 0,
                            bottomTrailingRadius: 0,
                            topTrailingRadius: 20,
                            style: .continuous
                        )
                        .stroke(T3QueuePalette.border, lineWidth: 1)
                        .ignoresSafeArea(.container, edges: .bottom)
                        .allowsHitTesting(false)
                    }
                    .shadow(color: Color.black.opacity(0.55), radius: 22, x: 0, y: -6)
                    .transition(.move(edge: .bottom))
                }

                if isMiniPillActive {
                    HStack {
                        Spacer(minLength: 0)
                        companionMiniPill(containerWidth: totalWidth)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, isReviewReaderVisible ? 64 : 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RightEdgeSwipeOpenBridge(
                    isEnabled: isCodeTabActive && !isCodeSidebarVisible && !mode.isExpandedSurface,
                    onEdgeOpen: {
                        openDrawerForWidth(totalWidth)
                    }
                )
                .ignoresSafeArea()
            )
            .animation(.spring(response: 0.28, dampingFraction: 0.88), value: mode)
            .onAppear {
                lastContainerWidth = totalWidth
            }
            .onChange(of: totalWidth) { _, newWidth in
                lastContainerWidth = newWidth
                let adapted = CompanionThreadLayout.resolveModeForWidthChange(
                    currentMode: mode,
                    newWidth: Double(newWidth)
                )
                if adapted != mode {
                    mode = adapted
                }
            }
            .onChange(of: mode) { oldMode, newMode in
                if newMode == .split && oldMode != .split {
                    onSplitOpened()
                }
                if oldMode.isExpandedSurface && !newMode.isExpandedSurface {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder),
                        to: nil,
                        from: nil,
                        for: nil
                    )
                }
                if !newMode.isOverlaySheet {
                    isDraggingSheet = false
                    sheetDragTranslationY = 0
                }
            }
        }
        .sheet(isPresented: $showRepoPickerSheet) {
            T3RepoPickerSheet(
                repos: store.repos,
                isLoading: store.isLoadingRepos,
                selectedRepoPath: store.draftSelectedRepo?.path,
                onSelect: { repo in
                    store.selectDraftRepo(repo)
                },
                onRefresh: {
                    Task { await store.loadReposOnly() }
                }
            )
        }
        .sheet(isPresented: $showBranchOptionsSheet) {
            T3BranchOptionsSheet(
                repo: store.draftSelectedRepo,
                availableRefs: store.draftAvailableRefs,
                isLoadingRefs: store.isLoadingDraftRefs,
                promptSeed: store.draftPromptText,
                workspaceMode: $store.draftWorkspaceMode,
                selectedBaseRef: $store.draftSelectedBaseRef,
                branchName: $store.draftBranchName,
                titleText: $store.draftTitleText
            )
        }
        .sheet(item: $editingQueuedSession) { sess in
            T3QueuedSessionEditSheet(
                session: sess,
                availableBackends: store.availableBackends
            ) { title, prompt, branch, backend, model, effort in
                await store.saveEditedQueuedSession(
                    sess,
                    title: title,
                    prompt: prompt,
                    branch: branch,
                    backend: backend,
                    model: model,
                    effort: effort
                )
            }
        }
        .task(id: "\(store.serverURL):\(isCodeTabActive && mode.isExpandedSurface && scenePhase == .active)") {
            guard isCodeTabActive && mode.isExpandedSurface && scenePhase == .active else { return }
            await store.refreshAll(silent: store.hasLoadedInitialData)
        }
    }

    // MARK: - Open / Dismiss Helpers

    private func openDrawerForWidth(_ width: CGFloat) {
        let targetWidth = width > 0 ? width : lastContainerWidth
        if !mode.isPresented {
            store.selectForCompanionOpen(activeReview: activeReviewContext)
        }
        let nextMode = CompanionThreadLayout.defaultOpenMode(forWidth: Double(targetWidth))
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            mode = nextMode
        }
    }

    // MARK: - Landscape Resizable Divider

    private func splitResizeDivider(totalWidth: CGFloat, currentWidth: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(width: 1)
                .ignoresSafeArea()

            Capsule()
                .fill(Color.white.opacity(0.22))
                .frame(width: 3.5, height: 34)
        }
        .frame(width: 14)
        .frame(maxHeight: .infinity)
        .background(T3QueuePalette.canvasBackground)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    if splitDividerStartWidth == nil {
                        splitDividerStartWidth = currentWidth
                    }
                    let start = splitDividerStartWidth ?? currentWidth
                    let proposed = Double(start - value.translation.width)
                    let clamped = CompanionThreadLayout.splitPaneWidth(
                        forTotalWidth: Double(totalWidth),
                        preferredWidth: proposed
                    )
                    preferredSplitWidth = CGFloat(clamped)
                }
                .onEnded { _ in
                    splitDividerStartWidth = nil
                }
        )
        .accessibilityLabel("Resize Thread Split Pane")
    }

    // MARK: - Companion Panel

    private func companionPanel(isSplit: Bool, containerHeight: CGFloat) -> some View {
        let linkedSessions = store.linkedSessions(for: activeReviewContext)
        let preferredLinked = linkedSessions.first
        let activeSession = store.selectedSession
        let isShowingLinked = activeSession != nil
            && linkedSessions.contains(where: { $0.id == activeSession?.id })
        let shouldShowLinkedBanner: Bool = {
            guard let linked = preferredLinked else { return false }
            if let activeSession, activeSession.id == linked.id {
                return false
            }
            return true
        }()

        return VStack(spacing: 0) {
            companionHeader(
                isSplit: isSplit,
                containerHeight: containerHeight,
                linkedSessions: linkedSessions,
                isShowingLinked: isShowingLinked
            )

            if shouldShowLinkedBanner, let linked = preferredLinked {
                linkedThreadHintStrip(linked: linked)
            }

            if let activeSession {
                companionDetailBody(for: activeSession)
            } else {
                companionNewThreadBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3QueuePalette.canvasBackground)
        .accessibilityIdentifier("revue.companion.panel")
    }

    @ViewBuilder
    private func companionHeader(
        isSplit: Bool,
        containerHeight: CGFloat,
        linkedSessions: [WorkSession],
        isShowingLinked: Bool
    ) -> some View {
        let activeSession = store.selectedSession
        let linkedIDs = Set(linkedSessions.map(\.id))
        let recentSessions = store.recentSessionsForSwitcher(excludingLinked: linkedIDs, limit: 12)
        let activeReviewID = activeReviewContext?.reviewId

        VStack(spacing: 0) {
            if !isSplit {
                HStack {
                    Spacer(minLength: 0)
                    Capsule()
                        .fill(Color.white.opacity(0.30))
                        .frame(width: 40, height: 4.5)
                    Spacer(minLength: 0)
                }
                .padding(.top, 8)
                .padding(.bottom, 6)
                .contentShape(Rectangle())
                .gesture(sheetDragGesture(containerHeight: containerHeight, minimumDistance: 4))
            }

            HStack(spacing: 8) {
                Menu {
                    if !linkedSessions.isEmpty {
                        Section("Linked to This Review") {
                            ForEach(linkedSessions) { sess in
                                threadSwitcherMenuItem(sess, isLinked: true, activeReviewID: activeReviewID)
                            }
                        }
                    }

                    if !recentSessions.isEmpty {
                        Section(linkedSessions.isEmpty ? "Threads" : "Other Threads") {
                            ForEach(recentSessions) { sess in
                                threadSwitcherMenuItem(sess, isLinked: false, activeReviewID: activeReviewID)
                            }
                        }
                    }

                    Divider()

                    Button {
                        store.prepareNewThread(for: activeReviewContext)
                    } label: {
                        let repoSuffix = activeReviewContext.map { " (\($0.repoName))" } ?? ""
                        if store.selection == .newThread {
                            Label("New Thread\(repoSuffix)", systemImage: "checkmark")
                        } else {
                            Label("New Thread\(repoSuffix)", systemImage: "square.and.pencil")
                        }
                    }

                    Button {
                        onOpenFullThreads()
                    } label: {
                        Label("Open Full Threads", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                } label: {
                    HStack(spacing: 7) {
                        if let activeSession {
                            if activeSession.isActivelyRunning {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(T3QueuePalette.accentBlue)
                                    .frame(width: 18, height: 18)
                            } else {
                                T3RepoMonogramBadge(
                                    name: activeSession.repoDisplayName,
                                    colorKey: activeSession.repoPath,
                                    size: 19
                                )
                            }

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Text(activeSession.title)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(T3QueuePalette.textPrimary)
                                        .lineLimit(1)

                                    if isShowingLinked {
                                        Image(systemName: "link")
                                            .font(.system(size: 9.5, weight: .bold))
                                            .foregroundStyle(T3QueuePalette.accentBlue)
                                    }
                                }

                                Text("\(activeSession.repoDisplayName) · \(activeSession.branchDisplayLabel)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(T3QueuePalette.textSecondary)
                                    .lineLimit(1)
                            }
                        } else {
                            T3RepoMonogramBadge(
                                name: store.draftSelectedRepo?.displayName ?? "Revue",
                                colorKey: store.draftSelectedRepo?.path ?? "new-thread",
                                size: 19
                            )

                            VStack(alignment: .leading, spacing: 1) {
                                Text("New thread")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(T3QueuePalette.textPrimary)
                                    .lineLimit(1)

                                Text(store.draftSelectedRepo?.displayName ?? "Choose repository")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(T3QueuePalette.textSecondary)
                                    .lineLimit(1)
                            }
                        }

                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(T3QueuePalette.textTertiary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(T3QueuePalette.elevatedSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(T3QueuePalette.border, lineWidth: 1)
                    )
                }
                .accessibilityIdentifier("revue.companion.threadPicker")

                Spacer(minLength: 4)

                // If the active thread has commits for a *different* review than what's open behind us,
                // offer a 1-tap button to switch the code pane straight to this thread's diff.
                if let activeSession,
                   activeSession.canOpenReview,
                   let revID = activeSession.reviewId,
                   revID != activeReviewContext?.reviewId {
                    Button {
                        onOpenReviewById(revID)
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 12, weight: .semibold))
                            if activeSession.commitCount > 0 {
                                Text("\(activeSession.commitCount)")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                            }
                        }
                        .foregroundStyle(T3QueuePalette.accentBlue)
                        .padding(.horizontal, 8)
                        .frame(height: 30)
                        .background(T3QueuePalette.accentBlue.opacity(0.14))
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .stroke(T3QueuePalette.accentBlue.opacity(0.35), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open Thread's Branch in Review")
                    .accessibilityIdentifier("revue.companion.openLinkedReviewButton")
                }

                if isSplit {
                    T3CircleIconButton(
                        systemImage: "arrow.up.left.and.arrow.down.right",
                        size: 30
                    ) {
                        onOpenFullThreads()
                    }
                    .accessibilityLabel("Expand to Full Threads")
                    .accessibilityIdentifier("revue.companion.expandFullButton")
                } else {
                    T3CircleIconButton(
                        systemImage: mode == .expanded
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right",
                        size: 30
                    ) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            mode = (mode == .expanded) ? .half : .expanded
                        }
                    }
                    .accessibilityLabel(mode == .expanded ? "Half-Height Sheet" : "Expand Sheet")
                    .accessibilityIdentifier("revue.companion.detentButton")
                }

                T3CircleIconButton(
                    systemImage: isSplit ? "minus" : "chevron.down",
                    size: 30
                ) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        mode = .minimized
                    }
                }
                .accessibilityLabel("Minimize Thread to Floating Pill")
                .accessibilityIdentifier("revue.companion.minimizeButton")

                T3CircleIconButton(
                    systemImage: "xmark",
                    size: 30
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        mode = .hidden
                    }
                }
                .accessibilityLabel("Close Thread Drawer")
                .accessibilityIdentifier("revue.companion.closeButton")
            }
            .padding(.horizontal, 12)
            .padding(.top, isSplit ? 10 : 2)
            .padding(.bottom, 8)
            .contentShape(Rectangle())
            .gesture(
                sheetDragGesture(containerHeight: containerHeight, minimumDistance: 12),
                including: isSplit ? .subviews : .all
            )
        }
        .background {
            T3QueuePalette.sidebarBackground.opacity(0.92)
                .ignoresSafeArea(.container, edges: isSplit ? .top : [])
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private func sheetDragGesture(containerHeight: CGFloat, minimumDistance: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: minimumDistance)
            .onChanged { value in
                isDraggingSheet = true
                sheetDragTranslationY = value.translation.height
            }
            .onEnded { value in
                let velocityY = value.velocity.height
                let next = CompanionThreadLayout.resolveSheetDragEnd(
                    currentMode: mode,
                    dragTranslationY: Double(value.translation.height),
                    velocityY: Double(velocityY),
                    containerHeight: Double(containerHeight)
                )
                isDraggingSheet = false
                sheetDragTranslationY = 0
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    mode = next
                }
            }
    }

    private func threadSwitcherMenuItem(
        _ sess: WorkSession,
        isLinked: Bool,
        activeReviewID: String?
    ) -> some View {
        let isSelected = (store.selection == .session(sess.id))
        let statusTag: String = {
            if sess.isActivelyRunning { return "Running" }
            if sess.isQueued { return "Queued" }
            if sess.commitCount > 0 { return "\(sess.commitCount)c" }
            return sess.settled ? "Settled" : "Ready"
        }()
        let labelText = "\(sess.title) · \(sess.repoDisplayName) (\(statusTag))"
        return Button {
            store.selectManually(.session(sess.id), forReviewID: activeReviewID ?? "__none__")
        } label: {
            if isSelected {
                Label(labelText, systemImage: "checkmark")
            } else if isLinked {
                Label(labelText, systemImage: "link")
            } else {
                Text(labelText)
            }
        }
    }

    private func linkedThreadHintStrip(linked: WorkSession) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "link")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(T3QueuePalette.accentBlue)

            Text("Linked thread: \(linked.title)")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(T3QueuePalette.textSecondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                store.selectManually(
                    .session(linked.id),
                    forReviewID: activeReviewContext?.reviewId ?? "__none__"
                )
            } label: {
                Text("Switch")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.accentBlue)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(T3QueuePalette.accentBlue.opacity(0.15))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("revue.companion.switchLinkedButton")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(T3QueuePalette.accentBlue.opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private var companionNewThreadBody: some View {
        T3NewThreadPane(
            api: store.api,
            serverURL: store.serverURL,
            repos: store.repos,
            isLoadingRepos: store.isLoadingRepos,
            availableBackends: store.availableBackends,
            queuePaused: store.queuePaused,
            activeCount: store.totalRunningCount,
            queuedCount: store.totalQueuedCount,
            isSidebarVisible: false,
            isCompanionMode: true,
            isVisibleInTab: isCodeTabActive && mode.isExpandedSurface,
            queueBadgeCount: store.activeBadgeCount,
            selectedRepo: $store.draftSelectedRepo,
            workspaceMode: $store.draftWorkspaceMode,
            availableRefs: $store.draftAvailableRefs,
            selectedBaseRef: $store.draftSelectedBaseRef,
            isLoadingRefs: $store.isLoadingDraftRefs,
            branchName: $store.draftBranchName,
            titleText: $store.draftTitleText,
            promptText: $store.draftPromptText,
            selectedBackend: $store.draftBackend,
            selectedModel: $store.draftModel,
            selectedEffort: $store.draftEffort,
            startMode: $store.draftStartMode,
            isSubmitting: store.isSubmittingDraft,
            submitError: store.draftSubmitError,
            onToggleSidebar: {},
            onSelectWorkspaceTab: nil,
            onDockOverCode: nil,
            onModelSelectionChanged: { backend, model, effort in
                store.persistDraftModelSelection(backend: backend, model: model, effort: effort)
            },
            onOpenRepoPicker: {
                showRepoPickerSheet = true
            },
            onOpenBranchOptions: {
                showBranchOptionsSheet = true
            },
            onRefreshRepos: {
                Task { await store.refreshAll(forceRefreshBackends: true) }
            },
            onSubmit: {
                store.submitNewThread()
            }
        )
    }

    private func companionDetailBody(for sess: WorkSession) -> some View {
        let queueIdx = store.allOrderedQueuedSessions.firstIndex(where: { $0.id == sess.id })
        let canUp = (queueIdx ?? 0) > 0
        let canDown: Bool = {
            guard let queueIdx else { return false }
            return queueIdx + 1 < store.allOrderedQueuedSessions.count
        }()

        let moveUpHandler: (@MainActor () -> Void)?
        if let queueIdx, canUp {
            let snapshot = store.allOrderedQueuedSessions
            moveUpHandler = {
                store.moveQueuedSession(allQueued: snapshot, index: queueIdx, delta: -1)
            }
        } else {
            moveUpHandler = nil
        }

        let moveDownHandler: (@MainActor () -> Void)?
        if let queueIdx, canDown {
            let snapshot = store.allOrderedQueuedSessions
            moveDownHandler = {
                store.moveQueuedSession(allQueued: snapshot, index: queueIdx, delta: 1)
            }
        } else {
            moveDownHandler = nil
        }

        return WorkSessionDetailView(
            initialSession: sess,
            syncedSession: sess,
            api: store.api,
            availableBackends: store.availableBackends,
            followUpText: $store[followUpDraft: sess.id],
            embeddedInSplitView: true,
            isCompanionMode: true,
            isSidebarVisible: false,
            isVisibleInTab: isCodeTabActive && mode.isExpandedSurface,
            queueBadgeCount: store.activeBadgeCount,
            isQueuePaused: store.queuePaused,
            isQueueActionBusy: store.busySessionID != nil,
            canMoveQueueUp: canUp,
            canMoveQueueDown: canDown,
            onToggleSidebar: nil,
            onSelectWorkspaceTab: nil,
            onDockOverCode: nil,
            onMoveQueueUp: moveUpHandler,
            onMoveQueueDown: moveDownHandler,
            onEditQueuedSession: { target in
                editingQueuedSession = target
            },
            onSessionChanged: { updated in
                store.upsertSession(updated)
            },
            onSessionDeleted: { deletedID in
                store.handleSessionDeleted(deletedID)
            },
            onOpenReview: { reviewID in
                onOpenReviewById(reviewID)
            }
        )
        .id(sess.id)
    }

    // MARK: - Floating Mini-Pill (Minimized State)

    private func companionMiniPill(containerWidth: CGFloat) -> some View {
        let activeSession = store.selectedSession
        let hasDraft = store.hasUnsentDraftForCurrentSelection
        let title: String = {
            if let activeSession {
                return activeSession.title
            }
            if !store.trimmedDraftPrompt.isEmpty {
                return "Draft: \(store.trimmedDraftPrompt)"
            }
            if let repo = store.draftSelectedRepo {
                return "New thread · \(repo.displayName)"
            }
            return "Threads"
        }()

        return HStack(spacing: 0) {
            Button {
                let nextMode = CompanionThreadLayout.defaultOpenMode(forWidth: Double(containerWidth))
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    mode = nextMode
                }
            } label: {
                HStack(spacing: 7) {
                    if let activeSession, activeSession.isActivelyRunning {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(T3QueuePalette.accentBlue)
                            .frame(width: 16, height: 16)
                    } else if hasDraft {
                        Circle()
                            .fill(T3QueuePalette.queuedAmber)
                            .frame(width: 7, height: 7)
                    } else if let activeSession {
                        T3RepoMonogramBadge(
                            name: activeSession.repoDisplayName,
                            colorKey: activeSession.repoPath,
                            size: 18
                        )
                    } else {
                        Image(systemName: "bubble.left.and.text.bubble.right.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(T3QueuePalette.accentBlue)
                    }

                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .lineLimit(1)
                        .frame(maxWidth: 195, alignment: .leading)

                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                }
                .padding(.leading, 12)
                .padding(.trailing, 8)
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Restore Thread Drawer")
            .accessibilityIdentifier("revue.companion.miniPill")

            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(width: 1, height: 18)

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    mode = .hidden
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .frame(width: 34, height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Thread Pill")
            .accessibilityIdentifier("revue.companion.miniPillClose")
        }
        .background(T3QueuePalette.elevatedSurface.opacity(0.96))
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(
                    hasDraft
                        ? T3QueuePalette.queuedAmber.opacity(0.45)
                        : T3QueuePalette.accentBlue.opacity(0.40),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(0.45), radius: 14, x: 0, y: 4)
    }
}

// MARK: - UIKit Right-Edge Swipe-to-Open Bridge

@MainActor
private struct RightEdgeSwipeOpenBridge: UIViewRepresentable {
    let isEnabled: Bool
    let onEdgeOpen: @MainActor () -> Void

    func makeUIView(context: Context) -> RightEdgeSwipeAnchorView {
        let view = RightEdgeSwipeAnchorView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        sync(view)
        return view
    }

    func updateUIView(_ uiView: RightEdgeSwipeAnchorView, context: Context) {
        sync(uiView)
    }

    static func dismantleUIView(_ uiView: RightEdgeSwipeAnchorView, coordinator: ()) {
        uiView.detachGesture()
    }

    private func sync(_ view: RightEdgeSwipeAnchorView) {
        view.isEdgeOpenEnabled = isEnabled
        view.onEdgeOpen = onEdgeOpen
        view.attachGestureIfNeeded()
        view.syncEnabledState()
    }
}

@MainActor
private final class RightEdgeSwipeAnchorView: UIView {
    var isEdgeOpenEnabled: Bool = false
    var onEdgeOpen: (@MainActor () -> Void)?

    private weak var attachedHostView: UIView?
    private var gestureDelegate: RightEdgeSwipeDelegate?
    fileprivate weak var lastEdgeTouchView: UIView?
    fileprivate let rightEdgeGesture: UIScreenEdgePanGestureRecognizer

    override init(frame: CGRect) {
        rightEdgeGesture = UIScreenEdgePanGestureRecognizer()
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false

        let delegate = RightEdgeSwipeDelegate(anchorView: self)
        gestureDelegate = delegate

        rightEdgeGesture.addTarget(self, action: #selector(handleRightEdgePan(_:)))
        rightEdgeGesture.edges = .right
        rightEdgeGesture.cancelsTouchesInView = true
        rightEdgeGesture.delaysTouchesBegan = false
        rightEdgeGesture.delegate = delegate
        rightEdgeGesture.isEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        attachGestureIfNeeded()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detachGesture()
        } else {
            attachGestureIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if attachedHostView == nil, window != nil {
            attachGestureIfNeeded()
        }
    }

    func attachGestureIfNeeded() {
        guard window != nil else { return }
        guard let targetHost = findHostView() else { return }
        if attachedHostView === targetHost {
            syncEnabledState()
            return
        }
        detachGesture()
        targetHost.addGestureRecognizer(rightEdgeGesture)
        attachedHostView = targetHost
        syncEnabledState()
    }

    func detachGesture() {
        lastEdgeTouchView = nil
        if let host = attachedHostView {
            host.removeGestureRecognizer(rightEdgeGesture)
        }
        attachedHostView = nil
        syncEnabledState()
    }

    func syncEnabledState() {
        let shouldEnable = (attachedHostView != nil) && isEdgeOpenEnabled
        if rightEdgeGesture.isEnabled != shouldEnable {
            rightEdgeGesture.isEnabled = shouldEnable
        }
    }

    fileprivate var hostView: UIView? {
        attachedHostView
    }

    fileprivate func hasActiveModalPresentation() -> Bool {
        var responder: UIResponder? = attachedHostView?.next
        while let current = responder {
            if let vc = current as? UIViewController,
               let presented = vc.presentedViewController,
               !presented.isBeingDismissed {
                return true
            }
            responder = current.next
        }
        if let rootVC = window?.rootViewController, Self.hasPresentedModal(in: rootVC) {
            return true
        }
        return false
    }

    private func cancelCompetingNonPanGestures(
        startingFrom startView: UIView?,
        upTo rootView: UIView,
        excluding activeRecognizer: UIGestureRecognizer
    ) {
        var visited = Set<ObjectIdentifier>()
        var cursor = startView
        while let view = cursor {
            cancelNonPanGestures(on: view, excluding: activeRecognizer, visited: &visited)
            if view === rootView {
                break
            }
            cursor = view.superview
        }
        cancelNonPanGestures(on: rootView, excluding: activeRecognizer, visited: &visited)
    }

    private func cancelNonPanGestures(
        on view: UIView,
        excluding activeRecognizer: UIGestureRecognizer,
        visited: inout Set<ObjectIdentifier>
    ) {
        guard let recognizers = view.gestureRecognizers else { return }
        for recognizer in recognizers {
            let id = ObjectIdentifier(recognizer)
            guard visited.insert(id).inserted else { continue }
            guard recognizer !== activeRecognizer, recognizer.isEnabled else { continue }
            guard !(recognizer is UIPanGestureRecognizer),
                  !(recognizer is UITapGestureRecognizer),
                  !(recognizer is UISwipeGestureRecognizer),
                  !(recognizer is UIPinchGestureRecognizer),
                  !(recognizer is UIRotationGestureRecognizer),
                  !(recognizer is UIHoverGestureRecognizer) else {
                continue
            }
            if let longPress = recognizer as? UILongPressGestureRecognizer,
               longPress.minimumPressDuration > 0.05 {
                continue
            }
            let isParticipating = recognizer.numberOfTouches > 0
                || recognizer.state == .began
                || recognizer.state == .changed
            if isParticipating {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
        }
    }

    private static func hasPresentedModal(in vc: UIViewController) -> Bool {
        if let presented = vc.presentedViewController, !presented.isBeingDismissed {
            return true
        }
        for child in vc.children {
            if hasPresentedModal(in: child) {
                return true
            }
        }
        return false
    }

    private static func isRepresentableWrapper(_ view: UIView) -> Bool {
        let name = String(describing: type(of: view))
        return name.contains("PlatformViewHost") || name.contains("ViewRepresentable")
    }

    private func findHostView() -> UIView? {
        var cursor = superview
        var hostingFallback: UIView?
        while let view = cursor {
            if !Self.isRepresentableWrapper(view) {
                if view.next is UIViewController {
                    return view
                }
                if hostingFallback == nil {
                    let className = String(describing: type(of: view))
                    if className.contains("HostingView") {
                        hostingFallback = view
                    }
                }
            }
            cursor = view.superview
        }
        if let rootView = window?.rootViewController?.view,
           rootView !== self,
           !Self.isRepresentableWrapper(rootView),
           isDescendant(of: rootView) {
            return rootView
        }
        return hostingFallback
    }

    @objc private func handleRightEdgePan(_ gr: UIScreenEdgePanGestureRecognizer) {
        switch gr.state {
        case .began:
            guard isEdgeOpenEnabled else {
                lastEdgeTouchView = nil
                return
            }
            if let host = attachedHostView {
                cancelCompetingNonPanGestures(
                    startingFrom: lastEdgeTouchView,
                    upTo: host,
                    excluding: gr
                )
            }
            lastEdgeTouchView = nil
            onEdgeOpen?()

        case .ended, .cancelled, .failed:
            lastEdgeTouchView = nil

        default:
            break
        }
    }
}

@MainActor
private final class RightEdgeSwipeDelegate: NSObject, UIGestureRecognizerDelegate {
    private weak var anchorView: RightEdgeSwipeAnchorView?

    init(anchorView: RightEdgeSwipeAnchorView) {
        self.anchorView = anchorView
        super.init()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let anchor = anchorView,
              anchor.isEdgeOpenEnabled,
              let hostView = anchor.hostView,
              hostView.window != nil,
              hostView.bounds.width > 1,
              hostView.bounds.height > 1 else {
            return false
        }
        if anchor.hasActiveModalPresentation() {
            return false
        }
        let rightEdgeZone = max(44, hostView.safeAreaInsets.right + 44)
        let x = touch.location(in: hostView).x
        guard x >= (hostView.bounds.width - rightEdgeZone) else { return false }
        anchor.lastEdgeTouchView = touch.view
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let anchor = anchorView,
              anchor.isEdgeOpenEnabled,
              let hostView = anchor.hostView else {
            return false
        }
        let velocity = anchor.rightEdgeGesture.velocity(in: hostView)
        let translation = anchor.rightEdgeGesture.translation(in: hostView)
        return CompanionThreadLayout.shouldBeginRightEdgeOpenPan(
            translationX: Double(translation.x),
            translationY: Double(translation.y),
            velocityX: Double(velocity.x),
            velocityY: Double(velocity.y)
        )
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let anchor = anchorView,
              anchor.isEdgeOpenEnabled,
              gestureRecognizer.isEnabled,
              let hostView = anchor.hostView,
              let window = hostView.window else {
            return false
        }
        if let scrollView = otherGestureRecognizer.view as? UIScrollView,
           scrollView.window === window,
           otherGestureRecognizer === scrollView.panGestureRecognizer {
            return true
        }
        if otherGestureRecognizer is UITapGestureRecognizer,
           let otherView = otherGestureRecognizer.view,
           otherView.window === window,
           otherView.isDescendant(of: hostView) {
            return true
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let anchor = anchorView,
              anchor.isEdgeOpenEnabled,
              gestureRecognizer.isEnabled else {
            return false
        }
        if otherGestureRecognizer is UIPanGestureRecognizer
            || otherGestureRecognizer is UITapGestureRecognizer
            || otherGestureRecognizer is UISwipeGestureRecognizer
            || otherGestureRecognizer is UIPinchGestureRecognizer
            || otherGestureRecognizer is UIRotationGestureRecognizer {
            return false
        }
        if let longPress = otherGestureRecognizer as? UILongPressGestureRecognizer,
           longPress.minimumPressDuration > 0.05 {
            return false
        }
        return true
    }
}
