import ImageIO
import Perception
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct SessionStatusOverlay: View {
    private static let minimumStatusDwell: TimeInterval = 0.18

    let controller: SessionController
    let onClose: () -> Void

    @State private var displayedProgressTitle: String?
    @State private var lastTitleShownUptime: TimeInterval = 0
    @State private var titleDebounceTask: Task<Void, Never>?

    private var effectiveProgressTitle: String? {
        guard let progressTitle else { return nil }
        return displayedProgressTitle ?? progressTitle
    }

    private var isConnecting: Bool {
        switch controller.phase {
        case .idle, .connecting, .authenticating: true
        case .connected: controller.picture == .none
        default: false
        }
    }

    private var isReconnecting: Bool {
        switch (controller.phase, controller.picture) {
        case (.reconnecting, _): true
        case (.connected, .previous): !controller.hasPicture
        default: false
        }
    }

    private var progressTitle: String? {
        if controller.local.isWakeOnLANActive {
            return controller.local.wakeOnLANStatusMessage ?? String(localized: "Waking Mac…")
        }
        return switch (controller.phase, controller.picture) {
        #if os(iOS)
        case (.authenticating, _): String(localized: "Authenticating…", table: "DeviceGallery")
        case (.connected, .none): String(localized: "Waiting for Screen…", table: "DeviceGallery")
        #endif
        case (.preparingCursors, _): String(localized: "Preparing Remote Cursors…")
        case _ where isConnecting: String(localized: "Connecting…")
        case _ where isReconnecting: String(localized: "Reconnecting…")
        case (.waitingForPermission, _): String(localized: "Waiting for Permission…")
        case (.connected, .previous(let change)): describe(change)
        default: nil
        }
    }

    private func describe(_ change: PictureChange) -> String {
        switch change {
        case .reconnection: String(localized: "Reconnecting…")
        case .resize: String(localized: "Changing Resolution…")
        case .videoStart: String(localized: "Starting High Performance…")
        }
    }

    private var failure: SessionFailure? {
        if case .failed(let failure) = controller.phase { return failure }
        return nil
    }

    private var sessionChoice: SessionChoicePrompt? {
        if case .choosingSession(let prompt) = controller.phase { return prompt }
        return nil
    }

    private var isDisconnected: Bool {
        controller.phase == .disconnected && !controller.isClosing
    }

    #if os(iOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var waitingForFirstFrame: Bool {
        controller.picture == .none
    }

    private var showsFullScreenConnecting: Bool {
        waitingForFirstFrame && effectiveProgressTitle != nil
    }

    private var showsCompactStatusPill: Bool {
        !waitingForFirstFrame && effectiveProgressTitle != nil
    }

    private var overlayTransitionAnimation: Animation? {
        reduceMotion ? nil : .smooth(duration: 0.22)
    }

    private var resolvedComputer: Computer? {
        if let id = controller.computerID ?? controller.route.computerID,
           let stored = ComputerStore.shared.computers.first(where: { $0.id == id })
        {
            return stored
        }
        return ComputerStore.shared.computers.first(where: {
            $0.remoteProtocol == controller.route.remoteProtocol
                && $0.endpoints.contains { $0.address.matches(controller.route.address) }
        })
    }

    private var resolvedDevice: DeviceAppearance {
        let storedByID = (controller.computerID ?? controller.route.computerID).flatMap { id in
            ComputerStore.shared.computers.first { $0.id == id }
        }
        if let storedByID, storedByID.device.kind != .generic {
            return storedByID.device
        }
        if let routeModel = controller.route.model, !routeModel.isEmpty {
            let routeDevice = DeviceAppearance(model: routeModel, enclosureColor: storedByID?.enclosureColor ?? "")
            if routeDevice.kind != .generic {
                return routeDevice
            }
        }
        if let matched = ComputerStore.shared.computers.first(where: {
            $0.remoteProtocol == controller.route.remoteProtocol
                && $0.endpoints.contains { $0.address.matches(controller.route.address) }
                && $0.device.kind != .generic
        }) {
            return matched.device
        }
        return storedByID?.device ?? DeviceAppearance(model: controller.route.model ?? "")
    }

    private var connectingBackdrop: some View {
        ZStack {
            Color(white: 0.055)
            RadialGradient(
                colors: [Color(red: 0.15, green: 0.24, blue: 0.32), Color(white: 0.055)],
                center: .center,
                startRadius: 0,
                endRadius: 350
            )
            if let thumbnail = resolvedComputer?.thumbnail {
                ConnectingThumbnailBackdrop(data: thumbnail)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func fullScreenConnectingLayer(_ message: String) -> some View {
        let waking = controller.local.isWakeOnLANActive
        return VStack(spacing: 18) {
            ViewThatFits(in: .vertical) {
                VStack(spacing: 8) {
                    HardwarePortrait(device: resolvedDevice)
                        .frame(height: 124)
                        .transaction { $0.animation = nil }
                    Text(controller.title)
                        .font(.title2.bold())
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                }
                .fixedSize(horizontal: false, vertical: true)
                Color.clear.frame(height: 0).allowsHitTesting(false)
            }

            VStack(spacing: 10) {
                ProgressView()
                    .accessibilityHidden(true)
                Text(message)
                    .font(.callout)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.85)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .id("statusText")
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: message)
            }
            .allowsHitTesting(false)

            Button("Cancel", role: .cancel) {
                if waking { controller.cancelWakeOnLAN() } else { onClose() }
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
        .padding(16)
    }

    private func compactStatusPillLayer(_ message: String) -> some View {
        let waking = controller.local.isWakeOnLANActive
        return VStack(spacing: 16) {
            // Keep the last frame visible and interactive during resize or reconnect.
            HStack(spacing: 10) {
                ProgressView()
                    .accessibilityHidden(true)
                Text(message)
                    .font(.callout)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.88))
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: message)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .glassEffect(.regular.tint(.black.opacity(0.42)), in: Capsule())
            .allowsHitTesting(false)

            if waking || controller.phase == .waitingForPermission {
                Button("Cancel", role: .cancel) {
                    if waking { controller.cancelWakeOnLAN() } else { onClose() }
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            }
        }
        .padding(16)
    }
    #endif

    var body: some View {
        WithPerceptionTracking {
            ZStack {
                Color.clear
                    .allowsHitTesting(false)
                #if os(iOS)
                ZStack {
                    if waitingForFirstFrame {
                        connectingBackdrop
                            .transition(.opacity)
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .animation(overlayTransitionAnimation, value: waitingForFirstFrame)

                ZStack {
                    if let title = effectiveProgressTitle, waitingForFirstFrame {
                        fullScreenConnectingLayer(title)
                            .transition(.opacity)
                    }
                }
                .animation(overlayTransitionAnimation, value: showsFullScreenConnecting)

                ZStack {
                    if let title = effectiveProgressTitle, !waitingForFirstFrame {
                        compactStatusPillLayer(title)
                            .transition(.opacity)
                    }
                }
                .animation(overlayTransitionAnimation, value: showsCompactStatusPill)
                #else
                if let title = effectiveProgressTitle {
                    Color.black.opacity(0.55)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    VStack(spacing: 24) {
                        ProgressView {
                            Text(title)
                                .foregroundStyle(.white)
                        }
                        if controller.local.isWakeOnLANActive {
                            Button("Cancel", role: .cancel) {
                                controller.cancelWakeOnLAN()
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .glassButtonStyleCompat()
                            .controlSize(.large)
                        } else if controller.phase == .waitingForPermission {
                            Button("Cancel", role: .cancel, action: onClose)
                                .frame(minWidth: 44, minHeight: 44)
                                .glassButtonStyleCompat()
                                .controlSize(.large)
                        }
                    }
                    .padding()
                    .transition(.opacity)
                }
                #endif
            }
            #if !os(iOS)
            .animation(.default, value: effectiveProgressTitle)
            #endif
            .onChangeCompat(of: progressTitle, initial: true) { title in
                syncProgressTitle(title)
            }
            .onDisappear {
                titleDebounceTask?.cancel()
                titleDebounceTask = nil
            }
            .onChangeCompat(of: effectiveProgressTitle) { title in
                if let title {
                    #if os(iOS)
                    UIAccessibility.post(notification: .announcement, argument: title)
                    #else
                    AccessibilityNotification.Announcement(title).post()
                    #endif
                }
            }
            .alert(Binding(get: { controller.local.isWakeOnLANActive ? nil : failure.map(failureAlert) }, set: { _ in }))
            .alert(
                "Choose Session",
                isPresented: Binding(get: { sessionChoice != nil }, set: { _ in }),
                presenting: sessionChoice
            ) { prompt in
                if prompt.allowsOwnSession {
                    Button("Log In to Your Own Session") {
                        controller.answerSessionChoice(.ownSession)
                    }
                }
                if prompt.allowsShareConsole {
                    Button(sharesOwnDisplay(prompt) ? LocalizedStringKey("Share the Screen") : LocalizedStringKey("Ask to Share Their Screen")) {
                        controller.answerSessionChoice(.shareConsole)
                    }
                }
                Button("Cancel", role: .cancel) {
                    controller.answerSessionChoice(.cancel)
                    onClose()
                }
            } message: { prompt in
                if sharesOwnDisplay(prompt) {
                    Text("Your account is logged in at “\(controller.title)”.")
                } else if !prompt.consoleUser.isEmpty {
                    Text("“\(prompt.consoleUser)” is logged in at “\(controller.title)”.")
                }
            }
            .alert("Connection Closed", isPresented: Binding(get: { isDisconnected }, set: { _ in })) {
                Button("Close", role: .cancel, action: onClose)
            }
        }
    }

    private func syncProgressTitle(_ newTitle: String?) {
        guard let newTitle else {
            titleDebounceTask?.cancel()
            titleDebounceTask = nil
            displayedProgressTitle = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard let current = displayedProgressTitle else {
            titleDebounceTask?.cancel()
            titleDebounceTask = nil
            displayedProgressTitle = newTitle
            lastTitleShownUptime = now
            return
        }
        guard current != newTitle else {
            titleDebounceTask?.cancel()
            titleDebounceTask = nil
            return
        }
        let elapsed = now - lastTitleShownUptime
        if elapsed >= Self.minimumStatusDwell || controller.phase == .waitingForPermission {
            titleDebounceTask?.cancel()
            titleDebounceTask = nil
            displayedProgressTitle = newTitle
            lastTitleShownUptime = now
            return
        }
        let remaining = max(0.01, Self.minimumStatusDwell - elapsed)
        titleDebounceTask?.cancel()
        titleDebounceTask = Task {
            try? await Task.sleep(seconds: remaining)
            guard !Task.isCancelled else { return }
            displayedProgressTitle = newTitle
            lastTitleShownUptime = ProcessInfo.processInfo.systemUptime
            titleDebounceTask = nil
        }
    }

    private func sharesOwnDisplay(_ prompt: SessionChoicePrompt) -> Bool {
        guard let name = controller.loginName, !prompt.consoleUser.isEmpty else { return false }
        return prompt.consoleUser.caseInsensitiveCompare(name) == .orderedSame
    }

    private func failureAlert(_ failure: SessionFailure) -> AlertState {
        let remoteProtocol = controller.route.remoteProtocol
        let connectAnyway: () -> Void
        switch failure.kind {
        case .certificateChanged(let fingerprint):
            connectAnyway = { controller.trustCertificate(fingerprint) }
        case .unverifiedServer:
            connectAnyway = { controller.allowUnverifiedLogin() }
        case .unreachable, .hostNotFound:
            if controller.canOfferWakeOnLAN {
                let presentation = failure.presentation(computerName: controller.title, remoteProtocol: remoteProtocol)
                var message = presentation.reason ?? failure.message
                if let wolStatus = controller.local.wakeOnLANStatusMessage, !wolStatus.isEmpty {
                    message = message.isEmpty ? wolStatus : "\(message)\n\n\(wolStatus)"
                }
                return AlertState(
                    title: presentation.title,
                    message: message,
                    actions: [
                        AlertState.Action(label: String(localized: "Wake Mac (WOL)"), role: nil) {
                            controller.wakeUnreachableHostWithWOL()
                        },
                        AlertState.Action(label: String(localized: "Close"), role: .cancel, isDefault: true, perform: onClose),
                    ])
            }
            return AlertState(
                failure, computerName: controller.title, remoteProtocol: remoteProtocol, closeLabel: String(localized: "Close"), onClose: onClose)
        case .takenOver:
            return AlertState(failure, computerName: controller.title, remoteProtocol: remoteProtocol, onClose: onClose)
        default:
            return AlertState(
                failure, computerName: controller.title, remoteProtocol: remoteProtocol, closeLabel: String(localized: "Close"), onClose: onClose)
        }
        let presentation = failure.presentation(computerName: controller.title, remoteProtocol: remoteProtocol)
        return AlertState(
            title: presentation.title,
            message: presentation.reason ?? failure.message,
            actions: [
                AlertState.Action(label: String(localized: "Connect Anyway"), role: nil, perform: connectAnyway),
                AlertState.Action(label: String(localized: "Close"), role: .cancel, isDefault: true, perform: onClose),
            ])
    }
}

extension SessionFailure {
    func presentation(computerName name: String, remoteProtocol: RemoteProtocol) -> (title: String, reason: String?) {
        let failed = String(localized: "Connection Failed")
        let closed = String(localized: "Connection Closed")
        let rdp = remoteProtocol == .rdp
        let known = { (reason: String) in message.isEmpty ? reason : nil }
        return switch kind {
        case .hostNotFound:
            (failed, known(String(localized: "Couldn’t find “\(name)”.")))
        case .permissionDenied:
            (
                failed,
                known(
                    rdp
                        ? String(localized: "This account isn’t allowed to sign in to “\(name)” remotely.")
                        : String(localized: "“\(name)” declined the request to share its screen."))
            )
        case .authenticationFailed:
            (failed, known(String(localized: "The user name or password is incorrect.")))
        case .ownScreen:
            (failed, known(String(localized: "“\(name)” is the Mac you’re using.")))
        case .unsupported:
            (failed, known(String(localized: "“\(name)” offers no sign-in method this app supports.")))
        case .unreachable, .other:
            (failed, nil)
        case .closedByServer:
            (closed, known(rdp ? String(localized: "“\(name)” ended the session.") : String(localized: "“\(name)” ended screen sharing.")))
        case .takenOver:
            (
                closed,
                known(
                    rdp
                        ? String(localized: "Another client took over this connection.")
                        : String(localized: "Another Open Screen Sharing client took over this connection."))
            )
        case .connectionLost, .ended, .drawingFailed:
            (closed, nil)
        case .certificateChanged:
            (
                String(localized: "Can’t Verify Identity"),
                rdp
                    ? String(
                        localized:
                            "“\(name)” presented a different certificate than last time. If the computer wasn’t reinstalled and didn’t renew its certificate, another device may be pretending to be it."
                    )
                    : String(localized: "“\(name)” has a different key than last time. If the Mac wasn’t reinstalled, another device may be pretending to be it.")
            )
        case .unverifiedServer:
            (
                String(localized: "Can’t Verify Identity"),
                String(
                    localized:
                        "“\(name)” only supports an older sign-in method. If another device is pretending to be it, that device could see your password."
                )
            )
        case .highPerformance(.busy, _):
            (
                String(localized: "Screen Sharing Busy"),
                known(
                    String(
                        localized:
                            "Another device is using Apple VNC. Apple VNC has no built-in way to take over, but if the other device is also running Open Screen Sharing, it can be taken over automatically through an extension protocol."
                    ))
            )
        case .highPerformance(.unsupported, started: false):
            (failed, known(String(localized: "“\(name)” doesn’t support High Performance.")))
        case .highPerformance(_, let started):
            (started ? closed : failed, nil)
        }
    }
}

extension AlertState {
    init(
        _ failure: SessionFailure, computerName: String, remoteProtocol: RemoteProtocol, closeLabel: String = String(localized: "OK"),
        onClose: @escaping () -> Void = {}
    ) {
        let presentation = failure.presentation(computerName: computerName, remoteProtocol: remoteProtocol)
        guard let reason = presentation.reason else {
            self.init(presentation.title, errorMessage: failure.message, closeLabel: closeLabel, onClose: onClose)
            return
        }
        self.init(title: presentation.title, message: reason, actions: [Action(label: closeLabel, role: .cancel, isDefault: true, perform: onClose)])
    }
}

#if os(iOS)
private struct ConnectingThumbnailBackdrop: View {
    let data: Data

    @State private var image: CGImage?

    init(data: Data) {
        self.data = data
        _image = State(initialValue: ThumbnailCache.image(for: data))
    }

    var body: some View {
        Group {
            if let image {
                GeometryReader { proxy in
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .blur(radius: 26, opaque: true)
                        .scaleEffect(1.08)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .overlay(Color.black.opacity(0.55))
                }
                .transition(.opacity)
            }
        }
        .task(id: data) {
            if let cached = ThumbnailCache.image(for: data) {
                image = cached
                return
            }
            let generation = ThumbnailCache.generation
            let raw = data
            let decoded = await Task.detached(priority: .userInitiated) {
                CGImageSourceCreateWithData(raw as CFData, nil)
                    .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            }.value
            guard !Task.isCancelled, let decoded else { return }
            ThumbnailCache.insert(decoded, for: raw, generation: generation)
            image = decoded
        }
    }
}
#endif
