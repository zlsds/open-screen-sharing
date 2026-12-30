import SwiftUI

/// Two sibling buttons keep the quick action independent of the card's zoom.
struct DeviceTile: View {
    let name: String
    let device: DeviceAppearance
    let subtitle: String
    let availability: ComputerAvailability?
    let latency: LatencyDisplay?
    var thumbnail: Data?
    var pinned = false
    var live = false
    var resolving = false
    let open: () -> Void
    var quickConnect: (() -> Void)?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var size

    private var usesOpaqueSurfaces: Bool {
        reduceTransparency || colorSchemeContrast == .increased
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        ZStack(alignment: .bottomTrailing) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 4) {
                    DeviceTileIllustration(
                        thumbnail: thumbnail,
                        device: device,
                        dimmed: !live && availability == .unavailable,
                        thumbnailDimmed: availability == .unavailable
                    )
                    .frame(maxWidth: .infinity, maxHeight: 160)
                    Text(name)
                        .font(.headline)
                        .lineLimit(size.isAccessibilitySize ? 3 : 1)
                        .minimumScaleFactor(0.85)
                        .truncationMode(.middle)
                        .padding(.trailing, quickConnect == nil ? 0 : 36)
                    DeviceTileMetadata(
                        subtitle: subtitle,
                        availability: availability,
                        latency: latency,
                        live: live,
                        resolving: resolving
                    )
                    .padding(.trailing, quickConnect == nil ? 0 : 36)
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 15)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .topLeading) {
                    if pinned || live {
                        Image(systemName: live ? "display.and.arrow.down" : "star.fill")
                            .font(.caption.bold())
                            .foregroundStyle(live ? Color.accentColor : .orange)
                            .padding(11)
                            .accessibilityLabel(live ? Text("Connected") : Text("Pinned"))
                    }
                }
                .contentShape(shape)
                .tileGlassSurface(in: shape, opaque: usesOpaqueSurfaces)
            }
            .buttonStyle(.plain)

            if let quickConnect {
                Button(action: quickConnect) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .tileGlassSurface(in: Circle(), opaque: usesOpaqueSurfaces)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .padding(.trailing, 4)
                .padding(.bottom, 6)
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: String(localized: "Quick Connect", table: "DeviceGallery") + " " + name))
            }
        }
    }
}

private struct DeviceTileIllustration: View {
    let thumbnail: Data?
    let device: DeviceAppearance
    let dimmed: Bool
    let thumbnailDimmed: Bool

    var body: some View {
        if let thumbnail {
            Color.clear.aspectRatio(1.5, contentMode: .fit)
                .overlay {
                    ComputerThumbnail(data: thumbnail, device: device, containerAspectRatio: 1.5, dimmed: thumbnailDimmed)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
        } else {
            HardwarePortrait(device: device, dimmed: dimmed)
        }
    }
}

private struct DeviceTileMetadata: View {
    let subtitle: String
    let availability: ComputerAvailability?
    let latency: LatencyDisplay?
    let live: Bool
    let resolving: Bool

    var body: some View {
        HStack(spacing: 5) {
            if resolving {
                ProgressView().controlSize(.mini)
            } else if let availability {
                Circle().fill(live || availability == .available ? .green : .gray)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel(live || availability == .available ? Text("Available") : Text("Not Available"))
            }
            Text(subtitle).lineLimit(1).truncationMode(.tail)
            if let latency, case .measured = latency {
                Text("·").accessibilityHidden(true)
                Text(verbatim: LatencyBadgePresentation.make(for: latency).text)
                    .monospacedDigit().fixedSize().layoutPriority(1)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.primary.opacity(0.76))
        .minimumScaleFactor(0.8)
    }
}

private extension View {
    @ViewBuilder
    func tileGlassSurface<S: InsettableShape>(in shape: S, opaque: Bool) -> some View {
        if opaque {
            background(Self.opaqueTileFill, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 1).allowsHitTesting(false))
        } else {
            glassEffect(.regular.interactive(), in: shape)
        }
    }

    private static var opaqueTileFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }
}
