import Foundation
import LocalAuthentication
import Security

nonisolated enum BiometryKind: Equatable, Sendable {
    case none
    case faceID
    case touchID
    case opticID

    var systemImage: String {
        switch self {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .none: "lock.open"
        }
    }

    var unlockActionTitle: String.LocalizationValue {
        switch self {
        case .faceID: "Unlock with Face ID"
        case .touchID: "Unlock with Touch ID"
        case .opticID: "Unlock with Optic ID"
        case .none: "Unlock Mac"
        }
    }

    var unlockBannerTitle: String.LocalizationValue {
        switch self {
        case .faceID: "Unlock Mac with Face ID"
        case .touchID: "Unlock Mac with Touch ID"
        case .opticID: "Unlock Mac with Optic ID"
        case .none: "Unlock Mac"
        }
    }

    var settingTitle: String.LocalizationValue {
        switch self {
        case .faceID: "Face ID Unlock"
        case .touchID: "Touch ID Unlock"
        case .opticID: "Optic ID Unlock"
        case .none: "Biometric Unlock"
        }
    }

    var diagnosticName: String {
        switch self {
        case .faceID: "faceID"
        case .touchID: "touchID"
        case .opticID: "opticID"
        case .none: "none"
        }
    }
}

nonisolated enum BiometricAuthResult: Equatable, Sendable {
    case success
    case cancelled
    case failed(code: Int, message: String)
}

