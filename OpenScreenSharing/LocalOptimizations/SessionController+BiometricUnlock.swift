import CryptoKit
import Darwin
import Foundation
import QuartzCore
#if os(macOS)
import AppKit
#endif

private nonisolated struct ActiveOnLinkIPv4Subnet {
    let address: UInt32
    let netmask: UInt32

    func contains(_ target: UInt32) -> Bool {
        (address & netmask) == (target & netmask)
    }

    static func active() -> [Self]? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }

        var subnets: [Self] = []
        var current = head
        while let entry = current?.pointee {
            current = entry.ifa_next
            guard let name = entry.ifa_name,
                  let address = ipv4Value(entry.ifa_addr),
                  let netmask = ipv4Value(entry.ifa_netmask, allowsCompactMask: true),
                  netmask != 0,
                  isPhysicalInterface(String(cString: name), flags: entry.ifa_flags, address: address)
            else { continue }
            subnets.append(Self(address: address, netmask: netmask))
        }
        return subnets
    }

    private static let hotspotSubnet = ActiveOnLinkIPv4Subnet(address: 0xAC14_0A00, netmask: 0xFFFF_FF00)

    private static func isPhysicalInterface(_ name: String, flags: UInt32, address: UInt32) -> Bool {
        let required = UInt32(IFF_UP | IFF_RUNNING)
        let excluded = UInt32(IFF_LOOPBACK | IFF_POINTOPOINT)
        guard flags & required == required && flags & excluded == 0 else { return false }
        if name.hasPrefix("bridge") {
            return hotspotSubnet.contains(address)
        }
        return !["ap", "awdl", "llw", "anpi", "pdp_ip"].contains(where: { name.hasPrefix($0) })
    }

    private static func ipv4Value(_ address: UnsafePointer<sockaddr>?, allowsCompactMask: Bool = false) -> UInt32? {
        guard let address, address.pointee.sa_family == sa_family_t(AF_INET),
              let offset = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr)
        else { return nil }
        let width = MemoryLayout<in_addr>.size
        let count = min(Int(address.pointee.sa_len) - offset, width)
        guard count > 0, allowsCompactMask || count == width else { return nil }
        let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(address).advanced(by: offset), count: count)
        let value = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return value << ((width - count) * 8)
    }

    static func parseIPv4(_ host: String) -> UInt32? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        var addr = in_addr()
        guard Darwin.inet_pton(AF_INET, trimmed, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }
}

private nonisolated final class BiometricDisplaysSleepRegistry: @unchecked Sendable {
    private struct Entry {
        weak var sink: SessionEventSink?
        weak var controller: SessionController?
        var asleep: Bool?
    }

    private static let entries = LockedState<[ObjectIdentifier: Entry]>(initialState: [:])

    static func bind(sink: SessionEventSink, controller: SessionController) -> Bool? {
        let key = ObjectIdentifier(sink)
        return entries.withLock { map in
            map = map.filter { $0.value.sink != nil }
            var entry = map[key] ?? Entry(sink: sink, controller: controller, asleep: nil)
            entry.sink = sink
            entry.controller = controller
            map[key] = entry
            return entry.asleep
        }
    }

    static func unbind(sink: SessionEventSink?) {
        guard let sink else { return }
        let key = ObjectIdentifier(sink)
        entries.withLock { map in
            map.removeValue(forKey: key)
            map = map.filter { $0.value.sink != nil }
        }
    }

    static func record(asleep: Bool, forSink sink: SessionEventSink) {
        let key = ObjectIdentifier(sink)
        let controller: SessionController? = entries.withLock { map in
            map = map.filter { $0.value.sink != nil }
            var entry = map[key] ?? Entry(sink: sink, controller: nil, asleep: asleep)
            entry.sink = sink
            entry.asleep = asleep
            map[key] = entry
            return entry.controller
        }
        guard let controller else { return }
        Task { @MainActor [weak controller] in
            controller?.handle(displaysAsleep: asleep)
        }
    }
}

nonisolated extension SessionEventSink {
    func sessionDisplaysSleepChanged(_ asleep: Bool) {
        BiometricDisplaysSleepRegistry.record(asleep: asleep, forSink: self)
    }
}

extension SessionController {
    private var wakeUnlockCoordinator: WakeUnlockCoordinator {
        if let existing = local.wakeUnlockCoordinatorStorage as? WakeUnlockCoordinator {
            return existing
        }
        let created = WakeUnlockCoordinator()
        local.wakeUnlockCoordinatorStorage = created
        return created
    }

    var isPromptingUnlockPassword: Bool {
        get { local.isPromptingUnlockPassword }
        set {
            if newValue {
                if !local.isPromptingUnlockPassword {
                    local.pendingLegacyMigrationConsent = captureLegacyMigrationConsentToken()
                }
            } else {
                local.pendingLegacyMigrationConsent = nil
            }
            local.isPromptingUnlockPassword = newValue
            handleBiometricCompetingPromptChanged()
        }
    }

    var pendingLegacyMigrationConsent: LegacyMigrationConsentToken? {
        local.pendingLegacyMigrationConsent
    }

    var isUnlockingWithBiometrics: Bool { local.isUnlockingWithBiometrics }

    var biometricUnlockStatusMessage: String? { local.biometricUnlockStatusMessage }

    var isBiometricPasswordSubmitted: Bool { local.biometricPasswordSubmitted }

    var isBiometricUnlockConfirmed: Bool { local.biometricUnlockConfirmed }

    var isWakeDisplayWaiting: Bool { wakeUnlockCoordinator.isWaitingForWake }

    var isPositivelyLocked: Bool { wakeUnlockCoordinator.lockKnowledge.isLocked }

    var isConfirmingUnverifiedBiometricUnlock: Bool {
        get { local.isConfirmingUnverifiedBiometricUnlock }
        set {
            local.isConfirmingUnverifiedBiometricUnlock = newValue
            handleBiometricCompetingPromptChanged()
        }
    }

    var isRemoteScreenLocked: Bool { local.isRemoteScreenLocked }
    var hasKnownScreenLockState: Bool { local.hasKnownScreenLockState }
    var isDisplaysAsleep: Bool { wakeUnlockCoordinator.displaysAsleep }

    var hasUnlockPassword: Bool {
        if let account = credentials?.account, !account.password.isEmpty {
            return true
        }
        return local.hasStoredAccountPassword || local.hasKeychainUnlockPassword
    }

    var canUnlockWithBiometrics: Bool {
        !isHeadlessFileTransfer
            && phase == .connected
            && isControlling
            && BiometricUnlock.canAuthenticate
    }

    var biometricActionTitle: String {
        let biometry = BiometricUnlock.biometryKind
        if isRemoteScreenLocked || isPositivelyLocked {
            return String(localized: biometry.unlockActionTitle)
        }
        return String(localized: biometry.fillPasswordActionTitle)
    }

    var biometricActionSystemImage: String {
        BiometricUnlock.biometryKind.systemImage
    }

    /// Strict positive-lock check: never infer lock screen from `connectedRecently` or ordinary `secureInput`.
    var isLikelyLockScreen: Bool {
        isPositivelyLocked
    }

    var showsBiometricUnlockBanner: Bool {
        guard !local.isUnlockBannerDismissed else { return false }
        _ = local.isRemoteScreenLocked
        let context = currentWakeUnlockContext()
        return wakeUnlockCoordinator.shouldShowBanner(context: context)
    }

    // MARK: - Wake-on-LAN (Unreachable Host Only)

    private var currentWOLEndpoint: ComputerEndpoint? {
        let endpoints = configuredEndpoints()
        if let activeID = local.activeEndpointID,
           let matched = endpoints.first(where: { $0.id == activeID })
        {
            return matched
        }
        return endpoints.first(where: { $0.address.matches(activeAddress) }) ?? endpoints.first
    }

    private var currentWOLEndpointKey: String {
        let endpoint = currentWOLEndpoint
        let idPart = endpoint?.id.uuidString ?? computerID?.uuidString ?? ""
        let host = (activeAddress.host.isEmpty ? (endpoint?.address.host ?? route.host) : activeAddress.host)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let port = activeAddress.port > 0 ? activeAddress.port : (endpoint?.address.port ?? route.port)
        return "\(idPart)|\(host):\(port)|\(route.remoteProtocol.rawValue)"
    }

    private func hasVerifiedOnLinkLANRoute(for host: String, isLocalNetworkQuality: Bool) -> Bool {
        guard !local.isProxyTunnel else { return false }
        guard let subnets = ActiveOnLinkIPv4Subnet.active(), !subnets.isEmpty else {
            return false
        }
        if let targetIPv4 = ActiveOnLinkIPv4Subnet.parseIPv4(host) {
            return subnets.contains(where: { $0.contains(targetIPv4) })
        }
        guard WOLReadinessPolicy.isLANHost(host) else { return false }
        return isLocalNetworkQuality
            && !NetworkPathMonitor.shared.isExpensive
            && !NetworkPathMonitor.shared.isConstrained
    }

