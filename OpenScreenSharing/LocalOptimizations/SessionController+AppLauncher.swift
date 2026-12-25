import Foundation

nonisolated struct SafeAppLauncherSnapshot: Equatable, Sendable {
    var isConnected: Bool
    var isControlling: Bool
    var isSecureInput: Bool
    var isSceneInBackground: Bool
    var isScreenVisible: Bool
    var isRemoteScreenLocked: Bool
    var hasSession: Bool
    var hostKey: String
    var sessionToken: ObjectIdentifier?
    var launchGeneration: UInt64
    var inputActivityGeneration: UInt64
}

nonisolated struct SafeAppLauncherGate: Equatable, Sendable {
    enum RejectionReason: String, Equatable, Sendable {
        case emptyQuery
        case disconnected
        case notControlling
        case secureInput
        case sceneInBackground
        case screenNotVisible
        case remoteScreenLocked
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

    static func validateStart(
        name: String,
        snapshot: SafeAppLauncherSnapshot
    ) -> RejectionReason? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .emptyQuery }
        guard snapshot.isConnected else { return .disconnected }
        guard snapshot.isControlling else { return .notControlling }
        guard !snapshot.isSecureInput else { return .secureInput }
        guard !snapshot.isSceneInBackground else { return .sceneInBackground }
        guard snapshot.isScreenVisible else { return .screenNotVisible }
        guard !snapshot.isRemoteScreenLocked else { return .remoteScreenLocked }
        guard snapshot.hasSession, snapshot.sessionToken != nil else { return .missingSession }
        return nil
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
        guard snapshot.isConnected else { return .disconnected }
        guard snapshot.isControlling else { return .notControlling }
        guard !snapshot.isSecureInput else { return .secureInput }
        guard !snapshot.isSceneInBackground else { return .sceneInBackground }
        guard snapshot.isScreenVisible else { return .screenNotVisible }
        guard !snapshot.isRemoteScreenLocked else { return .remoteScreenLocked }
        guard snapshot.hasSession, let currentToken = snapshot.sessionToken else { return .missingSession }
        guard currentToken == sessionToken else { return .sessionChanged }
        guard snapshot.hostKey == hostKey else { return .hostChanged }
        return nil
    }

    static func validateConfirmation(
        pendingName: String?,
        pendingGeneration: UInt64,
        pendingSessionToken: ObjectIdentifier?,
        snapshot: SafeAppLauncherSnapshot
    ) -> RejectionReason? {
        guard let pendingName, !pendingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .missingPendingSearch
        }
        guard pendingGeneration == snapshot.launchGeneration else { return .staleGeneration }
        guard snapshot.isConnected else { return .disconnected }
        guard snapshot.isControlling else { return .notControlling }
        guard !snapshot.isSecureInput else { return .secureInput }
        guard !snapshot.isSceneInBackground else { return .sceneInBackground }
        guard snapshot.isScreenVisible else { return .screenNotVisible }
        guard !snapshot.isRemoteScreenLocked else { return .remoteScreenLocked }
        guard snapshot.hasSession, let currentToken = snapshot.sessionToken else { return .missingSession }
        guard let pendingSessionToken, pendingSessionToken == currentToken else { return .sessionChanged }
        return nil
    }
}

