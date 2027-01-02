import Foundation
import GRDB

nonisolated struct StoredEndpoint: Codable, Hashable, Sendable {
    var id: UUID
    var host: String
    var port: Int
    var quality: NetworkQuality
    var internetHighDefinition: Bool
    var internetBandwidthMbps: Int
    var streamBandMode: StreamBandMode?
    var localBitrateCapMbps: Int?
    var internetFullChroma: Bool?

    var endpoint: ComputerEndpoint {
        ComputerEndpoint(
            id: id,
            address: ComputerAddress(host: host, port: port),
            networkConfiguration: NetworkConfiguration(
                quality: quality,
                internetHighDefinition: internetHighDefinition,
                internetBandwidthMbps: internetBandwidthMbps,
                streamBandMode: streamBandMode,
                localBitrateCapMbps: localBitrateCapMbps,
                internetFullChroma: internetFullChroma
            )
        )
    }

    init(_ endpoint: ComputerEndpoint, primaryID: UUID) {
        id = endpoint.id == primaryID ? UUID() : endpoint.id
        host = endpoint.address.host
        port = endpoint.address.port
        quality = endpoint.networkConfiguration.quality
        internetHighDefinition = endpoint.networkConfiguration.internetHighDefinition
        internetBandwidthMbps = endpoint.networkConfiguration.internetBandwidthMbps
        streamBandMode = endpoint.networkConfiguration.streamBandMode
        localBitrateCapMbps = endpoint.networkConfiguration.localBitrateCapMbps
        internetFullChroma = endpoint.networkConfiguration.internetFullChroma
    }

    private enum CodingKeys: String, CodingKey {
        case id, host, port, quality, internetHighDefinition, internetBandwidthMbps, streamBandMode, localBitrateCapMbps, internetFullChroma
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(Int.self, forKey: .port)
        quality = try container.decode(NetworkQuality.self, forKey: .quality)
        internetHighDefinition = try container.decode(Bool.self, forKey: .internetHighDefinition)
        internetBandwidthMbps = try container.decode(Int.self, forKey: .internetBandwidthMbps)
        streamBandMode = try container.decodeIfPresent(StreamBandMode.self, forKey: .streamBandMode)
        localBitrateCapMbps = try container.decodeIfPresent(Int.self, forKey: .localBitrateCapMbps)
        internetFullChroma = try container.decodeIfPresent(Bool.self, forKey: .internetFullChroma)
    }
}

nonisolated struct ComputerEndpoint: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var address: ComputerAddress
    var networkConfiguration: NetworkConfiguration
}

