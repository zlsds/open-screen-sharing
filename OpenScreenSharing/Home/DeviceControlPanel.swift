import Libsharing
import Observation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor
@Observable
final class DeviceControlController {
    var isLoading = false
    var hasLoadedStatus = false
    var transport: String?
    var rttMillis: Int32 = 0
    var brightnessSupported = false
    var brightnessSliderValue: Double = 50
    var isEditingBrightness = false
    var volumeSliderValue: Double = 50
    var volumeMuted = false
    var isEditingVolume = false
    var displayAsleep = false
    var caffeinateState = "off"
    var caffeinateDetail = ""
    var error: String?
    var restartNotice: String?
    var feedbackTrigger = 0
    var activeEndpointID: UUID?
    var activeHost: String?

    private static let closeQueue = DispatchQueue(label: "io.nekohasekai.screensharing.device-control.close", qos: .utility)

    private(set) var computer: Computer?
    private var selectedEndpoint: ComputerEndpoint?
    private var trackedHosts = Set<String>()
    private nonisolated(unsafe) var statusTask: Task<Void, Never>?
    private nonisolated(unsafe) var muteTask: Task<Void, Never>?
    private nonisolated(unsafe) var displayPowerTask: Task<Void, Never>?
    private nonisolated(unsafe) var caffeinateTask: Task<Void, Never>?
    private nonisolated(unsafe) var restartTask: Task<Void, Never>?
    private nonisolated(unsafe) var brightnessDebounceTask: Task<Void, Never>?
    private nonisolated(unsafe) var volumeDebounceTask: Task<Void, Never>?
    private nonisolated(unsafe) var brightnessCommitTask: Task<Void, Never>?
    private nonisolated(unsafe) var volumeCommitTask: Task<Void, Never>?
    private var sessionEpoch: UInt64 = 0
    private var statusGeneration: UInt64 = 0
    private var statusInFlightEpoch: UInt64?

    deinit {
        statusTask?.cancel()
        muteTask?.cancel()
        displayPowerTask?.cancel()
        caffeinateTask?.cancel()
        restartTask?.cancel()
        brightnessDebounceTask?.cancel()
        volumeDebounceTask?.cancel()
        brightnessCommitTask?.cancel()
        volumeCommitTask?.cancel()
    }

    var isCaffeinated: Bool {
        caffeinateState == "oss" || caffeinateState == "external"
    }

    var caffeinateSubtitle: String {
        switch caffeinateState {
        case "oss":
            return String(localized: "Active", table: "DeviceGallery")
        case "external":
            let detail = caffeinateDetail.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty || detail.lowercased() == "caffeinate" {
                return String(localized: "Active (Mac)", table: "DeviceGallery")
            }
            return "Active (\(detail))"
        default:
            return String(localized: "Off", table: "DeviceGallery")
        }
    }

    init(computer: Computer? = nil, selectedEndpoint: ComputerEndpoint? = nil) {
        self.computer = computer
        self.selectedEndpoint = selectedEndpoint
        if let computer {
            recordHosts(for: computer)
        }
    }

    func updateTarget(computer: Computer, selectedEndpoint: ComputerEndpoint? = nil) {
        let previousComputerID = self.computer?.id
        let previousEndpointID = self.selectedEndpoint?.id

        if previousComputerID != computer.id {
            if previousComputerID != nil {
                let nextHosts = Set(computer.endpoints.map(\.address.host).filter { !$0.isEmpty })
                let departedHosts = trackedHosts.subtracting(nextHosts)
                cancelAllTasks()
                closeHostsAsync(departedHosts)
                trackedHosts = nextHosts
            } else {
                recordHosts(for: computer)
            }
            resetState()
            self.computer = computer
            self.selectedEndpoint = selectedEndpoint
            return
        }

        recordHosts(for: computer)
        self.computer = computer
        self.selectedEndpoint = selectedEndpoint
        if previousEndpointID != selectedEndpoint?.id {
            cancelAllTasks()
            sessionEpoch &+= 1
            statusGeneration &+= 1
            statusInFlightEpoch = nil
            isLoading = false
            activeEndpointID = nil
            activeHost = nil
            transport = nil
            rttMillis = 0
            error = nil
        }
    }

