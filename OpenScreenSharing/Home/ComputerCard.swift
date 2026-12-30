import ImageIO
import SwiftUI

nonisolated enum ComputerCardLayout {
    static let defaultAspectRatio: CGFloat = 16.0 / 10.0
    static let cornerRadius: CGFloat = 14

    static func fittedImageSize(
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        in containerSize: CGSize
    ) -> CGSize {
        guard imageWidth > 0, imageHeight > 0, containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }
        let scale = min(containerSize.width / imageWidth, containerSize.height / imageHeight)
        return CGSize(width: imageWidth * scale, height: imageHeight * scale)
    }

    static func whitespaceRatio(
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        containerAspectRatio: CGFloat
    ) -> (horizontal: CGFloat, vertical: CGFloat, areaFraction: CGFloat) {
        guard imageWidth > 0, imageHeight > 0, containerAspectRatio > 0 else {
            return (0, 0, 0)
        }
        let containerSize = CGSize(width: containerAspectRatio, height: 1)
        let fitted = fittedImageSize(imageWidth: imageWidth, imageHeight: imageHeight, in: containerSize)
        let horizontal = max(0, (containerSize.width - fitted.width) / containerSize.width)
        let vertical = max(0, (containerSize.height - fitted.height) / containerSize.height)
        let areaFraction = max(0, 1 - (fitted.width * fitted.height) / (containerSize.width * containerSize.height))
        return (horizontal, vertical, areaFraction)
    }

    static func needsAmbientBackdrop(
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        containerAspectRatio: CGFloat
    ) -> Bool {
        let waste = whitespaceRatio(
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            containerAspectRatio: containerAspectRatio
        )
        return waste.areaFraction > 0.01
    }
}

nonisolated struct ComputersGridConfiguration: Equatable, Sendable {
    let columns: Int
    let cardWidth: CGFloat?
    let cardSpacing: CGFloat
    let rowSpacing: CGFloat
    let isCompactTwoColumn: Bool
}

nonisolated enum ComputersGridLayout {
    static let compactMinTwoColumnWidth: CGFloat = 360
    static let compactCardSpacing: CGFloat = 12
    static let compactRowSpacing: CGFloat = 16

    static let iPadMinCardWidth: CGFloat = 340
    static let iPadMaxColumns: Int = 3
    static let accessibilityIPadMinCardWidth: CGFloat = 480
    static let macOSMinCardWidth: CGFloat = 220
    static let accessibilityWideMinCardWidth: CGFloat = 280
    static let maxSingleCardWidth: CGFloat = 320
    static let wideCardSpacing: CGFloat = 16
    static let wideRowSpacing: CGFloat = 20

    static func resolve(
        availableContainerWidth: CGFloat,
        isCompactHorizontalSizeClass: Bool,
        isAccessibilityDynamicType: Bool,
        isMacOS: Bool,
        itemCount: Int,
        horizontalMargin: CGFloat
    ) -> ComputersGridConfiguration {
        if isCompactHorizontalSizeClass {
            let useSingleColumn = isAccessibilityDynamicType
                || (availableContainerWidth > 0 && availableContainerWidth < compactMinTwoColumnWidth)
            if useSingleColumn {
                return ComputersGridConfiguration(
                    columns: 1,
                    cardWidth: nil,
                    cardSpacing: compactCardSpacing,
                    rowSpacing: compactRowSpacing,
                    isCompactTwoColumn: false
                )
            }
            return ComputersGridConfiguration(
                columns: 2,
                cardWidth: nil,
                cardSpacing: compactCardSpacing,
                rowSpacing: compactRowSpacing,
                isCompactTwoColumn: true
            )
        }

        let contentWidth = max(0, availableContainerWidth - horizontalMargin * 2)
        if !isMacOS {
            let minCardWidth = isAccessibilityDynamicType ? accessibilityIPadMinCardWidth : iPadMinCardWidth
            guard contentWidth > 0 else {
                return ComputersGridConfiguration(
                    columns: 1,
                    cardWidth: nil,
                    cardSpacing: wideCardSpacing,
                    rowSpacing: wideRowSpacing,
                    isCompactTwoColumn: false
                )
            }
            let maxColumns = min(
                iPadMaxColumns,
                max(1, Int((contentWidth + wideCardSpacing) / (minCardWidth + wideCardSpacing)))
            )
            return ComputersGridConfiguration(
                columns: maxColumns,
                cardWidth: nil,
                cardSpacing: wideCardSpacing,
                rowSpacing: wideRowSpacing,
                isCompactTwoColumn: false
            )
        }

        let minCardWidth = isAccessibilityDynamicType ? max(macOSMinCardWidth, accessibilityWideMinCardWidth) : macOSMinCardWidth
        guard contentWidth > 0 else {
            return ComputersGridConfiguration(
                columns: 1,
                cardWidth: itemCount <= 1 ? maxSingleCardWidth : nil,
                cardSpacing: wideCardSpacing,
                rowSpacing: wideRowSpacing,
                isCompactTwoColumn: false
            )
        }

        let maxColumns = max(1, Int((contentWidth + wideCardSpacing) / (minCardWidth + wideCardSpacing)))
        let estimatedCardWidth = (contentWidth - wideCardSpacing * CGFloat(maxColumns - 1)) / CGFloat(maxColumns)
        let cappedCardWidth: CGFloat? = estimatedCardWidth > maxSingleCardWidth ? maxSingleCardWidth : nil
        return ComputersGridConfiguration(
            columns: maxColumns,
            cardWidth: cappedCardWidth,
            cardSpacing: wideCardSpacing,
            rowSpacing: wideRowSpacing,
            isCompactTwoColumn: false
        )
    }
}

