import Foundation
import Perception
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@Perceptible
final class AppSettings {
    static let shared = AppSettings()

    private enum Key {
        static let showsDebugInfo = "showsDebugInfo"
        static let cursorStyle = "cursorStyle"
        static let pinchZooms = "pinchZooms"
        static let autoShowKeyboard = "autoShowKeyboard"
        static let autoHideKeyboard = "autoHideKeyboard"
        static let biometricUnlock = "biometricUnlock"
        static let biometricAutoUnlock = "biometricAutoUnlock"
        static let collectDiagnostics = "collectDiagnostics"
        static let liveDiagnosticsServer = "liveDiagnosticsServer"
        static let pictureFillsScreen = "pictureFillsScreen"
        static let sharpenText = "sharpenText"
        static let usesTabBar = "usesTabBar"
        static let floatingToolbarAnchor = "floatingToolbarAnchor"
        static let computerLayout = "computerLayout"
        static let computerOrder = "computerOrder"
        static let favoriteComputerIDs = "favoriteComputerIDs"
        static let computerWakeMACs = "computerWakeMACs"
        static let computerGroups = "computerGroups"
        static let seenTutorials = "seenTutorials"
    }

    var showsDebugInfo: Bool {
        didSet { store.set(showsDebugInfo, for: Key.showsDebugInfo) }
    }

    var cursorStyle: CursorStyle {
        didSet { store.set(cursorStyle, for: Key.cursorStyle) }
    }

    var pictureFillsScreen: Bool {
        didSet {
            store.set(pictureFillsScreen, for: Key.pictureFillsScreen)
            #if os(macOS)
            MainActor.assumeIsolated {
                RemoteScreenNSView.updateFillsScreen(pictureFillsScreen)
            }
            #endif
        }
    }

    static let sharpenTextDidChangeNotification = Notification.Name("OpenScreenSharing.sharpenTextDidChange")

    var sharpenText: Bool {
        didSet {
            store.set(sharpenText, for: Key.sharpenText)
            NotificationCenter.default.post(name: Self.sharpenTextDidChangeNotification, object: nil)
        }
    }

    #if os(iOS)
    var pinchZooms: Bool {
        didSet { store.set(pinchZooms, for: Key.pinchZooms) }
    }

    var autoShowKeyboard: Bool {
        didSet { store.set(autoShowKeyboard, for: Key.autoShowKeyboard) }
    }

    var autoHideKeyboard: Bool {
        didSet { store.set(autoHideKeyboard, for: Key.autoHideKeyboard) }
    }

    var usesTabBar: Bool {
        didSet { store.set(usesTabBar, for: Key.usesTabBar) }
    }

    static var offersFullScreen: Bool {
        switch UIDevice.current.userInterfaceIdiom {
        case .phone:
            return true
        case .pad:
            guard #available(iOS 26, *) else { return DisplayShape.describesDevice }
            return true
        default:
            return false
        }
    }
    #else
    private var hasCameraHousing: Bool

    static var offersFullScreen: Bool {
        shared.hasCameraHousing
    }
    #endif

    var floatingToolbarAnchor: FloatingToolbarAnchor {
        didSet { store.set(floatingToolbarAnchor, for: Key.floatingToolbarAnchor) }
    }

    static let defaultDiagnosticsPort: UInt16 = 19847

    var biometricUnlock: Bool {
        didSet { store.set(biometricUnlock, for: Key.biometricUnlock) }
    }

    var biometricAutoUnlock: Bool {
        didSet { store.set(biometricAutoUnlock, for: Key.biometricAutoUnlock) }
    }

    var collectDiagnostics: Bool {
        didSet {
            store.set(collectDiagnostics, for: Key.collectDiagnostics)
            NotificationCenter.default.post(name: Self.diagnosticsSettingsDidChange, object: nil)
        }
    }

    var liveDiagnosticsServer: Bool {
        didSet {
            store.set(liveDiagnosticsServer, for: Key.liveDiagnosticsServer)
            NotificationCenter.default.post(name: Self.diagnosticsSettingsDidChange, object: nil)
        }
    }

    static let diagnosticsSettingsDidChange = Notification.Name("AppSettings.diagnosticsSettingsDidChange")

    var computerLayout: ComputerLayout {
        didSet { store.set(computerLayout, for: Key.computerLayout) }
    }

    var computerOrder: [UUID] {
        didSet { store.set(computerOrder, for: Key.computerOrder) }
    }

