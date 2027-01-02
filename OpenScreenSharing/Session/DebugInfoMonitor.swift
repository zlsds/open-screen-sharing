import Atomics
import Foundation
import Perception
import QuartzCore

@Perceptible
final class DebugInfoMonitor {
    struct Figures: Equatable {
        var readyPerSecond: Double?
        var shownPerSecond: Double?
        var decodedPerSecond: Double? = nil
        var presentedPerSecond: Double? = nil
        var frameIntervalP95Milliseconds: Double? = nil
        var bitsPerSecond: Double?
        var encoding: String?
        var networkMilliseconds: Double?
        var remoteMilliseconds: Double?
        var deviceMilliseconds: Double?
        var lossy: Bool
        var loss: Double?
        var judderCount: Int = 0
        var cadenceHitPercent: Double = 0
        var activeMaxStallMilliseconds: Double? = nil
        var windowMaxExcessStallMilliseconds: Double? = nil
        var expectedFrameIntervalMilliseconds: Double? = nil
        var receivedFramesInWindow: Int = 0
        var presentedFramesInWindow: Int = 0
        var totalReceivedFrames: Int = 0
        var totalPresentedFrames: Int = 0
        var longFreezeEvents: [DiagnosticLongFreezeEvent] = []
        var isPictureStatic: Bool = false
        var hasRecentFrameUpdates: Bool = false
        var relayActive: Bool = false
        var relayFECRecovered: Int64 = 0
        var relayRTXRecovered: Int64 = 0
        var lateDroppedFrames: Int? = nil
        var recoveryToFirstFrameMilliseconds: Double? = nil
        var recoveryReason: String? = nil
        var recoveryStaticDesktop: Bool? = nil
    }

    nonisolated struct SampleContext: Equatable, Sendable {
        var hostID: String? = nil
        var videoCodec: String?
        var pixelFormat: String?
        var networkQuality: String?
        var videoMode: String?
        var bands: Int?
        var jitterHoldMs: Double?
        var baselineDriftMs: Double?
        var jitterQuantileMs: Double?
        var scheduledQueueDepth: Int?
        var drawableWaitMs: Double?
        var droppedFrames: Int?
        var decodedFrames: Int? = nil
        var lateDroppedFrames: Int? = nil
        var audioTargetMs: Double? = nil
        var audioSlackMs: Double? = nil
        var audioUnderruns: Int? = nil
        var audioSkips: Int? = nil
        var audioConceals: Int? = nil
        var audioLostPackets: Int? = nil
        var viewportWidth: Double? = nil
        var viewportHeight: Double? = nil
        var negotiatedWidth: Int? = nil
        var negotiatedHeight: Int? = nil
        var negotiatedDensity: Double? = nil
        var connectionMode: String? = nil
        var networkPath: String? = nil
        var remoteProtocol: String? = nil
        var rttProxyMs: Double? = nil
        var wakeUnlockPhase: String? = nil
        var portraitDockMode: String? = nil
    }

    struct Span: Equatable {
        var lateness: TimeInterval?
        var stutters = 0
        var seconds = 0
    }

    private nonisolated struct Ready {
        var picture: Int
        var arrival: CFTimeInterval
        var capture: CFTimeInterval?
        var composed: CFTimeInterval?
    }

    private nonisolated struct Shown {
        var capture: CFTimeInterval
        var presentation: CFTimeInterval
    }

    private nonisolated struct FreezeAttribution: Sendable {
        var renderCounters = RenderDiagnosticCounters()
        var hasRenderCounters = false
        var scheduledQueueDepth: Int?
        var jitterHoldMs: Double?
        var owrdMs: Double?
        var remoteMs: Double?
        var deviceMs: Double?
    }

    private nonisolated struct SessionCounterSnapshot: Sendable {
        var firCount: Int64?
        var videoLosses: Int64?
        var videoLatePackets: Int64?
        var droppedFrames: Int?
        var lateDroppedFrames: Int?
        var decodedFrames: Int?
    }

    private nonisolated struct PendingRecovery: Sendable {
        var reason: String
        var startedAt: CFTimeInterval
        var observedStaticDesktop = false
    }

    private nonisolated struct CompletedRecovery: Sendable, Equatable {
        var reason: String
        var elapsedMs: Double
        var staticDesktop: Bool
    }

    private nonisolated struct MonotonicCounter<Value: FixedWidthInteger & Sendable>: Equatable, Sendable {
        private var lastRaw: Value?
        private var carryover: Value = 0

        init() {}

        mutating func update(_ raw: Value?) -> Value? {
            guard let raw else {
                guard let last = lastRaw else { return nil }
                return carryover &+ last
            }
            if let previousRaw = lastRaw, raw < previousRaw {
                carryover &+= previousRaw
            }
            lastRaw = raw
            return carryover &+ raw
        }
    }

    private nonisolated struct TimingState {
        var run = 0
        var startedAt: CFTimeInterval = 0
        var lastPicture: Int?
        var lastPresentation: CFTimeInterval?
        var lastShown: Shown?
        var waitingRing: [Ready] = []
        var waitingHead = 0
        var waitingCount = 0
        var ready = 0
        var shown = 0
        var delaySum = 0.0
        var delayCount = 0
        var remoteDelaySum = 0.0
        var remoteDelayCount = 0
        var lateness: TimeInterval?
        var hitches = 0
        var judderCount = 0
        var cadenceRing: [Bool] = []
        var cadenceHead = 0
        var cadenceCount = 0
        var cadenceHits = 0
        var hasEverReceivedOrPresentedPicture = false
        var lastPictureActivityAt: CFTimeInterval?
        var currentWindowActiveMaxStall: TimeInterval?
        var totalReady = 0
        var totalShown = 0
        var totalDelaySum = 0.0
        var totalDelayCount: UInt64 = 0
        var totalRemoteDelaySum = 0.0
        var totalRemoteDelayCount: UInt64 = 0
        var activeCaptureDeltaSum = 0.0
        var activeCaptureDeltaCount = 0
        var presentIntervalRing: [TimeInterval] = []
        var presentIntervalHead = 0
        var presentIntervalCount = 0
        var pendingRecovery: PendingRecovery?
        var latestCompletedRecovery: CompletedRecovery?
        var pendingRecoveryEvent: CompletedRecovery?
        var pendingLongFreezeEvents: [DiagnosticLongFreezeEvent] = []
    }

