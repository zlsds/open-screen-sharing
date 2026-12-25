import Foundation

nonisolated struct SafeAppLauncherSnapshot: Equatable, Sendable {
    var isConnected: Bool
    var isControlling: Bool
    var isSecureInput: Bool
    var isSceneInBackground: Bool
    var isScreenVisible: Bool
    var isRemoteScreenLocked: Bool
    var isPastingClipboard: Bool
    var hasDeferredPasteInputs: Bool
    var hasCompetingPrompt: Bool
    var hasSession: Bool
    var hostKey: String
    var sessionToken: ObjectIdentifier?
    var launchGeneration: UInt64
    var inputActivityGeneration: UInt64
}

nonisolated struct SafeAppLauncherGate: Equatable, Sendable {
    static let maxQueryLength = 64

    enum RejectionReason: String, Error, Equatable, Sendable {
        case emptyQuery
        case queryTooLong
        case invalidQueryCharacters
        case disconnected
        case notControlling
        case secureInput
        case sceneInBackground
        case screenNotVisible
        case remoteScreenLocked
        case pasteInProgress
        case competingPrompt
        case missingSession
        case staleGeneration
        case userInputOccurred
        case sessionChanged
        case hostChanged
        case cancelled
        case missingPendingSearch
        case queryDeliveryFailed
    }

    let hostKey: String
    let sessionToken: ObjectIdentifier
    let launchGeneration: UInt64
    let inputActivityGeneration: UInt64

    static func sanitizeQuery(_ rawQuery: String) -> Result<String, RejectionReason> {
        for scalar in rawQuery.unicodeScalars {
            if isForbiddenQueryScalar(scalar) {
                return .failure(.invalidQueryCharacters)
            }
        }
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyQuery) }
        guard trimmed.unicodeScalars.count <= maxQueryLength else { return .failure(.queryTooLong) }
        return .success(trimmed)
    }

    private static func isForbiddenQueryScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0000..<0x0020, 0x007F, 0x0080...0x009F, 0x2028, 0x2029:
            return true
        default:
            return CharacterSet.controlCharacters.contains(scalar)
        }
    }

    private static func validateEnvironment(snapshot: SafeAppLauncherSnapshot) -> RejectionReason? {
        guard snapshot.isConnected else { return .disconnected }
        guard snapshot.isControlling else { return .notControlling }
        guard !snapshot.isSecureInput else { return .secureInput }
        guard !snapshot.isSceneInBackground else { return .sceneInBackground }
        guard snapshot.isScreenVisible else { return .screenNotVisible }
        guard !snapshot.isRemoteScreenLocked else { return .remoteScreenLocked }
        guard !snapshot.isPastingClipboard, !snapshot.hasDeferredPasteInputs else { return .pasteInProgress }
        guard !snapshot.hasCompetingPrompt else { return .competingPrompt }
        guard snapshot.hasSession, snapshot.sessionToken != nil else { return .missingSession }
        return nil
    }

    static func validateStart(
        name: String,
        snapshot: SafeAppLauncherSnapshot
    ) -> RejectionReason? {
        if case .failure(let reason) = sanitizeQuery(name) {
            return reason
        }
        return validateEnvironment(snapshot: snapshot)
    }

    func validateContinuation(
        snapshot: SafeAppLauncherSnapshot,
        isCancelled: Bool = false,
        requireInputUnchanged: Bool = true
    ) -> RejectionReason? {
        if isCancelled { return .cancelled }
        guard snapshot.launchGeneration == launchGeneration else { return .staleGeneration }
        if requireInputUnchanged, snapshot.inputActivityGeneration != inputActivityGeneration {
            return .userInputOccurred
        }
        if let envRejection = Self.validateEnvironment(snapshot: snapshot) {
            return envRejection
        }
        guard let currentToken = snapshot.sessionToken, currentToken == sessionToken else {
            return .sessionChanged
        }
        guard snapshot.hostKey == hostKey else { return .hostChanged }
        return nil
    }

    static func validateConfirmation(
        pendingName: String?,
        pendingGeneration: UInt64,
        pendingInputGeneration: UInt64,
        pendingHostKey: String?,
        pendingSessionToken: ObjectIdentifier?,
        snapshot: SafeAppLauncherSnapshot
    ) -> RejectionReason? {
        guard let pendingName else {
            return .missingPendingSearch
        }
        if case .failure(let reason) = sanitizeQuery(pendingName) {
            return reason == .emptyQuery ? .missingPendingSearch : reason
        }
        guard pendingGeneration == snapshot.launchGeneration else { return .staleGeneration }
        guard pendingInputGeneration == snapshot.inputActivityGeneration else { return .userInputOccurred }
        if let envRejection = validateEnvironment(snapshot: snapshot) {
            return envRejection
        }
        guard let currentToken = snapshot.sessionToken,
              let pendingSessionToken,
              pendingSessionToken == currentToken
        else {
            return .sessionChanged
        }
        guard let pendingHostKey, pendingHostKey == snapshot.hostKey else {
            return .hostChanged
        }
        return nil
    }
}

