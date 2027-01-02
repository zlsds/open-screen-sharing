import CoreGraphics
import CoreMedia
import Foundation
import QuartzCore
import Libsharing
import os

nonisolated final class LibsharingRemoteSession: RemoteSession, @unchecked Sendable {
    private let configuration: SessionConfiguration
    private let lock = NSLock()
    private let session: Session?
    private let handler: LibsharingHandler
    private var receivesAudio: Bool
    private var networkConfiguration: NetworkConfiguration
    private var highPerformanceRunning = false
    private var supportsHighPerformance = false
    private weak var delegate: SessionEventSink?

    init(configuration: SessionConfiguration, delegate: SessionEventSink) {
        LibsharingLog.installed
        self.configuration = configuration
        self.delegate = delegate
        receivesAudio = configuration.receivesAudio
        networkConfiguration = configuration.networkConfiguration
        let options = newSessionOptions()!
        options.protocol = configuration.remoteProtocol.libsharingValue
        options.platform =
            switch configuration.platform {
            case .mac: PlatformMac
            case .pc: PlatformPC
            case nil: PlatformUnknown
            }
        options.trustedFingerprint = configuration.trustedFingerprint
        options.allowUnverifiedLogin = configuration.allowsUnverifiedLogin
        options.keyboardLayout = Int32(configuration.keyboardLayout)
        options.audio = configuration.receivesAudio
        options.microphone = configuration.sendsAudio
        options.host = configuration.address.host
        options.port = Int32(configuration.address.port)
        configuration.credentials.apply(to: options, observes: configuration.startsInObserveMode)
        options.quality = configuration.quality.libsharingValue
        options.mode = (configuration.startsInObserveMode ? SessionMode.observe : .control).libsharingValue
        options.sharedClipboard = configuration.sharesClipboard
        options.clientName = configuration.clientName
        options.decoderMaxPixelRate = DecoderCapabilities.current.maximumPixelRate
        options.updateRate = Int32(configuration.updateRate)
        options.fileTransferOnly = configuration.fileTransferOnly
        options.awaitVirtualDisplay = configuration.awaitsVirtualDisplay
        options.keepAlive = configuration.keepsAlive
        options.disableUDP = configuration.disablesUDP
        options.cacheName = configuration.cacheName
        options.cacheDirectory = AppDirectory.caches.path
        if configuration.remoteProtocol == .vnc, configuration.relayConfiguration.isActiveConfiguration {
            options.relayEnabled = true
            options.relayRFBPort = Int32(configuration.relayConfiguration.effectiveRFBPort)
        }

        let handler = LibsharingHandler(delegate: delegate, remoteProtocol: configuration.remoteProtocol, platform: configuration.platform)
        handler.forwardsClipboard = configuration.sharesClipboard
        self.handler = handler
        do {
            session = try newSession(options, handler)
        } catch {
            session = nil
            delegate.sessionPhaseChanged(.failed(SessionFailure(.other, message: error.localizedDescription)))
            return
        }
        handler.session = session
        handler.onConnected = { [weak self] supportsHighPerformance in
            self?.connected(supportsHighPerformance: supportsHighPerformance)
        }
        handler.onMediaStopped = { [weak self] errorCode in
            guard let self else { return }
            if errorCode != MediaErrorRestarting {
                self.lock.lock()
                self.highPerformanceRunning = false
                self.lock.unlock()
            }
        }
    }

    func connect() {
        if configuration.fileTransferOnly {
            try? session?.setVisible(false)
        }
        do {
            try session?.connect()
        } catch {
            delegate?.sessionPhaseChanged(.failed(SessionFailure(.unreachable, message: error.localizedDescription)))
        }
    }

    func stop() {
        if configuration.remoteProtocol == .vnc {
            AvailabilityProbe.noteVNCSessionClosed()
        }
        session?.disconnect()
    }

    func abort() {
        if configuration.remoteProtocol == .vnc {
            AvailabilityProbe.noteVNCSessionClosed()
        }
        session?.abort()
    }

    func answerSessionChoice(_ prompt: SessionChoicePrompt, choice: SessionChoice) {
        let answer =
            switch choice {
            case .shareConsole: SessionChoiceShareConsole
            case .ownSession: SessionChoiceOwnSession
            case .cancel: SessionChoiceCancel
            }
        try? session?.answerPrompt(prompt.id, answer)
    }

    func sendPointer(x: Int, y: Int, buttons: PointerButtons, clickCount: Int) {
        var mask: Int32 = 0
        if buttons.contains(.primary) { mask |= ButtonLeft }
        if buttons.contains(.middle) { mask |= ButtonMiddle }
        if buttons.contains(.secondary) { mask |= ButtonRight }
        try? session?.sendPointer(Int32(x), Int32(y), mask, Int32(clickCount))
    }

    func sendScroll(x: Int, y: Int, deltaX: Double, deltaY: Double) {
        let pointsPerPixel = handler.pointsPerPixel
        try? session?.sendScroll(Int32(x), Int32(y), deltaX * pointsPerPixel, deltaY * pointsPerPixel)
    }

    func sendTouches(_ touches: [RemoteTouch]) {
        guard let session, !touches.isEmpty else { return }
        var frame: [Touch] = []
        frame.reserveCapacity(touches.count)
        for touch in touches {
            let phase =
                switch touch.phase {
                case .began: TouchPhaseBegan
                case .moved: TouchPhaseMoved
                case .ended: TouchPhaseEnded
                case .cancelled: TouchPhaseCancelled
                }
            frame.append(Touch(id: touch.id, phase: phase, x: Int32(touch.location.x.rounded(.down)), y: Int32(touch.location.y.rounded(.down))))
        }
        try? session.sendTouches(frame)
    }

    func sendKey(_ key: MacKey, keyboardType: MacKeyboardType, down: Bool) {
        guard let keyCode = key.keyCode else {
            try? session?.sendKey(Int32(bitPattern: key.keysym), down)
            return
        }
        let type =
            switch keyboardType {
            case .ansi: KeyboardANSI
            case .iso: KeyboardISO
            case .jis: KeyboardJIS
            }
        try? session?.sendKeyCode(Int32(keyCode), type, Int32(bitPattern: key.keysym), down)
    }

    func sendText(_ text: String) throws {
        try session?.sendText(text)
    }

    func pasteText(_ text: String) throws {
        try session?.pasteText(text)
    }

    func selectKeyboardSource(_ id: String) {
        try? session?.selectKeyboardSource(id)
    }

    func sendMagnify(x: Int, y: Int, magnification: Double, phase: GesturePhase) {
        try? session?.sendMagnify(Int32(x), Int32(y), magnification, phase.libsharingValue)
    }

    func sendRotate(x: Int, y: Int, degrees: Double, phase: GesturePhase) {
        try? session?.sendRotate(Int32(x), Int32(y), degrees, phase.libsharingValue)
    }

    func sendScrollPhase(x: Int, y: Int, deltaX: Double, deltaY: Double, phase: GesturePhase) {
        let pointsPerPixel = handler.pointsPerPixel
        try? session?.sendScrollPhase(Int32(x), Int32(y), deltaX * pointsPerPixel, deltaY * pointsPerPixel, phase.libsharingValue)
    }

    func startScrollMomentum(x: Int, y: Int, velocityX: Double, velocityY: Double) {
        let pointsPerPixel = handler.pointsPerPixel
        try? session?.startScrollMomentum(Int32(x), Int32(y), velocityX * pointsPerPixel, velocityY * pointsPerPixel)
    }

    func stopScrollMomentum() {
        session?.stopScrollMomentum()
    }

    func sendSystemCommand(_ command: SystemCommand) {
        let value =
            switch command {
            case .missionControl: SystemCommandMissionControl
            case .appWindows: SystemCommandAppWindows
            case .showDesktop: SystemCommandShowDesktop
            case .launchpad: SystemCommandLaunchpad
            }
        try? session?.sendSystemCommand(value)
    }

    func setAssistCursor(x: Int, y: Int, pressed: Bool) {
        try? session?.setAssistCursor(Int32(x), Int32(y), pressed)
    }

    func hideAssistCursor() {
        try? session?.hideAssistCursor()
    }

    func setMode(_ mode: SessionMode) {
        try? session?.setMode(mode.libsharingValue)
    }

    func selectDisplay(_ selection: DisplaySelection) {
        switch selection {
        case .all: try? session?.selectDisplay(AllDisplays)
        case .display(let id): try? session?.selectDisplay(id)
        }
    }

    func setQuality(_ quality: SessionQuality) {
        try? session?.setQuality(quality.libsharingValue)
    }

    func startHighPerformance() {
        lock.lock()
        let supported = supportsHighPerformance
        lock.unlock()
        if supported {
            startHighPerformanceWithConnection()
        } else {
            handler.reportMediaFailure(MediaFailure(.unsupported))
        }
    }

    private func connected(supportsHighPerformance: Bool) {
        lock.lock()
        self.supportsHighPerformance = supportsHighPerformance
        if !supportsHighPerformance {
            highPerformanceRunning = false
        }
        lock.unlock()
    }

    func startHighPerformanceWithConnection() {
        guard let session else { return }
        lock.lock()
        guard !highPerformanceRunning else {
            lock.unlock()
            return
        }
        highPerformanceRunning = true
        lock.unlock()
        let options: HighPerformanceOptions
        do {
            options = try highPerformanceOptions()
        } catch {
            lock.lock()
            highPerformanceRunning = false
            lock.unlock()
            handler.reportMediaFailure(MediaFailure(.undecodable, message: error.localizedDescription))
            return
        }
        do {
            try session.startHighPerformance(options)
        } catch {
            lock.lock()
            highPerformanceRunning = false
            lock.unlock()
            handler.reportMediaFailure(MediaFailure(.other, message: error.localizedDescription))
        }
    }

    func stopHighPerformance() {
        lock.lock()
        highPerformanceRunning = false
        lock.unlock()
        session?.stopHighPerformance()
    }

    private func highPerformanceOptions() throws -> HighPerformanceOptions {
        let options = newHighPerformanceOptions()!
        let capabilities = DecoderCapabilities.current
        guard capabilities.supportsHEVC || capabilities.supportsH264 else { throw MessageError("this device has no hardware decoder for HEVC or H.264") }
        let allSupportedCodecs: Int32 =
            (capabilities.supportsHEVC ? DecoderCodecHEVC : 0)
            | (capabilities.supportsH264 ? DecoderCodecH264 : 0)
        options.supportedCodecs = allSupportedCodecs
        lock.lock()
        let network = networkConfiguration
        let audio = receivesAudio
        lock.unlock()
        options.pixelFormats = network.chroma.pixelFormats(available: capabilities.pixelFormats)
        if network.chroma == .yuv444 && capabilities.supportsFullChroma {
            options.supportedCodecs = DecoderCodecHEVC
        }
        options.audio = audio
        options.videoMode = network.usesCoreDevice ? VideoModeCoreDevice : VideoModeRemoteDesktop
        options.bands = Int32(network.bands)
        options.maximumBitrate = network.maximumBitrate
        options.immediatePlayout = network.schedulesPresentation
        options.autoSingleBandOnProxyTunnel = network.usesAutoProxyTunnelSingleBand(for: configuration.address)
        options.singleBandMaximumBitrate = network.singleBandMaximumBitrate
        options.singleBandSupportedCodecs = allSupportedCodecs
        if configuration.remoteProtocol == .vnc, configuration.relayConfiguration.isActiveConfiguration {
            let relay = configuration.relayConfiguration
            options.relayEnabled = true
            options.relayPSK = relay.normalizedPSKHex
            options.relayControlPort = Int32(relay.effectiveControlPort)
            options.relayVideoPort = Int32(relay.effectiveVideoPort)
            options.relayAudioPort = Int32(relay.effectiveAudioPort)
        }
        return options
    }

    @discardableResult
    func updateNetworkConfiguration(_ networkConfiguration: NetworkConfiguration, restart: Bool) -> Bool {
        lock.lock()
        self.networkConfiguration = networkConfiguration
        let running = highPerformanceRunning
        lock.unlock()
        guard restart, running, let session, let options = try? highPerformanceOptions() else { return false }
        do {
            try session.restartHighPerformance(options)
            return true
        } catch {
            return false
        }
    }

    func uploadFile(_ localURL: URL, remoteFolder: String) throws -> Int64 {
        guard let session else { throw MessageError("not connected") }
        return try session.uploadFile(localURL.path, remoteFolder)
    }

    func downloadFile(_ remotePath: String, localFolder: URL) throws -> Int64 {
        guard let session else { throw MessageError("not connected") }
        return try session.downloadFile(remotePath, localFolder.path)
    }

    func downloadFiles(_ remotePaths: [String], localFolder: URL) throws {
        guard let session else { throw MessageError("not connected") }
        try session.downloadFiles(remotePaths, localFolder.path)
    }

    func setCursorAssets(_ assets: MacCursorAssets?) {
        handler.setCursorAssets(assets)
    }

    func startDrop(names: [String]) throws -> Int64 {
        guard let session else { throw MessageError("not connected") }
        return try session.startDrop(names)
    }

    func cancelDrag(_ id: Int64) {
        try? session?.cancelDrag(id)
    }

    func cancelRemoteDrag() throws {
        guard let session else { throw MessageError("not connected") }
        try session.cancelRemoteDrag()
    }

    func cancelTransfer(_ id: Int64) {
        session?.cancelTransfer(id)
    }

    func setReceivesAudio(_ receivesAudio: Bool) {
        lock.lock()
        let changed = receivesAudio != self.receivesAudio
        self.receivesAudio = receivesAudio
        let running = highPerformanceRunning
        lock.unlock()
        guard changed, running, let session, let options = try? highPerformanceOptions() else { return }
        try? session.restartHighPerformance(options)
    }

    func sendMicrophoneAudio(_ data: Data) {
        try? session?.sendMicrophoneAudio(data)
    }

    func requestRefresh() {
        try? session?.requestRefresh()
    }

    func requestKeyframe() {
        try? session?.requestKeyframe()
    }

    func statistics() -> SessionStatistics? {
        guard let statistics = session?.statistics() else { return nil }
        return SessionStatistics(
            roundTripMilliseconds: statistics.roundTripKnown ? statistics.roundTripMilliseconds : nil,
            receivedBytes: statistics.receivedBytes,
            encoding: statistics.encoding.isEmpty ? nil : statistics.encoding,
            packets: statistics.udp ? PacketStatistics(received: statistics.packets, expected: statistics.packetsExpected) : nil,
            video: statistics.highPerformance
                ? VideoStreamStatistics(
                    losses: statistics.videoLosses,
                    keyframeRequests: statistics.keyframeRequests,
                    videoLatePackets: statistics.videoLatePackets,
                    oneWayDelayMilliseconds: statistics.oneWayDelayMilliseconds != 0 && statistics.oneWayDelayMilliseconds.isFinite
                        ? statistics.oneWayDelayMilliseconds : nil,
                    relayActive: statistics.relayActive,
                    relayFECRecovered: statistics.relayFECRecovered,
                    relayRTXRecovered: statistics.relayRTXRecovered
                ) : nil
        )
    }

    var displayWidthMultiple: Int {
        session.map { Int($0.displayWidthMultiple()) } ?? 1
    }

    func setVirtualDisplay(_ mode: VirtualDisplayMode, largestSide: Int) {
        try? session?.setVirtualDisplay(Int32(mode.width), Int32(mode.height), Double(mode.density), Int32(largestSide), Int32(largestSide))
    }

    func setVisible(_ visible: Bool) {
        try? session?.setVisible(configuration.fileTransferOnly ? false : visible)
    }

    func setKeepsAwake(_ enabled: Bool) {
        try? session?.setKeepsAwake(enabled)
    }

    func setHDR(_ enabled: Bool) {
        try? session?.setHDR(enabled)
    }

    func setUpdateRate(_ rate: Int) {
        try? session?.setUpdateRate(Int32(rate))
    }

    func setClipboardSharing(_ enabled: Bool) {
        handler.forwardsClipboard = enabled
        try? session?.setSharedClipboard(enabled)
    }

    private static func makeClipboard(_ content: ClipboardContent) -> Clipboard {
        let items = content.map { item in
            ClipboardItem(flavors: item.map { ClipboardFlavor(type: $0.key, data: $0.value, promise: false) })
        }
        return Clipboard(items: items)
    }

    func sendClipboard(_ content: ClipboardContent, pasting: Bool) throws {
        guard let session else { throw MessageError("not connected") }
        let clipboard = Self.makeClipboard(content)
        if pasting {
            try session.pasteClipboard(clipboard)
        } else {
            try session.setClipboard(clipboard)
        }
    }

    func sendClipboardSync(_ content: ClipboardContent) throws {
        guard let session else { throw MessageError("not connected") }
        try session.setClipboardSync(Self.makeClipboard(content))
    }

    func requestClipboard() throws {
        guard let session else { throw MessageError("not connected") }
        handler.forceNextClipboard = true
        do {
            try session.requestClipboard()
        } catch {
            handler.forceNextClipboard = false
            throw error
        }
    }

}

