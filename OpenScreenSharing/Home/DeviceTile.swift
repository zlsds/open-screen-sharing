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

    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        ZStack(alignment: .bottomTrailing) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 4) {
                    illustration.frame(maxWidth: .infinity, maxHeight: 160)
                    Text(name)
                        .font(.headline)
                        .lineLimit(size.isAccessibilitySize ? 3 : 1)
                        .minimumScaleFactor(0.85)
                        .truncationMode(.middle)
                        .padding(.trailing, quickConnect == nil ? 0 : 30)
                    metadata.padding(.trailing, quickConnect == nil ? 0 : 30)
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 15)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    if opaque {
                        shape.fill(.background)
                    } else {
                        shape.fill(.ultraThinMaterial)
                            .overlay(shape.fill(scheme == .dark ? .black.opacity(0.22) : .white.opacity(0.29)))
                            .overlay(shape.strokeBorder(.white.opacity(scheme == .dark ? 0.16 : 0.58), lineWidth: 0.8))
                            .shadow(color: .black.opacity(0.08), radius: 10, y: 5)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if pinned || live {
                        Image(systemName: live ? "display.and.arrow.down" : "star.fill")
                            .font(.caption.bold()).foregroundStyle(live ? Color.accentColor : .orange)
                            .padding(11).accessibilityLabel(live ? Text("Connected") : Text("Pinned"))
                    }
                }
                .contentShape(shape)
            }
            .buttonStyle(DevicePressStyle())
            if let quickConnect {
                Button(action: quickConnect) {
                    Image(systemName: "bolt.fill").font(.system(size: 13, weight: .semibold))
                        .frame(width: 29, height: 29)
                        .background(.regularMaterial, in: Circle())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .padding(.trailing, 2)
                .padding(.bottom, 12)
                .buttonStyle(DevicePressStyle())
                .accessibilityLabel(Text(verbatim: String(localized: "Quick Connect", table: "DeviceGallery") + " " + name))
            }
        }
    }

    @ViewBuilder private var illustration: some View {
        if let thumbnail {
            Color.clear.aspectRatio(1.5, contentMode: .fit)
                .overlay {
                    ComputerThumbnail(data: thumbnail, device: device, containerAspectRatio: 1.5, dimmed: availability == .unavailable)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
        } else {
            HardwarePortrait(device: device, dimmed: !live && availability == .unavailable)
        }
    }

    private var metadata: some View {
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
        .foregroundStyle(.primary.opacity(0.74))
        .minimumScaleFactor(0.8)
    }
}

private struct DevicePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduced && configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(reduced ? nil : .spring(duration: 0.25, bounce: 0.13), value: configuration.isPressed)
    }
}
