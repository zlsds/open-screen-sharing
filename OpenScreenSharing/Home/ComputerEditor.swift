import Libsharing
import Perception
import SwiftUI

struct ComputerEditor: View {
    let computer: Computer
    var setup: Setup?

    struct Setup {
        var credentials: SessionCredentials
        var server: ServerAuthentication?
        var connect: (SessionRoute) -> Void
        var close: () -> Void
        #if os(macOS)
        var back: (() -> Void)?
        #endif
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(NearbyBrowser.self) private var nearby
    #if os(macOS)
    @State private var isShowingAddresses = false
    #endif
    @State private var name: String
    @State private var endpoints: [ComputerEndpoint]
    @State private var setupStreamBandMode: StreamBandMode?
    @State private var authenticates: Bool
    @State private var username: String
    @State private var password: String
    @State private var choice: ServerChoice
    @State private var keepsAlive: Bool
    @State private var disablesUDP: Bool
    @State private var reversesScrolling: Bool
    @State private var preferPhysicalDisplay: Bool
    @State private var groupName: String
    @State private var wakeMAC: String
    @State private var relayEnabled: Bool
    @State private var relayPSK: String
    @State private var relayRFBPortText: String
    @State private var relayControlPortText: String
    @State private var relayVideoPortText: String
    @State private var relayAudioPortText: String
    @State private var showRelayPorts = false
    @State private var showManualRelayPSK = false
    @State private var isPairingRelay = false
    @State private var relayPairFeedback: RelayPairFeedback?
    @State private var relayPairTask: Task<Void, Never>?
    @State private var isWaking = false
    @State private var wakeFeedback: String?
    @State private var wakeTask: Task<Void, Never>?
    @State private var problem: Problem?
    @State private var alert: AlertState?
    @FocusState private var focusedField: Field?

    enum RelayPairFeedback: Equatable {
        case paired(reachable: Bool)
        case failed(String)
    }

    enum Field {
        case name
        case username
        case password
        case group
        case wakeMAC
        case relayPSK
    }

    enum Problem {
        case emptyName
        case invalidWakeMAC
    }

    init(computer: Computer, setup: Setup? = nil) {
        self.computer = computer
        self.setup = setup
        _name = State(initialValue: computer.displayName)
        _endpoints = State(initialValue: computer.endpoints)
        _authenticates = State(initialValue: computer.authenticates)
        _username = State(initialValue: computer.username)
        _password = State(initialValue: computer.password)
        _choice = State(initialValue: ServerChoice(computer))
        _keepsAlive = State(initialValue: computer.keepsAlive)
        _disablesUDP = State(initialValue: computer.disablesUDP)
        _reversesScrolling = State(initialValue: computer.reversesScrolling)
        _preferPhysicalDisplay = State(initialValue: computer.preferPhysicalDisplay)
        _groupName = State(initialValue: AppSettings.shared.group(for: computer.id) ?? "")
        _wakeMAC = State(initialValue: AppSettings.shared.wakeMAC(for: computer.id) ?? "")
        let relay = RelayPreferences.configuration(for: computer.id)
        _relayEnabled = State(initialValue: relay.enabled)
        _relayPSK = State(initialValue: relay.pskHex)
        _relayRFBPortText = State(initialValue: String(relay.effectiveRFBPort))
        _relayControlPortText = State(initialValue: String(relay.effectiveControlPort))
        _relayVideoPortText = State(initialValue: String(relay.effectiveVideoPort))
        _relayAudioPortText = State(initialValue: String(relay.effectiveAudioPort))
    }