    private nonisolated struct WindowCounters {
        var ready: Int
        var shown: Int
        var totalReady: Int
        var totalShown: Int
        var delaySum: Double
        var delayCount: Int
        var remoteDelaySum: Double
        var remoteDelayCount: Int
        var lateness: TimeInterval?
        var hitches: Int
        var judderCount: Int
        var cadenceCount: Int
        var cadenceHits: Int
        var hasEverReceivedOrPresentedPicture: Bool
        var lastPictureActivityAt: CFTimeInterval?
        var waitingCount: Int
        var activeMaxStall: TimeInterval?
        var activeCaptureDeltaSum: Double
        var activeCaptureDeltaCount: Int
        var presentIntervals: [TimeInterval]
        var latestCompletedRecovery: CompletedRecovery?
        var recoveryEvent: CompletedRecovery?
        var longFreezeEvents: [DiagnosticLongFreezeEvent]
    }

    nonisolated static let stutter = 0.05
    nonisolated static let longFreezeThreshold: TimeInterval = 0.120
    nonisolated static let activeTransitionMaxInterval: TimeInterval = 0.5
    nonisolated static let recentFrameUpdateThreshold: TimeInterval = 1.5
    nonisolated static let staticIdleThreshold: TimeInterval = recentFrameUpdateThreshold
    nonisolated static let activeStallWindowSeconds: TimeInterval = 8.0
    static let spans = 60
    static let spanSeconds = 5
    private nonisolated static let maxWaiting = 64
    private nonisolated static let waitingMask = maxWaiting - 1
    private nonisolated static let maxActiveStallHistory = 64
    private nonisolated static let maxPendingLongFreezeEvents = 32
    private nonisolated static let judderThreshold: TimeInterval = 0.006
    private nonisolated static let cadenceHitTolerance: TimeInterval = 0.005
    private nonisolated static let cadenceWindowSize = 120
    private nonisolated static let presentIntervalWindowSize = 120
    private nonisolated static let maxPendingRecoveryAgeSeconds: CFTimeInterval = 60.0
    private static let minimumPublishInterval: CFTimeInterval = 0.25

    private(set) var figures: Figures?
    private(set) var timeline: [Span] = []
    private(set) var stutters = 0

    nonisolated let isRunning = ManagedAtomic<Bool>(false)
    private nonisolated let timingState = LockedState(initialState: TimingState())
    @PerceptionIgnored var sessionID: String
    @PerceptionIgnored var sessionTitle: String
    @PerceptionIgnored var hostID: String?
    @PerceptionIgnored var diagnostics: Diagnostics
    @PerceptionIgnored private var sessionStartedAt: Date?
    @PerceptionIgnored private var timelineRing: [Span] = []
    @PerceptionIgnored private var timelineHead = 0
    @PerceptionIgnored private var timelineCount = 0
    @PerceptionIgnored private var runningStutters = 0
    @PerceptionIgnored private var timelineDirty = false
    @PerceptionIgnored private var publishesUIState = false
    @PerceptionIgnored private var latestFigures: Figures?
    @PerceptionIgnored private var lastFiguresPublish: CFTimeInterval = -.infinity
    @PerceptionIgnored private var lastTimelinePublish: CFTimeInterval = -.infinity
    @PerceptionIgnored private var remoteMilliseconds: Double?
    @PerceptionIgnored private var deviceMilliseconds: Double?
    @PerceptionIgnored private var networkSampleSequence: UInt64 = 0
    @PerceptionIgnored private var activeStallHistory: [(at: CFTimeInterval, stallSeconds: TimeInterval)] = []
    @PerceptionIgnored private var windowStart: CFTimeInterval = 0
    @PerceptionIgnored private var previous: SessionStatistics?
    private nonisolated let freezeAttribution = LockedState(initialState: FreezeAttribution())
    @PerceptionIgnored private var firCountCounter = MonotonicCounter<Int64>()
    @PerceptionIgnored private var videoLossesCounter = MonotonicCounter<Int64>()
    @PerceptionIgnored private var videoLatePacketsCounter = MonotonicCounter<Int64>()
    @PerceptionIgnored private var droppedFramesCounter = MonotonicCounter<Int>()
    @PerceptionIgnored private var lateDroppedFramesCounter = MonotonicCounter<Int>()
    @PerceptionIgnored private var decodedFramesCounter = MonotonicCounter<Int>()
    @PerceptionIgnored private var previousMonotonicDecodedFrames: Int?

    @PerceptionIgnored private(set) var presentationRun: Int?

    nonisolated struct RealtimeHUDSnapshot: Equatable, Sendable {
        let run: Int
        let cumulativePresentedFrames: UInt64
        let cumulativeDeviceDelaySeconds: Double
        let cumulativeDeviceDelayCount: UInt64
        let cumulativeRemoteDelaySeconds: Double
        let cumulativeRemoteDelayCount: UInt64
        let latestWindowRemoteMilliseconds: Double?
        let latestWindowDeviceMilliseconds: Double?
    }

    var latestLoss: Double? { latestFigures?.loss }
    var latestActiveMaxStallMilliseconds: Double? { latestFigures?.activeMaxStallMilliseconds }
    var latestNetworkMilliseconds: Double? { latestFigures?.networkMilliseconds }
    var latestNetworkSampleSequence: UInt64 { networkSampleSequence }
    var latestRemoteMilliseconds: Double? { remoteMilliseconds }
    var latestDeviceMilliseconds: Double? { deviceMilliseconds }

    nonisolated var realtimeHUDSnapshot: RealtimeHUDSnapshot? {
        guard isRunning.load(ordering: .acquiring) else { return nil }
        return timingState.withLock { state in
            let remoteMs: Double? = state.remoteDelayCount > 0
                ? (state.remoteDelaySum / Double(state.remoteDelayCount)) * 1000
                : nil
            let deviceMs: Double? = state.delayCount > 0
                ? (state.delaySum / Double(state.delayCount)) * 1000
                : nil
            return RealtimeHUDSnapshot(
                run: state.run,
                cumulativePresentedFrames: UInt64(max(0, state.totalShown)),
                cumulativeDeviceDelaySeconds: state.totalDelaySum,
                cumulativeDeviceDelayCount: state.totalDelayCount,
                cumulativeRemoteDelaySeconds: state.totalRemoteDelaySum,
                cumulativeRemoteDelayCount: state.totalRemoteDelayCount,
                latestWindowRemoteMilliseconds: remoteMs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
                latestWindowDeviceMilliseconds: deviceMs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            )
        }
    }