    func clearTarget() {
        cleanupSessions()
        resetState()
        computer = nil
        selectedEndpoint = nil
    }

    private func resetState() {
        sessionEpoch &+= 1
        statusGeneration &+= 1
        statusInFlightEpoch = nil
        isLoading = false
        hasLoadedStatus = false
        transport = nil
        rttMillis = 0
        brightnessSupported = false
        brightnessSliderValue = 50
        isEditingBrightness = false
        volumeSliderValue = 50
        volumeMuted = false
        isEditingVolume = false
        displayAsleep = false
        caffeinateState = "off"
        caffeinateDetail = ""
        error = nil
        restartNotice = nil
        activeEndpointID = nil
        activeHost = nil
    }

    private func recordHosts(for computer: Computer) {
        for ep in computer.endpoints {
            let host = ep.address.host
            if !host.isEmpty {
                trackedHosts.insert(host)
            }
        }
    }

    private var sshHostKeyPrefKey: String? {
        guard let computer else { return nil }
        return "sshRemoteAppsHostKey.\(computer.id.uuidString)"
    }

    private func resolvedCredentials(for computer: Computer) -> (username: String, password: String) {
        if let stored = ComputerStore.shared.stored(computer.id),
           let password = stored.password,
           !password.isEmpty
        {
            let user = stored.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !user.isEmpty {
                return (user, password)
            }
        }
        let trimmedUsername = computer.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if computer.authenticates, !trimmedUsername.isEmpty, !computer.password.isEmpty {
            return (trimmedUsername, computer.password)
        }
        return ("", "")
    }

    private func candidateEndpoints(for computer: Computer) -> [ComputerEndpoint] {
        let endpoints = computer.endpoints
        if let explicit = selectedEndpoint {
            return [explicit]
        }
        var ordered: [ComputerEndpoint] = []
        if let activeID = activeEndpointID,
           let cached = endpoints.first(where: { $0.id == activeID })
        {
            ordered.append(cached)
        }
        for ep in endpoints where !ordered.contains(where: { $0.address.host == ep.address.host }) {
            ordered.append(ep)
        }
        return ordered
    }

    private func buildTarget(for computer: Computer, endpoint: ComputerEndpoint) -> DeviceControlTarget {
        let creds = resolvedCredentials(for: computer)
        let relayConfig = RelayPreferences.configuration(forComputerID: computer.id, endpointID: endpoint.id)
        let trustedHostKey = sshHostKeyPrefKey.flatMap { PreferenceStore.shared.value(String.self, for: $0) } ?? ""
        return DeviceControlTarget(
            host: endpoint.address.host,
            sshPort: 22,
            username: creds.username,
            password: creds.password,
            trustedHostKey: trustedHostKey,
            relayEnabled: relayConfig.isActiveConfiguration,
            relayPSKHex: relayConfig.isActiveConfiguration ? relayConfig.normalizedPSKHex : "",
            relayCtrlPort: Int32(relayConfig.effectiveControlPort)
        )
    }

    private func persistObservedHostKey(_ fingerprint: String) {
        guard let key = sshHostKeyPrefKey else { return }
        let trimmed = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let existing = PreferenceStore.shared.value(String.self, for: key) ?? ""
        if existing.isEmpty {
            PreferenceStore.shared.set(trimmed, for: key)
        }
    }

    private func applyResult(_ result: DeviceControlResult, endpoint: ComputerEndpoint, epoch: UInt64) {
        guard epoch == sessionEpoch else { return }
        activeEndpointID = endpoint.id
        activeHost = endpoint.address.host
        persistObservedHostKey(result.hostKeyFingerprint)
        transport = result.transport
        rttMillis = result.rttMillis
        error = nil
        hasLoadedStatus = true

        if !result.partial {
            if result.brightnessPct >= 0 {
                brightnessSupported = true
                if !isEditingBrightness {
                    brightnessSliderValue = Double(result.brightnessPct)
                }
            } else {
                brightnessSupported = false
            }
            if result.volumePct >= 0 && !isEditingVolume {
                volumeSliderValue = Double(result.volumePct)
            }
            volumeMuted = result.muted
            displayAsleep = result.displayAsleep
            if !result.caffeinateState.isEmpty {
                caffeinateState = result.caffeinateState
                caffeinateDetail = result.caffeinateDetail
            }
        } else {
            if result.brightnessPct >= 0 {
                brightnessSupported = true
                if !isEditingBrightness {
                    brightnessSliderValue = Double(result.brightnessPct)
                }
            }
            if result.volumePct >= 0 && !isEditingVolume {
                volumeSliderValue = Double(result.volumePct)
            }
            if !result.caffeinateState.isEmpty {
                caffeinateState = result.caffeinateState
                caffeinateDetail = result.caffeinateDetail
            }
        }
    }

