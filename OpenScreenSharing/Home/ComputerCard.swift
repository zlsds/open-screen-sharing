import ImageIO
import SwiftUI

struct ComputerCard: View {
    let name: String
    let detail: String?
    let device: DeviceAppearance
    var secondaryDetail: String? = nil
    var thumbnail: Data? = nil
    var availability: ComputerAvailability? = nil
    var latencyDisplay: LatencyDisplay? = nil
    var protocolBadge: String? = nil
    var linkBadge: String? = nil
    var groupBadge: String? = nil
    var isFavorite = false
    var isLiveSession = false
    var isResolving = false
    var isSelected = false

    static let aspectRatio: CGFloat = 16 / 10
    private static let cornerRadius: CGFloat = 18

    @ScaledMetric(relativeTo: .headline) private var dotSize: CGFloat = 12
    @State private var isHovered = false
    #if os(macOS)
    @Environment(\.isFocused) private var isFocused
    @Environment(\.controlActiveState) private var controlActiveState
    #endif

    private static var fill: Color {
        #if os(iOS)
        Color(uiColor: .quaternarySystemFill)
        #else
        Color(nsColor: .quaternarySystemFill)
        #endif
    }

    private var selectionFill: Color {
        #if os(macOS)
        guard isFocused, controlActiveState == .key else { return Color(nsColor: .unemphasizedSelectedContentBackgroundColor) }
        #endif
        return Color.accentColor.opacity(0.2)
    }

