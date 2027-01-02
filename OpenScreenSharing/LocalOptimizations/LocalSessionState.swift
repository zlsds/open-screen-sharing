import CoreGraphics
import Foundation
import Perception
#if os(iOS)
import GameController
import UIKit
#else
import AppKit
#endif

struct FileTransferItem: Identifiable, Equatable {
    let uid: UUID
    let transferID: Int64
    let direction: FileTransfer.Direction
    var name: String
    var transferred: Int64
    var total: Int64
    var state: FileTransfer.State
    var localURL: URL?
    var isCancelling: Bool

    var id: UUID { uid }
    var isActive: Bool { state == .running }
}

@Perceptible
final class LocalSessionState {
    // MARK: - Observable Stream & Tunnel State
    var sessionNetworkConfiguration: NetworkConfiguration?
    var isProxyTunnel = false
    var streamBandMode: StreamBandMode = .automatic
    var internetFullChroma = false
    var activeVideoBands: Int?
    var activeEndpointID: UUID?

    // MARK: - Observable File Transfer State
    var isShowingFileTransfers = false
    var fileTransfers: [FileTransferItem] = []
    @PerceptionIgnored var isHeadlessFileTransfer = false
    @PerceptionIgnored var appLaunchTask: Task<Void, Never>?
    @PerceptionIgnored var appLaunchGeneration: UInt64 = 0
    @PerceptionIgnored var inputActivityGeneration: UInt64 = 0
    @PerceptionIgnored weak var pendingAppSearchSession: AnyObject?
    @PerceptionIgnored var pendingAppSearchHostKey: String?
    @PerceptionIgnored var pendingAppSearchInputGeneration: UInt64 = 0
    var pendingAppSearchName: String?
    var pendingAppSearchGeneration: UInt64 = 0
    var pendingAppSearchStatus: String?
    var isRemoteSwitcherChordActive = false
    var remoteSwitcherChordModifier: ModifierKey?
    @PerceptionIgnored var remoteSwitcherOwnsSyntheticKey = false
    @PerceptionIgnored var remoteSwitcherGeneration: UInt64 = 0
    @PerceptionIgnored var remoteSwitcherLeaseGeneration: UInt64 = 0
    @PerceptionIgnored var remoteSwitcherHostKey: String?
    @PerceptionIgnored weak var remoteSwitcherSession: AnyObject?
    @PerceptionIgnored var remoteSwitcherTimeoutTask: Task<Void, Never>?
    var isShowingIPadAppsPopover = false
    var requestedEditPortraitDeck = false
    var sshRemoteApps: [RemoteSSHAppItem] = []
    var isLoadingSSHRemoteApps = false
    var sshRemoteAppsError: String?
    var hasLoadedSSHRemoteApps = false
    var sshRemoteAppIconsRevision: Int = 0
    @PerceptionIgnored var sshRemoteAppsTask: Task<Void, Never>?
    @PerceptionIgnored var sshRemoteAppsIconsTask: Task<Void, Never>?
    @PerceptionIgnored var sshRemoteAppsLastRefreshedAt: TimeInterval = 0
    @PerceptionIgnored var sshRemoteAppsGeneration: UInt64 = 0
    @PerceptionIgnored var sshAXTrusted: Bool?
    var fileTransferAlert: AlertState?
    @PerceptionIgnored nonisolated let screenshotToastID = UUID()

    // MARK: - Observable Cursor & Biometric Unlock State
    @PerceptionIgnored var currentCursorKind: StandardCursor?
    var isPromptingUnlockPassword = false
    var pendingLegacyMigrationConsent: LegacyMigrationConsentToken?
    var isUnlockingWithBiometrics = false
    var biometricUnlockStatusMessage: String?
    var biometricPasswordSubmitted = false
    var biometricUnlockConfirmed = false
    var isWakeOnLANActive = false
    var wakeOnLANStatusMessage: String?
    var isConfirmingUnverifiedBiometricUnlock = false
    var isRemoteScreenLocked = false
    var hasKnownScreenLockState = false
    var hasKeychainUnlockPassword = false
    var hasStoredAccountPassword = false
    var isUnlockBannerDismissed = false
    var connectedRecently = false

