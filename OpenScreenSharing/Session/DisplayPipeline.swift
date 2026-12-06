import Atomics
import CoreGraphics
import CoreVideo
import Foundation
import QuartzCore

nonisolated enum ScreenPicture: Equatable {
    case none
    case previous(PictureChange)
    case current
}

nonisolated enum PictureChange: Equatable {
    case reconnection
    case resize
    case videoStart
}

nonisolated final class DisplayPipeline: @unchecked Sendable {
    struct Snapshot {
        var pixelBuffer: CVPixelBuffer?
        var framebuffer: Framebuffer?
        var strips: [CVPixelBuffer?] = []
        var stripHeight: Int = 0
        var canvasHeight: Int = 0
        var width: Int
        var height: Int
        var cursor: CursorShape?
        var cursorPosition: CGPoint
        var cursorVisible: Bool
        var pictureGeneration: Int?
        var presentationEpoch: Int
    }

    private struct Held {
        var pixelBuffer: CVPixelBuffer?
        var framebuffer: Framebuffer?
        var strips: [CVPixelBuffer?]
        var canvasHeight: Int
        var width: Int
        var height: Int
        var change: PictureChange
    }

    private struct Scheduled {
        var frame: DecodedVideoFrame
        var due: CFTimeInterval
        var ready: @Sendable (_ picture: Int) -> Void
    }

    private struct Copy {
        var framebuffer: Framebuffer
        var stale = DirtyRegion()
    }

    private struct Shown: Equatable {
        var picture = ScreenPicture.none
        var width = 0
        var height = 0
    }

    private struct PresentationProfile {
        var activeMaxJitter: TimeInterval
        var passiveMaxJitter: TimeInterval
        var scrollMaxJitter: TimeInterval
        var maxFrameHold: TimeInterval
        var maxLateSkip: TimeInterval
        var maxScheduled: Int
        var jitterQuantile: Double
        var scrollJitterQuantile: Double
        var ringCapacity: Int
        var attackSlewRate: Double
        var decaySlewRate: Double
        var maxAttackStep: TimeInterval
        var maxDecayStep: TimeInterval
        var idleResetInterval: CFTimeInterval

        static let localNetwork = PresentationProfile(
            activeMaxJitter: 0.025,
            passiveMaxJitter: 0.036,
            scrollMaxJitter: 0.052,
            maxFrameHold: 0.064,
            maxLateSkip: 0.085,
            maxScheduled: 8,
            jitterQuantile: 0.88,
            scrollJitterQuantile: 0.95,
            ringCapacity: 60,
            attackSlewRate: 0.14,
            decaySlewRate: 0.05,
            maxAttackStep: 0.003,
            maxDecayStep: 0.001,
            idleResetInterval: 6.0
        )

        static let internet = PresentationProfile(
            activeMaxJitter: 0.032,
            passiveMaxJitter: 0.060,
            scrollMaxJitter: 0.076,
            maxFrameHold: 0.096,
            maxLateSkip: 0.100,
            maxScheduled: 8,
            jitterQuantile: 0.90,
            scrollJitterQuantile: 0.95,
            ringCapacity: 90,
            attackSlewRate: 0.14,
            decaySlewRate: 0.04,
            maxAttackStep: 0.0035,
            maxDecayStep: 0.001,
            idleResetInterval: 6.0
        )
    }

    private static let baselineBucketDuration: CFTimeInterval = 1.0
    private static let baselineBucketCount = 3
    private static let baselineTrackDownAlpha = 0.30
    private static let baselineRiseRate: Double = 0.02
    private static let baselineMaxRiseStep: TimeInterval = 0.0005
    private static let maxExcessClamp: TimeInterval = 0.150
    private static let presentationAllowance: TimeInterval = 0.0005
    private static let minWarmupSamples = 6
    private static let maxPresentationSkew: TimeInterval = 0.5
    private static let maxJitterRingCapacity = 96
    private static let jitterQuantileStride = 4

    private let lock = NSLock()
    private let copyLock = NSLock()
    private var copies: [Copy] = []
    private var framebuffer: Framebuffer?
    private var presented: Framebuffer?
    private var framebufferUpdated = false
    private var framebufferHasPicture = false
    private var expectsVideo = false
    private var holdsVideo = false
    private var waitsForDisplay = false
    private var held: Held?
    private var videoFrame: CVPixelBuffer?
    private var strips: [CVPixelBuffer?] = []
    private var canvasHeight = 0
    private var isVideo = false
    private var width = 0
    private var height = 0
    private var cursor: CursorShape?
    private var cursorPosition = CGPoint.zero
    private var cursorVisible = true
    private var pictureGeneration = 0
    private var presentationEpoch = 0
    private var dirty = false
    private var hasUnrenderedVideoFrame = false
    private var wakeHandler: (@Sendable () -> Void)?
    private var shown = Shown()
    private var shownHandler: (@Sendable () -> Void)?
    private var schedulesPresentation = false
    private var presentationProfile = PresentationProfile.localNetwork
    private var scheduled: [Scheduled] = []
    private var consumedThrough: CFTimeInterval = 0
    private var presentationLatency: TimeInterval?
    private var baselineOffset: TimeInterval?
    private var lastPresentationUpdate: CFTimeInterval = 0
    private var baselineBuckets = [TimeInterval](repeating: .infinity, count: DisplayPipeline.baselineBucketCount)
    private var baselineBucketIndex = 0
    private var baselineBucketStart: CFTimeInterval = 0
    private var lastQuantileBase: TimeInterval = 0
    private var jitterRing = [TimeInterval](repeating: 0, count: DisplayPipeline.maxJitterRingCapacity)
    private var jitterScratch = [TimeInterval](repeating: 0, count: DisplayPipeline.maxJitterRingCapacity)
    private var jitterRingHead = 0
    private var jitterRingCount = 0
    private var jitterSamplesSinceQuantile = 0
    private var cachedJitterQuantile: TimeInterval = 0
    private var cachedScrollJitterQuantile: TimeInterval = 0
    private var lastCaptureTime: CFTimeInterval?
    private var hasSourceIntervalSample = false
    private var smoothedSourceFrameInterval: TimeInterval = 1.0 / 60.0
    private let sourceFrameIntervalMicroseconds = ManagedAtomic<Int>(16_667)
    private let jitterHoldMicroseconds = ManagedAtomic<Int>(0)
    private let drawableWaitMicroseconds = ManagedAtomic<Int>(0)
    private let lastPixelFormatFourCC = ManagedAtomic<UInt32>(0)
    private let droppedFrames = ManagedAtomic<Int>(0)
    private let lastUserInputBits = ManagedAtomic<UInt64>(0)
    private let lastScrollActivityBits = ManagedAtomic<UInt64>(0)
    private let scrollGlideUntilBits = ManagedAtomic<UInt64>(0)

    func noteUserInput() {
        lastUserInputBits.store(CACurrentMediaTime().bitPattern, ordering: .relaxed)
        scrollGlideUntilBits.store(0, ordering: .relaxed)
    }

    func noteScrollActivity(gliding: Bool = false, glideDuration: TimeInterval = 0) {
        let now = CACurrentMediaTime()
        lastScrollActivityBits.store(now.bitPattern, ordering: .relaxed)
        if gliding {
            let duration = min(max(glideDuration, 0.25), 3.0)
            scrollGlideUntilBits.store((now + duration).bitPattern, ordering: .relaxed)
        } else {
            scrollGlideUntilBits.store(0, ordering: .relaxed)
        }
    }

    func stopScrollActivity() {
        scrollGlideUntilBits.store(0, ordering: .relaxed)
    }

    var isSmoothPursuitActive: Bool {
        currentScrollBlend(at: CACurrentMediaTime()) > 0.5
    }

    var scheduledVideoCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scheduled.count
    }

    var sourceFrameInterval: TimeInterval {
        Double(sourceFrameIntervalMicroseconds.load(ordering: .relaxed)) / 1_000_000.0
    }

    var jitterHoldMilliseconds: Double {
        Double(jitterHoldMicroseconds.load(ordering: .relaxed)) / 1000.0
    }

    var drawableWaitMilliseconds: Double {
        Double(drawableWaitMicroseconds.load(ordering: .relaxed)) / 1000.0
    }

    var droppedFrameCount: Int {
        droppedFrames.load(ordering: .relaxed)
    }

    var pixelFormatFourCC: String? {
        let raw = lastPixelFormatFourCC.load(ordering: .relaxed)
        guard raw != 0 else { return nil }
        let bytes: [UInt8] = [
            UInt8((raw >> 24) & 0xFF),
            UInt8((raw >> 16) & 0xFF),
            UInt8((raw >> 8) & 0xFF),
            UInt8(raw & 0xFF),
        ]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) {
            return String(bytes: bytes, encoding: .ascii)
        }
        return String(format: "0x%08x", raw)
    }

    func recordDrawableWait(milliseconds: Double) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        let previous = drawableWaitMicroseconds.load(ordering: .relaxed)
        let smoothed = previous > 0
            ? Int((Double(previous) * 0.75 + milliseconds * 250.0).rounded())
            : Int((milliseconds * 1000.0).rounded())
        drawableWaitMicroseconds.store(max(0, smoothed), ordering: .relaxed)
    }

    func setWakeHandler(_ handler: (@Sendable () -> Void)?) {
        lock.lock()
        wakeHandler = handler
        lock.unlock()
    }

    func setShownHandler(_ handler: (@Sendable () -> Void)?) {
        lock.lock()
        shownHandler = handler
        lock.unlock()
    }

    var screenSize: (width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (width, height)
    }

    var currentPicture: (picture: ScreenPicture, width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (shown.picture, shown.width, shown.height)
    }

    func isCurrentPresentation(epoch: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return epoch == presentationEpoch
    }

    func holdPicture() {
        update {
            presentationEpoch &+= 1
            resetPresentation()
            hold(.reconnection)
            framebufferUpdated = false
            framebufferHasPicture = false
            videoFrame = nil
            strips = []
        }
    }

    func attachFramebuffer(_ framebuffer: Framebuffer) {
        copyLock.lock()
        defer { copyLock.unlock() }
        copies.removeAll()
        update {
            presentationEpoch &+= 1
            resetPresentation()
            hold(.resize)
            self.framebuffer = framebuffer
            presented = nil
            framebufferUpdated = false
            framebufferHasPicture = false
            isVideo = false
            videoFrame = nil
            strips = []
            width = framebuffer.width
            height = framebuffer.height
        }
    }

    func beginVideo() {
        copyLock.lock()
        defer { copyLock.unlock() }
        copies.removeAll()
        update {
            presentationEpoch &+= 1
            resetPresentation()
            lastPixelFormatFourCC.store(0, ordering: .relaxed)
            droppedFrames.store(0, ordering: .relaxed)
            hold(.videoStart)
            presented = nil
            isVideo = true
            videoFrame = nil
            strips = []
        }
    }

    func endVideo() {
        update {
            presentationEpoch &+= 1
            resetPresentation()
            lastPixelFormatFourCC.store(0, ordering: .relaxed)
            droppedFrames.store(0, ordering: .relaxed)
            hold(.reconnection)
            isVideo = false
            videoFrame = nil
            strips = []
            framebufferUpdated = false
            framebufferHasPicture = false
            if let framebuffer {
                width = framebuffer.width
                height = framebuffer.height
            }
        }
    }

    var isSchedulingPresentation: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isVideo && schedulesPresentation
    }

    var hasPendingWork: Bool {
        lock.lock()
        defer { lock.unlock() }
        return dirty || !scheduled.isEmpty
    }

    func hasDueFrame(through time: CFTimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return dirty
            || (scheduled.first.map { $0.due <= time } ?? false)
            || scheduled.count > presentationProfile.maxScheduled
    }

    func hasBurstBacklog(through time: CFTimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        // Require at least 2 frames already due (not merely buffered for jitterHold),
        // so steady-state 60fps streaming with jitterHold > 16.67ms never breaks parity lock.
        return scheduled.count >= 2 && scheduled[1].due <= time
    }

    func nextDueTime() -> CFTimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        if dirty {
            return CACurrentMediaTime()
        }
        return scheduled.first?.due
    }

    func setSchedulesPresentation(_ schedules: Bool, quality: NetworkQuality = .localNetwork) {
        lock.lock()
        schedulesPresentation = schedules
        presentationProfile = quality == .localNetwork ? .localNetwork : .internet
        resetPresentation()
        lock.unlock()
    }

    func setVideoFrame(_ frame: DecodedVideoFrame, ready: @escaping @Sendable (_ picture: Int) -> Void) {
        lock.lock()
        guard isVideo else {
            lock.unlock()
            return
        }
        if let buffer = frame.pixelBuffer ?? frame.strips.first {
            lastPixelFormatFourCC.store(CVPixelBufferGetPixelFormatType(buffer), ordering: .relaxed)
        }
        updateSourceFrameInterval(capture: frame.timing.capture)
        let now = CACurrentMediaTime()
        let schedules = schedulesPresentation
        let candidateDue = schedules ? presentationDue(capture: frame.timing.capture, at: now) : now
        let due = max(candidateDue, scheduled.last?.due ?? candidateDue)
        let wasEmpty = scheduled.isEmpty
        scheduled.append(Scheduled(frame: frame, due: due, ready: ready))
        let count = schedules
            ? max(scheduled.count - presentationProfile.maxScheduled, 0)
            : dueCount(upTo: max(now, consumedThrough), now: now)
        if count > 0 {
            promoteAndUnlock(count)
        } else {
            let handler = (wasEmpty && !dirty) ? wakeHandler : nil
            lock.unlock()
            handler?()
        }
    }

    private func updateSourceFrameInterval(capture: CFTimeInterval) {
        if let previous = lastCaptureTime {
            let delta = capture - previous
            if delta >= 0.004 && delta <= 0.040 {
                if hasSourceIntervalSample {
                    let alpha = delta < smoothedSourceFrameInterval ? 0.45 : 0.08
                    smoothedSourceFrameInterval += (delta - smoothedSourceFrameInterval) * alpha
                } else {
                    smoothedSourceFrameInterval = delta
                    hasSourceIntervalSample = true
                }
                sourceFrameIntervalMicroseconds.store(
                    Int((smoothedSourceFrameInterval * 1_000_000.0).rounded()),
                    ordering: .relaxed
                )
            }
        }
        lastCaptureTime = capture
    }

    private func currentActiveBlend(at now: CFTimeInterval) -> Double {
        let lastInput = Double(bitPattern: lastUserInputBits.load(ordering: .relaxed))
        guard lastInput > 0 else { return 0.0 }
        let inputAge = max(now - lastInput, 0)
        if inputAge <= 0.60 {
            return 1.0
        }
        if inputAge >= 2.10 {
            return 0.0
        }
        return 1.0 - (inputAge - 0.60) / 1.50
    }

    private func currentScrollBlend(at now: CFTimeInterval) -> Double {
        let lastScroll = Double(bitPattern: lastScrollActivityBits.load(ordering: .relaxed))
        let glideUntil = Double(bitPattern: scrollGlideUntilBits.load(ordering: .relaxed))
        let gliding = glideUntil > now
        if gliding {
            return 1.0
        }
        let scrollReference = max(lastScroll, glideUntil)
        let lastDiscrete = Double(bitPattern: lastUserInputBits.load(ordering: .relaxed))
        if lastDiscrete > scrollReference + 0.05 {
            return 0.0
        }
        guard scrollReference > 0 else { return 0.0 }
        let age = max(now - scrollReference, 0)
        if age <= 0.45 {
            return 1.0
        }
        if age >= 1.25 {
            return 0.0
        }
        return 1.0 - (age - 0.45) / 0.80
    }

    private func presentationDue(capture: CFTimeInterval, at now: CFTimeInterval) -> CFTimeInterval {
        let offset = now - capture
        let elapsedSinceUpdate = max(now - lastPresentationUpdate, 0)
        let scrollBlend = currentScrollBlend(at: now)
        let activeBlend = currentActiveBlend(at: now)
        let nonScrollMaxJitter =
            presentationProfile.passiveMaxJitter * (1.0 - activeBlend)
            + presentationProfile.activeMaxJitter * activeBlend
        let shouldIdleReseed = elapsedSinceUpdate >= presentationProfile.idleResetInterval && scheduled.isEmpty
        let isIdleReseed =
            shouldIdleReseed
            && presentationLatency != nil
            && abs(offset - (presentationLatency ?? offset)) <= Self.maxPresentationSkew
        if let latency = presentationLatency, abs(offset - latency) <= Self.maxPresentationSkew, !shouldIdleReseed {
            let elapsed = elapsedSinceUpdate
            if elapsed >= presentationProfile.idleResetInterval {
                jitterRingHead = 0
                jitterRingCount = 0
                jitterSamplesSinceQuantile = 0
                cachedJitterQuantile = min(cachedJitterQuantile * 0.75, nonScrollMaxJitter)
                cachedScrollJitterQuantile = min(cachedScrollJitterQuantile * 0.75, presentationProfile.scrollMaxJitter)
                for index in 0..<Self.baselineBucketCount {
                    baselineBuckets[index] = .infinity
                }
                baselineBucketIndex = 0
                baselineBucketStart = now
                baselineBuckets[0] = offset
            } else {
                let bucketAdvance = Int((now - baselineBucketStart) / Self.baselineBucketDuration)
                if bucketAdvance > 0 {
                    let steps = min(bucketAdvance, Self.baselineBucketCount)
                    for _ in 0..<steps {
                        baselineBucketIndex = (baselineBucketIndex + 1) % Self.baselineBucketCount
                        baselineBuckets[baselineBucketIndex] = .infinity
                    }
                    baselineBucketStart += Double(bucketAdvance) * Self.baselineBucketDuration
                }
                if offset < baselineBuckets[baselineBucketIndex] {
                    baselineBuckets[baselineBucketIndex] = offset
                }
            }

            var rollingMin = offset
            for value in baselineBuckets where value < rollingMin {
                rollingMin = value
            }

            var base = baselineOffset ?? offset
            if offset < base {
                base += (offset - base) * Self.baselineTrackDownAlpha
            } else if rollingMin > base, elapsed > 0 {
                let maxRise = min(elapsed * Self.baselineRiseRate, Self.baselineMaxRiseStep)
                base += min(rollingMin - base, maxRise)
            }
            baselineOffset = base

            let ringCap = min(presentationProfile.ringCapacity, Self.maxJitterRingCapacity)
            jitterRing[jitterRingHead] = offset
            jitterRingHead = (jitterRingHead + 1) % ringCap
            if jitterRingCount < ringCap {
                jitterRingCount += 1
            }
            jitterSamplesSinceQuantile += 1
            if abs(base - lastQuantileBase) > 0.0005
                || jitterRingCount <= Self.minWarmupSamples
                || jitterSamplesSinceQuantile >= Self.jitterQuantileStride
            {
                recomputeJitterQuantile(base: base)
            }

            let nonScrollQuantile = min(cachedJitterQuantile, nonScrollMaxJitter)
            let scrollQuantile = min(cachedScrollJitterQuantile, presentationProfile.scrollMaxJitter)
            let appliedQuantile = nonScrollQuantile * (1.0 - scrollBlend) + scrollQuantile * scrollBlend
            let target = base + appliedQuantile + Self.presentationAllowance
            let delta = target - latency
            if elapsed > 0 {
                let maxStep: TimeInterval
                if delta > 0 {
                    let attackRate = scrollBlend > 0.5
                        ? presentationProfile.attackSlewRate * 1.6
                        : presentationProfile.attackSlewRate
                    let attackCap = scrollBlend > 0.5
                        ? presentationProfile.maxAttackStep * 1.5
                        : presentationProfile.maxAttackStep
                    maxStep = min(elapsed * attackRate, attackCap)
                } else {
                    maxStep = min(elapsed * presentationProfile.decaySlewRate, presentationProfile.maxDecayStep)
                }
                presentationLatency = latency + min(max(delta, -maxStep), maxStep)
            }
            lastPresentationUpdate = now
        } else if isIdleReseed {
            let retainedNonScroll = min(cachedJitterQuantile * 0.75, nonScrollMaxJitter)
            let retainedScroll = min(cachedScrollJitterQuantile * 0.75, presentationProfile.scrollMaxJitter)
            let retainedJitter = retainedNonScroll * (1.0 - scrollBlend) + retainedScroll * scrollBlend
            presentationLatency = offset + retainedJitter + Self.presentationAllowance
            baselineOffset = offset
            lastQuantileBase = offset
            lastPresentationUpdate = now
            for index in 0..<Self.baselineBucketCount {
                baselineBuckets[index] = .infinity
            }
            baselineBuckets[0] = offset
            baselineBucketIndex = 0
            baselineBucketStart = now
            jitterRingHead = 0
            jitterRingCount = 0
            jitterSamplesSinceQuantile = 0
            cachedJitterQuantile = retainedNonScroll
            cachedScrollJitterQuantile = retainedScroll
        } else {
            presentationLatency = offset + Self.presentationAllowance
            baselineOffset = offset
            lastQuantileBase = offset
            lastPresentationUpdate = now
            for index in 0..<Self.baselineBucketCount {
                baselineBuckets[index] = .infinity
            }
            baselineBuckets[0] = offset
            baselineBucketIndex = 0
            baselineBucketStart = now
            jitterRingHead = 0
            jitterRingCount = 0
            jitterSamplesSinceQuantile = 0
            cachedJitterQuantile = 0
            cachedScrollJitterQuantile = 0
        }
        let appliedHold = max((presentationLatency ?? offset) - (baselineOffset ?? offset), 0)
        jitterHoldMicroseconds.store(Int((appliedHold * 1_000_000).rounded()), ordering: .relaxed)
        let scheduledDue = capture + (presentationLatency ?? offset)
        return min(scheduledDue, now + presentationProfile.maxFrameHold)
    }

    private func recomputeJitterQuantile(base: TimeInterval) {
        let count = jitterRingCount
        lastQuantileBase = base
        guard count > 0 else {
            cachedJitterQuantile = 0
            cachedScrollJitterQuantile = 0
            jitterSamplesSinceQuantile = 0
            return
        }
        for i in 0..<count {
            let value = min(max(jitterRing[i] - base, 0), Self.maxExcessClamp)
            var j = i
            while j > 0 && jitterScratch[j - 1] > value {
                jitterScratch[j] = jitterScratch[j - 1]
                j -= 1
            }
            jitterScratch[j] = value
        }
        let index = Int(Double(count - 1) * presentationProfile.jitterQuantile)
        let computed = jitterScratch[index]
        cachedJitterQuantile = count < Self.minWarmupSamples ? max(cachedJitterQuantile, computed) : computed
        let scrollIndex = Int(Double(count - 1) * presentationProfile.scrollJitterQuantile)
        let computedScroll = jitterScratch[scrollIndex]
        cachedScrollJitterQuantile = count < Self.minWarmupSamples ? max(cachedScrollJitterQuantile, computedScroll) : computedScroll
        jitterSamplesSinceQuantile = 0
    }

    private func resetPresentation() {
        scheduled.removeAll(keepingCapacity: true)
        hasUnrenderedVideoFrame = false
        consumedThrough = 0
        presentationLatency = nil
        baselineOffset = nil
        lastQuantileBase = 0
        lastPresentationUpdate = 0
        for index in 0..<Self.baselineBucketCount {
            baselineBuckets[index] = .infinity
        }
        baselineBucketIndex = 0
        baselineBucketStart = 0
        jitterRingHead = 0
        jitterRingCount = 0
        jitterSamplesSinceQuantile = 0
        cachedJitterQuantile = 0
        cachedScrollJitterQuantile = 0
        lastCaptureTime = nil
        hasSourceIntervalSample = false
        smoothedSourceFrameInterval = 1.0 / 60.0
        sourceFrameIntervalMicroseconds.store(16_667, ordering: .relaxed)
        jitterHoldMicroseconds.store(0, ordering: .relaxed)
        lastScrollActivityBits.store(0, ordering: .relaxed)
        scrollGlideUntilBits.store(0, ordering: .relaxed)
    }

    private func dueCount(upTo time: CFTimeInterval, now: CFTimeInterval) -> Int {
        guard !scheduled.isEmpty else { return 0 }
        let overflow = scheduled.count - presentationProfile.maxScheduled
        if !schedulesPresentation {
            return max(scheduled.prefix { $0.due <= time }.count, overflow)
        }
        guard scheduled[0].due <= time else {
            return max(0, overflow)
        }
        let lateThreshold = max(presentationProfile.maxLateSkip, cachedJitterQuantile + 0.035)
        var due = 0
        var stale = 0
        for item in scheduled {
            guard item.due <= time else { break }
            due += 1
            if now - item.due > lateThreshold {
                stale += 1
            }
        }
        let lateDrop = stale > 0 ? min(stale + 1, due) : min(1, due)
        let activeBlend = currentActiveBlend(at: now)
        let scrollBlend = currentScrollBlend(at: now)
        let activeDrop =
            (scrollBlend <= 0.5 && scheduled.count >= 6 && activeBlend > 0.5 && now - scheduled[0].due > 0.080)
            ? (scheduled.count - 2)
            : 0
        return max(activeDrop, lateDrop, overflow)
    }

    // Called with lock held, like finishUpdateAndUnlock. Ready callbacks may reenter the pipeline.
    private func promoteAndUnlock(_ count: Int) {
        let overwritten = hasUnrenderedVideoFrame ? 1 : 0
        let skipped = max(count - 1, 0) + overwritten
        if skipped > 0 {
            droppedFrames.wrappingIncrement(by: skipped, ordering: .relaxed)
        }
        hasUnrenderedVideoFrame = true
        let first = scheduled[0]
        let rest = count > 1 ? Array(scheduled[1..<count]) : []
        let firstPicture = pictureGeneration &+ 1
        let epoch = presentationEpoch
        let frame = scheduled[count - 1].frame
        scheduled.removeFirst(count)
        pictureGeneration &+= count
        videoFrame = frame.pixelBuffer
        strips = frame.strips.map { Optional($0) }
        canvasHeight = frame.canvasHeight
        finishUpdateAndUnlock()
        guard isCurrentPresentation(epoch: epoch) else { return }
        first.ready(firstPicture)
        for (offset, item) in rest.enumerated() {
            guard isCurrentPresentation(epoch: epoch) else { break }
            item.ready(firstPicture &+ (offset + 1))
        }
    }

    func updateFramebuffer(_ dirty: CGRect) throws -> Int? {
        try updateFramebuffer { $0.formUnion(dirty) }
    }

    func updateFramebuffer(_ dirtyRects: [CGRect]) throws -> Int? {
        try updateFramebuffer { $0.formUnion(dirtyRects) }
    }

    private func updateFramebuffer(_ markDirty: (inout DirtyRegion) -> Void) throws -> Int? {
        copyLock.lock()
        defer { copyLock.unlock() }
        for index in copies.indices {
            markDirty(&copies[index].stale)
        }
        lock.lock()
        let framebuffer = isVideo ? nil : framebuffer
        lock.unlock()
        guard let framebuffer else { return nil }
        var bestFree: Int?
        var bestArea = CGFloat.greatestFiniteMagnitude
        for index in copies.indices where isKnownUniquelyReferenced(&copies[index].framebuffer) {
            let area = copies[index].stale.estimatedArea
            if bestFree == nil || area < bestArea {
                bestFree = index
                bestArea = area
            }
        }
        let target: Int
        if let free = bestFree {
            target = free
        } else {
            copies.append(Copy(framebuffer: try Framebuffer(copying: framebuffer)))
            target = copies.endIndex - 1
        }
        let picture = copies[target].framebuffer
        copies[target].stale.copy(into: picture, from: framebuffer)
        copies[target].stale.removeAll(keepingCapacity: true)
        var taken: Int?
        update {
            presented = picture
            guard !isVideo else { return }
            framebufferUpdated = true
            guard framebufferHasPicture || !expectsVideo else { return }
            pictureGeneration &+= 1
            taken = pictureGeneration
            framebufferHasPicture = true
        }
        var spares = 0
        for index in copies.indices.reversed() where isKnownUniquelyReferenced(&copies[index].framebuffer) {
            spares += 1
            if spares > 1 {
                copies.remove(at: index)
            }
        }
        return taken
    }

    func setExpectsVideo(_ expects: Bool) {
        update {
            expectsVideo = expects
            guard !expects, !isVideo, framebufferUpdated, !framebufferHasPicture else { return }
            pictureGeneration &+= 1
            framebufferHasPicture = true
        }
    }

    func setHoldsVideo(_ holds: Bool) {
        update { holdsVideo = holds }
    }

    func setWaitsForDisplay(_ waits: Bool) {
        update {
            if waits {
                hold(.resize)
            }
            waitsForDisplay = waits
        }
    }

    func setCursor(_ cursor: CursorShape?) {
        update { self.cursor = cursor }
    }

    func setCursorPosition(_ position: CGPoint, visible: Bool, redraw: Bool = true) {
        lock.lock()
        let visibilityChanged = cursorVisible != visible
        cursorPosition = position
        cursorVisible = visible
        guard redraw || visibilityChanged else {
            lock.unlock()
            return
        }
        dirty = true
        let handler = wakeHandler
        lock.unlock()
        handler?()
    }

    func consume(through time: CFTimeInterval, now: CFTimeInterval = CACurrentMediaTime()) -> Snapshot? {
        lock.lock()
        let count: Int
        if hasUnrenderedVideoFrame {
            count = max(scheduled.count - presentationProfile.maxScheduled, 0)
        } else {
            count = dueCount(upTo: time, now: now)
        }
        if count > 0 {
            promoteAndUnlock(count)
            lock.lock()
        }
        defer { lock.unlock() }
        consumedThrough = max(consumedThrough, time)
        guard dirty else { return nil }
        dirty = false
        hasUnrenderedVideoFrame = false
        return snapshotLocked()
    }

    func consumeOverlayOnly() -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard dirty, !hasUnrenderedVideoFrame else { return nil }
        dirty = false
        return snapshotLocked()
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshotLocked()
    }

    func makeThumbnail() -> Data? {
        lock.lock()
        let snapshot = shownLocked().picture == .none ? nil : snapshotLocked()
        lock.unlock()
        guard let snapshot else { return nil }
        return withExtendedLifetime(snapshot.framebuffer) {
            if let pixelBuffer = snapshot.pixelBuffer {
                return PixelBufferImage.makeThumbnail(pixelBuffer)
            }
            return PixelBufferImage.makeThumbnail(
                strips: snapshot.strips, stripHeight: snapshot.stripHeight, canvasHeight: snapshot.canvasHeight)
        }
    }

    private var hasPicture: Bool {
        guard !waitsForDisplay else { return false }
        return isVideo
            ? !holdsVideo && (videoFrame != nil || !strips.isEmpty) : framebufferHasPicture
    }

    private func hold(_ change: PictureChange) {
        guard hasPicture else { return }
        held = Held(
            pixelBuffer: isVideo ? videoFrame : presented?.pixelBuffer, framebuffer: isVideo ? nil : presented, strips: isVideo ? strips : [],
            canvasHeight: canvasHeight, width: width, height: height, change: change)
    }

    private func shownLocked() -> Shown {
        if hasPicture {
            Shown(picture: .current, width: width, height: height)
        } else if let held {
            Shown(picture: .previous(held.change), width: held.width, height: held.height)
        } else {
            Shown(picture: .none, width: width, height: height)
        }
    }

    private static func stripHeight(_ strips: [CVPixelBuffer?]) -> Int {
        strips.first.flatMap { $0 }.map(CVPixelBufferGetHeight) ?? 0
    }

    private func snapshotLocked() -> Snapshot {
        let hasPicture = hasPicture
        if !hasPicture, let held {
            return Snapshot(
                pixelBuffer: held.pixelBuffer,
                framebuffer: held.framebuffer,
                strips: held.strips,
                stripHeight: Self.stripHeight(held.strips),
                canvasHeight: held.canvasHeight,
                width: held.width, height: held.height, cursor: cursor, cursorPosition: cursorPosition,
                cursorVisible: cursorVisible, pictureGeneration: nil, presentationEpoch: presentationEpoch
            )
        }
        guard hasPicture else {
            return Snapshot(
                width: width, height: height, cursor: cursor, cursorPosition: cursorPosition, cursorVisible: cursorVisible,
                pictureGeneration: nil, presentationEpoch: presentationEpoch
            )
        }
        let stripHeight = Self.stripHeight(strips)
        return Snapshot(
            pixelBuffer: isVideo ? videoFrame : presented?.pixelBuffer,
            framebuffer: isVideo ? nil : presented,
            strips: isVideo ? strips : [],
            stripHeight: stripHeight,
            canvasHeight: canvasHeight,
            width: width, height: height, cursor: cursor, cursorPosition: cursorPosition,
            cursorVisible: cursorVisible, pictureGeneration: pictureGeneration,
            presentationEpoch: presentationEpoch
        )
    }

    private func update(_ body: () -> Void) {
        lock.lock()
        body()
        finishUpdateAndUnlock()
    }

    private func finishUpdateAndUnlock() {
        let newShown = shownLocked()
        if newShown.picture == .current {
            held = nil
        }
        let wasDirty = dirty
        dirty = true
        let handler = wakeHandler
        let shownChanged = newShown != shown
        shown = newShown
        let shownHandler = self.shownHandler
        lock.unlock()
        if !wasDirty {
            handler?()
        }
        if shownChanged {
            shownHandler?()
        }
    }
}
