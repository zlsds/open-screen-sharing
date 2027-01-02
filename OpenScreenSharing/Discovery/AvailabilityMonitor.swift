import Darwin
import Foundation
import Network
import Perception
import dnssd

nonisolated struct NetworkPathSnapshot: Equatable, Sendable {
    var isSatisfied: Bool
    var isExpensive: Bool = false
    var isConstrained: Bool = false
    var interfaceSignature: [String]
}

final class NetworkPathMonitor {
    static let shared = NetworkPathMonitor()

    private nonisolated static let queue = DispatchQueue(label: "io.nekohasekai.screensharing.path-monitor", qos: .utility)

    private(set) var currentPath: NetworkPathSnapshot?
    private var monitor: NWPathMonitor?
    private var monitorGeneration: UInt64 = 0
    private var observers: [UUID: (NetworkPathSnapshot, NetworkPathSnapshot?) -> Void] = [:]

    var isSatisfied: Bool {
        currentPath?.isSatisfied ?? true
    }

    var isExpensive: Bool {
        currentPath?.isExpensive ?? false
    }

    var isConstrained: Bool {
        currentPath?.isConstrained ?? false
    }

    @discardableResult
    func addObserver(_ handler: @escaping (NetworkPathSnapshot, NetworkPathSnapshot?) -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        startIfNeeded()
        return id
    }

    func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
        if observers.isEmpty {
            monitorGeneration &+= 1
            monitor?.cancel()
            monitor = nil
            currentPath = nil
        }
    }

    private func startIfNeeded() {
        guard monitor == nil else { return }
        monitorGeneration &+= 1
        let generation = monitorGeneration
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let snapshot = Self.snapshot(for: path)
            Task { @MainActor in
                guard let self, self.monitorGeneration == generation else { return }
                let previous = self.currentPath
                guard previous != snapshot else { return }
                self.currentPath = snapshot
                for observer in Array(self.observers.values) {
                    observer(snapshot, previous)
                }
            }
        }
        self.monitor = monitor
        monitor.start(queue: Self.queue)
    }

    private nonisolated static func snapshot(for path: NWPath) -> NetworkPathSnapshot {
        let signature = path.availableInterfaces.map { "\($0.index):\($0.name)" }
        return NetworkPathSnapshot(
            isSatisfied: path.status == .satisfied,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            interfaceSignature: signature
        )
    }
}

nonisolated enum ComputerAvailability: Hashable, Sendable {
    case available
    case unavailable
}

nonisolated enum AddressPathClassifier {
    static func isTailscaleDomain(_ host: String) -> Bool {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        while trimmed.hasSuffix(".") {
            trimmed.removeLast()
        }
        return trimmed.hasSuffix(".ts.net") || trimmed.hasSuffix(".tailscale.net")
    }

    static func isAmbiguousHost(_ host: String) -> Bool {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        while trimmed.hasSuffix(".") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return true }
        if trimmed == "localhost" { return false }
        if trimmed.hasSuffix(".ts.net") || trimmed.hasSuffix(".tailscale.net") {
            return true
        }
        let unzoned = trimmed.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        if let ipv4 = IPv4Address(unzoned) {
            return isFakeIPv4(Array(ipv4.rawValue))
        }
        if let ipv6 = IPv6Address(unzoned) {
            let bytes = Array(ipv6.rawValue)
            if bytes.count == 16, bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
                return isFakeIPv4(Array(bytes[12..<16]))
            }
            return false
        }
        if trimmed.hasSuffix(".local")
            || trimmed.hasSuffix(".home.arpa")
            || trimmed.hasSuffix(".lan")
            || trimmed.hasSuffix(".internal")
            || trimmed.hasSuffix(".localdomain")
        {
            return false
        }
        // Single-label short hostname may resolve differently via search domain, MagicDNS, or Go route resolver.
        return !trimmed.contains(".")
    }

    static func isPeerToPeerZone(_ host: String) -> Bool {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        guard let percentIndex = trimmed.firstIndex(of: "%") else {
            return false
        }
        var zone = String(trimmed[trimmed.index(after: percentIndex)...])
        if zone.hasPrefix("25") {
            let unescaped = String(zone.dropFirst(2))
            if unescaped.hasPrefix("awdl") || unescaped.hasPrefix("llw") {
                zone = unescaped
            }
        }
        return zone.hasPrefix("awdl") || zone.hasPrefix("llw")
    }

    private static func isFakeIPv4(_ bytes: [UInt8]) -> Bool {
        // RFC 2544 benchmark range commonly used by Surge/Clash/mihomo FakeIP: 198.18.0.0/15.
        bytes.count == 4 && bytes[0] == 198 && (bytes[1] & 0xfe) == 18
    }
}

nonisolated final class VerifiedRouteRegistry: @unchecked Sendable {
    nonisolated struct Entry: Equatable, Sendable {
        let pathSignature: [String]
        let viaProxyTunnel: Bool
    }

    static let shared = VerifiedRouteRegistry()

    private nonisolated struct TailscaleInterfaceCache: Sendable {
        let pathSignature: [String]
        let hasInterface: Bool
    }

    private let entries = LockedState<[String: Entry]>(initialState: [:])
    private let tailscaleInterfaceCache = LockedState<TailscaleInterfaceCache?>(initialState: nil)

    private static func key(for address: ComputerAddress) -> String {
        var host = address.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        let formatted = host.contains(":") ? "[\(host)]" : host
        return "\(formatted):\(address.port)"
    }

    func record(address: ComputerAddress, viaProxyTunnel: Bool, path: NetworkPathSnapshot?) {
        guard let path else { return }
        let entry = Entry(pathSignature: path.interfaceSignature, viaProxyTunnel: viaProxyTunnel)
        entries.withLock { $0[Self.key(for: address)] = entry }
    }

    func entry(for address: ComputerAddress, on path: NetworkPathSnapshot?) -> Entry? {
        guard let path else { return nil }
        let key = Self.key(for: address)
        return entries.withLock { map in
            guard let entry = map[key], entry.pathSignature == path.interfaceSignature else { return nil }
            return entry
        }
    }

    func hasLocalTailscaleInterface(for path: NetworkPathSnapshot?) -> Bool {
        if let signature = path?.interfaceSignature,
           let cached = tailscaleInterfaceCache.withLock({ $0 }),
           cached.pathSignature == signature
        {
            return cached.hasInterface
        }
        let detected = Self.detectLocalTailscaleInterface()
        if let signature = path?.interfaceSignature {
            tailscaleInterfaceCache.withLock {
                $0 = TailscaleInterfaceCache(pathSignature: signature, hasInterface: detected)
            }
        }
        return detected
    }

    func isPathUnverified(address: ComputerAddress, on path: NetworkPathSnapshot?) -> Bool {
        // On Surge Native Tailscale (no local Tailscale utun), Go skips Quad100 and dials MagicDNS
        // hostnames through the exact same system DNS / Surge path as Swift NWConnection. Because
        // AvailabilityProbe measures full RFB greeting arrival, the measured path matches sessions.
        if AddressPathClassifier.isTailscaleDomain(address.host) {
            return hasLocalTailscaleInterface(for: path)
        }
        // Other ambiguous hosts (FakeIP literals, single-label short names) cannot prove path equivalence.
        if AddressPathClassifier.isAmbiguousHost(address.host) {
            return true
        }
        return entry(for: address, on: path)?.viaProxyTunnel ?? false
    }

    func clear() {
        entries.withLock { $0.removeAll() }
        tailscaleInterfaceCache.withLock { $0 = nil }
    }

    private static func detectLocalTailscaleInterface() -> Bool {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&pointer) == 0, let first = pointer else { return false }
        defer { Darwin.freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr
            else { continue }
            if let rawName = current.pointee.ifa_name {
                let ifName = String(cString: rawName)
                if ifName.hasPrefix("pdp_ip") {
                    continue
                }
            }
            let family = Int32(addr.pointee.sa_family)
            if family == AF_INET {
                let raw = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let ip = UInt32(bigEndian: raw)
                let b0 = UInt8((ip >> 24) & 0xFF)
                let b1 = UInt8((ip >> 16) & 0xFF)
                let b2 = UInt8((ip >> 8) & 0xFF)
                let b3 = UInt8(ip & 0xFF)
                if b0 == 100 && (b1 & 0xC0) == 64 && !(b1 == 100 && b2 == 100 && b3 == 100) {
                    return true
                }
            } else if family == AF_INET6 {
                var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                let bytes = withUnsafeBytes(of: &sin6) { Array($0) }
                if bytes.count == 16,
                   bytes[0] == 0xFD, bytes[1] == 0x7A,
                   bytes[2] == 0x11, bytes[3] == 0x5C,
                   bytes[4] == 0xA1, bytes[5] == 0xE0
                {
                    let isQuad100V6 = bytes[6..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 0x53
                    if !isQuad100V6 {
                        return true
                    }
                }
            }
        }
        return false
    }
}