    private func executeOperation(
        _ operation: @escaping @Sendable (DeviceControlTarget) async throws -> DeviceControlResult
    ) async throws -> (DeviceControlResult, ComputerEndpoint) {
        guard let computer else {
            throw NSError(
                domain: "DeviceControl",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "No reachable Mac address configured.")]
            )
        }
        let candidates = candidateEndpoints(for: computer)
        guard !candidates.isEmpty else {
            throw NSError(
                domain: "DeviceControl",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "No reachable Mac address configured.")]
            )
        }
        var lastError: Error?
        for endpoint in candidates {
            let target = buildTarget(for: computer, endpoint: endpoint)
            if !target.relayEnabled && (target.username.isEmpty || target.password.isEmpty) {
                lastError = NSError(
                    domain: "DeviceControl",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: String(
                            localized: "Add Mac login credentials or enable Anti-Loss Relay in Edit."
                        )
                    ]
                )
                continue
            }
            do {
                let res = try await operation(target)
                return (res, endpoint)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(
            domain: "DeviceControl",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: String(localized: "Unable to reach Mac.")]
        )
    }

    func refreshStatus(silent: Bool) {
        guard computer != nil else { return }
        if statusTask != nil, statusInFlightEpoch == sessionEpoch {
            if !silent {
                isLoading = true
                error = nil
            }
            return
        }
        statusTask?.cancel()
        let epoch = sessionEpoch
        statusGeneration &+= 1
        let generation = statusGeneration
        statusInFlightEpoch = epoch
        if !silent {
            isLoading = true
            error = nil
        }
        statusTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.statusGeneration == generation && self.sessionEpoch == epoch {
                    self.isLoading = false
                    self.statusTask = nil
                    self.statusInFlightEpoch = nil
                }
            }
            guard let self else { return }
            do {
                let (result, endpoint) = try await self.executeOperation { target in
                    try await Libsharing.deviceControlGetStatus(target)
                }
                guard !Task.isCancelled && self.sessionEpoch == epoch && self.statusGeneration == generation else { return }
                self.applyResult(result, endpoint: endpoint, epoch: epoch)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled && self.sessionEpoch == epoch && self.statusGeneration == generation else { return }
                if !silent || self.isLoading {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func setEditingBrightness(_ editing: Bool) {
        isEditingBrightness = editing
        if !editing && brightnessSupported {
            brightnessDebounceTask?.cancel()
            commitBrightness(Int32(brightnessSliderValue.rounded()))
        }
    }

    func scheduleBrightnessCommit(_ value: Int32) {
        let epoch = sessionEpoch
        brightnessDebounceTask?.cancel()
        brightnessDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled && epoch == self.sessionEpoch else { return }
            self.commitBrightness(value)
        }
    }

    private func commitBrightness(_ value: Int32) {
        let epoch = sessionEpoch
        brightnessCommitTask?.cancel()
        brightnessCommitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (result, endpoint) = try await self.executeOperation { target in
                    try await Libsharing.deviceControlSetBrightness(target, value)
                }
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.applyResult(result, endpoint: endpoint, epoch: epoch)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func setEditingVolume(_ editing: Bool) {
        isEditingVolume = editing
        if !editing {
            volumeDebounceTask?.cancel()
            commitVolume(Int32(volumeSliderValue.rounded()))
        }
    }

    func scheduleVolumeCommit(_ value: Int32) {
        let epoch = sessionEpoch
        volumeDebounceTask?.cancel()
        volumeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled && epoch == self.sessionEpoch else { return }
            self.commitVolume(value)
        }
    }

    private func commitVolume(_ value: Int32) {
        let epoch = sessionEpoch
        volumeCommitTask?.cancel()
        volumeCommitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (result, endpoint) = try await self.executeOperation { target in
                    try await Libsharing.deviceControlSetVolume(target, value)
                }
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.applyResult(result, endpoint: endpoint, epoch: epoch)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func toggleMute() {
        let nextMuted = !volumeMuted
        let epoch = sessionEpoch
        volumeMuted = nextMuted
        feedbackTrigger &+= 1
        muteTask?.cancel()
        muteTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (result, endpoint) = try await self.executeOperation { target in
                    try await Libsharing.deviceControlSetMuted(target, nextMuted)
                }
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.applyResult(result, endpoint: endpoint, epoch: epoch)
                self.volumeMuted = result.muted
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.volumeMuted = !nextMuted
                self.error = error.localizedDescription
            }
        }
    }

    func toggleDisplayPower() {
        let nextOn = displayAsleep
        let previousAsleep = displayAsleep
        let epoch = sessionEpoch
        displayAsleep = !nextOn
        feedbackTrigger &+= 1
        displayPowerTask?.cancel()
        displayPowerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (result, endpoint) = try await self.executeOperation { target in
                    try await Libsharing.deviceControlSetDisplayOn(target, nextOn)
                }
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.applyResult(result, endpoint: endpoint, epoch: epoch)
                self.displayAsleep = result.displayAsleep
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.displayAsleep = previousAsleep
                self.error = error.localizedDescription
            }
        }
    }

    func toggleCaffeinate() {
        let enable = !isCaffeinated
        let epoch = sessionEpoch
        feedbackTrigger &+= 1
        caffeinateTask?.cancel()
        caffeinateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (result, endpoint) = try await self.executeOperation { target in
                    try await Libsharing.deviceControlSetCaffeinate(target, enable)
                }
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.applyResult(result, endpoint: endpoint, epoch: epoch)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func performRestart() {
        guard let computer else { return }
        let epoch = sessionEpoch
        feedbackTrigger &+= 1
        error = nil
        restartNotice = String(localized: "Restarting “\(computer.displayName)”…", table: "DeviceGallery")
        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (result, endpoint) = try await self.executeOperation { target in
                    try await Libsharing.deviceControlRestart(target)
                }
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.applyResult(result, endpoint: endpoint, epoch: epoch)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled && epoch == self.sessionEpoch else { return }
                self.restartNotice = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func cancelAllTasks() {
        statusTask?.cancel()
        statusTask = nil
        statusInFlightEpoch = nil
        muteTask?.cancel()
        muteTask = nil
        displayPowerTask?.cancel()
        displayPowerTask = nil
        caffeinateTask?.cancel()
        caffeinateTask = nil
        restartTask?.cancel()
        restartTask = nil
        brightnessDebounceTask?.cancel()
        brightnessDebounceTask = nil
        volumeDebounceTask?.cancel()
        volumeDebounceTask = nil
        brightnessCommitTask?.cancel()
        brightnessCommitTask = nil
        volumeCommitTask?.cancel()
        volumeCommitTask = nil
    }

    private func closeHostsAsync(_ hosts: Set<String>) {
        let nonEmpty = hosts.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        Self.closeQueue.async {
            for host in nonEmpty {
                Libsharing.closeDeviceControlSessions(host)
            }
        }
    }

    func cleanupSessions() {
        sessionEpoch &+= 1
        statusGeneration &+= 1
        cancelAllTasks()
        isLoading = false
        let hostsToClose = trackedHosts
        trackedHosts.removeAll()
        closeHostsAsync(hostsToClose)
        if let computer {
            recordHosts(for: computer)
        }
    }
}

// MARK: - Shared Liquid Glass Control Components

struct DeviceControlTransportBadge: View {
    let controller: DeviceControlController
    let opaque: Bool

    var body: some View {
        let badgeContent = HStack(spacing: 6) {
            if controller.isLoading && controller.transport == nil {
                ProgressView()
                    .controlSize(.mini)
                Text("Connecting…", tableName: "DeviceGallery")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else if let transport = controller.transport {
                let isRelay = transport == "relay"
                Circle()
                    .fill(isRelay ? Color.green : Color.blue)
                    .frame(width: 7, height: 7)
                Text(verbatim: "\(isRelay ? "Relay" : "SSH") · \(max(1, controller.rttMillis))ms")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.86))
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 7, height: 7)
                Text("Offline", tableName: "DeviceGallery")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 11)
        .frame(minHeight: 32)

        Button {
            controller.refreshStatus(silent: false)
        } label: {
            badgeContent
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .sheetGlassSurface(in: Capsule(), interactive: true, opaque: opaque)
        .accessibilityLabel(Text("Refresh Control Status", tableName: "DeviceGallery"))
    }
}

struct DeviceControlSlidersCard: View {
    @Bindable var controller: DeviceControlController
    let opaque: Bool

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        VStack(spacing: 14) {
            // Native Brightness Slider
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "sun.max.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(controller.brightnessSupported ? Color.orange : Color.secondary)
                        .frame(width: 20)
                        .accessibilityHidden(true)

                    Text("Brightness", tableName: "DeviceGallery")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(controller.brightnessSupported ? .primary : .secondary)

                    Spacer()

                    if controller.brightnessSupported {
                        Text(verbatim: "\(Int(controller.brightnessSliderValue.rounded()))%")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Needs Relay", tableName: "DeviceGallery")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.tertiary)
                    }
                }

                Slider(
                    value: $controller.brightnessSliderValue,
                    in: 0...100,
                    onEditingChanged: { editing in
                        controller.setEditingBrightness(editing)
                    }
                )
                .disabled(!controller.brightnessSupported)
                .opacity(controller.brightnessSupported ? 1 : 0.45)
                .onChangeCompat(of: controller.brightnessSliderValue) { newValue in
                    guard controller.isEditingBrightness && controller.brightnessSupported else { return }
                    controller.scheduleBrightnessCommit(Int32(newValue.rounded()))
                }
            }

            Divider()
                .opacity(0.18)

            // Native Volume Slider + Native Glass Mute Toggle
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: controller.volumeMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(controller.volumeMuted ? Color.orange : Color.accentColor)
                        .frame(width: 20)
                        .accessibilityHidden(true)

                    Text("Volume", tableName: "DeviceGallery")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)

                    Spacer()

                    Text(
                        verbatim: controller.volumeMuted
                            ? String(localized: "Muted", table: "DeviceGallery")
                            : "\(Int(controller.volumeSliderValue.rounded()))%"
                    )
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(controller.volumeMuted ? Color.orange : Color.secondary)

                    Button {
                        controller.toggleMute()
                    } label: {
                        Image(systemName: controller.volumeMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(controller.volumeMuted ? Color.orange : Color.primary)
                            .frame(width: 30, height: 30)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .sheetGlassSurface(in: Circle(), interactive: true, opaque: opaque)
                    .disabled(!controller.hasLoadedStatus && controller.transport == nil)
                    .accessibilityLabel(
                        controller.volumeMuted
                            ? Text("Unmute", tableName: "DeviceGallery")
                            : Text("Mute", tableName: "DeviceGallery")
                    )
                }

                Slider(
                    value: $controller.volumeSliderValue,
                    in: 0...100,
                    onEditingChanged: { editing in
                        controller.setEditingVolume(editing)
                    }
                )
                .disabled(!controller.hasLoadedStatus && controller.transport == nil)
                .opacity(controller.volumeMuted ? 0.6 : 1)
                .onChangeCompat(of: controller.volumeSliderValue) { newValue in
                    guard controller.isEditingVolume else { return }
                    controller.scheduleVolumeCommit(Int32(newValue.rounded()))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .sheetGlassSurface(in: cardShape, interactive: false, opaque: opaque)
    }
}

