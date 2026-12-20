import AVFoundation
import Combine
import Foundation
import RevueCore
import SwiftUI
import UIKit

/// Thread-safe gate coordinating active dictation recording sessions against passive audio-input
/// discovery so background discovery never reconfigures or deactivates an active recording.
final class DictationAudioSessionGate: @unchecked Sendable {
    static let shared = DictationAudioSessionGate()

    private let lock = NSLock()
    private var activeRecordingCount: Int = 0

    var isRecordingActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeRecordingCount > 0
    }

    func beginRecording() {
        lock.lock()
        activeRecordingCount += 1
        lock.unlock()
    }

    /// Decrements the active recording counter and returns `true` iff no recordings remain active.
    /// Callers must only deactivate `AVAudioSession` when this returns `true`.
    @discardableResult
    func endRecording() -> Bool {
        lock.lock()
        activeRecordingCount = max(0, activeRecordingCount - 1)
        let becameIdle = (activeRecordingCount == 0)
        lock.unlock()
        return becameIdle
    }

    /// Runs `body` synchronously under the gate lock only while no recording is active.
    /// Returns `nil` immediately if a recording session currently owns `AVAudioSession`.
    func runDiscoveryIfIdle<T>(_ body: () -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard activeRecordingCount == 0 else { return nil }
        return body()
    }
}

/// Controls whether input discovery may perform a brief, mix-safe session activation probe
/// when idle so hardware routes (such as Bluetooth HFP) populate reliably.
enum DictationAudioDiscoveryMode: Sendable {
    /// Never call `setActive(true)`; only read available inputs passively.
    case passiveOnly
    /// Briefly activate only if passive discovery returned zero inputs.
    case ifEmpty
    /// Explicit user refresh: briefly activate when idle to force-refresh Bluetooth/USB ports.
    case forceWhenIdle
}

/// Snapshot returned from `AVAudioSession` input discovery (pure-Swift `Sendable`).
struct DictationAudioInputSnapshot: Sendable {
    let available: [DictationAudioInputDescriptor]
    let activeRoute: DictationAudioInputDescriptor?
    let includesBluetoothHFP: Bool
}

/// Shared AVAudioSession helpers for input port mapping, recording configuration, and discovery.
enum DictationAudioSessionHelper {
    static var bluetoothHFPOption: AVAudioSession.CategoryOptions {
        #if compiler(>=6.2)
        return .allowBluetoothHFP
        #else
        return .allowBluetooth
        #endif
    }

    static func portKind(for portType: AVAudioSession.Port) -> DictationAudioInputKind {
        switch portType {
        case .builtInMic:
            return .builtInMic
        case .bluetoothHFP:
            return .bluetoothHFP
        case .usbAudio:
            return .usbAudio
        case .headsetMic:
            return .headsetMic
        case .lineIn:
            return .lineIn
        case .carAudio:
            return .carAudio
        case .continuityMicrophone:
            return .continuityMic
        default:
            return .other
        }
    }

    static func descriptor(from port: AVAudioSessionPortDescription) -> DictationAudioInputDescriptor {
        let sources: [DictationAudioInputDataSource] = (port.dataSources ?? []).map { source in
            DictationAudioInputDataSource(
                id: source.dataSourceID.intValue,
                name: source.dataSourceName
            )
        }
        return DictationAudioInputDescriptor(
            uid: port.uid,
            name: port.portName,
            kind: portKind(for: port.portType),
            dataSources: sources,
            selectedDataSourceID: port.selectedDataSource?.dataSourceID.intValue
        )
    }

    static func snapshot(from session: AVAudioSession) -> DictationAudioInputSnapshot {
        let rawPorts = session.availableInputs ?? []
        let descriptors = DictationAudioInputResolver.sortedInputs(rawPorts.map(descriptor(from:)))
        let activeRoute = session.currentRoute.inputs.first.map(descriptor(from:))
        let includesBluetoothHFP = session.categoryOptions.contains(bluetoothHFPOption)
        return DictationAudioInputSnapshot(
            available: descriptors,
            activeRoute: activeRoute,
            includesBluetoothHFP: includesBluetoothHFP
        )
    }

