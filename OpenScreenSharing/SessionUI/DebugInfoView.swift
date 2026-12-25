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
    @State private var localExpanded = false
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

    private var fontSize: CGFloat { horizontalSizeClass == .compact ? 11 : 12 }

    private var cardWidth: CGFloat {
        let preferred = horizontalSizeClass == .compact
            ? DiagnosticPanelLayout.defaultPanelWidthCompact
            : DiagnosticPanelLayout.defaultPanelWidthLandscape
        if let maxWidth, maxWidth > 0 {
            return min(preferred, maxWidth)
        }
        return preferred
    }

    private var compactSummaryMinWidth: CGFloat {
        #if os(iOS)
        let font = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        #else
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        #endif
        return ceil(("120 · ~999 ms" as NSString).size(withAttributes: [.font: font]).width)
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

    private var actionButtonSize: CGFloat {
        #if os(iOS)
        32
        #else
        24
        #endif
    }

    private var actionHitTarget: CGFloat {
        #if os(iOS)
        44
        #else
        26
        #endif
    }

    private var diagnosticsMinHeight: CGFloat {
        #if os(iOS)
        36
        #else
        28
        #endif
    }

    var body: some View {
        WithPerceptionTracking {
            let monitor = controller.debugInfo
            let figures = monitor.figures
            let network = figures?.networkMilliseconds
            let remote = figures?.remoteMilliseconds
            let device = figures?.deviceMilliseconds
            let latency = Self.estimatedLatency(from: figures)
            let stutters = monitor.stutters
            let statusColor = healthColor(figures: figures, latency: latency, stutters: stutters)
            ZStack(alignment: .topTrailing) {
                if isExpanded {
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
                    compactPill(figures: figures, stutters: stutters)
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
                            .font(.system(size: max(9, fontSize - 2), weight: .regular))
                            .foregroundStyle(.secondary)
                        Text(verbatim: display.fpsText)
                            .font(.system(size: fontSize, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(fpsColor)
                    }
                    .frame(minWidth: 32, alignment: .leading)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Delay")
                            .font(.system(size: max(9, fontSize - 2), weight: .regular))
                            .foregroundStyle(.secondary)
                        Text(verbatim: display.latencyText)
                            .font(.system(size: fontSize, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(delayColor)
                    }
                    .frame(minWidth: 56, alignment: .leading)
                    Image(systemName: "chevron.down")
                        .font(.system(size: max(9, fontSize - 2), weight: .semibold))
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

            // Liquid Glass strictly on interactive chrome control.
            Button {
                settings.showsDebugInfo = false
                if externalExpanded != nil {
                    isExpanded = false
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: max(10, fontSize - 1), weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: actionButtonSize, height: actionButtonSize)
                    .glassEffectCompat(interactive: true, in: Circle())
                    .frame(width: actionHitTarget, height: actionHitTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 2)
            .accessibilityLabel(Text("Hide Debug Panel"))
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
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
        let hudDisplay = BottomHUDFormatter.format(figures: figures)
        let protocolLabel = dialect == .rdp ? "RDP" : isVideo ? "Apple VNC" : "VNC"
        let codecLabel = (isVideo ? controller.info.videoCodec : figures?.encoding) ?? "—"
        let stallColor = semanticStallColor(hudDisplay.stallState)

        let bodyGroups = VStack(alignment: .leading, spacing: 8) {
            metricGroup(title: "Latency") {
                row(
                    String(localized: "Estimated delay"),
                    latency.map { "~" + Self.milliseconds($0) },
                    color: Self.semanticValueColor(latency, warning: Self.latencyWarning, severe: Self.latencySevere),
                    emphasized: true
                )
                .help(String(localized: "Frame delay estimate, not input RTT"))
                .accessibilityHint(Text("Frame delay estimate, not input RTT"))
                row(
                    String(localized: "Max excess stall"),
                    hudDisplay.detailStallText,
                    color: stallColor,
                    emphasized: true
                )
                .help(String(localized: "Peak extra gap during active updates"))
                .accessibilityHint(Text("Peak extra gap during active updates"))
                row(
                    remoteName, remote.map(Self.milliseconds),
                    color: Self.semanticValueColor(remote, warning: Self.remoteWarning, severe: Self.remoteSevere)
                )
                row(
                    Self.deviceName, device.map(Self.milliseconds),
                    color: Self.semanticValueColor(device, warning: Self.deviceWarning, severe: Self.deviceSevere)
                )
                row(
                    "Stutters", "\(stutters)",
                    color: Self.semanticValueColor(Double(stutters), warning: 1, severe: Self.stutterSevere)
                )
                StutterTimeline(monitor: monitor)
                    .frame(height: fontSize * 2.6)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
            }

            metricGroup(title: "Connection") {
                row("Protocol", protocolLabel)
                row("Codec", codecLabel)
                row(
                    "Socket RTT/2", network.map(Self.milliseconds),
                    color: Self.semanticValueColor(network, warning: Self.networkWarning, severe: Self.networkSevere)
                )
                if figures?.lossy == true {
                    row(
                        "Packet Loss", figures?.loss.map { String(format: "%.1f%%", $0 * 100) },
                        color: Self.semanticValueColor(figures?.loss, warning: Self.lossWarning, severe: Self.lossSevere)
                    )
                }
            }

            metricGroup(title: "Video") {
                pair {
                    Text(verbatim: imageSize)
                        .foregroundStyle(.secondary)
                } trailing: {
                    Text(verbatim: figures?.shownPerSecond.map { String(format: "%.0f fps", $0) } ?? "—")
                        .monospacedDigit()
                        .foregroundStyle(dropsFrames(figures) ? Color.orange : .primary)
                }
                row("Bitrate", figures?.bitsPerSecond.map(Self.bitrate))
                if let figures, figures.hasRecentFrameUpdates {
                    row("Cadence Hit", String(format: "%.0f%%", figures.cadenceHitPercent))
                    row("Judder", "\(figures.judderCount)")
                } else {
                    row("Cadence Hit", "—", color: .secondary)
                }
            }

            metricGroup(title: "Audio & Input") {
                row("Receive Audio", controller.receivesAudio ? String(localized: "On") : String(localized: "Off"))
                if controller.route.remoteProtocol == .rdp {
                    row("Send Audio", controller.sendsAudio ? String(localized: "On") : String(localized: "Off"))
                }
                row("Clipboard", controller.clipboardSharing ? String(localized: "On") : String(localized: "Off"))
                row("Input Mode", inputModeLabel)
            }
        }
        .accessibilityElement(children: .combine)

        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        let cardContent = VStack(spacing: 0) {
            // Header chrome: Liquid Glass strictly on interactive icon buttons.
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text("Diagnostics")
                        .font(.system(size: fontSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(verbatim: protocolLabel)
                        .font(.system(size: max(9.5, fontSize - 1.5), weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .modifier(DiagnosticHeaderDragModifier(onDrag: onHeaderDrag))
                Spacer(minLength: 4)
                Button {
                    withAnimation(.smoothCompat(duration: 0.2)) {
                        isExpanded = false
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: max(10, fontSize - 1), weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: actionButtonSize, height: actionButtonSize)
                        .glassEffectCompat(interactive: true, in: Circle())
                        .frame(width: actionHitTarget, height: actionHitTarget)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Collapse Debug Panel"))

                Button {
                    settings.showsDebugInfo = false
                    if externalExpanded != nil {
                        isExpanded = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: max(10, fontSize - 1), weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: actionButtonSize, height: actionButtonSize)
                        .glassEffectCompat(interactive: true, in: Circle())
                        .frame(width: actionHitTarget, height: actionHitTarget)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Hide Debug Panel"))
            }
            .padding(.bottom, 6)

            // Data surface uses clean system material without Liquid Glass over text or chart.
            if let maxHeight, maxHeight > 0 {
                ScrollView(.vertical, showsIndicators: true) {
                    bodyGroups
                }
                .frame(maxHeight: max(80, maxHeight - 108))
            } else {
                bodyGroups
            }

            Divider()
                .padding(.vertical, 6)

            Button {
                settings.collectDiagnostics.toggle()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(diagnosticsOn ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(diagnosticsOn ? "Diagnostics: On" : "Diagnostics: Off")
                        .font(.system(size: max(10.5, fontSize - 0.5), weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: diagnosticsMinHeight, alignment: .leading)
                .glassEffectCompat(
                    tint: diagnosticsOn ? Color.green.opacity(0.18) : nil,
                    interactive: true,
                    in: Capsule()
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(diagnosticsOn ? "Diagnostics On" : "Diagnostics Off"))
        }
        .font(.system(size: fontSize, weight: .regular))
        .foregroundStyle(.primary)
        .frame(width: cardWidth)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)

        return Group {
            if usesCardChrome {
                cardContent
                    .background(.regularMaterial, in: cardShape)
                    .overlay {
                        cardShape
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            } else {
                cardContent
            }
        }
    }

    private func metricGroup<Content: View>(
        title: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: max(9.5, fontSize - 1.5), weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(spacing: 3) {
                content()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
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
        return String(localized: "Standard")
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

    private var remoteName: String {
        switch controller.info.platform {
        case .mac: "Mac"
        case .pc: "PC"
        }
    }

    private var imageSize: String {
        let size = controller.imageSize
        guard size.width > 0, size.height > 0 else { return "—" }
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

    private func pair(@ViewBuilder leading: () -> some View, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 0) {
            leading()
            Spacer(minLength: 8)
            HStack(spacing: 0) {
                trailing()
            }
            .layoutPriority(1)
        }
    }

    private func row(_ label: String, _ value: String?, color: Color = .primary, emphasized: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
                .font(.system(size: emphasized ? fontSize + 0.5 : fontSize, weight: emphasized ? .medium : .regular))
                .foregroundStyle(emphasized ? .primary : .secondary)
            Spacer(minLength: 0)
            Text(verbatim: value ?? "—")
                .font(.system(size: emphasized ? fontSize + 1 : fontSize, weight: emphasized ? .semibold : .medium))
                .monospacedDigit()
                .foregroundStyle(value == nil ? .secondary : color)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private static func semanticValueColor(_ value: Double?, warning: Double, severe: Double) -> Color {
        guard let value else { return .secondary }
        return value >= severe ? .red : value >= warning ? .orange : .primary
    }

    private static func bitrate(_ bitsPerSecond: Double) -> String {
        bitsPerSecond >= 1_000_000 ? String(format: "%.1f Mbps", bitsPerSecond / 1_000_000) : String(format: "%.0f kbps", bitsPerSecond / 1000)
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
    @Environment(\.colorScheme) private var colorScheme

    private static let top = DebugInfoMonitor.stutter * 4
    private static let minutes = DebugInfoMonitor.spans * DebugInfoMonitor.spanSeconds / 60

    var body: some View {
        WithPerceptionTracking {
            let spans = monitor.timeline
            let gridColor = colorScheme == .dark ? Color.white.opacity(0.24) : Color.black.opacity(0.18)
            let axisColor = colorScheme == .dark ? Color.white.opacity(0.7) : Color.black.opacity(0.55)
            Canvas { context, size in
                let pixel = 1 / displayScale
                var grid = Path()
                for minute in 1..<Self.minutes {
                    let x = size.width * CGFloat(minute) / CGFloat(Self.minutes)
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                }
                let stutterLine = (size.height - 1) * (1 - CGFloat(DebugInfoMonitor.stutter / Self.top))
                grid.move(to: CGPoint(x: 0, y: stutterLine))
                grid.addLine(to: CGPoint(x: size.width, y: stutterLine))
                context.stroke(grid, with: .color(gridColor), lineWidth: pixel)
                var axes = Path()
                axes.move(to: CGPoint(x: pixel / 2, y: 0))
                axes.addLine(to: CGPoint(x: pixel / 2, y: size.height - pixel / 2))
                axes.addLine(to: CGPoint(x: size.width - pixel / 2, y: size.height - pixel / 2))
                axes.addLine(to: CGPoint(x: size.width - pixel / 2, y: 0))
                context.stroke(axes, with: .color(axisColor), lineWidth: pixel)

                let width = size.width / CGFloat(DebugInfoMonitor.spans)
                var smooth = Path()
                var stuttered = Path()
                for (index, span) in spans.enumerated() {
                    guard let lateness = span.stutters > 0 ? max(span.lateness ?? 0, DebugInfoMonitor.stutter) : span.lateness else { continue }
                    let height = max((size.height - 1) * CGFloat(min(lateness / Self.top, 1)), pixel)
                    let x = size.width - CGFloat(spans.count - index) * width
                    let bar = CGRect(x: x + pixel, y: size.height - pixel - height, width: max(width - pixel * 2, pixel), height: height)
                    if span.stutters > 0 {
                        stuttered.addRect(bar)
                    } else {
                        smooth.addRect(bar)
                    }
                }
                context.fill(smooth, with: .color(.blue))
                context.fill(stuttered, with: .color(.red))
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
