import Foundation
import QuartzCore

extension SessionController {
    var isPromptingUnlockPassword: Bool {
        get { local.isPromptingUnlockPassword }
        set { local.isPromptingUnlockPassword = newValue }
    }

    var isUnlockingWithBiometrics: Bool { local.isUnlockingWithBiometrics }

    var biometricUnlockStatusMessage: String? { local.biometricUnlockStatusMessage }

    var isConfirmingUnverifiedBiometricUnlock: Bool {
        get { local.isConfirmingUnverifiedBiometricUnlock }
        set { local.isConfirmingUnverifiedBiometricUnlock = newValue }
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
        !isHeadlessFileTransfer && phase == .connected && isControlling && info.platform == .mac && BiometricUnlock.canAuthenticate
    }

    var isLikelyLockScreen: Bool {
        if local.isRemoteScreenLocked { return true }
        guard secureInput else { return false }
        if local.connectedRecently { return true }
        return local.lastDisplayLayoutTime > 0 && abs(CACurrentMediaTime() - local.lastDisplayLayoutTime) <= 3.5
    }

    var showsBiometricUnlockBanner: Bool {
        AppSettings.shared.biometricUnlock
            && canUnlockWithBiometrics
            && (secureInput || local.isRemoteScreenLocked)
            && !local.isUnlockBannerDismissed
    }

    func teardownBiometricState() {
        local.connectBannerWindowTask?.cancel()
        local.connectBannerWindowTask = nil
        local.secureInputExitDebounceTask?.cancel()
        local.secureInputExitDebounceTask = nil
        cancelBiometricAuth()
        local.biometricStatusClearTask?.cancel()
        local.biometricStatusClearTask = nil
        local.connectedRecently = false
        local.lastDisplayLayoutTime = 0
        local.secureInputExitedAt = 0
        local.hasAutoAttemptedBiometricUnlock = false
        local.isUnlockBannerDismissed = false
        local.isConfirmingUnverifiedBiometricUnlock = false
        local.isRemoteScreenLocked = false
        local.hasKnownScreenLockState = false
        local.biometricUnlockStatusMessage = nil
    }

    func handleBiometricDisplayLayout(clientInitiated: Bool) {
        if !clientInitiated {
            local.lastDisplayLayoutTime = CACurrentMediaTime()
        }
        if !clientInitiated && secureInput {
            maybeScheduleAutoBiometricUnlock()
        }
    }

    func handleBiometricKeyboardSourceChange(wasSecureInput: Bool, secureInput: Bool) {
        if secureInput {
            let now = CACurrentMediaTime()
            let wasFlicker = local.secureInputExitDebounceTask != nil
                || (local.secureInputExitedAt > 0 && now - local.secureInputExitedAt < 0.15)
            local.secureInputExitDebounceTask?.cancel()
            local.secureInputExitDebounceTask = nil
            if !wasSecureInput {
                if local.secureInputExitedAt > 0, now - local.secureInputExitedAt >= 2.0 {
                    local.hasAutoAttemptedBiometricUnlock = false
                }
                local.secureInputExitedAt = 0
                if !wasFlicker {
                    local.isUnlockBannerDismissed = false
                }
                Diagnostics.record(category: "biometric", event: "secure_input_entered", fields: [
                    "connectedRecently": local.connectedRecently ? "true" : "false",
                    "screenLocked": local.isRemoteScreenLocked ? "true" : "false",
                    "likelyLockScreen": isLikelyLockScreen ? "true" : "false",
                    "hasSavedUnlock": hasUnlockPassword ? "true" : "false",
                ])
            }
            maybeScheduleAutoBiometricUnlock()
        } else {
            let now = CACurrentMediaTime()
            if wasSecureInput {
                local.secureInputExitedAt = now
                local.autoBiometricUnlockTask?.cancel()
                local.autoBiometricUnlockTask = nil
                Diagnostics.record(category: "biometric", event: "secure_input_exited")
                // loginwindow briefly drops secure input while Face ID is running.
                let exitingAuthGen = (local.isUnlockingWithBiometrics && !local.biometricAuthAllowsUnverified)
                    ? local.biometricAuthGeneration
                    : nil
                local.secureInputExitDebounceTask?.cancel()
                local.secureInputExitDebounceTask = Task { [weak self] in
                    try? await Task.sleep(seconds: 0.15)
                    guard !Task.isCancelled, let self else { return }
                    self.local.secureInputExitDebounceTask = nil
                    guard !self.secureInput else { return }
                    if let exitingAuthGen,
                        self.local.biometricAuthGeneration == exitingAuthGen,
                        self.local.isUnlockingWithBiometrics,
                        !self.local.biometricAuthAllowsUnverified
                    {
                        self.cancelBiometricAuth()
                        self.setBiometricStatus(String(localized: "Lock screen closed before unlock completed."))
                    }
                    if self.local.connectedRecently && !self.local.isRemoteScreenLocked {
                        self.local.connectedRecently = false
                        self.local.connectBannerWindowTask?.cancel()
                        self.local.connectBannerWindowTask = nil
                    }
                    self.local.isUnlockBannerDismissed = false
                }
            } else {
                if local.secureInputExitDebounceTask == nil, local.connectedRecently && !local.isRemoteScreenLocked {
                    local.connectedRecently = false
                    local.connectBannerWindowTask?.cancel()
                    local.connectBannerWindowTask = nil
                }
                if local.secureInputExitedAt == 0 {
                    local.secureInputExitedAt = now
                }
            }
        }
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
        if locked {
            if !wasLocked {
                local.isUnlockBannerDismissed = false
            }
            maybeScheduleAutoBiometricUnlock(wakeIfLocked: !wasLocked)
        } else if wasLocked {
            local.hasAutoAttemptedBiometricUnlock = false
            local.isUnlockBannerDismissed = false
            if local.isUnlockingWithBiometrics, !local.biometricAuthAllowsUnverified {
                cancelBiometricAuth()
            } else {
                local.autoBiometricUnlockTask?.cancel()
                local.autoBiometricUnlockTask = nil
            }
            clearBiometricStatus()
        }
    }

