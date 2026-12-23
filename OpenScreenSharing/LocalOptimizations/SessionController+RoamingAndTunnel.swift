import Foundation
import Network

extension SessionController {
    static let reconnectLimit = 6

    var isProxyTunnel: Bool { local.isProxyTunnel }
    var streamBandMode: StreamBandMode { local.streamBandMode }
    var isRemoteFullChromaEnabled: Bool { local.internetFullChroma }
    var activeVideoBands: Int? { local.activeVideoBands }
    var activeEndpointID: UUID? { local.activeEndpointID }

    static func normalizedAddressKey(_ address: ComputerAddress) -> String {
        var host = address.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        return "\(formattedHost):\(address.port)"
    }

    func partitionEndpointsForSilentFallback(_ endpoints: [ComputerEndpoint]) -> (primary: [ComputerEndpoint], fallback: [ComputerEndpoint]) {
        guard !local.silentEndpoints.isEmpty, endpoints.count > 1 else {
            return (endpoints, [])
        }
        let healthy = endpoints.filter { !local.silentEndpoints.contains(Self.normalizedAddressKey($0.address)) }
        let silent = endpoints.filter { local.silentEndpoints.contains(Self.normalizedAddressKey($0.address)) }
        if !healthy.isEmpty && !silent.isEmpty {
            return (healthy, silent)
        }
        return (endpoints, [])
    }

    private var isNetworkExpensiveOrConstrained: Bool {
        NetworkPathMonitor.shared.isExpensive || NetworkPathMonitor.shared.isConstrained
    }

    var resolvedAudioJitterProfile: AudioPlayer.JitterProfile {
        if activeAddress.kind == .tailscale || local.isProxyTunnel || isNetworkExpensiveOrConstrained {
            return .resilient
        }
        if local.sessionNetworkConfiguration?.isLocalGaming == true
            && !Self.isAmbiguousSingleLabelHost(activeAddress.host)
        {
            return .lowLatency
        }
        return .balanced
    }

    func updateAudioJitterProfile() {
        sink?.setAudioJitterProfile(resolvedAudioJitterProfile)
    }

    func offerNetworkConfiguration(for effectiveNetwork: NetworkConfiguration) -> NetworkConfiguration {
        if !isNetworkExpensiveOrConstrained,
            networkConfiguration.usesAutoProxyTunnelSingleBand(for: activeAddress),
            effectiveNetwork.quality == .localNetwork
        {
            return networkConfiguration.effectiveConfiguration(
                for: activeAddress, viaProxyTunnel: false, isExpensiveOrConstrained: false)
        }
        return effectiveNetwork
    }