nonisolated struct RemoteAppSwitcherSnapshot: Equatable, Sendable {
    var isConnected: Bool
    var isControlling: Bool
    var isSecureInput: Bool
    var isSceneInBackground: Bool
    var isScreenVisible: Bool
    var isRemoteScreenLocked: Bool
    var isPastingClipboard: Bool
    var hasDeferredPasteInputs: Bool
    var hasCompetingPrompt: Bool
    var hasSession: Bool
    var hostKey: String
    var sessionToken: ObjectIdentifier?
    var switcherGeneration: UInt64
    var targetModifier: ModifierKey
    var isTargetModifierPhysicallyHeld: Bool
    var isTargetModifierUIHeld: Bool
    var ownsSyntheticKey: Bool
    var activeModifier: ModifierKey?
}

nonisolated struct RemoteAppSwitcherLease: Equatable, Sendable {
    let hostKey: String
    let sessionToken: ObjectIdentifier
    let generation: UInt64
    let modifier: ModifierKey
}

nonisolated enum RemoteAppSwitcherGate {
    static let maxIdleTimeoutSeconds: TimeInterval = 8.0

    enum RejectionReason: String, Error, Equatable, Sendable {
        case disconnected
        case notControlling
        case secureInput
        case sceneInBackground
        case screenNotVisible
        case remoteScreenLocked
        case pasteInProgress
        case competingPrompt
        case missingSession
        case modifierPhysicallyHeld
        case modifierUIHeld
        case syntheticKeyAlreadyOwned
        case syntheticKeyNotOwned
        case staleGeneration
        case sessionChanged
        case hostChanged
        case modifierChanged
    }

    private static func validateEnvironment(snapshot: RemoteAppSwitcherSnapshot) -> RejectionReason? {
        guard snapshot.isConnected else { return .disconnected }
        guard snapshot.isControlling else { return .notControlling }
        guard !snapshot.isSecureInput else { return .secureInput }
        guard !snapshot.isSceneInBackground else { return .sceneInBackground }
        guard snapshot.isScreenVisible else { return .screenNotVisible }
        guard !snapshot.isRemoteScreenLocked else { return .remoteScreenLocked }
        guard !snapshot.isPastingClipboard, !snapshot.hasDeferredPasteInputs else { return .pasteInProgress }
        guard !snapshot.hasCompetingPrompt else { return .competingPrompt }
        guard snapshot.hasSession, snapshot.sessionToken != nil else { return .missingSession }
        return nil
    }

    static func canAcquire(snapshot: RemoteAppSwitcherSnapshot) -> RejectionReason? {
        if let envRejection = validateEnvironment(snapshot: snapshot) {
            return envRejection
        }
        guard !snapshot.isTargetModifierPhysicallyHeld else { return .modifierPhysicallyHeld }
        guard !snapshot.isTargetModifierUIHeld else { return .modifierUIHeld }
        guard !snapshot.ownsSyntheticKey else { return .syntheticKeyAlreadyOwned }
        return nil
    }

    static func validateLease(
        lease: RemoteAppSwitcherLease,
        snapshot: RemoteAppSwitcherSnapshot
    ) -> RejectionReason? {
        guard snapshot.ownsSyntheticKey else { return .syntheticKeyNotOwned }
        guard snapshot.switcherGeneration == lease.generation else { return .staleGeneration }
        guard snapshot.activeModifier == lease.modifier else { return .modifierChanged }
        if let envRejection = validateEnvironment(snapshot: snapshot) {
            return envRejection
        }
        guard let currentToken = snapshot.sessionToken, currentToken == lease.sessionToken else {
            return .sessionChanged
        }
        guard snapshot.hostKey == lease.hostKey else { return .hostChanged }
        return nil
    }
}

