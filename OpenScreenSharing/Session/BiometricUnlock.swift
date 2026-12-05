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
}

nonisolated enum BiometricUnlock {
    private static var keychainService: String {
        let base = Bundle.main.bundleIdentifier ?? "io.nekohasekai.screensharing"
        return "\(base).unlock-password"
    }

    private struct CapabilityCache: Sendable {
        var canAuthenticate: Bool
        var biometryKind: BiometryKind
    }

    private static let cachedCapabilities = LockedState<CapabilityCache?>(initialState: nil)

    static func refreshCapabilities() {
        let capabilities = probeCapabilities()
        cachedCapabilities.withLock { $0 = capabilities }
    }

    private static func currentCapabilities() -> CapabilityCache {
        if let cached = cachedCapabilities.withLock({ $0 }) {
            return cached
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
        let kind: BiometryKind
        if canBiometrics || (bioError as? LAError)?.code == .biometryLockout {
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
        return CapabilityCache(canAuthenticate: canAuth, biometryKind: kind)
    }

    static var canAuthenticate: Bool {
        currentCapabilities().canAuthenticate
    }

    static var biometryKind: BiometryKind {
        currentCapabilities().biometryKind
    }

    static func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return false
        }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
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
    }

    static func deleteUnlockPassword(for computerID: UUID) {
        let status = SecItemDelete(baseQuery(for: computerID, dataProtection: true) as CFDictionary)
        #if os(macOS)
        if status == errSecMissingEntitlement || status == errSecItemNotFound {
            SecItemDelete(baseQuery(for: computerID, dataProtection: false) as CFDictionary)
        }
        #else
        _ = status
        #endif
    }
}