struct DeviceControlActionTilesRow: View {
    let controller: DeviceControlController
    let opaque: Bool
    let onRequestRestart: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                tileButton(
                    icon: controller.displayAsleep ? "sun.max.fill" : "moon.zzz.fill",
                    title: controller.displayAsleep
                        ? String(localized: "Display On", table: "DeviceGallery")
                        : String(localized: "Display Off", table: "DeviceGallery"),
                    subtitle: controller.displayAsleep
                        ? String(localized: "Asleep", table: "DeviceGallery")
                        : String(localized: "Awake", table: "DeviceGallery"),
                    tint: controller.displayAsleep ? .indigo : .primary,
                    isActive: controller.displayAsleep,
                    isDestructive: false
                ) {
                    controller.toggleDisplayPower()
                }

                tileButton(
                    icon: controller.isCaffeinated ? "cup.and.saucer.fill" : "cup.and.saucer",
                    title: controller.isCaffeinated
                        ? String(localized: "Decaffeinate", table: "DeviceGallery")
                        : String(localized: "Caffeinate", table: "DeviceGallery"),
                    subtitle: controller.caffeinateSubtitle,
                    tint: controller.isCaffeinated ? .orange : .primary,
                    isActive: controller.isCaffeinated,
                    isDestructive: false
                ) {
                    controller.toggleCaffeinate()
                }