extension SessionController {
    private var currentAppLauncherHostKey: String {
        "\(activeAddress.host.lowercased()):\(activeAddress.port)"
    }

    private var hasCompetingAppLauncherPrompt: Bool {
        local.isPromptingUnlockPassword
            || credentialPrompt != nil
            || alert != nil
            || local.isConfirmingUnverifiedBiometricUnlock
    }

    private func currentAppLauncherSnapshot() -> SafeAppLauncherSnapshot {
        let sessionObject = session.map { $0 as AnyObject }
        return SafeAppLauncherSnapshot(
            isConnected: phase == .connected,
            isControlling: isControlling,
            isSecureInput: secureInput,
            isSceneInBackground: sceneInBackground,
            isScreenVisible: screenVisible,
            isRemoteScreenLocked: local.isRemoteScreenLocked,
            isPastingClipboard: pastingClipboard,
            hasDeferredPasteInputs: !local.deferredInputsAfterPaste.isEmpty,
            hasCompetingPrompt: hasCompetingAppLauncherPrompt,
            hasSession: sessionObject != nil,
            hostKey: currentAppLauncherHostKey,
            sessionToken: sessionObject.map(ObjectIdentifier.init),
            launchGeneration: local.appLaunchGeneration,
            inputActivityGeneration: local.inputActivityGeneration
        )
    }

    private func currentRemoteAppSwitcherSnapshot(
        targetModifier: ModifierKey
    ) -> RemoteAppSwitcherSnapshot {
        let sessionObject = session.map { $0 as AnyObject }
        let isUIHeld = stickyModifiers.contains(targetModifier)
            || pressedModifiers.contains(targetModifier)
            || lockedModifiers.contains(targetModifier)
        return RemoteAppSwitcherSnapshot(
            isConnected: phase == .connected,
            isControlling: isControlling,
            isSecureInput: secureInput,
            isSceneInBackground: sceneInBackground,
            isScreenVisible: screenVisible,
            isRemoteScreenLocked: local.isRemoteScreenLocked,
            isPastingClipboard: pastingClipboard,
            hasDeferredPasteInputs: !local.deferredInputsAfterPaste.isEmpty,
            hasCompetingPrompt: hasCompetingAppLauncherPrompt,
            hasSession: sessionObject != nil,
            hostKey: currentAppLauncherHostKey,
            sessionToken: sessionObject.map(ObjectIdentifier.init),
            switcherGeneration: local.remoteSwitcherGeneration,
            targetModifier: targetModifier,
            isTargetModifierPhysicallyHeld: isModifierPhysicallyHeld(targetModifier),
            isTargetModifierUIHeld: isUIHeld,
            ownsSyntheticKey: local.remoteSwitcherOwnsSyntheticKey,
            activeModifier: local.remoteSwitcherChordModifier
        )
    }