nonisolated enum BiometricUnlock {
    /// Posted whenever saved unlock password entries in Keychain are added, updated, or deleted.
    /// Never contains any password or secret material in `userInfo`.
    static let credentialsDidChangeNotification = Notification.Name("BiometricUnlock.credentialsDidChange")

    private static func postCredentialsDidChange() {
        NotificationCenter.default.post(name: credentialsDidChangeNotification, object: nil)
    }

    private static var keychainService: String {
        let base = Bundle.main.bundleIdentifier ?? "io.nekohasekai.screensharing"
        return "\(base).unlock-password"
    }

    private struct CapabilityCache: Sendable {
        var canAuthenticate: Bool
        var biometryKind: BiometryKind
        var probedAt: TimeInterval
    }

    private static let cachedCapabilities = LockedState<CapabilityCache?>(initialState: nil)

    static func refreshCapabilities() {
        let capabilities = probeCapabilities()
        cachedCapabilities.withLock { $0 = capabilities }
    }

    private static func currentCapabilities() -> CapabilityCache {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = cachedCapabilities.withLock({ $0 }) {
            // Never permanently stick on `.none` or `!canAuthenticate` (e.g. pre-permission or early launch);
            // re-probe after a brief 1s throttle window so SwiftUI layout stays cheap.
            if (cached.canAuthenticate && cached.biometryKind != .none) || now - cached.probedAt < 1.0 {
                return cached
            }
        }
        let capabilities = probeCapabilities()
        cachedCapabilities.withLock { $0 = capabilities }
        return capabilities
    }

    private static func probeCapabilities() -> CapabilityCache {
        let context = LAContext()
        var authError: NSError?
        let canAuth = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError)

        var bioError: NSError?
        let canBiometrics = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &bioError)
        let bioCode = (bioError as? LAError)?.code
        let biometricsUnavailable = bioCode == .biometryNotEnrolled || bioCode == .passcodeNotSet
        let kind: BiometryKind
        if canBiometrics || (!biometricsUnavailable && context.biometryType != .none) {
            switch context.biometryType {
            case .faceID:
                kind = .faceID
            case .touchID:
                kind = .touchID
            default:
                if #available(iOS 17.0, macOS 15.0, *), context.biometryType == .opticID {
                    kind = .opticID
                } else {
                    kind = .none
                }
            }
        } else {
            kind = .none
        }
        return CapabilityCache(canAuthenticate: canAuth, biometryKind: kind, probedAt: ProcessInfo.processInfo.systemUptime)
    }

    static var canAuthenticate: Bool {
        currentCapabilities().canAuthenticate
    }

    static var biometryKind: BiometryKind {
        currentCapabilities().biometryKind
    }

    private static func recordDiagnostic(event: String, fields: [String: String]) {
        Diagnostics.record(category: "biometric", event: event, fields: fields)
    }

    private struct ActiveAuthState {
        var context: LAContext?
        var cancelled = false
    }

    static func authenticate(reason: String, delayBeforePrompt: TimeInterval = 0) async -> BiometricAuthResult {
        if delayBeforePrompt > 0 {
            do {
                try await Task.sleep(seconds: delayBeforePrompt)
            } catch {
                return .cancelled
            }
            if Task.isCancelled {
                return .cancelled
            }
        }
        refreshCapabilities()
        let kindName = biometryKind.diagnosticName
        recordDiagnostic(
            event: "auth_start",
            fields: [
                "biometry": kindName,
                "delayMs": "\(Int((delayBeforePrompt * 1000).rounded()))",
            ]
        )

        for attempt in 0...1 {
            let retried = attempt > 0
            if retried {
                do {
                    try await Task.sleep(seconds: 0.25)
                } catch {
                    recordDiagnostic(
                        event: "auth_cancelled",
                        fields: ["biometry": kindName, "retried": "true", "reason": "task_cancelled"]
                    )
                    return .cancelled
                }
                if Task.isCancelled {
                    recordDiagnostic(
                        event: "auth_cancelled",
                        fields: ["biometry": kindName, "retried": "true", "reason": "task_cancelled"]
                    )
                    return .cancelled
                }
            }

            let activeAuth = LockedState(initialState: ActiveAuthState())
            let context = LAContext()
            var error: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
                let code = error?.code ?? LAError.Code.biometryNotAvailable.rawValue
                let message = error?.localizedDescription ?? String(localized: "Biometric authentication is unavailable.")
                recordDiagnostic(
                    event: "auth_failed",
                    fields: [
                        "biometry": kindName,
                        "code": "\(code)",
                        "stage": "can_evaluate",
                        "retried": retried ? "true" : "false",
                    ]
                )
                return .failed(code: code, message: message)
            }

            let outcome = await withTaskCancellationHandler { () -> BiometricAuthResult in
                let shouldProceed = activeAuth.withLock { state -> Bool in
                    if state.cancelled || Task.isCancelled {
                        state.cancelled = true
                        return false
                    }
                    state.context = context
                    return true
                }
                guard shouldProceed else {
                    context.invalidate()
                    recordDiagnostic(
                        event: "auth_cancelled",
                        fields: ["biometry": kindName, "retried": retried ? "true" : "false", "reason": "cancelled_before_eval"]
                    )
                    return .cancelled
                }
                defer {
                    _ = activeAuth.withLock { state -> LAContext? in
                        let current = state.context
                        state.context = nil
                        return current
                    }
                }

                do {
                    let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
                    let wasCancelled = activeAuth.withLock { $0.cancelled } || Task.isCancelled
                    if wasCancelled {
                        recordDiagnostic(
                            event: "auth_cancelled",
                            fields: ["biometry": kindName, "retried": retried ? "true" : "false", "reason": "cancelled_during_eval"]
                        )
                        return .cancelled
                    }
                    if ok {
                        recordDiagnostic(
                            event: "auth_success",
                            fields: ["biometry": kindName, "retried": retried ? "true" : "false"]
                        )
                        return .success
                    }
                    recordDiagnostic(
                        event: "auth_failed",
                        fields: [
                            "biometry": kindName,
                            "code": "\(LAError.Code.authenticationFailed.rawValue)",
                            "stage": "evaluate_false",
                            "retried": retried ? "true" : "false",
                        ]
                    )
                    return .failed(
                        code: LAError.Code.authenticationFailed.rawValue,
                        message: String(localized: "Authentication failed.")
                    )
                } catch let laError as LAError {
                    let wasCancelled = activeAuth.withLock { $0.cancelled } || Task.isCancelled
                    if wasCancelled {
                        recordDiagnostic(
                            event: "auth_cancelled",
                            fields: [
                                "biometry": kindName,
                                "code": "\(laError.errorCode)",
                                "retried": retried ? "true" : "false",
                                "reason": "task_cancelled",
                            ]
                        )
                        return .cancelled
                    }
                    switch laError.code {
                    case .appCancel:
                        // Never blindly retry an app-initiated cancellation.
                        recordDiagnostic(
                            event: "auth_cancelled",
                            fields: [
                                "biometry": kindName,
                                "code": "\(laError.errorCode)",
                                "retried": retried ? "true" : "false",
                            ]
                        )
                        return .cancelled
                    case .systemCancel:
                        if !retried && !Task.isCancelled {
                            recordDiagnostic(
                                event: "auth_retry",
                                fields: ["biometry": kindName, "code": "\(laError.errorCode)"]
                            )
                            return .failed(code: laError.errorCode, message: "__RETRY_SYSTEM_CANCEL__")
                        }
                        recordDiagnostic(
                            event: "auth_failed",
                            fields: ["biometry": kindName, "code": "\(laError.errorCode)", "retried": "true"]
                        )
                        return .failed(code: laError.errorCode, message: laError.localizedDescription)
                    case .userCancel, .userFallback:
                        recordDiagnostic(
                            event: "auth_cancelled",
                            fields: [
                                "biometry": kindName,
                                "code": "\(laError.errorCode)",
                                "retried": retried ? "true" : "false",
                            ]
                        )
                        return .cancelled
                    default:
                        recordDiagnostic(
                            event: "auth_failed",
                            fields: [
                                "biometry": kindName,
                                "code": "\(laError.errorCode)",
                                "retried": retried ? "true" : "false",
                            ]
                        )
                        return .failed(code: laError.errorCode, message: laError.localizedDescription)
                    }
                } catch {
                    let wasCancelled = activeAuth.withLock { $0.cancelled } || Task.isCancelled
                    if wasCancelled {
                        recordDiagnostic(
                            event: "auth_cancelled",
                            fields: ["biometry": kindName, "retried": retried ? "true" : "false", "reason": "task_cancelled"]
                        )
                        return .cancelled
                    }
                    let nsError = error as NSError
                    recordDiagnostic(
                        event: "auth_failed",
                        fields: [
                            "biometry": kindName,
                            "code": "\(nsError.code)",
                            "retried": retried ? "true" : "false",
                        ]
                    )
                    return .failed(code: nsError.code, message: nsError.localizedDescription)
                }
            } onCancel: {
                let toInvalidate = activeAuth.withLock { state -> LAContext? in
                    state.cancelled = true
                    let current = state.context
                    state.context = nil
                    return current
                }
                toInvalidate?.invalidate()
            }

            if case .failed(let code, let message) = outcome,
               code == LAError.Code.systemCancel.rawValue,
               message == "__RETRY_SYSTEM_CANCEL__",
               !retried,
               !Task.isCancelled
            {
                continue
            }
            return outcome
        }
        return .cancelled
    }

    private static func serviceQuery(dataProtection: Bool) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
        ]
        #if os(macOS)
        if dataProtection {
            query[kSecUseDataProtectionKeychain] = true
        }
        #endif
        return query
    }

    private static func baseQuery(for computerID: UUID, dataProtection: Bool) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: computerID.uuidString,
        ]
        #if os(macOS)
        if dataProtection {
            query[kSecUseDataProtectionKeychain] = true
        }
        #endif
        return query
    }

    static func hasSavedUnlockPassword(for computerID: UUID) -> Bool {
        var query = baseQuery(for: computerID, dataProtection: true)
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnAttributes] = true
        var status = SecItemCopyMatching(query as CFDictionary, nil)
        #if os(macOS)
        if status == errSecMissingEntitlement {
            var legacy = baseQuery(for: computerID, dataProtection: false)
            legacy[kSecMatchLimit] = kSecMatchLimitOne
            legacy[kSecReturnAttributes] = true
            status = SecItemCopyMatching(legacy as CFDictionary, nil)
        }
        #endif
        return status == errSecSuccess
    }

    static func savedUnlockPassword(for computerID: UUID) -> String? {
        var query = baseQuery(for: computerID, dataProtection: true)
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        var result: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        #if os(macOS)
        if status == errSecMissingEntitlement {
            var legacy = baseQuery(for: computerID, dataProtection: false)
            legacy[kSecMatchLimit] = kSecMatchLimitOne
            legacy[kSecReturnData] = true
            result = nil
            status = SecItemCopyMatching(legacy as CFDictionary, &result)
        }
        #endif
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func saveUnlockPassword(_ password: String, for computerID: UUID) throws {
        guard !password.isEmpty else {
            deleteUnlockPassword(for: computerID)
            return
        }
        let data = Data(password.utf8)
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        func save(dataProtection: Bool) -> OSStatus {
            let matchQuery = baseQuery(for: computerID, dataProtection: dataProtection)
            let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributes as CFDictionary)
            if updateStatus == errSecSuccess {
                return errSecSuccess
            }
            if updateStatus == errSecItemNotFound {
                var addQuery = matchQuery
                addQuery[kSecValueData] = data
                addQuery[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                return SecItemAdd(addQuery as CFDictionary, nil)
            }
            return updateStatus
        }
        var status = save(dataProtection: true)
        #if os(macOS)
        if status == errSecMissingEntitlement {
            status = save(dataProtection: false)
        }
        #endif
        if status != errSecSuccess {
            throw MessageError("Keychain save", status: status)
        }
        postCredentialsDidChange()
    }

    static func deleteUnlockPassword(for computerID: UUID) {
        var deleted = false
        let status = SecItemDelete(baseQuery(for: computerID, dataProtection: true) as CFDictionary)
        if status == errSecSuccess {
            deleted = true
        }
        #if os(macOS)
        if status == errSecMissingEntitlement || status == errSecItemNotFound {
            let legacyStatus = SecItemDelete(baseQuery(for: computerID, dataProtection: false) as CFDictionary)
            if legacyStatus == errSecSuccess {
                deleted = true
            }
        }
        #endif
        if deleted {
            postCredentialsDidChange()
        }
    }

    static func savedUnlockPasswordCount() -> Int {
        func count(dataProtection: Bool) -> (OSStatus, Int) {
            var query = serviceQuery(dataProtection: dataProtection)
            query[kSecMatchLimit] = kSecMatchLimitAll
            query[kSecReturnAttributes] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound {
                return (errSecSuccess, 0)
            }
            guard status == errSecSuccess else {
                return (status, 0)
            }
            if let items = result as? [[String: Any]] {
                return (errSecSuccess, items.count)
            }
            return (errSecSuccess, result != nil ? 1 : 0)
        }
        let (status, total) = count(dataProtection: true)
        #if os(macOS)
        if status == errSecMissingEntitlement {
            return count(dataProtection: false).1
        }
        #else
        _ = status
        #endif
        return total
    }

    static func deleteAllSavedUnlockPasswords() {
        var deleted = false
        let status = SecItemDelete(serviceQuery(dataProtection: true) as CFDictionary)
        if status == errSecSuccess {
            deleted = true
        }
        #if os(macOS)
        if status == errSecMissingEntitlement || status == errSecItemNotFound {
            let legacyStatus = SecItemDelete(serviceQuery(dataProtection: false) as CFDictionary)
            if legacyStatus == errSecSuccess {
                deleted = true
            }
        }
        #endif
        recordDiagnostic(event: "clear_all_saved", fields: [:])
        if deleted {
            postCredentialsDidChange()
        }
    }
}
