import RevueCore
import SwiftUI

/// Right-pane T3-Code obsidian canvas shown in the Reviews tab when no diff is currently open.
/// Surfaces the ordered Review Queue ("Up Next"), active Whisper setup prompts, server status,
/// and the bundled offline `btcd` fixture so starting or resuming a review takes one tap.
@MainActor
struct ReviewOverviewPane: View {
    let serverURL: String
    let isSidebarVisible: Bool
    let isLoading: Bool
    let errorMessage: String?
    let queuedReviews: [ReviewSummary]
    let activeBranches: [ReviewSummary]
    let totalReviewCount: Int
    var queueBadgeCount: Int = 0
    var companionMode: CompanionThreadMode = .hidden
    var hasUnsentThreadDraft: Bool = false
    let showWhisperBanner: Bool
    let localWhisperModel: LocalWhisperModel
    @ObservedObject var whisperEngine: LocalWhisperEngine

    let onToggleSidebar: @MainActor () -> Void
    var onSelectWorkspaceTab: (@MainActor (RevueWorkspaceTab) -> Void)? = nil
    var onToggleCompanionThread: (@MainActor () -> Void)? = nil
    var onOpenNewCompanionThread: (@MainActor () -> Void)? = nil
    let onSelectReview: @MainActor (ReviewSummary) -> Void
    let onOpenBundledBTCD: @MainActor () -> Void
    let onOpenAddBranch: @MainActor () -> Void
    let onOpenSettings: @MainActor () -> Void
    let onRefresh: @MainActor () -> Void

    private var hostLabel: String {
        WorkSessionQueueHelper.hostLabel(from: serverURL)
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeaderBar
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let errorMessage, !errorMessage.isEmpty {
                        errorCard(errorMessage)
                    }

                    if showWhisperBanner {
                        whisperBannerCard
                    }

                    heroSection

                    if !queuedReviews.isEmpty {
                        upNextSection
                    } else if !activeBranches.isEmpty {
                        recentBranchesSection
                    }

                    bundledFixtureSection
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
                .frame(maxWidth: 740, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
    }

    // MARK: - Top Header Bar

    private var topHeaderBar: some View {
        HStack(spacing: 10) {
            T3SidebarToggleButton(
                isSidebarVisible: isSidebarVisible,
                showActiveHighlight: true,
                activeTab: .reviews,
                queueBadgeCount: queueBadgeCount,
                accessibilityLabel: isSidebarVisible ? "Hide Reviews Sidebar" : "Show Reviews Sidebar",
                onToggleSidebar: onToggleSidebar,
                onSelectWorkspaceTab: onSelectWorkspaceTab
            )
            .accessibilityIdentifier("revue.overview.sidebarButton")

            HStack(spacing: 6) {
                Circle()
                    .fill(errorMessage == nil ? T3QueuePalette.readyGreen : T3QueuePalette.errorRed)
                    .frame(width: 7, height: 7)
                Text(hostLabel)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .lineLimit(1)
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

            if let onToggleCompanionThread {
                let openFullThreads: (@MainActor () -> Void)? = {
                    guard let selectTab = onSelectWorkspaceTab else { return nil }
                    return { @MainActor in selectTab(.threads) }
                }()
                T3CompanionThreadToggleButton(
                    companionMode: companionMode,
                    badgeCount: queueBadgeCount,
                    hasLinkedThread: false,
                    hasUnsentDraft: hasUnsentThreadDraft,
                    onTap: onToggleCompanionThread,
                    onOpenFullThreads: openFullThreads,
                    onNewThread: onOpenNewCompanionThread
                )
            }

            T3CircleIconButton(systemImage: "plus", size: 34) {
                onOpenAddBranch()
            }
            .accessibilityLabel("Add Branch to Review Queue")

            if isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(T3QueuePalette.textSecondary)
                    .frame(width: 34, height: 34)
                    .background(T3QueuePalette.elevatedSurface)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .stroke(T3QueuePalette.border, lineWidth: 1)
                    )
                    .accessibilityLabel("Refreshing Reviews")
            } else {
                T3CircleIconButton(systemImage: "arrow.clockwise", size: 34) {
                    onRefresh()
                }
                .accessibilityLabel("Refresh Reviews")
            }

            T3CircleIconButton(systemImage: "gearshape", size: 34) {
                onOpenSettings()
            }
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(T3QueuePalette.hairline)
                .frame(height: 0.5)
        }
    }

