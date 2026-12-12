import AVFoundation
import Accelerate
import Atomics
import Foundation

nonisolated final class MicrophoneSender: @unchecked Sendable {
    let format: AudioFormat
    private let queue = DispatchQueue(label: "MicrophoneSender", qos: .userInitiated)
    private let sendQueue = DispatchQueue(label: "io.nekohasekai.screensharing.microphone-send", qos: .userInitiated)
    #if os(iOS)
    private let sessionToken = UUID()
    #endif
    private var engine = AVAudioEngine()
    private let monoFormat: AVAudioFormat
    private let send: @Sendable (Data) -> Void
    private let failed: @Sendable (MicrophoneSender, any Error) -> Void
    private var running = false
    private var interrupted = false
    private var tapInstalled = false
    private var tapProcessor: TapProcessor?
    private var retryWork: DispatchWorkItem?
    private var engineConfigurationObserver: (any NSObjectProtocol)?
    private var observers: [any NSObjectProtocol] = []

    private static let recoveryRetryDelays: [TimeInterval] = [0.15, 0.40, 0.80]

    static func requestPermission() async -> Bool {
        #if os(iOS)
        guard #available(iOS 17, *) else {
            return await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { @Sendable granted in
                    continuation.resume(returning: granted)
                }
            }
        }
        #endif
        return await AVAudioApplication.requestRecordPermission()
    }

    init(format: AudioFormat, send: @escaping @Sendable (Data) -> Void, failed: @escaping @Sendable (MicrophoneSender, any Error) -> Void) throws {
        guard let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false)
        else { throw MessageError("AVAudioFormat rejected \(Int(format.sampleRate)) Hz mono") }
        self.format = format
        self.monoFormat = monoFormat
        self.send = send
        self.failed = failed
        observeEngineConfiguration()
        #if os(iOS)
        let center = NotificationCenter.default
        let audioSession = AVAudioSession.sharedInstance()
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: audioSession, queue: nil) {
                [weak self] notification in
                switch (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) {
                case .began: self?.interrupt()
                case .ended: self?.resumeAfterInterruption()
                default: break
                }
            })
        observers.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: audioSession, queue: nil) {
                [weak self] _ in
                self?.mediaServicesWereReset()
            })
        #endif
    }

    deinit {
        retryWork?.cancel()
        tapProcessor?.invalidate()
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        engine.stopForRelease()
        #if os(iOS)
        RemoteAudioSession.endRecording(token: sessionToken)
        #endif
    }

    func start() {
        queue.async { [self] in
            guard !running else { return }
            do {
                #if os(iOS)
                try RemoteAudioSession.beginRecording(token: sessionToken)
                #endif
                running = true
                interrupted = false
                do {
                    try startEngine()
                } catch {
                    scheduleRecovery(retryIndex: 0)
                }
            } catch {
                failed(self, error)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            cancelPendingRetry()
            interrupted = false
            if running {
                running = false
                pauseEngine()
            }
            #if os(iOS)
            RemoteAudioSession.endRecording(token: sessionToken)
            #endif
        }
    }

    private func startEngine() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw MessageError("AVAudioConverter can't convert the microphone's \(inputFormat) to \(monoFormat)")
        }
        let processor = try TapProcessor(
            inputFormat: inputFormat,
            monoFormat: monoFormat,
            outputSampleRate: format.sampleRate,
            outputChannels: max(1, Int(format.channels)),
            sendQueue: sendQueue,
            send: send
        )
        tapProcessor?.invalidate()
        tapProcessor = processor
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            processor.process(buffer)
        }
        tapInstalled = true
        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            tapInstalled = false
            tapProcessor?.invalidate()
            tapProcessor = nil
            throw error
        }
    }

    private func observeEngineConfiguration() {
        if let observer = engineConfigurationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        let observed = engine
        engineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: observed, queue: nil
        ) { [weak self, weak observed] _ in
            guard let self, let observed else { return }
            self.restart(for: observed)
        }
    }

    private func recreateEngine() {
        if let observer = engineConfigurationObserver {
            NotificationCenter.default.removeObserver(observer)
            engineConfigurationObserver = nil
        }
        let oldEngine = engine
        engine = AVAudioEngine()
        oldEngine.stopForRelease()
        observeEngineConfiguration()
    }

    private func pauseEngine() {
        tapProcessor?.invalidate()
        tapProcessor = nil
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    private func cancelPendingRetry() {
        retryWork?.cancel()
        retryWork = nil
    }

    private func scheduleRecovery(retryIndex: Int) {
        retryWork?.cancel()
        let delay = Self.recoveryRetryDelays[retryIndex]
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryWork = nil
            self.attemptRestart(nextRetryIndex: retryIndex + 1, recreate: true)
        }
        retryWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func attemptRestart(nextRetryIndex: Int, recreate: Bool) {
        guard running, !interrupted else { return }
        // AVAudioEngineConfigurationChange can arrive while the engine still reports running, although its documentation
        // says the engine stops itself first (iOS 26.4.2, https://developer.apple.com/forums/thread/825253).
        pauseEngine()
        if recreate {
            recreateEngine()
        }
        do {
            #if os(iOS)
            try RemoteAudioSession.activate()
            #endif
            try startEngine()
            cancelPendingRetry()
        } catch {
            if nextRetryIndex < Self.recoveryRetryDelays.count {
                scheduleRecovery(retryIndex: nextRetryIndex)
            } else {
                cancelPendingRetry()
                running = false
                #if os(iOS)
                RemoteAudioSession.endRecording(token: sessionToken)
                #endif
                failed(self, error)
            }
        }
    }

    private func restart(for observedEngine: AVAudioEngine) {
        queue.async { [self, weak observedEngine] in
            guard running, !interrupted else { return }
            guard let observedEngine, self.engine === observedEngine, retryWork == nil else { return }
            attemptRestart(nextRetryIndex: 0, recreate: false)
        }
    }

    #if os(iOS)
    private func interrupt() {
        queue.async { [self] in
            guard running else { return }
            interrupted = true
            cancelPendingRetry()
            pauseEngine()
        }
    }

    private func resumeAfterInterruption() {
        queue.async { [self] in
            guard running else { return }
            interrupted = false
            cancelPendingRetry()
            attemptRestart(nextRetryIndex: 0, recreate: true)
        }
    }

    private func mediaServicesWereReset() {
        queue.async { [self] in
            cancelPendingRetry()
            interrupted = false
            tapProcessor?.invalidate()
            tapProcessor = nil
            tapInstalled = false
            recreateEngine()
            guard running else { return }
            scheduleRecovery(retryIndex: 0)
        }
    }
    #endif
}