    // MARK: - Biometric Unlock Internals
    @PerceptionIgnored var connectBannerWindowTask: Task<Void, Never>?
    @PerceptionIgnored var lastDisplayLayoutTime: CFTimeInterval = 0
    @PerceptionIgnored var secureInputExitedAt: CFTimeInterval = 0
    @PerceptionIgnored var secureInputExitDebounceTask: Task<Void, Never>?
    @PerceptionIgnored var hasAutoAttemptedBiometricUnlock = false
    @PerceptionIgnored var autoBiometricUnlockTask: Task<Void, Never>?
    @PerceptionIgnored var biometricAuthTask: Task<Void, Never>?
    @PerceptionIgnored var biometricAuthGeneration: UInt64 = 0
    @PerceptionIgnored var biometricSessionGeneration: UInt64 = 0
    @PerceptionIgnored var biometricFrameGeneration: UInt64 = 0
    @PerceptionIgnored var biometricCredentialRevision: UInt64 = 0
    @PerceptionIgnored var biometricLastCredentialDigest: String = ""
    @PerceptionIgnored nonisolated(unsafe) var biometricSettingsObserver: (any NSObjectProtocol)?
    @PerceptionIgnored nonisolated(unsafe) var biometricCredentialsObserver: (any NSObjectProtocol)?
    @PerceptionIgnored var biometricAuthAllowsUnverified = false
    @PerceptionIgnored var biometricStatusClearTask: Task<Void, Never>?
    @PerceptionIgnored var wakeOnLANTask: Task<Void, Never>?
    @PerceptionIgnored var wolAttemptGeneration: UInt64 = 0
    @PerceptionIgnored var wolActiveEndpointKey: String?
    @PerceptionIgnored var wakeDisplayWaitTask: Task<Void, Never>?
    @PerceptionIgnored var unlockConfirmTimeoutTask: Task<Void, Never>?
    @PerceptionIgnored var wakeUnlockCoordinatorStorage: AnyObject?

    // MARK: - Diagnostics Internals
    @PerceptionIgnored var isDebugOverlayVisible = false
    @PerceptionIgnored var diagnosticsSamplingTask: Task<Void, Never>?
    @PerceptionIgnored var diagnosticsSamplingInterval: TimeInterval = 0
    @PerceptionIgnored var lastKnownRoundTripMilliseconds: Double?
    @PerceptionIgnored nonisolated(unsafe) var diagnosticsSettingsObserver: (any NSObjectProtocol)?
    @PerceptionIgnored var hudFPSSamplingTask: Task<Void, Never>?
    @PerceptionIgnored var hudFPSWindow = PresentedFPSWindow()
    @PerceptionIgnored var lastHUDDelayBucket: Int?
    @PerceptionIgnored var hudNetworkSequenceFloor: UInt64 = 0
    var realtimeHUDFPSInteger: Int?
    var realtimeHUDDelayMilliseconds: Double?

    // MARK: - Roaming, Reconnect & Cursor Assets Internals
    @PerceptionIgnored var offeredVideoBands: Int?
    @PerceptionIgnored var serverNegotiatedSingleBand = false
    @PerceptionIgnored var mediaConfigGeneration: UInt64 = 0
    @PerceptionIgnored var videoStabilityTask: Task<Void, Never>?
    @PerceptionIgnored var pathBandAdaptTask: Task<Void, Never>?
    @PerceptionIgnored var pathRoamTask: Task<Void, Never>?
    @PerceptionIgnored var mode5RecoveryTask: Task<Void, Never>?
    @PerceptionIgnored var pathGeneration: UInt64 = 0
    @PerceptionIgnored var mode5RecoveryProbesThisPath = 0
    @PerceptionIgnored var inPlaceMediaRestartAttempts = 0
    @PerceptionIgnored var cursorAssetsTask: Task<Void, Never>?
    @PerceptionIgnored var waitingForNetworkPath = false
    @PerceptionIgnored var reconnectBackoffActive = false
    @PerceptionIgnored nonisolated(unsafe) var pathObserverID: UUID?
    @PerceptionIgnored var steppedDownToCoreDevice = false
    @PerceptionIgnored var silentEndpoints: Set<String> = []
    @PerceptionIgnored var lastSilentEndpointKey: String?
    @PerceptionIgnored var isRecoveringReconnect = false
    @PerceptionIgnored var lastPipelineCursorVisible = true
    #if os(macOS)
    @PerceptionIgnored nonisolated(unsafe) var workspaceNotificationCenter: NotificationCenter?
    #endif

    // MARK: - Clipboard Sync & Deferred Paste Internals
    nonisolated struct ClipboardWriteGuardState: Sendable {
        var sessionGeneration: UInt64 = 0
        var writeGeneration: UInt64 = 0
    }

