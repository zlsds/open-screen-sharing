import Libsharing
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
    @State private var isLoadingControl = false
    @State private var hasLoadedControlStatus = false
    @State private var controlTransport: String?
    @State private var controlRTTMillis: Int32 = 0
    @State private var brightnessSupported = false
    @State private var brightnessSliderValue: Double = 50
    @State private var isEditingBrightness = false
    @State private var volumeSliderValue: Double = 50
    @State private var volumeMuted = false
    @State private var isEditingVolume = false
    @State private var displayAsleep = false
    @State private var caffeinateState = "off"
    @State private var caffeinateDetail = ""
    @State private var controlError: String?
    @State private var restartNotice: String?
    @State private var controlFeedbackTrigger = 0
    @State private var activeControlEndpointID: UUID?
    @State private var controlStatusTask: Task<Void, Never>?
    @State private var controlActionTask: Task<Void, Never>?
    @State private var brightnessDebounceTask: Task<Void, Never>?
    @State private var volumeDebounceTask: Task<Void, Never>?
    #if os(macOS)
    @State private var scrollContentHeight: CGFloat?
    @State private var topBarHeight: CGFloat = 60
    @State private var bottomBarHeight: CGFloat = 74
    #endif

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
        caffeinateState == "oss" || caffeinateState == "external"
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
        .modifier(AdaptiveSheetDetents(detents: phoneDetents))
        .presentationCornerRadius(nil)
        .presentationDragIndicator(.visible)
        #elseif os(macOS)
        .frame(width: 440, height: macSheetHeight)
        #endif
        .alert(
            String(localized: "Restart “\(computer.displayName)”?", table: "DeviceGallery"),
            isPresented: $showsRestartAlert
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Restart", table: "DeviceGallery"), role: .destructive) {
                performRestart()
            }
        } message: {
            Text(
                "Active apps and unsaved work on this Mac will be interrupted, and it will disconnect for 30–60 seconds while restarting.",
                tableName: "DeviceGallery"
            )
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: controlFeedbackTrigger)
        .task {
            if showsControlRow {
                refreshControlStatus(silent: true)
            }
        }
        .onChangeCompat(of: selectedEndpointID) { _ in
            activeControlEndpointID = nil
            if showsControlRow {
                refreshControlStatus(silent: !showsControlPanel)
            }
        }
        .onDisappear {
            cleanupControlSessions()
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
            controlSlidersCard
            controlActionTilesRow

            if let restartNotice {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(verbatim: restartNotice)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .sheetGlassSurface(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    interactive: false,
                    opaque: usesOpaqueSurfaces
                )
            } else if let controlError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    Text(verbatim: controlError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(3)
                    Button {
                        refreshControlStatus(silent: false)
                    } label: {
                        Text("Retry", tableName: "DeviceGallery")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .sheetGlassSurface(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    interactive: false,
                    opaque: usesOpaqueSurfaces
                )
            }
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

                controlTransportBadge
            }
        }
    }

    @ViewBuilder
    private var controlTransportBadge: some View {
        let badgeContent = HStack(spacing: 6) {
            if isLoadingControl && controlTransport == nil {
                ProgressView()
                    .controlSize(.mini)
                Text("Connecting…", tableName: "DeviceGallery")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else if let transport = controlTransport {
                let isRelay = transport == "relay"
                Circle()
                    .fill(isRelay ? Color.green : Color.blue)
                    .frame(width: 7, height: 7)
                Text(verbatim: "\(isRelay ? "Relay" : "SSH") · \(max(1, controlRTTMillis))ms")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.86))
            } else {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 7, height: 7)
                Text("Offline", tableName: "DeviceGallery")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 11)
        .frame(minHeight: 32)

        Button {
            refreshControlStatus(silent: false)
        } label: {
            badgeContent
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .sheetGlassSurface(in: Capsule(), interactive: true, opaque: usesOpaqueSurfaces)
        .accessibilityLabel(Text("Refresh Control Status", tableName: "DeviceGallery"))
    }

    private var controlSlidersCard: some View {
        let cardShape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return VStack(spacing: 14) {
            // Native Brightness Slider
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "sun.max.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(brightnessSupported ? Color.orange : Color.secondary)
                        .frame(width: 20)
                        .accessibilityHidden(true)

                    Text("Brightness", tableName: "DeviceGallery")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(brightnessSupported ? .primary : .secondary)

                    Spacer()

                    if brightnessSupported {
                        Text(verbatim: "\(Int(brightnessSliderValue.rounded()))%")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Needs Relay", tableName: "DeviceGallery")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.tertiary)
                    }
                }

                Slider(
                    value: $brightnessSliderValue,
                    in: 0...100,
                    onEditingChanged: { editing in
                        isEditingBrightness = editing
                        if !editing && brightnessSupported {
                            brightnessDebounceTask?.cancel()
                            commitBrightness(Int32(brightnessSliderValue.rounded()))
                        }
                    }
                )
                .disabled(!brightnessSupported)
                .opacity(brightnessSupported ? 1 : 0.45)
                .onChangeCompat(of: brightnessSliderValue) { newValue in
                    guard isEditingBrightness && brightnessSupported else { return }
                    scheduleBrightnessCommit(Int32(newValue.rounded()))
                }
            }

            Divider()
                .opacity(0.18)

            // Native Volume Slider + Native Glass Mute Toggle
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: volumeMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(volumeMuted ? Color.orange : Color.accentColor)
                        .frame(width: 20)
                        .accessibilityHidden(true)

                    Text("Volume", tableName: "DeviceGallery")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)

                    Spacer()

                    Text(verbatim: volumeMuted ? String(localized: "Muted", table: "DeviceGallery") : "\(Int(volumeSliderValue.rounded()))%")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(volumeMuted ? Color.orange : Color.secondary)

                    Button {
                        toggleMute()
                    } label: {
                        Image(systemName: volumeMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(volumeMuted ? Color.orange : Color.primary)
                            .frame(width: 30, height: 30)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .sheetGlassSurface(in: Circle(), interactive: true, opaque: usesOpaqueSurfaces)
                    .disabled(!hasLoadedControlStatus && controlTransport == nil)
                    .accessibilityLabel(volumeMuted ? Text("Unmute", tableName: "DeviceGallery") : Text("Mute", tableName: "DeviceGallery"))
                }

                Slider(
                    value: $volumeSliderValue,
                    in: 0...100,
                    onEditingChanged: { editing in
                        isEditingVolume = editing
                        if !editing {
                            volumeDebounceTask?.cancel()
                            commitVolume(Int32(volumeSliderValue.rounded()))
                        }
                    }
                )
                .disabled(!hasLoadedControlStatus && controlTransport == nil)
                .opacity(volumeMuted ? 0.6 : 1)
                .onChangeCompat(of: volumeSliderValue) { newValue in
                    guard isEditingVolume else { return }
                    scheduleVolumeCommit(Int32(newValue.rounded()))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .sheetGlassSurface(in: cardShape, interactive: false, opaque: usesOpaqueSurfaces)
    }

    private var controlActionTilesRow: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                controlTileButton(
                    icon: displayAsleep ? "sun.max.fill" : "moon.zzz.fill",
                    title: displayAsleep
                        ? String(localized: "Display On", table: "DeviceGallery")
                        : String(localized: "Display Off", table: "DeviceGallery"),
                    subtitle: displayAsleep
                        ? String(localized: "Asleep", table: "DeviceGallery")
                        : String(localized: "Awake", table: "DeviceGallery"),
                    tint: displayAsleep ? .indigo : .primary,
                    isActive: displayAsleep,
                    isDestructive: false
                ) {
                    toggleDisplayPower()
                }

                controlTileButton(
                    icon: isCaffeinated ? "cup.and.saucer.fill" : "cup.and.saucer",
                    title: isCaffeinated
                        ? String(localized: "Decaffeinate", table: "DeviceGallery")
                        : String(localized: "Caffeinate", table: "DeviceGallery"),
                    subtitle: caffeinateSubtitle,
                    tint: isCaffeinated ? .orange : .primary,
                    isActive: isCaffeinated,
                    isDestructive: false
                ) {
                    toggleCaffeinate()
                }

                controlTileButton(
                    icon: "arrow.clockwise.circle.fill",
                    title: String(localized: "Restart", table: "DeviceGallery"),
                    subtitle: String(localized: "Reboot Mac", table: "DeviceGallery"),
                    tint: .red,
                    isActive: false,
                    isDestructive: true
                ) {
                    showsRestartAlert = true
                }
            }
        }
    }

    private var caffeinateSubtitle: String {
        switch caffeinateState {
        case "oss":
            return String(localized: "Active", table: "DeviceGallery")
        case "external":
            let detail = caffeinateDetail.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty || detail.lowercased() == "caffeinate" {
                return String(localized: "Active (Mac)", table: "DeviceGallery")
            }
            return "Active (\(detail))"
        default:
            return String(localized: "Off", table: "DeviceGallery")
        }
    }

    private func controlTileButton(
        icon: String,
        title: String,
        subtitle: String,
        tint: Color,
        isActive: Bool,
        isDestructive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let tileShape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isDestructive ? Color.red : (isActive ? tint : Color.accentColor))
                    .frame(height: 24)
                    .accessibilityHidden(true)

                Text(verbatim: title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isDestructive ? Color.red : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Text(verbatim: subtitle)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isActive ? tint : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 82)
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .background {
                if isActive {
                    tileShape.fill(tint.opacity(colorScheme == .dark ? 0.22 : 0.13))
                        .overlay(tileShape.strokeBorder(tint.opacity(0.45), lineWidth: 1))
                } else if isDestructive {
                    tileShape.fill(Color.red.opacity(colorScheme == .dark ? 0.14 : 0.08))
                        .overlay(tileShape.strokeBorder(Color.red.opacity(0.24), lineWidth: 1))
                }
            }
            .contentShape(tileShape)
        }
        .buttonStyle(.plain)
        .sheetGlassSurface(in: tileShape, interactive: true, opaque: usesOpaqueSurfaces)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: - Device Control Logic

    private func openControlPanel() {
        withAnimation(controlPanelAnimation) {
            showsControlPanel = true
        }
        refreshControlStatus(silent: false)
    }

    private func closeControlPanel() {
        withAnimation(controlPanelAnimation) {
            showsControlPanel = false
        }
    }

    private var sshHostKeyPrefKey: String {
        "sshRemoteAppsHostKey.\(computer.id.uuidString)"
    }

    private func resolvedControlCredentials() -> (username: String, password: String) {
        if let stored = ComputerStore.shared.stored(computer.id),
           let password = stored.password,
           !password.isEmpty
        {
            let user = stored.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !user.isEmpty {
                return (user, password)
            }
        }
        if computer.authenticates, !trimmedUsername.isEmpty, !computer.password.isEmpty {
            return (trimmedUsername, computer.password)
        }
        return ("", "")
    }

    private func candidateControlEndpoints() -> [ComputerEndpoint] {
        if let explicit = selectedEndpoint {
            return [explicit]
        }
        var ordered: [ComputerEndpoint] = []
        if let activeID = activeControlEndpointID,
           let cached = endpoints.first(where: { $0.id == activeID })
        {
            ordered.append(cached)
        }
        for ep in endpoints where !ordered.contains(where: { $0.address.host == ep.address.host }) {
            ordered.append(ep)
        }
        return ordered
    }

    private func buildDeviceControlTarget(for endpoint: ComputerEndpoint) -> DeviceControlTarget {
        let creds = resolvedControlCredentials()
        let relayConfig = RelayPreferences.configuration(forComputerID: computer.id, endpointID: endpoint.id)
        let trustedHostKey = PreferenceStore.shared.value(String.self, for: sshHostKeyPrefKey) ?? ""
        return DeviceControlTarget(
            host: endpoint.address.host,
            sshPort: 22,
            username: creds.username,
            password: creds.password,
            trustedHostKey: trustedHostKey,
            relayEnabled: relayConfig.isActiveConfiguration,
            relayPSKHex: relayConfig.isActiveConfiguration ? relayConfig.normalizedPSKHex : "",
            relayCtrlPort: Int32(relayConfig.effectiveControlPort)
        )
    }

    private func persistObservedHostKey(_ fingerprint: String) {
        let trimmed = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let existing = PreferenceStore.shared.value(String.self, for: sshHostKeyPrefKey) ?? ""
        if existing.isEmpty {
            PreferenceStore.shared.set(trimmed, for: sshHostKeyPrefKey)
        }
    }

    private func applyControlResult(_ result: DeviceControlResult, endpoint: ComputerEndpoint) {
        activeControlEndpointID = endpoint.id
        persistObservedHostKey(result.hostKeyFingerprint)
        controlTransport = result.transport
        controlRTTMillis = result.rttMillis
        controlError = nil
        hasLoadedControlStatus = true

        if !result.partial {
            if result.brightnessPct >= 0 {
                brightnessSupported = true
                if !isEditingBrightness {
                    brightnessSliderValue = Double(result.brightnessPct)
                }
            } else {
                brightnessSupported = false
            }
            if result.volumePct >= 0 && !isEditingVolume {
                volumeSliderValue = Double(result.volumePct)
            }
            volumeMuted = result.muted
            displayAsleep = result.displayAsleep
            if !result.caffeinateState.isEmpty {
                caffeinateState = result.caffeinateState
                caffeinateDetail = result.caffeinateDetail
            }
        } else {
            if result.brightnessPct >= 0 {
                brightnessSupported = true
                if !isEditingBrightness {
                    brightnessSliderValue = Double(result.brightnessPct)
                }
            }
            if result.volumePct >= 0 && !isEditingVolume {
                volumeSliderValue = Double(result.volumePct)
            }
            if !result.caffeinateState.isEmpty {
                caffeinateState = result.caffeinateState
                caffeinateDetail = result.caffeinateDetail
            }
        }
    }

    private func executeControlOperation(
        _ operation: @escaping @Sendable (DeviceControlTarget) async throws -> DeviceControlResult
    ) async throws -> (DeviceControlResult, ComputerEndpoint) {
        let candidates = candidateControlEndpoints()
        guard !candidates.isEmpty else {
            throw NSError(
                domain: "DeviceControl",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "No reachable Mac address configured.")]
            )
        }
        var lastError: Error?
        for endpoint in candidates {
            let target = buildDeviceControlTarget(for: endpoint)
            if !target.relayEnabled && (target.username.isEmpty || target.password.isEmpty) {
                lastError = NSError(
                    domain: "DeviceControl",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: String(
                            localized: "Add Mac login credentials or enable Anti-Loss Relay in Edit."
                        )
                    ]
                )
                continue
            }
            do {
                let res = try await operation(target)
                return (res, endpoint)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(
            domain: "DeviceControl",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: String(localized: "Unable to reach Mac.")]
        )
    }

    private func refreshControlStatus(silent: Bool) {
        controlStatusTask?.cancel()
        if !silent {
            isLoadingControl = true
            controlError = nil
        }
        controlStatusTask = Task { @MainActor in
            defer {
                if !silent {
                    isLoadingControl = false
                }
            }
            do {
                let (result, endpoint) = try await executeControlOperation { target in
                    try await Libsharing.deviceControlGetStatus(target)
                }
                guard !Task.isCancelled else { return }
                applyControlResult(result, endpoint: endpoint)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                if !silent {
                    controlError = error.localizedDescription
                }
            }
        }
    }

    private func scheduleBrightnessCommit(_ value: Int32) {
        brightnessDebounceTask?.cancel()
        brightnessDebounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            commitBrightness(value)
        }
    }

    private func commitBrightness(_ value: Int32) {
        Task { @MainActor in
            do {
                let (result, endpoint) = try await executeControlOperation { target in
                    try await Libsharing.deviceControlSetBrightness(target, value)
                }
                guard !Task.isCancelled else { return }
                applyControlResult(result, endpoint: endpoint)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                controlError = error.localizedDescription
            }
        }
    }

    private func scheduleVolumeCommit(_ value: Int32) {
        volumeDebounceTask?.cancel()
        volumeDebounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            commitVolume(value)
        }
    }

    private func commitVolume(_ value: Int32) {
        Task { @MainActor in
            do {
                let (result, endpoint) = try await executeControlOperation { target in
                    try await Libsharing.deviceControlSetVolume(target, value)
                }
                guard !Task.isCancelled else { return }
                applyControlResult(result, endpoint: endpoint)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                controlError = error.localizedDescription
            }
        }
    }

    private func toggleMute() {
        let nextMuted = !volumeMuted
        volumeMuted = nextMuted
        controlFeedbackTrigger &+= 1
        controlActionTask?.cancel()
        controlActionTask = Task { @MainActor in
            do {
                let (result, endpoint) = try await executeControlOperation { target in
                    try await Libsharing.deviceControlSetMuted(target, nextMuted)
                }
                guard !Task.isCancelled else { return }
                applyControlResult(result, endpoint: endpoint)
                volumeMuted = result.muted
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                volumeMuted = !nextMuted
                controlError = error.localizedDescription
            }
        }
    }

    private func toggleDisplayPower() {
        let nextOn = displayAsleep
        let previousAsleep = displayAsleep
        displayAsleep = !nextOn
        controlFeedbackTrigger &+= 1
        controlActionTask?.cancel()
        controlActionTask = Task { @MainActor in
            do {
                let (result, endpoint) = try await executeControlOperation { target in
                    try await Libsharing.deviceControlSetDisplayOn(target, nextOn)
                }
                guard !Task.isCancelled else { return }
                applyControlResult(result, endpoint: endpoint)
                displayAsleep = result.displayAsleep
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                displayAsleep = previousAsleep
                controlError = error.localizedDescription
            }
        }
    }

    private func toggleCaffeinate() {
        let enable = !isCaffeinated
        controlFeedbackTrigger &+= 1
        controlActionTask?.cancel()
        controlActionTask = Task { @MainActor in
            do {
                let (result, endpoint) = try await executeControlOperation { target in
                    try await Libsharing.deviceControlSetCaffeinate(target, enable)
                }
                guard !Task.isCancelled else { return }
                applyControlResult(result, endpoint: endpoint)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                controlError = error.localizedDescription
            }
        }
    }

    private func performRestart() {
        controlFeedbackTrigger &+= 1
        controlError = nil
        restartNotice = String(localized: "Restarting “\(computer.displayName)”…", table: "DeviceGallery")
        controlActionTask?.cancel()
        controlActionTask = Task { @MainActor in
            do {
                let (result, endpoint) = try await executeControlOperation { target in
                    try await Libsharing.deviceControlRestart(target)
                }
                guard !Task.isCancelled else { return }
                applyControlResult(result, endpoint: endpoint)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                restartNotice = nil
                controlError = error.localizedDescription
            }
        }
    }

    private func cleanupControlSessions() {
        controlStatusTask?.cancel()
        controlStatusTask = nil
        controlActionTask?.cancel()
        controlActionTask = nil
        brightnessDebounceTask?.cancel()
        brightnessDebounceTask = nil
        volumeDebounceTask?.cancel()
        volumeDebounceTask = nil
        let hosts = Set(endpoints.map(\.address.host))
        for host in hosts where !host.isEmpty {
            Libsharing.closeDeviceControlSessions(host)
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
    private var phoneDetents: Set<PresentationDetent> {
        guard !dynamicTypeSize.isAccessibilitySize else { return [.large] }
        let controlHeight: CGFloat = showsControlRow ? 68 : 0
        let transferHeight: CGFloat = onTransfer == nil ? 0 : 68
        if showsControlPanel {
            return [.height(630), .large]
        }
        if showsRoutePicker {
            guard endpoints.count <= 4 else { return [.large] }
            let estimated = 482 + CGFloat(endpoints.count) * 60 + controlHeight + transferHeight
            return estimated > 700 ? [.large] : [.height(estimated), .large]
        }
        let summaryHeight: CGFloat = endpoints.count == 1 ? 76 : 0
        let estimated = 392 + summaryHeight + controlHeight + transferHeight
        return estimated > 700 ? [.large] : [.height(estimated), .large]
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

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content.presentationDetents(detents)
        } else {
            content
        }
    }
}
#endif

private enum SheetSurfaceColor {
    static var groupedBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    static var secondaryGroupedBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    static var tertiaryGroupedBackground: Color {
        #if os(iOS)
        Color(uiColor: .tertiarySystemGroupedBackground)
        #else
        Color(nsColor: .controlColor)
        #endif
    }
}

private extension View {
    @ViewBuilder
    func sheetGlassSurface<S: InsettableShape>(in shape: S, interactive: Bool, opaque: Bool) -> some View {
        if opaque {
            background(SheetSurfaceColor.secondaryGroupedBackground, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.18), lineWidth: 1).allowsHitTesting(false))
        } else {
            glassEffect(.regular.interactive(interactive), in: shape)
        }
    }
}
