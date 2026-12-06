import Foundation
import Network
import Perception
import dnssd

nonisolated struct NetworkPathSnapshot: Equatable, Sendable {
    var isSatisfied: Bool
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

    private let nearby: NearbyBrowser
    private var servers: [ComputerAddress: RemoteProtocol] = [:]
    @PerceptionIgnored private var probes: [ComputerAddress: Task<Void, Never>] = [:]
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
    }

    private func handleNetworkPathChange(_ snapshot: NetworkPathSnapshot) {
        guard activeClients > 0, snapshot.isSatisfied else { return }
        for address in servers.keys {
            probe(address)
        }
    }

    func update(servers: [ComputerAddress: RemoteProtocol]) {
        for address in self.servers.keys where servers[address] == nil {
            probes[address]?.cancel()
            probes[address] = nil
            availability[address] = nil
        }
        let changed = servers.keys.filter { self.servers[$0] != servers[$0] }
        self.servers = servers
        guard activeClients > 0 else { return }
        for address in changed {
            availability[address] = nil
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
            while !Task.isCancelled {
                let outcome = await check(address, isLocal: isLocal, serverKey: serverKey)
                guard !Task.isCancelled else { return }
                if availability[address] != outcome.result {
                    availability[address] = outcome.result
                }
                let sleepInterval: TimeInterval
                if outcome.viaNearby {
                    currentInterval = baseInterval
                    lastResult = outcome.result
                    hasSample = true
                    sleepInterval = Self.nearbySteadyInterval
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

    private func check(
        _ address: ComputerAddress, isLocal: Bool, serverKey: String
    ) async -> (result: ComputerAvailability?, viaNearby: Bool) {
        if servers[address] == .rdp {
            let answer = await AvailabilityProbe.check(address, remoteProtocol: .rdp)
            return (answer == .nothing ? .unavailable : .available, false)
        }
        if nearby.hasCurrentService(matching: address, remoteProtocol: .vnc) {
            return (.available, true)
        }
        if isLocal, nearby.lacksHost(matching: address) {
            return (.unavailable, true)
        }
        if pingedServers.contains(serverKey) {
            return (await PingProbe.check(address.host), false)
        }
        await AvailabilityProbe.waitAfterVNCSessionClose()
        guard !Task.isCancelled else { return (nil, false) }
        if nearby.hasCurrentService(matching: address, remoteProtocol: .vnc) {
            return (.available, true)
        }
        if isLocal, nearby.lacksHost(matching: address) {
            return (.unavailable, true)
        }
        switch await AvailabilityProbe.check(address, remoteProtocol: .vnc) {
        case .mac:
            return (.available, false)
        case .otherServer:
            rememberPingedServer(address)
            return (.available, false)
        case .nothing:
            return (.unavailable, false)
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
    private static let queue = DispatchQueue(label: "io.nekohasekai.screensharing.ping", qos: .utility)
    private static let retryInterval: TimeInterval = 1
    private static let timeout: TimeInterval = 5
    private static let identifier = UInt16.random(in: 1...UInt16.max)
    private static let sequence = LockedState(initialState: UInt16(0))
    private static let coordinator = Coordinator()

    static func check(_ host: String) async -> ComputerAvailability? {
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
        var continuation: CheckedContinuation<ComputerAvailability?, Never>?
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

        func attach(waiter: Waiter, continuation: CheckedContinuation<ComputerAvailability?, Never>) {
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
                self.finish(self.inconclusive ? nil : .unavailable)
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
            guard let socket = sockets[key] else { return }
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
            finish(inconclusive ? nil : .unavailable)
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
                        finish(.available)
                        return
                    }
                }
            }
        }

        private func finish(_ result: ComputerAvailability?) {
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
