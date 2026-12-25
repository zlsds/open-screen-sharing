import Foundation
import QuartzCore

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
            local.isPromptingUnlockPassword = newValue
            handleBiometricCompetingPromptChanged()
        }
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
            && info.dialect == .apple
            && info.platform == .mac
            && BiometricUnlock.canAuthenticate
    }

    /// Strict positive-lock check: never infer lock screen from `connectedRecently` or ordinary `secureInput`.
    var isLikelyLockScreen: Bool {
        isPositivelyLocked
    }

    var showsBiometricUnlockBanner: Bool {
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
        return WOLReadinessPolicy.Input(
            failure: eligibility,
            configuredMAC: mac,
            host: host,
            isLocalNetworkQuality: quality == .localNetwork,
            isProxyTunnel: local.isProxyTunnel
        )
    }

    var canOfferWakeOnLAN: Bool {
        guard case .failed(let failure) = phase else { return false }
        return WOLReadinessPolicy.isAllowed(currentWOLInput(for: failure))
    }

    func wakeUnreachableHostWithWOL() {
        guard case .failed(let failure) = phase else { return }
        let input = currentWOLInput(for: failure)
        guard case .allowed(let mac, let host) = WOLReadinessPolicy.evaluate(input) else {
            return
        }
        let targetPort = activeAddress.port > 0 ? activeAddress.port : (currentWOLEndpoint?.address.port ?? route.port)
        let targetProtocol = route.remoteProtocol
        let broadcastHosts = WOLReadinessPolicy.isLANHost(host) ? [host] : []

        local.wakeOnLANTask?.cancel()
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
                        guard let self, !Task.isCancelled, self.local.isWakeOnLANActive else { return }
                        self.local.wakeOnLANStatusMessage = message
                    }
                }
            )
            await MainActor.run {
                self.local.wakeOnLANTask = nil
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
                _ = mac
            }
        }
    }

    func cancelWakeOnLAN() {
        local.wakeOnLANTask?.cancel()
        local.wakeOnLANTask = nil
        local.isWakeOnLANActive = false
        local.wakeOnLANStatusMessage = nil
    }

    // MARK: - Integration Hooks for SessionController

    func handleBiometricModeChanged() {
        let effects = wakeUnlockCoordinator.handle(
            .modeChanged(isControlling: isControlling, context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricSessionGenerationAdvanced() {
        local.biometricSessionGeneration &+= 1
        local.lastDisplayLayoutTime = 0
        local.hasKnownScreenLockState = false
        local.isRemoteScreenLocked = false
        let effects = wakeUnlockCoordinator.handle(.sessionChanged(context: currentWakeUnlockContext()))
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricVisibilityChanged(visible: Bool) {
        let effectiveVisible = visible && !sceneInBackground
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
        local.wakeOnLANTask?.cancel()
        local.wakeOnLANTask = nil
        local.isWakeOnLANActive = false
        local.wakeOnLANStatusMessage = nil
        local.connectBannerWindowTask?.cancel()
        local.connectBannerWindowTask = nil
        local.biometricSessionGeneration &+= 1
        local.connectedRecently = false
        local.lastDisplayLayoutTime = 0
        local.secureInputExitedAt = 0
        local.hasAutoAttemptedBiometricUnlock = false
        local.isUnlockBannerDismissed = false
        local.isConfirmingUnverifiedBiometricUnlock = false
        local.isRemoteScreenLocked = false
        local.hasKnownScreenLockState = false
        local.biometricPasswordSubmitted = false
        local.biometricUnlockConfirmed = false
        local.biometricAuthAllowsUnverified = false
        local.isUnlockingWithBiometrics = false
        let effects = wakeUnlockCoordinator.handle(.disconnectOrTeardown)
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricDisplayLayout(clientInitiated: Bool) {
        if !clientInitiated {
            local.lastDisplayLayoutTime = CACurrentMediaTime()
        }
        let effects = wakeUnlockCoordinator.handle(
            .displayedStateReceived(clientInitiated: clientInitiated, context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func handleBiometricKeyboardSourceChange(wasSecureInput: Bool, secureInput: Bool) {
        if secureInput != wasSecureInput {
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
        let wasLocked = local.isRemoteScreenLocked
        local.hasKnownScreenLockState = true
        local.isRemoteScreenLocked = locked
        if locked != wasLocked {
            Diagnostics.record(category: "biometric", event: "screen_lock_changed", fields: [
                "locked": locked ? "true" : "false",
                "secureInput": secureInput ? "true" : "false",
            ])
        }
        let effects = wakeUnlockCoordinator.handle(
            .screenLockChanged(locked: locked, context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func cancelBiometricAuth() {
        local.biometricAuthGeneration &+= 1
        let effects = wakeUnlockCoordinator.handle(.userCancelled)
        applyWakeUnlockEffects(effects)
    }

    func dismissUnlockBanner() {
        let effects = wakeUnlockCoordinator.handle(.bannerDismissed)
        applyWakeUnlockEffects(effects)
    }

    func refreshUnlockPasswordState() {
        local.hasStoredAccountPassword = computerID.flatMap { store.stored($0)?.password }.map { !$0.isEmpty } ?? false
        local.hasKeychainUnlockPassword = computerID.map { BiometricUnlock.hasSavedUnlockPassword(for: $0) } ?? false
    }

    func startConnectLockScreenWindow() {
        guard !isHeadlessFileTransfer else { return }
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

    func unlockMacWithBiometrics(fromMenu: Bool = false) {
        guard canUnlockWithBiometrics,
              !local.isUnlockingWithBiometrics,
              !local.biometricPasswordSubmitted,
              !sceneInBackground,
              screenVisible
        else { return }

        guard hasUnlockPassword else {
            Diagnostics.record(category: "biometric", event: "prompt_unlock_setup", fields: [
                "fromMenu": fromMenu ? "true" : "false",
                "secureInput": secureInput ? "true" : "false",
            ])
            isPromptingUnlockPassword = true
            return
        }

        let effects = wakeUnlockCoordinator.handle(
            .manualUnlockRequested(fromMenu: fromMenu, context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func confirmUnverifiedBiometricUnlock() {
        local.isConfirmingUnverifiedBiometricUnlock = false
        guard canUnlockWithBiometrics, !local.isUnlockingWithBiometrics else { return }
        guard hasUnlockPassword else {
            isPromptingUnlockPassword = true
            return
        }
        Diagnostics.record(category: "biometric", event: "unverified_confirmed", fields: [:])
        let effects = wakeUnlockCoordinator.handle(
            .unverifiedManualUnlockConfirmed(context: currentWakeUnlockContext())
        )
        applyWakeUnlockEffects(effects)
    }

    func cancelUnverifiedBiometricUnlock() {
        local.isConfirmingUnverifiedBiometricUnlock = false
        Diagnostics.record(category: "biometric", event: "unverified_cancelled", fields: [:])
    }

    func submitUnlockPassword(_ password: String, remember: Bool) {
        local.isPromptingUnlockPassword = false
        guard !password.isEmpty else { return }
        if remember, let computerID {
            do {
                try BiometricUnlock.saveUnlockPassword(password, for: computerID)
                local.hasKeychainUnlockPassword = true
            } catch {
                alert = AlertState(String(localized: "Save Failed"), error: error)
            }
        }
        let context = currentWakeUnlockContext()
        guard context.isTrustedAppleSession,
              context.isConnected,
              context.isControlling,
              context.isVisible,
              !context.hasCompetingPrompt
        else {
            Diagnostics.record(category: "biometric", event: "sheet_send_aborted_inactive", fields: [:])
            return
        }
        guard secureInput else {
            if hasUnlockPassword {
                local.isConfirmingUnverifiedBiometricUnlock = true
            } else {
                setBiometricStatus(String(localized: "Lock screen not detected."))
            }
            return
        }
        sendUnlockPasswordDirect(
            password,
            expectedSessionID: context.sessionID,
            expectedGeneration: context.sessionGeneration,
            expectedHostIdentity: context.hostIdentity,
            source: "unlock_sheet"
        )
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
        return "\(id)|\(host):\(port)|\(info.fingerprint)"
    }

    private func currentWakeUnlockContext() -> WakeUnlockContext {
        let hasCompeting = local.isPromptingUnlockPassword
            || credentialPrompt != nil
            || alert != nil
            || local.isConfirmingUnverifiedBiometricUnlock
        return WakeUnlockContext(
            isTrustedAppleSession: info.dialect == .apple && info.platform == .mac,
            isConnected: !isHeadlessFileTransfer && phase == .connected,
            isControlling: isControlling,
            isVisible: screenVisible && !sceneInBackground,
            hostIdentity: currentWakeUnlockHostIdentity(),
            sessionID: currentWakeUnlockSessionID(),
            sessionGeneration: local.biometricSessionGeneration,
            lockKnowledge: wakeUnlockCoordinator.lockKnowledge,
            hasFreshDisplayedState: local.lastDisplayLayoutTime > 0 || local.hasKnownScreenLockState,
            secureInput: secureInput,
            hasCompetingPrompt: hasCompeting,
            hasUnlockPassword: hasUnlockPassword,
            biometricUnlockEnabled: AppSettings.shared.biometricUnlock,
            biometricAutoUnlockEnabled: AppSettings.shared.biometricAutoUnlock,
            biometricHardwareAvailable: BiometricUnlock.canAuthenticate
        )
    }

    private func syncLocalBiometricMirror() {
        let coordinator = wakeUnlockCoordinator
        local.isUnlockingWithBiometrics = coordinator.isAuthenticating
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
                tap(.shift, modifiers: [])

            case .startWakeWaitTimer(let epoch, let timeout):
                local.wakeDisplayWaitTask?.cancel()
                local.wakeDisplayWaitTask = Task { [weak self] in
                    do {
                        try await Task.sleep(seconds: timeout)
                    } catch {
                        return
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

            case .requestUnverifiedManualConfirmation:
                local.isConfirmingUnverifiedBiometricUnlock = true
            }
        }
        syncLocalBiometricMirror()
    }

    private func executeBiometricAuth(lease: AuthLease, isAuto: Bool, delayBeforePrompt: TimeInterval) {
        local.biometricAuthGeneration &+= 1
        let authGen = local.biometricAuthGeneration
        local.biometricAuthAllowsUnverified = lease.isManualUnverified
        let reason = String(localized: "Unlock “\(title)”")
        let source = isAuto ? "auto_locked_epoch" : (lease.isManualUnverified ? "manual_unverified_confirmed" : "manual_verified")

        Diagnostics.record(category: "biometric", event: "unlock_begin", fields: [
            "source": source,
            "epoch": "\(lease.epoch)",
            "leaseID": "\(lease.leaseID)",
            "secureInput": secureInput ? "true" : "false",
            "allowUnverified": lease.isManualUnverified ? "true" : "false",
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
            self.local.biometricAuthTask = nil
            self.local.biometricAuthAllowsUnverified = false

            switch result {
            case .success:
                let okEffects = self.wakeUnlockCoordinator.handle(.biometricAuthSucceeded(leaseID: lease.leaseID))
                self.applyWakeUnlockEffects(okEffects)

                // Re-validation Gate 1: right before reading Keychain secret.
                let readContext = self.currentWakeUnlockContext()
                guard self.wakeUnlockCoordinator.canReadSecret(for: lease, context: readContext) else {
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
                let submitContext = self.currentWakeUnlockContext()
                guard self.wakeUnlockCoordinator.canSubmitSecret(for: lease, context: submitContext) else {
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
                    let cancelEffects = self.wakeUnlockCoordinator.handle(.userCancelled)
                    self.applyWakeUnlockEffects(cancelEffects)
                    return
                }

                guard !password.contains("\r"), !password.contains("\n"), password.unicodeScalars.allSatisfy(\.isASCII) else {
                    Diagnostics.record(category: "biometric", event: "send_aborted_non_ascii", fields: ["source": source])
                    let failEffects = self.wakeUnlockCoordinator.handle(
                        .passwordSendFailed(leaseID: lease.leaseID, message: String(localized: "Password contains unsupported characters."))
                    )
                    self.applyWakeUnlockEffects(failEffects)
                    self.showSecureInputNotice()
                    return
                }

                self.releaseAllKeys()
                if !self.stickyModifiers.isEmpty { self.stickyModifiers = [] }
                self.textCursorMayHaveMoved()
                self.flushPendingInput()
                do {
                    try session.sendText(password)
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
                Diagnostics.record(category: "biometric", event: "unlock_cancelled", fields: [
                    "source": source,
                    "leaseID": "\(lease.leaseID)",
                ])
                let cancelEffects = self.wakeUnlockCoordinator.handle(.biometricAuthCancelled(leaseID: lease.leaseID))
                self.applyWakeUnlockEffects(cancelEffects)

            case .failed(let code, let message):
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
        if let computerID, let stored = store.stored(computerID), let password = stored.password, !password.isEmpty {
            return password
        }
        if let computerID, let password = BiometricUnlock.savedUnlockPassword(for: computerID), !password.isEmpty {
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
        let context = currentWakeUnlockContext()
        guard context.isTrustedAppleSession,
              context.isConnected,
              context.isControlling,
              context.isVisible,
              !context.hasCompetingPrompt,
              context.secureInput,
              context.sessionID == expectedSessionID,
              context.sessionGeneration == expectedGeneration,
              context.hostIdentity == expectedHostIdentity,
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
            Diagnostics.record(category: "biometric", event: "unlock_sent", fields: [
                "source": source,
                "verifiedSecureInput": secureInput ? "true" : "false",
            ])
        } catch {
            Diagnostics.record(category: "biometric", event: "unlock_send_error", fields: ["source": source])
            alert = AlertState(String(localized: "Unlock Failed"), error: error)
        }
    }

    private func setBiometricStatus(_ message: String, autoClear: Bool = true) {
        local.biometricStatusClearTask?.cancel()
        local.biometricStatusClearTask = nil
        local.biometricUnlockStatusMessage = message
        guard autoClear else { return }
        local.biometricStatusClearTask = Task { [weak self] in
            do {
                try await Task.sleep(seconds: 4)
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
