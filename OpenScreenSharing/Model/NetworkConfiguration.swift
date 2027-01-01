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

nonisolated enum LocalBitrateCapPreferences {
    private static let defaultsKey = "endpointLocalBitrateCapMbps"
    private static let lock = NSLock()

    static func cap(for endpointID: UUID) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Int] else { return nil }
        return map[endpointID.uuidString]
    }

    static func setCap(_ capMbps: Int?, for endpointID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        var map = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Int]) ?? [:]
        if let capMbps {
            map[endpointID.uuidString] = capMbps
        } else {
            map.removeValue(forKey: endpointID.uuidString)
        }
        if map.isEmpty {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        } else {
            UserDefaults.standard.set(map, forKey: defaultsKey)
        }
    }

    static func removeCaps(for endpointIDs: [UUID]) {
        guard !endpointIDs.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Int] else { return }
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
    static let localBitrateCapPresetsMbps: [Int] = [8, 10, 12, 15, 20, 25, 35]
    static let gamingMaximumBitrateMbps = 35
    static let proxyTunnelMaximumBitrateMbps = 15
    static let expensiveInternetMaximumBitrateMbps = 10
    static let constrainedMaximumBitrateMbps = 8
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
    var localBitrateCapMbps: Int? = nil
    var internetFullChroma: Bool? = nil
    var adaptiveBitrateCapMbps: Int? = nil

    init(
        quality: NetworkQuality = .localNetwork,
        internetHighDefinition: Bool = false,
        internetBandwidthMbps: Int = defaultBandwidthMbps,
        lowLatencyGamingMode: Bool = false,
        streamBandMode: StreamBandMode? = nil,
        localBitrateCapMbps: Int? = nil,
        internetFullChroma: Bool? = nil,
        adaptiveBitrateCapMbps: Int? = nil
    ) {
        self.quality = quality
        self.internetHighDefinition = internetHighDefinition
        self.internetBandwidthMbps = internetBandwidthMbps
        self.lowLatencyGamingMode = lowLatencyGamingMode
        self.streamBandMode = streamBandMode
        self.localBitrateCapMbps = localBitrateCapMbps
        self.internetFullChroma = internetFullChroma
        self.adaptiveBitrateCapMbps = adaptiveBitrateCapMbps
    }

    private enum CodingKeys: String, CodingKey {
        case quality, internetHighDefinition, internetBandwidthMbps, lowLatencyGamingMode, streamBandMode, localBitrateCapMbps, internetFullChroma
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
        localBitrateCapMbps = try container.decodeIfPresent(Int.self, forKey: .localBitrateCapMbps)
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

    var resolvedLocalBitrateCapMbps: Int? {
        guard let raw = localBitrateCapMbps else { return nil }
        return min(max(raw, Self.bandwidthRangeMbps.lowerBound), Self.bandwidthRangeMbps.upperBound)
    }

    var resolvedInternetFullChroma: Bool {
        internetFullChroma ?? Self.defaultInternetFullChroma
    }

    static func refreshActiveLocalSubnetsAsync(invalidate: Bool = false) {
        CachedLocalSubnets.shared.refreshAsync(invalidate: invalidate)
    }

    func isOffSubnetFallback(for address: ComputerAddress) -> Bool {
        guard quality == .localNetwork, let target = address.privateIPv4Address, let subnets = IPv4Subnet.active() else {
            return false
        }
        return !subnets.contains(where: { $0.contains(target) })
    }

    /// Non-blocking subnet check for UI menus/toolbar state; never calls `getifaddrs()` on the caller's thread.
    func isOffSubnetFallbackForUI(for address: ComputerAddress) -> Bool {
        guard quality == .localNetwork, let target = address.privateIPv4Address, let subnets = CachedLocalSubnets.shared.currentForUI() else {
            return false
        }
        return !subnets.contains(where: { $0.contains(target) })
    }

    func effectiveConfiguration(
        for address: ComputerAddress,
        viaProxyTunnel: Bool = false,
        isExpensiveOrConstrained: Bool = false,
        isConstrained: Bool = false
    ) -> Self {
        let constrained = isConstrained
        let expensiveOrConstrained = isExpensiveOrConstrained || constrained
        if isOffSubnetFallback(for: address) {
            let cappedBandwidth: Int
            if constrained {
                cappedBandwidth = min(bandwidthMbps, Self.constrainedMaximumBitrateMbps)
            } else if expensiveOrConstrained {
                cappedBandwidth = min(bandwidthMbps, Self.expensiveInternetMaximumBitrateMbps)
            } else if viaProxyTunnel {
                cappedBandwidth = min(bandwidthMbps, Self.proxyTunnelMaximumBitrateMbps)
            } else {
                cappedBandwidth = internetBandwidthMbps
            }
            return NetworkConfiguration(
                quality: .internet,
                internetHighDefinition: true,
                internetBandwidthMbps: cappedBandwidth,
                internetFullChroma: internetFullChroma
            )
        }
        var resolved = self
        resolved.adaptiveBitrateCapMbps = nil
        if resolved.quality == .localNetwork {
            let mode = resolved.resolvedStreamBandMode
            // Explicit single-band mode enables low-latency gaming presentation & 4:2:0/35 Mbps.
            // Automatic proxy/Tailscale/expensive/constrained single-band keeps the normal LAN presentation
            // profile while capping bitrate to match the underlying link instead of gaming 35 Mbps.
            resolved.streamBandMode = mode
            switch mode {
            case .singleBand:
                resolved.lowLatencyGamingMode = true
                if constrained {
                    resolved.adaptiveBitrateCapMbps = min(Self.constrainedMaximumBitrateMbps, resolved.bandwidthMbps)
                } else if expensiveOrConstrained {
                    resolved.adaptiveBitrateCapMbps = min(Self.expensiveInternetMaximumBitrateMbps, resolved.bandwidthMbps)
                } else if viaProxyTunnel {
                    resolved.adaptiveBitrateCapMbps = min(Self.proxyTunnelMaximumBitrateMbps, resolved.bandwidthMbps)
                }
            case .multiBand:
                resolved.lowLatencyGamingMode = false
                if constrained {
                    resolved.adaptiveBitrateCapMbps = min(Self.constrainedMaximumBitrateMbps, resolved.bandwidthMbps)
                } else if expensiveOrConstrained {
                    resolved.adaptiveBitrateCapMbps = min(Self.expensiveInternetMaximumBitrateMbps, resolved.bandwidthMbps)
                } else if viaProxyTunnel {
                    resolved.adaptiveBitrateCapMbps = min(Self.proxyTunnelMaximumBitrateMbps, resolved.bandwidthMbps)
                }
            case .automatic:
                if resolved.lowLatencyGamingMode {
                    resolved.streamBandMode = .singleBand
                    if constrained {
                        resolved.adaptiveBitrateCapMbps = min(Self.constrainedMaximumBitrateMbps, resolved.bandwidthMbps)
                    } else if expensiveOrConstrained {
                        resolved.adaptiveBitrateCapMbps = min(Self.expensiveInternetMaximumBitrateMbps, resolved.bandwidthMbps)
                    } else if viaProxyTunnel {
                        resolved.adaptiveBitrateCapMbps = min(Self.proxyTunnelMaximumBitrateMbps, resolved.bandwidthMbps)
                    }
                } else if constrained {
                    resolved.streamBandMode = .singleBand
                    resolved.adaptiveBitrateCapMbps = min(Self.constrainedMaximumBitrateMbps, resolved.bandwidthMbps)
                } else if viaProxyTunnel || address.kind == .tailscale || expensiveOrConstrained {
                    resolved.streamBandMode = .singleBand
                    let baseCap =
                        expensiveOrConstrained
                        ? Self.expensiveInternetMaximumBitrateMbps
                        : Self.proxyTunnelMaximumBitrateMbps
                    resolved.adaptiveBitrateCapMbps = min(baseCap, resolved.bandwidthMbps)
                }
            }
            if let userCap = resolved.resolvedLocalBitrateCapMbps {
                resolved.adaptiveBitrateCapMbps = resolved.adaptiveBitrateCapMbps.map { min($0, userCap) } ?? userCap
                if mode == .automatic, !resolved.lowLatencyGamingMode, userCap <= Self.proxyTunnelMaximumBitrateMbps {
                    resolved.streamBandMode = .singleBand
                }
            }
        } else if resolved.quality == .internet && resolved.internetHighDefinition {
            if constrained {
                resolved.internetBandwidthMbps = min(resolved.bandwidthMbps, Self.constrainedMaximumBitrateMbps)
            } else if expensiveOrConstrained {
                resolved.internetBandwidthMbps = min(resolved.bandwidthMbps, Self.expensiveInternetMaximumBitrateMbps)
            } else if viaProxyTunnel {
                resolved.internetBandwidthMbps = min(resolved.bandwidthMbps, Self.proxyTunnelMaximumBitrateMbps)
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

    var singleBandMaximumBitrate: Int64 {
        singleBandMaximumBitrate(isConstrained: false)
    }

    func singleBandMaximumBitrate(isConstrained: Bool) -> Int64 {
        let bitrate: Int64
        if let adaptiveBitrateCapMbps {
            let cap = isConstrained ? min(adaptiveBitrateCapMbps, Self.constrainedMaximumBitrateMbps) : adaptiveBitrateCapMbps
            let capped = quality == .internet ? min(cap, bandwidthMbps) : cap
            bitrate = Int64(capped) * 1_000_000
        } else if isConstrained {
            bitrate = Int64(min(Self.constrainedMaximumBitrateMbps, bandwidthMbps)) * 1_000_000
        } else if isSingleBandLocal || isLocalGaming {
            bitrate = Int64(Self.gamingMaximumBitrateMbps) * 1_000_000
        } else {
            bitrate = Int64(min(Self.proxyTunnelMaximumBitrateMbps, bandwidthMbps)) * 1_000_000
        }
        if quality == .localNetwork, let userCap = resolvedLocalBitrateCapMbps {
            return min(bitrate, Int64(userCap) * 1_000_000)
        }
        return bitrate
    }

    var maximumBitrate: Int64 {
        let bitrate: Int64
        if let adaptiveBitrateCapMbps {
            bitrate = Int64(adaptiveBitrateCapMbps) * 1_000_000
        } else if isSingleBandLocal || isLocalGaming {
            bitrate = Int64(Self.gamingMaximumBitrateMbps) * 1_000_000
        } else if quality == .internet && internetHighDefinition {
            bitrate = Int64(bandwidthMbps) * 1_000_000
        } else {
            bitrate = 0
        }
        if quality == .localNetwork, let userCap = resolvedLocalBitrateCapMbps {
            let cap = Int64(userCap) * 1_000_000
            return bitrate == 0 ? cap : min(bitrate, cap)
        }
        return bitrate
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

private nonisolated final class CachedLocalSubnets: @unchecked Sendable {
    static let shared = CachedLocalSubnets()

    private let lock = NSLock()
    private let refreshQueue = DispatchQueue(label: "io.nekohasekai.screensharing.local-subnets", qos: .utility)
    private var cached: [IPv4Subnet]?
    private var hasLoaded = false
    private var generation: UInt64 = 0
    private var lastLoadedGeneration: UInt64 = 0
    private var refreshInFlight = false
    private var pendingRefresh = false
    private var lastRefreshUptime: TimeInterval = 0
    private static let staleTTL: TimeInterval = 30

    func currentForUI() -> [IPv4Subnet]? {
        let now = ProcessInfo.processInfo.systemUptime
        let snapshot: [IPv4Subnet]?
        let shouldRefresh: Bool
        lock.lock()
        snapshot = hasLoaded ? cached : nil
        shouldRefresh = !hasLoaded || lastLoadedGeneration != generation || (now - lastRefreshUptime >= Self.staleTTL)
        lock.unlock()

        if shouldRefresh {
            refreshAsync()
        }
        return snapshot
    }

    func refreshAsync(invalidate: Bool = false) {
        lock.lock()
        if invalidate {
            generation &+= 1
        }
        if refreshInFlight {
            pendingRefresh = true
            lock.unlock()
            return
        }
        refreshInFlight = true
        lock.unlock()

        refreshQueue.async { [self] in
            self.drainRefreshLoop()
        }
    }

    private func drainRefreshLoop() {
        while true {
            lock.lock()
            let capturedGeneration = generation
            pendingRefresh = false
            lock.unlock()

            let subnets = IPv4Subnet.active()
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            if capturedGeneration >= lastLoadedGeneration {
                cached = subnets
                hasLoaded = true
                lastLoadedGeneration = capturedGeneration
                lastRefreshUptime = now
            }
            let needsAnotherPass = pendingRefresh || generation > lastLoadedGeneration
            if !needsAnotherPass {
                refreshInFlight = false
                lock.unlock()
                return
            }
            lock.unlock()
        }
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