    nonisolated struct PendingPointerMove: Sendable {
        var session: any RemoteSession
        var x: Int
        var y: Int
        var buttons: PointerButtons
        var clickCount: Int
    }

    nonisolated struct PendingPointerMoveState: Sendable {
        var generation: UInt64 = 0
        var move: PendingPointerMove?
    }

    @PerceptionIgnored var lastRemoteClipboardFingerprint: Data?
    @PerceptionIgnored var syncedClipboardChangeCount: Int?
    @PerceptionIgnored var skippedAutoSyncClipboardChangeCount: Int?
    @PerceptionIgnored var inFlightClipboardChangeCount: Int?
    @PerceptionIgnored var inFlightClipboardTicket: UInt64 = 0
    @PerceptionIgnored var clipboardTicket: UInt64 = 0
    @PerceptionIgnored var lastConfirmedClipboardTicket: UInt64 = 0
    @PerceptionIgnored var activePasteID: UInt64?
    @PerceptionIgnored var pendingPasteID: UInt64?
    @PerceptionIgnored var pasteDeferralTimeoutTask: Task<Void, Never>?
    @PerceptionIgnored var nextPasteID: UInt64 = 0
    @PerceptionIgnored var deferredInputsAfterPaste: [(move: PendingPointerMove?, cancelsPendingPaste: Bool, action: @Sendable (any RemoteSession) -> Void)] = []
    @PerceptionIgnored var clipboardWriteInFlightCount = 0
    @PerceptionIgnored let clipboardWriteGuard = LockedState(initialState: ClipboardWriteGuardState())
    @PerceptionIgnored let clipboardQueue = DispatchQueue(
        label: "io.nekohasekai.screensharing.clipboard", qos: .userInitiated
    )

    // MARK: - Input Acceleration & Pointer Coalescing Internals
    @PerceptionIgnored let inputDispatchQueue = DispatchQueue(
        label: "io.nekohasekai.screensharing.input", qos: .userInteractive
    )
    @PerceptionIgnored let pendingPointerMove = LockedState(initialState: PendingPointerMoveState())
    @PerceptionIgnored var suppressRemotePointerUntil: CFTimeInterval = 0
    @PerceptionIgnored var lastCursorUpdateTime: CFTimeInterval = 0
    @PerceptionIgnored var lastGamingTouchActivityTime: CFTimeInterval = 0
    @PerceptionIgnored var lastScrollPanEndTime: TimeInterval = 0
    @PerceptionIgnored var isScrollMomentumActive: Bool = false
    @PerceptionIgnored var scrollMomentumExpiresAt: TimeInterval = 0

    // MARK: - iOS Auto-Keyboard & Pasteboard Observer Internals
    #if os(iOS)
    enum AutoKeyboardPendingAction {
        case show(viewPoint: CGPoint, tapTime: CFTimeInterval)
        case maybeHide(viewPoint: CGPoint, tapTime: CFTimeInterval)
    }

    @PerceptionIgnored nonisolated(unsafe) var pasteboardObserver: (any NSObjectProtocol)?
    @PerceptionIgnored var pasteboardSyncTask: Task<Void, Never>?
    @PerceptionIgnored var autoKeyboardWindowTask: Task<Void, Never>?
    @PerceptionIgnored var autoKeyboardFollowUpProbeTask: Task<Void, Never>?
    @PerceptionIgnored var autoKeyboardNudgeReturnTask: Task<Void, Never>?
    @PerceptionIgnored var autoKeyboardIBeamConfirmTask: Task<Void, Never>?
    @PerceptionIgnored var autoKeyboardSSHQueryTask: Task<Void, Never>?
    @PerceptionIgnored var lastIBeamTapTime: TimeInterval = 0
    @PerceptionIgnored var lastIBeamTapPoint: CGPoint?
    @PerceptionIgnored var stealthProbeIgnoreHideUntil: CFTimeInterval = 0
    @PerceptionIgnored var autoKeyboardPendingAction: AutoKeyboardPendingAction?
    @PerceptionIgnored var lastTapViewPoint: CGPoint?
    @PerceptionIgnored var lastTouchImagePoint: CGPoint?
    @PerceptionIgnored var recentNativeTapTimes: [CFTimeInterval] = []
    @PerceptionIgnored var keyboardManualDismiss: (time: TimeInterval, point: CGPoint?)?
    @PerceptionIgnored var isAutoDismissingKeyboard = false
    #endif
}