nonisolated struct LatencySample: Equatable, Sendable {
    let milliseconds: Int
    let sampledAtUptime: TimeInterval
    let sampledDate: Date
    let answer: AvailabilityProbe.Answer
    let isPathUnverified: Bool
    let pathGeneration: UInt64
}

nonisolated enum LatencyDisplay: Equatable, Sendable {
    case measured(
        milliseconds: Int,
        sampledDate: Date,
        sourceHost: String?,
        isFastestSampled: Bool,
        isPathUnverified: Bool
    )
    case expired(sampledDate: Date, sourceHost: String?)
    case unmeasured
}

final class NonAppleServerStore {
    private let loadNew: () -> Set<String>
    private let saveNew: (Set<String>) -> Bool
    private let loadLegacy: () -> Set<String>
    private let removeLegacy: () -> Void
    private var hasMigratedLegacy = false
    private var cached: Set<String> = []

    init(
        loadNew: @escaping () -> Set<String>,
        saveNew: @escaping (Set<String>) -> Bool,
        loadLegacy: @escaping () -> Set<String>,
        removeLegacy: @escaping () -> Void
    ) {
        self.loadNew = loadNew
        self.saveNew = saveNew
        self.loadLegacy = loadLegacy
        self.removeLegacy = removeLegacy
    }

    /// One-time migration merges historical `availabilityPingedServers` into the new protected
    /// non-Apple RFB set and removes the legacy key only after the merged set is persisted.
    @discardableResult
    func all() -> Set<String> {
        if !hasMigratedLegacy {
            hasMigratedLegacy = true
            var merged = loadNew()
            let legacy = loadLegacy()
            if !legacy.isEmpty {
                merged.formUnion(legacy)
                if saveNew(merged) {
                    removeLegacy()
                }
            }
            cached = merged
        }
        return cached
    }

    func contains(_ key: String) -> Bool {
        all().contains(key)
    }

    @discardableResult
    func insert(_ key: String) -> Set<String> {
        union([key])
    }

    /// MainActor-serialized union avoids stale-snapshot full-table overwrites between manual
    /// endpoint tests and background monitoring.
    @discardableResult
    func union(_ keys: Set<String>) -> Set<String> {
        var current = all()
        let before = current.count
        current.formUnion(keys)
        if current.count != before {
            cached = current
            _ = saveNew(current)
        }
        return current
    }

    static let shared = NonAppleServerStore(
        loadNew: {
            Set(PreferenceStore.shared.value([String].self, for: AvailabilityMonitor.nonAppleServersKey) ?? [])
        },
        saveNew: { keys in
            PreferenceStore.shared.set(keys.sorted(), for: AvailabilityMonitor.nonAppleServersKey)
        },
        loadLegacy: {
            Set(PreferenceStore.shared.value([String].self, for: AvailabilityMonitor.legacyPingedServersKey) ?? [])
        },
        removeLegacy: {
            PreferenceStore.shared.remove(AvailabilityMonitor.legacyPingedServersKey)
        }
    )

    static func ephemeral(initial: Set<String> = []) -> NonAppleServerStore {
        var stored = initial
        return NonAppleServerStore(
            loadNew: { stored },
            saveNew: { stored = $0; return true },
            loadLegacy: { [] },
            removeLegacy: {}
        )
    }
}

/// With its blacklist enabled, TigerVNC counts banner-only connections until authentication succeeds
/// (tigervnc 086c692, common/rfb/Blacklist.cxx:52-89, common/rfb/VNCServerST.cxx:141-161,
/// common/rfb/VNCServerST.cxx:741-745).
@Perceptible
final class AvailabilityMonitor {
    typealias ProbeFunction = @Sendable (ComputerAddress, RemoteProtocol, TimeInterval) async -> AvailabilityProbe.Result

    private(set) var availability: [ComputerAddress: ComputerAvailability] = [:]
    private(set) var samples: [ComputerAddress: LatencySample] = [:]
    private(set) var expiryTick: UInt64 = 0

    private let nearby: NearbyBrowser
    private let probeFunction: ProbeFunction
    private let nonAppleStore: NonAppleServerStore
    private let verifiedRoutes: VerifiedRouteRegistry
    private let nowUptime: @Sendable () -> TimeInterval
    private let nowDate: @Sendable () -> Date
    private let pathProvider: () -> NetworkPathSnapshot?
    private let observesSystemPath: Bool
    private let skipSessionCloseWait: Bool
    private let probeTimeout: TimeInterval
    private let privateLatencyInterval: TimeInterval
    private let remoteLatencyInterval: TimeInterval
    private let privateSampleTTL: TimeInterval
    private let remoteSampleTTL: TimeInterval
    private let nonAppleCooldown: TimeInterval

