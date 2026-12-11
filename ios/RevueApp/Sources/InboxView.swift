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
    @ObservedObject private var whisperEngine = LocalWhisperEngine.shared

    @Binding var serverURL: String
    var refreshTick: Int = 0
    var onReviewOpenChanged: (@MainActor (Bool) -> Void)? = nil
    @State private var reviews: [ReviewSummary] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var activeTarget: SelectedReviewTarget?
    @State private var pushSheetReview: ReviewSummary?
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
    @State private var draftDictationBackendMode: DictationBackendMode = .onDeviceWhisper
    @State private var draftLocalWhisperModel: LocalWhisperModel = .defaultModel
    @State private var savedDefaultFontSizePt: Int? = ReaderPreferencesStore.load().defaultFontSizePt
    @State private var savedDictationBackendMode: DictationBackendMode = ReaderPreferencesStore.load().dictationBackendMode
    @State private var savedLocalWhisperModel: LocalWhisperModel = ReaderPreferencesStore.load().localWhisperModel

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

                if shouldShowInboxWhisperBanner {
                    inboxWhisperBannerSection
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
                                            if rev.isPushedUpToDate {
                                                Text("PUSHED")
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(Color.green.opacity(0.22))
                                                    .foregroundStyle(.green)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            } else if rev.needsRepush {
                                                Text("RE-PUSH")
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(Color.orange.opacity(0.24))
                                                    .foregroundStyle(.orange)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            }
                                            if let prNum = rev.prNumber, prNum > 0 {
                                                Text("PR #\(prNum)")
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(Color.purple.opacity(0.24))
                                                    .foregroundStyle(.purple)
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
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button {
                                    pushSheetReview = rev
                                } label: {
                                    Label("Push", systemImage: "arrow.up.circle.fill")
                                }
                                .tint(rev.isPushedUpToDate ? .green : .cyan)

                                if rev.registered {
                                    Button(role: .destructive) {
                                        Task { await unregisterReview(rev.id) }
                                    } label: {
                                        Label("Remove", systemImage: "tray.and.arrow.up")
                                    }
                                }
                            }
                            .contextMenu {
                                Button {
                                    pushSheetReview = rev
                                } label: {
                                    Label("Push to GitHub...", systemImage: "arrow.up.circle.fill")
                                }
                                if let prURLStr = rev.prUrl, let prURL = URL(string: prURLStr) {
                                    Button {
                                        UIApplication.shared.open(prURL)
                                    } label: {
                                        Label(Self.openPRMenuLabel(number: rev.prNumber), systemImage: "arrow.up.right.square")
                                    }
                                }
                                if rev.registered {
                                    Button(role: .destructive) {
                                        Task { await unregisterReview(rev.id) }
                                    } label: {
                                        Label("Remove from Sent", systemImage: "minus.circle")
                                    }
                                }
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
                let prefs = ReaderPreferencesStore.load()
                savedDefaultFontSizePt = prefs.defaultFontSizePt
                savedDictationBackendMode = prefs.dictationBackendMode
                savedLocalWhisperModel = prefs.localWhisperModel
                await refreshInbox()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active && activeTarget == nil {
                    Task { await refreshInbox(silent: true) }
                }
            }
            .onChange(of: refreshTick) { _, _ in
                if activeTarget == nil {
                    Task { await refreshInbox(silent: true) }
                }
            }
            .onChange(of: serverURL) { _, _ in
                Task { await refreshInbox() }
            }
            .onChange(of: activeTarget != nil) { _, isOpen in
                onReviewOpenChanged?(isOpen)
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

                        Section {
                            Picker("Transcription Engine", selection: $draftDictationBackendMode) {
                                ForEach(DictationBackendMode.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .accessibilityIdentifier("revue.settings.dictationModePicker")

                            if draftDictationBackendMode == .onDeviceWhisper {
                                Picker("On-Device Model", selection: $draftLocalWhisperModel) {
                                    ForEach(LocalWhisperModel.allCases) { model in
                                        Text(model.displayName).tag(model)
                                    }
                                }
                                .accessibilityIdentifier("revue.settings.localWhisperModelPicker")

                                settingsWhisperModelStatusRow(for: draftLocalWhisperModel)
                            }
                        } header: {
                            Text("Voice Dictation (Whisper)")
                        } footer: {
                            Text("On-Device Whisper downloads the CoreML model once and transcribes locally on your iPad Neural Engine without server round-trip latency. Falls back to revued server Whisper until downloaded.")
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
            .sheet(item: $pushSheetReview) { rev in
                PushBranchSheetView(
                    reviewId: rev.id,
                    repoName: rev.repoName,
                    branchName: rev.branch,
                    api: RevueAPIClient(baseURLString: serverURL),
                    onPushed: { _ in
                        Task { await refreshInbox(silent: true) }
                    },
                    onPullRequestCreated: { _ in
                        Task { await refreshInbox(silent: true) }
                    },
                    onUnregistered: {
                        Task { await refreshInbox(silent: true) }
                    }
                )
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
                    let reloaded = ReaderPreferencesStore.load()
                    savedDefaultFontSizePt = reloaded.defaultFontSizePt
                    savedDictationBackendMode = reloaded.dictationBackendMode
                    savedLocalWhisperModel = reloaded.localWhisperModel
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
        draftDictationBackendMode = prefs.dictationBackendMode
        draftLocalWhisperModel = prefs.localWhisperModel
        Task { await whisperEngine.refreshInventory() }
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
            showDecisionControls: draftShowDecisionControls,
            dictationBackendMode: draftDictationBackendMode,
            localWhisperModel: draftLocalWhisperModel
        )
        ReaderPreferencesStore.save(updatedPreferences)
        savedDefaultFontSizePt = updatedPreferences.defaultFontSizePt
        savedDictationBackendMode = updatedPreferences.dictationBackendMode
        savedLocalWhisperModel = updatedPreferences.localWhisperModel
        showSettings = false

        if updatedPreferences.dictationBackendMode == .serverWhisper {
            whisperEngine.unloadModel()
        } else if let activeModel = whisperEngine.phase.activeModel,
                  activeModel != updatedPreferences.localWhisperModel {
            whisperEngine.unloadModel()
        }

        if serverChanged {
            Task { await refreshInbox() }
        }
    }

    private var shouldShowInboxWhisperBanner: Bool {
        guard savedDictationBackendMode == .onDeviceWhisper else { return false }
        if !whisperEngine.isDownloaded(savedLocalWhisperModel) {
            return true
        }
        switch whisperEngine.phase {
        case let .downloading(active, _) where active == savedLocalWhisperModel,
             let .specializing(active) where active == savedLocalWhisperModel,
             let .failed(active, _) where active == savedLocalWhisperModel:
            return true
        default:
            return false
        }
    }

    @ViewBuilder
    private var inboxWhisperBannerSection: some View {
        let model = savedLocalWhisperModel
        Section("On-Device Whisper") {
            VStack(alignment: .leading, spacing: 8) {
                switch whisperEngine.phase {
                case let .downloading(active, progress) where active == model:
                    HStack {
                        Text("Downloading \(model.shortName)...")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .foregroundStyle(.cyan)
                    }
                    ProgressView(value: progress)
                        .tint(.cyan)
                    HStack {
                        Text("One-time download • dictation uses server Whisper until ready")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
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
                            .tint(.cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Optimizing \(model.shortName) for Neural Engine...")
                                .font(.subheadline.weight(.semibold))
                            Text("One-time CoreML compilation on this iPad")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                case let .failed(active, message) where active == model:
                    Text("Failed to prepare \(model.shortName): \(message)")
                        .font(.caption)
                        .foregroundStyle(.orange)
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
                    .tint(.cyan)

                default:
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Download \(model.shortName) (\(model.approxSizeLabel))")
                                .font(.subheadline.weight(.semibold))
                            Text("One-time download for fast local dictation on iPad. Uses server Whisper until ready.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Download") {
                            whisperEngine.startDownloadAndLoad(model: model)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .controlSize(.small)
                        .accessibilityIdentifier("revue.inbox.downloadWhisperButton")
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func settingsWhisperModelStatusRow(for model: LocalWhisperModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if case let .ready(active) = whisperEngine.phase, active == model {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if whisperEngine.isDownloaded(model) {
                    Image(systemName: "internaldrive.fill")
                        .foregroundStyle(.cyan)
                } else if case let .failed(active, _) = whisperEngine.phase, active == model {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else {
                    Image(systemName: "icloud.and.arrow.down")
                        .foregroundStyle(.secondary)
                }
                Text(whisperEngine.statusSummary(for: model))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if case let .downloading(active, progress) = whisperEngine.phase, active == model {
                ProgressView(value: progress)
                    .tint(.cyan)
            } else if case let .specializing(active) = whisperEngine.phase, active == model {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Compiling CoreML model for iPad Neural Engine...")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if case let .loading(active) = whisperEngine.phase, active == model {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading model into memory...")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }

        if case let .downloading(active, _) = whisperEngine.phase, active == model {
            Button("Cancel Download", role: .destructive) {
                whisperEngine.cancelActivePreparation()
            }
            .accessibilityIdentifier("revue.settings.cancelWhisperDownloadButton")
        } else if case let .specializing(active) = whisperEngine.phase, active == model {
            Button("Cancel", role: .destructive) {
                whisperEngine.cancelActivePreparation()
            }
        } else if case let .loading(active) = whisperEngine.phase, active == model {
            Button("Cancel Loading", role: .destructive) {
                whisperEngine.cancelActivePreparation()
            }
        } else if whisperEngine.isDownloaded(model) {
            if !whisperEngine.isReady(model) {
                Button("Load into Memory Now") {
                    whisperEngine.startDownloadAndLoad(model: model)
                }
                .tint(.cyan)
            }
            Button("Delete \(model.shortName) from iPad", role: .destructive) {
                Task { await whisperEngine.deleteDownloadedModel(model) }
            }
            .accessibilityIdentifier("revue.settings.deleteWhisperModelButton")
        } else {
            Button {
                whisperEngine.startDownloadAndLoad(model: model)
            } label: {
                Label("Download \(model.shortName) (\(model.approxSizeLabel))", systemImage: "arrow.down.circle.fill")
            }
            .tint(.cyan)
            .accessibilityIdentifier("revue.settings.downloadWhisperModelButton")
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
            if reviews != list {
                reviews = list
            }
            if errorMessage != nil {
                errorMessage = nil
            }
            restoreSavedSessionIfNeeded(from: list)
        } catch {
            if !silent {
                errorMessage = "Offline or unreachable: \(error.localizedDescription)"
            }
        }
    }

    private func unregisterReview(_ id: String) async {
        let client = RevueAPIClient(baseURLString: serverURL)
        do {
            try await client.unregisterReview(reviewId: id)
            await refreshInbox(silent: true)
        } catch {
            errorMessage = error.localizedDescription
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

    private static func openPRMenuLabel(number: Int?) -> String {
        if let num = number, num > 0 {
            return "Open PR #\(num) on GitHub"
        }
        return "Open Pull Request on GitHub"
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

struct ReviewReaderCover: UIViewControllerRepresentable {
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
