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

nonisolated protocol BiometricKeychainBackend: Sendable {
    func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, result: CFTypeRef?)
    func add(_ query: [CFString: Any]) -> OSStatus
    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus
    func delete(_ query: [CFString: Any]) -> OSStatus
}

nonisolated struct SystemBiometricKeychainBackend: BiometricKeychainBackend {
    func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, result: CFTypeRef?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    func add(_ query: [CFString: Any]) -> OSStatus {
        SecItemAdd(query as CFDictionary, nil)
    }

    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func delete(_ query: [CFString: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

nonisolated struct BiometricUnlockKeychainVault: Sendable {
    static let canonicalService = "io.nekohasekai.screensharing.unlock-password"

    let backend: any BiometricKeychainBackend
    let canonicalService: String
    let legacyServices: [String]
    let searchDataProtectionModes: [Bool]
    let onDiagnostic: @Sendable (_ event: String, _ fields: [String: String]) -> Void

    init(
        backend: any BiometricKeychainBackend = SystemBiometricKeychainBackend(),
        canonicalService: String = Self.canonicalService,
        legacyServices: [String] = Self.defaultLegacyServices(bundleIdentifier: Bundle.main.bundleIdentifier),
        searchDataProtectionModes: [Bool] = Self.defaultSearchDataProtectionModes(),
        onDiagnostic: @escaping @Sendable (_ event: String, _ fields: [String: String]) -> Void = { _, _ in }
    ) {
        self.backend = backend
        self.canonicalService = canonicalService
        var seen: Set<String> = [canonicalService]
        var deduped: [String] = []
        for service in legacyServices where !service.isEmpty && seen.insert(service).inserted {
            deduped.append(service)
        }
        self.legacyServices = deduped
        self.searchDataProtectionModes = searchDataProtectionModes.isEmpty ? [true] : searchDataProtectionModes
        self.onDiagnostic = onDiagnostic
    }

    static func defaultLegacyServices(bundleIdentifier: String?) -> [String] {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return [] }
        let candidate = "\(bundleIdentifier).unlock-password"
        return candidate == canonicalService ? [] : [candidate]
    }

    static func defaultSearchDataProtectionModes() -> [Bool] {
        #if os(macOS)
        return [true, false]
        #else
        return [true]
        #endif
    }

    private var allServices: [String] {
        [canonicalService] + legacyServices
    }

    private func serviceQuery(service: String, dataProtection: Bool) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
        ]
        #if os(macOS)
        if dataProtection {
            query[kSecUseDataProtectionKeychain] = true
        }
        #else
        _ = dataProtection
        #endif
        return query
    }

    private func baseQuery(for computerID: UUID, service: String, dataProtection: Bool) -> [CFString: Any] {
        var query = serviceQuery(service: service, dataProtection: dataProtection)
        query[kSecAttrAccount] = computerID.uuidString
        return query
    }

    private func upsert(_ data: Data, for computerID: UUID, service: String, dataProtection: Bool) -> OSStatus {
        let matchQuery = baseQuery(for: computerID, service: service, dataProtection: dataProtection)
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updateStatus = backend.update(matchQuery, attributes: attributes)
        if updateStatus == errSecSuccess {
            return errSecSuccess
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = matchQuery
            addQuery[kSecValueData] = data
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            return backend.add(addQuery)
        }
        return updateStatus
    }

    /// Non-destructive copy-migration into the canonical service / preferred Keychain store.
    /// NEVER deletes the source/legacy entry, even on success or failure.
    private func migrateCopyIfNeeded(data: Data, for computerID: UUID, fromService: String, fromDataProtection: Bool) {
        let targetDP = searchDataProtectionModes[0]
        if fromService == canonicalService && fromDataProtection == targetDP {
            return
        }
        var status = upsert(data, for: computerID, service: canonicalService, dataProtection: targetDP)
        var targetSlot = targetDP ? "dp" : "legacy"
        if status == errSecMissingEntitlement,
           searchDataProtectionModes.count > 1,
           fromService != canonicalService
        {
            let fallbackDP = searchDataProtectionModes[1]
            status = upsert(data, for: computerID, service: canonicalService, dataProtection: fallbackDP)
            targetSlot = fallbackDP ? "dp" : "legacy"
        }
        onDiagnostic("keychain_migrate_copy", [
            "source": fromService == canonicalService ? "canonical" : "legacy_service",
            "sourceStore": fromDataProtection ? "dp" : "legacy",
            "targetStore": targetSlot,
            "status": "\(status)",
        ])
    }

    func hasPassword(for computerID: UUID) -> Bool {
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                var query = baseQuery(for: computerID, service: service, dataProtection: dataProtection)
                query[kSecMatchLimit] = kSecMatchLimitOne
                query[kSecReturnAttributes] = true
                let (status, _) = backend.copyMatching(query)
                if status == errSecSuccess {
                    return true
                }
                if status == errSecItemNotFound || status == errSecMissingEntitlement {
                    continue
                }
                onDiagnostic("keychain_lookup_error", [
                    "store": dataProtection ? "dp" : "legacy",
                    "status": "\(status)",
                ])
                return false
            }
        }
        return false
    }

    func password(for computerID: UUID) -> String? {
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                var query = baseQuery(for: computerID, service: service, dataProtection: dataProtection)
                query[kSecMatchLimit] = kSecMatchLimitOne
                query[kSecReturnData] = true
                let (status, result) = backend.copyMatching(query)
                if status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty {
                    migrateCopyIfNeeded(data: data, for: computerID, fromService: service, fromDataProtection: dataProtection)
                    return value
                }
                if status == errSecItemNotFound || status == errSecMissingEntitlement {
                    continue
                }
                onDiagnostic("keychain_read_error", [
                    "store": dataProtection ? "dp" : "legacy",
                    "status": "\(status)",
                ])
                return nil
            }
        }
        return nil
    }

    func save(_ password: String, for computerID: UUID) -> OSStatus {
        let data = Data(password.utf8)
        var lastStatus: OSStatus = errSecMissingEntitlement
        for (index, dataProtection) in searchDataProtectionModes.enumerated() {
            let status = upsert(data, for: computerID, service: canonicalService, dataProtection: dataProtection)
            if status == errSecSuccess {
                if index > 0 {
                    onDiagnostic("keychain_save_fallback", [
                        "store": dataProtection ? "dp" : "legacy",
                        "prevStatus": "\(lastStatus)",
                    ])
                }
                return errSecSuccess
            }
            lastStatus = status
            if status != errSecMissingEntitlement {
                break
            }
        }
        onDiagnostic("keychain_save_error", ["status": "\(lastStatus)"])
        return lastStatus
    }

    @discardableResult
    func delete(for computerID: UUID) -> Bool {
        var deleted = false
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                let status = backend.delete(baseQuery(for: computerID, service: service, dataProtection: dataProtection))
                if status == errSecSuccess {
                    deleted = true
                }
            }
        }
        return deleted
    }

    func count() -> Int {
        var accounts: Set<String> = []
        var anonymousCount = 0
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                var query = serviceQuery(service: service, dataProtection: dataProtection)
                query[kSecMatchLimit] = kSecMatchLimitAll
                query[kSecReturnAttributes] = true
                let (status, result) = backend.copyMatching(query)
                if status == errSecItemNotFound || status == errSecMissingEntitlement {
                    continue
                }
                guard status == errSecSuccess else {
                    continue
                }
                if let items = result as? [[String: Any]] {
                    for item in items {
                        if let account = item[kSecAttrAccount as String] as? String, !account.isEmpty {
                            accounts.insert(account)
                        } else {
                            anonymousCount += 1
                        }
                    }
                } else if let item = result as? [String: Any],
                          let account = item[kSecAttrAccount as String] as? String,
                          !account.isEmpty
                {
                    accounts.insert(account)
                } else if result != nil {
                    anonymousCount += 1
                }
            }
        }
        return accounts.count + anonymousCount
    }

    @discardableResult
    func deleteAll() -> Bool {
        var deleted = false
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                let status = backend.delete(serviceQuery(service: service, dataProtection: dataProtection))
                if status == errSecSuccess {
                    deleted = true
                }
            }
        }
        return deleted
    }
}

