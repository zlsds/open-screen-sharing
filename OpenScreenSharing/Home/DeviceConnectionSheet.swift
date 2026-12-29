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

                if showsRoutePicker {
                    routePickerSection
                        .padding(.top, 16)
                } else if endpoints.count == 1, let primary = endpoints.first {
                    singleEndpointSummary(primary)
                        .padding(.top, 16)
                }

                if let onTransfer {
                    transferActionRow { onTransfer(selectedEndpoint) }
                        .padding(.top, 14)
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
        .presentationBackground {
            if usesOpaqueSurfaces {
                SheetSurfaceColor.groupedBackground
            } else {
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color(red: 0.12, green: 0.22, blue: 0.31), Color(white: 0.08)]
                        : [Color(red: 0.82, green: 0.92, blue: 0.98), Color(red: 0.96, green: 0.97, blue: 0.99), Color(red: 1, green: 0.96, blue: 0.91)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            }
        }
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
        .presentationDragIndicator(.visible)
        #elseif os(macOS)
        .frame(width: 440, height: macSheetHeight)
        #endif
        .accessibilityAction(.escape) { dismiss() }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button(action: onEdit) {
                    Label("Edit", systemImage: "pencil")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(SheetPressStyle())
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
                .buttonStyle(SheetPressStyle())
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

            GlassEffectContainer(spacing: 4) {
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
                        routeOptionRow(
                            isSelected: selectedEndpoint?.id == endpoint.id,
                            title: endpointKindTitle(for: endpoint.address.kind),
                            subtitle: endpoint.address.description(defaultPort: computer.remoteProtocol.defaultPort),
                            action: { selectEndpoint(endpoint.id) }
                        ) {
                            endpointIcon(for: endpoint.address.kind)
                        }
                    }
                }
            }
            .padding(5)
            .background {
                if usesOpaqueSurfaces {
                    trackShape
                        .fill(SheetSurfaceColor.secondaryGroupedBackground)
                        .overlay(trackShape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 1))
                } else {
                    trackShape
                        .fill(.ultraThinMaterial)
                        .overlay(
                            trackShape.strokeBorder(
                                Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.06),
                                lineWidth: 0.75
                            )
                        )
                }
            }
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
        return HStack(spacing: 12) {
            endpointIcon(for: endpoint.address.kind)
                .frame(width: 28, height: 28)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: endpointKindTitle(for: endpoint.address.kind))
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
        .buttonStyle(SheetPressStyle())
        .sheetGlassSurface(in: rowShape, interactive: true, opaque: usesOpaqueSurfaces)
    }

    // MARK: - Pinned Primary CTA

    private var primaryActionBar: some View {
        VStack(spacing: 0) {
            Button {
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
        let transferHeight: CGFloat = onTransfer == nil ? 0 : 68
        if showsRoutePicker {
            guard endpoints.count <= 4 else { return [.large] }
            let estimated = 482 + CGFloat(endpoints.count) * 60 + transferHeight
            return estimated > 700 ? [.large] : [.height(estimated), .large]
        }
        let summaryHeight: CGFloat = endpoints.count == 1 ? 76 : 0
        let estimated = 392 + summaryHeight + transferHeight
        return [.height(estimated), .large]
    }
    #elseif os(macOS)
    private var macMaxSheetHeight: CGFloat {
        let visibleHeight = NSScreen.main?.visibleFrame.height ?? 900
        return min(700, max(480, floor(visibleHeight * 0.78)))
    }

    private var estimatedMacSheetHeight: CGFloat {
        let transferHeight: CGFloat = onTransfer == nil ? 0 : 68
        let estimated: CGFloat
        if showsRoutePicker {
            estimated = 420 + CGFloat(endpoints.count) * 60 + transferHeight
        } else {
            let summaryHeight: CGFloat = endpoints.count == 1 ? 76 : 0
            estimated = 340 + summaryHeight + transferHeight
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

private struct SheetPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.97 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.14), value: configuration.isPressed)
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
