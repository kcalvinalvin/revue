import RevueCore
import SwiftUI
import UIKit

/// T3-Code-style split-pane Server Files & Directory Browser tab:
/// - Pure-black collapsible left sidebar with clickable breadcrumbs, inline search
///   (filtering the current folder plus recursive subfolder search), sort/dotfiles toggles,
///   enclosing Git Project banner, and floating 4-icon filter capsule (`All`, `Git Repos`, `Folders`, `Files`).
/// - Right obsidian pane hosting either:
///   1. Native Core Text / Markdown / Image `FileReaderPane` when a file is open,
///   2. Rich `GitProjectOverviewPane` with one-tap `Open in Reviews` & `Pick Branch & Base...` when inside a Git project, or
///   3. `DirectoryOverviewPane` surfacing nested Git projects, folders, and files for quick browsing.
@MainActor
struct FilesTabView: View {
    private static let lastDirectoryPathDefaultsKeyPrefix = "revue.files.lastDirectory."

    private struct BranchPickerTarget: Identifiable, Sendable {
        let repoPath: String
        var id: String { repoPath }
    }

    private struct QueuedToastState: Equatable, Sendable {
        let repoName: String
        let reviewID: String
    }

    private struct FileBrowserAlert: Identifiable, Equatable, Sendable {
        let id = UUID()
        let title: String
        let message: String
    }

    @Environment(\.scenePhase) private var scenePhase

    @Binding var serverURL: String
    @Binding var isSidebarVisible: Bool
    var queueBadgeCount: Int = 0
    let onSelectTab: @MainActor (RevueWorkspaceTab) -> Void
    var isTabActive: Bool = true
    let onOpenReviewById: @MainActor (String) -> Void

    // Directory listing state
    @State private var listing: DirectoryListing?
    @State private var currentPath: String
    @State private var showHiddenFiles: Bool = false
    @State private var isLoadingDirectory: Bool = false
    @State private var directoryError: String? = nil
    @State private var hasLoadedInitialDirectory: Bool = false

    init(
        serverURL: Binding<String>,
        isSidebarVisible: Binding<Bool>,
        queueBadgeCount: Int = 0,
        onSelectTab: @escaping @MainActor (RevueWorkspaceTab) -> Void,
        isTabActive: Bool = true,
        onOpenReviewById: @escaping @MainActor (String) -> Void
    ) {
        _serverURL = serverURL
        _isSidebarVisible = isSidebarVisible
        self.queueBadgeCount = queueBadgeCount
        self.onSelectTab = onSelectTab
        self.isTabActive = isTabActive
        self.onOpenReviewById = onOpenReviewById
        let initialURL = serverURL.wrappedValue
        let savedPath = UserDefaults.standard.string(forKey: Self.lastDirectoryPathDefaultsKeyPrefix + initialURL) ?? ""
        let cached = LocalSnapshotCache.shared.loadDirectoryListing(
            for: initialURL,
            path: savedPath,
            showHidden: false
        )
        _listing = State(initialValue: cached)
        _currentPath = State(initialValue: cached?.path ?? savedPath)
    }

    // Selected file state
    @State private var selectedFilePath: String? = nil
    @State private var openFile: FSFileContent? = nil
    @State private var isLoadingFile: Bool = false
    @State private var isLoadingMoreLines: Bool = false
    @State private var fileError: String? = nil

    // Request cancellation & race-prevention state
    @State private var directoryRequestID: Int = 0
    @State private var directoryTask: Task<Void, Never>? = nil
    @State private var fileRequestID: Int = 0
    @State private var fileTask: Task<Void, Never>? = nil

    // Split-pane, filter, sort & search state
    @State private var selectedFilter: FileBrowserFilter = .all
    @State private var selectedSort: FileBrowserSort = .name
    @State private var isSearchVisible: Bool = false
    @State private var searchText: String = ""
    @State private var recursiveResults: [FSEntry] = []
    @State private var isSearchingRecursive: Bool = false
    @State private var recursiveSearchTruncated: Bool = false
    @State private var recursiveSearchTask: Task<Void, Never>? = nil

    // Git project registration & branch picker state
    @State private var busyReviewRepoPath: String? = nil
    @State private var branchPickerTarget: BranchPickerTarget? = nil
    @State private var activeAlert: FileBrowserAlert? = nil
    @State private var queuedToast: QueuedToastState? = nil

    @FocusState private var isSearchFocused: Bool