    @PerceptionIgnored private var servers: [ComputerAddress: RemoteProtocol] = [:]
    @PerceptionIgnored private var probes: [ComputerAddress: Task<Void, Never>] = [:]
    @PerceptionIgnored private var lastLatencySample: [ComputerAddress: TimeInterval] = [:]
    @PerceptionIgnored private var sampleFreshnessUptime: [ComputerAddress: TimeInterval] = [:]
    @PerceptionIgnored private var expiryTask: Task<Void, Never>?
    @PerceptionIgnored private var activeClients = 0
    @PerceptionIgnored private var nonAppleServers: Set<String>
    @PerceptionIgnored private var lastNonAppleProbeUptime: [String: TimeInterval] = [:]
    @PerceptionIgnored private var pathGeneration: UInt64 = 0
    @PerceptionIgnored private var runGeneration: UInt64 = 0
    @PerceptionIgnored private var lastObservedPath: NetworkPathSnapshot?
    @PerceptionIgnored nonisolated(unsafe) private var pathObserverID: UUID?

    nonisolated static let legacyPingedServersKey = "availabilityPingedServers"
    nonisolated static let nonAppleServersKey = "availabilityNonAppleRFBServers"
    private static let refreshInterval: TimeInterval = 1
    private static let maxRefreshInterval: TimeInterval = 15
    private static let maxOfflinePrivateRefreshInterval: TimeInterval = 30
    private static let remoteRefreshInterval: TimeInterval = 5
    private static let maxRemoteRefreshInterval: TimeInterval = 45
    private static let nearbySteadyInterval: TimeInterval = 20
    private static let nearbyRefreshRecheckInterval: TimeInterval = 2.3
    private static let defaultPrivateLatencyInterval: TimeInterval = 20
    private static let defaultRemoteLatencyInterval: TimeInterval = 30
    private static let defaultPrivateSampleTTL: TimeInterval = 60
    private static let defaultRemoteSampleTTL: TimeInterval = 90
    private static let defaultNonAppleCooldown: TimeInterval = 300

    init(
        nearby: NearbyBrowser,
        probeFunction: @escaping ProbeFunction = { address, remoteProtocol, timeout in
            await AvailabilityProbe.probe(address, remoteProtocol: remoteProtocol, timeout: timeout)
        },
        nonAppleStore: NonAppleServerStore = .shared,
        verifiedRoutes: VerifiedRouteRegistry = .shared,
        nowUptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        nowDate: @escaping @Sendable () -> Date = { Date() },
        pathProvider: @escaping () -> NetworkPathSnapshot? = { NetworkPathMonitor.shared.currentPath },
        observesSystemPath: Bool = true,
        skipSessionCloseWait: Bool = false,
        probeTimeout: TimeInterval = AvailabilityProbe.defaultTimeout,
        privateLatencyInterval: TimeInterval = AvailabilityMonitor.defaultPrivateLatencyInterval,
        remoteLatencyInterval: TimeInterval = AvailabilityMonitor.defaultRemoteLatencyInterval,
        privateSampleTTL: TimeInterval = AvailabilityMonitor.defaultPrivateSampleTTL,
        remoteSampleTTL: TimeInterval = AvailabilityMonitor.defaultRemoteSampleTTL,
        nonAppleCooldown: TimeInterval = AvailabilityMonitor.defaultNonAppleCooldown
    ) {
        self.nearby = nearby
        self.probeFunction = probeFunction
        self.nonAppleStore = nonAppleStore
        self.verifiedRoutes = verifiedRoutes
        self.nowUptime = nowUptime
        self.nowDate = nowDate
        self.pathProvider = pathProvider
        self.observesSystemPath = observesSystemPath
        self.skipSessionCloseWait = skipSessionCloseWait
        self.probeTimeout = probeTimeout
        self.privateLatencyInterval = privateLatencyInterval
        self.remoteLatencyInterval = remoteLatencyInterval
        self.privateSampleTTL = privateSampleTTL
        self.remoteSampleTTL = remoteSampleTTL
        self.nonAppleCooldown = nonAppleCooldown
        // Preserve legacy pingedServers as protected non-Apple RFB entries via one-time merge.
        let loaded = nonAppleStore.all()
        nonAppleServers = loaded
        let initialUptime = nowUptime()
        for key in loaded {
            lastNonAppleProbeUptime[key] = initialUptime
        }
    }

    deinit {
        if let pathObserverID {
            Task { @MainActor in
                NetworkPathMonitor.shared.removeObserver(pathObserverID)
            }
        }
    }

    func availability(of computer: Computer) -> ComputerAvailability? {
        var hasUnknown = false
        for endpoint in computer.endpoints {
            switch availability(of: endpoint.address) {
            case .available:
                return .available
            case nil:
                hasUnknown = true
            case .unavailable:
                break
            }
        }
        return hasUnknown ? nil : .unavailable
    }

    func availability(of address: ComputerAddress) -> ComputerAvailability? {
        if servers[address] == .vnc, nearby.hasCurrentService(matching: address, remoteProtocol: .vnc) {
            return .available
        }
        // Under TUN, missing Bonjour/mDNS discovery does not prove a configured .local endpoint is unreachable.
        return availability[address]
    }

    private func usesLocalRefreshCadence(for address: ComputerAddress) -> Bool {
        guard address.kind == .privateNetwork else { return false }
        if address.isSingleLabelHostname || AddressPathClassifier.isAmbiguousHost(address.host) {
            return false
        }
        if verifiedRoutes.entry(for: address, on: pathProvider())?.viaProxyTunnel == true {
            return false
        }
        return true
    }

    private func sampleTTL(for address: ComputerAddress) -> TimeInterval {
        usesLocalRefreshCadence(for: address) ? privateSampleTTL : remoteSampleTTL
    }

    private func isExpired(_ sample: LatencySample, for address: ComputerAddress, now: TimeInterval) -> Bool {
        let latestUptime = max(sample.sampledAtUptime, sampleFreshnessUptime[address] ?? sample.sampledAtUptime)
        return sample.pathGeneration != pathGeneration || (now - latestUptime) > sampleTTL(for: address)
    }

    private static func latencyToneBucket(_ milliseconds: Int) -> Int {
        if milliseconds < 40 { return 0 }
        if milliseconds < 120 { return 1 }
        return 2
    }

    func latencyMs(of address: ComputerAddress) -> Int? {
        guard case let .measured(ms, _, _, _, _) = latencyDisplay(of: address) else { return nil }
        return ms
    }

    func latencyMs(of computer: Computer) -> Int? {
        guard case let .measured(ms, _, _, _, _) = latencyDisplay(of: computer) else { return nil }
        return ms
    }

    func latencyDisplay(of address: ComputerAddress, remoteProtocol: RemoteProtocol? = nil) -> LatencyDisplay? {
        _ = expiryTick
        let proto = remoteProtocol ?? servers[address] ?? .vnc
        if proto != .vnc {
            return .unmeasured
        }
        let currentAvailability = availability(of: address)
        if currentAvailability == .unavailable {
            return nil
        }
        guard let sample = samples[address] else {
            return nonAppleServers.contains(address.serverKey) ? .unmeasured : nil
        }
        let now = nowUptime()
        if isExpired(sample, for: address, now: now) {
            return .expired(sampledDate: sample.sampledDate, sourceHost: nil)
        }
        return .measured(
            milliseconds: sample.milliseconds,
            sampledDate: sample.sampledDate,
            sourceHost: nil,
            isFastestSampled: false,
            isPathUnverified: sample.isPathUnverified
        )
    }