nonisolated struct Computer: Codable, Identifiable, Hashable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "computers"

    var id = UUID()
    var name = ""
    var host = ""
    var port = ComputerAddress.defaultPort
    var username = ""
    var password = ""
    var authenticates = false
    var model = ""
    var enclosureColor = ""
    var lastConnected: Date?
    var thumbnail: Data?
    var createdAt = Date()
    var usesHighPerformance = false
    var networkQuality = NetworkQuality.localNetwork
    var internetHighDefinition = false
    var internetBandwidthMbps = NetworkConfiguration.defaultBandwidthMbps
    var additionalEndpoints: [StoredEndpoint] = []
    var remoteProtocol = RemoteProtocol.vnc
    var trustedFingerprint = ""
    var keepsAlive = false
    var disablesUDP = false
    var reversesScrolling = false
    var preferPhysicalDisplay = false

    var quality = SessionQuality.adaptive
    var observes = false
    var sharesClipboard = true
    var resolutionScale = VirtualDisplayMode.defaultResolutionScale
    var displayID: Int64 = -1
    var usesHDR = false
    var receivesAudio = true
    var sendsAudio = false
    var keyboardSources: [String] = []
    var windowWidth: Double = 0
    var windowHeight: Double = 0
    var locksPointer = false
    var usesNativeTouch = true
    var primaryStreamBandMode: StreamBandMode? = nil
    var primaryLocalBitrateCapMbps: Int? = nil
    var primaryInternetFullChroma: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case host
        case port
        case username
        case password
        case authenticates
        case model
        case enclosureColor
        case lastConnected
        case thumbnail
        case createdAt
        case usesHighPerformance
        case networkQuality
        case internetHighDefinition
        case internetBandwidthMbps
        case additionalEndpoints
        case remoteProtocol
        case trustedFingerprint
        case keepsAlive
        case disablesUDP
        case reversesScrolling
        case preferPhysicalDisplay
        case quality
        case observes
        case sharesClipboard
        case resolutionScale
        case displayID
        case usesHDR
        case receivesAudio
        case sendsAudio
        case keyboardSources
        case windowWidth
        case windowHeight
        case locksPointer
        case usesNativeTouch
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(Int.self, forKey: .port)
        username = try container.decode(String.self, forKey: .username)
        password = try container.decode(String.self, forKey: .password)
        authenticates = try container.decode(Bool.self, forKey: .authenticates)
        model = try container.decode(String.self, forKey: .model)
        enclosureColor = try container.decode(String.self, forKey: .enclosureColor)
        lastConnected = try container.decodeIfPresent(Date.self, forKey: .lastConnected)
        thumbnail = try container.decodeIfPresent(Data.self, forKey: .thumbnail)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        usesHighPerformance = try container.decode(Bool.self, forKey: .usesHighPerformance)
        networkQuality = try container.decode(NetworkQuality.self, forKey: .networkQuality)
        internetHighDefinition = try container.decode(Bool.self, forKey: .internetHighDefinition)
        internetBandwidthMbps = try container.decode(Int.self, forKey: .internetBandwidthMbps)
        additionalEndpoints = try container.decode([StoredEndpoint].self, forKey: .additionalEndpoints)
        remoteProtocol = try container.decode(RemoteProtocol.self, forKey: .remoteProtocol)
        trustedFingerprint = try container.decode(String.self, forKey: .trustedFingerprint)
        keepsAlive = try container.decode(Bool.self, forKey: .keepsAlive)
        disablesUDP = try container.decode(Bool.self, forKey: .disablesUDP)
        reversesScrolling = try container.decode(Bool.self, forKey: .reversesScrolling)
        preferPhysicalDisplay = try container.decodeIfPresent(Bool.self, forKey: .preferPhysicalDisplay) ?? false
        quality = try container.decode(SessionQuality.self, forKey: .quality)
        observes = try container.decode(Bool.self, forKey: .observes)
        sharesClipboard = try container.decode(Bool.self, forKey: .sharesClipboard)
        resolutionScale = try container.decode(Double.self, forKey: .resolutionScale)
        displayID = try container.decode(Int64.self, forKey: .displayID)
        usesHDR = try container.decode(Bool.self, forKey: .usesHDR)
        receivesAudio = try container.decode(Bool.self, forKey: .receivesAudio)
        sendsAudio = try container.decode(Bool.self, forKey: .sendsAudio)
        keyboardSources = try container.decode([String].self, forKey: .keyboardSources)
        windowWidth = try container.decode(Double.self, forKey: .windowWidth)
        windowHeight = try container.decode(Double.self, forKey: .windowHeight)
        locksPointer = try container.decode(Bool.self, forKey: .locksPointer)
        usesNativeTouch = try container.decode(Bool.self, forKey: .usesNativeTouch)
        primaryStreamBandMode = StreamBandPreferences.mode(for: id)
        primaryLocalBitrateCapMbps = LocalBitrateCapPreferences.cap(for: id)
        primaryInternetFullChroma = RemoteChromaPreferences.isEnabled(for: id)
    }

    init(name: String, address: ComputerAddress, remoteProtocol: RemoteProtocol = .vnc, username: String = "") {
        self.name = name
        host = address.host
        port = address.port
        self.remoteProtocol = remoteProtocol
        self.username = username
    }

    var networkConfiguration: NetworkConfiguration {
        get {
            NetworkConfiguration(
                quality: networkQuality,
                internetHighDefinition: internetHighDefinition,
                internetBandwidthMbps: internetBandwidthMbps,
                streamBandMode: primaryStreamBandMode,
                localBitrateCapMbps: primaryLocalBitrateCapMbps,
                internetFullChroma: primaryInternetFullChroma
            )
        }
        set {
            networkQuality = newValue.quality
            internetHighDefinition = newValue.internetHighDefinition
            internetBandwidthMbps = newValue.internetBandwidthMbps
            primaryStreamBandMode = newValue.streamBandMode
            primaryLocalBitrateCapMbps = newValue.localBitrateCapMbps
            primaryInternetFullChroma = newValue.internetFullChroma
        }
    }

    var displaySelection: DisplaySelection? {
        get {
            switch displayID {
            case 0: .all
            case 1...: .display(displayID)
            default: nil
            }
        }
        set {
            switch newValue {
            case .all: displayID = 0
            case .display(let id): displayID = id
            case nil: displayID = -1
            }
        }
    }

    var address: ComputerAddress {
        get { ComputerAddress(host: host, port: port) }
        set {
            host = newValue.host
            port = newValue.port
        }
    }

    var endpoints: [ComputerEndpoint] {
        get {
            [ComputerEndpoint(id: id, address: address, networkConfiguration: networkConfiguration)] + additionalEndpoints.map(\.endpoint)
        }
        set {
            guard let first = newValue.first else { return }
            address = first.address
            networkConfiguration = first.networkConfiguration
            let primaryID = id
            additionalEndpoints = newValue.dropFirst().map { StoredEndpoint($0, primaryID: primaryID) }
        }
    }

    var addressDescription: String {
        address.description(defaultPort: remoteProtocol.defaultPort)
    }

    var displayName: String {
        name.isEmpty ? addressDescription : name
    }

    var device: DeviceAppearance {
        DeviceAppearance(model: model, enclosureColor: enclosureColor)
    }

    var memory: SessionMemory {
        SessionMemory(
            quality: quality,
            observes: observes,
            sharesClipboard: sharesClipboard,
            resolutionScale: resolutionScale,
            display: displaySelection,
            usesHDR: usesHDR,
            receivesAudio: receivesAudio,
            sendsAudio: sendsAudio,
            windowSize: windowWidth > 0 && windowHeight > 0 ? CGSize(width: windowWidth, height: windowHeight) : nil,
            locksPointer: locksPointer,
            usesNativeTouch: usesNativeTouch
        )
    }

    mutating func remember(_ memory: SessionMemory) {
        quality = memory.quality
        observes = memory.observes
        sharesClipboard = memory.sharesClipboard
        resolutionScale = memory.resolutionScale
        displaySelection = memory.display
        usesHDR = memory.usesHDR
        receivesAudio = memory.receivesAudio
        sendsAudio = memory.sendsAudio
        windowWidth = memory.windowSize.map { Double($0.width) } ?? 0
        windowHeight = memory.windowSize.map { Double($0.height) } ?? 0
        locksPointer = memory.locksPointer
        usesNativeTouch = memory.usesNativeTouch
    }

    mutating func apply(_ device: DeviceInfo) {
        model = device.model
        if !device.enclosureColor.isEmpty {
            enclosureColor = device.enclosureColor
        }
    }
}