    // MARK: - Hero

    private var heroSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(queuedReviews.isEmpty ? "Pick a branch to review" : "Your Review Queue")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(T3QueuePalette.textPrimary)

            Text(heroSubtitle)
                .font(.system(size: 14))
                .foregroundStyle(T3QueuePalette.textSecondary)

            HStack(spacing: 10) {
                if let first = queuedReviews.first {
                    Button {
                        onSelectReview(first)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text("Start #1 · \(first.repoName)")
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(T3QueuePalette.accentBlue)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("revue.overview.startFirstButton")
                }

                Button {
                    onOpenAddBranch()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Add Branch")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(T3QueuePalette.textPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(T3QueuePalette.elevatedSurface)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .stroke(T3QueuePalette.border, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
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

    private var heroSubtitle: String {
        if isLoading && totalReviewCount == 0 {
            return "Connecting to revued on \(hostLabel)..."
        }
        if !queuedReviews.isEmpty {
            let suffix = queuedReviews.count == 1 ? "branch" : "branches"
            return "\(queuedReviews.count) \(suffix) queued in order. Tap any row in the sidebar to switch instantly without leaving the reader."
        }
        if totalReviewCount > 0 {
            return "\(totalReviewCount) local repositories discovered on \(hostLabel). Pin any branch to build an ordered Review Queue."
        }
        return "Choose a branch from the sidebar, add one to your Review Queue, or test offline with the bundled btcd fixture."
    }

    // MARK: - Up Next Cards

    private var upNextSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("UP NEXT")
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(T3QueuePalette.textSecondary)
                .padding(.horizontal, 2)

            VStack(spacing: 8) {
                ForEach(Array(queuedReviews.prefix(4).enumerated()), id: \.element.id) { idx, rev in
                    reviewQuickCard(rev, position: idx + 1)
                }
            }
        }
    }

    private var recentBranchesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("RECENT ACTIVE BRANCHES")
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(T3QueuePalette.textSecondary)
                .padding(.horizontal, 2)

            VStack(spacing: 8) {
                ForEach(activeBranches.prefix(4)) { rev in
                    reviewQuickCard(rev, position: nil)
                }
            }
        }
    }

    private func reviewQuickCard(_ rev: ReviewSummary, position: Int?) -> some View {
        let relTime = WorkSessionQueueHelper.compactRelativeTime(from: rev.updatedAt)
        return Button {
            onSelectReview(rev)
        } label: {
            HStack(spacing: 11) {
                T3RepoMonogramBadge(name: rev.repoName, colorKey: rev.repoPath, size: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if let position {
                            Text("#\(position)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(T3QueuePalette.queuedAmber)
                        }
                        Text(rev.repoName)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(T3QueuePalette.textPrimary)
                            .lineLimit(1)

                        if let pr = rev.prNumber, pr > 0 {
                            Text("PR #\(pr)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.purple.opacity(0.24))
                                .foregroundStyle(.purple)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                    }

                    Text("\(rev.branch) · \(rev.shortHead)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 3) {
                    Text(rev.commitCount > 0 ? "\(rev.commitCount)c" : "HEAD")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(T3QueuePalette.textPrimary)

                    if !relTime.isEmpty {
                        Text(relTime)
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(T3QueuePalette.textSecondary)
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(T3QueuePalette.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(T3QueuePalette.elevatedSurface)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(T3QueuePalette.border, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bundled Offline Fixture

    private var bundledFixtureSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("OFFLINE FIXTURE")
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(T3QueuePalette.textSecondary)
                .padding(.horizontal, 2)

            Button {
                onOpenBundledBTCD()
            } label: {
                HStack(spacing: 11) {
                    T3RepoMonogramBadge(name: "btcd", colorKey: "bundled-btcd", size: 28)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("btcd — 12-commit Stage 1/2 fixture")
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.textPrimary)
                            .lineLimit(1)
                        Text("05585e03..7fd50798 · 32 files · 6,703 lines")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(T3QueuePalette.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textTertiary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(T3QueuePalette.secondarySurface)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(T3QueuePalette.border, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("revue.inbox.bundledBTCD")
        }
    }

    // MARK: - Error & Whisper Cards

    private func errorCard(_ message: String) -> some View {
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

    private var whisperBannerCard: some View {
        let model = localWhisperModel
        return VStack(alignment: .leading, spacing: 8) {
            switch whisperEngine.phase {
            case let .downloading(active, progress) where active == model:
                HStack {
                    Text("Downloading \(model.shortName)...")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(T3QueuePalette.textPrimary)
                    Spacer()
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .foregroundStyle(T3QueuePalette.accentBlue)
                }
                ProgressView(value: progress)
                    .tint(T3QueuePalette.accentBlue)
                HStack {
                    Text("One-time download · uses server Whisper until ready")
                        .font(.caption2)
                        .foregroundStyle(T3QueuePalette.textSecondary)
                    Spacer()
                    Button("Cancel", role: .destructive) {
                        whisperEngine.cancelActivePreparation()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
                }

            case let .specializing(active) where active == model:
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(T3QueuePalette.accentBlue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Optimizing \(model.shortName) for Neural Engine...")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(T3QueuePalette.textPrimary)
                        Text("One-time CoreML compilation on this iPad")
                            .font(.caption2)
                            .foregroundStyle(T3QueuePalette.textSecondary)
                    }
                    Spacer()
                    Button("Cancel", role: .destructive) {
                        whisperEngine.cancelActivePreparation()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
                }

            case let .loading(active) where active == model:
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(T3QueuePalette.accentBlue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Loading \(model.shortName) into iPad memory...")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(T3QueuePalette.textPrimary)
                        Text("Using server Whisper until ready")
                            .font(.caption2)
                            .foregroundStyle(T3QueuePalette.textSecondary)
                    }
                    Spacer()
                    Button("Cancel", role: .destructive) {
                        whisperEngine.cancelActivePreparation()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
                }

            case let .failed(active, message) where active == model:
                Text("Failed to prepare \(model.shortName): \(message)")
                    .font(.caption)
                    .foregroundStyle(T3QueuePalette.queuedAmber)
                Button {
                    whisperEngine.startDownloadAndLoad(model: model)
                } label: {
                    Label(
                        whisperEngine.isDownloaded(model) ? "Retry Loading \(model.shortName)" : "Retry Download (\(model.approxSizeLabel))",
                        systemImage: "arrow.clockwise"
                    )
                    .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .tint(T3QueuePalette.accentBlue)

            default:
                if let crash = whisperEngine.crashRecord(for: model) {
                    Text("On-device \(model.shortName) paused after an earlier crash during \(crash.operation.displayLabel) — using server Whisper.")
                        .font(.caption)
                        .foregroundStyle(T3QueuePalette.queuedAmber)
                    Button {
                        whisperEngine.startDownloadAndLoad(model: model)
                    } label: {
                        Label("Retry \(model.shortName)", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .tint(T3QueuePalette.accentBlue)
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Download \(model.shortName) (\(model.approxSizeLabel))")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(T3QueuePalette.textPrimary)
                            Text("One-time download for fast local dictation on iPad. Uses server Whisper until ready.")
                                .font(.caption2)
                                .foregroundStyle(T3QueuePalette.textSecondary)
                        }
                        Spacer()
                        Button("Download") {
                            whisperEngine.startDownloadAndLoad(model: model)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(T3QueuePalette.accentBlue)
                        .controlSize(.small)
                        .accessibilityIdentifier("revue.inbox.downloadWhisperButton")
                    }
                }
            }
        }
        .padding(14)
        .background(T3QueuePalette.elevatedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(T3QueuePalette.border, lineWidth: 1)
        )
    }
}
