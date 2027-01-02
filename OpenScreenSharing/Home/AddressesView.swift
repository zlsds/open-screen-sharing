import Perception
import SwiftUI

struct AddressesView: View {
    @Binding var endpoints: [ComputerEndpoint]
    let computerName: String
    let remoteProtocol: RemoteProtocol
    let usesHighPerformance: Bool
    let trustedFingerprint: String
    let credentials: SessionCredentials?
    var setupNext: (() -> Void)?
    #if os(macOS)
    var setupBack: (() -> Void)?

    private struct EditingEndpoint: Identifiable {
        let endpoint: ComputerEndpoint
        let isNew: Bool

        var id: UUID { endpoint.id }
    }
    #endif

    @Environment(NearbyBrowser.self) private var nearby
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var isAdding = false
    #else
    @State private var editing: EditingEndpoint?
    #endif
    @State private var newEndpoint = ComputerEndpoint(
        address: ComputerAddress(host: ""),
        networkConfiguration: .defaultConfiguration(for: .privateNetwork)
    )
    @State private var suggested: [ComputerAddress] = []
    @State private var tailscaleSuggestedHosts: Set<String> = []
    @State private var isSearching = false
    @State private var latencies: [UUID: AddressLatencyResult] = [:]
    @State private var isTestingLatency = false
    @State private var latencyTask: Task<Void, Never>?
    @State private var probeGeneration: UInt64 = 0
    @State private var pathObserverID: UUID?

    private var availableSuggestions: [ComputerAddress] {
        suggested.filter { candidate in
            !endpoints.contains { $0.address.matches(candidate) }
        }
    }