extension SessionController {
    private var currentAppLauncherHostKey: String {
        "\(activeAddress.host.lowercased()):\(activeAddress.port)"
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
            hasSession: sessionObject != nil,
            hostKey: currentAppLauncherHostKey,
            sessionToken: sessionObject.map(ObjectIdentifier.init),
            launchGeneration: local.appLaunchGeneration,
            inputActivityGeneration: local.inputActivityGeneration
        )
    }

    private func clearPendingAppSearchState(status: String? = nil) {
        local.pendingAppSearchName = nil
        local.pendingAppSearchGeneration = 0
        local.pendingAppSearchSession = nil
        local.pendingAppSearchStatus = status
    }

    func noteUserInputActivity() {
        local.inputActivityGeneration &+= 1
    }

    func invalidatePendingAppSearch(reason: String? = nil) {
        local.appLaunchTask?.cancel()
        local.appLaunchTask = nil
        local.appLaunchGeneration &+= 1
        clearPendingAppSearchState(status: reason)
    }

    func beginRemoteAppSearch(
        named rawName: String,
        openDelayMs: Int = PortraitDeckTile.defaultOpenDelayMs
    ) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let startSnapshot = currentAppLauncherSnapshot()
        guard SafeAppLauncherGate.validateStart(name: name, snapshot: startSnapshot) == nil,
              let sessionObject = session.map({ $0 as AnyObject }),
              let sessionToken = startSnapshot.sessionToken
        else {
            invalidatePendingAppSearch(reason: nil)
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

            let sent = self.sendLauncherQuery(name)
            guard sent else {
                if self.local.appLaunchGeneration == generation {
                    self.clearPendingAppSearchState(status: String(localized: "Search failed"))
                }
                return
            }

            guard self.local.appLaunchGeneration == generation,
                  gate.validateContinuation(
                      snapshot: self.currentAppLauncherSnapshot(),
                      isCancelled: Task.isCancelled,
                      requireInputUnchanged: false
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
            self.local.pendingAppSearchStatus = nil
        }
    }

    func confirmPendingRemoteAppSearch() {
        let pendingName = local.pendingAppSearchName
        let pendingGeneration = local.pendingAppSearchGeneration
        let pendingToken = local.pendingAppSearchSession.map(ObjectIdentifier.init)
        let snapshot = currentAppLauncherSnapshot()
        let rejection = SafeAppLauncherGate.validateConfirmation(
            pendingName: pendingName,
            pendingGeneration: pendingGeneration,
            pendingSessionToken: pendingToken,
            snapshot: snapshot
        )
        local.appLaunchTask?.cancel()
        local.appLaunchTask = nil
        local.appLaunchGeneration &+= 1
        clearPendingAppSearchState(status: nil)
        guard rejection == nil else { return }
        typeKey(.returnKey)
    }

    func cancelPendingRemoteAppSearch(dismissRemoteLauncher: Bool = true) {
        let hadActiveSearch = local.pendingAppSearchName != nil || local.appLaunchTask != nil
        let canDismiss = dismissRemoteLauncher
            && hadActiveSearch
            && phase == .connected
            && isControlling
            && !secureInput
            && !sceneInBackground
            && screenVisible
            && !local.isRemoteScreenLocked
        invalidatePendingAppSearch(reason: nil)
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

    func beginOrStepRemoteAppSwitcher(backward: Bool = false) {
        guard phase == .connected,
              isControlling,
              !secureInput,
              !sceneInBackground,
              screenVisible,
              !local.isRemoteScreenLocked,
              session != nil
        else {
            releaseRemoteAppSwitcherChordIfNeeded()
            return
        }

        let modifier: ModifierKey = info.platform == .pc ? .option : .command
        if let activeModifier = local.remoteSwitcherChordModifier, activeModifier != modifier {
            releaseRemoteAppSwitcherChordIfNeeded()
        }

        if !local.isRemoteSwitcherChordActive {
            if !pressedModifiers.contains(modifier) {
                setModifier(modifier, pressed: true)
            }
            local.isRemoteSwitcherChordActive = true
            local.remoteSwitcherChordModifier = modifier
        }

        var stepModifiers: Set<ModifierKey> = [modifier]
        if backward {
            stepModifiers.insert(.shift)
        }
        typeKey(.tab, modifiers: stepModifiers)
    }

    func confirmRemoteAppSwitcher() {
        releaseRemoteAppSwitcherChordIfNeeded()
    }

    func cancelRemoteAppSwitcher() {
        guard local.isRemoteSwitcherChordActive else { return }
        let modifier = local.remoteSwitcherChordModifier
        if let modifier,
           phase == .connected,
           isControlling,
           !secureInput,
           !sceneInBackground,
           screenVisible
        {
            typeKey(.escape, modifiers: [modifier])
        }
        releaseRemoteAppSwitcherChordIfNeeded()
    }

    func cancelRemoteSwitcherChordIfActive() {
        guard local.isRemoteSwitcherChordActive else { return }
        cancelRemoteAppSwitcher()
    }

    func releaseRemoteAppSwitcherChordIfNeeded() {
        let modifier = local.remoteSwitcherChordModifier
        local.isRemoteSwitcherChordActive = false
        local.remoteSwitcherChordModifier = nil
        guard let modifier else { return }
        let isPhysicallyHeld = pressedKeys.values.contains { ModifierKey(keysym: $0.keysym) == modifier }
        if !isPhysicallyHeld && pressedModifiers.contains(modifier) {
            setModifier(modifier, pressed: false)
        }
    }
}
