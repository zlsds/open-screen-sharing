import Perception
import SwiftUI
#if os(iOS)
import UIKit
#endif

@Perceptible
final class HomeRequest {
    enum Pending: Equatable {
        case newConnection
        case settings
        case connect(SessionRoute)
    }

    static let shared = HomeRequest()
    var pending: Pending?
}

enum HomeTab: Hashable {
    case connections
    case control
    case settings
}

struct HomeView: View {
    private struct LinkLookup {
        let name: String
        let task: Task<Void, Never>
    }

    @Environment(\.openSessionWindow) private var openSessionWindow
    @Environment(NearbyBrowser.self) private var nearby
    @Environment(AvailabilityMonitor.self) private var availabilityMonitor
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.controlActiveState) private var controlActiveState
    #endif

    @State private var selection: HomeTab = .connections
    @State private var editing: Computer?
    @State private var setup: SetupRequest?
    @State private var pendingRoute: SessionRoute?
    @State private var activeSession: SessionController?
    @State private var fileTransferSession: SessionController?
    @State private var alert: AlertState?
    @State private var isWatchingConnections = false
    @State private var linkLookup: LinkLookup?
    #if os(iOS)
    @State private var tutorials = SessionTutorial.unseen
    @State private var tabs = SessionTabs()
    @State private var sceneRequest = HomeRequest()
    @State private var preparedSession: SessionController?
    #endif
    private let sessionActivity = SessionActivity.shared
    private let homeRequest = HomeRequest.shared

    var body: some View {
        WithPerceptionTracking {
            layout
            .overlay {
                if let lookup = linkLookup {
                    ZStack {
                        Color.black.opacity(0.55)
                            .ignoresSafeArea()
                        VStack(spacing: 24) {
                            ProgressView("Looking for “\(lookup.name)”…")
                            Button("Cancel", role: .cancel) {
                                lookup.task.cancel()
                                linkLookup = nil
                            }
                            .keyboardShortcut(.cancelAction)
                            .buttonStyle(.glass)
                            .controlSize(.large)
                        }
                        .padding()
                    }
                    .environment(\.colorScheme, .dark)
                }
            }
            #if os(iOS)
            .overlay {
                if !tutorials.isEmpty {
                    SessionTutorialView(pages: tutorials) {
                        tutorials = []
                    }
                }
            }
            .fullScreenCover(item: $activeSession, onDismiss: openPendingRoute) { controller in
                SessionView(controller: controller, hasOwnWindow: false) {
                    activeSession = nil
                }
                .modifier(StorageNoticeAlert())
            }
            .fullScreenCover(isPresented: Binding(
                get: { !tabs.sessions.isEmpty },
                set: { presented in
                    if !presented {
                        for session in Array(tabs.sessions) {
                            session.close()
                            tabs.remove(session)
                        }
                    }
                }
            )) {
                SessionTabsView(tabs: tabs)
                    .modifier(StorageNoticeAlert())
            }
            .background {
                if let session = activeSession ?? tabs.selected {
                    Color.clear.focusedSceneValue(\.sessionController, session)
                }
            }
            .onChangeCompat(of: tabs.sessions.isEmpty) { watchConnections() }
            .onChangeCompat(of: preparedSession == nil) { watchConnections() }
            #endif
            .modifier(StorageNoticeAlert())
            .alert($alert)
            .sheet(item: $editing, onDismiss: openPendingRoute) { computer in
                ComputerEditor(computer: computer)
            }
            .sheet(item: $setup, onDismiss: openPendingRoute) { request in
                ConnectionSetupView(link: request.link) { route in
                    pendingRoute = route
                }
            }
            .sheet(item: $fileTransferSession) { controller in
                FileTransfersSheet(controller: controller)
                    .onDisappear {
                        controller.close()
                    }
            }
            .onOpenURL(perform: open)
            .onAppear(perform: watchConnections)
            .onDisappear {
                linkLookup?.task.cancel()
                linkLookup = nil
                #if os(iOS)
                if let prepared = preparedSession {
                    preparedSession = nil
                    prepared.close()
                }
                #endif
                setWatchingConnections(false)
            }
            .onChangeCompat(of: scenePhase) {
                if scenePhase == .background {
                    linkLookup?.task.cancel()
                    linkLookup = nil
                }
                watchConnections()
            }
            .onChangeCompat(of: activeSession == nil) { watchConnections() }
            .onChangeCompat(of: fileTransferSession != nil) { watchConnections() }
            .onChangeCompat(of: sessionActivity.hasActiveSessions) { watchConnections() }
            .onChangeCompat(of: selection) {
                linkLookup?.task.cancel()
                linkLookup = nil
                watchConnections()
            }
            #if os(iOS)
            .focusedSceneValue(\.homeRequest, sceneRequest)
            .onChangeCompat(of: sceneRequest.pending) { pending in
                guard let pending else { return }
                sceneRequest.pending = nil
                handle(pending)
            }
            #else
            .focusedSceneValue(\.homeRequest, homeRequest)
            #endif
            #if os(macOS)
            .modifier(UpdatePresentation())
            .onChangeCompat(of: controlActiveState) { watchConnections() }
            .onChangeCompat(of: editing != nil) { watchConnections() }
            .onChangeCompat(of: setup != nil) { watchConnections() }
            .onChangeCompat(of: alert != nil) { watchConnections() }
            #endif
            .onChangeCompat(of: homeRequest.pending, initial: true) { pending in
                guard let pending else { return }
                homeRequest.pending = nil
                handle(pending)
            }
        }
    }

    @ViewBuilder
    private var layout: some View {
        #if os(iOS)
        TabView(selection: $selection) {
            Tab("Connections", systemImage: "desktopcomputer", value: HomeTab.connections) {
                NavigationStack {
                    computersView
                }
            }
            Tab("Control", systemImage: "slider.horizontal.3", value: HomeTab.control) {
                NavigationStack {
                    controlView
                }
            }
            Tab("Settings", systemImage: "gearshape", value: HomeTab.settings) {
                NavigationStack {
                    SettingsView()
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabBarMinimizeBehavior(.onScrollDown)
        #else
        NavigationSplitView {
            List(selection: Binding(get: { selection }, set: { if let page = $0 { selection = page } })) {
                Label("Connections", systemImage: "desktopcomputer")
                    .tag(HomeTab.connections)
                Label("Control", systemImage: "slider.horizontal.3")
                    .tag(HomeTab.control)
                Label("Settings", systemImage: "gearshape")
                    .tag(HomeTab.settings)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180, max: 240)
        } detail: {
            NavigationStack {
                switch selection {
                case .connections:
                    computersView
                case .control:
                    controlView
                case .settings:
                    SettingsView()
                }
            }
            .id(selection)
        }
        #endif
    }

    private var controlView: some View {
        DeviceControlTabView(
            connect: { route in connect(route) },
            edit: { computer in editing = computer },
            newConnection: newConnection
        )
    }

    private var computersView: ComputersView {
        #if os(iOS)
        let openInNewWindow = openSessionWindow
        let prepareConnectHandler: ((SessionRoute) -> Void)? = { route in prepareConnect(route) }
        let presentPreparedConnectHandler: ((SessionRoute) -> Void)? = { route in presentPreparedConnect(route) }
        #else
        let openInNewWindow: ((SessionRoute) -> Void)? = nil
        let prepareConnectHandler: ((SessionRoute) -> Void)? = nil
        let presentPreparedConnectHandler: ((SessionRoute) -> Void)? = nil
        #endif
        return ComputersView(
            connect: { route in connect(route) },
            openInNewWindow: openInNewWindow,
            edit: { computer in editing = computer },
            newConnection: newConnection,
            connectNearby: { found in
                if let address = found.address {
                    let link = RemoteLink(address: address, remoteProtocol: found.remoteProtocol)
                    open(link, at: address)
                } else {
                    newConnection()
                }
            },
            openFileTransfer: { route in
                let controller = SessionController(route: route, headlessFileTransfer: true)
                controller.onClose = {
                    if fileTransferSession?.id == controller.id {
                        fileTransferSession = nil
                    }
                }
                fileTransferSession = controller
            },
            prepareConnect: prepareConnectHandler,
            presentPreparedConnect: presentPreparedConnectHandler
        )
    }

    private func watchConnections() {
        #if os(iOS)
        let showsSession = activeSession != nil
            || preparedSession != nil
            || !tabs.sessions.isEmpty
            || fileTransferSession != nil
            || sessionActivity.hasActiveSessions
        let isWindowActive = scenePhase != .background
        #else
        let showsSession = activeSession != nil
            || fileTransferSession != nil
            || sessionActivity.hasActiveSessions
        let isWindowActive = controlActiveState == .key || editing != nil || setup != nil || alert != nil
        #endif
        setWatchingConnections(scenePhase != .background && isWindowActive && !showsSession && (selection == .connections || selection == .control))
    }

    private func setWatchingConnections(_ watching: Bool) {
        guard watching != isWatchingConnections else { return }
        isWatchingConnections = watching
        if watching {
            nearby.start()
            availabilityMonitor.start()
        } else {
            availabilityMonitor.stop()
            nearby.stop()
        }
    }

    private func handle(_ pending: HomeRequest.Pending) {
        switch pending {
        case .newConnection: newConnection()
        case .settings: selection = .settings
        case .connect(let route):
            if editing != nil || setup != nil {
                pendingRoute = route
                editing = nil
                setup = nil
            } else {
                connect(route)
            }
        }
    }

    #if os(iOS)
    private static func fastConnectMetrics() -> (screenSize: CGSize, screenScale: CGFloat, isPhone: Bool) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let size: CGSize
        let scale: CGFloat
        if let window = activeScene?.keyWindow ?? activeScene?.windows.first {
            size = window.bounds.size
            scale = window.traitCollection.displayScale > 0
                ? window.traitCollection.displayScale
                : (activeScene?.screen.scale ?? 1)
        } else if let screen = activeScene?.screen {
            size = screen.bounds.size
            scale = screen.scale
        } else {
            size = CGSize(width: 393, height: 852)
            scale = 3
        }
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        return (size, scale, isPhone)
    }

    private func makeStartedController(for route: SessionRoute) -> SessionController {
        let controller = SessionController(route: route)
        let metrics = Self.fastConnectMetrics()
        controller.startFastConnect(
            screenSize: metrics.screenSize,
            screenScale: metrics.screenScale,
            isPhone: metrics.isPhone
        )
        return controller
    }

    private func prepareConnect(_ route: SessionRoute) {
        linkLookup?.task.cancel()
        linkLookup = nil
        if let stale = preparedSession {
            preparedSession = nil
            stale.close()
        }
        guard !(SessionTabs.isOffered && AppSettings.shared.usesTabBar) else { return }
        guard activeSession == nil else { return }
        preparedSession = makeStartedController(for: route)
    }

    private func presentPreparedConnect(_ fallbackRoute: SessionRoute) {
        guard let controller = preparedSession else {
            connect(fallbackRoute)
            return
        }
        preparedSession = nil
        if SessionTabs.isOffered, AppSettings.shared.usesTabBar {
            controller.close()
            connect(fallbackRoute)
        } else if activeSession == nil {
            activeSession = controller
        } else {
            controller.close()
            connect(fallbackRoute)
        }
    }
    #endif

    private func connect(_ route: SessionRoute) {
        linkLookup?.task.cancel()
        linkLookup = nil
        #if os(iOS)
        if let stale = preparedSession {
            preparedSession = nil
            stale.close()
        }
        if SessionTabs.isOffered, AppSettings.shared.usesTabBar {
            tabs.open(route)
            if let session = tabs.selected {
                let metrics = Self.fastConnectMetrics()
                session.startFastConnect(
                    screenSize: metrics.screenSize,
                    screenScale: metrics.screenScale,
                    isPhone: metrics.isPhone
                )
            }
        } else if activeSession != nil, let openSessionWindow {
            openSessionWindow(route)
        } else if let existing = activeSession {
            if let targetID = route.computerID, existing.route.computerID == targetID {
                switch existing.phase {
                case .disconnected, .failed:
                    break
                case .idle, .connecting, .authenticating, .waitingForPermission, .choosingSession, .preparingCursors, .connected, .reconnecting:
                    return
                }
            }
            pendingRoute = route
            existing.close()
            activeSession = nil
        } else {
            activeSession = makeStartedController(for: route)
        }
        #else
        openSessionWindow?(route)
        #endif
    }

    private func openPendingRoute() {
        guard let route = pendingRoute else { return }
        pendingRoute = nil
        connect(route)
    }

    private func newConnection() {
        linkLookup?.task.cancel()
        linkLookup = nil
        selection = .connections
        editing = nil
        setup = SetupRequest()
    }

    private func open(_ link: RemoteLink, at address: ComputerAddress) {
        guard let computer = ComputerStore.shared.computer(at: address, remoteProtocol: link.remoteProtocol, username: link.username)
        else {
            var link = link
            link.address = address
            linkLookup = nil
            selection = .connections
            editing = nil
            setup = SetupRequest(link: link)
            return
        }
        var route = SessionRoute(computer: computer)
        if let username = link.username {
            route.username = username
        }
        if let password = link.password {
            route.credentials = route.username.map { .account(username: $0, password: password) } ?? .vncPassword(password)
        }
        connect(route)
    }

    private func open(_ url: URL) {
        linkLookup?.task.cancel()
        linkLookup = nil
        guard let link = RemoteLink(string: url.absoluteString) else {
            alert = AlertState(title: String(localized: "Couldn’t Open Link"), message: String(localized: "“\(url.absoluteString)” isn’t a valid address."))
            return
        }
        guard let serviceName = link.address.bonjourServiceName else {
            open(link, at: link.address)
            return
        }
        if let address = nearby.computers.first(where: { $0.remoteProtocol == .vnc && $0.name == serviceName })?.address {
            open(link, at: address)
            return
        }
        let task = Task {
            do {
                let address = try await ServiceResolver.resolve(name: serviceName)
                try Task.checkCancellation()
                open(link, at: address)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                linkLookup = nil
                alert = AlertState(String(localized: "Couldn’t Open Link"), error: error)
            }
        }
        linkLookup = LinkLookup(name: serviceName, task: task)
    }
}
