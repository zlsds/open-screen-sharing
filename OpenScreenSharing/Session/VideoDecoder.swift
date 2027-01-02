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
    private var sessionCallbackContext: Unmanaged<CallbackContext>?
    private var formatDescription: CMVideoFormatDescription?
    private var codec: VideoCodec?
    private var parameterSets: [Data] = []
    private var waitingForSync = true
    private var canvasHeight = 0
    private var bands = 1
    private var isHDR = false
    private var suspended = false
    private let suspendedFlag = ManagedAtomic<Bool>(false)
    private let usingHardwareDecoderFlag = ManagedAtomic<Bool>(false)
    private var generation: UInt64 = 0
    private var invalidationEpoch: UInt64 = 0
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
    private var reportedUnsupportedOnTransient = false
    private var stallDetector = DecodeStallDetector()
    private var stallWatchdogTimer: DispatchSourceTimer?
    private var stallWatchdogArmed = false
    private var stallWatchdogGeneration: UInt64 = 0
    private var stallWatchdogBaselineDelivered: UInt64 = 0
    private var lastDeliveryTime: CFTimeInterval = 0
    private let completions = LockedState(initialState: CompletionQueueState())
    private var completionBatch: [Completion] = []
    private let inputQueue = LockedState(initialState: InputQueueState())
    private var inputBatch: [QueuedUnit] = []
    private let output: @Sendable (DecodedVideoFrame) -> Void
    private let failure: @Sendable () -> Void
    private let unsupported: @Sendable (_ hdr: Bool, _ error: any Error) -> Void

    var usingHardwareDecoder: Bool {
        usingHardwareDecoderFlag.load(ordering: .acquiring)
    }

    private static let maxInFlight = 16
    private static let maxPendingFrames = 8
    private static let rejectionLimit = 10
    private static let transientResetLimit = 20
    private static let partialRefreshTimeout: CFTimeInterval = 0.25
    private static let syncRetryInterval: CFTimeInterval = 0.35
    private static let stallWatchdogInterval: CFTimeInterval = 1.2

    private struct DecodeStallDetector {
        static let stallThreshold: CFTimeInterval = 1.0
        static let cooldownInterval: CFTimeInterval = 2.0

        private(set) var submittedCount: UInt64 = 0
        private(set) var deliveredCount: UInt64 = 0
        private var lastCheckSubmitted: UInt64 = 0
        private var lastCheckDelivered: UInt64 = 0
        private var stallSince: CFTimeInterval?
        private var lastRecoveryTime: CFTimeInterval = -.infinity

        mutating func recordSubmit() {
            submittedCount &+= 1
        }

        mutating func recordDelivery() {
            deliveredCount &+= 1
            stallSince = nil
        }

        mutating func reset() {
            submittedCount = 0
            deliveredCount = 0
            lastCheckSubmitted = 0
            lastCheckDelivered = 0
            stallSince = nil
        }

        mutating func evaluate(now: CFTimeInterval) -> Bool {
            let newInput = submittedCount != lastCheckSubmitted
            let newOutput = deliveredCount != lastCheckDelivered
            if newOutput {
                lastCheckSubmitted = submittedCount
                lastCheckDelivered = deliveredCount
                stallSince = nil
                return false
            }
            guard newInput else {
                stallSince = nil
                return false
            }
            if let since = stallSince {
                guard now - since >= Self.stallThreshold,
                    now - lastRecoveryTime >= Self.cooldownInterval
                else {
                    return false
                }
                lastRecoveryTime = now
                lastCheckSubmitted = submittedCount
                lastCheckDelivered = deliveredCount
                stallSince = nil
                return true
            }
            stallSince = now
            return false
        }

        mutating func triggerWatchdogRecovery(now: CFTimeInterval) -> Bool {
            guard now - lastRecoveryTime >= Self.cooldownInterval else {
                return false
            }
            lastRecoveryTime = now
            lastCheckSubmitted = submittedCount
            lastCheckDelivered = deliveredCount
            stallSince = nil
            return true
        }
    }

    private final class CallbackContext: @unchecked Sendable {
        private(set) weak var decoder: VideoDecoder?
        let completions: LockedState<CompletionQueueState>
        let queue: DispatchQueue

        init(decoder: VideoDecoder, completions: LockedState<CompletionQueueState>, queue: DispatchQueue) {
            self.decoder = decoder
            self.completions = completions
            self.queue = queue
        }
    }

    private static let decompressionOutputCallback: VTDecompressionOutputCallback = {
        decompressionOutputRefCon, sourceFrameRefCon, status, _, imageBuffer, _, _ in
        guard let decompressionOutputRefCon else { return }
        let context = Unmanaged<CallbackContext>.fromOpaque(decompressionOutputRefCon).takeUnretainedValue()
        let ticket = UInt64(UInt(bitPattern: sourceFrameRefCon))
        let completion = Completion(ticket: ticket, status: status, pixelBuffer: imageBuffer)
        let shouldSchedule = context.completions.withLock { state -> Bool in
            state.items.append(completion)
            guard !state.drainScheduled else { return false }
            state.drainScheduled = true
            return true
        }
        if shouldSchedule {
            context.queue.async { [context] in
                context.decoder?.drainCompletions(fromScheduledDrain: true)
            }
        }
    }

    private struct Inline4<Element> {
        var slot0: Element
        var slot1: Element
        var slot2: Element
        var slot3: Element

        init(repeating value: Element) {
            slot0 = value
            slot1 = value
            slot2 = value
            slot3 = value
        }

        subscript(index: Int) -> Element {
            get {
                switch index {
                case 0: slot0
                case 1: slot1
                case 2: slot2
                case 3: slot3
                default: preconditionFailure("Inline4 index out of range: \(index)")
                }
            }
            set {
                switch index {
                case 0: slot0 = newValue
                case 1: slot1 = newValue
                case 2: slot2 = newValue
                case 3: slot3 = newValue
                default: preconditionFailure("Inline4 index out of range: \(index)")
                }
            }
        }
    }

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
        var latestTickets = Inline4<UInt64>(repeating: 0)
        var strips = Inline4<CVPixelBuffer?>(repeating: nil)
    }

    private struct Completion: @unchecked Sendable {
        var ticket: UInt64
        var status: OSStatus
        var pixelBuffer: CVPixelBuffer?
    }

    private struct CompletionQueueState {
        var items: [Completion] = []
        var drainScheduled = false
    }

    private struct QueuedUnit: @unchecked Sendable {
        var unit: VideoAccessUnit
        var formatGeneration: UInt64
    }

    private struct InputQueueState {
        var units: [QueuedUnit] = []
        var drainScheduled = false
        var bandCount = 1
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
        stallWatchdogTimer?.cancel()
        stallWatchdogTimer = nil
        clearQueuedUnits()
        destroySession()
    }

    func reset() {
        let targetFormatGeneration = formatGeneration.wrappingIncrementThenLoad(ordering: .acquiringAndReleasing)
        clearQueuedUnits(strictlyBefore: targetFormatGeneration)
        queue.async { [weak self] in
            guard let self else { return }
            self.appliedFormatGeneration = targetFormatGeneration
            self.discardedForFormatChange = false
            self.invalidateSession(strictlyBefore: targetFormatGeneration)
            self.lastSyncRequest = 0
            self.formatDescription = nil
            self.parameterSets = []
            self.codec = nil
            if self.takeDrainOwnershipIfNeeded() {
                self.drainPendingUnits()
            }
        }
    }

    func setFormat(_ format: VideoFormat) {
        let targetFormatGeneration = formatGeneration.wrappingIncrementThenLoad(ordering: .acquiringAndReleasing)
        inputQueue.withLock { state in
            state.bandCount = max(1, format.bands)
            state.units.removeAll { $0.formatGeneration < targetFormatGeneration }
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.applyFormat(format, formatGeneration: targetFormatGeneration)
            if self.takeDrainOwnershipIfNeeded() {
                self.drainPendingUnits()
            }
        }
    }

    private func applyFormat(_ format: VideoFormat, formatGeneration targetFormatGeneration: UInt64) {
        let hadDiscarded = discardedForFormatChange
        discardedForFormatChange = false
        appliedFormatGeneration = targetFormatGeneration
        guard targetFormatGeneration == formatGeneration.load(ordering: .acquiring) else {
            invalidateSession(strictlyBefore: targetFormatGeneration)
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
            reportedUnsupportedOnTransient = false
        }
        let previousCodec = codec
        let previousHDR = isHDR
        let previousBands = bands
        let previousCanvasHeight = canvasHeight
        let nextFormatDescription: CMVideoFormatDescription
        do {
            guard format.bands == 1 || format.bands == 4, format.bands == 1 || format.canvasHeight > 0 else {
                throw MessageError("the video stream has an invalid band layout")
            }
            nextFormatDescription = try Self.makeFormatDescription(format)
        } catch {
            invalidateSession(strictlyBefore: targetFormatGeneration)
            lastSyncRequest = 0
            formatDescription = nil
            parameterSets = format.parameterSets
            codec = format.codec
            canvasHeight = format.canvasHeight
            bands = format.bands
            isHDR = format.isHDR
            reportUnsupported(error)
            return
        }
        let canReuseSession =
            session != nil
            && format.codec == previousCodec
            && format.isHDR == previousHDR
            && format.bands == previousBands
            && format.canvasHeight == previousCanvasHeight
            && VTDecompressionSessionCanAcceptFormatDescription(session!, formatDescription: nextFormatDescription)
        if canReuseSession {
            invalidationEpoch &+= 1
            resetForDiscontinuity(waitForAsynchronousFrames: true)
            clearQueuedUnits(strictlyBefore: targetFormatGeneration)
        } else {
            invalidateSession(strictlyBefore: targetFormatGeneration)
        }
        lastSyncRequest = 0
        formatDescription = nextFormatDescription
        parameterSets = format.parameterSets
        codec = format.codec
        canvasHeight = format.canvasHeight
        bands = format.bands
        isHDR = format.isHDR
    }

    func setSuspended(_ suspended: Bool) {
        let previous = suspendedFlag.exchange(suspended, ordering: .acquiringAndReleasing)
        if suspended {
            clearQueuedUnits()
        }
        guard suspended != previous else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.suspended = suspended
            if suspended {
                self.invalidateSession(clearAllQueuedUnits: true)
                self.lastSyncRequest = 0
            } else {
                self.transientResets = 0
                self.rejections = 0
                if self.reportedUnsupportedOnTransient {
                    self.reportedUnsupported = false
                    self.reportedUnsupportedOnTransient = false
                }
                if self.takeDrainOwnershipIfNeeded() {
                    self.drainPendingUnits()
                }
            }
        }
    }

    func decode(_ unit: VideoAccessUnit) {
        guard !suspendedFlag.load(ordering: .acquiring) else { return }
        let unitFormatGeneration = formatGeneration.load(ordering: .acquiring)
        let (shouldSchedule, shouldRecoverOverflow) = inputQueue.withLock { state -> (Bool, Bool) in
            guard !suspendedFlag.load(ordering: .acquiring) else { return (false, false) }
            guard unitFormatGeneration == formatGeneration.load(ordering: .acquiring) else { return (false, false) }
            let maxQueuedUnits = max(32, 16 * max(1, state.bandCount))
            var overflowNeedsRecovery = false
            if state.units.count >= maxQueuedUnits {
                state.units.append(QueuedUnit(unit: unit, formatGeneration: unitFormatGeneration))
                if let lastSyncIndex = state.units.lastIndex(where: {
                    $0.formatGeneration == unitFormatGeneration && $0.unit.isSync
                }) {
                    let syncFrameID = state.units[lastSyncIndex].unit.frameID
                    var keepFrom = lastSyncIndex
                    while keepFrom > 0,
                        state.units[keepFrom - 1].formatGeneration == unitFormatGeneration,
                        state.units[keepFrom - 1].unit.frameID == syncFrameID,
                        state.units[keepFrom - 1].unit.isSync
                    {
                        keepFrom -= 1
                    }
                    if keepFrom > 0 {
                        state.units.removeFirst(keepFrom)
                        state.units[0].unit.discontinuity = true
                    } else if state.units.count > maxQueuedUnits {
                        state.units.removeAll(keepingCapacity: true)
                        overflowNeedsRecovery = true
                    }
                } else {
                    state.units.removeAll(keepingCapacity: true)
                    overflowNeedsRecovery = true
                }
            } else {
                state.units.append(QueuedUnit(unit: unit, formatGeneration: unitFormatGeneration))
            }
            if overflowNeedsRecovery {
                return (false, true)
            }
            guard !state.units.isEmpty, !state.drainScheduled else { return (false, false) }
            state.drainScheduled = true
            return (true, false)
        }
        if shouldRecoverOverflow {
            queue.async { [weak self] in
                guard let self, !self.isSuspendedNow else { return }
                guard self.appliedFormatGeneration == unitFormatGeneration else { return }
                self.recover()
            }
        } else if shouldSchedule {
            queue.async { [weak self] in
                self?.drainPendingUnits()
            }
        }
    }

    private func takeDrainOwnershipIfNeeded() -> Bool {
        inputQueue.withLock { state in
            guard !state.units.isEmpty, !state.drainScheduled else { return false }
            state.drainScheduled = true
            return true
        }
    }

    private func clearQueuedUnits(upToFormatGeneration maxGeneration: UInt64? = nil, strictlyBefore: UInt64? = nil) {
        inputQueue.withLock { state in
            if let maxGeneration {
                state.units.removeAll { $0.formatGeneration <= maxGeneration }
            } else if let strictlyBefore {
                state.units.removeAll { $0.formatGeneration < strictlyBefore }
            } else {
                state.units.removeAll(keepingCapacity: true)
            }
        }
    }

    private func drainPendingUnits() {
        while true {
            if isSuspendedNow {
                inputQueue.withLock { state in
                    state.units.removeAll(keepingCapacity: true)
                    state.drainScheduled = false
                }
                return
            }
            let activeFormatGeneration = appliedFormatGeneration
            let shouldContinue = inputQueue.withLock { state -> Bool in
                guard !state.units.isEmpty else {
                    state.drainScheduled = false
                    return false
                }
                if state.units.first!.formatGeneration == activeFormatGeneration,
                    state.units.last!.formatGeneration == activeFormatGeneration
                {
                    swap(&state.units, &inputBatch)
                    return true
                }
                var firstReady = 0
                while firstReady < state.units.count, state.units[firstReady].formatGeneration < activeFormatGeneration {
                    firstReady += 1
                }
                var endReady = firstReady
                while endReady < state.units.count, state.units[endReady].formatGeneration == activeFormatGeneration {
                    endReady += 1
                }
                if firstReady == endReady {
                    if firstReady > 0 {
                        state.units.removeFirst(firstReady)
                    }
                    state.drainScheduled = false
                    return false
                }
                inputBatch.removeAll(keepingCapacity: true)
                inputBatch.append(contentsOf: state.units[firstReady..<endReady])
                state.units.removeFirst(endReady)
                return true
            }
            guard shouldContinue else { return }
            let batchInvalidationEpoch = invalidationEpoch
            var invalidatedDuringBatch = false
            for queued in inputBatch {
                if isSuspendedNow {
                    inputBatch.removeAll(keepingCapacity: true)
                    inputQueue.withLock { state in
                        state.units.removeAll(keepingCapacity: true)
                        state.drainScheduled = false
                    }
                    return
                }
                guard queued.formatGeneration == appliedFormatGeneration else { continue }
                guard appliedFormatGeneration == formatGeneration.load(ordering: .acquiring) else {
                    discardedForFormatChange = true
                    break
                }
                submit(queued.unit)
                if invalidationEpoch != batchInvalidationEpoch {
                    invalidatedDuringBatch = true
                    break
                }
            }
            inputBatch.removeAll(keepingCapacity: true)
            if invalidatedDuringBatch {
                let moreReady = inputQueue.withLock { state -> Bool in
                    if state.units.isEmpty || state.units.first!.formatGeneration > appliedFormatGeneration {
                        state.drainScheduled = false
                        return false
                    }
                    return true
                }
                if !moreReady { return }
            }
        }
    }

    private var isSuspendedNow: Bool {
        suspended || suspendedFlag.load(ordering: .acquiring)
    }

    private func submit(_ unit: VideoAccessUnit) {
        guard !isSuspendedNow else { return }
        guard appliedFormatGeneration == formatGeneration.load(ordering: .acquiring) else {
            discardedForFormatChange = true
            return
        }
        if unit.discontinuity {
            resetForDiscontinuity()
        }
        drainCompletions()
        guard !isSuspendedNow else { return }
        if !waitingForSync, !inFlight.isEmpty, stallDetector.evaluate(now: CACurrentMediaTime()) {
            LibsharingLog.logger.error("VideoToolbox silent decode stall detected; rebuilding decoder")
            recover(invalidate: true)
            if !unit.isSync {
                return
            }
        }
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
                if isSuspendedNow {
                    invalidateSession()
                    return
                }
                reportUnsupported(MessageError("VTDecompressionSessionCreate", status: status))
                return
            } catch {
                if isSuspendedNow {
                    invalidateSession()
                    return
                }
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
            guard generation == epoch, self.session != nil, !isSuspendedNow else { return }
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
                id: unit.frameID, arrival: unit.arrival, capture: unit.presentationTime.seconds, composed: unit.composed))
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
        if nextTicket == 0 {
            nextTicket = 1
        }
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
        let frameRefcon = UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: ticket))
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: frameRefcon,
            infoFlagsOut: nil
        )
        if status != noErr {
            rejected(status)
        } else {
            stallDetector.recordSubmit()
            armStallWatchdogIfNeeded()
        }
    }

    private func armStallWatchdogIfNeeded() {
        guard !stallWatchdogArmed, !inFlight.isEmpty, !isSuspendedNow, !waitingForSync else { return }
        scheduleStallWatchdog(delay: Self.stallWatchdogInterval)
    }

    private func scheduleStallWatchdog(delay: CFTimeInterval) {
        let timer: DispatchSourceTimer
        if let existing = stallWatchdogTimer {
            timer = existing
        } else {
            let created = DispatchSource.makeTimerSource(queue: queue)
            created.setEventHandler { [weak self] in
                self?.fireStallWatchdog()
            }
            created.resume()
            stallWatchdogTimer = created
            timer = created
        }
        stallWatchdogArmed = true
        stallWatchdogGeneration = generation
        stallWatchdogBaselineDelivered = stallDetector.deliveredCount
        let clampedDelay = max(0.05, delay)
        timer.schedule(deadline: .now() + clampedDelay, leeway: .milliseconds(50))
    }

    private func cancelStallWatchdog() {
        guard stallWatchdogArmed else { return }
        stallWatchdogArmed = false
        stallWatchdogTimer?.schedule(deadline: .distantFuture)
    }

    private func fireStallWatchdog() {
        guard stallWatchdogArmed else { return }
        stallWatchdogArmed = false
        handleStallWatchdog(
            expectedGeneration: stallWatchdogGeneration,
            baselineDelivered: stallWatchdogBaselineDelivered
        )
    }

    private func handleStallWatchdog(expectedGeneration: UInt64, baselineDelivered: UInt64) {
        guard !isSuspendedNow, !waitingForSync, generation == expectedGeneration, !inFlight.isEmpty else {
            return
        }
        drainCompletions()
        guard !isSuspendedNow, !waitingForSync, generation == expectedGeneration, !inFlight.isEmpty else {
            return
        }
        let now = CACurrentMediaTime()
        if stallDetector.deliveredCount != baselineDelivered {
            let elapsedSinceDelivery = max(0, now - lastDeliveryTime)
            if elapsedSinceDelivery < Self.stallWatchdogInterval {
                scheduleStallWatchdog(delay: Self.stallWatchdogInterval - elapsedSinceDelivery)
                return
            }
        }
        if stallDetector.triggerWatchdogRecovery(now: now) {
            LibsharingLog.logger.error("VideoToolbox burst-tail decode stall detected; rebuilding decoder")
            recover(invalidate: true)
        } else {
            scheduleStallWatchdog(delay: Self.stallWatchdogInterval)
        }
    }

    private func drainCompletions(fromScheduledDrain: Bool = false) {
        var releaseSchedule = fromScheduledDrain
        while true {
            if isSuspendedNow {
                completions.withLock { state in
                    state.items.removeAll(keepingCapacity: true)
                    if releaseSchedule {
                        state.drainScheduled = false
                    }
                }
                if inFlight.isEmpty {
                    cancelStallWatchdog()
                }
                return
            }
            if appliedFormatGeneration != formatGeneration.load(ordering: .acquiring) {
                let hadPending = completions.withLock { state -> Bool in
                    let nonEmpty = !state.items.isEmpty
                    state.items.removeAll(keepingCapacity: true)
                    if releaseSchedule {
                        state.drainScheduled = false
                    }
                    return nonEmpty
                }
                if hadPending {
                    discardedForFormatChange = true
                }
                if inFlight.isEmpty {
                    cancelStallWatchdog()
                }
                return
            }
            let hasBatch = completions.withLock { state -> Bool in
                guard !state.items.isEmpty else {
                    if releaseSchedule {
                        state.drainScheduled = false
                    }
                    return false
                }
                if !state.drainScheduled {
                    state.drainScheduled = true
                    releaseSchedule = true
                }
                swap(&state.items, &completionBatch)
                return true
            }
            guard hasBatch else {
                return
            }
            let batchGeneration = generation
            for completion in completionBatch {
                if generation != batchGeneration {
                    break
                }
                if isSuspendedNow {
                    completionBatch.removeAll(keepingCapacity: true)
                    completions.withLock { state in
                        state.items.removeAll(keepingCapacity: true)
                        if releaseSchedule {
                            state.drainScheduled = false
                        }
                    }
                    if inFlight.isEmpty {
                        cancelStallWatchdog()
                    }
                    return
                }
                if appliedFormatGeneration != formatGeneration.load(ordering: .acquiring) {
                    discardedForFormatChange = true
                    completionBatch.removeAll(keepingCapacity: true)
                    completions.withLock { state in
                        state.items.removeAll(keepingCapacity: true)
                        if releaseSchedule {
                            state.drainScheduled = false
                        }
                    }
                    if inFlight.isEmpty {
                        cancelStallWatchdog()
                    }
                    return
                }
                guard let submission = inFlight.removeValue(forKey: completion.ticket) else { continue }
                guard completion.status == noErr else {
                    rejected(completion.status)
                    break
                }
                guard let pixelBuffer = completion.pixelBuffer, let index = pending.firstIndex(where: { $0.id == submission.frameID }) else {
                    recover()
                    break
                }
                lastDeliveryTime = CACurrentMediaTime()
                stallDetector.recordDelivery()
                pending[index].remaining -= 1
                if pending[index].latestTickets[submission.band] == completion.ticket {
                    pending[index].strips[submission.band] = pixelBuffer
                }
                publishCompletedFrames()
            }
            completionBatch.removeAll(keepingCapacity: true)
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
                base[0] = nil
                guard CVPixelBufferGetWidth(pixelBuffer) > 0, CVPixelBufferGetHeight(pixelBuffer) > 0 else {
                    recover()
                    return
                }
                rejections = 0
                transientResets = 0
                output(DecodedVideoFrame(
                    pixelBuffer: pixelBuffer, strips: [], canvasHeight: canvasHeight, timing: timing,
                    formatGeneration: appliedFormatGeneration))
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
                output(DecodedVideoFrame(
                    pixelBuffer: nil, strips: strips, canvasHeight: canvasHeight, timing: timing,
                    formatGeneration: appliedFormatGeneration))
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
        status == kVTInvalidSessionErr
            || status == kVTVideoDecoderNotAvailableNowErr
            || status == kVTVideoDecoderMalfunctionErr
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
        if isSuspendedNow {
            invalidateSession()
            return
        }
        LibsharingLog.logger.error("VideoToolbox rejected a frame: OSStatus \(status, privacy: .public)")
        if Self.isTransientSessionReset(status) {
            transientResets += 1
            recover(invalidate: true)
            if transientResets >= Self.transientResetLimit {
                reportUnsupported(MessageError("VTDecompressionSessionDecodeFrame", status: status), transient: true)
            }
            return
        }
        rejections += 1
        let invalidate = rejections >= 2 || Self.requiresSessionInvalidation(status)
        recover(invalidate: invalidate)
        if rejections >= Self.rejectionLimit {
            reportUnsupported(MessageError("VTDecompressionSessionDecodeFrame", status: status), transient: true)
        }
    }

    private func reportUnsupported(_ error: any Error, transient: Bool = false) {
        guard !reportedUnsupported else { return }
        reportedUnsupported = true
        reportedUnsupportedOnTransient = transient
        unsupported(isHDR, error)
    }

    private func resetPipelineState() {
        generation &+= 1
        cancelStallWatchdog()
        pending.removeAll(keepingCapacity: true)
        base = []
        incompleteBaseSince = nil
        lastSubmittedFrameID = nil
        lastSubmissionEnded = true
        inFlight.removeAll(keepingCapacity: true)
        completions.withLock { $0.items.removeAll(keepingCapacity: true) }
        stallDetector.reset()
        waitingForSync = true
    }

    private func destroySession() {
        usingHardwareDecoderFlag.store(false, ordering: .releasing)
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        if let context = sessionCallbackContext {
            context.release()
            sessionCallbackContext = nil
        }
    }

    private func resetForDiscontinuity(waitForAsynchronousFrames: Bool = false) {
        let hadInFlight = !inFlight.isEmpty
        resetPipelineState()
        // For in-format discontinuities (packet loss / stream jump), skip synchronous
        // VTDecompressionSessionWaitForAsynchronousFrames so the next IDR submits immediately;
        // stale callbacks carry older tickets absent from `inFlight` and are dropped in drainCompletions().
        // Only synchronously drain on compatible format switches (setFormat) before changing formatDescription.
        guard waitForAsynchronousFrames, let session, hadInFlight else { return }
        let status = VTDecompressionSessionWaitForAsynchronousFrames(session)
        completions.withLock { $0.items.removeAll(keepingCapacity: true) }
        if status != noErr {
            destroySession()
        }
    }

    private func invalidateSession(clearAllQueuedUnits: Bool = false, strictlyBefore: UInt64? = nil) {
        invalidationEpoch &+= 1
        resetPipelineState()
        if clearAllQueuedUnits {
            clearQueuedUnits()
        } else if let strictlyBefore {
            clearQueuedUnits(strictlyBefore: strictlyBefore)
        } else {
            clearQueuedUnits(upToFormatGeneration: appliedFormatGeneration)
        }
        destroySession()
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
        let context = CallbackContext(decoder: self, completions: completions, queue: queue)
        let retainedContext = Unmanaged.passRetained(context)
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: Self.decompressionOutputCallback,
            decompressionOutputRefCon: retainedContext.toOpaque()
        )
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: formatDescription,
            decoderSpecification: decoderSpecification.isEmpty ? nil : decoderSpecification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: &callbackRecord, decompressionSessionOut: &created
        )
        guard status == noErr, let created else {
            retainedContext.release()
            throw SessionCreateError.status(status)
        }
        // Keep MaximizePowerEfficiency unset (default NULL == false): Apple's VTDecompressionProperties.h
        // explicitly documents setting both RealTime and MaximizePowerEfficiency as unsupported/UB.
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var hwAccelerated = false
        if #available(iOS 17, *) {
            var value: Unmanaged<CFTypeRef>?
            let queryStatus = VTSessionCopyProperty(
                created,
                key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                allocator: nil,
                valueOut: &value
            )
            if queryStatus == noErr, let flag = value?.takeRetainedValue() as? Bool {
                hwAccelerated = flag
            }
        }
        usingHardwareDecoderFlag.store(hwAccelerated, ordering: .releasing)
        let codecName = codec?.rawValue.uppercased() ?? "UNKNOWN"
        if hwAccelerated {
            LibsharingLog.logger.info(
                "VideoToolbox session using hardware decoder (codec: \(codecName, privacy: .public), hdr: \(self.isHDR, privacy: .public), bands: \(self.bands, privacy: .public))"
            )
        } else {
            LibsharingLog.logger.warning(
                "VideoToolbox session fell back to software decoder (codec: \(codecName, privacy: .public), hdr: \(self.isHDR, privacy: .public), bands: \(self.bands, privacy: .public))"
            )
        }
        session = created
        sessionCallbackContext = retainedContext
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