                tileButton(
                    icon: "arrow.clockwise.circle.fill",
                    title: String(localized: "Restart", table: "DeviceGallery"),
                    subtitle: String(localized: "Reboot Mac", table: "DeviceGallery"),
                    tint: .red,
                    isActive: false,
                    isDestructive: true,
                    action: onRequestRestart
                )
            }
        }
    }

    private func tileButton(
        icon: String,
        title: String,
        subtitle: String,
        tint: Color,
        isActive: Bool,
        isDestructive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let tileShape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isDestructive ? Color.red : (isActive ? tint : Color.accentColor))
                    .frame(height: 24)
                    .accessibilityHidden(true)

                Text(verbatim: title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isDestructive ? Color.red : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Text(verbatim: subtitle)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isActive ? tint : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 82)
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .background {
                if isActive {
                    tileShape.fill(tint.opacity(colorScheme == .dark ? 0.22 : 0.13))
                        .overlay(tileShape.strokeBorder(tint.opacity(0.45), lineWidth: 1))
                } else if isDestructive {
                    tileShape.fill(Color.red.opacity(colorScheme == .dark ? 0.14 : 0.08))
                        .overlay(tileShape.strokeBorder(Color.red.opacity(0.24), lineWidth: 1))
                }
            }
            .contentShape(tileShape)
        }
        .buttonStyle(.plain)
        .sheetGlassSurface(in: tileShape, interactive: true, opaque: opaque)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

