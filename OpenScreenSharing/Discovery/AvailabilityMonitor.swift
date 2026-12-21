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

/// With its blacklist enabled, TigerVNC counts banner-only connections until authentication succeeds
/// (tigervnc 086c692, common/rfb/Blacklist.cxx:52-89, common/rfb/VNCServerST.cxx:141-161,
/// common/rfb/VNCServerST.cxx:741-745).
@Perceptible
final class AvailabilityMonitor {
    private(set) var availability: [ComputerAddress: ComputerAvailability] = [:]
    private(set) var latencies: [ComputerAddress: Int] = [:]

    private let nearby: NearbyBrowser
    private var servers: [ComputerAddress: RemoteProtocol] = [:]
    @PerceptionIgnored private var probes: [ComputerAddress: Task<Void, Never>] = [:]
    @PerceptionIgnored private var lastLatencySample: [ComputerAddress: TimeInterval] = [:]
    @PerceptionIgnored private var activeClients = 0
    @PerceptionIgnored private var pingedServers: Set<String>
    @PerceptionIgnored nonisolated(unsafe) private var pathObserverID: UUID?
    private static let pingedServersKey = "availabilityPingedServers"
    private static let refreshInterval: TimeInterval = 1
    private static let maxRefreshInterval: TimeInterval = 5
    private static let maxOfflinePrivateRefreshInterval: TimeInterval = 30
    private static let remoteRefreshInterval: TimeInterval = 5
    private static let maxRemoteRefreshInterval: TimeInterval = 45
    private static let nearbySteadyInterval: TimeInterval = 30
    private static let nearbyRefreshRecheckInterval: TimeInterval = 2.3
    private static let privateLatencyInterval: TimeInterval = 10
    private static let remoteLatencyInterval: TimeInterval = 25

    init(nearby: NearbyBrowser) {
        self.nearby = nearby
        pingedServers = Set(PreferenceStore.shared.value([String].self, for: Self.pingedServersKey) ?? [])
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
        if servers[address] == .vnc, address.isLocal, nearby.lacksHost(matching: address) {
            return .unavailable
        }
        return availability[address]
    }

    func latencyMs(of address: ComputerAddress) -> Int? {
        guard availability(of: address) == .available else { return nil }
        return latencies[address]
    }

    func latencyMs(of computer: Computer) -> Int? {
        var best: Int?
        for endpoint in computer.endpoints {
            guard let ms = latencyMs(of: endpoint.address) else { continue }
            best = best.map { min($0, ms) } ?? ms
        }
        return best
    }

    func start() {
        activeClients += 1
        guard activeClients == 1 else { return }
        pathObserverID = NetworkPathMonitor.shared.addObserver { [weak self] snapshot, previous in
            guard let self, previous != nil else { return }
            self.handleNetworkPathChange(snapshot)
        }
        for address in servers.keys {
            probe(address)
        }
    }

    func stop() {
        activeClients = max(0, activeClients - 1)
        guard activeClients == 0 else { return }
        if let id = pathObserverID {
            pathObserverID = nil
            NetworkPathMonitor.shared.removeObserver(id)
        }
        probes.values.forEach { $0.cancel() }
        probes.removeAll()
        availability.removeAll()
        latencies.removeAll()
        lastLatencySample.removeAll()
    }

    func refreshNow() {
        guard activeClients > 0 else { return }
        lastLatencySample.removeAll()
        for address in servers.keys {
            probe(address)
        }
    }

    private func handleNetworkPathChange(_ snapshot: NetworkPathSnapshot) {
        guard activeClients > 0, snapshot.isSatisfied else { return }
        lastLatencySample.removeAll()
        for address in servers.keys {
            probe(address)
        }
    }

    func update(servers: [ComputerAddress: RemoteProtocol]) {
        for address in self.servers.keys where servers[address] == nil {
            probes[address]?.cancel()
            probes[address] = nil
            availability[address] = nil
            latencies[address] = nil
            lastLatencySample[address] = nil
        }
        let changed = servers.keys.filter { self.servers[$0] != servers[$0] }
        self.servers = servers
        guard activeClients > 0 else { return }
        for address in changed {
            availability[address] = nil
            latencies[address] = nil
            lastLatencySample[address] = nil
            probe(address)
        }
    }

