import Perception
import SwiftUI

struct BottomHUDDisplay: Equatable, Sendable {
    enum StallState: Equatable, Sendable {
        case active(milliseconds: Double)
        case staticScreen
        case unmeasured
    }

    var latencyText: String
    var stallText: String
    var stallState: StallState
    var accessibilitySummary: String
}

enum BottomHUDFormatter {
    static let compactIconOnlyThreshold: CGFloat = 360

    static func usesCompactIconOnly(availableWidth: CGFloat) -> Bool {
        availableWidth < compactIconOnlyThreshold
    }

    static func format(
        figures: DebugInfoMonitor.Figures?,
        isStatic: Bool? = nil
    ) -> BottomHUDDisplay {
        let latencyText: String
        if let latency = DebugInfoView.estimatedLatency(from: figures), latency.isFinite, latency >= 0 {
            latencyText = (0..<1).contains(latency) ? "~<1ms" : String(format: "~%.0fms", latency)
        } else {
            latencyText = "--"
        }

        let effectiveStatic = isStatic ?? figures?.isPictureStatic ?? false
        let stallState: BottomHUDDisplay.StallState
        let stallText: String
        if effectiveStatic {
            stallState = .staticScreen
            stallText = String(localized: "Static")
        } else if let stallMs = figures?.activeMaxStallMilliseconds, stallMs.isFinite, stallMs >= 0 {
            stallState = .active(milliseconds: stallMs)
            stallText = (0..<1).contains(stallMs) ? "<1ms" : String(format: "%.0fms", stallMs)
        } else {
            stallState = .unmeasured
            stallText = "--"
        }

        let accessibilitySummary = String(
            localized: "Est. Frame Delay \(latencyText), Active Max Stall \(stallText)"
        )
        return BottomHUDDisplay(
            latencyText: latencyText,
            stallText: stallText,
            stallState: stallState,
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

    private static let latencyWarning = 100.0
    private static let latencySevere = 200.0
    private static let stallWarning = 2000.0 / 60.0
    private static let stallSevere = DebugInfoMonitor.stutter * 1000.0
    private static let lossWarning = 0.01
    private static let lossSevere = 0.05
    private static let stutterSevere = 10.0

    private var effectiveCompactIconOnly: Bool {
        if let availableWidth {
            return isCompactIconOnly || BottomHUDFormatter.usesCompactIconOnly(availableWidth: availableWidth)
        }
        return isCompactIconOnly
    }

    var body: some View {
        WithPerceptionTracking {
            let monitor = controller.debugInfo
            let figures = monitor.figures
            let display = BottomHUDFormatter.format(figures: figures)
            let latency = DebugInfoView.estimatedLatency(from: figures)
            let statusColor = healthColor(
                figures: figures,
                latency: latency,
                stallState: display.stallState,
                stutters: monitor.stutters
            )
            let stallColor = stallTextColor(for: display.stallState)

            let button = Button {
                withAnimation(.smoothCompat(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                if effectiveCompactIconOnly {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "gauge.with.dots.needle.67percent")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                            .offset(x: 4, y: -3)
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Color.black.opacity(0.76), in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .contentShape(Circle())
                } else {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                        Text(verbatim: display.latencyText)
                            .foregroundStyle(.white)
                        Text(verbatim: "·")
                            .foregroundStyle(.white.opacity(0.4))
                        Text(verbatim: display.stallText)
                            .foregroundStyle(stallColor)
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Color.black.opacity(0.76), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .contentShape(Capsule())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(isExpanded ? "Collapse Debug Panel" : "Expand Debug Panel"))
            .accessibilityValue(Text(verbatim: display.accessibilitySummary))

            if presentsPopover {
                button
                    .popover(isPresented: $isExpanded, arrowEdge: .bottom) {
                        DebugInfoView(
                            controller: controller,
                            externalExpanded: $isExpanded,
                            managesVisibility: false,
                            showsCompactPill: false
                        )
                        .padding(6)
                        .background(Color.black)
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
        if figures == nil, latency == nil {
            return .secondary
        }
        return .green
    }

    private func stallTextColor(for state: BottomHUDDisplay.StallState) -> Color {
        switch state {
        case .active(let ms):
            if ms >= Self.stallSevere { return .red }
            if ms >= Self.stallWarning { return .orange }
            return .white.opacity(0.9)
        case .staticScreen, .unmeasured:
            return .white.opacity(0.65)
        }
    }
}
