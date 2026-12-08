import RevueCore
import SwiftUI

/// Unified in-reader `Aa` Display & Controls popover:
/// - Text size adjustment + default persistence
/// - Theme selector (Molokai / Light), persisted across launches
/// - Bulk file collapse / expand & expanded-context reset
/// - Optional reader chrome toggles (Approve/Reject buttons, Reading Guide line, One-hand Paging Rail)
/// - Discreet Stage 1 Lab diagnostics entry
@MainActor
struct TextSizePopoverView: View {
    let minFontSizePt: Int
    let maxFontSizePt: Int
    let serverDefaultFontSizePt: Int
    let collapsibleFileCount: Int
    let collapsedFileCount: Int
    let hasExpandedContext: Bool
    let onPreviewFontSize: @MainActor (Int) -> Int
    let onSaveDefaultFontSize: @MainActor (Int?) -> Void
    let onSetAutoSave: @MainActor (Bool) -> Void
    let onSetTheme: @MainActor (String) -> Void
    let onSetShowDecisionControls: @MainActor (Bool) -> Void
    let onSetShowReadingGuide: @MainActor (Bool) -> Void
    let onSetShowThumbRail: @MainActor (Bool) -> Int
    let onSetRailSide: @MainActor (RailSide) -> Void
    let onCollapseAllFiles: @MainActor (Bool) -> Void
    let onResetExpandedContext: @MainActor () -> Void
    let onOpenDiagnostics: @MainActor () -> Void

    @State private var currentFontSizePt: Int
    @State private var sliderValue: Double
    @State private var savedDefaultFontSizePt: Int?
    @State private var autoSaveFontSize: Bool
    @State private var columnsEstimate: Int
    @State private var themeName: String
    @State private var showDecisionControls: Bool
    @State private var showReadingGuide: Bool
    @State private var showThumbRail: Bool
    @State private var railSide: RailSide
    @State private var localCollapsedCount: Int
    @State private var localHasExpandedContext: Bool

    private static let presets = [10, 11, 12, 13, 15]

    init(
        currentFontSizePt: Int,
        savedDefaultFontSizePt: Int?,
        autoSaveFontSize: Bool,
        columnsEstimate: Int,
        minFontSizePt: Int,
        maxFontSizePt: Int,
        serverDefaultFontSizePt: Int,
        currentTheme: String,
        showDecisionControls: Bool,
        showReadingGuide: Bool,
        showThumbRail: Bool,
        railSide: RailSide,
        collapsibleFileCount: Int,
        collapsedFileCount: Int,
        hasExpandedContext: Bool,
        onPreviewFontSize: @escaping @MainActor (Int) -> Int,
        onSaveDefaultFontSize: @escaping @MainActor (Int?) -> Void,
        onSetAutoSave: @escaping @MainActor (Bool) -> Void,
        onSetTheme: @escaping @MainActor (String) -> Void,
        onSetShowDecisionControls: @escaping @MainActor (Bool) -> Void,
        onSetShowReadingGuide: @escaping @MainActor (Bool) -> Void,
        onSetShowThumbRail: @escaping @MainActor (Bool) -> Int,
        onSetRailSide: @escaping @MainActor (RailSide) -> Void,
        onCollapseAllFiles: @escaping @MainActor (Bool) -> Void,
        onResetExpandedContext: @escaping @MainActor () -> Void,
        onOpenDiagnostics: @escaping @MainActor () -> Void
    ) {
        self.minFontSizePt = minFontSizePt
        self.maxFontSizePt = maxFontSizePt
        self.serverDefaultFontSizePt = serverDefaultFontSizePt
        self.collapsibleFileCount = collapsibleFileCount
        self.collapsedFileCount = collapsedFileCount
        self.hasExpandedContext = hasExpandedContext
        self.onPreviewFontSize = onPreviewFontSize
        self.onSaveDefaultFontSize = onSaveDefaultFontSize
        self.onSetAutoSave = onSetAutoSave
        self.onSetTheme = onSetTheme
        self.onSetShowDecisionControls = onSetShowDecisionControls
        self.onSetShowReadingGuide = onSetShowReadingGuide
        self.onSetShowThumbRail = onSetShowThumbRail
        self.onSetRailSide = onSetRailSide
        self.onCollapseAllFiles = onCollapseAllFiles
        self.onResetExpandedContext = onResetExpandedContext
        self.onOpenDiagnostics = onOpenDiagnostics

        _currentFontSizePt = State(initialValue: currentFontSizePt)
        _sliderValue = State(initialValue: Double(currentFontSizePt))
        _savedDefaultFontSizePt = State(initialValue: savedDefaultFontSizePt)
        _autoSaveFontSize = State(initialValue: autoSaveFontSize)
        _columnsEstimate = State(initialValue: columnsEstimate)
        _themeName = State(initialValue: currentTheme.lowercased() == "light" ? "light" : "molokai")
        _showDecisionControls = State(initialValue: showDecisionControls)
        _showReadingGuide = State(initialValue: showReadingGuide)
        _showThumbRail = State(initialValue: showThumbRail)
        _railSide = State(initialValue: railSide)
        _localCollapsedCount = State(initialValue: collapsedFileCount)
        _localHasExpandedContext = State(initialValue: hasExpandedContext)
    }