    func cancelBiometricAuth() {
        local.biometricAuthGeneration &+= 1
        local.secureInputExitDebounceTask?.cancel()
        local.secureInputExitDebounceTask = nil
        local.autoBiometricUnlockTask?.cancel()
        local.autoBiometricUnlockTask = nil
        local.biometricAuthTask?.cancel()
        local.biometricAuthTask = nil
        local.biometricAuthAllowsUnverified = false
        local.isUnlockingWithBiometrics = false
        clearBiometricStatus()
    }

    func dismissUnlockBanner() {
        local.isUnlockBannerDismissed = true
        local.autoBiometricUnlockTask?.cancel()
        local.autoBiometricUnlockTask = nil
        clearBiometricStatus()
    }

    func refreshUnlockPasswordState() {
        local.hasStoredAccountPassword = computerID.flatMap { store.stored($0)?.password }.map { !$0.isEmpty } ?? false
        local.hasKeychainUnlockPassword = computerID.map { BiometricUnlock.hasSavedUnlockPassword(for: $0) } ?? false
    }

    func startConnectLockScreenWindow() {
        guard !isHeadlessFileTransfer else { return }
        local.connectBannerWindowTask?.cancel()
        local.autoBiometricUnlockTask?.cancel()
        local.autoBiometricUnlockTask = nil
        local.isUnlockBannerDismissed = false
        local.hasAutoAttemptedBiometricUnlock = false
        clearBiometricStatus()
        local.connectedRecently = true
        local.connectBannerWindowTask = Task { [weak self] in
            try? await Task.sleep(seconds: 15)
            guard !Task.isCancelled, let self else { return }
            self.local.connectedRecently = false
            self.local.connectBannerWindowTask = nil
        }
        maybeScheduleAutoBiometricUnlock(wakeIfLocked: true)
    }

