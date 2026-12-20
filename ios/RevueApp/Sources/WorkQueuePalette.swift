import RevueCore
import SwiftUI

/// Shared color tokens matching T3 Code's pure-black sidebar + obsidian canvas aesthetic.
enum T3QueuePalette {
    static let sidebarBackground = Color.black
    static let canvasBackground = Color(red: 0.043, green: 0.043, blue: 0.048)
    static let elevatedSurface = Color(red: 0.110, green: 0.112, blue: 0.122)
    static let secondarySurface = Color(red: 0.082, green: 0.084, blue: 0.094)
    static let userBubbleSurface = Color(red: 0.125, green: 0.128, blue: 0.142)

    static let hairline = Color.white.opacity(0.09)
    static let border = Color.white.opacity(0.11)
    static let focusedBorder = Color.white.opacity(0.24)

    static let textPrimary = Color(white: 0.95)
    static let textSecondary = Color(white: 0.56)
    static let textTertiary = Color(white: 0.38)

    static let accentBlue = Color(red: 0.24, green: 0.51, blue: 0.97)
    static let queuedAmber = Color(red: 0.96, green: 0.68, blue: 0.20)
    static let readyGreen = Color(red: 0.22, green: 0.78, blue: 0.45)
    static let errorRed = Color(red: 0.94, green: 0.38, blue: 0.38)

    static let repoAccents: [Color] = [
        Color(red: 0.24, green: 0.78, blue: 0.50), // emerald (classic T3 BP green)
        Color(red: 0.33, green: 0.66, blue: 0.98), // sky
        Color(red: 0.66, green: 0.52, blue: 0.98), // violet
        Color(red: 0.95, green: 0.68, blue: 0.28), // amber
        Color(red: 0.25, green: 0.78, blue: 0.78), // teal
        Color(red: 0.95, green: 0.48, blue: 0.58), // rose
    ]
}

/// Compact 20x20 rounded-square repository monogram matching T3 Code's sidebar rows (e.g. `BP`, `BT`, `UT`).
struct T3RepoMonogramBadge: View {
    let name: String
    let colorKey: String
    var size: CGFloat = 20

    private var accentColor: Color {
        let idx = WorkSessionQueueHelper.repoAccentIndex(
            for: colorKey.isEmpty ? name : colorKey,
            paletteCount: T3QueuePalette.repoAccents.count
        )
        return T3QueuePalette.repoAccents[idx]
    }

    private var monogram: String {
        WorkSessionQueueHelper.repoMonogram(from: name)
    }

    var body: some View {
        Text(monogram)
            .font(.system(size: size * 0.46, weight: .bold, design: .rounded))
            .tracking(-0.3)
            .foregroundStyle(accentColor)
            .frame(width: size, height: size)
            .background(accentColor.opacity(0.18))
            .clipShape(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
    }
}

/// Subtle provider/backend glyph shown in the bottom-right corner of sidebar thread rows
/// and inside the composer backend selector.
struct T3AgentBackendGlyph: View {
    let backend: String
    var size: CGFloat = 14

    private var normalized: String {
        backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var body: some View {
        Group {
            switch normalized {
            case "agy":
                antigravityMark
            case "qwen":
                Image(systemName: "bolt.fill")
                    .font(.system(size: size * 0.85, weight: .semibold))
                    .foregroundStyle(Color(red: 0.62, green: 0.48, blue: 0.98))
            case "claude":
                Image(systemName: "sun.max.fill")
                    .font(.system(size: size * 0.85, weight: .semibold))
                    .foregroundStyle(Color(red: 0.86, green: 0.50, blue: 0.34))
            case "codex":
                Image(systemName: "circle.hexagongrid")
                    .font(.system(size: size * 0.88, weight: .medium))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            case "opencode":
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: size * 0.72, weight: .bold))
                    .foregroundStyle(Color(red: 0.30, green: 0.80, blue: 0.76))
            default:
                Image(systemName: "sparkles")
                    .font(.system(size: size * 0.80, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            }
        }
        .frame(width: size, height: size)
    }

    private var antigravityMark: some View {
        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            var path = Path()
            path.move(to: CGPoint(x: w * 0.14, y: h * 0.88))
            path.addQuadCurve(
                to: CGPoint(x: w * 0.50, y: h * 0.12),
                control: CGPoint(x: w * 0.34, y: h * 0.16)
            )
            path.addQuadCurve(
                to: CGPoint(x: w * 0.86, y: h * 0.88),
                control: CGPoint(x: w * 0.66, y: h * 0.16)
            )
            path.addQuadCurve(
                to: CGPoint(x: w * 0.50, y: h * 0.58),
                control: CGPoint(x: w * 0.66, y: h * 0.66)
            )
            path.addQuadCurve(
                to: CGPoint(x: w * 0.14, y: h * 0.88),
                control: CGPoint(x: w * 0.34, y: h * 0.66)
            )
            path.closeSubpath()

            let gradient = Gradient(colors: [
                Color(red: 0.32, green: 0.60, blue: 1.0),
                Color(red: 0.48, green: 0.40, blue: 0.96),
            ])
            context.fill(
                path,
                with: .linearGradient(
                    gradient,
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: w, y: h)
                )
            )
        }
    }
}

