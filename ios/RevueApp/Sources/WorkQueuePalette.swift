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
    case queue

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reviews: return "Reviews"
        case .files: return "Files"
        case .queue: return "Queue"
        }
    }

    var systemImage: String {
        switch self {
        case .reviews: return "doc.text.magnifyingglass"
        case .files: return "folder.fill"
        case .queue: return "square.stack.3d.up.fill"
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

@MainActor
struct T3WorkspaceSwitcherPill: View {
    let selectedTab: RevueWorkspaceTab
    var queueBadgeCount: Int = 0
    let onSelectTab: @MainActor (RevueWorkspaceTab) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(RevueWorkspaceTab.allCases) { tab in
                segmentButton(for: tab)
            }
        }
        .padding(3)
        .background(T3QueuePalette.secondarySurface)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func segmentButton(for tab: RevueWorkspaceTab) -> some View {
        let isSelected = (selectedTab == tab)
        let badge = (tab == .queue) ? queueBadgeCount : 0
        return Button {
            onSelectTab(tab)
        } label: {
            HStack(spacing: 4) {
                Text(tab.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? T3QueuePalette.accentBlue : T3QueuePalette.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.black.opacity(0.92))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(T3QueuePalette.accentBlue)
                        .clipShape(Capsule())
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(
                Capsule()
                    .fill(isSelected ? T3QueuePalette.accentBlue.opacity(0.16) : Color.clear)
            )
            .overlay(
                Capsule()
                    .stroke(isSelected ? T3QueuePalette.accentBlue.opacity(0.42) : Color.clear, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge > 0 ? "\(tab.title), \(badge) active" : tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("revue.workspaceTab.\(tab.rawValue)")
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
                Section("Workspaces") {
                    ForEach(RevueWorkspaceTab.allCases) { tab in
                        Button {
                            onSelectWorkspaceTab(tab)
                        } label: {
                            let labelTitle = (tab == .queue && queueBadgeCount > 0)
                                ? "\(tab.title) (\(queueBadgeCount))"
                                : tab.title
                            if tab == activeTab {
                                Label(labelTitle, systemImage: "checkmark")
                            } else {
                                Label(labelTitle, systemImage: tab.systemImage)
                            }
                        }
                    }
                }
            }
        } else {
            button
        }
    }
}