    private func currentRemoteAppSwitcherLease() -> RemoteAppSwitcherLease? {
        guard local.remoteSwitcherLeaseGeneration > 0,
              let hostKey = local.remoteSwitcherHostKey,
              let leasedSession = local.remoteSwitcherSession,
              let modifier = local.remoteSwitcherChordModifier
        else {
            return nil
        }
        return RemoteAppSwitcherLease(
            hostKey: hostKey,
            sessionToken: ObjectIdentifier(leasedSession),
            generation: local.remoteSwitcherLeaseGeneration,
            modifier: modifier
        )
    }

    private func canSendLauncherQueryDirectly(_ query: String) -> Bool {
        guard info.dialect == .apple else { return true }
        let inBasicPlane = query.unicodeScalars.allSatisfy { $0.value <= 0xffff }
        let macComposes = keyboardSource?.isInputMethod ?? false
        return inBasicPlane && !macComposes
    }

    private func validatePendingAppSearchConfirmation() -> SafeAppLauncherGate.RejectionReason? {
        SafeAppLauncherGate.validateConfirmation(
            pendingName: local.pendingAppSearchName,
            pendingGeneration: local.pendingAppSearchGeneration,
            pendingInputGeneration: local.pendingAppSearchInputGeneration,
            pendingHostKey: local.pendingAppSearchHostKey,
            pendingSessionToken: local.pendingAppSearchSession.map(ObjectIdentifier.init),
            snapshot: currentAppLauncherSnapshot()
        )
    }

    private func clearPendingAppSearchState(status: String? = nil) {
        local.pendingAppSearchName = nil
        local.pendingAppSearchGeneration = 0
        local.pendingAppSearchSession = nil
        local.pendingAppSearchHostKey = nil
        local.pendingAppSearchInputGeneration = 0
        local.pendingAppSearchStatus = status
    }

    func noteUserInputActivity() {
        local.inputActivityGeneration &+= 1
        if local.pendingAppSearchName != nil {
            clearPendingAppSearchState(status: nil)
        }
    }

    private func clearPendingAppSearchAndTask(reason: String? = nil) {
        local.appLaunchTask?.cancel()
        local.appLaunchTask = nil
        local.appLaunchGeneration &+= 1
        clearPendingAppSearchState(status: reason)
    }

    func invalidateLiveAppsSession(sendRemoteRevoke: Bool = true) {
        LiveAppsCompanionClientRegistry.shared.invalidateSession(for: self, sendRemoteRevoke: sendRemoteRevoke)
    }

    func invalidatePendingAppSearch(reason: String? = nil) {
        clearPendingAppSearchAndTask(reason: reason)
        invalidateLiveAppsSession()
    }

    func beginRemoteAppSearch(
        named rawName: String,
        openDelayMs: Int = PortraitDeckTile.defaultOpenDelayMs
    ) {
        let startSnapshot = currentAppLauncherSnapshot()
        guard case .success(let name) = SafeAppLauncherGate.sanitizeQuery(rawName),
              SafeAppLauncherGate.validateStart(name: rawName, snapshot: startSnapshot) == nil,
              let sessionObject = session.map({ $0 as AnyObject }),
              let sessionToken = startSnapshot.sessionToken
        else {
            clearPendingAppSearchAndTask(reason: nil)
            return
        }

        guard canSendLauncherQueryDirectly(name) else {
            clearPendingAppSearchAndTask(reason: String(localized: "Switch Mac input source to English to search"))
            return
        }

        local.appLaunchTask?.cancel()
        cancelRemoteSwitcherChordIfActive()
        local.appLaunchGeneration &+= 1
        let generation = local.appLaunchGeneration
        clearPendingAppSearchState(status: nil)

        let hostKey = startSnapshot.hostKey
        let openDelay = UInt64(PortraitDeckTile.clampedOpenDelay(openDelayMs)) * 1_000_000
        let isPC = info.platform == .pc

        if isPC {
            typeKey(.command)
        } else {
            typeKey(.space, modifiers: [.command])
        }

        let gate = SafeAppLauncherGate(
            hostKey: hostKey,
            sessionToken: sessionToken,
            launchGeneration: generation,
            inputActivityGeneration: local.inputActivityGeneration
        )

        local.appLaunchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.local.appLaunchGeneration == generation {
                    self.local.appLaunchTask = nil
                }
            }

