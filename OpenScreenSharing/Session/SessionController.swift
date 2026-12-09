import Atomics
import CoreGraphics
import Foundation
import ImageIO
import Perception
import SwiftUI
#if os(iOS)
import GameController
import UIKit
#else
import AppKit
#endif
import UniformTypeIdentifiers

enum ScaleMode: Equatable {
    case fit
    case actualSize
    case custom
}

struct Letterbox: Equatable {
    var left: CGRect
    var top: CGRect
    var topBetweenCorners: CGRect?
}

struct CredentialPrompt: Identifiable {
    enum Form: Equatable {
        case account(allowsRequest: Bool)
        case password
    }

    let id = UUID()
    var form: Form
    var username: String
    var remembers: Bool
    var failed: Bool
    var errorMessage = ""
    var server: ProbedServer
    var computerID: UUID?
    var allowsUnverifiedLogin: Bool
}

struct FileTransfer {
    enum Direction: Equatable {
        case upload
        case download
    }

    enum State: Equatable {
        case running
        case finished
        case failed(FileTransferError)
        case cancelled
    }

    let id: Int64
    let direction: Direction
    var name: String
    var transferred: Int64 = 0
    var total: Int64 = 0
    var state: State = .running
    var scopedURLs: [URL] = []
    var temporaryURLs: [URL] = []

    var isActive: Bool { state == .running }
}

struct RemoteDragOffer {
    let items: [RemoteDragItem]
    let image: CGImage?
}

nonisolated extension FileTransferError: LocalizedError {
    var errorDescription: String? { message }
}

nonisolated struct SessionMemory: Equatable, Sendable {
    var quality = SessionQuality.adaptive
    var observes = false
    var sharesClipboard = true
    var resolutionScale = VirtualDisplayMode.defaultResolutionScale
    var display: DisplaySelection?
    var usesHDR = false
    var receivesAudio = true
    var sendsAudio = false
    var windowSize: CGSize?
    var locksPointer = false
    var usesNativeTouch: Bool

    @MainActor static var defaultUsesNativeTouch: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        true
        #endif
    }
}

private struct KeyboardSourceRequest {
    enum Step {
        case toggling
        case selecting
        case leaving
        case returning
    }

    let id: String
    var step: Step
}

@Perceptible
final class SessionController: Identifiable {
    let route: SessionRoute
    let title: String
    private(set) var phase: SessionPhase = .idle {
        didSet {
            switch phase {
            case .reconnecting:
                isRecoveringReconnect = true
            case .connected, .disconnected, .failed, .idle:
                isRecoveringReconnect = false
            case .connecting, .authenticating, .waitingForPermission, .choosingSession, .preparingCursors:
                break
            }
            SessionActivity.shared.set(self, active: phase.isActive, open: Self.isOpenPhase(phase))
            if phase != oldValue {
                recordPhaseTransition(phase)
            }
        }
    }

    private static func isOpenPhase(_ phase: SessionPhase) -> Bool {
        switch phase {
        case .idle, .disconnected, .failed: false
        default: true
        }
    }
    private(set) var mode: SessionMode = .control
    private(set) var displays: [RemoteDisplay] = []
    private(set) var displaySelection: DisplaySelection = .display(1)
    private(set) var capabilities: SessionCapabilities = []
    private(set) var usesHighPerformance: Bool
    private(set) var quality: SessionQuality = .adaptive
    private var networkConfiguration = NetworkConfiguration()
    private var sessionNetworkConfiguration: NetworkConfiguration?
    private(set) var isProxyTunnel = false
    private(set) var streamBandMode: StreamBandMode = .automatic
    private(set) var activeVideoBands: Int?
    private(set) var activeEndpointID: UUID?
    private(set) var clipboardSharing = true
    fileprivate(set) var info: SessionInfo
    @PerceptionIgnored private var keyboardSources: [MacInputSource] = []
    @PerceptionIgnored private var keyboardSourceID: String?
    private(set) var secureInput = false
    private(set) var currentCursorKind: StandardCursor?
    private(set) var imageSize: CGSize = .zero
    private(set) var picture = ScreenPicture.none
    private(set) var isVideo = false
    private(set) var resolutionScale = VirtualDisplayMode.defaultResolutionScale
    private(set) var hdrEnabled = false
    @PerceptionIgnored private var hdrPreference = false
    var displaySupportsHDR = false
    private(set) var receivesAudio = true
    private(set) var sendsAudio = false
    var scaleMode: ScaleMode = .fit
    var isFullScreen = false
    var isToolbarVisible = false
    var isToolbarStashed = false
    var isPointerNearToolbarHandle = false
    var isToolbarDocked = false
    var letterbox: Letterbox?
    var debugInfoInset: CGFloat?
    var screenObstructions = ScreenObstructions()
    private(set) var isPointerLockOn = false
    private(set) var isNativeTouchOn = SessionMemory.defaultUsesNativeTouch
    private(set) var isZoomModeOn = false
    var isPointerLocked = false {
        didSet {
            if isPointerLocked { pointerLockHasLocked = true }
        }
    }
    var isSystemPointerOverPicture = false
    private(set) var isKeyboardVisible = false
    #if os(iOS)
    private(set) var usesHardwareKeyboard = GCKeyboard.coalesced != nil
    #else
    private(set) var usesHardwareKeyboard = false
    #endif
    var stickyModifiers: Set<ModifierKey> = []
    private(set) var lockedModifiers: Set<ModifierKey> = []
    private(set) var pressedModifiers: Set<ModifierKey> = []
    var credentialPrompt: CredentialPrompt?
    @PerceptionIgnored private(set) var computerID: UUID?
    var alert: AlertState?
    private(set) var isClosing = false
    private(set) var dropTarget: DropTarget?
    var isShowingResolution = false
    var isCustomizingToolbar = false
    var isEditingQuickInputs = false
    var isPromptingUnlockPassword = false
    private(set) var isUnlockingWithBiometrics = false
    private(set) var biometricUnlockStatusMessage: String?
    var isConfirmingUnverifiedBiometricUnlock = false
    private(set) var isRemoteScreenLocked = false
    private(set) var hasKnownScreenLockState = false
    private var hasKeychainUnlockPassword = false
    private var hasStoredAccountPassword = false
    private var isUnlockBannerDismissed = false
    private var connectedRecently = false
    @PerceptionIgnored private var connectBannerWindowTask: Task<Void, Never>?
    @PerceptionIgnored private var lastDisplayLayoutTime: CFTimeInterval = 0
    @PerceptionIgnored private var secureInputExitedAt: CFTimeInterval = 0
    @PerceptionIgnored private var secureInputExitDebounceTask: Task<Void, Never>?
    @PerceptionIgnored private var hasAutoAttemptedBiometricUnlock = false
    @PerceptionIgnored private var autoBiometricUnlockTask: Task<Void, Never>?
    @PerceptionIgnored private var biometricAuthTask: Task<Void, Never>?
    @PerceptionIgnored private var biometricAuthGeneration: UInt64 = 0
    @PerceptionIgnored private var biometricAuthAllowsUnverified = false
    @PerceptionIgnored private var biometricStatusClearTask: Task<Void, Never>?
    let debugInfo = DebugInfoMonitor()
    @PerceptionIgnored private var isDebugOverlayVisible = false
    @PerceptionIgnored private var diagnosticsSamplingTask: Task<Void, Never>?
    @PerceptionIgnored private var lastKnownRoundTripMilliseconds: Double?
    @PerceptionIgnored nonisolated(unsafe) private var diagnosticsSettingsObserver: (any NSObjectProtocol)?
    @PerceptionIgnored private var transfers: [FileTransfer] = [] {
        didSet { updateTransferTask() }
    }
    @PerceptionIgnored private var remotePointerVisible = true
    @PerceptionIgnored private var suppressRemotePointerUntil: CFTimeInterval = 0
    @PerceptionIgnored private var lastCursorUpdateTime: CFTimeInterval = 0
    private nonisolated struct ClipboardWriteGuardState: Sendable {
        var sessionGeneration: UInt64 = 0
        var writeGeneration: UInt64 = 0
    }

    @PerceptionIgnored private var lastRemoteClipboard: ClipboardContent?
    @PerceptionIgnored private var lastRemoteClipboardFingerprint: Data?
    @PerceptionIgnored private var syncedClipboardChangeCount: Int?
    @PerceptionIgnored private var skippedAutoSyncClipboardChangeCount: Int?
    @PerceptionIgnored private var inFlightClipboardChangeCount: Int?
    @PerceptionIgnored private var inFlightClipboardTicket: UInt64 = 0
    @PerceptionIgnored private var clipboardTicket: UInt64 = 0
    @PerceptionIgnored private var lastConfirmedClipboardTicket: UInt64 = 0
    @PerceptionIgnored private var reportedClipboardNotRestored = false
    @PerceptionIgnored private var readingClipboard = false
    @PerceptionIgnored private var activePasteID: UInt64?
    @PerceptionIgnored private var pendingPasteID: UInt64?
    @PerceptionIgnored private var pasteDeferralTimeoutTask: Task<Void, Never>?
    @PerceptionIgnored private var nextPasteID: UInt64 = 0
    @PerceptionIgnored private var deferredInputsAfterPaste: [(move: PendingPointerMove?, cancelsPendingPaste: Bool, action: @Sendable (any RemoteSession) -> Void)] = []
    @PerceptionIgnored private var clipboardWriteInFlightCount = 0
    @PerceptionIgnored private let clipboardWriteGuard = LockedState(initialState: ClipboardWriteGuardState())
    @PerceptionIgnored private var decidedClipboardSharing = false

    private var pastingClipboard: Bool { activePasteID != nil }
    #if os(iOS)
    private enum AutoKeyboardPendingAction {
        case show(viewPoint: CGPoint, tapTime: CFTimeInterval)
        case maybeHide(viewPoint: CGPoint, tapTime: CFTimeInterval)
    }

    @PerceptionIgnored nonisolated(unsafe) private var pasteboardObserver: (any NSObjectProtocol)?
    @PerceptionIgnored private var pasteboardSyncTask: Task<Void, Never>?
    @PerceptionIgnored private var autoKeyboardWindowTask: Task<Void, Never>?
    @PerceptionIgnored private var autoKeyboardFollowUpProbeTask: Task<Void, Never>?
    @PerceptionIgnored private var autoKeyboardNudgeReturnTask: Task<Void, Never>?
    @PerceptionIgnored private var autoKeyboardIBeamConfirmTask: Task<Void, Never>?
    @PerceptionIgnored private var stealthProbeIgnoreHideUntil: CFTimeInterval = 0
    @PerceptionIgnored private var autoKeyboardPendingAction: AutoKeyboardPendingAction?
    @PerceptionIgnored private var lastTapViewPoint: CGPoint?
    @PerceptionIgnored private var lastTouchImagePoint: CGPoint?
    @PerceptionIgnored private var recentNativeTapTimes: [CFTimeInterval] = []
    @PerceptionIgnored private var keyboardManualDismiss: (time: TimeInterval, point: CGPoint?)?
    @PerceptionIgnored private var isAutoDismissingKeyboard = false
    #endif

    let pipeline = DisplayPipeline()
    #if os(iOS)
    @PerceptionIgnored weak var screen: RemoteScreenUIView?
    #else
    @PerceptionIgnored weak var screen: RemoteScreenNSView?
    #endif
    var toolbarHandleFrame: CGRect? {
        didSet {
            if toolbarHandleFrame == nil || activeSystemPointerLocation != nil {
                refreshPointerNearToolbarHandle()
            }
        }
    }
    var toolbarBarFrame: CGRect?
    var lastSystemPointerLocation: CGPoint?
    @PerceptionIgnored private var activeSystemPointerLocation: CGPoint?
    @PerceptionIgnored private var wokenToolbarHandleFrame: CGRect?
    private var pointerLockHasLocked = false
    private let store = ComputerStore.shared
    @PerceptionIgnored var onClose: () -> Void = {}

    private nonisolated struct PendingPointerMove: Sendable {
        var session: any RemoteSession
        var x: Int
        var y: Int
        var buttons: PointerButtons
        var clickCount: Int
    }

    private nonisolated struct PendingPointerMoveState: Sendable {
        var generation: UInt64 = 0
        var move: PendingPointerMove?
    }

    @PerceptionIgnored private var session: (any RemoteSession)?
    @PerceptionIgnored private let inputDispatchQueue = DispatchQueue(
        label: "io.nekohasekai.screensharing.input", qos: .userInteractive
    )
    @PerceptionIgnored private let clipboardQueue = DispatchQueue(
        label: "io.nekohasekai.screensharing.clipboard", qos: .userInitiated
    )
    @PerceptionIgnored private let pendingPointerMove = LockedState(initialState: PendingPointerMoveState())
    @PerceptionIgnored private var sink: SessionEventSink?
    @PerceptionIgnored private var dragID: Int64?
    @PerceptionIgnored private var drops: [Int64: DropDelivery] = [:]
    @PerceptionIgnored private(set) var remoteDragOffer: RemoteDragOffer?
    @PerceptionIgnored private var promisedFiles: [Int64: PromisedFile] = [:]
    @PerceptionIgnored private var holdsPointer = false
    @PerceptionIgnored private var remoteDragActive = false
    private var credentials: SessionCredentials?
    @PerceptionIgnored private var pressedKeys: [Int: MacKey] = [:]
    @PerceptionIgnored private var sentModifiers: [ModifierKey: MacKey] = [:]
    @PerceptionIgnored private var commandTapPending = false
    @PerceptionIgnored private var repeatTask: Task<Void, Never>?
    @PerceptionIgnored private var capsLockEngaged = false
    @PerceptionIgnored private var capsLockPressedAt: TimeInterval?
    @PerceptionIgnored private var capsLockActsOnPress = false
    @PerceptionIgnored private var keyboardSourceRequest: KeyboardSourceRequest?
    #if os(macOS)
    @PerceptionIgnored private var inferredModifierKeys = Set<Int>()
    #endif
    @PerceptionIgnored private var previousKeyboardSource: String?
    @PerceptionIgnored private var queuedKeyboardSource: MacInputSource?
    @PerceptionIgnored private var keyboardSourceTimeout: Task<Void, Never>?
    @PerceptionIgnored private var keyboardType = MacKeyboardType.ansi
    @PerceptionIgnored private(set) var pointerPosition = CGPoint.zero
    @PerceptionIgnored private(set) var pointerButtons: PointerButtons = []
    @PerceptionIgnored private var clickCount = 0
    @PerceptionIgnored private var lastPress: (buttons: PointerButtons, position: CGPoint, time: TimeInterval)?
    @PerceptionIgnored private var pointerModifiers: Set<ModifierKey> = []
    @PerceptionIgnored private var nativeTouchIDs: Set<Int64> = []
    @PerceptionIgnored private var lastGamingTouchActivityTime: CFTimeInterval = 0
    @PerceptionIgnored private var lastPointerMoveTime: TimeInterval = 0
    @PerceptionIgnored private var displayArea = CGSize.zero
    @PerceptionIgnored private(set) var windowSize: CGSize?
    @PerceptionIgnored private var displayScale: CGFloat = 2
    @PerceptionIgnored private var screenSize = CGSize.zero
    @PerceptionIgnored private var screenRefreshRate = 60
    private let virtualDisplayRequests = VirtualDisplayRequests()
    @PerceptionIgnored private(set) var sceneInBackground = false
    @PerceptionIgnored private var keepsAlive = false
    @PerceptionIgnored private var reversesScrolling = false
    @PerceptionIgnored private var screenVisible = true
    @PerceptionIgnored private var localScreensAsleep = false
    @PerceptionIgnored nonisolated(unsafe) private var screenSleepObservers: [any NSObjectProtocol] = []
    @PerceptionIgnored nonisolated(unsafe) private var workspaceNotificationCenter: NotificationCenter?
    @PerceptionIgnored private var activeWhenBackgrounded = false
    #if os(iOS)
    @PerceptionIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    @PerceptionIgnored private var transferTask: ContinuedTask?
    @PerceptionIgnored private var transferTaskIDs: Set<Int64> = []
    #endif
    @PerceptionIgnored private var reconnectsOnReturn = false
    @PerceptionIgnored private var restartsHighPerformanceOnReturn = false
    @PerceptionIgnored private var hasConnected = false
    @PerceptionIgnored private var cursorAssets: MacCursorAssets?
    @PerceptionIgnored private var cursorAssetsAttempted = false
    @PerceptionIgnored private var cursorAssetsTask: Task<Void, Never>?
    @PerceptionIgnored private var microphoneFormat: AudioFormat?
    @PerceptionIgnored private var microphone: MicrophoneSender?
    @PerceptionIgnored private var reconnectAttempts = 0
    @PerceptionIgnored private var reconnectTask: Task<Void, Never>?
    @PerceptionIgnored private var videoStabilityTask: Task<Void, Never>?
    @PerceptionIgnored private var waitingForNetworkPath = false
    @PerceptionIgnored private var reconnectBackoffActive = false
    @PerceptionIgnored nonisolated(unsafe) private var pathObserverID: UUID?
    @PerceptionIgnored private var steppedDownToCoreDevice = false
    @PerceptionIgnored private var silentEndpoints: Set<String> = []
    @PerceptionIgnored private var lastSilentEndpointKey: String?
    @PerceptionIgnored private var isRecoveringReconnect = false
    @PerceptionIgnored private var chosenDisplay: DisplaySelection?
    @PerceptionIgnored private var restoresDisplay = false
    @PerceptionIgnored private var assistCursorShown = false
    @PerceptionIgnored private var highPerformanceStartPending = false
    @PerceptionIgnored private var awaitsVirtualDisplay = false {
        didSet { pipeline.setHoldsVideo(awaitsVirtualDisplay) }
    }
    @PerceptionIgnored private var awaitsResolutionChange = false {
        didSet {
            if awaitsResolutionChange != oldValue { pipeline.setWaitsForDisplay(awaitsResolutionChange) }
        }
    }
    private(set) var hasPicture = false
    @PerceptionIgnored private var isScrollGliding = false

    @PerceptionIgnored private var server: ServerAuthentication?
    @PerceptionIgnored private var activeAddress: ComputerAddress
    @PerceptionIgnored private var probeTask: Task<Void, Never>?
    @PerceptionIgnored private var trustedFingerprint = ""
    @PerceptionIgnored private var allowsUnverifiedLogin = false
    @PerceptionIgnored private var passwordUpdate = PasswordUpdate.keep
    @PerceptionIgnored private var usedSavedPassword = false
    @PerceptionIgnored private var device: DeviceInfo?