struct DeviceControlStatusBanner: View {
    let controller: DeviceControlController
    let opaque: Bool
    var onEdit: (() -> Void)? = nil

    var body: some View {
        if let restartNotice = controller.restartNotice {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(verbatim: restartNotice)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .sheetGlassSurface(
                in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                interactive: false,
                opaque: opaque
            )
        } else if let controlError = controller.error {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                Text(verbatim: controlError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(3)
                if let onEdit {
                    Button(action: onEdit) {
                        Text("Edit")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
                Button {
                    controller.refreshStatus(silent: false)
                } label: {
                    Text("Retry", tableName: "DeviceGallery")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .sheetGlassSurface(
                in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                interactive: false,
                opaque: opaque
            )
        }
    }
}

struct DeviceControlRestartAlert: ViewModifier {
    let computerName: String
    @Binding var isPresented: Bool
    let onConfirm: () -> Void

    func body(content: Content) -> some View {
        content
            .alert(
                String(localized: "Restart “\(computerName)”?", table: "DeviceGallery"),
                isPresented: $isPresented
            ) {
                Button(String(localized: "Cancel"), role: .cancel) {}
                Button(String(localized: "Restart", table: "DeviceGallery"), role: .destructive) {
                    onConfirm()
                }
            } message: {
                Text(
                    "Active apps and unsaved work on this Mac will be interrupted, and it will disconnect for 30–60 seconds while restarting.",
                    tableName: "DeviceGallery"
                )
            }
    }
}

enum SheetSurfaceColor {
    static var groupedBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    static var secondaryGroupedBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    static var tertiaryGroupedBackground: Color {
        #if os(iOS)
        Color(uiColor: .tertiarySystemGroupedBackground)
        #else
        Color(nsColor: .controlColor)
        #endif
    }
}

extension View {
    @ViewBuilder
    func sheetGlassSurface<S: InsettableShape>(in shape: S, interactive: Bool, opaque: Bool) -> some View {
        if opaque {
            background(SheetSurfaceColor.secondaryGroupedBackground, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.18), lineWidth: 1).allowsHitTesting(false))
        } else {
            glassEffect(.regular.interactive(interactive), in: shape)
        }
    }
}
