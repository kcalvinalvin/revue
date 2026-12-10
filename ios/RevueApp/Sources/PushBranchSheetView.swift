import RevueCore
import SwiftUI
import UIKit

/// Dedicated modal sheet for pushing a reviewed branch to GitHub (choosing fork/remote,
/// verifying fast-forward vs force-with-lease, two-step confirmation with arming delay,
/// creating or opening a GitHub Pull Request, and optionally removing from Sent Inbox).
@MainActor
struct PushBranchSheetView: View {
    let reviewId: String
    let repoName: String
    let branchName: String
    let api: RevueAPIClient
    let onPushed: @MainActor (PushResult) -> Void
    let onPullRequestCreated: @MainActor (PullRequestInfo) -> Void
    let onUnregistered: (@MainActor () -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var status: PushStatus?
    @State private var isLoading = true
    @State private var isRefreshingRemote = false
    @State private var loadError: String?

    @State private var selectedRemoteName: String = ""
    @State private var remoteBranchDraft: String = ""
    @State private var setUpstream: Bool = true
    @State private var hasInitializedSetUpstream: Bool = false
    @State private var approveAllPending: Bool = false
    @State private var allowRejectedOverride: Bool = false
    @State private var commitsExpanded: Bool = false

    @State private var statusLoadGeneration: Int = 0
    @State private var branchCheckTask: Task<Void, Never>?

    // Two-step confirmation state (600 ms arming delay so accidental taps never push).
    @State private var isConfirmingPush: Bool = false
    @State private var isConfirmArmed: Bool = false
    @State private var armTask: Task<Void, Never>?

    @State private var isPushing: Bool = false
    @State private var pushError: String?
    @State private var lastPushResult: PushResult?

    // GitHub PR composer state
    @State private var showPRComposer: Bool = false
    @State private var prBaseRepo: String = ""
    @State private var prBaseBranch: String = "main"
    @State private var prTitle: String = ""
    @State private var prBody: String = ""
    @State private var prIsDraft: Bool = false
    @State private var isCreatingPR: Bool = false
    @State private var prError: String?
    @State private var activePR: PullRequestInfo?

    @State private var isUnregistering: Bool = false
    @State private var unregisteredDone: Bool = false
    @State private var copiedLabel: String?

    private var canvasBackground: Color {
        Color(red: 0.055, green: 0.062, blue: 0.078)
    }

    private var cardSurface: Color {
        Color(red: 0.11, green: 0.12, blue: 0.145)
    }

    private var wellSurface: Color {
        Color(red: 0.08, green: 0.088, blue: 0.105)
    }

    private var selectedRemote: PushRemoteTarget? {
        guard let status else { return nil }
        if let exact = status.remotes.first(where: { $0.name == selectedRemoteName }) {
            return exact
        }
        if let def = status.remotes.first(where: { $0.name == status.defaultRemote }) {
            return def
        }
        return status.remotes.first
    }

    private var trimmedRemoteBranch: String {
        remoteBranchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isBranchSyncedWithServer: Bool {
        guard let remote = selectedRemote else { return false }
        return !trimmedRemoteBranch.isEmpty && remote.remoteBranch == trimmedRemoteBranch
    }

    private var isEffectivelyPushedUpToDate: Bool {
        if let res = lastPushResult, res.remote == selectedRemote?.name, res.remoteBranch == trimmedRemoteBranch {
            return true
        }
        if isBranchSyncedWithServer, let remote = selectedRemote, remote.isUpToDate {
            return true
        }
        return false
    }

    private var canShowPullRequestSection: Bool {
        guard isBranchSyncedWithServer,
              let remote = selectedRemote,
              remote.allowed,
              let gh = remote.githubRepo,
              !gh.isEmpty else {
            return false
        }
        if activePR != nil { return true }
        if let res = lastPushResult, res.remote == remote.name, res.remoteBranch == trimmedRemoteBranch {
            return true
        }
        return remote.branchExists
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if isLoading && status == nil {
                        loadingCard
                    } else if let loadError, status == nil {
                        errorCard(title: "Could Not Inspect Branch", message: loadError, retry: true)
                    } else if let status {
                        headerCard(status)
                        warningsSection(status)
                        commitsCard(status)
                        destinationCard(status)
                        pushActionSection(status)

                        if let pushError {
                            errorCard(title: "Push Failed", message: pushError, retry: false)
                        }

                        if let result = lastPushResult {
                            pushSuccessCard(result)
                        }

                        if canShowPullRequestSection {
                            pullRequestSection(status)
                        }

                        if status.registered && !unregisteredDone && (isEffectivelyPushedUpToDate || status.isPushedUpToDate || lastPushResult != nil) {
                            cleanupCard
                        } else if unregisteredDone {
                            unregisteredBanner
                        }
                    }
                }
                .padding(16)
            }
            .background(canvasBackground.ignoresSafeArea())
            .navigationTitle("Push to GitHub")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("revue.pushSheet.doneButton")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await loadStatus(remote: selectedRemoteName.isEmpty ? nil : selectedRemoteName, remoteBranch: trimmedRemoteBranch.isEmpty ? nil : trimmedRemoteBranch) }
                    } label: {
                        if isRefreshingRemote {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(isLoading || isRefreshingRemote || isPushing)
                    .accessibilityIdentifier("revue.pushSheet.refreshButton")
                }
            }
            .task {
                await loadStatus(remote: nil, remoteBranch: nil)
            }
            .onDisappear {
                armTask?.cancel()
                branchCheckTask?.cancel()
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Cards

    private var loadingCard: some View {
        HStack(spacing: 12) {
            ProgressView()
                .tint(.cyan)
            VStack(alignment: .leading, spacing: 3) {
                Text("Checking remotes & GitHub status...")
                    .font(.subheadline.weight(.semibold))
                Text("\(repoName) • \(branchName)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func errorCard(title: String, message: String, retry: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            Text(message)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            if retry {
                Button("Retry") {
                    Task { await loadStatus(remote: nil, remoteBranch: nil) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func headerCard(_ st: PushStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(st.repoName)
                    .font(.system(.headline, design: .monospaced).weight(.bold))
                    .lineLimit(1)
                Spacer()
                if let remote = selectedRemote {
                    pushKindBadge(remote)
                }
            }

            HStack(spacing: 8) {
                Label(st.branch, systemImage: "arrow.triangle.branch")
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("•")
                    .foregroundStyle(.secondary)
                Text(st.shortHead)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Text(commitsAheadSummary(st))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                if st.approved > 0 || st.rejected > 0 {
                    Text("✓\(st.approved) ✗\(st.rejected) •\(st.pending)")
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(st.rejected > 0 ? .red : (st.allApproved ? .green : .secondary))
                }
            }

            if let pr = activePR {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.pull")
                        .font(.system(size: 11, weight: .bold))
                    Text("PR #\(pr.number) • \(pr.isDraft ? "DRAFT" : pr.state.uppercased())")
                        .font(.system(.caption2, design: .monospaced).weight(.bold))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.purple.opacity(0.22))
                .foregroundStyle(.purple)
                .clipShape(Capsule())
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func pushKindBadge(_ remote: PushRemoteTarget) -> some View {
        let text: String
        let tint: Color
        if !isBranchSyncedWithServer {
            text = isRefreshingRemote ? "Checking..." : "Check Pending"
            tint = .secondary
        } else if isEffectivelyPushedUpToDate {
            text = "Up to Date"
            tint = .green
        } else {
            text = PushWorkflowHelper.pushKindLabel(remote)
            switch remote.pushKind {
            case "up_to_date", "fast_forward": tint = .green
            case "force_with_lease": tint = .orange
            default: tint = .cyan
            }
        }
        return Text(text.uppercased())
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.22))
            .foregroundStyle(tint)
            .clipShape(Capsule())
    }

    @ViewBuilder
    private func warningsSection(_ st: PushStatus) -> some View {
        if hasWarnings(for: st) {
            VStack(alignment: .leading, spacing: 8) {
                if st.activeAgentEdits > 0 {
                    warningRow(
                        icon: "bolt.slash.fill",
                        color: .red,
                        text: "An agent edit or work session is currently active on this checkout. Wait for it to finish before pushing."
                    )
                }
                if let remote = selectedRemote, !remote.allowed {
                    warningRow(
                        icon: "hand.raised.fill",
                        color: .red,
                        text: "Remote '\(remote.name)' (\(remote.host)) is blocked by the server push allowlist."
                    )
                }
                if PushWorkflowHelper.isDefaultBranch(trimmedRemoteBranch) {
                    warningRow(
                        icon: "exclamationmark.triangle.fill",
                        color: .orange,
                        text: "You are targeting default branch '\(trimmedRemoteBranch)'. Double-check this is intentional."
                    )
                }
                if isBranchSyncedWithServer, let remote = selectedRemote, remote.requiresForceWithLease && !isEffectivelyPushedUpToDate {
                    warningRow(
                        icon: "arrow.triangle.2.circlepath",
                        color: .orange,
                        text: forcePushWarningText(status: st, remote: remote)
                    )
                }
                if st.rejected > 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        warningRow(
                            icon: "xmark.circle.fill",
                            color: .red,
                            text: "\(st.rejected) commit\(st.rejected == 1 ? "" : "s") marked Rejected."
                        )
                        Toggle("Push anyway despite rejected commits", isOn: $allowRejectedOverride)
                            .font(.caption.weight(.semibold))
                            .tint(.orange)
                            .onChange(of: allowRejectedOverride) { _, _ in cancelConfirm() }
                    }
                }
                if st.worktreeDirty {
                    warningRow(
                        icon: "doc.badge.ellipsis",
                        color: .yellow,
                        text: dirtyWorktreeWarningText(st)
                    )
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.11))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.orange.opacity(0.32), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func commitsAheadSummary(_ st: PushStatus) -> String {
        let commitWord = st.commitCount == 1 ? "commit" : "commits"
        let base = st.baseRef.isEmpty ? "base" : st.baseRef
        return "\(st.commitCount) \(commitWord) ahead of \(base)"
    }

    private func hasWarnings(for st: PushStatus) -> Bool {
        let isDefaultTarget = PushWorkflowHelper.isDefaultBranch(trimmedRemoteBranch)
        let hasForce = isBranchSyncedWithServer && selectedRemote?.requiresForceWithLease == true && !isEffectivelyPushedUpToDate
        return st.activeAgentEdits > 0 || st.worktreeDirty || st.rejected > 0 || isDefaultTarget || hasForce || (selectedRemote?.allowed == false)
    }

    private func forcePushWarningText(status st: PushStatus, remote: PushRemoteTarget) -> String {
        let prevSha = remote.remoteShortSha ?? "existing"
        return "Remote \(remote.name)/\(trimmedRemoteBranch) is at \(prevSha) and diverged from local \(st.shortHead). Pushing will run git push --force-with-lease."
    }

    private func dirtyWorktreeWarningText(_ st: PushStatus) -> String {
        let preview = st.dirtyFiles.prefix(4).joined(separator: ", ")
        let more = st.dirtyFiles.count > 4 ? " (+\(st.dirtyFiles.count - 4) more)" : ""
        let fileWord = st.dirtyFiles.count == 1 ? "file" : "files"
        return "Uncommitted local edits (\(st.dirtyFiles.count) \(fileWord): \(preview)\(more)) will not be pushed — only committed HEAD \(st.shortHead)."
    }

    private func remoteMenuRowTitle(_ r: PushRemoteTarget) -> String {
        let suffix = r.isDefault ? " (Recommended)" : (!r.allowed ? " (Blocked)" : "")
        return "\(r.name) — \(r.displayRepoLabel)\(suffix)"
    }

    private func warningRow(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color)
                .padding(.top, 1)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func commitsCard(_ st: PushStatus) -> some View {
        if !st.commits.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        commitsExpanded.toggle()
                    }
                } label: {
                    HStack {
                        Label(
                            "\(st.commits.count) Commit\(st.commits.count == 1 ? "" : "s") to Push",
                            systemImage: "list.bullet.rectangle"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: commitsExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)

                if commitsExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(st.commits) { c in
                            HStack(alignment: .top, spacing: 8) {
                                commitDecisionIcon(c.decision)
                                Text(String(c.shortSha.prefix(8)))
                                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(.cyan)
                                Text(c.subject)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(10)
                    .background(wellSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(14)
            .background(cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    @ViewBuilder
    private func commitDecisionIcon(_ decision: String) -> some View {
        switch decision {
        case "yes":
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.green)
        case "no":
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.red)
        default:
            Image(systemName: "circle")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private func destinationCard(_ st: PushStatus) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Destination")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            if st.remotes.isEmpty {
                Text("No git remotes configured in this repository.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Remote")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    Menu {
                        ForEach(st.remotes) { r in
                            Button {
                                selectRemote(r.name)
                            } label: {
                                Label(
                                    remoteMenuRowTitle(r),
                                    systemImage: r.name == selectedRemote?.name ? "checkmark" : "externaldrive.connected.to.line.below"
                                )
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(selectedRemote?.name ?? "Select remote")
                                        .font(.system(.subheadline, design: .monospaced).weight(.bold))
                                        .foregroundStyle(.primary)
                                    if selectedRemote?.isDefault == true {
                                        Text("RECOMMENDED")
                                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(Color.cyan.opacity(0.2))
                                            .foregroundStyle(.cyan)
                                            .clipShape(Capsule())
                                    }
                                }
                                if let r = selectedRemote {
                                    Text(r.displayRepoLabel)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(wellSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(Color.white.opacity(0.1), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .accessibilityIdentifier("revue.pushSheet.remotePicker")
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Remote Branch")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !st.isDetachedHead && trimmedRemoteBranch != st.branch {
                            Button("Reset") {
                                remoteBranchDraft = st.branch
                                cancelConfirm()
                            }
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.cyan)
                        }
                    }

                    TextField("branch-name", text: $remoteBranchDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.subheadline, design: .monospaced))
                        .padding(10)
                        .background(wellSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(Color.white.opacity(0.1), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .onChange(of: remoteBranchDraft) { _, newValue in
                            handleRemoteBranchEdited(newValue)
                        }
                        .onSubmit {
                            branchCheckTask?.cancel()
                            Task {
                                await loadStatus(
                                    remote: selectedRemoteName.isEmpty ? nil : selectedRemoteName,
                                    remoteBranch: trimmedRemoteBranch.isEmpty ? nil : trimmedRemoteBranch
                                )
                            }
                        }
                        .accessibilityIdentifier("revue.pushSheet.branchField")

                    if let branchErr = PushWorkflowHelper.validateRemoteBranchName(remoteBranchDraft) {
                        Text(branchErr)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }

                Divider()
                    .opacity(0.35)

                if !st.isDetachedHead {
                    Toggle("Set branch upstream (-u)", isOn: $setUpstream)
                        .font(.caption.weight(.medium))
                        .tint(.cyan)
                }

                if st.pending > 0 {
                    Toggle("Also mark \(st.pending) pending commit\(st.pending == 1 ? "" : "s") approved", isOn: $approveAllPending)
                        .font(.caption.weight(.medium))
                        .tint(.green)
                }
            }
        }
        .padding(14)
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func pushActionSection(_ st: PushStatus) -> some View {
        if let remote = selectedRemote {
            if isEffectivelyPushedUpToDate {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Up to date on \(remote.name)/\(trimmedRemoteBranch)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.green)
                        Text("HEAD \(st.shortHead) is already pushed to \(remote.displayRepoLabel).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(14)
                .background(Color.green.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.green.opacity(0.35), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if isConfirmingPush {
                confirmPushCard(status: st, remote: remote)
            } else {
                startPushButtonSection(status: st, remote: remote)
            }
        }
    }

    private func startPushButtonSection(status st: PushStatus, remote: PushRemoteTarget) -> some View {
        let baseBlockReason = PushWorkflowHelper.blockingReason(
            status: st,
            selectedRemote: remote,
            remoteBranch: remoteBranchDraft,
            allowRejected: allowRejectedOverride
        )
        let syncPendingReason: String?
        if baseBlockReason == nil && !isBranchSyncedWithServer {
            syncPendingReason = isRefreshingRemote ? "Checking remote branch on \(remote.name)..." : "Verifying remote branch status..."
        } else {
            syncPendingReason = nil
        }
        let effectiveBlockReason = baseBlockReason ?? syncPendingReason
        let isForce = isBranchSyncedWithServer && remote.requiresForceWithLease
        let buttonTitle = isForce
            ? "Force Push (with lease) to \(remote.name)/\(trimmedRemoteBranch)"
            : "Push to \(remote.name)/\(trimmedRemoteBranch)"
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                armPushConfirmation()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isForce ? "arrow.triangle.2.circlepath" : "arrow.up.circle.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text(buttonTitle)
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(isForce ? .orange : .green)
            .disabled(effectiveBlockReason != nil || isPushing || isRefreshingRemote)
            .accessibilityIdentifier("revue.pushSheet.startPushButton")

            if let effectiveBlockReason {
                Text(effectiveBlockReason)
                    .font(.caption2)
                    .foregroundStyle(baseBlockReason != nil ? .orange : .secondary)
            }
        }
    }

    private func confirmPushCard(status st: PushStatus, remote: PushRemoteTarget) -> some View {
        let isForce = remote.requiresForceWithLease
        let accent: Color = isForce ? .orange : .green
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: isForce ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                    .foregroundStyle(accent)
                Text(isForce ? "Confirm Force Push (--force-with-lease)" : "Confirm Push to GitHub")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(accent)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Repo: \(remote.displayRepoLabel) (\(remote.name))")
                Text("Branch: \(trimmedRemoteBranch)")
                Text("Commit: \(st.shortHead) (\(st.commitCount) commit\(st.commitCount == 1 ? "" : "s"))")
                if isForce, let prev = remote.remoteShortSha, !prev.isEmpty {
                    Text("Rewrites remote: \(prev) → \(st.shortHead)")
                        .foregroundStyle(.orange)
                }
            }
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.primary)

            HStack(spacing: 12) {
                Button("Cancel") {
                    cancelConfirm()
                }
                .buttonStyle(.bordered)
                .disabled(isPushing)
                .accessibilityIdentifier("revue.pushSheet.cancelConfirmButton")

                Spacer()

                Button {
                    Task { await executePush(status: st, remote: remote) }
                } label: {
                    if isPushing {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Pushing...")
                                .font(.subheadline.weight(.bold))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                    } else {
                        Text(isConfirmArmed ? (isForce ? "Confirm Force Push" : "Confirm Push") : "Arming...")
                            .font(.subheadline.weight(.bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .disabled(!isConfirmArmed || isPushing)
                .accessibilityIdentifier("revue.pushSheet.confirmPushButton")
            }
        }
        .padding(14)
        .background(accent.opacity(0.13))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(accent.opacity(0.45), lineWidth: 1.25)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func pushSuccessCard(_ result: PushResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.status == "up_to_date" ? "Already Up to Date" : "Pushed to GitHub")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.green)
                    Text("\(result.remote)/\(result.remoteBranch) @ \(result.shortHead)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                if let urlStr = result.branchUrl, let url = URL(string: urlStr) {
                    Button {
                        UIApplication.shared.open(url)
                    } label: {
                        Label("Open Branch", systemImage: "safari")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.green)

                    Button {
                        copyText(urlStr, label: "Branch URL copied")
                    } label: {
                        Label("Copy URL", systemImage: "doc.on.doc")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let copiedLabel {
                Text(copiedLabel)
                    .font(.caption2)
                    .foregroundStyle(.cyan)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.green.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func pullRequestSection(_ st: PushStatus) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Pull Request", systemImage: "arrow.triangle.pull")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let upstream = st.upstreamRepo, !upstream.isEmpty {
                    Text("\(upstream):\(st.upstreamBaseBranch ?? "main")")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if let pr = activePR {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("#\(pr.number)")
                            .font(.system(.subheadline, design: .monospaced).weight(.bold))
                            .foregroundStyle(.purple)
                        Text(pr.isDraft ? "DRAFT" : pr.state.uppercased())
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.22))
                            .foregroundStyle(.purple)
                            .clipShape(Capsule())
                        Spacer()
                    }
                    Text(pr.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)

                    HStack(spacing: 8) {
                        if let url = URL(string: pr.url) {
                            Button {
                                UIApplication.shared.open(url)
                            } label: {
                                Label("Open PR on GitHub", systemImage: "arrow.up.right.square")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.purple)

                            Button {
                                copyText(pr.url, label: "PR URL copied")
                            } label: {
                                Label("Copy Link", systemImage: "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    if let copiedLabel, lastPushResult == nil {
                        Text(copiedLabel)
                            .font(.caption2)
                            .foregroundStyle(.cyan)
                    }
                }
                .padding(10)
                .background(wellSurface)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            if activePR == nil || activePR?.isOpen == false {
                if showPRComposer {
                    prComposerForm(st)
                } else {
                    HStack(spacing: 8) {
                        if st.ghAvailable {
                            Button {
                                preparePRDraft(st)
                                showPRComposer = true
                            } label: {
                                Label("Create Pull Request", systemImage: "plus.circle.fill")
                                    .font(.caption.weight(.bold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.indigo)
                            .accessibilityIdentifier("revue.pushSheet.openPRComposerButton")
                        }

                        if let compareStr = lastPushResult?.compareUrl ?? selectedRemote?.compareUrl,
                           let compareURL = URL(string: compareStr) {
                            Button {
                                UIApplication.shared.open(compareURL)
                            } label: {
                                Label("Compare on GitHub", systemImage: "safari")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(.cyan)
                        }
                    }
                }
            }

            if let prError {
                Text(prError)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.orange)
            }
        }
        .padding(14)
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func prComposerForm(_ st: PushStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Base Repo")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("owner/repo", text: $prBaseRepo)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.caption, design: .monospaced))
                        .padding(8)
                        .background(wellSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Base Branch")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("main", text: $prBaseBranch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.caption, design: .monospaced))
                        .padding(8)
                        .background(wellSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .frame(width: 120)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Title")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("PR title", text: $prTitle)
                    .font(.subheadline)
                    .padding(8)
                    .background(wellSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Description")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextEditor(text: $prBody)
                    .font(.system(.caption, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 100, maxHeight: 180)
                    .padding(6)
                    .background(wellSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Toggle("Create as Draft PR", isOn: $prIsDraft)
                .font(.caption.weight(.medium))
                .tint(.indigo)

            HStack(spacing: 10) {
                Button("Cancel") {
                    showPRComposer = false
                    prError = nil
                }
                .buttonStyle(.bordered)
                .disabled(isCreatingPR)

                Spacer()

                Button {
                    Task { await submitPullRequest(st) }
                } label: {
                    if isCreatingPR {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Creating PR...")
                        }
                    } else {
                        Label(prIsDraft ? "Create Draft PR" : "Create Pull Request", systemImage: "arrow.triangle.pull")
                            .font(.caption.weight(.bold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
                .disabled(isCreatingPR || prTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("revue.pushSheet.submitPRButton")
            }
        }
    }

    private var cleanupCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Finished reviewing?")
                    .font(.subheadline.weight(.semibold))
                Text("Remove from Sent Inbox (keeps local git branch & worktree).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await unregisterFromSent() }
            } label: {
                if isUnregistering {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text("Remove from Sent")
                        .font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(.bordered)
            .tint(.secondary)
            .disabled(isUnregistering)
            .accessibilityIdentifier("revue.pushSheet.removeFromSentButton")
        }
        .padding(14)
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var unregisteredBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
            Text("Removed from Sent Inbox. Your local git branch was kept intact.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Actions

    private func loadStatus(remote: String?, remoteBranch: String?) async {
        statusLoadGeneration += 1
        let gen = statusLoadGeneration
        if status == nil {
            isLoading = true
        } else {
            isRefreshingRemote = true
        }
        loadError = nil
        defer {
            if gen == statusLoadGeneration {
                isLoading = false
                isRefreshingRemote = false
            }
        }
        do {
            let st = try await api.getPushStatus(
                reviewId: reviewId,
                remote: remote,
                remoteBranch: remoteBranch,
                refresh: true
            )
            guard gen == statusLoadGeneration else { return }
            status = st
            if selectedRemoteName.isEmpty || !st.remotes.contains(where: { $0.name == selectedRemoteName }) {
                selectedRemoteName = st.defaultRemote.isEmpty ? (st.remotes.first?.name ?? "") : st.defaultRemote
            }
            if remoteBranchDraft.isEmpty {
                if let lastBranch = st.lastPushedBranch, !lastBranch.isEmpty, st.isDetachedHead {
                    remoteBranchDraft = lastBranch
                } else if !st.isDetachedHead {
                    remoteBranchDraft = st.branch
                }
            }
            if !hasInitializedSetUpstream {
                setUpstream = st.defaultSetUpstream
                hasInitializedSetUpstream = true
            }
            activePR = st.pullRequest
            preparePRDraft(st)
        } catch {
            guard gen == statusLoadGeneration else { return }
            loadError = error.localizedDescription
        }
    }

    private func handleRemoteBranchEdited(_ newValue: String) {
        cancelConfirm()
        pushError = nil
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let res = lastPushResult, res.remoteBranch != trimmed {
            lastPushResult = nil
        }
        if selectedRemote?.remoteBranch != trimmed {
            activePR = nil
        }
        branchCheckTask?.cancel()
        guard status != nil,
              selectedRemote?.remoteBranch != trimmed,
              PushWorkflowHelper.validateRemoteBranchName(trimmed) == nil else {
            return
        }
        let remoteToCheck = selectedRemoteName.isEmpty ? nil : selectedRemoteName
        branchCheckTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            await loadStatus(remote: remoteToCheck, remoteBranch: trimmed)
        }
    }

    private func selectRemote(_ name: String) {
        guard name != selectedRemoteName else { return }
        branchCheckTask?.cancel()
        selectedRemoteName = name
        hasInitializedSetUpstream = false
        prBaseRepo = ""
        activePR = nil
        cancelConfirm()
        pushError = nil
        lastPushResult = nil
        Task {
            await loadStatus(
                remote: name,
                remoteBranch: trimmedRemoteBranch.isEmpty ? nil : trimmedRemoteBranch
            )
        }
    }

    private func armPushConfirmation() {
        armTask?.cancel()
        pushError = nil
        isConfirmingPush = true
        isConfirmArmed = false
        armTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            isConfirmArmed = true
        }
    }

    private func cancelConfirm() {
        armTask?.cancel()
        isConfirmingPush = false
        isConfirmArmed = false
    }

    private func executePush(status st: PushStatus, remote: PushRemoteTarget) async {
        isPushing = true
        pushError = nil
        defer {
            isPushing = false
        }
        do {
            let sameBranchAsLoaded = (trimmedRemoteBranch == remote.remoteBranch)
            let result = try await api.pushBranch(
                reviewId: reviewId,
                expectedHeadSha: st.headSha,
                remote: remote.name,
                remoteBranch: trimmedRemoteBranch,
                forceWithLease: sameBranchAsLoaded ? remote.requiresForceWithLease : false,
                expectedRemoteSha: sameBranchAsLoaded ? remote.remoteHeadSha : nil,
                setUpstream: st.isDetachedHead ? nil : setUpstream,
                approveAll: approveAllPending,
                allowUnapproved: true,
                allowRejected: allowRejectedOverride
            )
            cancelConfirm()
            lastPushResult = result
            if let pr = result.pullRequest {
                activePR = pr
            }
            onPushed(result)
            await loadStatus(remote: remote.name, remoteBranch: trimmedRemoteBranch)
        } catch {
            cancelConfirm()
            pushError = error.localizedDescription
            // Refresh status in case remote branch diverged or HEAD moved so UI updates immediately.
            await loadStatus(remote: remote.name, remoteBranch: trimmedRemoteBranch)
        }
    }

    private func preparePRDraft(_ st: PushStatus) {
        if prBaseRepo.isEmpty {
            prBaseRepo = st.upstreamRepo ?? selectedRemote?.githubRepo ?? ""
        }
        if let baseBr = st.upstreamBaseBranch, !baseBr.isEmpty {
            prBaseBranch = baseBr
        }
        if prTitle.isEmpty {
            prTitle = st.suggestedPrTitle ?? st.branch
        }
        if prBody.isEmpty {
            prBody = st.suggestedPrBody ?? ""
        }
    }

    private func submitPullRequest(_ st: PushStatus) async {
        guard let remote = selectedRemote else { return }
        isCreatingPR = true
        prError = nil
        defer { isCreatingPR = false }
        do {
            let created = try await api.createPullRequest(
                reviewId: reviewId,
                remote: remote.name,
                remoteBranch: trimmedRemoteBranch,
                baseRepo: prBaseRepo.trimmingCharacters(in: .whitespacesAndNewlines),
                baseBranch: prBaseBranch.trimmingCharacters(in: .whitespacesAndNewlines),
                title: prTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                body: prBody,
                draft: prIsDraft
            )
            activePR = created
            showPRComposer = false
            onPullRequestCreated(created)
        } catch {
            prError = error.localizedDescription
        }
    }

    private func unregisterFromSent() async {
        isUnregistering = true
        defer { isUnregistering = false }
        do {
            try await api.unregisterReview(reviewId: reviewId)
            unregisteredDone = true
            onUnregistered?()
        } catch {
            pushError = error.localizedDescription
        }
    }

    private func copyText(_ text: String, label: String) {
        UIPasteboard.general.string = text
        copiedLabel = label
    }
}