    private var effectiveDefaultFontSizePt: Int {
        savedDefaultFontSizePt ?? serverDefaultFontSizePt
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // MARK: - Text Size
                VStack(alignment: .leading, spacing: 10) {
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
                                .font(.system(size: 17, weight: .semibold, design: .monospaced))
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(.bordered)
                        .disabled(currentFontSizePt <= minFontSizePt)
                        .accessibilityIdentifier("revue.textSize.decrease")

                        Text("\(currentFontSizePt) pt")
                            .font(.system(size: 18, weight: .bold, design: .monospaced))
                            .frame(minWidth: 68)
                            .multilineTextAlignment(.center)

                        Button {
                            applySize(currentFontSizePt + 1)
                        } label: {
                            Text("A+")
                                .font(.system(size: 17, weight: .semibold, design: .monospaced))
                                .frame(maxWidth: .infinity, minHeight: 40)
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

                    if savedDefaultFontSizePt != currentFontSizePt {
                        Button {
                            savedDefaultFontSizePt = currentFontSizePt
                            onSaveDefaultFontSize(currentFontSizePt)
                        } label: {
                            Text("Save \(currentFontSizePt) pt as Default")
                                .font(.system(.footnote, design: .monospaced).weight(.semibold))
                                .frame(maxWidth: .infinity)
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

                    Toggle(isOn: $autoSaveFontSize) {
                        Text("Auto-save size changes")
                            .font(.subheadline)
                    }
                    .onChange(of: autoSaveFontSize) { _, enabled in
                        onSetAutoSave(enabled)
                        if enabled && savedDefaultFontSizePt != currentFontSizePt {
                            savedDefaultFontSizePt = currentFontSizePt
                            onSaveDefaultFontSize(currentFontSizePt)
                        }
                    }
                    .accessibilityIdentifier("revue.textSize.autoSaveToggle")
                }

                Divider()

                // MARK: - Theme
                VStack(alignment: .leading, spacing: 8) {
                    Text("Theme")
                        .font(.headline)

                    Picker("Theme", selection: $themeName) {
                        Text("Molokai").tag("molokai")
                        Text("Light").tag("light")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: themeName) { _, newTheme in
                        onSetTheme(newTheme)
                    }
                    .accessibilityIdentifier("revue.display.themePicker")
                }

                // MARK: - Files in Diff
                if collapsibleFileCount > 0 || localHasExpandedContext {
                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Diff Files")
                                .font(.headline)
                            Spacer()
                            if collapsibleFileCount > 0 {
                                Text("\(collapsibleFileCount - localCollapsedCount)/\(collapsibleFileCount) open")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if collapsibleFileCount > 0 {
                            HStack(spacing: 8) {
                                Button {
                                    localCollapsedCount = collapsibleFileCount
                                    onCollapseAllFiles(true)
                                } label: {
                                    Label("Collapse All", systemImage: "rectangle.compress.vertical")
                                        .font(.footnote.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .disabled(localCollapsedCount >= collapsibleFileCount)
                                .accessibilityIdentifier("revue.display.collapseAll")

                                Button {
                                    localCollapsedCount = 0
                                    onCollapseAllFiles(false)
                                } label: {
                                    Label("Expand All", systemImage: "rectangle.expand.vertical")
                                        .font(.footnote.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .disabled(localCollapsedCount == 0)
                                .accessibilityIdentifier("revue.display.expandAll")
                            }
                        }

                        if localHasExpandedContext {
                            Button {
                                localHasExpandedContext = false
                                onResetExpandedContext()
                            } label: {
                                Label("Reset Expanded Context", systemImage: "arrow.counterclockwise")
                                    .font(.footnote.weight(.medium))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("revue.display.resetContext")
                        }
                    }
                }

                Divider()

                // MARK: - Reader Chrome Toggles
                VStack(alignment: .leading, spacing: 10) {
                    Text("Reader Controls")
                        .font(.headline)

                    Toggle(isOn: $showDecisionControls) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Approve / Reject buttons")
                                .font(.subheadline)
                            Text("Show Yes/No commit decisions in the bottom bar")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: showDecisionControls) { _, enabled in
                        onSetShowDecisionControls(enabled)
                    }
                    .accessibilityIdentifier("revue.display.decisionControlsToggle")

                    Toggle(isOn: $showReadingGuide) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Reading guide line")
                                .font(.subheadline)
                            Text("Horizontal focus marker across the code view")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: showReadingGuide) { _, enabled in
                        onSetShowReadingGuide(enabled)
                    }
                    .accessibilityIdentifier("revue.display.readingGuideToggle")

                    Toggle(isOn: $showThumbRail) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("One-hand paging rail")
                                .font(.subheadline)
                            Text("Optional edge rail for thumb Prev / Next stepping")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: showThumbRail) { _, enabled in
                        columnsEstimate = onSetShowThumbRail(enabled)
                    }
                    .accessibilityIdentifier("revue.display.thumbRailToggle")

                    if showThumbRail {
                        Picker("Rail Side", selection: $railSide) {
                            Text("Left Edge").tag(RailSide.left)
                            Text("Right Edge").tag(RailSide.right)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: railSide) { _, side in
                            onSetRailSide(side)
                        }
                        .accessibilityIdentifier("revue.display.railSidePicker")
                    }
                }

                Divider()

                HStack {
                    if savedDefaultFontSizePt != nil {
                        Button(role: .destructive) {
                            savedDefaultFontSizePt = nil
                            onSaveDefaultFontSize(nil)
                            currentFontSizePt = serverDefaultFontSizePt
                            sliderValue = Double(serverDefaultFontSizePt)
                            columnsEstimate = onPreviewFontSize(serverDefaultFontSizePt)
                        } label: {
                            Text("Server Default (\(serverDefaultFontSizePt)pt)")
                                .font(.caption)
                        }
                        .accessibilityIdentifier("revue.textSize.useServerDefault")
                    }

                    Spacer()

                    Button {
                        onOpenDiagnostics()
                    } label: {
                        Label("Diagnostics", systemImage: "wrench.and.screwdriver")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("revue.stage1LabButton")
                }
            }
            .padding(16)
        }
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