nonisolated enum BiometricUnlock {
    /// Posted whenever saved unlock password entries in Keychain are added, updated, or deleted.
    /// Never contains any password or secret material in `userInfo`.
    static let credentialsDidChangeNotification = Notification.Name("BiometricUnlock.credentialsDidChange")

    private static let vault = BiometricUnlockKeychainVault(
        onDiagnostic: { event, fields in
            Diagnostics.record(category: "biometric", event: event, fields: fields)
        }
    )

    private static func postCredentialsDidChange() {
        NotificationCenter.default.post(name: credentialsDidChangeNotification, object: nil)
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

    static func hasSavedUnlockPassword(for computerID: UUID) -> Bool {
        vault.hasPassword(for: computerID)
    }

    static func savedUnlockPassword(for computerID: UUID) -> String? {
        vault.password(for: computerID)
    }

    static func saveUnlockPassword(_ password: String, for computerID: UUID) throws {
        guard !password.isEmpty else {
            deleteUnlockPassword(for: computerID)
            return
        }
        let status = vault.save(password, for: computerID)
        if status != errSecSuccess {
            throw MessageError("Keychain save", status: status)
        }
        postCredentialsDidChange()
    }

    static func deleteUnlockPassword(for computerID: UUID) {
        if vault.delete(for: computerID) {
            postCredentialsDidChange()
        }
    }

    static func savedUnlockPasswordCount() -> Int {
        vault.count()
    }

    static func deleteAllSavedUnlockPasswords() {
        let deleted = vault.deleteAll()
        recordDiagnostic(event: "clear_all_saved", fields: [:])
        if deleted {
            postCredentialsDidChange()
        }
    }
}