    init(sessionID: String = UUID().uuidString, sessionTitle: String = "", diagnostics: Diagnostics? = nil) {
        self.sessionID = sessionID
        self.sessionTitle = sessionTitle
        self.diagnostics = diagnostics ?? .shared
    }

    func setPublishesUIState(_ enabled: Bool) {
        guard publishesUIState != enabled else { return }
        publishesUIState = enabled
        guard enabled, isRunning.load(ordering: .relaxed) else { return }
        let now = CACurrentMediaTime()
        if figures != latestFigures {
            figures = latestFigures
            lastFiguresPublish = now
        }
        if stutters != runningStutters {
            stutters = runningStutters
        }
        if timelineCount > 0 && (timelineDirty || timeline.isEmpty) {
            publishTimeline()
            timelineDirty = false
            lastTimelinePublish = now
        }
    }

    func configureDiagnostics(sessionID: String, title: String, hostID: String? = nil, finalizePrevious: Bool = true) {
        let sessionChanged = self.sessionID != sessionID
        if finalizePrevious && sessionChanged {
            diagnostics.deleteSessionMetrics(sessionID: self.sessionID)
        }
        self.sessionID = sessionID
        self.sessionTitle = title
        if let hostID {
            self.hostID = hostID
        }
        if sessionChanged {
            resetMonotonicCounters()
            resetFreezeAttribution()
            let now = CACurrentMediaTime()
            timingState.withLock { state in
                state.latestCompletedRecovery = nil
                state.pendingRecoveryEvent = nil
                if let pending = state.pendingRecovery, (now - pending.startedAt) > Self.maxPendingRecoveryAgeSeconds {
                    state.pendingRecovery = nil
                }
            }
        }
    }

    nonisolated func beginRecoveryTracking(
        reason: String,
        at now: CFTimeInterval = CACurrentMediaTime(),
        overwriteExisting: Bool = true
    ) {
        guard now.isFinite else { return }
        timingState.withLock { state in
            if !overwriteExisting, let existing = state.pendingRecovery,
                (now - existing.startedAt) <= Self.maxPendingRecoveryAgeSeconds
            {
                return
            }
            state.pendingRecovery = PendingRecovery(reason: reason, startedAt: now)
        }
    }

    nonisolated func clearRecoveryTracking() {
        timingState.withLock { state in
            state.pendingRecovery = nil
            state.pendingRecoveryEvent = nil
        }
    }

    func beginNewConnectionDiagnostics(sessionID: String = UUID().uuidString, title: String, hostID: String? = nil) {
        configureDiagnostics(sessionID: sessionID, title: title, hostID: hostID, finalizePrevious: true)
    }

    func start() {
        start(at: CACurrentMediaTime())
    }

    func start(at now: CFTimeInterval) {
        resetMonotonicCounters()
        resetFreezeAttribution()
        windowStart = now
        sessionStartedAt = Date()
        if figures != nil {
            figures = nil
        }
        if !timeline.isEmpty {
            timeline = []
        }
        if stutters != 0 {
            stutters = 0
        }
        if timelineRing.count != Self.spans {
            timelineRing = Array(repeating: Span(), count: Self.spans)
        }
        timelineHead = 0
        timelineCount = 0
        runningStutters = 0
        timelineDirty = false
        latestFigures = nil
        lastFiguresPublish = -.infinity
        lastTimelinePublish = -.infinity
        remoteMilliseconds = nil
        deviceMilliseconds = nil
        networkSampleSequence = 0
        activeStallHistory.removeAll(keepingCapacity: false)
        previous = nil
        let run = timingState.withLock { state -> Int in
            state.run &+= 1
            state.startedAt = now
            state.lastPicture = nil
            state.lastPresentation = nil
            state.lastShown = nil
            if state.waitingRing.count != Self.maxWaiting {
                state.waitingRing = Array(repeating: Ready(picture: 0, arrival: 0, capture: nil, composed: nil), count: Self.maxWaiting)
            }
            state.waitingHead = 0
            state.waitingCount = 0
            state.ready = 0
            state.shown = 0
            state.delaySum = 0
            state.delayCount = 0
            state.remoteDelaySum = 0
            state.remoteDelayCount = 0
            state.lateness = nil
            state.hitches = 0
            state.judderCount = 0
            if state.cadenceRing.count != Self.cadenceWindowSize {
                state.cadenceRing = Array(repeating: false, count: Self.cadenceWindowSize)
            }
            state.cadenceHead = 0
            state.cadenceCount = 0
            state.cadenceHits = 0
            state.hasEverReceivedOrPresentedPicture = false
            state.lastPictureActivityAt = nil
            state.currentWindowActiveMaxStall = nil
            state.totalReady = 0
            state.totalShown = 0
            state.totalDelaySum = 0
            state.totalDelayCount = 0
            state.totalRemoteDelaySum = 0
            state.totalRemoteDelayCount = 0
            state.activeCaptureDeltaSum = 0
            state.activeCaptureDeltaCount = 0
            if state.presentIntervalRing.count != Self.presentIntervalWindowSize {
                state.presentIntervalRing = Array(repeating: 0, count: Self.presentIntervalWindowSize)
            }
            state.presentIntervalHead = 0
            state.presentIntervalCount = 0
            if let pending = state.pendingRecovery, (now - pending.startedAt) > Self.maxPendingRecoveryAgeSeconds {
                state.pendingRecovery = nil
            }
            state.pendingRecoveryEvent = nil
            state.pendingLongFreezeEvents.removeAll(keepingCapacity: false)
            return state.run
        }
        presentationRun = run
        isRunning.store(true, ordering: .releasing)
    }