    func latencyDisplay(of computer: Computer) -> LatencyDisplay? {
        _ = expiryTick
        guard computer.remoteProtocol == .vnc else {
            return .unmeasured
        }
        let endpoints = computer.endpoints
        guard !endpoints.isEmpty else { return nil }
        let isMultiEndpoint = endpoints.count > 1
        let now = nowUptime()

        var bestFresh: (address: ComputerAddress, sample: LatencySample)?
        var mostRecentExpired: (address: ComputerAddress, sample: LatencySample)?
        var hasKnownNonApple = false
        var verifiedActive: ComputerAddress?
        let currentPath = pathProvider()
        if isMultiEndpoint, let currentPath {
            for endpoint in endpoints {
                if verifiedRoutes.entry(for: endpoint.address, on: currentPath) != nil {
                    verifiedActive = endpoint.address
                    break
                }
            }
        }

        for endpoint in endpoints {
            let address = endpoint.address
            if availability(of: address) == .unavailable {
                continue
            }
            if nonAppleServers.contains(address.serverKey) {
                hasKnownNonApple = true
            }
            guard let sample = samples[address] else { continue }
            if isExpired(sample, for: address, now: now) {
                if let current = mostRecentExpired {
                    if sample.sampledDate > current.sample.sampledDate {
                        mostRecentExpired = (address, sample)
                    }
                } else {
                    mostRecentExpired = (address, sample)
                }
                continue
            }
            if let current = bestFresh {
                if sample.milliseconds < current.sample.milliseconds {
                    bestFresh = (address, sample)
                }
            } else {
                bestFresh = (address, sample)
            }
        }

        if let best = bestFresh {
            let isSameVerifiedActive = verifiedActive.map { $0.matches(best.address) } ?? false
            let showFastestLabel = isMultiEndpoint && !isSameVerifiedActive
            let sourceHost = isMultiEndpoint
                ? best.address.description(defaultPort: computer.remoteProtocol.defaultPort)
                : nil
            return .measured(
                milliseconds: best.sample.milliseconds,
                sampledDate: best.sample.sampledDate,
                sourceHost: sourceHost,
                isFastestSampled: showFastestLabel,
                isPathUnverified: best.sample.isPathUnverified
            )
        }
        if let expired = mostRecentExpired {
            let sourceHost = isMultiEndpoint
                ? expired.address.description(defaultPort: computer.remoteProtocol.defaultPort)
                : nil
            return .expired(sampledDate: expired.sample.sampledDate, sourceHost: sourceHost)
        }
        return hasKnownNonApple ? .unmeasured : nil
    }

    func start() {
        activeClients += 1
        guard activeClients == 1 else { return }
        expiryTask?.cancel()
        expiryTask = nil
        runGeneration &+= 1
        if let current = pathProvider() {
            if let previous = lastObservedPath, previous != current {
                handleNetworkPathChange(current)
            } else {
                lastObservedPath = current
            }
        }
        if observesSystemPath {
            pathObserverID = NetworkPathMonitor.shared.addObserver { [weak self] snapshot, _ in
                guard let self else { return }
                if let last = self.lastObservedPath, last != snapshot {
                    self.handleNetworkPathChange(snapshot)
                } else {
                    self.lastObservedPath = snapshot
                }
            }
        }
        // Returning to foreground always triggers a fresh cycle while keeping unexpired cached samples until replaced.
        lastLatencySample.removeAll()
        if !samples.isEmpty {
            let now = nowUptime()
            if samples.contains(where: { isExpired($0.value, for: $0.key, now: now) }) {
                expiryTick &+= 1
            }
            scheduleNextExpiry()
        }
        for address in servers.keys {
            probe(address, allowNonAppleProbe: false)
        }
    }

    func stop() {
        activeClients = max(0, activeClients - 1)
        guard activeClients == 0 else { return }
        if let id = pathObserverID {
            pathObserverID = nil
            NetworkPathMonitor.shared.removeObserver(id)
        }
        runGeneration &+= 1
        probes.values.forEach { $0.cancel() }
        probes.removeAll()
        lastLatencySample.removeAll()
        // Keep cached samples with timestamps on focus loss; cancel expiry wake-ups until Home returns.
        expiryTask?.cancel()
        expiryTask = nil
    }

    func refreshNow() {
        guard activeClients > 0 else { return }
        runGeneration &+= 1
        lastLatencySample.removeAll()
        for address in servers.keys {
            probe(address, allowNonAppleProbe: false)
        }
    }

    func handleNetworkPathChange(_ snapshot: NetworkPathSnapshot) {
        lastObservedPath = snapshot
        pathGeneration &+= 1
        runGeneration &+= 1
        probes.values.forEach { $0.cancel() }
        probes.removeAll()
        availability.removeAll()
        samples.removeAll()
        lastLatencySample.removeAll()
        sampleFreshnessUptime.removeAll()
        expiryTask?.cancel()
        expiryTask = nil
        verifiedRoutes.clear()
        guard activeClients > 0, snapshot.isSatisfied else { return }
        // Network changes never bypass non-Apple RFB anti-blacklist protection.
        for address in servers.keys {
            probe(address, allowNonAppleProbe: false)
        }
    }

    func update(servers: [ComputerAddress: RemoteProtocol]) {
        guard self.servers != servers else { return }
        for address in self.servers.keys where servers[address] == nil {
            probes[address]?.cancel()
            probes[address] = nil
            availability[address] = nil
            samples[address] = nil
            lastLatencySample[address] = nil
            sampleFreshnessUptime[address] = nil
        }
        let changed = servers.keys.filter { self.servers[$0] != servers[$0] }
        self.servers = servers
        guard activeClients > 0 else { return }
        for address in changed {
            availability[address] = nil
            samples[address] = nil
            lastLatencySample[address] = nil
            sampleFreshnessUptime[address] = nil
            probe(address, allowNonAppleProbe: false)
        }
    }

    func probeOnceForTesting(_ address: ComputerAddress, remoteProtocol: RemoteProtocol, allowNonAppleProbe: Bool = false) async {
        servers[address] = remoteProtocol
        let expectedPathGen = pathGeneration
        let expectedRunGen = runGeneration
        let outcome = await check(
            address,
            remoteProtocol: remoteProtocol,
            serverKey: address.serverKey,
            allowNonAppleProbe: allowNonAppleProbe,
            shouldMeasureLatency: true
        )
        guard pathGeneration == expectedPathGen, runGeneration == expectedRunGen else { return }
        applyOutcome(outcome, for: address, remoteProtocol: remoteProtocol, pathGeneration: expectedPathGen)
    }

