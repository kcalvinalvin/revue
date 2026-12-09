import CoreText
import RevueCore
import SwiftUI
import UIKit

enum SelectedReviewTarget: Identifiable, Sendable {
    case live(ReviewSummary)
    case bundledBTCD

    var id: String {
        switch self {
        case let .live(summary): return summary.id
        case .bundledBTCD: return "bundled-btcd-12"
        }
    }
}

struct InboxView: View {
    @Environment(\.scenePhase) private var scenePhase

    @State private var serverURL: String = UserDefaults.standard.string(forKey: RevueAPIClient.serverURLDefaultsKey) ?? RevueAPIClient.defaultServerURL
    @State private var reviews: [ReviewSummary] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var activeTarget: SelectedReviewTarget?
    @State private var pendingRestoreCommitSha: String?
    @State private var pendingRestoreQuestionId: String?
    @State private var hasAttemptedSessionRestore = false
    @State private var showSettings = false

    @State private var draftServerURL: String = ""
    @State private var draftFontSizePt: Int = Tunables.default.fontSizePt
    @State private var draftSliderValue: Double = Double(Tunables.default.fontSizePt)
    @State private var draftHasExplicitFontSize: Bool = false
    @State private var draftAutoSaveFontSize: Bool = true
    @State private var draftAgentBackend: String = ""
    @State private var draftTheme: String = "molokai"
    @State private var draftShowDecisionControls: Bool = false
    @State private var draftShowReadingGuide: Bool = false
    @State private var draftShowThumbRail: Bool = false
    @State private var draftRailSide: RailSide? = nil
    @State private var savedDefaultFontSizePt: Int? = ReaderPreferencesStore.load().defaultFontSizePt

    private static let fontSizePresets = [10, 11, 12, 13, 15]

