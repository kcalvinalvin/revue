import RevueCore
import SwiftUI

enum NavigatorTab: String, CaseIterable, Sendable {
    case commits
    case files
}

struct NavigatorCommitItem: Identifiable, Sendable {
    let id: String
    let index: Int
    let shortSha: String
    let subject: String
    let fileCount: Int
    let added: Int
    let deleted: Int
    let decision: CommitDecision
    let statusTag: String?
    let commentCount: Int
    let isSelected: Bool
}

struct NavigatorFileItem: Identifiable, Sendable {
    let id: String
    let fileIndex: Int
    let path: String
    let oldPath: String?
    let change: String
    let added: Int
    let deleted: Int
    let isCollapsed: Bool
    let isCollapsible: Bool
    let commentCount: Int
    let isActive: Bool
}

struct NavigatorCompareHeader: Sendable {
    let targetLabel: String
    let relation: String
    let unchangedCount: Int
    let showingUnchanged: Bool
    let activeMode: String // "net", "commits", "range"
    let hasRangeDiff: Bool
    let netAdded: Int
    let netDeleted: Int
    let netFiles: Int
}

/// Slide-over drawer replacing the legacy left rail + UIAlertController action sheet.
/// Provides fast navigation across Commits and Files in the active commit (or comparison).
@MainActor
struct ReviewNavigatorView: View {
    let repoName: String
    let branchName: String
    let initialTab: NavigatorTab
    let commits: [NavigatorCommitItem]
    let files: [NavigatorFileItem]
    let compareHeader: NavigatorCompareHeader?
    let hasExpandedContext: Bool
    let showDecisionBadges: Bool
    let canPush: Bool
    let isLightTheme: Bool

    let onSelectCommit: @MainActor (Int) -> Void
    let onSelectFile: @MainActor (Int) -> Void
    let onToggleFileCollapse: @MainActor (Int) -> Void
    let onCollapseAllFiles: @MainActor (Bool) -> Void
    let onResetExpandedContext: @MainActor () -> Void
    let onSelectCompareNet: @MainActor () -> Void
    let onSelectCompareRange: @MainActor () -> Void
    let onToggleShowUnchanged: @MainActor () -> Void
    let onChangeCompareTarget: @MainActor () -> Void
    let onExitCompare: @MainActor () -> Void
    let onOpenPush: @MainActor () -> Void
    let onChangeTab: @MainActor (NavigatorTab) -> Void
    let onClose: @MainActor () -> Void

    @State private var selectedTab: NavigatorTab
    @State private var localCollapsedIndices: Set<Int>

    init(
        repoName: String,
        branchName: String,
        initialTab: NavigatorTab,
        commits: [NavigatorCommitItem],
        files: [NavigatorFileItem],
        compareHeader: NavigatorCompareHeader?,
        hasExpandedContext: Bool,
        showDecisionBadges: Bool,
        canPush: Bool,
        isLightTheme: Bool,
        onSelectCommit: @escaping @MainActor (Int) -> Void,
        onSelectFile: @escaping @MainActor (Int) -> Void,
        onToggleFileCollapse: @escaping @MainActor (Int) -> Void,
        onCollapseAllFiles: @escaping @MainActor (Bool) -> Void,
        onResetExpandedContext: @escaping @MainActor () -> Void,
        onSelectCompareNet: @escaping @MainActor () -> Void,
        onSelectCompareRange: @escaping @MainActor () -> Void,
        onToggleShowUnchanged: @escaping @MainActor () -> Void,
        onChangeCompareTarget: @escaping @MainActor () -> Void,
        onExitCompare: @escaping @MainActor () -> Void,
        onOpenPush: @escaping @MainActor () -> Void,
        onChangeTab: @escaping @MainActor (NavigatorTab) -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.repoName = repoName
        self.branchName = branchName
        self.initialTab = initialTab
        self.commits = commits
        self.files = files
        self.compareHeader = compareHeader
        self.hasExpandedContext = hasExpandedContext
        self.showDecisionBadges = showDecisionBadges
        self.canPush = canPush
        self.isLightTheme = isLightTheme
        self.onSelectCommit = onSelectCommit
        self.onSelectFile = onSelectFile
        self.onToggleFileCollapse = onToggleFileCollapse
        self.onCollapseAllFiles = onCollapseAllFiles
        self.onResetExpandedContext = onResetExpandedContext
        self.onSelectCompareNet = onSelectCompareNet
        self.onSelectCompareRange = onSelectCompareRange
        self.onToggleShowUnchanged = onToggleShowUnchanged
        self.onChangeCompareTarget = onChangeCompareTarget
        self.onExitCompare = onExitCompare
        self.onOpenPush = onOpenPush
        self.onChangeTab = onChangeTab
        self.onClose = onClose

        _selectedTab = State(initialValue: initialTab)
        _localCollapsedIndices = State(initialValue: Set(files.filter(\.isCollapsed).map(\.fileIndex)))
    }