    func maybeScheduleAutoBiometricUnlock(wakeIfLocked: Bool = false) {
        guard !isHeadlessFileTransfer,
            phase == .connected,
            isControlling,
            info.platform == .mac,
            AppSettings.shared.biometricUnlock,
            AppSettings.shared.biometricAutoUnlock,
            BiometricUnlock.canAuthenticate,
            isLikelyLockScreen,
            hasUnlockPassword,
            !local.isUnlockBannerDismissed,
            !local.hasAutoAttemptedBiometricUnlock,
            !local.isUnlockingWithBiometrics,
            !sceneInBackground,
            screenVisible,
            !local.isPromptingUnlockPassword,
            credentialPrompt == nil
        else { return }

        guard secureInput else {
            if wakeIfLocked && isRemoteScreenLocked { tap(.shift, modifiers: []) }
            return // The secure input callback schedules authentication after wake.
        }
        guard local.autoBiometricUnlockTask == nil else { return }
        let source = local.connectedRecently ? "auto_connect" : "auto_relock"
        Diagnostics.record(category: "biometric", event: "auto_unlock_scheduled", fields: [
            "source": source,
            "screenLocked": local.isRemoteScreenLocked ? "true" : "false",
            "connectedRecently": local.connectedRecently ? "true" : "false",
        ])
        local.autoBiometricUnlockTask = Task { [weak self] in
            try? await Task.sleep(seconds: 0.45)
            guard !Task.isCancelled, let self else { return }
            self.local.autoBiometricUnlockTask = nil
            guard self.phase == .connected,
                self.isControlling,
                self.info.platform == .mac,
                AppSettings.shared.biometricUnlock,
                AppSettings.shared.biometricAutoUnlock,
                self.isLikelyLockScreen,
                self.secureInput,
                self.hasUnlockPassword,
                !self.local.isUnlockBannerDismissed,
                !self.local.hasAutoAttemptedBiometricUnlock,
                !self.local.isUnlockingWithBiometrics,
                !self.sceneInBackground,
                self.screenVisible,
                !self.local.isPromptingUnlockPassword,
                self.credentialPrompt == nil
            else { return }
            self.local.hasAutoAttemptedBiometricUnlock = true
            self.performBiometricUnlock(
                delayBeforePrompt: 0,
                allowUnverifiedSecureInput: false,
                source: source
            )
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

    func unlockMacWithBiometrics(fromMenu: Bool = false) {
        guard canUnlockWithBiometrics, !local.isUnlockingWithBiometrics, !sceneInBackground, screenVisible else { return }
        local.autoBiometricUnlockTask?.cancel()
        local.autoBiometricUnlockTask = nil
        clearBiometricStatus()

        guard hasUnlockPassword else {
            Diagnostics.record(category: "biometric", event: "prompt_unlock_setup", fields: [
                "fromMenu": fromMenu ? "true" : "false",
                "secureInput": secureInput ? "true" : "false",
            ])
            local.isPromptingUnlockPassword = true
            return
        }

        if secureInput {
            performBiometricUnlock(
                delayBeforePrompt: fromMenu ? 0.15 : 0,
                allowUnverifiedSecureInput: false,
                source: fromMenu ? "manual_menu" : "manual_direct"
            )
            return
        }

        // A manual unlock can request wake even when the lock state is unknown.
        local.biometricAuthGeneration &+= 1
        let authGen = local.biometricAuthGeneration
        local.biometricAuthAllowsUnverified = false
        local.isUnlockingWithBiometrics = true
        let targetSession = session
        Diagnostics.record(category: "biometric", event: "wake_for_unlock_start", fields: [
            "fromMenu": fromMenu ? "true" : "false",
            "screenLocked": local.isRemoteScreenLocked ? "true" : "false",
        ])
        setBiometricStatus(String(localized: "Waking Mac…"), autoClear: false)
        tap(.shift, modifiers: [])

        local.biometricAuthTask?.cancel()
        local.biometricAuthTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.local.biometricAuthGeneration == authGen {
                    self.local.isUnlockingWithBiometrics = false
                    self.local.biometricAuthTask = nil
                    self.clearBiometricStatus()
                }
            }
            var wokeSecureInput = self.secureInput
            for _ in 0..<12 {
                if wokeSecureInput { break }
                try? await Task.sleep(seconds: 0.1)
                guard !Task.isCancelled,
                    !self.sceneInBackground,
                    self.screenVisible,
                    self.local.biometricAuthGeneration == authGen,
                    self.phase == .connected,
                    self.isControlling,
                    let current = self.session,
                    let targetSession,
                    (current as AnyObject) === (targetSession as AnyObject)
                else { return }
                if self.secureInput {
                    wokeSecureInput = true
                    break
                }
            }
            guard !Task.isCancelled,
                !self.sceneInBackground,
                self.screenVisible,
                self.local.biometricAuthGeneration == authGen,
                self.phase == .connected,
                self.isControlling,
                let current = self.session,
                let targetSession,
                (current as AnyObject) === (targetSession as AnyObject)
            else { return }
            self.local.biometricAuthTask = nil
            if wokeSecureInput {
                Diagnostics.record(category: "biometric", event: "wake_for_unlock_detected")
                self.clearBiometricStatus()
                self.local.isUnlockingWithBiometrics = false
                self.performBiometricUnlock(
                    delayBeforePrompt: 0,
                    allowUnverifiedSecureInput: false,
                    source: "manual_after_wake"
                )
            } else {
                Diagnostics.record(category: "biometric", event: "wake_for_unlock_unverified")
                self.local.isConfirmingUnverifiedBiometricUnlock = true
            }
        }
    }

