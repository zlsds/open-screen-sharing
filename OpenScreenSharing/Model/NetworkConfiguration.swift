import Darwin
import Foundation

nonisolated enum NetworkQuality: String, Codable, Sendable {
    case localNetwork
    /// The mode-5 reply sets 6 Mbit/s maximum and 0.333 minimum (observed on iPad17,1, iPadOS 27.2 24B5099f).
    case internet
}

nonisolated enum StreamBandMode: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case automatic
    case multiBand
    case singleBand

    var id: Self { self }
}

nonisolated enum StreamBandPreferences {
    private static let defaultsKey = "endpointStreamBandModes"
    private static let lock = NSLock()

    static func mode(for endpointID: UUID) -> StreamBandMode? {
        lock.lock()
        defer { lock.unlock() }
        guard let map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String],
            let rawValue = map[endpointID.uuidString]
        else { return nil }
        return StreamBandMode(rawValue: rawValue)
    }

    static func setMode(_ mode: StreamBandMode?, for endpointID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        var map = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
        if let mode {
            map[endpointID.uuidString] = mode.rawValue
        } else {
            map.removeValue(forKey: endpointID.uuidString)
        }
        if map.isEmpty {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        } else {
            UserDefaults.standard.set(map, forKey: defaultsKey)
        }
    }

    static func removeModes(for endpointIDs: [UUID]) {
        guard !endpointIDs.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] else { return }
        var changed = false
        for id in endpointIDs {
            if map.removeValue(forKey: id.uuidString) != nil {
                changed = true
            }
        }
        guard changed else { return }
        if map.isEmpty {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        } else {
            UserDefaults.standard.set(map, forKey: defaultsKey)
        }
    }
}

nonisolated enum RemoteChromaPreferences {
    private static let defaultsKey = "endpointInternetFullChroma"
    private static let lock = NSLock()

    static func isEnabled(for endpointID: UUID) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        guard let map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Bool] else { return nil }
        return map[endpointID.uuidString]
    }

    static func setEnabled(_ enabled: Bool?, for endpointID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        var map = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Bool]) ?? [:]
        if let enabled {
            map[endpointID.uuidString] = enabled
        } else {
            map.removeValue(forKey: endpointID.uuidString)
        }
        if map.isEmpty {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        } else {
            UserDefaults.standard.set(map, forKey: defaultsKey)
        }
    }

    static func removePreferences(for endpointIDs: [UUID]) {
        guard !endpointIDs.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Bool] else { return }
        var changed = false
        for id in endpointIDs {
            if map.removeValue(forKey: id.uuidString) != nil {
                changed = true
            }
        }
        guard changed else { return }
        if map.isEmpty {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        } else {
            UserDefaults.standard.set(map, forKey: defaultsKey)
        }
    }
}

nonisolated enum ChromaSampling: Sendable {
    case yuv420
    case yuv444

    // AVConference mode 7 picks 444f from {420f, 444f}, and 420f from {420f}, in HDR modes 0 and 3
    // (AVConference 2235.63.5.2, macOS 27.0.1 26A434, UUID 93D8C8C0-8B9C-3A5E-A47D-01B5FAF73E1B,
    // -[AVCMediaStreamNegotiator pickBestPixelFormatFromSet:forPayload:] 0x1c12e22a0..0x1c12e24bc,
    // _AVCPixelFormatPreferenceListIPadCompanion 0x1e577943c, _AVCPixelFormatPreferenceListIPadCompanionHDR 0x1e5779444;
    // AVConference 2260.14.1, macOS 27.2 26B5101f, UUID EDFB99EF-2F5E-35DD-8E63-089CBD102EFE,
    // -[AVCMediaStreamNegotiator pickBestPixelFormatFromSet:forPayload:] 0x1c0956090..0x1c09562ac,
    // _AVCPixelFormatPreferenceListIPadCompanion 0x1ec938d74, _AVCPixelFormatPreferenceListIPadCompanionHDR 0x1ec938d7c).
    func pixelFormats(available: Int32) -> Int32 {
        switch self {
        case .yuv420:
            return available & 0x07
        case .yuv444:
            return available
        }
    }
}