/// Circular dark glass icon button used in T3 Code's sidebar and right-pane top headers.
@MainActor
struct T3CircleIconButton: View {
    let systemImage: String
    var size: CGFloat = 36
    var isActive: Bool = false
    var tint: Color = T3QueuePalette.textPrimary
    let action: @MainActor () -> Void

    var body: some View {
        Button {
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: size * 0.42, weight: .medium))
                .foregroundStyle(isActive ? T3QueuePalette.accentBlue : tint)
                .frame(width: size, height: size)
                .background(isActive ? T3QueuePalette.accentBlue.opacity(0.16) : T3QueuePalette.elevatedSurface)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .stroke(isActive ? T3QueuePalette.accentBlue.opacity(0.42) : T3QueuePalette.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

/// Compact capsule dropdown chip label matching T3 Code's `All environments ⌄` / `All projects ⌄` pills.
struct T3FilterChipLabel: View {
    let title: String
    var isFiltered: Bool = false
    var accent: Color = T3QueuePalette.textPrimary

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 12, weight: isFiltered ? .semibold : .medium))
                .foregroundStyle(isFiltered ? accent : T3QueuePalette.textSecondary)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(isFiltered ? accent.opacity(0.85) : T3QueuePalette.textTertiary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(isFiltered ? accent.opacity(0.14) : T3QueuePalette.elevatedSurface)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(isFiltered ? accent.opacity(0.38) : T3QueuePalette.border, lineWidth: 1)
        )
    }
}

enum RevueWorkspaceTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case reviews
    case files
    case threads

    static let codeTabs: [RevueWorkspaceTab] = [.reviews, .files]
    static let unifiedSidebarTabs: [RevueWorkspaceTab] = [.reviews, .threads, .files]

    var id: String { rawValue }

    var isCodeTab: Bool {
        self != .threads
    }

    var title: String {
        switch self {
        case .reviews: return "Reviews"
        case .files: return "Files"
        case .threads: return "Threads"
        }
    }

    var shortSegmentTitle: String {
        switch self {
        case .reviews: return "Review"
        case .files: return "Files"
        case .threads: return "Threads"
        }
    }

    var systemImage: String {
        switch self {
        case .reviews: return "doc.text.magnifyingglass"
        case .files: return "folder.fill"
        case .threads: return "bubble.left.and.text.bubble.right"
        }
    }
}

enum T3SplitLayout {
    static let wideThreshold: CGFloat = 640

    static func sidebarWidth(for totalWidth: CGFloat) -> CGFloat {
        min(max(totalWidth * 0.36, 272), 332)
    }

    static func compactDrawerWidth(for totalWidth: CGFloat) -> CGFloat {
        min(totalWidth * 0.84, 314)
    }
}

/// Unified top header shared pixel-for-pixel across Reviews, Threads, and Files in the
/// left sidebar so switching sidebar sections never flashes, shifts height, or drops into
/// a `< Revue` back-button detour.
@MainActor
struct T3UnifiedSidebarHeader<TrailingActions: View>: View {
    let selectedTab: RevueWorkspaceTab
    var isLoading: Bool = false
    var threadsBadgeCount: Int = 0
    var hasUnsentThreadDraft: Bool = false
    let onTapBrand: @MainActor () -> Void
    let onSelectTab: @MainActor (RevueWorkspaceTab) -> Void
    let trailingActions: TrailingActions

