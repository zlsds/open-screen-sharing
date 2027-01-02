import Perception
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct DebugInfoView: View {
    let controller: SessionController
    var externalExpanded: Binding<Bool>? = nil
    var managesVisibility = true
    var showsCompactPill = true
    var usesCardChrome = true
    var maxWidth: CGFloat? = nil
    var maxHeight: CGFloat? = nil
    var onHeaderDrag: ((CGSize, Bool) -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var localExpanded = false
    @State private var bodyContentHeight: CGFloat = 0
    private let settings = AppSettings.shared

    private var isExpanded: Bool {
        get { externalExpanded?.wrappedValue ?? localExpanded }
        nonmutating set {
            if let externalExpanded {
                externalExpanded.wrappedValue = newValue
            } else {
                localExpanded = newValue
            }
        }
    }

    private static let dropWarning = 1.0
    private static let latencyWarning = 100.0
    private static let latencySevere = 200.0
    private static let remoteWarning = 50.0
    private static let remoteSevere = 100.0
    private static let networkWarning = 25.0
    private static let networkSevere = 50.0
    private static let deviceWarning = 2000.0 / 60
    private static let deviceSevere = DebugInfoMonitor.stutter * 1000
    private static let lossWarning = 0.01
    private static let lossSevere = 0.05
    private static let stutterSevere = 10.0

    private static let deviceName: String = {
        #if os(iOS)
        switch UIDevice.current.userInterfaceIdiom {
        case .pad: "This iPad"
        case .phone: "This iPhone"
        default: "This Device"
        }
        #else
        "This Mac"
        #endif
    }()

    private var compactPillFontSize: CGFloat { horizontalSizeClass == .compact ? 11 : 12 }

    private var cardWidth: CGFloat {
        let preferred = horizontalSizeClass == .compact
            ? DiagnosticPanelLayout.defaultPanelWidthCompact
            : DiagnosticPanelLayout.defaultPanelWidthLandscape
        if let maxWidth, maxWidth > 0 {
            return min(preferred, maxWidth)
        }
        return preferred
    }

    private static let compactSummaryMinWidthCompact: CGFloat = {
        #if os(iOS)
        let font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        #else
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        #endif
        return ceil(("120 · ~999 ms" as NSString).size(withAttributes: [.font: font]).width)
    }()

    private static let compactSummaryMinWidthRegular: CGFloat = {
        #if os(iOS)
        let font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        #else
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        #endif
        return ceil(("120 · ~999 ms" as NSString).size(withAttributes: [.font: font]).width)
    }()

    private var compactSummaryMinWidth: CGFloat {
        horizontalSizeClass == .compact ? Self.compactSummaryMinWidthCompact : Self.compactSummaryMinWidthRegular
    }

    nonisolated static func estimatedLatency(from figures: DebugInfoMonitor.Figures?) -> Double? {
        guard let network = figures?.networkMilliseconds,
              let remote = figures?.remoteMilliseconds,
              let device = figures?.deviceMilliseconds
        else { return nil }
        return remote + network + device
    }

    static func compactTitlebarSummary(
        figures: DebugInfoMonitor.Figures?,
        realtimeFPS: Double? = nil,
        realtimeDelayMilliseconds: Double? = nil
    ) -> String {
        let resolvedFPS = PresentedFPSWindow.formattedIntegerFPS(realtimeFPS).map(Double.init)
        let fpsText = resolvedFPS.map { String(format: "%.0f fps", $0) } ?? "—"
        let resolvedDelay = realtimeDelayMilliseconds
        let latencyText = resolvedDelay.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }.map {
            $0 < 1.0 ? "~<1 ms" : String(format: "~%.0f ms", $0)
        } ?? "—"
        return "\(fpsText) · \(latencyText)"
    }

    static func activeStallText(from figures: DebugInfoMonitor.Figures?) -> String {
        BottomHUDFormatter.format(figures: figures).detailStallText
    }

    private var closeButtonSize: CGFloat {
        #if os(iOS)
        30
        #else
        24
        #endif
    }

    private var closeHitTarget: CGFloat {
        #if os(iOS)
        44
        #else
        26
        #endif
    }

    private var contentInset: CGFloat {
        usesCardChrome ? 12 : 14
    }

    private var chromeHeightAllowance: CGFloat {
        #if os(iOS)
        usesCardChrome ? 116 : 120
        #else
        100
        #endif
    }

    private var resolvedScrollMaxHeight: CGFloat? {
        if let maxHeight, maxHeight > 0 {
            return max(96, maxHeight - chromeHeightAllowance)
        }
        if !usesCardChrome {
            #if os(iOS)
            let totalCap: CGFloat = verticalSizeClass == .compact
                ? DiagnosticPanelLayout.defaultPopoverCompactHeight
                : DiagnosticPanelLayout.defaultPopoverMaxHeight
            #else
            let totalCap: CGFloat = DiagnosticPanelLayout.defaultPopoverMaxHeight
            #endif
            return max(96, totalCap - chromeHeightAllowance)
        }
        return nil
    }

    var body: some View {
        WithPerceptionTracking {
            ZStack(alignment: .topTrailing) {
                if isExpanded {
                    let monitor = controller.debugInfo
                    let figures = monitor.figures
                    let network = figures?.networkMilliseconds
                    let remote = figures?.remoteMilliseconds
                    let device = figures?.deviceMilliseconds
                    let latency = Self.estimatedLatency(from: figures)
                    let liveDelay = controller.realtimeHUDDelayMilliseconds ?? latency
                    let stutters = monitor.stutters
                    let statusColor = healthColor(figures: figures, latency: liveDelay, stutters: stutters)
                    expandedCard(
                        monitor: monitor,
                        figures: figures,
                        network: network,
                        remote: remote,
                        device: device,
                        latency: latency,
                        stutters: stutters,
                        statusColor: statusColor
                    )
                } else if showsCompactPill {
                    let monitor = controller.debugInfo
                    compactPill(figures: monitor.figures, stutters: monitor.stutters)
                }
            }
            .onGeometryChangeCompat(for: CGSize.self, of: { $0.size }) { size in
                let previous = controller.debugOverlaySize
                if abs(previous.width - size.width) > 1 || abs(previous.height - size.height) > 1 {
                    controller.debugOverlaySize = size
                }
            }
            .onAppear {
                if managesVisibility {
                    controller.setDebugOverlayVisible(true)
                }
            }
            .onDisappear {
                if managesVisibility {
                    controller.setDebugOverlayVisible(false)
                }
                controller.debugOverlaySize = .zero
            }
        }
    }

    private func compactPill(figures: DebugInfoMonitor.Figures?, stutters: Int) -> some View {
        let realtimeFPS = controller.realtimeHUDFPS
        let realtimeDelay = controller.realtimeHUDDelayMilliseconds
        let display = BottomHUDFormatter.format(
            figures: figures,
            realtimeFPS: realtimeFPS,
            realtimeDelayMilliseconds: realtimeDelay
        )
        let resolvedDelay = realtimeDelay
        let compactDotColor = healthColor(
            figures: figures,
            latency: resolvedDelay,
            stutters: stutters,
            hasRecentUpdates: display.hasRecentFrameUpdates
        )
        let fpsColor: Color = (PresentedFPSWindow.formattedIntegerFPS(realtimeFPS) ?? 0) > 0 && display.hasRecentFrameUpdates
            ? .primary : .secondary
        let delayColor: Color = {
            guard let resolvedDelay, resolvedDelay.isFinite, resolvedDelay >= 0, display.hasRecentFrameUpdates else {
                return .secondary
            }
            return Self.semanticValueColor(resolvedDelay, warning: Self.latencyWarning, severe: Self.latencySevere)
        }()
        let summary = display.accessibilitySummary
        let pillShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return HStack(spacing: 4) {
            Button {
                withAnimation(.smoothCompat(duration: 0.2)) {
                    isExpanded = true
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(compactDotColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("FPS")
                            .font(.system(size: max(9, compactPillFontSize - 2), weight: .regular))
                            .foregroundStyle(.secondary)
                        Text(verbatim: display.fpsText)
                            .font(.system(size: compactPillFontSize, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(fpsColor)
                    }
                    .frame(minWidth: 32, alignment: .leading)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Delay")
                            .font(.system(size: max(9, compactPillFontSize - 2), weight: .regular))
                            .foregroundStyle(.secondary)
                        Text(verbatim: display.latencyText)
                            .font(.system(size: compactPillFontSize, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(delayColor)
                    }
                    .frame(minWidth: 56, alignment: .leading)
                    Image(systemName: "chevron.down")
                        .font(.system(size: max(9, compactPillFontSize - 2), weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .padding(.vertical, 6)
                .frame(minWidth: compactSummaryMinWidth, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Expand Debug Panel"))
            .accessibilityValue(Text(verbatim: summary))

            Button {
                settings.showsDebugInfo = false
                if externalExpanded != nil {
                    isExpanded = false
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: max(10, compactPillFontSize - 1), weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: closeButtonSize, height: closeButtonSize)
                    .background(Color.white.opacity(0.08), in: Circle())
                    .frame(width: closeHitTarget, height: closeHitTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 2)
            .accessibilityLabel(Text("Hide Debug Panel"))
        }
        .environment(\.colorScheme, .dark)
        .background {
            if reduceTransparency {
                pillShape.fill(Color(white: 0.09))
            } else {
                ZStack {
                    pillShape.fill(.ultraThinMaterial)
                    pillShape.fill(Color(white: 0.09).opacity(0.88))
                }
            }
        }
        .clipShape(pillShape)
        .overlay {
            pillShape
                .strokeBorder(Color.white.opacity(reduceTransparency ? 0.18 : 0.12), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
    }

    private func expandedCard(
        monitor: DebugInfoMonitor,
        figures: DebugInfoMonitor.Figures?,
        network: Double?,
        remote: Double?,
        device: Double?,
        latency: Double?,
        stutters: Int,
        statusColor: Color
    ) -> some View {
        let dialect = controller.info.dialect
        let isVideo = controller.isVideo
        let diagnosticsOn = settings.collectDiagnostics
        let hudDisplay = BottomHUDFormatter.format(
            figures: figures,
            realtimeFPS: controller.realtimeHUDFPS,
            realtimeDelayMilliseconds: controller.realtimeHUDDelayMilliseconds
        )
        let protocolLabel = dialect == .rdp ? "RDP" : isVideo ? "Apple VNC" : "VNC"
        let codecLabel = isVideo ? controller.info.videoCodec : figures?.encoding
        let stallColor = semanticStallColor(hudDisplay.stallState)

        let roundedFPS = PresentedFPSWindow.formattedIntegerFPS(controller.realtimeHUDFPS)
            ?? figures?.shownPerSecond.map { Int($0.rounded()) }
        let fpsText = roundedFPS.map(String.init) ?? "—"
        let hasRecentUpdates = figures?.hasRecentFrameUpdates ?? hudDisplay.hasRecentFrameUpdates
        let fpsColor: Color = {
            guard let roundedFPS, hasRecentUpdates else { return .secondary }
            if dropsFrames(figures) { return .orange }
            return roundedFPS > 0 ? .green : .secondary
        }()

        let validDelay = (controller.realtimeHUDDelayMilliseconds ?? latency)
            .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let delayText = validDelay.map(Self.milliseconds) ?? "—"
        let delayColor = Self.semanticValueColor(
            validDelay,
            warning: Self.latencyWarning,
            severe: Self.latencySevere
        )

        let bitrateText = figures?.bitsPerSecond.map(Self.bitrate) ?? "—"
        let bitrateColor: Color = figures?.bitsPerSecond != nil ? .primary : .secondary

        let stutterColor = Self.semanticValueColor(
            Double(stutters),
            warning: 1,
            severe: Self.stutterSevere
        )
        let maxStallValue = hudDisplay.stallText == "--" ? "—" : hudDisplay.stallText

        var pipelineRows: [MetricRow] = [
            MetricRow(
                id: "remote",
                label: String(localized: "Remote"),
                value: remote.map(Self.milliseconds),
                color: Self.semanticValueColor(remote, warning: Self.remoteWarning, severe: Self.remoteSevere)
            ),
            MetricRow(
                id: "device",
                label: Self.deviceName,
                value: device.map(Self.milliseconds),
                color: Self.semanticValueColor(device, warning: Self.deviceWarning, severe: Self.deviceSevere)
            ),
            MetricRow(
                id: "network",
                label: String(localized: "Network (RTT/2)"),
                value: network.map(Self.milliseconds),
                color: Self.semanticValueColor(network, warning: Self.networkWarning, severe: Self.networkSevere)
            )
        ]
        if figures?.lossy == true {
            pipelineRows.append(
                MetricRow(
                    id: "loss",
                    label: String(localized: "Packet Loss"),
                    value: figures?.loss.map { String(format: "%.1f%%", $0 * 100) },
                    color: Self.semanticValueColor(figures?.loss, warning: Self.lossWarning, severe: Self.lossSevere)
                )
            )
        }
        if let figures, figures.relayActive || figures.relayFECRecovered > 0 || figures.relayRTXRecovered > 0 {
            let relayValue: String
            if figures.relayFECRecovered > 0 || figures.relayRTXRecovered > 0 {
                relayValue = "FEC \(figures.relayFECRecovered) · RTX \(figures.relayRTXRecovered)"
            } else {
                relayValue = String(localized: "Active")
            }
            pipelineRows.append(
                MetricRow(
                    id: "relay",
                    label: String(localized: "Anti-Loss Relay"),
                    value: relayValue,
                    color: figures.relayActive ? .green : .secondary
                )
            )
        }
        pipelineRows.append(
            MetricRow(
                id: "cadence",
                label: String(localized: "Cadence Hit"),
                value: figures?.hasRecentFrameUpdates == true
                    ? String(format: "%.0f%%", figures?.cadenceHitPercent ?? 0)
                    : nil
            )
        )
        pipelineRows.append(
            MetricRow(
                id: "judder",
                label: String(localized: "Judder"),
                value: figures?.hasRecentFrameUpdates == true
                    ? "\(figures?.judderCount ?? 0)"
                    : nil,
                color: (figures?.judderCount ?? 0) > 0 ? .orange : .primary
            )
        )

        var streamRows: [MetricRow] = [
            MetricRow(
                id: "codec",
                label: String(localized: "Codec"),
                value: codecLabel
            ),
            MetricRow(
                id: "resolution",
                label: String(localized: "Resolution"),
                value: imageSize
            ),
            MetricRow(
                id: "audio",
                label: String(localized: "Audio"),
                value: controller.receivesAudio ? String(localized: "On") : String(localized: "Off"),
                color: controller.receivesAudio ? .primary : .secondary
            )
        ]
        if controller.route.remoteProtocol == .rdp {
            streamRows.append(
                MetricRow(
                    id: "sendAudio",
                    label: String(localized: "Send Audio"),
                    value: controller.sendsAudio ? String(localized: "On") : String(localized: "Off"),
                    color: controller.sendsAudio ? .primary : .secondary
                )
            )
        }
        streamRows.append(
            MetricRow(
                id: "clipboard",
                label: String(localized: "Clipboard"),
                value: controller.clipboardSharing ? String(localized: "On") : String(localized: "Off"),
                color: controller.clipboardSharing ? .primary : .secondary
            )
        )
        streamRows.append(
            MetricRow(
                id: "input",
                label: String(localized: "Input"),
                value: inputModeLabel
            )
        )

        let bodyGroups = VStack(alignment: .leading, spacing: 10) {
            // Hero 3-KPI telemetry strip
            HStack(spacing: 6) {
                kpiCard(
                    value: fpsText,
                    caption: String(localized: "FPS"),
                    fontSize: 19,
                    valueColor: fpsColor
                )
                kpiCard(
                    value: delayText,
                    caption: String(localized: "Delay"),
                    fontSize: 19,
                    valueColor: delayColor
                )
                .help(String(localized: "Frame delay estimate, not input RTT"))
                .accessibilityHint(Text("Frame delay estimate, not input RTT"))
                kpiCard(
                    value: bitrateText,
                    caption: String(localized: "Bitrate"),
                    fontSize: 16,
                    valueColor: bitrateColor
                )
            }

            // Stutter & frame cadence timeline card
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Text("Stutters:")
                            .foregroundStyle(.secondary)
                        Text(verbatim: "\(stutters)")
                            .fontWeight(.semibold)
                            .monospacedDigit()
                            .foregroundStyle(stutterColor)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        Text("Max Stall:")
                            .foregroundStyle(.secondary)
                        Text(verbatim: maxStallValue)
                            .fontWeight(.semibold)
                            .monospacedDigit()
                            .foregroundStyle(stallColor)
                    }
                    .lineLimit(1)
                    .help(String(localized: "Peak extra gap during active updates"))
                }
                .font(.system(size: 11, weight: .medium))

                StutterTimeline(monitor: monitor)
                    .frame(height: 36)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(
                Color.white.opacity(0.05),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }

            metricSection(title: "Pipeline", rows: pipelineRows)
            metricSection(title: "Stream", rows: streamRows)
        }
        .accessibilityElement(children: .contain)

        let buttonInset = max(0, (closeHitTarget - closeButtonSize) / 2)
        let headerTopPadding = max(0, contentInset - buttonInset)
        let headerTrailingPadding = max(0, contentInset - buttonInset)
        let headerBottomSpacing = max(2, 10 - buttonInset)

        let cardShape = RoundedRectangle(cornerRadius: 20, style: .continuous)

        let cardContent = VStack(spacing: 0) {
            // Header row
            HStack(spacing: 6) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text("Diagnostics")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(verbatim: protocolLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.78))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.white.opacity(0.09), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                                .allowsHitTesting(false)
                        }
                }
                .modifier(DiagnosticHeaderDragModifier(onDrag: onHeaderDrag))

                Spacer(minLength: 4)

                Button {
                    withAnimation(.smoothCompat(duration: 0.2)) {
                        isExpanded = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.82))
                        .frame(width: closeButtonSize, height: closeButtonSize)
                        .background(Color.white.opacity(0.09), in: Circle())
                        .overlay {
                            Circle()
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                                .allowsHitTesting(false)
                        }
                        .frame(width: closeHitTarget, height: closeHitTarget)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Collapse Debug Panel"))
            }
            .padding(.leading, contentInset)
            .padding(.trailing, headerTrailingPadding)
            .padding(.top, headerTopPadding)
            .padding(.bottom, headerBottomSpacing)

            // Bounded scroll body (always scrollable in constrained or popover modes)
            Group {
                if let scrollMaxHeight = resolvedScrollMaxHeight {
                    let needsScroll = bodyContentHeight > scrollMaxHeight + 2
                    ScrollView(.vertical, showsIndicators: needsScroll) {
                        bodyGroups
                            .padding(.horizontal, contentInset)
                            .padding(.vertical, 1)
                            .onGeometryChangeCompat(for: CGFloat.self, of: { $0.size.height }) { height in
                                if abs(bodyContentHeight - height) > 1 {
                                    bodyContentHeight = height
                                }
                            }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(
                        maxHeight: bodyContentHeight > 0
                            ? min(bodyContentHeight, scrollMaxHeight)
                            : scrollMaxHeight
                    )
                } else {
                    bodyGroups
                        .padding(.horizontal, contentInset)
                }
            }

            // Hairline separator + inline diagnostics collection toggle
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.5)
                .padding(.horizontal, contentInset)
                .padding(.top, 10)
                .padding(.bottom, 8)

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(diagnosticsOn ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text("Collect Diagnostics")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Toggle(
                    "Collect Diagnostics",
                    isOn: Binding(
                        get: { settings.collectDiagnostics },
                        set: { settings.collectDiagnostics = $0 }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(.green)
            }
            .padding(.horizontal, contentInset)
            .padding(.bottom, contentInset)
        }
        .foregroundStyle(.primary)
        .environment(\.colorScheme, .dark)
        .frame(width: cardWidth)

        return Group {
            if usesCardChrome {
                cardContent
                    .background {
                        if reduceTransparency {
                            cardShape.fill(Color(white: 0.09))
                        } else {
                            ZStack {
                                cardShape.fill(.ultraThinMaterial)
                                cardShape.fill(Color(white: 0.09).opacity(0.92))
                            }
                        }
                    }
                    .clipShape(cardShape)
                    .overlay {
                        cardShape
                            .strokeBorder(Color.white.opacity(reduceTransparency ? 0.18 : 0.12), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.32), radius: 18, y: 8)
            } else {
                cardContent
                    .preferredColorScheme(.dark)
            }
        }
    }

    private func kpiCard(
        value: String,
        caption: String,
        fontSize: CGFloat,
        valueColor: Color
    ) -> some View {
        VStack(spacing: 3) {
            Text(verbatim: value)
                .font(.system(size: fontSize, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .frame(height: 23, alignment: .bottom)
            Text(verbatim: caption)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 6)
        .padding(.vertical, 9)
        .background(
            Color.white.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
    }

    private struct MetricRow: Identifiable {
        let id: String
        let label: String
        let value: String?
        var color: Color = .primary
    }

    private func metricSection(title: LocalizedStringKey, rows: [MetricRow]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: item.label)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(verbatim: item.value ?? "—")
                            .font(.system(size: 12, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(item.value == nil ? .secondary : item.color)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6.5)

                    if index < rows.count - 1 {
                        Rectangle()
                            .fill(Color.white.opacity(0.07))
                            .frame(height: 0.5)
                            .padding(.horizontal, 10)
                    }
                }
            }
            .background(
                Color.white.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private var inputModeLabel: String {
        if controller.mode == .observe {
            return String(localized: "Observe")
        }
        if controller.isPointerLockOn {
            return String(localized: "Pointer Lock")
        }
        if controller.isNativeTouchOn {
            return String(localized: "Native Touch")
        }
        #if os(iOS)
        return String(localized: "Trackpad")
        #else
        return String(localized: "Standard")
        #endif
    }

    private func healthColor(
        figures: DebugInfoMonitor.Figures?,
        latency: Double?,
        stutters: Int,
        hasRecentUpdates: Bool? = nil
    ) -> Color {
        let loss = figures?.lossy == true ? figures?.loss : nil
        if (latency ?? 0) >= Self.latencySevere
            || (loss ?? 0) >= Self.lossSevere
            || Double(stutters) >= Self.stutterSevere
        {
            return .red
        }
        if (latency ?? 0) >= Self.latencyWarning
            || (loss ?? 0) >= Self.lossWarning
            || dropsFrames(figures)
        {
            return .orange
        }
        let recent = hasRecentUpdates ?? (figures?.hasRecentFrameUpdates ?? false)
        if figures == nil || !recent {
            return .secondary
        }
        return .green
    }

    private func semanticStallColor(_ state: BottomHUDDisplay.StallState) -> Color {
        switch state {
        case .active(let ms):
            return Self.semanticValueColor(ms, warning: Self.deviceWarning, severe: Self.deviceSevere)
        case .noRecentUpdates, .unmeasured:
            return .secondary
        }
    }

    private var imageSize: String? {
        let size = controller.imageSize
        guard size.width > 0, size.height > 0 else { return nil }
        return "\(Int(size.width))×\(Int(size.height))"
    }

    private func dropsFrames(_ figures: DebugInfoMonitor.Figures?) -> Bool {
        guard controller.isVideo,
              figures?.isPictureStatic != true,
              let ready = figures?.readyPerSecond,
              let shown = figures?.shownPerSecond
        else { return false }
        return ready - shown > Self.dropWarning
    }

    private static func semanticValueColor(_ value: Double?, warning: Double, severe: Double) -> Color {
        guard let value else { return .secondary }
        return value >= severe ? .red : value >= warning ? .orange : .primary
    }

    private static func bitrate(_ bitsPerSecond: Double) -> String {
        bitsPerSecond >= 1_000_000
            ? String(format: "%.1f Mb/s", bitsPerSecond / 1_000_000)
            : String(format: "%.0f kb/s", bitsPerSecond / 1000)
    }

    private static func milliseconds(_ value: Double) -> String {
        (0..<1).contains(value) ? "<1 ms" : String(format: "%.0f ms", value)
    }
}

#if os(macOS)
struct TitlebarDebugInfoItem: View {
    let controller: SessionController
    @Binding var isExpanded: Bool
    @State private var isHovered = false

    private static let stableMinWidth: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        return ceil(("120 fps · ~999 ms" as NSString).size(withAttributes: [.font: font]).width)
    }()

    var body: some View {
        WithPerceptionTracking {
            let summary = DebugInfoView.compactTitlebarSummary(
                figures: controller.debugInfo.figures,
                realtimeFPS: controller.realtimeHUDFPS,
                realtimeDelayMilliseconds: controller.realtimeHUDDelayMilliseconds
            )
            Button {
                withAnimation(.smoothCompat(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                Text(verbatim: summary)
                    .font(.system(size: 11.5, weight: .regular).monospacedDigit())
                    .foregroundStyle(isExpanded ? .primary : .secondary)
                    .lineLimit(1)
                    .frame(minWidth: Self.stableMinWidth, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        Color.primary.opacity(isHovered || isExpanded ? 0.08 : 0),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .accessibilityLabel(Text(isExpanded ? "Collapse Debug Panel" : "Expand Debug Panel"))
            .accessibilityValue(Text(verbatim: summary))
            .help(Text(isExpanded ? "Collapse Debug Panel" : "Show Debug Panel Details"))
        }
    }
}
#endif

private struct StutterTimeline: View {
    let monitor: DebugInfoMonitor

    @Environment(\.displayScale) private var displayScale

    private static let top = DebugInfoMonitor.stutter * 4
    private static let minutes = DebugInfoMonitor.spans * DebugInfoMonitor.spanSeconds / 60

    var body: some View {
        WithPerceptionTracking {
            let spans = monitor.timeline
            Canvas { context, size in
                let pixel = 1 / displayScale
                let baselineY = size.height - pixel / 2

                // Subtle minute vertical guides
                var verticalGuides = Path()
                for minute in 1..<Self.minutes {
                    let x = size.width * CGFloat(minute) / CGFloat(Self.minutes)
                    verticalGuides.move(to: CGPoint(x: x, y: 0))
                    verticalGuides.addLine(to: CGPoint(x: x, y: size.height))
                }
                context.stroke(verticalGuides, with: .color(Color.white.opacity(0.08)), lineWidth: pixel)

                // Subtle stutter threshold line
                let stutterLineY = (size.height - pixel) * (1 - CGFloat(DebugInfoMonitor.stutter / Self.top))
                var threshold = Path()
                threshold.move(to: CGPoint(x: 0, y: stutterLineY))
                threshold.addLine(to: CGPoint(x: size.width, y: stutterLineY))
                context.stroke(
                    threshold,
                    with: .color(Color.orange.opacity(0.32)),
                    style: StrokeStyle(lineWidth: pixel, dash: [3, 3])
                )

                // Clean bottom baseline
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: baselineY))
                baseline.addLine(to: CGPoint(x: size.width, y: baselineY))
                context.stroke(baseline, with: .color(Color.white.opacity(0.16)), lineWidth: pixel)

                // Telemetry bars
                let slotWidth = size.width / CGFloat(DebugInfoMonitor.spans)
                let barWidth = max(slotWidth - max(pixel * 2, 1.5), pixel)
                let corner = min(1.5, barWidth / 2)
                var smooth = Path()
                var stuttered = Path()
                for (index, span) in spans.enumerated() {
                    guard let lateness = span.stutters > 0
                        ? max(span.lateness ?? 0, DebugInfoMonitor.stutter)
                        : span.lateness
                    else { continue }
                    let height = max((size.height - pixel) * CGFloat(min(lateness / Self.top, 1)), pixel * 2)
                    let x = size.width - CGFloat(spans.count - index) * slotWidth + (slotWidth - barWidth) / 2
                    let rect = CGRect(x: x, y: size.height - pixel - height, width: barWidth, height: height)
                    if span.stutters > 0 {
                        stuttered.addRoundedRect(in: rect, cornerSize: CGSize(width: corner, height: corner))
                    } else {
                        smooth.addRoundedRect(in: rect, cornerSize: CGSize(width: corner, height: corner))
                    }
                }
                context.fill(smooth, with: .color(Color(red: 0.28, green: 0.64, blue: 1.0).opacity(0.88)))
                context.fill(stuttered, with: .color(Color(red: 1.0, green: 0.34, blue: 0.30)))
            }
        }
    }
}

private struct DiagnosticHeaderDragModifier: ViewModifier {
    let onDrag: ((CGSize, Bool) -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let onDrag {
            content
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .onChanged { onDrag($0.translation, false) }
                    .onEnded { onDrag($0.translation, true) })
                .accessibilityHint(Text("Drag to move the diagnostics panel"))
        } else {
            content
        }
    }
}
