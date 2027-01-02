import Atomics
import CoreGraphics
import Foundation

extension SessionController {
    var isDebugSamplingActive: Bool {
        local.diagnosticsSamplingTask != nil
    }

    var isHUDFPSSamplingActive: Bool {
        local.hudFPSSamplingTask != nil
    }

    var realtimeHUDFPSInteger: Int? {
        local.realtimeHUDFPSInteger
    }

    var realtimeHUDFPS: Double? {
        local.realtimeHUDFPSInteger.map(Double.init)
    }

    var realtimeHUDDelayMilliseconds: Double? {
        local.realtimeHUDDelayMilliseconds
    }

    func setDebugOverlayVisible(_ visible: Bool) {
        guard local.isDebugOverlayVisible != visible else { return }
        local.isDebugOverlayVisible = visible
        debugInfo.setPublishesUIState(visible)
        updateDebugSampling()
    }

    static func diagnosticsSamplingInterval(
        isDebugOverlayVisible: Bool,
        liveDiagnosticsServer: Bool,
        isLiveServerRunning: Bool
    ) -> TimeInterval {
        (isDebugOverlayVisible || liveDiagnosticsServer || isLiveServerRunning) ? 1 : 5
    }

    func updateDebugSampling() {
        debugInfo.setPublishesUIState(local.isDebugOverlayVisible)
        let shouldRun =
            phase == .connected
            && !sceneInBackground
            && screenVisible
            && (local.isDebugOverlayVisible || AppSettings.shared.collectDiagnostics)
        if shouldRun {
            let interval = Self.diagnosticsSamplingInterval(
                isDebugOverlayVisible: local.isDebugOverlayVisible,
                liveDiagnosticsServer: AppSettings.shared.liveDiagnosticsServer,
                isLiveServerRunning: Diagnostics.shared.isLiveServerRunning
            )
            if local.diagnosticsSamplingTask != nil && local.diagnosticsSamplingInterval == interval {
                updateHUDFPSSampling()
                return
            }
            local.diagnosticsSamplingTask?.cancel()
            local.diagnosticsSamplingInterval = interval
            if !debugInfo.isRunning.load(ordering: .relaxed) {
                local.hudNetworkSequenceFloor = 0
                debugInfo.start()
            }
            local.diagnosticsSamplingTask = Task { [weak self] in
                while !Task.isCancelled, let self, self.debugInfo.isRunning.load(ordering: .relaxed) {
                    await self.sampleDebugInfoAsync()
                    try? await Task.sleep(seconds: interval)
                }
            }
            updateHUDFPSSampling()
        } else {
            stopDebugSampling(finalizeSession: false)
        }
    }

    func stopDebugSampling(finalizeSession: Bool = false) {
        stopHUDFPSSampling(requireFreshNetworkSample: true)
        local.diagnosticsSamplingTask?.cancel()
        local.diagnosticsSamplingTask = nil
        local.diagnosticsSamplingInterval = 0
        if debugInfo.isRunning.load(ordering: .relaxed) {
            debugInfo.stop(finalizeSession: finalizeSession)
        } else if finalizeSession {
            Diagnostics.finalizeSessionMetrics(sessionID: debugInfo.sessionID)
        }
    }

    func updateHUDFPSSampling() {
        let shouldRun = PresentedFPSWindow.shouldSample(
            isHUDVisible: local.isDebugOverlayVisible,
            isConnected: phase == .connected,
            isSceneInBackground: sceneInBackground,
            isScreenVisible: screenVisible
        )
        if shouldRun {
            guard local.hudFPSSamplingTask == nil else { return }
            local.hudFPSWindow.reset()
            sampleHUDMetricsOnce()
            local.hudFPSSamplingTask = Task { [weak self] in
                while !Task.isCancelled, let self {
                    try? await Task.sleep(seconds: PresentedFPSWindow.defaultSampleInterval)
                    guard !Task.isCancelled else { break }
                    self.sampleHUDMetricsOnce()
                }
            }
        } else {
            stopHUDFPSSampling()
        }
    }

    func stopHUDFPSSampling(requireFreshNetworkSample: Bool = false) {
        local.hudFPSSamplingTask?.cancel()
        local.hudFPSSamplingTask = nil
        local.hudFPSWindow.reset()
        local.lastHUDDelayBucket = nil
        if requireFreshNetworkSample {
            local.hudNetworkSequenceFloor = debugInfo.latestNetworkSampleSequence
        }
        if local.realtimeHUDFPSInteger != nil {
            local.realtimeHUDFPSInteger = nil
        }
        if local.realtimeHUDDelayMilliseconds != nil {
            local.realtimeHUDDelayMilliseconds = nil
        }
    }