    static func recordingCategoryOptions(includeBluetoothHFP: Bool) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.duckOthers, .defaultToSpeaker]
        if includeBluetoothHFP {
            options.insert(bluetoothHFPOption)
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                options.insert(.bluetoothHighQualityRecording)
            }
            #endif
        } else {
            // Keep A2DP Bluetooth headphones in stereo output mode when explicitly recording
            // from Built-In Mic or USB/wired input, avoiding unnecessary HFP SCO handoff.
            options.insert(.allowBluetoothA2DP)
        }
        return options
    }

    /// Configures `AVAudioSession` for voice dictation recording with graceful fallbacks so
    /// extended options (such as iOS 26 Bluetooth high-quality recording) never block dictation.
    static func configureForRecording(
        session: AVAudioSession,
        includeBluetoothHFP: Bool
    ) throws {
        let preferredOptions = recordingCategoryOptions(includeBluetoothHFP: includeBluetoothHFP)
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: preferredOptions)
            return
        } catch {
            var fallbackOptions: AVAudioSession.CategoryOptions = [.duckOthers, .defaultToSpeaker]
            if includeBluetoothHFP {
                fallbackOptions.insert(bluetoothHFPOption)
            }
            do {
                try session.setCategory(.playAndRecord, mode: .default, options: fallbackOptions)
                return
            } catch {
                let minimalOptions: AVAudioSession.CategoryOptions = includeBluetoothHFP
                    ? [bluetoothHFPOption]
                    : []
                try session.setCategory(.record, mode: .default, options: minimalOptions)
            }
        }
    }

    private static func configureForPassiveDiscovery(session: AVAudioSession) {
        let preferredOptions: AVAudioSession.CategoryOptions = [
            bluetoothHFPOption,
            .mixWithOthers,
            .defaultToSpeaker,
        ]
        if (try? session.setCategory(.playAndRecord, mode: .default, options: preferredOptions)) != nil {
            return
        }
        let fallbackOptions: AVAudioSession.CategoryOptions = [
            bluetoothHFPOption,
            .defaultToSpeaker,
        ]
        if (try? session.setCategory(.playAndRecord, mode: .default, options: fallbackOptions)) != nil {
            return
        }
        try? session.setCategory(.record, mode: .default, options: [bluetoothHFPOption])
    }

    /// Discovers currently available audio inputs. Never modifies the audio session while a
    /// recording is active.
    static func discoverInputs(
        probeMode: DictationAudioDiscoveryMode,
        clearPreferredInputFirst: Bool = false
    ) -> DictationAudioInputSnapshot {
        let session = AVAudioSession.sharedInstance()
        if let idleSnapshot = DictationAudioSessionGate.shared.runDiscoveryIfIdle({
            let needsCategory = (session.category != .playAndRecord && session.category != .record)
                || !session.categoryOptions.contains(bluetoothHFPOption)
            if needsCategory {
                configureForPassiveDiscovery(session: session)
            }
            if clearPreferredInputFirst {
                try? session.setPreferredInput(nil)
            }
            var snap = snapshot(from: session)
            let shouldProbe: Bool
            switch probeMode {
            case .passiveOnly:
                shouldProbe = false
            case .ifEmpty:
                shouldProbe = snap.available.isEmpty
            case .forceWhenIdle:
                shouldProbe = true
            }
            if shouldProbe {
                if (try? session.setActive(true)) != nil {
                    if clearPreferredInputFirst {
                        try? session.setPreferredInput(nil)
                    }
                    snap = snapshot(from: session)
                    try? session.setActive(false, options: [.notifyOthersOnDeactivation])
                }
            }
            return snap
        }) {
            return idleSnapshot
        }
        return snapshot(from: session)
    }
}

/// Shared main-actor manager tracking available iPadOS audio inputs and the persisted dictation
/// audio source preference across Settings and all dictation composers.
@MainActor
final class DictationAudioInputManager: ObservableObject {
    static let shared = DictationAudioInputManager()