    func confirmUnverifiedBiometricUnlock() {
        local.isConfirmingUnverifiedBiometricUnlock = false
        guard canUnlockWithBiometrics, !local.isUnlockingWithBiometrics else { return }
        guard hasUnlockPassword else {
            local.isPromptingUnlockPassword = true
            return
        }
        Diagnostics.record(category: "biometric", event: "unverified_confirmed")
        performBiometricUnlock(
            delayBeforePrompt: 0.15,
            allowUnverifiedSecureInput: true,
            source: "manual_unverified_confirmed"
        )
    }

    func cancelUnverifiedBiometricUnlock() {
        local.isConfirmingUnverifiedBiometricUnlock = false
        Diagnostics.record(category: "biometric", event: "unverified_cancelled")
    }

    private func performBiometricUnlock(
        delayBeforePrompt: TimeInterval,
        allowUnverifiedSecureInput: Bool,
        source: String
    ) {
        guard canUnlockWithBiometrics, !local.isUnlockingWithBiometrics, !sceneInBackground, screenVisible else { return }
        local.biometricAuthGeneration &+= 1
        let authGen = local.biometricAuthGeneration
        local.biometricAuthAllowsUnverified = allowUnverifiedSecureInput
        local.isUnlockingWithBiometrics = true
        let targetSession = session
        let reason = String(localized: "Unlock “\(title)”")
        Diagnostics.record(category: "biometric", event: "unlock_begin", fields: [
            "source": source,
            "secureInput": secureInput ? "true" : "false",
            "screenLocked": local.isRemoteScreenLocked ? "true" : "false",
            "allowUnverified": allowUnverifiedSecureInput ? "true" : "false",
        ])
        local.biometricAuthTask?.cancel()
        local.biometricAuthTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.local.biometricAuthGeneration == authGen {
                    self.local.isUnlockingWithBiometrics = false
                    self.local.biometricAuthAllowsUnverified = false
                    self.local.biometricAuthTask = nil
                }
            }
            let result = await BiometricUnlock.authenticate(reason: reason, delayBeforePrompt: delayBeforePrompt)
            guard !Task.isCancelled, !self.sceneInBackground, self.screenVisible, self.local.biometricAuthGeneration == authGen else {
                Diagnostics.record(category: "biometric", event: "unlock_invalidated", fields: ["source": source])
                return
            }
            switch result {
            case .success:
                guard let password = self.resolvedUnlockPassword() else {
                    Diagnostics.record(category: "biometric", event: "unlock_missing_secret", fields: ["source": source])
                    self.setBiometricStatus(String(localized: "No saved unlock password found."))
                    return
                }
                self.clearBiometricStatus()
                self.sendUnlockPassword(
                    password,
                    expectedSession: targetSession,
                    expectedGeneration: authGen,
                    allowUnverifiedSecureInput: allowUnverifiedSecureInput,
                    source: source
                )
            case .cancelled:
                Diagnostics.record(category: "biometric", event: "unlock_cancelled", fields: ["source": source])
            case .failed(let code, let message):
                Diagnostics.record(category: "biometric", event: "unlock_failed", fields: [
                    "source": source,
                    "code": "\(code)",
                ])
                self.setBiometricStatus(message)
            }
        }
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
        guard secureInput else {
            if hasUnlockPassword {
                local.isConfirmingUnverifiedBiometricUnlock = true
            } else {
                setBiometricStatus(String(localized: "Lock screen not detected."))
            }
            return
        }
        sendUnlockPassword(
            password,
            expectedSession: session,
            expectedGeneration: local.biometricAuthGeneration,
            allowUnverifiedSecureInput: false,
            source: "unlock_sheet"
        )
    }

    private func sendUnlockPassword(
        _ password: String,
        expectedSession: (any RemoteSession)?,
        expectedGeneration: UInt64,
        allowUnverifiedSecureInput: Bool,
        source: String
    ) {
        guard phase == .connected, isControlling, !sceneInBackground, screenVisible,
            local.biometricAuthGeneration == expectedGeneration, let session
        else {
            Diagnostics.record(category: "biometric", event: "send_aborted_inactive", fields: ["source": source])
            return
        }
        if let expectedSession, (session as AnyObject) !== (expectedSession as AnyObject) {
            Diagnostics.record(category: "biometric", event: "send_aborted_session_changed", fields: ["source": source])
            return
        }
        if !allowUnverifiedSecureInput {
            guard secureInput else {
                Diagnostics.record(category: "biometric", event: "send_aborted_secure_input_closed", fields: [
                    "source": source,
                    "secureInput": secureInput ? "true" : "false",
                    "screenLocked": local.isRemoteScreenLocked ? "true" : "false",
                ])
                setBiometricStatus(String(localized: "Lock screen closed before unlock completed."))
                return
            }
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
            try? await Task.sleep(seconds: 4)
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
