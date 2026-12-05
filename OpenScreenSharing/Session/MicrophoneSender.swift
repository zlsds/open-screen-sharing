import AVFoundation
import Accelerate
import Atomics
import Foundation

nonisolated final class MicrophoneSender: @unchecked Sendable {
    let format: AudioFormat
    private let queue = DispatchQueue(label: "MicrophoneSender", qos: .userInitiated)
    private let engine = AVAudioEngine()
    private let monoFormat: AVAudioFormat
    private let send: @Sendable (Data) -> Void
    private let failed: @Sendable (MicrophoneSender, any Error) -> Void
    private var running = false
    private var tapProcessor: TapProcessor?
    private var observers: [any NSObjectProtocol] = []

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
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                self?.restart()
            })
        #if os(iOS)
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: nil) {
                [weak self] notification in
                guard (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) == .ended
                else { return }
                self?.restart()
            })
        #endif
    }

    deinit {
        tapProcessor?.invalidate()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        engine.stopForRelease()
    }

    func start() {
        queue.async { [self] in
            guard !running else { return }
            do {
                #if os(iOS)
                try RemoteAudioSession.beginRecording()
                #endif
                do {
                    try startEngine()
                } catch {
                    #if os(iOS)
                    RemoteAudioSession.endRecording()
                    #endif
                    throw error
                }
                running = true
            } catch {
                failed(self, error)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            tapProcessor?.invalidate()
            tapProcessor = nil
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            #if os(iOS)
            RemoteAudioSession.endRecording()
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
            send: send
        )
        tapProcessor?.invalidate()
        tapProcessor = processor
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            processor.process(buffer)
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            tapProcessor?.invalidate()
            tapProcessor = nil
            throw error
        }
    }

    private func restart() {
        queue.async { [self] in
            guard running else { return }
            // AVAudioEngineConfigurationChange can arrive while the engine still reports running, although its documentation
            // says the engine stops itself first (iOS 26.4.2, https://developer.apple.com/forums/thread/825253).
            tapProcessor?.invalidate()
            tapProcessor = nil
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            do {
                #if os(iOS)
                try RemoteAudioSession.activate()
                #endif
                try startEngine()
            } catch {
                failed(self, error)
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
    private let send: @Sendable (Data) -> Void

    // Reused exclusively on CoreAudio's serial tap callback queue (no locking required).
    private var monoBuffer: AVAudioPCMBuffer?
    private var floatScratch: UnsafeMutablePointer<Float>
    private var floatCapacity: Int
    private var int16Scratch: UnsafeMutablePointer<Int16>?
    private var int16Capacity: Int
    private var outputData: Data

    init(
        inputFormat: AVAudioFormat,
        monoFormat: AVAudioFormat,
        outputSampleRate: Double,
        outputChannels: Int,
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

        self.floatCapacity = initialFrames
        self.floatScratch = .allocate(capacity: initialFrames)
        if outputChannels > 1 {
            self.int16Capacity = initialFrames
            self.int16Scratch = .allocate(capacity: initialFrames)
        } else {
            self.int16Capacity = 0
            self.int16Scratch = nil
        }
        self.outputData = Data(count: initialFrames * outputChannels * MemoryLayout<Int16>.size)
    }

    deinit {
        floatScratch.deallocate()
        int16Scratch?.deallocate()
    }

    func invalidate() {
        active.store(false, ordering: .relaxed)
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        guard active.load(ordering: .relaxed) else { return }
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

        let byteCount = frames * outputChannels * MemoryLayout<Int16>.size
        if outputData.count != byteCount {
            outputData.count = byteCount
        }
        let channels = outputChannels
        if channels == 1 {
            outputData.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                let out = base.assumingMemoryBound(to: Int16.self)
                vDSP_vfix16(floatScratch, 1, out, 1, count)
                #if _endian(big)
                for i in 0..<frames {
                    out[i] = out[i].littleEndian
                }
                #endif
            }
        } else {
            ensureInt16Capacity(frames)
            guard let int16 = int16Scratch else { return }
            vDSP_vfix16(floatScratch, 1, int16, 1, count)
            outputData.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                if channels == 2, Int(bitPattern: base) & 3 == 0 {
                    let out32 = base.assumingMemoryBound(to: UInt32.self)
                    #if _endian(big)
                    for i in 0..<frames {
                        let s = UInt32(UInt16(bitPattern: int16[i].littleEndian))
                        out32[i] = (s << 16) | s
                    }
                    #else
                    for i in 0..<frames {
                        let s = UInt32(UInt16(bitPattern: int16[i]))
                        out32[i] = s | (s << 16)
                    }
                    #endif
                } else {
                    let out = base.assumingMemoryBound(to: Int16.self)
                    var outIndex = 0
                    for i in 0..<frames {
                        let sample = int16[i].littleEndian
                        for _ in 0..<channels {
                            out[outIndex] = sample
                            outIndex &+= 1
                        }
                    }
                }
            }
        }
        send(outputData)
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