    @Published private(set) var availableInputs: [DictationAudioInputDescriptor] = []
    @Published private(set) var activeRouteInput: DictationAudioInputDescriptor? = nil
    @Published private(set) var selectedInput: DictationAudioInputSelection?
    @Published private(set) var isRefreshing: Bool = false

    private var refreshGeneration: Int = 0
    private var refreshTask: Task<Void, Never>?
    private var routeChangeToken: NSObjectProtocol?
    private var mediaResetToken: NSObjectProtocol?
    private var availableInputsChangeToken: NSObjectProtocol?
    private var foregroundToken: NSObjectProtocol?

    private init() {
        selectedInput = ReaderPreferencesStore.load().dictationAudioInput

        routeChangeToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                DictationAudioInputManager.shared.handleAudioRouteDidChange()
            }
        }

        mediaResetToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                DictationAudioInputManager.shared.handleAudioRouteDidChange()
            }
        }

        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            availableInputsChangeToken = NotificationCenter.default.addObserver(
                forName: AVAudioSession.availableInputsChangeNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    DictationAudioInputManager.shared.handleAudioRouteDidChange()
                }
            }
        }
        #endif

        foregroundToken = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                let mgr = DictationAudioInputManager.shared
                mgr.syncFromPreferences()
                if !mgr.availableInputs.isEmpty {
                    mgr.refreshAvailableInputs(probeMode: .passiveOnly)
                }
            }
        }
    }

    var currentResolution: DictationAudioInputResolution {
        DictationAudioInputResolver.resolve(
            preference: selectedInput,
            available: availableInputs,
            activeRoute: activeRouteInput
        )
    }

    var isSelectedInputUnavailable: Bool {
        if case .unavailableFallback = currentResolution {
            return true
        }
        return false
    }

    func syncFromPreferences() {
        let saved = ReaderPreferencesStore.load().dictationAudioInput
        if selectedInput != saved {
            selectedInput = saved
            if saved == nil {
                clearPreferredInputAndRefreshIfIdle()
            }
        }
    }

    func selectInput(_ selection: DictationAudioInputSelection?) {
        ReaderPreferencesStore.saveDictationAudioInput(selection)
        selectedInput = selection
        if selection == nil {
            clearPreferredInputAndRefreshIfIdle()
        }
    }

    private func clearPreferredInputAndRefreshIfIdle() {
        refreshAvailableInputs(probeMode: .passiveOnly, clearPreferredInputFirst: true)
    }

    func selectAutomatic() {
        selectInput(nil)
    }

    func selectPort(
        _ descriptor: DictationAudioInputDescriptor,
        dataSource: DictationAudioInputDataSource? = nil
    ) {
        selectInput(descriptor.asSelection(dataSource: dataSource))
    }

    func updateLiveSnapshot(
        available: [DictationAudioInputDescriptor],
        activeRoute: DictationAudioInputDescriptor?,
        includesBluetoothHFP: Bool
    ) {
        if !available.isEmpty {
            availableInputs = DictationAudioInputResolver.mergeDiscoveredInputs(
                previous: availableInputs,
                fresh: available,
                snapshotIncludesBluetoothHFP: includesBluetoothHFP
            )
        }
        activeRouteInput = activeRoute
    }

    func refreshAvailableInputs(
        probeMode: DictationAudioDiscoveryMode = .passiveOnly,
        clearPreferredInputFirst: Bool = false
    ) {
        refreshGeneration += 1
        let gen = refreshGeneration
        isRefreshing = true
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            let snap = await Task.detached(priority: .userInitiated) {
                DictationAudioSessionHelper.discoverInputs(
                    probeMode: probeMode,
                    clearPreferredInputFirst: clearPreferredInputFirst
                )
            }.value
            guard !Task.isCancelled, let self, self.refreshGeneration == gen else { return }
            self.availableInputs = DictationAudioInputResolver.mergeDiscoveredInputs(
                previous: self.availableInputs,
                fresh: snap.available,
                snapshotIncludesBluetoothHFP: snap.includesBluetoothHFP
            )
            self.activeRouteInput = snap.activeRoute
            self.isRefreshing = false
        }
    }

    private func handleAudioRouteDidChange() {
        refreshAvailableInputs(probeMode: .passiveOnly)
    }
}