    private static var hoverShape: some Shape {
        RoundedRectangle(cornerRadius: cornerRadius).inset(by: -8)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .fill(Self.fill)
                .aspectRatio(Self.aspectRatio, contentMode: .fit)
                .overlay(alignment: .top) {
                    if let thumbnail {
                        ComputerThumbnail(data: thumbnail, device: device, dimmed: availability == .unavailable)
                    } else {
                        GeometryReader { proxy in
                            DeviceIcon(
                                device: device, size: CGSize(width: proxy.size.width * 0.7, height: proxy.size.height * 0.7),
                                dimmed: availability == .unavailable
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
                .overlay(alignment: .top) {
                    if thumbnail != nil {
                        LinearGradient(
                            colors: [Color.black.opacity(0.32), Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 44)
                        .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .top) {
                    if protocolBadge != nil || isLiveSession || isFavorite {
                        HStack(alignment: .top, spacing: 6) {
                            if let protocolBadge {
                                ProtocolBadge(text: protocolBadge)
                            }
                            Spacer(minLength: 4)
                            if isLiveSession || isFavorite {
                                HStack(spacing: 4) {
                                    if isLiveSession {
                                        LiveBadge()
                                    }
                                    if isFavorite {
                                        FavoriteBadge()
                                    }
                                }
                                .layoutPriority(1)
                            }
                        }
                        .padding(8)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: Self.cornerRadius)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius))
                .availabilityDot(availability, size: dotSize, inset: Self.cornerRadius * (1 - 1 / 2.squareRoot()))
            ComputerLabel(
                name: name,
                detail: detail,
                secondaryDetail: secondaryDetail,
                linkBadge: linkBadge,
                latencyDisplay: availability == .unavailable ? nil : latencyDisplay,
                groupBadge: groupBadge,
                isResolving: isResolving
            )
            .font(.headline)
        }
        .contentShape(Rectangle())
        .background {
            Self.hoverShape
                .fill(isSelected ? selectionFill : Self.fill)
                .opacity(isHovered || isSelected ? 1 : 0)
                .animation(.smoothCompat(duration: 0.2), value: isHovered)
        }
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

struct ComputerRow: View {
    let name: String
    let detail: String?
    let device: DeviceAppearance
    var secondaryDetail: String? = nil
    var thumbnail: Data? = nil
    var availability: ComputerAvailability? = nil
    var latencyDisplay: LatencyDisplay? = nil
    var protocolBadge: String? = nil
    var linkBadge: String? = nil
    var groupBadge: String? = nil
    var isFavorite = false
    var isLiveSession = false
    var isResolving = false

    @ScaledMetric(relativeTo: .body) private var thumbWidth: CGFloat = 52
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 36
    @ScaledMetric(relativeTo: .body) private var dotSize: CGFloat = 8

    private var thumbHeight: CGFloat {
        (thumbWidth / ComputerCard.aspectRatio).rounded()
    }

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let thumbnail {
                    ComputerThumbnail(data: thumbnail, device: device, dimmed: availability == .unavailable)
                        .frame(width: thumbWidth, height: thumbHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                        }
                } else {
                    DeviceIcon(device: device, size: CGSize(width: iconSize, height: iconSize), dimmed: availability == .unavailable)
                        .frame(width: thumbWidth, height: thumbHeight)
                }
            }
            .availabilityDot(availability, size: dotSize, inset: dotSize / 4)
            ComputerLabel(
                name: name,
                detail: detail,
                secondaryDetail: secondaryDetail,
                protocolBadge: protocolBadge,
                linkBadge: linkBadge,
                groupBadge: groupBadge,
                isFavorite: isFavorite,
                isLiveSession: isLiveSession,
                isResolving: isResolving
            )
            .font(.body)
            Spacer(minLength: 8)
            if availability != .unavailable, let latencyDisplay {
                LatencyBadge(display: latencyDisplay)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct LatencyBadge: View {
    let display: LatencyDisplay

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()

    private var color: Color {
        switch display {
        case let .measured(milliseconds, _, _, _, isPathUnverified):
            if isPathUnverified {
                return .secondary
            }
            if milliseconds < 40 {
                return .green
            } else if milliseconds < 120 {
                return .orange
            } else {
                return .red
            }
        case .expired, .unmeasured:
            return .secondary
        }
    }

    private var text: String {
        switch display {
        case let .measured(milliseconds, _, _, _, isPathUnverified):
            return isPathUnverified ? "~\(milliseconds) ms" : "\(milliseconds) ms"
        case .expired, .unmeasured:
            return "—"
        }
    }

    private var accessibilityText: String {
        switch display {
        case let .measured(milliseconds, sampledDate, sourceHost, isFastestSampled, isPathUnverified):
            var parts: [String] = []
            if isFastestSampled {
                parts.append("Fastest sampled service response \(milliseconds) milliseconds")
            } else {
                parts.append("Service response \(milliseconds) milliseconds")
            }
            if let sourceHost {
                parts.append("from \(sourceHost)")
            }
            if isPathUnverified {
                parts.append("path unverified")
            }
            parts.append("sampled at \(Self.timeFormatter.string(from: sampledDate))")
            return parts.joined(separator: ", ")
        case let .expired(sampledDate, sourceHost):
            if let sourceHost {
                return "Service response expired from \(sourceHost), last sampled at \(Self.timeFormatter.string(from: sampledDate))"
            }
            return "Service response expired, last sampled at \(Self.timeFormatter.string(from: sampledDate))"
        case .unmeasured:
            return "Service response unmeasured"
        }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 1) {
            if case .measured(_, _, _, true, _) = display {
                Text("Fastest sampled")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(verbatim: text)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityText))
        .help(Text(verbatim: accessibilityText))
    }
}

private struct ProtocolBadge: View {
    let text: String
    var truncatable = false

    var body: some View {
        Text(verbatim: text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .fixedSize(horizontal: !truncatable, vertical: true)
    }
}

private struct LiveBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color.green)
                .frame(width: 6, height: 6)
            Text("Live")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .fixedSize()
    }
}

private struct FavoriteBadge: View {
    var body: some View {
        Image(systemName: "star.fill")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.yellow)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .fixedSize()
            .accessibilityLabel(Text("Pinned"))
    }
}

private struct ComputerLabel: View {
    let name: String
    let detail: String?
    var secondaryDetail: String? = nil
    var protocolBadge: String? = nil
    var linkBadge: String? = nil
    var latencyDisplay: LatencyDisplay? = nil
    var groupBadge: String? = nil
    var isFavorite = false
    var isLiveSession = false
    var isResolving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isFavorite {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .fixedSize()
                        .accessibilityLabel(Text("Pinned"))
                }
                Text(name)
                    .font(.headline.weight(.semibold))
                    .lineLimit(2)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if isLiveSession {
                    LiveBadge()
                }
            }
            if isResolving || detail != nil || latencyDisplay != nil {
                HStack(alignment: .top, spacing: 8) {
                    if isResolving {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Resolving…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else if let detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if let latencyDisplay {
                        LatencyBadge(display: latencyDisplay)
                    }
                }
            }
            if let secondaryDetail, !isResolving {
                Text(secondaryDetail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if protocolBadge != nil || linkBadge != nil || groupBadge != nil {
                HStack(spacing: 5) {
                    if let protocolBadge {
                        Text(verbatim: protocolBadge)
                            .lineLimit(1)
                    }
                    if let linkBadge {
                        Text(verbatim: linkBadge)
                            .lineLimit(1)
                    }
                    if let groupBadge {
                        Text(verbatim: groupBadge)
                            .lineLimit(1)
                            .layoutPriority(-1)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }
}

private struct AvailabilityDot: ViewModifier {
    let availability: ComputerAvailability?
    let size: CGFloat
    let inset: CGFloat

    func body(content: Content) -> some View {
        let ring = size / 4
        content
            .mask {
                ZStack(alignment: .bottomTrailing) {
                    Rectangle().padding(-size)
                    Circle()
                        .frame(width: size + ring * 2, height: size + ring * 2)
                        .padding([.bottom, .trailing], inset - size / 2 - ring)
                        .opacity(availability == nil ? 0 : 1)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
            }
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(color)
                    .frame(width: size, height: size)
                    .padding([.bottom, .trailing], inset - size / 2)
                    .accessibilityLabel(availability == .available ? Text("Available") : Text("Not Available"))
                    .accessibilityHidden(availability == nil)
            }
    }

    private var color: Color {
        switch availability {
        case .available: .green
        case .unavailable: .gray
        case nil: .clear
        }
    }
}

private extension View {
    func availabilityDot(_ availability: ComputerAvailability?, size: CGFloat, inset: CGFloat) -> some View {
        modifier(AvailabilityDot(availability: availability, size: size, inset: inset))
    }
}

@MainActor
enum ThumbnailCache {
    private static let maxMemoryBytes = 48 * 1024 * 1024
    private static let maxEntries = 48
    private static let cache: NSCache<NSData, CGImage> = {
        let cache = NSCache<NSData, CGImage>()
        cache.totalCostLimit = maxMemoryBytes
        cache.countLimit = maxEntries
        return cache
    }()
    private(set) static var generation: UInt64 = 0

    static func image(for data: Data) -> CGImage? {
        cache.object(forKey: data as NSData)
    }

    static func insert(_ image: CGImage, for data: Data, generation capturedGeneration: UInt64) {
        guard capturedGeneration == generation else { return }
        let cost = max(1, image.bytesPerRow * image.height)
        cache.setObject(image, forKey: data as NSData, cost: cost)
    }

    static func clear() {
        generation &+= 1
        cache.removeAllObjects()
    }
}

private struct ComputerThumbnail: View {
    let data: Data
    let device: DeviceAppearance
    var dimmed = false

    @State private var decodedImage: CGImage?
    @State private var decodeFailed = false

    var body: some View {
        ZStack {
            Color.clear
            if let decodedImage {
                Image(decorative: decodedImage, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: decodedImage.height > decodedImage.width ? .fit : .fill)
                    .saturation(dimmed ? 0 : 1)
                    .opacity(dimmed ? 0.5 : 1)
            } else if decodeFailed {
                GeometryReader { proxy in
                    DeviceIcon(
                        device: device,
                        size: CGSize(width: proxy.size.width * 0.7, height: proxy.size.height * 0.7),
                        dimmed: dimmed
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: data) {
            if let cached = ThumbnailCache.image(for: data) {
                decodedImage = cached
                decodeFailed = false
                return
            }
            let generation = ThumbnailCache.generation
            decodedImage = nil
            decodeFailed = false
            let imageData = data
            let image = await Task.detached(priority: .userInitiated) {
                Self.decode(imageData)
            }.value
            guard !Task.isCancelled else { return }
            if let image {
                ThumbnailCache.insert(image, for: data, generation: generation)
                decodedImage = image
                decodeFailed = false
            } else {
                decodedImage = nil
                decodeFailed = true
            }
        }
        .accessibilityHidden(true)
    }

    nonisolated private static func decode(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }
}

extension Computer {
    var secondaryAddressDetail: String? {
        let addr = addressDescription
        guard normalizedAddressComparisonKey(displayName) != normalizedAddressComparisonKey(addr) else { return nil }
        return addr
    }

    var protocolBadge: String {
        switch remoteProtocol {
        case .rdp: "RDP"
        case .vnc: usesHighPerformance ? "Apple VNC" : "VNC"
        }
    }

    var linkBadge: String? {
        guard let kind = endpoints.first?.address.kind else { return nil }
        switch kind {
        case .tailscale: return "Tailscale"
        case .privateNetwork: return "LAN"
        case .publicNetwork: return "Remote"
        }
    }

    func lastConnectedText(in locale: Locale) -> String? {
        guard let lastConnected else { return nil }
        if #available(iOS 16, macOS 13, *) {
            let date = lastConnected.formatted(Date.RelativeFormatStyle(presentation: .named, locale: locale))
            return String(localized: LocalizedStringResource("Last connected \(date)", locale: locale))
        }
        let date = lastConnected.formatted(.relative(presentation: .named))
        return String(localized: "Last connected \(date)")
    }

    func detailText(in locale: Locale) -> String {
        guard let lastConnectedText = lastConnectedText(in: locale) else { return addressDescription }
        return "\(addressDescription) · \(lastConnectedText)"
    }
}

private nonisolated func normalizedAddressComparisonKey(_ value: String) -> String {
    var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    while trimmed.hasSuffix(".") {
        trimmed.removeLast()
    }
    return trimmed
}

extension NearbyComputer {
    var secondaryAddressDetail: String? {
        guard let addr = address?.description(defaultPort: remoteProtocol.defaultPort) else { return nil }
        guard normalizedAddressComparisonKey(name) != normalizedAddressComparisonKey(addr) else { return nil }
        return addr
    }
}