    func stop(finalizeSession: Bool = false) {
        presentationRun = nil
        isRunning.store(false, ordering: .releasing)
        timingState.withLock { state in
            state.run &+= 1
            state.waitingRing.removeAll(keepingCapacity: false)
            state.waitingHead = 0
            state.waitingCount = 0
            state.ready = 0
            state.shown = 0
            state.delaySum = 0
            state.delayCount = 0
            state.remoteDelaySum = 0
            state.remoteDelayCount = 0
            state.lateness = nil
            state.hitches = 0
            state.judderCount = 0
            state.cadenceRing.removeAll(keepingCapacity: false)
            state.cadenceHead = 0
            state.cadenceCount = 0
            state.cadenceHits = 0
            state.hasEverReceivedOrPresentedPicture = false
            state.lastPictureActivityAt = nil
            state.currentWindowActiveMaxStall = nil
            state.totalReady = 0
            state.totalShown = 0
            state.totalDelaySum = 0
            state.totalDelayCount = 0
            state.totalRemoteDelaySum = 0
            state.totalRemoteDelayCount = 0
            state.activeCaptureDeltaSum = 0
            state.activeCaptureDeltaCount = 0
            state.presentIntervalRing.removeAll(keepingCapacity: false)
            state.presentIntervalHead = 0
            state.presentIntervalCount = 0
            state.pendingRecovery = nil
            if finalizeSession {
                state.latestCompletedRecovery = nil
            }
            state.pendingRecoveryEvent = nil
            state.pendingLongFreezeEvents.removeAll(keepingCapacity: false)
        }
        timelineRing.removeAll(keepingCapacity: false)
        timelineHead = 0
        timelineCount = 0
        runningStutters = 0
        timelineDirty = false
        latestFigures = nil
        remoteMilliseconds = nil
        deviceMilliseconds = nil
        networkSampleSequence = 0
        activeStallHistory.removeAll(keepingCapacity: false)
        sessionStartedAt = nil
        previous = nil
        if finalizeSession {
            diagnostics.deleteSessionMetrics(sessionID: sessionID)
        } else {
            diagnostics.flushPersistenceAsync()
        }
    }

    nonisolated func resetVideoPendingFrames(at now: CFTimeInterval = CACurrentMediaTime()) {
        timingState.withLock { state in
            if state.waitingRing.count != Self.maxWaiting {
                state.waitingRing = Array(repeating: Ready(picture: 0, arrival: 0, capture: nil, composed: nil), count: Self.maxWaiting)
            } else {
                var maxQueuedPicture = state.lastPicture
                for offset in 0..<state.waitingCount {
                    let entry = state.waitingRing[(state.waitingHead &+ offset) & Self.waitingMask]
                    maxQueuedPicture = maxQueuedPicture.map { max($0, entry.picture) } ?? entry.picture
                }
                state.lastPicture = maxQueuedPicture
                for index in 0..<Self.maxWaiting {
                    state.waitingRing[index] = Ready(picture: 0, arrival: 0, capture: nil, composed: nil)
                }
            }
            state.waitingHead = 0
            state.waitingCount = 0
            state.lastPresentation = nil
            state.lastShown = nil
            state.lateness = nil
            state.currentWindowActiveMaxStall = nil
            state.activeCaptureDeltaSum = 0
            state.activeCaptureDeltaCount = 0
            state.presentIntervalHead = 0
            state.presentIntervalCount = 0
            if state.pendingRecovery == nil, state.hasEverReceivedOrPresentedPicture, now.isFinite {
                state.pendingRecovery = PendingRecovery(reason: "renegotiation", startedAt: now)
            }
            state.pendingLongFreezeEvents.removeAll(keepingCapacity: true)
        }
    }

    nonisolated func pictureReady(_ picture: Int, arrival: CFTimeInterval, capture: CFTimeInterval?, composed: CFTimeInterval?) {
        guard isRunning.load(ordering: .relaxed) else { return }
        timingState.withLock { state in
            if let lastPicture = state.lastPicture, picture <= lastPicture { return }
            state.ready += 1
            state.totalReady += 1
            state.hasEverReceivedOrPresentedPicture = true
            if arrival.isFinite {
                state.lastPictureActivityAt = max(state.lastPictureActivityAt ?? arrival, arrival)
            }
            guard state.waitingRing.count == Self.maxWaiting else { return }
            let tail: Int
            if state.waitingCount == Self.maxWaiting {
                tail = state.waitingHead
                state.waitingHead = (state.waitingHead &+ 1) & Self.waitingMask
            } else {
                tail = (state.waitingHead &+ state.waitingCount) & Self.waitingMask
                state.waitingCount += 1
            }
            state.waitingRing[tail] = Ready(picture: picture, arrival: arrival, capture: capture, composed: composed)
        }
    }