// MARK: - Reusable Audio Source Selector UI

enum DictationAudioInputMenuStyle {
    /// Pill button for sheet dictation composers (`LineEditComposerView`, `CommitMessageEditorView`, `AgentQuestionSheetView`).
    case sheetPill(accent: Color)
    /// Compact capsule matching `AgentQuestionSheetView` chat bar controls.
    case compactCapsule
    /// Borderless T3-Code context row button matching `T3NewThreadPane` & `WorkSessionDetailView`.
    case t3Inline
}

/// Shared menu items listing Automatic (System Default), connected audio inputs (with optional
/// capsule submenus when a port exposes multiple data sources), disconnected saved input state,
/// and an on-demand refresh action.
@MainActor
struct DictationAudioInputMenuItems: View {
    @ObservedObject private var manager = DictationAudioInputManager.shared
    var isDisabled: Bool = false

    private var automaticTitle: String {
        if let predicted = DictationAudioInputResolver.predictedSystemDefault(
            from: manager.availableInputs,
            activeRoute: manager.activeRouteInput
        ) {
            return "Automatic (\(predicted.name))"
        }
        return "Automatic (System Default)"
    }

    var body: some View {
        Section("Audio Input") {
            Button {
                manager.selectAutomatic()
            } label: {
                if manager.selectedInput == nil {
                    Label(automaticTitle, systemImage: "checkmark")
                } else {
                    Label(automaticTitle, systemImage: "mic")
                }
            }
            .disabled(isDisabled)

            ForEach(manager.availableInputs) { input in
                portMenuEntry(for: input)
            }
        }

        if case let .unavailableFallback(requested, _) = manager.currentResolution {
            Section("Saved Input (Disconnected)") {
                Button {
                    // Keep saved preference intact while disconnected.
                } label: {
                    Label("\(requested.displayName) (Unavailable)", systemImage: "checkmark")
                }
                .disabled(true)

                Button {
                    manager.selectAutomatic()
                } label: {
                    Label("Use Automatic Instead", systemImage: "arrow.uturn.backward")
                }
                .disabled(isDisabled)
            }
        }

        Section {
            Button {
                manager.refreshAvailableInputs(probeMode: .forceWhenIdle)
            } label: {
                Label("Refresh Audio Sources", systemImage: "arrow.clockwise")
            }
            .disabled(isDisabled)
        }
    }

    @ViewBuilder
    private func portMenuEntry(for input: DictationAudioInputDescriptor) -> some View {
        let isPortSelected = DictationAudioInputResolver.isPortSelected(
            input,
            preference: manager.selectedInput,
            available: manager.availableInputs
        )

        if input.dataSources.count > 1 {
            let isAutoCapsule = DictationAudioInputResolver.isPortSelectedWithAutomaticDataSource(
                input,
                preference: manager.selectedInput,
                available: manager.availableInputs
            )
            Menu {
                Button {
                    manager.selectPort(input, dataSource: nil)
                } label: {
                    if isAutoCapsule {
                        Label("Automatic Capsule", systemImage: "checkmark")
                    } else {
                        Text("Automatic Capsule")
                    }
                }
                .disabled(isDisabled)

                ForEach(input.dataSources) { source in
                    let isSourceSelected = DictationAudioInputResolver.isPortSelected(
                        input,
                        dataSourceID: source.id,
                        preference: manager.selectedInput,
                        available: manager.availableInputs
                    )
                    Button {
                        manager.selectPort(input, dataSource: source)
                    } label: {
                        if isSourceSelected {
                            Label(source.name, systemImage: "checkmark")
                        } else {
                            Text(source.name)
                        }
                    }
                    .disabled(isDisabled)
                }
            } label: {
                if isPortSelected {
                    Label(input.settingsDisplayLabel, systemImage: "checkmark")
                } else {
                    Label(input.settingsDisplayLabel, systemImage: input.kind.sfSymbolName)
                }
            }
        } else {
            Button {
                manager.selectPort(input)
            } label: {
                if isPortSelected {
                    Label(input.settingsDisplayLabel, systemImage: "checkmark")
                } else {
                    Label(input.settingsDisplayLabel, systemImage: input.kind.sfSymbolName)
                }
            }
            .disabled(isDisabled)
        }
    }
}

