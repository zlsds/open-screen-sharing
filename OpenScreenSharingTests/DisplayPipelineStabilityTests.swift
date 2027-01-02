import AVFoundation
import CoreVideo
import Foundation
import XCTest
@testable import OpenScreenSharing

final class DisplayPipelineStabilityTests: XCTestCase {
    private func makePixelBuffer(width: Int = 16, height: Int = 16) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &buffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }

    private func makeFrame(
        buffer: CVPixelBuffer,
        capture: CFTimeInterval,
        arrival: CFTimeInterval,
        composed: CFTimeInterval? = nil,
        formatGeneration: UInt64 = 0
    ) -> DecodedVideoFrame {
        DecodedVideoFrame(
            pixelBuffer: buffer,
            strips: [],
            canvasHeight: 16,
            timing: FrameTiming(arrival: arrival, capture: capture, composed: composed),
            formatGeneration: formatGeneration
        )
    }

    private func makeStatistics(bytes: Int64, rttMs: Double = 12.0) -> SessionStatistics {
        SessionStatistics(
            roundTripMilliseconds: rttMs,
            receivedBytes: bytes,
            encoding: "HEVC 4:4:4 HDR",
            packets: PacketStatistics(received: 100, expected: 100),
            video: VideoStreamStatistics(
                losses: 0,
                keyframeRequests: 1,
                videoLatePackets: 0,
                oneWayDelayMilliseconds: 5.0
            )
        )
    }

    func testVerifiedLANOverridesInternetProfileCap() throws {
        let pipeline = DisplayPipeline()
        let buffer = try makePixelBuffer()
        pipeline.beginVideo()
        pipeline.setSchedulesPresentation(true, quality: .internet, lowLatency: false, isVerifiedLAN: true)

        XCTAssertTrue(pipeline.isUsingVerifiedLANProfile)
        XCTAssertLessThanOrEqual(pipeline.effectiveMaxJitterBufferMilliseconds, 25.0)
        XCTAssertLessThanOrEqual(pipeline.effectiveMaxFrameHoldMilliseconds, 35.0)
        XCTAssertLessThanOrEqual(pipeline.effectiveMaxScheduledDepth, 4)

        // Feed steady 60fps frames followed by a 170ms remote hiccup + burst.
        var t: CFTimeInterval = 100.0
        for _ in 0..<20 {
            let capture = t - 0.020
            pipeline.setVideoFrame(makeFrame(buffer: buffer, capture: capture, arrival: t), now: t) { _ in }
            _ = pipeline.consume(through: t + 0.040, now: t + 0.040)
            t += 1.0 / 60.0
        }

        // Simulate 170ms remote capture/encode hiccup dumping 6 frames in a burst.
        let hiccupArrival = t + 0.170
        for b in 0..<6 {
            let capture = t + Double(b) * (1.0 / 60.0) - 0.020
            let arrival = hiccupArrival + Double(b) * 0.001
            pipeline.setVideoFrame(makeFrame(buffer: buffer, capture: capture, arrival: arrival), now: arrival) { _ in }
        }

        // Jitter hold must remain clamped to the LAN cap (<= 25.5ms including 0.5ms allowance),
        // never spiking to 100ms, and backlog must shed instead of riding q=5..6.
        XCTAssertLessThanOrEqual(pipeline.jitterHoldMilliseconds, 25.6)
        let sample = try XCTUnwrap(pipeline.presentationSample)
        XCTAssertLessThanOrEqual(sample.depth, 4)
        XCTAssertGreaterThan(pipeline.lateDroppedFrameCount, 0)
        XCTAssertEqual(pipeline.decodedFrameCount, 26)

        // Subsequent normal ticks drain back cleanly without multi-second bloat.
        var drainTime = hiccupArrival + 0.040
        for i in 0..<5 {
            let capture = drainTime - 0.020
            pipeline.setVideoFrame(makeFrame(buffer: buffer, capture: capture, arrival: drainTime), now: drainTime) { _ in }
            _ = pipeline.consume(through: drainTime + 0.016, now: drainTime)
            drainTime += 1.0 / 60.0
            _ = i
        }
        let postDrain = try XCTUnwrap(pipeline.presentationSample)
        XCTAssertLessThanOrEqual(postDrain.depth, 2)
        XCTAssertLessThanOrEqual(pipeline.jitterHoldMilliseconds, 25.6)
    }

    func testWarmupBaselineSnapPreventsNegativeDriftAndHoldDivergence() throws {
        let pipeline = DisplayPipeline()
        let buffer = try makePixelBuffer()
        pipeline.beginVideo()
        pipeline.setSchedulesPresentation(true, quality: .internet, lowLatency: false, isVerifiedLAN: true)

        // First IDR keyframe arrives 140ms slower than subsequent P-frames.
        let t0: CFTimeInterval = 200.0
        pipeline.setVideoFrame(makeFrame(buffer: buffer, capture: t0 - 0.160, arrival: t0), now: t0) { _ in }
        _ = pipeline.consume(through: t0 + 0.040, now: t0 + 0.040)

        // Subsequent P-frames arrive at 20ms offset.
        for i in 1...10 {
            let arrival = t0 + Double(i) * (1.0 / 60.0)
            pipeline.setVideoFrame(makeFrame(buffer: buffer, capture: arrival - 0.020, arrival: arrival), now: arrival) { _ in }
            _ = pipeline.consume(through: arrival + 0.020, now: arrival + 0.020)
        }

        let sample = try XCTUnwrap(pipeline.presentationSample)
        // Must NOT accumulate -130ms IDR startup artifact in baselineDriftMs.
        XCTAssertGreaterThan(sample.baselineDriftMs, -10.0)
        XCTAssertLessThanOrEqual(pipeline.jitterHoldMilliseconds, 25.6)
    }

    func testRuntimeVerifiedLANRouteToggleClampsExistingInternetJitter() throws {
        let pipeline = DisplayPipeline()
        let buffer = try makePixelBuffer()
        pipeline.beginVideo()
        pipeline.setSchedulesPresentation(true, quality: .internet, lowLatency: false, isVerifiedLAN: false)
        XCTAssertEqual(pipeline.effectiveMaxJitterBufferMilliseconds, 110.0, accuracy: 0.1)

        // Build up high internet jitter hold.
        let t0: CFTimeInterval = 300.0
        pipeline.setVideoFrame(makeFrame(buffer: buffer, capture: t0 - 0.020, arrival: t0), now: t0) { _ in }
        for i in 1...12 {
            let arrival = t0 + Double(i) * 0.050
            let jitter = (i % 2 == 0) ? 0.095 : 0.020
            pipeline.setVideoFrame(makeFrame(buffer: buffer, capture: arrival - jitter, arrival: arrival), now: arrival) { _ in }
            _ = pipeline.consume(through: arrival + 0.150, now: arrival + 0.150)
        }

        // Now verify LAN route dynamically -> cap must immediately tighten to <=25.5ms.
        pipeline.setVerifiedLANRoute(true, now: t0 + 1.0)
        XCTAssertTrue(pipeline.isUsingVerifiedLANProfile)
        XCTAssertLessThanOrEqual(pipeline.effectiveMaxJitterBufferMilliseconds, 25.0)
        XCTAssertLessThanOrEqual(pipeline.jitterHoldMilliseconds, 25.6)
    }

    @MainActor
    func testSegmentedDiagnosticsMetricsAndRecoveryTracking() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let diagnostics = Diagnostics(
            directoryURL: tempDir,
            sessionSummaryPersistInterval: 0,
            stallSamplePersistInterval: 0,
            registersLifecycleObservers: false
        )
        diagnostics.isEnabled = true

        let monitor = DebugInfoMonitor(sessionID: "seg-test-1", sessionTitle: "Test Host", diagnostics: diagnostics)
        let t0: CFTimeInterval = 500.0
        monitor.beginRecoveryTracking(reason: "reconnect", at: t0)
        monitor.start(at: t0 + 0.100)
        let run = try XCTUnwrap(monitor.presentationRun)

        // Baseline sample (tick 0, unmeasured)
        monitor.sampleAt(
            makeStatistics(bytes: 1000),
            context: DebugInfoMonitor.SampleContext(
                videoCodec: "HEVC 4:4:4 HDR",
                networkQuality: "internet",
                decodedFrames: 0,
                lateDroppedFrames: 0,
                connectionMode: "lan",
                networkPath: "lan"
            ),
            now: t0 + 0.100
        )

        // First fresh frame presented 245ms after reconnect started.
        let firstPresent = t0 + 0.245
        monitor.pictureReady(1, arrival: firstPresent - 0.010, capture: firstPresent - 0.025, composed: firstPresent - 0.030)
        monitor.picturePresented(1, at: firstPresent, run: run)

        // Present 19 more frames with mostly 16.67ms intervals and one 40ms spike (so p95 captures the tail).
        var current = firstPresent
        for pic in 2...20 {
            let delta = (pic == 19) ? 0.040 : (1.0 / 60.0)
            current += delta
            monitor.pictureReady(pic, arrival: current - 0.010, capture: current - 0.025, composed: current - 0.030)
            monitor.picturePresented(pic, at: current, run: run)
        }

        // Tick 1 (1.0s elapsed): 30 frames decoded, 20 presented, 10 late-dropped.
        monitor.sampleAt(
            makeStatistics(bytes: 500_000),
            context: DebugInfoMonitor.SampleContext(
                videoCodec: "HEVC 4:4:4 HDR",
                networkQuality: "internet",
                decodedFrames: 30,
                lateDroppedFrames: 10,
                connectionMode: "lan",
                networkPath: "lan"
            ),
            now: t0 + 1.100
        )

        let snap = diagnostics.snapshot()
        let session = try XCTUnwrap(snap.sessions.first(where: { $0.sessionID == "seg-test-1" }))
        XCTAssertEqual(try XCTUnwrap(session.decodedFPS), 30.0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(session.presentedFPS), 20.0, accuracy: 0.5)
        XCTAssertGreaterThan(try XCTUnwrap(session.decodedFPS), try XCTUnwrap(session.presentedFPS))
        XCTAssertEqual(session.lateDroppedFrames, 10)
        XCTAssertEqual(try XCTUnwrap(session.recoveryToFirstFrameMs), 245.0, accuracy: 1.0)
        XCTAssertEqual(session.recoveryReason, "reconnect")
        XCTAssertEqual(session.recoveryStaticDesktop, false)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(session.frameIntervalP95Ms), 39.0)

        // Static desktop awareness during renegotiation recovery:
        monitor.resetVideoPendingFrames(at: t0 + 2.0)
        // Sample after >1.5s with no new frames -> marks pending recovery as static desktop.
        monitor.sampleAt(
            makeStatistics(bytes: 500_500),
            context: DebugInfoMonitor.SampleContext(decodedFrames: 30, lateDroppedFrames: 10),
            now: t0 + 3.8
        )
        // First fresh frame arrives at t0 + 4.1 -> recoveryStaticDesktop == true.
        monitor.pictureReady(21, arrival: t0 + 4.09, capture: t0 + 4.08, composed: t0 + 4.07)
        monitor.picturePresented(21, at: t0 + 4.10, run: run)
        monitor.sampleAt(
            makeStatistics(bytes: 520_000),
            context: DebugInfoMonitor.SampleContext(decodedFrames: 31, lateDroppedFrames: 10),
            now: t0 + 4.8
        )
        let updated = try XCTUnwrap(diagnostics.snapshot().sessions.first(where: { $0.sessionID == "seg-test-1" }))
        XCTAssertEqual(updated.recoveryReason, "renegotiation")
        XCTAssertEqual(updated.recoveryStaticDesktop, true)
        XCTAssertEqual(try XCTUnwrap(updated.recoveryToFirstFrameMs), 2100.0, accuracy: 1.0)
    }

    func testUnfinalizedSessionReconciliationAndCodableBackwardsCompatibility() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Verify legacy DiagnosticSessionMetrics JSON (without new optional fields) still decodes.
        let legacyJSON = """
        {"sessionID":"legacy-1","title":"Mac","updatedAt":"2027-01-01T14:29:59Z","stutters":2,"readyFPS":58.4,"shownFPS":58.4}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedLegacy = try decoder.decode(DiagnosticSessionMetrics.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.sessionID, "legacy-1")
        XCTAssertNil(decodedLegacy.decodedFPS)
        XCTAssertNil(decodedLegacy.presentedFPS)
        XCTAssertNil(decodedLegacy.frameIntervalP95Ms)
        XCTAssertNil(decodedLegacy.lateDroppedFrames)
        XCTAssertNil(decodedLegacy.recoveryToFirstFrameMs)

        // 2. Write a simulated orphaned active session (as if iOS killed app in background).
        do {
            let writer = Diagnostics(
                directoryURL: tempDir,
                sessionSummaryPersistInterval: 0,
                stallSamplePersistInterval: 0,
                registersLifecycleObservers: false
            )
            writer.isEnabled = true
            writer.storeSessionMetrics(
                DiagnosticSessionMetrics(
                    sessionID: "orphan-1",
                    title: "surge-mbp",
                    startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_120),
                    stutters: 3,
                    connectionMode: "lan",
                    networkPath: "lan"
                )
            )
            writer.flushPersistenceSync()
            let preData = try Data(contentsOf: writer.latestSessionFileURL())
            let preSummary = try decoder.decode(PersistedLatestSessionSummary.self, from: preData)
            XCTAssertTrue(preSummary.isActive)
        }

        // 3. New Diagnostics instance on next launch reconciles the orphaned active session.
        let restarted = Diagnostics(
            directoryURL: tempDir,
            sessionSummaryPersistInterval: 0,
            stallSamplePersistInterval: 0,
            registersLifecycleObservers: false
        )
        restarted.flushPersistenceSync()

        let postData = try Data(contentsOf: restarted.latestSessionFileURL())
        let postSummary = try decoder.decode(PersistedLatestSessionSummary.self, from: postData)
        XCTAssertFalse(postSummary.isActive)
        XCTAssertNotNil(postSummary.endedAt)
        XCTAssertEqual(postSummary.session.sessionID, "orphan-1")

        let rolledText = try String(contentsOf: restarted.sessionsLogFileURL(), encoding: .utf8)
        XCTAssertTrue(rolledText.contains("orphan-1"))

        // 4. finalizeAllActiveSessions(sync: true) immediately finalizes active sessions cleanly.
        restarted.isEnabled = true
        restarted.storeSessionMetrics(
            DiagnosticSessionMetrics(
                sessionID: "term-1",
                title: "surge-mbp",
                updatedAt: Date(),
                stutters: 0
            )
        )
        restarted.finalizeAllActiveSessions(sync: true)
        let termData = try Data(contentsOf: restarted.latestSessionFileURL())
        let termSummary = try decoder.decode(PersistedLatestSessionSummary.self, from: termData)
        XCTAssertFalse(termSummary.isActive)
        XCTAssertEqual(termSummary.session.sessionID, "term-1")
    }

    func testProMotion120HzCadencePLLReducesJudderAndEliminatesOscillation() throws {
        let pipeline = DisplayPipeline()
        let buffer = try makePixelBuffer()
        pipeline.beginVideo()
        pipeline.setSchedulesPresentation(true, quality: .internet, lowLatency: false, isVerifiedLAN: true)

        XCTAssertLessThanOrEqual(pipeline.effectiveMaxJitterBufferMilliseconds, 20.0)
        XCTAssertLessThanOrEqual(pipeline.effectiveMaxFrameHoldMilliseconds, 30.0)

        let vsync: CFTimeInterval = 1.0 / 120.0
        var frames: [(capture: CFTimeInterval, arrival: CFTimeInterval)] = []
        var cap: CFTimeInterval = 100.0
        // Deterministic LCG for reproducible 59.94Hz stream with +/-1.2ms capture jitter and LAN encode variance.
        var rng: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextUnit() -> Double {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Double((rng >> 33) & 0x7FFF_FFFF) / Double(0x7FFF_FFFF)
        }
        for i in 0..<600 {
            let skip = (i > 0 && i % 41 == 0) ? 2.0 : 1.0
            cap += (1.0 / 59.94) * skip
            let capJitter = (nextUnit() - 0.5) * 0.0024
            let c = cap + capJitter
            let u = max(nextUnit(), 1e-4)
            let enc = min(0.014 + (-log(u) * 0.0028), 0.036)
            frames.append((capture: c, arrival: c + enc))
        }

        var presented: [(capture: CFTimeInterval, present: CFTimeInterval)] = []
        let captureByPicture = LockedState<[Int: CFTimeInterval]>(initialState: [:])
        var fi = 0
        var tickTime = frames[0].arrival - 0.0031
        while fi < frames.count || pipeline.hasPendingWork {
            tickTime += vsync
            let target = tickTime + vsync
            while fi < frames.count && frames[fi].arrival <= tickTime {
                let item = frames[fi]
                fi += 1
                pipeline.setVideoFrame(
                    makeFrame(buffer: buffer, capture: item.capture, arrival: item.arrival),
                    now: item.arrival
                ) { picture in
                    captureByPicture.withLock { $0[picture] = item.capture }
                }
            }
            let poll = pipeline.pollForRender(
                timestamp: tickTime,
                target: target,
                vsyncDuration: vsync,
                immediateCutoff: tickTime + min(vsync * 0.35, 0.004),
                highRefreshRate: true,
                needsRender: false,
                now: tickTime
            )
            if case .consume(let snap) = poll, let gen = snap.pictureGeneration,
               let c = captureByPicture.withLock({ $0[gen] })
            {
                pipeline.noteFrameCommitted(generation: gen)
                presented.append((capture: c, present: target))
            }
            if tickTime > frames.last!.arrival + 1.0 {
                break
            }
        }

        XCTAssertGreaterThan(presented.count, 500)
        var judder = 0
        var hits = 0
        var total = 0
        for i in 1..<presented.count {
            let cd = presented[i].capture - presented[i - 1].capture
            let pd = presented[i].present - presented[i - 1].present
            if cd > 0, cd <= 0.10 {
                let err = abs(pd - cd)
                if err > 0.006 { judder += 1 }
                if err <= 0.005 { hits += 1 }
                total += 1
            }
        }
        let judderRate = Double(judder) / Double(max(total, 1))
        let cadenceHit = Double(hits) / Double(max(total, 1))
        XCTAssertLessThanOrEqual(judderRate, 0.10, "Expected ProMotion 120Hz judder <= 10%, got \(judderRate * 100)%")
        XCTAssertGreaterThanOrEqual(cadenceHit, 0.88, "Expected ProMotion 120Hz cadence hit >= 88%, got \(cadenceHit * 100)%")
        XCTAssertLessThanOrEqual(pipeline.jitterHoldMilliseconds, 20.6)
    }

    func testBaselineDoesNotRatchetBelowP10OnSingleFastFrames() throws {
        let pipeline = DisplayPipeline()
        let buffer = try makePixelBuffer()
        pipeline.beginVideo()
        pipeline.setSchedulesPresentation(true, quality: .localNetwork, lowLatency: false, isVerifiedLAN: true)

        var t: CFTimeInterval = 400.0
        for i in 0..<180 {
            // Normal p10..p90 transit is 20..25ms, with an isolated 15ms fast frame every 15 frames.
            let offset: TimeInterval = (i >= 10 && i % 15 == 0) ? 0.015 : (0.020 + Double(i % 5) * 0.001)
            pipeline.setVideoFrame(makeFrame(buffer: buffer, capture: t - offset, arrival: t), now: t) { _ in }
            _ = pipeline.consume(through: t + 0.040, now: t + 0.040)
            t += 1.0 / 60.0
        }

        // Jitter hold should reflect real ~5ms spread, NOT +5ms inflated by ratcheting baseline down to 15ms.
        XCTAssertLessThanOrEqual(pipeline.jitterHoldMilliseconds, 8.0)
        let sample = try XCTUnwrap(pipeline.presentationSample)
        XCTAssertGreaterThan(sample.baselineDriftMs, -2.5)
    }

    func testAudioPlayerLANTargetResistsSingleOutlierSpike() throws {
        let format = AudioFormat(
            formatID: kAudioFormatLinearPCM,
            sampleRate: 48_000,
            channels: 2,
            framesPerPacket: 480,
            magicCookie: Data()
        )
        let player = try AudioPlayer(
            format: format,
            jitterProfile: .lowLatency,
            failed: { _ in },
            stopped: {}
        )
        defer { player.stop() }
        player.testPlayHook = { true }
        player.setInBackground(false)

        // Silent 480-frame stereo Int16 PCM packet (10ms).
        let silentPCM = Data(repeating: 0, count: 480 * 2 * MemoryLayout<Int16>.size)
        let t0: CFTimeInterval = 1000.0
        for i in 0..<120 {
            // Clean LAN +/-2ms jitter with ONE 65ms OS hiccup on packet 30.
            let jitter: TimeInterval = (i == 30) ? 0.065 : (Double(i % 5) * 0.0008)
            let arrival = t0 + Double(i) * 0.010 + jitter
            player.enqueueForTesting(
                AudioAccessUnit(data: silentPCM, timestamp: Int64(i * 480), lost: 0),
                arrival: arrival
            )
        }
        XCTAssertTrue(player.flushQueueForTesting())

        // Quantile estimator must ignore a single 65ms outlier instead of pinning audioTargetMs at ~81ms.
        XCTAssertLessThan(player.audioTargetMilliseconds, 25.0)
        XCTAssertGreaterThanOrEqual(player.audioTargetMilliseconds, 16.0)

        // Reset must clear both atomics and queue-owned measuring state cleanly.
        player.reset()
        XCTAssertTrue(player.flushQueueForTesting())
        XCTAssertEqual(player.audioTargetMilliseconds, 16.0, accuracy: 0.2)
    }
}