    nonisolated func picturePresented(_ picture: Int, at time: CFTimeInterval, run: Int) {
        guard isRunning.load(ordering: .relaxed), time.isFinite, time > 0 else { return }
        timingState.withLock { state in
            guard run == state.run, time >= state.startedAt else { return }
            if let lastPicture = state.lastPicture, picture <= lastPicture { return }
            if let lastPresentation = state.lastPresentation, time <= lastPresentation { return }
            let prevPresentation = state.lastPresentation
            state.lastPicture = picture
            state.lastPresentation = time
            state.hasEverReceivedOrPresentedPicture = true
            state.lastPictureActivityAt = max(state.lastPictureActivityAt ?? time, time)
            state.shown += 1
            state.totalShown += 1
            var newest: Ready?
            var late: TimeInterval = 0
            var recordedPresentDelta: TimeInterval? = nil
            var recordedCaptureDelta: TimeInterval? = nil
            var poppedCount = 0
            var keptCount = 0
            var newHead = state.waitingHead
            var compacted = false
            let count = state.waitingCount
            var readIndex = state.waitingHead
            for _ in 0..<count {
                let waited = state.waitingRing[readIndex]
                readIndex = (readIndex &+ 1) & Self.waitingMask
                if waited.picture <= picture {
                    poppedCount += 1
                    if waited.arrival.isFinite {
                        let delay = time - waited.arrival
                        if delay.isFinite {
                            state.delaySum += delay
                            state.delayCount += 1
                            state.totalDelaySum += delay
                            state.totalDelayCount &+= 1
                            if delay > late {
                                late = delay
                            }
                        }
                        if let composed = waited.composed, composed.isFinite {
                            let remoteDelay = waited.arrival - composed
                            if remoteDelay.isFinite {
                                state.remoteDelaySum += remoteDelay
                                state.remoteDelayCount += 1
                                state.totalRemoteDelaySum += remoteDelay
                                state.totalRemoteDelayCount &+= 1
                            }
                        }
                    }
                    if newest == nil || waited.picture > newest!.picture {
                        newest = waited
                    }
                    if keptCount == 0 {
                        newHead = readIndex
                    } else {
                        compacted = true
                    }
                } else {
                    if compacted {
                        state.waitingRing[(newHead &+ keptCount) & Self.waitingMask] = waited
                    }
                    keptCount += 1
                }
            }
            state.waitingHead = newHead
            state.waitingCount = keptCount
            let hasQueuedBacklog = poppedCount > 1
            let interPresentDelta = prevPresentation.map { time - $0 }
            if let interPresentDelta,
                interPresentDelta.isFinite,
                interPresentDelta > 0,
                (interPresentDelta <= Self.activeTransitionMaxInterval || hasQueuedBacklog),
                state.presentIntervalRing.count == Self.presentIntervalWindowSize
            {
                if state.presentIntervalCount == Self.presentIntervalWindowSize {
                    state.presentIntervalRing[state.presentIntervalHead] = interPresentDelta
                    state.presentIntervalHead = (state.presentIntervalHead + 1) % Self.presentIntervalWindowSize
                } else {
                    let idx = (state.presentIntervalHead + state.presentIntervalCount) % Self.presentIntervalWindowSize
                    state.presentIntervalRing[idx] = interPresentDelta
                    state.presentIntervalCount += 1
                }
            }
            if let pending = state.pendingRecovery, time >= pending.startedAt {
                let elapsedMs = max(0, (time - pending.startedAt) * 1000.0)
                if elapsedMs.isFinite {
                    let completed = CompletedRecovery(
                        reason: pending.reason,
                        elapsedMs: elapsedMs,
                        staticDesktop: pending.observedStaticDesktop
                    )
                    state.latestCompletedRecovery = completed
                    state.pendingRecoveryEvent = completed
                }
                state.pendingRecovery = nil
            }
            var isActiveTransition = (interPresentDelta.map { $0 >= 0 && $0 <= Self.activeTransitionMaxInterval } ?? false) || hasQueuedBacklog
            guard let newest else { return }
            if let capture = newest.capture {
                guard capture.isFinite else {
                    state.lastShown = nil
                    return
                }
                let last = state.lastShown
                state.lastShown = Shown(capture: capture, presentation: time)
                guard let last, capture >= last.capture else { return }
                let presentDelta = time - last.presentation
                let captureDelta = capture - last.capture
                guard presentDelta.isFinite, captureDelta.isFinite else { return }
                recordedPresentDelta = presentDelta
                recordedCaptureDelta = captureDelta
                late = max(presentDelta - captureDelta, 0)
                isActiveTransition = captureDelta >= 0 && captureDelta <= Self.activeTransitionMaxInterval
                if captureDelta > 0 && captureDelta <= Self.activeTransitionMaxInterval {
                    state.activeCaptureDeltaSum += captureDelta
                    state.activeCaptureDeltaCount += 1
                }
                if captureDelta > 0, captureDelta <= 0.10 {
                    let cadenceError = abs(presentDelta - captureDelta)
                    if cadenceError > Self.judderThreshold {
                        state.judderCount += 1
                    }
                    let skippedCapture = captureDelta > 0.028 && presentDelta < captureDelta * 0.65
                    if !skippedCapture {
                        let isHit = cadenceError <= Self.cadenceHitTolerance
                        if state.cadenceRing.count == Self.cadenceWindowSize {
                            if state.cadenceCount == Self.cadenceWindowSize {
                                if state.cadenceRing[state.cadenceHead] {
                                    state.cadenceHits -= 1
                                }
                                state.cadenceRing[state.cadenceHead] = isHit
                                state.cadenceHead = (state.cadenceHead + 1) % Self.cadenceWindowSize
                            } else {
                                let idx = (state.cadenceHead + state.cadenceCount) % Self.cadenceWindowSize
                                state.cadenceRing[idx] = isHit
                                state.cadenceCount += 1
                            }
                            if isHit {
                                state.cadenceHits += 1
                            }
                        }
                    }
                }
            } else {
                state.lastShown = nil
            }
            state.lateness = max(state.lateness ?? 0, late)
            if isActiveTransition && late.isFinite && late >= 0 {
                state.currentWindowActiveMaxStall = max(state.currentWindowActiveMaxStall ?? 0, late)
                if late >= Self.longFreezeThreshold {
                    let attribution = freezeAttribution.withLock { $0 }
                    let liveRemoteMs = newest.composed.flatMap { Self.finiteNonnegative((newest.arrival - $0) * 1000) } ?? attribution.remoteMs
                    let liveDeviceMs = Self.finiteNonnegative((time - newest.arrival) * 1000) ?? attribution.deviceMs
                    if state.pendingLongFreezeEvents.count >= Self.maxPendingLongFreezeEvents {
                        state.pendingLongFreezeEvents.removeFirst()
                    }
                    state.pendingLongFreezeEvents.append(
                        DiagnosticLongFreezeEvent(
                            timestamp: Date(),
                            monotonicMs: max(0, Int64(ProcessInfo.processInfo.systemUptime * 1000)),
                            excessStallMs: late * 1000,
                            presentDeltaMs: recordedPresentDelta.map { $0 * 1000 },
                            captureDeltaMs: recordedCaptureDelta.map { $0 * 1000 },
                            thresholdMs: Self.longFreezeThreshold * 1000,
                            queuedBacklog: hasQueuedBacklog,
                            scheduledQueueDepth: attribution.scheduledQueueDepth,
                            semaphoreTimeouts: attribution.hasRenderCounters ? attribution.renderCounters.semaphoreTimeouts : nil,
                            drawableUnavailable: attribution.hasRenderCounters ? attribution.renderCounters.drawableUnavailable : nil,
                            renderRetries: attribution.hasRenderCounters ? attribution.renderCounters.renderRetries : nil,
                            maxDrawableWaitMs: attribution.hasRenderCounters ? attribution.renderCounters.maxDrawableWaitMs : nil,
                            jitterHoldMs: attribution.jitterHoldMs,
                            owrdMs: attribution.owrdMs,
                            remoteMs: liveRemoteMs,
                            deviceMs: liveDeviceMs
                        )
                    )
                }
            }
            if late > Self.stutter {
                state.hitches += 1
            }
        }
    }

    func sample(_ statistics: SessionStatistics?, context: SampleContext? = nil) {
        sampleAt(statistics, context: context, now: CACurrentMediaTime())
    }

    nonisolated func updateRenderDiagnosticCounters(_ counters: RenderDiagnosticCounters) {
        freezeAttribution.withLock { attribution in
            attribution.renderCounters = counters
            attribution.hasRenderCounters = true
        }
    }