    private var collapsibleFileIndices: Set<Int> {
        Set(files.filter(\.isCollapsible).map(\.fileIndex))
    }

    private var accentColor: Color {
        isLightTheme ? Color(red: 0.04, green: 0.42, blue: 0.62) : Color(red: 0.40, green: 0.85, blue: 0.94)
    }

    private var surfaceBackground: Color {
        isLightTheme ? Color(red: 0.96, green: 0.96, blue: 0.95) : Color(red: 0.10, green: 0.11, blue: 0.10)
    }

    private var cardBackground: Color {
        isLightTheme ? Color(red: 0.91, green: 0.91, blue: 0.89) : Color(red: 0.15, green: 0.16, blue: 0.15)
    }

    var body: some View {
        VStack(spacing: 0) {
            // MARK: - Header
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(repoName)
                        .font(.system(.headline, design: .monospaced).weight(.bold))
                        .lineLimit(1)
                    Text(branchName)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(cardBackground)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("revue.navigator.close")
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)

            // MARK: - Segmented Tabs
            Picker("Navigator Section", selection: $selectedTab) {
                Text("Commits (\(commits.count))").tag(NavigatorTab.commits)
                Text("Files (\(files.count))").tag(NavigatorTab.files)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            .accessibilityIdentifier("revue.navigator.tabPicker")

            Divider()

            // MARK: - Tab Content
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if selectedTab == .commits {
                        if let cmp = compareHeader {
                            compareSection(cmp)
                        }
                        if commits.isEmpty {
                            Text("No commits available in this view.")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 20)
                                .frame(maxWidth: .infinity, alignment: .center)
                        } else {
                            ForEach(commits) { item in
                                commitRow(item)
                            }
                        }
                    } else {
                        filesToolbar
                        if files.isEmpty {
                            Text("No files in this diff.")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 20)
                                .frame(maxWidth: .infinity, alignment: .center)
                        } else {
                            ForEach(files) { file in
                                fileRow(file)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }

            if canPush {
                Divider()
                Button {
                    onClose()
                    onOpenPush()
                } label: {
                    Label("All Commits Approved — Push Branch", systemImage: "arrow.up.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .padding(12)
                .accessibilityIdentifier("revue.navigator.pushButton")
            }
        }
        .background(surfaceBackground)
        .onChange(of: initialTab) { _, newTab in
            selectedTab = newTab
        }
        .onChange(of: selectedTab) { _, newTab in
            onChangeTab(newTab)
        }
        .onChange(of: files.filter(\.isCollapsed).map(\.fileIndex)) { _, collapsed in
            localCollapsedIndices = Set(collapsed)
        }
        .accessibilityIdentifier("revue.navigator")
    }

    // MARK: - Compare Section

    private func compareSection(_ cmp: NavigatorCompareHeader) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("vs \(cmp.targetLabel)", systemImage: "arrow.left.arrow.right")
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .foregroundStyle(.indigo)
                    .lineLimit(1)
                Spacer()
                Button("Exit") {
                    onExitCompare()
                    onClose()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.red)
            }

            Text("\(cmp.relation) • +\(cmp.netAdded) -\(cmp.netDeleted) (\(cmp.netFiles) files)")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Button {
                    onSelectCompareNet()
                    onClose()
                } label: {
                    Text("Net Diff")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(cmp.activeMode == "net" ? .indigo : .secondary)

                if cmp.hasRangeDiff {
                    Button {
                        onSelectCompareRange()
                        onClose()
                    } label: {
                        Text("Range-Diff")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(cmp.activeMode == "range" ? .indigo : .secondary)
                }

                Button {
                    onClose()
                    onChangeCompareTarget()
                } label: {
                    Text("Target")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }

            if cmp.unchangedCount > 0 {
                Button {
                    onToggleShowUnchanged()
                } label: {
                    Text(cmp.showingUnchanged
                         ? "Hide Unchanged (\(cmp.unchangedCount))"
                         : "Show Unchanged (+\(cmp.unchangedCount))")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(10)
        .background(Color.indigo.opacity(isLightTheme ? 0.10 : 0.16))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.indigo.opacity(0.32), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.bottom, 4)
    }

    // MARK: - Commit Row

    private func commitRow(_ item: NavigatorCommitItem) -> some View {
        Button {
            onSelectCommit(item.index)
            onClose()
        } label: {
            HStack(alignment: .top, spacing: 8) {
                commitBadge(item)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.subject)
                        .font(.system(size: 13, weight: item.isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        Text(item.shortSha)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(item.isSelected ? accentColor : .secondary)

                        if let status = item.statusTag, !status.isEmpty {
                            Text(status.uppercased())
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(compareStatusColor(status).opacity(0.2))
                                .foregroundStyle(compareStatusColor(status))
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        }

                        Text("\(item.fileCount)f")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)

                        if item.added > 0 {
                            Text("+\(item.added)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.green)
                        }
                        if item.deleted > 0 {
                            Text("-\(item.deleted)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.red)
                        }

                        Spacer(minLength: 2)

                        if item.commentCount > 0 {
                            HStack(spacing: 2) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 9))
                                Text("\(item.commentCount)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(accentColor.opacity(0.2))
                            .foregroundStyle(accentColor)
                            .clipShape(Capsule())
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(item.isSelected ? accentColor.opacity(isLightTheme ? 0.14 : 0.16) : cardBackground.opacity(0.55))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(item.isSelected ? accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("revue.navigator.commit.\(item.index)")
    }

    @ViewBuilder
    private func commitBadge(_ item: NavigatorCommitItem) -> some View {
        let shouldShowDecision = showDecisionBadges || item.decision != .undecided
        if shouldShowDecision && item.decision == .yes {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(.green)
                .frame(width: 22, height: 22)
        } else if shouldShowDecision && item.decision == .no {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(.red)
                .frame(width: 22, height: 22)
        } else {
            Text("\(item.index + 1)")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(item.isSelected ? accentColor : .secondary)
                .frame(width: 22, height: 22)
                .background(cardBackground)
                .clipShape(Circle())
        }
    }

    private func compareStatusColor(_ status: String) -> Color {
        switch status {
        case "new": return .green
        case "dropped": return .red
        case "reworked": return .orange
        case "message_only": return .purple
        default: return .secondary
        }
    }

    // MARK: - Files Tab

    private var filesToolbar: some View {
        VStack(spacing: 6) {
            if !collapsibleFileIndices.isEmpty {
                HStack(spacing: 6) {
                    Button {
                        localCollapsedIndices = collapsibleFileIndices
                        onCollapseAllFiles(true)
                    } label: {
                        Label("Collapse All", systemImage: "rectangle.compress.vertical")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(localCollapsedIndices.intersection(collapsibleFileIndices).count >= collapsibleFileIndices.count)

                    Button {
                        localCollapsedIndices.removeAll()
                        onCollapseAllFiles(false)
                    } label: {
                        Label("Expand All", systemImage: "rectangle.expand.vertical")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(localCollapsedIndices.intersection(collapsibleFileIndices).isEmpty)
                }
            }
            if hasExpandedContext {
                Button {
                    onResetExpandedContext()
                    onClose()
                } label: {
                    Label("Reset Expanded Context", systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.bottom, 4)
    }

    private func fileRow(_ file: NavigatorFileItem) -> some View {
        let isCollapsed = localCollapsedIndices.contains(file.fileIndex)
        let parts = splitPath(file.path)

        return HStack(spacing: 6) {
            Button {
                onSelectFile(file.fileIndex)
                onClose()
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    Text(changeGlyph(file.change))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(changeColor(file.change))
                        .frame(width: 18, height: 18)
                        .background(changeColor(file.change).opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 4))

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(parts.name)
                            .font(.system(size: 12.5, weight: file.isActive ? .bold : .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !parts.dir.isEmpty {
                            Text(parts.dir)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }

                    Spacer(minLength: 4)

                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 4) {
                            if file.added > 0 {
                                Text("+\(file.added)")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.green)
                            }
                            if file.deleted > 0 {
                                Text("-\(file.deleted)")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.red)
                            }
                        }
                        if file.commentCount > 0 {
                            Text("\(file.commentCount) note\(file.commentCount == 1 ? "" : "s")")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(accentColor)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if file.isCollapsible {
                Button {
                    if isCollapsed {
                        localCollapsedIndices.remove(file.fileIndex)
                    } else {
                        localCollapsedIndices.insert(file.fileIndex)
                    }
                    onToggleFileCollapse(file.fileIndex)
                } label: {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 28)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(file.isActive ? accentColor.opacity(isLightTheme ? 0.14 : 0.16) : cardBackground.opacity(0.55))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(file.isActive ? accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .accessibilityIdentifier("revue.navigator.file.\(file.fileIndex)")
    }

    private func splitPath(_ path: String) -> (dir: String, name: String) {
        if let slash = path.lastIndex(of: "/") {
            let dir = String(path[..<slash])
            let name = String(path[path.index(after: slash)...])
            return (dir, name)
        }
        return ("", path)
    }

    private func changeGlyph(_ change: String) -> String {
        switch change.lowercased() {
        case "added", "add": return "A"
        case "deleted", "del": return "D"
        case "renamed", "rename": return "R"
        default: return "M"
        }
    }

    private func changeColor(_ change: String) -> Color {
        switch change.lowercased() {
        case "added", "add": return .green
        case "deleted", "del": return .red
        case "renamed", "rename": return .orange
        default: return accentColor
        }
    }
}