            do {
                try await Task.sleep(nanoseconds: openDelay)
            } catch {
                return
            }

            let continuationSnapshot = self.currentAppLauncherSnapshot()
            guard gate.validateContinuation(
                snapshot: continuationSnapshot,
                isCancelled: Task.isCancelled
            ) == nil else {
                if self.local.appLaunchGeneration == generation {
                    self.clearPendingAppSearchState(status: nil)
                }
                return
            }

            guard !self.pastingClipboard, self.local.deferredInputsAfterPaste.isEmpty else {
                if self.local.appLaunchGeneration == generation {
                    self.clearPendingAppSearchState(status: nil)
                }
                return
            }

            guard self.canSendLauncherQueryDirectly(name) else {
                if self.local.appLaunchGeneration == generation {
                    self.clearPendingAppSearchState(
                        status: String(localized: "Switch Mac input source to English to search")
                    )
                }
                return
            }

            let sent = self.sendLauncherQuery(name)
            guard sent else {
                if self.local.appLaunchGeneration == generation {
                    self.clearPendingAppSearchState(status: String(localized: "Search failed"))
                }
                return
            }

            guard self.local.appLaunchGeneration == generation,
                  !self.pastingClipboard,
                  self.local.deferredInputsAfterPaste.isEmpty,
                  gate.validateContinuation(
                      snapshot: self.currentAppLauncherSnapshot(),
                      isCancelled: Task.isCancelled,
                      requireInputUnchanged: true
                  ) == nil
            else {
                if self.local.appLaunchGeneration == generation {
                    self.clearPendingAppSearchState(status: nil)
                }
                return
            }

