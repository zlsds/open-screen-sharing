import Foundation
import Perception
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct DiagnosticsView: View {
    private enum FeedTab: String, CaseIterable, Identifiable {
        case events
        case logs

        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .events: "Events"
            case .logs: "Logs"
            }
        }
    }

    private static let eventCategories: [String] = [
        "All",
        "keyboard",
        "biometric",
        "clipboard",
        "cursor",
        "session",
    ]

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private let settings = AppSettings.shared
    private let server = DiagnosticsServer.shared

    @State private var feedTab: FeedTab = .events
    @State private var selectedCategory = "All"
    @State private var snapshot: DiagnosticSnapshot?
    @State private var sessions: [DiagnosticSessionMetrics] = []
    @State private var events: [DiagnosticEvent] = []
    @State private var logs: [DiagnosticLogEntry] = []
    @State private var cachedReportText = ""
    @State private var copiedURL: String?
    @State private var copiedURLTask: Task<Void, Never>?
    @State private var copiedReport = false
    @State private var copiedReportTask: Task<Void, Never>?

    var body: some View {
        WithPerceptionTracking {
            Form {
                liveLinkSection
                activeSessionsSection
                eventsAndLogsSection
                exportAndActionsSection
            }
            #if os(macOS)
            .formStyle(.grouped)
            .unboundedFormWidth()
            #else
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("Diagnostics & Logs")
            .task {
                refreshSnapshot()
                while !Task.isCancelled {
                    try? await Task.sleep(seconds: 1)
                    guard !Task.isCancelled else { break }
                    refreshSnapshot()
                }
            }
            .onDisappear {
                copiedURLTask?.cancel()
                copiedReportTask?.cancel()
            }
        }
    }

    // MARK: - Live Two-End Telemetry Link

    private var liveLinkSection: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { settings.collectDiagnostics },
                    set: { enabled in
                        settings.collectDiagnostics = enabled
                        Diagnostics.shared.isEnabled = enabled
                        refreshSnapshot()
                    }
                )
            ) {
                Label("Collect Diagnostic Logs", systemImage: "doc.text.magnifyingglass")
            }

            Toggle(
                isOn: Binding(
                    get: { settings.liveDiagnosticsServer },
                    set: { enabled in
                        settings.liveDiagnosticsServer = enabled
                        server.setEnabled(enabled)
                        refreshSnapshot()
                    }
                )
            ) {
                Label("Live Debug Link (LAN / Tailscale)", systemImage: "antenna.radiowaves.left.and.right")
            }

            if server.isRunning {
                HStack(spacing: 8) {
                    Circle()
                        .fill(.green)
                        .frame(width: 8, height: 8)
                    Text("Running on port \(String(server.port))")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.green)
                    Spacer()
                    if !server.authToken.isEmpty {
                        Text(verbatim: "token:\(String(server.authToken.prefix(6)))…")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                if server.reachableURLs.isEmpty {
                    Text("No private LAN or Tailscale address detected. Connect to Wi-Fi or Tailscale and tap Refresh IPs.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(server.reachableURLs, id: \.self) { rawURL in
                        let cleanURL = Self.cleanSnapshotURL(for: rawURL)
                        let curlCommand = Self.curlCommand(for: cleanURL, token: server.authToken)
                        let isCopied = copiedURL == curlCommand
                        HStack(alignment: .center, spacing: 10) {
                            Text(verbatim: cleanURL)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button {
                                copyURL(curlCommand)
                            } label: {
                                Label(isCopied ? "Copied" : "Copy curl", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(isCopied ? Color.green : Color.accentColor)
                        }
                        .padding(.vertical, 2)
                    }
                }

                Button {
                    server.refreshAddresses()
                } label: {
                    Label("Refresh IPs", systemImage: "arrow.clockwise")
                }
                .formRowButtonStyleCompat()

                Button {
                    server.rotateToken()
                } label: {
                    Label("Rotate Token", systemImage: "key.fill")
                }
                .formRowButtonStyleCompat()
            }

            if let error = server.lastError, !error.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(verbatim: error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Live Debug Link")
        } footer: {
            Text("Access live metrics, auto-keyboard traces, Face ID events, and session logs from your Mac over Wi-Fi or Tailscale. Only private LAN/Tailscale addresses are accepted, and passwords or clipboard text are never recorded.")
        }
    }

    // MARK: - Active Session Telemetry

    private var activeSessionsSection: some View {
        Section("Active Session Telemetry") {
            if sessions.isEmpty {
                Label("No active session", systemImage: "display")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(sessions, id: \.sessionID) { session in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: session.title.isEmpty ? session.sessionID : session.title)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(verbatim: Self.timeFormatter.string(from: session.updatedAt))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }

                        VStack(spacing: 4) {
                            metricRow("Encoding", value: session.encoding ?? "—")
                            metricRow("FPS (Shown / Ready)", value: Self.fpsText(shown: session.shownFPS, ready: session.readyFPS))
                            metricRow(
                                "Est. Delay (RTT/2 / Remote / Device)",
                                value: Self.latencyText(network: session.networkMs, remote: session.remoteMs, device: session.deviceMs),
                                valueColor: Self.latencyColor(network: session.networkMs, remote: session.remoteMs, device: session.deviceMs)
                            )
                            metricRow("Bitrate", value: Self.bitrateText(session.bitsPerSecond))
                            if let loss = session.loss {
                                metricRow(
                                    "Packet Loss",
                                    value: String(format: "%.1f%%", loss * 100),
                                    valueColor: Self.lossColor(loss)
                                )
                            }
                            metricRow(
                                "Stutters",
                                value: "\(session.stutters)",
                                valueColor: Self.stutterColor(session.stutters)
                            )
                        }
                        .font(.system(.caption, design: .monospaced))
                        .monospacedDigit()
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func metricRow(_ label: LocalizedStringKey, value: String, valueColor: Color = .primary) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .foregroundStyle(valueColor)
        }
    }

    // MARK: - Recent Events & Logs

    private var eventsAndLogsSection: some View {
        Section {
            Picker("Feed", selection: $feedTab) {
                ForEach(FeedTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if feedTab == .events {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Self.eventCategories, id: \.self) { category in
                            let selected = selectedCategory == category
                            Button {
                                selectedCategory = category
                            } label: {
                                Text(verbatim: category)
                                    .font(.caption.weight(selected ? .semibold : .regular))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .foregroundStyle(selected ? Color.white : Color.primary)
                                    .background(
                                        selected ? Color.accentColor : Color.secondary.opacity(0.15),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 2)
                }

                let displayedEvents = filteredEvents
                if displayedEvents.isEmpty {
                    Text("No diagnostic events recorded yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(displayedEvents) { entry in
                                eventRow(entry)
                                Divider()
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(minHeight: 140, maxHeight: 300)
                }
            } else {
                if logs.isEmpty {
                    Text("No session logs recorded yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(logs.reversed())) { entry in
                                logRow(entry)
                                Divider()
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(minHeight: 140, maxHeight: 300)
                }
            }
        } header: {
            HStack {
                Text("Recent Events & Logs")
                Spacer()
                Text(verbatim: feedTab == .events ? "\(filteredEvents.count)" : "\(logs.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        } footer: {
            if let snapshot {
                Text(verbatim: "\(snapshot.deviceModel) · \(snapshot.osVersion) · v\(snapshot.appVersion) (\(snapshot.appBuild))")
            }
        }
    }

    private var filteredEvents: [DiagnosticEvent] {
        let newestFirst = Array(events.reversed())
        guard selectedCategory != "All" else { return newestFirst }
        return newestFirst.filter { $0.category.caseInsensitiveCompare(selectedCategory) == .orderedSame }
    }

    private func eventRow(_ entry: DiagnosticEvent) -> some View {
        let fieldSummary = entry.fields
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: Self.timeFormatter.string(from: entry.timestamp))
                    .foregroundStyle(.secondary)
                Text(verbatim: entry.category)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .foregroundStyle(Self.categoryColor(entry.category))
                    .background(
                        Self.categoryColor(entry.category).opacity(0.15),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
                Text(verbatim: entry.event)
                    .fontWeight(.semibold)
                    .lineLimit(1)
            }
            if !fieldSummary.isEmpty {
                Text(verbatim: fieldSummary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(.caption2, design: .monospaced))
        .textSelection(.enabled)
    }

    private func logRow(_ entry: DiagnosticLogEntry) -> some View {
        let levelText = Self.logLevelLabel(entry.level)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(verbatim: Self.timeFormatter.string(from: entry.timestamp))
                    .foregroundStyle(.secondary)
                Text(verbatim: levelText)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(Self.logLevelColor(entry.level))
            }
            Text(verbatim: entry.message)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(.caption2, design: .monospaced))
        .textSelection(.enabled)
    }

    // MARK: - Export & Actions

    private var exportAndActionsSection: some View {
        Section("Export & Actions") {
            Button {
                copyReport()
            } label: {
                if copiedReport {
                    Label("Copied Diagnostic Report", systemImage: "checkmark")
                        .foregroundStyle(.green)
                } else {
                    Label("Copy Diagnostic Report", systemImage: "doc.on.doc")
                }
            }
            .formRowButtonStyleCompat()

            if #available(iOS 16, macOS 13, *) {
                ShareLink(item: cachedReportText.isEmpty ? Diagnostics.shared.exportReportText() : cachedReportText) {
                    Label("Share Report", systemImage: "square.and.arrow.up")
                }
                .formRowButtonStyleCompat()
            } else {
                Button {
                    copyReport()
                } label: {
                    Label("Share Report (Copy Text)", systemImage: "square.and.arrow.up")
                }
                .formRowButtonStyleCompat()
            }

            Button(role: .destructive) {
                Diagnostics.shared.clear()
                refreshSnapshot()
            } label: {
                Label {
                    Text("Clear Logs")
                } icon: {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                }
            }
            .formRowButtonStyleCompat()
        }
    }

    // MARK: - Actions & Refresh

    private func refreshSnapshot() {
        let current = Diagnostics.shared.snapshot()
        let latestEvents = Diagnostics.shared.recentEvents(limit: 120)
        let latestLogs = Diagnostics.shared.recentLogs(limit: 120)
        let shouldRefreshReport =
            cachedReportText.isEmpty
            || current.sessions != sessions
            || latestEvents.count != events.count
            || latestLogs.count != logs.count
            || latestEvents.last?.id != events.last?.id
            || latestLogs.last?.id != logs.last?.id

        snapshot = current
        sessions = current.sessions
        events = latestEvents
        logs = latestLogs
        if shouldRefreshReport {
            cachedReportText = Diagnostics.shared.exportReportText()
        }
    }

    private func copyURL(_ url: String) {
        ClipboardAccess.shared.writeSensitiveLocal(url)
        copiedURL = url
        copiedURLTask?.cancel()
        copiedURLTask = Task {
            try? await Task.sleep(seconds: 1.8)
            guard !Task.isCancelled else { return }
            if copiedURL == url {
                copiedURL = nil
            }
        }
    }

    private func copyReport() {
        let report = Diagnostics.shared.exportReportText()
        cachedReportText = report
        ClipboardAccess.shared.writeSensitiveLocal(report)
        copiedReport = true
        copiedReportTask?.cancel()
        copiedReportTask = Task {
            try? await Task.sleep(seconds: 1.8)
            guard !Task.isCancelled else { return }
            copiedReport = false
        }
    }

    // MARK: - Formatting Helpers

    private static func cleanSnapshotURL(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        let base = stripped.hasSuffix("/") ? String(stripped.dropLast()) : stripped
        return base.hasSuffix("/snapshot") ? base : "\(base)/snapshot"
    }

    private static func curlCommand(for url: String, token: String) -> String {
        guard !token.isEmpty else { return "curl -sS \(url)" }
        return "curl -sS -H \"X-OSS-Token: \(token)\" \(url)"
    }

    private static func fpsText(shown: Double?, ready: Double?) -> String {
        switch (shown, ready) {
        case let (shown?, ready?):
            String(format: "%.0f / %.0f fps", shown, ready)
        case let (shown?, nil):
            String(format: "%.0f fps", shown)
        case let (nil, ready?):
            String(format: "— / %.0f fps", ready)
        case (nil, nil):
            "—"
        }
    }

    private static func latencyText(network: Double?, remote: Double?, device: Double?) -> String {
        [network, remote, device]
            .map { value -> String in
                guard let value else { return "—" }
                return (0..<1).contains(value) ? "<1ms" : String(format: "%.0fms", value)
            }
            .joined(separator: " / ")
    }

    private static func latencyColor(network: Double?, remote: Double?, device: Double?) -> Color {
        guard network != nil || remote != nil || device != nil else { return .primary }
        let total = (network ?? 0) + (remote ?? 0) + (device ?? 0)
        if total >= 200 { return .red }
        if total >= 100 { return .orange }
        return .primary
    }

    private static func bitrateText(_ bitsPerSecond: Double?) -> String {
        guard let bitsPerSecond else { return "—" }
        if bitsPerSecond >= 1_000_000 {
            return String(format: "%.1f Mbps", bitsPerSecond / 1_000_000)
        }
        return String(format: "%.0f kbps", bitsPerSecond / 1000)
    }

    private static func lossColor(_ loss: Double) -> Color {
        if loss >= 0.05 { return .red }
        if loss >= 0.01 { return .orange }
        return .primary
    }

    private static func stutterColor(_ stutters: Int) -> Color {
        if stutters >= 10 { return .red }
        if stutters >= 1 { return .orange }
        return .primary
    }

    private static func categoryColor(_ category: String) -> Color {
        switch category.lowercased() {
        case "keyboard": .blue
        case "biometric": .purple
        case "clipboard": .teal
        case "cursor": .orange
        case "session": .green
        default: .secondary
        }
    }

    private static func logLevelLabel(_ level: Int32) -> String {
        switch level {
        case ..<0: "DEBUG"
        case ..<4: "INFO"
        case ..<8: "WARN"
        default: "ERROR"
        }
    }

    private static func logLevelColor(_ level: Int32) -> Color {
        switch level {
        case ..<0: .secondary
        case ..<4: .blue
        case ..<8: .orange
        default: .red
        }
    }
}
