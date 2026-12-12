import RevueCore
import SwiftUI

/// Sheet allowing the reviewer to register any branch from any discovered repository
/// directly into the Reviews Queue via `POST /v1/reviews/register`.
@MainActor
struct AddReviewBranchSheetView: View {
    let api: RevueAPIClient
    var initialRepoPath: String? = nil
    let onRegistered: @MainActor (RegisteredReviewEntry, Bool) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var repos: [RepoInfo] = []
    @State private var isLoadingRepos = false
    @State private var selectedRepo: RepoInfo?
    @State private var repoSearchText: String = ""

    @State private var availableRefs: [String] = []
    @State private var isLoadingRefs = false
    @State private var selectedBranch: String = ""
    @State private var customBranch: String = ""
    @State private var selectedBaseRef: String = ""
    @State private var compareRef: String = ""
    @State private var openImmediately: Bool = true

    @State private var isSubmitting = false
    @State private var errorMessage: String?

    private var filteredRepos: [RepoInfo] {
        let q = repoSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return repos }
        return repos.filter {
            $0.displayName.lowercased().contains(q)
                || $0.name.lowercased().contains(q)
                || $0.currentBranch.lowercased().contains(q)
                || $0.path.lowercased().contains(q)
        }
    }

    private var effectiveBranch: String {
        let custom = customBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        let picked = selectedBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !picked.isEmpty { return picked }
        return selectedRepo?.currentBranch ?? ""
    }

    private var canSubmit: Bool {
        selectedRepo != nil && !effectiveBranch.isEmpty && !isSubmitting
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.errorRed)
                    }
                    .listRowBackground(T3QueuePalette.elevatedSurface)
                }

                repositorySection
                if selectedRepo != nil {
                    branchSection
                    optionsSection
                }
            }
            .scrollContentBackground(.hidden)
            .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
            .navigationTitle("Add Branch to Review Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        submit()
                    } label: {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(openImmediately ? "Add & Open" : "Add")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("revue.addBranch.submitButton")
                }
            }
            .task {
                await loadRepos()
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var repositorySection: some View {
        Section {
            if isLoadingRepos && repos.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading repositories...")
                        .font(.system(size: 13))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                }
            } else if repos.isEmpty {
                Text("No repositories available from revued.")
                    .font(.system(size: 13))
                    .foregroundStyle(T3QueuePalette.textSecondary)
            } else {
                TextField("Filter repositories", text: $repoSearchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 13.5))

                ForEach(filteredRepos) { repo in
                    Button {
                        selectRepo(repo)
                    } label: {
                        HStack(spacing: 10) {
                            T3RepoMonogramBadge(name: repo.displayName, colorKey: repo.path, size: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(repo.displayName)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(T3QueuePalette.textPrimary)
                                    .lineLimit(1)
                                Text("\(repo.currentBranch) · base \(repo.defaultBaseRef)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(T3QueuePalette.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if selectedRepo?.path == repo.path {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(T3QueuePalette.accentBlue)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Text("Repository")
        }
        .listRowBackground(T3QueuePalette.elevatedSurface)
    }

    @ViewBuilder
    private var branchSection: some View {
        Section {
            HStack {
                Text("Branch")
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Spacer()
                if isLoadingRefs {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Menu {
                        ForEach(availableRefs, id: \.self) { ref in
                            Button {
                                selectedBranch = ref
                                customBranch = ""
                            } label: {
                                if ref == selectedBranch && customBranch.isEmpty {
                                    Label(ref, systemImage: "checkmark")
                                } else {
                                    Text(ref)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(selectedBranch.isEmpty ? (selectedRepo?.currentBranch ?? "HEAD") : selectedBranch)
                                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                .foregroundStyle(T3QueuePalette.accentBlue)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(T3QueuePalette.accentBlue)
                        }
                    }
                }
            }

            TextField("Or enter custom branch / ref", text: $customBranch)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.subheadline, design: .monospaced))

            HStack {
                Text("Base ref")
                    .foregroundStyle(T3QueuePalette.textSecondary)
                Spacer()
                Menu {
                    Button {
                        selectedBaseRef = ""
                    } label: {
                        if selectedBaseRef.isEmpty {
                            Label("Auto-detect (\(selectedRepo?.defaultBaseRef ?? "main"))", systemImage: "checkmark")
                        } else {
                            Text("Auto-detect (\(selectedRepo?.defaultBaseRef ?? "main"))")
                        }
                    }
                    if !availableRefs.isEmpty {
                        Divider()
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
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(selectedBaseRef.isEmpty ? "Auto (\(selectedRepo?.defaultBaseRef ?? "main"))" : selectedBaseRef)
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.textPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(T3QueuePalette.textSecondary)
                    }
                }
            }
        } header: {
            Text("Branch & Base")
        }
        .listRowBackground(T3QueuePalette.elevatedSurface)
    }

    @ViewBuilder
    private var optionsSection: some View {
        Section {
            TextField("Compare against (optional, e.g. origin/branch)", text: $compareRef)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.subheadline, design: .monospaced))

            Toggle("Open in reader immediately", isOn: $openImmediately)
        } header: {
            Text("Options")
        } footer: {
            Text("Registers this branch in Revue and places it at the top of your Review Queue.")
        }
        .listRowBackground(T3QueuePalette.elevatedSurface)
    }

    private func selectRepo(_ repo: RepoInfo) {
        selectedRepo = repo
        selectedBranch = repo.currentBranch
        customBranch = ""
        selectedBaseRef = repo.defaultBaseRef
        errorMessage = nil
        Task { await loadRefs(for: repo) }
    }

    private func loadRepos() async {
        isLoadingRepos = true
        defer { isLoadingRepos = false }
        let preferredPath = initialRepoPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        do {
            var fetched = try await api.listRepos()
            if !preferredPath.isEmpty {
                if let match = fetched.first(where: { $0.path == preferredPath }) {
                    repos = fetched
                    selectRepo(match)
                    return
                }
                // Repo may live deeper than ListRepos's depth-2 scan; resolve directly via /v1/repos/refs.
                if let direct = try? await api.listRepoRefs(repoPath: preferredPath) {
                    fetched.insert(direct.repo, at: 0)
                    repos = fetched
                    selectRepo(direct.repo)
                    return
                }
            }
            repos = fetched
            if selectedRepo == nil, let first = fetched.first {
                selectRepo(first)
            }
        } catch {
            if !preferredPath.isEmpty, let direct = try? await api.listRepoRefs(repoPath: preferredPath) {
                repos = [direct.repo]
                selectRepo(direct.repo)
                return
            }
            errorMessage = error.localizedDescription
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
            var seen = Set<String>()
            var refs: [String] = []
            if !repo.currentBranch.isEmpty && seen.insert(repo.currentBranch).inserted {
                refs.append(repo.currentBranch)
            }
            for ref in res.refs {
                if !ref.isEmpty && seen.insert(ref).inserted {
                    refs.append(ref)
                }
            }
            availableRefs = refs
            if selectedBranch.isEmpty {
                selectedBranch = repo.currentBranch
            }
            if selectedBaseRef.isEmpty {
                selectedBaseRef = res.defaultBaseRef
            }
        } catch {
            guard selectedRepo?.path == requestedPath else { return }
            availableRefs = Array(Set([repo.currentBranch, repo.defaultBaseRef].filter { !$0.isEmpty })).sorted()
        }
    }

    private func submit() {
        guard let repo = selectedRepo, !effectiveBranch.isEmpty, !isSubmitting else { return }
        isSubmitting = true
        errorMessage = nil

        let repoPath = repo.path
        let branch = effectiveBranch
        let baseRef = selectedBaseRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmp = compareRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldOpen = openImmediately
        let client = api

        Task {
            defer { isSubmitting = false }
            do {
                let entry = try await client.registerReview(
                    repoPath: repoPath,
                    branch: branch,
                    baseRef: baseRef.isEmpty ? nil : baseRef,
                    compareRef: cmp.isEmpty ? nil : cmp
                )
                onRegistered(entry, shouldOpen)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
