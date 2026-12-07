import RevueCore
import SwiftUI

private struct CompareCategoryGroup: Identifiable, Sendable {
    let id: String
    let title: String
}

@MainActor
struct ComparePickerView: View {
    let reviewId: String
    let repoName: String
    let branch: String
    let api: RevueAPIClient
    let currentAgainstRef: String?
    let currentRelation: String?
    let currentDirectOnly: Bool
    let onSelectTarget: @MainActor (String, Bool) -> Void
    let onClearComparison: @MainActor () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var targetsResponse: CompareTargetsResponse?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var customRef: String = ""
    @State private var directOnly: Bool = false

    private static let categoryOrder: [CompareCategoryGroup] = [
        CompareCategoryGroup(id: "configured", title: "Configured Target"),
        CompareCategoryGroup(id: "remote", title: "GitHub / Remote Branches"),
        CompareCategoryGroup(id: "history", title: "Previously Reviewed / Pushed Heads"),
        CompareCategoryGroup(id: "reflog", title: "Branch Reflog (Pre-Amend / Rebase)"),
        CompareCategoryGroup(id: "branch_commit", title: "Earlier Commits on This Branch"),
        CompareCategoryGroup(id: "ref", title: "Other Branches & Tags"),
    ]

    var body: some View {
        NavigationStack {
            List {
                if let currentAgainstRef {
                    Section("Active Comparison") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Diffing \(branch) against \(currentAgainstRef)")
                                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                .foregroundStyle(.cyan)
                            if let currentRelation {
                                Text("Relation: \(currentRelation)\(currentDirectOnly ? " • direct two-dot diff" : " • merge-tree interdiff")")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Button(role: .destructive) {
                            onClearComparison()
                            dismiss()
                        } label: {
                            Label("Return to Full Branch Review", systemImage: "arrow.uturn.backward")
                        }
                        .accessibilityIdentifier("revue.compare.exitButton")
                    }
                }

                Section {
                    TextField("Commit SHA, branch, or ref (e.g. origin/\(branch))", text: $customRef)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                        .submitLabel(.go)
                        .onSubmit {
                            let trimmed = customRef.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            onSelectTarget(trimmed, directOnly)
                            dismiss()
                        }
                        .accessibilityIdentifier("revue.compare.customRefField")

                    Toggle("Direct two-dot diff (skip merge-tree rebase)", isOn: $directOnly)
                        .accessibilityIdentifier("revue.compare.directToggle")

                    Button {
                        let trimmed = customRef.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        onSelectTarget(trimmed, directOnly)
                        dismiss()
                    } label: {
                        Label("Diff Against Ref", systemImage: "arrow.left.arrow.right")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .disabled(customRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("revue.compare.submitCustomButton")
                } header: {
                    Text("Any Existing Commit or Ref")
                } footer: {
                    Text("Compare \(repoName) @ \(branch) against any commit SHA, remote branch, tag, or revspec. When upstream moved, Revue uses git merge-tree to strip unrelated upstream commits unless direct diff is enabled.")
                }

                if let errorMessage {
                    Section("Target Discovery Error") {
                        Text(errorMessage)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.orange)
                    }
                }

                if isLoading && targetsResponse == nil {
                    Section("Discovered Commits") {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Scanning remote branches, head history & reflog...")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let targets = targetsResponse?.targets {
                    if targets.isEmpty {
                        Section("Discovered Commits") {
                            Text("No other local or remote commits discovered automatically. Enter any commit SHA or ref above.")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(Self.categoryOrder) { group in
                            let items = targets.filter { $0.category == group.id }
                            if !items.isEmpty {
                                Section(group.title) {
                                    ForEach(items) { item in
                                        Button {
                                            onSelectTarget(item.ref, directOnly)
                                            dismiss()
                                        } label: {
                                            HStack(alignment: .top, spacing: 10) {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    HStack(spacing: 6) {
                                                        Text(item.shortSha)
                                                            .font(.system(.caption, design: .monospaced).weight(.bold))
                                                            .padding(.horizontal, 5)
                                                            .padding(.vertical, 2)
                                                            .background(badgeColor(for: item.category).opacity(0.22))
                                                            .foregroundStyle(badgeColor(for: item.category))
                                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                                        Text(item.label)
                                                            .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                                            .foregroundStyle(.primary)
                                                            .lineLimit(1)
                                                    }
                                                    Text(item.subject)
                                                        .font(.system(.caption, design: .monospaced))
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(2)
                                                }
                                                Spacer()
                                                Image(systemName: "chevron.right")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(.vertical, 2)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Diff Against Commit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await loadTargets() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .task {
                directOnly = currentDirectOnly
                if let currentAgainstRef, customRef.isEmpty {
                    customRef = currentAgainstRef
                }
                await loadTargets()
            }
        }
        .preferredColorScheme(.dark)
    }

    private func badgeColor(for category: String) -> Color {
        switch category {
        case "configured": return .cyan
        case "remote": return .green
        case "history": return .purple
        case "reflog": return .orange
        case "branch_commit": return .blue
        default: return .gray
        }
    }

    private func loadTargets() async {
        isLoading = true
        defer { isLoading = false }
        do {
            targetsResponse = try await api.listCompareTargets(reviewId: reviewId)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