    private func sampleHUDMetricsOnce() {
        guard PresentedFPSWindow.shouldSample(
            isHUDVisible: local.isDebugOverlayVisible,
            isConnected: phase == .connected,
            isSceneInBackground: sceneInBackground,
            isScreenVisible: screenVisible
        ) else {
            stopHUDFPSSampling()
            return
        }
        guard let snapshot = debugInfo.realtimeHUDSnapshot else {
            local.hudFPSWindow.reset()
            local.lastHUDDelayBucket = nil
            if local.realtimeHUDFPSInteger != nil {
                local.realtimeHUDFPSInteger = nil
            }
            if local.realtimeHUDDelayMilliseconds != nil {
                local.realtimeHUDDelayMilliseconds = nil
            }
            return
        }
        let nowNanos = clock_gettime_nsec_np(CLOCK_MONOTONIC)
        let fps = local.hudFPSWindow.record(
            run: snapshot.run,
            cumulativeFrames: snapshot.cumulativePresentedFrames,
            monotonicNanos: nowNanos
        )
        let roundedFPS = PresentedFPSWindow.formattedIntegerFPS(fps)
        if local.realtimeHUDFPSInteger != roundedFPS {
            local.realtimeHUDFPSInteger = roundedFPS
        }
        if debugInfo.latestNetworkSampleSequence < local.hudNetworkSequenceFloor {
            local.hudNetworkSequenceFloor = 0
        }
        let networkMs = PresentedFPSWindow.resolvedNetworkMilliseconds(
            latestNetworkMs: debugInfo.latestNetworkMilliseconds,
            sampleSequence: debugInfo.latestNetworkSampleSequence,
            requiredSequenceExclusive: local.hudNetworkSequenceFloor
        )
        let delays = local.hudFPSWindow.recordDelayTotals(
            run: snapshot.run,
            deviceSeconds: snapshot.cumulativeDeviceDelaySeconds,
            deviceCount: snapshot.cumulativeDeviceDelayCount,
            remoteSeconds: snapshot.cumulativeRemoteDelaySeconds,
            remoteCount: snapshot.cumulativeRemoteDelayCount
        )
        let delayMs = PresentedFPSWindow.estimatedDelayMilliseconds(
            networkMs: networkMs,
            remoteMs: delays.remoteMs,
            deviceMs: delays.deviceMs
        )
        let delayBucket = PresentedFPSWindow.delayDisplayBucket(delayMs)
        if local.lastHUDDelayBucket != delayBucket {
            local.lastHUDDelayBucket = delayBucket
            local.realtimeHUDDelayMilliseconds = delayBucket.map(Double.init)
        }
    }

    func sampleDebugInfo() {
        Task { [weak self] in
            await self?.sampleDebugInfoAsync()
        }
    }

    private func sampleDebugInfoAsync() async {
        let sampledSession = phase == .connected ? session : nil
        let statistics: SessionStatistics?
        if let sampledSession {
            statistics = await Task.detached(priority: .utility) {
                sampledSession.statistics()
            }.value
            guard !Task.isCancelled, phase == .connected, !sceneInBackground, screenVisible,
                let currentSession = session,
                (currentSession as AnyObject) === (sampledSession as AnyObject)
            else { return }
        } else {
            statistics = nil
        }
        if let rtt = statistics?.roundTripMilliseconds {
            local.lastKnownRoundTripMilliseconds = rtt
        }
        applyDebugSample(statistics)
    }

    private func applyDebugSample(_ statistics: SessionStatistics?) {
        pipeline.setVerifiedLANRoute(isVerifiedLANTransport)
        let network = local.sessionNetworkConfiguration ?? networkConfiguration
        let videoMode: String? = usesHighPerformance
            ? (network.usesCoreDevice ? "coreDevice" : "remoteDesktop")
            : nil
        let audio = sink?.audioTelemetry
        let presentation = isVideo ? pipeline.presentationSample : nil
        let enrichment = Diagnostics.shared.isEnabled ? makeDiagnosticSessionEnrichment(statistics) : nil
        debugInfo.hostID = enrichment?.hostID
        let context = DebugInfoMonitor.SampleContext(
            hostID: enrichment?.hostID,
            videoCodec: isVideo ? info.videoCodec : nil,
            pixelFormat: isVideo ? pipeline.pixelFormatFourCC : nil,
            networkQuality: network.quality.rawValue,
            videoMode: videoMode,
            bands: isVideo ? effectiveStreamBands : nil,
            jitterHoldMs: isVideo ? pipeline.jitterHoldMilliseconds : nil,
            baselineDriftMs: presentation?.baselineDriftMs,
            jitterQuantileMs: presentation?.jitterMs,
            scheduledQueueDepth: presentation?.depth,
            drawableWaitMs: pipeline.drawableWaitMilliseconds,
            droppedFrames: isVideo ? pipeline.droppedFrameCount : nil,
            decodedFrames: isVideo ? pipeline.decodedFrameCount : nil,
            lateDroppedFrames: isVideo ? pipeline.lateDroppedFrameCount : nil,
            audioTargetMs: audio?.targetMilliseconds,
            audioSlackMs: audio?.slackMilliseconds,
            audioUnderruns: audio?.underrunCount,
            audioSkips: audio?.skipCount,
            audioConceals: audio?.concealCount,
            audioLostPackets: audio?.lostPackets,
            viewportWidth: enrichment?.viewportWidth,
            viewportHeight: enrichment?.viewportHeight,
            negotiatedWidth: enrichment?.negotiatedWidth,
            negotiatedHeight: enrichment?.negotiatedHeight,
            negotiatedDensity: enrichment?.negotiatedDensity,
            connectionMode: enrichment?.connectionMode,
            networkPath: enrichment?.networkPath,
            remoteProtocol: enrichment?.remoteProtocol,
            rttProxyMs: enrichment?.rttProxyMs,
            wakeUnlockPhase: enrichment?.wakeUnlockPhase,
            portraitDockMode: enrichment?.portraitDockMode
        )
        debugInfo.sample(statistics, context: context)
    }