    init(route: SessionRoute) {
        self.route = route
        activeAddress = route.address
        title = route.name
        info = SessionInfo(remoteProtocol: route.remoteProtocol, platform: route.knownPlatform)
        computerID = route.computerID
        server = route.server
        device = route.model.map { DeviceInfo(model: $0, enclosureColor: "") }
        usesHighPerformance = route.remoteProtocol == .vnc && route.usesHighPerformance
        windowSize = route.computerID.flatMap { store.stored($0) }?.memory.windowSize
        debugInfo.configureDiagnostics(sessionID: route.computerID?.uuidString ?? UUID().uuidString, title: route.name)
        diagnosticsSettingsObserver = NotificationCenter.default.addObserver(
            forName: AppSettings.diagnosticsSettingsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateDebugSampling()
            }
        }
        virtualDisplayRequests.onIdle = { [weak self] in self?.virtualDisplayDidSettle() }
        #if os(iOS)
        pasteboardObserver = NotificationCenter.default.addObserver(
            forName: UIPasteboard.changedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pasteboardDidChange()
            }
        }
        #else
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceNotificationCenter = workspace
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)] {
            screenSleepObservers.append(
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.localScreensAsleep = asleep
                        self?.updateRemoteWakefulness()
                    }
                })
        }
        screenSleepObservers.append(
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSystemDidWake()
                }
            })
        #endif
        pipeline.setShownHandler { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                let shown = self.pipeline.currentPicture
                self.handle(picture: shown.picture, width: shown.width, height: shown.height)
            }
        }
        pathObserverID = NetworkPathMonitor.shared.addObserver { [weak self] snapshot, previous in
            self?.handleNetworkPathChange(snapshot, previous: previous)
        }
    }

    deinit {
        let activityID = ObjectIdentifier(self)
        let observerID = pathObserverID
        Task { @MainActor in
            SessionActivity.shared.remove(activityID)
            if let observerID {
                NetworkPathMonitor.shared.removeObserver(observerID)
            }
        }
        if let diagnosticsSettingsObserver { NotificationCenter.default.removeObserver(diagnosticsSettingsObserver) }
        #if os(iOS)
        if let pasteboardObserver { NotificationCenter.default.removeObserver(pasteboardObserver) }
        #else
        if let workspace = workspaceNotificationCenter {
            for observer in screenSleepObservers { workspace.removeObserver(observer) }
        }
        #endif
    }


    func start() {
        guard session == nil, probeTask == nil else { return }
        if case .failed(let failure) = phase, failure.kind == .drawingFailed { return }
        steppedDownToCoreDevice = false
        silentEndpoints.removeAll()
        lastSilentEndpointKey = nil
        isRecoveringReconnect = false
        let stored = computerID.flatMap { store.stored($0) }
        if let stored {
            restore(stored.memory)
            device = device ?? stored.device
            usesHighPerformance = stored.usesHighPerformance
            keyboardSources = stored.keyboardSources.map(MacInputSource.init(id:))
            trustedFingerprint = stored.trustedFingerprint
        }
        if !decidedClipboardSharing {
            decidedClipboardSharing = true
            clipboardSharing = clipboardSharing && ClipboardAccess.shared.allowsReading
        }
        refreshUnlockPasswordState()
        networkConfiguration = stored?.networkConfiguration ?? NetworkConfiguration()
        streamBandMode = networkConfiguration.resolvedStreamBandMode
        let username = route.username ?? stored?.username ?? ""
        let savedPassword = stored.flatMap { $0.username == username ? $0.password : nil }
        passwordUpdate = .keep
        usedSavedPassword = false
        if let credentials = route.credentials {
            connect(with: credentials)
        } else if let savedPassword {
            usedSavedPassword = true
            connect(with: .account(username: username, password: savedPassword))
        } else {
            askForCredentials(username: username)
        }
    }

    private func configuredEndpoints() -> [ComputerEndpoint] {
        if let computerID, let computer = store.computer(computerID) {
            return computer.endpoints
        }
        return [ComputerEndpoint(address: route.address, networkConfiguration: networkConfiguration)]
    }

    private func askForCredentials(username: String, failure: SessionFailure? = nil) {
        phase = .connecting
        let endpoints = configuredEndpoints()
        if let server, failure != nil || endpoints.count <= 1 {
            let endpoint: ComputerEndpoint
            if failure == nil, let first = endpoints.first {
                activeAddress = first.address
                activeEndpointID = first.id
                networkConfiguration = first.networkConfiguration
                endpoint = first
            } else {
                endpoint = ComputerEndpoint(
                    id: activeEndpointID ?? computerID ?? UUID(),
                    address: activeAddress,
                    networkConfiguration: networkConfiguration
                )
            }
            presentCredentialPrompt(
                for: server,
                endpoint: endpoint,
                viaProxyTunnel: isProxyTunnel,
                username: username,
                failure: failure
            )
            return
        }
        if endpoints.count > 1 {
            let remoteProtocol = route.remoteProtocol
            let trusted = trustedFingerprint
            probeTask = Task { [weak self] in
                let result = await ServerProber.resolveRoute(
                    endpoints: endpoints, remoteProtocol: remoteProtocol, trustedFingerprint: trusted)
                guard let self, !Task.isCancelled else { return }
                probeTask = nil
                guard phase == .connecting else { return }
                switch result {
                case .success(let resolved):
                    activeAddress = resolved.endpoint.address
                    activeEndpointID = resolved.endpoint.id
                    isProxyTunnel = resolved.viaProxyTunnel
                    networkConfiguration = resolved.endpoint.networkConfiguration
                    server = resolved.authentication
                    presentCredentialPrompt(
                        for: resolved.authentication, endpoint: resolved.endpoint, viaProxyTunnel: resolved.viaProxyTunnel,
                        username: username, failure: failure)
                case .failure(let probeFailure):
                    phase = .failed(probeFailure)
                }
            }
            return
        }
        let target = endpoints[0]
        probeTask = Task { [weak self, route] in
            let result = await ServerProber.probe(host: target.address.host, port: target.address.port, remoteProtocol: route.remoteProtocol)
            guard let self, !Task.isCancelled else { return }
            probeTask = nil
            guard phase == .connecting else { return }
            switch result {
            case .success(let probed):
                let resolved = ComputerEndpoint(id: target.id, address: probed.address, networkConfiguration: target.networkConfiguration)
                activeAddress = resolved.address
                activeEndpointID = resolved.id
                isProxyTunnel = probed.viaProxyTunnel
                networkConfiguration = resolved.networkConfiguration
                self.server = probed.authentication
                presentCredentialPrompt(
                    for: probed.authentication, endpoint: resolved, viaProxyTunnel: probed.viaProxyTunnel,
                    username: username, failure: failure)
            case .failure(let probeFailure):
                phase = .failed(probeFailure)
            }
        }
    }

    private func presentCredentialPrompt(
        for server: ServerAuthentication, endpoint: ComputerEndpoint, viaProxyTunnel: Bool = false, username: String, failure: SessionFailure?
    ) {
        let form: CredentialPrompt.Form
        if let credentials = server.openCredentials, failure == nil {
            connect(with: credentials, resolvedEndpoint: endpoint, viaProxyTunnel: viaProxyTunnel)
            return
        } else if server.account || server.requestPermission {
            form = .account(allowsRequest: server.requestPermission)
        } else if server.vncPassword {
            form = .password
        } else {
            phase = .failed(SessionFailure(.unsupported))
            return
        }
        credentialPrompt = CredentialPrompt(
            form: form, username: username, remembers: usedSavedPassword, failed: failure != nil, errorMessage: failure?.message ?? "",
            server: ProbedServer(
                address: endpoint.address, remoteProtocol: route.remoteProtocol, authentication: server, fingerprint: trustedFingerprint,
                viaProxyTunnel: viaProxyTunnel),
            computerID: computerID, allowsUnverifiedLogin: allowsUnverifiedLogin)
    }

    func submitCredentials(_ credentials: SessionCredentials, remember: Bool) {
        let viaProxyTunnel = credentialPrompt?.server.viaProxyTunnel ?? isProxyTunnel
        credentialPrompt = nil
        switch credentials {
        case .account(_, let password): passwordUpdate = remember ? .save(password) : .delete
        case .vncPassword, .askForPermission, .noAuthentication: passwordUpdate = .keep
        }
        usedSavedPassword = false
        connect(with: credentials, viaProxyTunnel: viaProxyTunnel)
    }

    func cancelCredentials() {
        credentialPrompt = nil
        close()
    }

    private func restore(_ memory: SessionMemory) {
        quality = memory.quality
        mode = memory.observes ? .observe : .control
        clipboardSharing = memory.sharesClipboard
        resolutionScale = memory.resolutionScale
        chosenDisplay = memory.display
        hdrPreference = memory.usesHDR
        hdrEnabled = memory.usesHDR && DecoderCapabilities.current.supportsHDR
        receivesAudio = memory.receivesAudio
        sendsAudio = memory.sendsAudio
        windowSize = memory.windowSize
        isPointerLockOn = memory.locksPointer
        isNativeTouchOn = memory.usesNativeTouch
    }

    private var memory: SessionMemory {
        SessionMemory(
            quality: quality,
            observes: mode == .observe,
            sharesClipboard: clipboardSharing,
            resolutionScale: resolutionScale,
            display: chosenDisplay,
            usesHDR: hdrPreference,
            receivesAudio: receivesAudio,
            sendsAudio: sendsAudio,
            windowSize: windowSize,
            locksPointer: isPointerLockOn,
            usesNativeTouch: isNativeTouchOn
        )
    }

    private func rememberState() {
        guard let computerID else { return }
        save { try $0.remember(memory, for: computerID) }
    }

    private func captureThumbnail() {
        guard phase == .connected, let computerID, let thumbnail = pipeline.makeThumbnail() else { return }
        save { try $0.setThumbnail(thumbnail, for: computerID) }
    }

    private func recordConnection() {
        guard let credentials else { return }
        save { store in
            computerID = try store.record(
                ConnectionRecord(
                    computerID: computerID,
                    name: route.name,
                    address: activeAddress,
                    username: credentials.account?.username ?? "",
                    password: passwordUpdate,
                    remoteProtocol: route.remoteProtocol,
                    usesHighPerformance: usesHighPerformance,
                    memory: memory,
                    device: device
                ))
            passwordUpdate = .keep
        }
        saveKeyboardSources()
        refreshUnlockPasswordState()
    }

    private func save(_ body: (ComputerStore) throws -> Void) {
        do {
            try body(store)
        } catch {
            alert = AlertState(String(localized: "Save Failed"), error: error)
        }
    }

    fileprivate func handle(device: DeviceInfo) {
        self.device = device
        if let computerID {
            save { try $0.setDevice(device, for: computerID) }
        }
    }

    private func connect(
        with credentials: SessionCredentials, resolvedEndpoint: ComputerEndpoint? = nil, viaProxyTunnel: Bool = false
    ) {
        self.credentials = credentials
        var keepsAlive = false
        var disablesUDP = false
        var endpoints = [
            ComputerEndpoint(id: activeEndpointID ?? computerID ?? UUID(), address: activeAddress, networkConfiguration: networkConfiguration)
        ]
        if let computerID, let computer = store.computer(computerID) {
            endpoints = computer.endpoints
            keepsAlive = computer.keepsAlive
            disablesUDP = computer.disablesUDP
            reversesScrolling = computer.reversesScrolling
        }
        let primaryEndpoints: [ComputerEndpoint]
        let fallbackEndpoints: [ComputerEndpoint]
        if !silentEndpoints.isEmpty, endpoints.count > 1 {
            let healthy = endpoints.filter { !silentEndpoints.contains(Self.normalizedAddressKey($0.address)) }
            let silent = endpoints.filter { silentEndpoints.contains(Self.normalizedAddressKey($0.address)) }
            if !healthy.isEmpty && !silent.isEmpty {
                primaryEndpoints = healthy
                fallbackEndpoints = silent
            } else {
                primaryEndpoints = endpoints
                fallbackEndpoints = []
            }
        } else {
            primaryEndpoints = endpoints
            fallbackEndpoints = []
        }
        if let resolvedEndpoint {
            openSession(
                endpoint: resolvedEndpoint, credentials: credentials, keepsAlive: keepsAlive, disablesUDP: disablesUDP,
                viaProxyTunnel: viaProxyTunnel)
            return
        }
        if endpoints.count <= 1 {
            openSession(
                endpoint: endpoints[0], credentials: credentials, keepsAlive: keepsAlive, disablesUDP: disablesUDP,
                viaProxyTunnel: viaProxyTunnel)
            return
        }
        hasPicture = false
        pipeline.holdPicture()
        if case .reconnecting = phase {} else {
            phase = .connecting
        }
        let remoteProtocol = route.remoteProtocol
        let trusted = allowsUnverifiedLogin ? "" : trustedFingerprint
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            var result = await ServerProber.resolveRoute(
                endpoints: primaryEndpoints, remoteProtocol: remoteProtocol, trustedFingerprint: trusted)
            if case .failure = result, !fallbackEndpoints.isEmpty, !Task.isCancelled {
                result = await ServerProber.resolveRoute(
                    endpoints: fallbackEndpoints, remoteProtocol: remoteProtocol, trustedFingerprint: trusted)
            }
            guard let self, !Task.isCancelled else { return }
            probeTask = nil
            switch result {
            case .success(let resolved):
                server = resolved.authentication
                openSession(
                    endpoint: resolved.endpoint, credentials: credentials, keepsAlive: keepsAlive, disablesUDP: disablesUDP,
                    viaProxyTunnel: resolved.viaProxyTunnel)
            case .failure(let failure):
                handle(phase: .failed(failure))
            }
        }
    }

    private func openSession(
        endpoint: ComputerEndpoint, credentials: SessionCredentials, keepsAlive: Bool, disablesUDP: Bool,
        viaProxyTunnel: Bool = false
    ) {
        clipboardWriteGuard.withLock { $0.sessionGeneration &+= 1 }
        invalidateRemoteClipboardSyncState(resetAutoSyncSkip: true)
        let nextAddressKey = Self.normalizedAddressKey(endpoint.address)
        if steppedDownToCoreDevice, let silentKey = lastSilentEndpointKey, nextAddressKey != silentKey {
            steppedDownToCoreDevice = false
            lastSilentEndpointKey = nil
        }
        activeEndpointID = endpoint.id
        activeAddress = endpoint.address
        isProxyTunnel = viaProxyTunnel
        networkConfiguration = endpoint.networkConfiguration
        streamBandMode = endpoint.networkConfiguration.resolvedStreamBandMode
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(for: activeAddress, viaProxyTunnel: viaProxyTunnel)
        if steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
            Diagnostics.record(category: "session", event: "mode5_stepdown_active")
        }
        sessionNetworkConfiguration = effectiveNetwork
        activeVideoBands = nil
        hdrEnabled = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        highPerformanceStartPending = usesHighPerformance
        hasPicture = false
        pipeline.setExpectsVideo(usesHighPerformance)
        pipeline.setSchedulesPresentation(
            effectiveNetwork.schedulesPresentation,
            quality: effectiveNetwork.quality,
            lowLatency: effectiveNetwork.isLocalGaming
        )
        let configuration = SessionConfiguration(
            address: activeAddress,
            remoteProtocol: route.remoteProtocol,
            platform: route.knownPlatform,
            trustedFingerprint: trustedFingerprint,
            allowsUnverifiedLogin: allowsUnverifiedLogin,
            keyboardLayout: WindowsKeyboardLayout.current,
            clientName: route.remoteProtocol == .rdp || credentials.username.isEmpty ? Self.deviceName : credentials.username,
            credentials: credentials,
            quality: quality,
            startsInObserveMode: mode == .observe,
            sharesClipboard: clipboardSharing,
            receivesAudio: receivesAudio,
            sendsAudio: sendsAudio,
            updateRate: screenRefreshRate,
            awaitsVirtualDisplay: wantsVirtualDisplay,
            networkConfiguration: offerNetworkConfiguration(for: effectiveNetwork),
            keepsAlive: keepsAlive,
            disablesUDP: disablesUDP,
            cacheName: computerID?.uuidString ?? ""
        )
        let sessionGeneration = pipeline.advanceSessionGeneration()
        let sink = SessionEventSink(controller: self, pipeline: pipeline, sessionGeneration: sessionGeneration)
        let session = Demo.current?.makeSession(self, sink) ?? LibsharingRemoteSession(configuration: configuration, delegate: sink)
        sink.session = session
        if sceneInBackground {
            sink.setSceneInBackground(true)
        }
        self.waitingForNetworkPath = false
        self.reconnectBackoffActive = false
        self.keepsAlive = keepsAlive
        self.session = session
        self.sink = sink
        updateRemoteWakefulness()
        virtualDisplayRequests.reset(widthMultiple: session.displayWidthMultiple, sizedByConnection: route.remoteProtocol == .rdp) {
            [weak self, weak session] mode in
            guard let self else { return }
            session?.setVirtualDisplay(
                mode, largestSide: VirtualDisplayMode.largestSide(onScreen: screenSize, screenScale: displayScale))
        }
        restoresDisplay = chosenDisplay != nil
        awaitsResolutionChange = false
        pipeline.holdPicture()
        if case .reconnecting = phase {} else {
            phase = .connecting
        }
        // ScreenSharing configures virtual displays before SetEncodings (ScreenSharing 776.27, macOS 27.0.1 26A434,
        // UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50, -[SSSession stConfigureSession] 0x1cc060514..0x1cc060590).
        if hdrEnabled {
            session.setHDR(true)
        }
        awaitsVirtualDisplay = wantsVirtualDisplay
        virtualDisplayRequests.open()
        requestVirtualDisplay()
        if usesHighPerformance {
            session.startHighPerformanceWithConnection()
        }
        session.connect()
    }

    private static func normalizedAddressKey(_ address: ComputerAddress) -> String {
        var host = address.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        return "\(formattedHost):\(address.port)"
    }

    private func invalidateRemoteClipboardSyncState(resetAutoSyncSkip: Bool = false) {
        clipboardTicket &+= 1
        lastConfirmedClipboardTicket = clipboardTicket
        syncedClipboardChangeCount = nil
        lastRemoteClipboard = nil
        lastRemoteClipboardFingerprint = nil
        if resetAutoSyncSkip {
            skippedAutoSyncClipboardChangeCount = nil
        }
    }

    private func cancelPendingClipboardAndPasteState() {
        pasteDeferralTimeoutTask?.cancel()
        pasteDeferralTimeoutTask = nil
        activePasteID = nil
        pendingPasteID = nil
        deferredInputsAfterPaste.removeAll(keepingCapacity: true)
        inFlightClipboardChangeCount = nil
        inFlightClipboardTicket = 0
    }

    func abort() {
        cancelPendingClipboardAndPasteState()
        releaseAllKeys()
        isClosing = true
        isRecoveringReconnect = false
        waitingForNetworkPath = false
        reconnectBackoffActive = false
        if let observerID = pathObserverID {
            pathObserverID = nil
            NetworkPathMonitor.shared.removeObserver(observerID)
        }
        teardown()
        phase = .disconnected
        endBackgroundTask()
    }

    func close() {
        cancelPendingClipboardAndPasteState()
        releaseAllKeys()
        discardPendingPointerMove()
        let closingSession = session
        session = nil
        if let closingSession {
            inputDispatchQueue.async {
                closingSession.stop()
            }
        }
        abort()
        onClose()
    }

    func trustCertificate(_ fingerprint: String) {
        trustedFingerprint = fingerprint
        if let computerID {
            save { try $0.setTrustedFingerprint(fingerprint, for: computerID) }
        }
        retry()
    }

    func allowUnverifiedLogin() {
        allowsUnverifiedLogin = true
        retry()
    }

    func retry() {
        waitingForNetworkPath = false
        reconnectBackoffActive = false
        teardown()
        reconnectAttempts = 0
        steppedDownToCoreDevice = false
        silentEndpoints.removeAll()
        lastSilentEndpointKey = nil
        isRecoveringReconnect = false
        if case .failed(let failure) = phase, failure.kind == .authenticationFailed {
            askForCredentials(username: credentials?.username ?? "", failure: failure)
            return
        }
        if let credentials {
            connect(with: credentials)
        } else {
            start()
        }
    }

    private func teardown() {
        captureThumbnail()
        assistCursorShown = false
        isScrollGliding = false
        reconnectTask?.cancel()
        reconnectTask = nil
        videoStabilityTask?.cancel()
        videoStabilityTask = nil
        cursorAssetsTask?.cancel()
        cursorAssetsTask = nil
        if cursorAssets == nil {
            cursorAssetsAttempted = false
        }
        probeTask?.cancel()
        probeTask = nil
        connectBannerWindowTask?.cancel()
        connectBannerWindowTask = nil
        secureInputExitDebounceTask?.cancel()
        secureInputExitDebounceTask = nil
        cancelBiometricAuth()
        biometricStatusClearTask?.cancel()
        biometricStatusClearTask = nil
        stopDebugSampling()
        lastKnownRoundTripMilliseconds = nil
        connectedRecently = false
        lastDisplayLayoutTime = 0
        secureInputExitedAt = 0
        hasAutoAttemptedBiometricUnlock = false
        isUnlockBannerDismissed = false
        isConfirmingUnverifiedBiometricUnlock = false
        isRemoteScreenLocked = false
        hasKnownScreenLockState = false
        biometricUnlockStatusMessage = nil
        secureInput = false
        currentCursorKind = nil
        suppressRemotePointerUntil = 0
        lastCursorUpdateTime = 0
        #if os(iOS)
        pasteboardSyncTask?.cancel()
        pasteboardSyncTask = nil
        cancelAutoKeyboardPending()
        cancelStealthProbeReturn()
        lastTouchImagePoint = nil
        recentNativeTapTimes.removeAll()
        isAutoDismissingKeyboard = false
        #endif
        restartsHighPerformanceOnReturn = false
        microphoneFormat = nil
        updateMicrophone()
        sink?.detach()
        pipeline.advanceSessionGeneration()
        clipboardWriteGuard.withLock { $0.sessionGeneration &+= 1 }
        invalidateRemoteClipboardSyncState(resetAutoSyncSkip: true)
        cancelPendingClipboardAndPasteState()
        releaseAllKeys()
        discardPendingPointerMove()
        awaitsResolutionChange = false
        pipeline.holdPicture()
        let closingSession = session
        session = nil
        if let closingSession {
            inputDispatchQueue.async {
                closingSession.abort()
            }
        }
        sessionNetworkConfiguration = nil
        activeVideoBands = nil
        isProxyTunnel = false
        sink = nil
        virtualDisplayRequests.reset(sender: nil)
        awaitsVirtualDisplay = false
        holdsPointer = false
        remoteDragActive = false
        pointerButtons = []
        pointerModifiers = []
        nativeTouchIDs = []
        lastGamingTouchActivityTime = 0
        remotePointerVisible = true
        pipeline.setCursorPosition(pointerPosition, visible: true)
        dragID = nil
        dropTarget = nil
        remoteDragOffer = nil
        discardPendingDrops()
        abandonTransfers()
    }


    func sceneDidEnterBackground() {
        guard !sceneInBackground else { return }
        sceneInBackground = true
        activeWhenBackgrounded = phase.isActive
        captureThumbnail()
        releaseAllKeys()
        stopScrollMomentum()
        updateMicrophone()
        sink?.setSceneInBackground(true)
        updateRemoteWakefulness()
        cancelBiometricAuth()
        stopDebugSampling()
        #if os(iOS)
        pasteboardSyncTask?.cancel()
        pasteboardSyncTask = nil
        cancelAutoKeyboardPending()
        cancelStealthProbeReturn()
        screen?.backgroundStateDidChange()
        #endif
        if phase == .connected {
            beginBackgroundTask()
        }
        closeIfSuspending()
    }

    func sceneDidBecomeActive() {
        BiometricUnlock.refreshCapabilities()
        refreshUnlockPasswordState()
        guard sceneInBackground else {
            sendChangedClipboard()
            if phase == .connected {
                maybeScheduleAutoBiometricUnlock()
            }
            return
        }
        sceneInBackground = false
        endBackgroundTask()
        sink?.setSceneInBackground(false)
        updateDebugSampling()
        updateRemoteWakefulness()
        updateMicrophone()
        #if os(iOS)
        screen?.backgroundStateDidChange()
        #endif
        let wasActive = activeWhenBackgrounded
        activeWhenBackgrounded = false
        let restartsHighPerformance = restartsHighPerformanceOnReturn
        restartsHighPerformanceOnReturn = false
        if phase == .connected {
            if isVideo {
                session?.requestKeyframe()
            } else {
                session?.requestRefresh()
            }
            sendChangedClipboard()
            maybeScheduleAutoBiometricUnlock()
            if restartsHighPerformance {
                restartHighPerformance()
            }
        } else if reconnectsOnReturn || wasActive && brokeInBackground {
            reconnectNow()
        }
    }

    func setScreenVisible(_ visible: Bool) {
        guard screenVisible != visible else { return }
        screenVisible = visible
        updateRemoteWakefulness()
        if !visible {
            cancelBiometricAuth()
        } else if phase == .connected && !sceneInBackground {
            maybeScheduleAutoBiometricUnlock()
        }
    }

    private func updateRemoteWakefulness() {
        session?.setKeepsAwake(keepsAlive || !sceneInBackground && screenVisible && !localScreensAsleep)
    }

    private func beginBackgroundTask() {
        #if os(iOS)
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Screen Sharing session") { [self] in
            endBackgroundTask()
            closeIfSuspending()
        }
        #endif
    }

    private func endBackgroundTask() {
        #if os(iOS)
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
        #endif
    }

    fileprivate func closeIfSuspending() {
        #if os(iOS)
        guard sceneInBackground, phase.isActive, !reconnectsOnReturn, backgroundTask == .invalid,
            transferTask?.isRunning != true, sink?.keepsAppRunning != true
        else { return }
        reconnectsOnReturn = true
        teardown()
        phase = .reconnecting(attempt: 1)
        #endif
    }

    private var brokeInBackground: Bool {
        guard hasConnected, credentials != nil else { return false }
        switch phase {
        case .reconnecting:
            return reconnectAttempts > 0 || waitingForNetworkPath
        case .failed(let failure):
            return failure.kind == .connectionLost || failure.kind == .unreachable || failure.kind == .hostNotFound
        default:
            return false
        }
    }

    #if os(macOS)
    private func handleSystemDidWake() {
        localScreensAsleep = false
        updateRemoteWakefulness()
        guard !isClosing else { return }
        if phase == .connected {
            Diagnostics.record(category: "session", event: "system_did_wake", fields: [
                "isVideo": isVideo ? "true" : "false",
            ])
            if isVideo {
                session?.requestKeyframe()
            } else {
                session?.requestRefresh()
            }
            sendChangedClipboard()
        } else if hasConnected, credentials != nil, case .reconnecting = phase {
            reconnectNow()
        }
    }
    #endif

    private func handleNetworkPathChange(_ snapshot: NetworkPathSnapshot, previous: NetworkPathSnapshot?) {
        guard !isClosing else { return }
        if !snapshot.isSatisfied {
            if case .reconnecting = phase, reconnectBackoffActive || waitingForNetworkPath {
                reconnectTask?.cancel()
                reconnectTask = nil
                reconnectBackoffActive = false
                waitingForNetworkPath = true
            }
            return
        }
        guard waitingForNetworkPath || (reconnectBackoffActive && previous != nil) else { return }
        guard !sceneInBackground, hasConnected, credentials != nil else { return }
        resumeReconnectFromNetworkPath()
    }

    private func resumeReconnectFromNetworkPath() {
        guard let credentials else { return }
        reconnectsOnReturn = false
        waitingForNetworkPath = false
        reconnectBackoffActive = false
        reconnectTask?.cancel()
        reconnectTask = nil
        let attempt = max(reconnectAttempts, 1)
        releaseAllKeys()
        teardown()
        phase = .reconnecting(attempt: attempt)
        connect(with: credentials)
    }

    private func reconnectNow() {
        guard let credentials else { return }
        reconnectsOnReturn = false
        waitingForNetworkPath = false
        reconnectBackoffActive = false
        releaseAllKeys()
        teardown()
        reconnectAttempts = 0
        steppedDownToCoreDevice = false
        silentEndpoints.removeAll()
        lastSilentEndpointKey = nil
        phase = .reconnecting(attempt: 1)
        connect(with: credentials)
    }

    private func scheduleReconnect(with credentials: SessionCredentials) {
        if !NetworkPathMonitor.shared.isSatisfied {
            releaseAllKeys()
            teardown()
            reconnectBackoffActive = false
            waitingForNetworkPath = true
            phase = .reconnecting(attempt: max(reconnectAttempts, 1))
            return
        }
        waitingForNetworkPath = false
        reconnectAttempts += 1
        let attempt = reconnectAttempts
        releaseAllKeys()
        teardown()
        phase = .reconnecting(attempt: attempt)
        reconnectTask?.cancel()
        reconnectBackoffActive = true
        let baseDelay = TimeInterval(min(1 << (attempt - 1), 8))
        let needsVNCCooldown = route.remoteProtocol != .rdp || usesHighPerformance
        let delay = needsVNCCooldown ? max(1.5, baseDelay) : baseDelay
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(seconds: delay)
            guard let self, !Task.isCancelled, case .reconnecting = self.phase else { return }
            self.reconnectBackoffActive = false
            if !NetworkPathMonitor.shared.isSatisfied {
                self.waitingForNetworkPath = true
                return
            }
            self.connect(with: credentials)
            self.phase = .reconnecting(attempt: attempt)
        }
    }

    private func restartHighPerformance() {
        guard usesHighPerformance, phase == .connected, !isVideo else { return }
        highPerformanceStartPending = true
        startHighPerformanceIfDisplayReady()
    }


    private static let reconnectLimit = 6

    fileprivate func handle(phase newPhase: SessionPhase) {
        var newPhase = newPhase
        var inReconnectingPhase = false
        if case .reconnecting = phase { inReconnectingPhase = true }
        let reconnecting = inReconnectingPhase || isRecoveringReconnect
        if inReconnectingPhase, newPhase == .connecting || newPhase == .authenticating { return }
        if case .failed(let failure) = newPhase {
            let unreachable = failure.kind == .unreachable || failure.kind == .hostNotFound
            let retryable = failure.kind == .connectionLost || (reconnecting && unreachable)
            if retryable, hasConnected, reconnectAttempts < Self.reconnectLimit, let credentials {
                scheduleReconnect(with: credentials)
                return
            }
            if reconnecting, unreachable {
                newPhase = .failed(SessionFailure(.connectionLost, message: failure.message))
            }
        }
        if newPhase == .connected, prepareCursorAssets() { return }
        phase = newPhase
        switch newPhase {
        case .connected:
            if !usesHighPerformance || !capabilities.contains(.highPerformance) {
                reconnectAttempts = 0
            }
            if !hasConnected || passwordUpdate.isPending {
                hasConnected = true
                recordConnection()
            }
            if !info.fingerprint.isEmpty, info.fingerprint != trustedFingerprint {
                if let computerID {
                    save { try $0.setTrustedFingerprint(info.fingerprint, for: computerID) }
                }
                trustedFingerprint = info.fingerprint
            }
            pipeline.setExpectsVideo(usesHighPerformance)
            let sendsClipboard = sendChangedClipboard { [weak self] sent in
                guard let self, !sent else { return }
                session?.setClipboardSharing(clipboardSharing)
            }
            if !sendsClipboard {
                session?.setClipboardSharing(clipboardSharing)
            }
            refreshUnlockPasswordState()
            startConnectLockScreenWindow()
            updateDebugSampling()
            if hdrEnabled {
                session?.setHDR(true)
            }
            let offersVirtualDisplay = capabilities.contains(.virtualDisplay)
            virtualDisplayRequests.connectionDidOpen(offersVirtualDisplay: offersVirtualDisplay)
            if !offersVirtualDisplay {
                awaitsVirtualDisplay = false
            }
            requestVirtualDisplay()
            startHighPerformanceIfDisplayReady()
            closeIfSuspending()
        case .failed(let failure):
            releaseAllKeys()
            if failure.kind == .authenticationFailed {
                switch credentials {
                case .account?, .vncPassword?: retry()
                default: break
                }
            }
        case .disconnected:
            releaseAllKeys()
        default:
            break
        }
    }

    private func prepareCursorAssets() -> Bool {
        guard AppSettings.shared.cursorStyle == .remote, info.dialect == .apple, let session else { return false }
        if let cursorAssets {
            session.setCursorAssets(cursorAssets)
            return false
        }
        guard !cursorAssetsAttempted, capabilities.contains(.fileTransfer), mode.controls else { return false }
        cursorAssetsAttempted = true
        phase = .preparingCursors
        cursorAssetsTask?.cancel()
        cursorAssetsTask = Task.detached(priority: .userInitiated) { [weak self] in
            let assets = try? MacCursorAssets(session: session)
            guard !Task.isCancelled else { return }
            await self?.cursorAssetsPrepared(assets, for: session)
        }
        return true
    }

    private func cursorAssetsPrepared(_ assets: MacCursorAssets?, for targetSession: any RemoteSession) {
        cursorAssetsTask = nil
        guard let currentSession = session, (currentSession as AnyObject) === (targetSession as AnyObject) else {
            if cursorAssets == nil {
                cursorAssetsAttempted = false
            }
            return
        }
        cursorAssets = assets
        if phase == .preparingCursors {
            handle(phase: .connected)
        } else if phase == .connected {
            _ = prepareCursorAssets()
        }
    }

    private func startHighPerformanceIfDisplayReady() {
        guard highPerformanceStartPending, usesHighPerformance, phase == .connected, virtualDisplayRequests.isIdle
        else { return }
        highPerformanceStartPending = false
        session?.startHighPerformance()
    }

    private func virtualDisplayDidSettle() {
        awaitsVirtualDisplay = false
        awaitsResolutionChange = false
        startHighPerformanceIfDisplayReady()
    }

    fileprivate func handle(videoFormat: VideoFormat) {
        activeVideoBands = videoFormat.bands
        guard var effective = sessionNetworkConfiguration, effective.quality == .localNetwork else { return }
        let runningSingleBand = videoFormat.bands <= 1
        if effective.lowLatencyGamingMode != runningSingleBand {
            effective.lowLatencyGamingMode = runningSingleBand
            sessionNetworkConfiguration = effective
            pipeline.updatePresentationProfile(quality: effective.quality, lowLatency: effective.isLocalGaming)
            var syncedOffer = effective
            syncedOffer.streamBandMode = runningSingleBand ? .singleBand : .multiBand
            session?.updateNetworkConfiguration(syncedOffer, restart: false)
        }
        let expectedHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if expectedHDR != hdrEnabled {
            hdrEnabled = expectedHDR
            session?.setHDR(expectedHDR)
        }
    }

    fileprivate func handle(screenWidth: Int, height: Int, video: Bool, resized: Bool) {
        virtualDisplayRequests.framebufferDidChange(width: screenWidth, height: height, resized: resized)
        if !video {
            activeVideoBands = nil
        }
        if isVideo != video {
            isVideo = video
            if !video {
                videoStabilityTask?.cancel()
                videoStabilityTask = nil
            } else if picture == .current {
                scheduleVideoStabilityResetIfNeeded()
            }
        }
    }

    private func scheduleVideoStabilityResetIfNeeded() {
        guard isVideo, picture == .current, reconnectAttempts > 0 || !silentEndpoints.isEmpty, videoStabilityTask == nil else { return }
        let targetSession = session
        videoStabilityTask = Task { [weak self] in
            try? await Task.sleep(seconds: 6)
            guard !Task.isCancelled, let self else { return }
            self.videoStabilityTask = nil
            guard self.phase == .connected,
                self.isVideo,
                self.picture == .current,
                !self.sceneInBackground,
                let current = self.session,
                let targetSession,
                (current as AnyObject) === (targetSession as AnyObject)
            else { return }
            self.reconnectAttempts = 0
            self.silentEndpoints.removeAll()
            self.lastSilentEndpointKey = nil
        }
    }

    private func handle(picture: ScreenPicture, width: Int, height: Int) {
        self.picture = picture
        if picture == .current {
            hasPicture = true
            if !usesHighPerformance || !capabilities.contains(.highPerformance) {
                reconnectAttempts = 0
            } else {
                scheduleVideoStabilityResetIfNeeded()
            }
        }
        let size = CGSize(width: width, height: height)
        guard size != imageSize else { return }
        imageSize = size
        if pointerPosition == .zero || pointerPosition.x >= size.width || pointerPosition.y >= size.height {
            pointerPosition = CGPoint(x: size.width / 2, y: size.height / 2)
            pipeline.setCursorPosition(pointerPosition, visible: remotePointerVisible)
        }
        screen?.imageSizeDidChange()
    }

    fileprivate func handle(displays: [RemoteDisplay], selection: DisplaySelection) {
        let clientInitiated = awaitsResolutionChange || !virtualDisplayRequests.isIdle
        if !clientInitiated {
            lastDisplayLayoutTime = CACurrentMediaTime()
        }
        self.displays = displays
        displaySelection = selection
        let screen = pipeline.screenSize
        virtualDisplayRequests.displaysDidChange(displays, framebufferWidth: screen.width, framebufferHeight: screen.height)
        if !clientInitiated && secureInput {
            maybeScheduleAutoBiometricUnlock()
        }
        guard restoresDisplay, let chosen = chosenDisplay else { return }
        restoresDisplay = false
        let available =
            switch chosen {
            case .all: displays.count > 1
            case .display(let id): displays.contains { $0.id == id && !$0.isVirtual }
            }
        if available, chosen != selection {
            displaySelection = chosen
            session?.selectDisplay(chosen)
        }
    }

    fileprivate func handle(mode: SessionMode) {
        self.mode = mode
        if mode == .observe {
            #if os(iOS)
            screen?.cancelActiveInput()
            #endif
            releaseAllKeys()
        } else {
            maybeScheduleAutoBiometricUnlock()
        }
        updateAssistCursor()
    }

    fileprivate func handle(info: SessionInfo) {
        self.info = info
        guard info.hasServerInfo, info.viaProxyTunnel != isProxyTunnel else { return }
        isProxyTunnel = info.viaProxyTunnel
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(for: activeAddress, viaProxyTunnel: isProxyTunnel)
        if steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
        }
        sessionNetworkConfiguration = effectiveNetwork
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming)
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            hdrEnabled = newHDR
            session?.setHDR(newHDR)
        }
    }

    fileprivate func handle(capabilities: SessionCapabilities) {
        let gained = capabilities.subtracting(self.capabilities)
        self.capabilities = capabilities
        if mode == .observe, !capabilities.contains(.observe) {
            mode = .control
        }
        if gained.contains(.virtualDisplay), phase == .connected {
            requestVirtualDisplay()
        }
    }

    fileprivate func handleVideoFailure(_ failure: MediaFailure) {
        videoStabilityTask?.cancel()
        videoStabilityTask = nil
        if usesHighPerformance, failure.kind == .silent || failure.kind == .network, sceneInBackground {
            restartsHighPerformanceOnReturn = true
            return
        }
        guard usesHighPerformance else { return }
        if hasConnected, !sceneInBackground, !isClosing,
            failure.kind == .silent || failure.kind == .network,
            reconnectAttempts < Self.reconnectLimit,
            let credentials
        {
            var steppedDown = false
            if failure.kind == .silent {
                let addressKey = Self.normalizedAddressKey(activeAddress)
                silentEndpoints.insert(addressKey)
                lastSilentEndpointKey = addressKey
                if sessionNetworkConfiguration?.quality == .internet,
                    sessionNetworkConfiguration?.internetHighDefinition == true,
                    !steppedDownToCoreDevice
                {
                    steppedDownToCoreDevice = true
                    steppedDown = true
                }
            }
            Diagnostics.record(category: "session", event: "media_roam_reconnect", fields: [
                "failureKind": "\(failure.kind)",
                "attempt": "\(reconnectAttempts + 1)",
                "steppedDownToCoreDevice": steppedDown ? "true" : "false",
                "networkQuality": sessionNetworkConfiguration?.quality.rawValue ?? "unknown",
            ])
            scheduleReconnect(with: credentials)
            return
        }
        failHighPerformance(failure)
    }

    private func failHighPerformance(_ failure: MediaFailure) {
        let started = picture != .none
        releaseAllKeys()
        teardown()
        phase = .failed(SessionFailure(.highPerformance(failure.kind, started: started), message: failure.message))
    }

    func drawingFailed(_ error: any Error) {
        credentialPrompt = nil
        releaseAllKeys()
        teardown()
        phase = .failed(SessionFailure(.drawingFailed, message: error.localizedDescription))
    }

    fileprivate func handle(clipboard content: ClipboardContent, fingerprint: Data) {
        guard !content.isEmpty else { return }
        if let lastFingerprint = lastRemoteClipboardFingerprint,
            lastFingerprint == fingerprint,
            clipboardWriteInFlightCount > 0 || ClipboardAccess.changeCount == syncedClipboardChangeCount
        {
            return
        }
        #if os(iOS)
        pasteboardSyncTask?.cancel()
        pasteboardSyncTask = nil
        #endif
        clipboardTicket &+= 1
        lastConfirmedClipboardTicket = clipboardTicket
        inFlightClipboardChangeCount = nil
        inFlightClipboardTicket = 0
        skippedAutoSyncClipboardChangeCount = nil
        lastRemoteClipboard = content
        lastRemoteClipboardFingerprint = fingerprint
        clipboardWriteInFlightCount += 1
        let expectedLocalChangeCount = ClipboardAccess.changeCount
        let (expectedSessionGeneration, writeGeneration) = clipboardWriteGuard.withLock { state -> (UInt64, UInt64) in
            state.writeGeneration &+= 1
            return (state.sessionGeneration, state.writeGeneration)
        }
        let writeGuard = clipboardWriteGuard
        Diagnostics.record(category: "clipboard", event: "received", fields: Self.clipboardDiagnosticFields(content))
        clipboardQueue.async { [weak self] in
            let isStillValid: () -> Bool = { [weak self] in
                guard self != nil else { return false }
                let guardMatches = writeGuard.withLock { state in
                    state.sessionGeneration == expectedSessionGeneration
                        && state.writeGeneration == writeGeneration
                }
                return guardMatches && ClipboardAccess.changeCount == expectedLocalChangeCount
            }
            guard isStillValid(),
                let writtenChangeCount = ClipboardAccess.writeClipboard(content, shouldCommit: isStillValid)
            else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.clipboardWriteInFlightCount = max(0, self.clipboardWriteInFlightCount - 1)
                }
                return
            }
            Task { @MainActor [weak self] in
                ClipboardAccess.shared.noteOwnWrite(changeCount: writtenChangeCount)
                guard let self else { return }
                let stillCurrent = self.clipboardWriteGuard.withLock { state in
                    state.sessionGeneration == expectedSessionGeneration
                        && state.writeGeneration == writeGeneration
                }
                if stillCurrent {
                    self.syncedClipboardChangeCount = writtenChangeCount
                }
                self.clipboardWriteInFlightCount = max(0, self.clipboardWriteInFlightCount - 1)
            }
        }
    }

    fileprivate func handle(cursorKind kind: StandardCursor?) {
        currentCursorKind = kind
        lastCursorUpdateTime = CACurrentMediaTime()
        #if os(iOS)
        if kind?.isTextInput != true {
            autoKeyboardIBeamConfirmTask?.cancel()
            autoKeyboardIBeamConfirmTask = nil
        }
        guard let pending = autoKeyboardPendingAction else { return }
        let pendingName: String
        switch pending {
        case .show: pendingName = "show"
        case .maybeHide: pendingName = "maybeHide"
        }
        Diagnostics.record(category: "cursor", event: "probe_reply", fields: [
            "kind": kind?.diagnosticName ?? "nil",
            "pending": pendingName,
        ])
        switch pending {
        case .show(let tapPoint, let tapTime):
            if kind?.isTextInput == true {
                let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
                Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                    "mode": touchesNatively ? "native" : "trackpad",
                    "trigger": "cursor_update",
                    "cursorKind": kind?.diagnosticName ?? "nil",
                    "latencyMs": "\(latencyMs)",
                ])
                triggerAutoKeyboardIfAllowed(at: tapPoint)
            }
        case .maybeHide(_, let tapTime):
            if kind?.isNonTextPointer == true,
                !secureInput,
                AppSettings.shared.autoShowKeyboard,
                AppSettings.shared.autoHideKeyboard,
                !usesHardwareKeyboard,
                CACurrentMediaTime() >= stealthProbeIgnoreHideUntil
            {
                let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
                Diagnostics.record(category: "keyboard", event: "auto_hide", fields: [
                    "mode": touchesNatively ? "native" : "trackpad",
                    "cursorKind": kind?.diagnosticName ?? "nil",
                    "latencyMs": "\(latencyMs)",
                ])
                setKeyboardVisible(false, automatic: true)
            } else if kind?.isTextInput == true {
                cancelAutoKeyboardPending()
            }
        }
        #endif
    }

    fileprivate func handle(cursorMovedTo point: CGPoint) {
        if isControlling, CACurrentMediaTime() - lastPointerMoveTime < 0.3 { return }
        pointerPosition = point
        if touchesNatively, CACurrentMediaTime() < suppressRemotePointerUntil {
            remotePointerVisible = false
            pipeline.setCursorPosition(pointerPosition, visible: false, redraw: false)
            return
        }
        updateCursorAfterMotion()
    }

    fileprivate func handle(keyboardSource source: String?, secureInput: Bool) {
        let current = keyboardSourceID
        if let current, let source, source != current {
            previousKeyboardSource = current
        }
        keyboardSourceID = source
        let wasSecureInput = self.secureInput
        self.secureInput = secureInput
        if secureInput {
            let now = CACurrentMediaTime()
            let wasFlicker = secureInputExitDebounceTask != nil || (secureInputExitedAt > 0 && now - secureInputExitedAt < 0.15)
            secureInputExitDebounceTask?.cancel()
            secureInputExitDebounceTask = nil
            if !wasSecureInput {
                if secureInputExitedAt > 0, now - secureInputExitedAt >= 2.0 {
                    hasAutoAttemptedBiometricUnlock = false
                }
                secureInputExitedAt = 0
                if !wasFlicker {
                    isUnlockBannerDismissed = false
                }
                Diagnostics.record(category: "biometric", event: "secure_input_entered", fields: [
                    "connectedRecently": connectedRecently ? "true" : "false",
                    "screenLocked": isRemoteScreenLocked ? "true" : "false",
                    "likelyLockScreen": isLikelyLockScreen ? "true" : "false",
                    "hasSavedUnlock": hasUnlockPassword ? "true" : "false",
                ])
            }
            maybeScheduleAutoBiometricUnlock()
        } else {
            let now = CACurrentMediaTime()
            if wasSecureInput {
                secureInputExitedAt = now
                // Immediately invalidate any in-flight biometric auth so an auth cannot carry
                // across a secureInput exit into a different input target.
                autoBiometricUnlockTask?.cancel()
                autoBiometricUnlockTask = nil
                if isUnlockingWithBiometrics, !biometricAuthAllowsUnverified {
                    cancelBiometricAuth()
                    setBiometricStatus(String(localized: "Lock screen closed before unlock completed."))
                }
                if biometricUnlockStatusMessage == nil {
                    clearBiometricStatus()
                }
                Diagnostics.record(category: "biometric", event: "secure_input_exited")
                // Debounce banner dismissal reset and connectedRecently clearing across brief loginwindow flickers.
                secureInputExitDebounceTask?.cancel()
                secureInputExitDebounceTask = Task { [weak self] in
                    try? await Task.sleep(seconds: 0.15)
                    guard !Task.isCancelled, let self else { return }
                    self.secureInputExitDebounceTask = nil
                    guard !self.secureInput else { return }
                    if self.connectedRecently && !self.isRemoteScreenLocked {
                        self.connectedRecently = false
                        self.connectBannerWindowTask?.cancel()
                        self.connectBannerWindowTask = nil
                    }
                    self.isUnlockBannerDismissed = false
                }
            } else {
                if secureInputExitDebounceTask == nil, connectedRecently && !isRemoteScreenLocked {
                    connectedRecently = false
                    connectBannerWindowTask?.cancel()
                    connectBannerWindowTask = nil
                }
                if secureInputExitedAt == 0 {
                    secureInputExitedAt = now
                }
            }
        }
        #if os(iOS)
        if secureInput, !wasSecureInput, case .show(let tapPoint, let tapTime) = autoKeyboardPendingAction,
            !showsBiometricUnlockBanner, !isUnlockingWithBiometrics
        {
            let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
            Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                "mode": touchesNatively ? "native" : "trackpad",
                "trigger": "secure_input_update",
                "latencyMs": "\(latencyMs)",
            ])
            triggerAutoKeyboardIfAllowed(at: tapPoint)
        }
        #endif
        rememberKeyboardSource(source)
        guard let source, let request = keyboardSourceRequest else { return }
        switch request.step {
        case .toggling where source == request.id:
            advanceKeyboardSource(request.id, to: nil)
        case .toggling where source != current:
            advanceKeyboardSource(request.id, to: .selecting)
        case .selecting where source == request.id:
            advanceKeyboardSource(request.id, to: .leaving)
        case .leaving where source != request.id:
            advanceKeyboardSource(request.id, to: .returning)
        case .returning where source == request.id:
            advanceKeyboardSource(request.id, to: nil)
        default:
            break
        }
    }

    fileprivate func handle(screenLocked locked: Bool) {
        let wasLocked = isRemoteScreenLocked
        hasKnownScreenLockState = true
        isRemoteScreenLocked = locked
        if locked != wasLocked {
            Diagnostics.record(category: "biometric", event: "screen_lock_changed", fields: [
                "locked": locked ? "true" : "false",
                "secureInput": secureInput ? "true" : "false",
            ])
        }
        if locked {
            if !wasLocked {
                isUnlockBannerDismissed = false
            }
            maybeScheduleAutoBiometricUnlock()
        } else if wasLocked {
            isUnlockBannerDismissed = false
            if isUnlockingWithBiometrics, !biometricAuthAllowsUnverified {
                cancelBiometricAuth()
            } else {
                autoBiometricUnlockTask?.cancel()
                autoBiometricUnlockTask = nil
            }
            clearBiometricStatus()
        }
    }

    fileprivate func handle(event: SessionEvent) {
        switch event {
        case .bell:
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            #else
            NSSound.beep()
            #endif
        case .pointerVisible(let visible):
            if visible, touchesNatively, CACurrentMediaTime() < suppressRemotePointerUntil {
                remotePointerVisible = false
                pipeline.setCursorPosition(pointerPosition, visible: false)
                return
            }
            remotePointerVisible = visible
            pipeline.setCursorPosition(pointerPosition, visible: visible)
        case .clipboardUnreadable(let message):
            alert = AlertState(String(localized: "Clipboard Sync Failed"), errorMessage: message)
        case .clipboardNotRestored(let message):
            guard !reportedClipboardNotRestored else { return }
            reportedClipboardNotRestored = true
            alert = AlertState(String(localized: "Clipboard Sync Failed"), errorMessage: message)
        }
    }


    private static var deviceName: String {
        #if os(iOS)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? ""
        #endif
    }

    private func uploadFile(_ url: URL, to remoteFolder: String, temporary: Bool) {
        guard let session else {
            if temporary { Self.removeTemporaryFile(at: url) }
            alert = AlertState(title: String(localized: "File Transfer Failed"), message: String(localized: "Not connected."))
            return
        }
        let scoped = !temporary && url.startAccessingSecurityScopedResource()
        do {
            let id = try session.uploadFile(url, remoteFolder: remoteFolder)
            transfers.append(
                FileTransfer(
                    id: id, direction: .upload, name: url.lastPathComponent,
                    scopedURLs: scoped ? [url] : [], temporaryURLs: temporary ? [url] : []
                ))
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            if temporary { Self.removeTemporaryFile(at: url) }
            reportSendFailure(url.lastPathComponent, error: error)
        }
    }

    enum DropTarget {
        case desktop
        case pointer
    }

    private static let pendingDropTimeout: TimeInterval = 5

    private struct DropDelivery {
        var destination: String?
        var discards = false
        var waiting: [(url: URL, temporary: Bool)] = []
        var loading: Int
        var expirationTask: Task<Void, Never>?

        var isSettled: Bool { destination != nil || discards }
    }

    func dropEntered(names: [String]) {
        guard canTransferFiles else { return }
        if capabilities.contains(.dragToRemote), isControlling, let session {
            flushPendingInput()
            if let id = try? session.startDrop(names: names) {
                dragID = id
                dropTarget = .pointer
                return
            }
        }
        dropTarget = .desktop
    }

    func dropMoved(to point: CGPoint) {
        guard dragID != nil else { return }
        movePointer(to: point)
        if !pointerButtons.contains(.primary) {
            press(.primary)
        }
    }

    func dropExited() {
        dropTarget = nil
        guard let dragID else { return }
        self.dragID = nil
        dispatchInput { session in
            session.cancelDrag(dragID)
        }
        release(.primary)
    }

    private func endDrop(loading: Int) -> Int64? {
        dropTarget = nil
        guard let id = dragID else { return nil }
        dragID = nil
        release(.primary)
        // The Mac sends no destination when the window under the pointer refuses the drop, as
        // Finder's search results such as Recents do.
        discardPendingDrops()
        let expirationTask = Task { [weak self] in
            try? await Task.sleep(seconds: Self.pendingDropTimeout)
            guard !Task.isCancelled else { return }
            self?.discardPendingDrop(id: id)
        }
        drops[id] = DropDelivery(loading: loading, expirationTask: expirationTask)
        return id
    }

    func drop(files: [URL], loading count: Int) -> @MainActor (URL?, String, (any Error)?) -> Void {
        let id = endDrop(loading: files.count + count)
        for url in files {
            droppedFileLoaded(url, temporary: false, name: url.lastPathComponent, error: nil, dragID: id)
        }
        return { [weak self] url, name, error in
            guard let self else {
                if let url { Self.removeTemporaryFile(at: url) }
                return
            }
            self.droppedFileLoaded(url, temporary: true, name: name, error: error, dragID: id)
        }
    }

    func drop(_ providers: [NSItemProvider]) {
        let loaded = drop(files: [], loading: providers.count)
        let batchFolder = AppDirectory.caches.appendingPathComponent("Drops", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        for provider in providers {
            let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .item) == true } ?? UTType.item.identifier
            let suggestedName = provider.suggestedName
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                guard let url else {
                    Task { @MainActor in loaded(nil, suggestedName ?? String(localized: "Item"), error) }
                    return
                }
                let itemFolder = batchFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
                let destination = itemFolder.appendingPathComponent(
                    suggestedName.map { name in
                        url.pathExtension.isEmpty || name.hasSuffix(url.pathExtension) ? name : "\(name).\(url.pathExtension)"
                    } ?? url.lastPathComponent)
                var copyError: (any Error)?
                do {
                    try FileManager.default.createDirectory(at: itemFolder, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: destination)
                } catch {
                    Self.removeTemporaryFile(at: itemFolder)
                    copyError = error
                }
                Task { @MainActor in
                    loaded(copyError == nil ? destination : nil, destination.lastPathComponent, copyError)
                }
            }
        }
    }

    private func droppedFileLoaded(_ url: URL?, temporary: Bool, name: String, error: (any Error)?, dragID: Int64?) {
        guard let dragID, var delivery = drops[dragID] else {
            if let url {
                uploadFile(url, to: "~/Desktop", temporary: temporary)
            } else {
                reportSendFailure(name, error: error)
            }
            return
        }
        delivery.loading -= 1
        if let url {
            if delivery.discards {
                if temporary { Self.removeTemporaryFile(at: url) }
            } else if let destination = delivery.destination {
                uploadFile(url, to: destination, temporary: temporary)
            } else {
                delivery.waiting.append((url, temporary))
            }
        } else if !delivery.discards {
            reportSendFailure(name, error: error)
        }
        drops[dragID] = delivery.loading == 0 && delivery.isSettled ? nil : delivery
    }

    func handleDropDestination(id: Int64, path: String) {
        guard var delivery = drops[id], !delivery.isSettled else { return }
        delivery.expirationTask?.cancel()
        delivery.expirationTask = nil
        delivery.destination = path
        for file in delivery.waiting {
            uploadFile(file.url, to: path, temporary: file.temporary)
        }
        delivery.waiting = []
        drops[id] = delivery.loading == 0 ? nil : delivery
    }

    private func discardPendingDrop(id: Int64) {
        guard var delivery = drops[id], !delivery.isSettled else { return }
        delivery.expirationTask?.cancel()
        delivery.expirationTask = nil
        delivery.discards = true
        for file in delivery.waiting where file.temporary {
            Self.removeTemporaryFile(at: file.url)
        }
        delivery.waiting = []
        drops[id] = delivery.loading == 0 ? nil : delivery
    }

    private func discardPendingDrops() {
        for id in Array(drops.keys) {
            discardPendingDrop(id: id)
        }
    }

    nonisolated private static func removeTemporaryFile(at url: URL) {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: url)
        let dropsRoot = AppDirectory.caches.appendingPathComponent("Drops", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let dropsRootPath = dropsRoot.path.hasSuffix("/") ? dropsRoot.path : dropsRoot.path + "/"
        var directory = url.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent()
        while directory.path.hasPrefix(dropsRootPath) {
            guard let contents = try? fileManager.contentsOfDirectory(atPath: directory.path), contents.isEmpty else {
                break
            }
            try? fileManager.removeItem(at: directory)
            directory.deleteLastPathComponent()
        }
    }

    private struct PromisedFile {
        let folder: URL
        let progress: Progress
        let completion: (Result<URL, any Error>) -> Void
    }

    func downloadFile(_ remotePath: String, into folder: URL, progress: Progress, completion: @escaping (Result<URL, any Error>) -> Void) {
        let name = (remotePath as NSString).lastPathComponent
        guard let session else {
            alert = AlertState(title: String(localized: "File Transfer Failed"), message: String(localized: "Not connected."))
            completion(.failure(CocoaError(.fileWriteUnknown)))
            return
        }
        let id: Int64
        do {
            id = try session.downloadFile(remotePath, localFolder: folder)
        } catch {
            alert = AlertState(String(localized: "File Transfer Failed"), item: name, error: error)
            completion(.failure(CocoaError(.fileWriteUnknown)))
            return
        }
        transfers.append(FileTransfer(id: id, direction: .download, name: name))
        progress.cancellationHandler = { [weak self] in
            Task { @MainActor in self?.session?.cancelTransfer(id) }
        }
        promisedFiles[id] = PromisedFile(folder: folder, progress: progress, completion: completion)
    }

    fileprivate func handleRemoteDrag(_ items: [RemoteDragItem], image: Data?) {
        remoteDragActive = !items.isEmpty
        // ScreensharingAgent ends a canceled remote drag with an empty 0x20 event, and sends nothing else for
        // the cancel request (ScreensharingAgent 756.36.5.2, macOS 27.0.1 26A434,
        // UUID DA1CD9BA-97A1-3758-B425-00FA34B428A3, sub_100012544 0x100012644..0x10001266c,
        // sub_100022378 0x100022434..0x100022448).
        if !remoteDragActive, holdsPointer {
            holdsPointer = false
            if isControlling { sendPointer(at: pointerPosition, buttons: pointerButtons) }
        }
        guard remoteDragActive, capabilities.contains(.dragFromRemote), isControlling, pointerButtons.contains(.primary) else {
            remoteDragOffer = nil
            return
        }
        let icon = image.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        remoteDragOffer = RemoteDragOffer(items: items, image: icon)
    }

    func takeRemoteDrag() -> RemoteDragOffer? {
        guard let offer = remoteDragOffer, isControlling else { return nil }
        remoteDragOffer = nil
        return offer
    }

    // ScreensharingAgent cancels the Mac's drag by activating Finder and then posting Escape
    // (ScreensharingAgent 756.36.5.2, macOS 27.0.1 26A434, UUID DA1CD9BA-97A1-3758-B425-00FA34B428A3,
    // sub_100022890 0x100022924..0x100022b94); a button released before that drops the items where the pointer is.
    func cancelRemoteDrag() {
        guard remoteDragActive, let session else {
            release(.primary)
            return
        }
        holdsPointer = true
        do {
            try session.cancelRemoteDrag()
        } catch {
            holdsPointer = false
            alert = AlertState(String(localized: "Drag Failed"), error: error)
        }
        release(.primary)
    }

    private func abandonTransfers() {
        let interruption = FileTransferError(.connection)
        var abandoned: [FileTransfer] = []
        for index in transfers.indices where transfers[index].isActive {
            transfers[index].state = .failed(interruption)
            transfers[index].scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            transfers[index].scopedURLs = []
            transfers[index].temporaryURLs.forEach { Self.removeTemporaryFile(at: $0) }
            transfers[index].temporaryURLs = []
            abandoned.append(transfers[index])
        }
        for promised in promisedFiles.values {
            promised.completion(.failure(interruption))
        }
        promisedFiles = [:]
        guard !isClosing, let transfer = abandoned.first else { return }
        alert = AlertState(
            title: String(localized: "File Transfer Failed"),
            message: abandoned.count == 1
                ? String(localized: "The connection was interrupted before “\(transfer.name)” finished.")
                : String(localized: "The connection was interrupted before these files finished:") + "\n" + abandoned.map(\.name).joined(separator: "\n"))
    }

    private func updateTransferTask() {
        #if os(iOS)
        let running = transfers.filter(\.isActive)
        guard let current = running.first else {
            guard let transferTask else { return }
            transferTask.finish(success: transfers.allSatisfy { !transferTaskIDs.contains($0.id) || $0.state == .finished })
            self.transferTask = nil
            transferTaskIDs = []
            closeIfSuspending()
            return
        }
        let activity =
            current.direction == .upload
            ? String(localized: "Sending “\(current.name)”") : String(localized: "Receiving “\(current.name)”")
        if let transferTask {
            transferTask.update(title: activity, subtitle: title)
        } else {
            let task = ContinuedTask(kind: "transfer")
            task.onExpire = { [weak self] in
                guard let self else { return }
                for transfer in self.transfers where transfer.isActive {
                    self.session?.cancelTransfer(transfer.id)
                }
            }
            task.submit(title: activity, subtitle: title)
            transferTask = task
        }
        transferTaskIDs.formUnion(running.map(\.id))
        let batch = transfers.filter { transferTaskIDs.contains($0.id) }
        transferTask?.setProgress(completed: batch.reduce(0) { $0 + $1.transferred }, total: batch.reduce(0) { $0 + $1.total })
        #endif
    }

    private func update(_ id: Int64, _ body: (inout FileTransfer) -> Void) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        body(&transfers[index])
    }

    fileprivate func handleTransferProgress(id: Int64, transferred: Int64, total: Int64) {
        if let progress = promisedFiles[id]?.progress {
            progress.totalUnitCount = total
            progress.completedUnitCount = transferred
        }
        update(id) { transfer in
            transfer.transferred = transferred
            transfer.total = total
        }
    }

    fileprivate func handleTransferFinished(id: Int64, name: String?, error: FileTransferError?) {
        update(id) { transfer in
            if let name, !name.isEmpty { transfer.name = name }
            switch error {
            case nil:
                transfer.state = .finished
                transfer.transferred = max(transfer.transferred, transfer.total)
            case let error? where error.kind == .cancelled:
                transfer.state = .cancelled
            case let error?:
                transfer.state = .failed(error)
            }
            transfer.scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            transfer.scopedURLs = []
            transfer.temporaryURLs.forEach { Self.removeTemporaryFile(at: $0) }
            transfer.temporaryURLs = []
        }
        if let promised = promisedFiles.removeValue(forKey: id) {
            if let error {
                promised.completion(.failure(error))
            } else if let name, !name.isEmpty {
                promised.completion(.success(promised.folder.appendingPathComponent(name)))
            } else {
                promised.completion(.failure(CocoaError(.fileNoSuchFile)))
            }
        }
        guard let transfer = transfers.first(where: { $0.id == id }) else { return }
        if case .failed(let error) = transfer.state {
            alert = AlertState(String(localized: "File Transfer Failed"), item: transfer.name, error: error)
        }
    }

    func answerSessionChoice(_ choice: SessionChoice) {
        guard case .choosingSession(let prompt) = phase else { return }
        if choice == .cancel {
            phase = .disconnected
        } else {
            phase = isRecoveringReconnect ? .reconnecting(attempt: max(reconnectAttempts, 1)) : .authenticating
        }
        session?.answerSessionChoice(prompt, choice: choice)
    }


    var isControlling: Bool { mode.controls && phase == .connected }
    var canTransferFiles: Bool { capabilities.contains(.fileTransfer) && phase == .connected }

    var loginName: String? {
        guard let username = credentials?.username, !username.isEmpty else { return nil }
        return username
    }

    func setMode(_ newMode: SessionMode) {
        guard newMode != mode else { return }
        if newMode == .observe {
            #if os(iOS)
            screen?.cancelActiveInput()
            #endif
            releaseAllKeys()
            flushPendingInput()
        }
        mode = newMode
        session?.setMode(newMode)
        updateAssistCursor()
        rememberState()
    }

    func selectDisplay(_ selection: DisplaySelection) {
        displaySelection = selection
        chosenDisplay = selection
        session?.selectDisplay(selection)
        rememberState()
    }

    func setQuality(_ newQuality: SessionQuality) {
        guard newQuality != quality else { return }
        quality = newQuality
        rememberState()
        session?.setQuality(newQuality)
    }

    private func offerNetworkConfiguration(for effectiveNetwork: NetworkConfiguration) -> NetworkConfiguration {
        if networkConfiguration.usesAutoProxyTunnelSingleBand(for: activeAddress),
            effectiveNetwork.quality == .localNetwork
        {
            return networkConfiguration.effectiveConfiguration(for: activeAddress, viaProxyTunnel: false)
        }
        return effectiveNetwork
    }

    var effectiveStreamBands: Int {
        activeVideoBands ?? (sessionNetworkConfiguration ?? networkConfiguration).bands
    }

    var offersStreamBandMode: Bool {
        usesHighPerformance && networkConfiguration.quality == .localNetwork
            && !networkConfiguration.isOffSubnetFallback(for: activeAddress)
    }

    var canSwitchStreamBandMode: Bool {
        offersStreamBandMode && capabilities.contains(.highPerformance)
    }

    func setStreamBandMode(_ mode: StreamBandMode) {
        guard networkConfiguration.quality == .localNetwork,
            !networkConfiguration.isOffSubnetFallback(for: activeAddress)
        else { return }
        streamBandMode = mode
        networkConfiguration.streamBandMode = mode
        if let computerID {
            save { try $0.setStreamBandMode(mode, for: computerID, endpointID: activeEndpointID) }
        } else if let activeEndpointID {
            StreamBandPreferences.setMode(mode, for: activeEndpointID)
        }
        let previous = sessionNetworkConfiguration
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(for: activeAddress, viaProxyTunnel: isProxyTunnel)
        if steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
        }
        let offerNetwork = offerNetworkConfiguration(for: effectiveNetwork)
        let currentBands = activeVideoBands ?? previous?.bands
        let needsRestart =
            currentBands != effectiveNetwork.bands
            || previous?.chroma != effectiveNetwork.chroma
            || previous?.maximumBitrate != effectiveNetwork.maximumBitrate
        sessionNetworkConfiguration = effectiveNetwork
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming)
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            hdrEnabled = newHDR
            session?.setHDR(newHDR)
        }
        if needsRestart && phase == .connected {
            session?.updateNetworkConfiguration(offerNetwork, restart: true)
            Diagnostics.record(
                category: "session", event: "stream_band_mode_changed",
                fields: [
                    "mode": mode.rawValue,
                    "bands": "\(effectiveNetwork.bands)",
                    "proxyTunnel": isProxyTunnel ? "true" : "false",
                ])
        }
    }

    var networkSupportsHDR: Bool {
        let network = sessionNetworkConfiguration ?? networkConfiguration
        return network.chroma.pixelFormats(available: DecoderCapabilities.current.pixelFormats) & (1 << 5) != 0
    }

    var canUseHDR: Bool {
        usesHighPerformance && capabilities.contains(.highPerformance) && displaySupportsHDR && networkSupportsHDR
    }

    func setHDR(_ enabled: Bool) {
        guard !enabled || canUseHDR else { return }
        hdrPreference = enabled
        hdrEnabled = enabled
        session?.setHDR(enabled)
        rememberState()
    }

    fileprivate func videoDecodingFailed(_ error: any Error, hdr: Bool) {
        guard hdr, hdrEnabled else {
            failHighPerformance(MediaFailure(.undecodable, message: error.localizedDescription))
            return
        }
        hdrPreference = false
        hdrEnabled = false
        session?.setHDR(false)
        rememberState()
        alert = AlertState(String(localized: "HDR Turned Off"), error: error)
    }

    func setReceivesAudio(_ receivesAudio: Bool) {
        let changed = receivesAudio != self.receivesAudio
        self.receivesAudio = receivesAudio
        rememberState()
        if changed, capabilities.contains(.audio), phase == .connected {
            reconnectNow()
            return
        }
        session?.setReceivesAudio(receivesAudio)
    }

    func setSendsAudio(_ sendsAudio: Bool) {
        Task {
            if sendsAudio, !(await MicrophoneSender.requestPermission()) {
                alertMicrophoneDenied()
                return
            }
            guard sendsAudio != self.sendsAudio else { return }
            self.sendsAudio = sendsAudio
            rememberState()
            updateMicrophone()
            if phase == .connected {
                reconnectNow()
            }
        }
    }

    fileprivate func handle(microphone format: AudioFormat?) {
        microphoneFormat = format
        updateMicrophone()
    }

    private func updateMicrophone() {
        guard let format = microphoneFormat, sendsAudio, !sceneInBackground else {
            microphone?.stop()
            microphone = nil
            return
        }
        guard microphone?.format != format else { return }
        microphone?.stop()
        microphone = nil
        Task { [self] in
            let granted = await MicrophoneSender.requestPermission()
            guard microphone == nil, microphoneFormat == format, sendsAudio, !sceneInBackground else { return }
            guard granted else {
                sendsAudio = false
                rememberState()
                alertMicrophoneDenied()
                return
            }
            let session = self.session
            do {
                let sender = try MicrophoneSender(
                    format: format,
                    send: { data in session?.sendMicrophoneAudio(data) },
                    failed: { [weak self] sender, error in
                        DispatchQueue.main.async {
                            guard let self, self.microphone === sender else { return }
                            sender.stop()
                            self.microphone = nil
                            self.alert = AlertState(String(localized: "Microphone Unavailable"), error: error)
                        }
                    })
                sender.start()
                microphone = sender
            } catch {
                alert = AlertState(String(localized: "Microphone Unavailable"), error: error)
            }
        }
    }

    private func alertMicrophoneDenied() {
        #if os(iOS)
        alert = AlertState(
            title: String(localized: "Microphone Unavailable"),
            message: String(localized: "Access is turned off for this app in Settings."),
            actions: [
                AlertState.Action(label: String(localized: "Open Settings"), role: nil) {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                },
                AlertState.Action(label: String(localized: "OK"), role: .cancel) {},
            ]
        )
        #else
        alert = AlertState(
            title: String(localized: "Microphone Unavailable"),
            message: String(localized: "Access is turned off for this app in System Settings."),
            actions: [
                AlertState.Action(label: String(localized: "Open System Settings"), role: nil) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                        NSWorkspace.shared.open(url)
                    }
                },
                AlertState.Action(label: String(localized: "OK"), role: .cancel) {},
            ]
        )
        #endif
    }

    func setClipboardSharing(_ enabled: Bool) {
        clipboardSharing = enabled
        rememberState()
        guard enabled, capabilities.contains(.clipboard), !readingClipboard else {
            session?.setClipboardSharing(enabled)
            return
        }
        let sendsClipboard = sendChangedClipboard { [weak self] _ in
            guard let self else { return }
            session?.setClipboardSharing(clipboardSharing)
        }
        guard !sendsClipboard else { return }
        readingClipboard = true
        Task {
            let explanation = await ClipboardAccess.shared.check()
            readingClipboard = false
            if let explanation {
                alert = explanation
            }
            session?.setClipboardSharing(clipboardSharing)
        }
    }

    func setResolutionScale(_ scale: Double) {
        guard scale != resolutionScale else { return }
        resolutionScale = scale
        rememberState()
        requestVirtualDisplay(holdingPicture: true)
    }

    var wantsVirtualDisplay: Bool {
        usesHighPerformance || route.remoteProtocol == .rdp
    }

    var pictureMatchesWindow: Bool {
        wantsVirtualDisplay && capabilities.contains(.virtualDisplay)
    }

    #if os(iOS)
    var preferredOrientation: UIInterfaceOrientationMask? {
        guard credentials != nil, credentialPrompt == nil else { return nil }
        let followsWindow = wantsVirtualDisplay && (capabilities.isEmpty || capabilities.contains(.virtualDisplay))
        if !followsWindow, imageSize.width > 0, imageSize.height > 0 {
            return imageSize.width < imageSize.height ? .portrait : .landscape
        }
        return .landscape
    }
    #endif

    func displayAreaDidChange(_ area: CGSize, scale: CGFloat, screen: CGSize) {
        guard area.width > 0, area.height > 0 else { return }
        displayArea = area
        displayScale = scale
        screenSize = screen
        requestVirtualDisplay(holdingPicture: true)
    }

    func windowSizeDidChange(_ size: CGSize) {
        guard size != windowSize else { return }
        windowSize = size
        rememberState()
    }

    func screenRefreshRateDidChange(_ rate: Int) {
        guard rate > 0, rate != screenRefreshRate else { return }
        screenRefreshRate = rate
        session?.setUpdateRate(rate)
    }

    private func requestVirtualDisplay(holdingPicture: Bool = false) {
        guard virtualDisplayRequests.isOpening || phase == .connected && capabilities.contains(.virtualDisplay),
            wantsVirtualDisplay,
            let mode = VirtualDisplayMode(matching: displayArea, screenScale: displayScale, resolutionScale: resolutionScale)
        else { return }
        virtualDisplayRequests.request(mode)
        if holdingPicture, phase == .connected, !virtualDisplayRequests.isIdle {
            awaitsResolutionChange = true
        }
    }

    func sendClipboardToMac() {
        guard !readingClipboard else { return }
        let changeCount = ClipboardAccess.changeCount
        let targetSession = session
        readingClipboard = true
        Task {
            let (content, explanation) = await ClipboardAccess.shared.read()
            let fingerprint = content.isEmpty ? Data() : await Task.detached(priority: .userInitiated) {
                ClipboardAccess.normalizedFingerprint(content)
            }.value
            readingClipboard = false
            if let explanation {
                alert = explanation
            }
            guard !content.isEmpty, phase == .connected,
                let targetSession, let currentSession = self.session,
                (currentSession as AnyObject) === (targetSession as AnyObject)
            else { return }
            sendClipboard(content, fingerprint: fingerprint, changeCount: changeCount)
        }
    }

    #if os(iOS)
    private func pasteboardDidChange() {
        guard clipboardWriteInFlightCount == 0, !sceneInBackground, phase == .connected, clipboardSharing, capabilities.contains(.clipboard) else { return }
        let changeCount = ClipboardAccess.changeCount
        guard changeCount != syncedClipboardChangeCount,
            changeCount != skippedAutoSyncClipboardChangeCount,
            changeCount != inFlightClipboardChangeCount,
            !ClipboardAccess.isSyncSuppressed(for: changeCount)
        else { return }
        pasteboardSyncTask?.cancel()
        pasteboardSyncTask = Task { [weak self] in
            try? await Task.sleep(seconds: 0.15)
            guard !Task.isCancelled, let self, self.clipboardWriteInFlightCount == 0,
                !self.sceneInBackground, self.phase == .connected, self.clipboardSharing
            else { return }
            self.sendChangedClipboard()
        }
    }
    #endif

    @discardableResult
    func sendChangedClipboard(completion: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) -> Bool {
        let changeCount = ClipboardAccess.changeCount
        guard clipboardSharing, phase == .connected, capabilities.contains(.clipboard),
            !readingClipboard, clipboardWriteInFlightCount == 0,
            changeCount != syncedClipboardChangeCount,
            changeCount != skippedAutoSyncClipboardChangeCount,
            changeCount != inFlightClipboardChangeCount,
            !ClipboardAccess.isSyncSuppressed(for: changeCount)
        else { return false }
        let targetSession = session
        readingClipboard = true
        Task { [weak self] in
            let (content, explanation) = await ClipboardAccess.shared.read()
            let fingerprint = content.isEmpty ? Data() : await Task.detached(priority: .userInitiated) {
                ClipboardAccess.normalizedFingerprint(content)
            }.value
            guard let self else {
                completion(false)
                return
            }
            self.readingClipboard = false
            if let explanation {
                self.alert = explanation
            }
            let currentChangeCount = ClipboardAccess.changeCount
            let sameSession =
                targetSession != nil && self.session != nil
                && (self.session as AnyObject) === (targetSession as AnyObject)
            guard !content.isEmpty, self.phase == .connected, sameSession,
                self.clipboardWriteInFlightCount == 0, currentChangeCount == changeCount
            else {
                completion(false)
                if self.phase == .connected,
                    self.clipboardWriteInFlightCount == 0,
                    currentChangeCount != self.syncedClipboardChangeCount,
                    currentChangeCount != self.skippedAutoSyncClipboardChangeCount,
                    currentChangeCount != self.inFlightClipboardChangeCount,
                    !ClipboardAccess.isSyncSuppressed(for: currentChangeCount),
                    currentChangeCount != changeCount
                {
                    self.sendChangedClipboard()
                }
                return
            }
            if let lastFingerprint = self.lastRemoteClipboardFingerprint, lastFingerprint == fingerprint {
                self.syncedClipboardChangeCount = changeCount
                self.skippedAutoSyncClipboardChangeCount = nil
                Diagnostics.record(category: "clipboard", event: "auto_sync_skipped", fields: [
                    "reason": "matches_remote",
                ])
                completion(false)
                return
            }
            let nonTextBytes = ClipboardAccess.nonTextFlavorBytes(in: content)
            if nonTextBytes > ClipboardAccess.maxAutoSyncNonTextBytes {
                self.skippedAutoSyncClipboardChangeCount = changeCount
                var fields = Self.clipboardDiagnosticFields(content)
                fields["reason"] = "payload_too_large"
                fields["nonTextBytes"] = "\(nonTextBytes)"
                Diagnostics.record(category: "clipboard", event: "auto_sync_skipped", fields: fields)
                completion(false)
                return
            }
            self.sendClipboard(content, fingerprint: fingerprint, changeCount: changeCount) { [weak self] sent in
                completion(sent)
                guard let self, self.phase == .connected, self.clipboardWriteInFlightCount == 0 else { return }
                let latestChangeCount = ClipboardAccess.changeCount
                if latestChangeCount != self.syncedClipboardChangeCount,
                    latestChangeCount != self.skippedAutoSyncClipboardChangeCount,
                    latestChangeCount != self.inFlightClipboardChangeCount,
                    !ClipboardAccess.isSyncSuppressed(for: latestChangeCount),
                    sent || latestChangeCount != changeCount
                {
                    self.sendChangedClipboard()
                }
            }
        }
        return true
    }

    private func sendPasteShortcut() {
        guard let session else { return }
        sendPasteShortcutBypassingDeferral(to: session)
    }

    private func sendPasteShortcutBypassingDeferral(to targetSession: any RemoteSession) {
        pipeline.noteKeyboardInput()
        let modifier: ModifierKey = (info.dialect == .apple || info.platform == .mac) ? .command : .control
        let modifierHeldRemotely =
            (info.platform == .pc
                ? sentModifiers[modifier] != nil
                : pressedKeys.values.contains { ModifierKey(keysym: $0.keysym) == modifier })
            || lockedModifiers.contains(modifier)
            || pressedModifiers.contains(modifier)
        let modifierKey = modifier.macKey
        let vKey = MacKey(keyCode: info.dialect == .rdp ? 9 : nil, keysym: UInt32(UInt8(ascii: "v")))
        let keyboardType = keyboardType
        let flushedMove = takePendingPointerMove()
        inputDispatchQueue.async {
            if let flushedMove {
                flushedMove.session.sendPointer(
                    x: flushedMove.x, y: flushedMove.y, buttons: flushedMove.buttons, clickCount: flushedMove.clickCount)
            }
            if !modifierHeldRemotely {
                targetSession.sendKey(modifierKey, keyboardType: keyboardType, down: true)
            }
            targetSession.sendKey(vKey, keyboardType: keyboardType, down: true)
            targetSession.sendKey(vKey, keyboardType: keyboardType, down: false)
            if !modifierHeldRemotely {
                targetSession.sendKey(modifierKey, keyboardType: keyboardType, down: false)
            }
        }
    }

    private func beginDeferredPaste(for targetSession: any RemoteSession) -> UInt64 {
        flushPendingPointerMoveNow()
        nextPasteID &+= 1
        let pasteID = nextPasteID
        activePasteID = pasteID
        pendingPasteID = pasteID
        pasteDeferralTimeoutTask?.cancel()
        pasteDeferralTimeoutTask = Task { [weak self] in
            try? await Task.sleep(seconds: 0.25)
            guard !Task.isCancelled, let self, self.activePasteID == pasteID else { return }
            self.releaseDeferredInputsAfterPaste(for: targetSession, timedOut: true)
        }
        return pasteID
    }

    private func finishDeferredPaste(
        _ pasteID: UInt64,
        for targetSession: any RemoteSession,
        discardMoveIfDifferentSession: Bool = false
    ) {
        if pendingPasteID == pasteID {
            pendingPasteID = nil
        }
        if activePasteID == pasteID {
            releaseDeferredInputsAfterPaste(for: targetSession)
        } else if discardMoveIfDifferentSession {
            discardPendingPointerMove()
        }
    }

    private func releaseDeferredInputsAfterPaste(for targetSession: any RemoteSession, timedOut: Bool = false) {
        pasteDeferralTimeoutTask?.cancel()
        pasteDeferralTimeoutTask = nil
        activePasteID = nil
        let deferred = deferredInputsAfterPaste
        deferredInputsAfterPaste.removeAll(keepingCapacity: true)
        if timedOut && deferred.contains(where: \.cancelsPendingPaste) {
            pendingPasteID = nil
        }
        let sameSessionObject =
            self.session != nil && (self.session as AnyObject) === (targetSession as AnyObject)
        guard sameSessionObject else {
            if timedOut {
                pendingPasteID = nil
            }
            discardPendingPointerMove()
            return
        }
        for item in deferred {
            inputDispatchQueue.async {
                if let move = item.move {
                    move.session.sendPointer(
                        x: move.x, y: move.y, buttons: move.buttons, clickCount: move.clickCount)
                }
                item.action(targetSession)
            }
        }
        flushPendingPointerMoveNow()
    }

    func pasteFromDevice() {
        guard isControlling, !pastingClipboard, let targetSession = session else { return }
        commandTapPending = false
        let changeCount = ClipboardAccess.changeCount
        if clipboardSharing,
            clipboardWriteInFlightCount == 0,
            changeCount == syncedClipboardChangeCount,
            lastRemoteClipboard != nil
        {
            flushPendingPointerMoveNow()
            textCursorMayHaveMoved()
            sendPasteShortcut()
            return
        }
        let pasteID = beginDeferredPaste(for: targetSession)
        textCursorMayHaveMoved()
        let snapshot = ClipboardAccess.shared.captureDirectSnapshot()
        clipboardQueue.async { [weak self] in
            let content = ClipboardAccess.encodeSnapshot(snapshot)
            let fingerprint = content.isEmpty ? Data() : ClipboardAccess.normalizedFingerprint(content)
            Task { @MainActor [weak self] in
                guard let self, self.pendingPasteID == pasteID else { return }
                let sameSessionObject =
                    self.session != nil && (self.session as AnyObject) === (targetSession as AnyObject)
                guard sameSessionObject, self.isControlling, !content.isEmpty else {
                    self.finishDeferredPaste(pasteID, for: targetSession, discardMoveIfDifferentSession: !sameSessionObject)
                    return
                }
                if self.clipboardSharing,
                    let lastFingerprint = self.lastRemoteClipboardFingerprint,
                    lastFingerprint == fingerprint
                {
                    self.syncedClipboardChangeCount = changeCount
                    self.skippedAutoSyncClipboardChangeCount = nil
                    self.sendPasteShortcutBypassingDeferral(to: targetSession)
                    self.finishDeferredPaste(pasteID, for: targetSession)
                    return
                }
                self.sendClipboard(content, fingerprint: fingerprint, changeCount: changeCount, pasting: true) { [weak self] _ in
                    self?.finishDeferredPaste(pasteID, for: targetSession)
                }
            }
        }
    }

    func pasteFromDeviceAsync() {
        guard isControlling, !pastingClipboard, let targetSession = session else { return }
        commandTapPending = false
        let changeCount = ClipboardAccess.changeCount
        if clipboardSharing,
            clipboardWriteInFlightCount == 0,
            changeCount == syncedClipboardChangeCount,
            lastRemoteClipboard != nil
        {
            flushPendingPointerMoveNow()
            textCursorMayHaveMoved()
            sendPasteShortcut()
            return
        }
        let pasteID = beginDeferredPaste(for: targetSession)
        Task { [weak self] in
            let (content, explanation) = await ClipboardAccess.shared.read()
            let fingerprint = content.isEmpty ? Data() : await Task.detached(priority: .userInitiated) {
                ClipboardAccess.normalizedFingerprint(content)
            }.value
            guard let self, self.pendingPasteID == pasteID else { return }
            if let explanation {
                self.alert = explanation
            }
            let sameSessionObject =
                self.session != nil && (self.session as AnyObject) === (targetSession as AnyObject)
            guard sameSessionObject else {
                self.finishDeferredPaste(pasteID, for: targetSession, discardMoveIfDifferentSession: true)
                return
            }
            if self.isControlling, !content.isEmpty {
                self.commandTapPending = false
                self.textCursorMayHaveMoved()
                if self.clipboardSharing,
                    let lastFingerprint = self.lastRemoteClipboardFingerprint,
                    lastFingerprint == fingerprint
                {
                    self.syncedClipboardChangeCount = changeCount
                    self.skippedAutoSyncClipboardChangeCount = nil
                    self.sendPasteShortcutBypassingDeferral(to: targetSession)
                    self.finishDeferredPaste(pasteID, for: targetSession)
                    return
                }
                self.sendClipboard(content, fingerprint: fingerprint, changeCount: changeCount, pasting: true) { [weak self] _ in
                    self?.finishDeferredPaste(pasteID, for: targetSession)
                }
                return
            }
            self.finishDeferredPaste(pasteID, for: targetSession)
        }
    }

    private func sendClipboard(
        _ content: ClipboardContent,
        fingerprint: Data? = nil,
        changeCount: Int = ClipboardAccess.changeCount,
        pasting: Bool = false,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        guard let session else {
            alert = AlertState(title: String(localized: "Clipboard Sync Failed"), message: String(localized: "Not connected."))
            completion?(false)
            return
        }
        if pasting {
            pipeline.noteKeyboardInput()
        }
        clipboardTicket &+= 1
        let ticket = clipboardTicket
        inFlightClipboardChangeCount = changeCount
        inFlightClipboardTicket = ticket
        let finish: @Sendable ((any Error)?, Data) -> Void = { [weak self] error, resolvedFingerprint in
            Task { @MainActor in
                guard let self else { return }
                if self.inFlightClipboardTicket == ticket {
                    self.inFlightClipboardChangeCount = nil
                    self.inFlightClipboardTicket = 0
                }
                let sameSession =
                    self.session != nil && (self.session as AnyObject) === (session as AnyObject)
                if let error {
                    if sameSession {
                        self.alert = AlertState(String(localized: "Clipboard Sync Failed"), error: error)
                    }
                    completion?(false)
                    return
                }
                if sameSession {
                    if ticket > self.lastConfirmedClipboardTicket {
                        self.lastConfirmedClipboardTicket = ticket
                        self.syncedClipboardChangeCount = changeCount
                        self.skippedAutoSyncClipboardChangeCount = nil
                        self.lastRemoteClipboard = content
                        self.lastRemoteClipboardFingerprint = resolvedFingerprint
                    }
                    var fields = Self.clipboardDiagnosticFields(content)
                    fields["pasting"] = pasting ? "true" : "false"
                    Diagnostics.record(category: "clipboard", event: "sent", fields: fields)
                    completion?(true)
                } else {
                    completion?(false)
                }
            }
        }
        clipboardQueue.async {
            let resolvedFingerprint = fingerprint ?? ClipboardAccess.normalizedFingerprint(content)
            do {
                try session.sendClipboard(content, pasting: pasting)
                finish(nil, resolvedFingerprint)
            } catch {
                finish(error, resolvedFingerprint)
            }
        }
    }

    func getClipboardFromMac() {
        lastRemoteClipboard = nil
        lastRemoteClipboardFingerprint = nil
        guard let session else {
            alert = AlertState(title: String(localized: "Clipboard Sync Failed"), message: String(localized: "Not connected."))
            return
        }
        do {
            try session.requestClipboard()
        } catch {
            alert = AlertState(String(localized: "Clipboard Sync Failed"), error: error)
        }
    }

    fileprivate func audioFailed(_ error: any Error) {
        alert = AlertState(String(localized: "Sound Unavailable"), error: error)
    }

    private func sendChord(_ chord: KeyChord) {
        guard isControlling else { return }
        textCursorMayHaveMoved()
        tap(chord.key, modifiers: Set(chord.modifiers))
    }

    func setScale(_ scale: ScaleMode) {
        screen?.applyScale(scale)
    }

    func setKeyboardVisible(_ visible: Bool) {
        setKeyboardVisible(visible, automatic: false)
    }

    private func setKeyboardVisible(_ visible: Bool, automatic: Bool) {
        #if os(iOS)
        if !visible {
            cancelAutoKeyboardPending()
            if isKeyboardVisible {
                if automatic {
                    isAutoDismissingKeyboard = true
                } else {
                    isAutoDismissingKeyboard = false
                    let point = touchesNatively
                        ? (lastTapViewPoint ?? screen?.viewPoint(for: pointerPosition))
                        : (screen?.viewPoint(for: pointerPosition) ?? lastTapViewPoint)
                    keyboardManualDismiss = (ProcessInfo.processInfo.systemUptime, point)
                }
            }
        } else {
            isAutoDismissingKeyboard = false
            cancelAutoKeyboardPending()
        }
        screen?.setKeyboardVisible(visible)
        #endif
    }

    func toggleKeyboard() {
        setKeyboardVisible(!isKeyboardVisible)
    }

    func keyboardVisibilityDidChange(_ visible: Bool) {
        #if os(iOS)
        if !visible, isKeyboardVisible {
            if isAutoDismissingKeyboard {
                isAutoDismissingKeyboard = false
            } else {
                let now = ProcessInfo.processInfo.systemUptime
                if keyboardManualDismiss == nil || now - (keyboardManualDismiss?.time ?? 0) > 0.2 {
                    let point = touchesNatively
                        ? (lastTapViewPoint ?? screen?.viewPoint(for: pointerPosition))
                        : (screen?.viewPoint(for: pointerPosition) ?? lastTapViewPoint)
                    keyboardManualDismiss = (now, point)
                }
            }
        } else if visible {
            isAutoDismissingKeyboard = false
            keyboardManualDismiss = nil
            cancelAutoKeyboardPending()
        }
        #endif
        isKeyboardVisible = visible
    }

    #if os(iOS)
    private func cancelAutoKeyboardPending() {
        autoKeyboardWindowTask?.cancel()
        autoKeyboardWindowTask = nil
        autoKeyboardFollowUpProbeTask?.cancel()
        autoKeyboardFollowUpProbeTask = nil
        autoKeyboardIBeamConfirmTask?.cancel()
        autoKeyboardIBeamConfirmTask = nil
        autoKeyboardPendingAction = nil
    }

    private func cancelStealthProbeReturn() {
        autoKeyboardNudgeReturnTask?.cancel()
        autoKeyboardNudgeReturnTask = nil
    }

    func handleTrackpadPrimaryTap(at viewPoint: CGPoint) {
        lastTapViewPoint = viewPoint
        let now = CACurrentMediaTime()
        Diagnostics.record(category: "keyboard", event: "trackpad_tap", fields: [
            "cursorKind": currentCursorKind?.diagnosticName ?? "nil",
            "secureInput": secureInput ? "true" : "false",
            "isKeyboardVisible": isKeyboardVisible ? "true" : "false",
            "usesHardwareKeyboard": usesHardwareKeyboard ? "true" : "false",
            "autoShow": AppSettings.shared.autoShowKeyboard ? "true" : "false",
            "autoHide": AppSettings.shared.autoHideKeyboard ? "true" : "false",
        ])
        if !isKeyboardVisible {
            guard canAutoShowKeyboard(at: viewPoint) else { return }
            if currentCursorKind?.isTextInput == true || (secureInput && !showsBiometricUnlockBanner && !isUnlockingWithBiometrics) {
                Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                    "mode": "trackpad",
                    "trigger": currentCursorKind?.isTextInput == true ? "cursor_immediate" : "secure_input_immediate",
                    "latencyMs": "0",
                ])
                setKeyboardVisible(true, automatic: true)
            } else {
                beginAutoKeyboardObservationWindow(action: .show(viewPoint: viewPoint, tapTime: now))
            }
        } else if AppSettings.shared.autoShowKeyboard, AppSettings.shared.autoHideKeyboard, isControlling, !usesHardwareKeyboard, !sceneInBackground, !secureInput {
            if currentCursorKind?.isNonTextPointer == true {
                Diagnostics.record(category: "keyboard", event: "auto_hide", fields: [
                    "mode": "trackpad",
                    "cursorKind": currentCursorKind?.diagnosticName ?? "nil",
                    "latencyMs": "0",
                ])
                setKeyboardVisible(false, automatic: true)
            } else {
                beginAutoKeyboardObservationWindow(action: .maybeHide(viewPoint: viewPoint, tapTime: now))
            }
        }
    }

    private var autoKeyboardIBeamConfirmDelay: TimeInterval {
        let rttMs = debugInfo.figures?.networkMilliseconds.map { $0 * 2 } ?? lastKnownRoundTripMilliseconds ?? 0
        let rttSeconds = rttMs / 1000
        let isInternet = sessionNetworkConfiguration?.quality == .internet
        return isInternet ? min(max(0.28, rttSeconds * 2 + 0.16), 0.50) : min(max(0.24, rttSeconds * 2 + 0.14), 0.40)
    }

    private var stealthProbeIgnoreHideWindow: TimeInterval {
        let rttMs = debugInfo.figures?.networkMilliseconds.map { $0 * 2 } ?? lastKnownRoundTripMilliseconds ?? 0
        let rttSeconds = rttMs / 1000
        let isInternet = sessionNetworkConfiguration?.quality == .internet
        return isInternet ? min(max(0.12, rttSeconds + 0.05), 0.25) : min(max(0.06, rttSeconds + 0.04), 0.18)
    }

    private func shouldSuppressStealthCursorProbe(now: CFTimeInterval) -> Bool {
        if isPointerLocked {
            return true
        }
        if currentCursorKind?.isTextInput == true {
            return false
        }
        return lastGamingTouchActivityTime > 0 && now - lastGamingTouchActivityTime < 0.5
    }

    func handleNativeTouchTap(at viewPoint: CGPoint, imagePoint: CGPoint) {
        lastTapViewPoint = viewPoint
        lastTouchImagePoint = imagePoint
        let now = CACurrentMediaTime()
        recentNativeTapTimes.removeAll { now - $0 > 1.0 }
        recentNativeTapTimes.append(now)
        if recentNativeTapTimes.count >= 5 {
            lastGamingTouchActivityTime = now
        }
        Diagnostics.record(category: "keyboard", event: "native_tap", fields: [
            "cursorKind": currentCursorKind?.diagnosticName ?? "nil",
            "secureInput": secureInput ? "true" : "false",
            "isKeyboardVisible": isKeyboardVisible ? "true" : "false",
            "usesHardwareKeyboard": usesHardwareKeyboard ? "true" : "false",
            "autoShow": AppSettings.shared.autoShowKeyboard ? "true" : "false",
            "autoHide": AppSettings.shared.autoHideKeyboard ? "true" : "false",
            "x": "\(Int(imagePoint.x.rounded()))",
            "y": "\(Int(imagePoint.y.rounded()))",
        ])

        if !isKeyboardVisible {
            guard canAutoShowKeyboard(at: viewPoint) else { return }
            if secureInput && !showsBiometricUnlockBanner && !isUnlockingWithBiometrics {
                Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                    "mode": "native",
                    "trigger": "secure_input_immediate",
                    "latencyMs": "0",
                ])
                setKeyboardVisible(true, automatic: true)
                return
            }
            guard !shouldSuppressStealthCursorProbe(now: now) else { return }
            let wasIBeam = currentCursorKind?.isTextInput == true
            beginAutoKeyboardObservationWindow(action: .show(viewPoint: viewPoint, tapTime: now))
            let probeSent = sendStealthCursorProbe(at: imagePoint, now: now)
            if wasIBeam && probeSent {
                let confirmDelay = autoKeyboardIBeamConfirmDelay
                autoKeyboardIBeamConfirmTask = Task { [weak self] in
                    try? await Task.sleep(seconds: confirmDelay)
                    guard !Task.isCancelled, let self else { return }
                    self.autoKeyboardIBeamConfirmTask = nil
                    guard case .show(let tapPoint, let tapTime) = self.autoKeyboardPendingAction,
                        self.currentCursorKind?.isTextInput == true
                    else { return }
                    let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
                    Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                        "mode": "native",
                        "trigger": "ibeam_retained",
                        "cursorKind": self.currentCursorKind?.diagnosticName ?? "nil",
                        "latencyMs": "\(latencyMs)",
                    ])
                    self.triggerAutoKeyboardIfAllowed(at: tapPoint)
                }
            }
        } else if AppSettings.shared.autoShowKeyboard, AppSettings.shared.autoHideKeyboard, isControlling, !usesHardwareKeyboard, !sceneInBackground, !secureInput {
            guard !shouldSuppressStealthCursorProbe(now: now) else { return }
            beginAutoKeyboardObservationWindow(action: .maybeHide(viewPoint: viewPoint, tapTime: now))
            _ = sendStealthCursorProbe(at: imagePoint, now: now)
        }
    }

    @discardableResult
    private func sendStealthCursorProbe(at imagePoint: CGPoint, now: CFTimeInterval, scheduleFollowUp: Bool = true) -> Bool {
        guard isControlling, !holdsPointer, pointerButtons.isEmpty, nativeTouchIDs.isEmpty,
            !shouldSuppressStealthCursorProbe(now: now),
            imageSize.width > 0, imageSize.height > 0
        else { return false }
        let clamped = clampToImage(imagePoint)
        // Skip probing in screen corners to avoid accidentally triggering macOS hot corners.
        let cornerMargin: CGFloat = min(28, min(imageSize.width, imageSize.height) / 4)
        let nearLeftOrRight = clamped.x < cornerMargin || clamped.x > imageSize.width - 1 - cornerMargin
        let nearTopOrBottom = clamped.y < cornerMargin || clamped.y > imageSize.height - 1 - cornerMargin
        if nearLeftOrRight && nearTopOrBottom {
            return false
        }
        suppressRemotePointerUntil = max(suppressRemotePointerUntil, now + 0.65)
        if remotePointerVisible {
            hidePointerForTouch()
        }
        // ScreensharingAgent deduplicates 1px moves on 2x Retina displays and WindowServer/Chromium
        // coalesce 0ms back-to-back nudges. Nudge by at least 1 logical point (>= 2 framebuffer px
        // at 2x) and return 25ms later while staying clear of hot corners.
        let nudgeStep = max(2, ceil(info.framebufferPixelsPerCursorPixel))
        let edgeMargin: CGFloat = imageSize.width > 32 ? 12 : 0
        let minSafeX = edgeMargin
        let maxSafeX = max(minSafeX, imageSize.width - 1 - edgeMargin)
        let nudgedX: CGFloat
        if clamped.x + nudgeStep <= maxSafeX {
            nudgedX = clamped.x + nudgeStep
        } else if clamped.x - nudgeStep >= minSafeX {
            nudgedX = clamped.x - nudgeStep
        } else if clamped.x + nudgeStep < imageSize.width {
            nudgedX = clamped.x + nudgeStep
        } else {
            nudgedX = max(0, clamped.x - nudgeStep)
        }
        let needsSeparatedNudge = !scheduleFollowUp || hypot(clamped.x - pointerPosition.x, clamped.y - pointerPosition.y) < nudgeStep
        autoKeyboardNudgeReturnTask?.cancel()
        autoKeyboardNudgeReturnTask = nil
        if needsSeparatedNudge {
            // Briefly ignore non-text auto-hide replies that may originate from the offset nudge pixel.
            stealthProbeIgnoreHideUntil = max(stealthProbeIgnoreHideUntil, now + stealthProbeIgnoreHideWindow)
            let nudgedPoint = CGPoint(x: nudgedX, y: clamped.y)
            pointerPosition = nudgedPoint
            lastPointerMoveTime = now
            sendPointer(at: nudgedPoint, buttons: [])
            autoKeyboardNudgeReturnTask = Task { [weak self] in
                try? await Task.sleep(seconds: 0.025)
                guard !Task.isCancelled, let self,
                    self.isControlling,
                    self.pointerButtons.isEmpty,
                    self.nativeTouchIDs.isEmpty,
                    !self.holdsPointer
                else { return }
                self.autoKeyboardNudgeReturnTask = nil
                let returnNow = CACurrentMediaTime()
                self.suppressRemotePointerUntil = max(self.suppressRemotePointerUntil, returnNow + 0.55)
                self.pointerPosition = clamped
                self.lastPointerMoveTime = returnNow
                self.sendPointer(at: clamped, buttons: [])
            }
        } else {
            pointerPosition = clamped
            lastPointerMoveTime = now
            sendPointer(at: clamped, buttons: [])
        }

        if scheduleFollowUp {
            autoKeyboardFollowUpProbeTask?.cancel()
            autoKeyboardFollowUpProbeTask = Task { [weak self] in
                try? await Task.sleep(seconds: 0.095)
                guard !Task.isCancelled, let self,
                    self.autoKeyboardPendingAction != nil,
                    self.pointerButtons.isEmpty,
                    self.nativeTouchIDs.isEmpty,
                    !self.holdsPointer
                else { return }
                let followUpNow = CACurrentMediaTime()
                self.suppressRemotePointerUntil = max(self.suppressRemotePointerUntil, followUpNow + 0.55)
                self.sendStealthCursorProbe(at: clamped, now: followUpNow, scheduleFollowUp: false)
            }
        }
        return true
    }

    private func canAutoShowKeyboard(at viewPoint: CGPoint) -> Bool {
        guard AppSettings.shared.autoShowKeyboard,
            isControlling,
            !usesHardwareKeyboard,
            !isKeyboardVisible,
            !sceneInBackground
        else { return false }
        if let dismiss = keyboardManualDismiss {
            let elapsed = ProcessInfo.processInfo.systemUptime - dismiss.time
            if elapsed < 0.65 {
                if let dismissPoint = dismiss.point {
                    if hypot(viewPoint.x - dismissPoint.x, viewPoint.y - dismissPoint.y) <= 36 {
                        return false
                    }
                } else {
                    return false
                }
            } else {
                keyboardManualDismiss = nil
            }
        }
        return true
    }

    private func beginAutoKeyboardObservationWindow(action: AutoKeyboardPendingAction) {
        cancelAutoKeyboardPending()
        autoKeyboardPendingAction = action
        autoKeyboardWindowTask = Task { [weak self] in
            try? await Task.sleep(seconds: 0.65)
            guard !Task.isCancelled, let self else { return }
            self.cancelAutoKeyboardPending()
        }
    }

    private func triggerAutoKeyboardIfAllowed(at viewPoint: CGPoint) {
        cancelAutoKeyboardPending()
        guard canAutoShowKeyboard(at: viewPoint) else { return }
        setKeyboardVisible(true, automatic: true)
    }
    #endif

    var hasUnlockPassword: Bool {
        if let account = credentials?.account, !account.password.isEmpty {
            return true
        }
        return hasStoredAccountPassword || hasKeychainUnlockPassword
    }

    var canUnlockWithBiometrics: Bool {
        phase == .connected && isControlling && info.platform == .mac && BiometricUnlock.canAuthenticate
    }

    private var isLikelyLockScreen: Bool {
        if isRemoteScreenLocked { return true }
        guard secureInput else { return false }
        if connectedRecently { return true }
        return lastDisplayLayoutTime > 0 && abs(CACurrentMediaTime() - lastDisplayLayoutTime) <= 3.5
    }

    var showsBiometricUnlockBanner: Bool {
        AppSettings.shared.biometricUnlock
            && canUnlockWithBiometrics
            && (secureInput || isRemoteScreenLocked)
            && !isUnlockBannerDismissed
    }

    private func cancelBiometricAuth() {
        biometricAuthGeneration &+= 1
        secureInputExitDebounceTask?.cancel()
        secureInputExitDebounceTask = nil
        autoBiometricUnlockTask?.cancel()
        autoBiometricUnlockTask = nil
        biometricAuthTask?.cancel()
        biometricAuthTask = nil
        biometricAuthAllowsUnverified = false
        isUnlockingWithBiometrics = false
        clearBiometricStatus()
    }

    func dismissUnlockBanner() {
        isUnlockBannerDismissed = true
        autoBiometricUnlockTask?.cancel()
        autoBiometricUnlockTask = nil
        clearBiometricStatus()
    }

    private func refreshUnlockPasswordState() {
        hasStoredAccountPassword = computerID.flatMap { store.stored($0)?.password }.map { !$0.isEmpty } ?? false
        hasKeychainUnlockPassword = computerID.map { BiometricUnlock.hasSavedUnlockPassword(for: $0) } ?? false
    }

    private func startConnectLockScreenWindow() {
        connectBannerWindowTask?.cancel()
        autoBiometricUnlockTask?.cancel()
        autoBiometricUnlockTask = nil
        isUnlockBannerDismissed = false
        hasAutoAttemptedBiometricUnlock = false
        clearBiometricStatus()
        connectedRecently = true
        connectBannerWindowTask = Task { [weak self] in
            try? await Task.sleep(seconds: 15)
            guard !Task.isCancelled, let self else { return }
            self.connectedRecently = false
            self.connectBannerWindowTask = nil
        }
        maybeScheduleAutoBiometricUnlock()
    }

    private func maybeScheduleAutoBiometricUnlock() {
        guard phase == .connected,
            isControlling,
            info.platform == .mac,
            AppSettings.shared.biometricUnlock,
            AppSettings.shared.biometricAutoUnlock,
            BiometricUnlock.canAuthenticate,
            isLikelyLockScreen,
            secureInput,
            hasUnlockPassword,
            !isUnlockBannerDismissed,
            !hasAutoAttemptedBiometricUnlock,
            !isUnlockingWithBiometrics,
            !sceneInBackground,
            screenVisible,
            !isPromptingUnlockPassword,
            credentialPrompt == nil
        else { return }

        guard autoBiometricUnlockTask == nil else { return }
        let source = connectedRecently ? "auto_connect" : "auto_relock"
        Diagnostics.record(category: "biometric", event: "auto_unlock_scheduled", fields: [
            "source": source,
            "screenLocked": isRemoteScreenLocked ? "true" : "false",
            "connectedRecently": connectedRecently ? "true" : "false",
        ])
        autoBiometricUnlockTask = Task { [weak self] in
            try? await Task.sleep(seconds: 0.45)
            guard !Task.isCancelled, let self else { return }
            self.autoBiometricUnlockTask = nil
            guard self.phase == .connected,
                self.isControlling,
                self.info.platform == .mac,
                AppSettings.shared.biometricUnlock,
                AppSettings.shared.biometricAutoUnlock,
                self.isLikelyLockScreen,
                self.secureInput,
                self.hasUnlockPassword,
                !self.isUnlockBannerDismissed,
                !self.hasAutoAttemptedBiometricUnlock,
                !self.isUnlockingWithBiometrics,
                !self.sceneInBackground,
                self.screenVisible,
                !self.isPromptingUnlockPassword,
                self.credentialPrompt == nil
            else { return }
            self.hasAutoAttemptedBiometricUnlock = true
            self.performBiometricUnlock(
                delayBeforePrompt: 0,
                allowUnverifiedSecureInput: false,
                source: source
            )
        }
    }

    private func resolvedUnlockPassword() -> String? {
        if let account = credentials?.account, !account.password.isEmpty {
            return account.password
        }
        if let computerID, let stored = store.stored(computerID), let password = stored.password, !password.isEmpty {
            return password
        }
        if let computerID, let password = BiometricUnlock.savedUnlockPassword(for: computerID), !password.isEmpty {
            return password
        }
        return nil
    }

    func unlockMacWithBiometrics(fromMenu: Bool = false) {
        guard canUnlockWithBiometrics, !isUnlockingWithBiometrics, !sceneInBackground, screenVisible else { return }
        autoBiometricUnlockTask?.cancel()
        autoBiometricUnlockTask = nil
        clearBiometricStatus()

        guard hasUnlockPassword else {
            Diagnostics.record(category: "biometric", event: "prompt_unlock_setup", fields: [
                "fromMenu": fromMenu ? "true" : "false",
                "secureInput": secureInput ? "true" : "false",
            ])
            isPromptingUnlockPassword = true
            return
        }

        if secureInput {
            performBiometricUnlock(
                delayBeforePrompt: fromMenu ? 0.15 : 0,
                allowUnverifiedSecureInput: false,
                source: fromMenu ? "manual_menu" : "manual_direct"
            )
            return
        }

        // secureInput == false: send a harmless Shift wake tap and wait up to 1.2s.
        biometricAuthGeneration &+= 1
        let authGen = biometricAuthGeneration
        biometricAuthAllowsUnverified = false
        isUnlockingWithBiometrics = true
        let targetSession = session
        Diagnostics.record(category: "biometric", event: "wake_for_unlock_start", fields: [
            "fromMenu": fromMenu ? "true" : "false",
            "screenLocked": isRemoteScreenLocked ? "true" : "false",
        ])
        setBiometricStatus(String(localized: "Waking Mac…"), autoClear: false)
        tap(.shift, modifiers: [])

        biometricAuthTask?.cancel()
        biometricAuthTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.biometricAuthGeneration == authGen {
                    self.isUnlockingWithBiometrics = false
                    self.biometricAuthTask = nil
                    self.clearBiometricStatus()
                }
            }
            var wokeSecureInput = self.secureInput
            for _ in 0..<12 {
                if wokeSecureInput { break }
                try? await Task.sleep(seconds: 0.1)
                guard !Task.isCancelled,
                    !self.sceneInBackground,
                    self.screenVisible,
                    self.biometricAuthGeneration == authGen,
                    self.phase == .connected,
                    self.isControlling,
                    let current = self.session,
                    let targetSession,
                    (current as AnyObject) === (targetSession as AnyObject)
                else { return }
                if self.secureInput {
                    wokeSecureInput = true
                    break
                }
            }
            guard !Task.isCancelled,
                !self.sceneInBackground,
                self.screenVisible,
                self.biometricAuthGeneration == authGen,
                self.phase == .connected,
                self.isControlling,
                let current = self.session,
                let targetSession,
                (current as AnyObject) === (targetSession as AnyObject)
            else { return }
            self.biometricAuthTask = nil
            if wokeSecureInput {
                Diagnostics.record(category: "biometric", event: "wake_for_unlock_detected")
                self.clearBiometricStatus()
                self.isUnlockingWithBiometrics = false
                self.performBiometricUnlock(
                    delayBeforePrompt: 0,
                    allowUnverifiedSecureInput: false,
                    source: "manual_after_wake"
                )
            } else {
                Diagnostics.record(category: "biometric", event: "wake_for_unlock_unverified")
                self.isConfirmingUnverifiedBiometricUnlock = true
            }
        }
    }

    func confirmUnverifiedBiometricUnlock() {
        isConfirmingUnverifiedBiometricUnlock = false
        guard canUnlockWithBiometrics, !isUnlockingWithBiometrics else { return }
        guard hasUnlockPassword else {
            isPromptingUnlockPassword = true
            return
        }
        Diagnostics.record(category: "biometric", event: "unverified_confirmed")
        performBiometricUnlock(
            delayBeforePrompt: 0.15,
            allowUnverifiedSecureInput: true,
            source: "manual_unverified_confirmed"
        )
    }

    func cancelUnverifiedBiometricUnlock() {
        isConfirmingUnverifiedBiometricUnlock = false
        Diagnostics.record(category: "biometric", event: "unverified_cancelled")
    }

    private func performBiometricUnlock(
        delayBeforePrompt: TimeInterval,
        allowUnverifiedSecureInput: Bool,
        source: String
    ) {
        guard canUnlockWithBiometrics, !isUnlockingWithBiometrics, !sceneInBackground, screenVisible else { return }
        biometricAuthGeneration &+= 1
        let authGen = biometricAuthGeneration
        biometricAuthAllowsUnverified = allowUnverifiedSecureInput
        isUnlockingWithBiometrics = true
        let targetSession = session
        let reason = String(localized: "Unlock “\(title)”")
        Diagnostics.record(category: "biometric", event: "unlock_begin", fields: [
            "source": source,
            "secureInput": secureInput ? "true" : "false",
            "screenLocked": isRemoteScreenLocked ? "true" : "false",
            "allowUnverified": allowUnverifiedSecureInput ? "true" : "false",
        ])
        biometricAuthTask?.cancel()
        biometricAuthTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.biometricAuthGeneration == authGen {
                    self.isUnlockingWithBiometrics = false
                    self.biometricAuthAllowsUnverified = false
                    self.biometricAuthTask = nil
                }
            }
            let result = await BiometricUnlock.authenticate(reason: reason, delayBeforePrompt: delayBeforePrompt)
            guard !Task.isCancelled, !self.sceneInBackground, self.screenVisible, self.biometricAuthGeneration == authGen else {
                Diagnostics.record(category: "biometric", event: "unlock_invalidated", fields: ["source": source])
                return
            }
            switch result {
            case .success:
                guard let password = self.resolvedUnlockPassword() else {
                    Diagnostics.record(category: "biometric", event: "unlock_missing_secret", fields: ["source": source])
                    self.setBiometricStatus(String(localized: "No saved unlock password found."))
                    return
                }
                self.clearBiometricStatus()
                self.sendUnlockPassword(
                    password,
                    expectedSession: targetSession,
                    expectedGeneration: authGen,
                    allowUnverifiedSecureInput: allowUnverifiedSecureInput,
                    source: source
                )
            case .cancelled:
                Diagnostics.record(category: "biometric", event: "unlock_cancelled", fields: ["source": source])
            case .failed(let code, let message):
                Diagnostics.record(category: "biometric", event: "unlock_failed", fields: [
                    "source": source,
                    "code": "\(code)",
                ])
                self.setBiometricStatus(message)
            }
        }
    }

    func submitUnlockPassword(_ password: String, remember: Bool) {
        isPromptingUnlockPassword = false
        guard !password.isEmpty else { return }
        if remember, let computerID {
            do {
                try BiometricUnlock.saveUnlockPassword(password, for: computerID)
                hasKeychainUnlockPassword = true
            } catch {
                alert = AlertState(String(localized: "Save Failed"), error: error)
            }
        }
        guard secureInput else {
            if hasUnlockPassword {
                isConfirmingUnverifiedBiometricUnlock = true
            } else {
                setBiometricStatus(String(localized: "Lock screen not detected."))
            }
            return
        }
        sendUnlockPassword(
            password,
            expectedSession: session,
            expectedGeneration: biometricAuthGeneration,
            allowUnverifiedSecureInput: false,
            source: "unlock_sheet"
        )
    }

    private func sendUnlockPassword(
        _ password: String,
        expectedSession: (any RemoteSession)?,
        expectedGeneration: UInt64,
        allowUnverifiedSecureInput: Bool,
        source: String
    ) {
        guard phase == .connected, isControlling, !sceneInBackground, screenVisible, biometricAuthGeneration == expectedGeneration, let session else {
            Diagnostics.record(category: "biometric", event: "send_aborted_inactive", fields: ["source": source])
            return
        }
        if let expectedSession, (session as AnyObject) !== (expectedSession as AnyObject) {
            Diagnostics.record(category: "biometric", event: "send_aborted_session_changed", fields: ["source": source])
            return
        }
        if !allowUnverifiedSecureInput {
            guard secureInput else {
                Diagnostics.record(category: "biometric", event: "send_aborted_secure_input_closed", fields: [
                    "source": source,
                    "secureInput": secureInput ? "true" : "false",
                    "screenLocked": isRemoteScreenLocked ? "true" : "false",
                ])
                setBiometricStatus(String(localized: "Lock screen closed before unlock completed."))
                return
            }
        }
        guard !password.contains("\r"), !password.contains("\n"), password.unicodeScalars.allSatisfy(\.isASCII) else {
            Diagnostics.record(category: "biometric", event: "send_aborted_non_ascii", fields: ["source": source])
            showSecureInputNotice()
            return
        }
        releaseAllKeys()
        if !stickyModifiers.isEmpty { stickyModifiers = [] }
        textCursorMayHaveMoved()
        flushPendingInput()
        do {
            try session.sendText(password)
            tap(.returnKey, modifiers: [])
            Diagnostics.record(category: "biometric", event: "unlock_sent", fields: [
                "source": source,
                "verifiedSecureInput": secureInput ? "true" : "false",
            ])
        } catch {
            Diagnostics.record(category: "biometric", event: "unlock_send_error", fields: ["source": source])
            alert = AlertState(String(localized: "Unlock Failed"), error: error)
        }
    }

    private func setBiometricStatus(_ message: String, autoClear: Bool = true) {
        biometricStatusClearTask?.cancel()
        biometricStatusClearTask = nil
        biometricUnlockStatusMessage = message
        guard autoClear else { return }
        biometricStatusClearTask = Task { [weak self] in
            try? await Task.sleep(seconds: 4)
            guard !Task.isCancelled, let self else { return }
            self.biometricUnlockStatusMessage = nil
            self.biometricStatusClearTask = nil
        }
    }

    private func clearBiometricStatus() {
        biometricStatusClearTask?.cancel()
        biometricStatusClearTask = nil
        biometricUnlockStatusMessage = nil
    }

    private func recordPhaseTransition(_ phase: SessionPhase) {
        let name: String
        var fields: [String: String] = [
            "isVideo": isVideo ? "true" : "false",
            "touchesNatively": touchesNatively ? "true" : "false",
        ]
        switch phase {
        case .idle: name = "idle"
        case .connecting: name = "connecting"
        case .authenticating: name = "authenticating"
        case .waitingForPermission: name = "waitingForPermission"
        case .choosingSession: name = "choosingSession"
        case .preparingCursors: name = "preparingCursors"
        case .connected: name = "connected"
        case .reconnecting(let attempt):
            name = "reconnecting"
            fields["attempt"] = "\(attempt)"
        case .disconnected: name = "disconnected"
        case .failed(let failure):
            name = "failed"
            fields["failureKind"] = "\(failure.kind)"
        }
        fields["phase"] = name
        Diagnostics.record(category: "session", event: "phase", fields: fields)
    }

    private static func clipboardDiagnosticFields(_ content: ClipboardContent) -> [String: String] {
        var flavors: Set<String> = []
        var bytes = 0
        for item in content {
            for (flavor, data) in item {
                flavors.insert(flavor)
                bytes += data.count
            }
        }
        return [
            "items": "\(content.count)",
            "flavors": flavors.sorted().joined(separator: ","),
            "bytes": "\(bytes)",
        ]
    }

    func setUsesHardwareKeyboard(_ uses: Bool) {
        if usesHardwareKeyboard != uses {
            usesHardwareKeyboard = uses
        }
    }

    func toggleToolbar() {
        withAnimation(.smoothCompat(duration: 0.25)) {
            isToolbarVisible.toggle()
            if isToolbarVisible { isToolbarStashed = false }
        }
    }

    func tapToolbarHandle() {
        if isToolbarStashed {
            withAnimation(.smoothCompat(duration: 0.25)) { isToolbarStashed = false }
        } else {
            toggleToolbar()
        }
    }

    func updateSystemPointerHover(_ location: CGPoint?) {
        activeSystemPointerLocation = location
        refreshPointerNearToolbarHandle()
    }

    private func refreshPointerNearToolbarHandle() {
        guard !isPointerLocked, let location = activeSystemPointerLocation, let handle = toolbarHandleFrame else {
            wokenToolbarHandleFrame = nil
            if isPointerNearToolbarHandle { isPointerNearToolbarHandle = false }
            return
        }
        let margin: CGFloat = isPointerNearToolbarHandle ? 16 : 12
        let near = [handle, wokenToolbarHandleFrame].contains { $0?.insetBy(dx: -margin, dy: -margin).contains(location) == true }
        if near != isPointerNearToolbarHandle {
            isPointerNearToolbarHandle = near
            if !near { wokenToolbarHandleFrame = nil }
        }
        if near, isToolbarStashed {
            wokenToolbarHandleFrame = handle
            withAnimation(.smoothCompat(duration: 0.25)) { isToolbarStashed = false }
        }
    }

    var canLockPointer: Bool {
        #if os(iOS)
        mode.controls && isFullScreen
        #else
        mode.controls
        #endif
    }

    func setPointerLock(_ on: Bool) {
        guard on != isPointerLockOn else { return }
        isPointerLockOn = on
        pointerLockHasLocked = false
        rememberState()
        if on, isToolbarVisible { toggleToolbar() }
    }

    func pointerLockAvailabilityDidChange(_ available: Bool) {
        if !available { pointerLockHasLocked = false }
    }

    func setNativeTouch(_ on: Bool) {
        guard on != isNativeTouchOn else { return }
        isNativeTouchOn = on
        #if os(iOS)
        if on {
            if touchesNatively, !isSystemPointerOverPicture, !isPointerLocked {
                hidePointerForTouch()
            }
        } else {
            screen?.cancelActiveInput()
            if isControlling, !remotePointerVisible {
                remotePointerVisible = true
                pipeline.setCursorPosition(pointerPosition, visible: true)
            }
        }
        #endif
        rememberState()
    }

    func setZoomMode(_ on: Bool) {
        guard on != isZoomModeOn else { return }
        isZoomModeOn = on
    }

    var pointerLockCanResume: Bool {
        guard pointerLockHasLocked, !isToolbarDocked else { return true }
        guard let location = lastSystemPointerLocation else { return false }
        return [toolbarHandleFrame, toolbarBarFrame].contains { $0?.insetBy(dx: -16, dy: -16).contains(location) == true }
    }

    private func reportSendFailure(_ name: String, error: (any Error)?) {
        alert = AlertState(String(localized: "File Transfer Failed"), item: name, error: error)
    }


    func movePointer(to point: CGPoint) {
        #if os(iOS)
        cancelAutoKeyboardPending()
        cancelStealthProbeReturn()
        #endif
        let clamped = clampToImage(point)
        pointerPosition = clamped
        lastPointerMoveTime = CACurrentMediaTime()
        remotePointerVisible = true
        updateCursorAfterMotion()
        guard isControlling else {
            updateAssistCursor()
            return
        }
        guard !holdsPointer else { return }
        pipeline.noteUserInput()
        sendPointerMove(at: clamped, buttons: pointerButtons)
    }

    private func updateCursorAfterMotion() {
        let redraw = !(screen?.canSkipCursorPositionRedraw ?? false)
        pipeline.setCursorPosition(pointerPosition, visible: remotePointerVisible, redraw: redraw)
    }

    var touchesNatively: Bool {
        isNativeTouchOn && capabilities.contains(.touch) && isControlling
    }

    func hidePointerForTouch() {
        guard remotePointerVisible else { return }
        remotePointerVisible = false
        pipeline.setCursorPosition(pointerPosition, visible: false)
    }

    private func takePendingPointerMove() -> PendingPointerMove? {
        pendingPointerMove.withLock { state in
            guard let move = state.move else { return nil }
            state.move = nil
            state.generation &+= 1
            return move
        }
    }

    private func discardPendingPointerMove() {
        pendingPointerMove.withLock { state in
            state.move = nil
            state.generation &+= 1
        }
    }

    private func flushPendingPointerMoveNow() {
        guard let flushedMove = takePendingPointerMove() else { return }
        inputDispatchQueue.async {
            flushedMove.session.sendPointer(
                x: flushedMove.x, y: flushedMove.y, buttons: flushedMove.buttons, clickCount: flushedMove.clickCount)
        }
    }

    private func sendPointerMove(at position: CGPoint, buttons: PointerButtons) {
        guard !holdsPointer, let session else { return }
        let x = Int(position.x.rounded(.down))
        let y = Int(position.y.rounded(.down))
        let move = PendingPointerMove(session: session, x: x, y: y, buttons: buttons, clickCount: clickCount)
        if pastingClipboard {
            pendingPointerMove.withLock { state in
                state.move = move
                state.generation &+= 1
            }
            return
        }
        let scheduledGeneration = pendingPointerMove.withLock { state -> UInt64? in
            let wasEmpty = state.move == nil
            state.move = move
            if wasEmpty {
                state.generation &+= 1
                return state.generation
            }
            return nil
        }
        if let scheduledGeneration {
            let pendingState = pendingPointerMove
            inputDispatchQueue.async {
                let pending = pendingState.withLock { state -> PendingPointerMove? in
                    guard state.generation == scheduledGeneration, let move = state.move else { return nil }
                    state.move = nil
                    return move
                }
                if let pending {
                    pending.session.sendPointer(
                        x: pending.x, y: pending.y, buttons: pending.buttons, clickCount: pending.clickCount)
                }
            }
        }
    }

    private func dispatchInput(
        cancelsPendingPaste: Bool = false,
        _ action: @escaping @Sendable (any RemoteSession) -> Void
    ) {
        guard let session else { return }
        let flushedMove = takePendingPointerMove()
        if pastingClipboard {
            deferredInputsAfterPaste.append((move: flushedMove, cancelsPendingPaste: cancelsPendingPaste, action: action))
            return
        }
        if cancelsPendingPaste && pendingPasteID != nil {
            pendingPasteID = nil
        }
        inputDispatchQueue.async {
            if let flushedMove {
                flushedMove.session.sendPointer(
                    x: flushedMove.x, y: flushedMove.y, buttons: flushedMove.buttons, clickCount: flushedMove.clickCount)
            }
            action(session)
        }
    }

    private func flushPendingInput() {
        inputDispatchQueue.sync {}
    }

    func sendTouches(_ touches: [RemoteTouch], isScrollPan: Bool = false, scrollGlideSpeed: Double? = nil) {
        guard !touches.isEmpty else { return }
        let isGamingMode = (sessionNetworkConfiguration ?? networkConfiguration).isLocalGaming || isPointerLocked
        if !isGamingMode && isScrollPan {
            pipeline.noteScrollActivity(gliding: false)
        } else if !isGamingMode, let speed = scrollGlideSpeed, speed > 50 {
            let glideDuration = (log(max(speed, 10.0) / 10.0) / -log(0.994)) / 1000.0 + 0.15
            pipeline.noteScrollActivity(gliding: true, glideDuration: glideDuration)
        } else {
            pipeline.noteUserInput()
        }
        let now = CACurrentMediaTime()
        var hasBegan = false
        for touch in touches where touch.phase == .began {
            hasBegan = true
            #if os(iOS)
            cancelAutoKeyboardPending()
            cancelStealthProbeReturn()
            #endif
            beginPointerInput()
            nativeTouchIDs.insert(touch.id)
        }
        if touches.count >= 2 || nativeTouchIDs.count >= 2 {
            lastGamingTouchActivityTime = now
        }
        // A touch hides the cursor of macOS 27.3, and ScreensharingAgent reports the cursor only on WindowServer's
        // hidden and visible notifications, never its state when a viewer connects, so a cursor that an earlier session
        // hid is never reported hidden (ScreensharingAgent 768.2.15.1, macOS 27.3 26C5035r,
        // UUID 868B12DB-A6D8-3667-80D7-45F925D58C5E, CursorNotificationHandler 0x10002a488..0x10002a49c;
        // screensharingd 768.2.15.1, UUID C204A2B3-CA54-3094-BF76-DD1A007EDF34,
        // daemon_SSDaemon_CursorStateChanged_rpc 0x100008b74..0x100008b8c).
        if hasBegan {
            hidePointerForTouch()
        }
        let clampedTouches = touches.map { touch in
            var touch = touch
            touch.location = clampToImage(touch.location)
            return touch
        }
        dispatchInput(cancelsPendingPaste: hasBegan) { session in
            session.sendTouches(clampedTouches)
        }
        for touch in touches where touch.phase == .ended || touch.phase == .cancelled {
            nativeTouchIDs.remove(touch.id)
        }
        endPointerInput()
    }

    func pointerLeftScreen() {
        guard assistCursorShown else { return }
        assistCursorShown = false
        dispatchInput { session in
            session.hideAssistCursor()
        }
    }

    private func updateAssistCursor() {
        let wanted = capabilities.contains(.assistCursor) && !mode.controls && phase == .connected
        if wanted {
            assistCursorShown = true
            let x = Int(pointerPosition.x)
            let y = Int(pointerPosition.y)
            let pressed = !pointerButtons.isEmpty
            dispatchInput { session in
                session.setAssistCursor(x: x, y: y, pressed: pressed)
            }
        } else {
            pointerLeftScreen()
        }
    }

    func setButtons(_ buttons: PointerButtons) {
        if !buttons.contains(.primary) { remoteDragOffer = nil }
        pointerButtons = buttons
        guard isControlling else {
            updateAssistCursor()
            return
        }
        pipeline.noteUserInput()
        sendPointer(at: pointerPosition, buttons: buttons)
    }

    private func sendPointer(at position: CGPoint, buttons: PointerButtons) {
        guard !holdsPointer else { return }
        let x = Int(position.x.rounded(.down))
        let y = Int(position.y.rounded(.down))
        let clickCount = clickCount
        dispatchInput(cancelsPendingPaste: !buttons.isEmpty) { session in
            session.sendPointer(x: x, y: y, buttons: buttons, clickCount: clickCount)
        }
    }

    private static let multiClickInterval: TimeInterval = 0.5
    private static let multiClickDistance: CGFloat = 4

    func press(_ button: PointerButtons, clickCount count: Int? = nil) {
        #if os(iOS)
        cancelAutoKeyboardPending()
        cancelStealthProbeReturn()
        #endif
        let now = CACurrentMediaTime()
        if let count {
            clickCount = count
        } else if let lastPress, lastPress.buttons == button, now - lastPress.time <= Self.multiClickInterval,
            hypot(pointerPosition.x - lastPress.position.x, pointerPosition.y - lastPress.position.y) <= Self.multiClickDistance
        {
            clickCount += 1
        } else {
            clickCount = 1
        }
        lastPress = (button, pointerPosition, now)
        beginPointerInput()
        setButtons(pointerButtons.union(button))
    }

    func release(_ button: PointerButtons) {
        setButtons(pointerButtons.subtracting(button))
        endPointerInput()
    }

    private func beginPointerInput() {
        guard isControlling else { return }
        textCursorMayHaveMoved()
        guard pointerButtons.isEmpty, nativeTouchIDs.isEmpty else { return }
        if info.platform == .pc, pressedKeys.values.contains(where: { ModifierKey(keysym: $0.keysym) == .command }) {
            commandTapPending = false
            var modifiers = Set(pressedKeys.values.compactMap { ModifierKey(keysym: $0.keysym) })
            modifiers.remove(.command)
            modifiers.insert(.control)
            setSentModifiers(modifiers)
        }
        if !stickyModifiers.isEmpty {
            pointerModifiers = stickyModifiers.subtracting(lockedModifiers).subtracting(pressedModifiers)
            stickyModifiers = []
            for modifier in ModifierKey.allCases where pointerModifiers.contains(modifier) { send(modifier.macKey, down: true) }
        } else {
            pointerModifiers = []
        }
    }

    private func endPointerInput() {
        guard pointerButtons.isEmpty, nativeTouchIDs.isEmpty, !pointerModifiers.isEmpty else { return }
        for modifier in ModifierKey.allCases.reversed() where pointerModifiers.contains(modifier) { send(modifier.macKey, down: false) }
        pointerModifiers = []
    }

    func setPressedButtons(_ buttons: PointerButtons) {
        let released = pointerButtons.subtracting(buttons)
        let pressed = buttons.subtracting(pointerButtons)
        if !released.isEmpty { release(released) }
        if !pressed.isEmpty { press(pressed) }
    }

    func click(_ button: PointerButtons, count: Int = 1) {
        for _ in 0..<count {
            press(button)
            release(button)
        }
    }

    var sendsGesturesToMac: Bool {
        capabilities.contains(.gestures) && isControlling
    }

    func magnify(by magnification: Double, phase: GesturePhase) {
        guard sendsGesturesToMac else { return }
        pipeline.noteUserInput()
        let x = Int(pointerPosition.x)
        let y = Int(pointerPosition.y)
        dispatchInput { session in
            session.sendMagnify(x: x, y: y, magnification: magnification, phase: phase)
        }
    }

    func rotate(degrees: Double, phase: GesturePhase) {
        guard sendsGesturesToMac else { return }
        pipeline.noteUserInput()
        let x = Int(pointerPosition.x)
        let y = Int(pointerPosition.y)
        dispatchInput { session in
            session.sendRotate(x: x, y: y, degrees: degrees, phase: phase)
        }
    }

    func scroll(byPixels delta: CGPoint, phase: GesturePhase) {
        guard sendsGesturesToMac else { return }
        pipeline.noteScrollActivity(gliding: false)
        isScrollGliding = false
        let direction: CGFloat = reversesScrolling ? -1 : 1
        let directed = CGPoint(x: delta.x * direction, y: delta.y * direction)
        sendScrollPhase(at: pointerPosition, delta: directed, phase: phase)
    }

    private func sendScrollPhase(at position: CGPoint, delta: CGPoint, phase: GesturePhase) {
        let x = Int(position.x)
        let y = Int(position.y)
        let deltaX = Double(delta.x)
        let deltaY = Double(delta.y)
        dispatchInput { session in
            session.sendScrollPhase(x: x, y: y, deltaX: deltaX, deltaY: deltaY, phase: phase)
        }
    }

    func startScrollMomentum(pixelsPerSecond velocity: CGPoint) {
        let speed = Double(hypot(velocity.x, velocity.y))
        guard sendsGesturesToMac, speed > 50 else { return }
        isScrollGliding = true
        // Match Go rfb.runMomentum decay (0.994/ms down to 10 pt/s) plus display arrival cushion.
        let glideDuration = (log(max(speed, 10.0) / 10.0) / -log(0.994)) / 1000.0 + 0.15
        pipeline.noteScrollActivity(gliding: true, glideDuration: glideDuration)
        let direction: Double = reversesScrolling ? -1 : 1
        let x = Int(pointerPosition.x)
        let y = Int(pointerPosition.y)
        let velocityX = Double(velocity.x) * direction
        let velocityY = Double(velocity.y) * direction
        dispatchInput { session in
            session.startScrollMomentum(x: x, y: y, velocityX: velocityX, velocityY: velocityY)
        }
    }

    func stopScrollMomentum() {
        pipeline.stopScrollActivity()
        guard isScrollGliding else { return }
        isScrollGliding = false
        dispatchInput { session in
            session.stopScrollMomentum()
        }
    }

    func canPerform(_ command: SystemCommand) -> Bool {
        capabilities.contains(command.capability) || info.platform != .pc && command.fallbackChord != nil
    }

    func perform(_ command: SystemCommand) {
        guard isControlling else { return }
        textCursorMayHaveMoved()
        if capabilities.contains(command.capability) {
            dispatchInput(cancelsPendingPaste: true) { session in
                session.sendSystemCommand(command)
            }
        } else if info.platform != .pc, let chord = command.fallbackChord {
            sendChord(chord)
        }
    }

    func scroll(byPixels delta: CGPoint) {
        guard isControlling else { return }
        pipeline.noteScrollActivity(gliding: false)
        let direction: Double = reversesScrolling ? -1 : 1
        let x = Int(pointerPosition.x)
        let y = Int(pointerPosition.y)
        let deltaX = Double(delta.x) * direction
        let deltaY = Double(delta.y) * direction
        dispatchInput { session in
            session.sendScroll(x: x, y: y, deltaX: deltaX, deltaY: deltaY)
        }
    }

    private func clampToImage(_ point: CGPoint) -> CGPoint {
        let size = imageSize
        guard size.width > 0, size.height > 0 else { return point }
        return CGPoint(x: min(max(point.x, 0), size.width - 1), y: min(max(point.y, 0), size.height - 1))
    }


    #if os(iOS)
    func handlePress(_ key: UIKey, down: Bool) -> Bool {
        if down {
            cancelAutoKeyboardPending()
            cancelStealthProbeReturn()
        }
        if down, GCKeyboard.coalesced != nil { setUsesHardwareKeyboard(true) }
        let usage = key.keyCode
        if usage == .keyboardCapsLock {
            guard isControlling, capabilities.contains(.keyCodes) else { return false }
            if down { capsLockPressed() } else { capsLockReleased() }
            return true
        }
        var shortcut: KeyShortcut?
        if down, isControlling {
            shortcut = KeyShortcut(key: key)
            if let shortcut, KeyShortcuts.shared.action(using: shortcut) != nil {
                commandTapPending = false
                return false
            }
            keyboardType = keyboardType.learning(from: usage)
            if let shortcut, let mapping = KeyShortcuts.shared.mapping(triggeredBy: shortcut, for: mappingTarget) {
                performMapping(mapping.steps, held: heldModifiers(from: key.modifierFlags))
                return true
            }
        }
        return handleKey(id: usage.rawValue, down: down, held: heldModifiers(from: key.modifierFlags), shortcut: shortcut, repeats: true) {
            macKey(for: key)
        }
    }
    #else
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        let id = Int(event.keyCode)
        switch event.type {
        case .flagsChanged:
            if event.keyCode == MacKey.capsLock.keyCode {
                if isControlling {
                    setCapsLock(event.modifierFlags.contains(.capsLock))
                }
                return false
            }
            guard let key = Self.modifierKeys[event.keyCode] else { return false }
            let flags = event.modifierFlags
            let down = flags.rawValue & Self.deviceModifierMask == 0 ? flags.contains(key.flag) : flags.rawValue & key.deviceMask != 0
            inferredModifierKeys.remove(id)
            let handled = handleKey(id: id, down: down, held: [], shortcut: nil, repeats: false) {
                MacKey(keyCode: event.keyCode, keysym: Keysym.special(forKeyCode: event.keyCode) ?? 0)
            }
            syncModifiers(flags)
            return handled
        case .keyDown where event.isARepeat:
            guard let pressed = pressedKeys[id] else { return isControlling }
            send(pressed, down: true)
            return true
        case .keyDown, .keyUp:
            if event.type == .keyDown, isControlling {
                keyboardType = .current
            }
            syncModifiers(event.modifierFlags)
            let shortcut = event.type == .keyDown && isControlling ? KeyShortcut(event: event) : nil
            if let shortcut, let mapping = KeyShortcuts.shared.mapping(triggeredBy: shortcut, for: mappingTarget) {
                performMapping(mapping.steps, held: heldModifiers(from: event.modifierFlags))
                return true
            }
            return handleKey(id: id, down: event.type == .keyDown, held: heldModifiers(from: event.modifierFlags), shortcut: shortcut, repeats: false) {
                MacKey(keyCode: event.keyCode, keysym: keysym(for: event) ?? 0)
            }
        default:
            return false
        }
    }

    func keyDownHandledLocally() {
        commandTapPending = false
    }

    func syncCapsLock(_ engaged: Bool) {
        guard isControlling else { return }
        setCapsLock(engaged)
    }

    func syncModifiers(_ flags: NSEvent.ModifierFlags) {
        inferredModifierKeys.formIntersection(pressedKeys.keys)
        guard isControlling else { return }
        setCapsLock(flags.contains(.capsLock))
        let held = heldModifiers(from: flags)
        let latched = lockedModifiers.union(pressedModifiers)
        for modifier in ModifierKey.allCases where !latched.contains(modifier) {
            let sent = pressedKeys.keys.filter { id in UInt16(exactly: id).flatMap { Self.modifierKeys[$0]?.modifier } == modifier }
            if !held.contains(modifier) {
                for id in sent where inferredModifierKeys.contains(id) {
                    inferredModifierKeys.remove(id)
                    if let key = pressedKeys.removeValue(forKey: id) {
                        release(key)
                    }
                }
            } else if sent.isEmpty, let keyCode = modifier.macKey.keyCode {
                inferredModifierKeys.insert(Int(keyCode))
                pressModifier(modifier.macKey, id: Int(keyCode), tappable: false)
            }
        }
    }

    private static let deviceModifierMask: UInt = 0x207f

    private static let modifierKeys: [UInt16: (modifier: ModifierKey?, flag: NSEvent.ModifierFlags, deviceMask: UInt)] = [
        59: (.control, .control, 0x01), 62: (.control, .control, 0x2000),
        56: (.shift, .shift, 0x02), 60: (.shift, .shift, 0x04),
        55: (.command, .command, 0x08), 54: (.command, .command, 0x10),
        58: (.option, .option, 0x20), 61: (.option, .option, 0x40),
        63: (nil, .function, NSEvent.ModifierFlags.function.rawValue),
    ]
    #endif

    private func handleKey(id: Int, down: Bool, held: Set<ModifierKey>, shortcut: KeyShortcut?, repeats: Bool, mapping: () -> MacKey?) -> Bool {
        if !down {
            guard let pressed = pressedKeys.removeValue(forKey: id) else {
                return isControlling && mapping() != nil
            }
            release(pressed)
            return true
        }
        guard isControlling, let mapped = mapping() else { return false }
        if let modifier = ModifierKey(keysym: mapped.keysym), lockedModifiers.contains(modifier), mapped.keysym == modifier.keysym {
            return true
        }
        if !mapped.isModifier { textCursorMayHaveMoved() }
        if secureInput, !Keysym.typesInSecureInput(mapped.keysym) {
            showSecureInputNotice()
            return true
        }
        if let previous = pressedKeys.removeValue(forKey: id) {
            release(previous)
        }
        if mapped.isModifier {
            pressModifier(mapped, id: id, tappable: true)
            return true
        }
        var key = mapped
        if info.platform == .pc {
            commandTapPending = false
            var modifiers = held
            if let shortcut, let output = KeyTranslations.output(for: shortcut), let chord = output.chord(for: .pc) {
                modifiers = Set(chord.modifiers)
                if output.key != shortcut.key { key = chord.key }
            }
            setSentModifiers(modifiers)
        }
        let sticky = stickyModifiers.subtracting(held)
        if !sticky.isEmpty {
            stickyModifiers = []
            tap(key, modifiers: sticky)
            return true
        }
        pressedKeys[id] = key
        send(key, down: true)
        if repeats {
            startRepeat(key, id: id)
        }
        return true
    }

    var mappingTarget: MappingTarget {
        info.platform == .pc ? .pc : .apple
    }

    private func pressModifier(_ key: MacKey, id: Int, tappable: Bool) {
        pressedKeys[id] = key
        guard info.platform == .pc, let modifier = ModifierKey(keysym: key.keysym) else {
            send(key, down: true)
            return
        }
        commandTapPending = tappable && modifier == .command
        guard modifier != .command, sentModifiers[modifier] == nil else { return }
        sentModifiers[modifier] = key
        send(key, down: true)
    }

    private func release(_ key: MacKey) {
        guard info.platform == .pc, let modifier = ModifierKey(keysym: key.keysym) else {
            send(key, down: false)
            return
        }
        if modifier == .command, commandTapPending {
            send(key, down: true)
            send(key, down: false)
        }
        commandTapPending = false
        let held = Set(pressedKeys.values.compactMap { ModifierKey(keysym: $0.keysym) })
        for (kind, sent) in sentModifiers where held.isEmpty || kind == modifier && !held.contains(kind) {
            sentModifiers[kind] = nil
            send(sent, down: false)
        }
    }

    private func setSentModifiers(_ modifiers: Set<ModifierKey>) {
        for modifier in ModifierKey.allCases where modifiers.contains(modifier) && sentModifiers[modifier] == nil {
            let key = pressedKeys.values.first { ModifierKey(keysym: $0.keysym) == modifier } ?? modifier.macKey
            sentModifiers[modifier] = key
            send(key, down: true)
        }
        for (modifier, key) in sentModifiers where !modifiers.contains(modifier) {
            sentModifiers[modifier] = nil
            send(key, down: false)
        }
    }

    func replaceText(deleting count: Int, with text: String) -> Bool {
        guard isControlling else { return false }
        let asText = lockedModifiers.union(pressedModifiers).union(stickyModifiers).isSubset(of: [.shift])
        for _ in 0..<count { tapKey(.backspace) }
        let typed = insertText(text)
        return asText && typed
    }

    private func insertText(_ text: String) -> Bool {
        var typed = true
        var remaining = Substring(text)
        if !lockedModifiers.union(pressedModifiers).isSubset(of: [.shift]) {
            for character in remaining { typed = typeCharacter(character) && typed }
            return typed
        }
        if !stickyModifiers.isEmpty, let first = remaining.popFirst() {
            typed = typeCharacter(first)
        }
        return typeUnmodified(remaining) && typed
    }

    private func typeUnmodified(_ text: Substring) -> Bool {
        var typed = true
        var run = ""
        for character in text {
            let key: MacKey? =
                switch character {
                case "\n", "\r", "\r\n": .returnKey
                case "\t": .tab
                default: nil
                }
            guard let key else {
                run.append(character)
                continue
            }
            typed = typeText(run) && typed
            run = ""
            tap(key, modifiers: [])
        }
        return typeText(run) && typed
    }

    private func typeText(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        pipeline.noteKeyboardInput()
        if secureInput {
            let typed = text.filter(\.isASCII)
            if !typed.isEmpty {
                dispatchInput(cancelsPendingPaste: true) { session in
                    try? session.sendText(typed)
                }
            }
            guard typed.count == text.count else {
                showSecureInputNotice()
                return false
            }
            return true
        }
        // ScreensharingAgent's KeyMapDictionary_ConvertKeysym recognizes Unicode keysyms only with high word 0x0100,
        // and its PostKeyEvent posts one UTF-16 unit (ScreensharingAgent 756.36.5.2, macOS 27.0.1 26A434,
        // UUID DA1CD9BA-97A1-3758-B425-00FA34B428A3, sub_100035ba0 0x100035c7c..0x100035c8c,
        // sub_100027410 0x100027890..0x100027898).
        let inBasicPlane = text.unicodeScalars.allSatisfy { $0.value <= 0xffff }
        guard info.dialect == .apple else {
            let typable = capabilities.contains(.unicodeText) || inBasicPlane
            let typed = typable ? text : String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.value <= 0xffff }))
            if !typed.isEmpty, session != nil {
                dispatchInput(cancelsPendingPaste: true) { [weak self] session in
                    do {
                        try session.sendText(typed)
                    } catch {
                        Task { @MainActor in
                            guard let self, let currentSession = self.session,
                                (currentSession as AnyObject) === (session as AnyObject)
                            else { return }
                            self.alert = AlertState(String(localized: "Typing Failed"), error: error)
                        }
                    }
                }
            }
            if !typable {
                alert = AlertState(
                    title: String(localized: "Typing Failed"),
                    message: String(localized: "“\(title)” can’t receive emoji and some other characters, so they were skipped."))
            }
            return typable
        }
        let macComposes = keyboardSource?.isInputMethod ?? false
        if inBasicPlane, !macComposes {
            dispatchInput(cancelsPendingPaste: true) { session in
                try? session.sendText(text)
            }
        } else if session != nil {
            invalidateRemoteClipboardSyncState()
            dispatchInput(cancelsPendingPaste: true) { [weak self] session in
                do {
                    try session.pasteText(text)
                } catch {
                    Task { @MainActor in
                        guard let self, let currentSession = self.session,
                            (currentSession as AnyObject) === (session as AnyObject)
                        else { return }
                        self.alert = AlertState(String(localized: "Typing Failed"), error: error)
                    }
                }
            }
        }
        return true
    }

    private func showSecureInputNotice() {
        alert = AlertState(title: String(localized: "Typing Failed"), message: String(localized: "Password fields on the Mac accept only English characters."))
    }

    private static func normalizedShortcutCharacter(_ character: Character) -> Character {
        switch character {
        case "，": ","
        case "。": "."
        case "；": ";"
        case "、": "\\"
        case "？": "?"
        case "！": "!"
        case "：": ":"
        case "（": "("
        case "）": ")"
        case "【": "["
        case "】": "]"
        case "《": "<"
        case "》": ">"
        case "“", "”": "\""
        case "‘", "’": "'"
        case "—": "-"
        case "～": "~"
        default: character
        }
    }

    private func typeCharacter(_ character: Character) -> Bool {
        let held = lockedModifiers.union(pressedModifiers)
        let sticky = stickyModifiers
        let modifiers = held.union(sticky)
        let hasShortcutModifier = modifiers.contains(.command) || modifiers.contains(.control) || modifiers.contains(.option)
        let character = hasShortcutModifier ? Self.normalizedShortcutCharacter(character) : character
        var key: MacKey
        var shift = false
        switch character {
        case "\n", "\r", "\r\n":
            key = .returnKey
        case "\t":
            key = .tab
        default:
            if modifiers.contains(.option), let keystroke = MacKey.usKeystroke(for: character) {
                (key, shift) = keystroke
            } else {
                var text = String(character)
                if modifiers.contains(.command) || modifiers.contains(.control) {
                    text = modifiers.contains(.shift) ? text.uppercased() : text.lowercased()
                }
                guard let scalar = text.unicodeScalars.first else { return false }
                key = MacKey(keysym: Keysym.character(scalar))
            }
        }
        if !stickyModifiers.isEmpty { stickyModifiers = [] }
        if secureInput, !Keysym.typesInSecureInput(key.keysym) {
            showSecureInputNotice()
            return false
        }
        var pressing = sticky
        if shift { pressing.insert(.shift) }
        tap(key, modifiers: pressing.subtracting(held))
        return true
    }

    func typeKey(_ key: MacKey) {
        guard isControlling else { return }
        textCursorMayHaveMoved()
        tapKey(key)
    }

    func perform(_ input: QuickInput) {
        guard isControlling else { return }
        performMapping(input.steps(for: mappingTarget), held: [])
    }

    private func tapKey(_ key: MacKey) {
        let sticky = stickyModifiers
        if !stickyModifiers.isEmpty { stickyModifiers = [] }
        tap(key, modifiers: sticky)
    }

    private func textCursorMayHaveMoved() {
        screen?.forgetTypedText()
    }

    private func performMapping(_ steps: [KeyMapping.Step], held: Set<ModifierKey>) {
        textCursorMayHaveMoved()
        var latched = lockedModifiers.union(pressedModifiers)
        var down = Set<MacKey>()
        if info.platform == .pc {
            commandTapPending = false
            setSentModifiers([])
        } else {
            latched.formUnion(held)
            down = Set(pressedKeys.values.filter { ModifierKey(keysym: $0.keysym) != nil })
        }
        for modifier in lockedModifiers.union(pressedModifiers) { down.insert(modifier.macKey) }
        var released: [MacKey] = []
        for step in steps {
            let chords: [KeyChord] =
                switch step {
                case .key(let combo): combo.shortcuts.compactMap { $0.chord(for: mappingTarget) }
                case .text: []
                }
            let wanted = Set(chords.first?.modifiers ?? [])
            for key in down {
                guard let modifier = ModifierKey(keysym: key.keysym), !wanted.contains(modifier) else { continue }
                send(key, down: false)
                down.remove(key)
                latched.remove(modifier)
                released.append(key)
            }
            if !chords.isEmpty {
                let held = ModifierKey.allCases.filter { wanted.subtracting(latched).contains($0) }.map(\.macKey)
                for key in held + chords.map(\.key) { send(key, down: true) }
                for key in (held + chords.map(\.key)).reversed() { send(key, down: false) }
            } else if case .text(let text) = step {
                _ = typeUnmodified(Substring(text))
            } else if case .key(let combo) = step, let command = combo.command {
                perform(command)
            }
        }
        for key in released { send(key, down: true) }
    }

    private func tap(_ key: MacKey, modifiers: Set<ModifierKey>) {
        let held = ModifierKey.allCases.filter { modifiers.contains($0) }.map(\.macKey)
        for modifier in held { send(modifier, down: true) }
        send(key, down: true)
        send(key, down: false)
        for modifier in held.reversed() { send(modifier, down: false) }
    }

    private func setCapsLock(_ engaged: Bool) {
        guard engaged != capsLockEngaged, capabilities.contains(.keyCodes) else { return }
        capsLockEngaged = engaged
        send(.capsLock, down: engaged)
    }

    private static let capsLockHoldDuration: TimeInterval = 0.5


    private func capsLockPressed() {
        if capsLockPressedAt != nil {
            capsLockActsOnPress = true
        }
        capsLockPressedAt = ProcessInfo.processInfo.systemUptime
        if capsLockActsOnPress {
            capsLockTapped()
        }
    }

    private func capsLockReleased() {
        guard let pressedAt = capsLockPressedAt else { return }
        capsLockPressedAt = nil
        if capsLockActsOnPress { return }
        if ProcessInfo.processInfo.systemUptime - pressedAt >= Self.capsLockHoldDuration {
            setCapsLock(!capsLockEngaged)
        } else {
            capsLockTapped()
        }
    }

    private func capsLockTapped() {
        if capsLockEngaged {
            setCapsLock(false)
        } else if !secureInput, macHasOtherKeyboardSource {
            switchKeyboardSource()
        } else {
            setCapsLock(true)
        }
    }

    var keyboardSource: MacInputSource? {
        keyboardSourceID.map(MacInputSource.init(id:))
    }

    private var macHasOtherKeyboardSource: Bool {
        guard let current = keyboardSource else { return false }
        return current.isInputMethod || keyboardSources.contains { $0.id != current.id }
    }


    func switchKeyboardSource() {
        guard isControlling else { return }
        sendChord(.previousInputSource)
    }

    func selectKeyboardSource(_ source: MacInputSource) {
        guard isControlling, !secureInput else { return }
        guard keyboardSourceRequest == nil else {
            queuedKeyboardSource = source
            return
        }
        guard source.id != keyboardSourceID else { return }
        advanceKeyboardSource(source.id, to: previousKeyboardSource == nil || previousKeyboardSource == source.id ? .toggling : .selecting)
    }

    private func advanceKeyboardSource(_ id: String, to step: KeyboardSourceRequest.Step?) {
        keyboardSourceTimeout?.cancel()
        guard let step else {
            keyboardSourceRequest = nil
            if let queued = queuedKeyboardSource {
                queuedKeyboardSource = nil
                selectKeyboardSource(queued)
            }
            return
        }
        if step == .selecting {
            dispatchInput { session in
                session.selectKeyboardSource(id)
            }
        } else {
            sendChord(.previousInputSource)
        }
        keyboardSourceRequest = KeyboardSourceRequest(id: id, step: step)
        keyboardSourceTimeout = Task { [weak self] in
            try? await Task.sleep(seconds: 0.5)
            guard !Task.isCancelled, let self else { return }
            switch step {
            case .toggling:
                self.advanceKeyboardSource(id, to: .selecting)
            case .selecting:
                self.advanceKeyboardSource(id, to: .leaving)
            case .leaving:
                self.advanceKeyboardSource(id, to: nil)
            case .returning:
                self.sendChord(.previousInputSource)
                self.advanceKeyboardSource(id, to: nil)
            }
        }
    }

    #if os(macOS)
    func followKeyboardSource(_ id: String) {
        let local = MacInputSource(id: id)
        guard !secureInput, let current = keyboardSource, local != current else { return }
        if keyboardSources.contains(local) {
            selectKeyboardSource(local)
        } else if local.isInputMethod != current.isInputMethod {
            if let match = keyboardSources.last(where: { $0.isInputMethod == local.isInputMethod }) {
                selectKeyboardSource(match)
            } else {
                switchKeyboardSource()
            }
        }
    }
    #endif

    private func rememberKeyboardSource(_ id: String?) {
        guard let id, !keyboardSources.contains(where: { $0.id == id }) else { return }
        keyboardSources = Array((keyboardSources + [MacInputSource(id: id)]).suffix(8))
        saveKeyboardSources()
    }

    private func saveKeyboardSources() {
        guard let computerID, !keyboardSources.isEmpty else { return }
        save { try $0.setKeyboardSources(keyboardSources.map(\.id), for: computerID) }
    }

    func toggleSticky(_ modifier: ModifierKey) {
        if lockedModifiers.contains(modifier) {
            setModifier(modifier, locked: false)
        } else if stickyModifiers.contains(modifier) {
            stickyModifiers.remove(modifier)
        } else if isControlling {
            stickyModifiers.insert(modifier)
        }
    }

    func setModifier(_ modifier: ModifierKey, locked: Bool) {
        guard locked != lockedModifiers.contains(modifier), !locked || isControlling else { return }
        if stickyModifiers.contains(modifier) { stickyModifiers.remove(modifier) }
        if locked {
            lockedModifiers.insert(modifier)
        } else {
            lockedModifiers.remove(modifier)
        }
        if !pressedModifiers.contains(modifier) {
            send(modifier.macKey, down: locked)
        }
    }

    func setModifier(_ modifier: ModifierKey, pressed: Bool) {
        guard pressed != pressedModifiers.contains(modifier), !pressed || isControlling else { return }
        if stickyModifiers.contains(modifier) { stickyModifiers.remove(modifier) }
        if pressed {
            pressedModifiers.insert(modifier)
        } else {
            pressedModifiers.remove(modifier)
        }
        if !lockedModifiers.contains(modifier) {
            send(modifier.macKey, down: pressed)
        }
    }

    func releaseAllKeys() {
        stopRepeat()
        keyboardSourceTimeout?.cancel()
        keyboardSourceTimeout = nil
        keyboardSourceRequest = nil
        queuedKeyboardSource = nil
        let keys = pressedKeys.values.sorted { lhs, rhs in !lhs.isModifier && rhs.isModifier }
        pressedKeys.removeAll()
        for key in keys where info.platform != .pc || ModifierKey(keysym: key.keysym) == nil {
            send(key, down: false)
        }
        for key in sentModifiers.values {
            send(key, down: false)
        }
        sentModifiers.removeAll()
        commandTapPending = false
        if capsLockEngaged {
            capsLockEngaged = false
            send(.capsLock, down: false)
        }
        capsLockPressedAt = nil
        nativeTouchIDs.removeAll()
        if !pointerButtons.isEmpty {
            release(pointerButtons)
        }
        if !pointerModifiers.isEmpty {
            for modifier in ModifierKey.allCases.reversed() where pointerModifiers.contains(modifier) {
                send(modifier.macKey, down: false)
            }
            pointerModifiers = []
        }
        for modifier in lockedModifiers.union(pressedModifiers) {
            send(modifier.macKey, down: false)
        }
        if !lockedModifiers.isEmpty { lockedModifiers = [] }
        if !pressedModifiers.isEmpty { pressedModifiers = [] }
    }

    #if os(iOS)
    private func heldModifiers(from flags: UIKeyModifierFlags) -> Set<ModifierKey> {
        var result = Set<ModifierKey>()
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.alternate) { result.insert(.option) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.command) { result.insert(.command) }
        return result
    }
    #else
    private func heldModifiers(from flags: NSEvent.ModifierFlags) -> Set<ModifierKey> {
        var result = Set<ModifierKey>()
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.command) { result.insert(.command) }
        return result
    }

    private func keysym(for event: NSEvent) -> UInt32? {
        if let special = Keysym.special(forKeyCode: event.keyCode) { return special }
        let flags = event.modifierFlags
        let base = event.charactersIgnoringModifiers ?? ""
        var text = event.characters ?? ""
        let ignoreOptionCharacters = flags.contains(.option) && (secureInput || info.dialect != .apple)
        if flags.contains(.command) || flags.contains(.control) || ignoreOptionCharacters {
            text = flags.contains(.shift) ? base.uppercased() : base.lowercased()
        } else if let scalar = text.unicodeScalars.first, scalar.value < 0x20 || scalar.value == 0x7f {
            text = base
        }
        guard let scalar = text.unicodeScalars.first else { return nil }
        return Keysym.character(scalar)
    }
    #endif

    #if os(iOS)
    private func macKey(for key: UIKey) -> MacKey? {
        let typed = keysym(for: key)
        guard let keyCode = MacKey.keyCode(for: key.keyCode, type: keyboardType),
            info.platform != .pc || ![.keyboardPrintScreen, .keyboardScrollLock, .keyboardPause].contains(key.keyCode)
        else {
            return typed.map { MacKey(keyCode: nil, keysym: $0) }
        }
        return MacKey(keyCode: keyCode, keysym: typed ?? 0)
    }

    private func keysym(for key: UIKey) -> UInt32? {
        if let special = Keysym.special(for: key.keyCode) { return special }
        let flags = key.modifierFlags
        let base = key.charactersIgnoringModifiers
        var text: String
        let ignoreOptionCharacters = flags.contains(.alternate) && (secureInput || info.dialect != .apple)
        if flags.contains(.command) || flags.contains(.control) || ignoreOptionCharacters {
            if flags.contains(.shift) {
                let typed = key.characters
                if !ignoreOptionCharacters, let scalar = typed.unicodeScalars.first, scalar.value >= 0x20, scalar.value != 0x7f {
                    text = typed.uppercased()
                } else {
                    text = base.uppercased()
                }
            } else {
                text = base.lowercased()
            }
        } else {
            let typed = key.characters
            if let scalar = typed.unicodeScalars.first, scalar.value >= 0x20, scalar.value != 0x7f {
                text = typed
            } else {
                text = base
            }
            if text.count == 1, text.first?.isLetter == true {
                let cased = flags.contains(.shift) != capsLockEngaged ? text.uppercased() : text.lowercased()
                if cased.count == 1 { text = cased }
            }
        }
        guard let scalar = text.unicodeScalars.first else { return nil }
        return Keysym.character(scalar)
    }

    #endif

    private func startRepeat(_ key: MacKey, id: Int) {
        stopRepeat()
        repeatTask = Task { [weak self] in
            try? await Task.sleep(seconds: 0.45)
            while !Task.isCancelled {
                guard let self, self.pressedKeys[id] == key else { return }
                self.send(key, down: true)
                try? await Task.sleep(seconds: 0.04)
            }
        }
    }

    private func stopRepeat() {
        repeatTask?.cancel()
        repeatTask = nil
    }

    private func send(_ key: MacKey, down: Bool) {
        pipeline.noteKeyboardInput()
        let keyboardType = keyboardType
        dispatchInput(cancelsPendingPaste: down) { session in
            session.sendKey(key, keyboardType: keyboardType, down: down)
        }
    }


    func setDebugOverlayVisible(_ visible: Bool) {
        guard isDebugOverlayVisible != visible else { return }
        isDebugOverlayVisible = visible
        updateDebugSampling()
    }

    private func updateDebugSampling() {
        let shouldRun = phase == .connected && !sceneInBackground && (isDebugOverlayVisible || AppSettings.shared.collectDiagnostics)
        if shouldRun {
            guard diagnosticsSamplingTask == nil else { return }
            if !debugInfo.isRunning.load(ordering: .relaxed) {
                debugInfo.start()
            }
            diagnosticsSamplingTask = Task { [weak self] in
                while !Task.isCancelled, let self {
                    await self.sampleDebugInfoAsync()
                    try? await Task.sleep(seconds: 1)
                }
            }
        } else {
            stopDebugSampling()
        }
    }

    private func stopDebugSampling() {
        diagnosticsSamplingTask?.cancel()
        diagnosticsSamplingTask = nil
        if debugInfo.isRunning.load(ordering: .relaxed) {
            debugInfo.stop()
        }
    }

    func sampleDebugInfo() {
        Task { [weak self] in
            await self?.sampleDebugInfoAsync()
        }
    }

    private func sampleDebugInfoAsync() async {
        let sampledSession = phase == .connected ? session : nil
        let statistics: SessionStatistics?
        if let sampledSession {
            statistics = await Task.detached(priority: .utility) {
                sampledSession.statistics()
            }.value
            guard !Task.isCancelled, phase == .connected,
                let currentSession = session,
                (currentSession as AnyObject) === (sampledSession as AnyObject)
            else { return }
        } else {
            statistics = nil
        }
        if let rtt = statistics?.roundTripMilliseconds {
            lastKnownRoundTripMilliseconds = rtt
        }
        applyDebugSample(statistics)
    }

    private func applyDebugSample(_ statistics: SessionStatistics?) {
        let network = sessionNetworkConfiguration ?? networkConfiguration
        let videoMode: String? = usesHighPerformance
            ? (network.usesCoreDevice ? "coreDevice" : "remoteDesktop")
            : nil
        let audio = sink?.audioTelemetry
        let context = DebugInfoMonitor.SampleContext(
            videoCodec: isVideo ? info.videoCodec : nil,
            pixelFormat: isVideo ? pipeline.pixelFormatFourCC : nil,
            networkQuality: network.quality.rawValue,
            videoMode: videoMode,
            bands: isVideo ? network.bands : nil,
            jitterHoldMs: isVideo ? pipeline.jitterHoldMilliseconds : nil,
            drawableWaitMs: pipeline.drawableWaitMilliseconds,
            droppedFrames: isVideo ? pipeline.droppedFrameCount : nil,
            audioTargetMs: audio?.targetMilliseconds,
            audioSlackMs: audio?.slackMilliseconds,
            audioUnderruns: audio?.underrunCount,
            audioSkips: audio?.skipCount,
            audioConceals: audio?.concealCount,
            audioLostPackets: audio?.lostPackets
        )
        debugInfo.sample(statistics, context: context)
    }
}