    func configureSessionNetwork(endpoint: ComputerEndpoint, viaProxyTunnel: Bool) -> NetworkConfiguration {
        let nextAddressKey = Self.normalizedAddressKey(endpoint.address)
        if local.steppedDownToCoreDevice, let silentKey = local.lastSilentEndpointKey, nextAddressKey != silentKey {
            local.steppedDownToCoreDevice = false
            local.lastSilentEndpointKey = nil
        }
        local.activeEndpointID = endpoint.id
        activeAddress = endpoint.address
        local.isProxyTunnel = viaProxyTunnel
        VerifiedRouteRegistry.shared.record(
            address: endpoint.address,
            viaProxyTunnel: viaProxyTunnel,
            path: NetworkPathMonitor.shared.currentPath
        )
        networkConfiguration = endpoint.networkConfiguration
        local.streamBandMode = endpoint.networkConfiguration.resolvedStreamBandMode
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(
            for: activeAddress, viaProxyTunnel: viaProxyTunnel, isExpensiveOrConstrained: isNetworkExpensiveOrConstrained)
        if local.steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
            Diagnostics.record(category: "session", event: "mode5_stepdown_active")
        }
        local.sessionNetworkConfiguration = effectiveNetwork
        local.internetFullChroma = effectiveNetwork.resolvedInternetFullChroma
        local.offeredVideoBands = offerNetworkConfiguration(for: effectiveNetwork).bands
        local.serverNegotiatedSingleBand = false
        local.activeVideoBands = nil
        updateAudioJitterProfile()
        return effectiveNetwork
    }

    var effectiveStreamBands: Int {
        local.activeVideoBands ?? (local.sessionNetworkConfiguration ?? networkConfiguration).bands
    }

    var usesLowLatencyScrollCoalescing: Bool {
        let effective = local.sessionNetworkConfiguration ?? networkConfiguration
        return effective.quality == .localNetwork
            && !local.isProxyTunnel
            && activeAddress.kind != .tailscale
            && !Self.isAmbiguousSingleLabelHost(activeAddress.host)
    }

    private static func isAmbiguousSingleLabelHost(_ host: String) -> Bool {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        while trimmed.hasSuffix(".") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return true }
        guard trimmed != "localhost" else { return false }
        let unzoned = trimmed.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        if IPv4Address(unzoned) != nil || IPv6Address(unzoned) != nil {
            return false
        }
        return !trimmed.contains(".")
    }

    var offersStreamBandMode: Bool {
        usesHighPerformance && networkConfiguration.quality == .localNetwork
            && !networkConfiguration.isOffSubnetFallback(for: activeAddress)
    }

    var canSwitchStreamBandMode: Bool {
        offersStreamBandMode && capabilities.contains(.highPerformance)
    }

    var offersRemoteFullChroma: Bool {
        usesHighPerformance
            && DecoderCapabilities.current.supportsFullChroma
            && (local.sessionNetworkConfiguration ?? networkConfiguration).isInternetHighDefinition
    }

    var canSwitchRemoteFullChroma: Bool {
        offersRemoteFullChroma && capabilities.contains(.highPerformance)
    }

    func setRemoteFullChroma(_ enabled: Bool) {
        guard offersRemoteFullChroma else { return }
        local.internetFullChroma = enabled
        networkConfiguration.internetFullChroma = enabled
        if let computerID {
            save { try $0.setInternetFullChroma(enabled, for: computerID, endpointID: local.activeEndpointID) }
        } else if let activeEndpointID = local.activeEndpointID {
            RemoteChromaPreferences.setEnabled(enabled, for: activeEndpointID)
        }
        let previous = local.sessionNetworkConfiguration
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(
            for: activeAddress, viaProxyTunnel: local.isProxyTunnel, isExpensiveOrConstrained: isNetworkExpensiveOrConstrained)
        if local.steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
        }
        let offerNetwork = offerNetworkConfiguration(for: effectiveNetwork)
        let needsRestart = previous?.chroma != effectiveNetwork.chroma
        local.sessionNetworkConfiguration = effectiveNetwork
        local.internetFullChroma = effectiveNetwork.resolvedInternetFullChroma
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming)
        updateAudioJitterProfile()
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            setHDREnabledState(newHDR)
            session?.setHDR(newHDR)
        }
        if needsRestart && phase == .connected {
            local.offeredVideoBands = offerNetwork.bands
            local.serverNegotiatedSingleBand = false
            session?.updateNetworkConfiguration(offerNetwork, restart: true)
            Diagnostics.record(
                category: "session", event: "remote_chroma_changed",
                fields: [
                    "chroma": effectiveNetwork.chroma == .yuv444 ? "4:4:4" : "4:2:0",
                    "proxyTunnel": local.isProxyTunnel ? "true" : "false",
                ])
        }
    }

    func setStreamBandMode(_ mode: StreamBandMode) {
        guard networkConfiguration.quality == .localNetwork,
            !networkConfiguration.isOffSubnetFallback(for: activeAddress)
        else { return }
        local.streamBandMode = mode
        networkConfiguration.streamBandMode = mode
        if let computerID {
            save { try $0.setStreamBandMode(mode, for: computerID, endpointID: local.activeEndpointID) }
        } else if let activeEndpointID = local.activeEndpointID {
            StreamBandPreferences.setMode(mode, for: activeEndpointID)
        }
        let previous = local.sessionNetworkConfiguration
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(
            for: activeAddress, viaProxyTunnel: local.isProxyTunnel, isExpensiveOrConstrained: isNetworkExpensiveOrConstrained)
        if local.steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
        }
        let offerNetwork = offerNetworkConfiguration(for: effectiveNetwork)
        let currentBands = local.activeVideoBands ?? previous?.bands
        let needsRestart =
            currentBands != effectiveNetwork.bands
            || previous?.chroma != effectiveNetwork.chroma
            || previous?.maximumBitrate != effectiveNetwork.maximumBitrate
        local.sessionNetworkConfiguration = effectiveNetwork
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming)
        updateAudioJitterProfile()
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            setHDREnabledState(newHDR)
            session?.setHDR(newHDR)
        }
        if needsRestart && phase == .connected {
            local.offeredVideoBands = offerNetwork.bands
            local.serverNegotiatedSingleBand = false
            session?.updateNetworkConfiguration(offerNetwork, restart: true)
            Diagnostics.record(
                category: "session", event: "stream_band_mode_changed",
                fields: [
                    "mode": mode.rawValue,
                    "bands": "\(effectiveNetwork.bands)",
                    "proxyTunnel": local.isProxyTunnel ? "true" : "false",
                ])
        }
    }

    private func applyAutomaticStreamBandModeForNetworkPath() {
        guard phase == .connected,
            !sceneInBackground,
            usesHighPerformance,
            capabilities.contains(.highPerformance),
            local.streamBandMode == .automatic,
            local.activeVideoBands != nil,
            networkConfiguration.quality == .localNetwork,
            !networkConfiguration.isOffSubnetFallback(for: activeAddress)
        else { return }
        let previous = local.sessionNetworkConfiguration
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(
            for: activeAddress, viaProxyTunnel: local.isProxyTunnel, isExpensiveOrConstrained: isNetworkExpensiveOrConstrained)
        if local.steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
        }
        let currentBands = local.activeVideoBands ?? previous?.bands
        let isUpwardRestart = (currentBands ?? 0) == 1 && effectiveNetwork.bands > 1
        if isUpwardRestart && (local.isProxyTunnel || local.serverNegotiatedSingleBand) {
            updateAudioJitterProfile()
            return
        }
        let offerChanged =
            previous?.bands != effectiveNetwork.bands
            || previous?.chroma != effectiveNetwork.chroma
            || previous?.maximumBitrate != effectiveNetwork.maximumBitrate
        let needsRestart =
            offerChanged
            && (currentBands != effectiveNetwork.bands
                || previous?.chroma != effectiveNetwork.chroma
                || previous?.maximumBitrate != effectiveNetwork.maximumBitrate)
        local.sessionNetworkConfiguration = effectiveNetwork
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming)
        updateAudioJitterProfile()
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            setHDREnabledState(newHDR)
            session?.setHDR(newHDR)
        }
        if needsRestart {
            let offerNetwork = offerNetworkConfiguration(for: effectiveNetwork)
            local.offeredVideoBands = offerNetwork.bands
            local.serverNegotiatedSingleBand = false
            local.activeVideoBands = nil
            session?.updateNetworkConfiguration(offerNetwork, restart: true)
            Diagnostics.record(
                category: "session", event: "stream_band_mode_path_adapted",
                fields: [
                    "bands": "\(effectiveNetwork.bands)",
                    "expensive": NetworkPathMonitor.shared.isExpensive ? "true" : "false",
                    "constrained": NetworkPathMonitor.shared.isConstrained ? "true" : "false",
                ])
        }
    }

    func handle(videoFormat: VideoFormat) {
        local.activeVideoBands = videoFormat.bands
        if videoFormat.bands <= 1 {
            if (local.offeredVideoBands ?? 0) > 1 {
                local.serverNegotiatedSingleBand = true
            }
        } else {
            local.serverNegotiatedSingleBand = false
        }
        guard var effective = local.sessionNetworkConfiguration, effective.quality == .localNetwork else {
            updateAudioJitterProfile()
            return
        }
        let runningSingleBand = videoFormat.bands <= 1
        let syncedBandMode: StreamBandMode = runningSingleBand ? .singleBand : .multiBand
        let keepGaming = effective.lowLatencyGamingMode && runningSingleBand
        if effective.streamBandMode != syncedBandMode || effective.lowLatencyGamingMode != keepGaming {
            effective.streamBandMode = syncedBandMode
            effective.lowLatencyGamingMode = keepGaming
            local.sessionNetworkConfiguration = effective
            pipeline.updatePresentationProfile(quality: effective.quality, lowLatency: effective.isLocalGaming)
            session?.updateNetworkConfiguration(effective, restart: false)
        }
        updateAudioJitterProfile()
        let expectedHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if expectedHDR != hdrEnabled {
            setHDREnabledState(expectedHDR)
            session?.setHDR(expectedHDR)
        }
    }

    func handle(info: SessionInfo) {
        self.info = info
        guard info.hasServerInfo, info.viaProxyTunnel != local.isProxyTunnel else { return }
        local.isProxyTunnel = info.viaProxyTunnel
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(
            for: activeAddress, viaProxyTunnel: local.isProxyTunnel, isExpensiveOrConstrained: isNetworkExpensiveOrConstrained)
        if local.steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
        }
        local.sessionNetworkConfiguration = effectiveNetwork
        local.internetFullChroma = effectiveNetwork.resolvedInternetFullChroma
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming)
        updateAudioJitterProfile()
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            setHDREnabledState(newHDR)
            session?.setHDR(newHDR)
        }
    }

    func handleVideoFailure(_ failure: MediaFailure) {
        local.videoStabilityTask?.cancel()
        local.videoStabilityTask = nil
        if usesHighPerformance, failure.kind == .silent || failure.kind == .network, sceneInBackground {
            restartsHighPerformanceOnReturn = true
            return
        }
        guard usesHighPerformance else { return }
        let tcpAlive = phase == .connected && session != nil && !isClosing
        if tcpAlive,
            failure.kind == .busy || failure.kind == .unsupported
                || failure.kind == .undecodable || failure.kind == .refused || failure.kind == .other
        {
            fallbackToStandardMode(reason: failure)
            return
        }
        if hasConnected, !sceneInBackground, !isClosing,
            failure.kind == .silent || failure.kind == .network,
            reconnectAttempts < Self.reconnectLimit,
            let credentials
        {
            var steppedDown = false
            if failure.kind == .silent {
                let addressKey = Self.normalizedAddressKey(activeAddress)
                local.silentEndpoints.insert(addressKey)
                local.lastSilentEndpointKey = addressKey
                if local.sessionNetworkConfiguration?.quality == .internet,
                    local.sessionNetworkConfiguration?.internetHighDefinition == true,
                    !local.steppedDownToCoreDevice
                {
                    local.steppedDownToCoreDevice = true
                    steppedDown = true
                }
            }
            Diagnostics.record(category: "session", event: "media_roam_reconnect", fields: [
                "failureKind": "\(failure.kind)",
                "attempt": "\(reconnectAttempts + 1)",
                "steppedDownToCoreDevice": steppedDown ? "true" : "false",
                "networkQuality": local.sessionNetworkConfiguration?.quality.rawValue ?? "unknown",
            ])
            scheduleReconnect(with: credentials)
            return
        }
        if tcpAlive {
            fallbackToStandardMode(reason: failure)
            return
        }
        failHighPerformance(failure)
    }

    func scheduleVideoStabilityResetIfNeeded() {
        guard phase == .connected, isVideo, picture == .current, !sceneInBackground,
            reconnectAttempts > 0 || !local.silentEndpoints.isEmpty, local.videoStabilityTask == nil
        else { return }
        let targetSession = session
        local.videoStabilityTask = Task { [weak self] in
            try? await Task.sleep(seconds: 6)
            guard !Task.isCancelled, let self else { return }
            self.local.videoStabilityTask = nil
            guard self.phase == .connected,
                self.isVideo,
                self.picture == .current,
                !self.sceneInBackground,
                let current = self.session,
                let targetSession,
                (current as AnyObject) === (targetSession as AnyObject)
            else { return }
            self.reconnectAttempts = 0
            self.local.silentEndpoints.removeAll()
            self.local.lastSilentEndpointKey = nil
        }
    }

    #if os(macOS)
    func handleSystemDidWake() {
        localScreensAsleep = false
        updateRemoteWakefulness()
        guard !isClosing else { return }
        if phase == .connected {
            Diagnostics.record(category: "session", event: "system_did_wake", fields: [
                "isVideo": isVideo ? "true" : "false",
            ])
            if isVideo {
                session?.requestKeyframe()
            } else {
                session?.requestRefresh()
            }
            sendChangedClipboard()
        } else if hasConnected, credentials != nil, case .reconnecting = phase {
            reconnectNow()
        }
    }
    #endif

    func handleNetworkPathChange(_ snapshot: NetworkPathSnapshot, previous: NetworkPathSnapshot?) {
        guard !isClosing else { return }
        if !snapshot.isSatisfied {
            local.pathBandAdaptTask?.cancel()
            local.pathBandAdaptTask = nil
            if case .reconnecting = phase, local.reconnectBackoffActive || local.waitingForNetworkPath {
                reconnectTask?.cancel()
                reconnectTask = nil
                local.reconnectBackoffActive = false
                local.waitingForNetworkPath = true
            }
            return
        }
        updateAudioJitterProfile()
        let snapshotExpensiveOrConstrained = snapshot.isExpensive || snapshot.isConstrained
        let shouldAdaptBandMode: Bool
        if let previous {
            shouldAdaptBandMode = (previous.isExpensive || previous.isConstrained) != snapshotExpensiveOrConstrained
        } else {
            shouldAdaptBandMode = snapshotExpensiveOrConstrained
                && local.streamBandMode == .automatic
                && local.sessionNetworkConfiguration?.quality == .localNetwork
                && local.sessionNetworkConfiguration?.isSingleBandLocal == false
        }
        if shouldAdaptBandMode {
            local.pathBandAdaptTask?.cancel()
            local.pathBandAdaptTask = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.local.pathBandAdaptTask = nil
                self.applyAutomaticStreamBandModeForNetworkPath()
            }
        }
        guard local.waitingForNetworkPath || (local.reconnectBackoffActive && previous != nil) else { return }
        guard !sceneInBackground, hasConnected, credentials != nil else { return }
        resumeReconnectFromNetworkPath()
    }

    private func resumeReconnectFromNetworkPath() {
        guard let credentials else { return }
        reconnectsOnReturn = false
        local.waitingForNetworkPath = false
        local.reconnectBackoffActive = false
        reconnectTask?.cancel()
        reconnectTask = nil
        let attempt = max(reconnectAttempts, 1)
        releaseAllKeys()
        teardown()
        setPhaseState(.reconnecting(attempt: attempt))
        connect(with: credentials)
    }

    func reconnectNow() {
        guard let credentials else { return }
        reconnectsOnReturn = false
        local.waitingForNetworkPath = false
        local.reconnectBackoffActive = false
        releaseAllKeys()
        teardown()
        reconnectAttempts = 0
        local.steppedDownToCoreDevice = false
        local.silentEndpoints.removeAll()
        local.lastSilentEndpointKey = nil
        setPhaseState(.reconnecting(attempt: 1))
        connect(with: credentials)
    }

    static func shouldReconnect(for kind: SessionFailure.Kind) -> Bool {
        switch kind {
        case .closedByServer, .takenOver, .ended, .authenticationFailed, .permissionDenied:
            return false
        case .connectionLost, .unreachable, .hostNotFound:
            return true
        case .ownScreen, .unsupported, .certificateChanged, .unverifiedServer, .highPerformance, .drawingFailed, .other:
            return false
        }
    }

    func scheduleReconnect(with credentials: SessionCredentials, failureKind: SessionFailure.Kind? = nil) {
        if let failureKind, !Self.shouldReconnect(for: failureKind) {
            return
        }
        if !NetworkPathMonitor.shared.isSatisfied {
            releaseAllKeys()
            teardown()
            local.reconnectBackoffActive = false
            local.waitingForNetworkPath = true
            setPhaseState(.reconnecting(attempt: max(reconnectAttempts, 1)))
            return
        }
        local.waitingForNetworkPath = false
        reconnectAttempts += 1
        let attempt = reconnectAttempts
        releaseAllKeys()
        teardown()
        setPhaseState(.reconnecting(attempt: attempt))
        reconnectTask?.cancel()
        local.reconnectBackoffActive = true
        let baseDelay = TimeInterval(min(1 << (attempt - 1), 8))
        let needsVNCCooldown = route.remoteProtocol != .rdp || usesHighPerformance
        let nominalDelay = needsVNCCooldown ? max(1.5, baseDelay) : baseDelay
        let delay = nominalDelay * Double.random(in: 0.8...1.2)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(seconds: delay)
            guard let self, !Task.isCancelled, case .reconnecting = self.phase else { return }
            self.local.reconnectBackoffActive = false
            if !NetworkPathMonitor.shared.isSatisfied {
                self.local.waitingForNetworkPath = true
                return
            }
            self.connect(with: credentials)
            self.setPhaseState(.reconnecting(attempt: attempt))
        }
    }
}
