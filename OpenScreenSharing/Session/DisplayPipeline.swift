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
        var stale: CGRect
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

        static let localNetwork = PresentationProfile(
            maxJitterBuffer: 0.065,
            maxFrameHold: 0.080,
            maxLateSkip: 0.045,
            maxScheduled: 8
        )

        static let internet = PresentationProfile(
            maxJitterBuffer: 0.085,
            maxFrameHold: 0.110,
            maxLateSkip: 0.060,
            maxScheduled: 10
        )
    }

    private static let presentationWindow: CFTimeInterval = 2
    private static let baselineQuantile = 0.1
    private static let presentationAllowance: TimeInterval = 0.002
    private static let jitterPeakWindow: CFTimeInterval = 10
    private static let attackSlewRate = 0.20
    private static let maxAttackStep: TimeInterval = 0.020
    private static let decaySlewRate = 0.04
    private static let maxDecayStep: TimeInterval = 0.012
    private static let minWarmupSamples = 8
    private static let maxPresentationSkew: TimeInterval = 0.5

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
    private var wakeHandler: (@Sendable () -> Void)?
    private var shown = Shown()
    private var shownHandler: (@Sendable () -> Void)?
    private var schedulesPresentation = false
    private var presentationProfile = PresentationProfile.localNetwork
    private var scheduled: [Scheduled] = []
    private var consumedThrough: CFTimeInterval = 0
    private var presentationLatency: TimeInterval?
    private var baselineOffset: TimeInterval?
    private var targetPresentationLatency: TimeInterval?
    private var lastPresentationUpdate: CFTimeInterval = 0
    private var latencySamples: [TimeInterval] = []
    private var latencyWindowSince: CFTimeInterval = 0
    private var currentPeakJitter: TimeInterval = 0
    private var previousPeakJitter: TimeInterval = 0
    private var jitterPeakWindowSince: CFTimeInterval = 0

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
        update {
            presentationEpoch &+= 1
            resetPresentation()
            hold(.videoStart)
            isVideo = true
            videoFrame = nil
            strips = []
        }
    }

    func endVideo() {
        update {
            presentationEpoch &+= 1
            resetPresentation()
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
        let now = CACurrentMediaTime()
        let schedules = schedulesPresentation
        let candidateDue = schedules ? presentationDue(capture: frame.timing.capture, at: now) : now
        let due = max(candidateDue, scheduled.last?.due ?? candidateDue)
        scheduled.append(Scheduled(frame: frame, due: due, ready: ready))
        let handler = wakeHandler
        let horizon = max(now, consumedThrough)
        lock.unlock()
        if schedules {
            handler?()
        } else if !promote(upTo: horizon) {
            handler?()
        }
    }

    private func presentationDue(capture: CFTimeInterval, at now: CFTimeInterval) -> CFTimeInterval {
        let offset = now - capture
        if let latency = presentationLatency, abs(offset - latency) <= Self.maxPresentationSkew {
            var base = baselineOffset ?? offset
            if offset < base {
                base = offset
                baselineOffset = base
            }
            latencySamples.append(offset)
            let hasEnoughSamples = latencySamples.count >= Self.minWarmupSamples
            let windowEnded = now - latencyWindowSince >= Self.presentationWindow
            if windowEnded && hasEnoughSamples {
                latencySamples.sort()
                let lastIndex = Double(latencySamples.count - 1)
                let previousBase = base
                base = latencySamples[Int(lastIndex * Self.baselineQuantile)]
                baselineOffset = base
                if base > previousBase {
                    let shift = base - previousBase
                    currentPeakJitter = max(currentPeakJitter - shift, 0)
                    previousPeakJitter = max(previousPeakJitter - shift, 0)
                }
                latencySamples.removeAll(keepingCapacity: true)
                latencyWindowSince = now
            }
            if now - jitterPeakWindowSince >= Self.jitterPeakWindow {
                previousPeakJitter = now - jitterPeakWindowSince >= Self.jitterPeakWindow * 2 ? 0 : currentPeakJitter
                currentPeakJitter = 0
                jitterPeakWindowSince = now
            }
            let excess = min(max(offset - base, 0), presentationProfile.maxJitterBuffer)
            if excess > currentPeakJitter {
                currentPeakJitter = excess
            }
            let peakJitter = max(currentPeakJitter, previousPeakJitter)
            let target = base + peakJitter + Self.presentationAllowance
            targetPresentationLatency = target

            let elapsed = max(now - lastPresentationUpdate, 0)
            let delta = target - latency
            if elapsed > 0 {
                let maxStep = delta >= 0
                    ? min(elapsed * Self.attackSlewRate, Self.maxAttackStep)
                    : min(elapsed * Self.decaySlewRate, Self.maxDecayStep)
                presentationLatency = latency + min(max(delta, -maxStep), maxStep)
            }
            lastPresentationUpdate = now
        } else {
            presentationLatency = offset + Self.presentationAllowance
            baselineOffset = offset
            targetPresentationLatency = offset + Self.presentationAllowance
            lastPresentationUpdate = now
            latencySamples.removeAll(keepingCapacity: true)
            latencyWindowSince = now
            currentPeakJitter = 0
            previousPeakJitter = 0
            jitterPeakWindowSince = now
        }
        let scheduledDue = capture + (presentationLatency ?? offset)
        return min(scheduledDue, now + presentationProfile.maxFrameHold)
    }

    private func resetPresentation() {
        scheduled.removeAll()
        consumedThrough = 0
        presentationLatency = nil
        baselineOffset = nil
        targetPresentationLatency = nil
        lastPresentationUpdate = 0
        latencySamples.removeAll()
        latencyWindowSince = 0
        currentPeakJitter = 0
        previousPeakJitter = 0
        jitterPeakWindowSince = 0
    }

    private func dueCount(upTo time: CFTimeInterval) -> Int {
        let overflow = scheduled.count - presentationProfile.maxScheduled
        if !schedulesPresentation {
            return max(scheduled.prefix { $0.due <= time }.count, overflow)
        }
        let due = scheduled.prefix { $0.due <= time }.count
        guard due > 0 || overflow > 0 else { return 0 }
        let stale = scheduled.prefix { time - $0.due > presentationProfile.maxLateSkip }.count
        let paced = due > 0 ? min(stale + 1, due) : 0
        return max(paced, overflow)
    }

    @discardableResult
    private func promote(upTo time: CFTimeInterval) -> Bool {
        lock.lock()
        let pending = dueCount(upTo: time)
        lock.unlock()
        guard pending > 0 else { return false }
        var promoted: [(Scheduled, Int, Int)] = []
        update {
            let count = dueCount(upTo: time)
            guard count > 0 else { return }
            for item in scheduled.prefix(count) {
                pictureGeneration &+= 1
                promoted.append((item, pictureGeneration, presentationEpoch))
            }
            let frame = scheduled[count - 1].frame
            scheduled.removeFirst(count)
            videoFrame = frame.pixelBuffer
            strips = frame.strips.map { Optional($0) }
            canvasHeight = frame.canvasHeight
        }
        for (item, picture, epoch) in promoted {
            guard isCurrentPresentation(epoch: epoch) else { break }
            item.ready(picture)
        }
        return !promoted.isEmpty
    }

    func updateFramebuffer(_ dirty: CGRect) throws -> Int? {
        copyLock.lock()
        defer { copyLock.unlock() }
        for index in copies.indices {
            copies[index].stale = copies[index].stale.union(dirty)
        }
        lock.lock()
        let framebuffer = isVideo ? nil : framebuffer
        lock.unlock()
        guard let framebuffer else { return nil }
        let target: Int
        if let free = copies.indices.first(where: { isKnownUniquelyReferenced(&copies[$0].framebuffer) }) {
            target = free
        } else {
            copies.append(Copy(framebuffer: try Framebuffer(width: framebuffer.width, height: framebuffer.height), stale: framebuffer.bounds))
            target = copies.endIndex - 1
        }
        let picture = copies[target].framebuffer
        picture.copy(copies[target].stale, from: framebuffer)
        copies[target].stale = .null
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

    func setCursorPosition(_ position: CGPoint, visible: Bool) {
        update {
            cursorPosition = position
            cursorVisible = visible
        }
    }

    func consume(through time: CFTimeInterval) -> Snapshot? {
        promote(upTo: time)
        lock.lock()
        defer { lock.unlock() }
        consumedThrough = max(consumedThrough, time)
        guard dirty else { return nil }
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
            ? !holdsVideo && (videoFrame != nil || !strips.isEmpty && strips.allSatisfy { $0 != nil }) : framebufferHasPicture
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
        strips.compactMap { $0 }.first.map { CVPixelBufferGetHeight($0) } ?? 0
    }

    private func snapshotLocked() -> Snapshot {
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
        if hasPicture {
            held = nil
        }
        let wasDirty = dirty
        dirty = true
        let handler = wakeHandler
        let newShown = shownLocked()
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
