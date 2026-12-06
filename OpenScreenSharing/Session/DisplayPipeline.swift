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
        var maxJitterBuffer: TimeInterval
        var maxFrameHold: TimeInterval
        var maxLateSkip: TimeInterval
        var maxScheduled: Int
        var jitterQuantile: Double
        var decaySlewRate: Double
        var idleResetInterval: CFTimeInterval

        static let localNetwork = PresentationProfile(
            maxJitterBuffer: 0.065,
            maxFrameHold: 0.085,
            maxLateSkip: 0.065,
            maxScheduled: 8,
            jitterQuantile: 0.94,
            decaySlewRate: 0.06,
            idleResetInterval: 4.0
        )

        static let internet = PresentationProfile(
            maxJitterBuffer: 0.110,
            maxFrameHold: 0.130,
            maxLateSkip: 0.085,
            maxScheduled: 10,
            jitterQuantile: 0.96,
            decaySlewRate: 0.05,
            idleResetInterval: 6.0
        )
    }

    private static let baselineWindow: CFTimeInterval = 1.0
    private static let baselineQuantile = 0.1
    private static let presentationAllowance: TimeInterval = 0.0005
    private static let attackSlewRate = 0.80
    private static let maxAttackStep: TimeInterval = 0.025
    private static let maxDecayStep: TimeInterval = 0.004
    private static let minWarmupSamples = 6
    private static let maxPresentationSkew: TimeInterval = 0.5
    private static let jitterRingCapacity = 120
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
    private var latencySamples: [TimeInterval] = []
    private var latencyWindowSince: CFTimeInterval = 0
    private var jitterRing = [TimeInterval](repeating: 0, count: DisplayPipeline.jitterRingCapacity)
    private var jitterScratch = [TimeInterval](repeating: 0, count: DisplayPipeline.jitterRingCapacity)
    private var jitterRingHead = 0
    private var jitterRingCount = 0
    private var jitterSamplesSinceQuantile = 0
    private var cachedJitterQuantile: TimeInterval = 0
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
        if let latency = presentationLatency, abs(offset - latency) <= Self.maxPresentationSkew {
            var base = baselineOffset ?? offset
            if offset < base {
                base += (offset - base) * 0.25
                baselineOffset = base
            }
            if latencySamples.capacity < 128 {
                latencySamples.reserveCapacity(128)
            }
            latencySamples.append(offset)
            let hasEnoughSamples = latencySamples.count >= Self.minWarmupSamples
            let windowEnded = now - latencyWindowSince >= Self.baselineWindow
            var baseShifted = false
            if windowEnded && hasEnoughSamples {
                latencySamples.sort()
                let lastIndex = Double(latencySamples.count - 1)
                let previousBase = base
                base = latencySamples[Int(lastIndex * Self.baselineQuantile)]
                baselineOffset = base
                if base > previousBase {
                    let shift = base - previousBase
                    for index in 0..<jitterRingCount {
                        jitterRing[index] = max(jitterRing[index] - shift, 0)
                    }
                    baseShifted = true
                }
                latencySamples.removeAll(keepingCapacity: true)
                latencyWindowSince = now
            }

            let elapsed = max(now - lastPresentationUpdate, 0)
            if elapsed >= presentationProfile.idleResetInterval {
                jitterRingHead = 0
                jitterRingCount = 0
                jitterSamplesSinceQuantile = 0
                cachedJitterQuantile = min(cachedJitterQuantile * 0.75, presentationProfile.maxJitterBuffer)
            }

            let excess = min(max(offset - base, 0), presentationProfile.maxJitterBuffer)
            jitterRing[jitterRingHead] = excess
            jitterRingHead = (jitterRingHead + 1) % Self.jitterRingCapacity
            if jitterRingCount < Self.jitterRingCapacity {
                jitterRingCount += 1
            }
            jitterSamplesSinceQuantile += 1
            if baseShifted || jitterRingCount <= Self.minWarmupSamples || jitterSamplesSinceQuantile >= Self.jitterQuantileStride {
                recomputeJitterQuantile()
            }

            let target = base + cachedJitterQuantile + Self.presentationAllowance
            let delta = target - latency
            if elapsed > 0 {
                let maxStep = delta >= 0
                    ? min(elapsed * Self.attackSlewRate, Self.maxAttackStep)
                    : min(elapsed * presentationProfile.decaySlewRate, Self.maxDecayStep)
                presentationLatency = latency + min(max(delta, -maxStep), maxStep)
            }
            lastPresentationUpdate = now
        } else {
            presentationLatency = offset + Self.presentationAllowance
            baselineOffset = offset
            lastPresentationUpdate = now
            latencySamples.removeAll(keepingCapacity: true)
            latencyWindowSince = now
            jitterRingHead = 0
            jitterRingCount = 0
            jitterSamplesSinceQuantile = 0
            cachedJitterQuantile = 0
        }
        let appliedHold = max((presentationLatency ?? offset) - (baselineOffset ?? offset), 0)
        jitterHoldMicroseconds.store(Int((appliedHold * 1_000_000).rounded()), ordering: .relaxed)
        let scheduledDue = capture + (presentationLatency ?? offset)
        return min(scheduledDue, now + presentationProfile.maxFrameHold)
    }

    private func recomputeJitterQuantile() {
        let count = jitterRingCount
        guard count > 0 else {
            cachedJitterQuantile = 0
            jitterSamplesSinceQuantile = 0
            return
        }
        for i in 0..<count {
            let value = jitterRing[i]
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
        jitterSamplesSinceQuantile = 0
    }

    private func resetPresentation() {
        scheduled.removeAll(keepingCapacity: true)
        hasUnrenderedVideoFrame = false
        consumedThrough = 0
        presentationLatency = nil
        baselineOffset = nil
        lastPresentationUpdate = 0
        latencySamples.removeAll(keepingCapacity: true)
        latencyWindowSince = 0
        jitterRingHead = 0
        jitterRingCount = 0
        jitterSamplesSinceQuantile = 0
        cachedJitterQuantile = 0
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
        let lateDrop = due >= 3 ? min(stale + 1, due) : min(1, due)
        return max(lateDrop, overflow)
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