    private func scheduleNextExpiry() {
        expiryTask?.cancel()
        expiryTask = nil
        guard activeClients > 0 else { return }
        let now = nowUptime()
        var earliestRemaining: TimeInterval?
        for (address, sample) in samples {
            guard sample.pathGeneration == pathGeneration else { continue }
            let latestUptime = max(sample.sampledAtUptime, sampleFreshnessUptime[address] ?? sample.sampledAtUptime)
            let remaining = sampleTTL(for: address) - (now - latestUptime)
            if remaining <= 0 {
                continue
            }
            earliestRemaining = earliestRemaining.map { min($0, remaining) } ?? remaining
        }
        guard let delay = earliestRemaining else { return }
        let expectedRunGen = runGeneration
        expiryTask = Task { [weak self] in
            try? await Task.sleep(seconds: max(0.05, delay + 0.02))
            guard let self, !Task.isCancelled, self.activeClients > 0, self.runGeneration == expectedRunGen else { return }
            self.expiryTick &+= 1
            self.scheduleNextExpiry()
        }
    }

    private func isProtectedNonApple(_ serverKey: String) -> Bool {
        let current = nonAppleStore.all()
        if current.contains(serverKey) {
            nonAppleServers.insert(serverKey)
            return true
        }
        return nonAppleServers.contains(serverKey)
    }

    private func canProbeNonApple(_ serverKey: String, now: TimeInterval, allowCooldownBypass: Bool) -> Bool {
        guard isProtectedNonApple(serverKey) else { return true }
        guard allowCooldownBypass else { return false }
        let last = lastNonAppleProbeUptime[serverKey] ?? -.infinity
        return (now - last) >= nonAppleCooldown
    }

    private func probe(_ address: ComputerAddress, allowNonAppleProbe: Bool) {
        probes[address]?.cancel()
        let serverKey = address.serverKey
        let remoteProtocol = servers[address] ?? .vnc
        let initialLocalCadence = usesLocalRefreshCadence(for: address)
        let initialBaseInterval = initialLocalCadence ? Self.refreshInterval : Self.remoteRefreshInterval
        let expectedPathGen = pathGeneration
        let expectedRunGen = runGeneration

        probes[address] = Task { [weak self] in
            var currentInterval = initialBaseInterval
            var lastResult: ComputerAvailability?
            var hasSample = false
            var firstIteration = true

            while !Task.isCancelled {
                guard let self, self.pathGeneration == expectedPathGen, self.runGeneration == expectedRunGen else { return }
                let isLocalCadence = self.usesLocalRefreshCadence(for: address)
                let baseInterval = isLocalCadence ? Self.refreshInterval : Self.remoteRefreshInterval
                let latencyInterval = isLocalCadence ? self.privateLatencyInterval : self.remoteLatencyInterval
                let now = self.nowUptime()
                let shouldMeasureLatency = now - (self.lastLatencySample[address] ?? -.infinity) >= latencyInterval
                let outcome = await self.check(
                    address,
                    remoteProtocol: remoteProtocol,
                    serverKey: serverKey,
                    allowNonAppleProbe: firstIteration && allowNonAppleProbe,
                    shouldMeasureLatency: shouldMeasureLatency
                )
                firstIteration = false
                guard !Task.isCancelled, self.pathGeneration == expectedPathGen, self.runGeneration == expectedRunGen else { return }
                self.applyOutcome(outcome, for: address, remoteProtocol: remoteProtocol, pathGeneration: expectedPathGen)

                // Known non-Apple RFB servers (e.g. TigerVNC) are never repeatedly auto-probed to avoid blacklisting.
                if remoteProtocol == .vnc, self.nonAppleServers.contains(serverKey), !outcome.viaNearby {
                    return
                }

                let sleepInterval: TimeInterval
                if outcome.viaNearby {
                    currentInterval = baseInterval
                    lastResult = outcome.result
                    hasSample = true
                    if self.nearby.isRefreshing(remoteProtocol) {
                        sleepInterval = Self.nearbyRefreshRecheckInterval
                    } else if self.nonAppleServers.contains(serverKey) {
                        sleepInterval = Self.nearbySteadyInterval
                    } else {
                        sleepInterval = min(Self.nearbySteadyInterval, latencyInterval)
                    }
                } else {
                    let maxInterval: TimeInterval =
                        if isLocalCadence {
                            outcome.result == .available ? Self.maxRefreshInterval : Self.maxOfflinePrivateRefreshInterval
                        } else {
                            Self.maxRemoteRefreshInterval
                        }
                    if hasSample, outcome.result == lastResult {
                        currentInterval = min(maxInterval, max(baseInterval, currentInterval * 2))
                    } else {
                        currentInterval = baseInterval
                    }
                    lastResult = outcome.result
                    hasSample = true
                    sleepInterval = currentInterval
                }
                try? await Task.sleep(seconds: sleepInterval)
            }
        }
    }

    private struct CheckOutcome {
        let result: ComputerAvailability?
        let viaNearby: Bool
        let sample: AvailabilityProbe.Result?
        var refreshedAtUptime: TimeInterval? = nil
    }

    private func applyOutcome(
        _ outcome: CheckOutcome,
        for address: ComputerAddress,
        remoteProtocol: RemoteProtocol,
        pathGeneration capturedPathGen: UInt64
    ) {
        guard capturedPathGen == pathGeneration else { return }
        let availabilityChanged = availability[address] != outcome.result
        if availabilityChanged {
            availability[address] = outcome.result
        }
        guard remoteProtocol == .vnc else {
            if samples[address] != nil {
                samples[address] = nil
            }
            sampleFreshnessUptime[address] = nil
            return
        }
        if outcome.result == .available {
            if let probeResult = outcome.sample,
               probeResult.answer != .nothing,
               let ms = probeResult.latencyMs
            {
                let unverified = verifiedRoutes.isPathUnverified(address: address, on: pathProvider())
                sampleFreshnessUptime[address] = probeResult.sampledAtUptime
                lastLatencySample[address] = probeResult.sampledAtUptime
                let shouldWriteSample: Bool
                if !availabilityChanged,
                   let existing = samples[address],
                   existing.pathGeneration == capturedPathGen,
                   !isExpired(existing, for: address, now: probeResult.sampledAtUptime),
                   existing.isPathUnverified == unverified,
                   existing.answer == probeResult.answer,
                   abs(ms - existing.milliseconds) < 4,
                   Self.latencyToneBucket(ms) == Self.latencyToneBucket(existing.milliseconds)
                {
                    shouldWriteSample = false
                } else {
                    shouldWriteSample = true
                }
                if shouldWriteSample {
                    samples[address] = LatencySample(
                        milliseconds: ms,
                        sampledAtUptime: probeResult.sampledAtUptime,
                        sampledDate: probeResult.sampledAt,
                        answer: probeResult.answer,
                        isPathUnverified: unverified,
                        pathGeneration: capturedPathGen
                    )
                }
                scheduleNextExpiry()
            } else if let refreshedAt = outcome.refreshedAtUptime,
                      let existing = samples[address],
                      existing.pathGeneration == capturedPathGen
            {
                sampleFreshnessUptime[address] = refreshedAt
                scheduleNextExpiry()
            }
        } else if outcome.result == .unavailable {
            if samples[address] != nil {
                samples[address] = nil
            }
            lastLatencySample[address] = nil
            sampleFreshnessUptime[address] = nil
        }
    }

