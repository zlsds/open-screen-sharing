#if canImport(AppIntents)
import AppIntents
import Darwin
import Foundation
#if os(macOS)
import AppKit
#endif

@available(iOS 16.0, macOS 13.0, *)
nonisolated struct ComputerEntity: AppEntity, Hashable, Sendable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Computer")
    static let defaultQuery = ComputerEntityQuery()

    let id: UUID
    let name: String
    let subtitle: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: subtitle.isEmpty ? nil : "\(subtitle)",
            image: .init(systemName: "desktopcomputer")
        )
    }
}

@available(iOS 16.0, macOS 13.0, *)
nonisolated struct ComputerEntityQuery: EntityStringQuery {
    @MainActor
    private static func allEntities() -> [ComputerEntity] {
        ComputerStore.shared.orderedComputers.map { computer in
            let name = computer.displayName.isEmpty ? "Computer" : computer.displayName
            let subtitle = computer.username.isEmpty
                ? computer.addressDescription
                : "\(computer.username) @ \(computer.addressDescription)"
            return ComputerEntity(
                id: computer.id,
                name: name,
                subtitle: subtitle
            )
        }
    }

    func entities(for identifiers: [UUID]) async throws -> [ComputerEntity] {
        let lookup = Set(identifiers)
        return await MainActor.run {
            let byID = Dictionary(uniqueKeysWithValues: Self.allEntities().filter { lookup.contains($0.id) }.map { ($0.id, $0) })
            return identifiers.compactMap { byID[$0] }
        }
    }

    func entities(matching string: String) async throws -> [ComputerEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return await MainActor.run {
            let entities = Self.allEntities()
            guard !query.isEmpty else { return entities }
            return entities.filter {
                $0.name.localizedCaseInsensitiveContains(query) || $0.subtitle.localizedCaseInsensitiveContains(query)
            }
        }
    }

    func suggestedEntities() async throws -> [ComputerEntity] {
        await MainActor.run {
            Self.allEntities()
        }
    }
}

@available(iOS 16.0, macOS 13.0, *)
nonisolated enum ComputerIntentError: LocalizedError, CustomLocalizedStringResourceConvertible, Sendable {
    case computerNotFound(String)
    case missingMACAddress(String)
    case wakePermissionDenied(String)
    case wakeFailed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .computerNotFound(let name):
            "“\(name)” could not be found in saved computers."
        case .missingMACAddress(let name):
            "“\(name)” does not have a valid Wake-on-LAN MAC address configured."
        case .wakePermissionDenied(let name):
            "Couldn’t send Wake-on-LAN packet to “\(name)”. Check that Local Network access is enabled for Open Screen Sharing."
        case .wakeFailed(let message):
            "\(message)"
        }
    }

    var errorDescription: String? {
        String(localized: localizedStringResource)
    }
}

@available(iOS 16.0, macOS 13.0, *)
struct ConnectComputerIntent: AppIntent {
    nonisolated static let title: LocalizedStringResource = "Connect to Computer"
    nonisolated static let description = IntentDescription("Opens a screen sharing session with a saved computer.")
    nonisolated static let openAppWhenRun: Bool = true

    @Parameter(title: "Computer")
    var computer: ComputerEntity

    nonisolated func perform() async throws -> some IntentResult {
        let computerID = computer.id
        let fallbackName = computer.name
        try await MainActor.run {
            guard let saved = ComputerStore.shared.computer(computerID) else {
                throw ComputerIntentError.computerNotFound(fallbackName)
            }
            let route = SessionRoute(computer: saved)
            #if os(macOS)
            if #available(macOS 14.0, *) {
                NSApp.activate()
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
            if let open = AppDelegate.shared?.openSessionWindow {
                open(route)
                return
            }
            HomeRequest.shared.pending = .connect(route)
            _ = NSApp.delegate?.applicationOpenUntitledFile?(NSApp)
            #else
            HomeRequest.shared.pending = .connect(route)
            #endif
        }
        return .result()
    }
}

@available(iOS 16.0, macOS 13.0, *)
struct WakeComputerIntent: AppIntent {
    nonisolated static let title: LocalizedStringResource = "Wake Computer"
    nonisolated static let description = IntentDescription("Sends a Wake-on-LAN magic packet to a saved computer.")
    nonisolated static let openAppWhenRun: Bool = false

    @Parameter(title: "Computer")
    var computer: ComputerEntity

    nonisolated func perform() async throws -> some IntentResult & ProvidesDialog {
        let computerID = computer.id
        let fallbackName = computer.name
        let payload: (name: String, mac: String, hosts: [String]) = try await MainActor.run {
            guard let saved = ComputerStore.shared.computer(computerID) else {
                throw ComputerIntentError.computerNotFound(fallbackName)
            }
            let displayName = saved.displayName.isEmpty ? "Computer" : saved.displayName
            guard let mac = AppSettings.shared.wakeMAC(for: saved.id), WakeOnLAN.parseMAC(mac) != nil else {
                throw ComputerIntentError.missingMACAddress(displayName)
            }
            return (displayName, mac, saved.endpoints.map(\.address.host).filter { !$0.isEmpty })
        }
        do {
            try await WakeOnLAN.send(macAddress: payload.mac, broadcastHosts: payload.hosts)
        } catch let failure as WakeOnLAN.Failure {
            if case let .socketError(code) = failure, code == EPERM || code == EACCES || code == EHOSTUNREACH {
                throw ComputerIntentError.wakePermissionDenied(payload.name)
            }
            throw ComputerIntentError.wakeFailed(failure.localizedDescription)
        } catch {
            throw ComputerIntentError.wakeFailed(String(localized: "Unable to send Wake-on-LAN packet: \(error.localizedDescription)"))
        }
        return .result(dialog: "Sent Wake-on-LAN packet to \(payload.name).")
    }
}

@available(iOS 17.0, macOS 14.0, *)
nonisolated struct OpenScreenSharingShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ConnectComputerIntent(),
            phrases: [
                "Connect to \(\.$computer) in \(.applicationName)",
                "Open \(\.$computer) in \(.applicationName)",
                "Connect with \(.applicationName)",
            ],
            shortTitle: "Connect",
            systemImageName: "desktopcomputer"
        )
        AppShortcut(
            intent: WakeComputerIntent(),
            phrases: [
                "Wake \(\.$computer) in \(.applicationName)",
                "Wake up \(\.$computer) with \(.applicationName)",
                "Wake computer with \(.applicationName)",
            ],
            shortTitle: "Wake Computer",
            systemImageName: "power"
        )
    }
}
#endif
