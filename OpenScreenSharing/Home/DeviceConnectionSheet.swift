import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct DeviceConnectionSheet: View {
    let computer: Computer
    let isLive: Bool
    var resolvedDevice: DeviceAppearance? = nil
    let onConnect: (ComputerEndpoint?) -> Void
    let onTransfer: ((ComputerEndpoint?) -> Void)?
    let onEdit: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var tailscaleIconSize: CGFloat = 18
    @Namespace private var routeSelection
    @State private var selectedEndpointID: UUID?
    @State private var hasTriggeredAction = false
    @State private var showsControlPanel = false
    @State private var showsRestartAlert = false
    @State private var controlController = DeviceControlController()
    #if os(iOS)
    @State private var selectedPhoneDetent: PresentationDetent
    #elseif os(macOS)
    @State private var scrollContentHeight: CGFloat?
    @State private var topBarHeight: CGFloat = 60
    @State private var bottomBarHeight: CGFloat = 74
    #endif

    init(
        computer: Computer,
        isLive: Bool,
        resolvedDevice: DeviceAppearance? = nil,
        onConnect: @escaping (ComputerEndpoint?) -> Void,
        onTransfer: ((ComputerEndpoint?) -> Void)?,
        onEdit: @escaping () -> Void
    ) {
        self.computer = computer
        self.isLive = isLive
        self.resolvedDevice = resolvedDevice
        self.onConnect = onConnect
        self.onTransfer = onTransfer
        self.onEdit = onEdit
        #if os(iOS)
        let endpointsCount = computer.endpoints.count
        let initial = Self.computeBasePhoneDetents(
            endpointsCount: endpointsCount,
            showsRoutePicker: !isLive && endpointsCount > 1,
            showsControlRow: computer.remoteProtocol != .rdp && endpointsCount > 0,
            hasTransfer: onTransfer != nil
        )
        _selectedPhoneDetent = State(initialValue: initial.preferred)
        #endif
    }

    private var endpoints: [ComputerEndpoint] {
        computer.endpoints
    }

    private var showsRoutePicker: Bool {
        !isLive && endpoints.count > 1
    }

    private var showsControlRow: Bool {
        computer.remoteProtocol != .rdp && !endpoints.isEmpty
    }

    private var isCaffeinated: Bool {
        controlController.isCaffeinated
    }

    private var controlPanelAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.32, bounce: 0.12)
    }

    private var controlPanelTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .top)),
            removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .top))
        )
    }

    private var selectedEndpoint: ComputerEndpoint? {
        guard showsRoutePicker, let selectedEndpointID else { return nil }
        return endpoints.first { $0.id == selectedEndpointID }
    }

    private var usesOpaqueSurfaces: Bool {
        reduceTransparency || colorSchemeContrast == .increased
    }

    private var selectionAnimation: Animation? {
        reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.12)
    }

    private var trimmedUsername: String {
        computer.username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                heroSection

                if showsControlPanel {
                    inlineControlPanel
                        .padding(.top, 16)
                        .transition(controlPanelTransition)
                } else {
                    VStack(spacing: 0) {
                        if showsRoutePicker {
                            routePickerSection
                                .padding(.top, 16)
                        } else if endpoints.count == 1, let primary = endpoints.first {
                            singleEndpointSummary(primary)
                                .padding(.top, 16)
                        }

                        if showsControlRow {
                            controlActionRow {
                                openControlPanel()
                            }
                            .padding(.top, 14)
                        }

                        if let onTransfer {
                            transferActionRow {
                                guard !hasTriggeredAction else { return }
                                hasTriggeredAction = true
                                onTransfer(selectedEndpoint)
                            }
                            .padding(.top, 12)
                        }
                    }
                    .transition(controlPanelTransition)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 16)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
            #if os(macOS)
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { scrollContentHeight = $0 }
            #endif
        }
        .scrollBounceBehavior(.basedOnSize)
        .modifier(SheetPresentationSurface(opaque: usesOpaqueSurfaces))
        .safeAreaInset(edge: .top, spacing: 0) {
            topBar
            #if os(macOS)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { topBarHeight = $0 }
            #endif
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            primaryActionBar
            #if os(macOS)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { bottomBarHeight = $0 }
            #endif
        }
        #if os(iOS)
        .modifier(AdaptiveSheetDetents(detents: phoneDetents, selection: $selectedPhoneDetent))
        .presentationCornerRadius(nil)
        .presentationDragIndicator(.visible)
        .onChangeCompat(of: dynamicTypeSize.isAccessibilitySize) { isAccessibility in
            if isAccessibility {
                selectedPhoneDetent = .large
            }
        }
        #elseif os(macOS)
        .frame(width: 440, height: macSheetHeight)
        #endif
        .modifier(
            DeviceControlRestartAlert(
                computerName: computer.displayName,
                isPresented: $showsRestartAlert,
                onConfirm: { controlController.performRestart() }
            )
        )
        .sensoryFeedback(.impact(weight: .medium), trigger: controlController.feedbackTrigger)
        .task {
            if showsControlRow {
                controlController.updateTarget(computer: computer, selectedEndpoint: selectedEndpoint)
                controlController.refreshStatus(silent: true)
            }
        }
        .onChangeCompat(of: selectedEndpointID) { _ in
            if showsControlRow {
                controlController.updateTarget(computer: computer, selectedEndpoint: selectedEndpoint)
                controlController.refreshStatus(silent: !showsControlPanel)
            }
        }
        .onDisappear {
            controlController.cleanupSessions()
        }
        .accessibilityAction(.escape) {
            if showsControlPanel {
                closeControlPanel()
            } else {
                dismiss()
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    guard !hasTriggeredAction else { return }
                    hasTriggeredAction = true
                    onEdit()
                } label: {
                    Label("Edit", systemImage: "pencil")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .sheetGlassSurface(in: Capsule(), interactive: true, opaque: usesOpaqueSurfaces)

                Spacer(minLength: 12)

                Button(role: .close) {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .sheetGlassSurface(in: Circle(), interactive: true, opaque: usesOpaqueSurfaces)
                .accessibilityLabel(Text("Close"))
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 4)
        }
    }

    // MARK: - Hero

    private var heroSection: some View {
        VStack(spacing: 0) {
            HardwarePortrait(device: resolvedDevice ?? computer.device)
                .frame(height: 110)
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
                            endRadius: 96
                        )
                        .frame(width: 220, height: 150)
                        .allowsHitTesting(false)
                    }
                }

            Text(verbatim: computer.displayName)
                .font(.title.bold())
                .multilineTextAlignment(.center)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.85)
                .padding(.top, 6)
                .accessibilityAddTraits(.isHeader)

            heroMetadata
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var heroMetadata: some View {
        if isLive {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    liveStatusLabel
                    Text(verbatim: "·")
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text(verbatim: computer.protocolBadge)
                        .foregroundStyle(.secondary)
                }
                VStack(spacing: 4) {
                    liveStatusLabel
                    Text(verbatim: computer.protocolBadge)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .multilineTextAlignment(.center)
        } else {
            let subtitle = trimmedUsername.isEmpty
                ? computer.protocolBadge
                : "\(computer.protocolBadge) · \(trimmedUsername)"
            Text(verbatim: subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
        }
    }

    private var liveStatusLabel: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text("Session Active", tableName: "DeviceGallery")
                .fontWeight(.medium)
                .foregroundStyle(.primary.opacity(0.86))
        }
    }

    // MARK: - Route Picker (Multi-Endpoint)

    private var routePickerSection: some View {
        let trackShape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        return VStack(spacing: 0) {
            Text("This Connection", tableName: "DeviceGallery")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 14)
                .padding(.bottom, 8)

            VStack(spacing: 2) {
                routeOptionRow(
                    isSelected: selectedEndpoint == nil,
                    title: String(localized: "Automatic", table: "DeviceGallery"),
                    subtitle: String(localized: "Best reachable address", table: "DeviceGallery"),
                    action: { selectEndpoint(nil) }
                ) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 18, weight: .medium))
                }

                ForEach(endpoints) { endpoint in
                    let kind = endpoint.displayAddressKind
                    routeOptionRow(
                        isSelected: selectedEndpoint?.id == endpoint.id,
                        title: endpointKindTitle(for: kind),
                        subtitle: endpoint.address.description(defaultPort: computer.remoteProtocol.defaultPort),
                        action: { selectEndpoint(endpoint.id) }
                    ) {
                        endpointIcon(for: kind)
                    }
                }
            }
            .padding(5)
            .sheetGlassSurface(in: trackShape, interactive: false, opaque: usesOpaqueSurfaces)
            .sensoryFeedback(.selection, trigger: selectedEndpointID)
        }
    }

    private func routeOptionRow<Icon: View>(
        isSelected: Bool,
        title: String,
        subtitle: String,
        action: @escaping () -> Void,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        let pillShape = RoundedRectangle(cornerRadius: 23, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 12) {
                icon()
                    .frame(width: 28, height: 28)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                    Text(verbatim: subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.accentColor)
                        .transition(.opacity)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .frame(minHeight: 58)
            .contentShape(pillShape)
            .background {
                if isSelected {
                    Group {
                        if usesOpaqueSurfaces {
                            pillShape
                                .fill(SheetSurfaceColor.tertiaryGroupedBackground)
                                .overlay(
                                    pillShape.strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1.5)
                                )
                        } else {
                            // A glass effect inside the moving background also refracts the row text.
                            pillShape
                                .fill(colorScheme == .dark ? Color(white: 0.25) : .white)
                                .overlay(pillShape.strokeBorder(.primary.opacity(0.045), lineWidth: 1))
                                .shadow(
                                    color: .black.opacity(colorScheme == .dark ? 0.28 : 0.08),
                                    radius: 6,
                                    y: 3
                                )
                        }
                    }
                    .matchedGeometryEffect(id: "selectedRoute", in: routeSelection)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Simplified Single Endpoint Summary

    private func singleEndpointSummary(_ endpoint: ComputerEndpoint) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let kind = endpoint.displayAddressKind
        return HStack(spacing: 12) {
            endpointIcon(for: kind)
                .frame(width: 28, height: 28)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: endpointKindTitle(for: kind))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                Text(verbatim: endpoint.address.description(defaultPort: computer.remoteProtocol.defaultPort))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .sheetGlassSurface(in: cardShape, interactive: false, opaque: usesOpaqueSurfaces)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Control Row

    private func controlActionRow(action: @escaping () -> Void) -> some View {
        let rowShape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "slider.horizontal.3")
                    .font(.title3)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)

                Text("Control", tableName: "DeviceGallery")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)

                if isCaffeinated {
                    HStack(spacing: 4) {
                        Image(systemName: "cup.and.saucer.fill")
                            .font(.caption2.weight(.semibold))
                        Text("Caffeinated", tableName: "DeviceGallery")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.orange.opacity(colorScheme == .dark ? 0.22 : 0.14), in: Capsule())
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 54)
            .contentShape(rowShape)
        }
        .buttonStyle(.plain)
        .sheetGlassSurface(in: rowShape, interactive: true, opaque: usesOpaqueSurfaces)
    }

    // MARK: - Inline Device Control Panel

    private var inlineControlPanel: some View {
        VStack(spacing: 12) {
            controlHeaderBar
            DeviceControlSlidersCard(
                controller: controlController,
                opaque: usesOpaqueSurfaces
            )
            DeviceControlActionTilesRow(
                controller: controlController,
                opaque: usesOpaqueSurfaces,
                onRequestRestart: { showsRestartAlert = true }
            )
            DeviceControlStatusBanner(
                controller: controlController,
                opaque: usesOpaqueSurfaces
            )
        }
    }

    private var controlHeaderBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    closeControlPanel()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.footnote.weight(.bold))
                        Text("This Connection", tableName: "DeviceGallery")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 13)
                    .frame(minHeight: 36)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .sheetGlassSurface(in: Capsule(), interactive: true, opaque: usesOpaqueSurfaces)

                Spacer(minLength: 8)

                DeviceControlTransportBadge(
                    controller: controlController,
                    opaque: usesOpaqueSurfaces
                )
            }
        }
    }

    // MARK: - Device Control Transitions

    private func openControlPanel() {
        controlController.updateTarget(computer: computer, selectedEndpoint: selectedEndpoint)
        withAnimation(controlPanelAnimation) {
            showsControlPanel = true
            #if os(iOS)
            if !dynamicTypeSize.isAccessibilitySize,
               selectedPhoneDetent != .large,
               basePhoneDetents.detents != [.large]
            {
                selectedPhoneDetent = .height(630)
            }
            #endif
        }
        controlController.refreshStatus(silent: false)
    }

    private func closeControlPanel() {
        withAnimation(controlPanelAnimation) {
            showsControlPanel = false
            #if os(iOS)
            if selectedPhoneDetent != .large {
                selectedPhoneDetent = basePhoneDetents.preferred
            }
            #endif
        }
    }

    // MARK: - File Transfer Row

    private func transferActionRow(action: @escaping () -> Void) -> some View {
        let rowShape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.up.arrow.down.circle.fill")
                    .font(.title3)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)

                Text("File Transfer", tableName: "DeviceGallery")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 54)
            .contentShape(rowShape)
        }
        .buttonStyle(.plain)
        .sheetGlassSurface(in: rowShape, interactive: true, opaque: usesOpaqueSurfaces)
    }

    // MARK: - Pinned Primary CTA

    private var primaryActionBar: some View {
        VStack(spacing: 0) {
            Button {
                guard !hasTriggeredAction else { return }
                hasTriggeredAction = true
                onConnect(selectedEndpoint)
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
                .font(.headline)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(.accentColor)
            #if os(macOS)
            .keyboardShortcut(.defaultAction)
            #endif
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 16)
    }

    // MARK: - Helpers

    private func selectEndpoint(_ id: UUID?) {
        guard selectedEndpointID != id else { return }
        withAnimation(selectionAnimation) {
            selectedEndpointID = id
        }
    }

    private func endpointKindTitle(for kind: AddressKind) -> String {
        switch kind {
        case .privateNetwork:
            String(localized: "Local Network")
        case .tailscale:
            "Tailscale"
        case .publicNetwork:
            String(localized: "Internet")
        }
    }

    @ViewBuilder
    private func endpointIcon(for kind: AddressKind) -> some View {
        switch kind {
        case .tailscale:
            let side = min(max(tailscaleIconSize, 18), 26)
            Image("TailscaleLogo")
                .resizable()
                .scaledToFit()
                .frame(width: side, height: side)
        case .privateNetwork:
            Image(systemName: "wifi")
                .font(.system(size: 18, weight: .medium))
        case .publicNetwork:
            Image(systemName: "globe")
                .font(.system(size: 18, weight: .medium))
        }
    }

    #if os(iOS)
    private static func computeBasePhoneDetents(
        endpointsCount: Int,
        showsRoutePicker: Bool,
        showsControlRow: Bool,
        hasTransfer: Bool
    ) -> (detents: Set<PresentationDetent>, preferred: PresentationDetent) {
        let controlHeight: CGFloat = showsControlRow ? 68 : 0
        let transferHeight: CGFloat = hasTransfer ? 68 : 0
        if showsRoutePicker {
            guard endpointsCount <= 4 else { return ([.large], .large) }
            let estimated = 482 + CGFloat(endpointsCount) * 60 + controlHeight + transferHeight
            if estimated > 700 {
                return ([.large], .large)
            }
            let detent = PresentationDetent.height(estimated)
            return ([detent, .large], detent)
        }
        let summaryHeight: CGFloat = endpointsCount == 1 ? 76 : 0
        let estimated = 392 + summaryHeight + controlHeight + transferHeight
        if estimated > 700 {
            return ([.large], .large)
        }
        let detent = PresentationDetent.height(estimated)
        return ([detent, .large], detent)
    }

    private var basePhoneDetents: (detents: Set<PresentationDetent>, preferred: PresentationDetent) {
        Self.computeBasePhoneDetents(
            endpointsCount: endpoints.count,
            showsRoutePicker: showsRoutePicker,
            showsControlRow: showsControlRow,
            hasTransfer: onTransfer != nil
        )
    }

    private var phoneDetents: Set<PresentationDetent> {
        guard !dynamicTypeSize.isAccessibilitySize else { return [.large] }
        let base = basePhoneDetents.detents
        if showsControlPanel {
            // Never shrink a full-screen sheet down to .height(630) when opening Control.
            if base == [.large] || selectedPhoneDetent == .large {
                return [.large]
            }
            var detents: Set<PresentationDetent> = [.height(630), .large]
            detents.insert(selectedPhoneDetent)
            return detents
        }
        return base
    }
    #elseif os(macOS)
    private var macMaxSheetHeight: CGFloat {
        let visibleHeight = NSScreen.main?.visibleFrame.height ?? 900
        return min(700, max(480, floor(visibleHeight * 0.78)))
    }

    private var estimatedMacSheetHeight: CGFloat {
        let controlHeight: CGFloat = showsControlRow ? 68 : 0
        let transferHeight: CGFloat = onTransfer == nil ? 0 : 68
        let estimated: CGFloat
        if showsControlPanel {
            estimated = 580
        } else if showsRoutePicker {
            estimated = 420 + CGFloat(endpoints.count) * 60 + controlHeight + transferHeight
        } else {
            let summaryHeight: CGFloat = endpoints.count == 1 ? 76 : 0
            estimated = 340 + summaryHeight + controlHeight + transferHeight
        }
        return min(max(estimated, 340), macMaxSheetHeight)
    }

    private var macSheetHeight: CGFloat {
        guard let scrollContentHeight, scrollContentHeight > 0 else {
            return estimatedMacSheetHeight
        }
        let measured = ceil(topBarHeight + scrollContentHeight + bottomBarHeight)
        return min(max(measured, 340), macMaxSheetHeight)
    }
    #endif
}

private struct SheetPresentationSurface: ViewModifier {
    let opaque: Bool

    func body(content: Content) -> some View {
        if opaque {
            content.presentationBackground(SheetSurfaceColor.groupedBackground)
        } else {
            content
        }
    }
}

#if os(iOS)
private struct AdaptiveSheetDetents: ViewModifier {
    let detents: Set<PresentationDetent>
    @Binding var selection: PresentationDetent

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content.presentationDetents(detents, selection: $selection)
        } else {
            content
        }
    }
}
#endif