    private var api: RevueAPIClient {
        RevueAPIClient(baseURLString: serverURL)
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredEntries: [FSEntry] {
        FileBrowserHelper.filteredAndSorted(
            entries: listing?.entries ?? [],
            filter: selectedFilter,
            sort: selectedSort,
            searchQuery: searchText
        )
    }

    private var totalGitRepoCount: Int {
        (listing?.entries ?? []).filter(\.isGitRepo).count
    }

    private var totalFolderCount: Int {
        (listing?.entries ?? []).filter(\.isDirectory).count
    }

    private var totalFileCount: Int {
        (listing?.entries ?? []).filter(\.isFile).count
    }

    private var breadcrumbs: [BreadcrumbSegment] {
        guard let listing else { return [] }
        let rootName = listing.roots.first(where: { $0.path == listing.rootPath })?.name ?? ""
        return FileBrowserHelper.breadcrumbs(
            rootPath: listing.rootPath,
            rootName: rootName,
            currentPath: listing.path
        )
    }

    private var activeRootName: String {
        guard let listing else { return "Workspace" }
        return listing.roots.first(where: { $0.path == listing.rootPath })?.name
            ?? URL(fileURLWithPath: listing.rootPath).lastPathComponent
    }

    private var subfolderSearchResults: [FSEntry] {
        let localPaths = Set((listing?.entries ?? []).map(\.path))
        return recursiveResults.filter { entry in
            guard !localPaths.contains(entry.path) else { return false }
            switch selectedFilter {
            case .all: return true
            case .gitProjects: return entry.isGitRepo
            case .folders: return entry.isDirectory
            case .files: return entry.isFile
            }
        }
    }

    // MARK: - Body

    var body: some View {
        splitShell
            .tint(T3QueuePalette.accentBlue)
            .preferredColorScheme(.dark)
            .overlay(alignment: .bottom) {
                if let toast = queuedToast {
                    queuedToastBanner(toast)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: queuedToast)
            .sheet(item: $branchPickerTarget) { target in
                AddReviewBranchSheetView(
                    api: api,
                    initialRepoPath: target.repoPath
                ) { entry, shouldOpen in
                    handleBranchSheetRegistered(entry: entry, openImmediately: shouldOpen)
                }
            }
            .alert(
                activeAlert?.title ?? "Error",
                isPresented: Binding(
                    get: { activeAlert != nil },
                    set: { if !$0 { activeAlert = nil } }
                )
            ) {
                Button("OK", role: .cancel) { activeAlert = nil }
            } message: {
                Text(activeAlert?.message ?? "")
            }
            .task(id: "\(serverURL):\(isTabActive)") {
                guard isTabActive else { return }
                if !hasLoadedInitialDirectory {
                    let saved = loadSavedDirectoryPath()
                    await loadDirectory(path: saved, fallbackToRootOnFailure: true)
                    hasLoadedInitialDirectory = true
                }
            }
            .onChange(of: serverURL) { _, newURL in
                directoryTask?.cancel()
                fileTask?.cancel()
                recursiveSearchTask?.cancel()
                hasLoadedInitialDirectory = false
                let savedPath = UserDefaults.standard.string(forKey: Self.lastDirectoryPathDefaultsKeyPrefix + newURL) ?? ""
                let cached = LocalSnapshotCache.shared.loadDirectoryListing(
                    for: newURL,
                    path: savedPath,
                    showHidden: showHiddenFiles
                )
                listing = cached
                currentPath = cached?.path ?? savedPath
                selectedFilePath = nil
                openFile = nil
                fileError = nil
                directoryError = nil
                recursiveResults = []
            }
            .onChange(of: searchText) { _, newValue in
                scheduleRecursiveSearch(for: newValue)
            }
            .onChange(of: showHiddenFiles) { _, _ in
                Task { await loadDirectory(path: currentPath, fallbackToRootOnFailure: false) }
                if !trimmedSearch.isEmpty {
                    scheduleRecursiveSearch(for: searchText)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active && isTabActive && listing != nil {
                    Task { await loadDirectory(path: currentPath, fallbackToRootOnFailure: false, silent: true) }
                }
            }
            .onChange(of: isTabActive) { _, active in
                if !active {
                    isSearchFocused = false
                }
            }
    }

    // MARK: - Responsive Split-Pane Shell

    private var splitShell: some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= T3SplitLayout.wideThreshold
            let sidebarWidth = T3SplitLayout.sidebarWidth(for: geo.size.width)

            Group {
                if isWide {
                    HStack(spacing: 0) {
                        if isSidebarVisible {
                            sidebarPane(collapseAfterFileSelect: false)
                                .frame(width: sidebarWidth)
                                .transition(.move(edge: .leading))

                            Rectangle()
                                .fill(T3QueuePalette.hairline)
                                .frame(width: 1)
                                .ignoresSafeArea()
                        }

                        rightPane
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    ZStack(alignment: .leading) {
                        rightPane
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if isSidebarVisible {
                            Color.black.opacity(0.55)
                                .ignoresSafeArea()
                                .onTapGesture {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        isSidebarVisible = false
                                    }
                                }

                            sidebarPane(collapseAfterFileSelect: true)
                                .frame(width: T3SplitLayout.compactDrawerWidth(for: geo.size.width))
                                .overlay(alignment: .trailing) {
                                    Rectangle()
                                        .fill(T3QueuePalette.hairline)
                                        .frame(width: 1)
                                        .ignoresSafeArea()
                                }
                                .transition(.move(edge: .leading))
                        }
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isSidebarVisible)
        }
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
    }

    // MARK: - Left Sidebar

    private func sidebarPane(collapseAfterFileSelect: Bool) -> some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                sidebarHeader

                T3WorkspaceSwitcherPill(
                    selectedTab: .files,
                    queueBadgeCount: queueBadgeCount,
                    onSelectTab: onSelectTab
                )

                if isSearchVisible || !searchText.isEmpty {
                    sidebarSearchBar
                }

                sidebarControlsRow

                if !breadcrumbs.isEmpty {
                    sidebarBreadcrumbStrip
                }

                if let project = listing?.gitProject {
                    sidebarEnclosingProjectStrip(project)
                }

                if let directoryError, !directoryError.isEmpty {
                    sidebarErrorStrip(directoryError)
                }

                sidebarEntryList(collapseAfterFileSelect: collapseAfterFileSelect)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            sidebarBottomDock
        }
        .background(T3QueuePalette.sidebarBackground.ignoresSafeArea())
    }

    private var sidebarHeader: some View {
        HStack(spacing: 6) {
            Button {
                navigateToDirectory(listing?.rootPath ?? "", clearFile: true)
            } label: {
                Text("Revue")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            if isLoadingDirectory && listing != nil {
                ProgressView()
                    .controlSize(.mini)
                    .tint(T3QueuePalette.textSecondary)
            }

            Spacer(minLength: 4)

            T3CircleIconButton(
                systemImage: isSearchVisible ? "xmark" : "magnifyingglass",
                size: 32,
                isActive: isSearchVisible || !searchText.isEmpty
            ) {
                withAnimation(.easeInOut(duration: 0.16)) {
                    if isSearchVisible {
                        isSearchVisible = false
                        searchText = ""
                        recursiveResults = []
                        isSearchFocused = false
                    } else {
                        isSearchVisible = true
                        isSearchFocused = true
                    }
                }
            }
            .accessibilityLabel("Search Files")
            .accessibilityIdentifier("revue.files.searchButton")

            T3CircleIconButton(
                systemImage: showHiddenFiles ? "eye.fill" : "eye.slash",
                size: 32,
                isActive: showHiddenFiles
            ) {
                showHiddenFiles.toggle()
            }
            .accessibilityLabel(showHiddenFiles ? "Hide Dotfiles" : "Show Dotfiles")

            T3CircleIconButton(
                systemImage: "arrow.clockwise",
                size: 32
            ) {
                Task { await loadDirectory(path: currentPath, fallbackToRootOnFailure: false) }
            }
            .accessibilityLabel("Refresh Directory")
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var sidebarSearchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(T3QueuePalette.textTertiary)
            TextField("Find file, folder, or git project", text: $searchText)
                .focused($isSearchFocused)
                .font(.system(size: 13.5))
                .foregroundStyle(T3QueuePalette.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if isSearchingRecursive {
                ProgressView()
                    .controlSize(.mini)
            } else if !searchText.isEmpty {
                Button {
                    searchText = ""
                    recursiveResults = []
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(T3QueuePalette.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(T3QueuePalette.secondarySurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var sidebarControlsRow: some View {
        HStack(spacing: 7) {
            if let roots = listing?.roots, roots.count > 1 {
                Menu {
                    ForEach(roots) { root in
                        Button {
                            navigateToDirectory(root.path, clearFile: true)
                        } label: {
                            if listing?.rootPath == root.path {
                                Label(root.name, systemImage: "checkmark")
                            } else {
                                Text(root.name)
                            }
                        }
                    }
                } label: {
                    T3FilterChipLabel(title: activeRootName, isFiltered: false)
                }
            }

            Menu {
                ForEach(FileBrowserSort.allCases) { option in
                    Button {
                        selectedSort = option
                    } label: {
                        if selectedSort == option {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
                Divider()
                Button {
                    showHiddenFiles.toggle()
                } label: {
                    Label(
                        showHiddenFiles ? "Hide Dotfiles" : "Show Dotfiles",
                        systemImage: showHiddenFiles ? "eye.slash" : "eye"
                    )
                }
            } label: {
                T3FilterChipLabel(
                    title: "Sort: \(selectedSort.title)",
                    isFiltered: selectedSort != .name
                )
            }
            .fixedSize(horizontal: true, vertical: false)

            if let parent = listing?.parentPath, !parent.isEmpty {
                Button {
                    navigateToDirectory(parent, clearFile: false)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("Up")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(T3QueuePalette.elevatedSurface)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .stroke(T3QueuePalette.border, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Go to Parent Directory")
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var sidebarBreadcrumbStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(breadcrumbs.enumerated()), id: \.element.id) { idx, crumb in
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(T3QueuePalette.textTertiary)
                        }
                        let isCurrent = (idx == breadcrumbs.count - 1)
                        Button {
                            if !isCurrent {
                                navigateToDirectory(crumb.path, clearFile: false)
                            } else {
                                clearSelectedFile()
                            }
                        } label: {
                            Text(crumb.title)
                                .font(.system(size: 11.5, weight: isCurrent ? .semibold : .medium, design: .monospaced))
                                .foregroundStyle(isCurrent ? T3QueuePalette.textPrimary : T3QueuePalette.textSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3.5)
                                .background(isCurrent ? T3QueuePalette.elevatedSurface : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .id(crumb.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
            }
            .onChange(of: listing?.path) { _, _ in
                if let last = breadcrumbs.last {
                    proxy.scrollTo(last.id, anchor: .trailing)
                }
            }
        }
        .padding(.bottom, 6)
    }

    private func sidebarEnclosingProjectStrip(_ project: GitProjectInfo) -> some View {
        let isBusy = (busyReviewRepoPath == project.repoPath)
        return HStack(spacing: 8) {
            T3RepoMonogramBadge(name: project.repoName, colorKey: project.repoPath, size: 22)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(project.repoName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.accentBlue)
                    Text(project.branch.isEmpty ? "HEAD" : project.branch)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                clearSelectedFile()
            }

            if project.canOpenReview {
                Button {
                    openGitProjectInReviews(project)
                } label: {
                    HStack(spacing: 4) {
                        if isBusy {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        Text("Review")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(T3QueuePalette.accentBlue)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityIdentifier("revue.files.sidebarReviewProjectButton")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(T3QueuePalette.accentBlue.opacity(0.32), lineWidth: 1)
        )
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func sidebarErrorStrip(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(T3QueuePalette.errorRed)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(T3QueuePalette.errorRed)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                directoryError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(T3QueuePalette.errorRed.opacity(0.11))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func sidebarEntryList(collapseAfterFileSelect: Bool) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if isLoadingDirectory && listing == nil {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading workspace files...")
                            .font(.system(size: 13))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                } else if filteredEntries.isEmpty && subfolderSearchResults.isEmpty {
                    sidebarEmptyState
                } else {
                    if !filteredEntries.isEmpty {
                        if !trimmedSearch.isEmpty && !subfolderSearchResults.isEmpty {
                            sidebarSectionLabel("In This Folder")
                        }
                        ForEach(filteredEntries) { entry in
                            sidebarEntryRow(
                                entry,
                                showRelativePath: false,
                                collapseAfterFileSelect: collapseAfterFileSelect
                            )
                        }
                    }

                    if !trimmedSearch.isEmpty && !subfolderSearchResults.isEmpty {
                        sidebarSectionLabel(
                            recursiveSearchTruncated ? "In Subfolders (top matches)" : "In Subfolders (\(subfolderSearchResults.count))"
                        )
                        ForEach(subfolderSearchResults) { entry in
                            sidebarEntryRow(
                                entry,
                                showRelativePath: true,
                                collapseAfterFileSelect: collapseAfterFileSelect
                            )
                        }
                    }
                }

                Color.clear
                    .frame(height: 112)
            }
            .padding(.top, 2)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await loadDirectory(path: currentPath, fallbackToRootOnFailure: false)
        }
    }

    private func sidebarSectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(T3QueuePalette.textSecondary)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }

    private func sidebarEntryRow(
        _ entry: FSEntry,
        showRelativePath: Bool,
        collapseAfterFileSelect: Bool
    ) -> some View {
        let isSelected = (entry.isFile && selectedFilePath == entry.path)
        let isBusy = (busyReviewRepoPath == entry.path)

        return HStack(spacing: 4) {
            Button {
                handleEntryTap(entry, collapseAfterFileSelect: collapseAfterFileSelect)
            } label: {
                HStack(alignment: .center, spacing: 9) {
                    entryIcon(entry)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(entry.name)
                                .font(.system(size: 13.5, weight: (isSelected || entry.isGitRepo) ? .semibold : .regular))
                                .foregroundStyle(entry.hidden ? T3QueuePalette.textSecondary : T3QueuePalette.textPrimary)
                                .lineLimit(1)

                            if entry.isGitRepo && entry.registered {
                                Image(systemName: "paperplane.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(Color.cyan.opacity(0.9))
                            }
                        }

                        entrySubtitle(entry, showRelativePath: showRelativePath)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if entry.isDirectory && !entry.isGitRepo {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(T3QueuePalette.textTertiary)
                    } else if entry.isFile {
                        Text(FileBrowserHelper.formatByteSize(entry.sizeBytes))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.textTertiary)
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, entry.isGitRepo ? 4 : 10)
                .padding(.vertical, 8.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if entry.isGitRepo {
                Button {
                    openGitRepoEntryInReviews(entry)
                } label: {
                    Group {
                        if isBusy {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(T3QueuePalette.accentBlue)
                        } else {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(T3QueuePalette.accentBlue)
                        }
                    }
                    .frame(width: 30, height: 30)
                    .background(T3QueuePalette.accentBlue.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .padding(.trailing, 6)
                .accessibilityLabel("Open \(entry.name) in Reviews")
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isSelected ? T3QueuePalette.elevatedSurface : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(isSelected ? T3QueuePalette.accentBlue.opacity(0.42) : Color.clear, lineWidth: 1)
        )
        .padding(.horizontal, 8)
        .contextMenu {
            entryContextMenu(entry, collapseAfterFileSelect: collapseAfterFileSelect)
        }
    }

    @ViewBuilder
    private func entryIcon(_ entry: FSEntry) -> some View {
        if entry.isGitRepo {
            T3RepoMonogramBadge(name: entry.name, colorKey: entry.path, size: 22)
        } else if entry.isDirectory {
            Image(systemName: "folder.fill")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color(red: 0.42, green: 0.68, blue: 0.96))
                .frame(width: 22, height: 22)
        } else {
            Image(systemName: FileBrowserHelper.symbolName(for: entry))
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(fileIconTint(for: entry))
                .frame(width: 22, height: 22)
        }
    }

    private func fileIconTint(for entry: FSEntry) -> Color {
        if entry.isImage { return Color(red: 0.95, green: 0.68, blue: 0.28) }
        if entry.isMarkdown { return Color(red: 0.40, green: 0.85, blue: 0.94) }
        switch entry.fileExtension {
        case "go": return Color(red: 0.30, green: 0.80, blue: 0.86)
        case "swift": return Color(red: 0.96, green: 0.50, blue: 0.28)
        case "rs": return Color(red: 0.92, green: 0.56, blue: 0.34)
        case "py": return Color(red: 0.94, green: 0.80, blue: 0.32)
        case "c", "h", "cpp", "cc", "hpp": return Color(red: 0.66, green: 0.52, blue: 0.98)
        case "nix": return Color(red: 0.42, green: 0.68, blue: 0.96)
        default: return T3QueuePalette.textSecondary
        }
    }

    @ViewBuilder
    private func entrySubtitle(_ entry: FSEntry, showRelativePath: Bool) -> some View {
        if entry.isGitRepo {
            HStack(spacing: 5) {
                if !entry.gitBranch.isEmpty {
                    Text(entry.gitBranch)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                        .lineLimit(1)
                } else {
                    Text("Git repository")
                        .font(.system(size: 11))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                }
                if entry.gitWorktree {
                    Text("WT")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.queuedAmber)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(T3QueuePalette.queuedAmber.opacity(0.16))
                        .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                }
            }
        } else if showRelativePath && !entry.relativePath.isEmpty {
            Text(entry.relativePath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(T3QueuePalette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        } else if entry.isDirectory {
            let rel = WorkSessionQueueHelper.compactRelativeTime(from: entry.modifiedAt)
            if !rel.isEmpty {
                Text("Folder · \(rel)")
                    .font(.system(size: 11))
                    .foregroundStyle(T3QueuePalette.textTertiary)
                    .lineLimit(1)
            }
        } else {
            let rel = WorkSessionQueueHelper.compactRelativeTime(from: entry.modifiedAt)
            let subtitle = [entry.language, rel].filter { !$0.isEmpty }.joined(separator: " · ")
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textTertiary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func entryContextMenu(_ entry: FSEntry, collapseAfterFileSelect: Bool) -> some View {
        if entry.isGitRepo {
            Button {
                openGitRepoEntryInReviews(entry)
            } label: {
                Label("Open in Reviews", systemImage: "doc.text.magnifyingglass")
            }

            Button {
                addGitRepoToReviewQueue(repoPath: entry.path, repoName: entry.name)
            } label: {
                Label("Add to Review Queue", systemImage: "plus.circle")
            }

            Button {
                branchPickerTarget = BranchPickerTarget(repoPath: entry.path)
            } label: {
                Label("Pick Branch & Base...", systemImage: "arrow.triangle.branch")
            }

            Divider()

            Button {
                navigateToDirectory(entry.path, clearFile: true)
            } label: {
                Label("Browse Files", systemImage: "folder")
            }
        } else if entry.isDirectory {
            Button {
                navigateToDirectory(entry.path, clearFile: true)
            } label: {
                Label("Open Folder", systemImage: "folder")
            }
        } else {
            Button {
                openFileAtPath(entry.path, collapseAfterFileSelect: collapseAfterFileSelect)
            } label: {
                Label("View File", systemImage: "doc.text")
            }
        }

        Divider()

        Button {
            UIPasteboard.general.string = entry.path
        } label: {
            Label("Copy Path", systemImage: "doc.on.doc")
        }
    }

    private var sidebarEmptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(emptyStateText)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(T3QueuePalette.textSecondary)

            if !trimmedSearch.isEmpty || selectedFilter != .all {
                Button("Reset filters") {
                    searchText = ""
                    recursiveResults = []
                    selectedFilter = .all
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(T3QueuePalette.accentBlue)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 18)
    }

    private var emptyStateText: String {
        if !trimmedSearch.isEmpty {
            return "No matches for \"\(trimmedSearch)\"."
        }
        switch selectedFilter {
        case .all: return "This folder is empty."
        case .gitProjects: return "No git projects directly in this folder."
        case .folders: return "No subfolders here."
        case .files: return "No files directly in this folder."
        }
    }

    // MARK: - Sidebar Bottom Filter Dock

    private var sidebarBottomDock: some View {
        VStack(spacing: 6) {
            floatingFilterCapsule
            footerSummaryRow
        }
        .padding(.top, 14)
        .background(
            LinearGradient(
                colors: [
                    T3QueuePalette.sidebarBackground.opacity(0.0),
                    T3QueuePalette.sidebarBackground.opacity(0.92),
                    T3QueuePalette.sidebarBackground,
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        )
    }

    private var floatingFilterCapsule: some View {
        HStack(spacing: 4) {
            capsuleFilterButton(
                filter: .all,
                systemImage: "square.grid.2x2",
                badgeCount: 0,
                badgeColor: T3QueuePalette.accentBlue
            )
            capsuleFilterButton(
                filter: .gitProjects,
                systemImage: "arrow.triangle.branch",
                badgeCount: totalGitRepoCount,
                badgeColor: T3QueuePalette.readyGreen
            )
            capsuleFilterButton(
                filter: .folders,
                systemImage: "folder",
                badgeCount: 0,
                badgeColor: T3QueuePalette.accentBlue
            )
            capsuleFilterButton(
                filter: .files,
                systemImage: "doc.text",
                badgeCount: 0,
                badgeColor: T3QueuePalette.accentBlue
            )
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(T3QueuePalette.secondarySurface.opacity(0.96))
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.55), radius: 12, x: 0, y: 4)
        .padding(.horizontal, 10)
    }

    private func capsuleFilterButton(
        filter: FileBrowserFilter,
        systemImage: String,
        badgeCount: Int,
        badgeColor: Color
    ) -> some View {
        let isSelected = (selectedFilter == filter)
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                selectedFilter = filter
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: systemImage)
                    .font(.system(size: 15.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? T3QueuePalette.accentBlue : T3QueuePalette.textPrimary.opacity(0.85))
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(
                        Capsule()
                            .fill(isSelected ? Color.white.opacity(0.09) : Color.clear)
                    )

                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black.opacity(0.9))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(badgeColor)
                        .clipShape(Capsule())
                        .offset(x: -4, y: 2)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(filter.title)
    }

    private var footerSummaryRow: some View {
        HStack(spacing: 6) {
            Text(footerCountText)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(T3QueuePalette.textSecondary)
                .lineLimit(1)
            Spacer()
            if listing?.truncated == true {
                Text("2000+ cap")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.queuedAmber)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
    }

    private var footerCountText: String {
        if totalGitRepoCount > 0 {
            return "\(totalGitRepoCount) git · \(totalFolderCount) dirs · \(totalFileCount) files"
        }
        return "\(totalFolderCount) folders · \(totalFileCount) files"
    }

    // MARK: - Right Main Pane

    @ViewBuilder
    private var rightPane: some View {
        if let openFile {
            FileReaderPane(
                api: api,
                file: openFile,
                isTabActive: isTabActive,
                isLoadingFile: isLoadingFile,
                isLoadingMoreLines: isLoadingMoreLines,
                isSidebarVisible: isSidebarVisible,
                isReviewActionBusy: openFile.gitProject.map { busyReviewRepoPath == $0.repoPath } ?? false,
                queueBadgeCount: queueBadgeCount,
                onToggleSidebar: toggleSidebar,
                onSelectWorkspaceTab: onSelectTab,
                onRefresh: {
                    Task { await reloadOpenFile() }
                },
                onLoadMoreLines: {
                    Task { await loadMoreLinesForOpenFile() }
                },
                onRevealContainingFolder: {
                    let parentDir = URL(fileURLWithPath: openFile.path).deletingLastPathComponent().path
                    if !parentDir.isEmpty {
                        navigateToDirectory(parentDir, clearFile: false)
                        if !isSidebarVisible {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isSidebarVisible = true
                            }
                        }
                    }
                },
                onOpenGitProjectReview: { project in
                    openGitProjectInReviews(project)
                },
                onPickGitProjectBranch: { project in
                    branchPickerTarget = BranchPickerTarget(repoPath: project.repoPath)
                }
            )
        } else if isLoadingFile, let pendingPath = selectedFilePath {
            loadingFilePane(path: pendingPath)
        } else if let fileError {
            fileErrorPane(message: fileError)
        } else {
            directoryOverviewPane
        }
    }

    private func loadingFilePane(path: String) -> some View {
        VStack(spacing: 0) {
            overviewTopHeaderBar(title: URL(fileURLWithPath: path).lastPathComponent)
            VStack(spacing: 12) {
                ProgressView()
                Text("Opening \(URL(fileURLWithPath: path).lastPathComponent)...")
                    .font(.system(size: 13.5))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
    }

    private func fileErrorPane(message: String) -> some View {
        VStack(spacing: 0) {
            overviewTopHeaderBar(title: "Unable to Open File")
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(T3QueuePalette.queuedAmber)
                Text(message)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                HStack(spacing: 10) {
                    if let path = selectedFilePath {
                        Button("Retry") {
                            openFileAtPath(path, collapseAfterFileSelect: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(T3QueuePalette.accentBlue)
                    }
                    Button("Back to Folder") {
                        clearSelectedFile()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
    }

    private var directoryOverviewPane: some View {
        let entries = filteredEntries
        let gitRepos = entries.filter(\.isGitRepo)
        let plainFolders = entries.filter { $0.isDirectory && !$0.isGitRepo }
        let files = entries.filter(\.isFile)
        let headerTitle = listing.map { $0.relativePath.isEmpty ? activeRootName : $0.relativePath } ?? "Files"

        return VStack(spacing: 0) {
            overviewTopHeaderBar(title: headerTitle)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let directoryError, !directoryError.isEmpty {
                        overviewErrorCard(directoryError)
                    }

                    if let project = listing?.gitProject {
                        gitProjectHeroCard(project)
                    } else if let listing {
                        folderHeroCard(listing, gitCount: gitRepos.count, folderCount: plainFolders.count, fileCount: files.count)
                    }

                    if !gitRepos.isEmpty {
                        overviewGitReposSection(gitRepos)
                    }

                    if !plainFolders.isEmpty {
                        overviewFoldersSection(plainFolders)
                    }

                    if !files.isEmpty {
                        overviewFilesSection(files)
                    }

                    if listing != nil && entries.isEmpty {
                        Text(emptyStateText)
                            .font(.system(size: 14))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
                .frame(maxWidth: 780, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
    }

    private func overviewTopHeaderBar(title: String) -> some View {
        HStack(spacing: 10) {
            T3SidebarToggleButton(
                isSidebarVisible: isSidebarVisible,
                showActiveHighlight: true,
                activeTab: .files,
                queueBadgeCount: queueBadgeCount,
                accessibilityLabel: isSidebarVisible ? "Hide Files Sidebar" : "Show Files Sidebar",
                onToggleSidebar: toggleSidebar,
                onSelectWorkspaceTab: onSelectTab
            )
            .accessibilityIdentifier("revue.files.overviewSidebarButton")

            HStack(spacing: 6) {
                Image(systemName: listing?.gitProject != nil ? "arrow.triangle.branch" : "folder.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(listing?.gitProject != nil ? T3QueuePalette.readyGreen : T3QueuePalette.accentBlue)
                Text(title)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(T3QueuePalette.elevatedSurface)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(T3QueuePalette.border, lineWidth: 1)
            )

            Spacer()

            if let parent = listing?.parentPath, !parent.isEmpty {
                T3CircleIconButton(systemImage: "arrow.turn.left.up", size: 34) {
                    navigateToDirectory(parent, clearFile: true)
                }
                .accessibilityLabel("Parent Folder")
            }

            T3CircleIconButton(systemImage: "arrow.clockwise", size: 34) {
                Task { await loadDirectory(path: currentPath, fallbackToRootOnFailure: false) }
            }
            .accessibilityLabel("Refresh")
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private func gitProjectHeroCard(_ project: GitProjectInfo) -> some View {
        let isBusy = (busyReviewRepoPath == project.repoPath)
        let readmeFullPath = project.hasReadme.isEmpty
            ? ""
            : URL(fileURLWithPath: project.repoPath).appendingPathComponent(project.hasReadme).path

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                T3RepoMonogramBadge(name: project.repoName, colorKey: project.repoPath, size: 38)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(project.repoName)
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(T3QueuePalette.textPrimary)
                            .lineLimit(1)

                        if project.isWorktree {
                            statusTag("WORKTREE", color: T3QueuePalette.queuedAmber)
                        }
                        if project.registered {
                            statusTag("IN REVIEWS", color: Color.cyan)
                        }
                    }

                    Text(project.displayName)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                        .lineLimit(1)
                }

                Spacer()
            }

            gitProjectStatsRow(project)

            if !project.canOpenReview {
                Text("This git repository has no commits yet. Browse files below or commit first to review diffs.")
                    .font(.system(size: 13))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 9) {
                    if project.canOpenReview {
                        Button {
                            openGitProjectInReviews(project)
                        } label: {
                            HStack(spacing: 7) {
                                if isBusy {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(.white)
                                } else {
                                    Image(systemName: "doc.text.magnifyingglass")
                                        .font(.system(size: 12, weight: .bold))
                                }
                                Text("Open in Reviews")
                                    .font(.system(size: 13.5, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 15)
                            .padding(.vertical, 9.5)
                            .background(T3QueuePalette.accentBlue)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                        .accessibilityIdentifier("revue.files.openProjectReviewButton")

                        Button {
                            branchPickerTarget = BranchPickerTarget(repoPath: project.repoPath)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Pick Branch...")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(T3QueuePalette.textPrimary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9.5)
                            .background(T3QueuePalette.elevatedSurface)
                            .clipShape(Capsule())
                            .overlay(
                                Capsule()
                                    .stroke(T3QueuePalette.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)

                        if !project.registered {
                            Button {
                                addGitRepoToReviewQueue(repoPath: project.repoPath, repoName: project.repoName)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11.5, weight: .bold))
                                    Text("Queue")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                .foregroundStyle(T3QueuePalette.textSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9.5)
                                .background(T3QueuePalette.elevatedSurface)
                                .clipShape(Capsule())
                                .overlay(
                                    Capsule()
                                        .stroke(T3QueuePalette.border, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(isBusy)
                        }
                    }

                    if !readmeFullPath.isEmpty {
                        Button {
                            openFileAtPath(readmeFullPath, collapseAfterFileSelect: false)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "doc.richtext")
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text("README")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(Color(red: 0.40, green: 0.85, blue: 0.94))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9.5)
                            .background(Color(red: 0.40, green: 0.85, blue: 0.94).opacity(0.12))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3QueuePalette.secondarySurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(T3QueuePalette.accentBlue.opacity(0.32), lineWidth: 1)
        )
    }

    private func gitProjectStatsRow(_ project: GitProjectInfo) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.accentBlue)
                    Text(project.branch.isEmpty ? "HEAD" : project.branch)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .lineLimit(1)
                }

                if !project.shortHead.isEmpty {
                    Text(project.shortHead)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                }

                if project.commitCount > 0 {
                    let suffix = project.commitCount == 1 ? "commit" : "commits"
                    Text("\(project.commitCount) \(suffix) ahead")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(T3QueuePalette.readyGreen)
                } else if project.canOpenReview {
                    Text("HEAD explore")
                        .font(.system(size: 12))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                }

                if project.dirtyCount > 0 {
                    Text("\(project.dirtyCount) modified")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(T3QueuePalette.queuedAmber)
                }
            }
        }
    }

    private func folderHeroCard(
        _ listing: DirectoryListing,
        gitCount: Int,
        folderCount: Int,
        fileCount: Int
    ) -> some View {
        let folderTitle = listing.relativePath.isEmpty
            ? activeRootName
            : URL(fileURLWithPath: listing.path).lastPathComponent
        let subtitle: String
        if gitCount > 0 {
            subtitle = "\(gitCount) git \(gitCount == 1 ? "project" : "projects") · \(folderCount) \(folderCount == 1 ? "folder" : "folders") · \(fileCount) \(fileCount == 1 ? "file" : "files"). Tap any git project to browse or open directly in Reviews."
        } else {
            subtitle = "\(folderCount) \(folderCount == 1 ? "folder" : "folders") · \(fileCount) \(fileCount == 1 ? "file" : "files") on \(WorkSessionQueueHelper.hostLabel(from: serverURL))."
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color(red: 0.42, green: 0.68, blue: 0.96))
                Text(folderTitle)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineLimit(1)
            }
            Text(subtitle)
                .font(.system(size: 13.5))
                .foregroundStyle(T3QueuePalette.textSecondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3QueuePalette.secondarySurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
    }

    private func overviewGitReposSection(_ repos: [FSEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeaderLabel("GIT PROJECTS (\(repos.count))")
            VStack(spacing: 8) {
                ForEach(repos) { repo in
                    overviewGitRepoCard(repo)
                }
            }
        }
    }

    private func overviewGitRepoCard(_ repo: FSEntry) -> some View {
        let isBusy = (busyReviewRepoPath == repo.path)
        return HStack(spacing: 11) {
            Button {
                navigateToDirectory(repo.path, clearFile: true)
            } label: {
                HStack(spacing: 11) {
                    T3RepoMonogramBadge(name: repo.name, colorKey: repo.path, size: 28)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(repo.name)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(T3QueuePalette.textPrimary)
                                .lineLimit(1)
                            if repo.gitWorktree {
                                statusTag("WT", color: T3QueuePalette.queuedAmber)
                            }
                            if repo.registered {
                                statusTag("SENT", color: Color.cyan)
                            }
                        }
                        Text(repo.gitBranch.isEmpty ? "Git repository" : repo.gitBranch)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                openGitRepoEntryInReviews(repo)
            } label: {
                HStack(spacing: 5) {
                    if isBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    } else {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text("Review")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 6.5)
                .background(T3QueuePalette.accentBlue)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
    }

    private func overviewFoldersSection(_ folders: [FSEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeaderLabel("FOLDERS (\(folders.count))")
            VStack(spacing: 6) {
                ForEach(folders) { folder in
                    overviewFolderRow(folder)
                }
            }
        }
    }

    private func overviewFolderRow(_ folder: FSEntry) -> some View {
        let rel = WorkSessionQueueHelper.compactRelativeTime(from: folder.modifiedAt)
        return Button {
            navigateToDirectory(folder.path, clearFile: true)
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Color(red: 0.42, green: 0.68, blue: 0.96))
                    .frame(width: 24)
                Text(folder.name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineLimit(1)
                Spacer()
                if !rel.isEmpty {
                    Text(rel)
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(T3QueuePalette.textTertiary)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(T3QueuePalette.secondarySurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(T3QueuePalette.border, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func overviewFilesSection(_ files: [FSEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeaderLabel("FILES (\(files.count))")
            VStack(spacing: 6) {
                ForEach(files) { file in
                    overviewFileRow(file)
                }
            }
        }
    }

    private func overviewFileRow(_ file: FSEntry) -> some View {
        Button {
            openFileAtPath(file.path, collapseAfterFileSelect: false)
        } label: {
            HStack(spacing: 11) {
                Image(systemName: FileBrowserHelper.symbolName(for: file))
                    .font(.system(size: 15))
                    .foregroundStyle(fileIconTint(for: file))
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                        .lineLimit(1)
                    if !file.language.isEmpty {
                        Text(file.language)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.textTertiary)
                    }
                }
                Spacer()
                Text(FileBrowserHelper.formatByteSize(file.sizeBytes))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(T3QueuePalette.secondarySurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(T3QueuePalette.border, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sectionHeaderLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(T3QueuePalette.textSecondary)
            .padding(.horizontal, 2)
    }

    private func statusTag(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func overviewErrorCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(T3QueuePalette.queuedAmber)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.queuedAmber)
                Text("Server: \(serverURL)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            }
            Spacer()
        }
        .padding(14)
        .background(T3QueuePalette.queuedAmber.opacity(0.11))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(T3QueuePalette.queuedAmber.opacity(0.32), lineWidth: 1)
        )
    }

    private func queuedToastBanner(_ toast: QueuedToastState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(T3QueuePalette.readyGreen)
            Text("Added \(toast.repoName) to Reviews")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(T3QueuePalette.textPrimary)
            Button("Open") {
                queuedToast = nil
                onOpenReviewById(toast.reviewID)
            }
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(T3QueuePalette.accentBlue)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.55), radius: 14, x: 0, y: 6)
    }

    // MARK: - Actions & Networking

    private func toggleSidebar() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isSidebarVisible.toggle()
        }
    }

    private func handleEntryTap(_ entry: FSEntry, collapseAfterFileSelect: Bool) {
        if entry.isDirectory {
            navigateToDirectory(entry.path, clearFile: true)
        } else {
            openFileAtPath(entry.path, collapseAfterFileSelect: collapseAfterFileSelect)
        }
    }

    private func clearSelectedFile() {
        fileTask?.cancel()
        fileRequestID += 1
        isLoadingFile = false
        selectedFilePath = nil
        openFile = nil
        fileError = nil
    }

    private func navigateToDirectory(_ path: String, clearFile: Bool) {
        hasLoadedInitialDirectory = true
        if clearFile {
            clearSelectedFile()
        }
        if !searchText.isEmpty {
            searchText = ""
            recursiveResults = []
        }
        directoryTask?.cancel()
        directoryTask = Task {
            await loadDirectory(path: path, fallbackToRootOnFailure: false)
        }
    }

    private func openFileAtPath(_ path: String, collapseAfterFileSelect: Bool) {
        let switchingFile = (openFile?.path != path)
        selectedFilePath = path
        if switchingFile {
            openFile = nil
        }
        fileError = nil
        if collapseAfterFileSelect {
            withAnimation(.easeInOut(duration: 0.2)) {
                isSidebarVisible = false
            }
        }
        fileTask?.cancel()
        fileTask = Task {
            await fetchFile(path: path)
        }
    }

    private func loadDirectory(
        path: String,
        fallbackToRootOnFailure: Bool,
        silent: Bool = false
    ) async {
        directoryRequestID += 1
        let reqID = directoryRequestID
        let requestedURL = serverURL
        let requestedShowHidden = showHiddenFiles

        if let cached = LocalSnapshotCache.shared.loadDirectoryListing(
            for: requestedURL,
            path: path,
            showHidden: requestedShowHidden
        ) {
            if listing != cached {
                listing = cached
            }
            currentPath = cached.path
        }

        if !silent {
            isLoadingDirectory = true
        }
        defer {
            if directoryRequestID == reqID {
                isLoadingDirectory = false
            }
        }

        let client = RevueAPIClient(baseURLString: requestedURL)
        do {
            let fetched = try await client.listDirectory(
                path: path.isEmpty ? nil : path,
                showHidden: requestedShowHidden
            )
            guard !Task.isCancelled, directoryRequestID == reqID, serverURL == requestedURL else { return }
            LocalSnapshotCache.shared.saveDirectoryListing(
                fetched,
                for: requestedURL,
                requestedPath: path,
                showHidden: requestedShowHidden
            )
            if listing != fetched {
                listing = fetched
            }
            currentPath = fetched.path
            directoryError = nil
            saveDirectoryPath(fetched.path)
        } catch {
            guard !Task.isCancelled, directoryRequestID == reqID, serverURL == requestedURL else { return }
            if fallbackToRootOnFailure && !path.isEmpty {
                do {
                    let rootFetched = try await client.listDirectory(path: nil, showHidden: requestedShowHidden)
                    guard !Task.isCancelled, directoryRequestID == reqID, serverURL == requestedURL else { return }
                    LocalSnapshotCache.shared.removeDirectoryListing(
                        for: requestedURL,
                        path: path,
                        showHidden: requestedShowHidden
                    )
                    LocalSnapshotCache.shared.saveDirectoryListing(
                        rootFetched,
                        for: requestedURL,
                        requestedPath: "",
                        showHidden: requestedShowHidden
                    )
                    if listing != rootFetched {
                        listing = rootFetched
                    }
                    currentPath = rootFetched.path
                    directoryError = nil
                    saveDirectoryPath(rootFetched.path)
                    return
                } catch {
                    guard !Task.isCancelled, directoryRequestID == reqID, serverURL == requestedURL else { return }
                    if !silent {
                        if listing != nil {
                            directoryError = "Showing cached folder — offline: \(error.localizedDescription)"
                        } else {
                            directoryError = error.localizedDescription
                        }
                    }
                    return
                }
            }
            if !silent {
                if listing != nil {
                    directoryError = "Showing cached folder — offline: \(error.localizedDescription)"
                } else {
                    directoryError = error.localizedDescription
                }
            }
        }
    }

    private func fetchFile(path: String) async {
        fileRequestID += 1
        let reqID = fileRequestID
        isLoadingFile = true
        defer {
            if fileRequestID == reqID {
                isLoadingFile = false
            }
        }
        do {
            let fetched = try await api.readFSFile(path: path)
            guard !Task.isCancelled, fileRequestID == reqID, selectedFilePath == path else { return }
            openFile = fetched
            fileError = nil
        } catch {
            guard !Task.isCancelled, fileRequestID == reqID, selectedFilePath == path else { return }
            openFile = nil
            fileError = error.localizedDescription
        }
    }

    private func reloadOpenFile() async {
        guard let path = selectedFilePath else { return }
        await fetchFile(path: path)
    }

    private func loadMoreLinesForOpenFile() async {
        guard let current = openFile, !isLoadingMoreLines else { return }
        let currentEnd = current.endLine ?? current.lines.count
        guard currentEnd < current.totalLines else { return }
        let nextStart = currentEnd + 1
        let nextEnd = min(current.totalLines, nextStart + 3999)

        isLoadingMoreLines = true
        defer { isLoadingMoreLines = false }
        do {
            let chunk = try await api.readFSFile(
                path: current.path,
                startLine: nextStart,
                endLine: nextEnd
            )
            guard openFile?.path == current.path else { return }
            let mergedLines = current.lines + chunk.lines
            let newEnd = chunk.endLine ?? (currentEnd + chunk.lines.count)
            let stillTruncated = chunk.truncated || (newEnd < chunk.totalLines)
            openFile = FSFileContent(
                path: current.path,
                name: current.name,
                relativePath: current.relativePath,
                language: current.language,
                mimeType: current.mimeType,
                sizeBytes: current.sizeBytes,
                modifiedAt: current.modifiedAt,
                isBinary: current.isBinary,
                isImage: current.isImage,
                isMarkdown: current.isMarkdown,
                truncated: stillTruncated,
                totalLines: chunk.totalLines,
                startLine: current.startLine ?? 1,
                endLine: newEnd,
                lines: mergedLines,
                rawText: current.rawText,
                gitProject: current.gitProject,
                repoRelPath: current.repoRelPath
            )
        } catch {
            activeAlert = FileBrowserAlert(
                title: "Unable to Load More Lines",
                message: error.localizedDescription
            )
        }
    }

    private func scheduleRecursiveSearch(for query: String) {
        recursiveSearchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            recursiveResults = []
            recursiveSearchTruncated = false
            isSearchingRecursive = false
            return
        }
        let searchRoot = currentPath
        let hidden = showHiddenFiles
        let client = api
        recursiveSearchTask = Task {
            try? await Task.sleep(nanoseconds: 240_000_000)
            guard !Task.isCancelled else { return }
            isSearchingRecursive = true
            defer { isSearchingRecursive = false }
            do {
                let res = try await client.searchFS(
                    rootPath: searchRoot.isEmpty ? nil : searchRoot,
                    query: trimmed,
                    showHidden: hidden,
                    limit: 60
                )
                guard !Task.isCancelled, trimmedSearch == trimmed else { return }
                recursiveResults = res.results
                recursiveSearchTruncated = res.truncated
            } catch {
                guard !Task.isCancelled else { return }
                recursiveResults = []
                recursiveSearchTruncated = false
            }
        }
    }

    private func openGitProjectInReviews(_ project: GitProjectInfo) {
        guard project.canOpenReview else { return }
        // Preserve any custom baseRef / compareRef if already registered on this branch.
        if project.registered && !project.reviewId.isEmpty {
            onOpenReviewById(project.reviewId)
            return
        }
        registerAndOpenRepo(repoPath: project.repoPath, branch: project.branch)
    }

    private func openGitRepoEntryInReviews(_ entry: FSEntry) {
        if entry.registered && !entry.reviewId.isEmpty {
            onOpenReviewById(entry.reviewId)
            return
        }
        registerAndOpenRepo(repoPath: entry.path, branch: "")
    }

    private func registerAndOpenRepo(repoPath: String, branch: String) {
        guard busyReviewRepoPath == nil else { return }
        busyReviewRepoPath = repoPath
        let client = api
        Task {
            defer { busyReviewRepoPath = nil }
            do {
                let entry = try await client.registerReview(
                    repoPath: repoPath,
                    branch: branch,
                    baseRef: nil,
                    compareRef: nil
                )
                await loadDirectory(path: currentPath, fallbackToRootOnFailure: false, silent: true)
                onOpenReviewById(entry.id)
            } catch {
                activeAlert = FileBrowserAlert(
                    title: "Unable to Open Git Project",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func addGitRepoToReviewQueue(repoPath: String, repoName: String) {
        guard busyReviewRepoPath == nil else { return }
        busyReviewRepoPath = repoPath
        let client = api
        Task {
            defer { busyReviewRepoPath = nil }
            do {
                let entry = try await client.registerReview(
                    repoPath: repoPath,
                    branch: "",
                    baseRef: nil,
                    compareRef: nil
                )
                await loadDirectory(path: currentPath, fallbackToRootOnFailure: false, silent: true)
                let toast = QueuedToastState(repoName: repoName, reviewID: entry.id)
                queuedToast = toast
                Task {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    if queuedToast == toast {
                        queuedToast = nil
                    }
                }
            } catch {
                activeAlert = FileBrowserAlert(
                    title: "Unable to Add Git Project",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func handleBranchSheetRegistered(entry: RegisteredReviewEntry, openImmediately: Bool) {
        Task {
            await loadDirectory(path: currentPath, fallbackToRootOnFailure: false, silent: true)
        }
        if openImmediately {
            onOpenReviewById(entry.id)
        } else {
            let toast = QueuedToastState(repoName: entry.repoName, reviewID: entry.id)
            queuedToast = toast
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if queuedToast == toast {
                    queuedToast = nil
                }
            }
        }
    }

    private func lastDirectoryStorageKey() -> String {
        Self.lastDirectoryPathDefaultsKeyPrefix + serverURL
    }

    private func loadSavedDirectoryPath() -> String {
        UserDefaults.standard.string(forKey: lastDirectoryStorageKey()) ?? ""
    }

    private func saveDirectoryPath(_ path: String) {
        UserDefaults.standard.set(path, forKey: lastDirectoryStorageKey())
    }
}