    private func makeDiagnosticSessionEnrichment(_ statistics: SessionStatistics?) -> DiagnosticSessionEnrichment {
        #if os(iOS)
        let rawViewport = sessionGeometry.size
        #else
        let rawViewport = windowSize ?? .zero
        #endif
        let viewportWidth = rawViewport.width > 0 && rawViewport.width.isFinite ? Double(rawViewport.width) : nil
        let viewportHeight = rawViewport.height > 0 && rawViewport.height.isFinite ? Double(rawViewport.height) : nil

        let negotiatedWidth = info.framebufferWidth > 0 ? info.framebufferWidth : nil
        let negotiatedHeight = info.framebufferHeight > 0 ? info.framebufferHeight : nil
        let negotiatedDensity: Double? = (info.framebufferWidth > 0
            && info.framebufferPixelsPerCursorPixel > 0
            && info.framebufferPixelsPerCursorPixel.isFinite)
            ? info.framebufferPixelsPerCursorPixel
            : nil

        let isProxyTunnel = local.isProxyTunnel || info.viaProxyTunnel
        let connectionMode = diagnosticConnectionMode
        let networkPath: String = isProxyTunnel ? "proxyTunnel" : connectionMode

        let remoteProtocol: String = {
            switch route.remoteProtocol {
            case .vnc: return info.dialect == .apple ? "apple_vnc" : "vnc"
            case .rdp: return "rdp"
            }
        }()

        // Sanitized phase label only — never copy failure reason text or credentials.
        let wakeUnlockPhase: String? = (local.wakeUnlockCoordinatorStorage as? WakeUnlockCoordinator).map { coordinator in
            switch coordinator.phase {
            case .idle: "idle"
            case .waitingForSecureLoginReady: "waitingForSecureLoginReady"
            case .authenticatingBiometrics: "authenticatingBiometrics"
            case .passwordSubmitted: "passwordSubmitted"
            case .unlockedConfirmed: "unlockedConfirmed"
            case .failed: "failed"
            }
        }

        #if os(iOS)
        let portraitDockMode: String? = {
            guard isUnfoldedPhonePortrait else { return "other" }
            if isKeyboardVisible { return "keyboard" }
            return AppSettings.shared.portraitDockExpanded ? "expanded" : "collapsed"
        }()
        #else
        let portraitDockMode: String? = nil
        #endif

        return DiagnosticSessionEnrichment(
            hostID: computerID?.uuidString.lowercased(),
            monotonicMs: max(0, Int64(ProcessInfo.processInfo.systemUptime * 1000)),
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            negotiatedWidth: negotiatedWidth,
            negotiatedHeight: negotiatedHeight,
            negotiatedDensity: negotiatedDensity,
            connectionMode: connectionMode,
            networkPath: networkPath,
            remoteProtocol: remoteProtocol,
            activeMaxStallMs: debugInfo.latestActiveMaxStallMilliseconds,
            // Strictly report measured RTT for this sample; never carry forward stale RTT as current telemetry.
            rttProxyMs: statistics?.roundTripMilliseconds,
            wakeUnlockPhase: wakeUnlockPhase,
            portraitDockMode: portraitDockMode
        )
    }

    var isVerifiedLANTransport: Bool {
        let isProxyTunnel = local.isProxyTunnel || info.viaProxyTunnel
        return !isProxyTunnel
            && activeAddress.kind == .privateNetwork
            && !AddressPathClassifier.isAmbiguousHost(activeAddress.host)
            && !AddressPathClassifier.isPeerToPeerZone(activeAddress.host)
            && !NetworkConfiguration.isPrivateIPv4OffSubnet(activeAddress)
            && !isNetworkExpensiveOrConstrained
    }

