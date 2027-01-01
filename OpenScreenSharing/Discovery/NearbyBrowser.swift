import Darwin
import Foundation
import Network
import Perception
import dnssd
import os

struct NearbyComputer: Identifiable, Hashable {
    var id: String { "\(remoteProtocol.rawValue):\(name)" }
    var name: String
    var remoteProtocol = RemoteProtocol.vnc
    var hostName: String?
    var port: Int?
    var model: String?
    var addresses: Set<Data> = []

    var address: ComputerAddress? {
        guard let hostName, let port else { return nil }
        return ComputerAddress(host: hostName, port: port)
    }
}

@Perceptible
final class NearbyBrowser {
    enum State: Equatable {
        case idle
        case browsing
        case failed(String)
    }

    private(set) var computers: [NearbyComputer] = []
    private(set) var state: State = .idle
    private(set) var hasSearched = false

    @PerceptionIgnored private var browser: NWBrowser?
    @PerceptionIgnored private var windowsBrowser: NWBrowser?
    @PerceptionIgnored private var resolvers: [String: ServiceResolver] = [:]
    @PerceptionIgnored private var windowsResolvers: [String: ServiceResolver] = [:]
    @PerceptionIgnored private var windowsProbes: [String: Task<Void, Never>] = [:]
    @PerceptionIgnored private var windowsAddresses: [String: Set<Data>] = [:]
    @PerceptionIgnored private var models: [String: String] = [:]
    @PerceptionIgnored private var serviceModels: [String: String] = [:]
    @PerceptionIgnored private var activeClients = 0
    @PerceptionIgnored private var restart: Task<Void, Never>?
    @PerceptionIgnored private var windowsRestart: Task<Void, Never>?
    @PerceptionIgnored private var search: Task<Void, Never>?
    @PerceptionIgnored private var refreshReconcileTask: Task<Void, Never>?
    @PerceptionIgnored private var pendingRefreshProtocols: Set<RemoteProtocol> = []
    @PerceptionIgnored private var isReady = false
    @PerceptionIgnored private var isWindowsReady = false
    @PerceptionIgnored private var isFixed = false
    @PerceptionIgnored private var resolvedAddresses: [String: Set<Data>] = [:]
    @PerceptionIgnored private var lookupIndex = LookupIndex()
    private var currentResults: Set<RemoteProtocol> = []

    private struct LookupIndex {
        var byNormalizedHost: [String: [Int]] = [:]
        var byExactName: [String: [Int]] = [:]
        var byRawAddress: [Data: [Int]] = [:]
        var hasUnresolvedVNC = false

        mutating func rebuild(from computers: [NearbyComputer], resolvedAddresses: [String: Set<Data>]) {
            byNormalizedHost.removeAll(keepingCapacity: true)
            byExactName.removeAll(keepingCapacity: true)
            byRawAddress.removeAll(keepingCapacity: true)
            hasUnresolvedVNC = false
            for (index, computer) in computers.enumerated() {
                if computer.remoteProtocol == .vnc, computer.hostName == nil {
                    hasUnresolvedVNC = true
                }
                if let hostName = computer.hostName {
                    byNormalizedHost[NearbyBrowser.normalized(hostName), default: []].append(index)
                }
                let normalizedName = NearbyBrowser.normalized(computer.name)
                if byNormalizedHost[normalizedName]?.last != index {
                    byNormalizedHost[normalizedName, default: []].append(index)
                }
                byExactName[computer.name, default: []].append(index)
                let rawAddresses = resolvedAddresses[computer.id] ?? computer.addresses
                for raw in rawAddresses {
                    byRawAddress[raw, default: []].append(index)
                }
            }
        }
    }

    private nonisolated static let browserQueue = DispatchQueue(label: "io.nekohasekai.screensharing.nearby", qos: .userInitiated)

    /// NWBrowser can reach .ready before any results callback (observed on macOS 27.0.1 26A434).
    private static let searchPresentationDelay: TimeInterval = 2
    private static let restartDelay: TimeInterval = 1

    #if DEBUG || DEMO
    convenience init(fixed computers: [NearbyComputer]) {
        self.init()
        setComputers(computers)
        state = .browsing
        hasSearched = true
        isFixed = true
        currentResults = [.vnc, .rdp]
    }
    #endif

    private func setComputers(_ updated: [NearbyComputer]) {
        guard updated != computers else { return }
        computers = updated
        lookupIndex.rebuild(from: updated, resolvedAddresses: resolvedAddresses)
    }