    private func currentWOLInput(for failure: SessionFailure) -> WOLReadinessPolicy.Input {
        let eligibility: WOLReadinessPolicy.FailureEligibility
        switch failure.kind {
        case .unreachable:
            eligibility = .unreachable
        case .hostNotFound:
            eligibility = .hostNotFound
        default:
            eligibility = .other
        }
        let mac = computerID.flatMap { AppSettings.shared.wakeMAC(for: $0) }
        let host = activeAddress.host.isEmpty ? (currentWOLEndpoint?.address.host ?? route.host) : activeAddress.host
        let quality = (local.sessionNetworkConfiguration ?? currentWOLEndpoint?.networkConfiguration ?? networkConfiguration).quality
        let isLocalQuality = quality == .localNetwork
        let verifiedLAN = hasVerifiedOnLinkLANRoute(for: host, isLocalNetworkQuality: isLocalQuality)
        return WOLReadinessPolicy.Input(
            failure: eligibility,
            configuredMAC: mac,
            host: host,
            isLocalNetworkQuality: isLocalQuality,
            isProxyTunnel: local.isProxyTunnel,
            hasVerifiedOnLinkLANRoute: verifiedLAN
        )
    }

    var canOfferWakeOnLAN: Bool {
        guard case .failed(let failure) = phase else { return false }
        return WOLReadinessPolicy.isAllowed(currentWOLInput(for: failure))
    }