            self.local.pendingAppSearchName = name
            self.local.pendingAppSearchGeneration = generation
            self.local.pendingAppSearchSession = sessionObject
            self.local.pendingAppSearchHostKey = hostKey
            self.local.pendingAppSearchInputGeneration = self.local.inputActivityGeneration
            self.local.pendingAppSearchStatus = nil
        }
    }

    func confirmPendingRemoteAppSearch() {
        let rejection = validatePendingAppSearchConfirmation()
        clearPendingAppSearchAndTask(reason: nil)
        guard rejection == nil else { return }
        typeKey(.returnKey)
    }

    func cancelPendingRemoteAppSearch(dismissRemoteLauncher: Bool = true) {
        let canDismiss: Bool
        if dismissRemoteLauncher {
            canDismiss = validatePendingAppSearchConfirmation() == nil
        } else {
            canDismiss = false
        }
        clearPendingAppSearchAndTask(reason: nil)
        if canDismiss {
            typeKey(.escape)
        }
    }

    func openRemoteApp(
        named rawName: String,
        openDelayMs: Int = PortraitDeckTile.defaultOpenDelayMs,
        submitDelayMs: Int = PortraitDeckTile.defaultSubmitDelayMs
    ) {
        _ = submitDelayMs
        beginRemoteAppSearch(named: rawName, openDelayMs: openDelayMs)
    }

    // MARK: - Native Remote Cmd+Tab / Alt+Tab Interactive Switcher Chord

    private func scheduleRemoteAppSwitcherTimeout(generation: UInt64) {
        local.remoteSwitcherTimeoutTask?.cancel()
        let timeoutNanoseconds = UInt64(RemoteAppSwitcherGate.maxIdleTimeoutSeconds * 1_000_000_000)
        local.remoteSwitcherTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.local.isRemoteSwitcherChordActive,
                  self.local.remoteSwitcherGeneration == generation
            else { return }
            self.cancelRemoteAppSwitcher()
        }
    }

    func beginOrStepRemoteAppSwitcher(backward: Bool = false) {
        clearPendingAppSearchAndTask()

        let modifier: ModifierKey = info.platform == .pc ? .option : .command
        let snapshot = currentRemoteAppSwitcherSnapshot(targetModifier: modifier)

        if !local.isRemoteSwitcherChordActive {
            guard RemoteAppSwitcherGate.canAcquire(snapshot: snapshot) == nil,
                  let sessionObject = session.map({ $0 as AnyObject })
            else {
                return
            }
            guard acquireSyntheticSwitcherModifier(modifier) else {
                return
            }
            local.remoteSwitcherGeneration &+= 1
            local.remoteSwitcherLeaseGeneration = local.remoteSwitcherGeneration
            local.remoteSwitcherSession = sessionObject
            local.remoteSwitcherHostKey = snapshot.hostKey
            local.isRemoteSwitcherChordActive = true
        } else {
            guard let lease = currentRemoteAppSwitcherLease(),
                  lease.modifier == modifier,
                  RemoteAppSwitcherGate.validateLease(lease: lease, snapshot: snapshot) == nil
            else {
                cancelRemoteAppSwitcher()
                return
            }
        }

        let generation = local.remoteSwitcherGeneration
        sendSyntheticSwitcherKey(.tab, shift: backward)
        scheduleRemoteAppSwitcherTimeout(generation: generation)
    }

    func confirmRemoteAppSwitcher() {
        guard local.isRemoteSwitcherChordActive
                || local.remoteSwitcherOwnsSyntheticKey
                || local.remoteSwitcherTimeoutTask != nil
                || local.remoteSwitcherSession != nil
                || local.remoteSwitcherHostKey != nil
        else { return }
        local.remoteSwitcherTimeoutTask?.cancel()
        local.remoteSwitcherTimeoutTask = nil
        local.remoteSwitcherGeneration &+= 1
        local.remoteSwitcherLeaseGeneration = 0
        local.isRemoteSwitcherChordActive = false
        local.remoteSwitcherHostKey = nil
        local.remoteSwitcherSession = nil
        releaseSyntheticSwitcherModifier()
    }

    func cancelRemoteAppSwitcher() {
        guard local.isRemoteSwitcherChordActive
                || local.remoteSwitcherOwnsSyntheticKey
                || local.remoteSwitcherTimeoutTask != nil
                || local.remoteSwitcherSession != nil
                || local.remoteSwitcherHostKey != nil
        else { return }

        let canDismissWithEscape: Bool
        if let lease = currentRemoteAppSwitcherLease() {
            let snapshot = currentRemoteAppSwitcherSnapshot(targetModifier: lease.modifier)
            canDismissWithEscape = RemoteAppSwitcherGate.validateLease(
                lease: lease,
                snapshot: snapshot
            ) == nil
        } else {
            canDismissWithEscape = false
        }

        local.remoteSwitcherTimeoutTask?.cancel()
        local.remoteSwitcherTimeoutTask = nil
        local.remoteSwitcherGeneration &+= 1
        local.remoteSwitcherLeaseGeneration = 0

        if canDismissWithEscape {
            sendSyntheticSwitcherKey(.escape, shift: false)
        }

        releaseSyntheticSwitcherModifier()
        local.isRemoteSwitcherChordActive = false
        local.remoteSwitcherHostKey = nil
        local.remoteSwitcherSession = nil
    }

    func cancelRemoteSwitcherChordIfActive() {
        guard local.isRemoteSwitcherChordActive || local.remoteSwitcherOwnsSyntheticKey else { return }
        cancelRemoteAppSwitcher()
    }

    func releaseRemoteAppSwitcherChordIfNeeded() {
        cancelRemoteAppSwitcher()
    }
}