    func sampleAt(_ statistics: SessionStatistics?, context: SampleContext? = nil, now: CFTimeInterval) {
        guard isRunning.load(ordering: .relaxed) else { return }
        let counters = timingState.withLock { state -> WindowCounters in
            if var pending = state.pendingRecovery,
                state.ready == 0,
                state.shown == 0,
                state.waitingCount == 0,
                now.isFinite,
                (now - pending.startedAt) >= Self.staticIdleThreshold
            {
                pending.observedStaticDesktop = true
                state.pendingRecovery = pending
            }
            var presentIntervals: [TimeInterval] = []
            if diagnostics.isEnabled, state.presentIntervalCount > 0, state.presentIntervalRing.count == Self.presentIntervalWindowSize {
                presentIntervals.reserveCapacity(state.presentIntervalCount)
                for offset in 0..<state.presentIntervalCount {
                    presentIntervals.append(
                        state.presentIntervalRing[(state.presentIntervalHead + offset) % Self.presentIntervalWindowSize]
                    )
                }
            }
            let snapshot = WindowCounters(
                ready: state.ready,
                shown: state.shown,
                totalReady: state.totalReady,
                totalShown: state.totalShown,
                delaySum: state.delaySum,
                delayCount: state.delayCount,
                remoteDelaySum: state.remoteDelaySum,
                remoteDelayCount: state.remoteDelayCount,
                lateness: state.lateness,
                hitches: state.hitches,
                judderCount: state.judderCount,
                cadenceCount: state.cadenceCount,
                cadenceHits: state.cadenceHits,
                hasEverReceivedOrPresentedPicture: state.hasEverReceivedOrPresentedPicture,
                lastPictureActivityAt: state.lastPictureActivityAt,
                waitingCount: state.waitingCount,
                activeMaxStall: state.currentWindowActiveMaxStall,
                activeCaptureDeltaSum: state.activeCaptureDeltaSum,
                activeCaptureDeltaCount: state.activeCaptureDeltaCount,
                presentIntervals: presentIntervals,
                latestCompletedRecovery: state.latestCompletedRecovery,
                recoveryEvent: state.pendingRecoveryEvent,
                longFreezeEvents: state.pendingLongFreezeEvents
            )
            state.ready = 0
            state.shown = 0
            state.delaySum = 0
            state.delayCount = 0
            state.remoteDelaySum = 0
            state.remoteDelayCount = 0
            state.lateness = nil
            state.hitches = 0
            state.currentWindowActiveMaxStall = nil
            state.activeCaptureDeltaSum = 0
            state.activeCaptureDeltaCount = 0
            state.pendingRecoveryEvent = nil
            state.pendingLongFreezeEvents.removeAll(keepingCapacity: true)
            return snapshot
        }
        defer {
            previous = statistics
            windowStart = now
        }
        guard let statistics else {
            latestFigures = nil
            if publishesUIState && figures != nil {
                figures = nil
                lastFiguresPublish = now
            }
            return
        }
        let elapsed = now - windowStart
        let measured = previous != nil && elapsed > 0
        var bitsPerSecond: Double?
        if measured, let earlier = previous?.receivedBytes {
            let added = statistics.receivedBytes >= earlier ? statistics.receivedBytes - earlier : statistics.receivedBytes
            bitsPerSecond = Double(added) * 8 / elapsed
        }
        var loss: Double?
        if let packets = statistics.packets {
            var expected = packets.expected
            var received = packets.received
            if let earlier = previous?.packets, expected >= earlier.expected, received >= earlier.received {
                expected -= earlier.expected
                received -= earlier.received
            }
            loss = expected > 0 ? Double(max(expected - received, 0)) / Double(expected) : nil
        }
        var losses = 0
        if let stream = statistics.video, let earlier = previous?.video, stream.losses > earlier.losses {
            losses = Int(stream.losses - earlier.losses)
        }
        let sessionCounters = SessionCounterSnapshot(
            firCount: firCountCounter.update(statistics.video?.keyframeRequests),
            videoLosses: videoLossesCounter.update(statistics.video?.losses),
            videoLatePackets: videoLatePacketsCounter.update(statistics.video?.videoLatePackets),
            droppedFrames: droppedFramesCounter.update(context?.droppedFrames),
            lateDroppedFrames: lateDroppedFramesCounter.update(context?.lateDroppedFrames),
            decodedFrames: decodedFramesCounter.update(context?.decodedFrames)
        )
        let decodedPerSecond: Double?
        if let monotonicDecoded = sessionCounters.decodedFrames {
            if measured {
                let baseline = previousMonotonicDecodedFrames ?? 0
                let delta = max(0, monotonicDecoded - baseline)
                decodedPerSecond = Double(delta) / elapsed
            } else {
                decodedPerSecond = nil
            }
            previousMonotonicDecodedFrames = monotonicDecoded
        } else {
            decodedPerSecond = measured ? Double(counters.ready) / elapsed : nil
        }
        let presentedPerSecond: Double? = measured ? Double(counters.shown) / elapsed : nil
        let frameIntervalP95Milliseconds: Double?
        if !counters.presentIntervals.isEmpty {
            let sorted = counters.presentIntervals.sorted()
            let p95Index = min(sorted.count - 1, max(0, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1))
            let p95 = sorted[p95Index] * 1000.0
            frameIntervalP95Milliseconds = (p95.isFinite && p95 >= 0) ? p95 : nil
        } else {
            frameIntervalP95Milliseconds = nil
        }
        let windowDeviceMs: Double? = counters.delayCount > 0
            ? (counters.delaySum / Double(counters.delayCount)) * 1000
            : nil
        let windowRemoteMs: Double? = counters.remoteDelayCount > 0
            ? (counters.remoteDelaySum / Double(counters.remoteDelayCount)) * 1000
            : nil
        if let windowDeviceMs {
            deviceMilliseconds = windowDeviceMs
        }
        if let windowRemoteMs {
            remoteMilliseconds = windowRemoteMs
        }
        updateFreezeAttribution(context: context, statistics: statistics)
        let cadenceHitPercent = counters.cadenceCount > 0
            ? (Double(counters.cadenceHits) / Double(counters.cadenceCount)) * 100.0
            : 0.0
        let expectedFrameIntervalMs: Double? = counters.activeCaptureDeltaCount > 0
            ? (counters.activeCaptureDeltaSum / Double(counters.activeCaptureDeltaCount)) * 1000
            : nil
        let windowMaxExcessStallMs: Double? = counters.activeMaxStall.flatMap { value in
            (value.isFinite && value >= 0) ? value * 1000 : nil
        }
        let hasRecentFrameUpdates: Bool
        if counters.ready > 0 || counters.shown > 0 {
            hasRecentFrameUpdates = true
        } else if let lastActivityAt = counters.lastPictureActivityAt, lastActivityAt > 0 {
            hasRecentFrameUpdates = (now - lastActivityAt) < Self.recentFrameUpdateThreshold
        } else {
            hasRecentFrameUpdates = false
        }
        // Never clear activeStallHistory early on idle; prune strictly by the rolling 8s window.
        activeStallHistory.removeAll { now - $0.at > Self.activeStallWindowSeconds }
        if let windowMax = counters.activeMaxStall, windowMax.isFinite, windowMax >= 0 {
            if activeStallHistory.count >= Self.maxActiveStallHistory {
                activeStallHistory.removeFirst(activeStallHistory.count - Self.maxActiveStallHistory + 1)
            }
            activeStallHistory.append((at: now, stallSeconds: windowMax))
        }
        let activeMaxStallMilliseconds: Double? = activeStallHistory
            .max(by: { $0.stallSeconds < $1.stallSeconds })
            .map { $0.stallSeconds * 1000 }
        let isPictureStatic = counters.hasEverReceivedOrPresentedPicture
            && counters.waitingCount == 0
            && !hasRecentFrameUpdates
        if let rtt = statistics.roundTripMilliseconds, rtt.isFinite, rtt >= 0 {
            networkSampleSequence &+= 1
        }
        let nextFigures = Figures(
            readyPerSecond: measured ? Double(counters.ready) / elapsed : nil,
            shownPerSecond: presentedPerSecond,
            decodedPerSecond: decodedPerSecond,
            presentedPerSecond: presentedPerSecond,
            frameIntervalP95Milliseconds: frameIntervalP95Milliseconds,
            bitsPerSecond: bitsPerSecond,
            encoding: statistics.encoding,
            networkMilliseconds: statistics.roundTripMilliseconds.map { $0 / 2 },
            remoteMilliseconds: remoteMilliseconds,
            deviceMilliseconds: deviceMilliseconds,
            lossy: statistics.packets != nil,
            loss: loss,
            judderCount: counters.judderCount,
            cadenceHitPercent: cadenceHitPercent,
            activeMaxStallMilliseconds: activeMaxStallMilliseconds,
            windowMaxExcessStallMilliseconds: windowMaxExcessStallMs,
            expectedFrameIntervalMilliseconds: expectedFrameIntervalMs,
            receivedFramesInWindow: counters.ready,
            presentedFramesInWindow: counters.shown,
            totalReceivedFrames: counters.totalReady,
            totalPresentedFrames: counters.totalShown,
            longFreezeEvents: counters.longFreezeEvents,
            isPictureStatic: isPictureStatic,
            hasRecentFrameUpdates: hasRecentFrameUpdates,
            relayActive: statistics.video?.relayActive ?? false,
            relayFECRecovered: statistics.video?.relayFECRecovered ?? 0,
            relayRTXRecovered: statistics.video?.relayRTXRecovered ?? 0,
            lateDroppedFrames: sessionCounters.lateDroppedFrames,
            recoveryToFirstFrameMilliseconds: counters.latestCompletedRecovery?.elapsedMs,
            recoveryReason: counters.latestCompletedRecovery?.reason,
            recoveryStaticDesktop: counters.latestCompletedRecovery?.staticDesktop
        )
        if let recoveryEvent = counters.recoveryEvent, diagnostics.isEnabled {
            diagnostics.recordEvent(
                category: "media",
                event: "recovery_first_frame",
                fields: [
                    "sessionID": sessionID,
                    "hostID": context?.hostID ?? hostID ?? Diagnostics.noDataValue,
                    "reason": recoveryEvent.reason,
                    "recoveryToFirstFrameMs": String(format: "%.2f", recoveryEvent.elapsedMs),
                    "staticDesktop": recoveryEvent.staticDesktop ? "true" : "false",
                ]
            )
        }
        latestFigures = nextFigures
        if publishesUIState && figures != nextFigures && (figures == nil || now - lastFiguresPublish >= Self.minimumPublishInterval) {
            figures = nextFigures
            lastFiguresPublish = now
        }
        let hasWindowCadenceSamples = counters.shown > 0 && counters.cadenceCount > 0
        guard measured, timelineRing.count == Self.spans else {
            publishDiagnosticsMetrics(
                nextFigures,
                windowDeviceMs: windowDeviceMs,
                windowRemoteMs: windowRemoteMs,
                hasCadenceSamples: hasWindowCadenceSamples,
                statistics: statistics,
                context: context,
                sessionCounters: sessionCounters
            )
            return
        }

        var spanAdded = false
        let currentIndex: Int
        if timelineCount == 0 {
            timelineHead = 0
            timelineCount = 1
            currentIndex = 0
            timelineRing[0] = Span()
            spanAdded = true
        } else {
            let tailIndex = (timelineHead + timelineCount - 1) % Self.spans
            if timelineRing[tailIndex].seconds >= Self.spanSeconds {
                if timelineCount == Self.spans {
                    runningStutters -= timelineRing[timelineHead].stutters
                    timelineHead = (timelineHead + 1) % Self.spans
                } else {
                    timelineCount += 1
                }
                currentIndex = (timelineHead + timelineCount - 1) % Self.spans
                timelineRing[currentIndex] = Span()
                spanAdded = true
            } else {
                currentIndex = tailIndex
            }
        }

        let prevStutters = timelineRing[currentIndex].stutters
        let prevLateness = timelineRing[currentIndex].lateness
        let addedStutters = max(counters.hitches, losses)
        let elapsedSeconds = max(1, min(Self.spanSeconds, Int(elapsed.rounded())))
        timelineRing[currentIndex].seconds += elapsedSeconds
        timelineRing[currentIndex].stutters += addedStutters
        runningStutters += addedStutters
        if let lateness = counters.lateness {
            timelineRing[currentIndex].lateness = max(timelineRing[currentIndex].lateness ?? 0, lateness)
        }

        if spanAdded || timelineRing[currentIndex].stutters != prevStutters || timelineRing[currentIndex].lateness != prevLateness {
            timelineDirty = true
        }
        if publishesUIState {
            if stutters != runningStutters && now - lastTimelinePublish >= Self.minimumPublishInterval {
                stutters = runningStutters
            }
            if timelineDirty && (timeline.isEmpty || now - lastTimelinePublish >= Self.minimumPublishInterval) {
                publishTimeline()
                if stutters != runningStutters {
                    stutters = runningStutters
                }
                timelineDirty = false
                lastTimelinePublish = now
            }
        }
        publishDiagnosticsMetrics(
            nextFigures,
            windowDeviceMs: windowDeviceMs,
            windowRemoteMs: windowRemoteMs,
            hasCadenceSamples: hasWindowCadenceSamples,
            statistics: statistics,
            context: context,
            sessionCounters: sessionCounters
        )
    }

