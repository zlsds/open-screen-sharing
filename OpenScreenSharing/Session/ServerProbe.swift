import Foundation
import Libsharing

nonisolated struct ServerAuthentication: Codable, Hashable, Sendable {
    var account: Bool
    var requestPermission: Bool
    var vncPassword: Bool
    var noPassword: Bool

    var openCredentials: SessionCredentials? {
        noPassword ? .noAuthentication : nil
    }
}

nonisolated struct ProbedServer: Hashable, Sendable {
    var address: ComputerAddress
    var remoteProtocol: RemoteProtocol
    var authentication: ServerAuthentication
    var fingerprint: String
    var viaProxyTunnel: Bool = false
}

nonisolated struct LoginCheck: Sendable {
    var supportsHighPerformance: Bool
    var fingerprint: String
}

nonisolated struct ResolvedRoute: Sendable {
    var endpoint: ComputerEndpoint
    var authentication: ServerAuthentication
    var fingerprint: String
    var viaProxyTunnel: Bool = false
}

nonisolated enum ServerProber {
    // Run blocking Go/CGO network probes on a dedicated concurrent queue so they never starve
    // Swift's cooperative thread pool when multiple endpoints or nearby hosts are probed in parallel.
    private static let probeQueue = DispatchQueue(
        label: "io.nekohasekai.screensharing.server-probe",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private nonisolated struct ProbeKey: Hashable, Sendable {
        let host: String
        let port: Int?
        let remoteProtocol: RemoteProtocol?
        let checksOwnScreen: Bool
    }

    private nonisolated final class InFlightProbe: @unchecked Sendable {
        let request = LibsharingNewProbeRequest()!
        var waiters: [UInt64: CheckedContinuation<Result<ProbedServer, SessionFailure>, Never>] = [:]
        var finished = false
    }

    private nonisolated struct ProbeRegistry {
        var nextID: UInt64 = 0
        var active: [ProbeKey: InFlightProbe] = [:]
    }

    private static let maxConcurrentProbes = 6

    private nonisolated struct LimiterState {
        var running = 0
        var pending: [@Sendable () -> Void] = []
        var head = 0
    }

    private static let limiter = LockedState(initialState: LimiterState())

    private static func enqueueProbeWork(_ work: @escaping @Sendable () -> Void) {
        let shouldRunNow = limiter.withLock { state -> Bool in
            if state.running < maxConcurrentProbes {
                state.running += 1
                return true
            }
            state.pending.append(work)
            return false
        }
        if shouldRunNow {
            runLimitedProbeWork(work)
        }
    }

    private static func runLimitedProbeWork(_ work: @escaping @Sendable () -> Void) {
        probeQueue.async {
            work()
            let next = limiter.withLock { state -> (@Sendable () -> Void)? in
                if state.head < state.pending.count {
                    let item = state.pending[state.head]
                    state.head += 1
                    if state.head == state.pending.count {
                        state.pending.removeAll(keepingCapacity: true)
                        state.head = 0
                    } else if state.head >= 32, state.head * 2 >= state.pending.count {
                        state.pending.removeFirst(state.head)
                        state.head = 0
                    }
                    return item
                }
                state.running -= 1
                return nil
            }
            if let next {
                runLimitedProbeWork(next)
            }
        }
    }

    private static let probeRegistry = LockedState(initialState: ProbeRegistry())

    static func probe(
        host: String, port: Int?, remoteProtocol: RemoteProtocol?, checksOwnScreen: Bool = false
    ) async -> Result<ProbedServer, SessionFailure> {
        guard !Task.isCancelled else { return .failure(SessionFailure(.other)) }
        let key = ProbeKey(host: host.lowercased(), port: port, remoteProtocol: remoteProtocol, checksOwnScreen: checksOwnScreen)
        let waiterID = probeRegistry.withLock { registry -> UInt64 in
            registry.nextID &+= 1
            return registry.nextID
        }
        let cancelledFlag = LockedState(initialState: false)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var entryToStart: InFlightProbe?
                let cancelledEarly = probeRegistry.withLock { registry -> Bool in
                    if cancelledFlag.withLock({ $0 }) {
                        return true
                    }
                    if let existing = registry.active[key], !existing.finished {
                        existing.waiters[waiterID] = continuation
                        return false
                    }
                    let created = InFlightProbe()
                    created.waiters[waiterID] = continuation
                    registry.active[key] = created
                    entryToStart = created
                    return false
                }
                if cancelledEarly {
                    continuation.resume(returning: .failure(SessionFailure(.other)))
                    return
                }
                guard let entry = entryToStart else { return }
                enqueueProbeWork {
                    guard !probeRegistry.withLock({ _ in entry.finished }) else { return }
                    LibsharingLog.installed
                    entry.request.checkOwnScreen = checksOwnScreen
                    let probe: LibsharingServerProbe =
                        switch remoteProtocol {
                        case .vnc: entry.request.probeServer(host, port: Int32(port ?? RemoteProtocol.vnc.defaultPort))!
                        case .rdp: entry.request.probeRDPServer(host, port: Int32(port ?? RemoteProtocol.rdp.defaultPort))!
                        case nil: entry.request.probeProtocol(host, port: Int32(port ?? 0))!
                        }
                    let result: Result<ProbedServer, SessionFailure>
                    if probe.errorCode != LibsharingErrorNone {
                        result = .failure(failure(code: probe.errorCode, message: probe.errorMessage, fingerprint: probe.fingerprint))
                    } else {
                        result = .success(
                            ProbedServer(
                                address: ComputerAddress(host: host, port: Int(probe.port)),
                                remoteProtocol: probe.protocol == LibsharingProtocolRDP ? .rdp : .vnc,
                                authentication: ServerAuthentication(
                                    account: probe.supportsAccount,
                                    requestPermission: probe.supportsRequestControl || probe.supportsRequestObserve,
                                    vncPassword: probe.supportsVNCPassword,
                                    noPassword: probe.supportsNoPassword
                                ),
                                fingerprint: probe.fingerprint,
                                viaProxyTunnel: probe.viaProxyTunnel
                            ))
                    }
                    let waiters = probeRegistry.withLock { registry -> [CheckedContinuation<Result<ProbedServer, SessionFailure>, Never>] in
                        entry.finished = true
                        if registry.active[key] === entry {
                            registry.active[key] = nil
                        }
                        let pending = Array(entry.waiters.values)
                        entry.waiters.removeAll()
                        return pending
                    }
                    for waiter in waiters {
                        waiter.resume(returning: result)
                    }
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
            let action = probeRegistry.withLock {
                registry -> (CheckedContinuation<Result<ProbedServer, SessionFailure>, Never>?, LibsharingProbeRequest?) in
                guard let entry = registry.active[key] else { return (nil, nil) }
                let continuation = entry.waiters.removeValue(forKey: waiterID)
                if entry.waiters.isEmpty, !entry.finished {
                    entry.finished = true
                    registry.active[key] = nil
                    return (continuation, entry.request)
                }
                return (continuation, nil)
            }
            action.1?.cancel()
            action.0?.resume(returning: .failure(SessionFailure(.other)))
        }
    }

    static func checkLogin(
        _ server: ProbedServer, credentials: SessionCredentials, allowsUnverifiedLogin: Bool = false
    ) async -> Result<LoginCheck, SessionFailure> {
        guard !Task.isCancelled else { return .failure(SessionFailure(.other)) }
        return await runRequest(cancelledValue: .failure(SessionFailure(.other))) { request in
            LibsharingLog.installed
            let options = LibsharingNewSessionOptions()!
            options.protocol = server.remoteProtocol == .rdp ? LibsharingProtocolRDP : LibsharingProtocolRFB
            options.host = server.address.host
            options.port = Int32(server.address.port)
            options.trustedFingerprint = server.fingerprint
            options.allowUnverifiedLogin = allowsUnverifiedLogin
            credentials.apply(to: options, observes: false)
            let check = request.checkLogin(options)!
            if server.remoteProtocol == .vnc {
                AvailabilityProbe.noteVNCSessionClosed()
            }
            guard check.errorCode == LibsharingErrorNone else {
                return .failure(failure(code: check.errorCode, message: check.errorMessage, fingerprint: check.fingerprint))
            }
            return .success(LoginCheck(supportsHighPerformance: check.supportsHighPerformance, fingerprint: check.fingerprint))
        }
    }

    static func resolveRoute(
        endpoints: [ComputerEndpoint], remoteProtocol: RemoteProtocol, trustedFingerprint: String, checksOwnScreen: Bool = false
    ) async -> Result<ResolvedRoute, SessionFailure> {
        guard !endpoints.isEmpty else { return .failure(SessionFailure(.hostNotFound)) }
        guard !Task.isCancelled else { return .failure(SessionFailure(.other)) }

        // Deduplicate normalized host:port targets so Go doesn't probe identical addresses twice,
        // while mapping the winning index back to the original endpoint.
        var seenTargets: Set<String> = []
        seenTargets.reserveCapacity(endpoints.count)
        var uniqueTargets: [String] = []
        uniqueTargets.reserveCapacity(endpoints.count)
        var originalIndices: [Int] = []
        originalIndices.reserveCapacity(endpoints.count)

        for (index, endpoint) in endpoints.enumerated() {
            let rawHost = endpoint.address.host
            let formattedHost = rawHost.contains(":") ? "[\(rawHost)]" : rawHost
            let dedupeKey = "\(formattedHost.lowercased()):\(endpoint.address.port)"
            if seenTargets.insert(dedupeKey).inserted {
                uniqueTargets.append("\(formattedHost):\(endpoint.address.port)")
                originalIndices.append(index)
            }
        }
        let targets = uniqueTargets.joined(separator: "\n")
        let indexMap = originalIndices

        return await runRequest(cancelledValue: .failure(SessionFailure(.other))) { request in
            LibsharingLog.installed
            request.checkOwnScreen = checksOwnScreen
            let protocolValue = remoteProtocol == .rdp ? LibsharingProtocolRDP : LibsharingProtocolRFB
            let resolved = request.resolveRoute(protocolValue, targets: targets, trustedFingerprint: trustedFingerprint)!
            guard let probe = resolved.probe else {
                return .failure(SessionFailure(.unreachable))
            }
            guard probe.errorCode == LibsharingErrorNone else {
                return .failure(failure(code: probe.errorCode, message: probe.errorMessage, fingerprint: probe.fingerprint))
            }
            let mappedIndex = indexMap.indices.contains(Int(resolved.index)) ? indexMap[Int(resolved.index)] : 0
            return .success(
                ResolvedRoute(
                    endpoint: endpoints[mappedIndex],
                    authentication: ServerAuthentication(
                        account: probe.supportsAccount,
                        requestPermission: probe.supportsRequestControl || probe.supportsRequestObserve,
                        vncPassword: probe.supportsVNCPassword,
                        noPassword: probe.supportsNoPassword
                    ),
                    fingerprint: probe.fingerprint,
                    viaProxyTunnel: probe.viaProxyTunnel
                ))
        }
    }

    static func suggestTailscaleAddresses(
        name: String,
        endpoints: [ComputerEndpoint],
        remoteProtocol: RemoteProtocol,
        trustedFingerprint: String,
        sshHost: String?,
        credentials: SessionCredentials?
    ) async -> [ComputerAddress] {
        guard !Task.isCancelled else { return [] }
        var seenHosts: Set<String> = []
        seenHosts.reserveCapacity(endpoints.count)
        var uniqueHosts: [String] = []
        uniqueHosts.reserveCapacity(endpoints.count)
        for endpoint in endpoints {
            let host = endpoint.address.host
            if seenHosts.insert(host.lowercased()).inserted {
                uniqueHosts.append(host)
            }
        }
        let existingHosts = uniqueHosts.joined(separator: "\n")
        let account = credentials?.account
        return await runRequest(cancelledValue: []) { request in
            LibsharingLog.installed
            let protocolValue = remoteProtocol == .rdp ? LibsharingProtocolRDP : LibsharingProtocolRFB
            let raw = request.suggestTailscaleAddresses(
                protocolValue,
                defaultPort: Int32(remoteProtocol.defaultPort),
                name: name,
                existingHosts: existingHosts,
                trustedFingerprint: trustedFingerprint,
                sshHost: sshHost ?? "",
                username: account?.username ?? "",
                password: account?.password ?? ""
            )
            return raw
                .split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { ComputerAddress(host: $0, port: remoteProtocol.defaultPort) }
        }
    }

    private static func runRequest<T: Sendable>(
        cancelledValue: @autoclosure @escaping @Sendable () -> T,
        _ work: @escaping @Sendable (LibsharingProbeRequest) -> T
    ) async -> T {
        let state = LockedState(initialState: (cancelled: false, request: LibsharingProbeRequest?.none))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enqueueProbeWork {
                    let request: LibsharingProbeRequest? = state.withLock { s in
                        guard !s.cancelled else { return nil }
                        let created = LibsharingNewProbeRequest()!
                        s.request = created
                        return created
                    }
                    guard let request else {
                        continuation.resume(returning: cancelledValue())
                        return
                    }
                    let result = work(request)
                    state.withLock { $0.request = nil }
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            let request = state.withLock { s -> LibsharingProbeRequest? in
                s.cancelled = true
                return s.request
            }
            request?.cancel()
        }
    }

    private static func failure(code: Int32, message: String, fingerprint: String) -> SessionFailure {
        switch code {
        case LibsharingErrorAuthentication: SessionFailure(.authenticationFailed, message: message)
        case LibsharingErrorPermissionDenied: SessionFailure(.permissionDenied, message: message)
        case LibsharingErrorHostNotFound: SessionFailure(.hostNotFound, message: message)
        case LibsharingErrorOwnScreen: SessionFailure(.ownScreen, message: message)
        case LibsharingErrorNetwork: SessionFailure(.unreachable, message: message)
        case LibsharingErrorUnsupportedServer: SessionFailure(.unsupported, message: message)
        case LibsharingErrorCertificateChanged: SessionFailure(.certificateChanged(fingerprint: fingerprint), message: message)
        case LibsharingErrorUnverifiedServer: SessionFailure(.unverifiedServer, message: message)
        default: SessionFailure(.other, message: message)
        }
    }
}