    private func check(
        _ address: ComputerAddress,
        remoteProtocol: RemoteProtocol,
        serverKey: String,
        allowNonAppleProbe: Bool,
        shouldMeasureLatency: Bool
    ) async -> CheckOutcome {
        if remoteProtocol == .rdp {
            let result = await probeFunction(address, .rdp, probeTimeout)
            return CheckOutcome(result: result.answer == .nothing ? .unavailable : .available, viaNearby: false, sample: nil)
        }
        let now = nowUptime()
        if nearby.hasCurrentService(matching: address, remoteProtocol: .vnc) {
            guard shouldMeasureLatency, canProbeNonApple(serverKey, now: now, allowCooldownBypass: allowNonAppleProbe) else {
                return CheckOutcome(result: .available, viaNearby: true, sample: nil)
            }
            if !skipSessionCloseWait {
                await AvailabilityProbe.waitAfterVNCSessionClose()
                guard !Task.isCancelled else { return CheckOutcome(result: nil, viaNearby: false, sample: nil) }
            }
            if isProtectedNonApple(serverKey) {
                lastNonAppleProbeUptime[serverKey] = nowUptime()
            }
            let result = await probeFunction(address, .vnc, probeTimeout)
            if result.answer == .otherServer {
                rememberNonAppleServer(serverKey, at: result.sampledAtUptime)
            }
            lastLatencySample[address] = result.sampledAtUptime
            return CheckOutcome(result: .available, viaNearby: true, sample: result.answer == .nothing ? nil : result)
        }
        if isProtectedNonApple(serverKey), !canProbeNonApple(serverKey, now: now, allowCooldownBypass: allowNonAppleProbe) {
            // Known non-Apple RFB stays read-only/unknown rather than repeatedly opening unauthenticated connections.
            return CheckOutcome(result: nil, viaNearby: false, sample: nil)
        }
        if !skipSessionCloseWait {
            await AvailabilityProbe.waitAfterVNCSessionClose()
            guard !Task.isCancelled else { return CheckOutcome(result: nil, viaNearby: false, sample: nil) }
        }
        if nearby.hasCurrentService(matching: address, remoteProtocol: .vnc) {
            return CheckOutcome(result: .available, viaNearby: true, sample: nil)
        }
        if isProtectedNonApple(serverKey) {
            lastNonAppleProbeUptime[serverKey] = nowUptime()
        }
        let result = await probeFunction(address, .vnc, probeTimeout)
        let hasFreshSample: Bool = {
            guard let existing = samples[address] else { return false }
            return !isExpired(existing, for: address, now: result.sampledAtUptime)
        }()
        let includeSample = shouldMeasureLatency || availability[address] != .available || !hasFreshSample
        switch result.answer {
        case .mac:
            return CheckOutcome(
                result: .available,
                viaNearby: false,
                sample: includeSample ? result : nil,
                refreshedAtUptime: result.sampledAtUptime
            )
        case .otherServer:
            rememberNonAppleServer(serverKey, at: result.sampledAtUptime)
            return CheckOutcome(
                result: .available,
                viaNearby: false,
                sample: includeSample ? result : nil,
                refreshedAtUptime: result.sampledAtUptime
            )
        case .nothing:
            return CheckOutcome(result: .unavailable, viaNearby: false, sample: nil)
        }
    }

    private func rememberNonAppleServer(_ serverKey: String, at uptime: TimeInterval) {
        lastNonAppleProbeUptime[serverKey] = uptime
        nonAppleServers.insert(serverKey)
        nonAppleServers.formUnion(nonAppleStore.insert(serverKey))
    }
}

extension ComputerAddress {
    fileprivate var serverKey: String {
        "\(host.lowercased()):\(port)"
    }
}

