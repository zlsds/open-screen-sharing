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
        static let floatingToolbarConfigMac = "floatingToolbarConfigMac.v1"
        static let floatingToolbarConfigPC = "floatingToolbarConfigPC.v1"
        static let floatingToolbarAutoHideMode = "floatingToolbarAutoHideMode"
        static let floatingToolbarSingleTapExpand = "floatingToolbarSingleTapExpand"
        static let floatingToolbarShowDisconnectOnRail = "floatingToolbarShowDisconnectOnRail"
        static let floatingToolbarConfirmDisconnect = "floatingToolbarConfirmDisconnect"
        static let computerLayout = "computerLayout"
        static let computerOrder = "computerOrder"
        static let favoriteComputerIDs = "favoriteComputerIDs"
        static let computerWakeMACs = "computerWakeMACs"
        static let computerGroups = "computerGroups"
        static let seenTutorials = "seenTutorials"
        static let defaultRemoteUploadFolder = "defaultRemoteUploadFolder"
        static let computerRemoteUploadFolders = "computerRemoteUploadFolders"
        static let portraitControlDeckMac = "portraitControlDeckMac"
        static let portraitControlDeckPC = "portraitControlDeckPC"
        static let portraitControlDeckV2Migrated = "portraitControlDeckV2Migrated"
        static let portraitDockExpanded = "portraitDockExpanded"
        static let portraitDockTab = "portraitDockTab"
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

    var floatingToolbarAutoHideMode: FloatingToolbarAutoHideMode {
        didSet { store.set(floatingToolbarAutoHideMode, for: Key.floatingToolbarAutoHideMode) }
    }

    var floatingToolbarSingleTapExpand: Bool {
        didSet { store.set(floatingToolbarSingleTapExpand, for: Key.floatingToolbarSingleTapExpand) }
    }

    var floatingToolbarShowDisconnectOnRail: Bool {
        didSet { store.set(floatingToolbarShowDisconnectOnRail, for: Key.floatingToolbarShowDisconnectOnRail) }
    }

    var floatingToolbarConfirmDisconnect: Bool {
        didSet { store.set(floatingToolbarConfirmDisconnect, for: Key.floatingToolbarConfirmDisconnect) }
    }

    func resetFloatingToolbarAnchor() {
        floatingToolbarAnchor = FloatingToolbarAnchor()
    }

    var floatingToolbarConfigMac: FloatingToolbarConfiguration {
        didSet {
            let normalized = FloatingToolbarConfiguration.normalized(floatingToolbarConfigMac)
            if normalized != floatingToolbarConfigMac {
                floatingToolbarConfigMac = normalized
                return
            }
            if let data = normalized.encodedData() {
                store.set(data, for: Key.floatingToolbarConfigMac)
            }
        }
    }

    var floatingToolbarConfigPC: FloatingToolbarConfiguration {
        didSet {
            let normalized = FloatingToolbarConfiguration.normalized(floatingToolbarConfigPC)
            if normalized != floatingToolbarConfigPC {
                floatingToolbarConfigPC = normalized
                return
            }
            if let data = normalized.encodedData() {
                store.set(data, for: Key.floatingToolbarConfigPC)
            }
        }
    }

    func floatingToolbarConfiguration(for platform: RemotePlatform) -> FloatingToolbarConfiguration {
        let config = platform == .pc ? floatingToolbarConfigPC : floatingToolbarConfigMac
        return FloatingToolbarConfiguration.normalized(config)
    }

    func setFloatingToolbarConfiguration(_ config: FloatingToolbarConfiguration, for platform: RemotePlatform) {
        let normalized = FloatingToolbarConfiguration.normalized(config)
        if platform == .pc {
            floatingToolbarConfigPC = normalized
        } else {
            floatingToolbarConfigMac = normalized
        }
    }

    func resetFloatingToolbarConfiguration(for platform: RemotePlatform) {
        let defaults = FloatingToolbarConfiguration.defaultConfiguration()
        if platform == .pc {
            floatingToolbarConfigPC = defaults
        } else {
            floatingToolbarConfigMac = defaults
        }
    }

    static let defaultDiagnosticsPort: UInt16 = 19847

    static let biometricSettingsDidChange = Notification.Name("AppSettings.biometricSettingsDidChange")

    var biometricUnlock: Bool {
        didSet {
            store.set(biometricUnlock, for: Key.biometricUnlock)
            NotificationCenter.default.post(name: Self.biometricSettingsDidChange, object: nil)
        }
    }

    var biometricAutoUnlock: Bool {
        didSet {
            store.set(biometricAutoUnlock, for: Key.biometricAutoUnlock)
            NotificationCenter.default.post(name: Self.biometricSettingsDidChange, object: nil)
        }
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

    static let fallbackRemoteUploadFolder = "~/Desktop"

    var defaultRemoteUploadFolder: String {
        didSet { store.set(defaultRemoteUploadFolder, for: Key.defaultRemoteUploadFolder) }
    }

    var computerRemoteUploadFolders: [String: String] {
        didSet { store.set(computerRemoteUploadFolders, for: Key.computerRemoteUploadFolders) }
    }

    var portraitControlDeckMac: [PortraitDeckTile] {
        didSet { store.set(portraitControlDeckMac, for: Key.portraitControlDeckMac) }
    }

    var portraitControlDeckPC: [PortraitDeckTile] {
        didSet { store.set(portraitControlDeckPC, for: Key.portraitControlDeckPC) }
    }

    var portraitDockExpanded: Bool {
        didSet { store.set(portraitDockExpanded, for: Key.portraitDockExpanded) }
    }

    var portraitDockTab: PortraitDockTab {
        didSet { store.set(portraitDockTab, for: Key.portraitDockTab) }
    }

    func portraitControlDeck(for platform: RemotePlatform) -> [PortraitDeckTile] {
        if platform == .pc {
            return PortraitDeckTile.normalized(portraitControlDeckPC, fallback: PortraitDeckTile.defaultPCDeck())
        }
        return PortraitDeckTile.normalized(portraitControlDeckMac, fallback: PortraitDeckTile.defaultMacDeck())
    }

    func setPortraitControlDeck(_ tiles: [PortraitDeckTile], for platform: RemotePlatform) {
        if platform == .pc {
            portraitControlDeckPC = PortraitDeckTile.normalized(tiles, fallback: PortraitDeckTile.defaultPCDeck())
        } else {
            portraitControlDeckMac = PortraitDeckTile.normalized(tiles, fallback: PortraitDeckTile.defaultMacDeck())
        }
    }

    func resetPortraitControlDeck(for platform: RemotePlatform) {
        if platform == .pc {
            portraitControlDeckPC = PortraitDeckTile.defaultPCDeck()
        } else {
            portraitControlDeckMac = PortraitDeckTile.defaultMacDeck()
        }
    }

    static func normalizeRemoteFolder(_ raw: String?) -> String {
        let cleaned = (raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        var trimmed = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed.isEmpty ? fallbackRemoteUploadFolder : trimmed
    }

    func remoteUploadFolder(for computerID: UUID?) -> String {
        if let computerID, let custom = computerRemoteUploadFolders[computerID.uuidString] {
            return Self.normalizeRemoteFolder(custom)
        }
        return Self.normalizeRemoteFolder(defaultRemoteUploadFolder)
    }

    func setRemoteUploadFolder(_ folder: String?, for computerID: UUID?) {
        let normalized = Self.normalizeRemoteFolder(folder)
        if let computerID {
            if normalized == Self.normalizeRemoteFolder(defaultRemoteUploadFolder) {
                computerRemoteUploadFolders.removeValue(forKey: computerID.uuidString)
            } else {
                computerRemoteUploadFolders[computerID.uuidString] = normalized
            }
        } else {
            defaultRemoteUploadFolder = normalized
        }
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
        computerRemoteUploadFolders.removeValue(forKey: id.uuidString)
        computerOrder.removeAll { $0 == id }
    }

    private let store = PreferenceStore.shared

    init() {
        showsDebugInfo = store.value(Bool.self, for: Key.showsDebugInfo) ?? false
        cursorStyle = store.value(CursorStyle.self, for: Key.cursorStyle) ?? .system
        pictureFillsScreen = store.value(Bool.self, for: Key.pictureFillsScreen) ?? true
        portraitDockExpanded = store.value(Bool.self, for: Key.portraitDockExpanded) ?? false
        portraitDockTab = store.value(PortraitDockTab.self, for: Key.portraitDockTab) ?? .controls
        sharpenText = store.value(Bool.self, for: Key.sharpenText) ?? false
        #if os(iOS)
        pinchZooms = store.value(Bool.self, for: Key.pinchZooms) ?? (UIDevice.current.userInterfaceIdiom == .phone && !DeviceModel.isDuo)
        autoShowKeyboard = store.value(Bool.self, for: Key.autoShowKeyboard) ?? true
        autoHideKeyboard = store.value(Bool.self, for: Key.autoHideKeyboard) ?? true
        usesTabBar = store.value(Bool.self, for: Key.usesTabBar) ?? false
        #else
        hasCameraHousing = FullScreenCameraHousing.isAvailable
        #endif
        floatingToolbarAnchor = store.value(FloatingToolbarAnchor.self, for: Key.floatingToolbarAnchor) ?? FloatingToolbarAnchor()
        floatingToolbarAutoHideMode = store.value(FloatingToolbarAutoHideMode.self, for: Key.floatingToolbarAutoHideMode) ?? .standard
        floatingToolbarSingleTapExpand = store.value(Bool.self, for: Key.floatingToolbarSingleTapExpand) ?? true
        floatingToolbarShowDisconnectOnRail = store.value(Bool.self, for: Key.floatingToolbarShowDisconnectOnRail) ?? true
        floatingToolbarConfirmDisconnect = store.value(Bool.self, for: Key.floatingToolbarConfirmDisconnect) ?? false
        let savedToolbarMacData = store.value(Data.self, for: Key.floatingToolbarConfigMac)
        if let savedToolbarMacData {
            floatingToolbarConfigMac = FloatingToolbarConfiguration.decode(from: savedToolbarMacData)
        } else if let legacyMac = store.value([String].self, for: "SessionToolbar"),
                  let legacyData = try? JSONEncoder().encode(legacyMac) {
            floatingToolbarConfigMac = FloatingToolbarConfiguration.decode(from: legacyData)
        } else {
            floatingToolbarConfigMac = FloatingToolbarConfiguration.defaultConfiguration()
        }
        let savedToolbarPCData = store.value(Data.self, for: Key.floatingToolbarConfigPC)
        if let savedToolbarPCData {
            floatingToolbarConfigPC = FloatingToolbarConfiguration.decode(from: savedToolbarPCData)
        } else if let legacyPC = store.value([String].self, for: "SessionToolbar.PC"),
                  let legacyData = try? JSONEncoder().encode(legacyPC) {
            floatingToolbarConfigPC = FloatingToolbarConfiguration.decode(from: legacyData)
        } else {
            floatingToolbarConfigPC = FloatingToolbarConfiguration.defaultConfiguration()
        }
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
        defaultRemoteUploadFolder = Self.normalizeRemoteFolder(store.value(String.self, for: Key.defaultRemoteUploadFolder))
        computerRemoteUploadFolders = store.value([String: String].self, for: Key.computerRemoteUploadFolders) ?? [:]
        let hasMigratedPortraitDeckV2 = store.value(Bool.self, for: Key.portraitControlDeckV2Migrated) ?? false
        let savedMacDeck = store.value([PortraitDeckTile].self, for: Key.portraitControlDeckMac)
        let savedPCDeck = store.value([PortraitDeckTile].self, for: Key.portraitControlDeckPC)
        if !hasMigratedPortraitDeckV2 {
            if let savedMacDeck, PortraitDeckTile.matchesLegacyV1MacDefault(savedMacDeck) {
                let upgraded = PortraitDeckTile.defaultMacDeck()
                portraitControlDeckMac = upgraded
                store.set(upgraded, for: Key.portraitControlDeckMac)
            } else {
                portraitControlDeckMac = PortraitDeckTile.normalized(savedMacDeck ?? PortraitDeckTile.defaultMacDeck(), fallback: PortraitDeckTile.defaultMacDeck())
            }
            if let savedPCDeck, PortraitDeckTile.matchesLegacyV1PCDefault(savedPCDeck) {
                let upgraded = PortraitDeckTile.defaultPCDeck()
                portraitControlDeckPC = upgraded
                store.set(upgraded, for: Key.portraitControlDeckPC)
            } else {
                portraitControlDeckPC = PortraitDeckTile.normalized(savedPCDeck ?? PortraitDeckTile.defaultPCDeck(), fallback: PortraitDeckTile.defaultPCDeck())
            }
            store.set(true, for: Key.portraitControlDeckV2Migrated)
        } else {
            portraitControlDeckMac = PortraitDeckTile.normalized(savedMacDeck ?? PortraitDeckTile.defaultMacDeck(), fallback: PortraitDeckTile.defaultMacDeck())
            portraitControlDeckPC = PortraitDeckTile.normalized(savedPCDeck ?? PortraitDeckTile.defaultPCDeck(), fallback: PortraitDeckTile.defaultPCDeck())
        }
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

enum PortraitDockTab: String, Codable, Hashable, CaseIterable, Sendable {
    case controls
    case trackpad
    case apps
}

nonisolated enum FloatingToolbarAutoHideMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case quick
    case standard
    case manual

    var id: Self { self }

    var title: String.LocalizationValue {
        switch self {
        case .quick: "Quick (5s)"
        case .standard: "Standard (10s)"
        case .manual: "Manual"
        }
    }

    var collapseDelaySeconds: Double? {
        switch self {
        case .quick: 5.0
        case .standard: 10.0
        case .manual: nil
        }
    }

    var stashDelaySeconds: Double? {
        switch self {
        case .quick: 3.0
        case .standard: 4.0
        case .manual: nil
        }
    }
}
