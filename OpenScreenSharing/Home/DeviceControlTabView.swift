import Perception
import SwiftUI

struct DeviceControlTabView: View {
    let connect: (SessionRoute) -> Void
    let edit: (Computer) -> Void
    let newConnection: () -> Void

    @Environment(AvailabilityMonitor.self) private var availabilityMonitor
    @Environment(NearbyBrowser.self) private var nearby
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let store = ComputerStore.shared
    private let activity = SessionActivity.shared

    @AppStorage("controlTabSelectedComputerID") private var storedSelectedID = ""
    @Namespace private var hostSelection
    @State private var controller = DeviceControlController()
    @State private var showsRestartAlert = false
    @State private var selectionFeedback = 0

    private var usesOpaqueSurfaces: Bool {
        reduceTransparency || colorSchemeContrast == .increased
    }

    private var selectionAnimation: Animation? {
        reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.14)
    }

    var body: some View {
        WithPerceptionTracking {
            let vncComputers = store.orderedComputers.filter { $0.remoteProtocol != .rdp }
            let selectedComputer = resolveSelectedComputer(in: vncComputers)
            let isLive = selectedComputer.map { activity.activeComputerIDs.contains($0.id) } ?? false

            Group {
                if let computer = selectedComputer {
                    ScrollView {
                        VStack(spacing: 16) {
                            if vncComputers.count > 1 {
                                hostSelectorBar(computers: vncComputers, selected: computer)
                                compactHostHeader(for: computer, isLive: isLive)
                            } else {
                                singleHostHero(for: computer, isLive: isLive)
                            }

                            VStack(spacing: 12) {
                                transportRow(for: computer)

                                DeviceControlSlidersCard(
                                    controller: controller,
                                    opaque: usesOpaqueSurfaces
                                )

                                DeviceControlActionTilesRow(
                                    controller: controller,
                                    opaque: usesOpaqueSurfaces,
                                    onRequestRestart: { showsRestartAlert = true }
                                )

                                DeviceControlStatusBanner(
                                    controller: controller,
                                    opaque: usesOpaqueSurfaces,
                                    onEdit: { edit(computer) }
                                )
                            }

                            connectScreenButton(for: computer, isLive: isLive)
                                .padding(.top, 4)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .padding(.bottom, 28)
                        .frame(maxWidth: 480)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .modifier(
                        DeviceControlRestartAlert(
                            computerName: computer.displayName,
                            isPresented: $showsRestartAlert,
                            onConfirm: { controller.performRestart() }
                        )
                    )
                } else {
                    ContentUnavailableView {
                        Label(
                            String(localized: "No Macs Yet", table: "DeviceGallery"),
                            systemImage: "slider.horizontal.3"
                        )
                    } description: {
                        Text(
                            "Add a Mac to control brightness, volume, display, and sleep state.",
                            tableName: "DeviceGallery"
                        )
                    } actions: {
                        Button(action: newConnection) {
                            Label("New Connection", systemImage: "plus")
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                    }
                }
            }
            .background {
                GalleryScenery()
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            .navigationTitle("Control")
            .toolbar {
                if let computer = selectedComputer {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            edit(computer)
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                    }
                }
            }
            .sensoryFeedback(.impact(weight: .medium), trigger: controller.feedbackTrigger)
            .sensoryFeedback(.selection, trigger: selectionFeedback)
            .task(id: selectedComputer?.id) {
                if let computer = selectedComputer {
                    if storedSelectedID != computer.id.uuidString {
                        storedSelectedID = computer.id.uuidString
                    }
                    controller.updateTarget(computer: computer)
                    controller.refreshStatus(silent: false)
                } else {
                    controller.clearTarget()
                }
            }
            .onChangeCompat(of: selectedComputer?.endpoints) { _ in
                if let computer = selectedComputer {
                    controller.updateTarget(computer: computer)
                }
            }
            .onChangeCompat(of: selectedComputer?.username) { _ in
                if let computer = selectedComputer {
                    controller.updateTarget(computer: computer)
                }
            }
            .onChangeCompat(of: selectedComputer?.password) { _ in
                if let computer = selectedComputer {
                    controller.updateTarget(computer: computer)
                }
            }
            .onChangeCompat(of: scenePhase) { phase in
                if phase == .background {
                    controller.cleanupSessions()
                } else if phase == .active, let computer = selectedComputer {
                    controller.updateTarget(computer: computer)
                    controller.refreshStatus(silent: true)
                }
            }
            .onDisappear {
                controller.cleanupSessions()
            }
        }
    }

    // MARK: - Host Selection

    private func resolveSelectedComputer(in vncComputers: [Computer]) -> Computer? {
        if let storedUUID = UUID(uuidString: storedSelectedID),
           let match = vncComputers.first(where: { $0.id == storedUUID })
        {
            return match
        }
        return vncComputers.first
    }

    private func selectComputer(_ computer: Computer) {
        guard storedSelectedID != computer.id.uuidString else { return }
        selectionFeedback &+= 1
        withAnimation(selectionAnimation) {
            storedSelectedID = computer.id.uuidString
        }
    }

    private func hostSelectorBar(computers: [Computer], selected: Computer) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(computers) { computer in
                            let isSelected = computer.id == selected.id
                            let isOnline = availabilityMonitor.availability(of: computer) == .available
                            let device = resolvedDevice(for: computer)
                            Button {
                                selectComputer(computer)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: device.systemImage)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                        .accessibilityHidden(true)

                                    Text(verbatim: computer.displayName)
                                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? .primary : .secondary)
                                        .lineLimit(1)

                                    Circle()
                                        .fill(isOnline ? Color.green : Color.secondary.opacity(0.38))
                                        .frame(width: 7, height: 7)
                                        .accessibilityLabel(
                                            isOnline
                                                ? Text("Online", tableName: "DeviceGallery")
                                                : Text("Offline", tableName: "DeviceGallery")
                                        )
                                }
                                .padding(.horizontal, 14)
                                .frame(minHeight: 38)
                                .background {
                                    if isSelected {
                                        Capsule()
                                            .fill(
                                                usesOpaqueSurfaces
                                                    ? SheetSurfaceColor.tertiaryGroupedBackground
                                                    : (colorScheme == .dark
                                                        ? Color.accentColor.opacity(0.24)
                                                        : Color.accentColor.opacity(0.14))
                                            )
                                            .overlay(
                                                Capsule()
                                                    .strokeBorder(Color.accentColor.opacity(0.42), lineWidth: 1)
                                            )
                                            .matchedGeometryEffect(id: "selectedControlHost", in: hostSelection)
                                    }
                                }
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .sheetGlassSurface(in: Capsule(), interactive: true, opaque: usesOpaqueSurfaces)
                            .id(computer.id)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .scrollClipDisabled()
            .onChangeCompat(of: selected.id) { id in
                withAnimation(selectionAnimation) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }

    // MARK: - Host Headers

    private func singleHostHero(for computer: Computer, isLive: Bool) -> some View {
        let device = resolvedDevice(for: computer)
        let isOnline = availabilityMonitor.availability(of: computer) == .available
        return VStack(spacing: 0) {
            HardwarePortrait(device: device)
                .frame(height: 96)
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.34 : 0.14),
                    radius: 10,
                    y: 6
                )
                .background {
                    if !usesOpaqueSurfaces {
                        RadialGradient(
                            colors: [
                                Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.09),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 8,
                            endRadius: 88
                        )
                        .frame(width: 200, height: 136)
                        .allowsHitTesting(false)
                    }
                }

            Text(verbatim: computer.displayName)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)

            hostStatusSubtitle(for: computer, isOnline: isOnline, isLive: isLive)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 2)
    }

    private func compactHostHeader(for computer: Computer, isLive: Bool) -> some View {
        let device = resolvedDevice(for: computer)
        let isOnline = availabilityMonitor.availability(of: computer) == .available
        let cardShape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return HStack(spacing: 14) {
            HardwarePortrait(device: device)
                .frame(width: 64, height: 52)
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.28 : 0.12),
                    radius: 6,
                    y: 3
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: computer.displayName)
                    .font(.headline)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .accessibilityAddTraits(.isHeader)

                hostStatusSubtitle(for: computer, isOnline: isOnline, isLive: isLive)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .sheetGlassSurface(in: cardShape, interactive: false, opaque: usesOpaqueSurfaces)
    }

    private func hostStatusSubtitle(for computer: Computer, isOnline: Bool, isLive: Bool) -> some View {
        let trimmedUsername = computer.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = trimmedUsername.isEmpty
            ? computer.protocolBadge
            : "\(computer.protocolBadge) · \(trimmedUsername)"
        return HStack(spacing: 6) {
            Circle()
                .fill(isLive || isOnline ? Color.green : Color.secondary.opacity(0.45))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)

            if isLive {
                Text("Session Active", tableName: "DeviceGallery")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary.opacity(0.86))
                Text(verbatim: "·")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }

            Text(verbatim: detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    // MARK: - Transport Row

    private func transportRow(for computer: Computer) -> some View {
        let activeHost = controller.activeHost ?? computer.endpoints.first?.address.host
        return HStack(spacing: 10) {
            if let host = activeHost, !host.isEmpty {
                Text(verbatim: host)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 6)
            }

            Spacer(minLength: 8)

            DeviceControlTransportBadge(
                controller: controller,
                opaque: usesOpaqueSurfaces
            )
        }
    }

    // MARK: - Connect Screen Button

    private func connectScreenButton(for computer: Computer, isLive: Bool) -> some View {
        Button {
            var route = SessionRoute(computer: computer)
            if route.model == nil || DeviceAppearance(model: route.model ?? "").kind == .generic,
               let resolved = resolvedModel(for: computer)
            {
                route.model = resolved
            }
            connect(route)
        } label: {
            Label {
                if isLive {
                    Text("Return to Session", tableName: "DeviceGallery")
                } else {
                    Text("Connect Screen", tableName: "DeviceGallery")
                }
            } icon: {
                Image(systemName: isLive ? "arrow.up.forward.app" : "display")
            }
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 22)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
    }

    // MARK: - Device Appearance Lookup

    private func resolvedModel(for computer: Computer) -> String? {
        if computer.device.kind != .generic {
            return computer.model.isEmpty ? nil : computer.model
        }
        for endpoint in computer.endpoints {
            if let found = nearby.computer(matching: endpoint.address, remoteProtocol: computer.remoteProtocol),
               let model = found.model?.trimmingCharacters(in: .whitespacesAndNewlines),
               !model.isEmpty,
               DeviceAppearance(model: model).kind != .generic
            {
                return model
            }
        }
        return computer.model.isEmpty ? nil : computer.model
    }

    private func resolvedDevice(for computer: Computer) -> DeviceAppearance {
        let saved = computer.device
        if saved.kind != .generic {
            return saved
        }
        if let model = resolvedModel(for: computer) {
            let candidate = DeviceAppearance(model: model, enclosureColor: computer.enclosureColor)
            if candidate.kind != .generic {
                return candidate
            }
        }
        return saved
    }
}