    private var diagnosticConnectionMode: String {
        let isProxyTunnel = local.isProxyTunnel || info.viaProxyTunnel
        if activeAddress.kind == .tailscale {
            return "tailscale"
        }
        if isProxyTunnel {
            return "proxyTunnel"
        }
        switch activeAddress.kind {
        case .privateNetwork: return "lan"
        case .tailscale: return "tailscale"
        case .publicNetwork: return "remote"
        }
    }

    static func sanitizedDiagnosticTarget(_ address: ComputerAddress) -> String {
        var host = address.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let atIndex = host.lastIndex(of: "@") {
            host = String(host[host.index(after: atIndex)...])
        }
        if let schemeRange = host.range(of: "://") {
            host = String(host[schemeRange.upperBound...])
        }
        if let slashIndex = host.firstIndex(of: "/") {
            host = String(host[..<slashIndex])
        }
        if host.isEmpty {
            return Diagnostics.noDataValue
        }
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(formattedHost):\(address.port)"
    }

    func recordConnectRouteDiagnostics(source: String) {
        let isProxyTunnel = local.isProxyTunnel || info.viaProxyTunnel
        let connectionMode = diagnosticConnectionMode
        let networkPath = isProxyTunnel ? "proxyTunnel" : connectionMode
        pipeline.setVerifiedLANRoute(isVerifiedLANTransport)
        if source == "server_info_tunnel_update" {
            debugInfo.beginRecoveryTracking(reason: "path_switch", overwriteExisting: true)
        }
        Diagnostics.record(
            category: "session",
            event: "connect_route",
            fields: [
                "sessionID": debugInfo.sessionID,
                "hostID": computerID?.uuidString.lowercased() ?? Diagnostics.noDataValue,
                "source": source,
                "isProxyTunnel": isProxyTunnel ? "true" : "false",
                "connectionMode": connectionMode,
                "networkPath": networkPath,
                "addressKind": "\(activeAddress.kind)",
                "target": Self.sanitizedDiagnosticTarget(activeAddress),
                "singleLabelHost": activeAddress.isSingleLabelHostname ? "true" : "false",
                "endpointID": local.activeEndpointID?.uuidString.lowercased() ?? Diagnostics.noDataValue,
            ]
        )
    }

    func recordPhaseTransition(_ phase: SessionPhase) {
        let name: String
        let isProxyTunnel = local.isProxyTunnel || info.viaProxyTunnel
        let connectionMode = diagnosticConnectionMode
        var fields: [String: String] = [
            "sessionID": debugInfo.sessionID,
            "hostID": computerID?.uuidString.lowercased() ?? Diagnostics.noDataValue,
            "isVideo": isVideo ? "true" : "false",
            "touchesNatively": touchesNatively ? "true" : "false",
            "isProxyTunnel": isProxyTunnel ? "true" : "false",
            "connectionMode": connectionMode,
            "networkPath": isProxyTunnel ? "proxyTunnel" : connectionMode,
            "addressKind": "\(activeAddress.kind)",
            "target": Self.sanitizedDiagnosticTarget(activeAddress),
        ]
        switch phase {
        case .idle: name = "idle"
        case .connecting:
            name = "connecting"
            debugInfo.beginRecoveryTracking(reason: "connect", overwriteExisting: false)
        case .authenticating: name = "authenticating"
        case .waitingForPermission: name = "waitingForPermission"
        case .choosingSession: name = "choosingSession"
        case .preparingCursors: name = "preparingCursors"
        case .connected:
            name = "connected"
            pipeline.setVerifiedLANRoute(isVerifiedLANTransport)
        case .reconnecting(let attempt):
            name = "reconnecting"
            fields["attempt"] = "\(attempt)"
            debugInfo.beginRecoveryTracking(reason: "reconnect", overwriteExisting: true)
        case .disconnected:
            name = "disconnected"
            debugInfo.clearRecoveryTracking()
        case .failed(let failure):
            name = "failed"
            fields["failureKind"] = "\(failure.kind)"
            debugInfo.clearRecoveryTracking()
        }
        fields["phase"] = name
        Diagnostics.record(category: "session", event: "phase", fields: fields)
        switch phase {
        case .disconnected, .failed:
            stopDebugSampling(finalizeSession: true)
            Diagnostics.shared.flushPersistenceAsync()
        default:
            break
        }
    }

    static func clipboardDiagnosticFields(_ content: ClipboardContent) -> [String: String] {
        var flavors: Set<String> = []
        var bytes = 0
        for item in content {
            for (flavor, data) in item {
                flavors.insert(flavor)
                bytes += data.count
            }
        }
        return [
            "items": "\(content.count)",
            "flavors": flavors.sorted().joined(separator: ","),
            "bytes": "\(bytes)",
        ]
    }
}