nonisolated enum AvailabilityProbe {
    enum Answer: Sendable, Equatable {
        /// Apple's Screen Sharing, which announces RFB 3.889 (screensharingd 756.36.5.2, macOS 27.0.1 26A434,
        /// UUID 44908B06-F788-3822-ABC4-2285001F6A8D, sub_10002fcb4 0x10003061c..0x10003062c).
        case mac
        case otherServer
        case nothing
    }

    struct Result: Sendable, Equatable {
        let answer: Answer
        let latencyMs: Int?
        let sampledAt: Date
        let sampledAtUptime: TimeInterval
    }

    static let defaultTimeout: TimeInterval = 5
    static let maxConcurrentAttempts = 3

    private static let queue = DispatchQueue(label: "io.nekohasekai.screensharing.availability", qos: .utility)
    private static let connectionTimeout = 15
    private static let bannerLength = 12
    private static let tcpParameters: NWParameters = {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = connectionTimeout
        return NWParameters(tls: nil, tcp: tcp)
    }()
    private nonisolated struct ProbeKey: Hashable, Sendable {
        let host: String
        let port: Int
        let remoteProtocol: RemoteProtocol
    }
    private static let coordinator = Coordinator()
    /// screensharingd removes an active viewer about 500 to 600 ms after its connection closes. On macOS 27
    /// ScreenSharingLiveActivityAgent then ends its Live Activity, takes that end for a request to disconnect
    /// every viewer and passes it on; screensharingd closes all connections open at that moment and, if there
    /// was any, closes new ones without a greeting for 480 ticks of 1/60 s (ScreenSharingLiveActivityAgent,
    /// macOS 27.3 26C5047e, "Handling disconnect all request from Live Activity"; screensharingd 756.36.5.2,
    /// macOS 27.0.1 26A434, UUID 44908B06-F788-3822-ABC4-2285001F6A8D, sub_100007ab8 0x100007bdc..0x100007bf4,
    /// sub_10002fcb4 0x10002fd14..0x10002fdb0).
    private static let vncSessionCloseDelay: TimeInterval = 1.5
    private static let vncSessionProbeReady = LockedState<TimeInterval>(initialState: 0)

    static func noteVNCSessionClosed() {
        let ready = ProcessInfo.processInfo.systemUptime + vncSessionCloseDelay
        vncSessionProbeReady.withLock { state in
            if ready > state { state = ready }
        }
    }

    static func waitAfterVNCSessionClose() async {
        while !Task.isCancelled {
            let remaining = vncSessionProbeReady.withLock { $0 } - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return }
            try? await Task.sleep(seconds: remaining)
        }
    }

    static func check(_ address: ComputerAddress, remoteProtocol: RemoteProtocol) async -> Answer {
        await probe(address, remoteProtocol: remoteProtocol).answer
    }

    static func probe(
        _ address: ComputerAddress,
        remoteProtocol: RemoteProtocol,
        timeout: TimeInterval = defaultTimeout
    ) async -> Result {
        guard !Task.isCancelled else {
            return Result(answer: .nothing, latencyMs: nil, sampledAt: Date(), sampledAtUptime: ProcessInfo.processInfo.systemUptime)
        }
        let effectiveTimeout = timeout.isFinite ? max(0.05, timeout) : defaultTimeout
        let key = ProbeKey(host: address.host.lowercased(), port: address.port, remoteProtocol: remoteProtocol)
        let waiter = coordinator.makeWaiter(key: key, address: address, timeout: effectiveTimeout)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                coordinator.attach(waiter: waiter, continuation: continuation)
            }
        } onCancel: {
            coordinator.cancel(waiter: waiter)
        }
    }

    /// Validates an RFC 6143 12-byte RFB server greeting ("RFB xxx.yyy\n") without sending any client bytes.
    static func answer(for banner: Data?) -> Answer {
        guard let banner, banner.count == bannerLength else { return .nothing }
        let bytes = Array(banner)
        guard bytes[0] == 0x52, // R
              bytes[1] == 0x46, // F
              bytes[2] == 0x42, // B
              bytes[3] == 0x20, // ' '
              (0x30...0x39).contains(bytes[4]),
              (0x30...0x39).contains(bytes[5]),
              (0x30...0x39).contains(bytes[6]),
              bytes[7] == 0x2E, // '.'
              (0x30...0x39).contains(bytes[8]),
              (0x30...0x39).contains(bytes[9]),
              (0x30...0x39).contains(bytes[10]),
              bytes[11] == 0x0A // '\n'
        else {
            return .nothing
        }
        return bytes[4...10].elementsEqual("003.889".utf8) ? .mac : .otherServer
    }

    private nonisolated final class Waiter: @unchecked Sendable {
        let id: UInt64
        let key: ProbeKey
        let address: ComputerAddress
        let timeout: TimeInterval
        var continuation: CheckedContinuation<Result, Never>?
        var cancelled = false
        weak var attempt: Attempt?

        init(id: UInt64, key: ProbeKey, address: ComputerAddress, timeout: TimeInterval) {
            self.id = id
            self.key = key
            self.address = address
            self.timeout = timeout
        }
    }

    private nonisolated final class Coordinator: @unchecked Sendable {
        private let nextID = LockedState(initialState: UInt64(0))
        // Accessed exclusively on AvailabilityProbe.queue.
        private var inFlight: [ProbeKey: Attempt] = [:]
        private var pendingQueue: [Attempt] = []
        private var activeCount = 0

        func makeWaiter(key: ProbeKey, address: ComputerAddress, timeout: TimeInterval) -> Waiter {
            let id = nextID.withLock { value in
                value &+= 1
                return value
            }
            return Waiter(id: id, key: key, address: address, timeout: timeout)
        }

        func attach(waiter: Waiter, continuation: CheckedContinuation<Result, Never>) {
            AvailabilityProbe.queue.async { [self] in
                guard !waiter.cancelled else {
                    continuation.resume(returning: Result(answer: .nothing, latencyMs: nil, sampledAt: Date(), sampledAtUptime: ProcessInfo.processInfo.systemUptime))
                    return
                }
                waiter.continuation = continuation
                if let existing = inFlight[waiter.key], !existing.isFinished {
                    waiter.attempt = existing
                    existing.addWaiter(waiter)
                    return
                }
                let attempt = Attempt(key: waiter.key, address: waiter.address, timeout: waiter.timeout) { [self] key, finishedAttempt, wasStarted in
                    if inFlight[key] === finishedAttempt {
                        inFlight[key] = nil
                    }
                    if wasStarted {
                        activeCount = max(0, activeCount - 1)
                    } else {
                        pendingQueue.removeAll { $0 === finishedAttempt }
                    }
                    drainQueueOnQueue()
                }
                inFlight[waiter.key] = attempt
                waiter.attempt = attempt
                attempt.addWaiter(waiter)
                if activeCount < AvailabilityProbe.maxConcurrentAttempts {
                    activeCount += 1
                    attempt.startOnQueue()
                } else {
                    pendingQueue.append(attempt)
                }
            }
        }

        private func drainQueueOnQueue() {
            while activeCount < AvailabilityProbe.maxConcurrentAttempts, !pendingQueue.isEmpty {
                let next = pendingQueue.removeFirst()
                guard !next.isFinished else { continue }
                activeCount += 1
                next.startOnQueue()
            }
        }

        func cancel(waiter: Waiter) {
            AvailabilityProbe.queue.async {
                guard !waiter.cancelled else { return }
                waiter.cancelled = true
                if let attempt = waiter.attempt {
                    attempt.removeWaiter(waiter)
                } else if let continuation = waiter.continuation {
                    waiter.continuation = nil
                    continuation.resume(returning: Result(answer: .nothing, latencyMs: nil, sampledAt: Date(), sampledAtUptime: ProcessInfo.processInfo.systemUptime))
                }
            }
        }
    }

    private nonisolated final class Attempt: @unchecked Sendable {
        private let key: ProbeKey
        private let address: ComputerAddress
        private let timeout: TimeInterval
        private let onFinish: (ProbeKey, Attempt, Bool) -> Void
        private var connection: NWConnection?
        private var timeoutWork: DispatchWorkItem?
        private var waiters: [UInt64: Waiter] = [:]
        private var bannerBuffer = Data()
        private var startNanos: UInt64 = 0
        private var started = false
        private var finished = false

        var isFinished: Bool { finished }

        init(key: ProbeKey, address: ComputerAddress, timeout: TimeInterval, onFinish: @escaping (ProbeKey, Attempt, Bool) -> Void) {
            self.key = key
            self.address = address
            self.timeout = timeout
            self.onFinish = onFinish
            self.bannerBuffer.reserveCapacity(AvailabilityProbe.bannerLength)
        }

        func addWaiter(_ waiter: Waiter) {
            waiters[waiter.id] = waiter
        }

        func removeWaiter(_ waiter: Waiter) {
            waiters.removeValue(forKey: waiter.id)
            if let continuation = waiter.continuation {
                waiter.continuation = nil
                continuation.resume(returning: Result(answer: .nothing, latencyMs: nil, sampledAt: Date(), sampledAtUptime: ProcessInfo.processInfo.systemUptime))
            }
            if waiters.isEmpty {
                finish(.nothing, latencyMs: nil)
            }
        }

        func startOnQueue() {
            guard !finished, !started else { return }
            started = true
            guard !address.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let portValue = UInt16(exactly: address.port),
                  portValue > 0,
                  let nwPort = NWEndpoint.Port(rawValue: portValue)
            else {
                finish(.nothing, latencyMs: nil)
                return
            }
            // Single deadline covers DNS + TCP connect + complete valid RFB banner arrival.
            let work = DispatchWorkItem { [weak self] in
                self?.finish(.nothing, latencyMs: nil)
            }
            timeoutWork = work
            AvailabilityProbe.queue.asyncAfter(deadline: .now() + timeout, execute: work)

            // Default TCP parameters use system routing with no interface binding (TUN-compatible).
            let connection = NWConnection(
                host: NWEndpoint.Host(address.host),
                port: nwPort,
                using: AvailabilityProbe.tcpParameters
            )
            self.connection = connection
            let remoteProtocol = key.remoteProtocol
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.finished else { return }
                switch state {
                case .ready where remoteProtocol == .rdp:
                    // RDP has no safe zero-byte greeting latency probe; report availability only.
                    self.finish(.otherServer, latencyMs: nil)
                case .ready:
                    self.receiveNextBannerChunk()
                case .waiting(let error):
                    // Fail immediately on explicit port refusal; let transient DNS/VPN/Surge
                    // route transitions recover until `.ready` or the existing timeout deadline.
                    if case .posix(let code) = error,
                       code == .ECONNREFUSED || code == .ECONNRESET || code == .EACCES || code == .EPERM
                    {
                        self.finish(.nothing, latencyMs: nil)
                    }
                case .failed, .cancelled:
                    self.finish(.nothing, latencyMs: nil)
                default:
                    break
                }
            }
            startNanos = DispatchTime.now().uptimeNanoseconds
            connection.start(queue: AvailabilityProbe.queue)
        }

        private func receiveNextBannerChunk() {
            guard !finished, let connection else { return }
            let remaining = AvailabilityProbe.bannerLength - bannerBuffer.count
            guard remaining > 0 else {
                completeWithBanner()
                return
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
                guard let self, !self.finished else { return }
                if error != nil {
                    self.finish(.nothing, latencyMs: nil)
                    return
                }
                if let data, !data.isEmpty {
                    let take = min(remaining, data.count)
                    self.bannerBuffer.append(data.prefix(take))
                    if self.bannerBuffer.count >= AvailabilityProbe.bannerLength {
                        self.completeWithBanner()
                        return
                    }
                    if isComplete {
                        self.finish(.nothing, latencyMs: nil)
                        return
                    }
                    self.receiveNextBannerChunk()
                    return
                }
                // EOF or empty read before receiving a complete 12-byte RFB greeting.
                self.finish(.nothing, latencyMs: nil)
            }
        }

        private func completeWithBanner() {
            let answer = AvailabilityProbe.answer(for: bannerBuffer)
            let latencyMs: Int? = answer == .nothing ? nil : elapsedMilliseconds()
            finish(answer, latencyMs: latencyMs)
        }

        private func elapsedMilliseconds() -> Int {
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsed = now >= startNanos ? now - startNanos : 0
            let rounded = elapsed.addingReportingOverflow(500_000)
            let ms = (rounded.overflow ? UInt64.max : rounded.partialValue) / 1_000_000
            return max(1, Int(min(ms, UInt64(Int.max))))
        }

        private func finish(_ answer: Answer, latencyMs: Int?) {
            guard !finished else { return }
            finished = true
            timeoutWork?.cancel()
            timeoutWork = nil
            connection?.stateUpdateHandler = nil
            connection?.cancel()
            connection = nil
            let result = Result(
                answer: answer,
                latencyMs: latencyMs,
                sampledAt: Date(),
                sampledAtUptime: ProcessInfo.processInfo.systemUptime
            )
            onFinish(key, self, started)
            let pending = waiters
            waiters.removeAll()
            for waiter in pending.values {
                let continuation = waiter.continuation
                waiter.continuation = nil
                continuation?.resume(returning: result)
            }
        }
    }
}