    func start() {
        guard !isFixed else { return }
        activeClients += 1
        guard browser == nil else { return }
        let hadCachedResults = !computers.isEmpty
        if hadCachedResults {
            pendingRefreshProtocols = [.vnc, .rdp]
            refreshReconcileTask?.cancel()
            refreshReconcileTask = Task {
                try? await Task.sleep(seconds: Self.searchPresentationDelay)
                guard !Task.isCancelled, activeClients > 0 else { return }
                refreshReconcileTask = nil
                reconcilePendingRefresh()
            }
        }
        browse()
        if !hasSearched {
            search = Task {
                try? await Task.sleep(seconds: Self.searchPresentationDelay)
                guard !Task.isCancelled else { return }
                hasSearched = true
            }
        }
    }

    private func browse() {
        isReady = false
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_rfb._tcp", domain: "local."), using: parameters)
        browser.stateUpdateHandler = { [weak self, weak browser] newState in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.handle(newState)
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            var names: [String] = []
            var models: [String: String] = [:]
            for result in results {
                guard case let .service(name, _, _, _) = result.endpoint else { continue }
                #if os(iOS)
                if result.interfaces.contains(where: { $0.type == .loopback }) { continue }
                #endif
                names.append(name)
                if case let .bonjour(record) = result.metadata, let model = record["model"], !model.isEmpty {
                    models[name] = model
                }
            }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.update(names: names, models: models)
            }
        }
        browser.start(queue: Self.browserQueue)
        self.browser = browser
        browseWindows(using: parameters)
        state = .browsing
    }

    // Windows advertises Delivery Optimization's peer cache on _dosvc._tcp by default, never Remote Desktop
    // (observed on Windows 11 26100 and 26200).
    private func browseWindows(using parameters: NWParameters) {
        isWindowsReady = false
        let browser = NWBrowser(for: .bonjour(type: "_dosvc._tcp", domain: "local."), using: parameters)
        browser.stateUpdateHandler = { [weak self, weak browser] newState in
            Task { @MainActor in
                guard let self, let browser, self.windowsBrowser === browser else { return }
                self.handleWindows(newState)
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            let names = Set(results.compactMap { result -> String? in
                guard case let .service(name, _, _, _) = result.endpoint,
                    !result.interfaces.contains(where: { $0.type == .loopback })
                else { return nil }
                return name
            })
            Task { @MainActor in
                guard let self, let browser, self.windowsBrowser === browser else { return }
                self.updateWindows(names: names)
            }
        }
        browser.start(queue: Self.browserQueue)
        windowsBrowser = browser
    }

    private func updateWindows(names: Set<String>) {
        if !currentResults.contains(.rdp) {
            currentResults.insert(.rdp)
        }
        clearPendingRefresh(.rdp)
        if computers.contains(where: { $0.remoteProtocol == .rdp && !names.contains($0.name) }) {
            var updated = computers
            updated.removeAll { $0.remoteProtocol == .rdp && !names.contains($0.name) }
            setComputers(updated)
        }
        for name in Array(windowsResolvers.keys) where !names.contains(name) {
            windowsResolvers.removeValue(forKey: name)?.cancel()
            windowsProbes.removeValue(forKey: name)?.cancel()
            windowsAddresses.removeValue(forKey: name)
            resolvedAddresses.removeValue(forKey: "\(RemoteProtocol.rdp.rawValue):\(name)")
        }
        for name in names where windowsResolvers[name] == nil {
            let resolver = ServiceResolver(name: name, type: "_dosvc._tcp") { [weak self] hostName, _ in
                self?.probeWindows(name: name, hostName: hostName)
            } addresses: { [weak self] addresses in
                guard let self else { return }
                windowsAddresses[name] = addresses
                let key = "\(RemoteProtocol.rdp.rawValue):\(name)"
                guard resolvedAddresses[key] != addresses else { return }
                resolvedAddresses[key] = addresses
                lookupIndex.rebuild(from: computers, resolvedAddresses: resolvedAddresses)
            }
            windowsResolvers[name] = resolver
            resolver.start()
        }
    }

    private func probeWindows(name: String, hostName: String) {
        windowsProbes[name]?.cancel()
        windowsProbes[name] = Task {
            let address = ComputerAddress(host: hostName, port: RemoteProtocol.rdp.defaultPort)
            let answer = await AvailabilityProbe.check(address, remoteProtocol: .rdp)
            guard !Task.isCancelled else { return }
            windowsProbes[name] = nil
            let index = computers.firstIndex { $0.remoteProtocol == .rdp && $0.name == name }
            let key = "\(RemoteProtocol.rdp.rawValue):\(name)"
            guard answer != .nothing else {
                windowsResolvers.removeValue(forKey: name)?.cancel()
                windowsAddresses.removeValue(forKey: name)
                resolvedAddresses.removeValue(forKey: key)
                if let index {
                    var updated = computers
                    updated.remove(at: index)
                    setComputers(updated)
                }
                return
            }
            var computer = index.map { computers[$0] } ?? NearbyComputer(name: name, remoteProtocol: .rdp)
            computer.hostName = hostName
            computer.port = address.port
            if let addresses = windowsAddresses[name] {
                resolvedAddresses[key] = addresses
            }
            if let index {
                if computers[index] != computer {
                    computers[index] = computer
                    lookupIndex.rebuild(from: computers, resolvedAddresses: resolvedAddresses)
                } else {
                    lookupIndex.rebuild(from: computers, resolvedAddresses: resolvedAddresses)
                }
            } else {
                var updated = computers
                updated.append(computer)
                updated.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                setComputers(updated)
            }
            if !hasSearched {
                search?.cancel()
                search = nil
                hasSearched = true
            }
        }
    }

    func stop() {
        guard !isFixed else { return }
        activeClients = max(0, activeClients - 1)
        guard activeClients == 0 else { return }
        restart?.cancel()
        restart = nil
        windowsRestart?.cancel()
        windowsRestart = nil
        search?.cancel()
        search = nil
        cancelBrowsing(clearComputers: false)
        state = .idle
    }

    func refreshNow() {
        guard !isFixed, activeClients > 0 else { return }
        restart?.cancel()
        restart = nil
        windowsRestart?.cancel()
        windowsRestart = nil
        search?.cancel()
        search = nil
        cancelBrowsing(clearComputers: false)
        pendingRefreshProtocols = [.vnc, .rdp]
        refreshReconcileTask = Task {
            try? await Task.sleep(seconds: Self.searchPresentationDelay)
            guard !Task.isCancelled, activeClients > 0 else { return }
            refreshReconcileTask = nil
            reconcilePendingRefresh()
        }
        browse()
        if !hasSearched {
            search = Task {
                try? await Task.sleep(seconds: Self.searchPresentationDelay)
                guard !Task.isCancelled else { return }
                hasSearched = true
            }
        }
    }

    private func cancelBrowsing(clearComputers: Bool = true) {
        refreshReconcileTask?.cancel()
        refreshReconcileTask = nil
        pendingRefreshProtocols.removeAll()
        if clearComputers {
            currentResults.removeAll()
            resolvedAddresses.removeAll()
            setComputers([])
        }
        browser?.cancel()
        browser = nil
        cancelWindowsBrowsing(clearResults: clearComputers)
        resolvers.values.forEach { $0.cancel() }
        resolvers.removeAll()
        if clearComputers {
            models.removeAll()
            serviceModels.removeAll()
        }
    }

    private func clearPendingRefresh(_ remoteProtocol: RemoteProtocol) {
        pendingRefreshProtocols.remove(remoteProtocol)
        if pendingRefreshProtocols.isEmpty {
            refreshReconcileTask?.cancel()
            refreshReconcileTask = nil
        }
    }

    private func reconcilePendingRefresh() {
        if pendingRefreshProtocols.remove(.vnc) != nil {
            resolvers.values.forEach { $0.cancel() }
            resolvers.removeAll()
            models.removeAll()
            if isReady {
                // Keep .vnc in currentResults once the new browser reached .ready so lacksHost()
                // flips stale local VNC entries to .unavailable instead of waiting for the 30s cache.
                update(names: [], models: [:])
            } else {
                currentResults.remove(.vnc)
                serviceModels.removeAll()
                let vncPrefix = "\(RemoteProtocol.vnc.rawValue):"
                resolvedAddresses = resolvedAddresses.filter { !$0.key.hasPrefix(vncPrefix) }
                let updated = computers.filter { $0.remoteProtocol != .vnc }
                setComputers(updated)
            }
        }
        if pendingRefreshProtocols.remove(.rdp) != nil {
            currentResults.remove(.rdp)
            windowsResolvers.values.forEach { $0.cancel() }
            windowsResolvers.removeAll()
            windowsProbes.values.forEach { $0.cancel() }
            windowsProbes.removeAll()
            windowsAddresses.removeAll()
            let rdpPrefix = "\(RemoteProtocol.rdp.rawValue):"
            resolvedAddresses = resolvedAddresses.filter { !$0.key.hasPrefix(rdpPrefix) }
            let updated = computers.filter { $0.remoteProtocol != .rdp }
            setComputers(updated)
        }
    }

    private func cancelWindowsBrowsing(clearResults: Bool = true) {
        windowsRestart?.cancel()
        windowsRestart = nil
        isWindowsReady = false
        if clearResults {
            currentResults.remove(.rdp)
            clearPendingRefresh(.rdp)
            let rdpPrefix = "\(RemoteProtocol.rdp.rawValue):"
            resolvedAddresses = resolvedAddresses.filter { !$0.key.hasPrefix(rdpPrefix) }
        }
        windowsBrowser?.cancel()
        windowsBrowser = nil
        windowsResolvers.values.forEach { $0.cancel() }
        windowsResolvers.removeAll()
        windowsProbes.values.forEach { $0.cancel() }
        windowsProbes.removeAll()
        windowsAddresses.removeAll()
    }

    private func restartWindowsBrowsing() {
        windowsRestart?.cancel()
        windowsRestart = Task {
            try? await Task.sleep(seconds: Self.restartDelay)
            guard !Task.isCancelled, activeClients > 0, browser != nil else { return }
            cancelWindowsBrowsing()
            let updated = computers.filter { $0.remoteProtocol != .rdp }
            setComputers(updated)
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = false
            browseWindows(using: parameters)
        }
    }

    private func restartBrowsing() {
        restart?.cancel()
        restart = Task {
            try? await Task.sleep(seconds: Self.restartDelay)
            guard !Task.isCancelled else { return }
            cancelBrowsing()
            browse()
        }
    }

    func isRefreshing(_ remoteProtocol: RemoteProtocol) -> Bool {
        pendingRefreshProtocols.contains(remoteProtocol)
    }

    func hasCurrentService(matching address: ComputerAddress, remoteProtocol: RemoteProtocol) -> Bool {
        state == .browsing && currentResults.contains(remoteProtocol)
            && computer(matching: address, remoteProtocol: remoteProtocol) != nil
    }

    func computer(matching address: ComputerAddress, remoteProtocol: RemoteProtocol) -> NearbyComputer? {
        let list = computers
        guard !list.isEmpty else { return nil }
        return matchingComputer(in: list, for: address, remoteProtocol: remoteProtocol)
    }

    func host(matching address: ComputerAddress) -> NearbyComputer? {
        let list = computers
        guard !list.isEmpty else { return nil }
        return matchingComputer(in: list, for: address, remoteProtocol: nil)
    }

    func lacksHost(matching address: ComputerAddress) -> Bool {
        guard state == .browsing && currentResults.contains(.vnc) else { return false }
        let list = computers
        guard !lookupIndex.hasUnresolvedVNC else { return false }
        return matchingComputer(in: list, for: address, remoteProtocol: nil) == nil
    }

    private func matchingComputer(
        in list: [NearbyComputer], for address: ComputerAddress, remoteProtocol: RemoteProtocol?
    ) -> NearbyComputer? {
        var bestIndex: Int?
        func consider(_ indices: [Int]?) {
            guard let indices else { return }
            for idx in indices {
                if let best = bestIndex, idx >= best { break }
                let candidate = list[idx]
                if let remoteProtocol {
                    guard candidate.remoteProtocol == remoteProtocol,
                        candidate.port == nil || candidate.port == address.port
                    else { continue }
                }
                bestIndex = idx
                break
            }
        }
        consider(lookupIndex.byNormalizedHost[Self.normalized(address.host)])
        if let raw = Self.rawAddress(of: address.host) {
            consider(lookupIndex.byRawAddress[raw])
        }
        if let serviceName = address.bonjourServiceName {
            consider(lookupIndex.byExactName[serviceName])
        }
        return bestIndex.map { list[$0] }
    }

    private static func normalized(_ host: String) -> String {
        var value = host.lowercased()
        if value.hasSuffix(".") { value.removeLast() }
        if value.hasSuffix(".local") { value.removeLast(6) }
        return value
    }

    private static func rawAddress(of host: String) -> Data? {
        IPv4Address(host)?.rawValue ?? IPv6Address(host)?.rawValue
    }

    private func handle(_ newState: NWBrowser.State) {
        switch newState {
        case .failed(.dns(let code))
        where isReady && (code == kDNSServiceErr_DefunctConnection || code == kDNSServiceErr_ServiceNotRunning):
            restartBrowsing()
        case .failed(let error), .waiting(let error):
            state = .failed(error.localizedDescription)
        case .ready:
            isReady = true
            state = .browsing
        default:
            break
        }
    }

    private func handleWindows(_ newState: NWBrowser.State) {
        switch newState {
        case .failed(.dns(let code))
        where isWindowsReady && (code == kDNSServiceErr_DefunctConnection || code == kDNSServiceErr_ServiceNotRunning):
            restartWindowsBrowsing()
        case .ready:
            isWindowsReady = true
        case .failed, .waiting, .cancelled:
            isWindowsReady = false
        default:
            break
        }
    }

    private func update(model: String, for name: String) {
        guard models[name] != model else { return }
        models[name] = model
        guard let index = computers.firstIndex(where: { $0.remoteProtocol == .vnc && $0.name == name }) else { return }
        let resolvedModel = self.model(of: name)
        guard computers[index].model != resolvedModel else { return }
        computers[index].model = resolvedModel
    }

    private func model(of name: String) -> String? {
        serviceModels[name] ?? models[name]
    }

    private func update(names: [String], models: [String: String] = [:]) {
        if !currentResults.contains(.vnc) {
            currentResults.insert(.vnc)
        }
        clearPendingRefresh(.vnc)
        if !names.isEmpty, !hasSearched {
            search?.cancel()
            search = nil
            hasSearched = true
        }
        serviceModels = models
        let unique = Set(names)
        for name in Array(resolvers.keys) where !unique.contains(name) {
            resolvers[name]?.cancel()
            resolvers[name] = nil
            self.models[name] = nil
            resolvedAddresses.removeValue(forKey: "\(RemoteProtocol.vnc.rawValue):\(name)")
        }
        var existingVNC: [String: NearbyComputer] = [:]
        existingVNC.reserveCapacity(computers.count)
        var rdpComputers: [NearbyComputer] = []
        for computer in computers {
            if computer.remoteProtocol == .vnc {
                existingVNC[computer.name] = computer
            } else {
                rdpComputers.append(computer)
            }
        }
        var combined: [NearbyComputer] = []
        combined.reserveCapacity(unique.count + rdpComputers.count)
        for name in unique {
            var computer = existingVNC[name] ?? NearbyComputer(name: name)
            computer.model = model(of: name)
            combined.append(computer)
        }
        combined.append(contentsOf: rdpComputers)
        combined.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        setComputers(combined)
        for name in unique where resolvers[name] == nil {
            let modelHandler: ((String) -> Void)? = serviceModels[name] == nil
                ? { [weak self] model in self?.update(model: model, for: name) }
                : nil
            let resolver = ServiceResolver(
                name: name,
                resolved: { [weak self] hostName, port in
                    guard let self, let index = computers.firstIndex(where: { $0.remoteProtocol == .vnc && $0.name == name }) else { return }
                    guard computers[index].hostName != hostName || computers[index].port != port else { return }
                    computers[index].hostName = hostName
                    computers[index].port = port
                    lookupIndex.rebuild(from: computers, resolvedAddresses: resolvedAddresses)
                },
                addresses: { [weak self] addresses in
                    guard let self else { return }
                    let key = "\(RemoteProtocol.vnc.rawValue):\(name)"
                    guard resolvedAddresses[key] != addresses else { return }
                    resolvedAddresses[key] = addresses
                    lookupIndex.rebuild(from: computers, resolvedAddresses: resolvedAddresses)
                },
                model: modelHandler
            )
            resolvers[name] = resolver
            resolver.start()
        }
    }
}

