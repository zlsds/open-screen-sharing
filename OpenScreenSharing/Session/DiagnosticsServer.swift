import Darwin
import Dispatch
import Foundation
import Network
import Perception
import Security
import os
#if os(iOS)
import UIKit
#endif

@MainActor
@Perceptible
final class DiagnosticsServer {
    static let shared = DiagnosticsServer()

    private(set) var isRunning = false
    private(set) var port: UInt16 = AppSettings.defaultDiagnosticsPort
    private(set) var authToken: String
    private(set) var reachableURLs: [String] = []
    private(set) var lastError: String?

    @PerceptionIgnored private var shouldRun = false
    @PerceptionIgnored private var isListenerActive = false
    @PerceptionIgnored private var generation: UInt64 = 0
    @PerceptionIgnored private var addressRefreshGeneration: UInt64 = 0
    @PerceptionIgnored private var addressRefreshTask: Task<Void, Never>?
    #if os(iOS)
    @PerceptionIgnored private var foregroundRestartDeadline: TimeInterval = 0
    #endif
    @PerceptionIgnored private let core: ListenerCore

    private nonisolated static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "OpenScreenSharing",
        category: "diagnostics-server"
    )

    private init() {
        let initialToken = Self.generateToken()
        authToken = initialToken
        core = ListenerCore(token: initialToken)
        core.setStateHandler { [weak self] generation, event in
            Task { @MainActor in
                self?.handleListenerEvent(generation: generation, event: event)
            }
        }

        NotificationCenter.default.addObserver(
            forName: AppSettings.diagnosticsSettingsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncWithSettings()
            }
        }

        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWillEnterForeground()
            }
        }
        #endif

        refreshAddresses()
    }

    func syncWithSettings() {
        Diagnostics.shared.isEnabled = AppSettings.shared.collectDiagnostics
        setEnabled(AppSettings.shared.liveDiagnosticsServer)
    }

    func setEnabled(_ enabled: Bool) {
        shouldRun = enabled
        if enabled {
            if !isListenerActive {
                startListener()
            } else {
                refreshAddresses()
            }
        } else {
            stopListener()
        }
    }

    func rotateToken() {
        let next = Self.generateToken()
        authToken = next
        core.setToken(next)
        refreshAddresses()
        Diagnostics.record(category: "diagnostics", event: "server_token_rotated")
    }

    func refreshAddresses() {
        addressRefreshGeneration &+= 1
        let refreshGeneration = addressRefreshGeneration
        let currentPort = port
        addressRefreshTask?.cancel()
        addressRefreshTask = Task.detached(priority: .utility) { [weak self] in
            let addresses = Self.discoverAddresses()
            guard !Task.isCancelled else { return }
            let urls = addresses.map { "http://\($0):\(currentPort)/snapshot" }
            await MainActor.run {
                guard let self, self.addressRefreshGeneration == refreshGeneration else { return }
                self.addressRefreshTask = nil
                if self.reachableURLs != urls {
                    self.reachableURLs = urls
                }
            }
        }
    }

    private func startListener() {
        generation &+= 1
        let currentGeneration = generation
        isListenerActive = true
        lastError = nil
        refreshAddresses()
        core.start(port: port, generation: currentGeneration)
    }

    private func stopListener() {
        generation &+= 1
        isListenerActive = false
        #if os(iOS)
        foregroundRestartDeadline = 0
        #endif
        core.stop()
        if isRunning {
            isRunning = false
        }
        Diagnostics.shared.isLiveServerRunning = false
        if lastError != nil {
            lastError = nil
        }
    }

    private func handleListenerEvent(generation eventGeneration: UInt64, event: ListenerEvent) {
        guard eventGeneration == generation else { return }
        switch event {
        case .ready(let boundPort):
            port = boundPort
            isRunning = true
            isListenerActive = true
            lastError = nil
            #if os(iOS)
            foregroundRestartDeadline = 0
            #endif
            Diagnostics.shared.isLiveServerRunning = true
            refreshAddresses()
            Diagnostics.record(category: "diagnostics", event: "server_ready", fields: ["port": "\(boundPort)"])
        case .waiting(let message):
            lastError = message
        case .failed(let message):
            isRunning = false
            isListenerActive = false
            lastError = message
            Diagnostics.shared.isLiveServerRunning = false
            Diagnostics.record(category: "diagnostics", event: "server_failed", fields: ["error": message])
            #if os(iOS)
            if shouldRun && ProcessInfo.processInfo.systemUptime <= foregroundRestartDeadline {
                foregroundRestartDeadline = 0
                startListener()
            }
            #endif
        case .cancelled:
            isRunning = false
            isListenerActive = false
            Diagnostics.shared.isLiveServerRunning = false
        }
    }

    #if os(iOS)
    private func handleWillEnterForeground() {
        refreshAddresses()
        guard shouldRun else { return }
        if !isListenerActive {
            foregroundRestartDeadline = 0
            startListener()
        } else {
            foregroundRestartDeadline = ProcessInfo.processInfo.systemUptime + 5.0
        }
    }
    #endif

    private nonisolated static func generateToken() -> String {
        // 12 lowercase base32 characters (60 bits of entropy, URL-safe, no modulo bias).
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var bytes = [UInt8](repeating: 0, count: 12)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: .min ... .max, using: &rng)
            }
        }
        return String(bytes.map { alphabet[Int($0 & 0x1F)] })
    }

    private nonisolated static func discoverAddresses() -> [String] {
        #if !DEBUG
        return ["127.0.0.1"]
        #else
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return ["127.0.0.1"] }
        defer { freeifaddrs(head) }

        var lan: [String] = []
        var tailscale: [String] = []
        var loopback: [String] = []

        var current = head
        while let entry = current?.pointee {
            current = entry.ifa_next
            let flags = entry.ifa_flags
            let required = UInt32(IFF_UP | IFF_RUNNING)
            guard flags & required == required,
                let namePtr = entry.ifa_name,
                let addrPtr = entry.ifa_addr,
                addrPtr.pointee.sa_family == sa_family_t(AF_INET),
                let offset = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr),
                Int(addrPtr.pointee.sa_len) >= offset + 4
            else { continue }

            let name = String(cString: namePtr)
            let raw = UnsafeRawBufferPointer(start: UnsafeRawPointer(addrPtr).advanced(by: offset), count: 4)
            let b0 = raw[0], b1 = raw[1], b2 = raw[2], b3 = raw[3]
            let ip = "\(b0).\(b1).\(b2).\(b3)"

            if flags & UInt32(IFF_LOOPBACK) != 0 {
                if b0 == 127 && b1 == 0 && b2 == 0 && b3 == 1, !loopback.contains(ip) {
                    loopback.append(ip)
                }
            } else if name.hasPrefix("en"), isRFC1918(b0, b1) {
                if !lan.contains(ip) {
                    lan.append(ip)
                }
            } else if name.hasPrefix("utun"), isTailscaleCGNAT(b0, b1) {
                if !tailscale.contains(ip) {
                    tailscale.append(ip)
                }
            }
        }

        if loopback.isEmpty {
            loopback.append("127.0.0.1")
        }

        var combined: [String] = []
        for list in [lan, tailscale, loopback] {
            for ip in list where !combined.contains(ip) {
                combined.append(ip)
            }
        }
        return combined
        #endif
    }

    private nonisolated static func isRFC1918(_ b0: UInt8, _ b1: UInt8) -> Bool {
        b0 == 10
            || (b0 == 172 && (b1 & 0xF0) == 16)
            || (b0 == 192 && b1 == 168)
    }

    private nonisolated static func isTailscaleCGNAT(_ b0: UInt8, _ b1: UInt8) -> Bool {
        b0 == 100 && (b1 & 0xC0) == 64
    }

    private nonisolated enum ListenerEvent: Sendable {
        case ready(UInt16)
        case waiting(String)
        case failed(String)
        case cancelled
    }

    private nonisolated final class ListenerCore: @unchecked Sendable {
        private static let maxRequestBytes = 8192
        private static let maxConcurrentConnections = 16
        private static let idleTimeoutSeconds: TimeInterval = 5
        private static let closeGraceSeconds: TimeInterval = 0.25
        private static let headerDelimiterCRLF = Data("\r\n\r\n".utf8)
        private static let headerDelimiterLF = Data("\n\n".utf8)

        private nonisolated final class ConnectionState {
            let connection: NWConnection
            let isLoopback: Bool
            var buffer = Data()
            var timeoutItem: DispatchWorkItem?
            var finished = false

            init(connection: NWConnection, isLoopback: Bool) {
                self.connection = connection
                self.isLoopback = isLoopback
            }
        }

        private let queue = DispatchQueue(label: "io.nekohasekai.screensharing.diagnostics.server", qos: .utility)
        private let tokenState: LockedState<String>
        private var stateHandler: (@Sendable (UInt64, ListenerEvent) -> Void)?
        private var listener: NWListener?
        private var generation: UInt64 = 0
        private var boundPort: UInt16 = 0
        private var connections: [ObjectIdentifier: ConnectionState] = [:]

        init(token: String) {
            tokenState = LockedState(initialState: token)
        }

        func setStateHandler(_ handler: @escaping @Sendable (UInt64, ListenerEvent) -> Void) {
            queue.async {
                self.stateHandler = handler
            }
        }

        func setToken(_ token: String) {
            tokenState.withLock { $0 = token }
        }

        func start(port: UInt16, generation: UInt64) {
            queue.async {
                self.stopOnQueue()
                self.generation = generation
                self.boundPort = port

                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                    self.stateHandler?(generation, .failed("Invalid port \(port)"))
                    return
                }

                #if !DEBUG
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
                #endif

                let newListener: NWListener
                do {
                    #if !DEBUG
                    newListener = try NWListener(using: parameters)
                    #else
                    newListener = try NWListener(using: parameters, on: nwPort)
                    #endif
                } catch {
                    self.stateHandler?(generation, .failed(error.localizedDescription))
                    return
                }

                newListener.stateUpdateHandler = { [weak self, weak newListener] newState in
                    guard let self, let newListener, self.generation == generation, self.listener === newListener else { return }
                    switch newState {
                    case .ready:
                        let boundPort = newListener.port?.rawValue ?? port
                        self.boundPort = boundPort
                        self.stateHandler?(generation, .ready(boundPort))
                    case .waiting(let error):
                        self.stateHandler?(generation, .waiting(error.localizedDescription))
                    case .failed(let error):
                        self.listener?.cancel()
                        self.listener = nil
                        self.stateHandler?(generation, .failed(error.localizedDescription))
                    case .cancelled:
                        self.listener = nil
                        self.stateHandler?(generation, .cancelled)
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] connection in
                    guard let self, self.generation == generation else {
                        connection.cancel()
                        return
                    }
                    self.acceptOnQueue(connection)
                }

                self.listener = newListener
                newListener.start(queue: self.queue)
            }
        }

        func stop() {
            queue.async {
                self.generation &+= 1
                self.stopOnQueue()
            }
        }

        private func stopOnQueue() {
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil

            for (_, state) in connections {
                state.finished = true
                state.timeoutItem?.cancel()
                state.connection.stateUpdateHandler = nil
                state.connection.cancel()
            }
            connections.removeAll()
        }

        private func acceptOnQueue(_ connection: NWConnection) {
            #if !DEBUG
            guard Self.isLoopbackPeer(connection.endpoint) else {
                DiagnosticsServer.logger.warning("Rejected non-loopback diagnostics peer")
                connection.cancel()
                return
            }
            #else
            guard Self.isAllowedPeer(connection.endpoint) else {
                DiagnosticsServer.logger.warning("Rejected non-private diagnostics peer")
                connection.cancel()
                return
            }
            #endif
            guard connections.count < Self.maxConcurrentConnections else {
                connection.cancel()
                return
            }

            let id = ObjectIdentifier(connection)
            let state = ConnectionState(connection: connection, isLoopback: Self.isLoopbackPeer(connection.endpoint))
            connections[id] = state

            let timeout = DispatchWorkItem { [weak self] in
                self?.closeConnection(id: id)
            }
            state.timeoutItem = timeout
            queue.asyncAfter(deadline: .now() + Self.idleTimeoutSeconds, execute: timeout)

            connection.stateUpdateHandler = { [weak self] newState in
                switch newState {
                case .failed, .cancelled:
                    self?.closeConnection(id: id)
                default:
                    break
                }
            }

            connection.start(queue: queue)
            receiveNextChunk(id: id)
        }

        private func receiveNextChunk(id: ObjectIdentifier) {
            guard let state = connections[id], !state.finished else { return }
            let remaining = Self.maxRequestBytes - state.buffer.count
            guard remaining > 0 else {
                sendResponse(
                    id: id,
                    status: 413,
                    reason: "Payload Too Large",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"payload_too_large\"}".utf8)
                )
                return
            }

            state.connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
                guard let self, let state = self.connections[id], !state.finished else { return }

                if let data, !data.isEmpty {
                    state.buffer.append(data)
                }

                if let headerEnd = Self.headerTerminatorEnd(in: state.buffer) {
                    let headerData = state.buffer.subdata(in: state.buffer.startIndex..<headerEnd)
                    self.handleHTTPRequest(id: id, headerData: headerData)
                    return
                }

                if state.buffer.count >= Self.maxRequestBytes {
                    self.sendResponse(
                        id: id,
                        status: 413,
                        reason: "Payload Too Large",
                        contentType: "application/json; charset=utf-8",
                        body: Data("{\"error\":\"payload_too_large\"}".utf8)
                    )
                    return
                }

                if error != nil || isComplete {
                    if !state.buffer.isEmpty && error == nil {
                        self.sendResponse(
                            id: id,
                            status: 400,
                            reason: "Bad Request",
                            contentType: "application/json; charset=utf-8",
                            body: Data("{\"error\":\"bad_request\"}".utf8)
                        )
                    } else {
                        self.closeConnection(id: id)
                    }
                    return
                }

                self.receiveNextChunk(id: id)
            }
        }

        private func handleHTTPRequest(id: ObjectIdentifier, headerData: Data) {
            guard let headerText = String(data: headerData, encoding: .utf8) else {
                sendResponse(
                    id: id,
                    status: 400,
                    reason: "Bad Request",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"bad_request\"}".utf8)
                )
                return
            }

            let normalized = headerText.replacingOccurrences(of: "\r\n", with: "\n")
            let lines = normalized.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            guard let requestLine = lines.first else {
                sendResponse(
                    id: id,
                    status: 400,
                    reason: "Bad Request",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"bad_request\"}".utf8)
                )
                return
            }

            let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
            guard requestParts.count >= 2 else {
                sendResponse(
                    id: id,
                    status: 400,
                    reason: "Bad Request",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"bad_request\"}".utf8)
                )
                return
            }

            let method = String(requestParts[0]).uppercased()
            let target = String(requestParts[1])
            guard target.hasPrefix("/"),
                let components = URLComponents(string: "http://localhost" + target)
            else {
                sendResponse(
                    id: id,
                    status: 400,
                    reason: "Bad Request",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"bad_request\"}".utf8)
                )
                return
            }

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if (name == "host" || name == "origin"), headers[name] != nil {
                    sendResponse(
                        id: id,
                        status: 400,
                        reason: "Bad Request",
                        contentType: "application/json; charset=utf-8",
                        body: Data("{\"error\":\"duplicate_header\"}".utf8)
                    )
                    return
                }
                headers[name] = value
            }

            guard let hostHeader = headers["host"], Self.isAllowedHostHeader(hostHeader, boundPort: boundPort) else {
                sendResponse(
                    id: id,
                    status: 403,
                    reason: "Forbidden",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"forbidden_host\"}".utf8)
                )
                return
            }

            if let originHeader = headers["origin"], !Self.isAllowedOriginHeader(originHeader, boundPort: boundPort) {
                sendResponse(
                    id: id,
                    status: 403,
                    reason: "Forbidden",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"forbidden_origin\"}".utf8)
                )
                return
            }

            let path = components.path
            let queryItems = components.queryItems ?? []
            let redact = Self.shouldRedact(from: queryItems)

            if path == "/health" {
                guard method == "GET" else {
                    sendMethodNotAllowed(id: id)
                    return
                }
                sendResponse(
                    id: id,
                    status: 200,
                    reason: "OK",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"ok\":true,\"app\":\"OpenScreenSharing\"}".utf8)
                )
                return
            }

            let providedToken = headers["x-oss-token"]?.trimmingCharacters(in: .whitespacesAndNewlines)

            let expectedToken = tokenState.withLock { $0 }
            guard let providedToken, !providedToken.isEmpty, Self.constantTimeEquals(providedToken, expected: expectedToken) else {
                sendResponse(
                    id: id,
                    status: 401,
                    reason: "Unauthorized",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"unauthorized\",\"hint\":\"Send X-OSS-Token header\"}".utf8)
                )
                return
            }

            switch path {
            case "/snapshot":
                guard method == "GET" else {
                    sendMethodNotAllowed(id: id)
                    return
                }
                let data: Data?
                if redact {
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    data = try? encoder.encode(Self.redactedSnapshot(Diagnostics.shared.snapshot()))
                } else {
                    data = Diagnostics.shared.exportJSONData()
                }
                guard let data else {
                    sendResponse(
                        id: id,
                        status: 500,
                        reason: "Internal Server Error",
                        contentType: "application/json; charset=utf-8",
                        body: Data("{\"error\":\"encode_failed\"}".utf8)
                    )
                    return
                }
                sendResponse(
                    id: id,
                    status: 200,
                    reason: "OK",
                    contentType: "application/json; charset=utf-8",
                    body: data
                )

            case "/events":
                guard method == "GET" else {
                    sendMethodNotAllowed(id: id)
                    return
                }
                let limit = Self.parseLimit(from: queryItems)
                let category = queryItems.first(where: { $0.name == "category" })?.value
                let rawEvents: [DiagnosticEvent]
                if let category, !category.isEmpty {
                    let filtered = Diagnostics.shared.recentEvents(limit: 512).filter { $0.category == category }
                    rawEvents = Array(filtered.suffix(limit))
                } else {
                    rawEvents = Diagnostics.shared.recentEvents(limit: limit)
                }
                let events = redact ? rawEvents.map(Self.redactedEvent) : rawEvents
                let body = Self.encodeNDJSON(events)
                sendResponse(
                    id: id,
                    status: 200,
                    reason: "OK",
                    contentType: "application/x-ndjson; charset=utf-8",
                    body: body
                )

            case "/logs":
                guard method == "GET" else {
                    sendMethodNotAllowed(id: id)
                    return
                }
                let limit = Self.parseLimit(from: queryItems)
                let rawLogs = Diagnostics.shared.recentLogs(limit: limit)
                let logs = redact ? rawLogs.map(Self.redactedLog) : rawLogs
                let body = Self.encodeNDJSON(logs)
                sendResponse(
                    id: id,
                    status: 200,
                    reason: "OK",
                    contentType: "application/x-ndjson; charset=utf-8",
                    body: body
                )

            case "/clear":
                guard method == "POST" else {
                    sendMethodNotAllowed(id: id)
                    return
                }
                guard connections[id]?.isLoopback == true else {
                    sendResponse(
                        id: id,
                        status: 403,
                        reason: "Forbidden",
                        contentType: "application/json; charset=utf-8",
                        body: Data("{\"error\":\"loopback_only\"}".utf8)
                    )
                    return
                }
                Diagnostics.shared.clear()
                sendResponse(
                    id: id,
                    status: 200,
                    reason: "OK",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"cleared\":true}".utf8)
                )

            default:
                sendResponse(
                    id: id,
                    status: 404,
                    reason: "Not Found",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"not_found\"}".utf8)
                )
            }
        }

        private func sendMethodNotAllowed(id: ObjectIdentifier) {
            sendResponse(
                id: id,
                status: 405,
                reason: "Method Not Allowed",
                contentType: "application/json; charset=utf-8",
                body: Data("{\"error\":\"method_not_allowed\"}".utf8)
            )
        }

        private func sendResponse(id: ObjectIdentifier, status: Int, reason: String, contentType: String, body: Data) {
            guard let state = connections[id], !state.finished else { return }
            state.finished = true

            let header =
                "HTTP/1.1 \(status) \(reason)\r\n"
                + "Content-Type: \(contentType)\r\n"
                + "Content-Length: \(body.count)\r\n"
                + "Cache-Control: no-store\r\n"
                + "Connection: close\r\n"
                + "\r\n"

            var payload = Data(header.utf8)
            payload.append(body)

            state.connection.send(
                content: payload,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if error != nil {
                        self.closeConnection(id: id)
                        return
                    }
                    self.scheduleGracefulClose(id: id)
                }
            )
        }

        private func scheduleGracefulClose(id: ObjectIdentifier) {
            guard let state = connections[id] else { return }
            state.timeoutItem?.cancel()
            let grace = DispatchWorkItem { [weak self] in
                self?.closeConnection(id: id)
            }
            state.timeoutItem = grace
            queue.asyncAfter(deadline: .now() + Self.closeGraceSeconds, execute: grace)
            waitForPeerEOF(id: id)
        }

        private func waitForPeerEOF(id: ObjectIdentifier) {
            guard let state = connections[id] else { return }
            state.connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] _, _, isComplete, error in
                guard let self, self.connections[id] != nil else { return }
                if isComplete || error != nil {
                    self.closeConnection(id: id)
                } else {
                    self.waitForPeerEOF(id: id)
                }
            }
        }

        private func closeConnection(id: ObjectIdentifier) {
            guard let state = connections.removeValue(forKey: id) else { return }
            state.finished = true
            state.timeoutItem?.cancel()
            state.timeoutItem = nil
            state.connection.stateUpdateHandler = nil
            state.connection.cancel()
        }

        private static func headerTerminatorEnd(in data: Data) -> Int? {
            if let range = data.range(of: headerDelimiterCRLF) {
                return range.upperBound
            }
            if let range = data.range(of: headerDelimiterLF) {
                return range.upperBound
            }
            return nil
        }

        private static func parseLimit(from queryItems: [URLQueryItem]) -> Int {
            guard let raw = queryItems.first(where: { $0.name == "limit" })?.value,
                let value = Int(raw)
            else { return 200 }
            return min(max(value, 1), 512)
        }

        private static func shouldRedact(from queryItems: [URLQueryItem]) -> Bool {
            guard let raw = queryItems.first(where: { $0.name == "redacted" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            else { return false }
            return raw == "1" || raw == "true" || raw == "yes"
        }

        private static func isAllowedHostHeader(_ raw: String, boundPort: UInt16) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                !trimmed.contains(where: { $0.isWhitespace || $0 == "@" || $0 == "/" || $0 == "\\" })
            else { return false }

            let hostPart: String
            let portPart: String?
            if trimmed.hasPrefix("[") {
                guard let closing = trimmed.firstIndex(of: "]") else { return false }
                hostPart = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closing])
                let remainder = trimmed[trimmed.index(after: closing)...]
                if remainder.isEmpty {
                    portPart = nil
                } else if remainder.hasPrefix(":") {
                    portPart = String(remainder.dropFirst())
                } else {
                    return false
                }
            } else if let colon = trimmed.lastIndex(of: ":") {
                hostPart = String(trimmed[..<colon])
                portPart = String(trimmed[trimmed.index(after: colon)...])
            } else {
                hostPart = trimmed
                portPart = nil
            }

            if let portPart {
                guard let port = UInt16(portPart), boundPort == 0 || port == boundPort else {
                    return false
                }
            } else if boundPort > 0 && 80 != Int(boundPort) {
                return false
            }
            return isAllowedHostLiteral(hostPart)
        }

        private static func isAllowedOriginHeader(_ raw: String, boundPort: UInt16) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                trimmed.lowercased() != "null",
                let components = URLComponents(string: trimmed),
                let scheme = components.scheme?.lowercased(),
                scheme == "http",
                components.user == nil,
                components.password == nil,
                components.path.isEmpty,
                components.query == nil,
                components.fragment == nil,
                let host = components.host
            else { return false }

            if let port = components.port {
                guard boundPort > 0 && port == Int(boundPort) else { return false }
            } else if boundPort > 0 && 80 != Int(boundPort) {
                return false
            }
            let strippedHost = host.hasPrefix("[") && host.hasSuffix("]")
                ? String(host.dropFirst().dropLast())
                : host
            return isAllowedHostLiteral(strippedHost)
        }

        private static func isAllowedHostLiteral(_ host: String) -> Bool {
            let lowered = host.lowercased()
            #if !DEBUG
            if lowered == "localhost" || lowered == "127.0.0.1" {
                return true
            }
            #else
            if lowered == "localhost" || lowered == "127.0.0.1" || lowered == "::1" {
                return true
            }
            #endif
            #if DEBUG
            if let v4 = IPv4Address(lowered) {
                return isAllowedIPv4(v4.rawValue)
            }
            if let v6 = IPv6Address(lowered) {
                if let mapped = v6.asIPv4 {
                    return isAllowedIPv4(mapped.rawValue)
                }
                return isAllowedIPv6(v6.rawValue)
            }
            #endif
            return false
        }

        private nonisolated(unsafe) static let bearerTokenRegex = try! NSRegularExpression(
            pattern: #"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#
        )
        private nonisolated(unsafe) static let credentialPairRegex = try! NSRegularExpression(
            pattern: #"(?i)(["']?\b(?:password|passwd|pwd|secret|token|authorization|api[_-]?key|credential|x-oss-token|cookie|set-cookie)\b["']?)(\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s,;}\]]+)"#
        )
        private nonisolated(unsafe) static let userInfoURLRegex = try! NSRegularExpression(
            pattern: #"([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s:@]+(?::[^/\s@]*)?)@"#
        )
        private nonisolated(unsafe) static let usernamePairRegex = try! NSRegularExpression(
            pattern: #"(?i)(["']?\b(?:username|user)\b["']?)(\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s,;}\]]+)"#
        )
        private nonisolated(unsafe) static let ipv4Regex = try! NSRegularExpression(
            pattern: #"\b(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}(?::\d{1,5})?\b"#
        )
        private nonisolated(unsafe) static let ipv6CandidateRegex = try! NSRegularExpression(
            pattern: #"\[[0-9a-fA-F:]+\](?::\d{1,5})?|(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}"#
        )
        private nonisolated(unsafe) static let hostnameRegex = try! NSRegularExpression(
            pattern: #"\b(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+(?:local|lan|internal|home|arpa|ts\.net|net|com|org|io|dev|app|edu|gov)\b"#
        )
        private static let ignoredDomainSuffixes: Set<String> = [
            ".swift", ".json", ".jsonl", ".log", ".txt", ".plist", ".metal", ".cpp", ".h", ".c", ".m", ".mm",
        ]
        private static let ignoredReverseDNSPrefixes: [String] = [
            "com.apple.", "io.nekohasekai.",
        ]
        private static let sensitiveCredentialKeys: [String] = [
            "password", "passwd", "pwd", "secret", "token", "authorization", "cookie", "apikey", "api_key", "api-key", "credential",
        ]
        private static let sensitiveHostKeys: Set<String> = [
            "host", "hostname", "ip", "addr", "address", "peer", "endpoint", "remote", "server",
        ]
        private static let sensitiveUserKeys: Set<String> = [
            "user", "username", "account", "login",
        ]

        private static func redacted(_ text: String) -> String {
            guard !text.isEmpty else { return text }
            var output = text

            output = bearerTokenRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: "$1 <redacted>"
            )
            output = credentialPairRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: "$1$2<redacted>"
            )
            output = userInfoURLRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: "$1<redacted>@"
            )
            output = usernamePairRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: "$1$2<redacted-user>"
            )
            output = ipv4Regex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: "<ip>"
            )

            let ipv6Matches = ipv6CandidateRegex.matches(
                in: output,
                range: NSRange(output.startIndex..., in: output)
            )
            for match in ipv6Matches.reversed() {
                guard let range = Range(match.range, in: output) else { continue }
                let token = String(output[range])
                let candidate: String
                if token.hasPrefix("["), let close = token.firstIndex(of: "]") {
                    candidate = String(token[token.index(after: token.startIndex)..<close])
                } else {
                    candidate = token
                }
                if IPv6Address(candidate) != nil {
                    output.replaceSubrange(range, with: "<ipv6>")
                }
            }

            let hostMatches = hostnameRegex.matches(
                in: output,
                range: NSRange(output.startIndex..., in: output)
            )
            for match in hostMatches.reversed() {
                guard let range = Range(match.range, in: output) else { continue }
                let lowered = output[range].lowercased()
                if ignoredDomainSuffixes.contains(where: { lowered.hasSuffix($0) })
                    || ignoredReverseDNSPrefixes.contains(where: { lowered.hasPrefix($0) })
                {
                    continue
                }
                output.replaceSubrange(range, with: "<host>")
            }

            return output
        }

        private static func redactedEvent(_ event: DiagnosticEvent) -> DiagnosticEvent {
            var scrubbedFields: [String: String] = [:]
            scrubbedFields.reserveCapacity(event.fields.count)
            for (key, value) in event.fields {
                let loweredKey = key.lowercased()
                if sensitiveCredentialKeys.contains(where: { loweredKey.contains($0) }) {
                    scrubbedFields[key] = "<redacted>"
                } else if sensitiveUserKeys.contains(loweredKey) {
                    scrubbedFields[key] = "<redacted-user>"
                } else if sensitiveHostKeys.contains(loweredKey) {
                    scrubbedFields[key] = "<host>"
                } else {
                    scrubbedFields[key] = redacted(value)
                }
            }
            return DiagnosticEvent(
                id: event.id,
                timestamp: event.timestamp,
                uptimeMs: event.uptimeMs,
                category: event.category,
                event: redacted(event.event),
                fields: scrubbedFields
            )
        }

        private static func redactedLog(_ log: DiagnosticLogEntry) -> DiagnosticLogEntry {
            DiagnosticLogEntry(
                id: log.id,
                timestamp: log.timestamp,
                level: log.level,
                message: redacted(log.message)
            )
        }

        private static func redactedSnapshot(_ snapshot: DiagnosticSnapshot) -> DiagnosticSnapshot {
            let scrubbedSessions = snapshot.sessions.map { session -> DiagnosticSessionMetrics in
                var copy = session
                copy.sessionID = redacted(session.sessionID)
                copy.title = redacted(session.title)
                return copy
            }
            return DiagnosticSnapshot(
                generatedAt: snapshot.generatedAt,
                appVersion: snapshot.appVersion,
                appBuild: snapshot.appBuild,
                deviceModel: snapshot.deviceModel,
                osVersion: snapshot.osVersion,
                collectEnabled: snapshot.collectEnabled,
                liveServerRunning: snapshot.liveServerRunning,
                sessions: scrubbedSessions,
                events: snapshot.events.map(redactedEvent),
                logs: snapshot.logs.map(redactedLog)
            )
        }

        private static func encodeNDJSON<T: Encodable>(_ items: [T]) -> Data {
            guard !items.isEmpty else { return Data() }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            var result = Data()
            for item in items {
                if let encoded = try? encoder.encode(item) {
                    result.append(encoded)
                    result.append(0x0A)
                }
            }
            return result
        }

        private static func constantTimeEquals(_ provided: String, expected: String) -> Bool {
            let a = Array(provided.utf8)
            let b = Array(expected.utf8)
            var diff = a.count ^ b.count
            let count = min(a.count, b.count)
            for index in 0..<count {
                diff |= Int(a[index] ^ b[index])
            }
            return diff == 0
        }

        private static func isLoopbackPeer(_ endpoint: NWEndpoint) -> Bool {
            guard case let .hostPort(host, _) = endpoint else { return false }
            switch host {
            case .ipv4(let address):
                return address.rawValue.first == 127
            case .ipv6(let address):
                if let mapped = address.asIPv4 {
                    return mapped.rawValue.first == 127
                }
                return isLoopbackIPv6(address.rawValue)
            case .name(let name, _):
                if let v4 = IPv4Address(name) {
                    return v4.rawValue.first == 127
                }
                if let v6 = IPv6Address(name) {
                    if let mapped = v6.asIPv4 {
                        return mapped.rawValue.first == 127
                    }
                    return isLoopbackIPv6(v6.rawValue)
                }
                return false
            @unknown default:
                return false
            }
        }

        private static func isLoopbackIPv6(_ bytes: Data) -> Bool {
            guard bytes.count == 16 else { return false }
            let start = bytes.startIndex
            guard bytes[start + 15] == 1 else { return false }
            for i in 0..<15 where bytes[start + i] != 0 {
                return false
            }
            return true
        }

        private static func isAllowedPeer(_ endpoint: NWEndpoint) -> Bool {
            guard case let .hostPort(host, _) = endpoint else { return false }
            switch host {
            case .ipv4(let address):
                return isAllowedIPv4(address.rawValue)
            case .ipv6(let address):
                if let mapped = address.asIPv4 {
                    return isAllowedIPv4(mapped.rawValue)
                }
                return isAllowedIPv6(address.rawValue)
            case .name(let name, _):
                if let v4 = IPv4Address(name) {
                    return isAllowedIPv4(v4.rawValue)
                }
                if let v6 = IPv6Address(name) {
                    if let mapped = v6.asIPv4 {
                        return isAllowedIPv4(mapped.rawValue)
                    }
                    return isAllowedIPv6(v6.rawValue)
                }
                return false
            @unknown default:
                return false
            }
        }

        private static func isAllowedIPv4(_ bytes: Data) -> Bool {
            guard bytes.count == 4 else { return false }
            let b0 = bytes[bytes.startIndex]
            let b1 = bytes[bytes.startIndex + 1]
            // Loopback 127.0.0.0/8
            if b0 == 127 { return true }
            // RFC1918 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16
            if DiagnosticsServer.isRFC1918(b0, b1) { return true }
            // Tailscale CGNAT 100.64.0.0/10
            if DiagnosticsServer.isTailscaleCGNAT(b0, b1) { return true }
            return false
        }

        private static func isAllowedIPv6(_ bytes: Data) -> Bool {
            guard bytes.count == 16 else { return false }
            let start = bytes.startIndex
            // IPv4-mapped IPv6 ::ffff:0:0/96
            var isMappedV4 = true
            for i in 0..<10 where bytes[start + i] != 0 {
                isMappedV4 = false
                break
            }
            if isMappedV4 && bytes[start + 10] == 0xFF && bytes[start + 11] == 0xFF {
                return isAllowedIPv4(Data(bytes[(start + 12)..<(start + 16)]))
            }
            // Loopback ::1
            var isLoopback = bytes[start + 15] == 1
            if isLoopback {
                for i in 0..<15 where bytes[start + i] != 0 {
                    isLoopback = false
                    break
                }
            }
            if isLoopback { return true }
            let b0 = bytes[start]
            let b1 = bytes[start + 1]
            // Link-local fe80::/10
            if b0 == 0xFE && (b1 & 0xC0) == 0x80 { return true }
            // ULA fc00::/7 (includes Tailscale fd7a:115c:a1e0::/48)
            if (b0 & 0xFE) == 0xFC { return true }
            return false
        }
    }
}