extension ComputerStore {
    func setLocalBitrateCap(_ capMbps: Int?, for computerID: UUID, endpointID: UUID? = nil) throws {
        try AppDatabase.shared.write { db in
            guard var computer = try Computer.fetchOne(db, key: computerID) else { return }
            var updatedPrimary = false
            var updatedAdditional = false
            if let endpointID {
                if endpointID == computer.id {
                    if computer.networkQuality == .localNetwork {
                        computer.primaryLocalBitrateCapMbps = capMbps
                        updatedPrimary = true
                    }
                } else if let index = computer.additionalEndpoints.firstIndex(where: { $0.id == endpointID }) {
                    if computer.additionalEndpoints[index].quality == .localNetwork {
                        computer.additionalEndpoints[index].localBitrateCapMbps = capMbps
                        updatedAdditional = true
                    }
                } else if computer.networkQuality == .localNetwork {
                    computer.primaryLocalBitrateCapMbps = capMbps
                    updatedPrimary = true
                }
            } else {
                if computer.networkQuality == .localNetwork {
                    computer.primaryLocalBitrateCapMbps = capMbps
                    updatedPrimary = true
                }
                for index in computer.additionalEndpoints.indices where computer.additionalEndpoints[index].quality == .localNetwork {
                    computer.additionalEndpoints[index].localBitrateCapMbps = capMbps
                    updatedAdditional = true
                }
            }
            guard updatedPrimary || updatedAdditional else { return }
            try computer.save(db)
            if updatedPrimary {
                LocalBitrateCapPreferences.setCap(computer.primaryLocalBitrateCapMbps, for: computer.id)
            }
        }
    }
}

nonisolated enum RemoteProtocol: String, Codable, Sendable {
    case vnc
    case rdp

    var defaultPort: Int {
        switch self {
        case .vnc: 5900
        case .rdp: 3389
        }
    }
}

nonisolated enum SessionQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case adaptive
    case full

    var id: Self { self }
}