final class ServiceResolver {
    nonisolated private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "OpenScreenSharing", category: "discovery")
    nonisolated private static let queue = DispatchQueue(label: "io.nekohasekai.screensharing.resolver", qos: .userInitiated)

    nonisolated struct Failure: LocalizedError {
        let code: DNSServiceErrorType

        var errorDescription: String? {
            "Bonjour: \(NSError(domain: NSOSStatusErrorDomain, code: Int(code)).localizedDescription)"
        }
    }

    private nonisolated final class Core: @unchecked Sendable {
        let name: String
        let type: String
        let wantsAddresses: Bool
        let wantsModel: Bool
        private let onResolved: @Sendable (String, Int) -> Void
        private let onAddresses: (@Sendable (Set<Data>) -> Void)?
        private let onModel: (@Sendable (String) -> Void)?
        private let onFailed: (@Sendable (Error) -> Void)?

        // Accessed exclusively on ServiceResolver.queue.
        private var cancelled = false
        private var reference: DNSServiceRef?
        private var addressReference: DNSServiceRef?
        private var modelReference: DNSServiceRef?
        private var modelTimeoutWork: DispatchWorkItem?
        private var addressHost: String?
        private var addresses: Set<Data> = []
        private var lastResolvedHost: String?
        private var lastResolvedPort: Int?
        // Keeps Core alive while any DNSServiceRef holds an unretained pointer to it.
        private var activeKeepAlive: Core?

        init(
            name: String,
            type: String,
            wantsAddresses: Bool,
            wantsModel: Bool,
            onResolved: @escaping @Sendable (String, Int) -> Void,
            onAddresses: (@Sendable (Set<Data>) -> Void)?,
            onModel: (@Sendable (String) -> Void)?,
            onFailed: (@Sendable (Error) -> Void)?
        ) {
            self.name = name
            self.type = type
            self.wantsAddresses = wantsAddresses
            self.wantsModel = wantsModel
            self.onResolved = onResolved
            self.onAddresses = onAddresses
            self.onModel = onModel
            self.onFailed = onFailed
        }

        func startOnQueue() {
            guard !cancelled, reference == nil else { return }
            activeKeepAlive = self
            let context = Unmanaged.passUnretained(self).toOpaque()
            var serviceReference: DNSServiceRef?
            let error = DNSServiceResolve(
                &serviceReference, 0, 0, name, type, "local.",
                { _, _, interfaceIndex, errorCode, _, hostTarget, port, _, _, context in
                    guard let context else { return }
                    let core = Unmanaged<Core>.fromOpaque(context).takeUnretainedValue()
                    guard !core.cancelled else { return }
                    guard !ServiceResolver.isPeerToPeerInterface(interfaceIndex) else { return }
                    guard errorCode == kDNSServiceErr_NoError, let hostTarget else {
                        core.failOnQueue(errorCode == kDNSServiceErr_NoError ? DNSServiceErrorType(kDNSServiceErr_BadParam) : errorCode)
                        return
                    }
                    let qualifiedHostName = String(cString: hostTarget)
                    var hostName = qualifiedHostName
                    if hostName.hasSuffix(".") { hostName.removeLast() }
                    let hostPort = Int(UInt16(bigEndian: port))
                    core.lookUpAddressesOnQueue(of: qualifiedHostName)
                    if core.lastResolvedHost != hostName || core.lastResolvedPort != hostPort {
                        core.lastResolvedHost = hostName
                        core.lastResolvedPort = hostPort
                        core.onResolved(hostName, hostPort)
                    }
                }, context)
            guard error == kDNSServiceErr_NoError, let serviceReference else {
                failOnQueue(error == kDNSServiceErr_NoError ? DNSServiceErrorType(kDNSServiceErr_BadReference) : error)
                return
            }
            reference = serviceReference
            let dispatchError = DNSServiceSetDispatchQueue(serviceReference, ServiceResolver.queue)
            guard dispatchError == kDNSServiceErr_NoError else {
                failOnQueue(dispatchError)
                return
            }
            lookUpModelOnQueue()
        }

        /// A Mac answered a named _device-info._tcp TXT query with its model while a service browse found nothing
        /// (observed on macOS 27.0.1 26A434).
        private func lookUpModelOnQueue() {
            guard wantsModel, !cancelled else { return }
            var fullName = [CChar](repeating: 0, count: Int(kDNSServiceMaxDomainName))
            let nameError = DNSServiceConstructFullName(&fullName, name, "_device-info._tcp", "local.")
            guard nameError == kDNSServiceErr_NoError else {
                ServiceResolver.logger.error("Model query name failed: \(nameError)")
                return
            }
            let context = Unmanaged.passUnretained(self).toOpaque()
            var serviceReference: DNSServiceRef?
            let error = DNSServiceQueryRecord(
                &serviceReference, 0, 0, fullName, UInt16(kDNSServiceType_TXT), UInt16(kDNSServiceClass_IN),
                { _, flags, interfaceIndex, errorCode, _, _, _, length, data, _, context in
                    guard let context else { return }
                    let core = Unmanaged<Core>.fromOpaque(context).takeUnretainedValue()
                    guard !core.cancelled else { return }
                    guard !ServiceResolver.isPeerToPeerInterface(interfaceIndex) else { return }
                    guard errorCode == kDNSServiceErr_NoError else {
                        ServiceResolver.logger.error("Model query failed: \(errorCode)")
                        core.cancelModelLookupOnQueue()
                        return
                    }
                    guard flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, let data else { return }
                    var valueLength: UInt8 = 0
                    guard let value = TXTRecordGetValuePtr(length, data, "model", &valueLength), valueLength > 0 else { return }
                    let model = String(decoding: UnsafeRawBufferPointer(start: value, count: Int(valueLength)), as: UTF8.self)
                    // A device's hardware model does not change while browsing; stop the TXT query once answered.
                    core.cancelModelLookupOnQueue()
                    core.onModel?(model)
                }, context)
            guard error == kDNSServiceErr_NoError, let serviceReference else {
                ServiceResolver.logger.error("Model query failed: \(error)")
                return
            }
            modelReference = serviceReference
            let dispatchError = DNSServiceSetDispatchQueue(serviceReference, ServiceResolver.queue)
            if dispatchError != kDNSServiceErr_NoError {
                ServiceResolver.logger.error("Model query dispatch failed: \(dispatchError)")
                DNSServiceRefDeallocate(serviceReference)
                modelReference = nil
                return
            }
            modelTimeoutWork?.cancel()
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.cancelled else { return }
                self.cancelModelLookupOnQueue()
            }
            modelTimeoutWork = timeout
            ServiceResolver.queue.asyncAfter(deadline: .now() + 5, execute: timeout)
        }

        private func cancelModelLookupOnQueue() {
            modelTimeoutWork?.cancel()
            modelTimeoutWork = nil
            if let reference = modelReference {
                DNSServiceRefDeallocate(reference)
            }
            modelReference = nil
        }

        private func lookUpAddressesOnQueue(of host: String) {
            guard wantsAddresses, !cancelled, addressHost != host else { return }
            if let addressReference {
                DNSServiceRefDeallocate(addressReference)
            }
            addressReference = nil
            addressHost = host
            addresses = []
            let context = Unmanaged.passUnretained(self).toOpaque()
            var serviceReference: DNSServiceRef?
            let error = DNSServiceGetAddrInfo(
                &serviceReference, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6), host,
                { _, flags, interfaceIndex, errorCode, _, address, _, context in
                    guard let context else { return }
                    let core = Unmanaged<Core>.fromOpaque(context).takeUnretainedValue()
                    guard !core.cancelled else { return }
                    if errorCode == kDNSServiceErr_NoSuchRecord {
                        if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0 {
                            core.onAddresses?(core.addresses)
                        }
                        return
                    }
                    guard errorCode == kDNSServiceErr_NoError else {
                        ServiceResolver.logger.error("Address query failed: \(errorCode)")
                        if let reference = core.addressReference { DNSServiceRefDeallocate(reference) }
                        core.addressReference = nil
                        core.addressHost = nil
                        core.addresses = []
                        core.onAddresses?([])
                        return
                    }
                    let moreComing = flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) != 0
                    if !ServiceResolver.isPeerToPeerInterface(interfaceIndex),
                        let address, let raw = ServiceResolver.rawAddress(address)
                    {
                        let added = flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0
                        if added {
                            core.addresses.insert(raw)
                        } else {
                            core.addresses.remove(raw)
                        }
                    }
                    if !moreComing {
                        core.onAddresses?(core.addresses)
                    }
                }, context)
            guard error == kDNSServiceErr_NoError, let serviceReference else {
                ServiceResolver.logger.error("Address query failed: \(error)")
                return
            }
            addressReference = serviceReference
            let dispatchError = DNSServiceSetDispatchQueue(serviceReference, ServiceResolver.queue)
            if dispatchError != kDNSServiceErr_NoError {
                ServiceResolver.logger.error("Address query dispatch failed: \(dispatchError)")
                DNSServiceRefDeallocate(serviceReference)
                addressReference = nil
            }
        }

        private func failOnQueue(_ code: DNSServiceErrorType) {
            guard !cancelled else { return }
            let error = Failure(code: code)
            ServiceResolver.logger.error("Service resolution failed: \(error.localizedDescription, privacy: .public)")
            cancelOnQueue()
            onFailed?(error)
        }

        func cancelOnQueue() {
            cancelled = true
            if let reference {
                DNSServiceRefDeallocate(reference)
            }
            reference = nil
            if let addressReference {
                DNSServiceRefDeallocate(addressReference)
            }
            addressReference = nil
            cancelModelLookupOnQueue()
            activeKeepAlive = nil
        }
    }

    private let name: String
    private let type: String
    private let resolved: (String, Int) -> Void
    private let addressesChanged: ((Set<Data>) -> Void)?
    private let modelChanged: ((String) -> Void)?
    private let failed: ((Error) -> Void)?
    private var cancelled = false
    nonisolated(unsafe) private var core: Core?

    deinit {
        if let core {
            Self.queue.async { core.cancelOnQueue() }
        }
    }

    init(
        name: String, type: String = "_rfb._tcp", resolved: @escaping (String, Int) -> Void,
        addresses: ((Set<Data>) -> Void)? = nil, model: ((String) -> Void)? = nil, failed: ((Error) -> Void)? = nil
    ) {
        self.name = name
        self.type = type
        self.resolved = resolved
        addressesChanged = addresses
        modelChanged = model
        self.failed = failed
    }

    func start() {
        guard !cancelled, core == nil else { return }
        let onResolved: @Sendable (String, Int) -> Void = { [weak self] hostName, port in
            Task { @MainActor in
                guard let self, !self.cancelled else { return }
                self.resolved(hostName, port)
            }
        }
        var onAddresses: (@Sendable (Set<Data>) -> Void)?
        if addressesChanged != nil {
            onAddresses = { [weak self] addresses in
                Task { @MainActor in
                    guard let self, !self.cancelled else { return }
                    self.addressesChanged?(addresses)
                }
            }
        }
        var onModel: (@Sendable (String) -> Void)?
        if modelChanged != nil {
            onModel = { [weak self] model in
                Task { @MainActor in
                    guard let self, !self.cancelled else { return }
                    self.modelChanged?(model)
                }
            }
        }
        var onFailed: (@Sendable (Error) -> Void)?
        if failed != nil {
            onFailed = { [weak self] error in
                Task { @MainActor in
                    guard let self, !self.cancelled else { return }
                    self.cancelled = true
                    self.core = nil
                    self.failed?(error)
                }
            }
        }
        let core = Core(
            name: name,
            type: type,
            wantsAddresses: addressesChanged != nil,
            wantsModel: modelChanged != nil,
            onResolved: onResolved,
            onAddresses: onAddresses,
            onModel: onModel,
            onFailed: onFailed
        )
        self.core = core
        Self.queue.async {
            core.startOnQueue()
        }
    }

    nonisolated static func isPeerToPeerInterface(_ interfaceIndex: UInt32) -> Bool {
        guard interfaceIndex != 0 else { return false }
        var nameBuffer = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(interfaceIndex, &nameBuffer) != nil else { return false }
        let name = String(cString: nameBuffer)
        return name.hasPrefix("awdl") || name.hasPrefix("llw")
    }

    nonisolated static func rawAddress(_ address: UnsafePointer<sockaddr>) -> Data? {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin_addr) { Data($0) }
            }
        case AF_INET6:
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin6_addr) { Data($0) }
            }
        default:
            return nil
        }
    }

    func cancel() {
        cancelled = true
        guard let core else { return }
        self.core = nil
        Self.queue.async {
            core.cancelOnQueue()
        }
    }

    static func resolve(name: String) async throws -> ComputerAddress {
        let resolution = Resolution(name: name)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                resolution.start(continuation)
            }
        } onCancel: {
            Task { @MainActor in resolution.finish(.failure(CancellationError())) }
        }
    }

    private final class Resolution {
        private let name: String
        private var resolver: ServiceResolver?
        private var continuation: CheckedContinuation<ComputerAddress, Error>?
        private var finished = false

        init(name: String) {
            self.name = name
        }

        func start(_ continuation: CheckedContinuation<ComputerAddress, Error>) {
            guard !finished else {
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            let resolver = ServiceResolver(name: name) { [weak self] host, port in
                self?.finish(.success(ComputerAddress(host: host, port: port)))
            } failed: { [weak self] error in
                self?.finish(.failure(error))
            }
            self.resolver = resolver
            resolver.start()
        }

        func finish(_ result: Result<ComputerAddress, Error>) {
            guard !finished else { return }
            finished = true
            resolver?.cancel()
            resolver = nil
            let continuation = continuation
            self.continuation = nil
            continuation?.resume(with: result)
        }
    }
}
