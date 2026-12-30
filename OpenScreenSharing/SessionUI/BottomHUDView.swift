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

        let resolvedDelay = realtimeDelayMilliseconds
        let latencyText = PresentedFPSWindow.formatDelayText(resolvedDelay)

        let hasRecentUpdates: Bool
        if let isStatic {
            hasRecentUpdates = !isStatic
        } else {
            hasRecentUpdates = (roundedFPS ?? 0) > 0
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
    enum Style: Equatable, Sendable {
        case floating
        case inline
        case minimalStrip
    }

    let controller: SessionController
    @Binding var isExpanded: Bool
    var isCompactIconOnly: Bool = false
    var availableWidth: CGFloat? = nil
    var presentsPopover: Bool = true
    var popoverArrowEdge: Edge = .bottom
    var style: Style = .floating

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    // Stable thresholds so values do not jump or resize the rail when FPS or ms change.
    static let labeledMinimumWidth: CGFloat = 136
    private static let compactLabeledMinimumWidth: CGFloat = 96

    private static let latencyWarning = 100.0
    private static let latencySevere = 200.0
    private static let stallWarning = 2000.0 / 60.0
    private static let stallSevere = DebugInfoMonitor.stutter * 1000.0
    private static let lossWarning = 0.01
    private static let lossSevere = 0.05
    private static let stutterSevere = 10.0

    private var effectiveCompactIconOnly: Bool {
        if isCompactIconOnly || dynamicTypeSize.isAccessibilitySize {
            return true
        }
        if let availableWidth {
            return availableWidth < Self.compactLabeledMinimumWidth
        }
        return false
    }

    private var usesAbbreviatedReadout: Bool {
        guard let availableWidth else { return false }
        return availableWidth < Self.labeledMinimumWidth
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
            let latency = realtimeDelay
            let statusColor = healthColor(
                figures: figures,
                latency: latency,
                stallState: display.stallState,
                hasRecentUpdates: display.hasRecentFrameUpdates,
                stutters: monitor.stutters
            )
            let fpsColor = fpsTextColor(realtimeFPS: realtimeFPS, hasRecentUpdates: display.hasRecentFrameUpdates)
            let delayColor = delayTextColor(latency: latency, hasRecentUpdates: display.hasRecentFrameUpdates)
            let cleanLatencyText = display.latencyText.hasPrefix("~")
                ? String(display.latencyText.dropFirst())
                : display.latencyText

            let button = Button {
                withAnimation(reduceMotion ? nil : .smoothCompat(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                Group {
                    if effectiveCompactIconOnly {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "gauge.with.dots.needle.67percent")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                            Circle()
                                .fill(statusColor.opacity(0.92))
                                .frame(width: 6, height: 6)
                                .offset(x: 3, y: -2)
                        }
                        .frame(width: style == .inline ? 38 : 44, height: style == .inline ? 34 : 44)
                        .hudCapsuleSurface(style: style, opaque: reduceTransparency)
                    } else {
                        HStack(spacing: style == .minimalStrip ? 5 : 5) {
                            Circle()
                                .fill(statusColor.opacity(0.92))
                                .frame(width: style == .minimalStrip ? 5 : 6, height: style == .minimalStrip ? 5 : 6)
                                .accessibilityHidden(true)
                            HStack(spacing: 4) {
                                Text(verbatim: usesAbbreviatedReadout ? display.fpsText : "\(display.fpsText) fps")
                                    .foregroundStyle(fpsColor)
                                Text(verbatim: "·")
                                    .foregroundStyle(.white.opacity(0.36))
                                    .accessibilityHidden(true)
                                Text(verbatim: cleanLatencyText)
                                    .foregroundStyle(delayColor)
                            }
                            .font(.system(size: style == .minimalStrip ? 11 : 12, weight: .medium))
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, style == .minimalStrip ? 9 : (style == .inline ? 10 : 12))
                        .frame(height: style == .minimalStrip ? 24 : (style == .inline ? 34 : 44))
                        .hudCapsuleSurface(style: style, opaque: reduceTransparency)
                    }
                }
                .frame(minWidth: 44, minHeight: style == .minimalStrip ? 32 : 44)
                .environment(\.colorScheme, .dark)
                .contentShape(Capsule())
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
                        .preferredColorScheme(.dark)
                        .presentationBackground(Color(white: 0.09).opacity(0.92))
                        .popoverOnCompact()
                    }
            } else {
                button
            }
        }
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
        return .white.opacity(0.92)
    }
}

private extension View {
    @ViewBuilder
    func hudCapsuleSurface(style: BottomHUDView.Style, opaque: Bool) -> some View {
        switch style {
        case .inline:
            background(opaque ? Color(white: 0.14) : Color.white.opacity(0.06), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.white.opacity(opaque ? 0.16 : 0.08), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        case .minimalStrip:
            background(Color.black.opacity(opaque ? 0.88 : 0.62), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.white.opacity(opaque ? 0.20 : 0.10), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        case .floating:
            if opaque {
                background(Color(white: 0.14), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
            } else {
                glassEffectCompat(tint: .black.opacity(0.38), interactive: true, in: Capsule())
            }
        }
    }
}
