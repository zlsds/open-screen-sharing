import Foundation

// MARK: - Host Unreachable (Wake-on-LAN) Policy

nonisolated enum WOLReadinessPolicy {
    /// Bounded same-endpoint readiness probe backoff (total 13.5s, within 10–15s cap).
    static let retryBackoffSchedule: [TimeInterval] = [0.5, 1.0, 2.0, 2.0, 2.0, 2.0, 2.0, 2.0]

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

        init(
            failure: FailureEligibility,
            configuredMAC: String?,
            host: String,
            isLocalNetworkQuality: Bool,
            isProxyTunnel: Bool = false
        ) {
            self.failure = failure
            self.configuredMAC = configuredMAC
            self.host = host
            self.isLocalNetworkQuality = isLocalNetworkQuality
            self.isProxyTunnel = isProxyTunnel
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

    /// Sends exactly one Wake-on-LAN magic packet and performs bounded same-endpoint readiness probes.
    /// Zero credentials are sent during WOL or readiness polling.
    static func runReadinessLoop(
        input: Input,
        schedule: [TimeInterval] = retryBackoffSchedule,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        sendMagicPacket: @Sendable (_ normalizedMAC: String, _ host: String) async throws -> Void,
        probeReady: @Sendable () async -> Bool,
        sleep: @Sendable (TimeInterval) async throws -> Void,
        onStatus: @Sendable (String) async -> Void = { _ in }
    ) async -> Outcome {
        guard case .allowed(let mac, let host) = evaluate(input) else {
            if case .disallowed(let reason) = evaluate(input) {
                return .disallowed(reason)
            }
            return .disallowed("Wake-on-LAN is not allowed.")
        }
        if isCancelled() { return .cancelled }

        await onStatus("Sending Wake-on-LAN…")
        do {
            try await sendMagicPacket(mac, host)
        } catch {
            if isCancelled() { return .cancelled }
            return .failed(error.localizedDescription)
        }
        if isCancelled() { return .cancelled }

        let totalAttempts = schedule.count
        for (index, delay) in schedule.enumerated() {
            await onStatus("Waiting for Mac to wake… (\(index + 1)/\(totalAttempts))")
            do {
                try await sleep(delay)
            } catch {
                return .cancelled
            }
            if isCancelled() { return .cancelled }

            let ready = await probeReady()
            if isCancelled() { return .cancelled }
            if ready {
                return .ready
            }
        }
        return .timedOut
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
    var hasFreshDisplayedState: Bool
    var secureInput: Bool
    var hasCompetingPrompt: Bool
    var hasUnlockPassword: Bool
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
        hasFreshDisplayedState: Bool = false,
        secureInput: Bool = false,
        hasCompetingPrompt: Bool = false,
        hasUnlockPassword: Bool = false,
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
        self.hasFreshDisplayedState = hasFreshDisplayedState
        self.secureInput = secureInput
        self.hasCompetingPrompt = hasCompetingPrompt
        self.hasUnlockPassword = hasUnlockPassword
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
    let isManualUnverified: Bool

    init(
        epoch: UInt64,
        sessionID: UInt64,
        sessionGeneration: UInt64,
        hostIdentity: String,
        leaseID: UInt64,
        isManualUnverified: Bool = false
    ) {
        self.epoch = epoch
        self.sessionID = sessionID
        self.sessionGeneration = sessionGeneration
        self.hostIdentity = hostIdentity
        self.leaseID = leaseID
        self.isManualUnverified = isManualUnverified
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
    case requestUnverifiedManualConfirmation
}

nonisolated enum WakeUnlockEvent: Equatable, Sendable {
    case contextUpdated(WakeUnlockContext)
    case screenLockChanged(locked: Bool, context: WakeUnlockContext)
    case displayedStateReceived(clientInitiated: Bool, context: WakeUnlockContext)
    case secureInputChanged(Bool, context: WakeUnlockContext)
    case secureExitDebounceExpired(context: WakeUnlockContext)
    case visibilityChanged(visible: Bool, context: WakeUnlockContext)
    case modeChanged(isControlling: Bool, context: WakeUnlockContext)
    case competingPromptChanged(Bool, context: WakeUnlockContext)
    case sessionChanged(context: WakeUnlockContext)
    case autoUnlockDebounceExpired(epoch: UInt64, context: WakeUnlockContext)
    case wakeWaitTimeoutExpired(epoch: UInt64, context: WakeUnlockContext)
    case manualUnlockRequested(fromMenu: Bool, context: WakeUnlockContext)
    case unverifiedManualUnlockConfirmed(context: WakeUnlockContext)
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

nonisolated struct WakeUnlockStateMachine: Sendable {
    static let displayWakeWaitTimeout: TimeInterval = 10.0
    static let autoUnlockDebounceDelay: TimeInterval = 0.45
    static let secureExitDebounceDelay: TimeInterval = 0.15
    static let unlockConfirmationTimeout: TimeInterval = 8.0

    static let statusWakingDisplay = "Waking display…"
    static let statusPasswordSubmitted = "Password submitted — waiting for unlock…"
    static let statusUnlockNotConfirmed = "Password submitted (unlock not confirmed)"
    static let statusWakeTimedOut = "Display did not show login prompt."
    static let statusLockScreenClosed = "Lock screen closed before unlock completed."

    private(set) var lockEpoch: UInt64 = 0
    private(set) var lockKnowledge: RemoteLockKnowledge = .unknown
    private(set) var phase: WakeUnlockPhase = .idle
    private(set) var activeLease: AuthLease?
    private(set) var statusMessage: String?
    private(set) var isBannerDismissed = false
    private(set) var pendingWakeForEpoch: UInt64?
    private(set) var wakeSentEpochs: Set<UInt64> = []
    private(set) var authAttemptedEpochs: Set<UInt64> = []
    private(set) var autoAttemptedEpochs: Set<UInt64> = []
    private(set) var nextLeaseID: UInt64 = 0
    private var scheduledAutoEpoch: UInt64?
    private var pendingSecureExit = false
    private var isManualWakeWait = false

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

    // MARK: - Double Re-validation Gates

    func validationFailureReason(for lease: AuthLease, context: WakeUnlockContext) -> String? {
        guard activeLease == lease else { return "lease_mismatch" }
        guard context.isTrustedAppleSession else { return "untrusted_session" }
        guard context.hostIdentity == lease.hostIdentity else { return "host_changed" }
        guard context.sessionID == lease.sessionID else { return "session_changed" }
        guard context.sessionGeneration == lease.sessionGeneration else { return "generation_changed" }
        guard context.isConnected && context.isControlling else { return "not_controlling" }
        guard context.isVisible else { return "not_visible" }
        guard !context.hasCompetingPrompt else { return "competing_prompt" }
        if lease.isManualUnverified {
            guard context.lockKnowledge != .unlocked else { return "already_unlocked" }
            guard lease.epoch == lockEpoch else { return "epoch_changed" }
            return nil
        }
        guard context.lockKnowledge == .locked(epoch: lease.epoch) else { return "not_positively_locked" }
        guard context.hasFreshDisplayedState else { return "stale_display_state" }
        guard context.secureInput else { return "secure_input_lost" }
        return nil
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
              context.isTrustedAppleSession,
              context.isConnected,
              context.isControlling,
              !isBannerDismissed
        else { return false }
        if lockKnowledge.isLocked { return true }
        if case .waitingForSecureLoginReady = phase { return true }
        if case .passwordSubmitted = phase { return true }
        return false
    }

    // MARK: - State Machine Transitions

    mutating func handle(_ event: WakeUnlockEvent) -> [WakeUnlockEffect] {
        var effects: [WakeUnlockEffect] = []

        switch event {
        case .contextUpdated(let rawContext):
            let context = aligned(rawContext)
            if invalidateIfNeeded(context: context, effects: &effects) {
                return effects
            }
            evaluateAutoFlow(context: context, effects: &effects)

        case .screenLockChanged(let locked, let rawContext):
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
                }
                let context = aligned(rawContext)
                if !invalidateIfNeeded(context: context, effects: &effects) {
                    evaluateAutoFlow(context: context, effects: &effects)
                }
            } else {
                let previousEpoch = lockKnowledge.lockedEpoch ?? lockEpoch
                let wasLockedOrSubmitted = lockKnowledge.isLocked || isPasswordSubmitted || isWaitingForWake || isAuthenticating
                lockKnowledge = .unlocked
                pendingWakeForEpoch = nil
                isBannerDismissed = false
                pendingSecureExit = false
                isManualWakeWait = false
                cancelAllTimers(effects: &effects)
                invalidateActiveLease(effects: &effects)
                if wasLockedOrSubmitted {
                    phase = .unlockedConfirmed(epoch: previousEpoch)
                } else if case .failed = phase {
                    phase = .idle
                }
                setStatus(nil, autoClear: false, effects: &effects)
            }

        case .displayedStateReceived(let clientInitiated, let rawContext):
            guard !clientInitiated else { return [] }
            let context = aligned(rawContext)
            if invalidateIfNeeded(context: context, effects: &effects) {
                return effects
            }
            evaluateAutoFlow(context: context, effects: &effects)

        case .secureInputChanged(let secureInput, let rawContext):
            var context = aligned(rawContext)
            context.secureInput = secureInput
            if secureInput {
                let wasFlicker = pendingSecureExit
                if pendingSecureExit {
                    pendingSecureExit = false
                    effects.append(.cancelSecureExitDebounce)
                }
                if !wasFlicker, !isPasswordSubmitted {
                    isBannerDismissed = false
                }
                if invalidateIfNeeded(context: context, effects: &effects) {
                    return effects
                }
                if activeLease != nil {
                    return effects
                }
                if case .waitingForSecureLoginReady(let epoch, _) = phase {
                    effects.append(.cancelWakeWaitTimer)
                    let manualWake = isManualWakeWait
                    isManualWakeWait = false
                    phase = .idle
                    setStatus(nil, autoClear: false, effects: &effects)
                    if manualWake {
                        if lockKnowledge == .locked(epoch: epoch) {
                            beginBiometricAuth(epoch: epoch, context: context, isAuto: false, isManualUnverified: false, delay: 0, effects: &effects)
                        } else if context.isTrustedAppleSession, context.isConnected, context.isControlling, context.isVisible, !context.hasCompetingPrompt {
                            effects.append(.requestUnverifiedManualConfirmation)
                        }
                        return effects
                    }
                }
                evaluateAutoFlow(context: context, effects: &effects)
            } else {
                cancelAutoDebounce(effects: &effects)
                if activeLease != nil {
                    if !pendingSecureExit {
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
            if let lease = activeLease, !lease.isManualUnverified {
                invalidateActiveLease(effects: &effects)
                phase = .idle
                setStatus(Self.statusLockScreenClosed, autoClear: true, effects: &effects)
            }

        case .visibilityChanged(let visible, let rawContext):
            var context = aligned(rawContext)
            context.isVisible = visible
            if !visible {
                cancelAutoDebounce(effects: &effects)
                cancelWakeWait(effects: &effects)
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
            var context = aligned(rawContext)
            context.isControlling = isControlling
            if !isControlling {
                cancelAllNonConfirmTimers(effects: &effects)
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
            var context = aligned(rawContext)
            context.hasCompetingPrompt = hasCompeting
            if hasCompeting {
                cancelAllNonConfirmTimers(effects: &effects)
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
            let context = aligned(rawContext)
            guard canAutoUnlock(epoch: epoch, context: context) else { return [] }
            autoAttemptedEpochs.insert(epoch)
            authAttemptedEpochs.insert(epoch)
            beginBiometricAuth(epoch: epoch, context: context, isAuto: true, isManualUnverified: false, delay: 0, effects: &effects)

        case .wakeWaitTimeoutExpired(let epoch, let rawContext):
            guard case .waitingForSecureLoginReady(let waitingEpoch, _) = phase, waitingEpoch == epoch else {
                return []
            }
            let manualWake = isManualWakeWait
            isManualWakeWait = false
            pendingWakeForEpoch = nil
            let context = aligned(rawContext)
            if context.secureInput {
                phase = .idle
                setStatus(nil, autoClear: false, effects: &effects)
                if manualWake {
                    if lockKnowledge == .locked(epoch: epoch) {
                        beginBiometricAuth(epoch: epoch, context: context, isAuto: false, isManualUnverified: false, delay: 0, effects: &effects)
                    } else if context.isTrustedAppleSession, context.isConnected, context.isControlling, context.isVisible, !context.hasCompetingPrompt {
                        effects.append(.requestUnverifiedManualConfirmation)
                    }
                } else {
                    evaluateAutoFlow(context: context, effects: &effects)
                }
                return effects
            }
            autoAttemptedEpochs.insert(epoch)
            phase = .failed(reason: Self.statusWakeTimedOut, epoch: epoch)
            if manualWake && context.isTrustedAppleSession && context.isConnected && context.isControlling && context.isVisible && !context.hasCompetingPrompt {
                setStatus(nil, autoClear: false, effects: &effects)
                effects.append(.requestUnverifiedManualConfirmation)
            } else {
                setStatus(Self.statusWakeTimedOut, autoClear: false, effects: &effects)
            }

        case .manualUnlockRequested(let fromMenu, let rawContext):
            let context = aligned(rawContext)
            guard context.isTrustedAppleSession,
                  context.isConnected,
                  context.isControlling,
                  context.isVisible,
                  context.biometricUnlockEnabled,
                  context.biometricHardwareAvailable,
                  context.hasUnlockPassword,
                  !context.hasCompetingPrompt,
                  activeLease == nil,
                  !isPasswordSubmitted
            else { return [] }
            cancelAutoDebounce(effects: &effects)
            isBannerDismissed = false
            setStatus(nil, autoClear: false, effects: &effects)

            if context.secureInput {
                if case .locked(let epoch) = lockKnowledge, context.hasFreshDisplayedState {
                    authAttemptedEpochs.insert(epoch)
                    autoAttemptedEpochs.insert(epoch)
                    beginBiometricAuth(
                        epoch: epoch,
                        context: context,
                        isAuto: false,
                        isManualUnverified: false,
                        delay: fromMenu ? 0.15 : 0,
                        effects: &effects
                    )
                } else {
                    effects.append(.requestUnverifiedManualConfirmation)
                }
                return effects
            }

            let targetEpoch = lockKnowledge.lockedEpoch ?? lockEpoch
            if case .locked(let epoch) = lockKnowledge, !wakeSentEpochs.contains(epoch) {
                wakeSentEpochs.insert(epoch)
                pendingWakeForEpoch = nil
                isManualWakeWait = true
                phase = .waitingForSecureLoginReady(epoch: epoch, wakeSent: true)
                setStatus(Self.statusWakingDisplay, autoClear: false, effects: &effects)
                effects.append(.sendDisplayWakeShift(epoch: epoch))
                effects.append(.startWakeWaitTimer(epoch: epoch, timeout: Self.displayWakeWaitTimeout))
            } else if !lockKnowledge.isLocked {
                isManualWakeWait = true
                phase = .waitingForSecureLoginReady(epoch: targetEpoch, wakeSent: true)
                setStatus(Self.statusWakingDisplay, autoClear: false, effects: &effects)
                effects.append(.sendDisplayWakeShift(epoch: targetEpoch))
                effects.append(.startWakeWaitTimer(epoch: targetEpoch, timeout: Self.displayWakeWaitTimeout))
            } else {
                // Already sent wake for this locked epoch; wait or let user confirm manually.
                effects.append(.requestUnverifiedManualConfirmation)
            }

        case .unverifiedManualUnlockConfirmed(let rawContext):
            let context = aligned(rawContext)
            guard context.isTrustedAppleSession,
                  context.isConnected,
                  context.isControlling,
                  context.isVisible,
                  context.biometricUnlockEnabled,
                  context.biometricHardwareAvailable,
                  context.hasUnlockPassword,
                  !context.hasCompetingPrompt,
                  activeLease == nil,
                  !isPasswordSubmitted
            else { return [] }
            cancelAutoDebounce(effects: &effects)
            cancelWakeWait(effects: &effects)
            isManualWakeWait = false
            setStatus(nil, autoClear: false, effects: &effects)
            let epoch = lockKnowledge.lockedEpoch ?? lockEpoch
            beginBiometricAuth(
                epoch: epoch,
                context: context,
                isAuto: false,
                isManualUnverified: true,
                delay: 0.15,
                effects: &effects
            )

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
            setStatus(Self.statusUnlockNotConfirmed, autoClear: false, effects: &effects)

        case .disconnectOrTeardown:
            resetForSessionChange(effects: &effects)
        }

        return effects
    }

    // MARK: - Helpers

    private func aligned(_ context: WakeUnlockContext) -> WakeUnlockContext {
        var copy = context
        copy.lockKnowledge = lockKnowledge
        return copy
    }

    private mutating func invalidateIfNeeded(context: WakeUnlockContext, effects: inout [WakeUnlockEffect]) -> Bool {
        if let lease = activeLease {
            if context.hostIdentity != lease.hostIdentity
                || context.sessionID != lease.sessionID
                || context.sessionGeneration != lease.sessionGeneration
                || !context.isTrustedAppleSession
                || !context.isConnected
                || !context.isControlling
                || !context.isVisible
                || context.hasCompetingPrompt
                || (lease.isManualUnverified && context.lockKnowledge == .unlocked)
                || (!lease.isManualUnverified && context.lockKnowledge != .locked(epoch: lease.epoch))
            {
                cancelAllNonConfirmTimers(effects: &effects)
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

    private mutating func evaluateAutoFlow(context: WakeUnlockContext, effects: inout [WakeUnlockEffect]) {
        guard case .locked(let epoch) = lockKnowledge else { return }
        if case .failed(_, let failedEpoch) = phase, failedEpoch == epoch { return }
        guard context.isTrustedAppleSession,
              context.isConnected,
              context.isControlling,
              context.isVisible,
              context.hasFreshDisplayedState,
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

        if context.secureInput {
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

        // Positively locked, visible, fresh state, no secure input yet: send at most ONE display wake Shift per lock epoch.
        guard pendingWakeForEpoch == epoch,
              !wakeSentEpochs.contains(epoch),
              !isWaitingForWake
        else { return }
        pendingWakeForEpoch = nil
        wakeSentEpochs.insert(epoch)
        isManualWakeWait = false
        phase = .waitingForSecureLoginReady(epoch: epoch, wakeSent: true)
        setStatus(Self.statusWakingDisplay, autoClear: false, effects: &effects)
        effects.append(.sendDisplayWakeShift(epoch: epoch))
        effects.append(.startWakeWaitTimer(epoch: epoch, timeout: Self.displayWakeWaitTimeout))
    }

    private func canAutoUnlock(epoch: UInt64, context: WakeUnlockContext) -> Bool {
        context.lockKnowledge == .locked(epoch: epoch)
            && context.isTrustedAppleSession
            && context.isConnected
            && context.isControlling
            && context.isVisible
            && context.hasFreshDisplayedState
            && context.secureInput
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
        isAuto: Bool,
        isManualUnverified: Bool,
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
            isManualUnverified: isManualUnverified
        )
        activeLease = lease
        phase = .authenticatingBiometrics(epoch: epoch, leaseID: lease.leaseID)
        effects.append(.startBiometricAuth(lease: lease, isAuto: isAuto, delayBeforePrompt: delay))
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
        phase = .idle
        statusMessage = nil
        isBannerDismissed = false
        pendingWakeForEpoch = nil
        wakeSentEpochs.removeAll()
        authAttemptedEpochs.removeAll()
        autoAttemptedEpochs.removeAll()
        isManualWakeWait = false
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

    private func withLock<R>(_ body: (inout WakeUnlockStateMachine) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&machine)
    }
}
