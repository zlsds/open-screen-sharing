import Foundation
import GRDB
import Perception
#if canImport(AppIntents)
import AppIntents
#endif

struct StoredComputer {
    var username: String
    var password: String?
    var memory: SessionMemory
    var networkConfiguration: NetworkConfiguration
    var endpoints: [ComputerEndpoint]
    var device: DeviceInfo?
    var usesHighPerformance: Bool
    var preferPhysicalDisplay: Bool
    var keyboardSources: [String]
    var trustedFingerprint: String
}

enum PasswordUpdate {
    case keep
    case save(String)
    case delete

    var isPending: Bool {
        if case .keep = self { return false }
        return true
    }
}

struct ConnectionRecord {
    var computerID: UUID?
    var name: String
    var address: ComputerAddress
    var username: String
    var password: PasswordUpdate
    var remoteProtocol: RemoteProtocol
    var usesHighPerformance: Bool
    var memory: SessionMemory
    var device: DeviceInfo?
}

@Perceptible
final class ComputerStore {
    static let shared = ComputerStore()

    private(set) var computers: [Computer] = []

    var orderedComputers: [Computer] {
        let positions = Dictionary(AppSettings.shared.computerOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return computers.enumerated()
            .sorted { (positions[$0.element.id] ?? .max, $0.offset) < (positions[$1.element.id] ?? .max, $1.offset) }
            .map(\.element)
    }
    private struct ShortcutFingerprint: Equatable {
        let id: UUID
        let displayName: String
        let username: String
        let addressDescription: String
    }

    private let database = AppDatabase.shared
    @PerceptionIgnored private var observation: AnyDatabaseCancellable?
    @PerceptionIgnored private var lastShortcutFingerprints: [ShortcutFingerprint]?

    private init() {
        observation = ValueObservation
            .tracking { try Computer.order(Column("createdAt")).fetchAll($0) }
            .start(in: database, scheduling: .immediate) { error in
                StorageNotice.shared.report(String(localized: "Load Failed"), error: error)
            } onChange: { [weak self] computers in
                guard let self else { return }
                self.computers = computers
                #if canImport(AppIntents)
                if #available(iOS 17.0, macOS 14.0, *) {
                    let fingerprints = computers.map {
                        ShortcutFingerprint(
                            id: $0.id,
                            displayName: $0.displayName,
                            username: $0.username,
                            addressDescription: $0.addressDescription
                        )
                    }
                    if fingerprints != self.lastShortcutFingerprints {
                        self.lastShortcutFingerprints = fingerprints
                        Task.detached(priority: .utility) {
                            OpenScreenSharingShortcuts.updateAppShortcutParameters()
                        }
                    }
                }
                #endif
            }
    }

    func computer(_ id: UUID) -> Computer? {
        do {
            return try database.read { try Computer.fetchOne($0, key: id) }
        } catch {
            StorageNotice.shared.report(String(localized: "Load Failed"), error: error)
            return nil
        }
    }

    func stored(_ id: UUID) -> StoredComputer? {
        guard let computer = computer(id) else { return nil }
        return StoredComputer(
            username: computer.username,
            password: computer.authenticates ? computer.password : nil,
            memory: computer.memory,
            networkConfiguration: computer.networkConfiguration,
            endpoints: computer.endpoints,
            device: computer.model.isEmpty ? nil : DeviceInfo(model: computer.model, enclosureColor: computer.enclosureColor),
            usesHighPerformance: computer.usesHighPerformance,
            preferPhysicalDisplay: computer.preferPhysicalDisplay,
            keyboardSources: computer.keyboardSources,
            trustedFingerprint: computer.trustedFingerprint
        )
    }

    func computer(at address: ComputerAddress, remoteProtocol: RemoteProtocol, username: String?) -> Computer? {
        do {
            return try database.read { try Self.computer(in: $0, at: address, remoteProtocol: remoteProtocol, username: username) }
        } catch {
            StorageNotice.shared.report(String(localized: "Load Failed"), error: error)
            return nil
        }
    }

    private static func computer(in db: Database, at address: ComputerAddress, remoteProtocol: RemoteProtocol, username: String?) throws
        -> Computer?
    {
        let computers = try Computer.order(Column("createdAt")).fetchAll(db).filter {
            $0.remoteProtocol == remoteProtocol && $0.endpoints.contains { $0.address.matches(address) }
        }
        guard let username else { return computers.first }
        return computers.first { $0.username == username } ?? computers.first { $0.username.isEmpty }
    }

    func save(_ computer: Computer, modify: (inout Computer) -> Void) throws -> Computer {
        try database.write { db in
            var saved = try Computer.fetchOne(db, key: computer.id) ?? computer
            modify(&saved)
            try saved.save(db)
            StreamBandPreferences.setMode(saved.primaryStreamBandMode, for: saved.id)
            LocalBitrateCapPreferences.setCap(saved.primaryLocalBitrateCapMbps, for: saved.id)
            RemoteChromaPreferences.setEnabled(saved.primaryInternetFullChroma, for: saved.id)
            return saved
        }
    }

    func delete(_ id: UUID) throws {
        _ = try database.write { try Computer.deleteOne($0, key: id) }
        StreamBandPreferences.removeModes(for: [id])
        LocalBitrateCapPreferences.removeCaps(for: [id])
        RemoteChromaPreferences.removePreferences(for: [id])
        RelayPreferences.removeConfigurations(for: [id])
        BiometricUnlock.deleteUnlockPassword(for: id)
    }

