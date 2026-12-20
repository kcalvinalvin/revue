import RevueCore
import SwiftUI
import UIKit

@MainActor
struct CommitMessageEditorView: View {
    let commitSha: String
    let commitShortSha: String
    let initialSubject: String
    let initialBody: String
    let contextualIdentifiers: [String]
    let api: RevueAPIClient?
    let isSubmittingDisabledReason: String?
    let onSave: @MainActor (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var speech = SpeechDictationController()

    @State private var subjectText: String
    @State private var bodyText: String
    @State private var isSubmitting = false
    @State private var submitError: String?
    @State private var dictationTargetIsSubject = false

    private enum Field: Hashable {
        case subject
        case body
    }

    @FocusState private var focusedField: Field?

    init(
        commitSha: String,
        commitShortSha: String,
        initialSubject: String,
        initialBody: String,
        contextualIdentifiers: [String] = [],
        api: RevueAPIClient? = nil,
        isSubmittingDisabledReason: String? = nil,
        onSave: @escaping @MainActor (String) async throws -> Void
    ) {
        self.commitSha = commitSha
        self.commitShortSha = commitShortSha
        self.initialSubject = initialSubject
        self.initialBody = initialBody
        self.contextualIdentifiers = contextualIdentifiers
        self.api = api
        self.isSubmittingDisabledReason = isSubmittingDisabledReason
        self.onSave = onSave
        _subjectText = State(initialValue: initialSubject)
        _bodyText = State(initialValue: initialBody)
    }

    private var cleanSubject: String {
        subjectText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var initialCombined: String {
        CommitMessageFormatter.combine(subject: initialSubject, body: initialBody)
    }

    private var currentCombined: String {
        CommitMessageFormatter.combine(subject: subjectText, body: bodyText)
    }

    private var hasChanges: Bool {
        currentCombined != initialCombined
    }

    private var canSave: Bool {
        !cleanSubject.isEmpty && hasChanges && !isSubmitting && isSubmittingDisabledReason == nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerCard
                    subjectSection
                    bodySection
                    dictationSection

                    if let disabledReason = isSubmittingDisabledReason {
                        Text(disabledReason)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.orange)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.14))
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
            .navigationTitle("Edit Commit Message")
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

    private var headerCard: some View {
        HStack(spacing: 8) {
            Text(commitShortSha)
                .font(.system(.caption, design: .monospaced).weight(.bold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.cyan.opacity(0.22))
                .foregroundStyle(.cyan)
                .clipShape(RoundedRectangle(cornerRadius: 4))

            Text("DIRECT AMEND")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.purple.opacity(0.20))
                .foregroundStyle(.purple)
                .clipShape(RoundedRectangle(cornerRadius: 4))

            Spacer()

            Text("Rebases descendants • 1-tap Revert")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var subjectSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Subject")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                let count = cleanSubject.count
                Text("\(count) / 72 chars")
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(count > 72 ? .orange : .secondary)
            }

            TextField("Commit subject line", text: $subjectText)
                .focused($focusedField, equals: .subject)
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .padding(10)
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(focusedField == .subject ? Color.cyan : Color.secondary.opacity(0.3), lineWidth: 1)
                )
                .accessibilityIdentifier("revue.commitMsg.subjectField")
        }
    }

    private var bodySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Body")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Wrap 72") {
                        speech.stopRecording()
                        bodyText = CommitMessageFormatter.wrapBody(bodyText, width: 72)
                    }
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .accessibilityIdentifier("revue.commitMsg.wrapButton")
                }
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $bodyText)
                    .focused($focusedField, equals: .body)
                    .font(.system(size: 13.5, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .frame(minHeight: 220, maxHeight: 320)
                    .padding(6)
                    .scrollContentBackground(.hidden)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(focusedField == .body ? Color.cyan : Color.secondary.opacity(0.3), lineWidth: 1)
                    )
                    .accessibilityIdentifier("revue.commitMsg.bodyEditor")

                if bodyText.isEmpty {
                    Text("Optional commit message body explaining why this change is needed...")
                        .font(.system(size: 13.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 14)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var dictationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                let targetSubject = (focusedField == .subject)
                dictationTargetIsSubject = targetSubject
                focusedField = nil
                speech.toggleRecording(api: api, contextualStrings: contextualIdentifiers) { transcript in
                    let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleaned.isEmpty else { return }
                    let current = targetSubject
                        ? subjectText.trimmingCharacters(in: .whitespacesAndNewlines)
                        : bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let updated = current.isEmpty
                        ? cleaned
                        : current + (targetSubject ? " " : "\n\n") + cleaned
                    if targetSubject {
                        subjectText = updated
                    } else {
                        bodyText = updated
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    if speech.isTranscribing {
                        ProgressView()
                            .tint(.cyan)
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: (speech.isRecording || speech.isStarting) ? "stop.circle.fill" : "mic.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .symbolEffect(.pulse, isActive: speech.isRecording || speech.isStarting)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            speech.isRecording
                                ? "Listening — Tap to Transcribe"
                                : (speech.isTranscribing
                                    ? "Transcribing with Whisper..."
                                    : (speech.isStarting ? "Starting Microphone..." : "Dictate into Commit Message (Whisper)"))
                        )
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                        if speech.isRecording {
                            Text("Appending to \(dictationTargetIsSubject ? "subject" : "body") with code symbol hints")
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
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(
                    speech.isRecording
                        ? Color.red.opacity(0.88)
                        : (speech.isTranscribing ? Color.cyan.opacity(0.12) : Color.cyan.opacity(0.18))
                )
                .foregroundStyle(speech.isRecording ? Color.white : Color.cyan)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(speech.isRecording ? Color.red : Color.cyan.opacity(0.45), lineWidth: 1.5)
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("revue.commitMsg.dictateButton")

            HStack(spacing: 8) {
                DictationAudioInputPickerMenu(
                    style: .sheetPill(accent: .cyan),
                    isDisabled: speech.isRecording || speech.isStarting,
                    activeRecordingInputName: speech.activeInputName,
                    accessibilityID: "revue.commitMsg.audioInputMenu"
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

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button {
                speech.stopRecording()
                subjectText = initialSubject
                bodyText = initialBody
                submitError = nil
            } label: {
                Label("Reset", systemImage: "arrow.counterclockwise")
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .frame(minWidth: 96)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .disabled(!hasChanges || isSubmitting)
            .accessibilityIdentifier("revue.commitMsg.resetButton")

            Button {
                submitSave()
            } label: {
                HStack(spacing: 8) {
                    if isSubmitting {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                    }
                    Text(isSubmitting ? "Amending..." : "Save Commit Message")
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .disabled(!canSave)
            .accessibilityIdentifier("revue.commitMsg.saveButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func submitSave() {
        let message = currentCombined
        guard !cleanSubject.isEmpty, hasChanges else { return }
        speech.stopRecording()
        isSubmitting = true
        submitError = nil
        Task {
            do {
                try await onSave(message)
                dismiss()
            } catch {
                submitError = error.localizedDescription
                isSubmitting = false
            }
        }
    }
}