    private func probe(_ address: ComputerAddress) {
        probes[address]?.cancel()
        let isLocal = address.isLocal
        let serverKey = address.serverKey
        let isPrivate = address.kind == .privateNetwork
        let baseInterval = isPrivate ? Self.refreshInterval : Self.remoteRefreshInterval
        probes[address] = Task {
            var currentInterval = baseInterval
            var lastResult: ComputerAvailability?
            var hasSample = false
            let latencyInterval = isPrivate ? Self.privateLatencyInterval : Self.remoteLatencyInterval
            while !Task.isCancelled {
                let outcome = await check(address, isLocal: isLocal, serverKey: serverKey)
                guard !Task.isCancelled else { return }
                if availability[address] != outcome.result {
                    availability[address] = outcome.result
                }
                if outcome.result == .available {
                    let now = ProcessInfo.processInfo.systemUptime
                    if let measured = outcome.latencyMs {
                        if latencies[address] != measured {
                            latencies[address] = measured
                        }
                        lastLatencySample[address] = now
                    } else if now - (lastLatencySample[address] ?? -.infinity) >= latencyInterval {
                        lastLatencySample[address] = now
                        let sampledMs = await sampleLatency(for: address, serverKey: serverKey)
                        guard !Task.isCancelled else { return }
                        if availability[address] == .available, latencies[address] != sampledMs {
                            latencies[address] = sampledMs
                        }
                    }
                } else if outcome.result == .unavailable {
                    if latencies[address] != nil {
                        latencies[address] = nil
                    }
                    lastLatencySample[address] = nil
                }
                let sleepInterval: TimeInterval
                if outcome.viaNearby {
                    currentInterval = baseInterval
                    lastResult = outcome.result
                    hasSample = true
                    let remoteProtocol = servers[address] ?? .vnc
                    sleepInterval = nearby.isRefreshing(remoteProtocol)
                        ? Self.nearbyRefreshRecheckInterval
                        : Self.nearbySteadyInterval
                } else {
                    let maxInterval: TimeInterval =
                        if isPrivate {
                            outcome.result == .available ? Self.maxRefreshInterval : Self.maxOfflinePrivateRefreshInterval
                        } else {
                            Self.maxRemoteRefreshInterval
                        }
                    if hasSample, outcome.result == lastResult {
                        currentInterval = min(maxInterval, currentInterval * 2)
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

    private func sampleLatency(for address: ComputerAddress, serverKey: String) async -> Int? {
        if let ping = await PingProbe.measure(address.host), ping.availability == .available, let ms = ping.latencyMs {
            return ms
        }
        guard !Task.isCancelled, !pingedServers.contains(serverKey) else { return nil }
        switch await EndpointLatencyProbe.measure(host: address.host, port: address.port) {
        case .latencyMs(let ms): return ms
        case .unreachable: return nil
        }
    }

    private func check(
        _ address: ComputerAddress, isLocal: Bool, serverKey: String
    ) async -> (result: ComputerAvailability?, viaNearby: Bool, latencyMs: Int?) {
        if servers[address] == .rdp {
            let answer = await AvailabilityProbe.check(address, remoteProtocol: .rdp)
            return (answer == .nothing ? .unavailable : .available, false, nil)
        }
        if nearby.hasCurrentService(matching: address, remoteProtocol: .vnc) {
            return (.available, true, nil)
        }
        if isLocal, nearby.lacksHost(matching: address) {
            return (.unavailable, true, nil)
        }
        if pingedServers.contains(serverKey) {
            let ping = await PingProbe.measure(address.host)
            return (ping?.availability, false, ping?.latencyMs)
        }
        await AvailabilityProbe.waitAfterVNCSessionClose()
        guard !Task.isCancelled else { return (nil, false, nil) }
        if nearby.hasCurrentService(matching: address, remoteProtocol: .vnc) {
            return (.available, true, nil)
        }
        if isLocal, nearby.lacksHost(matching: address) {
            return (.unavailable, true, nil)
        }
        switch await AvailabilityProbe.check(address, remoteProtocol: .vnc) {
        case .mac:
            return (.available, false, nil)
        case .otherServer:
            rememberPingedServer(address)
            return (.available, false, nil)
        case .nothing:
            return (.unavailable, false, nil)
        }
    }

    private func rememberPingedServer(_ address: ComputerAddress) {
        guard pingedServers.insert(address.serverKey).inserted else { return }
        PreferenceStore.shared.set(pingedServers.sorted(), for: Self.pingedServersKey)
    }
}

extension ComputerAddress {
    fileprivate var isLocal: Bool {
        if bonjourServiceName != nil { return true }
        let lowered = host.lowercased()
        return lowered.hasSuffix(".local") || lowered.hasSuffix(".local.")
    }

    fileprivate var serverKey: String {
        "\(host.lowercased()):\(port)"
    }
}

nonisolated enum AvailabilityProbe {
    enum Answer: Sendable {
        /// Apple's Screen Sharing, which announces RFB 3.889 (screensharingd 756.36.5.2, macOS 27.0.1 26A434,
        /// UUID 44908B06-F788-3822-ABC4-2285001F6A8D, sub_10002fcb4 0x10003061c..0x10003062c).
        case mac
        case otherServer
        case nothing
    }

    private static let queue = DispatchQueue(label: "io.nekohasekai.screensharing.availability", qos: .utility)
    private static let connectionTimeout = 15
    private static let bannerTimeout: TimeInterval = 5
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
        guard !Task.isCancelled else { return .nothing }
        let key = ProbeKey(host: address.host.lowercased(), port: address.port, remoteProtocol: remoteProtocol)
        let waiter = coordinator.makeWaiter(key: key, address: address)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                coordinator.attach(waiter: waiter, continuation: continuation)
            }
        } onCancel: {
            coordinator.cancel(waiter: waiter)
        }
    }

    private static func answer(for banner: Data?) -> Answer {
        guard let banner, banner.starts(with: "RFB ".utf8) else { return .nothing }
        return banner.starts(with: "RFB 003.889".utf8) ? .mac : .otherServer
    }

    private nonisolated final class Waiter: @unchecked Sendable {
        let id: UInt64
        let key: ProbeKey
        let address: ComputerAddress
        var continuation: CheckedContinuation<Answer, Never>?
        var cancelled = false
        weak var attempt: Attempt?

        init(id: UInt64, key: ProbeKey, address: ComputerAddress) {
            self.id = id
            self.key = key
            self.address = address
        }
    }

    private nonisolated final class Coordinator: @unchecked Sendable {
        private let nextID = LockedState(initialState: UInt64(0))
        // Accessed exclusively on AvailabilityProbe.queue.
        private var inFlight: [ProbeKey: Attempt] = [:]

        func makeWaiter(key: ProbeKey, address: ComputerAddress) -> Waiter {
            let id = nextID.withLock { value in
                value &+= 1
                return value
            }
            return Waiter(id: id, key: key, address: address)
        }

        func attach(waiter: Waiter, continuation: CheckedContinuation<Answer, Never>) {
            AvailabilityProbe.queue.async { [self] in
                guard !waiter.cancelled else {
                    continuation.resume(returning: .nothing)
                    return
                }
                waiter.continuation = continuation
                if let existing = inFlight[waiter.key], !existing.isFinished {
                    waiter.attempt = existing
                    existing.addWaiter(waiter)
                    return
                }
                let attempt = Attempt(key: waiter.key, address: waiter.address) { [self] key, finishedAttempt in
                    if inFlight[key] === finishedAttempt {
                        inFlight[key] = nil
                    }
                }
                inFlight[waiter.key] = attempt
                waiter.attempt = attempt
                attempt.addWaiter(waiter)
                attempt.startOnQueue()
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
                    continuation.resume(returning: .nothing)
                }
            }
        }
    }

    private nonisolated final class Attempt: @unchecked Sendable {
        private let key: ProbeKey
        private let address: ComputerAddress
        private let onFinish: (ProbeKey, Attempt) -> Void
        private var connection: NWConnection?
        private var bannerTimeoutWork: DispatchWorkItem?
        private var waiters: [UInt64: Waiter] = [:]
        private var finished = false

        var isFinished: Bool { finished }

        init(key: ProbeKey, address: ComputerAddress, onFinish: @escaping (ProbeKey, Attempt) -> Void) {
            self.key = key
            self.address = address
            self.onFinish = onFinish
        }

        func addWaiter(_ waiter: Waiter) {
            waiters[waiter.id] = waiter
        }

        func removeWaiter(_ waiter: Waiter) {
            waiters.removeValue(forKey: waiter.id)
            if let continuation = waiter.continuation {
                waiter.continuation = nil
                continuation.resume(returning: .nothing)
            }
            if waiters.isEmpty {
                finish(.nothing)
            }
        }

        func startOnQueue() {
            guard !finished else { return }
            let connection = NWConnection(
                host: NWEndpoint.Host(address.host),
                port: NWEndpoint.Port(integerLiteral: UInt16(clamping: address.port)),
                using: AvailabilityProbe.tcpParameters
            )
            self.connection = connection
            let remoteProtocol = key.remoteProtocol
            connection.stateUpdateHandler = { [self] state in
                switch state {
                case .ready where remoteProtocol == .rdp:
                    finish(.otherServer)
                case .ready:
                    let timeout = DispatchWorkItem { [weak self] in
                        self?.finish(.nothing)
                    }
                    bannerTimeoutWork = timeout
                    AvailabilityProbe.queue.asyncAfter(deadline: .now() + AvailabilityProbe.bannerTimeout, execute: timeout)
                    connection.receive(minimumIncompleteLength: 12, maximumLength: 12) { [self] data, _, _, _ in
                        finish(AvailabilityProbe.answer(for: data))
                    }
                case .waiting, .failed, .cancelled:
                    finish(.nothing)
                default:
                    break
                }
            }
            connection.start(queue: AvailabilityProbe.queue)
        }

        private func finish(_ answer: Answer) {
            guard !finished else { return }
            finished = true
            bannerTimeoutWork?.cancel()
            bannerTimeoutWork = nil
            connection?.stateUpdateHandler = nil
            connection?.cancel()
            connection = nil
            onFinish(key, self)
            let pending = waiters
            waiters.removeAll()
            for waiter in pending.values {
                let continuation = waiter.continuation
                waiter.continuation = nil
                continuation?.resume(returning: answer)
            }
        }
    }
}

nonisolated enum PingProbe {
    nonisolated struct Result: Sendable {
        let availability: ComputerAvailability
        let latencyMs: Int?
    }

    private static let queue = DispatchQueue(label: "io.nekohasekai.screensharing.ping", qos: .utility)
    private static let retryInterval: TimeInterval = 1
    private static let timeout: TimeInterval = 5
    private static let identifier = UInt16.random(in: 1...UInt16.max)
    private static let sequence = LockedState(initialState: UInt16(0))
    private static let coordinator = Coordinator()

    static func check(_ host: String) async -> ComputerAvailability? {
        await measure(host)?.availability
    }

    static func measure(_ host: String) async -> Result? {
        guard !Task.isCancelled else { return nil }
        let waiter = coordinator.makeWaiter(host: host)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                coordinator.attach(waiter: waiter, continuation: continuation)
            }
        } onCancel: {
            coordinator.cancel(waiter: waiter)
        }
    }

    private nonisolated final class Waiter: @unchecked Sendable {
        let id: UInt64
        let key: String
        let host: String
        var continuation: CheckedContinuation<Result?, Never>?
        var cancelled = false
        weak var attempt: Attempt?

        init(id: UInt64, key: String, host: String) {
            self.id = id
            self.key = key
            self.host = host
        }
    }

    private nonisolated final class Coordinator: @unchecked Sendable {
        private let nextID = LockedState(initialState: UInt64(0))
        // Accessed exclusively on PingProbe.queue.
        private var inFlight: [String: Attempt] = [:]

        func makeWaiter(host: String) -> Waiter {
            let id = nextID.withLock { value in
                value &+= 1
                return value
            }
            return Waiter(id: id, key: host.lowercased(), host: host)
        }

        func attach(waiter: Waiter, continuation: CheckedContinuation<Result?, Never>) {
            PingProbe.queue.async { [self] in
                guard !waiter.cancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                waiter.continuation = continuation
                if let existing = inFlight[waiter.key], !existing.isFinished {
                    waiter.attempt = existing
                    existing.addWaiter(waiter)
                    return
                }
                let attempt = Attempt(key: waiter.key, host: waiter.host) { [self] key, finishedAttempt in
                    if inFlight[key] === finishedAttempt {
                        inFlight[key] = nil
                    }
                }
                inFlight[waiter.key] = attempt
                waiter.attempt = attempt
                attempt.addWaiter(waiter)
                attempt.startOnQueue()
            }
        }

        func cancel(waiter: Waiter) {
            PingProbe.queue.async {
                guard !waiter.cancelled else { return }
                waiter.cancelled = true
                if let attempt = waiter.attempt {
                    attempt.removeWaiter(waiter)
                } else if let continuation = waiter.continuation {
                    waiter.continuation = nil
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private nonisolated final class Attempt: @unchecked Sendable {
        private nonisolated struct Socket {
            let descriptor: Int32
            let reader: DispatchSourceRead
            let address: Data
            let request: [UInt8]
            let sequence: UInt16
            let isIPv6: Bool
            var sendNanos: UInt64 = 0
        }

        private let key: String
        private let host: String
        private let onFinish: (String, Attempt) -> Void
        private var waiters: [UInt64: Waiter] = [:]
        private var finished = false
        private var reference: DNSServiceRef?
        private var sockets: [Data: Socket] = [:]
        private var unansweredFamilies: Set<Int32> = []
        private var moreComing = false
        private var unreachable = false
        private var inconclusive = false
        private var retry: DispatchSourceTimer?
        private var timeoutWork: DispatchWorkItem?

        var isFinished: Bool { finished }

        init(key: String, host: String, onFinish: @escaping (String, Attempt) -> Void) {
            self.key = key
            self.host = host
            self.onFinish = onFinish
        }

        func addWaiter(_ waiter: Waiter) {
            waiters[waiter.id] = waiter
        }

        func removeWaiter(_ waiter: Waiter) {
            waiters.removeValue(forKey: waiter.id)
            if let continuation = waiter.continuation {
                waiter.continuation = nil
                continuation.resume(returning: nil)
            }
            if waiters.isEmpty {
                finish(nil)
            }
        }

        func startOnQueue() {
            guard !finished else { return }
            var hints = addrinfo()
            hints.ai_flags = AI_NUMERICHOST
            hints.ai_socktype = SOCK_DGRAM
            var list: UnsafeMutablePointer<addrinfo>?
            if getaddrinfo(host, nil, &hints, &list) == 0, let list {
                defer { freeaddrinfo(list) }
                add(list.pointee.ai_addr)
                guard !sockets.isEmpty else {
                    finish(nil)
                    return
                }
            } else {
                // With protocol 0, mDNSResponder queries both A and AAAA with SuppressUnusable and, with
                // ReturnIntermediates, answers a suppressed family negatively (mDNSResponder-2881.0.25,
                // mDNSShared/ClientRequests.c:117-121, mDNSCore/mDNS.c:5482-5494).
                unansweredFamilies = [AF_INET, AF_INET6]
                let error = DNSServiceGetAddrInfo(
                    &reference, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates), 0, 0, host,
                    { _, flags, _, error, _, address, _, context in
                        guard let context else { return }
                        let attempt = Unmanaged<Attempt>.fromOpaque(context).takeUnretainedValue()
                        guard let address, error == kDNSServiceErr_NoError || error == kDNSServiceErr_NoSuchRecord else {
                            attempt.finish(nil)
                            return
                        }
                        attempt.moreComing = flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) != 0
                        attempt.unansweredFamilies.remove(Int32(address.pointee.sa_family))
                        if error == kDNSServiceErr_NoError {
                            if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 {
                                attempt.add(address)
                            } else {
                                let key = Data(bytes: address, count: Int(address.pointee.sa_len))
                                attempt.sockets.removeValue(forKey: key)?.reader.cancel()
                            }
                        }
                        attempt.settle()
                    }, Unmanaged.passUnretained(self).toOpaque())
                guard error == kDNSServiceErr_NoError, let reference else {
                    finish(nil)
                    return
                }
                guard DNSServiceSetDispatchQueue(reference, PingProbe.queue) == kDNSServiceErr_NoError else {
                    finish(nil)
                    return
                }
            }
            let retry = DispatchSource.makeTimerSource(queue: PingProbe.queue)
            retry.schedule(deadline: .now() + PingProbe.retryInterval, repeating: PingProbe.retryInterval)
            retry.setEventHandler { [self] in
                if sockets.count == 1, let key = sockets.keys.first {
                    send(key)
                } else if sockets.count > 1 {
                    for key in Array(sockets.keys) {
                        send(key)
                    }
                }
            }
            self.retry = retry
            retry.resume()

            let timeoutWork = DispatchWorkItem { [weak self] in
                guard let self, !self.finished else { return }
                self.finish(self.inconclusive ? nil : Result(availability: .unavailable, latencyMs: nil))
            }
            self.timeoutWork = timeoutWork
            PingProbe.queue.asyncAfter(deadline: .now() + PingProbe.timeout, execute: timeoutWork)
        }

        private func add(_ address: UnsafePointer<sockaddr>) {
            guard !finished else { return }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { return }
            let key = Data(bytes: address, count: Int(address.pointee.sa_len))
            guard sockets[key] == nil else { return }
            let isIPv6 = family == AF_INET6
            let descriptor = Darwin.socket(family, SOCK_DGRAM, isIPv6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP)
            guard descriptor >= 0 else {
                inconclusive = true
                settle()
                return
            }
            guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
                close(descriptor)
                inconclusive = true
                settle()
                return
            }
            let sequence = PingProbe.sequence.withLock { value in
                value &+= 1
                return value
            }
            var request = [UInt8](repeating: 0, count: 64)
            request[0] = isIPv6 ? 128 : 8
            request[4] = UInt8(PingProbe.identifier >> 8)
            request[5] = UInt8(PingProbe.identifier & 0xff)
            request[6] = UInt8(sequence >> 8)
            request[7] = UInt8(sequence & 0xff)
            for index in 8..<request.count {
                request[index] = UInt8(truncatingIfNeeded: index)
            }
            if !isIPv6 {
                let sum = PingProbe.checksum(request)
                request[2] = UInt8(sum >> 8)
                request[3] = UInt8(sum & 0xff)
            }
            let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: PingProbe.queue)
            reader.setCancelHandler { close(descriptor) }
            reader.setEventHandler { [self] in read(key) }
            sockets[key] = Socket(
                descriptor: descriptor, reader: reader, address: key, request: request, sequence: sequence, isIPv6: isIPv6)
            reader.resume()
            send(key)
        }

        private func send(_ key: Data) {
            guard var socket = sockets[key] else { return }
            if socket.sendNanos == 0 {
                socket.sendNanos = DispatchTime.now().uptimeNanoseconds
                sockets[key] = socket
            }
            let sent = socket.address.withUnsafeBytes { address in
                sendto(socket.descriptor, socket.request, socket.request.count, 0,
                    address.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(address.count))
            }
            guard sent < 0 else { return }
            switch errno {
            case EAGAIN, EWOULDBLOCK, EINTR:
                return
            case EHOSTDOWN, EHOSTUNREACH, ENETUNREACH, ENETDOWN:
                unreachable = true
            default:
                inconclusive = true
            }
            sockets.removeValue(forKey: key)?.reader.cancel()
            settle()
        }

        private func settle() {
            guard sockets.isEmpty, !moreComing, unreachable || unansweredFamilies.isEmpty else { return }
            finish(inconclusive ? nil : Result(availability: .unavailable, latencyMs: nil))
        }

        private func read(_ key: Data) {
            guard let socket = sockets[key], !finished else { return }
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 2048) { reply in
                guard let base = reply.baseAddress else { return }
                while true {
                    let received = recv(socket.descriptor, base, reply.count, 0)
                    guard received > 0 else {
                        if received < 0, errno == EINTR { continue }
                        if received == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
                            inconclusive = true
                            sockets.removeValue(forKey: key)?.reader.cancel()
                            settle()
                        }
                        return
                    }
                    var offset = 0
                    if !socket.isIPv6 {
                        guard received >= 20 else { continue }
                        offset = Int(base[0] & 0x0f) * 4
                        guard offset >= 20 else { continue }
                    }
                    guard received >= offset + 8, base[offset] == (socket.isIPv6 ? 129 : 0) else { continue }
                    let identifier = UInt16(base[offset + 4]) << 8 | UInt16(base[offset + 5])
                    let sequence = UInt16(base[offset + 6]) << 8 | UInt16(base[offset + 7])
                    if identifier == PingProbe.identifier, sequence == socket.sequence {
                        let now = DispatchTime.now().uptimeNanoseconds
                        let elapsed = now >= socket.sendNanos ? now - socket.sendNanos : 0
                        let ms = max(1, Int((elapsed + 500_000) / 1_000_000))
                        finish(Result(availability: .available, latencyMs: ms))
                        return
                    }
                }
            }
        }

        private func finish(_ result: Result?) {
            guard !finished else { return }
            finished = true
            timeoutWork?.cancel()
            timeoutWork = nil
            if let reference {
                DNSServiceRefDeallocate(reference)
            }
            reference = nil
            retry?.cancel()
            retry = nil
            sockets.values.forEach { $0.reader.cancel() }
            sockets.removeAll()
            onFinish(key, self)
            let pending = waiters
            waiters.removeAll()
            for waiter in pending.values {
                let continuation = waiter.continuation
                waiter.continuation = nil
                continuation?.resume(returning: result)
            }
        }
    }

    private static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index + 1 < bytes.count {
            sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < bytes.count {
            sum += UInt32(bytes[index]) << 8
        }
        while sum >> 16 != 0 {
            sum = (sum & 0xffff) + (sum >> 16)
        }
        return ~UInt16(sum)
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

nonisolated enum EndpointLatencyProbe {
    enum Result: Equatable, Sendable {
        case latencyMs(Int)
        case unreachable
    }

    private static let queue = DispatchQueue(label: "io.nekohasekai.screensharing.latency-probe", qos: .userInitiated)

    private final class ProbeState: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result, Never>?
        private var timeoutWorkItem: DispatchWorkItem?
        private var cancelled = false
        private let connection: NWConnection
        private let startNanos: UInt64

        init(connection: NWConnection, startNanos: UInt64) {
            self.connection = connection
            self.startNanos = startNanos
        }

        func start(
            continuation: CheckedContinuation<Result, Never>,
            timeout: TimeInterval,
            queue: DispatchQueue
        ) {
            lock.lock()
            if cancelled {
                lock.unlock()
                connection.stateUpdateHandler = nil
                connection.cancel()
                continuation.resume(returning: .unreachable)
                return
            }
            let workItem = DispatchWorkItem { [weak self] in
                self?.finish(with: .unreachable)
            }
            self.continuation = continuation
            self.timeoutWorkItem = workItem
            connection.stateUpdateHandler = { [weak self] connectionState in
                guard let self else { return }
                switch connectionState {
                case .ready:
                    self.finishWithElapsed()
                case .waiting, .failed, .cancelled:
                    self.finish(with: .unreachable)
                default:
                    break
                }
            }
            queue.asyncAfter(deadline: .now() + timeout, execute: workItem)
            connection.start(queue: queue)
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            guard let continuation else {
                lock.unlock()
                return
            }
            self.continuation = nil
            let workItem = timeoutWorkItem
            timeoutWorkItem = nil
            lock.unlock()

            workItem?.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.resume(returning: .unreachable)
        }

        func finish(with result: Result) {
            lock.lock()
            guard let continuation else {
                lock.unlock()
                return
            }
            self.continuation = nil
            let workItem = timeoutWorkItem
            timeoutWorkItem = nil
            lock.unlock()

            workItem?.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.resume(returning: result)
        }

        func finishWithElapsed() {
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsedNanos = now >= startNanos ? now - startNanos : 0
            let rounded = elapsedNanos.addingReportingOverflow(500_000)
            let msUInt64 = (rounded.overflow ? UInt64.max : rounded.partialValue) / 1_000_000
            let milliseconds = max(1, Int(min(msUInt64, UInt64(Int.max))))
            finish(with: .latencyMs(milliseconds))
        }
    }

    static func measure(host: String, port: Int, timeout: TimeInterval = 3) async -> Result {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty,
              let portValue = UInt16(exactly: port),
              portValue > 0,
              let nwPort = NWEndpoint.Port(rawValue: portValue)
        else {
            return .unreachable
        }
        let effectiveTimeout = timeout.isFinite ? max(0.1, timeout) : 3
        let connection = NWConnection(host: NWEndpoint.Host(trimmedHost), port: nwPort, using: .tcp)
        let state = ProbeState(connection: connection, startNanos: DispatchTime.now().uptimeNanoseconds)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.start(continuation: continuation, timeout: effectiveTimeout, queue: Self.queue)
            }
        } onCancel: {
            state.cancel()
        }
    }
}