nonisolated private final class LibsharingHandler: SessionHandler, @unchecked Sendable {
    private let lock = NSLock()
    private weak var delegate: SessionEventSink?
    weak var session: Session?
    private var framebuffer: Framebuffer?
    private var framebufferFailure: String?
    private let remoteProtocol: RemoteProtocol
    private var info: SessionInfo
    private var capabilities: SessionCapabilities = []
    private var clipboardForwarded = true
    private var clipboardForcedUntil: TimeInterval = 0
    private var screenPointsPerPixel = 0.5
    var onConnected: (@Sendable (Bool) -> Void)?
    var onMediaStopped: (@Sendable (Int32) -> Void)?
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let grayColorSpace = CGColorSpaceCreateDeviceGray()
    private let cursorLock = NSLock()
    private var cursorAssets: MacCursorAssets?
    private var lastCursor: (shape: CursorShape, fingerprint: UInt64?)?

    init(delegate: SessionEventSink, remoteProtocol: RemoteProtocol, platform: RemotePlatform?) {
        self.delegate = delegate
        self.remoteProtocol = remoteProtocol
        info = SessionInfo(remoteProtocol: remoteProtocol, platform: platform)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var forwardsClipboard: Bool {
        get { locked { clipboardForwarded } }
        set { locked { clipboardForwarded = newValue } }
    }

    var forceNextClipboard: Bool {
        get { locked { clipboardForcedUntil > ProcessInfo.processInfo.systemUptime } }
        set { locked { clipboardForcedUntil = newValue ? ProcessInfo.processInfo.systemUptime + 5 : 0 } }
    }

    var pointsPerPixel: Double {
        locked { screenPointsPerPixel }
    }

    private func updateInfo(_ body: (inout SessionInfo) -> Void) {
        let updated: SessionInfo = locked {
            body(&info)
            return info
        }
        delegate?.sessionInfoChanged(updated)
    }

    func onStateChanged(_ state: Int32, _ errorCode: Int32, _ message: String) {
        if state == StateDisconnected, remoteProtocol == .vnc {
            AvailabilityProbe.noteVNCSessionClosed()
        }
        guard let delegate else { return }
        switch state {
        case StateConnecting:
            delegate.sessionPhaseChanged(.connecting)
        case StateAuthenticating:
            delegate.sessionPhaseChanged(.authenticating)
        case StateWaitingForApproval:
            delegate.sessionPhaseChanged(.waitingForPermission)
        case StateChoosingSession:
            break
        case StateConnected:
            onConnected?(locked { capabilities.contains(.highPerformance) })
            delegate.sessionPhaseChanged(.connected)
        case StateDisconnected:
            let text = locked { framebufferFailure } ?? message
            switch errorCode {
            case ErrorNone, ErrorCancelled:
                delegate.sessionPhaseChanged(.disconnected)
            case ErrorAuthentication:
                delegate.sessionPhaseChanged(.failed(SessionFailure(.authenticationFailed, message: text)))
            case ErrorPermissionDenied:
                delegate.sessionPhaseChanged(.failed(SessionFailure(.permissionDenied, message: text)))
            case ErrorHostNotFound:
                delegate.sessionPhaseChanged(.failed(SessionFailure(.hostNotFound, message: text)))
            case ErrorNetwork:
                let started = locked { info.framebufferWidth > 0 }
                delegate.sessionPhaseChanged(.failed(SessionFailure(started ? .connectionLost : .unreachable, message: text)))
            case ErrorSessionEnded:
                delegate.sessionPhaseChanged(.failed(SessionFailure(.closedByServer, message: text)))
            case ErrorUnsupportedServer:
                delegate.sessionPhaseChanged(.failed(SessionFailure(.unsupported, message: text)))
            case ErrorCertificateChanged:
                let fingerprint = locked { info.fingerprint }
                delegate.sessionPhaseChanged(.failed(SessionFailure(.certificateChanged(fingerprint: fingerprint), message: text)))
            case ErrorUnverifiedServer:
                delegate.sessionPhaseChanged(.failed(SessionFailure(.unverifiedServer, message: text)))
            case ErrorTakenOver:
                delegate.sessionPhaseChanged(.failed(SessionFailure(.takenOver, message: text)))
            default:
                let started = locked { info.framebufferWidth > 0 }
                delegate.sessionPhaseChanged(.failed(SessionFailure(started ? .ended : .other, message: text)))
            }
        default:
            break
        }
    }

    func onServerInfo(_ serverInfo: ServerInfo) {
        var capabilities: SessionCapabilities = []
        if !serverInfo.observeOnly { capabilities.insert(.control) }
        if serverInfo.supportsDisplaySelection { capabilities.insert(.displaySelection) }
        if serverInfo.supportsClipboard { capabilities.insert(.clipboard) }
        if serverInfo.supportsVirtualDisplay { capabilities.insert(.virtualDisplay) }
        if serverInfo.supportsKeyboardSource { capabilities.insert(.keyboardSource) }
        if serverInfo.supportsKeyCodes { capabilities.insert(.keyCodes) }
        if serverInfo.supportsHighPerformance { capabilities.insert(.highPerformance) }
        if serverInfo.supportsFileTransfer { capabilities.insert(.fileTransfer) }
        if serverInfo.supportsDragToRemote { capabilities.insert(.dragToRemote) }
        if serverInfo.supportsDragFromRemote { capabilities.insert(.dragFromRemote) }
        if serverInfo.supportsGestures { capabilities.insert(.gestures) }
        if serverInfo.supportsAssistCursor { capabilities.insert(.assistCursor) }
        if serverInfo.supportsMissionControl { capabilities.insert(.missionControl) }
        if serverInfo.supportsAppWindows { capabilities.insert(.appWindows) }
        if serverInfo.supportsShowDesktop { capabilities.insert(.showDesktop) }
        if serverInfo.supportsLaunchpad { capabilities.insert(.launchpad) }
        if serverInfo.supportsQuality { capabilities.insert(.quality) }
        if serverInfo.supportsObserve { capabilities.insert(.observe) }
        if serverInfo.supportsAudio { capabilities.insert(.audio) }
        if serverInfo.supportsClipboardRequest { capabilities.insert(.clipboardRequest) }
        if serverInfo.supportsUnicodeText { capabilities.insert(.unicodeText) }
        if serverInfo.supportsTouch { capabilities.insert(.touch) }
        locked { self.capabilities = capabilities }
        delegate?.sessionCapabilitiesChanged(capabilities)
        updateInfo { info in
            info.dialect =
                switch serverInfo.dialect {
                case DialectApple: .apple
                case DialectRDP: .rdp
                default: .standard
                }
            info.platform = serverInfo.platform == PlatformMac ? .mac : .pc
            info.cursorPixelsPerPoint = max(serverInfo.cursorPixelsPerPoint, 1)
            info.framebufferWidth = Int(serverInfo.width)
            info.framebufferHeight = Int(serverInfo.height)
            info.viaProxyTunnel = serverInfo.viaProxyTunnel
            info.hasServerInfo = true
        }
        if serverInfo.observeOnly {
            delegate?.sessionModeChanged(.observe)
        }
    }

    func onServerCertificate(_ fingerprint: String) {
        updateInfo { info in
            info.fingerprint = fingerprint
        }
    }

    func onFramebufferResize(_ width: Int32, _ height: Int32) {
        guard let session, let delegate else { return }
        let attached: Framebuffer?
        let failure: String?
        do {
            guard let framebuffer = try delegate.sessionNeedsFramebuffer(width: Int(width), height: Int(height)) else { return }
            try session.attachFramebuffer(Int64(Int(bitPattern: framebuffer.baseAddress)), width, height, Int32(framebuffer.bytesPerRow))
            attached = framebuffer
            failure = nil
        } catch {
            let text = "attach a \(width)x\(height) framebuffer: \(error.localizedDescription)"
            LibsharingLog.logger.error("\(text, privacy: .public)")
            attached = nil
            failure = text
        }
        locked {
            self.framebuffer = attached
            framebufferFailure = failure
        }
        updateInfo { info in
            info.framebufferWidth = Int(width)
            info.framebufferHeight = Int(height)
        }
    }

    func onFramebufferUpdate(_ update: FramebufferUpdate) {
        guard let delegate else { return }
        let arrival = CACurrentMediaTime() - Double(max(update.holdNanoseconds, 0)) / 1_000_000_000
        let packed = update.dirtyRects
        if packed.count >= 32, packed.count % 16 == 0 {
            let count = packed.count / 16
            var rects: [CGRect] = []
            rects.reserveCapacity(count)
            packed.withUnsafeBytes { raw in
                for index in 0..<count {
                    let offset = index * 16
                    let x = Int(Int32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int32.self)))
                    let y = Int(Int32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 4, as: Int32.self)))
                    let width = Int(Int32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 8, as: Int32.self)))
                    let height = Int(Int32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 12, as: Int32.self)))
                    if width > 0, height > 0 {
                        rects.append(CGRect(x: x, y: y, width: width, height: height))
                    }
                }
            }
            if rects.count > 1 {
                delegate.sessionFramebufferUpdated(rects, arrival: arrival)
                return
            }
            if let single = rects.first {
                delegate.sessionFramebufferUpdated(single, arrival: arrival)
                return
            }
        }
        delegate.sessionFramebufferUpdated(
            CGRect(x: Int(update.x), y: Int(update.y), width: Int(update.width), height: Int(update.height)),
            arrival: arrival)
    }

    func onDisplays(_ displays: DisplayList) {
        let selected = displays.displays.first { $0.displayID == displays.current }
        let pointsWide = selected?.logicalWidth ?? displays.desktopWidth
        if displays.framebufferWidth > 0, pointsWide > 0 {
            let ratio = Double(pointsWide) / Double(displays.framebufferWidth)
            locked { screenPointsPerPixel = ratio }
            updateInfo { info in
                info.framebufferPixelsPerCursorPixel = 1 / ratio
            }
        }
        var result: [RemoteDisplay] = []
        var physicalIndex = 0
        for display in displays.displays {
            let name: String
            if display.isVirtual {
                name = String(localized: "Virtual Display")
            } else if display.isMain {
                name = String(localized: "Main Display")
            } else {
                physicalIndex += 1
                name = String(localized: "Display \(physicalIndex + 1)")
            }
            result.append(
                RemoteDisplay(
                    id: display.displayID,
                    name: name,
                    width: Int(display.logicalWidth),
                    height: Int(display.logicalHeight),
                    isMain: display.isMain,
                    isVirtual: display.isVirtual
                ))
        }
        result.sort { lhs, rhs in lhs.isMain && !rhs.isMain }
        let selection: DisplaySelection = displays.current == AllDisplays ? .all : .display(displays.current)
        let dialect = locked { info.dialect }
        let source: String =
            switch dialect {
            case .apple: "apple_displays"
            case .rdp: "rdp_displays"
            case .standard: "standard_displays"
            }
        let lockMetadata = RemoteLockSignalMetadata(
            source: source,
            version: Int(displays.version),
            sessionState: UInt32(truncatingIfNeeded: displays.sessionState),
            onConsole: displays.onConsole,
            screenLockedBitmask: displays.screenLocked,
            displayCount: result.count,
            hasVirtualDisplay: result.contains(where: \.isVirtual)
        )
        delegate?.sessionDisplaysAndScreenLockChanged(
            result,
            selection: selection,
            screenLocked: displays.screenLocked,
            metadata: lockMetadata
        )
    }

    func setCursorAssets(_ assets: MacCursorAssets?) {
        let resolved: CursorShape? = {
            cursorLock.lock()
            defer { cursorLock.unlock() }
            cursorAssets = assets
            return resolvedCursorLocked()
        }()
        if let resolved {
            delegate?.sessionCursorChanged(resolved)
        }
    }

    func onCursorImage(_ cursor: CursorImage?) {
        guard let cursor else {
            cursorLock.lock()
            lastCursor = nil
            cursorLock.unlock()
            delegate?.sessionCursorChanged(nil)
            return
        }
        let width = Int(cursor.width)
        let height = Int(cursor.height)
        let pixels = cursor.pixels
        guard width > 0, height > 0, pixels.count >= width * height * 4,
            let provider = CGDataProvider(data: pixels as CFData),
            let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: Self.sRGBColorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            )
        else {
            cursorLock.lock()
            lastCursor = nil
            cursorLock.unlock()
            delegate?.sessionCursorChanged(nil)
            return
        }
        let hotspotX = Int(cursor.hotspotX)
        let hotspotY = Int(cursor.hotspotY)
        let identified = StandardCursor.identify(width: width, height: height, hotspotX: hotspotX, hotspotY: hotspotY, pixels: pixels)
        let fingerprint = identified.fingerprint
        var inversion: CGImage?
        let mask = cursor.invert
        if mask.count == width * height, let provider = CGDataProvider(data: mask as CFData) {
            inversion = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                space: Self.grayColorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            )
        }
        let shape = CursorShape(
            image: image, hotspot: CGPoint(x: hotspotX, y: hotspotY),
            kind: identified.kind, inversion: inversion)
        let resolved: CursorShape? = {
            cursorLock.lock()
            defer { cursorLock.unlock() }
            lastCursor = (shape, fingerprint)
            return resolvedCursorLocked()
        }()
        if let resolved {
            delegate?.sessionCursorChanged(resolved)
        }
    }

    private func resolvedCursorLocked() -> CursorShape? {
        guard let lastCursor else { return nil }
        var shape = lastCursor.shape
        if let fingerprint = lastCursor.fingerprint, let sharp = cursorAssets?.image(for: fingerprint) {
            shape.image = sharp
            shape.scale = MacCursorAssets.scale
        }
        return shape
    }

    func onCursorPosition(_ x: Int32, _ y: Int32) {
        delegate?.sessionCursorMoved(x: Int(x), y: Int(y))
    }

    func onClipboard(_ clipboard: Clipboard) {
        let now = ProcessInfo.processInfo.systemUptime
        let (forwarded, hadForced) = locked {
            let forced = clipboardForcedUntil > now
            if !forced && clipboardForcedUntil != 0 {
                clipboardForcedUntil = 0
            }
            return (clipboardForwarded || forced, forced)
        }
        guard forwarded else { return }
        var content: ClipboardContent = []
        var sawPromise = false
        for item in clipboard.items {
            var flavors: [String: Data] = [:]
            for flavor in item.flavors {
                if flavor.promise {
                    sawPromise = true
                    continue
                }
                flavors[flavor.type] = flavor.data
            }
            if !flavors.isEmpty {
                content.append(flavors)
            }
        }
        if content.isEmpty {
            if !sawPromise, hadForced {
                locked { clipboardForcedUntil = 0 }
            }
            return
        }
        if hadForced {
            locked { clipboardForcedUntil = 0 }
        }
        delegate?.sessionClipboardReceived(content)
    }

    func onKeyboardSource(_ sourceID: String, _ flags: Int64, _ secureInput: Bool) {
        let rawFlags = UInt32(truncatingIfNeeded: flags)
        delegate?.sessionKeyboardSourceChanged(sourceID, secureInput: secureInput, flags: rawFlags)
    }

    func onPrompt(_ prompt: Prompt) {
        delegate?.sessionPhaseChanged(
            .choosingSession(
                SessionChoicePrompt(
                    id: prompt.promptID,
                    consoleUser: prompt.consoleUser,
                    allowsShareConsole: prompt.allowsShareConsole,
                    allowsOwnSession: prompt.allowsOwnSession
                )))
    }

    func onStatus(_ status: Int32) {
        switch status {
        case StatusControlAllowed:
            let capabilities = locked {
                self.capabilities.insert(.control)
                return self.capabilities
            }
            delegate?.sessionCapabilitiesChanged(capabilities)
        case StatusObserveOnly:
            let capabilities = locked {
                self.capabilities.remove(.control)
                return self.capabilities
            }
            delegate?.sessionCapabilitiesChanged(capabilities)
            delegate?.sessionModeChanged(.observe)
        case StatusPointerHidden: delegate?.sessionEvent(.pointerVisible(false))
        case StatusPointerShown: delegate?.sessionEvent(.pointerVisible(true))
        default: break
        }
    }

    func onAppleStatus(_ code: Int32, _ name: String) {
        Diagnostics.record(
            category: "biometric",
            event: "apple_status_report",
            fields: RemoteLockSignalMetadata.appleStatusDiagnosticFields(code: code, name: name)
        )
        switch code {
        case 5: // rfb.StatusDisplaysSleep
            delegate?.sessionDisplaysSleepChanged(true)
        case 6: // rfb.StatusDisplaysWake
            delegate?.sessionDisplaysSleepChanged(false)
        default:
            break
        }
    }

    func onBell() {
        delegate?.sessionEvent(.bell)
    }

    func onClipboardProblem(_ kind: Int32, _ message: String) {
        if kind == ClipboardProblemNotRestored {
            delegate?.sessionEvent(.clipboardNotRestored(message))
        } else {
            delegate?.sessionEvent(.clipboardUnreadable(message))
        }
    }

    func onVideoFormat(_ format: Libsharing.VideoFormat) {
        delegate?.sessionVideoFormatChanged(
            VideoFormat(
                codec: format.codec == CodecH264 ? .h264 : .hevc,
                parameterSets: format.parameterSets,
                bands: Int(max(1, format.bands)),
                canvasHeight: Int(format.height),
                isHDR: format.hdr
            ))
        let codec = format.codec == CodecH264 ? "H.264" : "HEVC"
        let chroma = format.chromaFormat == 3 ? "4:4:4" : "4:2:0"
        let hdr = format.hdr
        updateInfo { $0.videoCodec = hdr ? "\(codec) \(chroma) HDR" : "\(codec) \(chroma)" }
    }

    /// Currently `sing-ffi v0.1.0-beta.1` returns an independent copy via `Data(take())` in `Bindings.swift`
    /// (`read18()`), so passing through incurs zero extra copy. If a future `sing-ffi` beta switches to borrowed
    /// `bytesNoCopy` views into Go's NAL/audio buffer pools, change this single line to `Data(data)` to protect
    /// VideoToolbox zero-copy `CMBlockBuffer` and `AudioPlayer` buffers from use-after-free.
    @inline(__always)
    private func detachFFIData(_ data: Data) -> Data {
        data
    }

    func onVideoAccessUnit(_ unit: Libsharing.VideoAccessUnit) {
        guard let delegate, !delegate.shouldDropInboundVideoFrameDuringHold() else { return }
        let now = CACurrentMediaTime()
        delegate.sessionReceivedVideo(
            VideoAccessUnit(
                data: detachFFIData(unit.data),
                isSync: unit.sync,
                presentationTime: CMTime(value: unit.timestamp, timescale: max(1, unit.clockRate)),
                band: Int(unit.band),
                bands: Int(unit.bands),
                frameID: unit.frameID,
                frameEnd: unit.frameEnd,
                changedBands: Int(unit.changedBands),
                discontinuity: unit.discontinuity,
                arrival: now - Double(max(unit.holdNanoseconds, 0)) / 1_000_000_000,
                composed: unit.composed ? now - Double(unit.composeNanoseconds) / 1_000_000_000 : nil
            ))
    }

    func onAudioFormat(_ format: Libsharing.AudioFormat) {
        delegate?.sessionAudioFormatChanged(AudioFormat(format))
    }

    func onAudioPacket(_ packet: AudioPacket) {
        delegate?.sessionReceivedAudio(AudioAccessUnit(data: detachFFIData(packet.data), timestamp: packet.timestamp, lost: Int(packet.lost)))
    }

    func onMicrophoneOpened(_ format: Libsharing.AudioFormat) {
        delegate?.sessionMicrophoneChanged(AudioFormat(format))
    }

    func onMicrophoneClosed() {
        delegate?.sessionMicrophoneChanged(nil)
    }

    func onMediaStopped(_ errorCode: Int32, _ message: String) {
        onMediaStopped?(errorCode)
        if errorCode == MediaErrorRestarting {
            delegate?.sessionVideoRestarting()
            return
        }
        updateInfo { $0.videoCodec = nil }
        let kind: MediaFailure.Kind? =
            switch errorCode {
            case MediaErrorNone: nil
            case MediaErrorBusy: .busy
            case MediaErrorNetwork: .network
            case MediaErrorRefused: .refused
            case MediaErrorSilent: .silent
            default: .other
            }
        delegate?.sessionVideoStopped(failure: kind.map { MediaFailure($0, message: message) })
    }

    func onDeviceInfo(_ model: String, _ deviceColor: String, _ enclosureColor: String) {
        func known(_ value: String) -> String {
            value.lowercased() == "unknown" ? "" : value
        }
        let model = known(model)
        guard !model.isEmpty else { return }
        let color = known(enclosureColor).isEmpty ? known(deviceColor) : known(enclosureColor)
        delegate?.sessionDeviceInfo(DeviceInfo(model: model, enclosureColor: color))
    }

    func onFileTransferProgress(_ transferID: Int64, _ transferred: Int64, _ total: Int64) {
        delegate?.sessionFileTransferProgress(id: transferID, transferred: transferred, total: total)
    }

    func onFileTransferFinished(_ transferID: Int64, _ name: String, _ errorCode: Int32, _ message: String) {
        let kind: FileTransferError.Kind? =
            switch errorCode {
            case FileErrorNone: nil
            case FileErrorCancelled: .cancelled
            case FileErrorNotAllowed: .notAllowed
            case FileErrorNotFound: .notFound
            case FileErrorNotWritable: .notWritable
            case FileErrorDiskFull: .diskFull
            case FileErrorPermission: .permission
            case FileErrorLocal: .local
            case FileErrorConnection: .connection
            case FileErrorObserveOnly: .observeOnly
            case FileErrorUnsupported: .unsupported
            default: .failed
            }
        delegate?.sessionFileTransferFinished(id: transferID, name: name, error: kind.map { FileTransferError($0, message: message) })
    }

    func onDropDestination(_ dragID: Int64, _ path: String) {
        delegate?.sessionDropDestination(id: dragID, path: path)
    }

    func onRemoteDrag(_ drag: RemoteDrag?) {
        guard let drag else {
            delegate?.sessionRemoteDragChanged([], image: nil)
            return
        }
        let items = drag.items.map { RemoteDragItem(path: $0.path, isFolder: $0.folder) }
        delegate?.sessionRemoteDragChanged(items, image: drag.image)
    }

    func reportMediaFailure(_ failure: MediaFailure) {
        delegate?.sessionVideoStopped(failure: failure)
    }
}

