import CryptoKit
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

nonisolated struct BiometricCredentialBinding: Equatable, Hashable, Sendable {
    let computerID: UUID
    let trustedFingerprint: String
    let username: String

    init?(computerID: UUID, trustedFingerprint: String, username: String) {
        let normalizedFingerprint = trustedFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedFingerprint.isEmpty, !normalizedUsername.isEmpty else {
            return nil
        }
        self.computerID = computerID
        self.trustedFingerprint = normalizedFingerprint
        self.username = normalizedUsername
    }

    var keychainAccount: String {
        let material = Data("fp:\(trustedFingerprint)|user:\(username)".utf8)
        let digest = SHA256.hash(data: material)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "v2:\(computerID.uuidString):\(hex)"
    }
}

nonisolated struct BiometricRevocationState: Codable, Equatable, Sendable {
    var revokedLegacyComputerIDs: Set<String> = []
    var revokedBoundAccounts: Set<String> = []
    var legacyAllRevoked: Bool = false
    /// Monotonic epoch bumped on `deleteAll()` so even unenumerable locked-Keychain v2 entries cannot resurrect.
    var revokedAllBoundEpoch: UInt64 = 0
    /// Per-computer monotonic epoch bumped on `delete(for:)` so even unenumerable locked-Keychain v2 entries for that computer cannot resurrect.
    var revokedComputerBoundEpochs: [String: UInt64] = [:]
    /// Per-account epoch recorded ONLY on explicit `save` or confirmed `migrateLegacyPassword`.
    var activeBoundAccountEpochs: [String: UInt64] = [:]
    /// Set to true when persisted revocation JSON fails to decode (strict fail-closed).
    var failClosedCorrupted: Bool = false

    func requiredBoundEpoch(forComputerID computerID: String) -> UInt64 {
        max(revokedAllBoundEpoch, revokedComputerBoundEpochs[computerID] ?? 0)
    }

    mutating func markBoundAccountActive(_ account: String, computerID: String) {
        if failClosedCorrupted {
            failClosedCorrupted = false
            legacyAllRevoked = true
            if revokedAllBoundEpoch == 0 {
                revokedAllBoundEpoch = 1
            }
            activeBoundAccountEpochs.removeAll()
        }
        revokedBoundAccounts.remove(account)
        let floorEpoch = requiredBoundEpoch(forComputerID: computerID)
        let existing = activeBoundAccountEpochs[account] ?? 0
        activeBoundAccountEpochs[account] = max(existing, floorEpoch) + 1
    }
}

nonisolated protocol BiometricRevocationStore: Sendable {
    func load() -> BiometricRevocationState
    func update(_ body: (inout BiometricRevocationState) -> Void)
}

nonisolated final class UserDefaultsBiometricRevocationStore: BiometricRevocationStore, @unchecked Sendable {
    static let defaultKey = "io.nekohasekai.screensharing.biometric-revocation.v1"

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = UserDefaultsBiometricRevocationStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> BiometricRevocationState {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()
    }

    func update(_ body: (inout BiometricRevocationState) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var state = loadLocked()
        body(&state)
        if let encoded = try? JSONEncoder().encode(state) {
            defaults.set(encoded, forKey: key)
            defaults.synchronize()
        }
    }

    private func loadLocked() -> BiometricRevocationState {
        guard let data = defaults.data(forKey: key) else {
            return BiometricRevocationState()
        }
        if let decoded = try? JSONDecoder().decode(BiometricRevocationState.self, from: data) {
            return decoded
        }
        // Fail closed if persisted revocation state cannot be decoded.
        return BiometricRevocationState(legacyAllRevoked: true, revokedAllBoundEpoch: 1, failClosedCorrupted: true)
    }
}

nonisolated struct BiometricDeleteResult: Equatable, Sendable {
    let deletedAny: Bool
    let allSlotsCleared: Bool
    let failedStatuses: [OSStatus]
}