    func wakeUnreachableHostWithWOL() {
        guard case .failed(let failure) = phase else { return }
        let input = currentWOLInput(for: failure)
        guard case .allowed(_, let host) = WOLReadinessPolicy.evaluate(input) else {
            return
        }
        let endpointKey = currentWOLEndpointKey
        if local.isWakeOnLANActive && local.wakeOnLANTask != nil && local.wolActiveEndpointKey == endpointKey {
            return
        }

        let targetPort = activeAddress.port > 0 ? activeAddress.port : (currentWOLEndpoint?.address.port ?? route.port)
        let targetProtocol = route.remoteProtocol
        let broadcastHosts = WOLReadinessPolicy.isLANHost(host) ? [host] : []

        local.wakeOnLANTask?.cancel()
        local.wolAttemptGeneration &+= 1
        local.wolActiveEndpointKey = endpointKey
        let fence = WOLAttemptFence(
            attemptID: local.wolAttemptGeneration,
            sessionGeneration: local.biometricSessionGeneration,
            endpointKey: endpointKey
        )
        local.isWakeOnLANActive = true
        local.wakeOnLANStatusMessage = String(localized: "Sending Wake-on-LAN…")

        Diagnostics.record(category: "biometric", event: "wol_start", fields: [
            "port": "\(targetPort)",
            "protocol": targetProtocol.rawValue,
        ])

        local.wakeOnLANTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await WOLReadinessPolicy.runReadinessLoop(
                input: input,
                isCancelled: { Task.isCancelled },
                sendMagicPacket: { normalizedMAC, _ in
                    try await WakeOnLAN.send(macAddress: normalizedMAC, broadcastHosts: broadcastHosts)
                },
                probeReady: {
                    let result = await ServerProber.probe(
                        host: host,
                        port: targetPort,
                        remoteProtocol: targetProtocol,
                        checksOwnScreen: false
                    )
                    if case .success = result {
                        return true
                    }
                    return false
                },
                sleep: { seconds in
                    try await Task.sleep(seconds: seconds)
                },
                onStatus: { [weak self] message in
                    await MainActor.run {
                        guard let self,
                              fence.matches(
                                  currentAttemptID: self.local.wolAttemptGeneration,
                                  currentSessionGeneration: self.local.biometricSessionGeneration,
                                  currentEndpointKey: self.currentWOLEndpointKey,
                                  isCancelled: Task.isCancelled
                              ),
                              self.local.isWakeOnLANActive
                        else { return }
                        self.local.wakeOnLANStatusMessage = message
                    }
                }
            )
            await MainActor.run {
                guard fence.matches(
                    currentAttemptID: self.local.wolAttemptGeneration,
                    currentSessionGeneration: self.local.biometricSessionGeneration,
                    currentEndpointKey: self.currentWOLEndpointKey,
                    isCancelled: Task.isCancelled
                ) else {
                    return
                }
                self.local.wakeOnLANTask = nil
                self.local.wolActiveEndpointKey = nil
                switch outcome {
                case .ready:
                    Diagnostics.record(category: "biometric", event: "wol_ready", fields: [:])
                    self.local.isWakeOnLANActive = false
                    self.local.wakeOnLANStatusMessage = nil
                    self.retry()
                case .cancelled:
                    Diagnostics.record(category: "biometric", event: "wol_cancelled", fields: [:])
                    self.local.isWakeOnLANActive = false
                    self.local.wakeOnLANStatusMessage = nil
                case .timedOut:
                    Diagnostics.record(category: "biometric", event: "wol_timeout", fields: [:])
                    self.local.isWakeOnLANActive = false
                    self.local.wakeOnLANStatusMessage = String(localized: "Mac did not wake in time.")
                case .failed(let message), .disallowed(let message):
                    Diagnostics.record(category: "biometric", event: "wol_failed", fields: [:])
                    self.local.isWakeOnLANActive = false
                    self.local.wakeOnLANStatusMessage = message
                }
            }
        }
    }

    func cancelWakeOnLAN() {
        local.wolAttemptGeneration &+= 1
        local.wakeOnLANTask?.cancel()
        local.wakeOnLANTask = nil
        local.wolActiveEndpointKey = nil
        local.isWakeOnLANActive = false
        local.wakeOnLANStatusMessage = nil
    }

    // MARK: - Integration Hooks for SessionController

    func handleBiometricSettingsChanged() {
        let effects = wakeUnlockCoordinator.handle(
            .settingsChanged(context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricCredentialsChanged() {
        refreshCredentialRevision(forceIncrement: true)
        let effects = wakeUnlockCoordinator.handle(
            .credentialsChanged(context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    private func handleBiometricPostLockFramePresented(
        pipelineSessionGeneration: UInt64,
        expectedPipelineSessionGeneration: UInt64,
        expectedBiometricSessionGeneration: UInt64,
        expectedLockEpoch: UInt64
    ) {
        guard pipelineSessionGeneration == expectedPipelineSessionGeneration,
              local.biometricSessionGeneration == expectedBiometricSessionGeneration,
              wakeUnlockCoordinator.lockKnowledge == .locked(epoch: expectedLockEpoch),
              hasPicture || pipeline.currentPicture.picture == .current
        else { return }
        let effects = wakeUnlockCoordinator.handle(
            .displayedFrameReceived(
                sessionGeneration: expectedBiometricSessionGeneration,
                lockEpoch: expectedLockEpoch,
                context: currentWakeUnlockContext(overrideFreshFrameForEpoch: expectedLockEpoch)
            )
        )
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricModeChanged() {
        let effects = wakeUnlockCoordinator.handle(
            .modeChanged(isControlling: isControlling, context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricSessionGenerationAdvanced() {
        cancelWakeOnLAN()
        BiometricDisplaysSleepRegistry.unbind(sink: sink)
        local.biometricAuthGeneration &+= 1
        local.biometricAuthTask?.cancel()
        local.biometricAuthTask = nil
        pipeline.disarmRealFrameNotification()
        pipeline.setFramePresentedHandler(nil)
        local.biometricSessionGeneration &+= 1
        local.biometricFrameGeneration = 0
        local.lastDisplayLayoutTime = 0
        local.hasKnownScreenLockState = false
        local.isRemoteScreenLocked = false
        local.pendingLegacyMigrationConsent = nil
        let effects = wakeUnlockCoordinator.handle(.sessionChanged(context: currentWakeUnlockContext()))
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricVisibilityChanged(visible: Bool) {
        let effectiveVisible = visible && !sceneInBackground
        if !effectiveVisible {
            local.biometricAuthGeneration &+= 1
            local.biometricAuthTask?.cancel()
            local.biometricAuthTask = nil
        }
        let effects = wakeUnlockCoordinator.handle(
            .visibilityChanged(visible: effectiveVisible, context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricCompetingPromptChanged() {
        let hasCompeting = local.isPromptingUnlockPassword
            || credentialPrompt != nil
            || alert != nil
            || local.isConfirmingUnverifiedBiometricUnlock
        let effects = wakeUnlockCoordinator.handle(
            .competingPromptChanged(hasCompeting, context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func teardownBiometricState() {
        cancelWakeOnLAN()
        BiometricDisplaysSleepRegistry.unbind(sink: sink)
        local.biometricAuthGeneration &+= 1
        local.biometricAuthTask?.cancel()
        local.biometricAuthTask = nil
        pipeline.disarmRealFrameNotification()
        pipeline.setFramePresentedHandler(nil)
        local.connectBannerWindowTask?.cancel()
        local.connectBannerWindowTask = nil
        local.biometricSessionGeneration &+= 1
        local.biometricFrameGeneration = 0
        local.connectedRecently = false
        local.lastDisplayLayoutTime = 0
        local.secureInputExitedAt = 0
        local.hasAutoAttemptedBiometricUnlock = false
        local.isUnlockBannerDismissed = false
        local.isConfirmingUnverifiedBiometricUnlock = false
        local.pendingLegacyMigrationConsent = nil
        local.isRemoteScreenLocked = false
        local.hasKnownScreenLockState = false
        local.biometricPasswordSubmitted = false
        local.biometricUnlockConfirmed = false
        local.biometricAuthAllowsUnverified = false
        local.isUnlockingWithBiometrics = false
        let effects = wakeUnlockCoordinator.handle(.disconnectOrTeardown)
        applyWakeUnlockEffects(effects)
    }

    func bindDisplaysSleepSinkIfNeeded() {
        guard let sink else { return }
        if let pendingAsleep = BiometricDisplaysSleepRegistry.bind(sink: sink, controller: self),
           pendingAsleep != wakeUnlockCoordinator.displaysAsleep
        {
            handle(displaysAsleep: pendingAsleep)
        }
    }

    func handleBiometricPictureBecameCurrent() {
        guard !isHeadlessFileTransfer,
              local.biometricSessionGeneration > 0,
              let epoch = wakeUnlockCoordinator.lockKnowledge.lockedEpoch
        else { return }
        let effects: [WakeUnlockEffect]
        if wakeUnlockCoordinator.displayedFrameConfirmedEpoch != epoch {
            effects = wakeUnlockCoordinator.handle(
                .displayedFrameReceived(
                    sessionGeneration: local.biometricSessionGeneration,
                    lockEpoch: epoch,
                    context: currentWakeUnlockContext(overrideFreshFrameForEpoch: epoch)
                )
            )
        } else {
            effects = wakeUnlockCoordinator.handle(
                .contextUpdated(currentWakeUnlockContext())
            )
        }
        applyWakeUnlockEffects(effects)
    }

    func handle(displaysAsleep asleep: Bool) {
        Diagnostics.record(category: "biometric", event: "displays_sleep_changed", fields: [
            "asleep": asleep ? "true" : "false",
            "screenLocked": local.isRemoteScreenLocked ? "true" : "false",
            "secureInput": secureInput ? "true" : "false",
        ])
        let effects = wakeUnlockCoordinator.handle(
            .displaysSleepChanged(asleep: asleep, context: currentWakeUnlockContext())
        )
        if !asleep, !isHeadlessFileTransfer, phase == .connected,
           (local.isRemoteScreenLocked || wakeUnlockCoordinator.isWaitingForWake)
        {
            if isVideo {
                session?.requestKeyframe()
            } else {
                session?.requestRefresh()
            }
        }
        applyWakeUnlockEffects(effects)
    }

    private func rearmPostLockFrameNotificationIfNeeded(
        forEpoch epoch: UInt64,
        force: Bool = false,
        allowWhenAlreadyConfirmed: Bool = false
    ) {
        guard wakeUnlockCoordinator.lockKnowledge == .locked(epoch: epoch),
              allowWhenAlreadyConfirmed || wakeUnlockCoordinator.displayedFrameConfirmedEpoch != epoch
        else { return }
        if !force && pipeline.isRealFrameNotificationArmed {
            return
        }
        let baseline = pipeline.currentRealFrameGeneration
        let expectedBiometricGen = local.biometricSessionGeneration
        let expectedPipelineGen = baseline.sessionGeneration
        pipeline.setFramePresentedHandler { [weak self] pipelineGen, _ in
            DispatchQueue.main.async {
                self?.handleBiometricPostLockFramePresented(
                    pipelineSessionGeneration: pipelineGen,
                    expectedPipelineSessionGeneration: expectedPipelineGen,
                    expectedBiometricSessionGeneration: expectedBiometricGen,
                    expectedLockEpoch: epoch
                )
            }
        }
        pipeline.armNextRealFrameNotification(after: baseline)
    }

    func handleBiometricDisplayLayout(clientInitiated: Bool) {
        bindDisplaysSleepSinkIfNeeded()
        if !clientInitiated {
            local.lastDisplayLayoutTime = CACurrentMediaTime()
            if let epoch = wakeUnlockCoordinator.lockKnowledge.lockedEpoch {
                rearmPostLockFrameNotificationIfNeeded(forEpoch: epoch)
            }
        }
        let effects = wakeUnlockCoordinator.handle(
            .displayedStateReceived(clientInitiated: clientInitiated, context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricDisplayLayoutAndScreenLock(
        clientInitiated: Bool,
        locked: Bool,
        metadata: RemoteLockSignalMetadata? = nil
    ) {
        bindDisplaysSleepSinkIfNeeded()
        if !clientInitiated {
            local.lastDisplayLayoutTime = CACurrentMediaTime()
        }
        let wasLocked = local.isRemoteScreenLocked
        local.hasKnownScreenLockState = true
        local.isRemoteScreenLocked = locked
        let changed = locked != wasLocked
        let reportMetadata = metadata ?? RemoteLockSignalMetadata(
            source: "unknown_displays",
            version: 0,
            sessionState: 0,
            onConsole: false,
            screenLockedBitmask: locked,
            displayCount: displays.count,
            hasVirtualDisplay: displays.contains(where: \.isVirtual)
        )
        Diagnostics.record(
            category: "biometric",
            event: "display_lock_state_report",
            fields: reportMetadata.sanitizedDiagnosticFields(
                clientInitiated: clientInitiated,
                changed: changed,
                secureInput: secureInput
            )
        )
        if changed {
            Diagnostics.record(category: "biometric", event: "screen_lock_changed", fields: [
                "locked": locked ? "true" : "false",
                "secureInput": secureInput ? "true" : "false",
                "atomicDisplaysPacket": "true",
            ])
        }
        let previousEpoch = wakeUnlockCoordinator.lockKnowledge.lockedEpoch
        let effects = wakeUnlockCoordinator.handle(
            .displayedStateAndScreenLockReceived(
                clientInitiated: clientInitiated,
                locked: locked,
                context: currentWakeUnlockContext()
            )
        )
        if locked, let currentEpoch = wakeUnlockCoordinator.lockKnowledge.lockedEpoch {
            // Always re-arm if a prior `holdPicture()` cleared the armed notification during the same lock epoch.
            rearmPostLockFrameNotificationIfNeeded(forEpoch: currentEpoch, force: currentEpoch != previousEpoch)
        } else if !locked {
            pipeline.disarmRealFrameNotification()
            pipeline.setFramePresentedHandler(nil)
        }
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricKeyboardSourceChange(
        wasSecureInput: Bool,
        secureInput: Bool,
        flags: UInt32? = nil
    ) {
        bindDisplaysSleepSinkIfNeeded()
        let changed = secureInput != wasSecureInput
        Diagnostics.record(
            category: "biometric",
            event: "keyboard_source_state_report",
            fields: RemoteLockSignalMetadata.keyboardSourceDiagnosticFields(
                flags: flags,
                secureInput: secureInput,
                changed: changed,
                screenLocked: local.isRemoteScreenLocked
            )
        )
        if changed {
            if secureInput {
                local.secureInputExitedAt = 0
                Diagnostics.record(category: "biometric", event: "secure_input_entered", fields: [
                    "screenLocked": local.isRemoteScreenLocked ? "true" : "false",
                    "hasSavedUnlock": hasUnlockPassword ? "true" : "false",
                ])
            } else {
                local.secureInputExitedAt = CACurrentMediaTime()
                Diagnostics.record(category: "biometric", event: "secure_input_exited", fields: [:])
            }
        }
        let effects = wakeUnlockCoordinator.handle(
            .secureInputChanged(secureInput, context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func handle(screenLocked locked: Bool) {
        bindDisplaysSleepSinkIfNeeded()
        let wasLocked = local.isRemoteScreenLocked
        local.hasKnownScreenLockState = true
        local.isRemoteScreenLocked = locked
        if locked != wasLocked {
            Diagnostics.record(category: "biometric", event: "screen_lock_changed", fields: [
                "locked": locked ? "true" : "false",
                "secureInput": secureInput ? "true" : "false",
            ])
        }
        let previousEpoch = wakeUnlockCoordinator.lockKnowledge.lockedEpoch
        let effects = wakeUnlockCoordinator.handle(
            .screenLockChanged(locked: locked, context: currentWakeUnlockContext())
        )
        if locked, let currentEpoch = wakeUnlockCoordinator.lockKnowledge.lockedEpoch {
            // Always re-arm if a prior `holdPicture()` cleared the armed notification during the same lock epoch.
            rearmPostLockFrameNotificationIfNeeded(forEpoch: currentEpoch, force: currentEpoch != previousEpoch)
        } else if !locked {
            pipeline.disarmRealFrameNotification()
            pipeline.setFramePresentedHandler(nil)
        }
        applyWakeUnlockEffects(effects)
    }

    func cancelBiometricAuth() {
        local.biometricAuthGeneration &+= 1
        local.biometricAuthTask?.cancel()
        local.biometricAuthTask = nil
        local.biometricAuthAllowsUnverified = false
        let effects = wakeUnlockCoordinator.handle(.userCancelled)
        applyWakeUnlockEffects(effects)
    }

    func dismissUnlockBanner() {
        let effects = wakeUnlockCoordinator.handle(.bannerDismissed)
        applyWakeUnlockEffects(effects)
    }

    private func normalizedActiveUsername() -> String {
        if let account = credentials?.account {
            return account.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if let routeUser = route.username?.trimmingCharacters(in: .whitespacesAndNewlines), !routeUser.isEmpty {
            return routeUser.lowercased()
        }
        if let computerID,
           let storedUser = store.stored(computerID)?.username.trimmingCharacters(in: .whitespacesAndNewlines),
           !storedUser.isEmpty
        {
            return storedUser.lowercased()
        }
        return ""
    }

    func currentBiometricCredentialBinding() -> BiometricCredentialBinding? {
        guard let computerID else { return nil }
        return BiometricCredentialBinding(
            computerID: computerID,
            trustedFingerprint: info.fingerprint,
            username: normalizedActiveUsername()
        )
    }

    private func captureLegacyMigrationConsentToken() -> LegacyMigrationConsentToken? {
        let sessionID = currentWakeUnlockSessionID()
        guard isPeerAuthenticatedForBiometricUnlock,
              sessionID > 0,
              local.biometricSessionGeneration > 0,
              let binding = currentBiometricCredentialBinding(),
              !BiometricUnlock.hasSavedUnlockPassword(for: binding),
              BiometricUnlock.hasMigratableLegacyUnlockPassword(for: binding.computerID)
        else { return nil }
        return LegacyMigrationConsentToken(
            binding: binding,
            sessionID: sessionID,
            sessionGeneration: local.biometricSessionGeneration,
            lockEpoch: wakeUnlockCoordinator.lockKnowledge.lockedEpoch,
            computerName: title
        )
    }

    private func currentLegacyMigrationConsentSnapshot(hasBoundPasswordForBinding: Bool) -> LegacyMigrationConsentSnapshot {
        let hasOtherCompetingPrompt = credentialPrompt != nil
            || alert != nil
            || local.isConfirmingUnverifiedBiometricUnlock
        return LegacyMigrationConsentSnapshot(
            currentBinding: currentBiometricCredentialBinding(),
            sessionID: currentWakeUnlockSessionID(),
            sessionGeneration: local.biometricSessionGeneration,
            lockEpoch: wakeUnlockCoordinator.lockKnowledge.lockedEpoch,
            isTrustedAppleSession: isPeerAuthenticatedForBiometricUnlock,
            isConnected: !isHeadlessFileTransfer && phase == .connected,
            isVisible: screenVisible && !sceneInBackground,
            isControlling: isControlling,
            isUnlockSheetPresented: local.isPromptingUnlockPassword,
            hasOtherCompetingPrompt: hasOtherCompetingPrompt,
            hasBoundPasswordForBinding: hasBoundPasswordForBinding
        )
    }

    private func dismissStaleLegacyMigrationConsent(reason: String) {
        isPromptingUnlockPassword = false
        Diagnostics.record(category: "biometric", event: "legacy_migrate_stale_consent", fields: [
            "reason": reason,
        ])
        setBiometricStatus(String(localized: "Session changed. Please try again."))
    }

    func confirmLegacyUnlockPasswordMigration(token: LegacyMigrationConsentToken) {
        guard local.pendingLegacyMigrationConsent == token else {
            dismissStaleLegacyMigrationConsent(reason: "token_mismatch")
            return
        }
        // Fail closed BEFORE any Keychain read or write when session, binding, epoch, or prompt state changed.
        let snapshot = currentLegacyMigrationConsentSnapshot(hasBoundPasswordForBinding: local.hasKeychainUnlockPassword)
        guard LegacyMigrationConsentGate.canConfirm(token: token, current: snapshot) else {
            dismissStaleLegacyMigrationConsent(reason: "gate_rejected")
            return
        }
        guard !BiometricUnlock.hasSavedUnlockPassword(for: token.binding),
              BiometricUnlock.hasMigratableLegacyUnlockPassword(for: token.binding.computerID)
        else {
            dismissStaleLegacyMigrationConsent(reason: "credential_changed")
            return
        }
        do {
            try BiometricUnlock.migrateLegacyUnlockPassword(for: token.binding)
            refreshCredentialRevision(forceIncrement: true)
            isPromptingUnlockPassword = false
            setBiometricStatus(String(localized: "Saved password linked to this account."))
            let effects = wakeUnlockCoordinator.handle(.credentialsChanged(context: currentWakeUnlockContext()))
            applyWakeUnlockEffects(effects)
        } catch {
            Diagnostics.record(category: "biometric", event: "legacy_migrate_failed", fields: [:])
            alert = AlertState(String(localized: "Save Failed"), error: error)
        }
    }

    private func matchingStoredAccountPassword() -> String? {
        guard let computerID,
              let stored = store.stored(computerID),
              let password = stored.password,
              !password.isEmpty
        else { return nil }
        let storedUser = stored.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeUser = normalizedActiveUsername()
        if !activeUser.isEmpty, !storedUser.isEmpty, storedUser != activeUser {
            return nil
        }
        return password
    }

    private func currentCredentialDigest() -> String {
        var hasher = SHA256()
        if let id = computerID?.uuidString {
            hasher.update(data: Data("id:\(id)|".utf8))
        }
        let activeUser = normalizedActiveUsername()
        hasher.update(data: Data("user:\(activeUser)|".utf8))
        if let binding = currentBiometricCredentialBinding() {
            hasher.update(data: Data("bind:\(binding.stableKeychainAccount)|fp:\(binding.fingerprintBoundKeychainAccount ?? "none")|".utf8))
        } else {
            hasher.update(data: Data("bind:none|".utf8))
        }
        if let accountPassword = credentials?.account?.password, !accountPassword.isEmpty {
            hasher.update(data: Data("acct:".utf8))
            hasher.update(data: Data(accountPassword.utf8))
            hasher.update(data: Data("|".utf8))
        }
        if let storedPassword = matchingStoredAccountPassword(), !storedPassword.isEmpty {
            hasher.update(data: Data("store:".utf8))
            hasher.update(data: Data(storedPassword.utf8))
            hasher.update(data: Data("|".utf8))
        }
        hasher.update(data: Data((local.hasKeychainUnlockPassword ? "kc:present" : "kc:absent").utf8))
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func refreshCredentialRevision(forceIncrement: Bool = false) {
        local.hasStoredAccountPassword = matchingStoredAccountPassword() != nil
        local.hasKeychainUnlockPassword = currentBiometricCredentialBinding().map {
            BiometricUnlock.hasSavedUnlockPassword(for: $0)
        } ?? false
        let digest = currentCredentialDigest()
        if forceIncrement || (!local.biometricLastCredentialDigest.isEmpty && digest != local.biometricLastCredentialDigest) {
            local.biometricCredentialRevision &+= 1
        }
        local.biometricLastCredentialDigest = digest
    }

    func refreshUnlockPasswordState() {
        bindDisplaysSleepSinkIfNeeded()
        refreshCredentialRevision(forceIncrement: false)
    }

    func startConnectLockScreenWindow() {
        guard !isHeadlessFileTransfer else { return }
        bindDisplaysSleepSinkIfNeeded()
        local.connectBannerWindowTask?.cancel()
        local.connectBannerWindowTask = nil
        local.connectedRecently = false
        local.isUnlockBannerDismissed = false
        local.hasAutoAttemptedBiometricUnlock = false
        clearBiometricStatus()
        // Never infer lock state from recent connection time; only fresh positive lock state triggers wake/unlock.
        let effects = wakeUnlockCoordinator.handle(.contextUpdated(currentWakeUnlockContext()))
        applyWakeUnlockEffects(effects)
    }

    func maybeScheduleAutoBiometricUnlock(wakeIfLocked: Bool = false) {
        _ = wakeIfLocked
        guard !isHeadlessFileTransfer else { return }
        let effects = wakeUnlockCoordinator.handle(.contextUpdated(currentWakeUnlockContext()))
        applyWakeUnlockEffects(effects)
    }

    private func hasMigratableLegacyPasswordForCurrentBinding() -> Bool {
        guard let binding = currentBiometricCredentialBinding() else { return false }
        return BiometricUnlock.hasMigratableLegacyUnlockPassword(for: binding.computerID)
    }

    func unlockMacWithBiometrics(fromMenu: Bool = false) {
        guard !local.isUnlockingWithBiometrics else { return }
        bindDisplaysSleepSinkIfNeeded()
        refreshCredentialRevision(forceIncrement: false)

        guard !isHeadlessFileTransfer,
              phase == .connected,
              isControlling,
              !sceneInBackground,
              BiometricUnlock.canAuthenticate
        else {
            let context = currentWakeUnlockContext()
            let missing = wakeUnlockCoordinator.missingGates(context: context)
            var fields = wakeUnlockCoordinator.sanitizedDiagnosticFields(context: context)
            fields["fromMenu"] = fromMenu ? "true" : "false"
            Diagnostics.record(category: "biometric", event: "manual_unlock_blocked", fields: fields)
            if let primary = missing.first {
                setBiometricStatus(primary.userMessage, autoClear: true)
            }
            return
        }

        let context = currentWakeUnlockContext()

        guard hasUnlockPassword else {
            let hasLegacy = hasMigratableLegacyPasswordForCurrentBinding()
            var fields = wakeUnlockCoordinator.sanitizedDiagnosticFields(
                context: context,
                hasMigratableLegacyPassword: hasLegacy
            )
            fields["fromMenu"] = fromMenu ? "true" : "false"
            Diagnostics.record(
                category: "biometric",
                event: hasLegacy ? "prompt_legacy_migration" : "prompt_unlock_setup",
                fields: fields
            )
            isPromptingUnlockPassword = true
            return
        }

        var fields = wakeUnlockCoordinator.sanitizedDiagnosticFields(context: context)
        fields["fromMenu"] = fromMenu ? "true" : "false"
        Diagnostics.record(category: "biometric", event: "manual_unlock_requested", fields: fields)

        executeManualBiometricPasswordFill(fromMenu: fromMenu)
    }

    /// Explicit manual Face ID password fill: works anytime the user taps it (sleep/lock screen,
    /// macOS permission/Touch ID/admin/sudo dialog, Keychain prompt, or any focused password field).
    private func executeManualBiometricPasswordFill(fromMenu: Bool) {
        let resetEffects = wakeUnlockCoordinator.handle(.manualFillStarted)
        applyWakeUnlockEffects(resetEffects)

        let expectedSessionID = currentWakeUnlockSessionID()
        let expectedGeneration = local.biometricSessionGeneration
        let expectedHostIdentity = currentWakeUnlockHostIdentity()
        let wasLockedAtStart = isPositivelyLocked || local.isRemoteScreenLocked

        local.biometricAuthGeneration &+= 1
        let authGen = local.biometricAuthGeneration
        local.biometricAuthAllowsUnverified = false
        let reason = wasLockedAtStart
            ? String(localized: "Unlock “\(title)”")
            : String(localized: "Fill password for “\(title)”")
        let delayBeforePrompt: TimeInterval = fromMenu ? 0.15 : 0

        Diagnostics.record(category: "biometric", event: "unlock_begin", fields: [
            "source": "manual_verified",
            "secureInput": secureInput ? "true" : "false",
            "screenLocked": wasLockedAtStart ? "true" : "false",
        ])

        local.biometricAuthTask?.cancel()
        local.biometricAuthTask = Task { [weak self] in
            guard let self else { return }
            let result = await BiometricUnlock.authenticate(reason: reason, delayBeforePrompt: delayBeforePrompt)
            guard !Task.isCancelled, self.local.biometricAuthGeneration == authGen else {
                Diagnostics.record(category: "biometric", event: "unlock_invalidated", fields: [
                    "source": "manual_verified",
                ])
                return
            }

            switch result {
            case .success:
                self.refreshCredentialRevision(forceIncrement: false)
                guard !self.isHeadlessFileTransfer,
                      self.phase == .connected,
                      self.isControlling,
                      !self.sceneInBackground,
                      self.currentWakeUnlockSessionID() == expectedSessionID,
                      self.local.biometricSessionGeneration == expectedGeneration,
                      self.currentWakeUnlockHostIdentity() == expectedHostIdentity,
                      let session = self.session
                else {
                    self.local.biometricAuthTask = nil
                    self.syncLocalBiometricMirror()
                    Diagnostics.record(category: "biometric", event: "send_aborted_revalidation", fields: [
                        "source": "manual_verified",
                        "reason": "session_or_host_changed",
                    ])
                    return
                }

                guard let password = self.resolvedUnlockPassword() else {
                    self.local.biometricAuthTask = nil
                    self.syncLocalBiometricMirror()
                    Diagnostics.record(category: "biometric", event: "unlock_missing_secret", fields: [
                        "source": "manual_verified",
                    ])
                    self.setBiometricStatus(String(localized: "No saved unlock password found."), autoClear: true)
                    self.isPromptingUnlockPassword = true
                    return
                }

                guard !password.contains("\r"), !password.contains("\n"), password.unicodeScalars.allSatisfy(\.isASCII) else {
                    self.local.biometricAuthTask = nil
                    self.syncLocalBiometricMirror()
                    Diagnostics.record(category: "biometric", event: "send_aborted_non_ascii", fields: [
                        "source": "manual_verified",
                    ])
                    self.setBiometricStatus(String(localized: "Password contains unsupported characters."), autoClear: true)
                    self.showSecureInputNotice()
                    return
                }

                let isLockedNow = self.isPositivelyLocked || self.local.isRemoteScreenLocked
                let needsWakeNudge = self.isDisplaysAsleep || (isLockedNow && !self.secureInput)
                if needsWakeNudge {
                    Diagnostics.record(category: "biometric", event: "wake_shift_sent", fields: [
                        "source": "manual_verified",
                        "screenLocked": isLockedNow ? "true" : "false",
                        "secureInput": self.secureInput ? "true" : "false",
                    ])
                    self.tap(.shift, modifiers: [])
                    if self.isVideo {
                        session.requestKeyframe()
                    } else {
                        session.requestRefresh()
                    }
                    do {
                        try await Task.sleep(seconds: 0.25)
                    } catch {
                        self.local.biometricAuthTask = nil
                        self.syncLocalBiometricMirror()
                        return
                    }
                    guard !Task.isCancelled,
                          self.local.biometricAuthGeneration == authGen,
                          !self.isHeadlessFileTransfer,
                          self.phase == .connected,
                          self.isControlling,
                          !self.sceneInBackground,
                          self.currentWakeUnlockSessionID() == expectedSessionID,
                          self.local.biometricSessionGeneration == expectedGeneration,
                          self.currentWakeUnlockHostIdentity() == expectedHostIdentity,
                          let activeSession = self.session
                    else {
                        self.local.biometricAuthTask = nil
                        self.syncLocalBiometricMirror()
                        return
                    }
                    self.sendManualPasswordAndReport(password, via: activeSession)
                } else {
                    self.sendManualPasswordAndReport(password, via: session)
                }

            case .cancelled:
                self.local.biometricAuthTask = nil
                self.syncLocalBiometricMirror()
                Diagnostics.record(category: "biometric", event: "unlock_cancelled", fields: [
                    "source": "manual_verified",
                ])

            case .failed(let code, let message):
                self.local.biometricAuthTask = nil
                self.syncLocalBiometricMirror()
                Diagnostics.record(category: "biometric", event: "unlock_failed", fields: [
                    "source": "manual_verified",
                    "code": "\(code)",
                ])
                self.setBiometricStatus(message, autoClear: true)
            }
        }
        syncLocalBiometricMirror()
    }

    private func sendManualPasswordAndReport(_ password: String, via session: any RemoteSession) {
        releaseAllKeys()
        if !stickyModifiers.isEmpty { stickyModifiers = [] }
        textCursorMayHaveMoved()
        flushPendingInput()
        do {
            try session.sendText(password)
            tap(.returnKey, modifiers: [])
            let isLockedNow = isPositivelyLocked || local.isRemoteScreenLocked
            Diagnostics.record(category: "biometric", event: "unlock_sent", fields: [
                "source": "manual_verified",
                "screenLocked": isLockedNow ? "true" : "false",
                "secureInput": secureInput ? "true" : "false",
            ])
            local.biometricAuthTask = nil
            syncLocalBiometricMirror()
            if isLockedNow {
                setBiometricStatus(String(localized: "Password submitted"), autoClear: true, duration: 3.0)
            } else {
                setBiometricStatus(String(localized: "Password filled"), autoClear: true, duration: 2.5)
            }
        } catch {
            local.biometricAuthTask = nil
            syncLocalBiometricMirror()
            Diagnostics.record(category: "biometric", event: "unlock_send_error", fields: [
                "source": "manual_verified",
            ])
            setBiometricStatus(error.localizedDescription, autoClear: true)
            alert = AlertState(String(localized: "Unlock Failed"), error: error)
        }
    }

    /// Never sends a saved Keychain password or blind Return when lock screen / secure input is unverified.
    /// Redirects to the explicit manual password entry sheet so the user only submits when they see the field.
    func confirmUnverifiedBiometricUnlock() {
        local.isConfirmingUnverifiedBiometricUnlock = false
        guard canUnlockWithBiometrics,
              !local.isUnlockingWithBiometrics,
              !sceneInBackground
        else { return }
        Diagnostics.record(category: "biometric", event: "manual_sheet_redirect_unverified", fields: [:])
        isPromptingUnlockPassword = true
    }

    func cancelUnverifiedBiometricUnlock() {
        local.isConfirmingUnverifiedBiometricUnlock = false
        Diagnostics.record(category: "biometric", event: "unverified_cancelled", fields: [:])
    }

    func submitUnlockPassword(_ password: String, remember: Bool) {
        local.pendingLegacyMigrationConsent = nil
        local.isPromptingUnlockPassword = false
        guard !password.isEmpty else { return }
        if remember {
            if let binding = currentBiometricCredentialBinding() {
                do {
                    try BiometricUnlock.saveUnlockPassword(password, for: binding)
                    refreshCredentialRevision(forceIncrement: true)
                } catch {
                    alert = AlertState(String(localized: "Save Failed"), error: error)
                }
            } else {
                Diagnostics.record(category: "biometric", event: "save_skipped_unbound", fields: [:])
                setBiometricStatus(String(localized: "Cannot save password for an unsaved Mac."))
            }
        }
        guard !isHeadlessFileTransfer,
              phase == .connected,
              isControlling,
              !sceneInBackground
        else {
            Diagnostics.record(category: "biometric", event: "sheet_send_aborted_inactive", fields: [:])
            return
        }
        let expectedSessionID = currentWakeUnlockSessionID()
        let expectedGeneration = local.biometricSessionGeneration
        let expectedHostIdentity = currentWakeUnlockHostIdentity()
        let isLockedNow = isPositivelyLocked || local.isRemoteScreenLocked
        let needsWakeNudge = isDisplaysAsleep || (isLockedNow && !secureInput)
        if needsWakeNudge, let session {
            tap(.shift, modifiers: [])
            if isVideo {
                session.requestKeyframe()
            } else {
                session.requestRefresh()
            }
            Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(seconds: 0.25)
                } catch {
                    return
                }
                guard let self else { return }
                self.sendUnlockPasswordDirect(
                    password,
                    expectedSessionID: expectedSessionID,
                    expectedGeneration: expectedGeneration,
                    expectedHostIdentity: expectedHostIdentity,
                    source: "unlock_sheet"
                )
            }
            return
        }
        sendUnlockPasswordDirect(
            password,
            expectedSessionID: expectedSessionID,
            expectedGeneration: expectedGeneration,
            expectedHostIdentity: expectedHostIdentity,
            source: "unlock_sheet"
        )
    }

    /// Opens the existing normal remote keyboard / input control so the user can focus
    /// the remote password field and type directly. Never reads Keychain, never sends
    /// credentials, and never synthesizes keystrokes.
    func openNormalRemoteKeyboardForManualUnlock(
        statusMessage: String? = nil,
        afterSheetDismiss: Bool = false
    ) {
        guard !isHeadlessFileTransfer,
              phase == .connected,
              isControlling,
              screenVisible,
              !sceneInBackground
        else { return }

        local.pendingLegacyMigrationConsent = nil
        if local.isPromptingUnlockPassword {
            local.isPromptingUnlockPassword = false
        }
        if local.isConfirmingUnverifiedBiometricUnlock {
            local.isConfirmingUnverifiedBiometricUnlock = false
        }

        if wakeUnlockCoordinator.isAuthenticating || wakeUnlockCoordinator.isWaitingForWake {
            let cancelEffects = wakeUnlockCoordinator.handle(.userCancelled)
            applyWakeUnlockEffects(cancelEffects)
        } else {
            local.biometricAuthGeneration &+= 1
            local.biometricAuthTask?.cancel()
            local.biometricAuthTask = nil
            local.biometricAuthAllowsUnverified = false
            local.wakeDisplayWaitTask?.cancel()
            local.wakeDisplayWaitTask = nil
            local.autoBiometricUnlockTask?.cancel()
            local.autoBiometricUnlockTask = nil
        }

        Diagnostics.record(
            category: "biometric",
            event: "manual_keyboard_opened",
            fields: wakeUnlockCoordinator.sanitizedDiagnosticFields(context: currentWakeUnlockContext())
        )

        if let statusMessage {
            setBiometricStatus(statusMessage, autoClear: true)
        }

        let expectedSessionGeneration = local.biometricSessionGeneration

        #if os(iOS)
        setKeyboardVisible(true)
        if afterSheetDismiss {
            Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(seconds: 0.4)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      let self,
                      self.local.biometricSessionGeneration == expectedSessionGeneration,
                      !self.isHeadlessFileTransfer,
                      self.phase == .connected,
                      self.isControlling,
                      self.screenVisible,
                      !self.sceneInBackground,
                      !self.local.isPromptingUnlockPassword,
                      !self.isKeyboardVisible
                else { return }
                self.setKeyboardVisible(true)
            }
        }
        #elseif os(macOS)
        if afterSheetDismiss {
            Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(seconds: 0.25)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      let self,
                      self.local.biometricSessionGeneration == expectedSessionGeneration,
                      !self.isHeadlessFileTransfer,
                      self.phase == .connected,
                      self.isControlling,
                      self.screenVisible,
                      !self.sceneInBackground,
                      !self.local.isPromptingUnlockPassword,
                      let screen = self.screen,
                      screen.window?.attachedSheet == nil
                else { return }
                screen.window?.makeFirstResponder(screen)
            }
        } else if let screen {
            screen.window?.makeFirstResponder(screen)
        }
        #endif
    }

    // MARK: - Context & Effect Execution

    private func currentWakeUnlockSessionID() -> UInt64 {
        guard let session else { return 0 }
        return UInt64(UInt(bitPattern: ObjectIdentifier(session as AnyObject)))
    }

    private func currentWakeUnlockHostIdentity() -> String {
        let id = computerID?.uuidString ?? ""
        let host = activeAddress.host.lowercased()
        let port = activeAddress.port
        let fp = info.fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let user = normalizedActiveUsername()
        return "\(id)|\(host):\(port)|\(fp)|\(user)"
    }

    private func currentWakeUnlockContext(overrideFreshFrameForEpoch: UInt64? = nil) -> WakeUnlockContext {
        let hasCompeting = local.isPromptingUnlockPassword
            || credentialPrompt != nil
            || alert != nil
            || local.isConfirmingUnverifiedBiometricUnlock
        let hasCurrentPicture = local.biometricSessionGeneration > 0
            && (hasPicture || pipeline.currentPicture.picture == .current)
        let hasFreshFrame = hasCurrentPicture || overrideFreshFrameForEpoch != nil
        return WakeUnlockContext(
            isTrustedAppleSession: isPeerAuthenticatedForBiometricUnlock,
            isConnected: !isHeadlessFileTransfer && phase == .connected,
            isControlling: isControlling,
            isVisible: screenVisible && !sceneInBackground,
            hostIdentity: currentWakeUnlockHostIdentity(),
            sessionID: currentWakeUnlockSessionID(),
            sessionGeneration: local.biometricSessionGeneration,
            lockKnowledge: wakeUnlockCoordinator.lockKnowledge,
            hasFreshDisplayedFrame: hasFreshFrame,
            secureInput: secureInput,
            hasCompetingPrompt: hasCompeting,
            hasUnlockPassword: hasUnlockPassword,
            credentialRevision: local.biometricCredentialRevision,
            biometricUnlockEnabled: AppSettings.shared.biometricUnlock,
            biometricAutoUnlockEnabled: AppSettings.shared.biometricAutoUnlock,
            biometricHardwareAvailable: BiometricUnlock.canAuthenticate
        )
    }

    private func syncLocalBiometricMirror() {
        let coordinator = wakeUnlockCoordinator
        local.isUnlockingWithBiometrics = coordinator.isAuthenticating || local.biometricAuthTask != nil
        local.biometricPasswordSubmitted = coordinator.isPasswordSubmitted
        local.biometricUnlockConfirmed = coordinator.isUnlockConfirmed
        local.isUnlockBannerDismissed = coordinator.isBannerDismissed
        local.isRemoteScreenLocked = coordinator.lockKnowledge.isLocked
        local.hasKnownScreenLockState = coordinator.lockKnowledge != .unknown
    }

    private func applyWakeUnlockEffects(_ effects: [WakeUnlockEffect]) {
        for effect in effects {
            switch effect {
            case .sendDisplayWakeShift(let epoch):
                Diagnostics.record(category: "biometric", event: "wake_shift_sent", fields: [
                    "epoch": "\(epoch)",
                ])
                rearmPostLockFrameNotificationIfNeeded(
                    forEpoch: epoch,
                    force: isDisplaysAsleep,
                    allowWhenAlreadyConfirmed: isDisplaysAsleep
                )
                tap(.shift, modifiers: [])
                // A static awake lock screen may not emit a new video frame from Shift alone;
                // request a fresh keyframe/refresh so the post-lock frame gate receives genuine server output.
                if isVideo {
                    session?.requestKeyframe()
                } else {
                    session?.requestRefresh()
                }

            case .startWakeWaitTimer(let epoch, let timeout):
                local.wakeDisplayWaitTask?.cancel()
                let clampedTimeout = max(0, timeout)
                let deadlineNsec = clock_gettime_nsec_np(CLOCK_MONOTONIC) &+ UInt64(clampedTimeout * 1_000_000_000)
                local.wakeDisplayWaitTask = Task { [weak self] in
                    while !Task.isCancelled {
                        let nowNsec = clock_gettime_nsec_np(CLOCK_MONOTONIC)
                        if nowNsec >= deadlineNsec {
                            break
                        }
                        let remainingSeconds = Double(deadlineNsec - nowNsec) / 1_000_000_000.0
                        do {
                            try await Task.sleep(seconds: remainingSeconds)
                        } catch {
                            return
                        }
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.local.wakeDisplayWaitTask = nil
                    let next = self.wakeUnlockCoordinator.handle(
                        .wakeWaitTimeoutExpired(epoch: epoch, context: self.currentWakeUnlockContext())
                    )
                    self.applyWakeUnlockEffects(next)
                }

            case .cancelWakeWaitTimer:
                local.wakeDisplayWaitTask?.cancel()
                local.wakeDisplayWaitTask = nil

            case .startAutoUnlockDebounce(let epoch, let delay):
                local.autoBiometricUnlockTask?.cancel()
                Diagnostics.record(category: "biometric", event: "auto_unlock_scheduled", fields: [
                    "epoch": "\(epoch)",
                ])
                local.autoBiometricUnlockTask = Task { [weak self] in
                    do {
                        try await Task.sleep(seconds: delay)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.local.autoBiometricUnlockTask = nil
                    let next = self.wakeUnlockCoordinator.handle(
                        .autoUnlockDebounceExpired(epoch: epoch, context: self.currentWakeUnlockContext())
                    )
                    self.applyWakeUnlockEffects(next)
                }

            case .cancelAutoUnlockDebounce:
                local.autoBiometricUnlockTask?.cancel()
                local.autoBiometricUnlockTask = nil

            case .startSecureExitDebounce(let delay):
                local.secureInputExitDebounceTask?.cancel()
                local.secureInputExitDebounceTask = Task { [weak self] in
                    do {
                        try await Task.sleep(seconds: delay)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.local.secureInputExitDebounceTask = nil
                    let next = self.wakeUnlockCoordinator.handle(
                        .secureExitDebounceExpired(context: self.currentWakeUnlockContext())
                    )
                    self.applyWakeUnlockEffects(next)
                }

            case .cancelSecureExitDebounce:
                local.secureInputExitDebounceTask?.cancel()
                local.secureInputExitDebounceTask = nil

            case .startUnlockConfirmTimer(let epoch, let timeout):
                local.unlockConfirmTimeoutTask?.cancel()
                local.unlockConfirmTimeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(seconds: timeout)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.local.unlockConfirmTimeoutTask = nil
                    let next = self.wakeUnlockCoordinator.handle(
                        .unlockConfirmTimeoutExpired(epoch: epoch)
                    )
                    self.applyWakeUnlockEffects(next)
                }

            case .cancelUnlockConfirmTimer:
                local.unlockConfirmTimeoutTask?.cancel()
                local.unlockConfirmTimeoutTask = nil

            case .startBiometricAuth(let lease, let isAuto, let delayBeforePrompt):
                executeBiometricAuth(lease: lease, isAuto: isAuto, delayBeforePrompt: delayBeforePrompt)

            case .cancelBiometricAuth:
                local.biometricAuthGeneration &+= 1
                local.biometricAuthTask?.cancel()
                local.biometricAuthTask = nil
                local.biometricAuthAllowsUnverified = false

            case .setStatus(let message, let autoClear):
                if let message {
                    setBiometricStatus(message, autoClear: autoClear)
                } else {
                    clearBiometricStatus()
                }

            case .openManualUnlockPasswordSheet:
                if canUnlockWithBiometrics && !sceneInBackground && screenVisible {
                    isPromptingUnlockPassword = true
                }

            case .openNormalRemoteKeyboard:
                openNormalRemoteKeyboardForManualUnlock()
            }
        }
        syncLocalBiometricMirror()
    }

    private func executeBiometricAuth(lease: AuthLease, isAuto: Bool, delayBeforePrompt: TimeInterval) {
        let source = isAuto ? "auto_locked_epoch" : "manual_verified"

        // Re-validation Gate 0: right before starting biometric prompt.
        refreshCredentialRevision(forceIncrement: false)
        let promptContext = currentWakeUnlockContext()
        guard wakeUnlockCoordinator.canBeginBiometricPrompt(for: lease, context: promptContext) else {
            let reasonCode = wakeUnlockCoordinator.validationFailureReason(for: lease, context: promptContext) ?? "unknown"
            Diagnostics.record(category: "biometric", event: "prompt_aborted_revalidation", fields: [
                "source": source,
                "reason": reasonCode,
            ])
            let cancelEffects = wakeUnlockCoordinator.handle(.userCancelled)
            applyWakeUnlockEffects(cancelEffects)
            return
        }

        local.biometricAuthGeneration &+= 1
        let authGen = local.biometricAuthGeneration
        local.biometricAuthAllowsUnverified = false
        let reason = String(localized: "Unlock “\(title)”")

        Diagnostics.record(category: "biometric", event: "unlock_begin", fields: [
            "source": source,
            "epoch": "\(lease.epoch)",
            "leaseID": "\(lease.leaseID)",
            "secureInput": secureInput ? "true" : "false",
        ])

        local.biometricAuthTask?.cancel()
        local.biometricAuthTask = Task { [weak self] in
            guard let self else { return }
            let result = await BiometricUnlock.authenticate(reason: reason, delayBeforePrompt: delayBeforePrompt)
            guard !Task.isCancelled, self.local.biometricAuthGeneration == authGen else {
                Diagnostics.record(category: "biometric", event: "unlock_invalidated", fields: [
                    "source": source,
                    "leaseID": "\(lease.leaseID)",
                ])
                return
            }
            self.local.biometricAuthAllowsUnverified = false

            switch result {
            case .success:
                let okEffects = self.wakeUnlockCoordinator.handle(.biometricAuthSucceeded(leaseID: lease.leaseID))
                self.applyWakeUnlockEffects(okEffects)

                // Re-validation Gate 1: right before reading Keychain secret.
                self.refreshCredentialRevision(forceIncrement: false)
                let readContext = self.currentWakeUnlockContext()
                guard self.wakeUnlockCoordinator.canReadSecret(for: lease, context: readContext) else {
                    self.local.biometricAuthTask = nil
                    let reasonCode = self.wakeUnlockCoordinator.validationFailureReason(for: lease, context: readContext) ?? "unknown"
                    Diagnostics.record(category: "biometric", event: "read_aborted_revalidation", fields: [
                        "source": source,
                        "reason": reasonCode,
                    ])
                    let cancelEffects = self.wakeUnlockCoordinator.handle(.userCancelled)
                    self.applyWakeUnlockEffects(cancelEffects)
                    return
                }

                guard let password = self.resolvedUnlockPassword() else {
                    self.local.biometricAuthTask = nil
                    Diagnostics.record(category: "biometric", event: "unlock_missing_secret", fields: [
                        "source": source,
                    ])
                    let failEffects = self.wakeUnlockCoordinator.handle(
                        .secretReadFailed(leaseID: lease.leaseID, message: String(localized: "No saved unlock password found."))
                    )
                    self.applyWakeUnlockEffects(failEffects)
                    return
                }

                // Re-validation Gate 2: right before typing/sending password.
                self.refreshCredentialRevision(forceIncrement: false)
                let submitContext = self.currentWakeUnlockContext()
                guard self.wakeUnlockCoordinator.canSubmitSecret(for: lease, context: submitContext) else {
                    self.local.biometricAuthTask = nil
                    let reasonCode = self.wakeUnlockCoordinator.validationFailureReason(for: lease, context: submitContext) ?? "unknown"
                    Diagnostics.record(category: "biometric", event: "send_aborted_revalidation", fields: [
                        "source": source,
                        "reason": reasonCode,
                    ])
                    let cancelEffects = self.wakeUnlockCoordinator.handle(.userCancelled)
                    self.applyWakeUnlockEffects(cancelEffects)
                    return
                }

                guard let session else {
                    self.local.biometricAuthTask = nil
                    let cancelEffects = self.wakeUnlockCoordinator.handle(.userCancelled)
                    self.applyWakeUnlockEffects(cancelEffects)
                    return
                }

                guard !password.contains("\r"), !password.contains("\n"), password.unicodeScalars.allSatisfy(\.isASCII) else {
                    self.local.biometricAuthTask = nil
                    Diagnostics.record(category: "biometric", event: "send_aborted_non_ascii", fields: ["source": source])
                    let failEffects = self.wakeUnlockCoordinator.handle(
                        .passwordSendFailed(leaseID: lease.leaseID, message: String(localized: "Password contains unsupported characters."))
                    )
                    self.applyWakeUnlockEffects(failEffects)
                    self.showSecureInputNotice()
                    return
                }

                var activeSession = session
                if self.isDisplaysAsleep || !self.secureInput {
                    Diagnostics.record(category: "biometric", event: "wake_shift_sent", fields: [
                        "source": source,
                        "epoch": "\(lease.epoch)",
                        "asleep": self.isDisplaysAsleep ? "true" : "false",
                        "secureInput": self.secureInput ? "true" : "false",
                    ])
                    self.tap(.shift, modifiers: [])
                    if self.isVideo {
                        session.requestKeyframe()
                    } else {
                        session.requestRefresh()
                    }
                    do {
                        try await Task.sleep(seconds: 0.25)
                    } catch {
                        if self.local.biometricAuthGeneration == authGen {
                            self.local.biometricAuthTask = nil
                            let cancelEffects = self.wakeUnlockCoordinator.handle(.userCancelled)
                            self.applyWakeUnlockEffects(cancelEffects)
                        }
                        return
                    }
                    guard !Task.isCancelled, self.local.biometricAuthGeneration == authGen else {
                        Diagnostics.record(category: "biometric", event: "unlock_invalidated", fields: [
                            "source": source,
                            "leaseID": "\(lease.leaseID)",
                        ])
                        return
                    }
                    // Re-verify Gate 2 after wake nudge (crucially lockKnowledge == .locked(lease.epoch)).
                    self.refreshCredentialRevision(forceIncrement: false)
                    let postNudgeContext = self.currentWakeUnlockContext()
                    guard self.wakeUnlockCoordinator.canSubmitSecret(for: lease, context: postNudgeContext),
                          let currentSession = self.session
                    else {
                        self.local.biometricAuthTask = nil
                        let reasonCode = self.wakeUnlockCoordinator.validationFailureReason(for: lease, context: postNudgeContext) ?? "session_missing"
                        Diagnostics.record(category: "biometric", event: "send_aborted_revalidation", fields: [
                            "source": source,
                            "reason": reasonCode,
                            "stage": "post_wake_nudge",
                        ])
                        let cancelEffects = self.wakeUnlockCoordinator.handle(.userCancelled)
                        self.applyWakeUnlockEffects(cancelEffects)
                        return
                    }
                    activeSession = currentSession
                }

                self.local.biometricAuthTask = nil
                self.releaseAllKeys()
                if !self.stickyModifiers.isEmpty { self.stickyModifiers = [] }
                self.textCursorMayHaveMoved()
                self.flushPendingInput()
                do {
                    try activeSession.sendText(password)
                    self.tap(.returnKey, modifiers: [])
                    Diagnostics.record(category: "biometric", event: "unlock_sent", fields: [
                        "source": source,
                        "epoch": "\(lease.epoch)",
                        "verifiedSecureInput": self.secureInput ? "true" : "false",
                    ])
                    let submittedEffects = self.wakeUnlockCoordinator.handle(.passwordSubmitted(leaseID: lease.leaseID))
                    self.applyWakeUnlockEffects(submittedEffects)
                } catch {
                    Diagnostics.record(category: "biometric", event: "unlock_send_error", fields: ["source": source])
                    let failEffects = self.wakeUnlockCoordinator.handle(
                        .passwordSendFailed(leaseID: lease.leaseID, message: error.localizedDescription)
                    )
                    self.applyWakeUnlockEffects(failEffects)
                    self.alert = AlertState(String(localized: "Unlock Failed"), error: error)
                }

            case .cancelled:
                self.local.biometricAuthTask = nil
                Diagnostics.record(category: "biometric", event: "unlock_cancelled", fields: [
                    "source": source,
                    "leaseID": "\(lease.leaseID)",
                ])
                let cancelEffects = self.wakeUnlockCoordinator.handle(.biometricAuthCancelled(leaseID: lease.leaseID))
                self.applyWakeUnlockEffects(cancelEffects)

            case .failed(let code, let message):
                self.local.biometricAuthTask = nil
                Diagnostics.record(category: "biometric", event: "unlock_failed", fields: [
                    "source": source,
                    "code": "\(code)",
                ])
                let failEffects = self.wakeUnlockCoordinator.handle(
                    .biometricAuthFailed(leaseID: lease.leaseID, message: message)
                )
                self.applyWakeUnlockEffects(failEffects)
            }
        }
    }

    private func resolvedUnlockPassword() -> String? {
        if let account = credentials?.account, !account.password.isEmpty {
            return account.password
        }
        if let storedPassword = matchingStoredAccountPassword() {
            return storedPassword
        }
        if let binding = currentBiometricCredentialBinding(),
           let password = BiometricUnlock.savedUnlockPassword(for: binding),
           !password.isEmpty
        {
            return password
        }
        return nil
    }

    private func sendUnlockPasswordDirect(
        _ password: String,
        expectedSessionID: UInt64,
        expectedGeneration: UInt64,
        expectedHostIdentity: String,
        source: String
    ) {
        guard !isHeadlessFileTransfer,
              phase == .connected,
              isControlling,
              !sceneInBackground,
              currentWakeUnlockSessionID() == expectedSessionID,
              local.biometricSessionGeneration == expectedGeneration,
              currentWakeUnlockHostIdentity() == expectedHostIdentity,
              let session
        else {
            Diagnostics.record(category: "biometric", event: "send_aborted_inactive", fields: ["source": source])
            return
        }
        guard !password.contains("\r"), !password.contains("\n"), password.unicodeScalars.allSatisfy(\.isASCII) else {
            Diagnostics.record(category: "biometric", event: "send_aborted_non_ascii", fields: ["source": source])
            showSecureInputNotice()
            return
        }
        releaseAllKeys()
        if !stickyModifiers.isEmpty { stickyModifiers = [] }
        textCursorMayHaveMoved()
        flushPendingInput()
        do {
            try session.sendText(password)
            tap(.returnKey, modifiers: [])
            let isLockedNow = isPositivelyLocked || local.isRemoteScreenLocked
            Diagnostics.record(category: "biometric", event: "unlock_sent", fields: [
                "source": source,
                "screenLocked": isLockedNow ? "true" : "false",
                "secureInput": secureInput ? "true" : "false",
            ])
            if isLockedNow {
                setBiometricStatus(String(localized: "Password submitted"), autoClear: true, duration: 3.0)
            } else {
                setBiometricStatus(String(localized: "Password filled"), autoClear: true, duration: 2.5)
            }
        } catch {
            Diagnostics.record(category: "biometric", event: "unlock_send_error", fields: ["source": source])
            alert = AlertState(String(localized: "Unlock Failed"), error: error)
        }
    }

    private func setBiometricStatus(_ message: String, autoClear: Bool = true, duration: TimeInterval = 4.0) {
        local.biometricStatusClearTask?.cancel()
        local.biometricStatusClearTask = nil
        local.biometricUnlockStatusMessage = message
        guard autoClear else { return }
        local.biometricStatusClearTask = Task { [weak self] in
            do {
                try await Task.sleep(seconds: duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.local.biometricUnlockStatusMessage = nil
            self.local.biometricStatusClearTask = nil
        }
    }

    private func clearBiometricStatus() {
        local.biometricStatusClearTask?.cancel()
        local.biometricStatusClearTask = nil
        local.biometricUnlockStatusMessage = nil
    }
}