    private static func compactRefLabel(_ ref: String) -> String {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        let isHex = trimmed.count >= 20 && trimmed.allSatisfy { $0.isHexDigit }
        if isHex {
            return String(trimmed.prefix(8))
        }
        if trimmed.count > 18 {
            return String(trimmed.prefix(15)) + "..."
        }
        return trimmed
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section("Server Status") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(errorMessage)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.orange)
                            Text("Server: \(serverURL)")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Live Branches & Local Repos (\(serverHostLabel))") {
                    if isLoading && reviews.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Connecting to revued over Tailscale...")
                                .font(.system(.subheadline, design: .monospaced))
                        }
                    } else if reviews.isEmpty {
                        Text("No live reviews loaded. Pull to refresh or check revued on NixOS.")
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(reviews) { rev in
                            Button {
                                pendingRestoreCommitSha = nil
                                pendingRestoreQuestionId = nil
                                activeTarget = .live(rev)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            if rev.registered {
                                                Text("SENT")
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(Color.cyan.opacity(0.22))
                                                    .foregroundStyle(.cyan)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            }
                                            if rev.runningQuestions > 0 || rev.queuedQuestions > 0 {
                                                Text(Self.askBadgeLabel(running: rev.runningQuestions, queued: rev.queuedQuestions))
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(Color.indigo.opacity(0.28))
                                                    .foregroundStyle(.indigo)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            }
                                            if rev.runningEdits > 0 || rev.queuedEdits > 0 {
                                                Text(Self.editBadgeLabel(running: rev.runningEdits, queued: rev.queuedEdits))
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(Color.teal.opacity(0.28))
                                                    .foregroundStyle(.teal)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            }
                                            if let cmpRef = rev.compareRef, !cmpRef.isEmpty {
                                                Text("vs \(Self.compactRefLabel(cmpRef))")
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(Color.indigo.opacity(0.32))
                                                    .foregroundStyle(.indigo)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                                    .lineLimit(1)
                                            }
                                            Text(rev.repoName)
                                                .font(.system(.headline, design: .monospaced))
                                                .foregroundStyle(.primary)
                                        }
                                        Text("\(rev.branch)  •  \(rev.shortHead)")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 3) {
                                        Text("\(rev.commitCount) commits")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.primary)
                                        if rev.commitCount > 0 {
                                            Text("✓\(rev.approved)  ✗\(rev.rejected)  •\(rev.pending)")
                                                .font(.system(.caption2, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        } else {
                                            Text("HEAD explore")
                                                .font(.system(.caption2, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }

                Section("Bundled Offline Fixture (Public btcd)") {
                    Button {
                        activeTarget = .bundledBTCD
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("btcd — 12-commit Stage 1/2 fixture")
                                    .font(.system(.headline, design: .monospaced))
                                    .foregroundStyle(.primary)
                                Text("05585e03..7fd50798 • 32 files • 6,703 lines")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    .accessibilityIdentifier("revue.inbox.bundledBTCD")
                }
            }
            .navigationTitle("Revue")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        loadSettingsDraft()
                        showSettings = true
                    } label: {
                        Label(settingsToolbarLabel, systemImage: "gearshape")
                            .labelStyle(.titleAndIcon)
                    }
                    .accessibilityIdentifier("revue.inbox.settingsButton")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await refreshInbox() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .refreshable {
                await refreshInbox()
            }
            .task {
                savedDefaultFontSizePt = ReaderPreferencesStore.load().defaultFontSizePt
                await refreshInbox()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active && activeTarget == nil {
                    Task { await refreshInbox(silent: true) }
                }
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    Form {
                        Section {
                            Stepper {
                                HStack {
                                    Text("Code Text Size")
                                    Spacer()
                                    Text("\(draftFontSizePt) pt")
                                        .font(.system(.body, design: .monospaced).weight(.semibold))
                                        .foregroundStyle(.cyan)
                                    if !draftHasExplicitFontSize {
                                        Text("(default)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            } onIncrement: {
                                if draftFontSizePt < ReaderPreferences.supportedMaxFontSizePt {
                                    setDraftFontSize(draftFontSizePt + 1, explicit: true)
                                }
                            } onDecrement: {
                                if draftFontSizePt > ReaderPreferences.supportedMinFontSizePt {
                                    setDraftFontSize(draftFontSizePt - 1, explicit: true)
                                }
                            }
                            .accessibilityIdentifier("revue.settings.fontSizeStepper")

                            Slider(
                                value: $draftSliderValue,
                                in: Double(ReaderPreferences.supportedMinFontSizePt)...Double(ReaderPreferences.supportedMaxFontSizePt),
                                step: 1
                            )
                            .onChange(of: draftSliderValue) { _, newValue in
                                let rounded = Int(newValue.rounded())
                                if rounded != draftFontSizePt {
                                    draftFontSizePt = rounded
                                    draftHasExplicitFontSize = true
                                }
                            }
                            .accessibilityIdentifier("revue.settings.fontSizeSlider")

                            HStack(spacing: 8) {
                                ForEach(Self.fontSizePresets, id: \.self) { sizePt in
                                    if draftFontSizePt == sizePt {
                                        Button("\(sizePt)pt") {
                                            setDraftFontSize(sizePt, explicit: true)
                                        }
                                        .font(.system(.footnote, design: .monospaced).weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .buttonStyle(.borderedProminent)
                                        .tint(.cyan)
                                    } else {
                                        Button("\(sizePt)pt") {
                                            setDraftFontSize(sizePt, explicit: true)
                                        }
                                        .font(.system(.footnote, design: .monospaced))
                                        .frame(maxWidth: .infinity)
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text("func checkBlockHeader(header *wire.BlockHeader) error {")
                                Text("    if header.Timestamp.After(maxAllowedTime) {")
                                Text("        return ruleError(ErrTimeTooNew, \"future\")")
                            }
                            .font(Font(CodeCanvasView.resolveFont(name: Tunables.default.fontFamily, size: CGFloat(draftFontSizePt))))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color(uiColor: ThemePalette.molokai.background))
                            .foregroundStyle(Color(uiColor: ThemePalette.molokai.textPrimary))
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                            Toggle("Auto-save pinch-to-zoom as default", isOn: $draftAutoSaveFontSize)
                                .accessibilityIdentifier("revue.settings.autoSaveToggle")

                            if draftHasExplicitFontSize {
                                Button("Reset to Server Default (\(Tunables.default.fontSizePt) pt)", role: .destructive) {
                                    setDraftFontSize(Tunables.default.fontSizePt, explicit: false)
                                }
                                .accessibilityIdentifier("revue.settings.resetFontSize")
                            }
                        } header: {
                            Text("Default Text Size")
                        } footer: {
                            Text("Used whenever you open a review. When auto-save is on, pinching to resize inside a diff updates your saved default automatically.")
                        }

                        Section {
                            Picker("Default Agent CLI", selection: $draftAgentBackend) {
                                Text("Server Default (agy)").tag("")
                                Text("Antigravity (agy)").tag("agy")
                                Text("Claude Code (claude)").tag("claude")
                                Text("Codex CLI (codex)").tag("codex")
                                Text("OpenCode (opencode)").tag("opencode")
                            }
                            .accessibilityIdentifier("revue.settings.agentBackendPicker")
                        } header: {
                            Text("In-App Agent Commit Edits")
                        } footer: {
                            Text("Used when you dictate or type a line edit inside Revue. You can also override the agent per edit in the composer.")
                        }

                        Section("Reader Layout & Controls") {
                            Picker("Theme", selection: $draftTheme) {
                                Text("Molokai (Dark)").tag("molokai")
                                Text("Light").tag("light")
                            }
                            Toggle("Show Approve / Reject buttons", isOn: $draftShowDecisionControls)
                            Toggle("Show reading guide line", isOn: $draftShowReadingGuide)
                            Toggle("Show one-hand paging rail", isOn: $draftShowThumbRail)
                        }

                        Section("revued Tailscale Endpoint") {
                            TextField("https://nixos.capybara-banana.ts.net:9443", text: $draftServerURL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                    .navigationTitle("Settings")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                saveSettingsDraft()
                            }
                            .accessibilityIdentifier("revue.settings.saveButton")
                        }
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showSettings = false }
                        }
                    }
                }
            }
            .fullScreenCover(item: $activeTarget) { target in
                ReviewReaderCover(
                    target: target,
                    serverURL: serverURL,
                    restoreCommitSha: pendingRestoreCommitSha,
                    restoreQuestionId: pendingRestoreQuestionId
                ) {
                    ReviewSessionStore.clear()
                    pendingRestoreCommitSha = nil
                    pendingRestoreQuestionId = nil
                    activeTarget = nil
                    savedDefaultFontSizePt = ReaderPreferencesStore.load().defaultFontSizePt
                    Task { await refreshInbox() }
                }
                .ignoresSafeArea()
            }
        }
        .preferredColorScheme(.dark)
    }

    private var settingsToolbarLabel: String {
        if let saved = savedDefaultFontSizePt {
            return "Settings (\(saved)pt)"
        }
        return "Settings"
    }

    private func setDraftFontSize(_ sizePt: Int, explicit: Bool) {
        let clamped = ReaderPreferences.clampFontSize(sizePt)
        draftFontSizePt = clamped
        draftSliderValue = Double(clamped)
        draftHasExplicitFontSize = explicit
    }

    private func loadSettingsDraft() {
        draftServerURL = serverURL
        let prefs = ReaderPreferencesStore.load()
        savedDefaultFontSizePt = prefs.defaultFontSizePt
        let initialPt = prefs.defaultFontSizePt ?? Tunables.default.fontSizePt
        draftFontSizePt = initialPt
        draftSliderValue = Double(initialPt)
        draftHasExplicitFontSize = (prefs.defaultFontSizePt != nil)
        draftAutoSaveFontSize = prefs.autoSaveFontSize
        draftAgentBackend = prefs.preferredAgentBackend ?? ""
        draftTheme = prefs.preferredTheme ?? Tunables.default.theme
        draftShowDecisionControls = prefs.showDecisionControls
        draftShowReadingGuide = prefs.showReadingGuide
        draftShowThumbRail = prefs.showThumbRail
        draftRailSide = prefs.preferredRailSide
    }

    private func saveSettingsDraft() {
        let trimmedURL = draftServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverChanged = (!trimmedURL.isEmpty && trimmedURL != serverURL)
        if !trimmedURL.isEmpty {
            serverURL = trimmedURL
            UserDefaults.standard.set(serverURL, forKey: RevueAPIClient.serverURLDefaultsKey)
        }

        let updatedPreferences = ReaderPreferences(
            defaultFontSizePt: draftHasExplicitFontSize ? draftFontSizePt : nil,
            autoSaveFontSize: draftAutoSaveFontSize,
            preferredAgentBackend: draftAgentBackend.isEmpty ? nil : draftAgentBackend,
            preferredTheme: draftTheme,
            showThumbRail: draftShowThumbRail,
            preferredRailSide: draftRailSide,
            showReadingGuide: draftShowReadingGuide,
            showDecisionControls: draftShowDecisionControls
        )
        ReaderPreferencesStore.save(updatedPreferences)
        savedDefaultFontSizePt = updatedPreferences.defaultFontSizePt
        showSettings = false

        if serverChanged {
            Task { await refreshInbox() }
        }
    }

    private var serverHostLabel: String {
        URL(string: serverURL)?.host ?? serverURL
    }

    private func refreshInbox(silent: Bool = false) async {
        if !silent {
            isLoading = true
        }
        defer { isLoading = false }
        let client = RevueAPIClient(baseURLString: serverURL)
        do {
            let list = try await client.listReviews()
            reviews = list
            errorMessage = nil
            restoreSavedSessionIfNeeded(from: list)
        } catch {
            if !silent {
                errorMessage = "Offline or unreachable: \(error.localizedDescription)"
            }
        }
    }

    private func restoreSavedSessionIfNeeded(from list: [ReviewSummary]) {
        guard !hasAttemptedSessionRestore, activeTarget == nil else { return }
        hasAttemptedSessionRestore = true
        guard let snap = ReviewSessionStore.load(),
              ReviewSessionContinuity.isRestorable(
                  snapshot: snap,
                  currentServerURL: serverURL,
                  nowEpochSec: Date().timeIntervalSince1970
              ),
              let match = list.first(where: { $0.id == snap.reviewId }) else {
            return
        }
        pendingRestoreCommitSha = snap.commitSha
        pendingRestoreQuestionId = snap.activeQuestionId
        activeTarget = .live(match)
    }

    private static func askBadgeLabel(running: Int, queued: Int) -> String {
        if running > 0 && queued > 0 {
            return "ASKING (+\(queued))"
        }
        if running > 1 {
            return "ASKING (\(running))"
        }
        if running > 0 {
            return "ASKING"
        }
        return "ASK QUEUED (\(queued))"
    }

    private static func editBadgeLabel(running: Int, queued: Int) -> String {
        if running > 0 && queued > 0 {
            return "EDITING (+\(queued))"
        }
        if running > 0 {
            return "EDITING"
        }
        return "QUEUED (\(queued))"
    }
}

private struct ReviewReaderCover: UIViewControllerRepresentable {
    let target: SelectedReviewTarget
    let serverURL: String
    let restoreCommitSha: String?
    let restoreQuestionId: String?
    let onDismiss: @MainActor () -> Void

    func makeUIViewController(context: Context) -> ReviewShellViewController {
        ReviewShellViewController(
            target: target,
            serverURL: serverURL,
            restoreCommitSha: restoreCommitSha,
            restoreQuestionId: restoreQuestionId,
            onDismissToInbox: onDismiss
        )
    }

    func updateUIViewController(_ uiViewController: ReviewShellViewController, context: Context) {}
}