    func record(_ connection: ConnectionRecord) throws -> UUID {
        let username = connection.username.isEmpty ? nil : connection.username
        return try database.write { db in
            var computer: Computer
            if let id = connection.computerID, let saved = try Computer.fetchOne(db, key: id) {
                computer = saved
            } else if let saved = try Self.computer(
                in: db, at: connection.address, remoteProtocol: connection.remoteProtocol, username: username)
            {
                computer = saved
            } else {
                computer = Computer(name: connection.name, address: connection.address, remoteProtocol: connection.remoteProtocol)
                computer.remember(connection.memory)
            }
            if let username, computer.username != username {
                computer.username = username
                computer.password = ""
                computer.authenticates = false
            }
            switch connection.password {
            case .keep:
                break
            case .save(let password):
                computer.password = password
                computer.authenticates = true
            case .delete:
                computer.password = ""
                computer.authenticates = false
            }
            computer.lastConnected = Date()
            computer.remoteProtocol = connection.remoteProtocol
            computer.usesHighPerformance = connection.usesHighPerformance
            if let device = connection.device {
                computer.apply(device)
            }
            try computer.save(db)
            StreamBandPreferences.setMode(computer.primaryStreamBandMode, for: computer.id)
            LocalBitrateCapPreferences.setCap(computer.primaryLocalBitrateCapMbps, for: computer.id)
            RemoteChromaPreferences.setEnabled(computer.primaryInternetFullChroma, for: computer.id)
            return computer.id
        }
    }

    func setStreamBandMode(_ mode: StreamBandMode, for computerID: UUID, endpointID: UUID? = nil) throws {
        try database.write { db in
            guard var computer = try Computer.fetchOne(db, key: computerID) else { return }
            var updatedPrimary = false
            var updatedAdditional = false
            if let endpointID {
                if endpointID == computer.id {
                    if computer.networkQuality == .localNetwork {
                        computer.primaryStreamBandMode = mode
                        updatedPrimary = true
                    }
                } else if let index = computer.additionalEndpoints.firstIndex(where: { $0.id == endpointID }) {
                    if computer.additionalEndpoints[index].quality == .localNetwork {
                        computer.additionalEndpoints[index].streamBandMode = mode
                        updatedAdditional = true
                    }
                } else if computer.networkQuality == .localNetwork {
                    computer.primaryStreamBandMode = mode
                    updatedPrimary = true
                }
            } else {
                if computer.networkQuality == .localNetwork {
                    computer.primaryStreamBandMode = mode
                    updatedPrimary = true
                }
                for index in computer.additionalEndpoints.indices where computer.additionalEndpoints[index].quality == .localNetwork {
                    computer.additionalEndpoints[index].streamBandMode = mode
                    updatedAdditional = true
                }
            }
            guard updatedPrimary || updatedAdditional else { return }
            try computer.save(db)
            if updatedPrimary {
                StreamBandPreferences.setMode(computer.primaryStreamBandMode, for: computer.id)
            }
        }
    }

    func setInternetFullChroma(_ enabled: Bool, for computerID: UUID, endpointID: UUID? = nil) throws {
        try database.write { db in
            guard var computer = try Computer.fetchOne(db, key: computerID) else { return }
            var updatedPrimary = false
            var updatedAdditional = false
            if let endpointID {
                if endpointID == computer.id {
                    computer.primaryInternetFullChroma = enabled
                    updatedPrimary = true
                } else if let index = computer.additionalEndpoints.firstIndex(where: { $0.id == endpointID }) {
                    computer.additionalEndpoints[index].internetFullChroma = enabled
                    updatedAdditional = true
                } else {
                    computer.primaryInternetFullChroma = enabled
                    updatedPrimary = true
                }
            } else {
                computer.primaryInternetFullChroma = enabled
                updatedPrimary = true
                for index in computer.additionalEndpoints.indices {
                    computer.additionalEndpoints[index].internetFullChroma = enabled
                    updatedAdditional = true
                }
            }
            guard updatedPrimary || updatedAdditional else { return }
            try computer.save(db)
            if updatedPrimary {
                RemoteChromaPreferences.setEnabled(computer.primaryInternetFullChroma, for: computer.id)
            }
        }
    }

    func remember(_ memory: SessionMemory, for id: UUID) throws {
        try update(id) { $0.remember(memory) }
    }

    func setDevice(_ device: DeviceInfo, for id: UUID) throws {
        try update(id) { $0.apply(device) }
    }

    func setKeyboardSources(_ sources: [String], for id: UUID) throws {
        try update(id) { $0.keyboardSources = sources }
    }

    func setTrustedFingerprint(_ fingerprint: String, for id: UUID) throws {
        try update(id) { $0.trustedFingerprint = fingerprint }
    }

    var cachedThumbnailCount: Int {
        computers.count(where: { $0.thumbnail != nil })
    }

    func setThumbnail(_ thumbnail: Data, for id: UUID) throws {
        try update(id) { $0.thumbnail = thumbnail }
    }

    func clearAllThumbnails() throws {
        try database.write { db in
            try db.execute(sql: "UPDATE computers SET thumbnail = NULL WHERE thumbnail IS NOT NULL")
        }
        ThumbnailCache.clear()
    }

    private func update(_ id: UUID, _ modify: (inout Computer) -> Void) throws {
        return try database.write { db in
            guard var computer = try Computer.fetchOne(db, key: id) else { return }
            try computer.updateChanges(db, modify: modify)
        }
    }
}
