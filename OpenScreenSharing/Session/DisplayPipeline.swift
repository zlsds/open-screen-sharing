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
    struct Snapshot: @unchecked Sendable {
        var pixelBuffer: CVPixelBuffer?
        var framebuffer: Framebuffer?
        var strips: [CVPixelBuffer] = []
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

    nonisolated struct RealFrameGeneration: Equatable, Sendable {
        let sessionGeneration: UInt64
        let frameGeneration: UInt64
    }

    enum RenderPollResult {
        case consume(Snapshot)
        case renderCurrent
        case scheduleTimer(nextDue: CFTimeInterval?)
        case waitNextVSync
        case idle
    }

    private struct Held {
        var pixelBuffer: CVPixelBuffer?
        var framebuffer: Framebuffer?
        var strips: [CVPixelBuffer]
        var canvasHeight: Int
        var width: Int
        var height: Int
        var change: PictureChange
    }

    private struct PromotionEffects {
        var wake: (@Sendable () -> Void)?
        var shown: (@Sendable () -> Void)?
        var framePresented: (@Sendable () -> Void)?
        var epoch = 0
        var firstPicture = 0
        var firstReady: (@Sendable (_ picture: Int) -> Void)?
        var restReady: [@Sendable (_ picture: Int) -> Void] = []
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
        var maxJitterBuffer: TimeInterval
        var maxFrameHold: TimeInterval
        var interactiveMaxJitterHold: TimeInterval
        var maxLateSkip: TimeInterval
        var maxScheduled: Int
        var jitterQuantile: Double
        var decaySlewRate: Double
        var jitterWindow: CFTimeInterval
        var idleResetInterval: CFTimeInterval

        static let localNetwork = PresentationProfile(
            maxJitterBuffer: 0.055,
            maxFrameHold: 0.075,
            interactiveMaxJitterHold: 0.014,
            maxLateSkip: 0.050,
            maxScheduled: 8,
            jitterQuantile: 0.90,
            decaySlewRate: 0.25,
            jitterWindow: 2.0,
            idleResetInterval: 2.5
        )

        static let lowLatency = PresentationProfile(
            maxJitterBuffer: 0.032,
            maxFrameHold: 0.045,
            interactiveMaxJitterHold: 0.014,
            maxLateSkip: 0.040,
            maxScheduled: 8,
            jitterQuantile: 0.98,
            decaySlewRate: 0.08,
            jitterWindow: 2.0,
            idleResetInterval: 2.5
        )

        static let internet = PresentationProfile(
            maxJitterBuffer: 0.110,
            maxFrameHold: 0.130,
            interactiveMaxJitterHold: 0.035,
            maxLateSkip: 0.085,
            maxScheduled: 10,
            jitterQuantile: 0.98,
            decaySlewRate: 0.05,
            jitterWindow: 3.5,
            idleResetInterval: 6.0
        )
    }

    private static let baselineWindow: CFTimeInterval = 1.5
    private static let baselineQuantile = 0.1
    private static let baselineDownwardSlewRate = 0.12
    private static let maxBaselineDownwardStep: TimeInterval = 0.004
    private static let baselineUpwardSlewRate = 0.45
    private static let maxBaselineUpwardStep: TimeInterval = 0.015
    private static let presentationAllowance: TimeInterval = 0.0005
    private static let interactiveInputWindow: CFTimeInterval = 0.75
    private static let interactiveRampDownMaxStep: TimeInterval = 0.006
    private static let interactiveRampUpMaxStep: TimeInterval = 0.004
    private static let attackSlewRate = 0.38
    private static let maxAttackStep: TimeInterval = 0.010
    private static let maxDecayStep: TimeInterval = 0.006
    private static let minWarmupSamples = 6
    private static let maxPresentationSkew: TimeInterval = 0.5
    private static let jitterRingCapacity = 240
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
    private var strips: [CVPixelBuffer] = []
    private var canvasHeight = 0
    private var isVideo = false
    private var width = 0
    private var height = 0
    private var cursor: CursorShape?
    private var cursorPosition = CGPoint.zero
    private var cursorVisible = true
    private var pictureGeneration = 0
    private var presentationEpoch = 0
    private var lastPromotedFormatGeneration: UInt64?
    private let atomicPresentationEpoch = ManagedAtomic<Int>(0)
    private var sessionGeneration: UInt64 = 0
    private var realFrameGeneration: UInt64 = 0
    private var framebufferAcquisitionGeneration: UInt64 = 0
    private var armedFrameNotification: RealFrameGeneration?
    private var framePresentedHandler: (@Sendable (_ sessionGeneration: UInt64, _ frameGeneration: UInt64) -> Void)?
    private var dirty = false
    private var hasUnrenderedVideoFrame = false
    private var unrenderedPictureGeneration: Int?
    private var wakeHandler: (@Sendable () -> Void)?
    private var shown = Shown()
    private var shownHandler: (@Sendable () -> Void)?
    private var schedulesPresentation = false
    private var presentationProfile = PresentationProfile.localNetwork
    private var scheduled: [Scheduled] = []
    private var consumedThrough: CFTimeInterval = 0
    private var presentationLatency: TimeInterval?
    private var appliedInteractiveHold: TimeInterval?
    private var baselineOffset: TimeInterval?
    private var initialBaselineOffset: TimeInterval?
    private var lastPresentationUpdate: CFTimeInterval = 0
    private var latencySamples: [TimeInterval] = []
    private var latencyWindowSince: CFTimeInterval = 0
    private var jitterRing = [TimeInterval](repeating: 0, count: DisplayPipeline.jitterRingCapacity)
    private var jitterRingTimes = [CFTimeInterval](repeating: 0, count: DisplayPipeline.jitterRingCapacity)
    private var jitterSorted = [TimeInterval](repeating: 0, count: DisplayPipeline.jitterRingCapacity)
    private var jitterRingTail = 0
    private var jitterRingCount = 0
    private var jitterSamplesSinceQuantile = 0
    private var cachedJitterQuantile: TimeInterval = 0
    private let jitterHoldMicroseconds = ManagedAtomic<Int>(0)
    private let drawableWaitMicroseconds = ManagedAtomic<Int>(0)
    private let lastPixelFormatFourCC = ManagedAtomic<UInt32>(0)
    private let droppedFrames = ManagedAtomic<Int>(0)
    private let lastUserInputBits = ManagedAtomic<UInt64>(0)
    private let lastInteractiveInputBits = ManagedAtomic<UInt64>(0)
    private let lastScrollActivityBits = ManagedAtomic<UInt64>(0)
    private let scrollGlideUntilBits = ManagedAtomic<UInt64>(0)

    func noteUserInput() {
        lastUserInputBits.store(CACurrentMediaTime().bitPattern, ordering: .relaxed)
        scrollGlideUntilBits.store(0, ordering: .relaxed)
    }

    func notePointerHover() {
        // Pure hover movement does not cancel scroll glide protection or collapse currentScrollBlend().
    }

    func noteInteractiveInput() {
        let now = CACurrentMediaTime().bitPattern
        lastInteractiveInputBits.store(now, ordering: .relaxed)
        lastUserInputBits.store(now, ordering: .relaxed)
        scrollGlideUntilBits.store(0, ordering: .relaxed)
    }

    func noteKeyboardInput() {
        noteInteractiveInput()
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

    var jitterHoldMilliseconds: Double {
        Double(jitterHoldMicroseconds.load(ordering: .relaxed)) / 1000.0
    }

    var presentationSample: (baselineDriftMs: Double, jitterMs: Double, depth: Int)? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        guard let baselineOffset, let initialBaselineOffset else { return nil }
        return ((baselineOffset - initialBaselineOffset) * 1000, cachedJitterQuantile * 1000, scheduled.count)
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

    var currentRealFrameGeneration: RealFrameGeneration {
        lock.lock()
        defer { lock.unlock() }
        return RealFrameGeneration(sessionGeneration: sessionGeneration, frameGeneration: realFrameGeneration)
    }

    var currentFramebufferAcquisitionGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return framebufferAcquisitionGeneration
    }

    var isHoldingVideo: Bool {
        lock.lock()
        defer { lock.unlock() }
        return holdsVideo
    }

    func setFramePresentedHandler(_ handler: (@Sendable (_ sessionGeneration: UInt64, _ frameGeneration: UInt64) -> Void)?) {
        lock.lock()
        framePresentedHandler = handler
        lock.unlock()
    }

    func armNextRealFrameNotification(after baseline: RealFrameGeneration) {
        lock.lock()
        armedFrameNotification = baseline
        if sessionGeneration == baseline.sessionGeneration,
           realFrameGeneration > baseline.frameGeneration,
           shown.picture == .current
        {
            armedFrameNotification = nil
            let handler = framePresentedHandler
            let sg = sessionGeneration
            let fg = realFrameGeneration
            lock.unlock()
            handler?(sg, fg)
            return
        }
        lock.unlock()
    }

    func disarmRealFrameNotification() {
        lock.lock()
        armedFrameNotification = nil
        lock.unlock()
    }

    var isRealFrameNotificationArmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return armedFrameNotification != nil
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

    @discardableResult
    func advanceSessionGeneration() -> UInt64 {
        lock.lock()
        sessionGeneration &+= 1
        framebufferAcquisitionGeneration = 0
        armedFrameNotification = nil
        let next = sessionGeneration
        lock.unlock()
        return next
    }

    func isCurrentPresentation(epoch: Int) -> Bool {
        atomicPresentationEpoch.load(ordering: .acquiring) == epoch
    }

    private func bumpPresentationEpochLocked() {
        presentationEpoch &+= 1
        atomicPresentationEpoch.store(presentationEpoch, ordering: .releasing)
    }

    func holdPicture() {
        update {
            armedFrameNotification = nil
            bumpPresentationEpochLocked()
            lastPromotedFormatGeneration = nil
            resetPresentation()
            hold(.reconnection)
            framebufferUpdated = false
            framebufferHasPicture = false
            framebufferAcquisitionGeneration = 0
            videoFrame = nil
            strips = []
        }
    }

    func attachFramebuffer(_ framebuffer: Framebuffer, generation: UInt64? = nil) {
        copyLock.lock()
        lock.lock()
        if let generation, generation != sessionGeneration {
            lock.unlock()
            copyLock.unlock()
            return
        }
        copies.removeAll()
        bumpPresentationEpochLocked()
        lastPromotedFormatGeneration = nil
        resetPresentation()
        hold(.resize)
        self.framebuffer = framebuffer
        presented = nil
        framebufferUpdated = false
        framebufferHasPicture = false
        framebufferAcquisitionGeneration = 0
        isVideo = false
        videoFrame = nil
        strips = []
        width = framebuffer.width
        height = framebuffer.height
        let callbacks = finishUpdateLocked()
        lock.unlock()
        copyLock.unlock()
        callbacks.wake?()
        callbacks.shown?()
    }

    func beginVideo(generation: UInt64? = nil) {
        copyLock.lock()
        lock.lock()
        if let generation, generation != sessionGeneration {
            lock.unlock()
            copyLock.unlock()
            return
        }
        copies.removeAll()
        bumpPresentationEpochLocked()
        lastPromotedFormatGeneration = nil
        resetPresentation()
        lastPixelFormatFourCC.store(0, ordering: .relaxed)
        droppedFrames.store(0, ordering: .relaxed)
        hold(.videoStart)
        presented = nil
        framebufferAcquisitionGeneration = 0
        isVideo = true
        videoFrame = nil
        strips = []
        let callbacks = finishUpdateLocked()
        lock.unlock()
        copyLock.unlock()
        callbacks.wake?()
        callbacks.shown?()
    }

    func endVideo(generation: UInt64? = nil) {
        lock.lock()
        if let generation, generation != sessionGeneration {
            lock.unlock()
            return
        }
        bumpPresentationEpochLocked()
        lastPromotedFormatGeneration = nil
        resetPresentation()
        lastPixelFormatFourCC.store(0, ordering: .relaxed)
        droppedFrames.store(0, ordering: .relaxed)
        hold(.reconnection)
        isVideo = false
        videoFrame = nil
        strips = []
        framebufferUpdated = false
        framebufferHasPicture = false
        framebufferAcquisitionGeneration = 0
        if let framebuffer {
            width = framebuffer.width
            height = framebuffer.height
        }
        let callbacks = finishUpdateLocked()
        lock.unlock()
        callbacks.wake?()
        callbacks.shown?()
    }

    func restartVideo(generation: UInt64? = nil) {
        lock.lock()
        if let generation, generation != sessionGeneration {
            lock.unlock()
            return
        }
        resetPresentation()
        lock.unlock()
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

    private func hasDueFrameLocked(through time: CFTimeInterval) -> Bool {
        dirty
            || (scheduled.first.map { $0.due <= time } ?? false)
            || scheduled.count > presentationProfile.maxScheduled
    }

    func hasDueFrame(through time: CFTimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasDueFrameLocked(through: time)
    }

    func nextDueTime() -> CFTimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        if dirty {
            return CACurrentMediaTime()
        }
        return scheduled.first?.due
    }

    private static func resolvedProfile(quality: NetworkQuality, lowLatency: Bool) -> PresentationProfile {
        if quality == .internet {
            return .internet
        }
        return lowLatency ? .lowLatency : .localNetwork
    }

    func setSchedulesPresentation(_ schedules: Bool, quality: NetworkQuality = .localNetwork, lowLatency: Bool = false) {
        lock.lock()
        schedulesPresentation = schedules
        presentationProfile = Self.resolvedProfile(quality: quality, lowLatency: lowLatency)
        resetPresentation()
        lock.unlock()
    }

    func updatePresentationProfile(quality: NetworkQuality, lowLatency: Bool) {
        lock.lock()
        presentationProfile = Self.resolvedProfile(quality: quality, lowLatency: lowLatency)
        if schedulesPresentation {
            let cap = presentationProfile.maxJitterBuffer
            if jitterRingCount > 0 {
                for index in 0..<jitterRingCount {
                    let ringIdx = (jitterRingTail + index) % Self.jitterRingCapacity
                    if jitterRing[ringIdx] > cap {
                        jitterRing[ringIdx] = cap
                    }
                    if jitterSorted[index] > cap {
                        jitterSorted[index] = cap
                    }
                }
            }
            if cachedJitterQuantile > cap {
                cachedJitterQuantile = cap
            }
            if jitterRingCount >= Self.minWarmupSamples {
                recomputeJitterQuantile()
            }
        }
        lock.unlock()
    }

    func setVideoFrame(_ frame: DecodedVideoFrame, generation: UInt64? = nil, ready: @escaping @Sendable (_ picture: Int) -> Void) {
        lock.lock()
        guard isVideo, generation == nil || generation == sessionGeneration, !holdsVideo else {
            lock.unlock()
            return
        }
        if let buffer = frame.pixelBuffer ?? frame.strips.first {
            lastPixelFormatFourCC.store(CVPixelBufferGetPixelFormatType(buffer), ordering: .relaxed)
        }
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
            let effects = promoteLocked(count, notifyWake: true)
            lock.unlock()
            firePromotionEffects(effects)
        } else {
            let handler = (wasEmpty && !dirty) ? wakeHandler : nil
            lock.unlock()
            handler?()
        }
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
        guard now.isFinite else { return CACurrentMediaTime() }
        guard capture.isFinite else { return now }
        let offset = now - capture
        guard offset.isFinite else { return now }
        if let latency = presentationLatency, abs(offset - latency) <= Self.maxPresentationSkew {
            var base = baselineOffset ?? offset
            var downwardTarget: TimeInterval? = offset < base ? offset : nil
            if now < latencyWindowSince {
                latencyWindowSince = now
                latencySamples.removeAll(keepingCapacity: true)
            }
            if latencySamples.capacity < 256 {
                latencySamples.reserveCapacity(256)
            }
            latencySamples.append(offset)
            let hasEnoughSamples = latencySamples.count >= Self.minWarmupSamples
            let windowEnded = now - latencyWindowSince >= Self.baselineWindow
            var baseShifted = false
            if windowEnded && hasEnoughSamples {
                let k = Int(Double(latencySamples.count - 1) * Self.baselineQuantile)
                let previousBase = base
                let sampledBase = Self.quickselect(&latencySamples, k: k)
                if sampledBase > previousBase {
                    let shift = min((sampledBase - previousBase) * Self.baselineUpwardSlewRate, Self.maxBaselineUpwardStep)
                    base = previousBase + shift
                    baselineOffset = base
                    for index in 0..<jitterRingCount {
                        let ringIdx = (jitterRingTail + index) % Self.jitterRingCapacity
                        jitterRing[ringIdx] = max(jitterRing[ringIdx] - shift, 0)
                        jitterSorted[index] = max(jitterSorted[index] - shift, 0)
                    }
                    baseShifted = true
                } else if sampledBase < previousBase {
                    downwardTarget = downwardTarget.map { min($0, sampledBase) } ?? sampledBase
                }
                latencySamples.removeAll(keepingCapacity: true)
                latencyWindowSince = now
            }
            if !baseShifted, let targetBase = downwardTarget, targetBase < base {
                let drop = min((base - targetBase) * Self.baselineDownwardSlewRate, Self.maxBaselineDownwardStep)
                base -= drop
                baselineOffset = base
            }

            let elapsed = max(now - lastPresentationUpdate, 0)
            let idleReset = elapsed >= presentationProfile.idleResetInterval
            if idleReset {
                jitterRingTail = 0
                jitterRingCount = 0
                jitterSamplesSinceQuantile = 0
                cachedJitterQuantile *= 0.5
            }

            let excess = min(max(offset - base, 0), presentationProfile.maxJitterBuffer)
            let evictedAny = insertJitterSample(excess, at: now)
            let windowReset = idleReset || (evictedAny && jitterRingCount == 1)
            jitterSamplesSinceQuantile += 1
            if windowReset || evictedAny || baseShifted || jitterRingCount <= Self.minWarmupSamples || jitterSamplesSinceQuantile >= Self.jitterQuantileStride {
                recomputeJitterQuantile(allowDropBelowWarmup: windowReset || evictedAny || baseShifted)
            }

            let target = base + cachedJitterQuantile + Self.presentationAllowance
            if windowReset {
                presentationLatency = target
                appliedInteractiveHold = nil
            } else if elapsed > 0 {
                let delta = target - latency
                let maxStep = delta >= 0
                    ? min(elapsed * Self.attackSlewRate, Self.maxAttackStep)
                    : min(elapsed * presentationProfile.decaySlewRate, Self.maxDecayStep)
                presentationLatency = latency + min(max(delta, -maxStep), maxStep)
            }
            lastPresentationUpdate = now
        } else {
            presentationLatency = offset + Self.presentationAllowance
            appliedInteractiveHold = nil
            baselineOffset = offset
            initialBaselineOffset = offset
            lastPresentationUpdate = now
            latencySamples.removeAll(keepingCapacity: true)
            latencyWindowSince = now
            jitterRingTail = 0
            jitterRingCount = 0
            jitterSamplesSinceQuantile = 0
            cachedJitterQuantile = 0
        }
        let base = baselineOffset ?? offset
        let learnedLatency = presentationLatency ?? offset
        let learnedHold = max(learnedLatency - base, 0)
        let lastInteractiveInput = Double(bitPattern: lastInteractiveInputBits.load(ordering: .relaxed))
        let recentInteractiveInput =
            lastInteractiveInput > 0 && now >= lastInteractiveInput && (now - lastInteractiveInput) < Self.interactiveInputWindow
        let smoothPursuit = currentScrollBlend(at: now) > 0.5
        let interactiveCapActive = recentInteractiveInput || smoothPursuit
        let interactiveTarget = min(learnedHold, presentationProfile.interactiveMaxJitterHold)
        let targetHold = interactiveCapActive ? interactiveTarget : learnedHold
        let appliedHold: TimeInterval
        let effectiveLatency: TimeInterval
        let maxFrameHold: TimeInterval
        if interactiveCapActive || appliedInteractiveHold != nil {
            let previousHold = appliedInteractiveHold ?? learnedHold
            let holdDelta = targetHold - previousHold
            if holdDelta < 0 {
                appliedHold = max(previousHold + max(holdDelta, -Self.interactiveRampDownMaxStep), 0)
            } else {
                appliedHold = previousHold + min(holdDelta, Self.interactiveRampUpMaxStep)
            }
            if !interactiveCapActive && abs(appliedHold - learnedHold) <= 0.0005 {
                appliedInteractiveHold = nil
                effectiveLatency = learnedLatency
                maxFrameHold = presentationProfile.maxFrameHold
            } else {
                appliedInteractiveHold = appliedHold
                effectiveLatency = base + appliedHold
                maxFrameHold = min(presentationProfile.maxFrameHold, max(appliedHold, presentationProfile.interactiveMaxJitterHold))
            }
        } else {
            appliedHold = learnedHold
            effectiveLatency = learnedLatency
            maxFrameHold = presentationProfile.maxFrameHold
        }
        if appliedHold.isFinite {
            let clampedMicros = min(appliedHold, 60.0) * 1_000_000
            jitterHoldMicroseconds.store(Int(clampedMicros.rounded()), ordering: .relaxed)
        }
        let scheduledDue = capture + effectiveLatency
        guard scheduledDue.isFinite else { return now }
        return min(scheduledDue, now + maxFrameHold)
    }

    private static func quickselect(_ array: inout [TimeInterval], k: Int) -> TimeInterval {
        var lo = 0
        var hi = array.count - 1
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if array[mid] < array[lo] { array.swapAt(lo, mid) }
            if array[hi] < array[lo] { array.swapAt(lo, hi) }
            if array[hi] < array[mid] { array.swapAt(mid, hi) }
            let pivot = array[mid]
            var lt = lo
            var i = lo
            var gt = hi
            while i <= gt {
                let value = array[i]
                if value < pivot {
                    array.swapAt(lt, i)
                    lt += 1
                    i += 1
                } else if value > pivot {
                    array.swapAt(i, gt)
                    gt -= 1
                } else {
                    i += 1
                }
            }
            if k < lt {
                hi = lt - 1
            } else if k > gt {
                lo = gt + 1
            } else {
                return pivot
            }
        }
        return array[lo]
    }

    private func lowerBoundInJitterSorted(_ value: TimeInterval, lo start: Int, hi end: Int) -> Int {
        var lo = start
        var hi = end
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if jitterSorted[mid] < value {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func removeJitterSortedValue(_ value: TimeInterval, count: Int) {
        let idx = min(lowerBoundInJitterSorted(value, lo: 0, hi: count), count - 1)
        if idx + 1 < count {
            for i in idx..<(count - 1) {
                jitterSorted[i] = jitterSorted[i + 1]
            }
        }
    }

    @discardableResult
    private func evictExpiredJitterSamples(now: CFTimeInterval) -> Bool {
        let cutoff = now - presentationProfile.jitterWindow
        var evictedAny = false
        while jitterRingCount > 0 {
            let sampleTime = jitterRingTimes[jitterRingTail]
            guard sampleTime < cutoff || sampleTime > now else { break }
            let evicted = jitterRing[jitterRingTail]
            jitterRingTail = (jitterRingTail + 1) % Self.jitterRingCapacity
            removeJitterSortedValue(evicted, count: jitterRingCount)
            jitterRingCount -= 1
            evictedAny = true
        }
        if jitterRingCount == 0 {
            jitterRingTail = 0
        }
        return evictedAny
    }

    @discardableResult
    private func insertJitterSample(_ excess: TimeInterval, at now: CFTimeInterval) -> Bool {
        let evictedAny = evictExpiredJitterSamples(now: now)
        if jitterRingCount < Self.jitterRingCapacity {
            let writeIdx = (jitterRingTail + jitterRingCount) % Self.jitterRingCapacity
            jitterRing[writeIdx] = excess
            jitterRingTimes[writeIdx] = now
            let count = jitterRingCount
            let ins = lowerBoundInJitterSorted(excess, lo: 0, hi: count)
            if ins < count {
                for i in stride(from: count, to: ins, by: -1) {
                    jitterSorted[i] = jitterSorted[i - 1]
                }
            }
            jitterSorted[ins] = excess
            jitterRingCount = count + 1
            return evictedAny
        }

        let evicted = jitterRing[jitterRingTail]
        jitterRing[jitterRingTail] = excess
        jitterRingTimes[jitterRingTail] = now
        jitterRingTail = (jitterRingTail + 1) % Self.jitterRingCapacity
        guard evicted != excess else { return evictedAny }

        let count = jitterRingCount
        let oldIdx = min(lowerBoundInJitterSorted(evicted, lo: 0, hi: count), count - 1)
        if excess > evicted {
            let pos = lowerBoundInJitterSorted(excess, lo: oldIdx + 1, hi: count)
            let target = pos - 1
            if target > oldIdx {
                for i in oldIdx..<target {
                    jitterSorted[i] = jitterSorted[i + 1]
                }
            }
            jitterSorted[target] = excess
        } else {
            let target = lowerBoundInJitterSorted(excess, lo: 0, hi: oldIdx)
            if target < oldIdx {
                for i in stride(from: oldIdx, to: target, by: -1) {
                    jitterSorted[i] = jitterSorted[i - 1]
                }
            }
            jitterSorted[target] = excess
        }
        return evictedAny
    }

    private func recomputeJitterQuantile(allowDropBelowWarmup: Bool = false) {
        let count = jitterRingCount
        guard count > 0 else {
            cachedJitterQuantile = 0
            jitterSamplesSinceQuantile = 0
            return
        }
        let index = Int(Double(count - 1) * presentationProfile.jitterQuantile)
        let computed = jitterSorted[index]
        cachedJitterQuantile = (!allowDropBelowWarmup && count < Self.minWarmupSamples)
            ? max(cachedJitterQuantile, computed)
            : computed
        jitterSamplesSinceQuantile = 0
    }

    private func resetPresentation() {
        scheduled.removeAll(keepingCapacity: true)
        hasUnrenderedVideoFrame = false
        unrenderedPictureGeneration = nil
        consumedThrough = 0
        presentationLatency = nil
        appliedInteractiveHold = nil
        baselineOffset = nil
        initialBaselineOffset = nil
        lastPresentationUpdate = 0
        latencySamples.removeAll(keepingCapacity: true)
        latencyWindowSince = 0
        jitterRingTail = 0
        jitterRingCount = 0
        jitterSamplesSinceQuantile = 0
        cachedJitterQuantile = 0
        jitterHoldMicroseconds.store(0, ordering: .relaxed)
        lastUserInputBits.store(0, ordering: .relaxed)
        lastInteractiveInputBits.store(0, ordering: .relaxed)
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
        let lateThreshold = min(
            max(presentationProfile.maxLateSkip, cachedJitterQuantile + 0.010),
            presentationProfile.maxFrameHold
        )
        var due = 0
        var stale = 0
        for item in scheduled {
            guard item.due <= time else { break }
            due += 1
            if now - item.due > lateThreshold {
                stale += 1
            }
        }
        let lateDrop: Int
        if due >= 2 {
            if scheduled.count >= presentationProfile.maxScheduled {
                lateDrop = due
            } else if stale > 0 {
                lateDrop = min(stale + 1, due)
            } else {
                lateDrop = 1
            }
        } else {
            lateDrop = min(1, due)
        }
        return max(lateDrop, overflow)
    }

    private func promoteLocked(_ count: Int, notifyWake: Bool) -> PromotionEffects {
        let presentationGated = waitsForDisplay || holdsVideo
        let overwritten = (!presentationGated && unrenderedPictureGeneration != nil) ? 1 : 0
        let skipped = max(count - 1, 0) + overwritten
        if skipped > 0 {
            droppedFrames.wrappingIncrement(by: skipped, ordering: .relaxed)
        }
        hasUnrenderedVideoFrame = !presentationGated
        let firstReady = scheduled[0].ready
        let restReady: [@Sendable (_ picture: Int) -> Void] = count > 1 ? scheduled[1..<count].map(\.ready) : []
        let firstPicture = pictureGeneration &+ 1
        let frame = scheduled[count - 1].frame
        if let previousGeneration = lastPromotedFormatGeneration, previousGeneration != frame.formatGeneration {
            bumpPresentationEpochLocked()
        }
        lastPromotedFormatGeneration = frame.formatGeneration
        let epoch = presentationEpoch
        scheduled.removeFirst(count)
        pictureGeneration &+= count
        unrenderedPictureGeneration = presentationGated ? nil : pictureGeneration
        realFrameGeneration &+= 1
        videoFrame = frame.pixelBuffer
        strips = frame.strips
        canvasHeight = frame.canvasHeight
        let callbacks = finishUpdateLocked(notifyWake: notifyWake, frameAdvanced: true)
        return PromotionEffects(
            wake: callbacks.wake,
            shown: callbacks.shown,
            framePresented: callbacks.framePresented,
            epoch: epoch,
            firstPicture: firstPicture,
            firstReady: firstReady,
            restReady: restReady
        )
    }

    func noteFrameCommitted(generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        if unrenderedPictureGeneration.map({ generation >= $0 }) ?? false {
            unrenderedPictureGeneration = nil
        }
    }

    private func firePromotionEffects(_ effects: PromotionEffects) {
        effects.wake?()
        effects.shown?()
        effects.framePresented?()
        guard let firstReady = effects.firstReady, isCurrentPresentation(epoch: effects.epoch) else { return }
        firstReady(effects.firstPicture)
        for (offset, ready) in effects.restReady.enumerated() {
            guard isCurrentPresentation(epoch: effects.epoch) else { break }
            ready(effects.firstPicture &+ (offset + 1))
        }
    }

    func updateFramebuffer(_ dirty: CGRect, generation: UInt64? = nil) throws -> Int? {
        try updateFramebuffer(generation: generation) { $0.formUnion(dirty) }
    }

    func updateFramebuffer(_ dirtyRects: [CGRect], generation: UInt64? = nil) throws -> Int? {
        try updateFramebuffer(generation: generation) { $0.formUnion(dirtyRects) }
    }

    private func updateFramebuffer(generation: UInt64? = nil, _ markDirty: (inout DirtyRegion) -> Void) throws -> Int? {
        copyLock.lock()
        var callbacks: (wake: (@Sendable () -> Void)?, shown: (@Sendable () -> Void)?, framePresented: (@Sendable () -> Void)?) = (nil, nil, nil)
        let taken: Int?
        do {
            defer { copyLock.unlock() }
            lock.lock()
            if let generation, generation != sessionGeneration {
                lock.unlock()
                return nil
            }
            let framebuffer = isVideo ? nil : framebuffer
            lock.unlock()
            for index in copies.indices {
                markDirty(&copies[index].stale)
            }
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
            try copies[target].stale.copy(into: picture, from: framebuffer)
            copies[target].stale.removeAll(keepingCapacity: true)
            var result: Int?
            lock.lock()
            if generation == nil || generation == sessionGeneration {
                presented = picture
                if !isVideo {
                    framebufferUpdated = true
                    framebufferAcquisitionGeneration &+= 1
                    if framebufferHasPicture || !expectsVideo {
                        pictureGeneration &+= 1
                        result = pictureGeneration
                        framebufferHasPicture = true
                    }
                }
                if result != nil {
                    realFrameGeneration &+= 1
                }
                callbacks = finishUpdateLocked(frameAdvanced: result != nil)
            }
            lock.unlock()
            var spares = 0
            for index in copies.indices.reversed() where isKnownUniquelyReferenced(&copies[index].framebuffer) {
                spares += 1
                if spares > 2 {
                    copies.remove(at: index)
                }
            }
            taken = result
        }
        callbacks.wake?()
        callbacks.shown?()
        callbacks.framePresented?()
        return taken
    }

    func setExpectsVideo(_ expects: Bool) {
        lock.lock()
        expectsVideo = expects
        if !expects && !isVideo && framebufferUpdated && !framebufferHasPicture {
            pictureGeneration &+= 1
            framebufferHasPicture = true
        }
        let callbacks = finishUpdateLocked(frameAdvanced: false)
        lock.unlock()
        callbacks.wake?()
        callbacks.shown?()
        callbacks.framePresented?()
    }

    func setHoldsVideo(_ holds: Bool) {
        update {
            holdsVideo = holds
            if holds {
                unrenderedPictureGeneration = nil
                hasUnrenderedVideoFrame = false
                scheduled.removeAll(keepingCapacity: true)
            }
        }
    }

    func setWaitsForDisplay(_ waits: Bool) {
        update {
            if waits {
                hold(.resize)
                unrenderedPictureGeneration = nil
                hasUnrenderedVideoFrame = false
            }
            waitsForDisplay = waits
        }
    }

    func setCursor(_ cursor: CursorShape?, generation: UInt64? = nil) {
        lock.lock()
        if let generation, generation != sessionGeneration {
            lock.unlock()
            return
        }
        self.cursor = cursor
        let callbacks = finishUpdateLocked()
        lock.unlock()
        callbacks.wake?()
        callbacks.shown?()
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

    private func consumeLocked(through time: CFTimeInterval, now: CFTimeInterval) -> (snapshot: Snapshot?, effects: PromotionEffects?) {
        let count: Int
        if hasUnrenderedVideoFrame {
            count = max(scheduled.count - presentationProfile.maxScheduled, 0)
        } else {
            count = dueCount(upTo: time, now: now)
        }
        var effects: PromotionEffects?
        if count > 0 {
            effects = promoteLocked(count, notifyWake: false)
        }
        consumedThrough = max(consumedThrough, time)
        guard dirty else { return (nil, effects) }
        dirty = false
        hasUnrenderedVideoFrame = false
        return (snapshotLocked(), effects)
    }

    func consume(through time: CFTimeInterval, now: CFTimeInterval = CACurrentMediaTime()) -> Snapshot? {
        lock.lock()
        let (snap, effects) = consumeLocked(through: time, now: now)
        lock.unlock()
        if let effects {
            firePromotionEffects(effects)
        }
        return snap
    }

    func pollForRender(
        timestamp: CFTimeInterval,
        target: CFTimeInterval,
        immediateCutoff: CFTimeInterval,
        highRefreshRate: Bool,
        needsRender: Bool,
        now: CFTimeInterval = CACurrentMediaTime()
    ) -> RenderPollResult {
        lock.lock()
        if isVideo && schedulesPresentation {
            if highRefreshRate {
                if hasDueFrameLocked(through: target) || needsRender {
                    let (snap, effects) = consumeLocked(through: target, now: now)
                    lock.unlock()
                    if let effects {
                        firePromotionEffects(effects)
                    }
                    if let snap {
                        return .consume(snap)
                    }
                    return needsRender ? .renderCurrent : .idle
                }
                let pending = dirty || !scheduled.isEmpty
                lock.unlock()
                return pending ? .waitNextVSync : .idle
            }
            if hasDueFrameLocked(through: immediateCutoff) || needsRender {
                let (snap, effects) = consumeLocked(through: target, now: now)
                lock.unlock()
                if let effects {
                    firePromotionEffects(effects)
                }
                if let snap {
                    return .consume(snap)
                }
                return needsRender ? .renderCurrent : .idle
            }
            guard dirty || !scheduled.isEmpty else {
                lock.unlock()
                return .idle
            }
            let nextDue: CFTimeInterval? = dirty ? now : scheduled.first?.due
            lock.unlock()
            if let nextDue, nextDue > target {
                return .waitNextVSync
            }
            return .scheduleTimer(nextDue: nextDue)
        }
        let (snap, effects) = consumeLocked(through: timestamp, now: now)
        lock.unlock()
        if let effects {
            firePromotionEffects(effects)
        }
        if let snap {
            return .consume(snap)
        }
        return needsRender ? .renderCurrent : .idle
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

    private static func stripHeight(_ strips: [CVPixelBuffer]) -> Int {
        strips.first.map(CVPixelBufferGetHeight) ?? 0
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
        let callbacks = finishUpdateLocked()
        lock.unlock()
        callbacks.wake?()
        callbacks.shown?()
        callbacks.framePresented?()
    }

    private func finishUpdateLocked(notifyWake: Bool = true, frameAdvanced: Bool = false) -> (
        wake: (@Sendable () -> Void)?,
        shown: (@Sendable () -> Void)?,
        framePresented: (@Sendable () -> Void)?
    ) {
        let newShown = shownLocked()
        if newShown.picture == .current {
            held = nil
        }
        let wasDirty = dirty
        dirty = true
        let becameCurrent = newShown.picture == .current && shown.picture != .current
        let shownChanged = newShown != shown
        shown = newShown
        var framePresented: (@Sendable () -> Void)?
        if (frameAdvanced || becameCurrent) && newShown.picture == .current,
           let armed = armedFrameNotification,
           armed.sessionGeneration == sessionGeneration,
           realFrameGeneration > armed.frameGeneration
        {
            armedFrameNotification = nil
            if let handler = framePresentedHandler {
                let sg = sessionGeneration
                let fg = realFrameGeneration
                framePresented = { handler(sg, fg) }
            }
        }
        return (
            wake: (notifyWake && !wasDirty) ? wakeHandler : nil,
            shown: shownChanged ? shownHandler : nil,
            framePresented: framePresented
        )
    }
}
