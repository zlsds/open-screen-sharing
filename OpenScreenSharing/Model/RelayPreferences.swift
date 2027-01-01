import Foundation

nonisolated struct RelayConfiguration: Codable, Equatable, Hashable, Sendable {
    static let defaultRFBPort = 5901
    static let defaultControlPort = 5902
    static let defaultVideoPort = 5903
    static let defaultAudioPort = 5904

    var enabled: Bool = false
    var pskHex: String = ""
    var rfbPort: Int = defaultRFBPort
    var controlPort: Int = defaultControlPort
    var videoPort: Int = defaultVideoPort
    var audioPort: Int = defaultAudioPort

    var normalizedPSKHex: String {
        pskHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var isValidPSK: Bool {
        RelayPreferences.isValidPSK(pskHex)
    }

    var isActiveConfiguration: Bool {
        enabled && isValidPSK
    }

    var effectiveRFBPort: Int {
        Self.validatedPort(rfbPort, fallback: Self.defaultRFBPort)
    }

    var effectiveControlPort: Int {
        Self.validatedPort(controlPort, fallback: Self.defaultControlPort)
    }

    var effectiveVideoPort: Int {
        Self.validatedPort(videoPort, fallback: Self.defaultVideoPort)
    }

    var effectiveAudioPort: Int {
        Self.validatedPort(audioPort, fallback: Self.defaultAudioPort)
    }

    var isDefaultEmpty: Bool {
        !enabled
            && normalizedPSKHex.isEmpty
            && effectiveRFBPort == Self.defaultRFBPort
            && effectiveControlPort == Self.defaultControlPort
            && effectiveVideoPort == Self.defaultVideoPort
            && effectiveAudioPort == Self.defaultAudioPort
    }

    private static func validatedPort(_ port: Int, fallback: Int) -> Int {
        (1...65535).contains(port) ? port : fallback
    }
}

nonisolated enum RelayPreferences {
    private static let defaultsKey = "endpointRelayConfigurations"
    private static let lock = NSLock()

    static func isValidPSK(_ hex: String) -> Bool {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count == 64 else { return false }
        for byte in trimmed.utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isUpper = byte >= 0x41 && byte <= 0x46
            let isLower = byte >= 0x61 && byte <= 0x66
            if !(isDigit || isUpper || isLower) {
                return false
            }
        }
        return true
    }

    static func storedConfiguration(for id: UUID) -> RelayConfiguration? {
        lock.lock()
        defer { lock.unlock() }
        guard let map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data],
            let data = map[id.uuidString]
        else { return nil }
        return try? JSONDecoder().decode(RelayConfiguration.self, from: data)
    }

    static func configuration(for id: UUID) -> RelayConfiguration {
        storedConfiguration(for: id) ?? RelayConfiguration()
    }

    static func configuration(forComputerID computerID: UUID?, endpointID: UUID) -> RelayConfiguration {
        if let endpointConfig = storedConfiguration(for: endpointID) {
            return endpointConfig
        }
        if let computerID, let computerConfig = storedConfiguration(for: computerID) {
            return computerConfig
        }
        return RelayConfiguration()
    }

    static func setConfiguration(_ configuration: RelayConfiguration?, for id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        var map = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data]) ?? [:]
        if let configuration, !configuration.isDefaultEmpty, let data = try? JSONEncoder().encode(configuration) {
            map[id.uuidString] = data
        } else {
            map.removeValue(forKey: id.uuidString)
        }
        if map.isEmpty {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        } else {
            UserDefaults.standard.set(map, forKey: defaultsKey)
        }
    }

    static func removeConfigurations(for ids: [UUID]) {
        guard !ids.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] else { return }
        var changed = false
        for id in ids {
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
