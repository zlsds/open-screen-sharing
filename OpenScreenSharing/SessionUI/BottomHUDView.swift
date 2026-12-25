import Perception
import SwiftUI

struct BottomHUDDisplay: Equatable, Sendable {
    enum StallState: Equatable, Sendable {
        case active(milliseconds: Double)
        case noRecentUpdates
        case unmeasured
    }

    var fpsText: String
    var latencyText: String
    var stallText: String
    var detailStallText: String
    var stallState: StallState
    var hasRecentFrameUpdates: Bool
    var accessibilitySummary: String
}

enum BottomHUDFormatter {
    static let compactIconOnlyThreshold: CGFloat = 360

    static func usesCompactIconOnly(availableWidth: CGFloat) -> Bool {
        availableWidth < compactIconOnlyThreshold
    }

    static func format(
        figures: DebugInfoMonitor.Figures?,
        isStatic: Bool? = nil,
        realtimeFPS: Double? = nil,
        realtimeDelayMilliseconds: Double? = nil
    ) -> BottomHUDDisplay {
        let roundedFPS = PresentedFPSWindow.formattedIntegerFPS(realtimeFPS)
        let fpsText = PresentedFPSWindow.formatFPSText(roundedFPS)
        let fpsAccessibilityText = roundedFPS.map { "\($0) fps" } ?? "--"

        let resolvedDelay = realtimeDelayMilliseconds ?? DebugInfoView.estimatedLatency(from: figures)
        let latencyText = PresentedFPSWindow.formatDelayText(resolvedDelay)

        let hasRecentUpdates: Bool
        if let isStatic {
            hasRecentUpdates = !isStatic
        } else if let roundedFPS {
            hasRecentUpdates = roundedFPS > 0
        } else {
            hasRecentUpdates = figures?.hasRecentFrameUpdates ?? false
        }
        let noRecentUpdatesObserved = isStatic ?? (figures?.isPictureStatic ?? false)

        let stallState: BottomHUDDisplay.StallState
        let stallText: String
        let detailStallText: String
        // Preserve recent 8s active stall window even when no new frames arrived in the last 1.5s.
        if let stallMs = figures?.activeMaxStallMilliseconds, stallMs.isFinite, stallMs >= 0 {
            stallState = .active(milliseconds: stallMs)
            let formatted = (0..<1).contains(stallMs) ? "<1 ms" : String(format: "%.0f ms", stallMs)
            stallText = formatted
            detailStallText = formatted
        } else if noRecentUpdatesObserved {
            stallState = .noRecentUpdates
            stallText = "--"
            detailStallText = String(localized: "No recent updates")
        } else {
            stallState = .unmeasured
            stallText = "--"
            detailStallText = "--"
        }

        let accessibilitySummary = String(
            localized: "Presented \(fpsAccessibilityText), Estimated delay \(latencyText)"
        )
        return BottomHUDDisplay(
            fpsText: fpsText,
            latencyText: latencyText,
            stallText: stallText,
            detailStallText: detailStallText,
            stallState: stallState,
            hasRecentFrameUpdates: hasRecentUpdates,
            accessibilitySummary: accessibilitySummary
        )
    }
}

struct BottomHUDView: View {
    let controller: SessionController
    @Binding var isExpanded: Bool
    var isCompactIconOnly: Bool = false
    var availableWidth: CGFloat? = nil
    var presentsPopover: Bool = true
    var popoverArrowEdge: Edge = .bottom

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    // Stable columns: values do not resize the rail when FPS or milliseconds change.
    // Intrinsic labeled width = 8 + 7 + 6 + 36 + 6 + 60 + 8 = 131 pt.
    private static let fpsColumnWidth: CGFloat = 36
    private static let delayColumnWidth: CGFloat = 60
    static let labeledMinimumWidth: CGFloat = 136

    private static let latencyWarning = 100.0
    private static let latencySevere = 200.0
    private static let stallWarning = 2000.0 / 60.0
    private static let stallSevere = DebugInfoMonitor.stutter * 1000.0
    private static let lossWarning = 0.01
    private static let lossSevere = 0.05
    private static let stutterSevere = 10.0