    private func resetMonotonicCounters() {
        firCountCounter = MonotonicCounter<Int64>()
        videoLossesCounter = MonotonicCounter<Int64>()
        videoLatePacketsCounter = MonotonicCounter<Int64>()
        droppedFramesCounter = MonotonicCounter<Int>()
        lateDroppedFramesCounter = MonotonicCounter<Int>()
        decodedFramesCounter = MonotonicCounter<Int>()
        previousMonotonicDecodedFrames = nil
    }

    private func resetFreezeAttribution() {
        freezeAttribution.withLock { $0 = FreezeAttribution() }
    }

    private func updateFreezeAttribution(context: SampleContext?, statistics: SessionStatistics) {
        let scheduledQueueDepth = context?.scheduledQueueDepth
        let jitterHoldMs = Self.finiteNonnegative(context?.jitterHoldMs)
        let owrdMs = Self.finiteNonnegative(statistics.video?.oneWayDelayMilliseconds)
        let remoteMs = Self.finiteNonnegative(remoteMilliseconds)
        let deviceMs = Self.finiteNonnegative(deviceMilliseconds)
        freezeAttribution.withLock { attribution in
            attribution.scheduledQueueDepth = scheduledQueueDepth
            attribution.jitterHoldMs = jitterHoldMs
            attribution.owrdMs = owrdMs
            attribution.remoteMs = remoteMs
            attribution.deviceMs = deviceMs
        }
    }

