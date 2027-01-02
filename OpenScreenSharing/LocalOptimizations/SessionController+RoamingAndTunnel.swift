import Foundation
import Network

extension SessionController {
    static let reconnectLimit = 6
    static let maxInPlaceMediaRestarts = 1
    static let mode5RecoveryStabilityDuration: TimeInterval = 50
    static let maxMode5RecoveryProbesPerPath = 2
    static let pathRoamDebounceDuration: TimeInterval = 1.5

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

    var isNetworkExpensiveOrConstrained: Bool {
        NetworkPathMonitor.shared.isExpensive || NetworkPathMonitor.shared.isConstrained
    }

    private var isNetworkConstrained: Bool {
        NetworkPathMonitor.shared.isConstrained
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
                for: activeAddress, viaProxyTunnel: false, isExpensiveOrConstrained: false, isConstrained: false)
        }
        return effectiveNetwork
    }

    func configureSessionNetwork(endpoint: ComputerEndpoint, viaProxyTunnel: Bool) -> NetworkConfiguration {
        if isInputGated || local.isRecoveringReconnect || hasConnected {
            beginRecoveryGate(
                reason: local.isRecoveringReconnect ? "reconnect_open_session" : "session_reopen",
                armFallbackIfConnected: false
            )
        } else {
            inputStabilityGuard.advanceGeneration(reason: "session_open", cancelActiveInputs: false)
        }
        let nextAddressKey = Self.normalizedAddressKey(endpoint.address)
        if local.steppedDownToCoreDevice, let silentKey = local.lastSilentEndpointKey, nextAddressKey != silentKey {
            local.steppedDownToCoreDevice = false
            local.lastSilentEndpointKey = nil
            local.mode5RecoveryTask?.cancel()
            local.mode5RecoveryTask = nil
            local.mode5RecoveryProbesThisPath = 0
        }
        local.inPlaceMediaRestartAttempts = 0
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
            for: activeAddress,
            viaProxyTunnel: viaProxyTunnel,
            isExpensiveOrConstrained: isNetworkExpensiveOrConstrained,
            isConstrained: isNetworkConstrained)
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

    var latestMeasuredRTTMilliseconds: Double? {
        if let oneWay = debugInfo.latestNetworkMilliseconds, oneWay.isFinite, oneWay >= 0 {
            return oneWay * 2
        }
        if let rtt = local.lastKnownRoundTripMilliseconds, rtt.isFinite, rtt >= 0 {
            return rtt
        }
        return nil
    }

    var usesLowLatencyScrollCoalescing: Bool {
        if let rtt = latestMeasuredRTTMilliseconds, rtt < 25 {
            return true
        }
        let effective = local.sessionNetworkConfiguration ?? networkConfiguration
        return effective.quality == .localNetwork && !isNetworkExpensiveOrConstrained
    }

    private static func isAmbiguousSingleLabelHost(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return ComputerAddress(host: trimmed).isSingleLabelHostname
    }

    var offersStreamBandMode: Bool {
        usesHighPerformance && networkConfiguration.quality == .localNetwork
            && !networkConfiguration.isOffSubnetFallbackForUI(for: activeAddress)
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

    @discardableResult
    func restartMediaWithNetworkConfiguration(
        _ offerNetwork: NetworkConfiguration,
        on targetSession: (any RemoteSession)? = nil
    ) -> Bool {
        guard let activeSession = targetSession ?? session else { return false }
        let previousGeneration = local.mediaConfigGeneration
        let nextGeneration = previousGeneration &+ 1
        sink?.expectMediaConfigRestart(generation: nextGeneration)
        let restarted = activeSession.updateNetworkConfiguration(offerNetwork, restart: true)
        guard restarted else {
            sink?.expectMediaConfigRestart(generation: previousGeneration)
            return false
        }
        local.offeredVideoBands = offerNetwork.bands
        local.activeVideoBands = nil
        local.serverNegotiatedSingleBand = false
        local.mediaConfigGeneration = nextGeneration
        beginRecoveryGate(
            reason: "media_renegotiation",
            requiredMediaConfigGeneration: nextGeneration,
            armFallbackIfConnected: phase == .connected
        )
        return true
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
            for: activeAddress,
            viaProxyTunnel: local.isProxyTunnel,
            isExpensiveOrConstrained: isNetworkExpensiveOrConstrained,
            isConstrained: isNetworkConstrained)
        if local.steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
        }
        let offerNetwork = offerNetworkConfiguration(for: effectiveNetwork)
        let needsRestart = previous?.chroma != effectiveNetwork.chroma
        local.sessionNetworkConfiguration = effectiveNetwork
        local.internetFullChroma = effectiveNetwork.resolvedInternetFullChroma
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming, isVerifiedLAN: isVerifiedLANTransport)
        updateAudioJitterProfile()
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            setHDREnabledState(newHDR)
            session?.setHDR(newHDR)
        }
        if needsRestart && phase == .connected {
            restartMediaWithNetworkConfiguration(offerNetwork)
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
            for: activeAddress,
            viaProxyTunnel: local.isProxyTunnel,
            isExpensiveOrConstrained: isNetworkExpensiveOrConstrained,
            isConstrained: isNetworkConstrained)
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
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming, isVerifiedLAN: isVerifiedLANTransport)
        updateAudioJitterProfile()
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            setHDREnabledState(newHDR)
            session?.setHDR(newHDR)
        }
        if needsRestart && phase == .connected {
            restartMediaWithNetworkConfiguration(offerNetwork)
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
            local.activeVideoBands != nil
        else { return }
        let isLocalAuto =
            local.streamBandMode == .automatic
            && networkConfiguration.quality == .localNetwork
            && !networkConfiguration.isOffSubnetFallback(for: activeAddress)
        let isInternetHD =
            networkConfiguration.quality == .internet && networkConfiguration.internetHighDefinition
            || networkConfiguration.isOffSubnetFallback(for: activeAddress)
        guard isLocalAuto || isInternetHD else { return }
        let previous = local.sessionNetworkConfiguration
        var effectiveNetwork = networkConfiguration.effectiveConfiguration(
            for: activeAddress,
            viaProxyTunnel: local.isProxyTunnel,
            isExpensiveOrConstrained: isNetworkExpensiveOrConstrained,
            isConstrained: isNetworkConstrained)
        if local.steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
            effectiveNetwork.internetHighDefinition = false
        }
        let currentBands = local.activeVideoBands ?? previous?.bands
        let isUpwardRestart = isLocalAuto && (currentBands ?? 0) == 1 && effectiveNetwork.bands > 1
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
        pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming, isVerifiedLAN: isVerifiedLANTransport)
        updateAudioJitterProfile()
        let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
        if newHDR != hdrEnabled {
            setHDREnabledState(newHDR)
            session?.setHDR(newHDR)
        }
        if needsRestart {
            let offerNetwork = offerNetworkConfiguration(for: effectiveNetwork)
            restartMediaWithNetworkConfiguration(offerNetwork)
            Diagnostics.record(
                category: "session", event: "stream_band_mode_path_adapted",
                fields: [
                    "bands": "\(effectiveNetwork.bands)",
                    "maxBitrateMbps": "\(effectiveNetwork.maximumBitrate / 1_000_000)",
                    "expensive": NetworkPathMonitor.shared.isExpensive ? "true" : "false",
                    "constrained": NetworkPathMonitor.shared.isConstrained ? "true" : "false",
                ])
        }
    }

    func handle(videoFormat: VideoFormat, mediaConfigGeneration: UInt64? = nil) {
        if let mediaConfigGeneration, mediaConfigGeneration != local.mediaConfigGeneration {
            return
        }
        inputStabilityGuard.noteMediaConfigFormatApplied(generation: mediaConfigGeneration ?? local.mediaConfigGeneration)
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
        let keepAdaptiveCap = runningSingleBand ? effective.adaptiveBitrateCapMbps : nil
        if effective.streamBandMode != syncedBandMode
            || effective.lowLatencyGamingMode != keepGaming
            || effective.adaptiveBitrateCapMbps != keepAdaptiveCap
        {
            effective.streamBandMode = syncedBandMode
            effective.lowLatencyGamingMode = keepGaming
            effective.adaptiveBitrateCapMbps = keepAdaptiveCap
            local.sessionNetworkConfiguration = effective
            pipeline.updatePresentationProfile(quality: effective.quality, lowLatency: effective.isLocalGaming, isVerifiedLAN: isVerifiedLANTransport)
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
        let hadServerInfo = self.info.hasServerInfo
        self.info = info
        if info.hasServerInfo {
            VerifiedRouteRegistry.shared.record(
                address: activeAddress,
                viaProxyTunnel: info.viaProxyTunnel,
                path: NetworkPathMonitor.shared.currentPath
            )
        }
        if info.hasServerInfo, info.viaProxyTunnel != local.isProxyTunnel {
            let previousEffectiveNetwork = local.sessionNetworkConfiguration
            local.isProxyTunnel = info.viaProxyTunnel
            var effectiveNetwork = networkConfiguration.effectiveConfiguration(
                for: activeAddress,
                viaProxyTunnel: local.isProxyTunnel,
                isExpensiveOrConstrained: isNetworkExpensiveOrConstrained,
                isConstrained: isNetworkConstrained)
            if local.steppedDownToCoreDevice && effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition {
                effectiveNetwork.internetHighDefinition = false
            }
            local.sessionNetworkConfiguration = effectiveNetwork
            local.internetFullChroma = effectiveNetwork.resolvedInternetFullChroma
            pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming, isVerifiedLAN: isVerifiedLANTransport)
            updateAudioJitterProfile()
            let newHDR = hdrPreference && DecoderCapabilities.current.supportsHDR && networkSupportsHDR
            if newHDR != hdrEnabled {
                setHDREnabledState(newHDR)
                session?.setHDR(newHDR)
            }
            let mediaConfigChanged =
                previousEffectiveNetwork?.maximumBitrate != effectiveNetwork.maximumBitrate
                || previousEffectiveNetwork?.bands != effectiveNetwork.bands
                || previousEffectiveNetwork?.chroma != effectiveNetwork.chroma
                || previousEffectiveNetwork?.quality != effectiveNetwork.quality
                || previousEffectiveNetwork?.usesCoreDevice != effectiveNetwork.usesCoreDevice
            let goHandlesAutoProxySingleBand =
                !isNetworkExpensiveOrConstrained
                && networkConfiguration.usesAutoProxyTunnelSingleBand(for: activeAddress)
                && effectiveNetwork.quality == .localNetwork
                && previousEffectiveNetwork?.quality == .localNetwork
            if usesHighPerformance, mediaConfigChanged, !goHandlesAutoProxySingleBand {
                let offerNetwork = offerNetworkConfiguration(for: effectiveNetwork)
                if phase == .connected {
                    _ = restartMediaWithNetworkConfiguration(offerNetwork)
                } else {
                    session?.updateNetworkConfiguration(offerNetwork, restart: false)
                }
            }
            recordConnectRouteDiagnostics(source: "server_info_tunnel_update")
        } else if !hadServerInfo, info.hasServerInfo {
            recordConnectRouteDiagnostics(source: "server_info")
        }
        if !hadServerInfo, info.hasServerInfo, phase == .connected {
            noteTransportConnectedForInputGate()
            maybeScheduleAutoBiometricUnlock()
        } else if info.hasServerInfo, phase == .connected, isInputGated {
            noteTransportConnectedForInputGate()
        }
    }

    func handleVideoFailure(_ failure: MediaFailure) {
        local.videoStabilityTask?.cancel()
        local.videoStabilityTask = nil
        local.mode5RecoveryTask?.cancel()
        local.mode5RecoveryTask = nil
        if usesHighPerformance, failure.kind == .silent || failure.kind == .network, sceneInBackground {
            beginRecoveryGate(reason: "video_failure_background", armFallbackIfConnected: false)
            restartsHighPerformanceOnReturn = true
            return
        }
        guard usesHighPerformance else { return }
        let tcpAlive = phase == .connected && session != nil && !isClosing
        if tcpAlive,
            failure.kind == .busy || failure.kind == .unsupported
                || failure.kind == .undecodable || failure.kind == .refused || failure.kind == .other
        {
            beginRecoveryGate(reason: "video_fallback_standard", armFallbackIfConnected: true)
            fallbackToStandardMode(reason: failure)
            return
        }
        if tcpAlive, hasConnected, !sceneInBackground, !isClosing,
            failure.kind == .silent,
            capabilities.contains(.highPerformance),
            local.inPlaceMediaRestartAttempts < Self.maxInPlaceMediaRestarts
        {
            local.inPlaceMediaRestartAttempts += 1
            beginRecoveryGate(reason: "media_inplace_restart", armFallbackIfConnected: true)
            Diagnostics.record(category: "session", event: "media_inplace_restart", fields: [
                "attempt": "\(local.inPlaceMediaRestartAttempts)",
                "steppedDownToCoreDevice": local.steppedDownToCoreDevice ? "true" : "false",
                "networkQuality": local.sessionNetworkConfiguration?.quality.rawValue ?? "unknown",
            ])
            restartHighPerformance()
            return
        }
        if tcpAlive, !hasPicture,
            failure.kind == .silent || failure.kind == .network,
            local.inPlaceMediaRestartAttempts >= Self.maxInPlaceMediaRestarts
        {
            // Never stall for 6 full TCP reconnect rounds (~180s) on "Waiting for Screen…"
            // when TCP RFB is healthy and zero video frames have ever arrived (e.g. cellular
            // UDP block or asymmetric proxy): drop straight to standard RFB after 1 in-place retry.
            Diagnostics.record(category: "session", event: "video_first_frame_fast_fallback", fields: [
                "failureKind": "\(failure.kind)",
                "inPlaceAttempts": "\(local.inPlaceMediaRestartAttempts)",
            ])
            beginRecoveryGate(reason: "video_fallback_standard_no_first_frame", armFallbackIfConnected: true)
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
            beginRecoveryGate(reason: "media_roam_reconnect", armFallbackIfConnected: false)
            scheduleReconnect(with: credentials)
            return
        }
        if tcpAlive {
            beginRecoveryGate(reason: "video_fallback_standard", armFallbackIfConnected: true)
            fallbackToStandardMode(reason: failure)
            return
        }
        failHighPerformance(failure)
    }

    func scheduleVideoStabilityResetIfNeeded() {
        if phase == .connected, picture == .current, !sceneInBackground {
            noteFreshFramePresented()
        }
        scheduleMode5RecoveryIfNeeded()
        guard phase == .connected, isVideo, picture == .current, !sceneInBackground,
            reconnectAttempts > 0 || !local.silentEndpoints.isEmpty || local.inPlaceMediaRestartAttempts > 0,
            local.videoStabilityTask == nil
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
            self.local.inPlaceMediaRestartAttempts = 0
        }
    }

    func scheduleMode5RecoveryIfNeeded() {
        guard local.steppedDownToCoreDevice,
            phase == .connected,
            isVideo,
            picture == .current,
            !sceneInBackground,
            !isClosing,
            usesHighPerformance,
            capabilities.contains(.highPerformance),
            local.mode5RecoveryTask == nil,
            local.mode5RecoveryProbesThisPath < Self.maxMode5RecoveryProbesPerPath
        else { return }
        let candidate = networkConfiguration.effectiveConfiguration(
            for: activeAddress,
            viaProxyTunnel: local.isProxyTunnel,
            isExpensiveOrConstrained: isNetworkExpensiveOrConstrained,
            isConstrained: isNetworkConstrained)
        guard candidate.quality == .internet && candidate.internetHighDefinition else { return }
        let targetSession = session
        let targetPathGeneration = local.pathGeneration
        local.mode5RecoveryTask = Task { [weak self] in
            do {
                try await Task.sleep(seconds: Self.mode5RecoveryStabilityDuration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.local.mode5RecoveryTask = nil
            guard self.local.steppedDownToCoreDevice,
                self.phase == .connected,
                self.isVideo,
                self.picture == .current,
                !self.sceneInBackground,
                !self.isClosing,
                self.local.pathGeneration == targetPathGeneration,
                self.local.mode5RecoveryProbesThisPath < Self.maxMode5RecoveryProbesPerPath,
                let current = self.session,
                let targetSession,
                (current as AnyObject) === (targetSession as AnyObject)
            else { return }

            let loss = self.debugInfo.latestLoss
            if let loss, loss >= 0.02 {
                self.scheduleMode5RecoveryIfNeeded()
                return
            }

            let effectiveNetwork = self.networkConfiguration.effectiveConfiguration(
                for: self.activeAddress,
                viaProxyTunnel: self.local.isProxyTunnel,
                isExpensiveOrConstrained: self.isNetworkExpensiveOrConstrained,
                isConstrained: self.isNetworkConstrained)
            guard effectiveNetwork.quality == .internet && effectiveNetwork.internetHighDefinition else { return }

            self.local.mode5RecoveryProbesThisPath += 1
            self.local.steppedDownToCoreDevice = false
            self.local.sessionNetworkConfiguration = effectiveNetwork
            self.local.internetFullChroma = effectiveNetwork.resolvedInternetFullChroma
            self.pipeline.updatePresentationProfile(quality: effectiveNetwork.quality, lowLatency: effectiveNetwork.isLocalGaming, isVerifiedLAN: self.isVerifiedLANTransport)
            self.updateAudioJitterProfile()
            let newHDR = self.hdrPreference && DecoderCapabilities.current.supportsHDR && self.networkSupportsHDR
            if newHDR != self.hdrEnabled {
                self.setHDREnabledState(newHDR)
                current.setHDR(newHDR)
            }
            let offerNetwork = self.offerNetworkConfiguration(for: effectiveNetwork)
            self.restartMediaWithNetworkConfiguration(offerNetwork, on: current)
            Diagnostics.record(
                category: "session", event: "mode5_recovery_probe",
                fields: [
                    "probeAttempt": "\(self.local.mode5RecoveryProbesThisPath)",
                    "pathGeneration": "\(targetPathGeneration)",
                    "maxBitrateMbps": "\(effectiveNetwork.maximumBitrate / 1_000_000)",
                ])
        }
    }

    #if os(macOS)
    func handleSystemDidWake() {
        localScreensAsleep = false
        updateRemoteWakefulness()
        guard !isClosing else { return }
        if phase == .connected {
            beginRecoveryGate(reason: "system_wake", armFallbackIfConnected: true)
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
        let satisfiedChanged = previous != nil && previous?.isSatisfied != snapshot.isSatisfied
        if !snapshot.isSatisfied {
            local.pathGeneration &+= 1
            NetworkConfiguration.refreshActiveLocalSubnetsAsync(invalidate: true)
            local.pathBandAdaptTask?.cancel()
            local.pathBandAdaptTask = nil
            local.pathRoamTask?.cancel()
            local.pathRoamTask = nil
            local.mode5RecoveryTask?.cancel()
            local.mode5RecoveryTask = nil
            if phase.isActive {
                beginRecoveryGate(reason: "network_path_unsatisfied", armFallbackIfConnected: false)
            }
            if case .reconnecting = phase, local.reconnectBackoffActive || local.waitingForNetworkPath {
                reconnectTask?.cancel()
                reconnectTask = nil
                local.reconnectBackoffActive = false
                local.waitingForNetworkPath = true
            }
            return
        }
        let interfaceChanged = previous != nil && previous?.interfaceSignature != snapshot.interfaceSignature
        let pathChanged = interfaceChanged || satisfiedChanged
        NetworkConfiguration.refreshActiveLocalSubnetsAsync(invalidate: pathChanged)
        if pathChanged {
            local.pathGeneration &+= 1
            local.mode5RecoveryTask?.cancel()
            local.mode5RecoveryTask = nil
            local.mode5RecoveryProbesThisPath = 0
            local.silentEndpoints.removeAll()
            local.lastSilentEndpointKey = nil
        }
        updateAudioJitterProfile()
        let snapshotExpensiveOrConstrained = snapshot.isExpensive || snapshot.isConstrained
        let shouldAdaptBandMode: Bool
        if let previous {
            let previousExpensiveOrConstrained = previous.isExpensive || previous.isConstrained
            shouldAdaptBandMode =
                previousExpensiveOrConstrained != snapshotExpensiveOrConstrained
                || previous.isConstrained != snapshot.isConstrained
        } else {
            shouldAdaptBandMode = snapshotExpensiveOrConstrained
                && ((local.streamBandMode == .automatic
                    && local.sessionNetworkConfiguration?.quality == .localNetwork
                    && local.sessionNetworkConfiguration?.isSingleBandLocal == false)
                    || local.sessionNetworkConfiguration?.isInternetHighDefinition == true)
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
        if phase == .connected, interfaceChanged, !sceneInBackground, !local.isHeadlessFileTransfer {
            scheduleActivePathRoamCheck(snapshot: snapshot)
        } else if phase == .connected, satisfiedChanged, !sceneInBackground, isInputGated {
            if isVideo {
                session?.requestKeyframe()
            } else {
                session?.requestRefresh()
            }
            noteTransportConnectedForInputGate()
        }
        let isReconnectingOnChangedPath: Bool
        if case .reconnecting = phase, pathChanged {
            isReconnectingOnChangedPath = true
        } else {
            isReconnectingOnChangedPath = false
        }
        guard local.waitingForNetworkPath
            || (local.reconnectBackoffActive && previous != nil)
            || isReconnectingOnChangedPath
        else { return }
        guard !sceneInBackground, hasConnected, credentials != nil else { return }
        resumeReconnectFromNetworkPath()
    }

    private func scheduleActivePathRoamCheck(snapshot: NetworkPathSnapshot) {
        let targetSession = session
        let targetPathGeneration = local.pathGeneration
        let targetSessionGeneration = local.clipboardWriteGuard.withLock { $0.sessionGeneration }
        local.pathRoamTask?.cancel()
        local.pathRoamTask = Task { [weak self] in
            do {
                try await Task.sleep(seconds: Self.pathRoamDebounceDuration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.local.pathRoamTask = nil
            guard self.phase == .connected,
                !self.sceneInBackground,
                !self.isClosing,
                self.local.pathGeneration == targetPathGeneration,
                self.local.clipboardWriteGuard.withLock({ $0.sessionGeneration }) == targetSessionGeneration,
                NetworkPathMonitor.shared.isSatisfied,
                let current = self.session,
                let targetSession,
                (current as AnyObject) === (targetSession as AnyObject)
            else { return }

            let currentlyNonDirectLAN =
                self.activeAddress.kind != .privateNetwork
                || self.local.isProxyTunnel
                || self.networkConfiguration.isOffSubnetFallback(for: self.activeAddress)
            let onUnconstrainedPath =
                !snapshot.isExpensive
                && !snapshot.isConstrained
                && NetworkPathMonitor.shared.isSatisfied
                && !NetworkPathMonitor.shared.isExpensive
                && !NetworkPathMonitor.shared.isConstrained
            let hasActiveTransfers = self.local.fileTransfers.contains(where: \.isActive)
            if currentlyNonDirectLAN,
                onUnconstrainedPath,
                !hasActiveTransfers,
                let credentials = self.credentials
            {
                let endpoints = self.configuredEndpoints()
                let hasPrivateCandidate = endpoints.contains(where: {
                    $0.address.kind == .privateNetwork && !AddressPathClassifier.isAmbiguousHost($0.address.host)
                })
                if endpoints.count > 1 && hasPrivateCandidate {
                    let result = await ServerProber.resolveRoute(
                        endpoints: endpoints,
                        remoteProtocol: self.route.remoteProtocol,
                        trustedFingerprint: self.effectiveTrustedFingerprint)
                    guard !Task.isCancelled,
                        self.phase == .connected,
                        !self.sceneInBackground,
                        !self.isClosing,
                        self.local.pathGeneration == targetPathGeneration,
                        self.local.clipboardWriteGuard.withLock({ $0.sessionGeneration }) == targetSessionGeneration,
                        NetworkPathMonitor.shared.isSatisfied,
                        !NetworkPathMonitor.shared.isExpensive,
                        !NetworkPathMonitor.shared.isConstrained,
                        !self.local.fileTransfers.contains(where: \.isActive),
                        let stillCurrent = self.session,
                        (stillCurrent as AnyObject) === (targetSession as AnyObject)
                    else { return }
                    if case .success(let resolved) = result,
                        !resolved.viaProxyTunnel,
                        resolved.endpoint.address.kind == .privateNetwork,
                        resolved.endpoint.id != self.local.activeEndpointID || self.local.isProxyTunnel
                    {
                        Diagnostics.record(
                            category: "session", event: "path_roam_upgrade_lan",
                            fields: [
                                "fromKind": "\(self.activeAddress.kind)",
                                "fromProxyTunnel": self.local.isProxyTunnel ? "true" : "false",
                            ])
                        let needsVNCCooldown = self.route.remoteProtocol != .rdp || self.usesHighPerformance
                        self.beginRecoveryGate(reason: "path_roam_upgrade_lan", armFallbackIfConnected: false)
                        self.releaseAllKeys()
                        self.teardown()
                        self.setPhaseState(.reconnecting(attempt: 1))
                        if needsVNCCooldown {
                            // Arm the macOS 27 screensharingd close cooldown immediately (before async abort()
                            // completes on inputDispatchQueue) and wait on reconnectTask, since teardown()
                            // cancels local.pathRoamTask.
                            AvailabilityProbe.noteVNCSessionClosed()
                            self.reconnectTask?.cancel()
                            self.local.reconnectBackoffActive = true
                            self.reconnectTask = Task { [weak self] in
                                await AvailabilityProbe.waitAfterVNCSessionClose()
                                guard let self, !Task.isCancelled, !self.isClosing, case .reconnecting = self.phase else { return }
                                self.reconnectTask = nil
                                self.local.reconnectBackoffActive = false
                                if self.sceneInBackground {
                                    self.reconnectsOnReturn = true
                                    return
                                }
                                if !NetworkPathMonitor.shared.isSatisfied {
                                    self.local.waitingForNetworkPath = true
                                    return
                                }
                                if self.local.pathGeneration != targetPathGeneration {
                                    self.connect(with: credentials)
                                } else {
                                    self.connect(
                                        with: credentials,
                                        resolvedEndpoint: resolved.endpoint,
                                        viaProxyTunnel: resolved.viaProxyTunnel)
                                }
                                if case .failed = self.phase { return }
                                self.setPhaseState(.reconnecting(attempt: 1))
                            }
                        } else {
                            self.connect(
                                with: credentials,
                                resolvedEndpoint: resolved.endpoint,
                                viaProxyTunnel: resolved.viaProxyTunnel)
                        }
                        return
                    }
                }
            }

            Diagnostics.record(
                category: "session", event: "path_roam_liveness_check",
                fields: [
                    "isVideo": self.isVideo ? "true" : "false",
                    "expensive": NetworkPathMonitor.shared.isExpensive ? "true" : "false",
                    "constrained": NetworkPathMonitor.shared.isConstrained ? "true" : "false",
                ])
            self.beginRecoveryGate(reason: "path_roam_liveness", armFallbackIfConnected: true)
            if self.isVideo {
                current.requestKeyframe()
            } else {
                current.requestRefresh()
            }
            self.scheduleMode5RecoveryIfNeeded()
        }
    }

    private func resumeReconnectFromNetworkPath() {
        guard let credentials else { return }
        reconnectsOnReturn = false
        local.waitingForNetworkPath = false
        local.reconnectBackoffActive = false
        reconnectTask?.cancel()
        reconnectTask = nil
        let attempt = max(reconnectAttempts, 1)
        beginRecoveryGate(reason: "network_path_reconnect", armFallbackIfConnected: false)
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
        beginRecoveryGate(reason: "reconnect_now", armFallbackIfConnected: false)
        releaseAllKeys()
        teardown()
        reconnectAttempts = 0
        local.steppedDownToCoreDevice = false
        local.mode5RecoveryProbesThisPath = 0
        local.inPlaceMediaRestartAttempts = 0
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
            beginRecoveryGate(reason: "reconnect_waiting_network", armFallbackIfConnected: false)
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
        beginRecoveryGate(reason: "reconnect_scheduled", armFallbackIfConnected: false)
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
            // A manually selected address may have been removed during backoff.
            if case .failed = self.phase { return }
            self.setPhaseState(.reconnecting(attempt: attempt))
        }
    }
}
