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

    var fillPasswordActionTitle: String.LocalizationValue {
        switch self {
        case .faceID: "Fill Password with Face ID"
        case .touchID: "Fill Password with Touch ID"
        case .opticID: "Fill Password with Optic ID"
        case .none: "Fill Password"
        }
    }

    var fillPasswordBannerTitle: String.LocalizationValue {
        switch self {
        case .faceID: "Fill Password with Face ID"
        case .touchID: "Fill Password with Touch ID"
        case .opticID: "Fill Password with Optic ID"
        case .none: "Fill Password"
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

    init?(computerID: UUID, trustedFingerprint: String = "", username: String) {
        let normalizedFingerprint = trustedFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.computerID = computerID
        self.trustedFingerprint = normalizedFingerprint
        self.username = normalizedUsername
    }

    /// Legacy v2 fingerprint-bound logical account (only available when both fingerprint and username are non-empty).
    var fingerprintBoundKeychainAccount: String? {
        guard !trustedFingerprint.isEmpty, !username.isEmpty else {
            return nil
        }
        let material = Data("fp:\(trustedFingerprint)|user:\(username)".utf8)
        let digest = SHA256.hash(data: material)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "v2:\(computerID.uuidString):\(hex)"
    }

    /// Stable `(computerID, normalizedUsername)` logical account that survives Kerberos, SRP-36,
    /// first connections with empty fingerprint, and RSA key rotations.
    var stableKeychainAccount: String {
        let material = Data("cid:\(computerID.uuidString.lowercased())|user:\(username)".utf8)
        let digest = SHA256.hash(data: material)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "v2:\(computerID.uuidString):acct:\(hex)"
    }

    var keychainAccount: String {
        fingerprintBoundKeychainAccount ?? stableKeychainAccount
    }

    /// Candidate logical accounts in lookup priority order: fingerprint-bound v2 first when available,
    /// then stable `(computerID, normalizedUsername)` binding.
    var lookupKeychainAccounts: [String] {
        if let fpAccount = fingerprintBoundKeychainAccount {
            return [fpAccount, stableKeychainAccount]
        }
        return [stableKeychainAccount]
    }

    func versionedKeychainAccount(_ logicalAccount: String, revision: UInt64) -> String {
        "\(logicalAccount):r\(revision)"
    }

    func versionedKeychainAccount(revision: UInt64) -> String {
        versionedKeychainAccount(keychainAccount, revision: revision)
    }
}

nonisolated struct BiometricActiveBoundSlot: Codable, Equatable, Sendable {
    let revision: UInt64
    let dataProtection: Bool
    let epoch: UInt64
}

nonisolated struct LegacyMigrationConsentToken: Equatable, Sendable {
    let binding: BiometricCredentialBinding
    let sessionID: UInt64
    let sessionGeneration: UInt64
    let lockEpoch: UInt64?
    let computerName: String
}

nonisolated struct LegacyMigrationConsentSnapshot: Equatable, Sendable {
    let currentBinding: BiometricCredentialBinding?
    let sessionID: UInt64
    let sessionGeneration: UInt64
    let lockEpoch: UInt64?
    let isTrustedAppleSession: Bool
    let isConnected: Bool
    let isVisible: Bool
    let isControlling: Bool
    let isUnlockSheetPresented: Bool
    let hasOtherCompetingPrompt: Bool
    let hasBoundPasswordForBinding: Bool
}

nonisolated enum LegacyMigrationConsentGate {
    static func canConfirm(
        token: LegacyMigrationConsentToken,
        current: LegacyMigrationConsentSnapshot
    ) -> Bool {
        guard current.isTrustedAppleSession,
              current.isConnected,
              current.isVisible,
              current.isControlling,
              current.isUnlockSheetPresented,
              !current.hasOtherCompetingPrompt,
              !current.hasBoundPasswordForBinding,
              token.sessionID > 0,
              token.sessionGeneration > 0,
              current.sessionID == token.sessionID,
              current.sessionGeneration == token.sessionGeneration,
              current.lockEpoch == token.lockEpoch,
              current.currentBinding == token.binding
        else {
            return false
        }
        return true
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
    /// Strictly monotonic revision allocator for physical versioned Keychain account keys (`:r<N>`).
    var nextBoundRevision: UInt64 = 1
    /// Exact active physical slot (revision + store + epoch) keyed by logical `binding.keychainAccount`.
    var activeBoundSlots: [String: BiometricActiveBoundSlot] = [:]
    /// Set to true when persisted revocation JSON fails to decode (strict fail-closed).
    var failClosedCorrupted: Bool = false

    init(
        revokedLegacyComputerIDs: Set<String> = [],
        revokedBoundAccounts: Set<String> = [],
        legacyAllRevoked: Bool = false,
        revokedAllBoundEpoch: UInt64 = 0,
        revokedComputerBoundEpochs: [String: UInt64] = [:],
        activeBoundAccountEpochs: [String: UInt64] = [:],
        nextBoundRevision: UInt64 = 1,
        activeBoundSlots: [String: BiometricActiveBoundSlot] = [:],
        failClosedCorrupted: Bool = false
    ) {
        self.revokedLegacyComputerIDs = revokedLegacyComputerIDs
        self.revokedBoundAccounts = revokedBoundAccounts
        self.legacyAllRevoked = legacyAllRevoked
        self.revokedAllBoundEpoch = revokedAllBoundEpoch
        self.revokedComputerBoundEpochs = revokedComputerBoundEpochs
        self.activeBoundAccountEpochs = activeBoundAccountEpochs
        self.nextBoundRevision = nextBoundRevision
        self.activeBoundSlots = activeBoundSlots
        self.failClosedCorrupted = failClosedCorrupted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.revokedLegacyComputerIDs = try container.decodeIfPresent(Set<String>.self, forKey: .revokedLegacyComputerIDs) ?? []
        self.revokedBoundAccounts = try container.decodeIfPresent(Set<String>.self, forKey: .revokedBoundAccounts) ?? []
        self.legacyAllRevoked = try container.decodeIfPresent(Bool.self, forKey: .legacyAllRevoked) ?? false
        self.revokedAllBoundEpoch = try container.decodeIfPresent(UInt64.self, forKey: .revokedAllBoundEpoch) ?? 0
        self.revokedComputerBoundEpochs = try container.decodeIfPresent([String: UInt64].self, forKey: .revokedComputerBoundEpochs) ?? [:]
        self.activeBoundAccountEpochs = try container.decodeIfPresent([String: UInt64].self, forKey: .activeBoundAccountEpochs) ?? [:]
        let decodedNextRev = try container.decodeIfPresent(UInt64.self, forKey: .nextBoundRevision) ?? 1
        self.nextBoundRevision = max(1, decodedNextRev)
        self.activeBoundSlots = try container.decodeIfPresent([String: BiometricActiveBoundSlot].self, forKey: .activeBoundSlots) ?? [:]
        self.failClosedCorrupted = try container.decodeIfPresent(Bool.self, forKey: .failClosedCorrupted) ?? false
    }

    func requiredBoundEpoch(forComputerID computerID: String) -> UInt64 {
        max(revokedAllBoundEpoch, revokedComputerBoundEpochs[computerID] ?? 0)
    }

    mutating func markBoundAccountActive(
        _ account: String,
        computerID: String,
        revision: UInt64,
        dataProtection: Bool
    ) {
        if failClosedCorrupted {
            failClosedCorrupted = false
            legacyAllRevoked = true
            if revokedAllBoundEpoch == 0 {
                revokedAllBoundEpoch = 1
            }
            activeBoundAccountEpochs.removeAll()
            activeBoundSlots.removeAll()
        }
        revokedBoundAccounts.remove(account)
        let floorEpoch = requiredBoundEpoch(forComputerID: computerID)
        let existingEpoch = max(activeBoundAccountEpochs[account] ?? 0, activeBoundSlots[account]?.epoch ?? 0)
        let nextEpoch = max(existingEpoch, floorEpoch) + 1
        activeBoundAccountEpochs[account] = nextEpoch
        activeBoundSlots[account] = BiometricActiveBoundSlot(
            revision: revision,
            dataProtection: dataProtection,
            epoch: nextEpoch
        )
        nextBoundRevision = max(nextBoundRevision, revision + 1)
    }
}

nonisolated protocol BiometricRevocationStore: Sendable {
    func load() -> BiometricRevocationState
    @discardableResult
    func update(_ body: (inout BiometricRevocationState) -> Void) -> Bool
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

    @discardableResult
    func update(_ body: (inout BiometricRevocationState) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var state = loadLocked()
        body(&state)
        guard let encoded = try? JSONEncoder().encode(state) else {
            return false
        }
        defaults.set(encoded, forKey: key)
        return defaults.synchronize()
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
                    let activeEpoch = state.activeBoundSlots[account]?.epoch ?? 0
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

    private func activeBoundSlot(
        forLogicalAccount logicalAccount: String,
        computerID: UUID,
        in state: BiometricRevocationState
    ) -> BiometricActiveBoundSlot? {
        guard !state.failClosedCorrupted,
              !isRevoked(account: logicalAccount, in: state),
              let slot = state.activeBoundSlots[logicalAccount],
              slot.revision >= 1,
              slot.epoch > state.requiredBoundEpoch(forComputerID: computerID.uuidString)
        else {
            return nil
        }
        return slot
    }

    private func candidateActiveBoundSlots(
        for binding: BiometricCredentialBinding,
        in state: BiometricRevocationState
    ) -> [(logicalAccount: String, slot: BiometricActiveBoundSlot)] {
        let candidates: [(index: Int, logicalAccount: String, slot: BiometricActiveBoundSlot)] =
            binding.lookupKeychainAccounts.enumerated().compactMap { index, account in
                guard let slot = activeBoundSlot(forLogicalAccount: account, computerID: binding.computerID, in: state) else {
                    return nil
                }
                return (index, account, slot)
            }
        // Prefer the most recently saved epoch; break ties by lookup order (fingerprint-bound v2 first).
        return candidates
            .sorted { lhs, rhs in
                if lhs.slot.epoch != rhs.slot.epoch {
                    return lhs.slot.epoch > rhs.slot.epoch
                }
                return lhs.index < rhs.index
            }
            .map { ($0.logicalAccount, $0.slot) }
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

    private func upsertBoundWithFallback(_ data: Data, account: String) -> (status: OSStatus, dataProtection: Bool, targetStore: String) {
        var lastStatus: OSStatus = errSecMissingEntitlement
        var targetDP = searchDataProtectionModes[0]
        var targetStore = targetDP ? "dp" : "legacy"
        for (index, dataProtection) in searchDataProtectionModes.enumerated() {
            let status = upsert(data, account: account, service: canonicalService, dataProtection: dataProtection)
            targetDP = dataProtection
            targetStore = dataProtection ? "dp" : "legacy"
            if status == errSecSuccess {
                if index > 0 {
                    onDiagnostic("keychain_save_fallback", [
                        "store": targetStore,
                        "prevStatus": "\(lastStatus)",
                    ])
                }
                return (errSecSuccess, dataProtection, targetStore)
            }
            lastStatus = status
            if status != errSecMissingEntitlement {
                break
            }
        }
        return (lastStatus, targetDP, targetStore)
    }

    private func persistBoundSecret(_ data: Data, for binding: BiometricCredentialBinding) -> (status: OSStatus, targetStore: String) {
        let logicalAccount = binding.stableKeychainAccount
        let computerID = binding.computerID.uuidString
        let snapshot = revocationStore.load()
        let rev = max(1, snapshot.nextBoundRevision, (snapshot.activeBoundSlots[logicalAccount]?.revision ?? 0) + 1)
        let physicalAccount = binding.versionedKeychainAccount(logicalAccount, revision: rev)
        let (writeStatus, writtenDataProtection, targetStore) = upsertBoundWithFallback(data, account: physicalAccount)
        guard writeStatus == errSecSuccess else {
            return (writeStatus, targetStore)
        }

        var committed = false
        var retiredFingerprintSlot: (account: String, slot: BiometricActiveBoundSlot)?
        let persisted = revocationStore.update { state in
            if let existing = state.activeBoundSlots[logicalAccount], existing.revision >= rev {
                return
            }
            state.markBoundAccountActive(
                logicalAccount,
                computerID: computerID,
                revision: rev,
                dataProtection: writtenDataProtection
            )
            if let fpAccount = binding.fingerprintBoundKeychainAccount,
               fpAccount != logicalAccount,
               let oldSlot = state.activeBoundSlots.removeValue(forKey: fpAccount)
            {
                state.activeBoundAccountEpochs.removeValue(forKey: fpAccount)
                retiredFingerprintSlot = (fpAccount, oldSlot)
            }
            committed = true
        }

        if !persisted || !committed {
            // Fail closed: best-effort delete the newly written physical slot and do not activate it.
            _ = backend.delete(baseQuery(account: physicalAccount, service: canonicalService, dataProtection: writtenDataProtection))
            onDiagnostic("keychain_save_revocation_persist_failed", [
                "store": targetStore,
                "persisted": persisted ? "true" : "false",
                "committed": committed ? "true" : "false",
            ])
            return (errSecIO, targetStore)
        }

        if let retired = retiredFingerprintSlot {
            let oldPhysical = binding.versionedKeychainAccount(retired.account, revision: retired.slot.revision)
            _ = backend.delete(baseQuery(account: oldPhysical, service: canonicalService, dataProtection: retired.slot.dataProtection))
        }

        return (errSecSuccess, targetStore)
    }

    /// Non-destructive copy-migration within the canonical service to a brand-new revision in the preferred store.
    /// Switches `activeBoundSlots` ONLY after write + byte-exact readback verification + revocation store persistence succeed.
    /// NEVER deletes the source entry.
    private func migrateBoundStoreIfNeeded(
        data: Data,
        binding: BiometricCredentialBinding,
        logicalAccount: String,
        activeSlot: BiometricActiveBoundSlot,
        currentState: BiometricRevocationState
    ) {
        let targetDP = searchDataProtectionModes[0]
        if activeSlot.dataProtection == targetDP {
            return
        }
        let computerID = binding.computerID.uuidString
        let nextRev = max(activeSlot.revision + 1, currentState.nextBoundRevision)
        let nextAccount = binding.versionedKeychainAccount(logicalAccount, revision: nextRev)

        let writeStatus = upsert(data, account: nextAccount, service: canonicalService, dataProtection: targetDP)
        guard writeStatus == errSecSuccess else {
            onDiagnostic("keychain_migrate_bound_store", [
                "sourceStore": activeSlot.dataProtection ? "dp" : "legacy",
                "targetStore": targetDP ? "dp" : "legacy",
                "status": "\(writeStatus)",
            ])
            return
        }

        // Byte-exact readback verification before switching active slot.
        var verifyQuery = baseQuery(account: nextAccount, service: canonicalService, dataProtection: targetDP)
        verifyQuery[kSecMatchLimit] = kSecMatchLimitOne
        verifyQuery[kSecReturnData] = true
        let (readStatus, readResult) = backend.copyMatching(verifyQuery)
        guard readStatus == errSecSuccess,
              let readback = readResult as? Data,
              readback == data
        else {
            _ = backend.delete(baseQuery(account: nextAccount, service: canonicalService, dataProtection: targetDP))
            onDiagnostic("keychain_migrate_bound_store", [
                "sourceStore": activeSlot.dataProtection ? "dp" : "legacy",
                "targetStore": targetDP ? "dp" : "legacy",
                "status": readStatus == errSecSuccess ? "readback_mismatch" : "\(readStatus)",
            ])
            return
        }

        var switched = false
        let persisted = revocationStore.update { state in
            guard !state.failClosedCorrupted,
                  state.activeBoundSlots[logicalAccount] == activeSlot,
                  activeSlot.epoch > state.requiredBoundEpoch(forComputerID: computerID)
            else {
                return
            }
            state.activeBoundSlots[logicalAccount] = BiometricActiveBoundSlot(
                revision: nextRev,
                dataProtection: targetDP,
                epoch: activeSlot.epoch
            )
            state.nextBoundRevision = max(state.nextBoundRevision, nextRev + 1)
            switched = true
        }

        if !persisted || !switched {
            _ = backend.delete(baseQuery(account: nextAccount, service: canonicalService, dataProtection: targetDP))
            onDiagnostic("keychain_migrate_bound_store", [
                "sourceStore": activeSlot.dataProtection ? "dp" : "legacy",
                "targetStore": targetDP ? "dp" : "legacy",
                "status": persisted ? "slot_changed" : "persist_failed",
            ])
            return
        }

        onDiagnostic("keychain_migrate_bound_store", [
            "sourceStore": activeSlot.dataProtection ? "dp" : "legacy",
            "targetStore": targetDP ? "dp" : "legacy",
            "status": "\(errSecSuccess)",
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
        let revocation = revocationStore.load()
        let candidates = candidateActiveBoundSlots(for: binding, in: revocation)
        guard !candidates.isEmpty else {
            return false
        }
        for (logicalAccount, activeSlot) in candidates {
            let physicalAccount = binding.versionedKeychainAccount(logicalAccount, revision: activeSlot.revision)
            var query = baseQuery(account: physicalAccount, service: canonicalService, dataProtection: activeSlot.dataProtection)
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
                "store": activeSlot.dataProtection ? "dp" : "legacy",
                "status": "\(status)",
            ])
        }
        return false
    }

    func boundPassword(for binding: BiometricCredentialBinding) -> String? {
        let revocation = revocationStore.load()
        let candidates = candidateActiveBoundSlots(for: binding, in: revocation)
        guard !candidates.isEmpty else {
            return nil
        }
        for (logicalAccount, activeSlot) in candidates {
            let physicalAccount = binding.versionedKeychainAccount(logicalAccount, revision: activeSlot.revision)
            var query = baseQuery(account: physicalAccount, service: canonicalService, dataProtection: activeSlot.dataProtection)
            query[kSecMatchLimit] = kSecMatchLimitOne
            query[kSecReturnData] = true
            let (status, result) = backend.copyMatching(query)
            if status == errSecSuccess,
               let data = result as? Data,
               let value = String(data: data, encoding: .utf8),
               !value.isEmpty
            {
                migrateBoundStoreIfNeeded(
                    data: data,
                    binding: binding,
                    logicalAccount: logicalAccount,
                    activeSlot: activeSlot,
                    currentState: revocation
                )
                return value
            }
            if status == errSecItemNotFound || status == errSecMissingEntitlement {
                continue
            }
            onDiagnostic("keychain_read_error", [
                "store": activeSlot.dataProtection ? "dp" : "legacy",
                "status": "\(status)",
            ])
        }
        return nil
    }

    func save(_ password: String, for binding: BiometricCredentialBinding) -> OSStatus {
        guard !password.isEmpty else {
            return errSecParam
        }
        let data = Data(password.utf8)
        let (status, _) = persistBoundSecret(data, for: binding)
        if status != errSecSuccess {
            onDiagnostic("keychain_save_error", ["status": "\(status)"])
        }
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
                    let (saveStatus, targetStore) = persistBoundSecret(data, for: binding)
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
        let persisted = revocationStore.update { state in
            state.revokedLegacyComputerIDs.insert(legacyAccount)
            state.revokedBoundAccounts.formUnion(matchingBoundAccounts)
            let nextEpoch = max(state.revokedAllBoundEpoch, state.revokedComputerBoundEpochs[legacyAccount] ?? 0) + 1
            state.revokedComputerBoundEpochs[legacyAccount] = nextEpoch
            state.activeBoundAccountEpochs = state.activeBoundAccountEpochs.filter { !$0.key.hasPrefix(boundPrefix) }
            state.activeBoundSlots = state.activeBoundSlots.filter { !$0.key.hasPrefix(boundPrefix) }
        }
        if !persisted {
            failedStatuses.append(errSecIO)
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
        if revocation.failClosedCorrupted {
            return 0
        }
        var expectedBoundSlots: Set<String> = []
        for (logicalAccount, slot) in revocation.activeBoundSlots {
            guard slot.revision >= 1,
                  !revocation.revokedBoundAccounts.contains(logicalAccount),
                  let computerID = computerIDFromBoundAccount(logicalAccount),
                  slot.epoch > revocation.requiredBoundEpoch(forComputerID: computerID)
            else {
                continue
            }
            let physicalAccount = "\(logicalAccount):r\(slot.revision)"
            expectedBoundSlots.insert("\(slot.dataProtection ? "dp" : "legacy")|\(physicalAccount)")
        }

        var matchedBoundAccounts: Set<String> = []
        var legacyAccounts: Set<String> = []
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
                let recordItem: ([String: Any]) -> Void = { item in
                    if let account = item[kSecAttrAccount as String] as? String, !account.isEmpty {
                        if account.hasPrefix("v2:") {
                            guard service == canonicalService else { return }
                            let slotKey = "\(dataProtection ? "dp" : "legacy")|\(account)"
                            if expectedBoundSlots.contains(slotKey) {
                                matchedBoundAccounts.insert(account)
                            }
                        } else if !isRevoked(account: account, in: revocation) {
                            legacyAccounts.insert(normalizedLegacyID(account))
                        }
                    } else if !revocation.legacyAllRevoked {
                        anonymousCount += 1
                    }
                }
                if let items = result as? [[String: Any]] {
                    for item in items {
                        recordItem(item)
                    }
                } else if let item = result as? [String: Any] {
                    recordItem(item)
                } else if result != nil, !revocation.legacyAllRevoked {
                    anonymousCount += 1
                }
            }
        }
        return matchedBoundAccounts.count + legacyAccounts.count + anonymousCount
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
        let persisted = revocationStore.update { state in
            state.legacyAllRevoked = true
            state.revokedAllBoundEpoch += 1
            state.activeBoundAccountEpochs.removeAll()
            state.activeBoundSlots.removeAll()
            state.revokedBoundAccounts.formUnion(boundAccounts)
            state.revokedLegacyComputerIDs.formUnion(legacyIDs)
        }
        if !persisted {
            failedStatuses.append(errSecIO)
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