nonisolated enum ComputerMetadataFormatter {
    static func joinedMetadata(_ parts: [String?]) -> String? {
        let nonEmpty = parts.compactMap { raw -> String? in
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
        guard !nonEmpty.isEmpty else { return nil }
        return nonEmpty.joined(separator: " · ")
    }

    static func cardLines(
        detail: String?,
        secondaryDetail: String?,
        linkBadge: String?,
        groupBadge: String?,
        isResolving: Bool
    ) -> (primary: String?, status: String?) {
        if isResolving {
            return (primary: nil, status: joinedMetadata([linkBadge, groupBadge]))
        }
        let cleanDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDetail = !(cleanDetail?.isEmpty ?? true)
        let cleanSecondary = secondaryDetail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSecondary = !(cleanSecondary?.isEmpty ?? true)

        if hasDetail, hasSecondary {
            return (
                primary: joinedMetadata([cleanDetail, linkBadge, groupBadge]),
                status: cleanSecondary
            )
        } else if hasDetail {
            return (primary: nil, status: joinedMetadata([cleanDetail, linkBadge, groupBadge]))
        } else if hasSecondary {
            return (primary: nil, status: joinedMetadata([cleanSecondary, linkBadge, groupBadge]))
        } else {
            return (primary: nil, status: joinedMetadata([linkBadge, groupBadge]))
        }
    }
}

nonisolated enum LatencyBadgeTone: Equatable, Sendable {
    case good
    case fair
    case poor
    case secondary
}

nonisolated struct LatencyBadgePresentation: Equatable, Sendable {
    let text: String
    let tone: LatencyBadgeTone
    let showsFastestSampledLabel: Bool

    static func make(for display: LatencyDisplay) -> LatencyBadgePresentation {
        switch display {
        case let .measured(milliseconds, _, _, isFastestSampled, isPathUnverified):
            let tone: LatencyBadgeTone
            if isPathUnverified {
                tone = .secondary
            } else if milliseconds < 40 {
                tone = .good
            } else if milliseconds < 120 {
                tone = .fair
            } else {
                tone = .poor
            }
            return LatencyBadgePresentation(
                text: isPathUnverified ? "~\(milliseconds) ms" : "\(milliseconds) ms",
                tone: tone,
                showsFastestSampledLabel: isFastestSampled
            )
        case .expired, .unmeasured:
            return LatencyBadgePresentation(
                text: "—",
                tone: .secondary,
                showsFastestSampledLabel: false
            )
        }
    }
}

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
    var isCompact = false

    static let aspectRatio: CGFloat = ComputerCardLayout.defaultAspectRatio
    private static let cornerRadius: CGFloat = ComputerCardLayout.cornerRadius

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
        VStack(alignment: .leading, spacing: isCompact ? 6 : 8) {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .fill(Self.fill)
                .aspectRatio(Self.aspectRatio, contentMode: .fit)
                .overlay {
                    if let thumbnail {
                        ComputerThumbnail(
                            data: thumbnail,
                            device: device,
                            containerAspectRatio: Self.aspectRatio,
                            dimmed: availability == .unavailable
                        )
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
                        .frame(height: isCompact ? 36 : 44)
                        .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .top) {
                    if protocolBadge != nil || isLiveSession || isFavorite {
                        HStack(alignment: .top, spacing: isCompact ? 4 : 6) {
                            if let protocolBadge {
                                ProtocolBadge(text: protocolBadge, truncatable: isCompact)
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
                        .padding(isCompact ? 6 : 8)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
                .availabilityDot(availability, size: min(dotSize, isCompact ? 12 : 16), inset: Self.cornerRadius * (1 - 1 / 2.squareRoot()))
            ComputerLabel(
                name: name,
                detail: detail,
                secondaryDetail: secondaryDetail,
                linkBadge: linkBadge,
                latencyDisplay: availability == .unavailable ? nil : latencyDisplay,
                groupBadge: groupBadge,
                isResolving: isResolving,
                usesCardLayout: true,
                isCompact: isCompact
            )
            .font(isCompact ? .subheadline : .headline)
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
                    ComputerThumbnail(
                        data: thumbnail,
                        device: device,
                        containerAspectRatio: ComputerCard.aspectRatio,
                        dimmed: availability == .unavailable
                    )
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
    var inline = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()

    private var presentation: LatencyBadgePresentation {
        LatencyBadgePresentation.make(for: display)
    }

    private var color: Color {
        switch presentation.tone {
        case .good: .green
        case .fair: .orange
        case .poor: .red
        case .secondary: .secondary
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
        Group {
            if inline {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        if presentation.showsFastestSampledLabel {
                            Text("Fastest sampled")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(verbatim: presentation.text)
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(color)
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if presentation.showsFastestSampledLabel {
                            Text("Fastest sampled")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Text(verbatim: presentation.text)
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(color)
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                VStack(alignment: .trailing, spacing: 1) {
                    if presentation.showsFastestSampledLabel {
                        Text("Fastest sampled")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(verbatim: presentation.text)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(color)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityText))
        .help(Text(verbatim: accessibilityText))
    }
}

private struct ProtocolBadge: View {
    let text: String
    var truncatable = false

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Text(verbatim: text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.primary.opacity(0.84))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .badgePillSurface(tint: nil, opaque: reduceTransparency)
            .fixedSize(horizontal: !truncatable, vertical: true)
    }
}

private struct LiveBadge: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color.green)
                .frame(width: 6, height: 6)
            Text("Live")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .badgePillSurface(tint: .green.opacity(0.24), opaque: reduceTransparency)
        .fixedSize()
    }
}

private struct FavoriteBadge: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Image(systemName: "star.fill")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .badgePillSurface(tint: .orange.opacity(0.20), opaque: reduceTransparency)
            .fixedSize()
            .accessibilityLabel(Text("Pinned"))
    }
}

private extension View {
    @ViewBuilder
    func badgePillSurface(tint: Color?, opaque: Bool) -> some View {
        if opaque {
            background(tint ?? Self.opaqueBadgeFill, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75))
        } else if let tint {
            glassEffect(.regular.tint(tint), in: Capsule())
        } else {
            glassEffect(.regular, in: Capsule())
        }
    }

    private static var opaqueBadgeFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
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
    var usesCardLayout = false
    var isCompact = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: usesCardLayout ? (isCompact ? 2 : 3) : 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isFavorite {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .fixedSize()
                        .accessibilityLabel(Text("Pinned"))
                }
                Text(name)
                    .font((usesCardLayout && isCompact ? Font.subheadline : Font.headline).weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : (usesCardLayout && isCompact ? 1 : 2))
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if isLiveSession {
                    LiveBadge()
                }
            }
            if usesCardLayout {
                cardMetadataBody
            } else {
                rowMetadataBody
            }
        }
    }

    @ViewBuilder
    private var cardMetadataBody: some View {
        let lines = ComputerMetadataFormatter.cardLines(
            detail: detail,
            secondaryDetail: secondaryDetail,
            linkBadge: linkBadge,
            groupBadge: groupBadge,
            isResolving: isResolving
        )
        if let primary = lines.primary {
            Text(verbatim: primary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.middle)
        }
        if isResolving || lines.status != nil || latencyDisplay != nil {
            cardStatusAndLatencyRow(status: lines.status)
        }
    }

    @ViewBuilder
    private func cardStatusText(status: String?, fixedHorizontal: Bool) -> some View {
        if isResolving {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text(verbatim: status.map { "\(String(localized: "Resolving…")) · \($0)" } ?? String(localized: "Resolving…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .fixedSize(horizontal: fixedHorizontal, vertical: false)
            }
        } else if let status {
            Text(verbatim: status)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .fixedSize(horizontal: fixedHorizontal, vertical: false)
        }
    }

    @ViewBuilder
    private func cardStatusAndLatencyRow(status: String?) -> some View {
        let hasStatus = isResolving || status != nil
        if let latencyDisplay {
            cardLatencyJoinedRow(status: status, hasStatus: hasStatus, latencyDisplay: latencyDisplay)
        } else if hasStatus {
            cardStatusText(status: status, fixedHorizontal: false)
        }
    }

    @ViewBuilder
    private func cardLatencyJoinedRow(status: String?, hasStatus: Bool, latencyDisplay: LatencyDisplay) -> some View {
        if !hasStatus {
            LatencyBadge(display: latencyDisplay, inline: true)
        } else if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                cardStatusText(status: status, fixedHorizontal: false)
                LatencyBadge(display: latencyDisplay, inline: true)
            }
        } else {
            cardAdaptiveStatusAndLatency(status: status, latencyDisplay: latencyDisplay)
        }
    }

    @ViewBuilder
    private func cardAdaptiveStatusAndLatency(status: String?, latencyDisplay: LatencyDisplay) -> some View {
        #if os(iOS)
        if #available(iOS 16, *) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    cardStatusText(status: status, fixedHorizontal: true)
                    Spacer(minLength: 4)
                    LatencyBadge(display: latencyDisplay, inline: true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    cardStatusText(status: status, fixedHorizontal: false)
                    LatencyBadge(display: latencyDisplay, inline: true)
                }
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                cardStatusText(status: status, fixedHorizontal: false)
                Spacer(minLength: 4)
                LatencyBadge(display: latencyDisplay, inline: true)
                    .layoutPriority(1)
            }
        }
        #else
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                cardStatusText(status: status, fixedHorizontal: true)
                Spacer(minLength: 4)
                LatencyBadge(display: latencyDisplay, inline: true)
            }
            VStack(alignment: .leading, spacing: 2) {
                cardStatusText(status: status, fixedHorizontal: false)
                LatencyBadge(display: latencyDisplay, inline: true)
            }
        }
        #endif
    }

    @ViewBuilder
    private var rowMetadataBody: some View {
        if isResolving || detail != nil || latencyDisplay != nil {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if isResolving {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Resolving…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    }
                } else if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                }
                Spacer(minLength: 0)
                if let latencyDisplay {
                    LatencyBadge(display: latencyDisplay, inline: true)
                }
            }
        }
        if let secondaryDetail, !isResolving {
            Text(secondaryDetail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
        }
        if let metadata = ComputerMetadataFormatter.joinedMetadata([protocolBadge, linkBadge, groupBadge]) {
            Text(verbatim: metadata)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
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
        let key = data as NSData
        let cost = max(1, image.bytesPerRow * image.height)
        cache.setObject(image, forKey: key, cost: cost)
    }

    static func clear() {
        generation &+= 1
        cache.removeAllObjects()
    }
}

