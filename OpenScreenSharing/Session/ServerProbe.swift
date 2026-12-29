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

nonisolated private extension ServerProbe {
    var authentication: ServerAuthentication {
        ServerAuthentication(
            account: supportsAccount,
            requestPermission: supportsRequestControl || supportsRequestObserve,
            vncPassword: supportsVNCPassword,
            noPassword: supportsNoPassword
        )
    }
}

nonisolated enum ServerProber {
    private nonisolated struct ProbeKey: Hashable, Sendable {
        let host: String
        let port: Int?
        let remoteProtocol: RemoteProtocol?
        let checksOwnScreen: Bool
    }

    private nonisolated final class InFlightProbe: @unchecked Sendable {
        var task: Task<Void, Never>?
        var waiters: [UInt64: CheckedContinuation<Result<ProbedServer, SessionFailure>, Never>] = [:]
        var finished = false
    }

    private nonisolated struct ProbeRegistry {
        var nextID: UInt64 = 0
        var active: [ProbeKey: InFlightProbe] = [:]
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
                let task = Task {
                    let result = await runSingleProbe(
                        host: host, port: port, remoteProtocol: remoteProtocol, checksOwnScreen: checksOwnScreen
                    )
                    let waiters = probeRegistry.withLock { registry -> [CheckedContinuation<Result<ProbedServer, SessionFailure>, Never>] in
                        entry.finished = true
                        entry.task = nil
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
                let shouldCancelTask = probeRegistry.withLock { _ -> Bool in
                    if entry.finished {
                        return true
                    }
                    entry.task = task
                    return false
                }
                if shouldCancelTask {
                    task.cancel()
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
            let action = probeRegistry.withLock {
                registry -> (CheckedContinuation<Result<ProbedServer, SessionFailure>, Never>?, Task<Void, Never>?) in
                guard let entry = registry.active[key] else { return (nil, nil) }
                let continuation = entry.waiters.removeValue(forKey: waiterID)
                if entry.waiters.isEmpty, !entry.finished {
                    entry.finished = true
                    registry.active[key] = nil
                    let task = entry.task
                    entry.task = nil
                    return (continuation, task)
                }
                return (continuation, nil)
            }
            action.1?.cancel()
            action.0?.resume(returning: .failure(SessionFailure(.other)))
        }
    }

    private static func runSingleProbe(
        host: String, port: Int?, remoteProtocol: RemoteProtocol?, checksOwnScreen: Bool
    ) async -> Result<ProbedServer, SessionFailure> {
        LibsharingLog.installed
        let probe: ServerProbe
        do {
            switch remoteProtocol {
            case .vnc: probe = try await probeServer(host, Int32(port ?? RemoteProtocol.vnc.defaultPort), checksOwnScreen)
            case .rdp: probe = try await probeRDPServer(host, Int32(port ?? RemoteProtocol.rdp.defaultPort), checksOwnScreen)
            case nil: probe = try await probeProtocol(host, Int32(port ?? 0), checksOwnScreen)
            }
        } catch {
            return .failure(SessionFailure(.other, message: error.localizedDescription))
        }
        guard probe.errorCode == ErrorNone else {
            return .failure(failure(code: probe.errorCode, message: probe.errorMessage, fingerprint: probe.fingerprint))
        }
        return .success(
            ProbedServer(
                address: ComputerAddress(host: host, port: Int(probe.port)),
                remoteProtocol: probe.protocol == ProtocolRDP ? .rdp : .vnc,
                authentication: probe.authentication,
                fingerprint: probe.fingerprint,
                viaProxyTunnel: probe.viaProxyTunnel
            ))
    }

    static func checkLogin(
        _ server: ProbedServer, credentials: SessionCredentials, allowsUnverifiedLogin: Bool = false
    ) async -> Result<LoginCheck, SessionFailure> {
        guard !Task.isCancelled else { return .failure(SessionFailure(.other)) }
        LibsharingLog.installed
        let options = newSessionOptions()!
        options.protocol = server.remoteProtocol == .rdp ? ProtocolRDP : ProtocolRFB
        options.host = server.address.host
        options.port = Int32(server.address.port)
        options.trustedFingerprint = server.fingerprint
        options.allowUnverifiedLogin = allowsUnverifiedLogin
        credentials.apply(to: options, observes: false)
        defer {
            if server.remoteProtocol == .vnc {
                AvailabilityProbe.noteVNCSessionClosed()
            }
        }
        do {
            let check = try await Libsharing.checkLogin(options)
            guard check.errorCode == ErrorNone else {
                return .failure(failure(code: check.errorCode, message: check.errorMessage, fingerprint: check.fingerprint))
            }
            return .success(LoginCheck(supportsHighPerformance: check.supportsHighPerformance, fingerprint: check.fingerprint))
        } catch {
            return .failure(SessionFailure(.other, message: error.localizedDescription))
        }
    }

    static func resolveRoute(
        endpoints: [ComputerEndpoint], remoteProtocol: RemoteProtocol, trustedFingerprint: String, checksOwnScreen: Bool = false
    ) async -> Result<ResolvedRoute, SessionFailure> {
        guard !endpoints.isEmpty else { return .failure(SessionFailure(.hostNotFound)) }
        guard !Task.isCancelled else { return .failure(SessionFailure(.other)) }
        LibsharingLog.installed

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

        let protocolValue = remoteProtocol == .rdp ? ProtocolRDP : ProtocolRFB
        do {
            let resolved = try await Libsharing.resolveRoute(protocolValue, uniqueTargets, trustedFingerprint, checksOwnScreen)
            let probe = resolved.probe
            guard probe.errorCode == ErrorNone else {
                return .failure(failure(code: probe.errorCode, message: probe.errorMessage, fingerprint: probe.fingerprint))
            }
            let mappedIndex = originalIndices.indices.contains(Int(resolved.index)) ? originalIndices[Int(resolved.index)] : 0
            return .success(
                ResolvedRoute(
                    endpoint: endpoints[mappedIndex],
                    authentication: probe.authentication,
                    fingerprint: probe.fingerprint,
                    viaProxyTunnel: probe.viaProxyTunnel
                ))
        } catch {
            return .failure(SessionFailure(.other, message: error.localizedDescription))
        }
    }

    static func suggestTailscaleAddresses(
        name: String,
        endpoints: [ComputerEndpoint],
        remoteProtocol: RemoteProtocol,
        trustedFingerprint: String,
        sshHost: String?,
        credentials: SessionCredentials?,
        tailnetSuffixHints: [String] = []
    ) async -> [ComputerAddress] {
        guard !Task.isCancelled else { return [] }
        LibsharingLog.installed
        var seenHosts: Set<String> = []
        seenHosts.reserveCapacity(endpoints.count + tailnetSuffixHints.count)
        var uniqueHosts: [String] = []
        uniqueHosts.reserveCapacity(endpoints.count + tailnetSuffixHints.count)
        for endpoint in endpoints {
            let host = endpoint.address.host
            if seenHosts.insert(host.lowercased()).inserted {
                uniqueHosts.append(host)
            }
        }
        for rawSuffix in tailnetSuffixHints {
            var suffix = rawSuffix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while suffix.hasSuffix(".") {
                suffix.removeLast()
            }
            guard !suffix.isEmpty,
                  !suffix.hasPrefix("."),
                  suffix.hasSuffix(".ts.net") || suffix.hasSuffix(".tailscale.net")
            else { continue }
            let hintHost = "_tailnet-hint.\(suffix)"
            if seenHosts.insert(hintHost).inserted {
                uniqueHosts.append(hintHost)
            }
        }
        let account = credentials?.account
        let hosts = try? await Libsharing.suggestTailscaleAddresses(
            remoteProtocol == .rdp ? ProtocolRDP : ProtocolRFB,
            Int32(remoteProtocol.defaultPort),
            name,
            uniqueHosts,
            trustedFingerprint,
            sshHost ?? "",
            account?.username ?? "",
            account?.password ?? ""
        )
        return (hosts ?? []).map { ComputerAddress(host: $0, port: remoteProtocol.defaultPort) }
    }

    private static func failure(code: Int32, message: String, fingerprint: String) -> SessionFailure {
        switch code {
        case ErrorAuthentication: SessionFailure(.authenticationFailed, message: message)
        case ErrorPermissionDenied: SessionFailure(.permissionDenied, message: message)
        case ErrorHostNotFound: SessionFailure(.hostNotFound, message: message)
        case ErrorOwnScreen: SessionFailure(.ownScreen, message: message)
        case ErrorNetwork: SessionFailure(.unreachable, message: message)
        case ErrorUnsupportedServer: SessionFailure(.unsupported, message: message)
        case ErrorCertificateChanged: SessionFailure(.certificateChanged(fingerprint: fingerprint), message: message)
        case ErrorUnverifiedServer: SessionFailure(.unverifiedServer, message: message)
        default: SessionFailure(.other, message: message)
        }
    }
}