    private var effectiveCompactIconOnly: Bool {
        if let availableWidth {
            return isCompactIconOnly || dynamicTypeSize.isAccessibilitySize || availableWidth < Self.labeledMinimumWidth
        }
        return isCompactIconOnly || dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        WithPerceptionTracking {
            let monitor = controller.debugInfo
            let figures = monitor.figures
            let realtimeFPS = controller.realtimeHUDFPS
            let realtimeDelay = controller.realtimeHUDDelayMilliseconds
            let display = BottomHUDFormatter.format(
                figures: figures,
                realtimeFPS: realtimeFPS,
                realtimeDelayMilliseconds: realtimeDelay
            )
            let latency = realtimeDelay ?? DebugInfoView.estimatedLatency(from: figures)
            let statusColor = healthColor(
                figures: figures,
                latency: latency,
                stallState: display.stallState,
                hasRecentUpdates: display.hasRecentFrameUpdates,
                stutters: monitor.stutters
            )
            let fpsColor = fpsTextColor(realtimeFPS: realtimeFPS, hasRecentUpdates: display.hasRecentFrameUpdates)
            let delayColor = delayTextColor(latency: latency, hasRecentUpdates: display.hasRecentFrameUpdates)

            let button = Button {
                withAnimation(.smoothCompat(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                if effectiveCompactIconOnly {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "gauge.with.dots.needle.67percent")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                            .offset(x: 4, y: -3)
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Color.black.opacity(0.58), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .environment(\.colorScheme, .dark)
                    .contentShape(Capsule())
                } else {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                        metricColumn("FPS", value: display.fpsText, color: fpsColor, width: Self.fpsColumnWidth)
                        metricColumn("Delay", value: display.latencyText, color: delayColor, width: Self.delayColumnWidth)
                    }
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .background(Color.black.opacity(0.58), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .environment(\.colorScheme, .dark)
                    .contentShape(Capsule())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(isExpanded ? "Collapse Debug Panel" : "Expand Debug Panel"))
            .accessibilityValue(Text(verbatim: display.accessibilitySummary))

            if presentsPopover {
                button
                    .popover(isPresented: $isExpanded, arrowEdge: popoverArrowEdge) {
                        DebugInfoView(
                            controller: controller,
                            externalExpanded: $isExpanded,
                            managesVisibility: false,
                            showsCompactPill: false,
                            usesCardChrome: false
                        )
                        .popoverOnCompact()
                    }
            } else {
                button
            }
        }
    }

    private func metricColumn(_ label: LocalizedStringKey, value: String, color: Color, width: CGFloat) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(label)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.white.opacity(0.72))
            Text(verbatim: value)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .minimumScaleFactor(0.85)
                .foregroundStyle(color)
        }
        .lineLimit(1)
        .frame(width: width, alignment: .trailing)
    }

    private func healthColor(
        figures: DebugInfoMonitor.Figures?,
        latency: Double?,
        stallState: BottomHUDDisplay.StallState,
        hasRecentUpdates: Bool,
        stutters: Int
    ) -> Color {
        let loss = figures?.lossy == true ? figures?.loss : nil
        let activeStallMs: Double
        if case .active(let ms) = stallState {
            activeStallMs = ms
        } else {
            activeStallMs = 0
        }
        if (latency ?? 0) >= Self.latencySevere
            || activeStallMs >= Self.stallSevere
            || (loss ?? 0) >= Self.lossSevere
            || Double(stutters) >= Self.stutterSevere
        {
            return .red
        }
        if (latency ?? 0) >= Self.latencyWarning
            || activeStallMs >= Self.stallWarning
            || (loss ?? 0) >= Self.lossWarning
        {
            return .orange
        }
        // 1.5s without frames is neutral (could be static OR stalled/disconnected) — never fake-green.
        if figures == nil || !hasRecentUpdates {
            return .secondary
        }
        return .green
    }

    private func fpsTextColor(realtimeFPS: Double?, hasRecentUpdates: Bool) -> Color {
        guard let rounded = PresentedFPSWindow.formattedIntegerFPS(realtimeFPS),
              rounded > 0,
              hasRecentUpdates
        else { return .white.opacity(0.65) }
        return .white.opacity(0.94)
    }

    private func delayTextColor(latency: Double?, hasRecentUpdates: Bool) -> Color {
        guard let latency, latency.isFinite, latency >= 0, hasRecentUpdates else {
            return .white.opacity(0.65)
        }
        if latency >= Self.latencySevere { return .red }
        if latency >= Self.latencyWarning { return .orange }
        return .white.opacity(0.94)
    }
}