struct ComputerThumbnail: View {
    let data: Data
    let device: DeviceAppearance
    let containerAspectRatio: CGFloat
    var dimmed = false

    @State private var decodedImage: CGImage?
    @State private var decodeFailed = false

    var body: some View {
        ZStack {
            Color.clear
            if let decodedImage {
                let showBackdrop = ComputerCardLayout.needsAmbientBackdrop(
                    imageWidth: CGFloat(decodedImage.width),
                    imageHeight: CGFloat(decodedImage.height),
                    containerAspectRatio: containerAspectRatio
                )
                Color.clear
                    .overlay {
                        if showBackdrop {
                            Image(decorative: decodedImage, scale: 1)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .blur(radius: 22)
                                .saturation(dimmed ? 0 : 0.9)
                                .opacity(dimmed ? 0.18 : 0.35)
                                .allowsHitTesting(false)
                        }
                    }
                    .clipped()
                    .overlay {
                        Image(decorative: decodedImage, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .saturation(dimmed ? 0 : 1)
                            .opacity(dimmed ? 0.5 : 1)
                    }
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

extension ComputerEndpoint {
    var displayAddressKind: AddressKind {
        let baseKind = address.kind
        if baseKind == .tailscale {
            return .tailscale
        }
        let isAmbiguous = address.isSingleLabelHostname || AddressPathClassifier.isAmbiguousHost(address.host)
        if isAmbiguous {
            if VerifiedRouteRegistry.shared.entry(for: address, on: NetworkPathMonitor.shared.currentPath)?.viaProxyTunnel == true {
                return .tailscale
            }
            if address.isSingleLabelHostname, networkConfiguration.quality == .internet {
                return .tailscale
            }
        }
        return baseKind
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

    @MainActor
    var linkBadge: String? {
        guard let kind = endpoints.first?.displayAddressKind else { return nil }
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