    private nonisolated static func finiteNonnegative(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    private func publishDiagnosticsMetrics(
        _ figures: Figures,
        windowDeviceMs: Double?,
        windowRemoteMs: Double?,
        hasCadenceSamples: Bool,
        statistics: SessionStatistics,
        context: SampleContext?,
        sessionCounters: SessionCounterSnapshot
    ) {
        guard diagnostics.isEnabled else { return }
        let resolvedHostID = context?.hostID ?? hostID
        for freeze in figures.longFreezeEvents {
            diagnostics.recordStallFreezeEvent(freeze, sessionID: sessionID, hostID: resolvedHostID)
        }
        diagnostics.storeSessionMetrics(
            DiagnosticSessionMetrics(
                sessionID: sessionID,
                hostID: resolvedHostID,
                title: sessionTitle,
                startedAt: sessionStartedAt,
                updatedAt: Date(),
                monotonicMs: max(0, Int64(ProcessInfo.processInfo.systemUptime * 1000)),
                readyFPS: figures.readyPerSecond,
                shownFPS: figures.shownPerSecond,
                decodedFPS: figures.decodedPerSecond,
                presentedFPS: figures.presentedPerSecond,
                frameIntervalP95Ms: figures.frameIntervalP95Milliseconds,
                expectedFrameIntervalMs: figures.expectedFrameIntervalMilliseconds,
                bitsPerSecond: figures.bitsPerSecond,
                encoding: context?.videoCodec ?? figures.encoding,
                videoCodec: context?.videoCodec,
                pixelFormat: context?.pixelFormat,
                networkQuality: context?.networkQuality,
                videoMode: context?.videoMode,
                bands: context?.bands,
                networkMs: figures.networkMilliseconds,
                remoteMs: windowRemoteMs,
                deviceMs: windowDeviceMs,
                loss: figures.loss,
                stutters: runningStutters,
                firCount: sessionCounters.firCount,
                videoLosses: sessionCounters.videoLosses,
                videoLatePackets: sessionCounters.videoLatePackets,
                owrdMs: statistics.video?.oneWayDelayMilliseconds,
                jitterHoldMs: context?.jitterHoldMs,
                baselineDriftMs: context?.baselineDriftMs,
                jitterQuantileMs: context?.jitterQuantileMs,
                scheduledQueueDepth: context?.scheduledQueueDepth,
                drawableWaitMs: context?.drawableWaitMs,
                droppedFrames: sessionCounters.droppedFrames,
                lateDroppedFrames: sessionCounters.lateDroppedFrames,
                receivedFrames: figures.totalReceivedFrames,
                presentedFrames: figures.totalPresentedFrames,
                judderCount: hasCadenceSamples ? figures.judderCount : nil,
                cadenceHitPercent: hasCadenceSamples ? figures.cadenceHitPercent : nil,
                recoveryToFirstFrameMs: figures.recoveryToFirstFrameMilliseconds,
                recoveryReason: figures.recoveryReason,
                recoveryStaticDesktop: figures.recoveryStaticDesktop,
                audioTargetMs: context?.audioTargetMs,
                audioSlackMs: context?.audioSlackMs,
                audioUnderruns: context?.audioUnderruns,
                audioSkips: context?.audioSkips,
                audioConceals: context?.audioConceals,
                audioLostPackets: context?.audioLostPackets,
                viewportWidth: context?.viewportWidth,
                viewportHeight: context?.viewportHeight,
                negotiatedWidth: context?.negotiatedWidth,
                negotiatedHeight: context?.negotiatedHeight,
                negotiatedDensity: context?.negotiatedDensity,
                connectionMode: context?.connectionMode,
                networkPath: context?.networkPath ?? context?.connectionMode,
                remoteProtocol: context?.remoteProtocol,
                activeMaxStallMs: figures.activeMaxStallMilliseconds,
                activeMaxExcessStallMs: figures.windowMaxExcessStallMilliseconds,
                rttProxyMs: context?.rttProxyMs ?? statistics.roundTripMilliseconds,
                wakeUnlockPhase: context?.wakeUnlockPhase,
                portraitDockMode: context?.portraitDockMode,
                longFreezeEvents: figures.longFreezeEvents.isEmpty ? nil : figures.longFreezeEvents
            )
        )
    }

    private func publishTimeline() {
        var snapshot: [Span] = []
        snapshot.reserveCapacity(timelineCount)
        let firstCount = min(timelineCount, Self.spans - timelineHead)
        snapshot.append(contentsOf: timelineRing[timelineHead..<(timelineHead + firstCount)])
        let remaining = timelineCount - firstCount
        if remaining > 0 {
            snapshot.append(contentsOf: timelineRing[0..<remaining])
        }
        timeline = snapshot
    }
}