    var body: some View {
        WithPerceptionTracking {
            SheetForm(Text("Addresses & Networks")) {
                Section {
                    ForEach(endpoints) { endpoint in
                        endpointRow(for: endpoint)
                            .contextMenu {
                                if endpoints.count > 1 {
                                    Button(role: .destructive) {
                                        removeEndpoint(id: endpoint.id)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                            #if os(iOS)
                            .swipeActions(edge: .trailing) {
                                if endpoints.count > 1 {
                                    Button(role: .destructive) {
                                        removeEndpoint(id: endpoint.id)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                            #endif
                    }
                    .onMove { source, destination in
                        endpoints.move(fromOffsets: source, toOffset: destination)
                    }
                } header: {
                    HStack(spacing: 12) {
                        Text("Addresses")
                        Spacer()
                        Button {
                            testLatencies()
                        } label: {
                            if isTestingLatency {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("Test Response")
                            }
                        }
                        .font(.subheadline)
                        .textCase(nil)
                        .disabled(endpoints.isEmpty || isTestingLatency)
                        Button("Add") {
                            newEndpoint = ComputerEndpoint(
                                address: ComputerAddress(host: "", port: remoteProtocol.defaultPort),
                                networkConfiguration: .defaultConfiguration(for: .privateNetwork)
                            )
                            #if os(iOS)
                            isAdding = true
                            #else
                            editing = EditingEndpoint(endpoint: newEndpoint, isNew: true)
                            #endif
                        }
                        .font(.subheadline)
                        .textCase(nil)
                    }
                }

                Section {
                    ForEach(availableSuggestions, id: \.self) { candidate in
                        let suggestedConfig = suggestedNetworkConfiguration(for: candidate)
                        Button {
                            withAnimation {
                                endpoints.append(
                                    ComputerEndpoint(
                                        address: candidate,
                                        networkConfiguration: suggestedConfig
                                    )
                                )
                            }
                        } label: {
                            HStack(spacing: 12) {
                                EndpointRow(
                                    endpoint: ComputerEndpoint(
                                        address: candidate,
                                        networkConfiguration: suggestedConfig
                                    ),
                                    remoteProtocol: remoteProtocol,
                                    usesHighPerformance: usesHighPerformance
                                )
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(.tint)
                            }
                        }
                        #if os(macOS)
                        .buttonStyle(.plain)
                        #endif
                        .foregroundStyle(.primary)
                    }
                    if isSearching {
                        InlineProgress("Looking for Addresses…")
                    } else if availableSuggestions.isEmpty {
                        Text("No Addresses Found")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Suggested")
                }
            }
            #if os(iOS)
            .navigationDestinationCompat(isPresented: $isAdding) {
                AddressEditorView(
                    endpoint: $newEndpoint,
                    remoteProtocol: remoteProtocol,
                    usesHighPerformance: usesHighPerformance,
                    isNew: true,
                    onAdd: addEndpoint,
                    onDelete: nil
                )
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if let setupNext {
                        Button("Next", role: .confirm, action: setupNext)
                            .disabled(endpoints.isEmpty)
                    }
                }
            }
            #else
            .sheet(item: $editing) { item in
                NavigationStack {
                    if item.isNew {
                        AddressEditorView(
                            endpoint: $newEndpoint,
                            remoteProtocol: remoteProtocol,
                            usesHighPerformance: usesHighPerformance,
                            isNew: true,
                            onAdd: addEndpoint,
                            onDelete: nil
                        )
                    } else {
                        AddressEditorView(
                            endpoint: binding(for: item.endpoint),
                            remoteProtocol: remoteProtocol,
                            usesHighPerformance: usesHighPerformance,
                            isNew: false,
                            onAdd: nil,
                            onDelete: endpoints.count > 1 ? { removeEndpoint(id: item.id) } : nil
                        )
                    }
                }
            }
            .toolbar {
                if let setupNext {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Back") {
                            if let setupBack {
                                setupBack()
                            } else {
                                dismiss()
                            }
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Next", role: .confirm, action: setupNext)
                            .disabled(endpoints.isEmpty)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", role: .confirm) { dismiss() }
                    }
                }
            }
            #endif
            .task {
                pathObserverID = NetworkPathMonitor.shared.addObserver { _, previous in
                    guard previous != nil else { return }
                    invalidateLatencyResults()
                }
                await discoverSuggestions()
            }
            .onDisappear {
                if let id = pathObserverID {
                    pathObserverID = nil
                    NetworkPathMonitor.shared.removeObserver(id)
                }
                invalidateLatencyResults()
            }
        }
    }

    private func invalidateLatencyResults() {
        probeGeneration &+= 1
        latencyTask?.cancel()
        latencyTask = nil
        latencies.removeAll()
        isTestingLatency = false
    }

    private func testLatencies() {
        latencyTask?.cancel()
        probeGeneration &+= 1
        let expectedGeneration = probeGeneration
        isTestingLatency = true
        latencies.removeAll()
        let currentProtocol = remoteProtocol
        let currentPath = NetworkPathMonitor.shared.currentPath
        let targets = endpoints.map { (id: $0.id, address: $0.address) }
        guard currentProtocol == .vnc else {
            for target in targets {
                latencies[target.id] = .unmeasured
            }
            isTestingLatency = false
            latencyTask = nil
            return
        }
        latencyTask = Task {
            let knownNonApple = NonAppleServerStore.shared.all()
            // AvailabilityProbe.Coordinator caps global concurrent probes at 3.
            await withTaskGroup(of: (UUID, ComputerAddress, AvailabilityProbe.Result, Bool).self) { group in
                for target in targets {
                    let key = "\(target.address.host.lowercased()):\(target.address.port)"
                    if knownNonApple.contains(key) {
                        latencies[target.id] = .rateLimited
                        continue
                    }
                    group.addTask {
                        let result = await AvailabilityProbe.probe(target.address, remoteProtocol: .vnc)
                        let unverified = VerifiedRouteRegistry.shared.isPathUnverified(address: target.address, on: currentPath)
                        return (target.id, target.address, result, unverified)
                    }
                }
                for await (id, address, result, unverified) in group {
                    guard !Task.isCancelled, probeGeneration == expectedGeneration else { break }
                    switch result.answer {
                    case .mac:
                        if let ms = result.latencyMs {
                            latencies[id] = .measured(ms: ms, sampledAt: result.sampledAt, pathUnverified: unverified)
                        } else {
                            latencies[id] = .unmeasured
                        }
                    case .otherServer:
                        NonAppleServerStore.shared.insert("\(address.host.lowercased()):\(address.port)")
                        if let ms = result.latencyMs {
                            latencies[id] = .measured(ms: ms, sampledAt: result.sampledAt, pathUnverified: unverified)
                        } else {
                            latencies[id] = .rateLimited
                        }
                    case .nothing:
                        latencies[id] = .timeout
                    }
                }
            }
            if !Task.isCancelled, probeGeneration == expectedGeneration {
                isTestingLatency = false
                latencyTask = nil
            }
        }
    }

    @ViewBuilder
    private func endpointRow(for endpoint: ComputerEndpoint) -> some View {
        #if os(macOS)
        Button {
            editing = EditingEndpoint(endpoint: endpoint, isNew: false)
        } label: {
            HStack(spacing: 8) {
                EndpointRow(
                    endpoint: endpoint,
                    remoteProtocol: remoteProtocol,
                    usesHighPerformance: usesHighPerformance,
                    latency: latencies[endpoint.id]
                )
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #else
        NavigationLink {
            AddressEditorView(
                endpoint: binding(for: endpoint),
                remoteProtocol: remoteProtocol,
                usesHighPerformance: usesHighPerformance,
                isNew: false,
                onAdd: nil,
                onDelete: endpoints.count > 1 ? { removeEndpoint(id: endpoint.id) } : nil
            )
        } label: {
            EndpointRow(
                endpoint: endpoint,
                remoteProtocol: remoteProtocol,
                usesHighPerformance: usesHighPerformance,
                latency: latencies[endpoint.id]
            )
        }
        #endif
    }

    private func addEndpoint(_ added: ComputerEndpoint) {
        if !endpoints.contains(where: { $0.address.matches(added.address) }) {
            endpoints.append(added)
        }
    }

    private func binding(for endpoint: ComputerEndpoint) -> Binding<ComputerEndpoint> {
        Binding(
            get: { endpoints.first { $0.id == endpoint.id } ?? endpoint },
            set: { updated in
                if let index = endpoints.firstIndex(where: { $0.id == endpoint.id }) {
                    if endpoints[index].address != updated.address {
                        latencies.removeValue(forKey: endpoint.id)
                    }
                    endpoints[index] = updated
                }
            }
        )
    }

    private func removeEndpoint(id: UUID) {
        guard endpoints.count > 1 else { return }
        withAnimation {
            endpoints.removeAll { $0.id == id }
        }
    }

    private func suggestedNetworkConfiguration(for candidate: ComputerAddress) -> NetworkConfiguration {
        if tailscaleSuggestedHosts.contains(candidate.host.lowercased()) {
            return .defaultConfiguration(for: .tailscale)
        }
        return .defaultConfiguration(for: candidate.kind)
    }

    private static func knownTailnetSuffixHints(from computers: [Computer]) -> [String] {
        var seen: Set<String> = []
        var suffixes: [String] = []
        for computer in computers {
            for endpoint in computer.endpoints {
                if let suffix = endpoint.address.tailnetSuffix, seen.insert(suffix).inserted {
                    suffixes.append(suffix)
                }
            }
        }
        return suffixes
    }

    private func discoverSuggestions() async {
        isSearching = true
        let snapshot = endpoints
        let sshHost =
            (snapshot.first { $0.address.kind == .privateNetwork } ?? snapshot.first { $0.address.kind != .tailscale })?.address.host
        let tailnetHints = Self.knownTailnetSuffixHints(from: ComputerStore.shared.computers)
        async let tailscaleFound = ServerProber.suggestTailscaleAddresses(
            name: computerName,
            endpoints: snapshot,
            remoteProtocol: remoteProtocol,
            trustedFingerprint: trustedFingerprint,
            sshHost: sshHost,
            credentials: credentials,
            tailnetSuffixHints: tailnetHints
        )
        async let nearbyFound = discoverNearbyAddresses(existing: snapshot)
        let (tailscaleAddresses, nearbyAddresses) = await (tailscaleFound, nearbyFound)
        guard !Task.isCancelled else { return }
        tailscaleSuggestedHosts = Set(tailscaleAddresses.map { $0.host.lowercased() })
        let combined = tailscaleAddresses + nearbyAddresses
        var unique: [ComputerAddress] = []
        for address in combined where !unique.contains(where: { $0.matches(address) }) {
            unique.append(address)
        }
        suggested = unique
        isSearching = false
    }

    private func discoverNearbyAddresses(existing: [ComputerEndpoint]) async -> [ComputerAddress] {
        guard !trustedFingerprint.isEmpty else { return [] }
        let candidates = nearby.computers
            .filter { $0.remoteProtocol == remoteProtocol }
            .compactMap(\.address)
            .filter { candidate in !existing.contains { $0.address.matches(candidate) } }
        guard !candidates.isEmpty else { return [] }
        let protocolType = remoteProtocol
        let expectedFingerprint = trustedFingerprint
        return await withTaskGroup(of: ComputerAddress?.self) { group in
            for candidate in candidates {
                group.addTask {
                    guard case .success(let probed) = await ServerProber.probe(
                        host: candidate.host, port: candidate.port, remoteProtocol: protocolType
                    ),
                        !probed.fingerprint.isEmpty,
                        probed.fingerprint.caseInsensitiveCompare(expectedFingerprint) == .orderedSame
                    else { return nil }
                    return probed.address
                }
            }
            var matched: [ComputerAddress] = []
            for await item in group {
                if let item { matched.append(item) }
            }
            return matched
        }
    }
}

nonisolated enum AddressLatencyResult: Equatable, Sendable {
    case measured(ms: Int, sampledAt: Date, pathUnverified: Bool)
    case timeout
    case unmeasured
    case rateLimited
}

private struct EndpointRow: View {
    let endpoint: ComputerEndpoint
    let remoteProtocol: RemoteProtocol
    let usesHighPerformance: Bool
    var latency: AddressLatencyResult? = nil

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()

    var body: some View {
        HStack(spacing: 12) {
            EndpointIcon(
                kind: endpoint.address.kind,
                quality: endpoint.networkConfiguration.quality,
                usesHighPerformance: usesHighPerformance
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: endpoint.address.description(defaultPort: remoteProtocol.defaultPort))
                    .lineLimit(1)
                Text(endpoint.networkSummary(usesHighPerformance: usesHighPerformance))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let latency {
                latencyPill(for: latency)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func latencyPill(for result: AddressLatencyResult) -> some View {
        let (label, color, a11y): (String, Color, String) = {
            switch result {
            case let .measured(ms, sampledAt, pathUnverified):
                let time = Self.timeFormatter.string(from: sampledAt)
                let text = pathUnverified ? "~\(ms) ms" : "\(ms) ms"
                let tint: Color = pathUnverified ? .secondary : (ms < 40 ? .green : (ms < 120 ? .orange : .red))
                let description = pathUnverified
                    ? "Service response \(ms) milliseconds, path unverified, sampled at \(time)"
                    : "Service response \(ms) milliseconds, sampled at \(time)"
                return (text, tint, description)
            case .timeout:
                return ("Timeout", .secondary, "Service response timed out")
            case .unmeasured:
                return ("—", .secondary, "Service response unmeasured")
            case .rateLimited:
                return ("—", .secondary, "Service response unmeasured, non-Apple VNC rate limited")
            }
        }()
        Text(verbatim: label)
            .font(.system(.caption2, design: .monospaced).weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize()
            .accessibilityLabel(Text(verbatim: a11y))
            .help(Text(verbatim: a11y))
    }
}

private struct EndpointIcon: View {
    let kind: AddressKind
    let quality: NetworkQuality
    let usesHighPerformance: Bool

    var body: some View {
        Group {
            if kind == .tailscale {
                Image("TailscaleLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
            } else if usesHighPerformance ? quality == .localNetwork : kind == .privateNetwork {
                Image(systemName: "wifi")
            } else {
                Image(systemName: "globe")
            }
        }
        .font(.body)
        .foregroundStyle(.tint)
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

private struct AddressEditorView: View {
    @Binding var endpoint: ComputerEndpoint
    let remoteProtocol: RemoteProtocol
    let usesHighPerformance: Bool
    let isNew: Bool
    let onAdd: ((ComputerEndpoint) -> Void)?
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    private let initialAddressKind: AddressKind
    private let initialNetworkConfiguration: NetworkConfiguration
    @State private var addressText: String
    @State private var customizedNetwork = false
    @State private var invalidAddress = false
    @FocusState private var isAddressFocused: Bool

    init(
        endpoint: Binding<ComputerEndpoint>,
        remoteProtocol: RemoteProtocol,
        usesHighPerformance: Bool,
        isNew: Bool,
        onAdd: ((ComputerEndpoint) -> Void)?,
        onDelete: (() -> Void)?
    ) {
        _endpoint = endpoint
        self.remoteProtocol = remoteProtocol
        self.usesHighPerformance = usesHighPerformance
        self.isNew = isNew
        self.onAdd = onAdd
        self.onDelete = onDelete
        self.initialAddressKind = endpoint.wrappedValue.address.kind
        self.initialNetworkConfiguration = endpoint.wrappedValue.networkConfiguration
        _addressText = State(
            initialValue: isNew ? "" : endpoint.wrappedValue.address.description(defaultPort: remoteProtocol.defaultPort)
        )
    }

    private var trimmedAddress: String {
        addressText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var bandwidthRange: ClosedRange<Double> {
        let range = NetworkConfiguration.bandwidthRangeMbps
        return Double(range.lowerBound)...Double(range.upperBound)
    }

    private var bandwidth: Binding<Double> {
        Binding {
            Double(endpoint.networkConfiguration.bandwidthMbps)
        } set: {
            customizedNetwork = true
            endpoint.networkConfiguration.internetBandwidthMbps = Int($0.rounded())
        }
    }

    var body: some View {
        SheetForm(isNew ? Text("New Address") : Text("Edit Address")) {
            Section {
                LabeledContentCompat("Server Address") {
                    TextField("Server Address", text: $addressText, prompt: Text("Hostname"))
                        .multilineTextAlignment(.trailing)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .focused($isAddressFocused)
                        .submitLabel(.done)
                        .onSubmit(commit)
                        .onChangeCompat(of: addressText) { newValue in
                            invalidAddress = false
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard let parsed = ConnectionTarget.endpoint(parsing: Substring(trimmed)) else { return }
                            let updated = ComputerAddress(host: parsed.host, port: parsed.port ?? remoteProtocol.defaultPort)
                            applyAddressChange(updated)
                        }
                }
                if usesHighPerformance {
                    Picker(
                        "Network Quality",
                        selection: Binding(
                            get: { endpoint.networkConfiguration.quality },
                            set: {
                                customizedNetwork = true
                                endpoint.networkConfiguration.quality = $0
                            }
                        )
                    ) {
                        Text("Local Network").tag(NetworkQuality.localNetwork)
                        Text("Internet").tag(NetworkQuality.internet)
                    }
                    .pickerStyle(.menu)
                    if endpoint.networkConfiguration.quality == .localNetwork {
                        Picker(
                            String(localized: "Stream Mode", table: "LocalOptimizations"),
                            selection: Binding(
                                get: { endpoint.networkConfiguration.resolvedStreamBandMode },
                                set: {
                                    customizedNetwork = true
                                    endpoint.networkConfiguration.streamBandMode = $0
                                }
                            )
                        ) {
                            ForEach(StreamBandMode.allCases) { mode in
                                Text(String(localized: mode.title, table: "LocalOptimizations")).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        Picker(
                            String(localized: "Bitrate Limit", table: "LocalOptimizations"),
                            selection: Binding(
                                get: { endpoint.networkConfiguration.localBitrateCapMbps },
                                set: {
                                    customizedNetwork = true
                                    endpoint.networkConfiguration.localBitrateCapMbps = $0
                                }
                            )
                        ) {
                            Text(String(localized: "Auto (Unlimited)", table: "LocalOptimizations")).tag(Optional<Int>.none)
                            ForEach(NetworkConfiguration.localBitrateCapPresetsMbps, id: \.self) { mbps in
                                Text("\(mbps) Mbps").tag(Optional(mbps))
                            }
                        }
                        .pickerStyle(.menu)
                    } else if endpoint.networkConfiguration.quality == .internet {
                        Toggle(
                            "High Definition",
                            isOn: Binding(
                                get: { endpoint.networkConfiguration.internetHighDefinition },
                                set: {
                                    customizedNetwork = true
                                    endpoint.networkConfiguration.internetHighDefinition = $0
                                }
                            )
                        )
                        if endpoint.networkConfiguration.internetHighDefinition {
                            VStack {
                                LabeledContentCompat("Network Bandwidth") {
                                    Text("\(endpoint.networkConfiguration.bandwidthMbps) Mbps")
                                        .monospacedDigit()
                                }
                                Slider(value: bandwidth, in: bandwidthRange, step: 1) {
                                    Text("Network Bandwidth")
                                } minimumValueLabel: {
                                    Text(verbatim: String(NetworkConfiguration.bandwidthRangeMbps.lowerBound))
                                        .monospacedDigit()
                                } maximumValueLabel: {
                                    Text(verbatim: String(NetworkConfiguration.bandwidthRangeMbps.upperBound))
                                        .monospacedDigit()
                                }
                                #if os(macOS)
                                .labelsHidden()
                                #endif
                                .accessibilityValue(Text("\(endpoint.networkConfiguration.bandwidthMbps) Mbps"))
                            }
                            Toggle(
                                String(localized: "4:4:4 Full Chroma", table: "LocalOptimizations"),
                                isOn: Binding(
                                    get: { endpoint.networkConfiguration.resolvedInternetFullChroma },
                                    set: {
                                        customizedNetwork = true
                                        endpoint.networkConfiguration.internetFullChroma = $0
                                    }
                                )
                            )
                        }
                    }
                }
            } footer: {
                if invalidAddress {
                    Text("Enter a valid server address.")
                        .foregroundStyle(.red)
                } else if usesHighPerformance, endpoint.networkConfiguration.quality == .localNetwork {
                    Text("Auto uses 4-Band 4:4:4 on direct local networks and Single-Band low latency over proxy tunnels.", tableName: "LocalOptimizations")
                } else if usesHighPerformance, endpoint.networkConfiguration.quality == .internet, endpoint.networkConfiguration.internetHighDefinition {
                    Text("High Definition uses 4:2:0 by default for smoother streaming over Tailscale and the internet. Enable 4:4:4 Full Chroma for sharper colored text on fast, stable links.", tableName: "LocalOptimizations")
                }
            }
            if !isNew, let onDelete {
                Section {
                    Button("Delete Address", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                    .formRowButtonStyleCompat()
                }
            }
        }
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isNew {
                    Button("Add", role: .confirm, action: commit)
                        .disabled(trimmedAddress.isEmpty)
                }
            }
        }
        #else
        .toolbar {
            if isNew {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add", role: .confirm, action: commit)
                        .disabled(trimmedAddress.isEmpty)
                }
            } else {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", role: .confirm, action: commit)
                }
            }
        }
        #endif
        .onAppear {
            if isNew {
                isAddressFocused = true
            }
        }
    }

    private func applyAddressChange(_ updated: ComputerAddress) {
        endpoint.address = updated
        guard !customizedNetwork else { return }
        if isNew || updated.kind != initialAddressKind {
            endpoint.networkConfiguration = .defaultConfiguration(for: updated.kind)
        } else {
            endpoint.networkConfiguration = initialNetworkConfiguration
        }
    }

    private func commit() {
        guard let parsed = ConnectionTarget.endpoint(parsing: Substring(trimmedAddress)) else {
            invalidAddress = true
            isAddressFocused = true
            return
        }
        let updatedAddress = ComputerAddress(host: parsed.host, port: parsed.port ?? remoteProtocol.defaultPort)
        applyAddressChange(updatedAddress)
        if isNew {
            onAdd?(endpoint)
            dismiss()
        } else {
            #if os(macOS)
            dismiss()
            #endif
        }
    }
}

extension ComputerEndpoint {
    func networkSummary(usesHighPerformance: Bool) -> String {
        let kind = address.kind
        guard usesHighPerformance else {
            switch kind {
            case .privateNetwork: return String(localized: "Local Network")
            case .tailscale: return "Tailscale"
            case .publicNetwork: return String(localized: "Internet")
            }
        }
        switch networkConfiguration.quality {
        case .localNetwork:
            let local = String(localized: "Local Network")
            let base = kind == .tailscale ? "Tailscale · \(local)" : local
            let mode = String(localized: networkConfiguration.resolvedStreamBandMode.shortTitle, table: "LocalOptimizations")
            if let cap = networkConfiguration.resolvedLocalBitrateCapMbps {
                return "\(base) · \(mode) · \(cap) Mbps"
            }
            return "\(base) · \(mode)"
        case .internet:
            if networkConfiguration.internetHighDefinition {
                let prefix = kind == .tailscale ? "Tailscale" : String(localized: "Internet")
                let hd = String(localized: "High Definition")
                let rate = String(localized: "\(networkConfiguration.bandwidthMbps) Mbps")
                let chroma = networkConfiguration.resolvedInternetFullChroma ? "4:4:4" : "4:2:0"
                return "\(prefix) · \(hd) · \(rate) · \(chroma)"
            }
            let internet = String(localized: "Internet")
            return kind == .tailscale ? "Tailscale · \(internet)" : internet
        }
    }
}