    var favoriteComputerIDs: Set<UUID> {
        didSet { store.set(favoriteComputerIDs, for: Key.favoriteComputerIDs) }
    }

    var computerWakeMACs: [String: String] {
        didSet { store.set(computerWakeMACs, for: Key.computerWakeMACs) }
    }

    var computerGroups: [String: String] {
        didSet { store.set(computerGroups, for: Key.computerGroups) }
    }

    var seenTutorials: Set<SessionTutorial> {
        didSet { store.set(seenTutorials, for: Key.seenTutorials) }
    }

    func isFavorite(_ id: UUID) -> Bool {
        favoriteComputerIDs.contains(id)
    }

    func toggleFavorite(_ id: UUID) {
        if favoriteComputerIDs.contains(id) {
            favoriteComputerIDs.remove(id)
        } else {
            favoriteComputerIDs.insert(id)
        }
    }

    func wakeMAC(for id: UUID) -> String? {
        let trimmed = computerWakeMACs[id.uuidString]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func setWakeMAC(_ mac: String?, for id: UUID) {
        let trimmed = mac?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            computerWakeMACs.removeValue(forKey: id.uuidString)
        } else {
            computerWakeMACs[id.uuidString] = trimmed
        }
    }

    func group(for id: UUID) -> String? {
        let trimmed = computerGroups[id.uuidString]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func setGroup(_ group: String?, for id: UUID) {
        let trimmed = group?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            computerGroups.removeValue(forKey: id.uuidString)
        } else {
            computerGroups[id.uuidString] = trimmed
        }
    }

    func pruneComputerMetadata(for id: UUID) {
        favoriteComputerIDs.remove(id)
        computerWakeMACs.removeValue(forKey: id.uuidString)
        computerGroups.removeValue(forKey: id.uuidString)
        computerOrder.removeAll { $0 == id }
    }

    private let store = PreferenceStore.shared

    init() {
        showsDebugInfo = store.value(Bool.self, for: Key.showsDebugInfo) ?? false
        cursorStyle = store.value(CursorStyle.self, for: Key.cursorStyle) ?? .system
        pictureFillsScreen = store.value(Bool.self, for: Key.pictureFillsScreen) ?? true
        sharpenText = store.value(Bool.self, for: Key.sharpenText) ?? false
        #if os(iOS)
        pinchZooms = store.value(Bool.self, for: Key.pinchZooms) ?? (UIDevice.current.userInterfaceIdiom == .phone && DeviceModel.identifier != "iPhone19,4")
        autoShowKeyboard = store.value(Bool.self, for: Key.autoShowKeyboard) ?? true
        autoHideKeyboard = store.value(Bool.self, for: Key.autoHideKeyboard) ?? true
        usesTabBar = store.value(Bool.self, for: Key.usesTabBar) ?? false
        #else
        hasCameraHousing = FullScreenCameraHousing.isAvailable
        #endif
        floatingToolbarAnchor = store.value(FloatingToolbarAnchor.self, for: Key.floatingToolbarAnchor) ?? FloatingToolbarAnchor()
        biometricUnlock = store.value(Bool.self, for: Key.biometricUnlock) ?? true
        biometricAutoUnlock = store.value(Bool.self, for: Key.biometricAutoUnlock) ?? true
        collectDiagnostics = store.value(Bool.self, for: Key.collectDiagnostics) ?? true
        liveDiagnosticsServer = store.value(Bool.self, for: Key.liveDiagnosticsServer) ?? false
        computerLayout = store.value(ComputerLayout.self, for: Key.computerLayout) ?? .grid
        computerOrder = store.value([UUID].self, for: Key.computerOrder) ?? []
        favoriteComputerIDs = store.value(Set<UUID>.self, for: Key.favoriteComputerIDs) ?? []
        computerWakeMACs = store.value([String: String].self, for: Key.computerWakeMACs) ?? [:]
        computerGroups = store.value([String: String].self, for: Key.computerGroups) ?? [:]
        seenTutorials = store.value(Set<SessionTutorial>.self, for: Key.seenTutorials) ?? []
        #if os(macOS)
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                let available = FullScreenCameraHousing.isAvailable
                if self?.hasCameraHousing != available {
                    self?.hasCameraHousing = available
                }
            }
        }
        #endif
    }
}

enum CursorStyle: Codable, Hashable {
    case system
    case remote
    case theme(String)
}

enum ComputerLayout: String, Codable {
    case grid
    case list
}
