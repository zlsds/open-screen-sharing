import AVFoundation
import Accelerate
import Atomics
import Foundation
import QuartzCore

nonisolated final class AudioPlayer: @unchecked Sendable {
    nonisolated enum JitterProfile: Equatable, Sendable {
        case lowLatency
        case balanced
        case resilient

        var minimumTarget: Double {
            switch self {
            case .lowLatency: 0.016
            case .balanced: 0.018
            case .resilient: 0.028
            }
        }

        var maximumTarget: Double {
            switch self {
            case .lowLatency: 0.12
            case .balanced: 0.20
            case .resilient: 0.32
            }
        }

        var windowDuration: Double {
            switch self {
            case .lowLatency: 3.0
            case .balanced: 4.0
            case .resilient: 6.0
            }
        }

        var jitterQuantile: Double {
            switch self {
            case .lowLatency: 0.95
            case .balanced: 0.95
            case .resilient: 0.98
            }
        }

        var targetDecay: Double {
            switch self {
            case .lowLatency: 0.030
            case .balanced: 0.025
            case .resilient: 0.012
            }
        }
    }

    nonisolated struct Telemetry: Equatable, Sendable {
        var targetMilliseconds: Double
        var slackMilliseconds: Double
        var underrunCount: Int
        var skipCount: Int
        var concealCount: Int
        var lostPackets: Int
    }

    private nonisolated enum PendingItem: Sendable {
        case audio(unit: AudioAccessUnit, arrival: CFTimeInterval)
        case control(@Sendable () -> Void)
    }

    private nonisolated struct InputQueueState {
        var items: [PendingItem] = []
        var drainScheduled = false
    }

    private let queue = DispatchQueue(label: "io.nekohasekai.screensharing.audio", qos: .userInteractive)
    private let inputQueue = LockedState(initialState: InputQueueState())
    private var inputBatch: [PendingItem] = []
    #if os(iOS)
    private let sessionToken = UUID()
    #endif
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var sourceActive: ManagedAtomic<Bool>?
    private var engineConfigurationObserver: (any NSObjectProtocol)?
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let isPCM: Bool
    private let channelCount: Int
    private let bytesPerFrame: Int
    private let ring: AudioRing
    private let output: AudioOutput
    private let packetFrames: Int
    private let sampleRate: Double
    private let fadeFrames: Int
    private let playingAtomic = ManagedAtomic<Bool>(false)
    private let stoppedAtomic = ManagedAtomic<Bool>(false)
    private let hasReceivedAudioAtomic = ManagedAtomic<Bool>(false)
    private let minimumTargetMicrosecondsAtomic: ManagedAtomic<Int>
    private let targetMicrosecondsAtomic: ManagedAtomic<Int>
    private let concealCountAtomic = ManagedAtomic<Int>(0)
    private let lostPacketsAtomic = ManagedAtomic<Int>(0)
    private var started = false
    private var foreground = false
    private var blocked = false
    private var interrupted = false
    private var resumeAfterInterruption = false
    private var hasReceivedAudio = false
    private var retryWork: DispatchWorkItem?
    private var decodeBuffers: (AVAudioPCMBuffer, AVAudioPCMBuffer)
    private var decodeIndex = 0
    private var hasPrevious = false
    private var compressedInput: AVAudioCompressedBuffer?
    private var concealBuffer: AVAudioPCMBuffer?
    private var needsConverterReset = false
    private var undecoded = 0
    private var silentPacketBytes: Data?
    private var consecutiveSilentAACFrames = 0
    private var origin: CFTimeInterval?
    private var lastTimestamp: Int64 = 0
    private var lastArrival: CFTimeInterval = 0
    private var mediaFrames: Int64 = 0
    private var lastLag = 0.0
    private var lagWindow: SlidingQuantileWindow
    private var unreviewed = 0
    private var lastObservedUnderruns = 0
    private var jitterProfile: JitterProfile
    private var target: Double
    private var lastSound = -CFTimeInterval.infinity
    private var quietTimer: DispatchSourceTimer?
    private var observers: [any NSObjectProtocol] = []
    private let failed: @Sendable (any Error) -> Void
    private let stopped: @Sendable () -> Void
    #if DEBUG
    var testTraceHook: (@Sendable (String) -> Void)?
    var testPlayHook: (@Sendable () -> Bool)?
    #endif

    private static let maxLagWindowCapacity = 480
    private static let minLagWindowSize = 40
    private static let reviewInterval = 20
    private static let baselineQuantile = 0.05
    private static let underrunBoost = 0.012
    private static let recoveryRetryDelays: [TimeInterval] = [0.15, 0.40, 0.80]
    private static let maximumFilledLoss = 0.11
    private static let fadedPackets = 3
    private static let minimumPause = 0.05
    private static let maximumPause = 600.0
    private static let restartJump = 1.0
    static let quietLimit = 5.0
    private static let maxDrainBatchSize = 32
    private static let wakeAudibleLevel: Float = 16 / 32768
    private static let holdAudibleLevel: Float = 4 / 32768
    private static let silentAACConfirmFrames = 4
    private static let maxCachedSilentPacketBytes = 64
    private static let int16ToFloatScale: Float = 1 / 32768

    init(
        format: AudioFormat,
        jitterProfile: JitterProfile = .balanced,
        failed: @escaping @Sendable (any Error) -> Void,
        stopped: @escaping @Sendable () -> Void
    ) throws {
        self.failed = failed
        self.stopped = stopped
        self.jitterProfile = jitterProfile
        self.target = jitterProfile.minimumTarget
        let minMicros = Int((jitterProfile.minimumTarget * 1_000_000).rounded())
        self.minimumTargetMicrosecondsAtomic = ManagedAtomic<Int>(minMicros)
        self.targetMicrosecondsAtomic = ManagedAtomic<Int>(minMicros)
        let pcm = format.formatID == kAudioFormatLinearPCM
        var description = AudioStreamBasicDescription(
            mSampleRate: format.sampleRate, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: format.framesPerPacket, mBytesPerFrame: 0, mChannelsPerFrame: format.channels, mBitsPerChannel: 0, mReserved: 0
        )
        let name = "\(Int(format.sampleRate)) Hz \(format.channels)-channel \(pcm ? "16-bit PCM" : "AAC-ELD")"
        guard
            let inputFormat = pcm
                ? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: format.sampleRate, channels: format.channels, interleaved: true)
                : AVAudioFormat(streamDescription: &description),
            let outputFormat = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: format.channels)
        else { throw MessageError("AVAudioFormat rejected \(name)") }
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw MessageError("AVAudioConverter can't decode \(name)")
        }
        if !pcm {
            converter.magicCookie = format.magicCookie
        }
        let initialFrames = max(1, Int(format.framesPerPacket))
        guard
            let decode0 = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(initialFrames)),
            let decode1 = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(initialFrames))
        else { throw MessageError("AVAudioPCMBuffer rejected \(name)") }
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.converter = converter
        self.isPCM = pcm
        self.channelCount = Int(format.channels)
        self.bytesPerFrame = pcm ? max(1, Int(inputFormat.streamDescription.pointee.mBytesPerFrame)) : 0
        self.decodeBuffers = (decode0, decode1)
        if !pcm {
            let initialPacketBytes = max(4096, initialFrames * max(1, Int(format.channels)) * 2)
            self.compressedInput = AVAudioCompressedBuffer(format: inputFormat, packetCapacity: 1, maximumPacketSize: initialPacketBytes)
        }
        packetFrames = Int(format.framesPerPacket)
        sampleRate = format.sampleRate
        lagWindow = SlidingQuantileWindow(
            capacity: Self.maxLagWindowCapacity,
            windowSize: Self.lagWindowSize(for: jitterProfile, sampleRate: format.sampleRate, packetFrames: Int(format.framesPerPacket))
        )
        fadeFrames = AudioOutput.fadeFrames(sampleRate: format.sampleRate)
        ring = AudioRing(channels: Int(format.channels), frames: Int(2 * format.sampleRate))
        ring.target.store(Int(jitterProfile.minimumTarget * format.sampleRate), ordering: .relaxed)
        output = AudioOutput(ring: ring, sampleRate: format.sampleRate)
        #if os(iOS)
        let center = NotificationCenter.default
        let audioSession = AVAudioSession.sharedInstance()
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: audioSession, queue: nil) { [weak self] notification in
                switch (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) {
                case .began: self?.interrupt()
                case .ended: self?.resume()
                default: break
                }
            })
        observers.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: audioSession, queue: nil) { [weak self] _ in
                self?.mediaServicesWereReset()
            })
        observers.append(
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: audioSession, queue: nil) { [weak self] _ in
                self?.routeChanged()
            })
        #endif
    }

    deinit {
        retryWork?.cancel()
        quietTimer?.cancel()
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        sourceActive?.store(false, ordering: .releasing)
        engine?.stopForRelease()
        #if os(iOS)
        RemoteAudioSession.releasePlayback(token: sessionToken)
        #endif
    }

    private func enqueueControl(discardTrailingAudio: Bool = false, _ body: @escaping @Sendable () -> Void) {
        inputQueue.withLock { state in
            if discardTrailingAudio {
                while case .audio = state.items.last {
                    state.items.removeLast()
                }
            }
            state.items.append(.control(body))
            guard !state.drainScheduled else { return }
            state.drainScheduled = true
            queue.async { [weak self] in
                self?.drainPendingItems()
            }
        }
    }

    #if DEBUG
    func enqueueForTesting(_ unit: AudioAccessUnit, arrival: CFTimeInterval) {
        guard !stoppedAtomic.load(ordering: .acquiring) else { return }
        inputQueue.withLock { state in
            guard !stoppedAtomic.load(ordering: .acquiring) else { return }
            state.items.append(.audio(unit: unit, arrival: arrival))
            guard !state.drainScheduled else { return }
            state.drainScheduled = true
            queue.async { [weak self] in
                self?.drainPendingItems()
            }
        }
    }

    @discardableResult
    func flushQueueForTesting(timeoutSeconds: TimeInterval = 2.0) -> Bool {
        let deadline = CACurrentMediaTime() + timeoutSeconds
        while true {
            queue.sync {}
            let done = inputQueue.withLock { state in
                state.items.isEmpty && !state.drainScheduled
            }
            if done {
                queue.sync {}
                return true
            }
            if CACurrentMediaTime() >= deadline {
                return false
            }
        }
    }
    #endif

    private static func lagWindowSize(for profile: JitterProfile, sampleRate: Double, packetFrames: Int) -> Int {
        let frames = max(1, packetFrames)
        let packetsPerSecond = sampleRate / Double(frames)
        let desired = Int((profile.windowDuration * packetsPerSecond).rounded())
        return min(max(desired, Self.minLagWindowSize), Self.maxLagWindowCapacity)
    }

    func setJitterProfile(_ profile: JitterProfile) {
        let minMicros = Int((profile.minimumTarget * 1_000_000).rounded())
        minimumTargetMicrosecondsAtomic.store(minMicros, ordering: .relaxed)
        enqueueControl { [self] in
            guard jitterProfile != profile else { return }
            jitterProfile = profile
            lagWindow.setWindowSize(Self.lagWindowSize(for: profile, sampleRate: sampleRate, packetFrames: packetFrames))
            if target < profile.minimumTarget {
                target = profile.minimumTarget
            } else if target > profile.maximumTarget {
                target = profile.maximumTarget
            }
            ring.target.store(Int(target * sampleRate), ordering: .relaxed)
            targetMicrosecondsAtomic.store(Int((target * 1_000_000).rounded()), ordering: .relaxed)
        }
    }

    func reset() {
        hasReceivedAudioAtomic.store(false, ordering: .relaxed)
        let minMicros = minimumTargetMicrosecondsAtomic.load(ordering: .relaxed)
        targetMicrosecondsAtomic.store(minMicros, ordering: .relaxed)
        concealCountAtomic.store(0, ordering: .relaxed)
        lostPacketsAtomic.store(0, ordering: .relaxed)
        output.resetTelemetry()
        enqueueControl { [self] in
            hasReceivedAudio = false
            origin = nil
            lastTimestamp = 0
            lastArrival = 0
            mediaFrames = 0
            lastLag = 0
            lagWindow.reset()
            unreviewed = 0
            lastObservedUnderruns = 0
            target = jitterProfile.minimumTarget
            ring.target.store(Int(target * sampleRate), ordering: .relaxed)
            targetMicrosecondsAtomic.store(Int((target * 1_000_000).rounded()), ordering: .relaxed)
        }
    }

    var audioTargetMilliseconds: Double {
        Double(targetMicrosecondsAtomic.load(ordering: .relaxed)) / 1000.0
    }

    var audioSlackMilliseconds: Double {
        Double(output.smoothedSlackMicroseconds.load(ordering: .relaxed)) / 1000.0
    }

    var audioUnderrunCount: Int {
        output.underrunCount.load(ordering: .relaxed)
    }

    var audioSkipCount: Int {
        output.skipCount.load(ordering: .relaxed)
    }

    var audioConcealCount: Int {
        concealCountAtomic.load(ordering: .relaxed)
    }

    var audioLostPackets: Int {
        lostPacketsAtomic.load(ordering: .relaxed)
    }

    func telemetrySnapshot() -> Telemetry? {
        guard hasReceivedAudioAtomic.load(ordering: .relaxed) else { return nil }
        return Telemetry(
            targetMilliseconds: audioTargetMilliseconds,
            slackMilliseconds: audioSlackMilliseconds,
            underrunCount: audioUnderrunCount,
            skipCount: audioSkipCount,
            concealCount: audioConcealCount,
            lostPackets: audioLostPackets
        )
    }

    func stop() {
        stoppedAtomic.store(true, ordering: .releasing)
        playingAtomic.store(false, ordering: .relaxed)
        inputQueue.withLock { state in
            state.items.removeAll(keepingCapacity: false)
            state.drainScheduled = false
            queue.async { [self] in
                #if DEBUG
                testTraceHook?("stop")
                #endif
                inputBatch.removeAll(keepingCapacity: false)
                foreground = false
                cancelPendingRetry()
                halt()
            }
        }
    }

    var isPlaying: Bool {
        playingAtomic.load(ordering: .relaxed)
    }

    func setInBackground(_ background: Bool) {
        enqueueControl { [self] in
            #if DEBUG
            testTraceHook?("background:\(background)")
            #endif
            foreground = !background
            if background {
                cancelPendingRetry()
            } else {
                let isRecentlyAudible = CACurrentMediaTime() - lastSound < Self.quietLimit
                let engineStopped = started && engine?.isRunning != true
                if engineStopped {
                    quietTimer?.cancel()
                    quietTimer = nil
                    teardownEngine()
                    #if os(iOS)
                    RemoteAudioSession.releasePlayback(token: sessionToken)
                    #endif
                }
                let shouldResume = isRecentlyAudible && (resumeAfterInterruption || engineStopped || (hasReceivedAudio && !started))
                resumeAfterInterruption = false
                interrupted = false
                blocked = false
                guard !stoppedAtomic.load(ordering: .relaxed), !started, shouldResume else { return }
                cancelPendingRetry()
                ring.requestFlush()
                attemptPlay(nextRetryIndex: 0, rebuildEngine: true)
            }
        }
    }

    private func play() {
        attemptPlay(nextRetryIndex: 0, rebuildEngine: false)
    }

    private func attemptPlay(nextRetryIndex: Int, rebuildEngine: Bool) {
        guard !stoppedAtomic.load(ordering: .relaxed), !started, foreground, !interrupted else { return }
        #if DEBUG
        if let testPlayHook {
            if testPlayHook() {
                cancelPendingRetry()
                blocked = false
                started = true
                playingAtomic.store(true, ordering: .relaxed)
            }
            return
        }
        #endif
        if rebuildEngine {
            teardownEngine()
        }
        do {
            #if os(iOS)
            try RemoteAudioSession.acquirePlayback(token: sessionToken)
            #endif
            let engine: AVAudioEngine
            if let existing = self.engine {
                engine = existing
            } else {
                let created = AVAudioEngine()
                let output = output
                let active = ManagedAtomic<Bool>(true)
                let source = AVAudioSourceNode(format: outputFormat) { isSilence, _, frameCount, buffers in
                    guard active.load(ordering: .acquiring) else {
                        let list = UnsafeMutableAudioBufferListPointer(buffers)
                        let byteCount = Int(frameCount) * MemoryLayout<Float>.stride
                        for buffer in list {
                            if let data = buffer.mData {
                                memset(data, 0, min(Int(buffer.mDataByteSize), byteCount))
                            }
                        }
                        isSilence.pointee = true
                        return noErr
                    }
                    if output.render(Int(frameCount), into: UnsafeMutableAudioBufferListPointer(buffers)) {
                        isSilence.pointee = true
                    }
                    return noErr
                }
                created.attach(source)
                created.connect(source, to: created.mainMixerNode, format: outputFormat)
                engineConfigurationObserver = NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange, object: created, queue: nil
                ) { [weak self, weak observedEngine = created] _ in
                    guard let self, let observedEngine else { return }
                    self.restart(for: observedEngine)
                }
                self.sourceActive = active
                self.sourceNode = source
                self.engine = created
                engine = created
            }
            ring.requestFlush()
            try engine.start()
            cancelPendingRetry()
            blocked = false
            started = true
            playingAtomic.store(true, ordering: .relaxed)
            stopWhenQuiet()
        } catch {
            playingAtomic.store(false, ordering: .relaxed)
            teardownEngine()
            #if os(iOS)
            RemoteAudioSession.releasePlayback(token: sessionToken)
            #endif
            if nextRetryIndex < Self.recoveryRetryDelays.count {
                scheduleRecovery(retryIndex: nextRetryIndex)
            } else {
                cancelPendingRetry()
                blocked = true
                failed(error)
                stopped()
            }
        }
    }

    private func scheduleRecovery(retryIndex: Int) {
        retryWork?.cancel()
        let delay = Self.recoveryRetryDelays[retryIndex]
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryWork = nil
            self.attemptPlay(nextRetryIndex: retryIndex + 1, rebuildEngine: true)
        }
        retryWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelPendingRetry() {
        retryWork?.cancel()
        retryWork = nil
    }

    private func teardownEngine() {
        if let observer = engineConfigurationObserver {
            NotificationCenter.default.removeObserver(observer)
            engineConfigurationObserver = nil
        }
        sourceActive?.store(false, ordering: .releasing)
        sourceActive = nil
        if let oldEngine = engine {
            engine = nil
            oldEngine.stopForRelease()
        }
        sourceNode = nil
        started = false
        playingAtomic.store(false, ordering: .relaxed)
    }

    private func restart(for observedEngine: AVAudioEngine) {
        enqueueControl { [self, weak observedEngine] in
            guard !stoppedAtomic.load(ordering: .relaxed) else { return }
            guard let observedEngine, self.engine === observedEngine else { return }
            let wasStarted = started
            let wasActive = wasStarted || blocked || (hasReceivedAudio && CACurrentMediaTime() - lastSound < Self.quietLimit)
            quietTimer?.cancel()
            quietTimer = nil
            // AVAudioEngineConfigurationChange can arrive while the engine still reports running, although its documentation
            // says the engine stops itself first (iOS 26.4.2, https://developer.apple.com/forums/thread/825253).
            started = false
            playingAtomic.store(false, ordering: .relaxed)
            ring.requestFlush()
            teardownEngine()
            if !foreground || interrupted {
                resumeAfterInterruption = resumeAfterInterruption || wasActive
                #if os(iOS)
                RemoteAudioSession.releasePlayback(token: sessionToken)
                #endif
                stopped()
                return
            }
            guard retryWork == nil, wasActive else {
                #if os(iOS)
                RemoteAudioSession.releasePlayback(token: sessionToken)
                #endif
                if wasStarted {
                    stopped()
                }
                return
            }
            blocked = false
            attemptPlay(nextRetryIndex: 0, rebuildEngine: true)
        }
    }

    func interrupt() {
        enqueueControl(discardTrailingAudio: true) { [self] in
            #if DEBUG
            testTraceHook?("interrupt")
            #endif
            resumeAfterInterruption = started || retryWork != nil || blocked
            interrupted = true
            blocked = true
            cancelPendingRetry()
            guard started else { return }
            ring.requestFlush()
            halt()
        }
    }

    func resume() {
        enqueueControl { [self] in
            #if DEBUG
            testTraceHook?("resume")
            #endif
            let shouldRecover =
                resumeAfterInterruption || blocked || (hasReceivedAudio && CACurrentMediaTime() - lastSound < Self.quietLimit)
            resumeAfterInterruption = false
            interrupted = false
            blocked = false
            guard !stoppedAtomic.load(ordering: .relaxed), foreground, !started, shouldRecover else { return }
            cancelPendingRetry()
            ring.requestFlush()
            attemptPlay(nextRetryIndex: 0, rebuildEngine: true)
        }
    }

    #if os(iOS)
    private func mediaServicesWereReset() {
        enqueueControl(discardTrailingAudio: true) { [self] in
            let wasActive =
                started || retryWork != nil || blocked || resumeAfterInterruption
                || (hasReceivedAudio && CACurrentMediaTime() - lastSound < Self.quietLimit)
            resumeAfterInterruption = false
            interrupted = false
            blocked = false
            cancelPendingRetry()
            quietTimer?.cancel()
            quietTimer = nil
            teardownEngine()
            #if os(iOS)
            RemoteAudioSession.releasePlayback(token: sessionToken)
            #endif
            ring.requestFlush()
            guard !stoppedAtomic.load(ordering: .relaxed), foreground, wasActive else { return }
            scheduleRecovery(retryIndex: 0)
        }
    }

    private func routeChanged() {
        enqueueControl { [self] in
            guard !stoppedAtomic.load(ordering: .relaxed), foreground, !interrupted, blocked, hasReceivedAudio else { return }
            cancelPendingRetry()
            blocked = false
            ring.requestFlush()
            attemptPlay(nextRetryIndex: 0, rebuildEngine: true)
        }
    }
    #endif

    private func halt() {
        quietTimer?.cancel()
        quietTimer = nil
        playingAtomic.store(false, ordering: .relaxed)
        let wasStarted = started
        ring.requestFlush()
        if wasStarted {
            engine?.stop()
            started = false
        }
        #if os(iOS)
        RemoteAudioSession.releasePlayback(token: sessionToken)
        #endif
        if wasStarted {
            stopped()
        }
    }

    private func stopWhenQuiet() {
        let quiet = CACurrentMediaTime() - lastSound
        guard quiet < Self.quietLimit else {
            halt()
            return
        }
        if quietTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.stopWhenQuiet() }
            timer.resume()
            quietTimer = timer
        }
        quietTimer?.schedule(deadline: .now() + (Self.quietLimit - quiet))
    }

    func enqueue(_ unit: AudioAccessUnit) {
        guard !stoppedAtomic.load(ordering: .acquiring) else { return }
        let arrival = CACurrentMediaTime()
        inputQueue.withLock { state in
            guard !stoppedAtomic.load(ordering: .acquiring) else { return }
            state.items.append(.audio(unit: unit, arrival: arrival))
            guard !state.drainScheduled else { return }
            state.drainScheduled = true
            queue.async { [weak self] in
                self?.drainPendingItems()
            }
        }
    }

    private func drainPendingItems() {
        if stoppedAtomic.load(ordering: .acquiring) {
            inputQueue.withLock { state in
                state.items.removeAll(keepingCapacity: false)
                state.drainScheduled = false
            }
            inputBatch.removeAll(keepingCapacity: false)
            return
        }
        // Drain a bounded prefix from the unified FIFO queue so every audio unit and
        // every lifecycle/interruption/route control closure executes in strict FIFO order
        // without older audio units ever executing under newer control state.
        let hasWork = inputQueue.withLock { state -> Bool in
            guard !state.items.isEmpty else {
                state.drainScheduled = false
                return false
            }
            inputBatch.removeAll(keepingCapacity: true)
            let count = min(state.items.count, Self.maxDrainBatchSize)
            if count == state.items.count {
                swap(&state.items, &inputBatch)
            } else {
                inputBatch.append(contentsOf: state.items[..<count])
                state.items.removeFirst(count)
            }
            return true
        }
        guard hasWork else { return }
        for item in inputBatch {
            if stoppedAtomic.load(ordering: .acquiring) {
                inputBatch.removeAll(keepingCapacity: false)
                inputQueue.withLock { state in
                    state.items.removeAll(keepingCapacity: false)
                    state.drainScheduled = false
                }
                return
            }
            switch item {
            case .audio(let unit, let arrival):
                process(unit, arrival: arrival)
            case .control(let body):
                body()
            }
        }
        inputBatch.removeAll(keepingCapacity: true)
        inputQueue.withLock { state in
            if stoppedAtomic.load(ordering: .acquiring) {
                state.items.removeAll(keepingCapacity: false)
                state.drainScheduled = false
                return
            }
            guard !state.items.isEmpty else {
                state.drainScheduled = false
                return
            }
            queue.async { [weak self] in
                self?.drainPendingItems()
            }
        }
    }

    private func process(_ unit: AudioAccessUnit, arrival: CFTimeInterval) {
        #if DEBUG
        testTraceHook?("packet:\(unit.timestamp):fg=\(foreground):int=\(interrupted)")
        #endif
        measure(arrival, timestamp: unit.timestamp, lost: unit.lost)
        hasReceivedAudio = true
        hasReceivedAudioAtomic.store(true, ordering: .relaxed)
        if unit.lost > 0 {
            lostPacketsAtomic.wrappingIncrement(by: unit.lost, ordering: .relaxed)
        }
        if !started && (!foreground || blocked || interrupted) {
            hasPrevious = false
            undecoded = 0
            needsConverterReset = true
            silentPacketBytes = nil
            consecutiveSilentAACFrames = 0
            return
        }
        if isPCM && !started {
            let frames = unit.data.count / bytesPerFrame
            if frames == 0 {
                undecoded += unit.lost + 1
                return
            }
            if !Self.isInt16PCMAudible(unit.data, bytesPerFrame: bytesPerFrame, channelCount: channelCount) {
                undecoded = 0
                hasPrevious = false
                return
            }
        }
        let lost = unit.lost + undecoded
        if !isPCM && !started && lost == 0 && !needsConverterReset
            && consecutiveSilentAACFrames >= Self.silentAACConfirmFrames
            && unit.data == silentPacketBytes
        {
            hasPrevious = false
            #if DEBUG
            testTraceHook?("aac-skip:\(unit.timestamp)")
            #endif
            return
        }
        if lost > 0 {
            silentPacketBytes = nil
            consecutiveSilentAACFrames = 0
            if !shouldFillLoss(lost) {
                needsConverterReset = true
            }
        }
        guard let pcm = decode(unit.data) else {
            undecoded = lost + 1
            needsConverterReset = true
            silentPacketBytes = nil
            consecutiveSilentAACFrames = 0
            return
        }
        undecoded = 0
        defer {
            decodeIndex = 1 - decodeIndex
            hasPrevious = true
        }
        let peak = peakLevel(of: pcm)
        if !isPCM {
            if !started && lost == 0 && unit.data.count <= Self.maxCachedSilentPacketBytes && peak <= Self.holdAudibleLevel {
                if silentPacketBytes == unit.data {
                    consecutiveSilentAACFrames += 1
                } else {
                    silentPacketBytes = unit.data
                    consecutiveSilentAACFrames = 1
                }
            } else {
                silentPacketBytes = nil
                consecutiveSilentAACFrames = 0
            }
        }
        let threshold = started ? Self.holdAudibleLevel : Self.wakeAudibleLevel
        if peak > threshold {
            lastSound = arrival
            if foreground, !blocked, !interrupted, retryWork == nil {
                play()
            }
        }
        guard started else { return }
        if lost > 0 {
            conceal(lost, before: pcm)
        }
        write(pcm, frames: Int(pcm.frameLength))
    }

    static func isInt16PCMAudible(_ data: Data, bytesPerFrame: Int, channelCount: Int, threshold: Int16 = 16) -> Bool {
        guard bytesPerFrame > 0, channelCount > 0, threshold >= 0 else { return false }
        let frames = data.count / bytesPerFrame
        let sampleCount = frames * channelCount
        let byteCount = sampleCount * MemoryLayout<Int16>.size
        guard byteCount > 0, byteCount <= data.count else { return false }
        let limit = UInt16(bitPattern: threshold)
        let span = limit &* 2
        return data.withUnsafeBytes { raw in
            guard raw.baseAddress != nil else { return false }
            var offset = 0
            let wordEnd = byteCount & ~7
            while offset < wordEnd {
                let word = raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                if word != 0 {
                    let s0 = UInt16(truncatingIfNeeded: word) &+ limit
                    let s1 = UInt16(truncatingIfNeeded: word >> 16) &+ limit
                    let s2 = UInt16(truncatingIfNeeded: word >> 32) &+ limit
                    let s3 = UInt16(truncatingIfNeeded: word >> 48) &+ limit
                    if s0 > span || s1 > span || s2 > span || s3 > span {
                        return true
                    }
                }
                offset += 8
            }
            while offset < byteCount {
                let sample = raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self) &+ limit
                if sample > span {
                    return true
                }
                offset += 2
            }
            return false
        }
    }

    private func peakLevel(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData else { return 0 }
        let frames = vDSP_Length(buffer.frameLength)
        guard frames > 0 else { return 0 }
        var maxPeak: Float = 0
        for channel in 0..<channelCount {
            var peak: Float = 0
            vDSP_maxmgv(channels[channel], 1, &peak, frames)
            if peak > maxPeak {
                maxPeak = peak
            }
        }
        return maxPeak
    }

    private func measure(_ arrival: CFTimeInterval, timestamp: Int64, lost: Int) {
        guard let origin else {
            restartMeasuring(at: arrival, timestamp: timestamp)
            return
        }
        let counted = Int64(lost + 1) * Int64(packetFrames)
        let step = timestamp - lastTimestamp
        let pause = Double(step - counted) / sampleRate
        let paused = pause > Self.minimumPause && pause < Self.maximumPause && arrival - lastArrival > pause / 2
        lastTimestamp = timestamp
        lastArrival = arrival
        mediaFrames += paused ? step : counted
        let lag = arrival - origin - Double(mediaFrames) / sampleRate
        guard abs(lag - lastLag) < Self.restartJump else {
            restartMeasuring(at: arrival, timestamp: timestamp)
            return
        }
        lastLag = lag
        lagWindow.push(lag)
        let minTarget = jitterProfile.minimumTarget
        let maxTarget = jitterProfile.maximumTarget
        let observedUnderruns = output.underrunCount.load(ordering: .relaxed)
        if observedUnderruns > lastObservedUnderruns {
            lastObservedUnderruns = observedUnderruns
            target = min(max(target + Self.underrunBoost, minTarget), maxTarget)
        }
        unreviewed += 1
        let warmupReady = lagWindow.count >= 6 && lagWindow.count < Self.reviewInterval && unreviewed >= 6
        if unreviewed >= Self.reviewInterval || warmupReady {
            let reviewedPackets = unreviewed
            unreviewed = 0
            let lowLag = lagWindow.quantile(Self.baselineQuantile) ?? lag
            let highLag = lagWindow.quantile(jitterProfile.jitterQuantile) ?? lag
            let wanted = min(max(highLag - lowLag, 0) + minTarget, maxTarget)
            if wanted >= target {
                target = wanted
            } else {
                let decay = jitterProfile.targetDecay * Double(reviewedPackets * packetFrames) / sampleRate
                target = max(wanted, target - decay)
            }
        }
        ring.target.store(Int(target * sampleRate), ordering: .relaxed)
        targetMicrosecondsAtomic.store(Int((target * 1_000_000).rounded()), ordering: .relaxed)
    }

    private func restartMeasuring(at arrival: CFTimeInterval, timestamp: Int64) {
        origin = arrival
        lastTimestamp = timestamp
        lastArrival = arrival
        mediaFrames = 0
        lastLag = 0
        lagWindow.reset()
        unreviewed = 0
        lastObservedUnderruns = output.underrunCount.load(ordering: .relaxed)
        target = jitterProfile.minimumTarget
        ring.target.store(Int(target * sampleRate), ordering: .relaxed)
        targetMicrosecondsAtomic.store(Int((target * 1_000_000).rounded()), ordering: .relaxed)
    }

    private func shouldFillLoss(_ lost: Int) -> Bool {
        let lostFrames = lost * packetFrames
        return Double(lostFrames) / sampleRate <= max(Self.maximumFilledLoss, target)
    }

    private func conceal(_ lost: Int, before next: AVAudioPCMBuffer) {
        guard hasPrevious else { return }
        let previous = decodeIndex == 0 ? decodeBuffers.1 : decodeBuffers.0
        guard let source = previous.floatChannelData, let destination = next.floatChannelData else { return }
        let length = Int(previous.frameLength)
        guard length > 1 else { return }
        let lostFrames = lost * packetFrames
        let filled = shouldFillLoss(lost) ? lostFrames : 0
        let joined = min(fadeFrames, Int(next.frameLength))
        let total = filled + joined
        guard total > 0 else { return }
        concealCountAtomic.wrappingIncrement(ordering: .relaxed)
        let filler: AVAudioPCMBuffer
        if let existing = concealBuffer, Int(existing.frameCapacity) >= total {
            filler = existing
        } else {
            guard let created = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(total)) else { return }
            concealBuffer = created
            filler = created
        }
        guard let fill = filler.floatChannelData else { return }
        let last = length - 1
        let period = 2 * last
        let fading = Float(Self.fadedPackets * packetFrames)
        let invFading = 1 / fading
        let activeFrames = min(total, Int(fading.rounded(.up)))
        let invJoinedPlus1 = 1 / Float(joined + 1)
        for channel in 0..<channelCount {
            let src = source[channel]
            let dst = destination[channel]
            let fl = fill[channel]
            for frame in 0..<activeFrames {
                let turn = (frame + 1) % period
                let index = turn <= last ? last - turn : turn - last
                let scale = 1 - Float(frame) * invFading
                fl[frame] = scale > 0 ? src[index] * scale : 0
            }
            if activeFrames < total {
                memset(fl.advanced(by: activeFrames), 0, (total - activeFrames) * MemoryLayout<Float>.stride)
            }
            for frame in 0..<joined {
                let weight = Float(frame + 1) * invJoinedPlus1
                dst[frame] = fl[filled + frame] * (1 - weight) + dst[frame] * weight
            }
        }
        if filled > 0 {
            write(filler, frames: filled)
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer, frames: Int) {
        if !ring.write(buffer, frames: frames) {
            ring.requestFlush()
        }
    }

    private func currentDecodeBuffer(minFrames: Int) -> AVAudioPCMBuffer? {
        let existing = decodeIndex == 0 ? decodeBuffers.0 : decodeBuffers.1
        if Int(existing.frameCapacity) >= minFrames {
            return existing
        }
        guard let grown = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(minFrames)) else {
            return nil
        }
        if decodeIndex == 0 {
            decodeBuffers.0 = grown
        } else {
            decodeBuffers.1 = grown
        }
        return grown
    }

    private func decode(_ data: Data) -> AVAudioPCMBuffer? {
        guard !data.isEmpty else { return nil }
        if isPCM {
            let frames = data.count / bytesPerFrame
            guard frames > 0, let pcm = currentDecodeBuffer(minFrames: frames), let destination = pcm.floatChannelData else { return nil }
            let channels = channelCount
            var scale = Self.int16ToFloatScale
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                if Int(bitPattern: base) & 1 == 0 {
                    let samples = base.assumingMemoryBound(to: Int16.self)
                    let stride = vDSP_Stride(channels)
                    let count = vDSP_Length(frames)
                    for channel in 0..<channels {
                        let dst = destination[channel]
                        vDSP_vflt16(samples.advanced(by: channel), stride, dst, 1, count)
                        vDSP_vsmul(dst, 1, &scale, dst, 1, count)
                    }
                } else {
                    for channel in 0..<channels {
                        let dst = destination[channel]
                        var byteOffset = channel * MemoryLayout<Int16>.size
                        let byteStride = channels * MemoryLayout<Int16>.size
                        for frame in 0..<frames {
                            dst[frame] = Float(raw.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self)) * scale
                            byteOffset += byteStride
                        }
                    }
                }
            }
            pcm.frameLength = AVAudioFrameCount(frames)
            return pcm
        }
        if needsConverterReset {
            converter.reset()
            needsConverterReset = false
        }
        let compressed: AVAudioCompressedBuffer
        if let existing = compressedInput, existing.maximumPacketSize >= data.count {
            compressed = existing
        } else {
            let newMax = max(data.count, (compressedInput?.maximumPacketSize ?? 2048) * 2)
            let created = AVAudioCompressedBuffer(format: inputFormat, packetCapacity: 1, maximumPacketSize: newMax)
            compressedInput = created
            compressed = created
        }
        data.withUnsafeBytes { raw in
            compressed.data.copyMemory(from: raw.baseAddress!, byteCount: data.count)
        }
        compressed.byteLength = UInt32(data.count)
        compressed.packetCount = 1
        compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count))
        guard let pcm = currentDecodeBuffer(minFrames: max(1, packetFrames)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(max(1, packetFrames))
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return compressed
        }
        guard status != .error, pcm.frameLength > 0 else { return nil }
        return pcm
    }
}

