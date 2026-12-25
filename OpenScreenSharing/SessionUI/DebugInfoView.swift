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

    private var width: CGFloat {
        // Keep the narrow popover readable without relying on monospaced prose.
        horizontalSizeClass == .compact ? 252 : 284
    }

    private var compactSummaryMinWidth: CGFloat {
        #if os(iOS)
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
        #else
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
        #endif
        return ceil(("120 fps · ~999 ms · 99.9 Mbps" as NSString).size(withAttributes: [.font: font]).width)
    }

    nonisolated static func estimatedLatency(from figures: DebugInfoMonitor.Figures?) -> Double? {
        guard let network = figures?.networkMilliseconds,
              let remote = figures?.remoteMilliseconds,
              let device = figures?.deviceMilliseconds
        else { return nil }
        return remote + network + device
    }

    static func compactTitlebarSummary(figures: DebugInfoMonitor.Figures?) -> String {
        let fpsText = figures?.shownPerSecond.map { String(format: "%.0f fps", $0) } ?? "—"
        let latencyText = estimatedLatency(from: figures).map { (0..<1).contains($0) ? "~<1 ms" : String(format: "~%.0f ms", $0) } ?? "—"
        return "\(fpsText) · \(latencyText)"
    }

    static func activeStallText(from figures: DebugInfoMonitor.Figures?) -> String {
        BottomHUDFormatter.format(figures: figures).detailStallText
    }

    private var actionButtonSize: CGFloat {
        #if os(iOS)
        44
        #else
        28
        #endif
    }

    private var diagnosticsMinHeight: CGFloat {
        #if os(iOS)
        44
        #else
        30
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
                        stutters: stutters
                    )
                } else if showsCompactPill {
                    compactPill(figures: figures, latency: latency, statusColor: statusColor)
                }
            }
            .environment(\.colorScheme, .dark)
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

    private func compactPill(figures: DebugInfoMonitor.Figures?, latency: Double?, statusColor: Color) -> some View {
        let fpsText = figures?.shownPerSecond.map { String(format: "%.0f fps", $0) } ?? "—"
        let latencyText = latency.map { (0..<1).contains($0) ? "~<1 ms" : String(format: "~%.0f ms", $0) } ?? "—"
        var summaryParts = [fpsText, latencyText]
        if let bits = figures?.bitsPerSecond {
            summaryParts.append(Self.compactBitrate(bits))
        }
        let summary = summaryParts.joined(separator: " · ")

        return HStack(spacing: 4) {
            Button {
                withAnimation(.smoothCompat(duration: 0.2)) {
                    isExpanded = true
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(verbatim: summary)
                        .font(.system(size: fontSize, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .frame(minWidth: compactSummaryMinWidth, alignment: .leading)
                    Image(systemName: "chevron.down")
                        .font(.system(size: max(9, fontSize - 2), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .padding(.vertical, 6)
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
                    .font(.system(size: max(10, fontSize - 1), weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: actionButtonSize, height: actionButtonSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .accessibilityLabel(Text("Hide Debug Panel"))
        }
        .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private func expandedCard(
        monitor: DebugInfoMonitor,
        figures: DebugInfoMonitor.Figures?,
        network: Double?,
        remote: Double?,
        device: Double?,
        latency: Double?,
        stutters: Int
    ) -> some View {
        let dialect = controller.info.dialect
        let isVideo = controller.isVideo
        let diagnosticsOn = settings.collectDiagnostics
        let hudDisplay = BottomHUDFormatter.format(figures: figures)
        let stallColor: Color = switch hudDisplay.stallState {
        case .active(let ms):
            Self.color(ms, warning: Self.deviceWarning, severe: Self.deviceSevere)
        case .noRecentUpdates, .unmeasured:
            .white.opacity(0.65)
        }
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Text(verbatim: dialect == .rdp ? "RDP" : isVideo ? "Apple VNC" : "VNC")
                        .foregroundStyle(dialect != .apple ? Color.white : isVideo ? .green : .orange)
                    Text(verbatim: (isVideo ? controller.info.videoCodec : figures?.encoding) ?? "—")
                        .foregroundStyle(.white.opacity(0.75))
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    withAnimation(.smoothCompat(duration: 0.2)) {
                        isExpanded = false
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: max(10, fontSize - 1), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(width: actionButtonSize, height: actionButtonSize)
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
                        .font(.system(size: max(10, fontSize - 1), weight: .bold))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(width: actionButtonSize, height: actionButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Hide Debug Panel"))
            }
            .padding(.bottom, 4)

            VStack(spacing: 6) {
                VStack(spacing: 6) {
                    metricRowWithNote(
                        String(localized: "Estimated delay"),
                        latency.map { "~" + Self.milliseconds($0) },
                        note: String(localized: "Estimated frame delay (not input latency or RTT)"),
                        color: Self.color(latency, warning: Self.latencyWarning, severe: Self.latencySevere)
                    )
                    metricRowWithNote(
                        String(localized: "Max excess stall"),
                        hudDisplay.detailStallText,
                        note: String(localized: "Max extra interval beyond expected frame cadence during active updates (not full-device freeze)"),
                        color: stallColor
                    )
                }
                VStack(spacing: 3) {
                    pair {
                        Text(verbatim: imageSize)
                            .foregroundStyle(.white.opacity(0.68))
                    } trailing: {
                        Text(verbatim: figures?.shownPerSecond.map { String(format: "%.0f fps", $0) } ?? "—")
                            .monospacedDigit()
                            .foregroundStyle(dropsFrames(figures) ? Color.orange : .white)
                    }
                    row(
                        remoteName, remote.map(Self.milliseconds),
                        color: Self.color(remote, warning: Self.remoteWarning, severe: Self.remoteSevere))
                    row(
                        "Socket RTT/2", network.map(Self.milliseconds),
                        color: Self.color(network, warning: Self.networkWarning, severe: Self.networkSevere))
                    row(
                        Self.deviceName, device.map(Self.milliseconds),
                        color: Self.color(device, warning: Self.deviceWarning, severe: Self.deviceSevere))
                    row("Bitrate", figures?.bitsPerSecond.map(Self.bitrate))
                    if figures?.lossy == true {
                        row(
                            "Packet Loss", figures?.loss.map { String(format: "%.1f%%", $0 * 100) },
                            color: Self.color(figures?.loss, warning: Self.lossWarning, severe: Self.lossSevere))
                    }
                    row("Stutters", "\(stutters)", color: Self.color(Double(stutters), warning: 1, severe: Self.stutterSevere))
                }
                .padding(.top, 2)
                StutterTimeline(monitor: monitor)
                    .frame(height: fontSize * 3)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)

            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(height: 0.5)
                .padding(.top, 6)
                .padding(.bottom, 4)

            Button {
                settings.collectDiagnostics.toggle()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(diagnosticsOn ? Color.green : Color.white.opacity(0.35))
                        .frame(width: 6, height: 6)
                    Text(diagnosticsOn ? "Diagnostics: On" : "Diagnostics: Off")
                        .font(.system(size: max(10, fontSize - 1), weight: .medium))
                        .foregroundStyle(diagnosticsOn ? .white : .white.opacity(0.65))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: diagnosticsMinHeight, alignment: .leading)
                .background(diagnosticsOn ? Color.green.opacity(0.16) : Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(diagnosticsOn ? "Diagnostics On" : "Diagnostics Off"))
        }
        .font(.system(size: fontSize, weight: .regular))
        .foregroundStyle(.white)
        .frame(width: width)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private func healthColor(figures: DebugInfoMonitor.Figures?, latency: Double?, stutters: Int) -> Color {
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
        if figures == nil || figures?.hasRecentFrameUpdates == false {
            return .secondary
        }
        return .green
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
        return "\(Int(size.width))x\(Int(size.height))"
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

    private func metricRowWithNote(
        _ label: String,
        _ value: String?,
        note: String,
        color: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            row(label, value, color: color, emphasized: true)
            Text(verbatim: note)
                .font(.system(size: max(9.5, fontSize - 1.5), weight: .regular))
                .foregroundStyle(.white.opacity(0.58))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ label: String, _ value: String?, color: Color = .white, emphasized: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
                .font(.system(size: emphasized ? fontSize + 1 : fontSize, weight: emphasized ? .medium : .regular))
                .foregroundStyle(.white.opacity(emphasized ? 0.94 : 0.72))
            Spacer(minLength: 0)
            Text(verbatim: value ?? "—")
                .font(.system(size: emphasized ? fontSize + 2 : fontSize, weight: emphasized ? .semibold : .regular))
                .monospacedDigit()
                .foregroundStyle(color)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private static func color(_ value: Double?, warning: Double, severe: Double) -> Color {
        guard let value else { return .white }
        return value >= severe ? .red : value >= warning ? .orange : .white
    }

    private static func bitrate(_ bitsPerSecond: Double) -> String {
        bitsPerSecond >= 1_000_000 ? String(format: "%.1f Mbps", bitsPerSecond / 1_000_000) : String(format: "%.0f kbps", bitsPerSecond / 1000)
    }

    private static func compactBitrate(_ bitsPerSecond: Double) -> String {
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
            let summary = DebugInfoView.compactTitlebarSummary(figures: controller.debugInfo.figures)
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
                var grid = Path()
                for minute in 1..<Self.minutes {
                    let x = size.width * CGFloat(minute) / CGFloat(Self.minutes)
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                }
                let stutterLine = (size.height - 1) * (1 - CGFloat(DebugInfoMonitor.stutter / Self.top))
                grid.move(to: CGPoint(x: 0, y: stutterLine))
                grid.addLine(to: CGPoint(x: size.width, y: stutterLine))
                context.stroke(grid, with: .color(.white.opacity(0.3)), lineWidth: pixel)
                var axes = Path()
                axes.move(to: CGPoint(x: pixel / 2, y: 0))
                axes.addLine(to: CGPoint(x: pixel / 2, y: size.height - pixel / 2))
                axes.addLine(to: CGPoint(x: size.width - pixel / 2, y: size.height - pixel / 2))
                axes.addLine(to: CGPoint(x: size.width - pixel / 2, y: 0))
                context.stroke(axes, with: .color(.white), lineWidth: pixel)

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
