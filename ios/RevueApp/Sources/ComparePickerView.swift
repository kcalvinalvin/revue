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
    let activeSession: CompareSessionState?
    let isLightTheme: Bool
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
        CompareCategoryGroup(id: "remote", title: "Remote Branch (GitHub)"),
        CompareCategoryGroup(id: "history", title: "Previously Reviewed / Pushed"),
        CompareCategoryGroup(id: "reflog", title: "Recent Branch States (Reflog)"),
        CompareCategoryGroup(id: "branch_commit", title: "Earlier Commits on This Branch"),
        CompareCategoryGroup(id: "ref", title: "Other Branches & Tags"),
    ]

    var body: some View {
        NavigationStack {
            List {
                if let session = activeSession {
                    activeComparisonSection(session)
                }

                // Compact 1-row custom ref entry so discovered 1-tap targets stay above the fold.
                Section {
                    HStack(spacing: 8) {
                        TextField("SHA, branch, or ref (e.g. origin/\(branch))", text: $customRef)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.subheadline, design: .monospaced))
                            .submitLabel(.go)
                            .onSubmit { submitCustomRef() }
                            .accessibilityIdentifier("revue.compare.customRefField")

                        Button("Diff") {
                            submitCustomRef()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.indigo)
                        .controlSize(.small)
                        .disabled(customRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("revue.compare.submitCustomButton")
                    }
                } header: {
                    Text("Custom Commit or Ref")
                }

                if let errorMessage {
                    Section("Target Discovery Error") {
                        Text(errorMessage)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.orange)
                    }
                }

                if isLoading && targetsResponse == nil {
                    Section("Suggested Targets") {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Scanning remote branches, head history & reflog…")
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let targets = targetsResponse?.targets {
                    if targets.isEmpty {
                        Section("Suggested Targets") {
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
                                        targetRow(item)
                                    }
                                }
                            }
                        }
                    }
                }

                Section {
                    Toggle("Raw two-dot diff (don't strip upstream)", isOn: $directOnly)
                        .font(.subheadline)
                        .accessibilityIdentifier("revue.compare.directToggle")
                } header: {
                    Text("Diff Method")
                } footer: {
                    Text("By default, Revue uses git merge-tree to strip unrelated upstream commits when \(repoName) @ \(branch) was rebased. Enable raw diff to compare trees directly.")
                }
            }
            .navigationTitle("Compare Changes")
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
                    .accessibilityLabel("Refresh targets")
                }
            }
            .task {
                if let session = activeSession {
                    directOnly = session.directOnly
                }
                await loadTargets()
            }
        }
        .preferredColorScheme(isLightTheme ? .light : .dark)
    }

    @ViewBuilder
    private func activeComparisonSection(_ session: CompareSessionState) -> some View {
        let resp = session.response
        let targetText = ComparePresentation.targetLabel(
            againstRef: resp.againstRef,
            againstSha: resp.againstSha,
            againstShortSha: resp.againstShortSha,
            includeSha: true
        )
        let relationText = ComparePresentation.relationLabel(
            relation: resp.relation,
            baseMovedCommits: resp.baseMovedCommits,
            netDiffMethod: resp.netDiffMethod,
            directOnly: session.directOnly
        )
        let badges = ComparePresentation.summaryBadges(for: resp.summary)

        Section("Active Comparison") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.indigo)
                    Text("\(branch) vs \(targetText)")
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }

                HStack(spacing: 5) {
                    if session.isConflictFallback {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Text(relationText)
                        .font(.caption)
                        .foregroundStyle(session.isConflictFallback ? .orange : .secondary)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(badges) { badge in
                            Text(badge.label)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(statusColor(badge.status).opacity(0.18))
                                .foregroundStyle(statusColor(badge.status))
                                .clipShape(Capsule())
                        }
                        if resp.summary.netAdded > 0 || resp.summary.netDeleted > 0 {
                            Text("+\(resp.summary.netAdded) -\(resp.summary.netDeleted)")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.vertical, 2)

            if directOnly != session.directOnly {
                Button {
                    onSelectTarget(resp.againstRef, directOnly)
                    dismiss()
                } label: {
                    Label(
                        directOnly ? "Reload Current Target with Raw Diff" : "Reload Current Target with Merge-Tree",
                        systemImage: "arrow.clockwise"
                    )
                }
            }

            Button(role: .destructive) {
                onClearComparison()
                dismiss()
            } label: {
                Label("Exit Compare Mode", systemImage: "arrow.uturn.backward")
            }
            .accessibilityIdentifier("revue.compare.exitButton")
        }
    }

    private func targetRow(_ item: CompareTarget) -> some View {
        let isActive = (activeSession?.response.againstSha == item.sha)
        let relativeTime = ComparePresentation.relativeTimestamp(item.timestamp)

        return Button {
            onSelectTarget(item.ref, directOnly)
            dismiss()
        } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(item.shortSha)
                            .font(.system(.caption, design: .monospaced).weight(.bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(badgeColor(for: item.category).opacity(0.22))
                            .foregroundStyle(badgeColor(for: item.category))
                            .clipShape(RoundedRectangle(cornerRadius: 4))

                        Text(item.label)
                            .font(.system(.subheadline, design: .monospaced).weight(isActive ? .bold : .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if let relativeTime {
                            Text(relativeTime)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text(item.subject)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(.indigo)
                        .padding(.top, 2)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 4)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
    }

    private func submitCustomRef() {
        let trimmed = customRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSelectTarget(trimmed, directOnly)
        dismiss()
    }

    private func badgeColor(for category: String) -> Color {
        switch category {
        case "configured": return .indigo
        case "remote": return .green
        case "history": return .purple
        case "reflog": return .orange
        case "branch_commit": return .blue
        default: return .gray
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "reworked": return .orange
        case "new": return .green
        case "dropped": return .red
        case "message_only": return .purple
        default: return .secondary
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