/// Compact inline audio source picker shown alongside dictation controls across Revue.
@MainActor
struct DictationAudioInputPickerMenu: View {
    let style: DictationAudioInputMenuStyle
    var isDisabled: Bool = false
    var activeRecordingInputName: String? = nil
    var accessibilityID: String? = nil

    @ObservedObject private var manager = DictationAudioInputManager.shared

    private var labelText: String {
        DictationAudioInputResolver.compactButtonLabel(
            preference: manager.selectedInput,
            available: manager.availableInputs,
            activeRoute: manager.activeRouteInput,
            activeRecordingInputName: activeRecordingInputName
        )
    }

    private var symbolName: String {
        if let live = activeRecordingInputName, !live.isEmpty {
            return manager.activeRouteInput?.kind.sfSymbolName ?? "mic.fill"
        }
        return DictationAudioInputResolver.buttonSymbolName(
            preference: manager.selectedInput,
            available: manager.availableInputs,
            activeRoute: manager.activeRouteInput
        )
    }

    private var isUnavailable: Bool {
        activeRecordingInputName == nil && manager.isSelectedInputUnavailable
    }

    private var isCustomSelection: Bool {
        manager.selectedInput != nil
    }

    var body: some View {
        Group {
            if isDisabled {
                menuLabel(showChevron: false)
                    .opacity(0.88)
            } else {
                Menu {
                    DictationAudioInputMenuItems(isDisabled: isDisabled)
                } label: {
                    menuLabel(showChevron: true)
                }
            }
        }
        .accessibilityLabel("Dictation Audio Input: \(labelText)")
        .modifier(OptionalAccessibilityIDModifier(id: accessibilityID))
        .onAppear {
            manager.syncFromPreferences()
            manager.refreshAvailableInputs(probeMode: .passiveOnly)
        }
    }

    @ViewBuilder
    private func menuLabel(showChevron: Bool) -> some View {
        switch style {
        case let .sheetPill(accent):
            HStack(spacing: 5) {
                Image(systemName: symbolName)
                    .font(.system(size: 11, weight: .semibold))
                Text("Input: \(labelText)")
                    .font(.system(.caption, design: .rounded).weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if showChevron {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .opacity(0.75)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isUnavailable
                    ? Color.orange.opacity(0.16)
                    : (isCustomSelection ? accent.opacity(0.14) : Color(uiColor: .secondarySystemBackground))
            )
            .foregroundStyle(
                isUnavailable
                    ? Color.orange
                    : (isCustomSelection ? accent : Color.secondary)
            )
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(
                        isUnavailable
                            ? Color.orange.opacity(0.35)
                            : (isCustomSelection ? accent.opacity(0.30) : Color.secondary.opacity(0.22)),
                        lineWidth: 0.75
                    )
            )

        case .compactCapsule:
            HStack(spacing: 3.5) {
                Image(systemName: symbolName)
                    .font(.system(size: 9.5, weight: .semibold))
                Text(labelText)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if showChevron {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                isUnavailable
                    ? Color.orange.opacity(0.16)
                    : Color(uiColor: .secondarySystemBackground)
            )
            .foregroundStyle(isUnavailable ? Color.orange : Color.secondary)
            .clipShape(Capsule())

        case .t3Inline:
            HStack(spacing: 4.5) {
                Image(systemName: symbolName)
                    .font(.system(size: 11, weight: .medium))
                Text(labelText)
                    .font(.system(size: 12, weight: isCustomSelection ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if showChevron {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(T3QueuePalette.textTertiary)
                }
            }
            .foregroundStyle(
                isUnavailable
                    ? T3QueuePalette.queuedAmber
                    : (isCustomSelection ? T3QueuePalette.textPrimary : T3QueuePalette.textSecondary)
            )
        }
    }
}

private struct OptionalAccessibilityIDModifier: ViewModifier {
    let id: String?

    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}