private nonisolated final class PCMChunkRing: @unchecked Sendable {
    let slotCount: Int
    let slotCapacity: Int
    private let mask: Int
    private let storage: UnsafeMutableRawPointer
    private let lengths: UnsafeMutablePointer<Int>
    private let slotStates: [ManagedAtomic<Int>]
    private let head = ManagedAtomic<Int>(0)
    private let tail = ManagedAtomic<Int>(0)

    init(slotCount: Int, slotCapacity: Int) {
        var count = 1
        while count < max(2, slotCount) {
            count <<= 1
        }
        self.slotCount = count
        self.mask = count - 1
        let alignedCapacity = (max(4, slotCapacity) + 3) & ~3
        self.slotCapacity = alignedCapacity
        self.storage = .allocate(byteCount: count * alignedCapacity, alignment: 16)
        self.lengths = .allocate(capacity: count)
        self.lengths.initialize(repeating: 0, count: count)
        self.slotStates = (0..<count).map { _ in ManagedAtomic<Int>(0) }
    }

    deinit {
        storage.deallocate()
        lengths.deallocate()
    }

    @inline(__always)
    func reserveWriteSlot() -> UnsafeMutableRawPointer? {
        let w = tail.load(ordering: .relaxed)
        var h = head.load(ordering: .acquiring)
        while w &- h >= slotCount {
            let (exchanged, original) = head.compareExchange(
                expected: h,
                desired: h &+ 1,
                ordering: .acquiringAndReleasing
            )
            if exchanged {
                slotStates[h & mask].store(0, ordering: .relaxed)
                break
            }
            h = original
        }
        let idx = w & mask
        guard slotStates[idx].load(ordering: .acquiring) == 0 else { return nil }
        return storage.advanced(by: idx &* slotCapacity)
    }

    @inline(__always)
    func commitWriteSlot(byteCount: Int) {
        let w = tail.load(ordering: .relaxed)
        let idx = w & mask
        lengths[idx] = byteCount
        slotStates[idx].store(1, ordering: .releasing)
        tail.store(w &+ 1, ordering: .releasing)
    }

    func pop(into data: inout Data) -> Bool {
        while true {
            let h = head.load(ordering: .acquiring)
            let t = tail.load(ordering: .acquiring)
            if h == t { return false }
            let (exchanged, _) = head.compareExchange(
                expected: h,
                desired: h &+ 1,
                ordering: .acquiringAndReleasing
            )
            if exchanged {
                let idx = h & mask
                let count = lengths[idx]
                let src = storage.advanced(by: idx &* slotCapacity)
                if count > 0 {
                    data.count = count
                    data.withUnsafeMutableBytes { raw in
                        if let dst = raw.baseAddress {
                            dst.copyMemory(from: src, byteCount: count)
                        }
                    }
                } else {
                    data.count = 0
                }
                slotStates[idx].store(0, ordering: .releasing)
                return count > 0
            }
        }
    }
}