@Perceptible
final class SessionActivity {
    static let shared = SessionActivity()
    @PerceptionIgnored private var active = Set<ObjectIdentifier>()
    @PerceptionIgnored private var open = Set<ObjectIdentifier>()
    private(set) var hasActiveSessions = false
    #if os(macOS)
    @PerceptionIgnored private var activity: (any NSObjectProtocol)?
    #endif

    func set(_ controller: AnyObject, active isActive: Bool, open isOpen: Bool) {
        let id = ObjectIdentifier(controller)
        if isActive {
            active.insert(id)
        } else {
            active.remove(id)
        }
        if isOpen {
            open.insert(id)
        } else {
            open.remove(id)
        }
        updateState()
    }

    func remove(_ id: ObjectIdentifier) {
        active.remove(id)
        open.remove(id)
        updateState()
    }

    private func updateState() {
        let hasOpen = !open.isEmpty || !active.isEmpty
        if hasOpen != hasActiveSessions {
            hasActiveSessions = hasOpen
        }
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = !active.isEmpty
        #else
        if active.isEmpty, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        } else if !active.isEmpty, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Screen Sharing session")
        }
        #endif
    }
}

nonisolated final class SessionEventSink: @unchecked Sendable {
    private let lock = NSLock()
    private weak var controller: SessionController?
    private let pipeline: DisplayPipeline
    private let sessionGeneration: UInt64
    private let debugInfo: DebugInfoMonitor
    private var detached = false
    private var decoder: VideoDecoder!
    private var audioPlayer: AudioPlayer?
    private var isVideo = false
    private var sceneInBackground = false
    private var loggedUnknownCursors: Set<UInt64> = []
    weak var session: (any RemoteSession)?

    @MainActor
    init(controller: SessionController, pipeline: DisplayPipeline, sessionGeneration: UInt64) {
        self.controller = controller
        self.pipeline = pipeline
        self.sessionGeneration = sessionGeneration
        debugInfo = controller.debugInfo
        decoder = VideoDecoder(
            output: { [weak self] frame in self?.sessionDecodedVideo(frame) },
            failure: { [weak self] in self?.session?.requestKeyframe() },
            unsupported: { [weak self] hdr, error in self?.onMain { $0.videoDecodingFailed(error, hdr: hdr) } }
        )
    }

    func detach() {
        lock.lock()
        detached = true
        let player = audioPlayer
        audioPlayer = nil
        lock.unlock()
        player?.stop()
        decoder.reset()
    }

    private var isDetached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return detached
    }

    func setSceneInBackground(_ background: Bool) {
        session?.setVisible(!background)
        decoder.setSuspended(background)
        lock.lock()
        sceneInBackground = background
        audioPlayer?.setInBackground(background)
        lock.unlock()
    }

    var keepsAppRunning: Bool {
        lock.lock()
        let player = audioPlayer
        lock.unlock()
        return player?.isPlaying ?? false
    }

    var audioTelemetry: AudioPlayer.Telemetry? {
        lock.lock()
        let player = audioPlayer
        lock.unlock()
        return player?.telemetrySnapshot()
    }

    private func onMain(_ body: @escaping @MainActor (SessionController) -> Void) {
        guard !isDetached else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isDetached, let controller = self.controller else { return }
            body(controller)
        }
    }

    private func pictureReady(_ picture: Int, arrival: CFTimeInterval, capture: CFTimeInterval?, composed: CFTimeInterval?) {
        guard !isDetached, debugInfo.isRunning.load(ordering: .relaxed) else { return }
        debugInfo.pictureReady(picture, arrival: arrival, capture: capture, composed: composed)
    }

    func sessionPhaseChanged(_ phase: SessionPhase) {
        guard !isDetached else { return }
        onMain { $0.handle(phase: phase) }
    }

    func sessionNeedsFramebuffer(width: Int, height: Int) throws -> Framebuffer? {
        guard !isDetached else { return nil }
        let framebuffer = try Framebuffer(width: width, height: height)
        lock.lock()
        let isDetachedNow = detached
        let video = isVideo
        lock.unlock()
        guard !isDetachedNow else { return nil }
        pipeline.attachFramebuffer(framebuffer, generation: sessionGeneration)
        if video {
            pipeline.beginVideo(generation: sessionGeneration)
        }
        onMain { $0.handle(screenWidth: width, height: height, video: video, resized: true) }
        return framebuffer
    }

    func sessionFramebufferUpdated(_ dirtyRect: CGRect, arrival: CFTimeInterval) {
        guard !isDetached else { return }
        do {
            if let picture = try pipeline.updateFramebuffer(dirtyRect, generation: sessionGeneration) {
                pictureReady(picture, arrival: arrival, capture: nil, composed: nil)
            }
        } catch {
            onMain { $0.drawingFailed(error) }
        }
    }

    func sessionFramebufferUpdated(_ dirtyRects: [CGRect], arrival: CFTimeInterval) {
        guard !isDetached else { return }
        do {
            if let picture = try pipeline.updateFramebuffer(dirtyRects, generation: sessionGeneration) {
                pictureReady(picture, arrival: arrival, capture: nil, composed: nil)
            }
        } catch {
            onMain { $0.drawingFailed(error) }
        }
    }

    func sessionVideoFormatChanged(_ format: VideoFormat) {
        guard !isDetached else { return }
        decoder.setFormat(format)
        sessionVideoStarted()
        onMain { $0.handle(videoFormat: format) }
    }

    func sessionVideoStarted() {
        lock.lock()
        if detached {
            lock.unlock()
            return
        }
        let started = !isVideo
        isVideo = true
        lock.unlock()
        guard started else { return }
        pipeline.beginVideo(generation: sessionGeneration)
        let size = pipeline.screenSize
        onMain { $0.handle(screenWidth: size.width, height: size.height, video: true, resized: false) }
    }

    func sessionVideoStopped(failure: MediaFailure?) {
        lock.lock()
        if detached {
            lock.unlock()
            return
        }
        isVideo = false
        let player = audioPlayer
        audioPlayer = nil
        lock.unlock()
        decoder.reset()
        player?.stop()
        pipeline.endVideo(generation: sessionGeneration)
        let size = pipeline.screenSize
        onMain { controller in
            controller.handle(screenWidth: size.width, height: size.height, video: false, resized: false)
            if let failure {
                controller.handleVideoFailure(failure)
            }
        }
    }

    func sessionReceivedVideo(_ unit: VideoAccessUnit) {
        guard !isDetached else { return }
        decoder.decode(unit)
    }

    func sessionDecodedVideo(_ frame: DecodedVideoFrame) {
        guard !isDetached else { return }
        let timing = frame.timing
        pipeline.setVideoFrame(frame, generation: sessionGeneration) { [weak self] picture in
            self?.pictureReady(picture, arrival: timing.arrival, capture: timing.capture, composed: timing.composed)
        }
    }

    func sessionAudioFormatChanged(_ format: AudioFormat) {
        guard !isDetached else { return }
        let player: AudioPlayer?
        do {
            player = try AudioPlayer(
                format: format,
                failed: { [weak self] error in self?.onMain { $0.audioFailed(error) } },
                stopped: { [weak self] in self?.onMain { $0.closeIfSuspending() } }
            )
        } catch {
            player = nil
            onMain { $0.audioFailed(error) }
        }
        lock.lock()
        if detached {
            lock.unlock()
            player?.stop()
            return
        }
        let previous = audioPlayer
        audioPlayer = player
        player?.setInBackground(sceneInBackground)
        lock.unlock()
        previous?.stop()
    }

    func sessionMicrophoneChanged(_ format: AudioFormat?) {
        guard !isDetached else { return }
        onMain { $0.handle(microphone: format) }
    }

    func sessionReceivedAudio(_ unit: AudioAccessUnit) {
        lock.lock()
        guard !detached, let player = audioPlayer else {
            lock.unlock()
            return
        }
        lock.unlock()
        player.enqueue(unit)
    }

    func sessionDisplaysChanged(_ displays: [RemoteDisplay], selection: DisplaySelection) {
        guard !isDetached else { return }
        onMain { $0.handle(displays: displays, selection: selection) }
    }

    func sessionScreenLockChanged(_ locked: Bool) {
        guard !isDetached else { return }
        onMain { $0.handle(screenLocked: locked) }
    }

    func sessionCursorChanged(_ cursor: CursorShape?) {
        guard !isDetached else { return }
        pipeline.setCursor(cursor, generation: sessionGeneration)
        let kind = cursor?.kind
        let unknownSummary: (key: UInt64, width: Int, height: Int, hotspotX: Int, hotspotY: Int)?
        if let cursor, kind == nil {
            let width = cursor.image.width
            let height = cursor.image.height
            let hotspotX = Int(cursor.hotspot.x.rounded())
            let hotspotY = Int(cursor.hotspot.y.rounded())
            let key = (UInt64(width & 0xffff) << 48)
                ^ (UInt64(height & 0xffff) << 32)
                ^ (UInt64(hotspotX & 0xffff) << 16)
                ^ UInt64(hotspotY & 0xffff)
            lock.lock()
            let shouldLog = loggedUnknownCursors.count < 64 && loggedUnknownCursors.insert(key).inserted
            lock.unlock()
            unknownSummary = shouldLog ? (key, width, height, hotspotX, hotspotY) : nil
        } else {
            unknownSummary = nil
        }
        if let unknownSummary {
            Diagnostics.record(category: "cursor", event: "unknown_shape", fields: [
                "key": String(unknownSummary.key, radix: 16),
                "width": "\(unknownSummary.width)",
                "height": "\(unknownSummary.height)",
                "hotspotX": "\(unknownSummary.hotspotX)",
                "hotspotY": "\(unknownSummary.hotspotY)",
            ])
        }
        onMain { $0.handle(cursorKind: kind) }
    }

    func sessionModeChanged(_ mode: SessionMode) {
        guard !isDetached else { return }
        onMain { $0.handle(mode: mode) }
    }

    func sessionCapabilitiesChanged(_ capabilities: SessionCapabilities) {
        guard !isDetached else { return }
        onMain { $0.handle(capabilities: capabilities) }
    }

    func sessionClipboardReceived(_ content: ClipboardContent) {
        guard !isDetached else { return }
        let fingerprint = ClipboardAccess.normalizedFingerprint(content)
        onMain { $0.handle(clipboard: content, fingerprint: fingerprint) }
    }

    func sessionCursorMoved(x: Int, y: Int) {
        guard !isDetached else { return }
        onMain { $0.handle(cursorMovedTo: CGPoint(x: x, y: y)) }
    }

    func sessionKeyboardSourceChanged(_ source: String?, secureInput: Bool) {
        guard !isDetached else { return }
        onMain { $0.handle(keyboardSource: source, secureInput: secureInput) }
    }

    func sessionEvent(_ event: SessionEvent) {
        guard !isDetached else { return }
        onMain { $0.handle(event: event) }
    }

    func sessionFileTransferProgress(id: Int64, transferred: Int64, total: Int64) {
        guard !isDetached else { return }
        onMain { $0.handleTransferProgress(id: id, transferred: transferred, total: total) }
    }

    func sessionFileTransferFinished(id: Int64, name: String?, error: FileTransferError?) {
        guard !isDetached else { return }
        onMain { $0.handleTransferFinished(id: id, name: name, error: error) }
    }

    func sessionDeviceInfo(_ device: DeviceInfo) {
        guard !isDetached else { return }
        onMain { $0.handle(device: device) }
    }

    func sessionDropDestination(id: Int64, path: String) {
        guard !isDetached else { return }
        onMain { $0.handleDropDestination(id: id, path: path) }
    }

    func sessionRemoteDragChanged(_ items: [RemoteDragItem], image: Data?) {
        guard !isDetached else { return }
        onMain { $0.handleRemoteDrag(items, image: image) }
    }

    func sessionInfoChanged(_ info: SessionInfo) {
        guard !isDetached else { return }
        onMain { $0.handle(info: info) }
    }
}
