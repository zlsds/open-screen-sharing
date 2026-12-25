import Foundation

nonisolated struct PresentedFPSWindow: Sendable {
    nonisolated struct Sample: Equatable, Sendable {
        let monotonicNanos: UInt64
        let cumulativeFrames: UInt64
    }

    static let defaultWindowDuration: TimeInterval = 1.0
    static let defaultSampleInterval: TimeInterval = 0.2
    static let defaultCapacity: Int = 8

    let windowNanos: UInt64
    let capacity: Int

    private nonisolated struct DelayTotals: Equatable, Sendable {
        let run: Int
        let deviceSeconds: Double
        let deviceCount: UInt64
        let remoteSeconds: Double
        let remoteCount: UInt64
    }

    private var ring: [Sample]
    private var head: Int = 0
    private var count: Int = 0
    private var currentRun: Int?
    private var lastDelayTotals: DelayTotals?
    private var lastValidRemoteMs: Double?
    private var lastValidDeviceMs: Double?
    private(set) var currentFPS: Double?

    init(
        windowDuration: TimeInterval = Self.defaultWindowDuration,
        sampleInterval: TimeInterval = Self.defaultSampleInterval,
        capacity: Int? = nil
    ) {
        let clampedWindow = windowDuration.isFinite && windowDuration > 0 ? windowDuration : Self.defaultWindowDuration
        let clampedInterval = sampleInterval.isFinite && sampleInterval > 0 ? sampleInterval : Self.defaultSampleInterval
        self.windowNanos = UInt64((clampedWindow * 1_000_000_000.0).rounded())
        let computedCapacity = max(4, Int(ceil(clampedWindow / max(clampedInterval, 0.05))) + 2)
        self.capacity = max(4, capacity ?? computedCapacity)
        self.ring = Array(repeating: Sample(monotonicNanos: 0, cumulativeFrames: 0), count: self.capacity)
    }

    mutating func reset() {
        head = 0
        count = 0
        currentRun = nil
        lastDelayTotals = nil
        lastValidRemoteMs = nil
        lastValidDeviceMs = nil
        currentFPS = nil
    }

    /// Records a monotonic sample of cumulative presented frames.
    /// Returns the updated sliding-window FPS, or `nil` until at least two distinct
    /// monotonic samples exist in the current run.
    @discardableResult
    mutating func record(
        run: Int,
        cumulativeFrames: UInt64,
        monotonicNanos: UInt64
    ) -> Double? {
        if let activeRun = currentRun, activeRun != run {
            reset()
        }
        currentRun = run

        if count > 0 {
            let newestIndex = (head + count - 1) % capacity
            let newest = ring[newestIndex]
            if monotonicNanos < newest.monotonicNanos || cumulativeFrames < newest.cumulativeFrames {
                reset()
                currentRun = run
            } else if monotonicNanos == newest.monotonicNanos {
                ring[newestIndex] = Sample(
                    monotonicNanos: monotonicNanos,
                    cumulativeFrames: max(newest.cumulativeFrames, cumulativeFrames)
                )
                recomputeCurrentFPS()
                return currentFPS
            }
        }

        let sample = Sample(monotonicNanos: monotonicNanos, cumulativeFrames: cumulativeFrames)
        if count == capacity {
            ring[head] = sample
            head = (head + 1) % capacity
        } else {
            let writeIndex = (head + count) % capacity
            ring[writeIndex] = sample
            count += 1
        }

        while count > 2 {
            let oldest = ring[head]
            if monotonicNanos &- oldest.monotonicNanos > windowNanos {
                head = (head + 1) % capacity
                count -= 1
            } else {
                break
            }
        }

        recomputeCurrentFPS()
        return currentFPS
    }

    private mutating func recomputeCurrentFPS() {
        guard count >= 2 else {
            currentFPS = nil
            return
        }
        let oldest = ring[head]
        let newest = ring[(head + count - 1) % capacity]
        let deltaNanos = newest.monotonicNanos &- oldest.monotonicNanos
        guard deltaNanos > 0 else {
            currentFPS = nil
            return
        }
        let deltaFrames = newest.cumulativeFrames &- oldest.cumulativeFrames
        if deltaFrames == 0 {
            currentFPS = 0.0
            return
        }
        let fps = (Double(deltaFrames) * 1_000_000_000.0) / Double(deltaNanos)
        currentFPS = (fps.isFinite && fps >= 0) ? fps : nil
    }

    /// Computes the freshest sub-window mean remote/device delay (in ms) from monotonic
    /// cumulative delay counters since the previous 200ms HUD sample in the same run.
    /// Retains the latest valid same-run values across static ticks (zero new frames),
    /// and clears/returns `nil` on baseline, run change, or counter reset (never crosses runs).
    mutating func recordDelayTotals(
        run: Int,
        deviceSeconds: Double,
        deviceCount: UInt64,
        remoteSeconds: Double,
        remoteCount: UInt64
    ) -> (remoteMs: Double?, deviceMs: Double?) {
        let next = DelayTotals(
            run: run,
            deviceSeconds: deviceSeconds,
            deviceCount: deviceCount,
            remoteSeconds: remoteSeconds,
            remoteCount: remoteCount
        )
        defer { lastDelayTotals = next }
        guard let previous = lastDelayTotals,
              previous.run == run,
              deviceCount >= previous.deviceCount,
              remoteCount >= previous.remoteCount
        else {
            lastValidRemoteMs = nil
            lastValidDeviceMs = nil
            return (nil, nil)
        }
        let deltaDeviceCount = deviceCount - previous.deviceCount
        if deltaDeviceCount > 0 {
            let deltaDeviceSeconds = deviceSeconds - previous.deviceSeconds
            let meanMs = (deltaDeviceSeconds / Double(deltaDeviceCount)) * 1000.0
            lastValidDeviceMs = (meanMs.isFinite && meanMs >= 0) ? meanMs : nil
        }
        let deltaRemoteCount = remoteCount - previous.remoteCount
        if deltaRemoteCount > 0 {
            let deltaRemoteSeconds = remoteSeconds - previous.remoteSeconds
            let meanMs = (deltaRemoteSeconds / Double(deltaRemoteCount)) * 1000.0
            lastValidRemoteMs = (meanMs.isFinite && meanMs >= 0) ? meanMs : nil
        }
        return (lastValidRemoteMs, lastValidDeviceMs)
    }

    static func resolvedNetworkMilliseconds(
        latestNetworkMs: Double?,
        sampleSequence: UInt64,
        requiredSequenceExclusive: UInt64
    ) -> Double? {
        guard sampleSequence > requiredSequenceExclusive,
              let latestNetworkMs,
              latestNetworkMs.isFinite,
              latestNetworkMs >= 0
        else { return nil }
        return latestNetworkMs
    }

    static func formattedIntegerFPS(_ fps: Double?) -> Int? {
        guard let fps, fps.isFinite, fps >= 0 else { return nil }
        let maxDisplay = Double(Int.max / 2)
        return Int(min(fps.rounded(), maxDisplay))
    }

    static func formatFPSText(_ fps: Double?) -> String {
        guard let rounded = formattedIntegerFPS(fps) else { return "--" }
        return "\(rounded)"
    }

    static func formatFPSText(_ roundedFPS: Int?) -> String {
        guard let roundedFPS, roundedFPS >= 0 else { return "--" }
        return "\(roundedFPS)"
    }

    static func estimatedDelayMilliseconds(
        networkMs: Double?,
        remoteMs: Double?,
        deviceMs: Double?
    ) -> Double? {
        guard let networkMs, networkMs.isFinite, networkMs >= 0,
              let remoteMs, remoteMs.isFinite, remoteMs >= 0,
              let deviceMs, deviceMs.isFinite, deviceMs >= 0
        else { return nil }
        let total = networkMs + remoteMs + deviceMs
        return (total.isFinite && total >= 0) ? total : nil
    }

    static func delayDisplayBucket(_ delayMs: Double?) -> Int? {
        guard let delayMs, delayMs.isFinite, delayMs >= 0 else { return nil }
        if delayMs < 1.0 { return 0 }
        let maxDisplay = Double(Int.max / 2)
        return Int(min(delayMs.rounded(), maxDisplay))
    }

    static func formatDelayText(_ delayMs: Double?) -> String {
        guard let delayMs, delayMs.isFinite, delayMs >= 0 else { return "--" }
        return delayMs < 1.0 ? "~<1 ms" : String(format: "~%.0f ms", delayMs)
    }

    static func shouldSample(
        isHUDVisible: Bool,
        isConnected: Bool,
        isSceneInBackground: Bool,
        isScreenVisible: Bool
    ) -> Bool {
        isHUDVisible && isConnected && !isSceneInBackground && isScreenVisible
    }
}