    private var trimmedRelayPSK: String {
        relayPSK.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isRelayPSKValid: Bool {
        RelayPreferences.isValidPSK(trimmedRelayPSK)
    }

    private var canAutoPairRelay: Bool {
        authenticates && !trimmedUsername.isEmpty && !password.isEmpty && !effectiveEndpoints.isEmpty
    }

    private func parsedRelayPort(_ text: String, fallback: Int) -> Int {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            (1...65535).contains(value)
        else { return fallback }
        return value
    }

    private var currentRelayConfiguration: RelayConfiguration {
        RelayConfiguration(
            enabled: relayEnabled,
            pskHex: trimmedRelayPSK.lowercased(),
            rfbPort: parsedRelayPort(relayRFBPortText, fallback: RelayConfiguration.defaultRFBPort),
            controlPort: parsedRelayPort(relayControlPortText, fallback: RelayConfiguration.defaultControlPort),
            videoPort: parsedRelayPort(relayVideoPortText, fallback: RelayConfiguration.defaultVideoPort),
            audioPort: parsedRelayPort(relayAudioPortText, fallback: RelayConfiguration.defaultAudioPort)
        )
    }

    private var relayPortsSummary: String {
        let cfg = currentRelayConfiguration
        return "\(cfg.effectiveRFBPort) / \(cfg.effectiveControlPort) / \(cfg.effectiveVideoPort) / \(cfg.effectiveAudioPort)"
    }

    private var trimmedWakeMAC: String {
        wakeMAC.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isWakeMACValid: Bool {
        trimmedWakeMAC.isEmpty || WakeOnLAN.parseMAC(trimmedWakeMAC) != nil
    }

    private var trimmedUsername: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var effectiveEndpoints: [ComputerEndpoint] {
        guard setup != nil else { return endpoints }
        guard let setupStreamBandMode else { return computer.endpoints }
        return computer.endpoints.map { endpoint in
            var updated = endpoint
            if updated.networkConfiguration.quality == .localNetwork {
                updated.networkConfiguration.streamBandMode = setupStreamBandMode
            }
            return updated
        }
    }

    private var hasLocalNetworkEndpoint: Bool {
        effectiveEndpoints.contains { $0.networkConfiguration.quality == .localNetwork }
    }

    private var showsStreamMode: Bool {
        choice == .appleVNC && hasLocalNetworkEndpoint
    }

    private var uniformLocalStreamBandMode: StreamBandMode? {
        let modes = Set(
            effectiveEndpoints
                .filter { $0.networkConfiguration.quality == .localNetwork }
                .map(\.networkConfiguration.resolvedStreamBandMode)
        )
        return modes.count == 1 ? modes.first : nil
    }

    private var streamModeBinding: Binding<StreamBandMode?> {
        Binding(
            get: { uniformLocalStreamBandMode },
            set: { newValue in
                guard let newValue else { return }
                if setup != nil {
                    setupStreamBandMode = newValue
                } else {
                    for index in endpoints.indices where endpoints[index].networkConfiguration.quality == .localNetwork {
                        endpoints[index].networkConfiguration.streamBandMode = newValue
                    }
                }
            }
        )
    }

    private var isComplete: Bool {
        !effectiveEndpoints.isEmpty && (!authenticates || !trimmedUsername.isEmpty)
    }

    private var editorCredentials: SessionCredentials? {
        if let setup { return setup.credentials }
        guard authenticates, !trimmedUsername.isEmpty, !password.isEmpty else { return nil }
        return .account(username: trimmedUsername, password: password)
    }

    private var endpointsSummary: String {
        guard let first = endpoints.first else { return "" }
        if endpoints.count == 1 {
            return first.address.description(defaultPort: choice.remoteProtocol.defaultPort)
        }
        return String(localized: "\(endpoints.count) addresses")
    }

    private var resolvedComputerName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? computer.displayName : trimmed
    }

    var body: some View {
        if setup == nil {
            NavigationStack {
                form
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            #if os(iOS)
                            Button(role: .close) { dismiss() }
                            #else
                            Button("Cancel", role: .cancel) { dismiss() }
                            #endif
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save", role: .confirm, action: save)
                                .disabled(!isComplete)
                        }
                    }
            }
            #if os(macOS)
            .sheet(isPresented: $isShowingAddresses) {
                NavigationStack {
                    AddressesView(
                        endpoints: $endpoints,
                        computerName: resolvedComputerName,
                        remoteProtocol: choice.remoteProtocol,
                        usesHighPerformance: choice.usesHighPerformance,
                        trustedFingerprint: computer.trustedFingerprint,
                        credentials: editorCredentials
                    )
                }
            }
            #endif
            .onAppear { nearby.start() }
            .onDisappear { nearby.stop() }
        } else {
            form
                .toolbar {
                    #if os(macOS)
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Back") {
                            if let back = setup?.back {
                                back()
                            } else {
                                dismiss()
                            }
                        }
                    }
                    #endif
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Connect", role: .confirm, action: save)
                            .keyboardShortcut(.defaultAction)
                    }
                }
        }
    }

    private var form: some View {
        SheetForm(setup == nil ? Text("Edit Connection") : Text("New Connection")) {
            Section {
                LabeledContentCompat("Name") {
                    TextField("Name", text: $name, prompt: Text(verbatim: ""))
                        .multilineTextAlignment(.trailing)
                        .focused($focusedField, equals: .name)
                        .submitLabel(setup == nil && authenticates ? .next : setup == nil ? .done : .go)
                        .onSubmit {
                            if setup == nil, authenticates {
                                focusedField = .username
                            } else {
                                save()
                            }
                        }
                        .onChangeCompat(of: name) { problem = nil }
                }
                if setup == nil {
                    addressesRow
                    Picker("Connection Type", selection: choiceBinding) {
                        Text(verbatim: "VNC").tag(ServerChoice.vnc)
                        Text(verbatim: "Apple VNC").tag(ServerChoice.appleVNC)
                        Text(verbatim: "RDP").tag(ServerChoice.rdp)
                    }
                    .pickerStyle(.menu)
                }
            } footer: {
                switch problem {
                case .emptyName: Text("Enter a name.").foregroundStyle(.red)
                case .invalidWakeMAC, nil: EmptyView()
                }
            }
            if setup == nil {
                Section {
                    Toggle("Enabled", isOn: $authenticates)
                    if authenticates {
                        LabeledContentCompat("User Name") {
                            TextField("User Name", text: $username, prompt: Text("Required"))
                                .multilineTextAlignment(.trailing)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                                .focused($focusedField, equals: .username)
                                .submitLabel(.next)
                                .onSubmit { focusedField = .password }
                        }
                        LabeledContentCompat("Password") {
                            TextField("Password", text: $password.masked { focusedField == .password }, prompt: Text("Optional"))
                                .textContentType(.oneTimeCode)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                                .focused($focusedField, equals: .password)
                                .multilineTextAlignment(.trailing)
                                .submitLabel(.done)
                                .onSubmit(save)
                        }
                    }
                } header: {
                    Text("Authentication")
                }
            }
            if choice == .rdp || choice == .appleVNC {
                Section {
                    if choice == .rdp {
                        Toggle("Disable UDP", isOn: $disablesUDP)
                    }
                    if showsStreamMode {
                        Picker(String(localized: "Stream Mode", table: "LocalOptimizations"), selection: streamModeBinding) {
                            if uniformLocalStreamBandMode == nil {
                                Text("Custom").tag(StreamBandMode?.none)
                            }
                            ForEach(StreamBandMode.allCases) { mode in
                                Text(String(localized: mode.title, table: "LocalOptimizations")).tag(StreamBandMode?.some(mode))
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    Toggle("Keep Alive", isOn: $keepsAlive)
                } header: {
                    Text("Connection")
                } footer: {
                    if showsStreamMode {
                        Text("Auto uses 4-Band 4:4:4 on direct LAN and Single-Band low latency over proxy tunnels. You can also switch during a session.", tableName: "LocalOptimizations")
                    }
                }
            }
            if choice == .appleVNC {
                Section {
                    Toggle("Use Physical Display", isOn: $preferPhysicalDisplay)
                } header: {
                    Text("Display")
                } footer: {
                    Text("Connect directly to this Mac’s physical display instead of creating a virtual display. Helpful on macOS 27 to avoid Space clipping after disconnect or preserve BetterDisplay and multi-monitor layouts.")
                }
            }
            if setup == nil && choice != .rdp {
                Section {
                    Toggle("Enable Anti-Loss Relay", isOn: $relayEnabled)
                        .onChangeCompat(of: relayEnabled) { enabled in
                            if enabled && trimmedRelayPSK.isEmpty && canAutoPairRelay && !isPairingRelay {
                                pairRelayAutomatically()
                            }
                        }

                    Button {
                        pairRelayAutomatically()
                    } label: {
                        HStack(spacing: 8) {
                            Label("Pair Automatically", systemImage: "wand.and.stars")
                                .font(.body.weight(.medium))
                            Spacer()
                            if isPairingRelay {
                                ProgressView()
                                    .controlSize(.small)
                            } else if case .paired(let reachable) = relayPairFeedback {
                                HStack(spacing: 4) {
                                    Image(systemName: reachable ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                    Text(reachable ? "Paired ✓" : "Key Imported")
                                }
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(reachable ? .green : .orange)
                            } else if isRelayPSKValid {
                                Text("Paired ✓")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    .disabled(isPairingRelay || !canAutoPairRelay)

                    if case .failed(let message) = relayPairFeedback {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.footnote)
                            Text(verbatim: message)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    } else if case .paired(let reachable) = relayPairFeedback, !reachable {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.orange)
                                .font(.footnote)
                            Text("Key imported over SSH, but oss-relayd is not yet listening on ports 5901/5902.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if relayEnabled {
                        DisclosureGroup(isExpanded: $showManualRelayPSK) {
                            LabeledContentCompat("PSK (64-char hex)") {
                                TextField(
                                    "PSK",
                                    text: $relayPSK.masked { focusedField == .relayPSK },
                                    prompt: Text(verbatim: "oss-relayd --gen-key")
                                )
                                .font(.body.monospaced())
                                .textContentType(.oneTimeCode)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                                .focused($focusedField, equals: .relayPSK)
                                .multilineTextAlignment(.trailing)
                                .submitLabel(.done)
                                .onChangeCompat(of: relayPSK) { _ in
                                    if case .failed = relayPairFeedback {
                                        relayPairFeedback = nil
                                    }
                                }
                            }
                            HStack(spacing: 6) {
                                Image(systemName: isRelayPSKValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(isRelayPSKValid ? .green : .orange)
                                    .font(.footnote)
                                Text(
                                    isRelayPSKValid
                                        ? String(localized: "Valid 256-bit pre-shared key (64 hex chars).")
                                        : String(localized: "Enter a 64-character hex key from oss-relayd --gen-key (\(trimmedRelayPSK.count)/64).")
                                )
                                .font(.footnote)
                                .foregroundStyle(isRelayPSKValid ? Color.secondary : Color.orange)
                            }
                        } label: {
                            LabeledContentCompat("Manual PSK") {
                                Text(isRelayPSKValid ? String(localized: "Configured") : String(localized: "Not Set"))
                                    .font(.callout)
                                    .foregroundStyle(isRelayPSKValid ? Color.secondary : Color.orange)
                            }
                        }

                        DisclosureGroup(isExpanded: $showRelayPorts) {
                            relayPortRow("RFB Proxy Port", text: $relayRFBPortText, defaultPort: RelayConfiguration.defaultRFBPort)
                            relayPortRow("Control Port", text: $relayControlPortText, defaultPort: RelayConfiguration.defaultControlPort)
                            relayPortRow("Video Port", text: $relayVideoPortText, defaultPort: RelayConfiguration.defaultVideoPort)
                            relayPortRow("Audio Port", text: $relayAudioPortText, defaultPort: RelayConfiguration.defaultAudioPort)
                        } label: {
                            LabeledContentCompat("Ports") {
                                Text(verbatim: relayPortsSummary)
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Anti-Loss Relay (Beta)")
                } footer: {
                    if !canAutoPairRelay {
                        Text("Enter your Mac login credentials above to pair automatically over SSH, or expand Manual PSK to paste a key. Falls back to direct connection if relay is offline.")
                    } else {
                        Text("Pairs automatically with oss-relayd over SSH using your saved Mac credentials. Automatically falls back to a direct connection if the relay is offline.")
                    }
                }
            }
            if choice != .appleVNC {
                Section {
                    Toggle("Reverse Scroll Direction", isOn: $reversesScrolling)
                } header: {
                    Text("Control")
                }
            }
            Section("Organization") {
                LabeledContentCompat("Group") {
                    TextField("Group", text: $groupName, prompt: Text("Optional"))
                        .focused($focusedField, equals: .group)
                        .multilineTextAlignment(.trailing)
                        .submitLabel(setup == nil ? .next : .done)
                        .onSubmit {
                            if setup == nil {
                                focusedField = .wakeMAC
                            } else {
                                save()
                            }
                        }
                }
            }
            if setup == nil {
                Section {
                    LabeledContentCompat("MAC Address") {
                        TextField("MAC Address", text: $wakeMAC, prompt: Text("AA:BB:CC:DD:EE:FF"))
                            .focused($focusedField, equals: .wakeMAC)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.characters)
                            #endif
                            .multilineTextAlignment(.trailing)
                            .submitLabel(.done)
                            .onSubmit(save)
                            .onChangeCompat(of: wakeMAC) { _ in
                                if problem == .invalidWakeMAC {
                                    problem = nil
                                }
                                wakeFeedback = nil
                            }
                    }
                    Button {
                        sendWakePacket()
                    } label: {
                        HStack {
                            Text("Wake Now")
                            if isWaking {
                                Spacer()
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(WakeOnLAN.parseMAC(trimmedWakeMAC) == nil || isWaking)
                } header: {
                    Text("Wake-on-LAN")
                } footer: {
                    if problem == .invalidWakeMAC || (!trimmedWakeMAC.isEmpty && !isWakeMACValid) {
                        Text("Enter a valid MAC address (for example, AA:BB:CC:DD:EE:FF).")
                            .foregroundStyle(.red)
                    } else if let wakeFeedback {
                        Text(wakeFeedback)
                    } else {
                        Text("Sends a Wake-on-LAN magic packet over the local network.")
                    }
                }
            }
        }
        .alert($alert)
        .onDisappear {
            wakeTask?.cancel()
            wakeTask = nil
            relayPairTask?.cancel()
            relayPairTask = nil
        }
        .onChangeCompat(of: computer.endpoints) { _ in
            setupStreamBandMode = nil
        }
    }

    @ViewBuilder
    private func relayPortRow(_ label: LocalizedStringKey, text: Binding<String>, defaultPort: Int) -> some View {
        LabeledContentCompat(label) {
            TextField(label, text: text, prompt: Text(verbatim: String(defaultPort)))
                .font(.body.monospacedDigit())
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .autocorrectionDisabled()
                .multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder
    private var addressesRow: some View {
        #if os(macOS)
        Button {
            isShowingAddresses = true
        } label: {
            HStack(spacing: 8) {
                Text("Addresses & Networks")
                Spacer()
                Text(verbatim: endpointsSummary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #else
        NavigationLink {
            AddressesView(
                endpoints: $endpoints,
                computerName: resolvedComputerName,
                remoteProtocol: choice.remoteProtocol,
                usesHighPerformance: choice.usesHighPerformance,
                trustedFingerprint: computer.trustedFingerprint,
                credentials: editorCredentials
            )
        } label: {
            LabeledContentCompat {
                Text(verbatim: endpointsSummary)
                    .lineLimit(1)
            } label: {
                Text("Addresses & Networks")
            }
        }
        #endif
    }

    private var choiceBinding: Binding<ServerChoice> {
        Binding(
            get: { choice },
            set: { newChoice in
                let oldDefaultPort = choice.remoteProtocol.defaultPort
                let newDefaultPort = newChoice.remoteProtocol.defaultPort
                if oldDefaultPort != newDefaultPort {
                    for index in endpoints.indices where endpoints[index].address.port == oldDefaultPort {
                        endpoints[index].address.port = newDefaultPort
                    }
                }
                choice = newChoice
            }
        )
    }

    private func save() {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            problem = .emptyName
            focusedField = .name
            return
        }
        let activeEndpoints = effectiveEndpoints
        guard !activeEndpoints.isEmpty, isComplete else {
            focusedField = .username
            return
        }
        guard isWakeMACValid else {
            problem = .invalidWakeMAC
            focusedField = .wakeMAC
            return
        }
        let saved: Computer
        do {
            saved = try ComputerStore.shared.save(self.computer) { computer in
                let previousEndpoints = computer.endpoints
                computer.name = name
                if setup == nil {
                    let sharesEndpoint = activeEndpoints.contains { candidate in
                        previousEndpoints.contains { $0.address.matches(candidate.address) }
                    }
                    if computer.remoteProtocol != choice.remoteProtocol || !sharesEndpoint {
                        computer.trustedFingerprint = ""
                    }
                }
                computer.endpoints = activeEndpoints
                computer.authenticates = authenticates
                computer.username = authenticates ? trimmedUsername : ""
                computer.password = authenticates ? password : ""
                computer.remoteProtocol = choice.remoteProtocol
                computer.usesHighPerformance = choice.usesHighPerformance
                computer.keepsAlive = keepsAlive
                computer.disablesUDP = disablesUDP
                computer.reversesScrolling = choice != .appleVNC && reversesScrolling
                computer.preferPhysicalDisplay = choice == .appleVNC && preferPhysicalDisplay
            }
        } catch {
            alert = AlertState(String(localized: "Save Failed"), error: error)
            return
        }
        AppSettings.shared.setGroup(groupName, for: saved.id)
        if setup == nil {
            AppSettings.shared.setWakeMAC(
                trimmedWakeMAC.isEmpty ? nil : WakeOnLAN.normalizedMAC(trimmedWakeMAC),
                for: saved.id
            )
            if choice != .rdp {
                RelayPreferences.setConfiguration(currentRelayConfiguration, for: saved.id)
            }
        }
        if let setup {
            var route = SessionRoute(computer: saved)
            route.credentials = setup.credentials
            route.server = setup.server
            setup.connect(route)
            setup.close()
        } else {
            dismiss()
        }
    }

    private func pairRelayAutomatically() {
        let user = trimmedUsername
        let pass = password
        let hosts = effectiveEndpoints.map(\.address.host).reduce(into: [String]()) { acc, h in
            let trimmed = h.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !acc.contains(trimmed) {
                acc.append(trimmed)
            }
        }
        guard authenticates, !user.isEmpty, !pass.isEmpty, !hosts.isEmpty else {
            relayPairFeedback = .failed(String(localized: "Enter your Mac User Name and Password first."))
            return
        }

        isPairingRelay = true
        relayPairFeedback = nil
        relayPairTask?.cancel()

        let prefKey = "sshRemoteAppsHostKey.\(computer.id.uuidString)"
        let trustedHostKey = PreferenceStore.shared.value(String.self, for: prefKey) ?? ""

        relayPairTask = Task { @MainActor in
            defer {
                isPairingRelay = false
                relayPairTask = nil
            }
            var lastError: Error?
            for host in hosts {
                do {
                    let result = try await Libsharing.pairRelayOverSSH(
                        host,
                        22,
                        user,
                        pass,
                        "",
                        trustedHostKey
                    )
                    guard !Task.isCancelled else { return }
                    let observedFP = result.hostKeyFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trustedHostKey.isEmpty, !observedFP.isEmpty {
                        PreferenceStore.shared.set(observedFP, for: prefKey)
                    }
                    relayPSK = result.pskHex
                    relayRFBPortText = String(result.rfbPort)
                    relayControlPortText = String(result.controlPort)
                    relayVideoPortText = String(result.videoPort)
                    relayAudioPortText = String(result.audioPort)
                    relayEnabled = true
                    relayPairFeedback = .paired(reachable: result.relayReachable)
                    return
                } catch is CancellationError {
                    return
                } catch {
                    lastError = error
                }
            }
            guard !Task.isCancelled else { return }
            relayPairFeedback = .failed(lastError?.localizedDescription ?? String(localized: "Auto-pairing failed."))
            showManualRelayPSK = true
        }
    }

    private func sendWakePacket() {
        let mac = trimmedWakeMAC
        let hosts = effectiveEndpoints.map(\.address.host)
        guard !isWaking, WakeOnLAN.parseMAC(mac) != nil else { return }
        isWaking = true
        wakeFeedback = nil
        wakeTask?.cancel()
        wakeTask = Task {
            defer {
                isWaking = false
                wakeTask = nil
            }
            do {
                try await WakeOnLAN.send(macAddress: mac, broadcastHosts: hosts)
                guard !Task.isCancelled else { return }
                wakeFeedback = String(localized: "Magic packet sent.")
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                alert = AlertState(String(localized: "Wake Failed"), error: error)
            }
        }
    }
}

struct NearbyDetailsView: View {
    let computer: NearbyComputer

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SheetForm(Text(verbatim: computer.name)) {
                Section {
                    LabeledContentCompat("Server Address") {
                        if let host = computer.hostName {
                            Text(host)
                        } else {
                            InlineProgress("Looking Up…")
                        }
                    }
                    if let port = computer.port {
                        LabeledContentCompat("Port", value: String(port))
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .phonePresentationDetents([.medium])
    }
}

private enum ServerChoice: Hashable {
    case vnc
    case appleVNC
    case rdp

    init(_ computer: Computer) {
        self = computer.remoteProtocol == .rdp ? .rdp : computer.usesHighPerformance ? .appleVNC : .vnc
    }

    var remoteProtocol: RemoteProtocol {
        self == .rdp ? .rdp : .vnc
    }

    var usesHighPerformance: Bool {
        self == .appleVNC
    }
}