nonisolated extension AudioFormat {
    init(_ format: Libsharing.AudioFormat) {
        self.init(
            formatID: AudioFormatID(truncatingIfNeeded: format.formatID),
            sampleRate: Double(format.sampleRate),
            channels: UInt32(max(1, format.channels)),
            framesPerPacket: UInt32(max(1, format.framesPerPacket)),
            magicCookie: format.magicCookie
        )
    }
}

nonisolated extension SessionCredentials {
    func apply(to options: SessionOptions, observes: Bool) {
        options.username = username
        switch self {
        case .account(_, let password):
            options.loginType = LoginAccount
            options.password = password
        case .vncPassword(let password):
            options.loginType = LoginVNCPassword
            options.password = password
        case .askForPermission:
            options.loginType = observes ? LoginRequestObserve : LoginRequestControl
        case .noAuthentication:
            options.loginType = LoginNone
        }
    }
}

nonisolated private extension RemoteProtocol {
    var libsharingValue: Int32 {
        switch self {
        case .vnc: ProtocolRFB
        case .rdp: ProtocolRDP
        }
    }
}

nonisolated private extension SessionQuality {
    var libsharingValue: Int32 {
        switch self {
        case .adaptive: QualityAdaptive
        case .full: QualityFull
        }
    }
}

nonisolated private extension SessionMode {
    var libsharingValue: Int32 {
        switch self {
        case .control: ModeControl
        case .observe: ModeObserve
        }
    }
}

nonisolated private extension GesturePhase {
    var libsharingValue: Int32 {
        switch self {
        case .mayBegin: GesturePhaseMayBegin
        case .began: GesturePhaseBegan
        case .changed: GesturePhaseChanged
        case .ended: GesturePhaseEnded
        case .cancelled: GesturePhaseCancelled
        }
    }
}