nonisolated struct BiometricUnlockKeychainVault: Sendable {
    static let canonicalService = "io.nekohasekai.screensharing.unlock-password"

    let backend: any BiometricKeychainBackend
    let revocationStore: any BiometricRevocationStore
    let canonicalService: String
    let legacyServices: [String]
    let searchDataProtectionModes: [Bool]
    let onDiagnostic: @Sendable (_ event: String, _ fields: [String: String]) -> Void

    init(
        backend: any BiometricKeychainBackend = SystemBiometricKeychainBackend(),
        revocationStore: any BiometricRevocationStore = UserDefaultsBiometricRevocationStore(),
        canonicalService: String = Self.canonicalService,
        legacyServices: [String] = Self.defaultLegacyServices(bundleIdentifier: Bundle.main.bundleIdentifier),
        searchDataProtectionModes: [Bool] = Self.defaultSearchDataProtectionModes(),
        onDiagnostic: @escaping @Sendable (_ event: String, _ fields: [String: String]) -> Void = { _, _ in }
    ) {
        self.backend = backend
        self.revocationStore = revocationStore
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

    private func baseQuery(account: String, service: String, dataProtection: Bool) -> [CFString: Any] {
        var query = serviceQuery(service: service, dataProtection: dataProtection)
        query[kSecAttrAccount] = account
        return query
    }

    private func boundAccountPrefix(for computerID: UUID) -> String {
        "v2:\(computerID.uuidString):"
    }

    private func normalizedLegacyID(_ account: String) -> String {
        UUID(uuidString: account)?.uuidString ?? account
    }

    private func computerIDFromBoundAccount(_ account: String) -> String? {
        guard account.hasPrefix("v2:") else { return nil }
        let remainder = account.dropFirst(3)
        guard let sep = remainder.firstIndex(of: ":") else { return nil }
        let id = String(remainder[..<sep])
        return id.isEmpty ? nil : id
    }

    private func isRevoked(account: String, in state: BiometricRevocationState) -> Bool {
        if state.failClosedCorrupted {
            return true
        }
        if account.hasPrefix("v2:") {
            if state.revokedBoundAccounts.contains(account) {
                return true
            }
            if let computerID = computerIDFromBoundAccount(account) {
                let requiredEpoch = state.requiredBoundEpoch(forComputerID: computerID)
                if requiredEpoch > 0 {
                    let activeEpoch = state.activeBoundAccountEpochs[account] ?? 0
                    if activeEpoch <= requiredEpoch {
                        return true
                    }
                }
            } else if state.revokedAllBoundEpoch > 0 {
                return true
            }
            return false
        }
        return state.legacyAllRevoked || state.revokedLegacyComputerIDs.contains(normalizedLegacyID(account))
    }

    private func isIgnoredStatus(_ status: OSStatus) -> Bool {
        status == errSecSuccess || status == errSecItemNotFound || status == errSecMissingEntitlement
    }

    private func upsert(_ data: Data, account: String, service: String, dataProtection: Bool) -> OSStatus {
        let matchQuery = baseQuery(account: account, service: service, dataProtection: dataProtection)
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

    private func upsertBoundWithFallback(_ data: Data, account: String) -> (status: OSStatus, targetStore: String) {
        var lastStatus: OSStatus = errSecMissingEntitlement
        var targetStore = searchDataProtectionModes[0] ? "dp" : "legacy"
        for (index, dataProtection) in searchDataProtectionModes.enumerated() {
            let status = upsert(data, account: account, service: canonicalService, dataProtection: dataProtection)
            targetStore = dataProtection ? "dp" : "legacy"
            if status == errSecSuccess {
                if index > 0 {
                    onDiagnostic("keychain_save_fallback", [
                        "store": targetStore,
                        "prevStatus": "\(lastStatus)",
                    ])
                }
                return (errSecSuccess, targetStore)
            }
            lastStatus = status
            if status != errSecMissingEntitlement {
                break
            }
        }
        return (lastStatus, targetStore)
    }

    /// Non-destructive copy-migration within the canonical service for the EXACT same v2 bound account.
    /// NEVER deletes the source entry, even on success or failure.
    private func migrateBoundStoreIfNeeded(data: Data, account: String, fromDataProtection: Bool) {
        let targetDP = searchDataProtectionModes[0]
        if fromDataProtection == targetDP {
            return
        }
        let status = upsert(data, account: account, service: canonicalService, dataProtection: targetDP)
        onDiagnostic("keychain_migrate_bound_store", [
            "sourceStore": fromDataProtection ? "dp" : "legacy",
            "targetStore": targetDP ? "dp" : "legacy",
            "status": "\(status)",
        ])
    }

    private func enumerateAccounts(service: String, dataProtection: Bool) -> (accounts: [String], status: OSStatus) {
        var query = serviceQuery(service: service, dataProtection: dataProtection)
        query[kSecMatchLimit] = kSecMatchLimitAll
        query[kSecReturnAttributes] = true
        let (status, result) = backend.copyMatching(query)
        if status == errSecItemNotFound || status == errSecMissingEntitlement {
            return ([], status)
        }
        guard status == errSecSuccess else {
            return ([], status)
        }
        var found: [String] = []
        if let items = result as? [[String: Any]] {
            for item in items {
                if let account = item[kSecAttrAccount as String] as? String, !account.isEmpty {
                    found.append(account)
                }
            }
        } else if let item = result as? [String: Any],
                  let account = item[kSecAttrAccount as String] as? String,
                  !account.isEmpty
        {
            found.append(account)
        }
        return (found, status)
    }

    func hasBoundPassword(for binding: BiometricCredentialBinding) -> Bool {
        let account = binding.keychainAccount
        let revocation = revocationStore.load()
        guard !isRevoked(account: account, in: revocation) else {
            return false
        }
        for dataProtection in searchDataProtectionModes {
            var query = baseQuery(account: account, service: canonicalService, dataProtection: dataProtection)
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
        return false
    }

    func boundPassword(for binding: BiometricCredentialBinding) -> String? {
        let account = binding.keychainAccount
        let revocation = revocationStore.load()
        guard !isRevoked(account: account, in: revocation) else {
            return nil
        }
        for dataProtection in searchDataProtectionModes {
            var query = baseQuery(account: account, service: canonicalService, dataProtection: dataProtection)
            query[kSecMatchLimit] = kSecMatchLimitOne
            query[kSecReturnData] = true
            let (status, result) = backend.copyMatching(query)
            if status == errSecSuccess,
               let data = result as? Data,
               let value = String(data: data, encoding: .utf8),
               !value.isEmpty
            {
                migrateBoundStoreIfNeeded(data: data, account: account, fromDataProtection: dataProtection)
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
        return nil
    }

    func save(_ password: String, for binding: BiometricCredentialBinding) -> OSStatus {
        guard !password.isEmpty else {
            return errSecParam
        }
        let account = binding.keychainAccount
        let data = Data(password.utf8)
        let (status, _) = upsertBoundWithFallback(data, account: account)
        if status == errSecSuccess {
            // Only un-revoke this exact newly saved v2 binding; NEVER clear legacy revocations.
            revocationStore.update { state in
                state.markBoundAccountActive(account, computerID: binding.computerID.uuidString)
            }
            return errSecSuccess
        }
        onDiagnostic("keychain_save_error", ["status": "\(status)"])
        return status
    }

    /// Checks whether a non-revoked legacy UUID-only entry exists without reading secret bytes.
    func hasMigratableLegacyPassword(for computerID: UUID) -> Bool {
        let legacyAccount = computerID.uuidString
        let revocation = revocationStore.load()
        guard !revocation.legacyAllRevoked,
              !revocation.revokedLegacyComputerIDs.contains(legacyAccount)
        else {
            return false
        }
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                var query = baseQuery(account: legacyAccount, service: service, dataProtection: dataProtection)
                query[kSecMatchLimit] = kSecMatchLimitOne
                query[kSecReturnAttributes] = true
                let (status, _) = backend.copyMatching(query)
                if status == errSecSuccess {
                    return true
                }
                if status == errSecItemNotFound || status == errSecMissingEntitlement {
                    continue
                }
                onDiagnostic("keychain_legacy_lookup_error", [
                    "store": dataProtection ? "dp" : "legacy",
                    "status": "\(status)",
                ])
                return false
            }
        }
        return false
    }

    /// Explicitly requested one-time non-destructive migration of a legacy UUID-only entry
    /// into a verified v2 bound account. NEVER deletes the legacy entry and NEVER returns the secret.
    func migrateLegacyPassword(for binding: BiometricCredentialBinding) -> OSStatus {
        let legacyAccount = binding.computerID.uuidString
        let revocation = revocationStore.load()
        guard !revocation.legacyAllRevoked,
              !revocation.revokedLegacyComputerIDs.contains(legacyAccount)
        else {
            return errSecItemNotFound
        }
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                var query = baseQuery(account: legacyAccount, service: service, dataProtection: dataProtection)
                query[kSecMatchLimit] = kSecMatchLimitOne
                query[kSecReturnData] = true
                let (status, result) = backend.copyMatching(query)
                if status == errSecSuccess,
                   let data = result as? Data,
                   let value = String(data: data, encoding: .utf8),
                   !value.isEmpty
                {
                    let (saveStatus, targetStore) = upsertBoundWithFallback(data, account: binding.keychainAccount)
                    if saveStatus == errSecSuccess {
                        revocationStore.update { state in
                            state.markBoundAccountActive(binding.keychainAccount, computerID: binding.computerID.uuidString)
                        }
                    }
                    onDiagnostic("keychain_explicit_legacy_migrate", [
                        "source": service == canonicalService ? "canonical" : "legacy_service",
                        "sourceStore": dataProtection ? "dp" : "legacy",
                        "targetStore": targetStore,
                        "status": "\(saveStatus)",
                    ])
                    return saveStatus
                }
                if status == errSecItemNotFound || status == errSecMissingEntitlement {
                    continue
                }
                onDiagnostic("keychain_legacy_read_error", [
                    "store": dataProtection ? "dp" : "legacy",
                    "status": "\(status)",
                ])
                return status
            }
        }
        return errSecItemNotFound
    }

    @discardableResult
    func delete(for computerID: UUID) -> BiometricDeleteResult {
        let legacyAccount = computerID.uuidString
        let boundPrefix = boundAccountPrefix(for: computerID)
        var matchingBoundAccounts: Set<String> = []
        var failedStatuses: [OSStatus] = []

        // Enumerate all matching v2 bound accounts BEFORE deleting so tombstones persist fail-closed.
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                let (accounts, status) = enumerateAccounts(service: service, dataProtection: dataProtection)
                if !isIgnoredStatus(status) {
                    failedStatuses.append(status)
                }
                for account in accounts where account.hasPrefix(boundPrefix) {
                    matchingBoundAccounts.insert(account)
                }
            }
        }

        // Persist tombstones + per-computer bound epoch FIRST so surviving/unenumerable locked slots can never resurrect.
        revocationStore.update { state in
            state.revokedLegacyComputerIDs.insert(legacyAccount)
            state.revokedBoundAccounts.formUnion(matchingBoundAccounts)
            let nextEpoch = max(state.revokedAllBoundEpoch, state.revokedComputerBoundEpochs[legacyAccount] ?? 0) + 1
            state.revokedComputerBoundEpochs[legacyAccount] = nextEpoch
            state.activeBoundAccountEpochs = state.activeBoundAccountEpochs.filter { !$0.key.hasPrefix(boundPrefix) }
        }

        var deletedAny = false
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                let legacyStatus = backend.delete(baseQuery(account: legacyAccount, service: service, dataProtection: dataProtection))
                if legacyStatus == errSecSuccess {
                    deletedAny = true
                } else if !isIgnoredStatus(legacyStatus) {
                    failedStatuses.append(legacyStatus)
                }

                for boundAccount in matchingBoundAccounts {
                    let boundStatus = backend.delete(baseQuery(account: boundAccount, service: service, dataProtection: dataProtection))
                    if boundStatus == errSecSuccess {
                        deletedAny = true
                    } else if !isIgnoredStatus(boundStatus) {
                        failedStatuses.append(boundStatus)
                    }
                }
            }
        }

        return BiometricDeleteResult(
            deletedAny: deletedAny,
            allSlotsCleared: failedStatuses.isEmpty,
            failedStatuses: failedStatuses
        )
    }

    func count() -> Int {
        let revocation = revocationStore.load()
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
                            guard !isRevoked(account: account, in: revocation) else { continue }
                            accounts.insert(account)
                        } else if !revocation.legacyAllRevoked {
                            anonymousCount += 1
                        }
                    }
                } else if let item = result as? [String: Any],
                          let account = item[kSecAttrAccount as String] as? String,
                          !account.isEmpty
                {
                    if !isRevoked(account: account, in: revocation) {
                        accounts.insert(account)
                    }
                } else if result != nil, !revocation.legacyAllRevoked {
                    anonymousCount += 1
                }
            }
        }
        return accounts.count + anonymousCount
    }

    @discardableResult
    func deleteAll() -> BiometricDeleteResult {
        var boundAccounts: Set<String> = []
        var legacyIDs: Set<String> = []
        var failedStatuses: [OSStatus] = []

        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                let (accounts, status) = enumerateAccounts(service: service, dataProtection: dataProtection)
                if !isIgnoredStatus(status) {
                    failedStatuses.append(status)
                }
                for account in accounts {
                    if account.hasPrefix("v2:") {
                        boundAccounts.insert(account)
                    } else {
                        legacyIDs.insert(normalizedLegacyID(account))
                    }
                }
            }
        }

        // Persist global legacy revocation + global bound epoch + all enumerable account tombstones FIRST.
        revocationStore.update { state in
            state.legacyAllRevoked = true
            state.revokedAllBoundEpoch += 1
            state.activeBoundAccountEpochs.removeAll()
            state.revokedBoundAccounts.formUnion(boundAccounts)
            state.revokedLegacyComputerIDs.formUnion(legacyIDs)
        }

        var deletedAny = false
        for service in allServices {
            for dataProtection in searchDataProtectionModes {
                let status = backend.delete(serviceQuery(service: service, dataProtection: dataProtection))
                if status == errSecSuccess {
                    deletedAny = true
                } else if !isIgnoredStatus(status) {
                    failedStatuses.append(status)
                }
            }
        }

        return BiometricDeleteResult(
            deletedAny: deletedAny,
            allSlotsCleared: failedStatuses.isEmpty,
            failedStatuses: failedStatuses
        )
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

    static func hasSavedUnlockPassword(for binding: BiometricCredentialBinding) -> Bool {
        vault.hasBoundPassword(for: binding)
    }

    static func savedUnlockPassword(for binding: BiometricCredentialBinding) -> String? {
        vault.boundPassword(for: binding)
    }

    static func saveUnlockPassword(_ password: String, for binding: BiometricCredentialBinding) throws {
        guard !password.isEmpty else {
            return
        }
        let status = vault.save(password, for: binding)
        if status != errSecSuccess {
            throw MessageError("Keychain save", status: status)
        }
        postCredentialsDidChange()
    }

    static func hasMigratableLegacyUnlockPassword(for computerID: UUID) -> Bool {
        vault.hasMigratableLegacyPassword(for: computerID)
    }

    static func migrateLegacyUnlockPassword(for binding: BiometricCredentialBinding) throws {
        let status = vault.migrateLegacyPassword(for: binding)
        if status != errSecSuccess {
            throw MessageError("Keychain migrate", status: status)
        }
        postCredentialsDidChange()
    }

    @discardableResult
    static func deleteUnlockPassword(for computerID: UUID) -> BiometricDeleteResult {
        let result = vault.delete(for: computerID)
        if result.deletedAny || !result.allSlotsCleared {
            postCredentialsDidChange()
        }
        return result
    }

    static func savedUnlockPasswordCount() -> Int {
        vault.count()
    }

    @discardableResult
    static func deleteAllSavedUnlockPasswords() -> BiometricDeleteResult {
        let result = vault.deleteAll()
        recordDiagnostic(event: "clear_all_saved", fields: [
            "allCleared": result.allSlotsCleared ? "true" : "false",
        ])
        postCredentialsDidChange()
        return result
    }
}
