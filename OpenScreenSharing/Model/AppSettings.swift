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
        static let followsDeviceOrientation = "followsDeviceOrientation"
        static let usesTabBar = "usesTabBar"
        static let floatingToolbarAnchor = "floatingToolbarAnchor"
        static let computerLayout = "computerLayout"
        static let computerOrder = "computerOrder"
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

    var followsDeviceOrientation: Bool {
        didSet { store.set(followsDeviceOrientation, for: Key.followsDeviceOrientation) }
    }

    var usesTabBar: Bool {
        didSet { store.set(usesTabBar, for: Key.usesTabBar) }
    }

    var floatingToolbarAnchor: FloatingToolbarAnchor {
        didSet { store.set(floatingToolbarAnchor, for: Key.floatingToolbarAnchor) }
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

    var seenTutorials: Set<SessionTutorial> {
        didSet { store.set(seenTutorials, for: Key.seenTutorials) }
    }

    private let store = PreferenceStore.shared

    init() {
        showsDebugInfo = store.value(Bool.self, for: Key.showsDebugInfo) ?? false
        cursorStyle = store.value(CursorStyle.self, for: Key.cursorStyle) ?? .system
        pictureFillsScreen = store.value(Bool.self, for: Key.pictureFillsScreen) ?? true
        #if os(iOS)
        pinchZooms = store.value(Bool.self, for: Key.pinchZooms) ?? (UIDevice.current.userInterfaceIdiom == .phone)
        autoShowKeyboard = store.value(Bool.self, for: Key.autoShowKeyboard) ?? true
        autoHideKeyboard = store.value(Bool.self, for: Key.autoHideKeyboard) ?? true
        followsDeviceOrientation = store.value(Bool.self, for: Key.followsDeviceOrientation) ?? false
        usesTabBar = store.value(Bool.self, for: Key.usesTabBar) ?? false
        floatingToolbarAnchor = store.value(FloatingToolbarAnchor.self, for: Key.floatingToolbarAnchor) ?? FloatingToolbarAnchor()
        #else
        hasCameraHousing = FullScreenCameraHousing.isAvailable
        #endif
        biometricUnlock = store.value(Bool.self, for: Key.biometricUnlock) ?? true
        biometricAutoUnlock = store.value(Bool.self, for: Key.biometricAutoUnlock) ?? true
        collectDiagnostics = store.value(Bool.self, for: Key.collectDiagnostics) ?? true
        liveDiagnosticsServer = store.value(Bool.self, for: Key.liveDiagnosticsServer) ?? false
        computerLayout = store.value(ComputerLayout.self, for: Key.computerLayout) ?? .grid
        computerOrder = store.value([UUID].self, for: Key.computerOrder) ?? []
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