nonisolated enum WakeOnLAN {
    enum Failure: LocalizedError, Sendable {
        case invalidMACAddress
        case socketError(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidMACAddress:
                return String(localized: "Invalid MAC address.")
            case let .socketError(code):
                var buffer = [CChar](repeating: 0, count: 128)
                let message = Darwin.strerror_r(code, &buffer, buffer.count) == 0
                    ? String(cString: buffer)
                    : POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO).localizedDescription
                return String(localized: "Unable to send Wake-on-LAN packet: \(message).")
            }
        }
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

    static func magicPacket(for mac: [UInt8]) -> [UInt8] {
        var packet = [UInt8](repeating: 0xFF, count: 6)
        packet.reserveCapacity(102)
        for _ in 0 ..< 16 {
            packet.append(contentsOf: mac)
        }
        return packet
    }

    private static func isPrivateIPv4(_ ip: UInt32) -> Bool {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        if a == 10 { return true }
        if a == 172 && (16 ... 31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        return false
    }

    private static func interfaceBroadcastAddresses() -> [String] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { Darwin.freeifaddrs(first) }
        var results: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let hasBroadcast = (flags & IFF_BROADCAST) != 0
            if isUp, !isLoopback, hasBroadcast,
               let dst = current.pointee.ifa_dstaddr,
               Int32(dst.pointee.sa_family) == AF_INET
            {
                var addr = dst.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if Darwin.inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    results.append(String(cString: buffer))
                }
            }
            cursor = current.pointee.ifa_next
        }
        return results
    }

    static func send(macAddress: String, broadcastHosts: [String] = []) async throws {
        guard let mac = parseMAC(macAddress) else {
            throw Failure.invalidMACAddress
        }
        let packet = magicPacket(for: mac)
        let hosts = broadcastHosts
        try await Task.detached(priority: .userInitiated) {
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                throw Failure.socketError(errno)
            }
            defer { Darwin.close(fd) }

            var broadcast: Int32 = 1
            guard Darwin.setsockopt(
                fd,
                SOL_SOCKET,
                SO_BROADCAST,
                &broadcast,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                throw Failure.socketError(errno)
            }

            var targets: [(host: String, port: UInt16)] = []
            var seen: Set<String> = []
            func appendTarget(_ host: String, port: UInt16) {
                let key = "\(host):\(port)"
                if seen.insert(key).inserted {
                    targets.append((host, port))
                }
            }

            appendTarget("255.255.255.255", port: 9)
            appendTarget("255.255.255.255", port: 7)

            for broadcastIP in interfaceBroadcastAddresses() {
                appendTarget(broadcastIP, port: 9)
                appendTarget(broadcastIP, port: 7)
            }

            for host in hosts {
                var address = in_addr()
                guard Darwin.inet_pton(AF_INET, host, &address) == 1 else { continue }
                let ip = UInt32(bigEndian: address.s_addr)
                guard isPrivateIPv4(ip) else { continue }
                let a = (ip >> 24) & 0xFF
                let b = (ip >> 16) & 0xFF
                let c = (ip >> 8) & 0xFF
                let directedBroadcast = "\(a).\(b).\(c).255"
                appendTarget(directedBroadcast, port: 9)
            }

            var sentAny = false
            var lastErrno: Int32 = EHOSTUNREACH

            for target in targets {
                var destination = sockaddr_in()
                destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                destination.sin_family = sa_family_t(AF_INET)
                destination.sin_port = target.port.bigEndian
                guard Darwin.inet_pton(AF_INET, target.host, &destination.sin_addr) == 1 else { continue }

                let sent = packet.withUnsafeBytes { buffer in
                    withUnsafePointer(to: &destination) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                            Darwin.sendto(
                                fd,
                                buffer.baseAddress,
                                buffer.count,
                                0,
                                sockaddrPointer,
                                socklen_t(MemoryLayout<sockaddr_in>.size)
                            )
                        }
                    }
                }
                if sent >= 0 {
                    sentAny = true
                } else {
                    lastErrno = errno
                }
            }

            if !sentAny {
                throw Failure.socketError(lastErrno)
            }
        }.value
    }
}


