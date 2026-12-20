import RevueCore
import SwiftUI
import UIKit

@MainActor
struct LineEditComposerView: View {
    let anchor: LineCommentAnchor
    let existingLineComments: [LineComment]
    let availableBackends: [AgentBackendInfo]
    let initialBackend: String
    let api: RevueAPIClient?
    let queuedNotice: String?
    let onFixNow: @MainActor (String, String) async throws -> Void
    let onQueueComment: @MainActor (String) async throws -> Void
    let onAskInstead: (@MainActor (String, String) async throws -> Void)?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var speech = SpeechDictationController()

    @State private var instructionText: String = ""
    @State private var selectedBackend: String = "agy"
    @State private var isSubmitting = false
    @State private var submitError: String?
    @FocusState private var isEditorFocused: Bool

    private static let quickChips = [
        "Fix bug: ",
        "Rename ",
        "Simplify this: ",
        "Add check for ",
        "Handle error: ",
        "Add test for ",
        "Nit: ",
    ]

    private static let commitMessageQuickChips = [
        "Clarify: ",
        "Rewrite to say ",
        "Remove sentence: ",
        "Fix typo: ",
        "Shorten subject to ",
        "Explain why ",
        "Match code changes: ",
    ]

    private var activeQuickChips: [String] {
        anchor.isCommitMessage ? Self.commitMessageQuickChips : Self.quickChips
    }

    init(
        anchor: LineCommentAnchor,
        existingLineComments: [LineComment],
        availableBackends: [AgentBackendInfo],
        initialBackend: String,
        api: RevueAPIClient? = nil,
        queuedNotice: String? = nil,
        onFixNow: @escaping @MainActor (String, String) async throws -> Void,
        onQueueComment: @escaping @MainActor (String) async throws -> Void,
        onAskInstead: (@MainActor (String, String) async throws -> Void)? = nil
    ) {
        self.anchor = anchor
        self.existingLineComments = existingLineComments
        self.availableBackends = availableBackends
        self.initialBackend = initialBackend
        self.api = api
        self.queuedNotice = queuedNotice
        self.onFixNow = onFixNow
        self.onQueueComment = onQueueComment
        self.onAskInstead = onAskInstead
        _selectedBackend = State(initialValue: initialBackend.isEmpty ? "agy" : initialBackend)
    }

