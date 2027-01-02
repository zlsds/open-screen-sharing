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
    var failure: SessionFailure?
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

    let uid = UUID()
    let id: Int64
    let direction: Direction
    var name: String
    var transferred: Int64 = 0
    var total: Int64 = 0
    var state: State = .running
    var scopedURLs: [URL] = []
    var temporaryURLs: [URL] = []
    var localURL: URL?
    var isCancelling = false

    var isActive: Bool { state == .running }
}

struct RemoteDragOffer {
    let items: [RemoteDragItem]
    let image: CGImage?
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
        UIDevice.current.userInterfaceIdiom == .pad || DeviceModel.isDuo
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
    let local = LocalSessionState()
    private(set) var phase: SessionPhase = .idle {
        didSet {
            switch phase {
            case .reconnecting:
                local.isRecoveringReconnect = true
            case .connected, .disconnected, .failed, .idle:
                local.isRecoveringReconnect = false
            case .connecting, .authenticating, .waitingForPermission, .choosingSession, .preparingCursors:
                break
            }
            SessionActivity.shared.set(self, active: !local.isHeadlessFileTransfer && phase.isActive, open: !local.isHeadlessFileTransfer && Self.isOpenPhase(phase), computerID: computerID)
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

    func setPhaseState(_ newPhase: SessionPhase) {
        phase = newPhase
    }

    func setHDREnabledState(_ enabled: Bool) {
        hdrEnabled = enabled
    }

    func setPointerPositionState(_ point: CGPoint) {
        pointerPosition = point
    }

    private(set) var mode: SessionMode = .control
    private(set) var displays: [RemoteDisplay] = []
    private(set) var displaySelection: DisplaySelection = .display(1)
    private(set) var capabilities: SessionCapabilities = []
    private(set) var usesHighPerformance: Bool
    private(set) var preferPhysicalDisplay = false
    private(set) var quality: SessionQuality = .adaptive
    var networkConfiguration = NetworkConfiguration()
    private(set) var clipboardSharing = true
    var info: SessionInfo
    @PerceptionIgnored private var keyboardSources: [MacInputSource] = []
    @PerceptionIgnored private var keyboardSourceID: String?
    private(set) var secureInput = false
    private(set) var imageSize: CGSize = .zero
    private(set) var picture = ScreenPicture.none
    private(set) var isVideo = false
    private(set) var resolutionScale = VirtualDisplayMode.defaultResolutionScale
    private(set) var hdrEnabled = false
    @PerceptionIgnored var hdrPreference = false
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
    var debugOverlaySize: CGSize = .zero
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
    var isKeyboardVisible = false
    #if os(iOS)
    var sessionGeometry = SessionGeometry()

    var hasInputArea: Bool {
        if sessionGeometry.division != nil { return sessionGeometry.horizontalFold != nil }
        if isUnfoldedPhonePortrait { return false }
        return mode.controls && sessionGeometry.size.height > sessionGeometry.size.width
    }

    var inputBarCommands: Set<SessionCommand> { hasInputArea ? [.keyboard, .quickInput] : [] }

    var softwareKeyboard: SoftwareKeyboard?
    var softwareKeyboardHeight: CGFloat = 0
    var keyboardPresentation = KeyboardPresentationState.hidden
    var keyboardDockMode: KeyboardDockMode {
        keyboardPresentation.effectiveDockMode(usesHardwareKeyboard: usesHardwareKeyboard)
    }
    #if DEBUG
    var isComposing = false
    #endif
    #endif
    #if os(iOS)
    private(set) var usesHardwareKeyboard = GCKeyboard.coalesced != nil
    #else
    private(set) var usesHardwareKeyboard = false
    #endif
    var stickyModifiers: Set<ModifierKey> = []
    private(set) var lockedModifiers: Set<ModifierKey> = []
    private(set) var pressedModifiers: Set<ModifierKey> = []
    var credentialPrompt: CredentialPrompt? {
        didSet {
            if (credentialPrompt == nil) != (oldValue == nil) {
                handleBiometricCompetingPromptChanged()
                if credentialPrompt != nil {
                    invalidatePendingAppSearch()
                    cancelRemoteSwitcherChordIfActive()
                }
            }
        }
    }
    @PerceptionIgnored private(set) var computerID: UUID?
    var alert: AlertState? {
        didSet {
            if (alert == nil) != (oldValue == nil) {
                handleBiometricCompetingPromptChanged()
                if alert != nil {
                    invalidatePendingAppSearch()
                    cancelRemoteSwitcherChordIfActive()
                }
            }
        }
    }
    private(set) var isClosing = false
    private(set) var dropTarget: DropTarget?
    var isShowingResolution = false
    var isCustomizingToolbar = false
    var isEditingQuickInputs = false
    let debugInfo = DebugInfoMonitor()
    @PerceptionIgnored private var transfers: [FileTransfer] = [] {
        didSet {
            syncFileTransfers()
            updateTransferTask()
        }
    }
    @PerceptionIgnored var currentCursorHasBitmap = false
    #if os(iOS)
    @PerceptionIgnored var autoKeyboardNonTextConfirmTask: Task<Void, Never>?
    @PerceptionIgnored var autoKeyboardSecureInputConfirmTask: Task<Void, Never>?
    #endif
    @PerceptionIgnored var remotePointerVisible = true
    @PerceptionIgnored private var suppressCursorForNativeTouch = true
    @PerceptionIgnored private var reportedClipboardNotRestored = false
    @PerceptionIgnored var readingClipboard = false
    @PerceptionIgnored private var decidedClipboardSharing = false

    let pipeline = DisplayPipeline()
    #if os(iOS)
    @PerceptionIgnored weak var screen: RemoteScreenUIView?
    #else
    @PerceptionIgnored weak var screen: RemoteScreenNSView?
    #endif
    var toolbarHandleFrame: CGRect? {
        didSet {
            if toolbarHandleFrame != oldValue {
                updatePointerInLockResumeRegion()
            }
            if toolbarHandleFrame == nil || activeSystemPointerLocation != nil {
                refreshPointerNearToolbarHandle()
            }
        }
    }
    var toolbarBarFrame: CGRect? {
        didSet {
            if toolbarBarFrame != oldValue {
                updatePointerInLockResumeRegion()
            }
        }
    }
    @PerceptionIgnored var lastSystemPointerLocation: CGPoint? {
        didSet {
            if lastSystemPointerLocation != oldValue {
                updatePointerInLockResumeRegion()
            }
        }
    }
    private(set) var pointerInLockResumeRegion = false
    @PerceptionIgnored private var activeSystemPointerLocation: CGPoint?
    @PerceptionIgnored private var wokenToolbarHandleFrame: CGRect?
    private var pointerLockHasLocked = false
    let store = ComputerStore.shared
    @PerceptionIgnored var onClose: () -> Void = {}

    @PerceptionIgnored var session: (any RemoteSession)?
    @PerceptionIgnored var sink: SessionEventSink?
    @PerceptionIgnored private var dragID: Int64?
    @PerceptionIgnored private var drops: [Int64: DropDelivery] = [:]
    @PerceptionIgnored private(set) var remoteDragOffer: RemoteDragOffer?
    @PerceptionIgnored private var promisedFiles: [Int64: PromisedFile] = [:]
    @PerceptionIgnored var holdsPointer = false
    @PerceptionIgnored private var remoteDragActive = false
    var credentials: SessionCredentials?
    @PerceptionIgnored var pressedKeys: [Int: MacKey] = [:]
    @PerceptionIgnored var sentModifiers: [ModifierKey: MacKey] = [:]
    @PerceptionIgnored var commandTapPending = false
    #if os(iOS)
    @PerceptionIgnored private var appSwitcherChord = AppSwitcherChord()
    #endif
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
    @PerceptionIgnored var keyboardType = MacKeyboardType.ansi
    @PerceptionIgnored private(set) var pointerPosition = CGPoint.zero
    @PerceptionIgnored private(set) var pointerButtons: PointerButtons = []
    @PerceptionIgnored var clickCount = 0
    @PerceptionIgnored private var lastPress: (buttons: PointerButtons, position: CGPoint, time: TimeInterval)?
    @PerceptionIgnored private var pointerModifiers: Set<ModifierKey> = []
    @PerceptionIgnored var nativeTouchIDs: Set<Int64> = []
    @PerceptionIgnored var lastPointerMoveTime: TimeInterval = 0
    @PerceptionIgnored private var displayArea = CGSize.zero
    @PerceptionIgnored private var hasMeasuredViewDisplayArea = false
    @PerceptionIgnored private(set) var windowSize: CGSize?
    @PerceptionIgnored private var displayScale: CGFloat = 2
    @PerceptionIgnored private var screenSize = CGSize.zero
    @PerceptionIgnored private var screenRefreshRate = 60
    private let virtualDisplayRequests = VirtualDisplayRequests()
    @PerceptionIgnored private var virtualDisplayRenegotiationPlanner = VirtualDisplayRenegotiationPlanner()
    @PerceptionIgnored private var virtualDisplayDebounceTask: Task<Void, Never>?
    @PerceptionIgnored private var virtualDisplayWidthMultiple = 1
    @PerceptionIgnored private(set) var sceneInBackground = false
    @PerceptionIgnored private var keepsAlive = false
    @PerceptionIgnored private var reversesScrolling = false
    @PerceptionIgnored var screenVisible = true
    @PerceptionIgnored var localScreensAsleep = false
    @PerceptionIgnored nonisolated(unsafe) private var screenSleepObservers: [any NSObjectProtocol] = []
    @PerceptionIgnored private var activeWhenBackgrounded = false
    #if os(iOS)
    @PerceptionIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    @PerceptionIgnored private var transferTask: ContinuedTask?
    @PerceptionIgnored private var transferTaskIDs: Set<UUID> = []
    #endif
    @PerceptionIgnored var reconnectsOnReturn = false
    @PerceptionIgnored var restartsHighPerformanceOnReturn = false
    @PerceptionIgnored var hasConnected = false
    private struct FastRouteFallback {
        var credentials: SessionCredentials
        var primaryEndpoints: [ComputerEndpoint]
        var fallbackEndpoints: [ComputerEndpoint]
        var keepsAlive: Bool
        var disablesUDP: Bool
    }

    /// Optional shared reference to the app-level `AvailabilityMonitor` so multi-endpoint connects
    /// can consult fresh per-path reachability hints before issuing a redundant `ResolveRoute` probe.
    static weak var availabilityMonitor: AvailabilityMonitor?
    private static var sharedCursorAssetsCache: [String: MacCursorAssets] = [:]

    @PerceptionIgnored private var cursorAssets: MacCursorAssets?
    @PerceptionIgnored private var cursorAssetsAttempted = false
    @PerceptionIgnored private var pendingFastRouteFallback: FastRouteFallback?
    @PerceptionIgnored private var microphoneFormat: AudioFormat?
    @PerceptionIgnored private var microphone: MicrophoneSender?
    @PerceptionIgnored var reconnectAttempts = 0
    @PerceptionIgnored var reconnectTask: Task<Void, Never>?
    @PerceptionIgnored private var chosenDisplay: DisplaySelection?
    @PerceptionIgnored private var restoresDisplay = false
    @PerceptionIgnored private var assistCursorShown = false
    @PerceptionIgnored private var highPerformanceStartPending = false
    @PerceptionIgnored private var awaitsVirtualDisplay = false {
        didSet {
            pipeline.setHoldsVideo(awaitsVirtualDisplay)
            if oldValue && !awaitsVirtualDisplay {
                debugInfo.resetVideoPendingFrames()
                sink?.videoHoldDidEnd()
            }
        }
    }
    @PerceptionIgnored private var clipboardInitialSyncDeferred = false
    @PerceptionIgnored private var clipboardInitialSyncFallbackTask: Task<Void, Never>?
    @PerceptionIgnored private var cursorAssetsDeferredUntilPicture = false
    @PerceptionIgnored private var cursorAssetsFallbackTask: Task<Void, Never>?
    @PerceptionIgnored private var virtualDisplayHoldWatchdogTask: Task<Void, Never>?
    @PerceptionIgnored private var awaitsResolutionChange = false {
        didSet {
            if awaitsResolutionChange != oldValue {
                pipeline.setWaitsForDisplay(awaitsResolutionChange)
                if oldValue && !awaitsResolutionChange {
                    debugInfo.resetVideoPendingFrames()
                }
            }
        }
    }
    private(set) var hasPicture = false
    @PerceptionIgnored private var isScrollGliding = false

    @PerceptionIgnored private var server: ServerAuthentication?
    @PerceptionIgnored var activeAddress: ComputerAddress
    @PerceptionIgnored private var probeTask: Task<Void, Never>?
    @PerceptionIgnored private var trustedFingerprint = ""
    @PerceptionIgnored private var preConnectionPinnedFingerprint = ""
    @PerceptionIgnored private var allowsUnverifiedLogin = false
    @PerceptionIgnored private var passwordUpdate = PasswordUpdate.keep
    @PerceptionIgnored private var usedSavedPassword = false
    @PerceptionIgnored private var device: DeviceInfo?

    init(route: SessionRoute, headlessFileTransfer: Bool = false) {
        self.route = route
        local.isHeadlessFileTransfer = headlessFileTransfer
        screenVisible = !headlessFileTransfer
        activeAddress = route.address
        title = route.name
        info = SessionInfo(remoteProtocol: route.remoteProtocol, platform: route.knownPlatform)
        computerID = route.computerID
        server = route.server
        device = route.model.map { DeviceInfo(model: $0, enclosureColor: "") }
        usesHighPerformance = !headlessFileTransfer && route.remoteProtocol == .vnc && route.usesHighPerformance
        let initialStored = route.computerID.flatMap { store.stored($0) }
        preferPhysicalDisplay = initialStored?.preferPhysicalDisplay ?? false
        windowSize = initialStored?.memory.windowSize
        debugInfo.configureDiagnostics(sessionID: UUID().uuidString, title: route.name)
        local.diagnosticsSettingsObserver = NotificationCenter.default.addObserver(
            forName: AppSettings.diagnosticsSettingsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateDebugSampling()
            }
        }
        local.biometricSettingsObserver = NotificationCenter.default.addObserver(
            forName: AppSettings.biometricSettingsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleBiometricSettingsChanged()
            }
        }
        local.biometricCredentialsObserver = NotificationCenter.default.addObserver(
            forName: BiometricUnlock.credentialsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleBiometricCredentialsChanged()
            }
        }
        virtualDisplayRequests.onIdle = { [weak self] in self?.virtualDisplayDidSettle() }
        #if os(iOS)
        local.pasteboardObserver = NotificationCenter.default.addObserver(
            forName: UIPasteboard.changedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pasteboardDidChange()
            }
        }
        #else
        let workspace = NSWorkspace.shared.notificationCenter
        local.workspaceNotificationCenter = workspace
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
        local.pathObserverID = NetworkPathMonitor.shared.addObserver { [weak self] snapshot, previous in
            self?.handleNetworkPathChange(snapshot, previous: previous)
        }
        NetworkConfiguration.refreshActiveLocalSubnetsAsync()
    }

    deinit {
        let activityID = ObjectIdentifier(self)
        let screenshotToastID = local.screenshotToastID
        let observerID = local.pathObserverID
        Task { @MainActor in
            SessionActivity.shared.remove(activityID)
            ScreenshotToastCenter.shared.remove(for: screenshotToastID)
            if let observerID {
                NetworkPathMonitor.shared.removeObserver(observerID)
            }
        }
        if let observer = local.diagnosticsSettingsObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = local.biometricSettingsObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = local.biometricCredentialsObserver { NotificationCenter.default.removeObserver(observer) }
        #if os(iOS)
        if let observer = local.pasteboardObserver { NotificationCenter.default.removeObserver(observer) }
        #else
        if let workspace = local.workspaceNotificationCenter {
            for observer in screenSleepObservers { workspace.removeObserver(observer) }
        }
        #endif
    }


    @PerceptionIgnored private var hasStarted = false

    @MainActor
    func startFastConnect(screenSize: CGSize, screenScale: CGFloat, isPhone: Bool) {
        if displayArea == .zero,
            screenSize.width.isFinite, screenSize.height.isFinite,
            screenSize.width > 0, screenSize.height > 0
        {
            let sanitizedScale = (screenScale.isFinite && screenScale > 0) ? max(1, screenScale) : 2
            self.screenSize = screenSize
            self.displayScale = sanitizedScale
            self.displayArea = (isPhone && screenSize.height > screenSize.width)
                ? SmartVirtualDisplayPolicy.portraitBaseLogicalSize
                : screenSize
        }
        start()
    }

    func start() {
        guard !hasStarted, !isClosing, session == nil, probeTask == nil, credentialPrompt == nil else { return }
        if case .failed(let failure) = phase, failure.kind == .drawingFailed { return }
        hasStarted = true
        local.steppedDownToCoreDevice = false
        local.mode5RecoveryProbesThisPath = 0
        local.inPlaceMediaRestartAttempts = 0
        local.silentEndpoints.removeAll()
        local.lastSilentEndpointKey = nil
        local.isRecoveringReconnect = false
        let stored = computerID.flatMap { store.stored($0) }
        if let stored {
            restore(stored.memory)
            device = device ?? stored.device
            usesHighPerformance = !local.isHeadlessFileTransfer && stored.usesHighPerformance
            preferPhysicalDisplay = stored.preferPhysicalDisplay
            keyboardSources = stored.keyboardSources.map(MacInputSource.init(id:))
            trustedFingerprint = stored.trustedFingerprint
            preConnectionPinnedFingerprint = stored.trustedFingerprint
        } else {
            preferPhysicalDisplay = false
            preConnectionPinnedFingerprint = ""
        }
        if local.isHeadlessFileTransfer {
            usesHighPerformance = false
            clipboardSharing = false
            receivesAudio = false
            sendsAudio = false
            hdrPreference = false
            hdrEnabled = false
            decidedClipboardSharing = true
        } else if !decidedClipboardSharing {
            decidedClipboardSharing = true
        }
        refreshUnlockPasswordState()
        if route.pinnedEndpointID != nil {
            guard let pinnedEndpoint = route.selectedEndpoint(in: stored?.endpoints) else {
                phase = .failed(.missingSelectedAddress)
                return
            }
            activeAddress = pinnedEndpoint.address
            local.activeEndpointID = pinnedEndpoint.id
            networkConfiguration = pinnedEndpoint.networkConfiguration
        } else {
            networkConfiguration = stored?.networkConfiguration ?? NetworkConfiguration()
        }
        local.streamBandMode = networkConfiguration.resolvedStreamBandMode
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

    var effectiveTrustedFingerprint: String {
        allowsUnverifiedLogin ? "" : trustedFingerprint
    }

    /// True when actual server info has been received from an authenticated Apple Mac peer
    /// (never default SessionInfo or unverified login). When both peer and pinned fingerprints
    /// are present, they must match; protocols without a TLS peer fingerprint (e.g. Kerberos /
    /// SRP-36 / Apple DH) or first verified connections are allowed once authenticated.
    var isPeerAuthenticatedForBiometricUnlock: Bool {
        guard info.hasServerInfo,
              info.dialect == .apple,
              info.platform == .mac,
              !allowsUnverifiedLogin
        else { return false }
        let peerFP = info.fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        let pinnedFP = preConnectionPinnedFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !peerFP.isEmpty, !pinnedFP.isEmpty {
            return peerFP == pinnedFP
        }
        return true
    }

    func configuredEndpoints() -> [ComputerEndpoint] {
        let computer = computerID.flatMap { store.computer($0) }
        if route.pinnedEndpointID != nil {
            return route.selectedEndpoint(in: computer?.endpoints).map { [$0] } ?? []
        }
        return computer?.endpoints ?? [ComputerEndpoint(address: route.address, networkConfiguration: networkConfiguration)]
    }

    private func askForCredentials(username: String, failure: SessionFailure? = nil) {
        phase = .connecting
        let endpoints = configuredEndpoints()
        guard let target = endpoints.first else {
            phase = .failed(.missingSelectedAddress)
            return
        }
        if let server, failure != nil || endpoints.count <= 1 {
            let endpoint: ComputerEndpoint
            if failure == nil || route.pinnedEndpointID != nil {
                activeAddress = target.address
                local.activeEndpointID = target.id
                networkConfiguration = target.networkConfiguration
                endpoint = target
            } else {
                endpoint = ComputerEndpoint(
                    id: local.activeEndpointID ?? computerID ?? UUID(),
                    address: activeAddress,
                    networkConfiguration: networkConfiguration
                )
            }
            presentCredentialPrompt(
                for: server,
                endpoint: endpoint,
                viaProxyTunnel: local.isProxyTunnel,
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
                    local.activeEndpointID = resolved.endpoint.id
                    local.isProxyTunnel = resolved.viaProxyTunnel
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
        probeTask = Task { [weak self, route] in
            let result = await ServerProber.probe(host: target.address.host, port: target.address.port, remoteProtocol: route.remoteProtocol)
            guard let self, !Task.isCancelled else { return }
            probeTask = nil
            guard phase == .connecting else { return }
            switch result {
            case .success(let probed):
                let resolved = ComputerEndpoint(id: target.id, address: probed.address, networkConfiguration: target.networkConfiguration)
                activeAddress = resolved.address
                local.activeEndpointID = resolved.id
                local.isProxyTunnel = probed.viaProxyTunnel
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
            form: form, username: username, remembers: usedSavedPassword, failure: failure,
            server: ProbedServer(
                address: endpoint.address, remoteProtocol: route.remoteProtocol, authentication: server, fingerprint: trustedFingerprint,
                viaProxyTunnel: viaProxyTunnel),
            computerID: computerID, allowsUnverifiedLogin: allowsUnverifiedLogin)
    }

    func submitCredentials(_ credentials: SessionCredentials, remember: Bool) {
        let viaProxyTunnel = credentialPrompt?.server.viaProxyTunnel ?? local.isProxyTunnel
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
        guard !local.isHeadlessFileTransfer, let computerID else { return }
        save { try $0.remember(memory, for: computerID) }
    }

    private func captureThumbnail() {
        guard !local.isHeadlessFileTransfer, phase == .connected, let computerID, let thumbnail = pipeline.makeThumbnail() else { return }
        save { try $0.setThumbnail(thumbnail, for: computerID) }
    }

    private func recordConnection() {
        guard let credentials else { return }
        let existing = local.isHeadlessFileTransfer ? computerID.flatMap { store.stored($0) } : nil
        save { store in
            computerID = try store.record(
                ConnectionRecord(
                    computerID: computerID,
                    name: route.name,
                    address: activeAddress,
                    username: credentials.account?.username ?? "",
                    password: passwordUpdate,
                    remoteProtocol: route.remoteProtocol,
                    usesHighPerformance: existing?.usesHighPerformance ?? usesHighPerformance,
                    memory: existing?.memory ?? memory,
                    device: device
                ))
            passwordUpdate = .keep
        }
        SessionActivity.shared.set(self, active: !local.isHeadlessFileTransfer && phase.isActive, open: !local.isHeadlessFileTransfer && Self.isOpenPhase(phase), computerID: computerID)
        saveKeyboardSources()
        refreshUnlockPasswordState()
    }

    func save(_ body: (ComputerStore) throws -> Void) {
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

    func connect(
        with credentials: SessionCredentials, resolvedEndpoint: ComputerEndpoint? = nil, viaProxyTunnel: Bool = false
    ) {
        self.credentials = credentials
        pendingFastRouteFallback = nil
        var keepsAlive = false
        var disablesUDP = false
        let computer = computerID.flatMap { store.computer($0) }
        if let computer {
            keepsAlive = computer.keepsAlive
            disablesUDP = computer.disablesUDP
            reversesScrolling = computer.reversesScrolling
            preferPhysicalDisplay = computer.preferPhysicalDisplay
        }
        if route.pinnedEndpointID != nil {
            guard let selected = route.selectedEndpoint(in: computer?.endpoints) else {
                phase = .failed(.missingSelectedAddress)
                return
            }
            openSession(
                endpoint: selected, credentials: credentials, keepsAlive: keepsAlive, disablesUDP: disablesUDP,
                viaProxyTunnel: viaProxyTunnel, routeSource: "pinned")
            return
        }
        let endpoints = computer?.endpoints ?? [
            ComputerEndpoint(id: local.activeEndpointID ?? computerID ?? UUID(), address: activeAddress, networkConfiguration: networkConfiguration)
        ]
        let (primaryEndpoints, fallbackEndpoints) = partitionEndpointsForSilentFallback(endpoints)
        if let resolvedEndpoint {
            openSession(
                endpoint: resolvedEndpoint, credentials: credentials, keepsAlive: keepsAlive, disablesUDP: disablesUDP,
                viaProxyTunnel: viaProxyTunnel, routeSource: "resolved")
            return
        }
        if endpoints.count == 1, let target = endpoints.first {
            openSession(
                endpoint: target, credentials: credentials, keepsAlive: keepsAlive, disablesUDP: disablesUDP,
                viaProxyTunnel: viaProxyTunnel, routeSource: "single_endpoint")
            return
        }
        var isReconnecting = false
        if case .reconnecting = phase { isReconnecting = true }
        if !isReconnecting, local.silentEndpoints.isEmpty,
            let hinted = fastRouteHint(in: primaryEndpoints)
        {
            pendingFastRouteFallback = FastRouteFallback(
                credentials: credentials,
                primaryEndpoints: primaryEndpoints,
                fallbackEndpoints: fallbackEndpoints,
                keepsAlive: keepsAlive,
                disablesUDP: disablesUDP
            )
            openSession(
                endpoint: hinted.endpoint, credentials: credentials, keepsAlive: keepsAlive, disablesUDP: disablesUDP,
                viaProxyTunnel: hinted.viaProxyTunnel, routeSource: hinted.source)
            return
        }
        resolveAndConnect(
            with: credentials,
            primaryEndpoints: primaryEndpoints,
            fallbackEndpoints: fallbackEndpoints,
            keepsAlive: keepsAlive,
            disablesUDP: disablesUDP
        )
    }

    private func fastRouteHint(
        in endpoints: [ComputerEndpoint]
    ) -> (endpoint: ComputerEndpoint, viaProxyTunnel: Bool, source: String)? {
        guard endpoints.count > 1,
            let currentPath = NetworkPathMonitor.shared.currentPath,
            currentPath.isSatisfied
        else { return nil }

        if let monitor = Self.availabilityMonitor {
            var availableEndpoints: [ComputerEndpoint] = []
            var allOthersUnavailable = true
            for endpoint in endpoints {
                switch monitor.availability(of: endpoint.address) {
                case .available:
                    if route.remoteProtocol == .vnc,
                        case .expired = monitor.latencyDisplay(of: endpoint.address, remoteProtocol: .vnc)
                    {
                        allOthersUnavailable = false
                        continue
                    }
                    availableEndpoints.append(endpoint)
                case .unavailable:
                    break
                case nil:
                    allOthersUnavailable = false
                }
            }
            if availableEndpoints.count == 1, allOthersUnavailable, let candidate = availableEndpoints.first {
                let viaProxyTunnel = VerifiedRouteRegistry.shared
                    .entry(for: candidate.address, on: currentPath)?.viaProxyTunnel ?? false
                return (candidate, viaProxyTunnel, "availability_monitor")
            }
        }

        let verifiedMatches: [(endpoint: ComputerEndpoint, viaProxyTunnel: Bool)] = endpoints.compactMap { endpoint in
            guard let entry = VerifiedRouteRegistry.shared.entry(for: endpoint.address, on: currentPath) else {
                return nil
            }
            return (endpoint, entry.viaProxyTunnel)
        }
        if verifiedMatches.count == 1, let only = verifiedMatches.first {
            return (only.endpoint, only.viaProxyTunnel, "verified_route")
        }
        // When multiple endpoints are verified on the current path (e.g. LAN + Tailscale both online),
        // prefer a verified Tier 0 direct on-subnet private LAN endpoint; pendingFastRouteFallback
        // still falls back to full ResolveRoute if it fails to connect.
        let directLANMatches = verifiedMatches.filter { match in
            guard !match.viaProxyTunnel,
                match.endpoint.address.kind == .privateNetwork,
                !AddressPathClassifier.isAmbiguousHost(match.endpoint.address.host),
                !NetworkConfiguration.isPrivateIPv4OffSubnet(match.endpoint.address)
            else { return false }
            if let monitor = Self.availabilityMonitor,
                monitor.availability(of: match.endpoint.address) == .unavailable
            {
                return false
            }
            return true
        }
        if let preferred = directLANMatches.first(where: {
            Self.availabilityMonitor?.availability(of: $0.endpoint.address) == .available
        }) ?? directLANMatches.first {
            return (preferred.endpoint, false, "verified_direct_lan")
        }
        return nil
    }

    private static func shouldFallbackFromFastRouteHint(_ kind: SessionFailure.Kind) -> Bool {
        switch kind {
        case .unreachable, .hostNotFound, .connectionLost:
            return true
        default:
            return false
        }
    }

    private func resolveAndConnect(
        with credentials: SessionCredentials,
        primaryEndpoints: [ComputerEndpoint],
        fallbackEndpoints: [ComputerEndpoint],
        keepsAlive: Bool,
        disablesUDP: Bool
    ) {
        hasPicture = false
        cancelDeferredClipboardSync()
        cancelDeferredCursorAssets()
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
                    viaProxyTunnel: resolved.viaProxyTunnel, routeSource: "resolve_route")
            case .failure(let failure):
                handle(phase: .failed(failure))
            }
        }
    }

    private func openSession(
        endpoint: ComputerEndpoint, credentials: SessionCredentials, keepsAlive: Bool, disablesUDP: Bool,
        viaProxyTunnel: Bool = false, routeSource: String = "direct"
    ) {
        local.clipboardWriteGuard.withLock { $0.sessionGeneration &+= 1 }
        invalidateRemoteClipboardSyncState(resetAutoSyncSkip: true)
        invalidatePendingAppSearch()
        cancelRemoteSwitcherChordIfActive()
        handleBiometricSessionGenerationAdvanced()
        let effectiveNetwork = configureSessionNetwork(endpoint: endpoint, viaProxyTunnel: viaProxyTunnel)
        hdrEnabled = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        highPerformanceStartPending = usesHighPerformance
        hasPicture = false
        cancelDeferredClipboardSync()
        cancelDeferredCursorAssets()
        pipeline.setExpectsVideo(usesHighPerformance)
        pipeline.setSchedulesPresentation(
            effectiveNetwork.schedulesPresentation,
            quality: effectiveNetwork.quality,
            lowLatency: effectiveNetwork.isLocalGaming,
            isVerifiedLAN: isVerifiedLANTransport
        )
        let awaitsInitialVirtualDisplay = wantsVirtualDisplay && virtualDisplaySizingSource == .automatic
        let relayConfiguration: RelayConfiguration =
            route.remoteProtocol == .vnc
            ? RelayPreferences.configuration(forComputerID: computerID, endpointID: endpoint.id)
            : RelayConfiguration()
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
            sharesClipboard: local.isHeadlessFileTransfer ? false : clipboardSharing,
            receivesAudio: local.isHeadlessFileTransfer ? false : receivesAudio,
            sendsAudio: local.isHeadlessFileTransfer ? false : sendsAudio,
            updateRate: local.isHeadlessFileTransfer ? 1 : screenRefreshRate,
            fileTransferOnly: local.isHeadlessFileTransfer,
            awaitsVirtualDisplay: awaitsInitialVirtualDisplay,
            networkConfiguration: offerNetworkConfiguration(for: effectiveNetwork),
            relayConfiguration: relayConfiguration,
            keepsAlive: local.isHeadlessFileTransfer ? false : keepsAlive,
            disablesUDP: disablesUDP,
            cacheName: computerID?.uuidString ?? ""
        )
        let sessionGeneration = pipeline.advanceSessionGeneration()
        debugInfo.beginNewConnectionDiagnostics(title: title)
        recordConnectRouteDiagnostics(source: routeSource)
        let sink = SessionEventSink(controller: self, pipeline: pipeline, sessionGeneration: sessionGeneration)
        sink.setAudioJitterProfile(resolvedAudioJitterProfile)
        let session = Demo.current?.makeSession(self, sink) ?? LibsharingRemoteSession(configuration: configuration, delegate: sink)
        sink.session = session
        if sceneInBackground {
            sink.setSceneInBackground(true)
        }
        local.waitingForNetworkPath = false
        local.reconnectBackoffActive = false
        local.mediaConfigGeneration = 0
        hasMeasuredViewDisplayArea = false
        self.keepsAlive = keepsAlive
        transfers = []
        self.session = session
        self.sink = sink
        bindDisplaysSleepSinkIfNeeded()
        updateRemoteWakefulness()
        virtualDisplayDebounceTask?.cancel()
        virtualDisplayDebounceTask = nil
        virtualDisplayHoldWatchdogTask?.cancel()
        virtualDisplayHoldWatchdogTask = nil
        virtualDisplayRenegotiationPlanner.reset()
        virtualDisplayWidthMultiple = max(1, session.displayWidthMultiple)
        virtualDisplayRequests.reset(widthMultiple: virtualDisplayWidthMultiple, sizedByConnection: route.remoteProtocol == .rdp) {
            [weak self, weak session] mode in
            guard let self, self.wantsVirtualDisplay else { return }
            session?.setVirtualDisplay(
                mode, largestSide: VirtualDisplayMode.largestSide(onScreen: screenSize, screenScale: displayScale))
        }
        restoresDisplay = !local.isHeadlessFileTransfer && chosenDisplay != nil
        awaitsResolutionChange = false
        pipeline.holdPicture()
        if case .reconnecting = phase {} else {
            phase = .connecting
        }
        // ScreenSharing configures virtual displays before SetEncodings (ScreenSharing 776.27, macOS 27.0.1 26A434,
        // UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50, -[SSSession stConfigureSession] 0x1cc060514..0x1cc060590).
        if !local.isHeadlessFileTransfer {
            if hdrEnabled {
                session.setHDR(true)
            }
            if usesHighPerformance && route.remoteProtocol == .vnc && preferPhysicalDisplay {
                awaitsVirtualDisplay = false
                Diagnostics.shared.recordEvent(
                    category: "display",
                    event: "virtual_display_skipped",
                    fields: [
                        "sessionID": debugInfo.sessionID,
                        "hostID": computerID?.uuidString.lowercased() ?? Diagnostics.noDataValue,
                        "reason": "prefer_physical_display",
                    ]
                )
            } else {
                awaitsVirtualDisplay = awaitsInitialVirtualDisplay
                virtualDisplayRequests.open()
                requestVirtualDisplay(immediate: true)
            }
            if usesHighPerformance {
                session.startHighPerformanceWithConnection()
            }
        } else {
            awaitsVirtualDisplay = false
        }
        session.connect()
    }

    func abort() {
        cancelPendingClipboardAndPasteState()
        releaseAllKeys()
        isClosing = true
        local.isRecoveringReconnect = false
        local.waitingForNetworkPath = false
        local.reconnectBackoffActive = false
        if let observerID = local.pathObserverID {
            local.pathObserverID = nil
            NetworkPathMonitor.shared.removeObserver(observerID)
        }
        teardown()
        phase = .disconnected
        endBackgroundTask()
    }

    func close() {
        ScreenshotToastCenter.shared.dismiss(for: self)
        local.fileTransferAlert = nil
        local.pathBandAdaptTask?.cancel()
        local.pathBandAdaptTask = nil
        local.pathRoamTask?.cancel()
        local.pathRoamTask = nil
        local.mode5RecoveryTask?.cancel()
        local.mode5RecoveryTask = nil
        cancelPendingClipboardAndPasteState()
        releaseAllKeys()
        discardPendingPointerMove()
        let closingSession = session
        session = nil
        if let closingSession {
            local.inputDispatchQueue.async {
                closingSession.stop()
            }
        }
        abort()
        onClose()
    }

    func trustCertificate(_ fingerprint: String) {
        trustedFingerprint = fingerprint
        preConnectionPinnedFingerprint = fingerprint
        if let computerID {
            save { try $0.setTrustedFingerprint(fingerprint, for: computerID) }
        }
        retry()
    }

    func allowUnverifiedLogin() {
        allowsUnverifiedLogin = true
        preConnectionPinnedFingerprint = ""
        retry()
    }

    func retry() {
        local.waitingForNetworkPath = false
        local.reconnectBackoffActive = false
        teardown()
        reconnectAttempts = 0
        local.steppedDownToCoreDevice = false
        local.mode5RecoveryProbesThisPath = 0
        local.inPlaceMediaRestartAttempts = 0
        local.silentEndpoints.removeAll()
        local.lastSilentEndpointKey = nil
        local.isRecoveringReconnect = false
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

    func teardown() {
        captureThumbnail()
        assistCursorShown = false
        isScrollGliding = false
        reconnectTask?.cancel()
        reconnectTask = nil
        local.videoStabilityTask?.cancel()
        local.videoStabilityTask = nil
        local.pathBandAdaptTask?.cancel()
        local.pathBandAdaptTask = nil
        local.pathRoamTask?.cancel()
        local.pathRoamTask = nil
        local.mode5RecoveryTask?.cancel()
        local.mode5RecoveryTask = nil
        cancelDeferredClipboardSync()
        cancelDeferredCursorAssets()
        local.cursorAssetsTask?.cancel()
        local.cursorAssetsTask = nil
        invalidatePendingAppSearch()
        cancelRemoteSwitcherChordIfActive()
        cancelWakeOnLAN()
        if cursorAssets == nil {
            cursorAssetsAttempted = false
        }
        pendingFastRouteFallback = nil
        probeTask?.cancel()
        probeTask = nil
        teardownBiometricState()
        stopDebugSampling(finalizeSession: true)
        local.lastKnownRoundTripMilliseconds = nil
        secureInput = false
        teardownAutoKeyboardState()
        #if os(iOS)
        local.pasteboardSyncTask?.cancel()
        local.pasteboardSyncTask = nil
        #endif
        restartsHighPerformanceOnReturn = false
        microphoneFormat = nil
        updateMicrophone()
        sink?.detach()
        pipeline.advanceSessionGeneration()
        local.clipboardWriteGuard.withLock { $0.sessionGeneration &+= 1 }
        invalidateRemoteClipboardSyncState(resetAutoSyncSkip: true)
        cancelPendingClipboardAndPasteState()
        beginRecoveryGate(reason: "teardown", armFallbackIfConnected: false)
        releaseAllKeys()
        discardPendingPointerMove()
        awaitsResolutionChange = false
        pipeline.holdPicture()
        let closingSession = session
        session = nil
        if let closingSession {
            local.inputDispatchQueue.async {
                closingSession.abort()
            }
        }
        local.sessionNetworkConfiguration = nil
        local.activeVideoBands = nil
        local.offeredVideoBands = nil
        local.serverNegotiatedSingleBand = false
        local.mediaConfigGeneration = 0
        local.isProxyTunnel = false
        hasMeasuredViewDisplayArea = false
        sink = nil
        virtualDisplayDebounceTask?.cancel()
        virtualDisplayDebounceTask = nil
        virtualDisplayHoldWatchdogTask?.cancel()
        virtualDisplayHoldWatchdogTask = nil
        virtualDisplayRenegotiationPlanner.reset()
        virtualDisplayWidthMultiple = 1
        virtualDisplayRequests.reset(sender: nil)
        awaitsVirtualDisplay = false
        holdsPointer = false
        remoteDragActive = false
        pointerButtons = []
        pointerModifiers = []
        nativeTouchIDs = []
        suppressCursorForNativeTouch = true
        remotePointerVisible = true
        syncPipelineCursorVisibility(true)
        dragID = nil
        dropTarget = nil
        remoteDragOffer = nil
        discardPendingDrops()
        local.fileTransferAlert = nil
        abandonTransfers()
    }


    func sceneDidEnterBackground() {
        guard !sceneInBackground else { return }
        sceneInBackground = true
        activeWhenBackgrounded = phase.isActive
        captureThumbnail()
        invalidatePendingAppSearch()
        cancelRemoteSwitcherChordIfActive()
        beginRecoveryGate(reason: "scene_background", armFallbackIfConnected: false)
        releaseUIHeldModifiers()
        releaseAllKeys()
        stopScrollMomentum()
        updateMicrophone()
        sink?.setSceneInBackground(true)
        updateRemoteWakefulness()
        handleBiometricVisibilityChanged(visible: false)
        virtualDisplayDebounceTask?.cancel()
        virtualDisplayDebounceTask = nil
        local.videoStabilityTask?.cancel()
        local.videoStabilityTask = nil
        local.pathBandAdaptTask?.cancel()
        local.pathBandAdaptTask = nil
        local.pathRoamTask?.cancel()
        local.pathRoamTask = nil
        local.mode5RecoveryTask?.cancel()
        local.mode5RecoveryTask = nil
        stopDebugSampling()
        #if os(iOS)
        local.pasteboardSyncTask?.cancel()
        local.pasteboardSyncTask = nil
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
            handleBiometricVisibilityChanged(visible: screenVisible)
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
            beginRecoveryGate(reason: "scene_foreground", armFallbackIfConnected: true)
            if wantsVirtualDisplay, virtualDisplaySizingSource == .automatic {
                requestVirtualDisplay(holdingPicture: true, immediate: true)
            }
            if isVideo {
                session?.requestKeyframe()
                if picture == .current {
                    scheduleVideoStabilityResetIfNeeded()
                }
            } else {
                session?.requestRefresh()
            }
            sendChangedClipboard()
            handleBiometricVisibilityChanged(visible: screenVisible)
            if restartsHighPerformance {
                restartHighPerformance()
            }
        } else if reconnectsOnReturn || wasActive && brokeInBackground {
            reconnectNow()
        }
    }

    func setScreenVisible(_ visible: Bool) {
        let visible = visible && !local.isHeadlessFileTransfer
        guard screenVisible != visible else { return }
        screenVisible = visible
        updateRemoteWakefulness()
        updateDebugSampling()
        if !visible {
            invalidatePendingAppSearch()
            cancelRemoteSwitcherChordIfActive()
            releaseUIHeldModifiers()
        }
        handleBiometricVisibilityChanged(visible: visible && !sceneInBackground)
    }

    func updateRemoteWakefulness() {
        session?.setKeepsAwake(!local.isHeadlessFileTransfer && (keepsAlive || !sceneInBackground && screenVisible && !localScreensAsleep))
    }

    private func beginBackgroundTask() {
        #if os(iOS)
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Screen Sharing session") { [weak self] in
            self?.endBackgroundTask()
            self?.closeIfSuspending()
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
            return reconnectAttempts > 0 || local.waitingForNetworkPath
        case .failed(let failure):
            return failure.kind == .connectionLost || failure.kind == .unreachable || failure.kind == .hostNotFound
        default:
            return false
        }
    }

    func restartHighPerformance() {
        guard usesHighPerformance, phase == .connected, !isVideo else { return }
        highPerformanceStartPending = true
        startHighPerformanceIfDisplayReady()
    }


    fileprivate func handle(phase newPhase: SessionPhase) {
        var newPhase = newPhase
        var inReconnectingPhase = false
        if case .reconnecting = phase { inReconnectingPhase = true }
        let reconnecting = inReconnectingPhase || local.isRecoveringReconnect
        if inReconnectingPhase, newPhase == .connecting || newPhase == .authenticating { return }
        if case .failed(let failure) = newPhase {
            if let fallback = pendingFastRouteFallback,
                Self.shouldFallbackFromFastRouteHint(failure.kind)
            {
                pendingFastRouteFallback = nil
                Diagnostics.record(
                    category: "session",
                    event: "fast_route_fallback",
                    fields: [
                        "sessionID": debugInfo.sessionID,
                        "failureKind": "\(failure.kind)",
                        "target": Self.sanitizedDiagnosticTarget(activeAddress),
                    ]
                )
                teardown()
                resolveAndConnect(
                    with: fallback.credentials,
                    primaryEndpoints: fallback.primaryEndpoints,
                    fallbackEndpoints: fallback.fallbackEndpoints,
                    keepsAlive: fallback.keepsAlive,
                    disablesUDP: fallback.disablesUDP
                )
                return
            }
            pendingFastRouteFallback = nil
            if !Self.shouldReconnect(for: failure.kind) {
                reconnectTask?.cancel()
                reconnectTask = nil
                local.reconnectBackoffActive = false
                local.waitingForNetworkPath = false
                reconnectsOnReturn = false
                reconnectAttempts = 0
            } else {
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
        }
        phase = newPhase
        switch newPhase {
        case .connected:
            pendingFastRouteFallback = nil
            noteTransportConnectedForInputGate()
            if !usesHighPerformance || !capabilities.contains(.highPerformance) {
                reconnectAttempts = 0
            }
            if !hasConnected || passwordUpdate.isPending {
                hasConnected = true
                recordConnection()
            }
            if !info.fingerprint.isEmpty {
                if info.fingerprint != trustedFingerprint {
                    if let computerID {
                        save { try $0.setTrustedFingerprint(info.fingerprint, for: computerID) }
                    }
                    trustedFingerprint = info.fingerprint
                }
                if !allowsUnverifiedLogin {
                    preConnectionPinnedFingerprint = info.fingerprint
                }
            }
            pipeline.setExpectsVideo(usesHighPerformance)
            refreshUnlockPasswordState()
            if !local.isHeadlessFileTransfer {
                startConnectLockScreenWindow()
            }
            updateDebugSampling()
            scheduleVideoStabilityResetIfNeeded()
            if hdrEnabled {
                session?.setHDR(true)
            }
            let offersVirtualDisplay = capabilities.contains(.virtualDisplay) && wantsVirtualDisplay
            virtualDisplayRequests.connectionDidOpen(offersVirtualDisplay: offersVirtualDisplay)
            if !offersVirtualDisplay {
                awaitsVirtualDisplay = false
                virtualDisplayDebounceTask?.cancel()
                virtualDisplayDebounceTask = nil
                virtualDisplayRenegotiationPlanner.reset()
            }
            if usesHighPerformance && awaitsVirtualDisplay && clipboardSharing {
                deferInitialClipboardSync()
            } else {
                cancelDeferredClipboardSync()
                syncInitialClipboardSharing()
            }
            requestVirtualDisplay(immediate: true)
            startHighPerformanceIfDisplayReady()
            armVirtualDisplayHoldWatchdogIfNeeded()
            if usesHighPerformance {
                deferCursorAssetsUntilPicture()
            } else {
                cancelDeferredCursorAssets()
                prepareCursorAssets()
            }
            closeIfSuspending()
        case .failed(let failure):
            cancelDeferredClipboardSync()
            cancelDeferredCursorAssets()
            stopDebugSampling(finalizeSession: true)
            cancelBiometricAuth()
            invalidatePendingAppSearch()
            cancelRemoteSwitcherChordIfActive()
            releaseAllKeys()
            if failure.kind == .authenticationFailed {
                switch credentials {
                case .account?, .vncPassword?: retry()
                default: break
                }
            }
        case .disconnected:
            cancelDeferredClipboardSync()
            cancelDeferredCursorAssets()
            stopDebugSampling(finalizeSession: true)
            cancelBiometricAuth()
            invalidatePendingAppSearch()
            cancelRemoteSwitcherChordIfActive()
            releaseAllKeys()
        case .reconnecting:
            cancelDeferredClipboardSync()
            cancelDeferredCursorAssets()
            stopHUDFPSSampling(requireFreshNetworkSample: true)
            cancelBiometricAuth()
            invalidatePendingAppSearch()
            cancelRemoteSwitcherChordIfActive()
        default:
            break
        }
    }

    private var cursorAssetsCacheKey: String {
        let fingerprint = info.fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fingerprint.isEmpty {
            return "fp:\(fingerprint)"
        }
        if let computerID {
            return "id:\(computerID.uuidString.lowercased())"
        }
        return "addr:\(Self.normalizedAddressKey(activeAddress))"
    }

    private func syncInitialClipboardSharing() {
        let sendsClipboard = sendChangedClipboard { [weak self] sent in
            guard let self, !sent else { return }
            session?.setClipboardSharing(clipboardSharing)
        }
        if !sendsClipboard {
            session?.setClipboardSharing(clipboardSharing)
        }
    }

    private func deferInitialClipboardSync() {
        clipboardInitialSyncDeferred = true
        clipboardInitialSyncFallbackTask?.cancel()
        clipboardInitialSyncFallbackTask = Task { [weak self] in
            try? await Task.sleep(seconds: 2.5)
            guard !Task.isCancelled, let self else { return }
            self.clipboardInitialSyncFallbackTask = nil
            self.resumeDeferredClipboardSyncIfNeeded()
        }
    }

    private func resumeDeferredClipboardSyncIfNeeded() {
        guard clipboardInitialSyncDeferred else { return }
        clipboardInitialSyncDeferred = false
        clipboardInitialSyncFallbackTask?.cancel()
        clipboardInitialSyncFallbackTask = nil
        guard phase == .connected else { return }
        syncInitialClipboardSharing()
    }

    private func cancelDeferredClipboardSync() {
        clipboardInitialSyncDeferred = false
        clipboardInitialSyncFallbackTask?.cancel()
        clipboardInitialSyncFallbackTask = nil
    }

    private func deferCursorAssetsUntilPicture() {
        cursorAssetsDeferredUntilPicture = true
        cursorAssetsFallbackTask?.cancel()
        cursorAssetsFallbackTask = Task { [weak self] in
            try? await Task.sleep(seconds: 1.5)
            guard !Task.isCancelled, let self else { return }
            self.cursorAssetsFallbackTask = nil
            self.resumeDeferredCursorAssetsIfNeeded()
        }
    }

    private func resumeDeferredCursorAssetsIfNeeded() {
        guard cursorAssetsDeferredUntilPicture else { return }
        cursorAssetsDeferredUntilPicture = false
        cursorAssetsFallbackTask?.cancel()
        cursorAssetsFallbackTask = nil
        guard phase == .connected else { return }
        prepareCursorAssets()
    }

    private func cancelDeferredCursorAssets() {
        cursorAssetsDeferredUntilPicture = false
        cursorAssetsFallbackTask?.cancel()
        cursorAssetsFallbackTask = nil
    }

    private func prepareCursorAssets() {
        guard !local.isHeadlessFileTransfer, AppSettings.shared.cursorStyle == .remote, info.dialect == .apple, let session else { return }
        if let cursorAssets {
            session.setCursorAssets(cursorAssets)
            return
        }
        let cacheKey = cursorAssetsCacheKey
        if let cached = Self.sharedCursorAssetsCache[cacheKey] {
            cursorAssets = cached
            cursorAssetsAttempted = true
            session.setCursorAssets(cached)
            return
        }
        guard !cursorAssetsAttempted, capabilities.contains(.fileTransfer), mode.controls else { return }
        cursorAssetsAttempted = true
        local.cursorAssetsTask?.cancel()
        local.cursorAssetsTask = Task.detached(priority: .utility) { [weak self] in
            let assets = try? MacCursorAssets(session: session)
            guard !Task.isCancelled else { return }
            await self?.cursorAssetsPrepared(assets, cacheKey: cacheKey, for: session)
        }
    }

    private func cursorAssetsPrepared(_ assets: MacCursorAssets?, cacheKey: String, for targetSession: any RemoteSession) {
        local.cursorAssetsTask = nil
        guard let currentSession = session, (currentSession as AnyObject) === (targetSession as AnyObject) else {
            if cursorAssets == nil {
                cursorAssetsAttempted = false
            }
            return
        }
        guard let assets else { return }
        cursorAssets = assets
        Self.sharedCursorAssetsCache[cacheKey] = assets
        if phase == .connected, AppSettings.shared.cursorStyle == .remote {
            currentSession.setCursorAssets(assets)
        }
    }

    private func startHighPerformanceIfDisplayReady() {
        guard highPerformanceStartPending, usesHighPerformance, phase == .connected, virtualDisplayRequests.isIdle
        else { return }
        highPerformanceStartPending = false
        session?.startHighPerformance()
    }

    private func armVirtualDisplayHoldWatchdogIfNeeded() {
        virtualDisplayHoldWatchdogTask?.cancel()
        virtualDisplayHoldWatchdogTask = nil
        guard phase == .connected, !isClosing, awaitsVirtualDisplay || awaitsResolutionChange else {
            return
        }
        let targetSession = session
        virtualDisplayHoldWatchdogTask = Task { [weak self] in
            try? await Task.sleep(seconds: 4)
            guard !Task.isCancelled, let self,
                  self.phase == .connected, !self.isClosing,
                  self.session === targetSession,
                  self.awaitsVirtualDisplay || self.awaitsResolutionChange
            else { return }
            Diagnostics.record(category: "display", event: "virtual_display_hold_watchdog_released", fields: [
                "awaitsVirtualDisplay": self.awaitsVirtualDisplay ? "true" : "false",
                "awaitsResolutionChange": self.awaitsResolutionChange ? "true" : "false",
            ])
            self.awaitsVirtualDisplay = false
            self.awaitsResolutionChange = false
            if self.highPerformanceStartPending, self.usesHighPerformance {
                self.highPerformanceStartPending = false
                self.session?.startHighPerformance()
            }
        }
    }

    private func virtualDisplayDidSettle() {
        virtualDisplayHoldWatchdogTask?.cancel()
        virtualDisplayHoldWatchdogTask = nil
        awaitsVirtualDisplay = false
        awaitsResolutionChange = false
        startHighPerformanceIfDisplayReady()
    }

    fileprivate func handle(screenWidth: Int, height: Int, video: Bool, resized: Bool) {
        virtualDisplayRequests.framebufferDidChange(width: screenWidth, height: height, resized: resized)
        if !video {
            local.activeVideoBands = nil
        }
        if isVideo != video {
            isVideo = video
            if !video {
                local.videoStabilityTask?.cancel()
                local.videoStabilityTask = nil
                local.mode5RecoveryTask?.cancel()
                local.mode5RecoveryTask = nil
            } else if picture == .current {
                scheduleVideoStabilityResetIfNeeded()
            }
        }
    }

    private func handle(picture: ScreenPicture, width: Int, height: Int) {
        self.picture = picture
        if picture == .current {
            hasPicture = true
            noteFreshFramePresented()
            resumeDeferredClipboardSyncIfNeeded()
            resumeDeferredCursorAssetsIfNeeded()
            if !usesHighPerformance || !capabilities.contains(.highPerformance) {
                reconnectAttempts = 0
            } else {
                scheduleVideoStabilityResetIfNeeded()
            }
            handleBiometricPictureBecameCurrent()
        }
        let size = CGSize(width: width, height: height)
        guard size != imageSize else { return }
        imageSize = size
        if pointerPosition == .zero || pointerPosition.x >= size.width || pointerPosition.y >= size.height {
            pointerPosition = CGPoint(x: size.width / 2, y: size.height / 2)
            if touchesNatively && suppressCursorForNativeTouch {
                remotePointerVisible = false
                syncPipelineCursorVisibility(false)
            } else {
                syncPipelineCursorVisibility(remotePointerVisible)
            }
        }
        screen?.imageSizeDidChange()
    }

    fileprivate func handle(
        displays: [RemoteDisplay],
        selection: DisplaySelection,
        screenLocked: Bool? = nil,
        metadata: RemoteLockSignalMetadata? = nil
    ) {
        let clientInitiated = awaitsResolutionChange || !virtualDisplayRequests.isIdle
        self.displays = displays
        displaySelection = selection
        let screen = pipeline.screenSize
        virtualDisplayRequests.displaysDidChange(displays, framebufferWidth: screen.width, framebufferHeight: screen.height)
        if let screenLocked {
            handleBiometricDisplayLayoutAndScreenLock(
                clientInitiated: clientInitiated,
                locked: screenLocked,
                metadata: metadata
            )
        } else {
            handleBiometricDisplayLayout(clientInitiated: clientInitiated)
        }
        if restoresDisplay, let chosen = chosenDisplay {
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
            if virtualDisplaySizingSource == .manualSelection {
                virtualDisplayDebounceTask?.cancel()
                virtualDisplayDebounceTask = nil
                _ = virtualDisplayRenegotiationPlanner.evaluate(nil, at: ProcessInfo.processInfo.systemUptime)
            }
        }
        if virtualDisplaySizingSource == .automatic, virtualDisplayRenegotiationPlanner.activeMode == nil {
            requestVirtualDisplay(immediate: true)
        }
    }

    fileprivate func handle(mode: SessionMode) {
        self.mode = mode
        if mode == .observe {
            #if os(iOS)
            screen?.cancelActiveInput()
            #endif
            invalidatePendingAppSearch()
            releaseRemoteAppSwitcherChordIfNeeded()
            releaseUIHeldModifiers()
            releaseAllKeys()
        } else if mode == .control, touchesNatively {
            suppressCursorForNativeTouch = true
            #if os(iOS)
            if !isSystemPointerOverPicture, !isPointerLocked { hidePointerForTouch() }
            #else
            hidePointerForTouch()
            #endif
        }
        handleBiometricModeChanged()
        updateAssistCursor()
    }

    fileprivate func handle(capabilities: SessionCapabilities) {
        let gained = capabilities.subtracting(self.capabilities)
        self.capabilities = capabilities
        if mode == .observe, !capabilities.contains(.observe) {
            mode = .control
        }
        if gained.contains(.touch), touchesNatively {
            suppressCursorForNativeTouch = true
            #if os(iOS)
            if !isSystemPointerOverPicture, !isPointerLocked { hidePointerForTouch() }
            #else
            hidePointerForTouch()
            #endif
        }
        if gained.contains(.virtualDisplay), phase == .connected {
            requestVirtualDisplay(immediate: true)
        }
    }

    func fallbackToStandardMode(reason failure: MediaFailure) {
        local.videoStabilityTask?.cancel()
        local.videoStabilityTask = nil
        local.mode5RecoveryTask?.cancel()
        local.mode5RecoveryTask = nil
        local.inPlaceMediaRestartAttempts = 0
        local.activeVideoBands = nil
        local.offeredVideoBands = nil
        local.serverNegotiatedSingleBand = false
        highPerformanceStartPending = false
        restartsHighPerformanceOnReturn = false
        usesHighPerformance = false
        isVideo = false
        hdrEnabled = false
        pipeline.setExpectsVideo(false)
        reconnectAttempts = 0
        Diagnostics.record(
            category: "session",
            event: "hp_fallback_to_standard",
            fields: [
                "failureKind": "\(failure.kind)",
                "message": failure.message,
            ]
        )
        session?.stopHighPerformance()
        session?.requestRefresh()
    }

    func failHighPerformance(_ failure: MediaFailure) {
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

    fileprivate func handle(cursorMovedTo point: CGPoint) {
        if isControlling, CACurrentMediaTime() - lastPointerMoveTime < 0.3 { return }
        pointerPosition = point
        if touchesNatively, (suppressCursorForNativeTouch || CACurrentMediaTime() < local.suppressRemotePointerUntil) {
            remotePointerVisible = false
            syncPipelineCursorVisibility(false, redraw: false)
            return
        }
        updateCursorAfterMotion()
    }

    fileprivate func handle(keyboardSource source: String?, secureInput: Bool, flags: UInt32? = nil) {
        let current = keyboardSourceID
        if let current, let source, source != current {
            previousKeyboardSource = current
        }
        keyboardSourceID = source
        let wasSecureInput = self.secureInput
        self.secureInput = secureInput
        if secureInput {
            invalidatePendingAppSearch()
            cancelRemoteSwitcherChordIfActive()
        }
        handleBiometricKeyboardSourceChange(wasSecureInput: wasSecureInput, secureInput: secureInput, flags: flags)
        handleAutoKeyboardSecureInputEntered(wasSecureInput: wasSecureInput)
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

    fileprivate func handle(event: SessionEvent) {
        switch event {
        case .bell:
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            #else
            NSSound.beep()
            #endif
        case .pointerVisible(let visible):
            if visible, touchesNatively, (suppressCursorForNativeTouch || CACurrentMediaTime() < local.suppressRemotePointerUntil) {
                remotePointerVisible = false
                syncPipelineCursorVisibility(false)
                return
            }
            remotePointerVisible = visible
            syncPipelineCursorVisibility(visible)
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

    func uploadFile(_ url: URL, to remoteFolder: String, temporary: Bool) {
        guard let session else {
            if temporary { Self.removeTemporaryFile(at: url) }
            presentFileTransferAlert(AlertState(title: String(localized: "File Transfer Failed"), message: String(localized: "Not connected.")))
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
                uploadFile(url, to: remoteUploadFolder, temporary: temporary)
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
            presentFileTransferAlert(AlertState(title: String(localized: "File Transfer Failed"), message: String(localized: "Not connected.")))
            completion(.failure(CocoaError(.fileWriteUnknown)))
            return
        }
        let id: Int64
        do {
            id = try session.downloadFile(remotePath, localFolder: folder)
        } catch {
            presentFileTransferAlert(AlertState(String(localized: "File Transfer Failed"), item: name, error: error))
            completion(.failure(CocoaError(.fileWriteUnknown)))
            return
        }
        transfers.append(FileTransfer(id: id, direction: .download, name: name))
        progress.cancellationHandler = { [weak session] in
            Task { @MainActor in session?.cancelTransfer(id) }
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

    static func removeDownloadCacheFolder(at folder: URL) {
        let downloadsRoot = AppDirectory.caches
            .appendingPathComponent("Downloads", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        let folderPath = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard folderPath.hasPrefix(downloadsRoot + "/") else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    private func abandonTransfers() {
        let interruption = FileTransferError(.connection)
        var abandoned: [FileTransfer] = []
        for index in transfers.indices where transfers[index].isActive {
            transfers[index].isCancelling = false
            transfers[index].state = .failed(interruption)
            transfers[index].scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            transfers[index].scopedURLs = []
            transfers[index].temporaryURLs.forEach { Self.removeTemporaryFile(at: $0) }
            transfers[index].temporaryURLs = []
            abandoned.append(transfers[index])
        }
        for promised in promisedFiles.values {
            Self.removeDownloadCacheFolder(at: promised.folder)
            promised.completion(.failure(interruption))
        }
        promisedFiles = [:]
        guard !isClosing, let transfer = abandoned.first else { return }
        presentFileTransferAlert(AlertState(
            title: String(localized: "File Transfer Failed"),
            message: abandoned.count == 1
                ? String(localized: "The connection was interrupted before “\(transfer.name)” finished.")
                : String(localized: "The connection was interrupted before these files finished:") + "\n" + abandoned.map(\.name).joined(separator: "\n")))
    }

    private func updateTransferTask() {
        #if os(iOS)
        let running = transfers.filter(\.isActive)
        guard let current = running.first else {
            guard let transferTask else { return }
            transferTask.finish(success: transfers.allSatisfy { !transferTaskIDs.contains($0.uid) || $0.state == .finished })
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
        transferTaskIDs.formUnion(running.map(\.uid))
        let batch = transfers.filter { transferTaskIDs.contains($0.uid) }
        transferTask?.setProgress(completed: batch.reduce(0) { $0 + $1.transferred }, total: batch.reduce(0) { $0 + $1.total })
        #endif
    }

    private func syncFileTransfers() {
        local.fileTransfers = transfers.map {
            FileTransferItem(
                uid: $0.uid,
                transferID: $0.id,
                direction: $0.direction,
                name: $0.name,
                transferred: $0.transferred,
                total: $0.total,
                state: $0.state,
                localURL: $0.localURL,
                isCancelling: $0.isCancelling
            )
        }
    }

    func cancelFileTransfer(uid: UUID) {
        guard let index = transfers.firstIndex(where: { $0.uid == uid }),
              transfers[index].isActive,
              !transfers[index].isCancelling
        else { return }
        let backendID = transfers[index].id
        if let session {
            transfers[index].isCancelling = true
            session.cancelTransfer(backendID)
        } else {
            transfers[index].isCancelling = false
            transfers[index].state = .cancelled
            transfers[index].scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            transfers[index].scopedURLs = []
            transfers[index].temporaryURLs.forEach { Self.removeTemporaryFile(at: $0) }
            transfers[index].temporaryURLs = []
            if let promised = promisedFiles.removeValue(forKey: backendID) {
                Self.removeDownloadCacheFolder(at: promised.folder)
                promised.completion(.failure(FileTransferError(.cancelled)))
            }
        }
    }

    func clearFinishedFileTransfers() {
        for transfer in transfers where !transfer.isActive {
            if let localURL = transfer.localURL {
                Self.removeDownloadCacheFolder(at: localURL.deletingLastPathComponent())
            }
        }
        transfers.removeAll { !$0.isActive }
    }

    private func update(_ id: Int64, _ body: (inout FileTransfer) -> Void) {
        guard let index = transfers.lastIndex(where: { $0.id == id && $0.isActive }) else { return }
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
        let promised = promisedFiles.removeValue(forKey: id)
        let sanitizedName: String? = name.flatMap { raw in
            let base = (raw as NSString).lastPathComponent
            guard !base.isEmpty, base != ".", base != ".." else { return nil }
            return base
        }
        let downloadedURL: URL?
        if error == nil, let promised, let sanitizedName {
            let candidate = promised.folder.appendingPathComponent(sanitizedName)
            let folderPath = promised.folder.resolvingSymlinksInPath().standardizedFileURL.path
            downloadedURL = candidate.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(folderPath + "/") ? candidate : nil
        } else {
            downloadedURL = nil
        }
        let missingDownloadError: FileTransferError? = if promised != nil, error == nil, downloadedURL == nil {
            FileTransferError(.local, message: String(localized: "Missing downloaded file name."))
        } else {
            nil
        }
        let effectiveError = error ?? missingDownloadError
        let updatedIndex = transfers.lastIndex(where: { $0.id == id && $0.isActive })
        if let index = updatedIndex {
            if let sanitizedName { transfers[index].name = sanitizedName }
            transfers[index].isCancelling = false
            switch effectiveError {
            case nil:
                transfers[index].state = .finished
                transfers[index].transferred = max(transfers[index].transferred, transfers[index].total)
                if let downloadedURL {
                    transfers[index].localURL = downloadedURL
                }
            case let error? where error.kind == .cancelled:
                transfers[index].state = .cancelled
            case let error?:
                transfers[index].state = .failed(error)
            }
            transfers[index].scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            transfers[index].scopedURLs = []
            transfers[index].temporaryURLs.forEach { Self.removeTemporaryFile(at: $0) }
            transfers[index].temporaryURLs = []
        }
        if let promised {
            if let effectiveError {
                Self.removeDownloadCacheFolder(at: promised.folder)
                promised.completion(.failure(effectiveError))
            } else if let downloadedURL {
                promised.completion(.success(downloadedURL))
            } else {
                Self.removeDownloadCacheFolder(at: promised.folder)
                promised.completion(.failure(CocoaError(.fileNoSuchFile)))
            }
        }
        if let index = updatedIndex, case .failed(let failure) = transfers[index].state {
            presentFileTransferAlert(AlertState(String(localized: "File Transfer Failed"), item: transfers[index].name, error: failure))
        }
    }

    func answerSessionChoice(_ choice: SessionChoice) {
        guard case .choosingSession(let prompt) = phase else { return }
        if choice == .cancel {
            phase = .disconnected
        } else {
            phase = local.isRecoveringReconnect ? .reconnecting(attempt: max(reconnectAttempts, 1)) : .authenticating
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
            invalidatePendingAppSearch()
            releaseRemoteAppSwitcherChordIfNeeded()
            releaseUIHeldModifiers()
            releaseAllKeys()
            flushPendingInput()
        }
        mode = newMode
        session?.setMode(newMode)
        handleBiometricModeChanged()
        updateAssistCursor()
        rememberState()
    }

    func selectDisplay(_ selection: DisplaySelection) {
        displaySelection = selection
        let selectsVirtualDisplay: Bool
        if case .display(let id) = selection {
            selectsVirtualDisplay = displays.contains(where: { $0.id == id && $0.isVirtual })
        } else {
            selectsVirtualDisplay = false
        }
        chosenDisplay = selectsVirtualDisplay ? nil : selection
        if virtualDisplaySizingSource == .manualSelection {
            virtualDisplayDebounceTask?.cancel()
            virtualDisplayDebounceTask = nil
            _ = virtualDisplayRenegotiationPlanner.evaluate(nil, at: ProcessInfo.processInfo.systemUptime)
            session?.selectDisplay(selection)
        } else {
            session?.selectDisplay(selection)
            if selectsVirtualDisplay {
                requestVirtualDisplay(holdingPicture: true, immediate: true)
            }
        }
        rememberState()
    }

    func setQuality(_ newQuality: SessionQuality) {
        guard newQuality != quality else { return }
        quality = newQuality
        rememberState()
        session?.setQuality(newQuality)
    }

    var networkSupportsHDR: Bool {
        let network = local.sessionNetworkConfiguration ?? networkConfiguration
        return network.chroma.pixelFormats(available: DecoderCapabilities.current.pixelFormats) & DecoderCapabilities.hdrPixelFormats != 0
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
        sink?.setAcceptsAudio(receivesAudio)
        session?.setReceivesAudio(receivesAudio)
    }

    func setSendsAudio(_ sendsAudio: Bool) {
        Task { [weak self] in
            let granted: Bool
            if sendsAudio {
                granted = await MicrophoneSender.requestPermission()
            } else {
                granted = true
            }
            guard let self, self.session != nil || self.phase.isActive else { return }
            if !granted {
                self.alertMicrophoneDenied()
                return
            }
            guard sendsAudio != self.sendsAudio else { return }
            self.sendsAudio = sendsAudio
            self.rememberState()
            self.updateMicrophone()
            if self.phase == .connected {
                self.reconnectNow()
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
        Task { [weak self] in
            let granted = await MicrophoneSender.requestPermission()
            guard let self, self.microphone == nil, self.microphoneFormat == format, self.sendsAudio, !self.sceneInBackground, self.session != nil else { return }
            guard granted else {
                self.sendsAudio = false
                self.rememberState()
                self.alertMicrophoneDenied()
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
                self.microphone = sender
            } catch {
                self.alert = AlertState(String(localized: "Microphone Unavailable"), error: error)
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
        cancelDeferredClipboardSync()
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
        Task { [weak self] in
            let explanation = await ClipboardAccess.shared.check()
            guard let self else { return }
            self.readingClipboard = false
            if let explanation {
                self.alert = explanation
            }
            self.session?.setClipboardSharing(self.clipboardSharing)
        }
    }

    func setResolutionScale(_ scale: Double) {
        guard scale != resolutionScale else { return }
        resolutionScale = scale
        rememberState()
        requestVirtualDisplay(holdingPicture: true, immediate: true)
    }

    var wantsVirtualDisplay: Bool {
        !local.isHeadlessFileTransfer && (route.remoteProtocol == .rdp || (usesHighPerformance && !preferPhysicalDisplay))
    }

    var pictureMatchesWindow: Bool {
        wantsVirtualDisplay && capabilities.contains(.virtualDisplay)
    }

    private var virtualDisplaySizingSource: DisplaySizingSource {
        if chosenDisplay == .all, displaySelection == .all {
            return .manualSelection
        }
        if case .display(let id) = displaySelection,
            chosenDisplay == displaySelection,
            displays.contains(where: { $0.id == id && !$0.isVirtual })
        {
            return .manualSelection
        }
        return .automatic
    }

    func displayAreaDidChange(_ area: CGSize, scale: CGFloat, screen: CGSize) {
        guard area.width > 0, area.height > 0 else { return }
        displayArea = area
        displayScale = scale
        screenSize = screen
        guard !sceneInBackground else { return }
        let isFirstMeasuredLayout = !hasMeasuredViewDisplayArea
        hasMeasuredViewDisplayArea = true
        requestVirtualDisplay(
            holdingPicture: true,
            immediate: isFirstMeasuredLayout || virtualDisplayRenegotiationPlanner.activeMode == nil
        )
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

    private func requestVirtualDisplay(holdingPicture: Bool = false, immediate: Bool = false) {
        guard virtualDisplayRequests.isOpening || phase == .connected && capabilities.contains(.virtualDisplay),
            wantsVirtualDisplay
        else { return }
        #if os(iOS)
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        let effectiveUnfoldedPhonePortrait =
            isUnfoldedPhonePortrait
            || (isPhone && sessionGeometry.size == .zero && sessionGeometry.horizontalFold == nil
                && displayArea.height > displayArea.width)
        #else
        let isPhone = false
        let effectiveUnfoldedPhonePortrait = isUnfoldedPhonePortrait
        #endif
        let preservesFullChroma = (local.sessionNetworkConfiguration ?? networkConfiguration).chroma == .yuv444
        let planned = NativeDisplayResolutionPlanner.plan(
            NativeDisplayResolutionInput(
                viewportSize: displayArea,
                screenSize: screenSize,
                screenScale: displayScale,
                resolutionScale: resolutionScale,
                isUnfoldedPhonePortrait: effectiveUnfoldedPhonePortrait,
                isPhone: isPhone,
                wantsVirtualDisplay: wantsVirtualDisplay,
                hostSupportsHiDPI: true,
                sizingSource: virtualDisplaySizingSource,
                widthMultiple: virtualDisplayWidthMultiple,
                preservesFullChroma: preservesFullChroma
            )
        )
        let now = ProcessInfo.processInfo.systemUptime
        switch virtualDisplayRenegotiationPlanner.evaluate(planned?.mode, at: now, immediate: immediate) {
        case .send(let mode):
            virtualDisplayDebounceTask?.cancel()
            virtualDisplayDebounceTask = nil
            sendPlannedVirtualDisplay(mode, holdingPicture: holdingPicture)
        case .debounce(_, let deadline):
            scheduleVirtualDisplayDebounce(until: deadline, holdingPicture: holdingPicture)
        case .skip:
            if virtualDisplayRenegotiationPlanner.pendingMode == nil {
                virtualDisplayDebounceTask?.cancel()
                virtualDisplayDebounceTask = nil
            }
        }
    }

    private func scheduleVirtualDisplayDebounce(until deadline: TimeInterval, holdingPicture: Bool) {
        virtualDisplayDebounceTask?.cancel()
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        virtualDisplayDebounceTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(seconds: delay)
            }
            guard !Task.isCancelled, let self, !self.sceneInBackground else { return }
            self.virtualDisplayDebounceTask = nil
            guard self.virtualDisplayRequests.isOpening || self.phase == .connected && self.capabilities.contains(.virtualDisplay),
                self.wantsVirtualDisplay,
                self.virtualDisplaySizingSource == .automatic,
                let mode = self.virtualDisplayRenegotiationPlanner.flush(at: ProcessInfo.processInfo.systemUptime)
            else { return }
            self.sendPlannedVirtualDisplay(mode, holdingPicture: holdingPicture)
        }
    }

    private func sendPlannedVirtualDisplay(_ mode: VirtualDisplayMode, holdingPicture: Bool) {
        let fit = NativeDisplayResolutionPlanner.viewportFitMetrics(
            imageSize: CGSize(width: mode.pixelWidth, height: mode.pixelHeight),
            fitArea: CGRect(origin: .zero, size: displayArea)
        )
        Diagnostics.record(
            category: "display",
            event: "virtual_display_request",
            fields: [
                "mode": "\(mode.width)x\(mode.height)@\(mode.density)x",
                "pixels": "\(mode.pixelWidth)x\(mode.pixelHeight)",
                "viewport": "\(Int(displayArea.width.rounded()))x\(Int(displayArea.height.rounded()))",
                "screen": "\(Int(screenSize.width.rounded()))x\(Int(screenSize.height.rounded()))",
                "nativeScale": String(format: "%.2f", Double(displayScale)),
                "fillsScreen": "\(AppSettings.shared.pictureFillsScreen)",
                "fillRatio": fit.map { String(format: "%.4f", Double($0.fillRatio)) } ?? "n/a",
                "aspectError": fit.map { String(format: "%.4f", Double($0.relativeAspectError)) } ?? "n/a",
            ]
        )
        virtualDisplayRequests.request(mode)
        if holdingPicture, phase == .connected, !virtualDisplayRequests.isIdle {
            awaitsResolutionChange = true
            armVirtualDisplayHoldWatchdogIfNeeded()
        }
    }

    var canPasteText: Bool { isControlling && capabilities.contains(.clipboard) }
    var canPasteImages: Bool { canPasteText && info.dialect == .apple }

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

    func toggleKeyboard() {
        setKeyboardVisible(!isKeyboardVisible)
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
            withAnimation(.smoothCompat(duration: 0.25)) {
                isToolbarStashed = false
                if AppSettings.shared.floatingToolbarSingleTapExpand {
                    isToolbarVisible = true
                }
            }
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
        if !on {
            screen?.cancelActiveInput()
        }
        updatePointerForTouchMode()
        #endif
        rememberState()
    }

    #if os(iOS)
    func updatePointerForTouchMode() {
        if touchesNatively {
            suppressCursorForNativeTouch = true
            if !isSystemPointerOverPicture, !isPointerLocked { hidePointerForTouch() }
        } else if isControlling {
            suppressCursorForNativeTouch = false
            updateLocalPointer(to: screen?.lastNativeTap ?? pointerPosition)
        }
    }
    #endif

    func setZoomMode(_ on: Bool) {
        guard on != isZoomModeOn else { return }
        isZoomModeOn = on
    }

    private func updatePointerInLockResumeRegion() {
        let inRegion: Bool
        if let location = lastSystemPointerLocation {
            inRegion = [toolbarHandleFrame, toolbarBarFrame].contains {
                $0?.insetBy(dx: -16, dy: -16).contains(location) == true
            }
        } else {
            inRegion = false
        }
        if pointerInLockResumeRegion != inRegion {
            pointerInLockResumeRegion = inRegion
        }
    }

    var pointerLockCanResume: Bool {
        guard pointerLockHasLocked, !isToolbarDocked else { return true }
        return pointerInLockResumeRegion
    }

    private func reportSendFailure(_ name: String, error: (any Error)?) {
        presentFileTransferAlert(AlertState(String(localized: "File Transfer Failed"), item: name, error: error))
    }


    private func updateLocalPointer(to point: CGPoint) {
        #if os(iOS)
        screen?.lastNativeTap = nil
        #endif
        pointerPosition = clampToImage(point)
        lastPointerMoveTime = CACurrentMediaTime()
        remotePointerVisible = true
        updateCursorAfterMotion()
    }

    private func syncPipelineCursorVisibility(_ visible: Bool, redraw: Bool = true) {
        if !redraw && visible == local.lastPipelineCursorVisible {
            return
        }
        local.lastPipelineCursorVisible = visible
        pipeline.setCursorPosition(pointerPosition, visible: visible, redraw: redraw)
    }

    private func updateCursorAfterMotion() {
        let redraw = !(screen?.canSkipCursorPositionRedraw ?? false)
        syncPipelineCursorVisibility(remotePointerVisible, redraw: redraw)
    }

    func movePointer(to point: CGPoint) {
        noteUserInputActivity()
        if local.isRemoteSwitcherChordActive {
            cancelRemoteSwitcherChordIfActive()
        }
        #if os(iOS)
        cancelAutoKeyboardPending()
        cancelStealthProbeReturn()
        #endif
        suppressCursorForNativeTouch = false
        updateLocalPointer(to: point)
        guard isControlling else {
            updateAssistCursor()
            return
        }
        guard !holdsPointer else { return }
        if !pointerButtons.isEmpty {
            pipeline.noteInteractiveInput()
        } else {
            pipeline.notePointerHover()
        }
        sendPointerMove(at: pointerPosition, buttons: pointerButtons)
    }

    var automaticallyUsesNativeTouch: Bool {
        #if os(iOS)
        hasInputArea || isUnfoldedPhonePortrait || PointerLock.hasTrackpad
        #else
        false
        #endif
    }

    var touchesNatively: Bool {
        isControlling && capabilities.contains(.touch) && (automaticallyUsesNativeTouch || isNativeTouchOn)
    }

    func hidePointerForTouch() {
        suppressCursorForNativeTouch = true
        guard remotePointerVisible else { return }
        remotePointerVisible = false
        syncPipelineCursorVisibility(false)
    }

    func sendTouches(_ touches: [RemoteTouch], isScrollPan: Bool = false, scrollGlideSpeed: Double? = nil) {
        guard !touches.isEmpty else { return }
        if touchesNatively {
            suppressCursorForNativeTouch = true
        }
        let isGamingMode = (local.sessionNetworkConfiguration ?? networkConfiguration).isLocalGaming || isPointerLocked
        if !isGamingMode, let speed = scrollGlideSpeed, speed > 50 {
            let glideDuration = (log(max(speed, 10.0) / 10.0) / -log(0.994)) / 1000.0 + 0.15
            pipeline.noteScrollActivity(gliding: true, glideDuration: glideDuration)
        } else if !isGamingMode && isScrollPan {
            pipeline.noteScrollActivity(gliding: false)
        } else if isGamingMode || touches.contains(where: { $0.phase != .cancelled }) {
            pipeline.noteInteractiveInput()
        }
        let now = CACurrentMediaTime()
        var hasBegan = false
        for touch in touches where touch.phase == .began {
            hasBegan = true
            if local.isRemoteSwitcherChordActive { cancelRemoteSwitcherChordIfActive() }
            noteUserInputActivity()
            #if os(iOS)
            cancelAutoKeyboardPending()
            cancelStealthProbeReturn()
            #endif
            beginPointerInput()
            nativeTouchIDs.insert(touch.id)
        }
        if ((isGamingMode || isPointerLockOn) && (touches.count >= 2 || nativeTouchIDs.count >= 2))
            || touches.count >= 3
            || nativeTouchIDs.count >= 3
        {
            local.lastGamingTouchActivityTime = now
        }
        // A touch hides the cursor of macOS 27.3, and ScreensharingAgent reports the cursor only on WindowServer's
        // hidden and visible notifications, never its state when a viewer connects, so a cursor that an earlier session
        // hid is never reported hidden (ScreensharingAgent 768.2.15.1, macOS 27.3 26C5035r,
        // UUID 868B12DB-A6D8-3667-80D7-45F925D58C5E, CursorNotificationHandler 0x10002a488..0x10002a49c;
        // screensharingd 768.2.15.1, UUID C204A2B3-CA54-3094-BF76-DD1A007EDF34,
        // daemon_SSDaemon_CursorStateChanged_rpc 0x100008b74..0x100008b8c).
        if hasBegan || (touchesNatively && remotePointerVisible) {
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
        let changed = buttons != pointerButtons
        if !buttons.contains(.primary) { remoteDragOffer = nil }
        pointerButtons = buttons
        guard isControlling else {
            updateAssistCursor()
            return
        }
        if changed {
            suppressCursorForNativeTouch = false
            pipeline.noteInteractiveInput()
        }
        sendPointer(at: pointerPosition, buttons: buttons)
    }

    func sendPointer(at position: CGPoint, buttons: PointerButtons) {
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
        noteUserInputActivity()
        if local.isRemoteSwitcherChordActive {
            cancelRemoteSwitcherChordIfActive()
        }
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
        if info.platform == .pc {
            var modifiers = Set(pressedKeys.values.compactMap { ModifierKey(keysym: $0.keysym) })
            let automatic = KeyShortcuts.shared.automaticMapping
            if !automatic || modifiers.contains(.command) {
                commandTapPending = false
                if automatic {
                    modifiers.remove(.command)
                    modifiers.insert(.control)
                }
                setSentModifiers(modifiers)
            }
        }
        pointerModifiers = stickyModifiers.subtracting(lockedModifiers).subtracting(pressedModifiers)
        stickyModifiers = []
        for modifier in ModifierKey.allCases where pointerModifiers.contains(modifier) { send(modifier.macKey, down: true) }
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
        let direction: Double = reversesScrolling ? -1 : 1
        let x = Int(pointerPosition.x)
        let y = Int(pointerPosition.y)
        let deltaX = Double(delta.x) * direction
        let deltaY = Double(delta.y) * direction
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
        if local.isRemoteSwitcherChordActive { cancelRemoteSwitcherChordIfActive() }
        noteUserInputActivity()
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

    func clampToImage(_ point: CGPoint) -> CGPoint {
        let size = imageSize
        guard size.width > 0, size.height > 0 else { return point }
        return CGPoint(x: min(max(point.x, 0), size.width - 1), y: min(max(point.y, 0), size.height - 1))
    }


    #if os(iOS)
    private struct AppSwitcherChord {
        private(set) var isActive = false

        static func isOption(_ usage: UIKeyboardHIDUsage) -> Bool {
            usage == .keyboardLeftAlt || usage == .keyboardRightAlt
        }

        static func isSwitcherKey(_ usage: UIKeyboardHIDUsage) -> Bool {
            switch usage {
            case .keyboardTab, .keyboardQ, .keyboardH, .keyboardGraveAccentAndTilde,
                 .keyboardLeftArrow, .keyboardRightArrow, .keyboardUpArrow, .keyboardDownArrow, .keyboardEscape:
                return true
            default:
                return false
            }
        }

        mutating func begin() {
            isActive = true
        }

        mutating func reset() -> Bool {
            let wasActive = isActive
            isActive = false
            return wasActive
        }
    }

    private func appSwitcherMacKey(for key: UIKey) -> MacKey? {
        if let special = Keysym.special(for: key.keyCode) {
            return MacKey(keyCode: MacKey.keyCode(for: key.keyCode, type: keyboardType), keysym: special)
        }
        let base = key.charactersIgnoringModifiers.lowercased()
        let sym = base.unicodeScalars.first.map(Keysym.character) ?? 0
        guard let keyCode = MacKey.keyCode(for: key.keyCode, type: keyboardType) else {
            return sym > 0 ? MacKey(keyCode: nil, keysym: sym) : nil
        }
        return MacKey(keyCode: keyCode, keysym: sym)
    }

    func handlePress(_ key: UIKey, down: Bool) -> Bool {
        if down, inputStabilityGuard.checkInputGate(for: "hardware_key_down") {
            return true
        }
        if down {
            noteUserInputActivity()
            if local.isRemoteSwitcherChordActive {
                cancelRemoteSwitcherChordIfActive()
            }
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
        let held = heldModifiers(from: key.modifierFlags)
        if appSwitcherChord.isActive {
            if AppSwitcherChord.isOption(usage) {
                if !down, appSwitcherChord.reset() {
                    stopRepeat()
                    if !lockedModifiers.contains(.command), !pressedModifiers.contains(.command) {
                        send(.command, down: false)
                    }
                }
                return true
            }
            if AppSwitcherChord.isSwitcherKey(usage) {
                let effectiveHeld = held.subtracting([.option]).union([.command])
                return handleKey(id: usage.rawValue, down: down, held: effectiveHeld, shortcut: nil, repeats: true) {
                    appSwitcherMacKey(for: key)
                }
            }
            if down, usage != .keyboardLeftShift, usage != .keyboardRightShift {
                if appSwitcherChord.reset() {
                    stopRepeat()
                    if !lockedModifiers.contains(.command), !pressedModifiers.contains(.command) {
                        send(.command, down: false)
                    }
                }
            }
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
                performMapping(mapping.steps, held: held)
                return true
            }
            if info.platform != .pc,
                usage == .keyboardTab,
                held.contains(.option),
                !held.contains(.command),
                !held.contains(.control)
            {
                for (id, pressed) in pressedKeys where ModifierKey(keysym: pressed.keysym) == .option {
                    pressedKeys.removeValue(forKey: id)
                    release(pressed)
                }
                appSwitcherChord.begin()
                send(.command, down: true)
                let effectiveHeld = held.subtracting([.option]).union([.command])
                return handleKey(id: usage.rawValue, down: true, held: effectiveHeld, shortcut: nil, repeats: true) {
                    appSwitcherMacKey(for: key)
                }
            }
        }
        return handleKey(id: usage.rawValue, down: down, held: held, shortcut: shortcut, repeats: true) {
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
                    if local.isRemoteSwitcherChordActive { cancelRemoteSwitcherChordIfActive() }
                    noteUserInputActivity()
                    setCapsLock(event.modifierFlags.contains(.capsLock))
                }
                return false
            }
            guard let key = Self.modifierKeys[event.keyCode] else { return false }
            if isControlling {
                if local.isRemoteSwitcherChordActive { cancelRemoteSwitcherChordIfActive() }
                noteUserInputActivity()
            }
            let flags = event.modifierFlags
            let down = flags.rawValue & Self.deviceModifierMask == 0 ? flags.contains(key.flag) : flags.rawValue & key.deviceMask != 0
            inferredModifierKeys.remove(id)
            let handled = handleKey(id: id, down: down, held: [], shortcut: nil, repeats: false) {
                MacKey(keyCode: event.keyCode, keysym: Keysym.special(forKeyCode: event.keyCode) ?? 0)
            }
            syncModifiers(flags)
            return handled
        case .keyDown where event.isARepeat:
            if isControlling {
                if local.isRemoteSwitcherChordActive { cancelRemoteSwitcherChordIfActive() }
                noteUserInputActivity()
            }
            guard let pressed = pressedKeys[id] else { return isControlling }
            send(pressed, down: true)
            return true
        case .keyDown, .keyUp:
            if event.type == .keyDown, inputStabilityGuard.checkInputGate(for: "hardware_key_down") {
                return true
            }
            if event.type == .keyDown, isControlling {
                if local.isRemoteSwitcherChordActive { cancelRemoteSwitcherChordIfActive() }
                noteUserInputActivity()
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
        if !mapped.isModifier { textCursorMayHaveMoved() }
        if secureInput, !Keysym.typesInSecureInput(mapped.keysym) {
            showSecureInputNotice()
            return true
        }
        if let previous = pressedKeys.removeValue(forKey: id) {
            release(previous)
        }
        if mapped.isModifier {
            if local.isRemoteSwitcherChordActive {
                cancelRemoteSwitcherChordIfActive()
            }
            if let canonical = ModifierKey(keysym: mapped.keysym) {
                stickyModifiers.remove(canonical)
                let removedLocked = lockedModifiers.remove(canonical) != nil
                let removedPressed = pressedModifiers.remove(canonical) != nil
                if removedLocked || removedPressed {
                    let heldByPhysical = pressedKeys.values.contains { $0 == canonical.macKey }
                    let heldBySwitcher = local.remoteSwitcherOwnsSyntheticKey
                        && local.remoteSwitcherChordModifier == canonical
                    if !heldByPhysical && !heldBySwitcher {
                        if info.platform != .pc && mapped == canonical.macKey {
                            pressedKeys[id] = mapped
                            return true
                        }
                        send(canonical.macKey, down: false)
                    }
                }
            }
            pressModifier(mapped, id: id, tappable: true)
            return true
        }
        var key = mapped
        if info.platform == .pc {
            commandTapPending = false
            var modifiers = held
            if !KeyShortcuts.shared.automaticMapping {
                modifiers = Set(held.map { KeyShortcuts.shared[modifier: $0] })
            } else if let shortcut, let output = KeyTranslations.output(for: shortcut), let chord = output.chord(for: .pc) {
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
        guard info.platform == .pc, let source = ModifierKey(keysym: key.keysym) else {
            pressedKeys[id] = key
            send(key, down: true)
            return
        }
        let modifier = KeyShortcuts.shared.automaticMapping ? source : KeyShortcuts.shared[modifier: source]
        let output = modifier == source ? key : MacKey(keysym: modifier.keysym + (key.keysym - source.keysym))
        pressedKeys[id] = output
        commandTapPending = tappable && modifier == .command
        guard modifier != .command, sentModifiers[modifier] == nil else { return }
        sentModifiers[modifier] = output
        send(output, down: true)
    }

    private func release(_ key: MacKey) {
        guard info.platform == .pc, let modifier = ModifierKey(keysym: key.keysym) else {
            if pressedKeys.values.contains(key) { return }
            if let canonical = ModifierKey(keysym: key.keysym), key == canonical.macKey {
                if lockedModifiers.contains(canonical)
                    || pressedModifiers.contains(canonical)
                    || (local.remoteSwitcherOwnsSyntheticKey && local.remoteSwitcherChordModifier == canonical)
                {
                    return
                }
            }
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
        if local.isRemoteSwitcherChordActive { cancelRemoteSwitcherChordIfActive() }
        noteUserInputActivity()
        let asText = lockedModifiers.union(pressedModifiers).union(stickyModifiers).isSubset(of: [.shift])
        if count > 0, !text.isEmpty, !stickyModifiers.isEmpty {
            for _ in 0..<count { tap(.backspace, modifiers: []) }
        } else {
            for _ in 0..<count { tapKey(.backspace) }
        }
        let typed = insertText(text)
        return asText && typed
    }

    private func insertText(_ text: String) -> Bool {
        var typed = true
        var remaining = Substring(text)
        if !lockedModifiers.union(pressedModifiers).isEmpty {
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

    func sendLauncherQuery(_ text: String) -> Bool {
        typeText(text)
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

    func showSecureInputNotice() {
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

    private static func shiftedCharacter(_ character: Character) -> Character {
        switch character {
        case "1": "!"
        case "2": "@"
        case "3": "#"
        case "4": "$"
        case "5": "%"
        case "6": "^"
        case "7": "&"
        case "8": "*"
        case "9": "("
        case "0": ")"
        case "-": "_"
        case "=": "+"
        case "[": "{"
        case "]": "}"
        case "\\": "|"
        case ";": ":"
        case "'": "\""
        case ",": "<"
        case ".": ">"
        case "/": "?"
        case "`": "~"
        default:
            String(character).uppercased().first ?? character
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
            } else if modifiers.contains(.shift), !modifiers.contains(.command), !modifiers.contains(.control) {
                let shifted = Self.shiftedCharacter(character)
                if let keystroke = MacKey.usKeystroke(for: shifted) {
                    (key, shift) = keystroke
                } else {
                    let text = String(character).uppercased()
                    guard let scalar = text.unicodeScalars.first else { return false }
                    key = MacKey(keysym: Keysym.character(scalar))
                    shift = true
                }
            } else {
                var text = String(character)
                if modifiers.contains(.command) || modifiers.contains(.control) {
                    text = modifiers.contains(.shift) ? text.uppercased() : text.lowercased()
                }
                guard let scalar = text.unicodeScalars.first else { return false }
                key = MacKey(keysym: Keysym.character(scalar))
            }
        }
        stickyModifiers = []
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
        if local.isRemoteSwitcherChordActive {
            cancelRemoteSwitcherChordIfActive()
        }
        noteUserInputActivity()
        textCursorMayHaveMoved()
        tapKey(key)
    }

    func typeKey(_ key: MacKey, modifiers: Set<ModifierKey>) {
        guard isControlling else { return }
        if local.isRemoteSwitcherChordActive {
            cancelRemoteSwitcherChordIfActive()
        }
        noteUserInputActivity()
        textCursorMayHaveMoved()
        stickyModifiers = []
        let touchModifiers = lockedModifiers.union(pressedModifiers)
        var latched = touchModifiers
        var down = Set<MacKey>()
        let previousSentModifiers: Set<ModifierKey>
        let releasedSentKeys: Set<MacKey>
        if info.platform == .pc {
            commandTapPending = false
            previousSentModifiers = Set(sentModifiers.keys)
            let keptSent = previousSentModifiers.intersection(modifiers)
            releasedSentKeys = Set(sentModifiers.compactMap { keptSent.contains($0.key) ? nil : $0.value })
            setSentModifiers(keptSent)
            latched.formUnion(keptSent)
        } else {
            previousSentModifiers = []
            releasedSentKeys = []
            for pressed in pressedKeys.values {
                if let modifier = ModifierKey(keysym: pressed.keysym) {
                    latched.insert(modifier)
                    down.insert(pressed)
                }
            }
        }
        for modifier in touchModifiers { down.insert(modifier.macKey) }
        var released: [MacKey] = []
        for modifierKey in down {
            guard let modifier = ModifierKey(keysym: modifierKey.keysym), !modifiers.contains(modifier) else { continue }
            latched.remove(modifier)
            if releasedSentKeys.contains(modifierKey) { continue }
            send(modifierKey, down: false)
            released.append(modifierKey)
        }
        tap(key, modifiers: modifiers.subtracting(latched))
        if info.platform == .pc, previousSentModifiers != Set(sentModifiers.keys) {
            setSentModifiers(previousSentModifiers)
        }
        let restoredSentKeys = Set(sentModifiers.values)
        for modifierKey in released where !restoredSentKeys.contains(modifierKey) {
            send(modifierKey, down: true)
        }
    }

    func perform(_ input: QuickInput) {
        guard isControlling else { return }
        if local.isRemoteSwitcherChordActive { cancelRemoteSwitcherChordIfActive() }
        noteUserInputActivity()
        performMapping(input.steps(for: mappingTarget), held: [])
    }

    private func tapKey(_ key: MacKey) {
        let sticky = stickyModifiers
        stickyModifiers = []
        tap(key, modifiers: sticky)
    }

    func textCursorMayHaveMoved() {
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

    func tap(_ key: MacKey, modifiers: Set<ModifierKey>) {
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
        } else if isControlling,
                  !isModifierPhysicallyHeld(modifier),
                  !isModifierOwnedBySyntheticSwitcher(modifier)
        {
            stickyModifiers.insert(modifier)
        }
    }

    func setModifier(_ modifier: ModifierKey, locked: Bool) {
        guard locked != lockedModifiers.contains(modifier) else { return }
        if locked {
            guard isControlling,
                  !isModifierPhysicallyHeld(modifier),
                  !isModifierOwnedBySyntheticSwitcher(modifier)
            else { return }
        }
        stickyModifiers.remove(modifier)
        let wasHeldBefore = isModifierRemotelyHeld(modifier)
        if locked {
            lockedModifiers.insert(modifier)
        } else {
            lockedModifiers.remove(modifier)
        }
        let isHeldAfter = isModifierRemotelyHeld(modifier)
        if wasHeldBefore != isHeldAfter {
            send(modifier.macKey, down: isHeldAfter)
        }
    }

    func setModifier(_ modifier: ModifierKey, pressed: Bool) {
        guard pressed != pressedModifiers.contains(modifier) else { return }
        if pressed {
            guard isControlling,
                  !isModifierPhysicallyHeld(modifier),
                  !isModifierOwnedBySyntheticSwitcher(modifier)
            else { return }
        }
        stickyModifiers.remove(modifier)
        let wasHeldBefore = isModifierRemotelyHeld(modifier)
        if pressed {
            pressedModifiers.insert(modifier)
        } else {
            pressedModifiers.remove(modifier)
        }
        let isHeldAfter = isModifierRemotelyHeld(modifier)
        if wasHeldBefore != isHeldAfter {
            send(modifier.macKey, down: isHeldAfter)
        }
    }

    func isModifierPhysicallyHeld(_ modifier: ModifierKey) -> Bool {
        pressedKeys.values.contains { ModifierKey(keysym: $0.keysym) == modifier }
    }

    func isModifierOwnedBySyntheticSwitcher(_ modifier: ModifierKey) -> Bool {
        local.remoteSwitcherOwnsSyntheticKey && local.remoteSwitcherChordModifier == modifier
    }

    func isModifierRemotelyHeld(_ modifier: ModifierKey) -> Bool {
        isModifierPhysicallyHeld(modifier)
            || lockedModifiers.contains(modifier)
            || pressedModifiers.contains(modifier)
            || isModifierOwnedBySyntheticSwitcher(modifier)
    }

    /// Always clears ALL UI ownership markers (`stickyModifiers`, `pressedModifiers`, `lockedModifiers`)
    /// for `modifier`, and sends remote key-up ONLY when no other owner (physical key or synthetic switcher)
    /// still holds that modifier.
    func clearUIModifierOwnership(_ modifier: ModifierKey) {
        let wasHeldBefore = isModifierRemotelyHeld(modifier)
        stickyModifiers.remove(modifier)
        pressedModifiers.remove(modifier)
        lockedModifiers.remove(modifier)
        let isHeldAfter = isModifierRemotelyHeld(modifier)
        if wasHeldBefore && !isHeldAfter {
            send(modifier.macKey, down: false)
        }
    }

    /// Always clears ALL UI ownership markers across every modifier without disturbing physical keys or
    /// sending premature key-ups for modifiers still owned by a physical key or independent switcher.
    func clearAllUIModifierOwnership() {
        let toClear = stickyModifiers.union(pressedModifiers).union(lockedModifiers)
        guard !toClear.isEmpty else { return }
        for modifier in ModifierKey.allCases where toClear.contains(modifier) {
            clearUIModifierOwnership(modifier)
        }
    }

    /// Acquires independent synthetic switcher modifier ownership. Fails closed if any physical key
    /// or UI touch modifier already owns `modifier`.
    @discardableResult
    func acquireSyntheticSwitcherModifier(_ modifier: ModifierKey) -> Bool {
        guard isControlling,
              !isModifierPhysicallyHeld(modifier),
              !pressedModifiers.contains(modifier),
              !lockedModifiers.contains(modifier),
              !stickyModifiers.contains(modifier),
              !local.remoteSwitcherOwnsSyntheticKey
        else { return false }
        let wasHeldBefore = isModifierRemotelyHeld(modifier)
        local.remoteSwitcherOwnsSyntheticKey = true
        local.remoteSwitcherChordModifier = modifier
        if !wasHeldBefore {
            send(modifier.macKey, down: true)
        }
        return true
    }

    /// Releases ONLY independent synthetic switcher ownership; sends key-up iff no physical/UI owner holds it.
    func releaseSyntheticSwitcherModifier() {
        let owned = local.remoteSwitcherOwnsSyntheticKey
        let modifier = local.remoteSwitcherChordModifier
        guard owned, let modifier else {
            local.remoteSwitcherOwnsSyntheticKey = false
            local.remoteSwitcherChordModifier = nil
            return
        }
        let wasHeldBefore = isModifierRemotelyHeld(modifier)
        local.remoteSwitcherOwnsSyntheticKey = false
        local.remoteSwitcherChordModifier = nil
        let isHeldAfter = isModifierRemotelyHeld(modifier)
        if wasHeldBefore && !isHeldAfter {
            send(modifier.macKey, down: false)
        }
    }

    /// Sends a key tap cleanly on behalf of the synthetic app switcher without cancelling the switcher itself.
    func sendSyntheticSwitcherKey(_ key: MacKey, shift: Bool = false) {
        guard isControlling, local.remoteSwitcherOwnsSyntheticKey else { return }
        textCursorMayHaveMoved()
        if shift {
            let shiftAlreadyHeld = isModifierRemotelyHeld(.shift)
            if !shiftAlreadyHeld { send(.shift, down: true) }
            send(key, down: true)
            send(key, down: false)
            if !shiftAlreadyHeld { send(.shift, down: false) }
        } else {
            send(key, down: true)
            send(key, down: false)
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
        #if os(iOS)
        if appSwitcherChord.reset() {
            send(.command, down: false)
        }
        #endif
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
        if !stickyModifiers.isEmpty { stickyModifiers = [] }
        if local.remoteSwitcherOwnsSyntheticKey, let switcherMod = local.remoteSwitcherChordModifier {
            local.remoteSwitcherOwnsSyntheticKey = false
            local.remoteSwitcherChordModifier = nil
            local.isRemoteSwitcherChordActive = false
            local.remoteSwitcherTimeoutTask?.cancel()
            local.remoteSwitcherTimeoutTask = nil
            send(switcherMod.macKey, down: false)
        }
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
}

extension SessionController {
    @MainActor
    func setLocalBitrateCap(_ capMbps: Int?) {
        guard networkConfiguration.quality == .localNetwork,
            !networkConfiguration.isOffSubnetFallback(for: activeAddress)
        else { return }
        networkConfiguration.localBitrateCapMbps = capMbps
        if let computerID {
            save { try $0.setLocalBitrateCap(capMbps, for: computerID, endpointID: local.activeEndpointID) }
        } else if let activeEndpointID = local.activeEndpointID {
            LocalBitrateCapPreferences.setCap(capMbps, for: activeEndpointID)
        }
        let previous = local.sessionNetworkConfiguration
        let isExpensiveOrConstrained = NetworkPathMonitor.shared.isExpensive || NetworkPathMonitor.shared.isConstrained
        let isConstrained = NetworkPathMonitor.shared.isConstrained
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(
            for: activeAddress,
            viaProxyTunnel: local.isProxyTunnel,
            isExpensiveOrConstrained: isExpensiveOrConstrained,
            isConstrained: isConstrained)
        if local.steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
        }
        let offerNetwork = offerNetworkConfiguration(for: effectiveNetwork)
        let currentBands = local.activeVideoBands ?? previous?.bands
        let needsRestart =
            currentBands != effectiveNetwork.bands
            || previous?.chroma != effectiveNetwork.chroma
            || previous?.maximumBitrate != effectiveNetwork.maximumBitrate
        local.sessionNetworkConfiguration = effectiveNetwork
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming, isVerifiedLAN: isVerifiedLANTransport)
        updateAudioJitterProfile()
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            setHDREnabledState(newHDR)
            session?.setHDR(newHDR)
        }
        if needsRestart && phase == .connected {
            restartMediaWithNetworkConfiguration(offerNetwork)
            Diagnostics.record(
                category: "session", event: "local_bitrate_cap_changed",
                fields: [
                    "capMbps": capMbps.map { String($0) } ?? "auto",
                    "bands": "\(offerNetwork.bands)",
                    "maxBitrateMbps": "\(offerNetwork.maximumBitrate / 1_000_000)",
                    "proxyTunnel": local.isProxyTunnel ? "true" : "false",
                ])
        }
    }
}

@Perceptible
final class SessionActivity {
    static let shared = SessionActivity()
    @PerceptionIgnored private var active = Set<ObjectIdentifier>()
    @PerceptionIgnored private var open = Set<ObjectIdentifier>()
    @PerceptionIgnored private var computerIDs: [ObjectIdentifier: UUID] = [:]
    private(set) var hasActiveSessions = false
    private(set) var activeComputerIDs: Set<UUID> = []
    #if os(macOS)
    @PerceptionIgnored private var activity: (any NSObjectProtocol)?
    #endif

    func set(_ controller: AnyObject, active isActive: Bool, open isOpen: Bool, computerID: UUID? = nil) {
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
        if isOpen || isActive {
            if let computerID {
                computerIDs[id] = computerID
            }
        } else {
            computerIDs.removeValue(forKey: id)
        }
        updateState()
    }

    func remove(_ id: ObjectIdentifier) {
        active.remove(id)
        open.remove(id)
        computerIDs.removeValue(forKey: id)
        updateState()
    }

    private func updateState() {
        let hasOpen = !open.isEmpty || !active.isEmpty
        if hasOpen != hasActiveSessions {
            hasActiveSessions = hasOpen
        }
        let liveIDs = Set(active.compactMap { computerIDs[$0] })
        if liveIDs != activeComputerIDs {
            activeComputerIDs = liveIDs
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
    private var activeMediaConfigGeneration: UInt64 = 0
    private var pendingMediaConfigGeneration: UInt64 = 0
    private var acceptsAudio: Bool
    private var detached = false
    private var decoder: VideoDecoder!
    private var audioPlayer: AudioPlayer?
    private var audioJitterProfile: AudioPlayer.JitterProfile = .balanced
    private var isVideo = false
    private var sceneInBackground = false
    private var skippedFramesDuringHold = false
    private var loggedUnknownCursors: Set<UInt64> = []
    weak var session: (any RemoteSession)?

    @MainActor
    init(controller: SessionController, pipeline: DisplayPipeline, sessionGeneration: UInt64) {
        self.controller = controller
        self.pipeline = pipeline
        self.sessionGeneration = sessionGeneration
        self.acceptsAudio = !controller.local.isHeadlessFileTransfer && controller.receivesAudio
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
        skippedFramesDuringHold = false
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

    func setAudioJitterProfile(_ profile: AudioPlayer.JitterProfile) {
        lock.lock()
        audioJitterProfile = profile
        audioPlayer?.setJitterProfile(profile)
        lock.unlock()
    }

    func expectMediaConfigRestart(generation: UInt64) {
        lock.lock()
        pendingMediaConfigGeneration = generation
        lock.unlock()
    }

    func setAcceptsAudio(_ accepts: Bool) {
        lock.lock()
        acceptsAudio = accepts
        let player: AudioPlayer?
        if !accepts {
            player = audioPlayer
            audioPlayer = nil
        } else {
            player = nil
        }
        lock.unlock()
        player?.stop()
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
            debugInfo.resetVideoPendingFrames()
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
        lock.lock()
        if detached {
            lock.unlock()
            return
        }
        let generation = activeMediaConfigGeneration
        lock.unlock()
        decoder.setFormat(format)
        sessionVideoStarted()
        onMain { $0.handle(videoFormat: format, mediaConfigGeneration: generation) }
    }

    func sessionVideoRestarting() {
        lock.lock()
        guard !detached else {
            lock.unlock()
            return
        }
        activeMediaConfigGeneration = pendingMediaConfigGeneration
        skippedFramesDuringHold = false
        lock.unlock()
        decoder.reset()
        pipeline.restartVideo(generation: sessionGeneration)
        debugInfo.resetVideoPendingFrames()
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
        debugInfo.resetVideoPendingFrames()
        let size = pipeline.screenSize
        onMain { $0.handle(screenWidth: size.width, height: size.height, video: true, resized: false) }
    }

    func sessionVideoStopped(failure: MediaFailure?) {
        lock.lock()
        if detached {
            lock.unlock()
            return
        }
        activeMediaConfigGeneration = pendingMediaConfigGeneration
        isVideo = false
        skippedFramesDuringHold = false
        let player = audioPlayer
        audioPlayer = nil
        lock.unlock()
        decoder.reset()
        player?.stop()
        pipeline.endVideo(generation: sessionGeneration)
        debugInfo.resetVideoPendingFrames()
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
        if shouldDropInboundVideoFrameDuringHold() { return }
        decoder.decode(unit)
    }

    func shouldDropInboundVideoFrameDuringHold() -> Bool {
        guard pipeline.isHoldingVideo else { return false }
        lock.lock()
        if !detached {
            skippedFramesDuringHold = true
        }
        lock.unlock()
        return true
    }

    func videoHoldDidEnd() {
        lock.lock()
        let skipped = skippedFramesDuringHold
        skippedFramesDuringHold = false
        let detachedNow = detached
        lock.unlock()
        guard !detachedNow, skipped else { return }
        session?.requestKeyframe()
    }

    func sessionDecodedVideo(_ frame: DecodedVideoFrame) {
        guard !isDetached else { return }
        let timing = frame.timing
        pipeline.setVideoFrame(frame, generation: sessionGeneration) { [weak self] picture in
            self?.pictureReady(picture, arrival: timing.arrival, capture: timing.capture, composed: timing.composed)
        }
    }

    func sessionAudioFormatChanged(_ format: AudioFormat) {
        lock.lock()
        guard !detached, acceptsAudio else {
            lock.unlock()
            return
        }
        let jitterProfile = audioJitterProfile
        lock.unlock()
        let player: AudioPlayer?
        do {
            player = try AudioPlayer(
                format: format,
                jitterProfile: jitterProfile,
                failed: { [weak self] error in self?.onMain { $0.audioFailed(error) } },
                stopped: { [weak self] in self?.onMain { $0.closeIfSuspending() } }
            )
        } catch {
            player = nil
            onMain { $0.audioFailed(error) }
        }
        lock.lock()
        if detached || !acceptsAudio {
            lock.unlock()
            player?.stop()
            return
        }
        let previous = audioPlayer
        audioPlayer = player
        player?.setInBackground(sceneInBackground)
        if audioJitterProfile != jitterProfile {
            player?.setJitterProfile(audioJitterProfile)
        }
        lock.unlock()
        previous?.stop()
    }

    func sessionMicrophoneChanged(_ format: AudioFormat?) {
        guard !isDetached else { return }
        onMain { $0.handle(microphone: format) }
    }

    func sessionReceivedAudio(_ unit: AudioAccessUnit) {
        lock.lock()
        guard !detached, acceptsAudio, let player = audioPlayer else {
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

    func sessionDisplaysAndScreenLockChanged(
        _ displays: [RemoteDisplay],
        selection: DisplaySelection,
        screenLocked: Bool,
        metadata: RemoteLockSignalMetadata? = nil
    ) {
        guard !isDetached else { return }
        onMain {
            if screenLocked {
                $0.invalidatePendingAppSearch()
                $0.cancelRemoteSwitcherChordIfActive()
            }
            $0.handle(displays: displays, selection: selection, screenLocked: screenLocked, metadata: metadata)
        }
    }

    func sessionScreenLockChanged(_ locked: Bool) {
        guard !isDetached else { return }
        onMain {
            if locked {
                $0.invalidatePendingAppSearch()
                $0.cancelRemoteSwitcherChordIfActive()
            }
            $0.handle(screenLocked: locked)
        }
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
        let hasCursor = cursor != nil
        onMain { $0.handle(cursorKind: kind, hasCursor: hasCursor) }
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

    func sessionKeyboardSourceChanged(_ source: String?, secureInput: Bool, flags: UInt32? = nil) {
        guard !isDetached else { return }
        onMain { $0.handle(keyboardSource: source, secureInput: secureInput, flags: flags) }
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

private extension SessionFailure {
    static var missingSelectedAddress: Self {
        Self(.other, message: String(localized: "The selected address has changed. Choose it again.", table: "DeviceGallery"))
    }
}
