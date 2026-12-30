import Foundation

// MARK: - Host Unreachable (Wake-on-LAN) Policy

nonisolated struct WOLAttemptFence: Equatable, Sendable {
    let attemptID: UInt64
    let sessionGeneration: UInt64
    let endpointKey: String

    func matches(
        currentAttemptID: UInt64,
        currentSessionGeneration: UInt64,
        currentEndpointKey: String,
        isCancelled: Bool
    ) -> Bool {
        !isCancelled
            && attemptID == currentAttemptID
            && sessionGeneration == currentSessionGeneration
            && !endpointKey.isEmpty
            && endpointKey == currentEndpointKey
    }
}

nonisolated enum WOLReadinessPolicy {
    /// Bounded same-endpoint readiness probe backoff (total 13.5s, within 15s absolute budget).
    static let retryBackoffSchedule: [TimeInterval] = [0.5, 1.0, 2.0, 2.0, 2.0, 2.0, 2.0, 2.0]
    static let maxTotalBudgetSeconds: TimeInterval = 15.0
    static let maxSingleProbeTimeoutSeconds: TimeInterval = 3.0

    static var totalTimeout: TimeInterval {
        retryBackoffSchedule.reduce(0, +)
    }

    enum FailureEligibility: Equatable, Sendable {
        case unreachable
        case hostNotFound
        case other
    }

    struct Input: Equatable, Sendable {
        var failure: FailureEligibility
        var configuredMAC: String?
        var host: String
        var isLocalNetworkQuality: Bool
        var isProxyTunnel: Bool
        var hasVerifiedOnLinkLANRoute: Bool

        init(
            failure: FailureEligibility,
            configuredMAC: String?,
            host: String,
            isLocalNetworkQuality: Bool,
            isProxyTunnel: Bool = false,
            hasVerifiedOnLinkLANRoute: Bool = false
        ) {
            self.failure = failure
            self.configuredMAC = configuredMAC
            self.host = host
            self.isLocalNetworkQuality = isLocalNetworkQuality
            self.isProxyTunnel = isProxyTunnel
            self.hasVerifiedOnLinkLANRoute = hasVerifiedOnLinkLANRoute
        }
    }

    enum Decision: Equatable, Sendable {
        case allowed(normalizedMAC: String, host: String)
        case disallowed(reason: String)
    }

    enum Outcome: Equatable, Sendable {
        case ready
        case timedOut
        case cancelled
        case failed(String)
        case disallowed(String)
    }

    static func parseMAC(_ raw: String) -> [UInt8]? {
        let stripped = raw.filter { !$0.isWhitespace && $0 != ":" && $0 != "-" && $0 != "." }
        guard stripped.count == 12, stripped.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        var index = stripped.startIndex
        for _ in 0 ..< 6 {
            let next = stripped.index(index, offsetBy: 2)
            guard let byte = UInt8(stripped[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        guard bytes.contains(where: { $0 != 0 }),
              bytes.contains(where: { $0 != 0xFF }),
              (bytes[0] & 0x01) == 0
        else { return nil }
        return bytes
    }

    static func normalizedMAC(_ raw: String) -> String? {
        guard let bytes = parseMAC(raw) else { return nil }
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func isValidMAC(_ raw: String?) -> Bool {
        guard let raw else { return false }
        return parseMAC(raw) != nil
    }

    static func isLANHost(_ rawHost: String) -> Bool {
        let host = sanitizeHost(rawHost)
        guard !host.isEmpty else { return false }
        if host == "localhost" || host.hasSuffix(".ts.net") || host.hasSuffix(".tailscale.net") {
            return false
        }
        if let octets = parseIPv4Octets(host) {
            return isPrivateLANIPv4(octets)
        }
        if host.contains(":") {
            return isPrivateLANIPv6(host)
        }
        return host.hasSuffix("._rfb._tcp.local")
            || host.hasSuffix(".local")
            || host.hasSuffix(".home.arpa")
            || host.hasSuffix(".lan")
            || host.hasSuffix(".internal")
    }

    static func evaluate(_ input: Input) -> Decision {
        switch input.failure {
        case .unreachable, .hostNotFound:
            break
        case .other:
            return .disallowed(reason: "Host failure is not eligible for Wake-on-LAN.")
        }

        guard let rawMAC = input.configuredMAC?.trimmingCharacters(in: .whitespacesAndNewlines),
              let mac = normalizedMAC(rawMAC)
        else {
            return .disallowed(reason: "No valid Wake-on-LAN MAC address is configured.")
        }

        guard !input.isProxyTunnel else {
            return .disallowed(reason: "Wake-on-LAN is unavailable over a proxy tunnel.")
        }

        guard input.hasVerifiedOnLinkLANRoute else {
            return .disallowed(reason: "Wake-on-LAN requires a verified on-link local network route.")
        }

        let host = sanitizeHost(input.host)
        guard !host.isEmpty else {
            return .disallowed(reason: "Target host is empty.")
        }

        if host == "localhost" || host.hasSuffix(".ts.net") || host.hasSuffix(".tailscale.net") {
            return .disallowed(reason: "Wake-on-LAN is only allowed on the local network.")
        }
        if let octets = parseIPv4Octets(host) {
            guard isPrivateLANIPv4(octets) else {
                return .disallowed(reason: "Wake-on-LAN is not allowed for non-LAN IPv4 addresses.")
            }
            return .allowed(normalizedMAC: mac, host: host)
        }
        if host.contains(":") {
            guard isPrivateLANIPv6(host) else {
                return .disallowed(reason: "Wake-on-LAN is not allowed for non-LAN IPv6 addresses.")
            }
            return .allowed(normalizedMAC: mac, host: host)
        }
        guard isLANHost(host) else {
            return .disallowed(reason: "Wake-on-LAN is only allowed on the local network.")
        }
        return .allowed(normalizedMAC: mac, host: host)
    }

    static func isAllowed(_ input: Input) -> Bool {
        if case .allowed = evaluate(input) { return true }
        return false
    }

    /// Sends exactly one Wake-on-LAN magic packet and performs bounded same-endpoint readiness probes
    /// under a monotonic absolute deadline and per-probe timeout cap.
    /// Zero credentials are sent during WOL or readiness polling.
    static func runReadinessLoop(
        input: Input,
        schedule: [TimeInterval] = retryBackoffSchedule,
        maxBudget: TimeInterval = maxTotalBudgetSeconds,
        perProbeTimeout: TimeInterval = maxSingleProbeTimeoutSeconds,
        now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        sendMagicPacket: @Sendable (_ normalizedMAC: String, _ host: String) async throws -> Void,
        probeReady: @escaping @Sendable () async -> Bool,
        runWithTimeout: (@Sendable (_ timeout: TimeInterval, _ operation: @escaping @Sendable () async -> Bool) async -> Bool?)? = nil,
        sleep: @Sendable (TimeInterval) async throws -> Void,
        onStatus: @Sendable (String) async -> Void = { _ in }
    ) async -> Outcome {
        let decision = evaluate(input)
        guard case .allowed(let mac, let host) = decision else {
            if case .disallowed(let reason) = decision {
                return .disallowed(reason)
            }
            return .disallowed("Wake-on-LAN is not allowed.")
        }
        if isCancelled() { return .cancelled }

        let deadline = now() + max(0, maxBudget)
        let cappedPerProbe = max(0, perProbeTimeout)
        if deadline - now() <= 0 {
            return .timedOut
        }

        await onStatus("Sending Wake-on-LAN…")
        if isCancelled() { return .cancelled }

        do {
            try await sendMagicPacket(mac, host)
        } catch {
            if isCancelled() { return .cancelled }
            return .failed(error.localizedDescription)
        }
        if isCancelled() { return .cancelled }

        let totalAttempts = schedule.count
        for (index, delay) in schedule.enumerated() {
            if isCancelled() { return .cancelled }
            let remainingBeforeSleep = deadline - now()
            guard remainingBeforeSleep > 0 else {
                return .timedOut
            }
            await onStatus("Waiting for Mac to wake… (\(index + 1)/\(totalAttempts))")
            if isCancelled() { return .cancelled }

            let clampedDelay = min(max(0, delay), deadline - now())
            if clampedDelay > 0 {
                do {
                    try await sleep(clampedDelay)
                } catch {
                    return .cancelled
                }
            }
            if isCancelled() { return .cancelled }

            let remainingBeforeProbe = deadline - now()
            guard remainingBeforeProbe > 0 else {
                return .timedOut
            }
            let probeTimeout = min(cappedPerProbe, remainingBeforeProbe)
            guard probeTimeout > 0 else {
                return .timedOut
            }

            let probeResult: Bool?
            if let runWithTimeout {
                probeResult = await runWithTimeout(probeTimeout, probeReady)
            } else {
                probeResult = await defaultRunWithTimeout(timeout: probeTimeout, operation: probeReady)
            }
            if isCancelled() { return .cancelled }
            if deadline - now() <= 0 {
                return .timedOut
            }
            if probeResult == true {
                return .ready
            }
        }
        return .timedOut
    }

    private static func defaultRunWithTimeout(
        timeout: TimeInterval,
        operation: @escaping @Sendable () async -> Bool
    ) async -> Bool? {
        guard timeout > 0 else { return nil }
        let nanoseconds = UInt64(min(timeout, 60.0) * 1_000_000_000)
        return await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    return nil
                }
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func sanitizeHost(_ rawHost: String) -> String {
        var trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        while trimmed.hasSuffix(".") {
            trimmed.removeLast()
        }
        if let zoneIndex = trimmed.firstIndex(of: "%") {
            trimmed = String(trimmed[..<zoneIndex])
        }
        return trimmed
    }

    private static func parseIPv4Octets(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = UInt8(part)
            else { return nil }
            octets.append(value)
        }
        return octets
    }

    private static func isPrivateLANIPv4(_ octets: [UInt8]) -> Bool {
        guard octets.count == 4 else { return false }
        let a = octets[0]
        let b = octets[1]
        if a == 10 { return true }
        if a == 172 && (16 ... 31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        return false
    }

    private static func isPrivateLANIPv6(_ host: String) -> Bool {
        // Parse IPv6 without Network framework so unit tests stay completely portable.
        if host == "::1" || host == "::" { return false }
        if let lastColon = host.lastIndex(of: ":") {
            let tail = String(host[host.index(after: lastColon)...])
            if let octets = parseIPv4Octets(tail) {
                let prefix = String(host[..<lastColon]).lowercased()
                if prefix == "::ffff" || prefix == "0:0:0:0:0:ffff" {
                    return isPrivateLANIPv4(octets)
                }
            }
        }
        let lowered = host.lowercased()
        if lowered.hasPrefix("fd7a:115c:a1e0:") { return false } // Tailscale ULA
        let firstHextetString = lowered.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        guard !firstHextetString.isEmpty, let firstHextet = UInt16(firstHextetString, radix: 16) else {
            return false
        }
        // Link-local fe80::/10 or ULA fc00::/7 (excluding Tailscale above).
        return (firstHextet & 0xFFC0) == 0xFE80 || (firstHextet & 0xFE00) == 0xFC00
    }
}

// MARK: - Connected Display Sleep & Biometric Unlock State Machine

nonisolated enum AuthProvenance: Equatable, Sendable {
    case automatic
    case explicitManual
}

nonisolated enum RemoteLockKnowledge: Equatable, Sendable {
    case unknown
    case unlocked
    case locked(epoch: UInt64)

    var lockedEpoch: UInt64? {
        if case .locked(let epoch) = self { return epoch }
        return nil
    }

    var isLocked: Bool {
        if case .locked = self { return true }
        return false
    }
}

nonisolated enum WakeUnlockPhase: Equatable, Sendable {
    case idle
    case waitingForSecureLoginReady(epoch: UInt64, wakeSent: Bool)
    case authenticatingBiometrics(epoch: UInt64, leaseID: UInt64)
    case passwordSubmitted(epoch: UInt64)
    case unlockedConfirmed(epoch: UInt64)
    case failed(reason: String, epoch: UInt64?)
}

nonisolated struct WakeUnlockContext: Equatable, Sendable {
    var isTrustedAppleSession: Bool
    var isConnected: Bool
    var isControlling: Bool
    var isVisible: Bool
    var hostIdentity: String
    var sessionID: UInt64
    var sessionGeneration: UInt64
    var lockKnowledge: RemoteLockKnowledge
    var hasFreshDisplayedFrame: Bool
    var secureInput: Bool
    var hasCompetingPrompt: Bool
    var hasUnlockPassword: Bool
    var credentialRevision: UInt64
    var biometricUnlockEnabled: Bool
    var biometricAutoUnlockEnabled: Bool
    var biometricHardwareAvailable: Bool

    init(
        isTrustedAppleSession: Bool = false,
        isConnected: Bool = false,
        isControlling: Bool = false,
        isVisible: Bool = false,
        hostIdentity: String = "",
        sessionID: UInt64 = 0,
        sessionGeneration: UInt64 = 0,
        lockKnowledge: RemoteLockKnowledge = .unknown,
        hasFreshDisplayedFrame: Bool = false,
        secureInput: Bool = false,
        hasCompetingPrompt: Bool = false,
        hasUnlockPassword: Bool = false,
        credentialRevision: UInt64 = 0,
        biometricUnlockEnabled: Bool = false,
        biometricAutoUnlockEnabled: Bool = false,
        biometricHardwareAvailable: Bool = false
    ) {
        self.isTrustedAppleSession = isTrustedAppleSession
        self.isConnected = isConnected
        self.isControlling = isControlling
        self.isVisible = isVisible
        self.hostIdentity = hostIdentity
        self.sessionID = sessionID
        self.sessionGeneration = sessionGeneration
        self.lockKnowledge = lockKnowledge
        self.hasFreshDisplayedFrame = hasFreshDisplayedFrame
        self.secureInput = secureInput
        self.hasCompetingPrompt = hasCompetingPrompt
        self.hasUnlockPassword = hasUnlockPassword
        self.credentialRevision = credentialRevision
        self.biometricUnlockEnabled = biometricUnlockEnabled
        self.biometricAutoUnlockEnabled = biometricAutoUnlockEnabled
        self.biometricHardwareAvailable = biometricHardwareAvailable
    }
}

nonisolated struct AuthLease: Equatable, Sendable {
    let epoch: UInt64
    let sessionID: UInt64
    let sessionGeneration: UInt64
    let hostIdentity: String
    let leaseID: UInt64
    let provenance: AuthProvenance
    let credentialRevision: UInt64

    init(
        epoch: UInt64,
        sessionID: UInt64,
        sessionGeneration: UInt64,
        hostIdentity: String,
        leaseID: UInt64,
        provenance: AuthProvenance = .automatic,
        credentialRevision: UInt64 = 0
    ) {
        self.epoch = epoch
        self.sessionID = sessionID
        self.sessionGeneration = sessionGeneration
        self.hostIdentity = hostIdentity
        self.leaseID = leaseID
        self.provenance = provenance
        self.credentialRevision = credentialRevision
    }
}

nonisolated enum WakeUnlockEffect: Equatable, Sendable {
    case sendDisplayWakeShift(epoch: UInt64)
    case startWakeWaitTimer(epoch: UInt64, timeout: TimeInterval)
    case cancelWakeWaitTimer
    case startAutoUnlockDebounce(epoch: UInt64, delay: TimeInterval)
    case cancelAutoUnlockDebounce
    case startBiometricAuth(lease: AuthLease, isAuto: Bool, delayBeforePrompt: TimeInterval)
    case cancelBiometricAuth(leaseID: UInt64)
    case startSecureExitDebounce(delay: TimeInterval)
    case cancelSecureExitDebounce
    case startUnlockConfirmTimer(epoch: UInt64, timeout: TimeInterval)
    case cancelUnlockConfirmTimer
    case setStatus(String?, autoClear: Bool)
    case openManualUnlockPasswordSheet
    case openNormalRemoteKeyboard
}

nonisolated enum WakeUnlockEvent: Equatable, Sendable {
    case contextUpdated(WakeUnlockContext)
    case settingsChanged(context: WakeUnlockContext)
    case credentialsChanged(context: WakeUnlockContext)
    case screenLockChanged(locked: Bool, context: WakeUnlockContext)
    case displayedFrameReceived(sessionGeneration: UInt64, lockEpoch: UInt64, context: WakeUnlockContext)
    case displayedStateReceived(clientInitiated: Bool, context: WakeUnlockContext)
    case displayedStateAndScreenLockReceived(clientInitiated: Bool, locked: Bool, context: WakeUnlockContext)
    case displaysSleepChanged(asleep: Bool, context: WakeUnlockContext)
    case secureInputChanged(Bool, context: WakeUnlockContext)
    case secureExitDebounceExpired(context: WakeUnlockContext)
    case visibilityChanged(visible: Bool, context: WakeUnlockContext)
    case modeChanged(isControlling: Bool, context: WakeUnlockContext)
    case competingPromptChanged(Bool, context: WakeUnlockContext)
    case sessionChanged(context: WakeUnlockContext)
    case autoUnlockDebounceExpired(epoch: UInt64, context: WakeUnlockContext)
    case wakeWaitTimeoutExpired(epoch: UInt64, context: WakeUnlockContext)
    case manualUnlockRequested(fromMenu: Bool, context: WakeUnlockContext)
    case manualFillStarted
    case userCancelled
    case bannerDismissed
    case biometricAuthSucceeded(leaseID: UInt64)
    case biometricAuthCancelled(leaseID: UInt64)
    case biometricAuthFailed(leaseID: UInt64, message: String)
    case secretReadFailed(leaseID: UInt64, message: String)
    case passwordSubmitted(leaseID: UInt64)
    case passwordSendFailed(leaseID: UInt64, message: String)
    case unlockConfirmTimeoutExpired(epoch: UInt64)
    case disconnectOrTeardown
}

nonisolated enum WakeUnlockMissingGate: String, Equatable, CaseIterable, Sendable {
    case disconnected
    case observeOnly
    case biometricUnlockDisabled
    case biometricHardwareUnavailable
    case notVisible
    case competingPrompt
    case untrustedPeer
    case alreadySubmitted
    case lockStateUnconfirmed
    case awaitingFreshPostLockFrame
    case passwordFieldNotReady
    case legacyPasswordNeedsLink
    case noBoundPassword

    var userMessage: String {
        switch self {
        case .disconnected:
            return String(localized: "Not connected to Mac. Reconnect and try again.")
        case .observeOnly:
            return String(localized: "Switch from Observe to Control mode to unlock this Mac.")
        case .biometricUnlockDisabled:
            return String(localized: "Biometric Unlock is turned off in Settings.")
        case .biometricHardwareUnavailable:
            return String(localized: "Biometric authentication is unavailable on this device.")
        case .notVisible:
            return String(localized: "Bring the session window to the front to unlock this Mac.")
        case .competingPrompt:
            return String(localized: "Dismiss the active prompt and try Unlock again.")
        case .untrustedPeer:
            return String(localized: "Host identity is not verified and pinned. Use the keyboard to unlock.")
        case .alreadySubmitted:
            return String(localized: "Password already submitted — waiting for unlock…")
        case .lockStateUnconfirmed:
            return String(localized: "Mac did not report a locked screen. Wake the Mac, focus the password field, or type directly with the keyboard.")
        case .awaitingFreshPostLockFrame:
            return String(localized: "Waiting for a fresh lock screen image from the Mac. Try waking the display or type with the keyboard.")
        case .passwordFieldNotReady:
            return String(localized: "Password field is not active on the Mac yet. Click the password field or type directly with the keyboard.")
        case .legacyPasswordNeedsLink:
            return String(localized: "An older saved password needs one-time confirmation for this host and account.")
        case .noBoundPassword:
            return String(localized: "No saved unlock password for this host and account.")
        }
    }

    /// Evaluates all currently unsatisfied biometric unlock prerequisites in deterministic order.
    /// Pure read-only check: never touches Keychain secrets or grants authorization.
    static func missingGates(
        context: WakeUnlockContext,
        lockKnowledge: RemoteLockKnowledge,
        displayedFrameConfirmedEpoch: UInt64?,
        secureInputConfirmedEpoch: UInt64?,
        isPasswordSubmitted: Bool = false,
        hasMigratableLegacyPassword: Bool = false
    ) -> [WakeUnlockMissingGate] {
        var missing: [WakeUnlockMissingGate] = []
        if !context.isConnected {
            missing.append(.disconnected)
        }
        if !context.isControlling {
            missing.append(.observeOnly)
        }
        if !context.biometricUnlockEnabled {
            missing.append(.biometricUnlockDisabled)
        }
        if !context.biometricHardwareAvailable {
            missing.append(.biometricHardwareUnavailable)
        }
        if !context.isVisible {
            missing.append(.notVisible)
        }
        if context.hasCompetingPrompt {
            missing.append(.competingPrompt)
        }
        if !context.isTrustedAppleSession {
            missing.append(.untrustedPeer)
        }
        if isPasswordSubmitted {
            missing.append(.alreadySubmitted)
        }
        if case .locked(let epoch) = lockKnowledge {
            if displayedFrameConfirmedEpoch != epoch || !context.hasFreshDisplayedFrame {
                missing.append(.awaitingFreshPostLockFrame)
            }
            if !context.secureInput || secureInputConfirmedEpoch != epoch {
                missing.append(.passwordFieldNotReady)
            }
        } else {
            missing.append(.lockStateUnconfirmed)
        }
        if !context.hasUnlockPassword {
            if hasMigratableLegacyPassword {
                missing.append(.legacyPasswordNeedsLink)
            } else {
                missing.append(.noBoundPassword)
            }
        }
        return missing
    }

    static func primary(
        context: WakeUnlockContext,
        lockKnowledge: RemoteLockKnowledge,
        displayedFrameConfirmedEpoch: UInt64?,
        secureInputConfirmedEpoch: UInt64?,
        isPasswordSubmitted: Bool = false,
        hasMigratableLegacyPassword: Bool = false
    ) -> WakeUnlockMissingGate? {
        missingGates(
            context: context,
            lockKnowledge: lockKnowledge,
            displayedFrameConfirmedEpoch: displayedFrameConfirmedEpoch,
            secureInputConfirmedEpoch: secureInputConfirmedEpoch,
            isPasswordSubmitted: isPasswordSubmitted,
            hasMigratableLegacyPassword: hasMigratableLegacyPassword
        ).first
    }
}

nonisolated struct WakeUnlockStateMachine: Sendable {
    static let displayWakeWaitTimeout: TimeInterval = 10.0
    static let awakeNoSecureInputSettleTimeout: TimeInterval = 1.0
    static let asleepWakeSettleTimeout: TimeInterval = 4.0
    static let autoUnlockDebounceDelay: TimeInterval = 0.45
    static let secureExitDebounceDelay: TimeInterval = 0.15
    static let unlockConfirmationTimeout: TimeInterval = 8.0

    static let statusWakingDisplay = "Waking display…"
    static let statusPasswordSubmitted = "Password submitted — waiting for unlock…"
    static let statusUnlockNotConfirmed = "Password submitted (unlock not confirmed)"
    static let statusWakeTimedOut = "Display did not show login prompt."
    static let statusLockScreenClosed = "Lock screen closed before unlock completed."
    static let statusManualKeyboardOpened = "Lock state is not confirmed. Remote keyboard opened — tap the password field and type directly."

    private(set) var lockEpoch: UInt64 = 0
    private(set) var lockKnowledge: RemoteLockKnowledge = .unknown
    private(set) var displaysAsleep = false
    private var lastSecureInput = false
    private(set) var secureInputConfirmedEpoch: UInt64?
    private(set) var displayedFrameConfirmedEpoch: UInt64?
    private var unknownSessionSecureInputGeneration: UInt64?
    private var hasObservedDisplayedStateInSession = false
    private(set) var phase: WakeUnlockPhase = .idle
    private(set) var activeLease: AuthLease?
    private(set) var statusMessage: String?
    private(set) var isBannerDismissed = false
    private(set) var pendingWakeForEpoch: UInt64?
    private(set) var wakeSentEpochs: Set<UInt64> = []
    private(set) var wakeSettleCompletedEpochs: Set<UInt64> = []
    private(set) var authAttemptedEpochs: Set<UInt64> = []
    private(set) var autoAttemptedEpochs: Set<UInt64> = []
    private(set) var nextLeaseID: UInt64 = 0
    private var scheduledAutoEpoch: UInt64?
    private var pendingSecureExit = false
    private var isManualWakeWait = false
    private var initialSleepWakeSentInSession = false
    private(set) var manualWakeRetryCountByEpoch: [UInt64: Int] = [:]

    init() {}

    var isPasswordSubmitted: Bool {
        if case .passwordSubmitted = phase { return true }
        return false
    }

    var isUnlockConfirmed: Bool {
        if case .unlockedConfirmed = phase { return true }
        return false
    }

    var isWaitingForWake: Bool {
        if case .waitingForSecureLoginReady = phase { return true }
        return false
    }

    var isAuthenticating: Bool {
        if case .authenticatingBiometrics = phase { return true }
        return false
    }

    // MARK: - Pre-Prompt, Pre-Read & Pre-Send Re-validation Gates

    func missingGates(
        context: WakeUnlockContext,
        hasMigratableLegacyPassword: Bool = false
    ) -> [WakeUnlockMissingGate] {
        WakeUnlockMissingGate.missingGates(
            context: context,
            lockKnowledge: lockKnowledge,
            displayedFrameConfirmedEpoch: displayedFrameConfirmedEpoch,
            secureInputConfirmedEpoch: secureInputConfirmedEpoch,
            isPasswordSubmitted: isPasswordSubmitted,
            hasMigratableLegacyPassword: hasMigratableLegacyPassword
        )
    }

    func primaryMissingGate(
        context: WakeUnlockContext,
        hasMigratableLegacyPassword: Bool = false
    ) -> WakeUnlockMissingGate? {
        missingGates(
            context: context,
            hasMigratableLegacyPassword: hasMigratableLegacyPassword
        ).first
    }

    func sanitizedDiagnosticFields(
        context: WakeUnlockContext,
        hasMigratableLegacyPassword: Bool = false
    ) -> [String: String] {
        let missing = missingGates(
            context: context,
            hasMigratableLegacyPassword: hasMigratableLegacyPassword
        )
        let lockStateLabel: String
        switch lockKnowledge {
        case .unknown: lockStateLabel = "unknown"
        case .unlocked: lockStateLabel = "unlocked"
        case .locked: lockStateLabel = "locked"
        }
        let lockedEpoch = lockKnowledge.lockedEpoch
        let freshFrameConfirmed = lockedEpoch != nil
            && displayedFrameConfirmedEpoch == lockedEpoch
            && context.hasFreshDisplayedFrame
        let secureEpochConfirmed = lockedEpoch != nil
            && secureInputConfirmedEpoch == lockedEpoch
        return [
            "trusted": context.isTrustedAppleSession ? "true" : "false",
            "connected": context.isConnected ? "true" : "false",
            "controlling": context.isControlling ? "true" : "false",
            "visible": context.isVisible ? "true" : "false",
            "competingPrompt": context.hasCompetingPrompt ? "true" : "false",
            "lockState": lockStateLabel,
            "lockEpoch": lockedEpoch.map(String.init) ?? "none",
            "freshFrame": freshFrameConfirmed ? "true" : "false",
            "secureInput": context.secureInput ? "true" : "false",
            "secureEpochMatch": secureEpochConfirmed ? "true" : "false",
            "hasBoundCredential": context.hasUnlockPassword ? "true" : "false",
            "legacyNeedsLink": hasMigratableLegacyPassword ? "true" : "false",
            "bioEnabled": context.biometricUnlockEnabled ? "true" : "false",
            "bioAvailable": context.biometricHardwareAvailable ? "true" : "false",
            "missingGates": missing.map(\.rawValue).joined(separator: ","),
        ]
    }

    private func wakeTimeoutMessage(for context: WakeUnlockContext) -> String {
        let missing = missingGates(context: context)
        let missingFrame = missing.contains(.awaitingFreshPostLockFrame)
        let missingSecure = missing.contains(.passwordFieldNotReady)
        if missingFrame && missingSecure {
            return String(localized: "Timed out waiting for a fresh lock screen image and password field. Wake the Mac, click the password field, or type directly with the keyboard.")
        }
        if missingFrame {
            return WakeUnlockMissingGate.awaitingFreshPostLockFrame.userMessage
        }
        if missingSecure {
            return WakeUnlockMissingGate.passwordFieldNotReady.userMessage
        }
        if missing.contains(.lockStateUnconfirmed) {
            return WakeUnlockMissingGate.lockStateUnconfirmed.userMessage
        }
        return Self.statusWakeTimedOut
    }

    private func isWakeSettled(for epoch: UInt64) -> Bool {
        wakeSentEpochs.contains(epoch) && wakeSettleCompletedEpochs.contains(epoch)
    }

    private func isSecureInputSatisfiedOrSettled(for epoch: UInt64, context: WakeUnlockContext) -> Bool {
        if context.secureInput && secureInputConfirmedEpoch == epoch {
            return true
        }
        return isWakeSettled(for: epoch)
    }

    func validationFailureReason(for lease: AuthLease, context: WakeUnlockContext) -> String? {
        guard activeLease == lease else { return "lease_mismatch" }
        guard context.biometricUnlockEnabled else { return "biometric_disabled" }
        if lease.provenance == .automatic {
            guard context.biometricAutoUnlockEnabled else { return "auto_unlock_disabled" }
        }
        guard context.hasUnlockPassword else { return "missing_password" }
        guard context.credentialRevision == lease.credentialRevision else { return "credential_revision_changed" }
        guard context.isTrustedAppleSession else { return "untrusted_session" }
        guard context.isConnected && context.isControlling else { return "not_controlling" }
        guard context.isVisible else { return "not_visible" }
        guard !context.hasCompetingPrompt else { return "competing_prompt" }
        guard context.hostIdentity == lease.hostIdentity else { return "host_changed" }
        guard context.sessionID == lease.sessionID else { return "session_changed" }
        guard context.sessionGeneration == lease.sessionGeneration else { return "generation_changed" }
        guard lockKnowledge == .locked(epoch: lease.epoch),
              context.lockKnowledge == .locked(epoch: lease.epoch)
        else { return "not_positively_locked" }
        // Once a fresh displayed frame is confirmed for this lockEpoch, do not abort an active
        // AuthLease mid-Face-ID prompt merely because a virtual display resize transiently cleared
        // `context.hasFreshDisplayedFrame` while `lockKnowledge == .locked(lease.epoch)` holds.
        guard displayedFrameConfirmedEpoch == lease.epoch else { return "stale_display_frame" }
        if !isWakeSettled(for: lease.epoch) {
            guard secureInputConfirmedEpoch == lease.epoch else { return "secure_input_epoch_unconfirmed" }
            guard context.secureInput else { return "secure_input_lost" }
        }
        return nil
    }

    func canBeginBiometricPrompt(for lease: AuthLease, context: WakeUnlockContext) -> Bool {
        validationFailureReason(for: lease, context: context) == nil
    }

    func canReadSecret(for lease: AuthLease, context: WakeUnlockContext) -> Bool {
        validationFailureReason(for: lease, context: context) == nil
    }

    func canSubmitSecret(for lease: AuthLease, context: WakeUnlockContext) -> Bool {
        validationFailureReason(for: lease, context: context) == nil
    }

    func shouldShowBanner(context: WakeUnlockContext) -> Bool {
        guard context.biometricUnlockEnabled,
              context.biometricHardwareAvailable,
              context.isConnected,
              context.isControlling,
              !isBannerDismissed
        else { return false }
        if lockKnowledge.isLocked { return true }
        if context.secureInput { return true }
        if case .waitingForSecureLoginReady = phase { return true }
        if case .passwordSubmitted = phase { return true }
        return false
    }

    // MARK: - State Machine Transitions

    mutating func handle(_ event: WakeUnlockEvent) -> [WakeUnlockEffect] {
        var effects: [WakeUnlockEffect] = []

        switch event {
        case .contextUpdated(let rawContext):
            confirmCurrentFrameIfLocked(rawContext: rawContext)
            let context = aligned(rawContext)
            if invalidateIfNeeded(context: context, effects: &effects) {
                return effects
            }
            evaluateAutoFlow(context: context, effects: &effects)

        case .settingsChanged(let rawContext):
            confirmCurrentFrameIfLocked(rawContext: rawContext)
            let context = aligned(rawContext)
            if invalidateIfSettingsOrCredentialsRevoked(context: context, effects: &effects) {
                return effects
            }
            if !invalidateIfNeeded(context: context, effects: &effects) {
                evaluateAutoFlow(context: context, effects: &effects)
            }

        case .credentialsChanged(let rawContext):
            confirmCurrentFrameIfLocked(rawContext: rawContext)
            let context = aligned(rawContext)
            if invalidateIfSettingsOrCredentialsRevoked(context: context, effects: &effects) {
                return effects
            }
            if !invalidateIfNeeded(context: context, effects: &effects) {
                evaluateAutoFlow(context: context, effects: &effects)
            }

        case .screenLockChanged(let locked, let rawContext):
            applyScreenLockChanged(
                locked: locked,
                markDisplayStateObserved: false,
                rawContext: rawContext,
                effects: &effects
            )

        case .displayedFrameReceived(let sessionGeneration, let lockEpoch, let rawContext):
            guard sessionGeneration > 0,
                  sessionGeneration == rawContext.sessionGeneration,
                  lockKnowledge == .locked(epoch: lockEpoch)
            else {
                return []
            }
            displayedFrameConfirmedEpoch = lockEpoch
            var context = aligned(rawContext)
            context.hasFreshDisplayedFrame = true
            if invalidateIfNeeded(context: context, effects: &effects) {
                return effects
            }
            if case .waitingForSecureLoginReady(let epoch, let wakeSent) = phase,
               epoch == lockEpoch,
               lockKnowledge == .locked(epoch: epoch),
               displayedFrameConfirmedEpoch == epoch,
               context.hasFreshDisplayedFrame,
               activeLease == nil
            {
                if isManualWakeWait {
                    let secureReady = secureInputConfirmedEpoch == epoch && context.secureInput
                    if (secureReady || (wakeSent && wakeSentEpochs.contains(epoch))),
                       context.biometricUnlockEnabled,
                       context.biometricHardwareAvailable,
                       context.hasUnlockPassword
                    {
                        if wakeSent && wakeSentEpochs.contains(epoch) {
                            wakeSettleCompletedEpochs.insert(epoch)
                        }
                        effects.append(.cancelWakeWaitTimer)
                        isManualWakeWait = false
                        phase = .idle
                        setStatus(nil, autoClear: false, effects: &effects)
                        authAttemptedEpochs.insert(epoch)
                        autoAttemptedEpochs.insert(epoch)
                        beginBiometricAuth(epoch: epoch, context: context, provenance: .explicitManual, delay: 0, effects: &effects)
                        return effects
                    }
                } else if wakeSent && wakeSentEpochs.contains(epoch) {
                    // Fresh post-wake frame arrived while waiting on wake/settle: promote immediately.
                    wakeSettleCompletedEpochs.insert(epoch)
                    effects.append(.cancelWakeWaitTimer)
                    phase = .idle
                    setStatus(nil, autoClear: false, effects: &effects)
                }
            }
            evaluateAutoFlow(context: context, effects: &effects)

        case .displayedStateReceived(let clientInitiated, let rawContext):
            guard !clientInitiated else { return [] }
            hasObservedDisplayedStateInSession = true
            unknownSessionSecureInputGeneration = nil
            confirmCurrentFrameIfLocked(rawContext: rawContext)
            let context = aligned(rawContext)
            if invalidateIfNeeded(context: context, effects: &effects) {
                return effects
            }
            evaluateAutoFlow(context: context, effects: &effects)

        case .displayedStateAndScreenLockReceived(let clientInitiated, let locked, let rawContext):
            applyScreenLockChanged(
                locked: locked,
                markDisplayStateObserved: !clientInitiated,
                rawContext: rawContext,
                effects: &effects
            )

        case .displaysSleepChanged(let asleep, let rawContext):
            displaysAsleep = asleep
            confirmCurrentFrameIfLocked(rawContext: rawContext)
            let context = aligned(rawContext)
            if asleep {
                if !invalidateIfNeeded(context: context, effects: &effects) {
                    maybeSendInitialSleepWake(context: context, effects: &effects)
                }
            } else if !invalidateIfNeeded(context: context, effects: &effects) {
                if case .waitingForSecureLoginReady(let epoch, let wakeSent) = phase,
                   wakeSent,
                   wakeSentEpochs.contains(epoch),
                   lockKnowledge == .locked(epoch: epoch),
                   displayedFrameConfirmedEpoch == epoch,
                   context.hasFreshDisplayedFrame,
                   activeLease == nil
                {
                    // StatusDisplaysWake arrived while waiting for settle with a confirmed frame: promote immediately.
                    wakeSettleCompletedEpochs.insert(epoch)
                    effects.append(.cancelWakeWaitTimer)
                    let manualWake = isManualWakeWait
                    isManualWakeWait = false
                    phase = .idle
                    setStatus(nil, autoClear: false, effects: &effects)
                    if manualWake {
                        if context.biometricUnlockEnabled,
                           context.biometricHardwareAvailable,
                           context.hasUnlockPassword
                        {
                            authAttemptedEpochs.insert(epoch)
                            autoAttemptedEpochs.insert(epoch)
                            beginBiometricAuth(epoch: epoch, context: context, provenance: .explicitManual, delay: 0, effects: &effects)
                        }
                        return effects
                    }
                }
                evaluateAutoFlow(context: context, effects: &effects)
            }

        case .secureInputChanged(let secureInput, let rawContext):
            confirmCurrentFrameIfLocked(rawContext: rawContext)
            let wasSecureInput = lastSecureInput
            lastSecureInput = secureInput
            var context = aligned(rawContext)
            context.secureInput = secureInput
            if secureInput {
                let wasFlicker = pendingSecureExit
                if pendingSecureExit {
                    pendingSecureExit = false
                    effects.append(.cancelSecureExitDebounce)
                }
                if case .locked(let epoch) = lockKnowledge {
                    secureInputConfirmedEpoch = epoch
                    unknownSessionSecureInputGeneration = nil
                } else if lockKnowledge == .unknown,
                          !hasObservedDisplayedStateInSession,
                          rawContext.sessionGeneration > 0
                {
                    unknownSessionSecureInputGeneration = rawContext.sessionGeneration
                }
                if !wasSecureInput, !wasFlicker, !isPasswordSubmitted {
                    isBannerDismissed = false
                }
                if invalidateIfNeeded(context: context, effects: &effects) {
                    return effects
                }
                if activeLease != nil {
                    return effects
                }
                if case .waitingForSecureLoginReady(let epoch, _) = phase {
                    let readyForAuth = lockKnowledge == .locked(epoch: epoch)
                        && displayedFrameConfirmedEpoch == epoch
                        && context.hasFreshDisplayedFrame
                        && secureInputConfirmedEpoch == epoch
                    if readyForAuth {
                        effects.append(.cancelWakeWaitTimer)
                        let manualWake = isManualWakeWait
                        isManualWakeWait = false
                        phase = .idle
                        setStatus(nil, autoClear: false, effects: &effects)
                        if manualWake {
                            if context.biometricUnlockEnabled,
                               context.biometricHardwareAvailable,
                               context.hasUnlockPassword
                            {
                                authAttemptedEpochs.insert(epoch)
                                autoAttemptedEpochs.insert(epoch)
                                beginBiometricAuth(epoch: epoch, context: context, provenance: .explicitManual, delay: 0, effects: &effects)
                            }
                            return effects
                        }
                    } else {
                        // Still waiting for an independent fresh displayed frame in the current session generation.
                        return effects
                    }
                }
                evaluateAutoFlow(context: context, effects: &effects)
            } else {
                unknownSessionSecureInputGeneration = nil
                if !lockKnowledge.isLocked {
                    isBannerDismissed = false
                }
                if let epoch = scheduledAutoEpoch, !isWakeSettled(for: epoch) {
                    cancelAutoDebounce(effects: &effects)
                }
                if let lease = activeLease {
                    if !isWakeSettled(for: lease.epoch), !pendingSecureExit {
                        pendingSecureExit = true
                        effects.append(.startSecureExitDebounce(delay: Self.secureExitDebounceDelay))
                    }
                    return effects
                }
                if case .waitingForSecureLoginReady = phase {
                    return effects
                }
            }

        case .secureExitDebounceExpired(let rawContext):
            guard pendingSecureExit else { return [] }
            pendingSecureExit = false
            let context = aligned(rawContext)
            guard !context.secureInput else { return [] }
            secureInputConfirmedEpoch = nil
            if let lease = activeLease, !isWakeSettled(for: lease.epoch) {
                invalidateActiveLease(effects: &effects)
                phase = .idle
                setStatus(Self.statusLockScreenClosed, autoClear: true, effects: &effects)
            }

        case .visibilityChanged(let visible, let rawContext):
            if visible {
                confirmCurrentFrameIfLocked(rawContext: rawContext)
            }
            var context = aligned(rawContext)
            context.isVisible = visible
            if !visible {
                cancelAutoDebounce(effects: &effects)
                cancelWakeWait(effects: &effects)
                isManualWakeWait = false
                if pendingSecureExit {
                    pendingSecureExit = false
                    effects.append(.cancelSecureExitDebounce)
                }
                invalidateActiveLease(effects: &effects)
                if case .waitingForSecureLoginReady = phase {
                    phase = .idle
                    if let epoch = lockKnowledge.lockedEpoch, !wakeSentEpochs.contains(epoch) {
                        pendingWakeForEpoch = epoch
                    }
                    setStatus(nil, autoClear: false, effects: &effects)
                } else if case .authenticatingBiometrics = phase {
                    phase = .idle
                    setStatus(nil, autoClear: false, effects: &effects)
                }
                return effects
            }
            if !invalidateIfNeeded(context: context, effects: &effects) {
                evaluateAutoFlow(context: context, effects: &effects)
            }

        case .modeChanged(let isControlling, let rawContext):
            if isControlling {
                confirmCurrentFrameIfLocked(rawContext: rawContext)
            }
            var context = aligned(rawContext)
            context.isControlling = isControlling
            if !isControlling {
                cancelAllNonConfirmTimers(effects: &effects)
                isManualWakeWait = false
                invalidateActiveLease(effects: &effects)
                if !isPasswordSubmitted {
                    phase = .idle
                }
                setStatus(nil, autoClear: false, effects: &effects)
                return effects
            }
            if !invalidateIfNeeded(context: context, effects: &effects) {
                evaluateAutoFlow(context: context, effects: &effects)
            }

        case .competingPromptChanged(let hasCompeting, let rawContext):
            if !hasCompeting {
                confirmCurrentFrameIfLocked(rawContext: rawContext)
            }
            var context = aligned(rawContext)
            context.hasCompetingPrompt = hasCompeting
            if hasCompeting {
                cancelAllNonConfirmTimers(effects: &effects)
                isManualWakeWait = false
                invalidateActiveLease(effects: &effects)
                if isWaitingForWake || isAuthenticating {
                    phase = .idle
                }
                return effects
            }
            if !invalidateIfNeeded(context: context, effects: &effects) {
                evaluateAutoFlow(context: context, effects: &effects)
            }

        case .sessionChanged(let rawContext):
            resetForSessionChange(effects: &effects)
            _ = rawContext

        case .autoUnlockDebounceExpired(let epoch, let rawContext):
            guard scheduledAutoEpoch == epoch else { return [] }
            scheduledAutoEpoch = nil
            confirmCurrentFrameIfLocked(rawContext: rawContext)
            let context = aligned(rawContext)
            guard canAutoUnlock(epoch: epoch, context: context) else { return [] }
            autoAttemptedEpochs.insert(epoch)
            authAttemptedEpochs.insert(epoch)
            beginBiometricAuth(epoch: epoch, context: context, provenance: .automatic, delay: 0, effects: &effects)

        case .wakeWaitTimeoutExpired(let epoch, let rawContext):
            guard case .waitingForSecureLoginReady(let waitingEpoch, _) = phase, waitingEpoch == epoch else {
                return []
            }
            let manualWake = isManualWakeWait
            isManualWakeWait = false
            pendingWakeForEpoch = nil
            confirmCurrentFrameIfLocked(rawContext: rawContext)
            let context = aligned(rawContext)
            let lockedAndFrameReady = lockKnowledge == .locked(epoch: epoch)
                && displayedFrameConfirmedEpoch == epoch
                && context.hasFreshDisplayedFrame
                && context.isTrustedAppleSession
                && context.isConnected
                && context.isControlling
                && context.isVisible
                && !context.hasCompetingPrompt
                && context.biometricUnlockEnabled
                && context.biometricHardwareAvailable
                && context.hasUnlockPassword
            if lockedAndFrameReady && (manualWake || context.biometricAutoUnlockEnabled) {
                // Positively locked with a confirmed displayed frame: settle completed, so proceed
                // to biometric unlock even if macOS did not emit EncodingKeyboardSource(secureInput: true).
                wakeSettleCompletedEpochs.insert(epoch)
                phase = .idle
                setStatus(nil, autoClear: false, effects: &effects)
                if manualWake {
                    authAttemptedEpochs.insert(epoch)
                    autoAttemptedEpochs.insert(epoch)
                    beginBiometricAuth(epoch: epoch, context: context, provenance: .explicitManual, delay: 0, effects: &effects)
                } else {
                    evaluateAutoFlow(context: context, effects: &effects)
                }
                return effects
            }
            autoAttemptedEpochs.insert(epoch)
            let timeoutMessage = wakeTimeoutMessage(for: context)
            phase = .failed(reason: timeoutMessage, epoch: epoch)
            setStatus(timeoutMessage, autoClear: false, effects: &effects)

        case .manualUnlockRequested(let fromMenu, let rawContext):
            let context = aligned(rawContext)
            guard activeLease == nil, !isPasswordSubmitted else { return [] }
            guard context.isConnected,
                  context.isControlling,
                  context.isVisible,
                  !context.hasCompetingPrompt
            else {
                if let gate = primaryMissingGate(context: context) {
                    setStatus(gate.userMessage, autoClear: true, effects: &effects)
                }
                return effects
            }
            cancelAutoDebounce(effects: &effects)
            isBannerDismissed = false

            guard case .locked(let epoch) = lockKnowledge else {
                // Lock screen is not positively verified: never read/send saved Keychain secrets,
                // never create an AuthLease, and never send wake Shift or Return.
                // Open the normal remote keyboard so the user can type directly.
                setStatus(Self.statusManualKeyboardOpened, autoClear: true, effects: &effects)
                effects.append(.openNormalRemoteKeyboard)
                return effects
            }

            guard context.isTrustedAppleSession,
                  context.biometricUnlockEnabled,
                  context.biometricHardwareAvailable,
                  context.hasUnlockPassword
            else {
                if let gate = primaryMissingGate(context: context) {
                    setStatus(gate.userMessage, autoClear: true, effects: &effects)
                }
                return effects
            }
            setStatus(nil, autoClear: false, effects: &effects)

            if displayedFrameConfirmedEpoch == epoch
                && context.hasFreshDisplayedFrame
                && context.secureInput
                && secureInputConfirmedEpoch == epoch
            {
                authAttemptedEpochs.insert(epoch)
                autoAttemptedEpochs.insert(epoch)
                beginBiometricAuth(
                    epoch: epoch,
                    context: context,
                    provenance: .explicitManual,
                    delay: fromMenu ? 0.15 : 0,
                    effects: &effects
                )
                return effects
            }

            if case .waitingForSecureLoginReady(let waitingEpoch, _) = phase,
               waitingEpoch == epoch,
               isManualWakeWait
            {
                // Already performing an explicit bounded wake/refresh wait for this epoch.
                setStatus(Self.statusWakingDisplay, autoClear: false, effects: &effects)
                return effects
            }

            // Explicit manual unlock on a positively locked, trusted peer may perform a bounded
            // wake/refresh retry even if connect-time auto-wake already fired once for this epoch.
            // Automatic unlock remains strictly single-attempt per epoch.
            if case .waitingForSecureLoginReady(let waitingEpoch, _) = phase, waitingEpoch == epoch {
                effects.append(.cancelWakeWaitTimer)
            }
            wakeSentEpochs.insert(epoch)
            manualWakeRetryCountByEpoch[epoch, default: 0] &+= 1
            pendingWakeForEpoch = nil
            isManualWakeWait = true
            phase = .waitingForSecureLoginReady(epoch: epoch, wakeSent: true)
            setStatus(Self.statusWakingDisplay, autoClear: false, effects: &effects)
            effects.append(.sendDisplayWakeShift(epoch: epoch))
            effects.append(.startWakeWaitTimer(epoch: epoch, timeout: Self.displayWakeWaitTimeout))
            return effects

        case .manualFillStarted:
            cancelAllTimers(effects: &effects)
            isManualWakeWait = false
            invalidateActiveLease(effects: &effects)
            if let epoch = lockKnowledge.lockedEpoch {
                autoAttemptedEpochs.insert(epoch)
                pendingWakeForEpoch = nil
            }
            if isWaitingForWake || isAuthenticating || isPasswordSubmitted {
                phase = .idle
            }
            setStatus(nil, autoClear: false, effects: &effects)

        case .userCancelled:
            cancelAllNonConfirmTimers(effects: &effects)
            isManualWakeWait = false
            if let epoch = lockKnowledge.lockedEpoch {
                autoAttemptedEpochs.insert(epoch)
                pendingWakeForEpoch = nil
            }
            invalidateActiveLease(effects: &effects)
            if !isPasswordSubmitted {
                phase = .idle
            }
            setStatus(nil, autoClear: false, effects: &effects)

        case .bannerDismissed:
            isBannerDismissed = true
            cancelAutoDebounce(effects: &effects)
            if let epoch = lockKnowledge.lockedEpoch {
                autoAttemptedEpochs.insert(epoch)
            }
            setStatus(nil, autoClear: false, effects: &effects)

        case .biometricAuthSucceeded(let leaseID):
            guard activeLease?.leaseID == leaseID else { return [] }
            // Keep activeLease alive until passwordSubmitted / passwordSendFailed / secretReadFailed / invalidation.
            setStatus(nil, autoClear: false, effects: &effects)

        case .biometricAuthCancelled(let leaseID):
            guard let lease = activeLease, lease.leaseID == leaseID else { return [] }
            autoAttemptedEpochs.insert(lease.epoch)
            authAttemptedEpochs.insert(lease.epoch)
            activeLease = nil
            if pendingSecureExit {
                pendingSecureExit = false
                effects.append(.cancelSecureExitDebounce)
            }
            phase = .idle
            setStatus(nil, autoClear: false, effects: &effects)

        case .biometricAuthFailed(let leaseID, let message):
            guard let lease = activeLease, lease.leaseID == leaseID else { return [] }
            autoAttemptedEpochs.insert(lease.epoch)
            authAttemptedEpochs.insert(lease.epoch)
            activeLease = nil
            if pendingSecureExit {
                pendingSecureExit = false
                effects.append(.cancelSecureExitDebounce)
            }
            phase = .failed(reason: message, epoch: lease.epoch)
            setStatus(message, autoClear: true, effects: &effects)

        case .secretReadFailed(let leaseID, let message):
            guard let lease = activeLease, lease.leaseID == leaseID else { return [] }
            autoAttemptedEpochs.insert(lease.epoch)
            authAttemptedEpochs.insert(lease.epoch)
            activeLease = nil
            if pendingSecureExit {
                pendingSecureExit = false
                effects.append(.cancelSecureExitDebounce)
            }
            phase = .failed(reason: message, epoch: lease.epoch)
            setStatus(message, autoClear: true, effects: &effects)

        case .passwordSubmitted(let leaseID):
            guard let lease = activeLease, lease.leaseID == leaseID else { return [] }
            autoAttemptedEpochs.insert(lease.epoch)
            authAttemptedEpochs.insert(lease.epoch)
            activeLease = nil
            if pendingSecureExit {
                pendingSecureExit = false
                effects.append(.cancelSecureExitDebounce)
            }
            phase = .passwordSubmitted(epoch: lease.epoch)
            setStatus(Self.statusPasswordSubmitted, autoClear: false, effects: &effects)
            effects.append(.startUnlockConfirmTimer(epoch: lease.epoch, timeout: Self.unlockConfirmationTimeout))

        case .passwordSendFailed(let leaseID, let message):
            guard let lease = activeLease, lease.leaseID == leaseID else { return [] }
            autoAttemptedEpochs.insert(lease.epoch)
            authAttemptedEpochs.insert(lease.epoch)
            activeLease = nil
            if pendingSecureExit {
                pendingSecureExit = false
                effects.append(.cancelSecureExitDebounce)
            }
            phase = .failed(reason: message, epoch: lease.epoch)
            setStatus(message, autoClear: false, effects: &effects)

        case .unlockConfirmTimeoutExpired(let epoch):
            guard case .passwordSubmitted(let submittedEpoch) = phase, submittedEpoch == epoch else {
                return []
            }
            autoAttemptedEpochs.insert(epoch)
            authAttemptedEpochs.insert(epoch)
            phase = .failed(reason: Self.statusUnlockNotConfirmed, epoch: epoch)
            setStatus(Self.statusUnlockNotConfirmed, autoClear: true, effects: &effects)

        case .disconnectOrTeardown:
            resetForSessionChange(effects: &effects)
        }

        return effects
    }

    // MARK: - Helpers

    private mutating func confirmCurrentFrameIfLocked(rawContext: WakeUnlockContext) {
        if case .locked(let epoch) = lockKnowledge,
           displayedFrameConfirmedEpoch != epoch,
           rawContext.hasFreshDisplayedFrame
        {
            displayedFrameConfirmedEpoch = epoch
        }
    }

    private mutating func applyScreenLockChanged(
        locked: Bool,
        markDisplayStateObserved: Bool,
        rawContext: WakeUnlockContext,
        effects: inout [WakeUnlockEffect]
    ) {
        if locked {
            let wasSameLocked: Bool
            if case .locked = lockKnowledge {
                wasSameLocked = true
            } else {
                wasSameLocked = false
            }
            if !wasSameLocked {
                lockEpoch &+= 1
                lockKnowledge = .locked(epoch: lockEpoch)
                // Preserve already-active secureInput so a prior keyboardSource(secureInput: true)
                // callback is never wiped when lock state arrives immediately after.
                secureInputConfirmedEpoch = rawContext.secureInput ? lockEpoch : nil
                unknownSessionSecureInputGeneration = nil
                // Accept an already-displayed current picture on static lock screens instead of
                // deadlocking forever waiting for a future video/framebuffer frame.
                displayedFrameConfirmedEpoch = rawContext.hasFreshDisplayedFrame ? lockEpoch : nil
                isBannerDismissed = false
                pendingWakeForEpoch = lockEpoch
                pendingSecureExit = false
                isManualWakeWait = false
                if case .unlockedConfirmed = phase {
                    phase = .idle
                }
                if case .failed = phase {
                    phase = .idle
                }
                setStatus(nil, autoClear: false, effects: &effects)
            } else {
                if rawContext.secureInput && secureInputConfirmedEpoch != lockEpoch {
                    secureInputConfirmedEpoch = lockEpoch
                }
                if rawContext.hasFreshDisplayedFrame && displayedFrameConfirmedEpoch != lockEpoch {
                    displayedFrameConfirmedEpoch = lockEpoch
                }
            }
            if markDisplayStateObserved {
                hasObservedDisplayedStateInSession = true
                unknownSessionSecureInputGeneration = nil
            }
            let context = aligned(rawContext)
            if !invalidateIfNeeded(context: context, effects: &effects) {
                evaluateAutoFlow(context: context, effects: &effects)
            }
        } else {
            let previousEpoch = lockKnowledge.lockedEpoch ?? lockEpoch
            let wasLockedOrSubmitted = lockKnowledge.isLocked || isPasswordSubmitted || isWaitingForWake || isAuthenticating
            lockKnowledge = .unlocked
            secureInputConfirmedEpoch = nil
            unknownSessionSecureInputGeneration = nil
            hasObservedDisplayedStateInSession = true
            displayedFrameConfirmedEpoch = nil
            pendingWakeForEpoch = nil
            isBannerDismissed = false
            pendingSecureExit = false
            isManualWakeWait = false
            cancelAllTimers(effects: &effects)
            invalidateActiveLease(effects: &effects)
            if wasLockedOrSubmitted {
                phase = .unlockedConfirmed(epoch: previousEpoch)
                setStatus(nil, autoClear: false, effects: &effects)
            } else if case .failed = phase {
                phase = .idle
                if statusMessage != nil {
                    setStatus(nil, autoClear: false, effects: &effects)
                }
            } else if statusMessage != nil {
                setStatus(nil, autoClear: false, effects: &effects)
            }
        }
    }

    private func aligned(_ context: WakeUnlockContext) -> WakeUnlockContext {
        var copy = context
        copy.lockKnowledge = lockKnowledge
        if let epoch = lockKnowledge.lockedEpoch {
            copy.hasFreshDisplayedFrame = context.hasFreshDisplayedFrame && displayedFrameConfirmedEpoch == epoch
        } else {
            copy.hasFreshDisplayedFrame = false
        }
        return copy
    }

    private mutating func invalidateIfSettingsOrCredentialsRevoked(
        context: WakeUnlockContext,
        effects: inout [WakeUnlockEffect]
    ) -> Bool {
        if !context.biometricUnlockEnabled {
            cancelAllNonConfirmTimers(effects: &effects)
            isManualWakeWait = false
            invalidateActiveLease(effects: &effects)
            if !isPasswordSubmitted {
                phase = .idle
            }
            setStatus(nil, autoClear: false, effects: &effects)
            return true
        }
        if let lease = activeLease {
            let autoDisabled = lease.provenance == .automatic && !context.biometricAutoUnlockEnabled
            let credsInvalid = !context.hasUnlockPassword || lease.credentialRevision != context.credentialRevision
            if autoDisabled || credsInvalid {
                cancelAllNonConfirmTimers(effects: &effects)
                isManualWakeWait = false
                invalidateActiveLease(effects: &effects)
                if !isPasswordSubmitted {
                    phase = .idle
                }
                setStatus(nil, autoClear: false, effects: &effects)
                return true
            }
        }
        if !context.biometricAutoUnlockEnabled {
            cancelAutoDebounce(effects: &effects)
            if isWaitingForWake && !isManualWakeWait {
                cancelWakeWait(effects: &effects)
                phase = .idle
                if let epoch = lockKnowledge.lockedEpoch, !wakeSentEpochs.contains(epoch) {
                    pendingWakeForEpoch = epoch
                }
                setStatus(nil, autoClear: false, effects: &effects)
            }
        }
        if !context.hasUnlockPassword {
            cancelAutoDebounce(effects: &effects)
            if isWaitingForWake {
                cancelWakeWait(effects: &effects)
                isManualWakeWait = false
                phase = .idle
                setStatus(nil, autoClear: false, effects: &effects)
            }
            return true
        }
        return false
    }

    private mutating func invalidateIfNeeded(context: WakeUnlockContext, effects: inout [WakeUnlockEffect]) -> Bool {
        if invalidateIfSettingsOrCredentialsRevoked(context: context, effects: &effects) {
            return true
        }
        if let lease = activeLease {
            if context.hostIdentity != lease.hostIdentity
                || context.sessionID != lease.sessionID
                || context.sessionGeneration != lease.sessionGeneration
                || !context.isTrustedAppleSession
                || !context.isConnected
                || !context.isControlling
                || !context.isVisible
                || context.hasCompetingPrompt
                || context.lockKnowledge != .locked(epoch: lease.epoch)
            {
                cancelAllNonConfirmTimers(effects: &effects)
                isManualWakeWait = false
                invalidateActiveLease(effects: &effects)
                if !isPasswordSubmitted {
                    phase = .idle
                }
                setStatus(nil, autoClear: false, effects: &effects)
                return true
            }
        }
        if !context.isTrustedAppleSession || !context.isConnected || !context.isControlling || !context.isVisible || context.hasCompetingPrompt {
            cancelAllNonConfirmTimers(effects: &effects)
            isManualWakeWait = false
            if isWaitingForWake {
                phase = .idle
                if let epoch = lockKnowledge.lockedEpoch, !wakeSentEpochs.contains(epoch) {
                    pendingWakeForEpoch = epoch
                }
                setStatus(nil, autoClear: false, effects: &effects)
            }
            return true
        }
        return false
    }

    private mutating func maybeSendInitialSleepWake(
        context: WakeUnlockContext,
        effects: inout [WakeUnlockEffect]
    ) {
        guard displaysAsleep,
              lockKnowledge == .unknown,
              !initialSleepWakeSentInSession,
              context.isConnected,
              context.isControlling,
              context.isVisible,
              context.isTrustedAppleSession,
              !context.hasCompetingPrompt,
              context.biometricUnlockEnabled,
              context.biometricAutoUnlockEnabled,
              context.biometricHardwareAvailable,
              context.hasUnlockPassword,
              !isBannerDismissed
        else { return }
        initialSleepWakeSentInSession = true
        effects.append(.sendDisplayWakeShift(epoch: lockEpoch))
    }

    private mutating func evaluateAutoFlow(context: WakeUnlockContext, effects: inout [WakeUnlockEffect]) {
        guard case .locked(let epoch) = lockKnowledge else {
            maybeSendInitialSleepWake(context: context, effects: &effects)
            return
        }
        if case .failed(_, let failedEpoch) = phase, failedEpoch == epoch { return }
        guard context.isTrustedAppleSession,
              context.isConnected,
              context.isControlling,
              context.isVisible,
              !context.hasCompetingPrompt,
              context.biometricUnlockEnabled,
              context.biometricAutoUnlockEnabled,
              context.biometricHardwareAvailable,
              context.hasUnlockPassword,
              !isBannerDismissed,
              !authAttemptedEpochs.contains(epoch),
              !autoAttemptedEpochs.contains(epoch),
              activeLease == nil,
              !isPasswordSubmitted
        else { return }

        let hasConfirmedFrame = displayedFrameConfirmedEpoch == epoch && context.hasFreshDisplayedFrame
        let hasSecureInput = context.secureInput && secureInputConfirmedEpoch == epoch
        let wakeSettled = isWakeSettled(for: epoch)

        // Fast path (confirmed frame + secureInput while awake, or after wake) OR wake-settled path:
        if hasConfirmedFrame && ((hasSecureInput && (!displaysAsleep || wakeSentEpochs.contains(epoch))) || wakeSettled) {
            if case .waitingForSecureLoginReady(let waitingEpoch, _) = phase, waitingEpoch == epoch {
                effects.append(.cancelWakeWaitTimer)
                isManualWakeWait = false
                phase = .idle
                setStatus(nil, autoClear: false, effects: &effects)
            }
            guard scheduledAutoEpoch == nil else { return }
            scheduledAutoEpoch = epoch
            effects.append(.startAutoUnlockDebounce(epoch: epoch, delay: Self.autoUnlockDebounceDelay))
            return
        }

        // Positively locked, visible, trusted Apple peer: send at most ONE display wake Shift per lock epoch
        // and wait for a short settle timer (or immediate promotion on wake / secureInput / post-wake frame).
        // Never authorizes reading/sending a secret on its own.
        guard !isWaitingForWake else { return }
        let timeout: TimeInterval = hasConfirmedFrame
            ? (displaysAsleep ? Self.asleepWakeSettleTimeout : Self.awakeNoSecureInputSettleTimeout)
            : Self.displayWakeWaitTimeout
        if pendingWakeForEpoch == epoch && !wakeSentEpochs.contains(epoch) {
            pendingWakeForEpoch = nil
            wakeSentEpochs.insert(epoch)
            isManualWakeWait = false
            phase = .waitingForSecureLoginReady(epoch: epoch, wakeSent: true)
            setStatus(Self.statusWakingDisplay, autoClear: false, effects: &effects)
            effects.append(.sendDisplayWakeShift(epoch: epoch))
            effects.append(.startWakeWaitTimer(epoch: epoch, timeout: timeout))
        } else if wakeSentEpochs.contains(epoch) && !wakeSettleCompletedEpochs.contains(epoch) {
            // A transient visibility or competing-prompt interruption cancelled the settle timer after
            // Shift was already sent: resume the settle timer without re-sending Shift.
            isManualWakeWait = false
            phase = .waitingForSecureLoginReady(epoch: epoch, wakeSent: true)
            setStatus(Self.statusWakingDisplay, autoClear: false, effects: &effects)
            effects.append(.startWakeWaitTimer(epoch: epoch, timeout: timeout))
        }
    }

    private func canAutoUnlock(epoch: UInt64, context: WakeUnlockContext) -> Bool {
        lockKnowledge == .locked(epoch: epoch)
            && context.lockKnowledge == .locked(epoch: epoch)
            && context.isTrustedAppleSession
            && context.isConnected
            && context.isControlling
            && context.isVisible
            && displayedFrameConfirmedEpoch == epoch
            && context.hasFreshDisplayedFrame
            && isSecureInputSatisfiedOrSettled(for: epoch, context: context)
            && !context.hasCompetingPrompt
            && context.biometricUnlockEnabled
            && context.biometricAutoUnlockEnabled
            && context.biometricHardwareAvailable
            && context.hasUnlockPassword
            && !isBannerDismissed
            && !authAttemptedEpochs.contains(epoch)
            && !autoAttemptedEpochs.contains(epoch)
            && activeLease == nil
            && !isPasswordSubmitted
    }

    private mutating func beginBiometricAuth(
        epoch: UInt64,
        context: WakeUnlockContext,
        provenance: AuthProvenance,
        delay: TimeInterval,
        effects: inout [WakeUnlockEffect]
    ) {
        nextLeaseID &+= 1
        let lease = AuthLease(
            epoch: epoch,
            sessionID: context.sessionID,
            sessionGeneration: context.sessionGeneration,
            hostIdentity: context.hostIdentity,
            leaseID: nextLeaseID,
            provenance: provenance,
            credentialRevision: context.credentialRevision
        )
        activeLease = lease
        phase = .authenticatingBiometrics(epoch: epoch, leaseID: lease.leaseID)
        effects.append(.startBiometricAuth(lease: lease, isAuto: provenance == .automatic, delayBeforePrompt: delay))
    }

    private mutating func invalidateActiveLease(effects: inout [WakeUnlockEffect]) {
        if let lease = activeLease {
            activeLease = nil
            effects.append(.cancelBiometricAuth(leaseID: lease.leaseID))
        }
    }

    private mutating func cancelAutoDebounce(effects: inout [WakeUnlockEffect]) {
        if scheduledAutoEpoch != nil {
            scheduledAutoEpoch = nil
            effects.append(.cancelAutoUnlockDebounce)
        }
    }

    private mutating func cancelWakeWait(effects: inout [WakeUnlockEffect]) {
        if case .waitingForSecureLoginReady = phase {
            effects.append(.cancelWakeWaitTimer)
        }
    }

    private mutating func cancelAllNonConfirmTimers(effects: inout [WakeUnlockEffect]) {
        cancelAutoDebounce(effects: &effects)
        cancelWakeWait(effects: &effects)
        if pendingSecureExit {
            pendingSecureExit = false
            effects.append(.cancelSecureExitDebounce)
        }
    }

    private mutating func cancelAllTimers(effects: inout [WakeUnlockEffect]) {
        cancelAllNonConfirmTimers(effects: &effects)
        if isPasswordSubmitted {
            effects.append(.cancelUnlockConfirmTimer)
        }
    }

    private mutating func setStatus(_ message: String?, autoClear: Bool, effects: inout [WakeUnlockEffect]) {
        statusMessage = message
        effects.append(.setStatus(message, autoClear: autoClear))
    }

    private mutating func resetForSessionChange(effects: inout [WakeUnlockEffect]) {
        cancelAllTimers(effects: &effects)
        invalidateActiveLease(effects: &effects)
        lockEpoch &+= 1
        lockKnowledge = .unknown
        displaysAsleep = false
        lastSecureInput = false
        secureInputConfirmedEpoch = nil
        unknownSessionSecureInputGeneration = nil
        hasObservedDisplayedStateInSession = false
        displayedFrameConfirmedEpoch = nil
        phase = .idle
        statusMessage = nil
        isBannerDismissed = false
        pendingWakeForEpoch = nil
        wakeSentEpochs.removeAll()
        wakeSettleCompletedEpochs.removeAll()
        manualWakeRetryCountByEpoch.removeAll()
        authAttemptedEpochs.removeAll()
        autoAttemptedEpochs.removeAll()
        isManualWakeWait = false
        initialSleepWakeSentInSession = false
        effects.append(.setStatus(nil, autoClear: false))
    }
}

// MARK: - Thread-Safe Coordinator Wrapper

nonisolated final class WakeUnlockCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var machine = WakeUnlockStateMachine()

    init() {}

    var lockEpoch: UInt64 { withLock { $0.lockEpoch } }
    var lockKnowledge: RemoteLockKnowledge { withLock { $0.lockKnowledge } }
    var displaysAsleep: Bool { withLock { $0.displaysAsleep } }
    var secureInputConfirmedEpoch: UInt64? { withLock { $0.secureInputConfirmedEpoch } }
    var displayedFrameConfirmedEpoch: UInt64? { withLock { $0.displayedFrameConfirmedEpoch } }
    var phase: WakeUnlockPhase { withLock { $0.phase } }
    var activeLease: AuthLease? { withLock { $0.activeLease } }
    var statusMessage: String? { withLock { $0.statusMessage } }
    var isBannerDismissed: Bool { withLock { $0.isBannerDismissed } }
    var isPasswordSubmitted: Bool { withLock { $0.isPasswordSubmitted } }
    var isUnlockConfirmed: Bool { withLock { $0.isUnlockConfirmed } }
    var isWaitingForWake: Bool { withLock { $0.isWaitingForWake } }
    var isAuthenticating: Bool { withLock { $0.isAuthenticating } }

    func handle(_ event: WakeUnlockEvent) -> [WakeUnlockEffect] {
        withLock { $0.handle(event) }
    }

    func canBeginBiometricPrompt(for lease: AuthLease, context: WakeUnlockContext) -> Bool {
        withLock { $0.canBeginBiometricPrompt(for: lease, context: context) }
    }

    func canReadSecret(for lease: AuthLease, context: WakeUnlockContext) -> Bool {
        withLock { $0.canReadSecret(for: lease, context: context) }
    }

    func canSubmitSecret(for lease: AuthLease, context: WakeUnlockContext) -> Bool {
        withLock { $0.canSubmitSecret(for: lease, context: context) }
    }

    func validationFailureReason(for lease: AuthLease, context: WakeUnlockContext) -> String? {
        withLock { $0.validationFailureReason(for: lease, context: context) }
    }

    func shouldShowBanner(context: WakeUnlockContext) -> Bool {
        withLock { $0.shouldShowBanner(context: context) }
    }

    func missingGates(
        context: WakeUnlockContext,
        hasMigratableLegacyPassword: Bool = false
    ) -> [WakeUnlockMissingGate] {
        withLock {
            $0.missingGates(context: context, hasMigratableLegacyPassword: hasMigratableLegacyPassword)
        }
    }

    func primaryMissingGate(
        context: WakeUnlockContext,
        hasMigratableLegacyPassword: Bool = false
    ) -> WakeUnlockMissingGate? {
        withLock {
            $0.primaryMissingGate(context: context, hasMigratableLegacyPassword: hasMigratableLegacyPassword)
        }
    }

    func sanitizedDiagnosticFields(
        context: WakeUnlockContext,
        hasMigratableLegacyPassword: Bool = false
    ) -> [String: String] {
        withLock {
            $0.sanitizedDiagnosticFields(context: context, hasMigratableLegacyPassword: hasMigratableLegacyPassword)
        }
    }

    private func withLock<R>(_ body: (inout WakeUnlockStateMachine) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&machine)
    }
}

nonisolated struct RemoteLockSignalMetadata: Equatable, Sendable {
    let source: String
    let version: Int
    let sessionState: UInt32
    let onConsole: Bool
    let screenLockedBitmask: Bool
    let displayCount: Int
    let hasVirtualDisplay: Bool

    var knownness: String {
        if source != "apple_displays" {
            return "non_apple_or_unknown"
        }
        if screenLockedBitmask {
            return "bitmask_locked"
        }
        return "unconfirmed_or_unlocked"
    }

    var sessionStateHex: String {
        String(format: "0x%x", sessionState)
    }

    func sanitizedDiagnosticFields(
        clientInitiated: Bool,
        changed: Bool,
        secureInput: Bool
    ) -> [String: String] {
        [
            "source": source,
            "version": "\(version)",
            "sessionStateHex": sessionStateHex,
            "onConsole": onConsole ? "true" : "false",
            "screenLockedBitmask": screenLockedBitmask ? "true" : "false",
            "knownness": knownness,
            "displayCount": "\(displayCount)",
            "hasVirtual": hasVirtualDisplay ? "true" : "false",
            "clientInitiated": clientInitiated ? "true" : "false",
            "changed": changed ? "true" : "false",
            "secureInput": secureInput ? "true" : "false",
        ]
    }

    static func keyboardSourceDiagnosticFields(
        flags: UInt32?,
        secureInput: Bool,
        changed: Bool,
        screenLocked: Bool
    ) -> [String: String] {
        [
            "source": "apple_keyboard_source",
            "flagsHex": flags.map { String(format: "0x%x", $0) } ?? "unknown",
            "secureInput": secureInput ? "true" : "false",
            "changed": changed ? "true" : "false",
            "screenLocked": screenLocked ? "true" : "false",
        ]
    }

    static func appleStatusDiagnosticFields(
        code: Int32,
        name: String
    ) -> [String: String] {
        [
            "source": "apple_status",
            "code": "\(code)",
            "name": String(name.prefix(64)),
        ]
    }
}