nonisolated struct NetworkConfiguration: Codable, Hashable, Sendable {
    static let bandwidthRangeMbps = 5...60
    static let defaultBandwidthMbps = 15
    static let gamingMaximumBitrateMbps = 35
    static let lanGamingModeDefaultsKey = "lowLatencyGamingMode"
    static let defaultStreamBandModeDefaultsKey = "defaultStreamBandMode"
    static let defaultInternetFullChromaDefaultsKey = "defaultInternetFullChroma"

    static var defaultInternetFullChroma: Bool {
        get { UserDefaults.standard.bool(forKey: defaultInternetFullChromaDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultInternetFullChromaDefaultsKey) }
    }

    static var defaultStreamBandMode: StreamBandMode {
        get {
            if let rawValue = UserDefaults.standard.string(forKey: defaultStreamBandModeDefaultsKey),
                let mode = StreamBandMode(rawValue: rawValue)
            {
                return mode
            }
            return UserDefaults.standard.bool(forKey: lanGamingModeDefaultsKey) ? .singleBand : .automatic
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultStreamBandModeDefaultsKey)
            UserDefaults.standard.set(newValue == .singleBand, forKey: lanGamingModeDefaultsKey)
        }
    }

    static var isLowLatencyGamingModeEnabled: Bool {
        get { defaultStreamBandMode == .singleBand }
        set { defaultStreamBandMode = newValue ? .singleBand : .automatic }
    }

    var quality: NetworkQuality = .localNetwork
    var internetHighDefinition = false
    var internetBandwidthMbps = defaultBandwidthMbps
    var lowLatencyGamingMode = false
    var streamBandMode: StreamBandMode? = nil
    var internetFullChroma: Bool? = nil

    init(
        quality: NetworkQuality = .localNetwork,
        internetHighDefinition: Bool = false,
        internetBandwidthMbps: Int = defaultBandwidthMbps,
        lowLatencyGamingMode: Bool = false,
        streamBandMode: StreamBandMode? = nil,
        internetFullChroma: Bool? = nil
    ) {
        self.quality = quality
        self.internetHighDefinition = internetHighDefinition
        self.internetBandwidthMbps = internetBandwidthMbps
        self.lowLatencyGamingMode = lowLatencyGamingMode
        self.streamBandMode = streamBandMode
        self.internetFullChroma = internetFullChroma
    }

    private enum CodingKeys: String, CodingKey {
        case quality, internetHighDefinition, internetBandwidthMbps, lowLatencyGamingMode, streamBandMode, internetFullChroma
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        quality = try container.decodeIfPresent(NetworkQuality.self, forKey: .quality) ?? .localNetwork
        internetHighDefinition = try container.decodeIfPresent(Bool.self, forKey: .internetHighDefinition) ?? false
        internetBandwidthMbps = try container.decodeIfPresent(Int.self, forKey: .internetBandwidthMbps) ?? Self.defaultBandwidthMbps
        lowLatencyGamingMode = try container.decodeIfPresent(Bool.self, forKey: .lowLatencyGamingMode) ?? false
        let decodedMode = try container.decodeIfPresent(StreamBandMode.self, forKey: .streamBandMode)
        if let decodedMode {
            streamBandMode = decodedMode
        } else if lowLatencyGamingMode {
            streamBandMode = .singleBand
        } else {
            streamBandMode = nil
        }
        internetFullChroma = try container.decodeIfPresent(Bool.self, forKey: .internetFullChroma)
    }

    static func defaultConfiguration(for kind: AddressKind) -> NetworkConfiguration {
        switch kind {
        case .privateNetwork:
            NetworkConfiguration(quality: .localNetwork)
        case .tailscale:
            NetworkConfiguration(quality: .internet, internetHighDefinition: true, internetBandwidthMbps: defaultBandwidthMbps)
        case .publicNetwork:
            NetworkConfiguration(quality: .internet)
        }
    }

    var resolvedStreamBandMode: StreamBandMode {
        streamBandMode ?? (lowLatencyGamingMode ? .singleBand : Self.defaultStreamBandMode)
    }

    var resolvedInternetFullChroma: Bool {
        internetFullChroma ?? Self.defaultInternetFullChroma
    }

    func isOffSubnetFallback(for address: ComputerAddress) -> Bool {
        guard quality == .localNetwork, let target = address.privateIPv4Address, let subnets = IPv4Subnet.active() else {
            return false
        }
        return !subnets.contains(where: { $0.contains(target) })
    }

    func effectiveConfiguration(
        for address: ComputerAddress,
        viaProxyTunnel: Bool = false,
        isExpensiveOrConstrained: Bool = false
    ) -> Self {
        if isOffSubnetFallback(for: address) {
            return NetworkConfiguration(
                quality: .internet,
                internetHighDefinition: true,
                internetBandwidthMbps: internetBandwidthMbps,
                internetFullChroma: internetFullChroma
            )
        }
        var resolved = self
        if resolved.quality == .localNetwork {
            let mode = resolved.resolvedStreamBandMode
            // Explicit single-band mode enables low-latency gaming presentation & 4:2:0/35 Mbps.
            // Automatic proxy/Tailscale/expensive/constrained single-band keeps the normal LAN presentation
            // profile while negotiating single-band 4:2:0/35 Mbps transport options via `isSingleBandLocal`.
            resolved.streamBandMode = mode
            switch mode {
            case .singleBand:
                resolved.lowLatencyGamingMode = true
            case .multiBand:
                resolved.lowLatencyGamingMode = false
            case .automatic:
                if resolved.lowLatencyGamingMode {
                    resolved.streamBandMode = .singleBand
                } else if viaProxyTunnel || address.kind == .tailscale || isExpensiveOrConstrained {
                    resolved.streamBandMode = .singleBand
                }
            }
        }
        return resolved
    }

    func usesAutoProxyTunnelSingleBand(for address: ComputerAddress) -> Bool {
        quality == .localNetwork && resolvedStreamBandMode == .automatic && address.kind != .tailscale
    }

    var isLocalGaming: Bool { quality == .localNetwork && lowLatencyGamingMode }

    var isSingleBandLocal: Bool { quality == .localNetwork && resolvedStreamBandMode == .singleBand }

    var isInternetHighDefinition: Bool { quality == .internet && internetHighDefinition }

    var usesCoreDevice: Bool { quality == .internet && !internetHighDefinition }

    var bands: Int { quality == .localNetwork && resolvedStreamBandMode != .singleBand ? 4 : 1 }

    var schedulesPresentation: Bool { true }

    var bandwidthMbps: Int {
        min(max(internetBandwidthMbps, Self.bandwidthRangeMbps.lowerBound), Self.bandwidthRangeMbps.upperBound)
    }

    var maximumBitrate: Int64 {
        if isSingleBandLocal || isLocalGaming {
            return Int64(Self.gamingMaximumBitrateMbps) * 1_000_000
        }
        return quality == .internet && internetHighDefinition ? Int64(bandwidthMbps) * 1_000_000 : 0
    }

    /// Mode 5 negotiated 4:2:0 (observed on iPad17,1, iPadOS 27.2 24B5099f).
    /// Single-band local streams (both explicit gaming mode and automatic proxy/Tailscale single-band)
    /// also select 4:2:0 on Mode 7 (35 Mbps cap) to cut packet rate and HOL stalls.
    /// Internet High Definition (including Tailscale and off-subnet fallback) defaults to 4:2:0
    /// unless the user explicitly enables `internetFullChroma` (4:4:4).
    var chroma: ChromaSampling {
        if usesCoreDevice || isSingleBandLocal || isLocalGaming {
            return .yuv420
        }
        if isInternetHighDefinition {
            return resolvedInternetFullChroma ? .yuv444 : .yuv420
        }
        return .yuv444
    }
}