    private var trimmedInstruction: String {
        instructionText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var backendChoices: [AgentBackendInfo] {
        let writable = WorkSessionQueueHelper.writeCapableBackends(from: availableBackends)
        if !writable.isEmpty {
            return writable
        }
        return [
            AgentBackendInfo(id: "agy", name: "Antigravity (agy)", binary: "agy", available: true, isDefault: true),
            AgentBackendInfo(id: "claude", name: "Claude Code", binary: "claude", available: true, isDefault: false),
            AgentBackendInfo(id: "codex", name: "Codex CLI", binary: "codex", available: true, isDefault: false),
            AgentBackendInfo(id: "opencode", name: "OpenCode", binary: "opencode", available: true, isDefault: false),
        ]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    anchorCard
                    dictationSection
                    instructionEditor
                    quickChipStrip
                    backendSelector

                    if !existingLineComments.isEmpty {
                        existingCommentsSection
                    }

                    if let queuedNotice {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "clock.arrow.2.circlepath")
                                .foregroundStyle(.cyan)
                                .padding(.top, 2)
                            Text(queuedNotice)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.cyan)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.cyan.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    if let submitError {
                        Text(submitError)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.red)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(16)
            }
            .safeAreaInset(edge: .bottom) {
                actionBar
            }
            .navigationTitle(
                anchor.isCommitMessage
                    ? "Edit Commit Message"
                    : (anchor.isCommitLevel ? "Edit Commit with AI" : "Edit Line in Commit")
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        speech.stopRecording()
                        dismiss()
                    }
                }
            }
            .onDisappear {
                speech.stopRecording()
            }
        }
    }

    private var anchorCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(anchor.commitShortSha)
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.cyan.opacity(0.22))
                    .foregroundStyle(.cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                if anchor.isCommitMessage {
                    Text("COMMIT MSG")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.22))
                        .foregroundStyle(.purple)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if anchor.isCommitLevel {
                    Text("WHOLE COMMIT")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.teal.opacity(0.22))
                        .foregroundStyle(.teal)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if anchor.side == "old" {
                    Text("DELETED LINE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.red.opacity(0.22))
                        .foregroundStyle(.red)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                if let token = anchor.tokenText, !token.isEmpty {
                    Text("token: \(token)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.indigo.opacity(0.22))
                        .foregroundStyle(.indigo)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .lineLimit(1)
                }

                Spacer()
            }

            Text(anchor.displayLocation)
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)

            if !anchor.commitSubject.isEmpty && !anchor.isCommitLevel && !(anchor.isCommitMessage && anchor.line <= 1) {
                Text(anchor.commitSubject)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            VStack(alignment: .leading, spacing: 2) {
                ForEach(anchor.contextLines) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(line.lineNo > 0 ? String(format: "%4d", line.lineNo) : "    ")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(prefixSymbol(for: line.kind) + line.text)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(line.isTarget ? .primary : .secondary)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(snippetBackground(for: line))
                    .overlay(alignment: .leading) {
                        if line.isTarget {
                            Rectangle()
                                .fill(Color.cyan)
                                .frame(width: 3)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var dictationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isEditorFocused = false
                speech.toggleRecording(api: api, contextualStrings: anchor.contextualIdentifiers) { transcript in
                    let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleaned.isEmpty else { return }
                    let current = trimmedInstruction
                    if current.isEmpty {
                        instructionText = cleaned
                    } else {
                        instructionText = current + " " + cleaned
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    if speech.isTranscribing {
                        ProgressView()
                            .tint(.cyan)
                            .frame(width: 24, height: 24)
                    } else {
                        Image(systemName: (speech.isRecording || speech.isStarting) ? "stop.circle.fill" : "mic.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .symbolEffect(.pulse, isActive: speech.isRecording || speech.isStarting)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            speech.isRecording
                                ? "Listening — Tap to Transcribe"
                                : (speech.isTranscribing
                                    ? "Transcribing with Whisper..."
                                    : (speech.isStarting ? "Starting Microphone..." : "Dictate Instruction (Whisper)"))
                        )
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                        if speech.isRecording {
                            Text("Speak naturally; tap again to transcribe with code symbols")
                                .font(.caption2)
                                .opacity(0.9)
                        } else if speech.isTranscribing {
                            Text("Tap to cancel")
                                .font(.caption2)
                                .opacity(0.85)
                        }
                    }

                    Spacer()

                    if speech.isRecording {
                        levelMeter
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(
                    speech.isRecording
                        ? Color.red.opacity(0.88)
                        : (speech.isTranscribing ? Color.cyan.opacity(0.14) : Color.cyan.opacity(0.22))
                )
                .foregroundStyle(speech.isRecording ? Color.white : Color.cyan)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(speech.isRecording ? Color.red : Color.cyan.opacity(0.5), lineWidth: 1.5)
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("revue.composer.dictateButton")

            HStack(spacing: 8) {
                DictationAudioInputPickerMenu(
                    style: .sheetPill(accent: .cyan),
                    isDisabled: speech.isRecording || speech.isStarting,
                    activeRecordingInputName: speech.activeInputName,
                    accessibilityID: "revue.composer.audioInputMenu"
                )
                Spacer(minLength: 4)
            }

            if let status = speech.statusMessage, !status.isEmpty {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            WhisperDownloadProgressStrip()
            if let err = speech.errorMessage, !err.isEmpty {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var levelMeter: some View {
        HStack(spacing: 3) {
            ForEach(0..<5, id: \.self) { idx in
                let threshold = Float(idx) * 0.18
                let active = speech.audioLevel > threshold
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white.opacity(active ? 1.0 : 0.3))
                    .frame(width: 4, height: CGFloat(8 + idx * 4))
            }
        }
    }

    private var instructionEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Comment / Change Request")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !instructionText.isEmpty {
                    Button("Clear") {
                        speech.stopRecording()
                        instructionText = ""
                    }
                    .font(.caption)
                }
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $instructionText)
                    .focused($isEditorFocused)
                    .font(.system(.body))
                    .frame(minHeight: 112, maxHeight: 180)
                    .padding(6)
                    .scrollContentBackground(.hidden)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(isEditorFocused ? Color.cyan : Color.secondary.opacity(0.3), lineWidth: 1)
                    )
                    .accessibilityIdentifier("revue.composer.textEditor")

                if instructionText.isEmpty {
                    Text(anchor.isCommitMessage
                         ? "Tap Dictate above or type how the agent should update this commit message..."
                         : (anchor.isCommitLevel
                            ? "Tap Dictate above or describe what the agent should fix in commit \(anchor.commitShortSha)..."
                            : "Tap Dictate above or type what the agent should change on \(anchor.filePath):\(anchor.line)..."))
                        .font(.system(.body))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var quickChipStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(activeQuickChips, id: \.self) { chip in
                    Button(chip.trimmingCharacters(in: .whitespaces)) {
                        speech.stopRecording()
                        if instructionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            instructionText = chip
                        } else {
                            let sep = instructionText.hasSuffix(" ") ? "" : " "
                            instructionText += sep + chip
                        }
                        isEditorFocused = true
                    }
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var backendSelector: some View {
        HStack {
            Label("Agent", systemImage: "sparkles")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Picker("Agent", selection: $selectedBackend) {
                ForEach(backendChoices) { backend in
                    let label = backend.available ? backend.name : "\(backend.name) (missing)"
                    Text(label).tag(backend.id)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("revue.composer.backendPicker")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var existingCommentsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(anchor.isCommitMessage
                 ? "Existing Notes on Commit Message Line \(anchor.line)"
                 : (anchor.isCommitLevel ? "Existing Commit Notes" : "Existing Notes on Line \(anchor.line)"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(existingLineComments) { c in
                HStack(alignment: .top, spacing: 8) {
                    Text(c.status.uppercased())
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.2))
                        .foregroundStyle(.orange)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    Text(c.body)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var actionBar: some View {
        let willQueue = (queuedNotice != nil)
        let primaryLabel: String
        if isSubmitting {
            primaryLabel = willQueue ? "Queueing..." : "Starting..."
        } else if willQueue {
            primaryLabel = anchor.isCommitMessage ? "Queue AI Update" : "Queue Edit"
        } else {
            primaryLabel = anchor.isCommitMessage ? "Update with AI" : "Fix Commit Now"
        }
        return HStack(spacing: 10) {
            Button {
                submitQueue()
            } label: {
                Label("Save Note", systemImage: "text.badge.plus")
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .frame(minWidth: 96)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .disabled(trimmedInstruction.isEmpty || isSubmitting)
            .accessibilityIdentifier("revue.composer.queueButton")

            if onAskInstead != nil {
                Button {
                    submitAskInstead()
                } label: {
                    Label("Ask Only", systemImage: "questionmark.bubble")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .frame(minWidth: 98)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(.indigo)
                .disabled(trimmedInstruction.isEmpty || isSubmitting)
                .accessibilityIdentifier("revue.composer.askInsteadButton")
            }

            Button {
                submitFixNow()
            } label: {
                HStack(spacing: 8) {
                    if isSubmitting {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: willQueue ? "clock.arrow.2.circlepath" : "wand.and.stars")
                    }
                    Text(primaryLabel)
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .disabled(trimmedInstruction.isEmpty || isSubmitting)
            .accessibilityIdentifier("revue.composer.fixNowButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func submitFixNow() {
        let text = trimmedInstruction
        guard !text.isEmpty else { return }
        speech.stopRecording()
        isSubmitting = true
        submitError = nil
        Task {
            do {
                try await onFixNow(text, selectedBackend)
                dismiss()
            } catch {
                submitError = error.localizedDescription
                isSubmitting = false
            }
        }
    }

    private func submitQueue() {
        let text = trimmedInstruction
        guard !text.isEmpty else { return }
        speech.stopRecording()
        isSubmitting = true
        submitError = nil
        Task {
            do {
                try await onQueueComment(text)
                dismiss()
            } catch {
                submitError = error.localizedDescription
                isSubmitting = false
            }
        }
    }

    private func submitAskInstead() {
        let text = trimmedInstruction
        guard !text.isEmpty, let onAskInstead else { return }
        speech.stopRecording()
        isSubmitting = true
        submitError = nil
        Task {
            do {
                try await onAskInstead(text, selectedBackend)
            } catch {
                submitError = error.localizedDescription
                isSubmitting = false
            }
        }
    }

    private func prefixSymbol(for kind: String) -> String {
        switch kind {
        case "add": return "+ "
        case "del": return "- "
        default: return "  "
        }
    }

    private func snippetBackground(for line: ContextSnippetLine) -> Color {
        if line.isTarget {
            return Color.cyan.opacity(0.16)
        }
        switch line.kind {
        case "add": return Color.green.opacity(0.10)
        case "del": return Color.red.opacity(0.10)
        default: return Color.clear
        }
    }
}