private nonisolated final class TapProcessor: @unchecked Sendable {
    private enum Mode {
        case directMono
        case directStereo
        case resample(AVAudioConverter)
    }

    private let active = ManagedAtomic<Bool>(true)
    private let mode: Mode
    private let monoFormat: AVAudioFormat
    private let outputSampleRate: Double
    private let outputChannels: Int
    private let slotMaxFrames: Int
    private let ring: PCMChunkRing
    private let drainSource: DispatchSourceUserDataOr
    private let send: @Sendable (Data) -> Void

    // Reused exclusively on CoreAudio's serial tap callback queue (no locking required).
    private var monoBuffer: AVAudioPCMBuffer?
    private var floatScratch: UnsafeMutablePointer<Float>
    private var floatCapacity: Int
    private var int16Scratch: UnsafeMutablePointer<Int16>?
    private var int16Capacity: Int

    // Reused exclusively on sendQueue.
    private var drainData: Data

    init(
        inputFormat: AVAudioFormat,
        monoFormat: AVAudioFormat,
        outputSampleRate: Double,
        outputChannels: Int,
        sendQueue: DispatchQueue,
        send: @escaping @Sendable (Data) -> Void
    ) throws {
        self.monoFormat = monoFormat
        self.outputSampleRate = outputSampleRate
        self.outputChannels = outputChannels
        self.send = send

        let initialFrames = max(1024, Int(ceil(4096.0 * outputSampleRate / inputFormat.sampleRate)) + 32)
        let sameFloatFormat =
            inputFormat.sampleRate == outputSampleRate
            && inputFormat.commonFormat == .pcmFormatFloat32
            && !inputFormat.isInterleaved
        if sameFloatFormat && inputFormat.channelCount == 1 {
            self.mode = .directMono
        } else if sameFloatFormat && inputFormat.channelCount == 2 {
            self.mode = .directStereo
        } else {
            guard let resampler = AVAudioConverter(from: inputFormat, to: monoFormat) else {
                throw MessageError("AVAudioConverter can't convert the microphone's \(inputFormat) to \(monoFormat)")
            }
            resampler.downmix = true
            self.mode = .resample(resampler)
            self.monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(initialFrames))
        }

        let slotFrames = max(4096, initialFrames)
        let frameBytes = outputChannels * MemoryLayout<Int16>.size
        self.slotMaxFrames = slotFrames
        self.ring = PCMChunkRing(slotCount: 32, slotCapacity: slotFrames * frameBytes)
        self.drainData = Data(capacity: slotFrames * frameBytes)

        self.floatCapacity = initialFrames
        self.floatScratch = .allocate(capacity: initialFrames)
        if outputChannels > 1 {
            self.int16Capacity = slotFrames
            self.int16Scratch = .allocate(capacity: slotFrames)
        } else {
            self.int16Capacity = 0
            self.int16Scratch = nil
        }

        let source = DispatchSource.makeUserDataOrSource(queue: sendQueue)
        self.drainSource = source
        source.setEventHandler { [weak self] in
            self?.drain()
        }
        source.resume()
    }

    deinit {
        drainSource.cancel()
        floatScratch.deallocate()
        int16Scratch?.deallocate()
    }

    func invalidate() {
        active.store(false, ordering: .releasing)
        drainSource.cancel()
    }

    private func drain() {
        while active.load(ordering: .acquiring), ring.pop(into: &drainData) {
            send(drainData)
        }
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        guard active.load(ordering: .acquiring) else { return }
        let inputFrames = Int(buffer.frameLength)
        guard inputFrames > 0 else { return }

        let samples: UnsafePointer<Float>
        let frames: Int

        switch mode {
        case .directMono:
            guard let channel = buffer.floatChannelData?[0] else { return }
            samples = UnsafePointer(channel)
            frames = inputFrames

        case .directStereo:
            guard let channels = buffer.floatChannelData else { return }
            ensureFloatCapacity(inputFrames)
            let count = vDSP_Length(inputFrames)
            vDSP_vadd(channels[0], 1, channels[1], 1, floatScratch, 1, count)
            var half: Float = 0.5
            vDSP_vsmul(floatScratch, 1, &half, floatScratch, 1, count)
            samples = UnsafePointer(floatScratch)
            frames = inputFrames

        case .resample(let resampler):
            let needed = AVAudioFrameCount(Double(inputFrames) * outputSampleRate / buffer.format.sampleRate) + 32
            let mono: AVAudioPCMBuffer
            if let existing = monoBuffer, existing.frameCapacity >= needed {
                mono = existing
            } else {
                guard let grown = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: needed) else { return }
                monoBuffer = grown
                mono = grown
            }
            mono.frameLength = mono.frameCapacity
            var consumed = false
            var error: NSError?
            resampler.convert(to: mono, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, let channel = mono.floatChannelData?[0], mono.frameLength > 0 else { return }
            samples = UnsafePointer(channel)
            frames = Int(mono.frameLength)
        }

        ensureFloatCapacity(frames)
        var negOne: Float = -1
        var posOne: Float = 1
        var scale = Float(Int16.max)
        let count = vDSP_Length(frames)
        vDSP_vclip(samples, 1, &negOne, &posOne, floatScratch, 1, count)
        vDSP_vsmul(floatScratch, 1, &scale, floatScratch, 1, count)

        let channels = outputChannels
        let frameBytes = channels * MemoryLayout<Int16>.size
        var frameOffset = 0
        var produced = false
        while frameOffset < frames {
            let chunkFrames = min(slotMaxFrames, frames - frameOffset)
            let chunkBytes = chunkFrames * frameBytes
            guard let base = ring.reserveWriteSlot() else { break }
            let srcFloats = floatScratch.advanced(by: frameOffset)
            let chunkCount = vDSP_Length(chunkFrames)
            if channels == 1 {
                let out = base.assumingMemoryBound(to: Int16.self)
                vDSP_vfix16(srcFloats, 1, out, 1, chunkCount)
                #if _endian(big)
                for i in 0..<chunkFrames {
                    out[i] = out[i].littleEndian
                }
                #endif
            } else {
                ensureInt16Capacity(chunkFrames)
                guard let int16 = int16Scratch else { break }
                vDSP_vfix16(srcFloats, 1, int16, 1, chunkCount)
                if channels == 2, Int(bitPattern: base) & 3 == 0 {
                    let out32 = base.assumingMemoryBound(to: UInt32.self)
                    #if _endian(big)
                    for i in 0..<chunkFrames {
                        let s = UInt32(UInt16(bitPattern: int16[i].littleEndian))
                        out32[i] = (s << 16) | s
                    }
                    #else
                    for i in 0..<chunkFrames {
                        let s = UInt32(UInt16(bitPattern: int16[i]))
                        out32[i] = s | (s << 16)
                    }
                    #endif
                } else {
                    let out = base.assumingMemoryBound(to: Int16.self)
                    var outIndex = 0
                    for i in 0..<chunkFrames {
                        let sample = int16[i].littleEndian
                        for _ in 0..<channels {
                            out[outIndex] = sample
                            outIndex &+= 1
                        }
                    }
                }
            }
            ring.commitWriteSlot(byteCount: chunkBytes)
            produced = true
            frameOffset += chunkFrames
        }
        if produced {
            drainSource.or(data: 1)
        }
    }

    @inline(__always)
    private func ensureFloatCapacity(_ needed: Int) {
        guard needed > floatCapacity else { return }
        floatScratch.deallocate()
        let next = max(needed, floatCapacity * 2)
        floatScratch = .allocate(capacity: next)
        floatCapacity = next
    }

    @inline(__always)
    private func ensureInt16Capacity(_ needed: Int) {
        guard needed > int16Capacity else { return }
        int16Scratch?.deallocate()
        let next = max(needed, max(1024, int16Capacity * 2))
        int16Scratch = .allocate(capacity: next)
        int16Capacity = next
    }
}
