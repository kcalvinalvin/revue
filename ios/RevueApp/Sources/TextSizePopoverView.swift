import RevueCore
import SwiftUI

/// Compact in-reader popover for adjusting and saving the default code text size.
@MainActor
struct TextSizePopoverView: View {
    let minFontSizePt: Int
    let maxFontSizePt: Int
    let serverDefaultFontSizePt: Int
    let onPreviewFontSize: @MainActor (Int) -> Int
    let onSaveDefaultFontSize: @MainActor (Int?) -> Void
    let onSetAutoSave: @MainActor (Bool) -> Void

    @State private var currentFontSizePt: Int
    @State private var sliderValue: Double
    @State private var savedDefaultFontSizePt: Int?
    @State private var autoSaveFontSize: Bool
    @State private var columnsEstimate: Int

    private static let presets = [10, 11, 12, 13, 15]

    init(
        currentFontSizePt: Int,
        savedDefaultFontSizePt: Int?,
        autoSaveFontSize: Bool,
        columnsEstimate: Int,
        minFontSizePt: Int,
        maxFontSizePt: Int,
        serverDefaultFontSizePt: Int,
        onPreviewFontSize: @escaping @MainActor (Int) -> Int,
        onSaveDefaultFontSize: @escaping @MainActor (Int?) -> Void,
        onSetAutoSave: @escaping @MainActor (Bool) -> Void
    ) {
        self.minFontSizePt = minFontSizePt
        self.maxFontSizePt = maxFontSizePt
        self.serverDefaultFontSizePt = serverDefaultFontSizePt
        self.onPreviewFontSize = onPreviewFontSize
        self.onSaveDefaultFontSize = onSaveDefaultFontSize
        self.onSetAutoSave = onSetAutoSave
        _currentFontSizePt = State(initialValue: currentFontSizePt)
        _sliderValue = State(initialValue: Double(currentFontSizePt))
        _savedDefaultFontSizePt = State(initialValue: savedDefaultFontSizePt)
        _autoSaveFontSize = State(initialValue: autoSaveFontSize)
        _columnsEstimate = State(initialValue: columnsEstimate)
    }

    private var effectiveDefaultFontSizePt: Int {
        savedDefaultFontSizePt ?? serverDefaultFontSizePt
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Text Size")
                    .font(.headline)
                Spacer()
                Text("\(currentFontSizePt) pt • ~\(columnsEstimate) cols")
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    applySize(currentFontSizePt - 1)
                } label: {
                    Text("A−")
                        .font(.system(size: 18, weight: .semibold, design: .monospaced))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(currentFontSizePt <= minFontSizePt)
                .accessibilityIdentifier("revue.textSize.decrease")

                Text("\(currentFontSizePt) pt")
                    .font(.system(size: 20, weight: .bold, design: .monospaced))
                    .frame(minWidth: 74)
                    .multilineTextAlignment(.center)

                Button {
                    applySize(currentFontSizePt + 1)
                } label: {
                    Text("A+")
                        .font(.system(size: 18, weight: .semibold, design: .monospaced))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(currentFontSizePt >= maxFontSizePt)
                .accessibilityIdentifier("revue.textSize.increase")
            }

            Slider(
                value: $sliderValue,
                in: Double(minFontSizePt)...Double(maxFontSizePt),
                step: 1
            )
            .onChange(of: sliderValue) { _, newValue in
                let rounded = Int(newValue.rounded())
                if rounded != currentFontSizePt {
                    applySize(rounded)
                }
            }
            .accessibilityIdentifier("revue.textSize.slider")

            HStack(spacing: 6) {
                ForEach(Self.presets, id: \.self) { sizePt in
                    if sizePt >= minFontSizePt && sizePt <= maxFontSizePt {
                        if currentFontSizePt == sizePt {
                            Button("\(sizePt)") {
                                applySize(sizePt)
                            }
                            .font(.system(.footnote, design: .monospaced).weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .buttonStyle(.borderedProminent)
                            .tint(.cyan)
                        } else {
                            Button("\(sizePt)") {
                                applySize(sizePt)
                            }
                            .font(.system(.footnote, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }

            if savedDefaultFontSizePt == currentFontSizePt {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Saved as default (\(currentFontSizePt) pt)")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 2)
            } else {
                Button {
                    savedDefaultFontSizePt = currentFontSizePt
                    onSaveDefaultFontSize(currentFontSizePt)
                } label: {
                    Text("Save \(currentFontSizePt) pt as Default")
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .accessibilityIdentifier("revue.textSize.saveDefault")
            }

            if currentFontSizePt != effectiveDefaultFontSizePt {
                Button {
                    let target = effectiveDefaultFontSizePt
                    currentFontSizePt = target
                    sliderValue = Double(target)
                    columnsEstimate = onPreviewFontSize(target)
                } label: {
                    Text("Reset to Default (\(effectiveDefaultFontSizePt) pt)")
                        .font(.system(.footnote, design: .monospaced))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("revue.textSize.resetToDefault")
            }

            Divider()

            Toggle(isOn: $autoSaveFontSize) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-save changes as default")
                        .font(.subheadline)
                    Text("Pinch-to-zoom and size buttons persist across reviews")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: autoSaveFontSize) { _, enabled in
                onSetAutoSave(enabled)
                if enabled && savedDefaultFontSizePt != currentFontSizePt {
                    savedDefaultFontSizePt = currentFontSizePt
                    onSaveDefaultFontSize(currentFontSizePt)
                }
            }
            .accessibilityIdentifier("revue.textSize.autoSaveToggle")

            if savedDefaultFontSizePt != nil {
                Button(role: .destructive) {
                    savedDefaultFontSizePt = nil
                    onSaveDefaultFontSize(nil)
                    currentFontSizePt = serverDefaultFontSizePt
                    sliderValue = Double(serverDefaultFontSizePt)
                    columnsEstimate = onPreviewFontSize(serverDefaultFontSizePt)
                } label: {
                    Text("Use Server Default (\(serverDefaultFontSizePt) pt)")
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("revue.textSize.useServerDefault")
            }
        }
        .padding(16)
    }

    private func applySize(_ targetPt: Int) {
        let clamped = ReaderPreferences.clampFontSize(targetPt, min: minFontSizePt, max: maxFontSizePt)
        currentFontSizePt = clamped
        sliderValue = Double(clamped)
        columnsEstimate = onPreviewFontSize(clamped)
        if autoSaveFontSize {
            savedDefaultFontSizePt = clamped
            onSaveDefaultFontSize(clamped)
        }
    }
}