    init(
        selectedTab: RevueWorkspaceTab,
        isLoading: Bool = false,
        threadsBadgeCount: Int = 0,
        hasUnsentThreadDraft: Bool = false,
        onTapBrand: @escaping @MainActor () -> Void,
        onSelectTab: @escaping @MainActor (RevueWorkspaceTab) -> Void,
        @ViewBuilder trailingActions: @MainActor () -> TrailingActions
    ) {
        self.selectedTab = selectedTab
        self.isLoading = isLoading
        self.threadsBadgeCount = threadsBadgeCount
        self.hasUnsentThreadDraft = hasUnsentThreadDraft
        self.onTapBrand = onTapBrand
        self.onSelectTab = onSelectTab
        self.trailingActions = trailingActions()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    onTapBrand()
                } label: {
                    Text("Revue")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)

                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(T3QueuePalette.textSecondary)
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    trailingActions
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)

            HStack(spacing: 16) {
                ForEach(RevueWorkspaceTab.unifiedSidebarTabs) { tab in
                    sectionTabButton(for: tab)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 4)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(T3QueuePalette.hairline)
                    .frame(height: 0.5)
            }
        }
    }

    private func sectionTabButton(for tab: RevueWorkspaceTab) -> some View {
        let isSelected = (selectedTab == tab)
        let isThreads = (tab == .threads)
        return Button {
            onSelectTab(tab)
        } label: {
            HStack(spacing: 4.5) {
                Text(tab.title)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? T3QueuePalette.textPrimary : T3QueuePalette.textSecondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if isThreads && threadsBadgeCount > 0 {
                    Text("\(threadsBadgeCount)")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.black.opacity(0.92))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(T3QueuePalette.accentBlue)
                        .clipShape(Capsule())
                } else if isThreads && hasUnsentThreadDraft && !isSelected {
                    Circle()
                        .fill(T3QueuePalette.queuedAmber)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.vertical, 7)
            .overlay(alignment: .bottom) {
                Capsule()
                    .fill(isSelected ? T3QueuePalette.accentBlue : Color.clear)
                    .frame(height: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            (isThreads && threadsBadgeCount > 0)
                ? "\(tab.title), \(threadsBadgeCount) active"
                : tab.title
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("revue.workspaceTab.\(tab.rawValue)")
    }
}

/// Fixed-position `[ Review | Threads ]` top-bar segmented toggle placed immediately after
/// `T3SidebarToggleButton` on every detail screen (`ReviewOverviewPane`, `FilesTabView`,
/// `FileReaderPane`, `WorkSessionDetailView`, `T3NewThreadPane`, mirrored in UIKit by
/// `ReviewShellViewController`) so flipping back and forth hits the exact same spot every time.
@MainActor
struct T3WorkspaceFlipToggle: View {
    let activeTab: RevueWorkspaceTab
    let codeTab: RevueWorkspaceTab
    var isLandscapeSplit: Bool = false
    var canLandscapeSplit: Bool = false
    var compact: Bool = false
    var threadsBadgeCount: Int = 0
    var hasLinkedThread: Bool = false
    var hasUnsentThreadDraft: Bool = false
    let onSelectCode: @MainActor () -> Void
    let onSelectThreads: @MainActor () -> Void
    var onNewThread: (@MainActor () -> Void)? = nil
    var onToggleLandscapeSplit: (@MainActor () -> Void)? = nil

    private var isCodeSelected: Bool {
        activeTab.isCodeTab && !isLandscapeSplit
    }

    private var isThreadsSelected: Bool {
        activeTab == .threads && !isLandscapeSplit
    }

    private var showThreadsDot: Bool {
        threadsBadgeCount == 0 && !isThreadsSelected && (hasUnsentThreadDraft || hasLinkedThread)
    }

    var body: some View {
        HStack(spacing: 2) {
            codeSegmentButton
            threadsSegmentButton
        }
        .padding(3)
        .frame(height: 34)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("revue.topBar.workspaceFlipToggle")
    }

    private var codeSegmentButton: some View {
        Button {
            onSelectCode()
        } label: {
            HStack(spacing: 4) {
                if compact {
                    Image(systemName: codeTab == .files ? "folder" : "doc.text.magnifyingglass")
                        .font(.system(size: 12, weight: .semibold))
                } else {
                    Text(codeTab == .files ? "Files" : "Review")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(isCodeSelected ? T3QueuePalette.textPrimary : T3QueuePalette.textSecondary)
            .padding(.horizontal, compact ? 9 : 11)
            .frame(height: 28)
            .background(
                isCodeSelected
                    ? T3QueuePalette.accentBlue.opacity(0.22)
                    : Color.clear
            )
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(
                        isCodeSelected ? T3QueuePalette.accentBlue.opacity(0.45) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(codeTab == .files ? "Files" : "Review")
        .accessibilityAddTraits(isCodeSelected ? .isSelected : [])
        .accessibilityIdentifier("revue.topBar.flipCode")
    }

    @ViewBuilder
    private var threadsSegmentButton: some View {
        let baseButton = Button {
            onSelectThreads()
        } label: {
            HStack(spacing: 4) {
                if compact {
                    Image(systemName: isThreadsSelected
                        ? "bubble.left.and.text.bubble.right.fill"
                        : "bubble.left.and.text.bubble.right")
                        .font(.system(size: 12, weight: .semibold))
                } else {
                    Text("Threads")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                if threadsBadgeCount > 0 {
                    Text("\(threadsBadgeCount)")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.black.opacity(0.92))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(T3QueuePalette.accentBlue)
                        .clipShape(Capsule())
                } else if showThreadsDot {
                    Circle()
                        .fill(hasUnsentThreadDraft ? T3QueuePalette.queuedAmber : T3QueuePalette.accentBlue)
                        .frame(width: 6, height: 6)
                }
            }
            .foregroundStyle(
                isThreadsSelected
                    ? T3QueuePalette.textPrimary
                    : ((hasLinkedThread || threadsBadgeCount > 0) ? T3QueuePalette.accentBlue : T3QueuePalette.textSecondary)
            )
            .padding(.horizontal, compact ? (threadsBadgeCount > 0 || showThreadsDot ? 8 : 9) : 11)
            .frame(height: 28)
            .background(
                isThreadsSelected
                    ? T3QueuePalette.accentBlue.opacity(0.22)
                    : Color.clear
            )
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(
                        isThreadsSelected ? T3QueuePalette.accentBlue.opacity(0.45) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            threadsBadgeCount > 0 ? "Threads, \(threadsBadgeCount) active" : "Threads"
        )
        .accessibilityAddTraits(isThreadsSelected ? .isSelected : [])
        .accessibilityIdentifier("revue.topBar.flipThreads")

        if onNewThread != nil || (canLandscapeSplit && onToggleLandscapeSplit != nil) {
            baseButton.contextMenu {
                if let onNewThread {
                    Button {
                        onNewThread()
                    } label: {
                        Label("New Thread Here", systemImage: "square.and.pencil")
                    }
                }
                if canLandscapeSplit, let onToggleLandscapeSplit {
                    Button {
                        onToggleLandscapeSplit()
                    } label: {
                        Label(
                            isLandscapeSplit ? "Exit Side-by-Side Split" : "Side-by-Side Split",
                            systemImage: "rectangle.split.2x1"
                        )
                    }
                }
            }
        } else {
            baseButton
        }
    }
}

/// Optional landscape-only (`>= 900 pt`) side-by-side split toggle button.
@MainActor
struct T3LandscapeSplitButton: View {
    let isSplit: Bool
    let onTap: @MainActor () -> Void

    var body: some View {
        T3CircleIconButton(
            systemImage: isSplit ? "rectangle.split.2x1.fill" : "rectangle.split.2x1",
            size: 34,
            isActive: isSplit
        ) {
            onTap()
        }
        .accessibilityLabel(isSplit ? "Exit Side-by-Side Split" : "Split Review and Thread Side-by-Side")
        .accessibilityIdentifier("revue.topBar.landscapeSplitButton")
    }
}

@MainActor
struct T3SidebarToggleButton: View {
    let isSidebarVisible: Bool
    var showActiveHighlight: Bool = true
    var activeTab: RevueWorkspaceTab = .reviews
    var queueBadgeCount: Int = 0
    let accessibilityLabel: String
    let onToggleSidebar: @MainActor () -> Void
    var onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)? = nil

    var body: some View {
        let button = T3CircleIconButton(
            systemImage: "sidebar.left",
            size: 36,
            isActive: showActiveHighlight && isSidebarVisible
        ) {
            onToggleSidebar()
        }
        .accessibilityLabel(accessibilityLabel)

        if let onSelectWorkspaceTab {
            button.contextMenu {
                Section("Revue") {
                    ForEach(RevueWorkspaceTab.codeTabs) { tab in
                        Button {
                            onSelectWorkspaceTab(tab)
                        } label: {
                            if tab == activeTab {
                                Label(tab.title, systemImage: "checkmark")
                            } else {
                                Label(tab.title, systemImage: tab.systemImage)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        onSelectWorkspaceTab(.threads)
                    } label: {
                        let labelTitle = queueBadgeCount > 0
                            ? "\(RevueWorkspaceTab.threads.title) (\(queueBadgeCount))"
                            : RevueWorkspaceTab.threads.title
                        if activeTab == .threads {
                            Label(labelTitle, systemImage: "checkmark")
                        } else {
                            Label(labelTitle, systemImage: RevueWorkspaceTab.threads.systemImage)
                        }
                    }
                }
            }
        } else {
            button
        }
    }
}

/// Compact T3-style Agent + Antigravity Model menu shared across New Thread, Follow-Up, and Queued Turn composers.
@MainActor
struct T3AgentModelMenu: View {
    let backendChoices: [AgentBackendInfo]
    @Binding var selectedBackend: String
    @Binding var selectedModel: String
    @Binding var selectedEffort: String
    var compact: Bool = false
    var accessibilityID: String? = nil
    var onSelectionChanged: (@MainActor (String, String, String) -> Void)? = nil

    private var agyBackend: AgentBackendInfo? {
        WorkSessionQueueHelper.backendInfo(for: "agy", in: backendChoices)
    }

    private var agyModels: [AgentModelOption] {
        agyBackend?.models ?? []
    }

    private var otherBackends: [AgentBackendInfo] {
        WorkSessionQueueHelper.writeCapableBackends(from: backendChoices).filter { $0.id.lowercased() != "agy" }
    }

    private var buttonTitle: String {
        WorkSessionQueueHelper.displayModelLabel(
            backend: selectedBackend,
            model: selectedModel,
            in: backendChoices
        )
    }

    var body: some View {
        let menu = Menu {
            if !agyModels.isEmpty {
                agyModelsSection
                otherAgentsSection
            } else {
                fallbackBackendsSection
            }
        } label: {
            HStack(spacing: compact ? 4 : 5) {
                T3AgentBackendGlyph(backend: selectedBackend, size: compact ? 12 : 15)
                Text(buttonTitle)
                    .font(.system(size: compact ? 11.5 : 13, weight: .medium))
                    .foregroundStyle(compact ? T3QueuePalette.textSecondary : T3QueuePalette.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                Image(systemName: "chevron.down")
                    .font(.system(size: compact ? 8.5 : 9.5, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textTertiary)
            }
            .padding(.vertical, compact ? 2 : 4)
        }

        if let accessibilityID {
            menu.accessibilityIdentifier(accessibilityID)
        } else {
            menu
        }
    }

    private var agyModelsSection: some View {
        Section(agyBackend?.available == false ? "Antigravity (missing)" : "Antigravity") {
            ForEach(agyModels) { option in
                agyModelButton(option)
            }
        }
    }

    private func agyModelButton(_ option: AgentModelOption) -> some View {
        let isSelected = WorkSessionQueueHelper.isModelSelected(
            option,
            backend: "agy",
            selectedBackend: selectedBackend,
            selectedModel: selectedModel,
            in: backendChoices
        )
        return Button {
            let next = WorkSessionQueueHelper.selectModel(
                backend: "agy",
                modelId: option.id,
                currentEffort: selectedEffort,
                in: backendChoices
            )
            selectedBackend = "agy"
            selectedModel = next.model
            selectedEffort = next.effort
            onSelectionChanged?("agy", next.model, next.effort)
        } label: {
            if isSelected {
                Label(option.name, systemImage: "checkmark")
            } else {
                Text(option.name)
            }
        }
    }

    @ViewBuilder
    private var otherAgentsSection: some View {
        if !otherBackends.isEmpty {
            Section("Other Agents") {
                ForEach(otherBackends) { backend in
                    Button {
                        selectedBackend = backend.id
                        selectedModel = ""
                        selectedEffort = ""
                        onSelectionChanged?(backend.id, "", "")
                    } label: {
                        let label = backend.available ? backend.name : "\(backend.name) (missing)"
                        if backend.id.caseInsensitiveCompare(selectedBackend) == .orderedSame {
                            Label(label, systemImage: "checkmark")
                        } else {
                            Text(label)
                        }
                    }
                }
            }
        }
    }

    private var fallbackBackendsSection: some View {
        ForEach(WorkSessionQueueHelper.writeCapableBackends(from: backendChoices)) { backend in
            Button {
                let changed = backend.id.caseInsensitiveCompare(selectedBackend) != .orderedSame
                let nextModel = changed ? "" : selectedModel
                let nextEffort = changed ? "" : selectedEffort
                selectedBackend = backend.id
                selectedModel = nextModel
                selectedEffort = nextEffort
                onSelectionChanged?(backend.id, nextModel, nextEffort)
            } label: {
                let label = backend.available ? backend.name : "\(backend.name) (missing)"
                if backend.id.caseInsensitiveCompare(selectedBackend) == .orderedSame {
                    Label(label, systemImage: "checkmark")
                } else {
                    Text(label)
                }
            }
        }
    }
}

/// Compact T3-style reasoning effort selector pill shown alongside `T3AgentModelMenu`
/// whenever the selected Antigravity model supports effort tiers (`Low`, `Medium`, `High`, `XHigh`, `Max`).
@MainActor
struct T3AgentEffortMenu: View {
    let backendChoices: [AgentBackendInfo]
    let selectedBackend: String
    @Binding var selectedModel: String
    @Binding var selectedEffort: String
    var compact: Bool = false
    var accessibilityID: String? = nil
    var onSelectionChanged: (@MainActor (String, String, String) -> Void)? = nil

    private var efforts: [String] {
        WorkSessionQueueHelper.availableEfforts(
            backend: selectedBackend,
            model: selectedModel,
            in: backendChoices
        )
    }

    private var activeEffort: String? {
        WorkSessionQueueHelper.effectiveEffort(
            backend: selectedBackend,
            model: selectedModel,
            effort: selectedEffort,
            in: backendChoices
        )
    }

    @ViewBuilder
    var body: some View {
        if !efforts.isEmpty, let activeEffort {
            let menu = Menu {
                Section("Reasoning Effort") {
                    ForEach(efforts, id: \.self) { eff in
                        Button {
                            let next = WorkSessionQueueHelper.selectEffort(
                                backend: selectedBackend,
                                currentModel: selectedModel,
                                newEffort: eff,
                                in: backendChoices
                            )
                            selectedModel = next.model
                            selectedEffort = next.effort
                            onSelectionChanged?(selectedBackend, next.model, next.effort)
                        } label: {
                            let title = WorkSessionQueueHelper.shortEffortLabel(for: eff)
                            if eff == activeEffort {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(WorkSessionQueueHelper.shortEffortLabel(for: activeEffort))
                        .font(.system(size: compact ? 11 : 12.5, weight: .medium))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: compact ? 8 : 9, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textTertiary)
                }
                .padding(.horizontal, compact ? 6 : 8)
                .padding(.vertical, compact ? 2.5 : 4)
                .background(Color.white.opacity(0.06))
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(T3QueuePalette.border, lineWidth: 0.75)
                )
                .fixedSize(horizontal: true, vertical: false)
            }

            if let accessibilityID {
                menu.accessibilityIdentifier(accessibilityID)
            } else {
                menu
            }
        }
    }
}