private nonisolated struct SlidingQuantileWindow {
    private let capacity: Int
    private var windowSize: Int
    private var ring: [Double]
    private var sorted: [Double]
    private var tail = 0
    private(set) var count = 0

    init(capacity: Int, windowSize: Int) {
        let cap = max(1, capacity)
        self.capacity = cap
        self.windowSize = min(max(1, windowSize), cap)
        self.ring = [Double](repeating: 0, count: cap)
        self.sorted = [Double](repeating: 0, count: cap)
    }

    mutating func reset() {
        tail = 0
        count = 0
    }

    mutating func setWindowSize(_ newWindow: Int) {
        let clamped = min(max(1, newWindow), capacity)
        windowSize = clamped
        while count > clamped {
            let evicted = ring[tail]
            tail = (tail + 1) % capacity
            removeSorted(evicted)
            count -= 1
        }
        if count == 0 {
            tail = 0
        }
    }

    func quantile(_ q: Double) -> Double? {
        guard count > 0 else { return nil }
        let clampedQ = min(max(q, 0.0), 1.0)
        let index = min(max(Int(Double(count - 1) * clampedQ), 0), count - 1)
        return sorted[index]
    }

    mutating func push(_ value: Double) {
        if count < windowSize {
            let writeIdx = (tail + count) % capacity
            ring[writeIdx] = value
            let ins = lowerBound(value, lo: 0, hi: count)
            if ins < count {
                for i in stride(from: count, to: ins, by: -1) {
                    sorted[i] = sorted[i - 1]
                }
            }
            sorted[ins] = value
            count += 1
            return
        }
        let evicted = ring[tail]
        ring[tail] = value
        tail = (tail + 1) % capacity
        guard evicted != value else { return }
        let oldIdx = min(lowerBound(evicted, lo: 0, hi: count), count - 1)
        if value > evicted {
            let pos = lowerBound(value, lo: oldIdx + 1, hi: count)
            let target = pos - 1
            if target > oldIdx {
                for i in oldIdx..<target {
                    sorted[i] = sorted[i + 1]
                }
            }
            sorted[target] = value
        } else {
            let target = lowerBound(value, lo: 0, hi: oldIdx)
            if target < oldIdx {
                for i in stride(from: oldIdx, to: target, by: -1) {
                    sorted[i] = sorted[i - 1]
                }
            }
            sorted[target] = value
        }
    }

    private func lowerBound(_ value: Double, lo start: Int, hi end: Int) -> Int {
        var lo = start
        var hi = end
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if sorted[mid] < value {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private mutating func removeSorted(_ value: Double) {
        let idx = min(lowerBound(value, lo: 0, hi: count), count - 1)
        if idx + 1 < count {
            for i in idx..<(count - 1) {
                sorted[i] = sorted[i + 1]
            }
        }
    }
}

nonisolated final class AudioRing: @unchecked Sendable {
    let channels: Int
    let capacity: Int
    let mask: Int
    private let samples: UnsafeMutablePointer<Float>
    let written = ManagedAtomic<Int>(0)
    let read = ManagedAtomic<Int>(0)
    let target = ManagedAtomic<Int>(0)
    let flushTarget = ManagedAtomic<Int64>(-1)

    func currentWritten() -> Int64 {
        Int64(written.load(ordering: .acquiring))
    }

    func requestFlush() {
        let target = currentWritten()
        var current = flushTarget.load(ordering: .acquiring)
        while current < target {
            let (exchanged, original) = flushTarget.compareExchange(
                expected: current,
                desired: target,
                ordering: .acquiringAndReleasing
            )
            if exchanged {
                return
            }
            current = original
        }
    }

    private static let history = 4

    init(channels: Int, frames: Int) {
        self.channels = max(1, channels)
        var capacity = 1
        while capacity < frames {
            capacity <<= 1
        }
        self.capacity = capacity
        mask = capacity - 1
        samples = .allocate(capacity: self.channels * capacity)
        samples.initialize(repeating: 0, count: self.channels * capacity)
    }

    deinit {
        samples.deallocate()
    }

    func write(_ buffer: AVAudioPCMBuffer, frames: Int) -> Bool {
        guard frames > 0, let source = buffer.floatChannelData else { return true }
        let end = written.load(ordering: .relaxed)
        guard end + frames - read.load(ordering: .acquiring) <= capacity - Self.history else { return false }
        let sourceChannels = Int(buffer.format.channelCount)
        let offset = end & mask
        let first = min(frames, capacity - offset)
        let remaining = frames - first
        for channel in 0..<channels {
            let from = source[min(channel, sourceChannels - 1)]
            let base = samples + channel &* capacity
            (base + offset).update(from: from, count: first)
            if remaining > 0 {
                base.update(from: from + first, count: remaining)
            }
        }
        written.store(end + frames, ordering: .releasing)
        return true
    }

    @inline(__always)
    func channelPointer(_ channel: Int) -> UnsafePointer<Float> {
        UnsafePointer(samples + channel &* capacity)
    }

    @inline(__always)
    func copyOut(channel: Int, from start: Int, count: Int, to destination: UnsafeMutablePointer<Float>) {
        let base = samples + channel &* capacity
        let offset = start & mask
        let first = min(count, capacity - offset)
        destination.update(from: base + offset, count: first)
        let remaining = count - first
        if remaining > 0 {
            (destination + first).update(from: base, count: remaining)
        }
    }
}

nonisolated final class AudioOutput: @unchecked Sendable {
    private let ring: AudioRing
    private let sampleRate: Double
    private let fadeFrames: Int
    private let skipFrames: Double
    private let resumeCushionFrames: Double
    private let fastResumeRearmFrames: Int
    private var position = 0
    private var phase = 0.0
    private var playing = false
    private var fastResumeAllowed = false
    private var stableFramesSinceResume = 0
    private var fadeIn = 0
    private var smoothedSlack = 0.0
    private var adjusting = false

    let smoothedSlackMicroseconds = ManagedAtomic<Int>(0)
    let underrunCount = ManagedAtomic<Int>(0)
    let skipCount = ManagedAtomic<Int>(0)

    private static let fadeDuration = 0.005
    private static let resumeCushionDuration = 0.025
    private static let fastResumeRearmDuration = 2.0
    private static let lookahead = 3
    private static let slackSmoothing = 0.5
    private static let rateGain = 0.25
    private static let fasterLimit = 0.01
    private static let slowerLimit = 0.005
    private static let driftStart = 0.01
    private static let driftSettled = 0.002
    private static let skipThreshold = 0.08

    static func fadeFrames(sampleRate: Double) -> Int {
        max(1, Int((fadeDuration * sampleRate).rounded()))
    }

    init(ring: AudioRing, sampleRate: Double) {
        self.ring = ring
        self.sampleRate = sampleRate
        fadeFrames = Self.fadeFrames(sampleRate: sampleRate)
        skipFrames = Self.skipThreshold * sampleRate
        resumeCushionFrames = Self.resumeCushionDuration * sampleRate
        fastResumeRearmFrames = Int((Self.fastResumeRearmDuration * sampleRate).rounded())
    }

    func resetTelemetry() {
        smoothedSlackMicroseconds.store(0, ordering: .relaxed)
        underrunCount.store(0, ordering: .relaxed)
        skipCount.store(0, ordering: .relaxed)
    }

    func render(_ count: Int, into list: UnsafeMutableAudioBufferListPointer) -> Bool {
        let flushTarget = ring.flushTarget.load(ordering: .acquiring)
        let written = ring.written.load(ordering: .acquiring)
        if flushTarget >= 0 {
            let clampedTarget = min(Int(flushTarget), written)
            let currentRead = ring.read.load(ordering: .acquiring)
            let nextPosition = min(max(max(position, currentRead), clampedTarget), written)
            position = nextPosition
            phase = 0
            playing = false
            fastResumeAllowed = false
            stableFramesSinceResume = 0
            fadeIn = 0
            smoothedSlack = 0
            adjusting = false
            smoothedSlackMicroseconds.store(0, ordering: .relaxed)
            ring.read.store(nextPosition, ordering: .releasing)
            _ = ring.flushTarget.compareExchange(
                expected: flushTarget,
                desired: -1,
                ordering: .acquiringAndReleasing
            )
        }
        let target = Double(ring.target.load(ordering: .relaxed))
        let reserve = Double(fadeFrames + Self.lookahead)
        var slack = Double(written - position) - phase - Double(count) - reserve
        if !playing {
            let resumeThreshold = fastResumeAllowed ? min(target, resumeCushionFrames) : target
            guard slack >= resumeThreshold else {
                smoothedSlackMicroseconds.store(Int((max(0, slack) / sampleRate * 1_000_000).rounded()), ordering: .relaxed)
                silence(list, from: 0, to: count)
                return true
            }
            let usedFastResume = fastResumeAllowed && resumeThreshold < target
            if slack - target > skipFrames {
                let skipped = Int(slack - target)
                position += skipped
                slack -= Double(skipped)
            }
            playing = true
            fastResumeAllowed = !usedFastResume
            stableFramesSinceResume = 0
            fadeIn = fadeFrames
            smoothedSlack = slack
            adjusting = false
        }
        smoothedSlack += (slack - smoothedSlack) * min(1, Double(count) / (sampleRate * Self.slackSmoothing))
        var skip = 0
        if (smoothedSlack - target) > skipFrames, slack - target > Double(fadeFrames) {
            skip = Int(slack - target)
            smoothedSlack -= Double(skip)
            skipCount.wrappingIncrement(ordering: .relaxed)
        }
        smoothedSlackMicroseconds.store(Int((max(0, smoothedSlack) / sampleRate * 1_000_000).rounded()), ordering: .relaxed)
        let error = (smoothedSlack - target) / sampleRate
        if adjusting {
            adjusting = abs(error) >= Self.driftSettled
        } else {
            adjusting = abs(error) > Self.driftStart
        }
        let rate = adjusting ? 1 + min(max(error * Self.rateGain, -Self.slowerLimit), Self.fasterLimit) : 1
        let playable = max(0, Int((Double(written - position - skip - Self.lookahead) - phase) / rate))
        let runningDry = playable < count + fadeFrames
        let frames = min(count, playable)
        let fadeOut = runningDry ? min(fadeFrames, frames) : 0
        let crossfade = skip > 0 ? min(fadeFrames, frames) : 0
        var index = position
        var fraction = phase
        if skip > 0, crossfade == 0 {
            index += skip
        }
        if frames > 0 {
            let channels = list.count
            let ringChannels = ring.channels
            let mask = ring.mask
            if rate == 1 && fraction == 0 && crossfade == 0 {
                // Fast path: unity rate, integer phase, no crossfade -> direct memcpy + optional fade ramps
                let startFadeIn = fadeIn
                let inCount = min(startFadeIn, frames)
                let invFadeIn = 1 / Float(fadeFrames)
                let invFadeOut = fadeOut > 0 ? 1 / Float(fadeOut + 1) : 0
                let fadeOutStart = frames - fadeOut
                for channel in 0..<channels {
                    guard let out = list[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let srcChannel = min(channel, ringChannels - 1)
                    ring.copyOut(channel: srcChannel, from: index, count: frames, to: out)
                    if inCount > 0 {
                        for frame in 0..<inCount {
                            out[frame] *= 1 - Float(startFadeIn - frame) * invFadeIn
                        }
                    }
                    if fadeOut > 0 {
                        for frame in fadeOutStart..<frames {
                            out[frame] *= Float(frames - frame) * invFadeOut
                        }
                    }
                }
                index &+= frames
                if startFadeIn > 0 {
                    fadeIn = startFadeIn - inCount
                }
            } else if crossfade == 0 && fadeIn == 0 && fadeOut == 0 {
                // Fast path: steady-state resampling (drift correction or constant fractional phase)
                if rate == 1 {
                    let t = Float(fraction)
                    let t2 = t * t
                    let t3 = t2 * t
                    let w0: Float = 0.5 * (-t + 2 * t2 - t3)
                    let w1: Float = 1 - 2.5 * t2 + 1.5 * t3
                    let w2: Float = 0.5 * (t + 4 * t2 - 3 * t3)
                    let w3: Float = 0.5 * (-t2 + t3)
                    for channel in 0..<channels {
                        guard let out = list[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
                        let src = ring.channelPointer(min(channel, ringChannels - 1))
                        var idx = index
                        for frame in 0..<frames {
                            let a = src[(idx &- 1) & mask]
                            let b = src[idx & mask]
                            let c = src[(idx &+ 1) & mask]
                            let d = src[(idx &+ 2) & mask]
                            out[frame] = w0 * a + w1 * b + w2 * c + w3 * d
                            idx &+= 1
                        }
                    }
                    index &+= frames
                } else if channels == 2,
                    let out0 = list[0].mData?.assumingMemoryBound(to: Float.self),
                    let out1 = list[1].mData?.assumingMemoryBound(to: Float.self)
                {
                    let src0 = ring.channelPointer(0)
                    let src1 = ring.channelPointer(min(1, ringChannels - 1))
                    let scale32: Double = 4_294_967_296.0
                    let invScale32: Float = 1.0 / 4_294_967_296.0
                    var posFP = UInt64((fraction * scale32).rounded(.down))
                    let stepFP = UInt64((rate * scale32).rounded())
                    for frame in 0..<frames {
                        let idx = index &+ Int(posFP >> 32)
                        let t = Float(posFP & 0xFFFF_FFFF) * invScale32
                        let t2 = t * t
                        let t3 = t2 * t
                        let w0: Float = 0.5 * (-t + 2 * t2 - t3)
                        let w1: Float = 1 - 2.5 * t2 + 1.5 * t3
                        let w2: Float = 0.5 * (t + 4 * t2 - 3 * t3)
                        let w3: Float = 0.5 * (-t2 + t3)
                        let i0 = (idx &- 1) & mask
                        let i1 = idx & mask
                        let i2 = (idx &+ 1) & mask
                        let i3 = (idx &+ 2) & mask
                        out0[frame] = w0 * src0[i0] + w1 * src0[i1] + w2 * src0[i2] + w3 * src0[i3]
                        out1[frame] = w0 * src1[i0] + w1 * src1[i1] + w2 * src1[i2] + w3 * src1[i3]
                        posFP &+= stepFP
                    }
                    index &+= Int(posFP >> 32)
                    fraction = Double(posFP & 0xFFFF_FFFF) * (1.0 / scale32)
                } else {
                    let scale32: Double = 4_294_967_296.0
                    let invScale32: Float = 1.0 / 4_294_967_296.0
                    let startFP = UInt64((fraction * scale32).rounded(.down))
                    let stepFP = UInt64((rate * scale32).rounded())
                    for channel in 0..<channels {
                        guard let out = list[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
                        let src = ring.channelPointer(min(channel, ringChannels - 1))
                        var posFP = startFP
                        for frame in 0..<frames {
                            let idx = index &+ Int(posFP >> 32)
                            let t = Float(posFP & 0xFFFF_FFFF) * invScale32
                            let t2 = t * t
                            let t3 = t2 * t
                            let w0: Float = 0.5 * (-t + 2 * t2 - t3)
                            let w1: Float = 1 - 2.5 * t2 + 1.5 * t3
                            let w2: Float = 0.5 * (t + 4 * t2 - 3 * t3)
                            let w3: Float = 0.5 * (-t2 + t3)
                            out[frame] =
                                w0 * src[(idx &- 1) & mask]
                                + w1 * src[idx & mask]
                                + w2 * src[(idx &+ 1) & mask]
                                + w3 * src[(idx &+ 2) & mask]
                            posFP &+= stepFP
                        }
                    }
                    let endFP = startFP &+ stepFP &* UInt64(frames)
                    index &+= Int(endFP >> 32)
                    fraction = Double(endFP & 0xFFFF_FFFF) * (1.0 / scale32)
                }
            } else {
                // General path: channel-outer with fade and/or skip crossfade
                let startFadeIn = fadeIn
                let invFadeIn = 1 / Float(fadeFrames)
                let invFadeOut = fadeOut > 0 ? 1 / Float(fadeOut + 1) : 0
                let invCrossfade = crossfade > 0 ? 1 / Float(crossfade + 1) : 0
                let fadeOutStart = frames - fadeOut
                var endIndex = index
                var endFraction = fraction
                var advanced = false
                for channel in 0..<channels {
                    guard let out = list[channel].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let src = ring.channelPointer(min(channel, ringChannels - 1))
                    var idx = index
                    var frac = fraction
                    var chFadeIn = startFadeIn
                    for frame in 0..<frames {
                        var gain: Float = 1
                        if chFadeIn > 0 {
                            gain = 1 - Float(chFadeIn) * invFadeIn
                            chFadeIn -= 1
                        }
                        if frame >= fadeOutStart {
                            gain *= Float(frames - frame) * invFadeOut
                        }
                        var value = Self.interpolate(src, mask, idx, frac)
                        if frame < crossfade {
                            let weight = Float(frame + 1) * invCrossfade
                            value = value * (1 - weight) + Self.interpolate(src, mask, idx &+ skip, frac) * weight
                        }
                        out[frame] = value * gain
                        frac += rate
                        let whole = Int(frac)
                        idx &+= whole
                        frac -= Double(whole)
                        if frame + 1 == crossfade {
                            idx &+= skip
                        }
                    }
                    if !advanced {
                        endIndex = idx
                        endFraction = frac
                        advanced = true
                    }
                }
                if !advanced {
                    var idx = index
                    var frac = fraction
                    for frame in 0..<frames {
                        frac += rate
                        let whole = Int(frac)
                        idx &+= whole
                        frac -= Double(whole)
                        if frame + 1 == crossfade {
                            idx &+= skip
                        }
                    }
                    endIndex = idx
                    endFraction = frac
                }
                index = endIndex
                fraction = endFraction
                if startFadeIn > 0 {
                    fadeIn = max(0, startFadeIn - frames)
                }
            }
        }
        silence(list, from: frames, to: count)
        position = index
        phase = fraction
        ring.read.store(position, ordering: .releasing)
        if runningDry {
            if playing {
                underrunCount.wrappingIncrement(ordering: .relaxed)
            }
            playing = false
            stableFramesSinceResume = 0
            smoothedSlackMicroseconds.store(0, ordering: .relaxed)
        } else if !fastResumeAllowed {
            stableFramesSinceResume += frames
            if stableFramesSinceResume >= fastResumeRearmFrames {
                fastResumeAllowed = true
            }
        }
        return frames == 0
    }

    @inline(__always)
    private static func interpolate(_ src: UnsafePointer<Float>, _ mask: Int, _ index: Int, _ phase: Double) -> Float {
        let b = src[index & mask]
        guard phase > 0 else { return b }
        let a = src[(index &- 1) & mask]
        let c = src[(index &+ 1) & mask]
        let d = src[(index &+ 2) & mask]
        let t = Float(phase)
        return b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)))
    }

    private func silence(_ list: UnsafeMutableAudioBufferListPointer, from start: Int, to end: Int) {
        guard start < end else { return }
        let byteOffset = start * MemoryLayout<Float>.stride
        let byteCount = (end - start) * MemoryLayout<Float>.stride
        for buffer in list {
            if let data = buffer.mData {
                memset(data.advanced(by: byteOffset), 0, byteCount)
            }
        }
    }
}

nonisolated extension AVAudioEngine {
    // -[AVAudioEngine dealloc] stops the engine, then raises "required condition is false: false == isEngineRunning" from
    // AUGraphNodeIOV3's destructor if it still reports running, which terminates the process (AVFAudio, macOS 27.0.1 26A434,
    // UUID 72811002-C95F-3F3D-B4A6-5A2AA781EBB0, -[AVAudioEngine dealloc] 0x21baa0918..0x21baa0968,
    // AUGraphNodeIOV3::DeallocateInputBlock() 0x21b9eccfc..0x21b9eced0). On that build stop always clears the running state
    // (AVAudioEngineGraph::_Stop 0x21ba7c020..0x21ba7c09c), but the crash was observed on macOS 26.5.2 25F84 9 seconds after wake.
    func stopForRelease() {
        stop()
        guard isRunning else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [self] in
            stopForRelease()
        }
    }
}

#if os(iOS)
nonisolated enum RemoteAudioSession {
    private nonisolated final class Storage: @unchecked Sendable {
        var recordingConsumers: Set<UUID> = []
        var playbackConsumers: Set<UUID> = []
    }

    private static let queue = DispatchQueue(label: "io.nekohasekai.screensharing.audio-session", qos: .userInitiated)
    private static let storage = Storage()

    static func activate() throws {
        try queue.sync {
            try configure(recording: !storage.recordingConsumers.isEmpty)
        }
    }

    static func acquirePlayback(token: UUID) throws {
        try queue.sync {
            try configure(recording: !storage.recordingConsumers.isEmpty)
            storage.playbackConsumers.insert(token)
        }
    }

    static func releasePlayback(token: UUID) {
        queue.async {
            guard storage.playbackConsumers.remove(token) != nil else { return }
            if storage.playbackConsumers.isEmpty && storage.recordingConsumers.isEmpty {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    static func beginRecording(token: UUID) throws {
        try queue.sync {
            try configure(recording: true)
            storage.recordingConsumers.insert(token)
        }
    }

    static func endRecording(token: UUID) {
        queue.async {
            guard storage.recordingConsumers.remove(token) != nil else { return }
            if storage.recordingConsumers.isEmpty {
                if storage.playbackConsumers.isEmpty {
                    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                } else {
                    try? configure(recording: false)
                }
            }
        }
    }

    private static func configure(recording: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if recording {
            try session.setCategory(
                .playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
        } else {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.010)
        try session.setActive(true)
    }
}
#endif
