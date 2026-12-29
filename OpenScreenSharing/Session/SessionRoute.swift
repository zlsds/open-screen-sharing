import Foundation

nonisolated struct SessionRoute: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var computerID: UUID?
    var name: String
    var host: String
    var port: Int
    var username: String?
    var credentials: SessionCredentials?
    var model: String?
    var remoteProtocol: RemoteProtocol
    var usesHighPerformance: Bool
    var server: ServerAuthentication?
    var pinnedEndpointID: UUID?

    var address: ComputerAddress {
        ComputerAddress(host: host, port: port)
    }

    var knownPlatform: RemotePlatform? {
        if remoteProtocol == .rdp { return .pc }
        let model = model?.trimmingCharacters(in: .whitespaces) ?? ""
        return usesHighPerformance || model.hasPrefix("Mac") || model.hasPrefix("iMac") ? .mac : nil
    }

    init(computer: Computer, endpoint: ComputerEndpoint? = nil) {
        computerID = computer.id
        name = computer.displayName
        host = endpoint?.address.host ?? computer.host
        port = endpoint?.address.port ?? computer.port
        username = computer.username.isEmpty ? nil : computer.username
        model = computer.model.isEmpty ? nil : computer.model
        remoteProtocol = computer.remoteProtocol
        usesHighPerformance = computer.usesHighPerformance
        pinnedEndpointID = endpoint?.id
    }

    // A saved address may be edited or removed while a window is suspended.
    // Never send the saved login to a stale selection or a replacement host.
    func selectedEndpoint(in endpoints: [ComputerEndpoint]?) -> ComputerEndpoint? {
        guard let pinnedEndpointID else { return nil }
        return endpoints?.first { $0.id == pinnedEndpointID && $0.address.matches(address) }
    }

    private enum CodingKeys: String, CodingKey {
        case id, computerID, name, host, port, username, model, remoteProtocol, usesHighPerformance, server, pinnedEndpointID
    }
}

enum WindowCredentials {
    private static let ttl: TimeInterval = 30
    private static var credentials: [UUID: (value: SessionCredentials, expiresAt: TimeInterval)] = [:]

    static func send(_ route: SessionRoute) -> SessionRoute {
        let now = ProcessInfo.processInfo.systemUptime
        credentials = credentials.filter { $0.value.expiresAt > now }
        var route = route
        if let value = route.credentials {
            credentials[route.id] = (value: value, expiresAt: now + ttl)
        } else {
            credentials.removeValue(forKey: route.id)
        }
        route.credentials = nil
        return route
    }

    static func receive(_ route: SessionRoute) -> SessionRoute {
        let now = ProcessInfo.processInfo.systemUptime
        var route = route
        if let entry = credentials.removeValue(forKey: route.id), entry.expiresAt > now {
            route.credentials = entry.value
        }
        return route
    }
}