private nonisolated struct IPv4Subnet {
    let address: UInt32
    let netmask: UInt32

    func contains(_ target: UInt32) -> Bool {
        address & netmask == target & netmask
    }

    static func active() -> [Self]? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }

        var subnets: [Self] = []
        var current = head
        while let entry = current?.pointee {
            current = entry.ifa_next
            guard let name = entry.ifa_name,
                let address = ipv4Value(entry.ifa_addr), let netmask = ipv4Value(entry.ifa_netmask, allowsCompactMask: true),
                netmask != 0,
                isPhysicalInterface(String(cString: name), flags: entry.ifa_flags, address: address)
            else { continue }
            subnets.append(Self(address: address, netmask: netmask))
        }
        return subnets
    }

    private static let hotspotSubnet = IPv4Subnet(address: 0xAC14_0A00, netmask: 0xFFFF_FF00)

    private static func isPhysicalInterface(_ name: String, flags: UInt32, address: UInt32) -> Bool {
        let required = UInt32(IFF_UP | IFF_RUNNING)
        let excluded = UInt32(IFF_LOOPBACK | IFF_POINTOPOINT)
        guard flags & required == required && flags & excluded == 0 else { return false }
        if name.hasPrefix("bridge") {
            return hotspotSubnet.contains(address)
        }
        return !["ap", "awdl", "llw", "anpi", "pdp_ip"].contains(where: { name.hasPrefix($0) })
    }

    private static func ipv4Value(_ address: UnsafePointer<sockaddr>?, allowsCompactMask: Bool = false) -> UInt32? {
        guard let address, address.pointee.sa_family == sa_family_t(AF_INET),
            let offset = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr)
        else { return nil }
        // Darwin can omit the trailing zero bytes of a netmask from sa_len.
        let width = MemoryLayout<in_addr>.size
        let count = min(Int(address.pointee.sa_len) - offset, width)
        guard count > 0, allowsCompactMask || count == width else { return nil }
        let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(address).advanced(by: offset), count: count)
        let value = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return value << ((width - count) * 8)
    }
}
