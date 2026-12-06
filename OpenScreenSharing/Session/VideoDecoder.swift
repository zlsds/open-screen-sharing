import Atomics
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import VideoToolbox
import os

nonisolated final class VideoDecoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.nekohasekai.screensharing.video-decoder", qos: .userInteractive)
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var codec: VideoCodec?
    private var parameterSets: [Data] = []
    private var waitingForSync = true
    private var canvasHeight = 0
    private var bands = 1
    private var isHDR = false
    private var suspended = false
    private var generation: UInt64 = 0
    private let formatGeneration = ManagedAtomic<UInt64>(0)
    private var appliedFormatGeneration: UInt64 = 0
    private var discardedForFormatChange = false
    private var nextTicket: UInt64 = 0
    private var inFlight: [UInt64: Submission] = [:]
    private var pending: [PendingFrame] = []
    private var base: [CVPixelBuffer?] = []
    private var incompleteBaseSince: CFTimeInterval?
    private var lastSubmittedFrameID: Int64?
    private var lastSubmissionEnded = true
    private var lastSyncRequest: CFTimeInterval = 0
    private var rejections = 0
    private var transientResets = 0
    private var reportedUnsupported = false
    private let completions = LockedState(initialState: [Completion]())
    private var completionBatch: [Completion] = []
    private let output: @Sendable (DecodedVideoFrame) -> Void
    private let failure: @Sendable () -> Void
    private let unsupported: @Sendable (_ hdr: Bool, _ error: any Error) -> Void

    private static let maxInFlight = 16
    private static let maxPendingFrames = 8
    private static let rejectionLimit = 10
    private static let transientResetLimit = 20
    private static let partialRefreshTimeout: CFTimeInterval = 0.25
    private static let syncRetryInterval: CFTimeInterval = 0.35

    private struct Submission {
        var frameID: Int64
        var band: Int
    }

    private struct PendingFrame {
        var id: Int64
        var arrival: CFTimeInterval
        var capture: CFTimeInterval
        var composed: CFTimeInterval?
        var submittedMask = 0
        var ended = false
        var remaining = 0
        var latestTickets: [UInt64?]
        var strips: [CVPixelBuffer?]
    }

    private struct Completion: @unchecked Sendable {
        var generation: UInt64
        var ticket: UInt64
        var status: OSStatus
        var pixelBuffer: CVPixelBuffer?
    }

    init(
        output: @escaping @Sendable (DecodedVideoFrame) -> Void,
        failure: @escaping @Sendable () -> Void,
        unsupported: @escaping @Sendable (_ hdr: Bool, _ error: any Error) -> Void
    ) {
        self.output = output
        self.failure = failure
        self.unsupported = unsupported
    }

    deinit {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
    }

    func reset() {
        let targetFormatGeneration = formatGeneration.wrappingIncrementThenLoad(ordering: .acquiringAndReleasing)
        queue.sync {
            appliedFormatGeneration = targetFormatGeneration
            discardedForFormatChange = false
            invalidateSession()
            lastSyncRequest = 0
            formatDescription = nil
            parameterSets = []
            codec = nil
        }
    }

    func setFormat(_ format: VideoFormat) {
        let targetFormatGeneration = formatGeneration.wrappingIncrementThenLoad(ordering: .acquiringAndReleasing)
        queue.async { [weak self] in
            self?.applyFormat(format, formatGeneration: targetFormatGeneration)
        }
    }

    private func applyFormat(_ format: VideoFormat, formatGeneration targetFormatGeneration: UInt64) {
        let hadDiscarded = discardedForFormatChange
        discardedForFormatChange = false
        appliedFormatGeneration = targetFormatGeneration
        guard targetFormatGeneration == formatGeneration.load(ordering: .acquiring) else {
            invalidateSession()
            return
        }
        let changed =
            format.codec != codec || format.isHDR != isHDR || format.bands != bands
            || format.canvasHeight != canvasHeight || format.parameterSets != parameterSets
        guard changed || formatDescription == nil else {
            if hadDiscarded {
                recover()
            }
            return
        }
        if changed {
            rejections = 0
            transientResets = 0
            reportedUnsupported = false
        }
        invalidateSession()
        lastSyncRequest = 0
        formatDescription = nil
        parameterSets = format.parameterSets
        codec = format.codec
        canvasHeight = format.canvasHeight
        bands = format.bands
        isHDR = format.isHDR
        do {
            guard bands == 1 || bands == 4, bands == 1 || canvasHeight > 0 else {
                throw MessageError("the video stream has an invalid band layout")
            }
            formatDescription = try Self.makeFormatDescription(format)
        } catch {
            reportUnsupported(error)
        }
    }

    func setSuspended(_ suspended: Bool) {
        queue.sync {
            guard suspended != self.suspended else { return }
            self.suspended = suspended
            if suspended {
                invalidateSession()
                lastSyncRequest = 0
            }
        }
    }

    func decode(_ unit: VideoAccessUnit) {
        queue.async { [weak self] in self?.submit(unit) }
    }

    private func submit(_ unit: VideoAccessUnit) {
        guard !suspended else { return }
        guard appliedFormatGeneration == formatGeneration.load(ordering: .acquiring) else {
            discardedForFormatChange = true
            return
        }
        if unit.discontinuity {
            resetForDiscontinuity()
        }
        drainCompletions()
        guard !suspended else { return }
        if waitingForSync {
            guard unit.isSync else {
                let now = CACurrentMediaTime()
                if unit.discontinuity || now - lastSyncRequest >= Self.syncRetryInterval {
                    requestSyncKeyframe(now: now)
                }
                return
            }
        }
        guard let formatDescription else { return }
        let fullMask = (1 << bands) - 1
        guard unit.bands == bands, unit.band >= 0, unit.band < bands,
            unit.frameID > 0, unit.changedBands > 0, unit.changedBands & ~fullMask == 0,
            unit.changedBands & (1 << unit.band) != 0
        else {
            recover()
            return
        }
        if session == nil {
            do {
                try createSession()
            } catch SessionCreateError.status(let status) where Self.isTransientSessionReset(status) {
                rejected(status)
                return
            } catch SessionCreateError.status(let status) {
                reportUnsupported(MessageError("VTDecompressionSessionCreate", status: status))
                return
            } catch {
                reportUnsupported(error)
                return
            }
        }
        guard let session = self.session else { return }
        let epoch = generation
        let maxInFlight = max(Self.maxInFlight, Self.maxPendingFrames * max(bands, 1))
        if inFlight.count >= maxInFlight || lastSubmittedFrameID != unit.frameID && pending.count >= Self.maxPendingFrames {
            let status = VTDecompressionSessionWaitForAsynchronousFrames(session)
            drainCompletions()
            guard generation == epoch, self.session != nil, !suspended else { return }
            guard status == noErr else {
                rejected(status)
                return
            }
            guard inFlight.count < maxInFlight else {
                recover(invalidate: true)
                return
            }
        }
        guard let sample = Self.makeSampleBuffer(unit.data, time: unit.presentationTime, format: formatDescription) else {
            recover()
            return
        }
        if lastSubmittedFrameID != unit.frameID {
            if let previous = lastSubmittedFrameID {
                guard lastSubmissionEnded, previous < Int64.max, unit.frameID == previous + 1 else {
                    recover()
                    return
                }
            }
            guard pending.count < Self.maxPendingFrames else {
                recover()
                return
            }
            pending.append(PendingFrame(
                id: unit.frameID, arrival: unit.arrival, capture: unit.presentationTime.seconds, composed: unit.composed,
                latestTickets: Array(repeating: nil, count: bands), strips: Array(repeating: nil, count: bands)))
            lastSubmittedFrameID = unit.frameID
            lastSubmissionEnded = false
        }
        guard !lastSubmissionEnded, let index = pending.indices.last, pending[index].id == unit.frameID else {
            recover()
            return
        }
        pending[index].submittedMask |= 1 << unit.band
        pending[index].arrival = max(pending[index].arrival, unit.arrival)
        guard unit.changedBands == pending[index].submittedMask else {
            recover()
            return
        }
        nextTicket &+= 1
        let ticket = nextTicket
        pending[index].remaining += 1
        pending[index].latestTickets[unit.band] = ticket
        pending[index].ended = unit.frameEnd
        lastSubmissionEnded = unit.frameEnd
        inFlight[ticket] = Submission(frameID: unit.frameID, band: unit.band)
        if waitingForSync {
            waitingForSync = false
            lastSyncRequest = 0
            base = Array(repeating: nil, count: bands)
            incompleteBaseSince = bands > 1 ? CACurrentMediaTime() : nil
        }
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) {
            [weak self, completions, queue] status, _, imageBuffer, _, _ in
            let completion = Completion(generation: epoch, ticket: ticket, status: status, pixelBuffer: imageBuffer)
            let needsDrain = completions.withLock { values in
                let wasEmpty = values.isEmpty
                values.append(completion)
                return wasEmpty
            }
            if needsDrain {
                queue.async { [weak self] in self?.drainCompletions() }
            }
        }
        if status != noErr {
            rejected(status)
        }
    }

    private func drainCompletions() {
        completions.withLock { swap(&$0, &completionBatch) }
        defer { completionBatch.removeAll(keepingCapacity: true) }
        guard appliedFormatGeneration == formatGeneration.load(ordering: .acquiring) else {
            if !completionBatch.isEmpty {
                discardedForFormatChange = true
            }
            return
        }
        for completion in completionBatch {
            guard appliedFormatGeneration == formatGeneration.load(ordering: .acquiring) else {
                discardedForFormatChange = true
                return
            }
            guard completion.generation == generation, let submission = inFlight.removeValue(forKey: completion.ticket) else { continue }
            guard completion.status == noErr else {
                rejected(completion.status)
                continue
            }
            guard let pixelBuffer = completion.pixelBuffer, let index = pending.firstIndex(where: { $0.id == submission.frameID }) else {
                recover()
                continue
            }
            pending[index].remaining -= 1
            if pending[index].latestTickets[submission.band] == completion.ticket {
                pending[index].strips[submission.band] = pixelBuffer
            }
            publishCompletedFrames()
        }
    }

    private func publishCompletedFrames() {
        while let first = pending.first, first.ended, first.remaining == 0 {
            guard appliedFormatGeneration == formatGeneration.load(ordering: .acquiring) else {
                discardedForFormatChange = true
                return
            }
            for band in 0..<bands where first.submittedMask & (1 << band) != 0 {
                guard let strip = first.strips[band] else {
                    recover()
                    return
                }
                base[band] = strip
            }
            pending.removeFirst()
            let timing = FrameTiming(arrival: first.arrival, capture: first.capture, composed: first.composed)
            if bands == 1, let pixelBuffer = base[0] {
                guard CVPixelBufferGetWidth(pixelBuffer) > 0, CVPixelBufferGetHeight(pixelBuffer) > 0 else {
                    recover()
                    return
                }
                rejections = 0
                transientResets = 0
                output(DecodedVideoFrame(pixelBuffer: pixelBuffer, strips: [], canvasHeight: canvasHeight, timing: timing))
                continue
            }
            let strips = base.compactMap { $0 }
            if strips.count == bands {
                incompleteBaseSince = nil
                let width = CVPixelBufferGetWidth(strips[0])
                let height = CVPixelBufferGetHeight(strips[0])
                guard width > 0, height > 0,
                    strips.allSatisfy({ CVPixelBufferGetWidth($0) == width && CVPixelBufferGetHeight($0) == height })
                else {
                    recover()
                    return
                }
                rejections = 0
                transientResets = 0
                output(DecodedVideoFrame(pixelBuffer: nil, strips: strips, canvasHeight: canvasHeight, timing: timing))
            } else if let since = incompleteBaseSince {
                let now = CACurrentMediaTime()
                if now - since >= Self.partialRefreshTimeout {
                    incompleteBaseSince = now
                    requestSyncKeyframe(now: now)
                }
            }
        }
    }

    private static func requiresSessionInvalidation(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr
            || status == kVTVideoDecoderMalfunctionErr
            || status == kVTVideoDecoderNotAvailableNowErr
            || status == kVTFormatDescriptionChangeNotSupportedErr
    }

    private static func isTransientSessionReset(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr || status == kVTVideoDecoderNotAvailableNowErr
    }

    private func requestSyncKeyframe(now: CFTimeInterval = CACurrentMediaTime()) {
        lastSyncRequest = now
        failure()
    }

    private func recover(invalidate: Bool = false) {
        if invalidate {
            invalidateSession()
        } else {
            resetForDiscontinuity()
        }
        requestSyncKeyframe()
    }

    private func rejected(_ status: OSStatus) {
        LibsharingLog.logger.error("VideoToolbox rejected a frame: OSStatus \(status, privacy: .public)")
        if Self.isTransientSessionReset(status) {
            transientResets += 1
            recover(invalidate: true)
            if transientResets >= Self.transientResetLimit {
                reportUnsupported(MessageError("VTDecompressionSessionDecodeFrame", status: status))
            }
            return
        }
        rejections += 1
        let invalidate = rejections >= 2 || Self.requiresSessionInvalidation(status)
        recover(invalidate: invalidate)
        if rejections >= Self.rejectionLimit {
            reportUnsupported(MessageError("VTDecompressionSessionDecodeFrame", status: status))
        }
    }

    private func reportUnsupported(_ error: any Error) {
        guard !reportedUnsupported else { return }
        reportedUnsupported = true
        unsupported(isHDR, error)
    }

    private func resetPipelineState() {
        generation &+= 1
        pending.removeAll(keepingCapacity: true)
        base = []
        incompleteBaseSince = nil
        lastSubmittedFrameID = nil
        lastSubmissionEnded = true
        inFlight.removeAll(keepingCapacity: true)
        completions.withLock { $0.removeAll(keepingCapacity: true) }
        waitingForSync = true
    }

    private func resetForDiscontinuity() {
        let hadInFlight = !inFlight.isEmpty
        resetPipelineState()
        guard let session, hadInFlight else { return }
        let status = VTDecompressionSessionWaitForAsynchronousFrames(session)
        completions.withLock { $0.removeAll(keepingCapacity: true) }
        if status != noErr {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
    }

    private func invalidateSession() {
        resetPipelineState()
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
    }

    private static let preferredSDRPixelFormats: [OSType] = [
        kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_32BGRA,
    ]

    private static let preferredHDRPixelFormats: [OSType] = [
        kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_64RGBAHalf,
    ]

    private enum SessionCreateError: Error {
        case status(OSStatus)
    }

    private func createSession() throws {
        guard let formatDescription else { return }
        var decoderSpecification: [CFString: Any] = [:]
        if #available(iOS 17, *) {
            decoderSpecification[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = kCFBooleanTrue
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: isHDR ? Self.preferredHDRPixelFormats : Self.preferredSDRPixelFormats,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: formatDescription,
            decoderSpecification: decoderSpecification.isEmpty ? nil : decoderSpecification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &created
        )
        guard status == noErr, let created else { throw SessionCreateError.status(status) }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
    }

    static func makeFormatDescription(_ format: VideoFormat) throws -> CMVideoFormatDescription {
        let buffers = format.parameterSets.map { $0 as NSData }
        guard !buffers.isEmpty else { throw MessageError("the \(format.codec.rawValue.uppercased()) stream came without parameter sets") }
        defer { withExtendedLifetime(buffers) {} }
        let pointers = buffers.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = buffers.map(\.length)
        var description: CMVideoFormatDescription?
        let status: OSStatus
        let operation: String
        switch format.codec {
        case .h264:
            operation = "CMVideoFormatDescriptionCreateFromH264ParameterSets"
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description
            )
        case .hevc:
            operation = "CMVideoFormatDescriptionCreateFromHEVCParameterSets"
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description
            )
        }
        guard status == noErr, let description else { throw MessageError(operation, status: status) }
        return description
    }

    static func makeSampleBuffer(_ payload: Data, time: CMTime, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard !payload.isEmpty else { return nil }
        // Retain the bridged storage for as long as CoreMedia (including asynchronous VideoToolbox) uses it.
        // AssureMemoryNow makes AllocateBlock take that retain while storage is still alive here.
        let storage = payload as CFData
        var source = CMBlockBufferCustomBlockSource()
        source.version = UInt32(kCMBlockBufferCustomBlockSourceVersion)
        source.refCon = Unmanaged.passUnretained(storage).toOpaque()
        source.AllocateBlock = { context, _ in
            let storage = Unmanaged<CFData>.fromOpaque(context!)
            guard let bytes = CFDataGetBytePtr(storage.takeUnretainedValue()) else { return nil }
            _ = storage.retain()
            return UnsafeMutableRawPointer(mutating: bytes)
        }
        source.FreeBlock = { context, _, _ in Unmanaged<CFData>.fromOpaque(context!).release() }
        let count = payload.count
        var blockBuffer: CMBlockBuffer?
        let status = withExtendedLifetime(storage) {
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: count, blockAllocator: nil, customBlockSource: &source,
                offsetToData: 0, dataLength: count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockBuffer
            )
        }
        guard status == noErr, let blockBuffer else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sampleSize = count
        var sampleBuffer: CMSampleBuffer?
        guard
            CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: blockBuffer, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
            ) == noErr
        else { return nil }
        return sampleBuffer
    }
}
