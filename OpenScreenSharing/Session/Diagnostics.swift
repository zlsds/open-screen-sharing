import Atomics
import Dispatch
import Foundation
import os
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

nonisolated struct DiagnosticEvent: Codable, Identifiable, Sendable, Equatable {
    let id: UInt64
    let timestamp: Date
    let uptimeMs: Int64
    let category: String
    let event: String
    let fields: [String: String]
}

nonisolated struct DiagnosticLogEntry: Codable, Identifiable, Sendable, Equatable {
    let id: UInt64
    let timestamp: Date
    let level: Int32
    let message: String
}

nonisolated struct DiagnosticLongFreezeEvent: Codable, Sendable, Equatable {
    let timestamp: Date
    let monotonicMs: Int64
    let excessStallMs: Double
    let presentDeltaMs: Double?
    let captureDeltaMs: Double?
    let thresholdMs: Double
    let queuedBacklog: Bool
    var scheduledQueueDepth: Int? = nil
    var semaphoreTimeouts: UInt64? = nil
    var drawableUnavailable: UInt64? = nil
    var renderRetries: UInt64? = nil
    var maxDrawableWaitMs: Double? = nil
    var jitterHoldMs: Double? = nil
    var owrdMs: Double? = nil
    var remoteMs: Double? = nil
    var deviceMs: Double? = nil
}

nonisolated struct DiagnosticSessionMetrics: Codable, Sendable, Equatable {
    var sessionID: String
    var hostID: String? = nil
    var title: String
    var startedAt: Date? = nil
    var updatedAt: Date
    var monotonicMs: Int64? = nil
    var readyFPS: Double?
    var shownFPS: Double?
    var decodedFPS: Double? = nil
    var presentedFPS: Double? = nil
    var frameIntervalP95Ms: Double? = nil
    var expectedFrameIntervalMs: Double? = nil
    var bitsPerSecond: Double?
    var encoding: String?
    var videoCodec: String? = nil
    var pixelFormat: String? = nil
    var networkQuality: String? = nil
    var videoMode: String? = nil
    var bands: Int? = nil
    var networkMs: Double?
    var remoteMs: Double?
    var deviceMs: Double?
    var loss: Double?
    var stutters: Int
    var firCount: Int64? = nil
    var videoLosses: Int64? = nil
    var videoLatePackets: Int64? = nil
    var owrdMs: Double? = nil
    var jitterHoldMs: Double? = nil
    var baselineDriftMs: Double? = nil
    var jitterQuantileMs: Double? = nil
    var scheduledQueueDepth: Int? = nil
    var drawableWaitMs: Double? = nil
    var droppedFrames: Int? = nil
    var lateDroppedFrames: Int? = nil
    var receivedFrames: Int? = nil
    var presentedFrames: Int? = nil
    var judderCount: Int? = nil
    var cadenceHitPercent: Double? = nil
    var recoveryToFirstFrameMs: Double? = nil
    var recoveryReason: String? = nil
    var recoveryStaticDesktop: Bool? = nil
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
    var activeMaxStallMs: Double? = nil
    var activeMaxExcessStallMs: Double? = nil
    var rttProxyMs: Double? = nil
    var wakeUnlockPhase: String? = nil
    var portraitDockMode: String? = nil
    var longFreezeEvents: [DiagnosticLongFreezeEvent]? = nil
    var missingMetrics: [String]? = nil
}

nonisolated struct DiagnosticSessionEnrichment: Sendable, Equatable {
    var hostID: String? = nil
    var startedAt: Date? = nil
    var monotonicMs: Int64? = nil
    var viewportWidth: Double? = nil
    var viewportHeight: Double? = nil
    var negotiatedWidth: Int? = nil
    var negotiatedHeight: Int? = nil
    var negotiatedDensity: Double? = nil
    var connectionMode: String? = nil
    var networkPath: String? = nil
    var remoteProtocol: String? = nil
    var activeMaxStallMs: Double? = nil
    var rttProxyMs: Double? = nil
    var wakeUnlockPhase: String? = nil
    var portraitDockMode: String? = nil
}

nonisolated struct PersistedLatestSessionSummary: Codable, Sendable, Equatable {
    let generatedAt: Date
    let appVersion: String
    let appBuild: String
    let deviceModel: String
    let osVersion: String
    let collectEnabled: Bool
    let isActive: Bool
    let endedAt: Date?
    let session: DiagnosticSessionMetrics
}

nonisolated struct PersistedSessionSummaryLine: Codable, Sendable, Equatable {
    let kind: String
    let generatedAt: Date
    let appVersion: String
    let appBuild: String
    let deviceModel: String
    let osVersion: String
    let endedAt: Date
    let session: DiagnosticSessionMetrics
}

nonisolated struct DiagnosticSnapshot: Codable, Sendable {
    let generatedAt: Date
    let appVersion: String
    let appBuild: String
    let deviceModel: String
    let osVersion: String
    let collectEnabled: Bool
    let liveServerRunning: Bool
    let sessions: [DiagnosticSessionMetrics]
    let events: [DiagnosticEvent]
    let logs: [DiagnosticLogEntry]
}

nonisolated final class Diagnostics: @unchecked Sendable {
    static let shared = Diagnostics()

    private static let maxEvents = 512
    private static let maxLogs = 512
    private static let maxFinalizedSessionIDs = 256
    private static let maxFieldLength = 512
    static let noDataValue = "no_data"
    static let defaultMaxFileBytes: UInt64 = 2 * 1024 * 1024
    static let defaultMaxBackupFiles = 2
    static let defaultMaxSessionsFileBytes: UInt64 = 512 * 1024
    static let defaultMaxRolledSessions = 64
    static let defaultSessionSummaryPersistInterval: TimeInterval = 15.0
    static let defaultStallSamplePersistInterval: TimeInterval = 0
    private static let maxLongFreezeEventsPerSample = 32
    private static let maxQueuedPersistenceLines = 2048
    private static let persistenceFlushThresholdBytes = 32 * 1024
    static let calmPersistenceFlushInterval: DispatchTimeInterval = .seconds(8)
    static let liveServerPersistenceFlushInterval: DispatchTimeInterval = .seconds(2)
    private static let sensitiveKeyFragments = [
        "password",
        "passwd",
        "pwd",
        "secret",
        "token",
        "credential",
        "authorization",
        "api_key",
        "apikey",
        "api-key",
        "cookie",
        "set-cookie",
        "clipboardtext",
        "clipboard_text",
        "clipboarddata",
        "clipboard_data",
        "clipboardcontent",
        "clipboard_content",
        "clipboardpayload",
        "clipboard_payload",
        "screenshot",
        "imagedata",
        "image_data",
        "plaintext",
        "plain_text",
    ]
    private static let allowedBooleanMetaKeys: Set<String> = [
        "hasboundcredential",
    ]
    private static let allowedBooleanMetaValues: Set<String> = ["true", "false"]
    private static let allowedConnectionModes: Set<String> = ["lan", "tailscale", "remote", "proxyTunnel"]
    private static let allowedRemoteProtocols: Set<String> = ["apple_vnc", "vnc", "rdp"]
    private static let allowedWakeUnlockPhases: Set<String> = [
        "idle",
        "waitingForSecureLoginReady",
        "authenticatingBiometrics",
        "passwordSubmitted",
        "unlockedConfirmed",
        "failed",
    ]
    private static let allowedPortraitDockModes: Set<String> = ["collapsed", "expanded", "keyboard", "other"]
    private static let allowedRecoveryReasons: Set<String> = ["connect", "reconnect", "path_switch", "renegotiation"]

    private static let bearerValueRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#
    )
    private static let credentialPairValueRegex = try! NSRegularExpression(
        pattern: #"(?i)(["']?\b(?:password|passwd|pwd|secret|token|authorization|api[_-]?key|credential|x-oss-token|cookie|set-cookie)\b["']?)(\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s,;}\]]+)"#
    )
    private static let userInfoURLValueRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s:@]+(?::[^/\s@]*)?)@"#
    )
    private static let dataImageValueRegex = try! NSRegularExpression(
        pattern: #"(?i)data:image/[a-z0-9.+-]+;base64,[A-Za-z0-9+/=_-]*"#
    )

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "OpenScreenSharing",
        category: "diagnostics"
    )

    static let protocolLogSubsystem = Bundle.main.bundleIdentifier ?? "io.nekohasekai.screensharing"
    static let protocolLogCategory = "biometric-protocol"
    private static let protocolLogger = Logger(
        subsystem: protocolLogSubsystem,
        category: protocolLogCategory
    )

    private static let unifiedProtocolEvents: Set<String> = [
        "display_lock_state_report",
        "keyboard_source_state_report",
        "apple_status_report",
        "screen_lock_changed",
        "secure_input_entered",
        "secure_input_exited",
        "manual_unlock_requested",
        "manual_unlock_blocked",
        "manual_keyboard_opened",
        "sheet_send_aborted_no_secure_input",
        "wake_shift_sent",
        "unlock_begin",
        "unlock_sent",
        "prompt_legacy_migration",
        "prompt_unlock_setup",
    ]

    private static let unifiedProtocolBooleanKeys: Set<String> = [
        "onConsole",
        "screenLockedBitmask",
        "hasVirtual",
        "clientInitiated",
        "changed",
        "secureInput",
        "screenLocked",
        "freshFrame",
        "secureEpochMatch",
        "hasBoundCredential",
        "legacyNeedsLink",
        "trusted",
        "connected",
        "controlling",
        "visible",
        "competingPrompt",
        "bioEnabled",
        "bioAvailable",
        "fromMenu",
        "locked",
        "hasSavedUnlock",
        "atomicDisplaysPacket",
    ]

    private static let unifiedProtocolSources: Set<String> = [
        "apple_displays",
        "rdp_displays",
        "standard_displays",
        "unknown_displays",
        "apple_keyboard_source",
        "apple_status",
        "auto_locked_epoch",
        "manual_verified",
        "unlock_sheet",
    ]

    private static let unifiedProtocolLockStates: Set<String> = [
        "unknown",
        "unlocked",
        "locked",
    ]

    private static let unifiedProtocolKnownnessValues: Set<String> = [
        "bitmask_locked",
        "unconfirmed_or_unlocked",
        "non_apple_or_unknown",
    ]

    private static let unifiedProtocolAppleStatusNames: Set<String> = [
        "session-ending",
        "pasteboard-changed",
        "pasteboard-needs-data",
        "heartbeat",
        "displays-sleep",
        "displays-wake",
        "connection-paused",
        "connection-resumed",
        "control-allowed",
        "observe-only",
        "pointer-hidden",
        "pointer-shown",
        "busy-cursor-start",
        "busy-cursor-end",
        "user-session-changed",
    ]

    private static let unifiedProtocolMissingGates: Set<String> = [
        "disconnected",
        "observeOnly",
        "biometricUnlockDisabled",
        "biometricHardwareUnavailable",
        "notVisible",
        "competingPrompt",
        "untrustedPeer",
        "alreadySubmitted",
        "lockStateUnconfirmed",
        "awaitingFreshPostLockFrame",
        "passwordFieldNotReady",
        "legacyPasswordNeedsLink",
        "noBoundPassword",
    ]

    private static let unifiedProtocolAllowedKeys: Set<String> = unifiedProtocolBooleanKeys.union([
        "source",
        "version",
        "sessionStateHex",
        "knownness",
        "displayCount",
        "flagsHex",
        "code",
        "name",
        "lockState",
        "lockEpoch",
        "missingGates",
        "epoch",
    ])

    private static let defaultDirectoryURL = AppDirectory.caches.appendingPathComponent("Diagnostics", isDirectory: true)

    private nonisolated struct RingBuffer<Element> {
        private let capacity: Int
        private var storage: [Element?] = []
        private var head = 0
        private(set) var count = 0

        init(capacity: Int) {
            self.capacity = max(1, capacity)
        }

        mutating func append(_ element: Element) {
            if storage.isEmpty {
                storage = Array(repeating: nil, count: capacity)
            }
            if count == capacity {
                storage[head] = element
                head = (head + 1) % capacity
            } else {
                storage[(head + count) % capacity] = element
                count += 1
            }
        }

        func recent(limit: Int) -> [Element] {
            guard count > 0, limit > 0 else { return [] }
            let take = min(limit, count)
            let startOffset = count - take
            var result: [Element] = []
            result.reserveCapacity(take)
            for offset in 0..<take {
                let index = (head + startOffset + offset) % capacity
                if let item = storage[index] {
                    result.append(item)
                }
            }
            return result
        }

        mutating func removeAll() {
            storage.removeAll(keepingCapacity: false)
            head = 0
            count = 0
        }
    }

    private nonisolated struct State {
        var nextEventID: UInt64 = 1
        var nextLogID: UInt64 = 1
        var clearGeneration: UInt64 = 0
        var events = RingBuffer<DiagnosticEvent>(capacity: Diagnostics.maxEvents)
        var logs = RingBuffer<DiagnosticLogEntry>(capacity: Diagnostics.maxLogs)
        var sessions: [String: DiagnosticSessionMetrics] = [:]
        var lastStallSamples: [String: DiagnosticSessionMetrics] = [:]
        var finalizedSessionIDs: Set<String> = []
        var finalizedSessionOrder: [String] = []

        mutating func markSessionFinalized(_ key: String) -> Bool {
            guard finalizedSessionIDs.insert(key).inserted else { return false }
            finalizedSessionOrder.append(key)
            if finalizedSessionOrder.count > Diagnostics.maxFinalizedSessionIDs {
                let evicted = finalizedSessionOrder.removeFirst()
                finalizedSessionIDs.remove(evicted)
            }
            return true
        }
    }

    private nonisolated struct PersistedEventLine: Encodable, Sendable {
        let kind: String
        let id: UInt64
        let timestamp: Date
        let uptimeMs: Int64
        let category: String
        let event: String
        let fields: [String: String]
    }

    private nonisolated struct PersistedLogLine: Encodable, Sendable {
        let kind: String
        let id: UInt64
        let timestamp: Date
        let level: Int32
        let message: String
    }

    private nonisolated struct PersistedStallSampleLine: Encodable, Sendable {
        let kind: String
        let sessionStatus: String
        let timestamp: Date
        let startedAt: Date?
        let monotonicMs: Int64
        let sessionID: String
        let hostID: String?
        let `protocol`: String?
        let networkPath: String?
        let codec: String?
        let width: Int?
        let height: Int?
        let fps: Double?
        let readyFPS: Double?
        let decodedFPS: Double?
        let presentedFPS: Double?
        let frameIntervalP95Ms: Double?
        let expectedIntervalMs: Double?
        let activeMaxExcessStallMs: Double?
        let activeMaxStallMs: Double?
        let longFreezeCount: Int
        let longFreezeEvents: [DiagnosticLongFreezeEvent]?
        let droppedFrames: Int?
        let lateDroppedFrames: Int?
        let receivedFrames: Int?
        let presentedFrames: Int?
        let recoveryToFirstFrameMs: Double?
        let recoveryReason: String?
        let recoveryStaticDesktop: Bool?
        let stutters: Int
        let bitsPerSecond: Double?
        let rttMs: Double?
        let networkMs: Double?
        let remoteMs: Double?
        let deviceMs: Double?
        let jitterHoldMs: Double?
        let scheduledQueueDepth: Int?
        let loss: Double?
        let missingMetrics: [String]
        let noDataSentinel: String
    }

    private let directoryURL: URL
    private let currentLogURL: URL
    private let backupLogURL: URL
    private let latestSessionURL: URL
    private let sessionsLogURL: URL
    private let maxFileBytes: UInt64
    private let maxBackupFiles: Int
    private let maxSessionsFileBytes: UInt64
    private let maxRolledSessions: Int
    private let sessionSummaryPersistInterval: TimeInterval
    private let stallSamplePersistInterval: TimeInterval
    private let enabledFlag = ManagedAtomic<Bool>(false)
    private let liveServerFlag = ManagedAtomic<Bool>(false)
    private let queuedPersistenceLines = ManagedAtomic<Int>(0)
    private let launchUptime = ProcessInfo.processInfo.systemUptime
    private let state = LockedState(initialState: State())
    private let ioQueue = DispatchQueue(label: "io.nekohasekai.screensharing.diagnostics.io", qos: .utility)
    private var ioEncoder: JSONEncoder?
    private var ioSortedEncoder: JSONEncoder?
    private var ioFileHandle: FileHandle?
    private var ioFileSize: UInt64 = 0
    private var ioDirectoryCreated = false
    private var ioBuffer = Data()
    private var ioFlushWorkItem: DispatchWorkItem?
    private var ioLastSessionSummaryWriteAt: TimeInterval = -.infinity
    private var ioLastStallSampleWriteAt: [String: TimeInterval] = [:]
    private var ioPendingLatestSummary: PersistedLatestSessionSummary?
    private var ioLifecycleObservers: [any NSObjectProtocol] = []

    convenience init() {
        self.init(directoryURL: Self.defaultDirectoryURL)
    }

    init(
        directoryURL: URL,
        sessionSummaryPersistInterval: TimeInterval = Diagnostics.defaultSessionSummaryPersistInterval,
        stallSamplePersistInterval: TimeInterval = Diagnostics.defaultStallSamplePersistInterval,
        maxFileBytes: UInt64 = Diagnostics.defaultMaxFileBytes,
        maxBackupFiles: Int = Diagnostics.defaultMaxBackupFiles,
        maxSessionsFileBytes: UInt64 = Diagnostics.defaultMaxSessionsFileBytes,
        maxRolledSessions: Int = Diagnostics.defaultMaxRolledSessions,
        registersLifecycleObservers: Bool = true
    ) {
        self.directoryURL = directoryURL
        currentLogURL = directoryURL.appendingPathComponent("session.jsonl", isDirectory: false)
        backupLogURL = directoryURL.appendingPathComponent("session.1.jsonl", isDirectory: false)
        latestSessionURL = directoryURL.appendingPathComponent("latest-session.json", isDirectory: false)
        sessionsLogURL = directoryURL.appendingPathComponent("sessions.jsonl", isDirectory: false)
        self.sessionSummaryPersistInterval = max(0, sessionSummaryPersistInterval)
        self.stallSamplePersistInterval = max(0, stallSamplePersistInterval)
        self.maxFileBytes = max(256, maxFileBytes)
        self.maxBackupFiles = max(1, maxBackupFiles)
        self.maxSessionsFileBytes = max(256, maxSessionsFileBytes)
        self.maxRolledSessions = max(1, maxRolledSessions)

        ioQueue.async { [self] in
            self.reconcileStaleActiveSessionOnIOQueue()
        }

        guard registersLifecycleObservers else { return }
        let center = NotificationCenter.default
        #if os(iOS)
        let backgroundObserver = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.flushPersistenceSync()
        }
        let terminateObserver = center.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.finalizeAllActiveSessions(sync: true)
        }
        ioLifecycleObservers = [backgroundObserver, terminateObserver]
        #elseif os(macOS)
        let terminateObserver = center.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.finalizeAllActiveSessions(sync: true)
        }
        ioLifecycleObservers = [terminateObserver]
        #endif
    }

    deinit {
        for observer in ioLifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        ioLifecycleObservers.removeAll()
        ioFlushWorkItem?.cancel()
        ioFlushWorkItem = nil
        if let handle = ioFileHandle {
            try? handle.close()
            ioFileHandle = nil
        }
    }

    var isEnabled: Bool {
        get { enabledFlag.load(ordering: .relaxed) }
        set {
            let previous = enabledFlag.exchange(newValue, ordering: .relaxed)
            if previous && !newValue {
                flushPersistenceAsync()
            }
        }
    }

    var isLiveServerRunning: Bool {
        get { liveServerFlag.load(ordering: .relaxed) }
        set { liveServerFlag.store(newValue, ordering: .relaxed) }
    }

    var currentPersistenceFlushInterval: DispatchTimeInterval {
        isLiveServerRunning ? Self.liveServerPersistenceFlushInterval : Self.calmPersistenceFlushInterval
    }

    static func record(category: String, event: String, fields: [String: String] = [:]) {
        shared.recordEvent(category: category, event: event, fields: fields)
    }

    static func recordLog(level: Int32, message: String) {
        shared.recordLogEntry(level: level, message: message)
    }

    static func updateSessionMetrics(_ metrics: DiagnosticSessionMetrics) {
        shared.storeSessionMetrics(metrics)
    }

    static func enrichSessionMetrics(_ enrichment: DiagnosticSessionEnrichment, sessionID: String, title: String) {
        shared.applySessionEnrichment(enrichment, sessionID: sessionID, title: title)
    }

    static func finalizeSessionMetrics(sessionID: String) {
        shared.deleteSessionMetrics(sessionID: sessionID)
    }

    static func removeSessionMetrics(sessionID: String) {
        finalizeSessionMetrics(sessionID: sessionID)
    }

    func snapshot() -> DiagnosticSnapshot {
        let now = Date()
        let collectEnabled = isEnabled
        let liveServerRunning = isLiveServerRunning
        let (rawSessions, events, logs) = state.withLock { state -> ([DiagnosticSessionMetrics], [DiagnosticEvent], [DiagnosticLogEntry]) in
            (
                Array(state.sessions.values),
                state.events.recent(limit: Self.maxEvents),
                state.logs.recent(limit: Self.maxLogs)
            )
        }
        let sessions = rawSessions.sorted { lhs, rhs in
            if lhs.title != rhs.title {
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            return lhs.sessionID < rhs.sessionID
        }
        return DiagnosticSnapshot(
            generatedAt: now,
            appVersion: Self.appVersion,
            appBuild: Self.appBuild,
            deviceModel: DeviceModel.identifier,
            osVersion: Self.osVersion,
            collectEnabled: collectEnabled,
            liveServerRunning: liveServerRunning,
            sessions: sessions,
            events: events,
            logs: logs
        )
    }

    func recentEvents(limit: Int = 200) -> [DiagnosticEvent] {
        state.withLock { $0.events.recent(limit: limit) }
    }

    func recentLogs(limit: Int = 200) -> [DiagnosticLogEntry] {
        state.withLock { $0.logs.recent(limit: limit) }
    }

    func exportReportText() -> String {
        let snap = snapshot()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var lines: [String] = []
        lines.reserveCapacity(240)
        lines.append("Open Screen Sharing Diagnostics")
        lines.append("Generated: \(formatter.string(from: snap.generatedAt))")
        lines.append("App: \(snap.appVersion) (\(snap.appBuild))")
        lines.append("Device: \(snap.deviceModel)")
        lines.append("OS: \(snap.osVersion)")
        lines.append("Collection Enabled: \(snap.collectEnabled ? "yes" : "no")")
        lines.append("Live Server Running: \(snap.liveServerRunning ? "yes" : "no")")

        lines.append("")
        lines.append("== Active Sessions (\(snap.sessions.count)) ==")
        if snap.sessions.isEmpty {
            lines.append("(none)")
        } else {
            for session in snap.sessions {
                let title = session.title.isEmpty ? "(untitled)" : session.title
                var parts: [String] = ["\(title) [\(session.sessionID)]"]
                if let hostID = session.hostID, !hostID.isEmpty {
                    parts.append("host=\(hostID)")
                } else {
                    parts.append("host=\(Self.noDataValue)")
                }
                if let codec = session.videoCodec, !codec.isEmpty {
                    parts.append("codec=\(codec)")
                } else if let encoding = session.encoding, !encoding.isEmpty {
                    parts.append("enc=\(encoding)")
                }
                if let pixelFormat = session.pixelFormat, !pixelFormat.isEmpty {
                    parts.append("pixfmt=\(pixelFormat)")
                }
                if let networkQuality = session.networkQuality, !networkQuality.isEmpty {
                    parts.append("netq=\(networkQuality)")
                }
                if let videoMode = session.videoMode, !videoMode.isEmpty {
                    parts.append("mode=\(videoMode)")
                }
                if let bands = session.bands {
                    parts.append("bands=\(bands)")
                }
                if let ready = session.readyFPS {
                    parts.append(String(format: "ready=%.1ffps", ready))
                }
                if let shown = session.shownFPS {
                    parts.append(String(format: "shown=%.1ffps", shown))
                }
                if let decoded = session.decodedFPS {
                    parts.append(String(format: "dec=%.1ffps", decoded))
                }
                if let presented = session.presentedFPS {
                    parts.append(String(format: "pres=%.1ffps", presented))
                }
                if let p95 = session.frameIntervalP95Ms {
                    parts.append(String(format: "p95Int=%.1fms", p95))
                }
                if let bps = session.bitsPerSecond {
                    if bps >= 1_000_000 {
                        parts.append(String(format: "rate=%.2fMbps", bps / 1_000_000))
                    } else {
                        parts.append(String(format: "rate=%.0fkbps", bps / 1_000))
                    }
                }
                if let net = session.networkMs {
                    parts.append(String(format: "net=%.1fms", net))
                }
                if let remote = session.remoteMs {
                    parts.append(String(format: "remote=%.1fms", remote))
                }
                if let device = session.deviceMs {
                    parts.append(String(format: "dev=%.1fms", device))
                }
                if let loss = session.loss {
                    parts.append(String(format: "loss=%.2f%%", loss * 100))
                }
                parts.append("stutters=\(session.stutters)")
                if let firCount = session.firCount {
                    parts.append("fir=\(firCount)")
                }
                if let videoLosses = session.videoLosses {
                    parts.append("vloss=\(videoLosses)")
                }
                if let videoLatePackets = session.videoLatePackets {
                    parts.append("vlate=\(videoLatePackets)")
                }
                if let owrdMs = session.owrdMs {
                    parts.append(String(format: "owrd=%.1fms", owrdMs))
                }
                if let jitterHoldMs = session.jitterHoldMs {
                    parts.append(String(format: "jhold=%.1fms", jitterHoldMs))
                }
                if let drawableWaitMs = session.drawableWaitMs {
                    parts.append(String(format: "dwait=%.2fms", drawableWaitMs))
                }
                if let droppedFrames = session.droppedFrames {
                    parts.append("dropped=\(droppedFrames)")
                }
                if let lateDroppedFrames = session.lateDroppedFrames {
                    parts.append("lateDrop=\(lateDroppedFrames)")
                }
                if let recoveryMs = session.recoveryToFirstFrameMs {
                    if let reason = session.recoveryReason, !reason.isEmpty {
                        let staticSuffix = (session.recoveryStaticDesktop == true) ? ":static" : ""
                        parts.append(String(format: "rec=%.1fms(%@%@)", recoveryMs, reason, staticSuffix))
                    } else {
                        parts.append(String(format: "rec=%.1fms", recoveryMs))
                    }
                }
                if let judderCount = session.judderCount {
                    parts.append("judder=\(judderCount)")
                }
                if let cadenceHitPercent = session.cadenceHitPercent {
                    parts.append(String(format: "cadence=%.1f%%", cadenceHitPercent))
                }
                if let audioTargetMs = session.audioTargetMs {
                    parts.append(String(format: "atgt=%.1fms", audioTargetMs))
                }
                if let audioSlackMs = session.audioSlackMs {
                    parts.append(String(format: "aslk=%.1fms", audioSlackMs))
                }
                if let audioUnderruns = session.audioUnderruns {
                    parts.append("aund=\(audioUnderruns)")
                }
                if let audioSkips = session.audioSkips {
                    parts.append("askp=\(audioSkips)")
                }
                if let audioConceals = session.audioConceals {
                    parts.append("acnc=\(audioConceals)")
                }
                if let audioLostPackets = session.audioLostPackets {
                    parts.append("alost=\(audioLostPackets)")
                }
                if let vpW = session.viewportWidth, let vpH = session.viewportHeight {
                    parts.append(String(format: "vp=%.0fx%.0f", vpW, vpH))
                }
                if let negW = session.negotiatedWidth, let negH = session.negotiatedHeight {
                    if let density = session.negotiatedDensity {
                        parts.append(String(format: "neg=%dx%d@%.2gx", negW, negH, density))
                    } else {
                        parts.append("neg=\(negW)x\(negH)")
                    }
                }
                if let connectionMode = session.connectionMode, !connectionMode.isEmpty {
                    parts.append("conn=\(connectionMode)")
                }
                if let remoteProtocol = session.remoteProtocol, !remoteProtocol.isEmpty {
                    parts.append("proto=\(remoteProtocol)")
                }
                if let activeMaxExcessStallMs = session.activeMaxExcessStallMs {
                    parts.append(String(format: "excessStall=%.1fms", activeMaxExcessStallMs))
                }
                if let activeMaxStallMs = session.activeMaxStallMs {
                    parts.append(String(format: "stall=%.1fms", activeMaxStallMs))
                }
                if let expectedInterval = session.expectedFrameIntervalMs {
                    parts.append(String(format: "expected=%.1fms", expectedInterval))
                }
                if let receivedFrames = session.receivedFrames {
                    parts.append("rxFrames=\(receivedFrames)")
                }
                if let presentedFrames = session.presentedFrames {
                    parts.append("shownFrames=\(presentedFrames)")
                }
                if let freezes = session.longFreezeEvents, !freezes.isEmpty {
                    parts.append("freezes=\(freezes.count)")
                }
                if let networkPath = session.networkPath, !networkPath.isEmpty {
                    parts.append("netPath=\(networkPath)")
                }
                if let missing = session.missingMetrics, !missing.isEmpty {
                    parts.append("no_data=[\(missing.joined(separator: ","))]")
                }
                if let rttProxyMs = session.rttProxyMs {
                    parts.append(String(format: "rtt=%.1fms", rttProxyMs))
                }
                if let wakeUnlockPhase = session.wakeUnlockPhase, !wakeUnlockPhase.isEmpty {
                    parts.append("wake=\(wakeUnlockPhase)")
                }
                if let portraitDockMode = session.portraitDockMode, !portraitDockMode.isEmpty {
                    parts.append("dock=\(portraitDockMode)")
                }
                parts.append("updated=\(formatter.string(from: session.updatedAt))")
                lines.append(parts.joined(separator: " "))
            }
        }

        let recentEvents = Array(snap.events.suffix(100))
        lines.append("")
        lines.append("== Recent Events (\(recentEvents.count) of \(snap.events.count)) ==")
        if recentEvents.isEmpty {
            lines.append("(none)")
        } else {
            for item in recentEvents {
                let ts = formatter.string(from: item.timestamp)
                let fieldsSummary = Self.formatFields(item.fields)
                if fieldsSummary.isEmpty {
                    lines.append("\(ts) +\(item.uptimeMs)ms [\(item.category)] \(item.event)")
                } else {
                    lines.append("\(ts) +\(item.uptimeMs)ms [\(item.category)] \(item.event) \(fieldsSummary)")
                }
            }
        }

        let recentLogs = Array(snap.logs.suffix(100))
        lines.append("")
        lines.append("== Recent Libsharing Logs (\(recentLogs.count) of \(snap.logs.count)) ==")
        if recentLogs.isEmpty {
            lines.append("(none)")
        } else {
            for entry in recentLogs {
                let ts = formatter.string(from: entry.timestamp)
                lines.append("\(ts) [L\(entry.level)] \(entry.message)")
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    func exportJSONData() -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(snapshot())
    }

    func logFileURL() -> URL {
        flushPersistenceSync()
        return currentLogURL
    }

    func latestSessionFileURL() -> URL {
        flushPersistenceSync()
        return latestSessionURL
    }

    func sessionsLogFileURL() -> URL {
        flushPersistenceSync()
        return sessionsLogURL
    }

    func flushPersistenceAsync() {
        ioQueue.async { [self] in
            self.flushBufferOnIOQueue()
            self.flushPendingLatestSessionOnIOQueue(force: true)
        }
    }

    func flushPersistenceSync() {
        ioQueue.sync { [self] in
            self.flushBufferOnIOQueue()
            self.flushPendingLatestSessionOnIOQueue(force: true)
        }
    }

    func clear() {
        state.withLock { state in
            state.clearGeneration &+= 1
            state.events.removeAll()
            state.logs.removeAll()
            state.sessions.removeAll()
            state.lastStallSamples.removeAll()
            state.finalizedSessionIDs.removeAll()
            state.finalizedSessionOrder.removeAll()
        }
        ioQueue.async { [self] in
            self.ioFlushWorkItem?.cancel()
            self.ioFlushWorkItem = nil
            self.ioBuffer.removeAll(keepingCapacity: true)
            self.ioPendingLatestSummary = nil
            self.ioLastSessionSummaryWriteAt = -.infinity
            self.ioLastStallSampleWriteAt.removeAll(keepingCapacity: false)
            self.closeIOFileHandle(flush: false)
            let fileManager = FileManager.default
            try? fileManager.removeItem(at: self.currentLogURL)
            for index in 1...self.maxBackupFiles {
                try? fileManager.removeItem(at: self.backupLogURL(index: index))
            }
            try? fileManager.removeItem(at: self.latestSessionURL)
            try? fileManager.removeItem(at: self.sessionsLogURL)
        }
    }

    func recordEvent(category: String, event: String, fields: [String: String] = [:]) {
        if let unifiedLine = Self.formatUnifiedProtocolLogLine(category: category, event: event, fields: fields) {
            Self.protocolLogger.notice("\(unifiedLine, privacy: .public)")
        }
        guard isEnabled else { return }
        let safeCategory = Self.truncate(category, maxLength: 128)
        let safeEvent = Self.truncate(event, maxLength: 128)
        let safeFields = Self.sanitizeFields(fields)
        let now = Date()
        let uptimeMs = max(0, Int64((ProcessInfo.processInfo.systemUptime - launchUptime) * 1000))

        let (entry, clearGeneration) = state.withLock { state -> (DiagnosticEvent, UInt64) in
            let id = state.nextEventID
            state.nextEventID &+= 1
            let item = DiagnosticEvent(
                id: id,
                timestamp: now,
                uptimeMs: uptimeMs,
                category: safeCategory,
                event: safeEvent,
                fields: safeFields
            )
            state.events.append(item)
            return (item, state.clearGeneration)
        }

        let fieldsText = Self.formatFields(safeFields)
        if fieldsText.isEmpty {
            Self.logger.info("[\(safeCategory, privacy: .public)] \(safeEvent, privacy: .public)")
        } else {
            Self.logger.info("[\(safeCategory, privacy: .public)] \(safeEvent, privacy: .public) \(fieldsText, privacy: .public)")
        }

        let line = PersistedEventLine(
            kind: "event",
            id: entry.id,
            timestamp: entry.timestamp,
            uptimeMs: entry.uptimeMs,
            category: entry.category,
            event: entry.event,
            fields: entry.fields
        )
        enqueuePersistence(
            line,
            clearGeneration: clearGeneration,
            flushImmediately: Self.shouldFlushEventImmediately(event: entry.event)
        )
    }

    private func recordLogEntry(level: Int32, message: String) {
        guard isEnabled else { return }
        let safeMessage = Self.sanitizeText(message, maxLength: Self.maxFieldLength)
        let now = Date()

        let (entry, clearGeneration) = state.withLock { state -> (DiagnosticLogEntry, UInt64) in
            let id = state.nextLogID
            state.nextLogID &+= 1
            let item = DiagnosticLogEntry(
                id: id,
                timestamp: now,
                level: level,
                message: safeMessage
            )
            state.logs.append(item)
            return (item, state.clearGeneration)
        }

        let line = PersistedLogLine(
            kind: "log",
            id: entry.id,
            timestamp: entry.timestamp,
            level: entry.level,
            message: entry.message
        )
        enqueuePersistence(line, clearGeneration: clearGeneration, flushImmediately: level >= 8)
    }

    private func enqueuePersistence<T: Encodable & Sendable>(
        _ line: T,
        clearGeneration: UInt64,
        flushImmediately: Bool = false
    ) {
        let queued = queuedPersistenceLines.wrappingIncrementThenLoad(ordering: .acquiringAndReleasing)
        if queued > Self.maxQueuedPersistenceLines {
            queuedPersistenceLines.wrappingDecrement(ordering: .releasing)
            return
        }
        ioQueue.async { [self] in
            defer { self.queuedPersistenceLines.wrappingDecrement(ordering: .releasing) }
            guard self.state.withLock({ $0.clearGeneration }) == clearGeneration else { return }
            self.appendJSONLineOnIOQueue(line, flushImmediately: flushImmediately)
        }
    }

    func recordStallFreezeEvent(
        _ freeze: DiagnosticLongFreezeEvent,
        sessionID: String,
        hostID: String?
    ) {
        guard isEnabled else { return }
        let safeSessionID = Self.sanitizeText(sessionID, maxLength: 128)
        let safeHostID = Self.sanitizeHostID(hostID) ?? Self.noDataValue
        var fields: [String: String] = [
            "sessionID": safeSessionID,
            "hostID": safeHostID,
            "excessStallMs": String(format: "%.2f", freeze.excessStallMs),
            "thresholdMs": String(format: "%.1f", freeze.thresholdMs),
            "monotonicMs": "\(freeze.monotonicMs)",
            "queuedBacklog": freeze.queuedBacklog ? "true" : "false",
        ]
        if let presentDeltaMs = freeze.presentDeltaMs, presentDeltaMs.isFinite {
            fields["presentDeltaMs"] = String(format: "%.2f", presentDeltaMs)
        }
        if let captureDeltaMs = freeze.captureDeltaMs, captureDeltaMs.isFinite {
            fields["captureDeltaMs"] = String(format: "%.2f", captureDeltaMs)
        }
        if let scheduledQueueDepth = freeze.scheduledQueueDepth {
            fields["scheduledQueueDepth"] = "\(scheduledQueueDepth)"
        }
        if let semaphoreTimeouts = freeze.semaphoreTimeouts {
            fields["semaphoreTimeouts"] = "\(semaphoreTimeouts)"
        }
        if let drawableUnavailable = freeze.drawableUnavailable {
            fields["drawableUnavailable"] = "\(drawableUnavailable)"
        }
        if let renderRetries = freeze.renderRetries {
            fields["renderRetries"] = "\(renderRetries)"
        }
        if let maxDrawableWaitMs = freeze.maxDrawableWaitMs, maxDrawableWaitMs.isFinite {
            fields["maxDrawableWaitMs"] = String(format: "%.2f", maxDrawableWaitMs)
        }
        if let jitterHoldMs = freeze.jitterHoldMs, jitterHoldMs.isFinite {
            fields["jitterHoldMs"] = String(format: "%.2f", jitterHoldMs)
        }
        if let owrdMs = freeze.owrdMs, owrdMs.isFinite {
            fields["owrdMs"] = String(format: "%.2f", owrdMs)
        }
        if let remoteMs = freeze.remoteMs, remoteMs.isFinite {
            fields["remoteMs"] = String(format: "%.2f", remoteMs)
        }
        if let deviceMs = freeze.deviceMs, deviceMs.isFinite {
            fields["deviceMs"] = String(format: "%.2f", deviceMs)
        }
        recordEvent(category: "stall", event: "long_freeze", fields: fields)
    }

    func storeSessionMetrics(_ metrics: DiagnosticSessionMetrics) {
        guard isEnabled else { return }
        let key = Self.sanitizeText(metrics.sessionID, maxLength: 128)
        let nowMonotonicMs = max(0, Int64(ProcessInfo.processInfo.systemUptime * 1000))
        let result = state.withLock { state -> (summary: DiagnosticSessionMetrics, sample: DiagnosticSessionMetrics, UInt64)? in
            guard !state.finalizedSessionIDs.contains(key) else { return nil }
            let previous = state.sessions[key]
            let safeHostID = Self.sanitizeHostID(metrics.hostID) ?? previous?.hostID
            let safeConnectionMode = Self.sanitizeAllowed(metrics.connectionMode, in: Self.allowedConnectionModes) ?? previous?.connectionMode
            let safeNetworkPath = Self.sanitizeAllowed(metrics.networkPath, in: Self.allowedConnectionModes) ?? safeConnectionMode ?? previous?.networkPath
            let safeFreezes = metrics.longFreezeEvents.map { Array($0.suffix(Self.maxLongFreezeEventsPerSample)) }
            var sample = DiagnosticSessionMetrics(
                sessionID: key,
                hostID: safeHostID,
                title: Self.sanitizeText(metrics.title, maxLength: 256),
                startedAt: metrics.startedAt ?? previous?.startedAt,
                updatedAt: metrics.updatedAt,
                monotonicMs: metrics.monotonicMs ?? nowMonotonicMs,
                readyFPS: Self.finite(metrics.readyFPS),
                shownFPS: Self.finite(metrics.shownFPS),
                decodedFPS: Self.finite(metrics.decodedFPS),
                presentedFPS: Self.finite(metrics.presentedFPS),
                frameIntervalP95Ms: Self.finite(metrics.frameIntervalP95Ms),
                expectedFrameIntervalMs: Self.finite(metrics.expectedFrameIntervalMs),
                bitsPerSecond: Self.finite(metrics.bitsPerSecond),
                encoding: metrics.encoding.map { Self.sanitizeText($0, maxLength: 128) },
                videoCodec: metrics.videoCodec.map { Self.sanitizeText($0, maxLength: 128) },
                pixelFormat: metrics.pixelFormat.map { Self.sanitizeText($0, maxLength: 32) },
                networkQuality: metrics.networkQuality.map { Self.sanitizeText($0, maxLength: 64) },
                videoMode: metrics.videoMode.map { Self.sanitizeText($0, maxLength: 64) },
                bands: metrics.bands,
                networkMs: Self.finite(metrics.networkMs),
                remoteMs: Self.finite(metrics.remoteMs),
                deviceMs: Self.finite(metrics.deviceMs),
                loss: Self.finite(metrics.loss),
                stutters: metrics.stutters,
                firCount: metrics.firCount,
                videoLosses: metrics.videoLosses,
                videoLatePackets: metrics.videoLatePackets,
                owrdMs: Self.finite(metrics.owrdMs),
                jitterHoldMs: Self.finite(metrics.jitterHoldMs),
                baselineDriftMs: Self.finite(metrics.baselineDriftMs),
                jitterQuantileMs: Self.finite(metrics.jitterQuantileMs),
                scheduledQueueDepth: metrics.scheduledQueueDepth,
                drawableWaitMs: Self.finite(metrics.drawableWaitMs),
                droppedFrames: metrics.droppedFrames,
                lateDroppedFrames: metrics.lateDroppedFrames,
                receivedFrames: metrics.receivedFrames,
                presentedFrames: metrics.presentedFrames,
                judderCount: metrics.judderCount,
                cadenceHitPercent: Self.finite(metrics.cadenceHitPercent),
                recoveryToFirstFrameMs: Self.finite(metrics.recoveryToFirstFrameMs) ?? previous?.recoveryToFirstFrameMs,
                recoveryReason: Self.sanitizeAllowed(metrics.recoveryReason, in: Self.allowedRecoveryReasons) ?? previous?.recoveryReason,
                recoveryStaticDesktop: metrics.recoveryStaticDesktop ?? previous?.recoveryStaticDesktop,
                audioTargetMs: Self.finite(metrics.audioTargetMs),
                audioSlackMs: Self.finite(metrics.audioSlackMs),
                audioUnderruns: metrics.audioUnderruns,
                audioSkips: metrics.audioSkips,
                audioConceals: metrics.audioConceals,
                audioLostPackets: metrics.audioLostPackets,
                viewportWidth: Self.finite(metrics.viewportWidth) ?? previous?.viewportWidth,
                viewportHeight: Self.finite(metrics.viewportHeight) ?? previous?.viewportHeight,
                negotiatedWidth: metrics.negotiatedWidth ?? previous?.negotiatedWidth,
                negotiatedHeight: metrics.negotiatedHeight ?? previous?.negotiatedHeight,
                negotiatedDensity: Self.finite(metrics.negotiatedDensity) ?? previous?.negotiatedDensity,
                connectionMode: safeConnectionMode,
                networkPath: safeNetworkPath,
                remoteProtocol: Self.sanitizeAllowed(metrics.remoteProtocol, in: Self.allowedRemoteProtocols) ?? previous?.remoteProtocol,
                activeMaxStallMs: Self.finite(metrics.activeMaxStallMs),
                activeMaxExcessStallMs: Self.finite(metrics.activeMaxExcessStallMs),
                rttProxyMs: Self.finite(metrics.rttProxyMs),
                wakeUnlockPhase: Self.sanitizeAllowed(metrics.wakeUnlockPhase, in: Self.allowedWakeUnlockPhases) ?? previous?.wakeUnlockPhase,
                portraitDockMode: Self.sanitizeAllowed(metrics.portraitDockMode, in: Self.allowedPortraitDockModes) ?? previous?.portraitDockMode,
                longFreezeEvents: safeFreezes
            )
            sample.missingMetrics = Self.computeMissingMetrics(for: sample)
            var summary = sample
            summary.activeMaxStallMs = Self.maxFinite(previous?.activeMaxStallMs, sample.activeMaxStallMs)
            summary.activeMaxExcessStallMs = Self.maxFinite(previous?.activeMaxExcessStallMs, sample.activeMaxExcessStallMs)
            if sample.activeMaxExcessStallMs == nil && summary.activeMaxExcessStallMs != nil {
                summary.missingMetrics = Self.computeMissingMetrics(for: summary)
            }
            state.sessions[key] = summary
            state.lastStallSamples[key] = sample
            return (summary, sample, state.clearGeneration)
        }
        guard let (summary, sample, clearGeneration) = result else { return }
        enqueueLatestSessionSummary(summary, isActive: true, endedAt: nil, clearGeneration: clearGeneration, force: false)
        enqueueStallSampleLine(sample, sessionStatus: "active", clearGeneration: clearGeneration, force: !(sample.longFreezeEvents?.isEmpty ?? true))
    }

    func applySessionEnrichment(_ enrichment: DiagnosticSessionEnrichment, sessionID: String, title: String) {
        guard isEnabled else { return }
        let key = Self.sanitizeText(sessionID, maxLength: 128)
        let safeTitle = Self.sanitizeText(title, maxLength: 256)
        let now = Date()
        let nowMonotonicMs = max(0, Int64(ProcessInfo.processInfo.systemUptime * 1000))
        let result = state.withLock { state -> (DiagnosticSessionMetrics, UInt64)? in
            guard !state.finalizedSessionIDs.contains(key) else { return nil }
            var entry = state.sessions[key] ?? DiagnosticSessionMetrics(
                sessionID: key,
                title: safeTitle,
                updatedAt: now,
                stutters: 0
            )
            if !safeTitle.isEmpty {
                entry.title = safeTitle
            }
            if let hostID = Self.sanitizeHostID(enrichment.hostID) {
                entry.hostID = hostID
            }
            if let startedAt = enrichment.startedAt {
                entry.startedAt = entry.startedAt ?? startedAt
            }
            entry.updatedAt = now
            entry.monotonicMs = enrichment.monotonicMs ?? nowMonotonicMs
            entry.viewportWidth = Self.finite(enrichment.viewportWidth)
            entry.viewportHeight = Self.finite(enrichment.viewportHeight)
            entry.negotiatedWidth = enrichment.negotiatedWidth
            entry.negotiatedHeight = enrichment.negotiatedHeight
            entry.negotiatedDensity = Self.finite(enrichment.negotiatedDensity)
            entry.connectionMode = Self.sanitizeAllowed(enrichment.connectionMode, in: Self.allowedConnectionModes)
            entry.networkPath = Self.sanitizeAllowed(enrichment.networkPath, in: Self.allowedConnectionModes) ?? entry.connectionMode
            entry.remoteProtocol = Self.sanitizeAllowed(enrichment.remoteProtocol, in: Self.allowedRemoteProtocols)
            entry.activeMaxStallMs = Self.maxFinite(entry.activeMaxStallMs, Self.finite(enrichment.activeMaxStallMs))
            entry.rttProxyMs = Self.finite(enrichment.rttProxyMs)
            entry.wakeUnlockPhase = Self.sanitizeAllowed(enrichment.wakeUnlockPhase, in: Self.allowedWakeUnlockPhases)
            entry.portraitDockMode = Self.sanitizeAllowed(enrichment.portraitDockMode, in: Self.allowedPortraitDockModes)
            entry.missingMetrics = Self.computeMissingMetrics(for: entry)
            state.sessions[key] = entry
            return (entry, state.clearGeneration)
        }
        guard let (updated, clearGeneration) = result else { return }
        enqueueLatestSessionSummary(updated, isActive: true, endedAt: nil, clearGeneration: clearGeneration, force: false)
    }

    func deleteSessionMetrics(sessionID: String) {
        let key = Self.sanitizeText(sessionID, maxLength: 128)
        let shouldPersist = isEnabled
        let (removed, lastSample, didFinalize, clearGeneration) = state.withLock {
            state -> (DiagnosticSessionMetrics?, DiagnosticSessionMetrics?, Bool, UInt64) in
            let item = state.sessions.removeValue(forKey: key)
            let sample = state.lastStallSamples.removeValue(forKey: key)
            let didFinalize = state.markSessionFinalized(key)
            return (item, sample, didFinalize, state.clearGeneration)
        }
        if shouldPersist, didFinalize, let removed {
            let endedAt = Date()
            enqueueStallSampleLine(lastSample ?? removed, sessionStatus: "ended", clearGeneration: clearGeneration, force: true)
            enqueueEndedSessionSummary(removed, endedAt: endedAt, clearGeneration: clearGeneration)
        }
        flushPersistenceAsync()
    }

    func finalizeAllActiveSessions(sync: Bool = false) {
        let shouldPersist = isEnabled
        let (entries, clearGeneration) = state.withLock {
            state -> ([(session: DiagnosticSessionMetrics, sample: DiagnosticSessionMetrics?)], UInt64) in
            guard !state.sessions.isEmpty else {
                return ([], state.clearGeneration)
            }
            var finalized: [(DiagnosticSessionMetrics, DiagnosticSessionMetrics?)] = []
            finalized.reserveCapacity(state.sessions.count)
            for (key, item) in state.sessions {
                let sample = state.lastStallSamples.removeValue(forKey: key)
                if state.markSessionFinalized(key) {
                    finalized.append((item, sample))
                }
            }
            state.sessions.removeAll(keepingCapacity: false)
            return (finalized, state.clearGeneration)
        }
        if shouldPersist, !entries.isEmpty {
            let endedAt = Date()
            for (session, sample) in entries {
                enqueueStallSampleLine(sample ?? session, sessionStatus: "ended", clearGeneration: clearGeneration, force: true)
                enqueueEndedSessionSummary(session, endedAt: endedAt, clearGeneration: clearGeneration)
            }
        }
        if sync {
            flushPersistenceSync()
        } else {
            flushPersistenceAsync()
        }
    }

    private func reconcileStaleActiveSessionOnIOQueue() {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: latestSessionURL.path),
            let data = try? Data(contentsOf: latestSessionURL)
        else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let existing = try? decoder.decode(PersistedLatestSessionSummary.self, from: data),
            existing.isActive
        else { return }

        let sessionID = existing.session.sessionID
        let shouldReconcile = state.withLock { state -> Bool in
            !state.sessions.keys.contains(sessionID) && !state.finalizedSessionIDs.contains(sessionID)
        }
        guard shouldReconcile else { return }

        let endedAt = existing.endedAt ?? existing.session.updatedAt
        let finalizedLatest = PersistedLatestSessionSummary(
            generatedAt: existing.generatedAt,
            appVersion: existing.appVersion,
            appBuild: existing.appBuild,
            deviceModel: existing.deviceModel,
            osVersion: existing.osVersion,
            collectEnabled: existing.collectEnabled,
            isActive: false,
            endedAt: endedAt,
            session: existing.session
        )
        let encoder = makeSortedEncoder()
        if let encoded = try? encoder.encode(finalizedLatest) {
            try? encoded.write(to: latestSessionURL, options: .atomic)
        }

        // Append to rolled sessions.jsonl if not already present.
        var alreadyRolled = false
        if fileManager.fileExists(atPath: sessionsLogURL.path),
            let existingSessionsData = try? Data(contentsOf: sessionsLogURL)
        {
            let lines = existingSessionsData.split(separator: 0x0A, omittingEmptySubsequences: true)
            for lineData in lines.suffix(8) {
                if let parsed = try? decoder.decode(PersistedSessionSummaryLine.self, from: Data(lineData)),
                    parsed.session.sessionID == sessionID
                {
                    alreadyRolled = true
                    break
                }
            }
        }
        if !alreadyRolled {
            let rolled = PersistedSessionSummaryLine(
                kind: "session",
                generatedAt: endedAt,
                appVersion: existing.appVersion,
                appBuild: existing.appBuild,
                deviceModel: existing.deviceModel,
                osVersion: existing.osVersion,
                endedAt: endedAt,
                session: existing.session
            )
            appendRolledSessionLineOnIOQueue(rolled)
        }
    }

    private func enqueueStallSampleLine(
        _ session: DiagnosticSessionMetrics,
        sessionStatus: String,
        clearGeneration: UInt64,
        force: Bool
    ) {
        let monotonicMs = session.monotonicMs ?? max(0, Int64(ProcessInfo.processInfo.systemUptime * 1000))
        let missing = session.missingMetrics ?? Self.computeMissingMetrics(for: session)
        let freezes = session.longFreezeEvents?.isEmpty == false ? session.longFreezeEvents : nil
        let sample = PersistedStallSampleLine(
            kind: "stall_sample",
            sessionStatus: sessionStatus,
            timestamp: session.updatedAt,
            startedAt: session.startedAt,
            monotonicMs: monotonicMs,
            sessionID: session.sessionID,
            hostID: session.hostID,
            protocol: session.remoteProtocol,
            networkPath: session.networkPath ?? session.connectionMode,
            codec: session.videoCodec ?? session.encoding,
            width: session.negotiatedWidth,
            height: session.negotiatedHeight,
            fps: session.shownFPS,
            readyFPS: session.readyFPS,
            decodedFPS: session.decodedFPS,
            presentedFPS: session.presentedFPS,
            frameIntervalP95Ms: session.frameIntervalP95Ms,
            expectedIntervalMs: session.expectedFrameIntervalMs,
            activeMaxExcessStallMs: session.activeMaxExcessStallMs,
            activeMaxStallMs: session.activeMaxStallMs,
            longFreezeCount: freezes?.count ?? 0,
            longFreezeEvents: freezes,
            droppedFrames: session.droppedFrames,
            lateDroppedFrames: session.lateDroppedFrames,
            receivedFrames: session.receivedFrames,
            presentedFrames: session.presentedFrames,
            recoveryToFirstFrameMs: session.recoveryToFirstFrameMs,
            recoveryReason: session.recoveryReason,
            recoveryStaticDesktop: session.recoveryStaticDesktop,
            stutters: session.stutters,
            bitsPerSecond: session.bitsPerSecond,
            rttMs: session.rttProxyMs,
            networkMs: session.networkMs,
            remoteMs: session.remoteMs,
            deviceMs: session.deviceMs,
            jitterHoldMs: session.jitterHoldMs,
            scheduledQueueDepth: session.scheduledQueueDepth,
            loss: session.loss,
            missingMetrics: missing,
            noDataSentinel: Self.noDataValue
        )
        let queued = queuedPersistenceLines.wrappingIncrementThenLoad(ordering: .acquiringAndReleasing)
        if queued > Self.maxQueuedPersistenceLines {
            queuedPersistenceLines.wrappingDecrement(ordering: .releasing)
            return
        }
        ioQueue.async { [self] in
            defer { self.queuedPersistenceLines.wrappingDecrement(ordering: .releasing) }
            guard self.state.withLock({ $0.clearGeneration }) == clearGeneration else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if !force, self.stallSamplePersistInterval > 0 {
                if let last = self.ioLastStallSampleWriteAt[sample.sessionID],
                    (now - last) < self.stallSamplePersistInterval
                {
                    return
                }
            }
            if sessionStatus == "ended" {
                self.ioLastStallSampleWriteAt.removeValue(forKey: sample.sessionID)
            } else {
                if self.ioLastStallSampleWriteAt.count >= Self.maxFinalizedSessionIDs {
                    self.ioLastStallSampleWriteAt.removeAll(keepingCapacity: false)
                }
                self.ioLastStallSampleWriteAt[sample.sessionID] = now
            }
            self.appendJSONLineOnIOQueue(sample, flushImmediately: force)
        }
    }

    private func enqueueLatestSessionSummary(
        _ session: DiagnosticSessionMetrics,
        isActive: Bool,
        endedAt: Date?,
        clearGeneration: UInt64,
        force: Bool
    ) {
        let summary = PersistedLatestSessionSummary(
            generatedAt: Date(),
            appVersion: Self.appVersion,
            appBuild: Self.appBuild,
            deviceModel: DeviceModel.identifier,
            osVersion: Self.osVersion,
            collectEnabled: isEnabled,
            isActive: isActive,
            endedAt: endedAt,
            session: session
        )
        ioQueue.async { [self] in
            guard self.state.withLock({ $0.clearGeneration }) == clearGeneration else { return }
            self.ioPendingLatestSummary = summary
            self.flushPendingLatestSessionOnIOQueue(force: force)
        }
    }

    private func enqueueEndedSessionSummary(
        _ session: DiagnosticSessionMetrics,
        endedAt: Date,
        clearGeneration: UInt64
    ) {
        let latest = PersistedLatestSessionSummary(
            generatedAt: endedAt,
            appVersion: Self.appVersion,
            appBuild: Self.appBuild,
            deviceModel: DeviceModel.identifier,
            osVersion: Self.osVersion,
            collectEnabled: isEnabled,
            isActive: false,
            endedAt: endedAt,
            session: session
        )
        let line = PersistedSessionSummaryLine(
            kind: "session",
            generatedAt: endedAt,
            appVersion: Self.appVersion,
            appBuild: Self.appBuild,
            deviceModel: DeviceModel.identifier,
            osVersion: Self.osVersion,
            endedAt: endedAt,
            session: session
        )
        ioQueue.async { [self] in
            guard self.state.withLock({ $0.clearGeneration }) == clearGeneration else { return }
            self.ioPendingLatestSummary = latest
            self.flushPendingLatestSessionOnIOQueue(force: true)
            self.appendRolledSessionLineOnIOQueue(line)
        }
    }

    private func ensureIODirectoryOnIOQueue() -> Bool {
        let fileManager = FileManager.default
        if !ioDirectoryCreated {
            do {
                if !fileManager.fileExists(atPath: directoryURL.path) {
                    try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                }
                ioDirectoryCreated = true
            } catch {
                return false
            }
        }
        return true
    }

    private func makeEncoder() -> JSONEncoder {
        if let existing = ioEncoder {
            return existing
        }
        let created = JSONEncoder()
        created.dateEncodingStrategy = .iso8601
        ioEncoder = created
        return created
    }

    private func makeSortedEncoder() -> JSONEncoder {
        if let existing = ioSortedEncoder {
            return existing
        }
        let created = JSONEncoder()
        created.dateEncodingStrategy = .iso8601
        created.outputFormatting = [.sortedKeys]
        ioSortedEncoder = created
        return created
    }

    private func flushPendingLatestSessionOnIOQueue(force: Bool) {
        guard let summary = ioPendingLatestSummary else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !force && (now - ioLastSessionSummaryWriteAt) < sessionSummaryPersistInterval {
            return
        }
        guard ensureIODirectoryOnIOQueue() else { return }
        let encoder = makeSortedEncoder()
        guard let data = try? encoder.encode(summary) else { return }
        do {
            try data.write(to: latestSessionURL, options: .atomic)
            ioLastSessionSummaryWriteAt = now
            ioPendingLatestSummary = nil
        } catch {
            ioDirectoryCreated = false
        }
    }

    private func appendRolledSessionLineOnIOQueue(_ line: PersistedSessionSummaryLine) {
        guard ensureIODirectoryOnIOQueue() else { return }
        let encoder = makeSortedEncoder()
        guard var encoded = try? encoder.encode(line) else { return }
        encoded.append(0x0A)

        // Single line itself must never exceed maxSessionsFileBytes.
        if UInt64(encoded.count) > maxSessionsFileBytes {
            return
        }

        let fileManager = FileManager.default
        var existingLines: [Data] = []
        if fileManager.fileExists(atPath: sessionsLogURL.path),
            let existing = try? Data(contentsOf: sessionsLogURL)
        {
            existingLines = existing.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
        }

        var nextLines: [Data] = existingLines
        nextLines.append(Data(encoded.dropLast(1)))

        if nextLines.count > maxRolledSessions {
            nextLines.removeFirst(nextLines.count - maxRolledSessions)
        }

        var totalBytes: UInt64 = nextLines.reduce(0) { $0 + UInt64($1.count + 1) }
        while nextLines.count > 1 && totalBytes > maxSessionsFileBytes {
            let dropped = nextLines.removeFirst()
            totalBytes -= UInt64(dropped.count + 1)
        }

        var payload = Data()
        payload.reserveCapacity(Int(totalBytes))
        for item in nextLines {
            payload.append(item)
            payload.append(0x0A)
        }

        do {
            try payload.write(to: sessionsLogURL, options: .atomic)
        } catch {
            ioDirectoryCreated = false
        }
    }

    private func closeIOFileHandle(flush: Bool = true) {
        if flush {
            flushBufferOnIOQueue()
        }
        if let handle = ioFileHandle {
            try? handle.close()
            ioFileHandle = nil
        }
        ioFileSize = 0
    }

    private func appendJSONLineOnIOQueue<T: Encodable>(_ value: T, flushImmediately: Bool) {
        let encoder = makeEncoder()
        guard let data = try? encoder.encode(value) else { return }
        if ioBuffer.isEmpty {
            ioBuffer.reserveCapacity(Self.persistenceFlushThresholdBytes)
        }
        ioBuffer.append(data)
        ioBuffer.append(0x0A)

        let flushThreshold = min(Self.persistenceFlushThresholdBytes, Int(min(maxFileBytes, UInt64(Int.max))))
        if flushImmediately || ioBuffer.count >= flushThreshold {
            flushBufferOnIOQueue()
        } else if ioFlushWorkItem == nil {
            let interval = currentPersistenceFlushInterval
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.ioFlushWorkItem = nil
                self.flushBufferOnIOQueue()
            }
            ioFlushWorkItem = workItem
            ioQueue.asyncAfter(deadline: .now() + interval, execute: workItem)
        }
    }

    private func flushBufferOnIOQueue() {
        ioFlushWorkItem?.cancel()
        ioFlushWorkItem = nil
        guard !ioBuffer.isEmpty else { return }

        let fileManager = FileManager.default
        guard ensureIODirectoryOnIOQueue() else {
            ioBuffer.removeAll(keepingCapacity: false)
            return
        }

        if ioFileHandle == nil {
            if !fileManager.fileExists(atPath: currentLogURL.path) {
                fileManager.createFile(atPath: currentLogURL.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: currentLogURL) else {
                ioDirectoryCreated = false
                ioBuffer.removeAll(keepingCapacity: false)
                return
            }
            do {
                ioFileSize = try handle.seekToEnd()
                ioFileHandle = handle
            } catch {
                try? handle.close()
                ioBuffer.removeAll(keepingCapacity: false)
                return
            }
        }

        let batchBytes = UInt64(ioBuffer.count)
        if ioFileSize > 0 && ioFileSize + batchBytes > maxFileBytes {
            closeIOFileHandle(flush: false)
            rotateLogFilesOnIOQueue(fileManager: fileManager)
            fileManager.createFile(atPath: currentLogURL.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: currentLogURL) else {
                ioDirectoryCreated = false
                ioBuffer.removeAll(keepingCapacity: false)
                return
            }
            ioFileHandle = handle
            ioFileSize = 0
        }

        do {
            try ioFileHandle?.write(contentsOf: ioBuffer)
            ioFileSize += batchBytes
        } catch {
            closeIOFileHandle(flush: false)
            ioDirectoryCreated = false
        }
        ioBuffer.removeAll(keepingCapacity: ioBuffer.count <= Self.persistenceFlushThresholdBytes * 2)
    }

    private func backupLogURL(index: Int) -> URL {
        directoryURL.appendingPathComponent("session.\(index).jsonl", isDirectory: false)
    }

    private func rotateLogFilesOnIOQueue(fileManager: FileManager) {
        let oldestURL = backupLogURL(index: maxBackupFiles)
        try? fileManager.removeItem(at: oldestURL)
        if maxBackupFiles > 1 {
            for index in stride(from: maxBackupFiles - 1, through: 1, by: -1) {
                let src = backupLogURL(index: index)
                if fileManager.fileExists(atPath: src.path) {
                    let dst = backupLogURL(index: index + 1)
                    try? fileManager.removeItem(at: dst)
                    try? fileManager.moveItem(at: src, to: dst)
                }
            }
        }
        if fileManager.fileExists(atPath: currentLogURL.path) {
            try? fileManager.removeItem(at: backupLogURL)
            try? fileManager.moveItem(at: currentLogURL, to: backupLogURL)
        }
    }

    private static func shouldFlushEventImmediately(event: String) -> Bool {
        let lowered = event.lowercased()
        return lowered.contains("disconnect")
            || lowered.contains("failed")
            || lowered.contains("error")
            || lowered.contains("crash")
            || lowered.contains("terminated")
    }

    static func formatUnifiedProtocolLogLine(
        category: String,
        event: String,
        fields: [String: String]
    ) -> String? {
        guard category == "biometric", unifiedProtocolEvents.contains(event) else {
            return nil
        }
        var parts: [String] = []
        parts.reserveCapacity(fields.count)
        for key in fields.keys.sorted() {
            guard unifiedProtocolAllowedKeys.contains(key), let rawValue = fields[key] else {
                continue
            }
            if key == "missingGates", rawValue.isEmpty {
                continue
            }
            let safeValue = validateUnifiedProtocolValue(forKey: key, value: rawValue) ?? "<redacted>"
            parts.append("\(key)=\(safeValue)")
        }
        if parts.isEmpty {
            return event
        }
        return "\(event) \(parts.joined(separator: " "))"
    }

    private static func isCanonicalDecimalUInt64(_ value: String, max: UInt64 = UInt64.max) -> Bool {
        guard !value.isEmpty, value.count <= 20, let parsed = UInt64(value), parsed <= max else {
            return false
        }
        return String(parsed) == value
    }

    private static func isCanonicalHexUInt32(_ value: String) -> Bool {
        guard value.hasPrefix("0x") else { return false }
        let hex = value.dropFirst(2)
        guard !hex.isEmpty, hex.count <= 8 else { return false }
        for scalar in hex.unicodeScalars {
            let v = scalar.value
            let isDigit = v >= 0x30 && v <= 0x39
            let isLowerHex = v >= 0x61 && v <= 0x66
            if !(isDigit || isLowerHex) {
                return false
            }
        }
        guard let parsed = UInt32(hex, radix: 16) else { return false }
        return String(parsed, radix: 16) == String(hex)
    }

    private static func validateUnifiedProtocolValue(forKey key: String, value: String) -> String? {
        if unifiedProtocolBooleanKeys.contains(key) {
            return (value == "true" || value == "false") ? value : nil
        }
        switch key {
        case "version", "code":
            return isCanonicalDecimalUInt64(value, max: UInt64(UInt16.max)) ? value : nil
        case "displayCount":
            return isCanonicalDecimalUInt64(value, max: 256) ? value : nil
        case "epoch":
            return isCanonicalDecimalUInt64(value) ? value : nil
        case "lockEpoch":
            if value == "none" { return value }
            return isCanonicalDecimalUInt64(value) ? value : nil
        case "sessionStateHex":
            return isCanonicalHexUInt32(value) ? value : nil
        case "flagsHex":
            if value == "unknown" { return value }
            return isCanonicalHexUInt32(value) ? value : nil
        case "source":
            return unifiedProtocolSources.contains(value) ? value : nil
        case "lockState":
            return unifiedProtocolLockStates.contains(value) ? value : nil
        case "knownness":
            return unifiedProtocolKnownnessValues.contains(value) ? value : nil
        case "name":
            if unifiedProtocolAppleStatusNames.contains(value) {
                return value
            }
            if value.hasPrefix("status("), value.hasSuffix(")") {
                let inner = String(value.dropFirst(7).dropLast())
                if isCanonicalDecimalUInt64(inner, max: UInt64(UInt16.max)) {
                    return value
                }
            }
            return nil
        case "missingGates":
            guard !value.isEmpty else { return nil }
            let tokens = value.split(separator: ",", omittingEmptySubsequences: false)
            guard !tokens.isEmpty, tokens.count <= unifiedProtocolMissingGates.count else { return nil }
            for token in tokens {
                guard unifiedProtocolMissingGates.contains(String(token)) else { return nil }
            }
            return value
        default:
            return nil
        }
    }

    private static func sanitizeFields(_ fields: [String: String]) -> [String: String] {
        guard !fields.isEmpty else { return [:] }
        var result: [String: String] = [:]
        result.reserveCapacity(fields.count)
        for (rawKey, rawValue) in fields {
            let key = truncate(rawKey, maxLength: 128)
            let lowered = key.lowercased()
            if allowedBooleanMetaKeys.contains(lowered), allowedBooleanMetaValues.contains(rawValue) {
                result[key] = rawValue
            } else if sensitiveKeyFragments.contains(where: { lowered.contains($0) }) {
                result[key] = "<redacted>"
            } else {
                result[key] = sanitizeText(rawValue, maxLength: maxFieldLength)
            }
        }
        return result
    }

    private static func sanitizeText(_ text: String, maxLength: Int) -> String {
        guard !text.isEmpty else { return text }
        let redacted = redactSensitiveValue(text)
        return truncate(redacted, maxLength: maxLength)
    }

    private static func sanitizeAllowed(_ value: String?, in allowlist: Set<String>) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return allowlist.contains(value) ? value : nil
    }

    private static func sanitizeHostID(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.lowercased() == noDataValue {
            return nil
        }
        if UUID(uuidString: trimmed) != nil {
            return trimmed.lowercased()
        }
        if trimmed.hasPrefix("host-") {
            let suffix = trimmed.dropFirst(5)
            if !suffix.isEmpty, suffix.count <= 32, suffix.allSatisfy({ $0.isHexDigit }) {
                return "host-" + suffix.lowercased()
            }
        }
        // Never persist raw hostnames, IPs, emails, or credential-bearing strings.
        return nil
    }

    static func computeMissingMetrics(for session: DiagnosticSessionMetrics) -> [String] {
        var missing: [String] = []
        if session.hostID == nil { missing.append("hostID") }
        if session.remoteProtocol == nil { missing.append("protocol") }
        if (session.networkPath ?? session.connectionMode) == nil { missing.append("networkPath") }
        if (session.videoCodec ?? session.encoding) == nil { missing.append("codec") }
        if session.negotiatedWidth == nil || session.negotiatedHeight == nil { missing.append("resolution") }
        if session.readyFPS == nil { missing.append("readyFPS") }
        if session.shownFPS == nil { missing.append("fps") }
        if session.expectedFrameIntervalMs == nil { missing.append("expectedIntervalMs") }
        if session.activeMaxExcessStallMs == nil { missing.append("activeMaxExcessStallMs") }
        if session.droppedFrames == nil { missing.append("droppedFrames") }
        if session.receivedFrames == nil { missing.append("receivedFrames") }
        if session.presentedFrames == nil { missing.append("presentedFrames") }
        if session.bitsPerSecond == nil { missing.append("bitsPerSecond") }
        if session.rttProxyMs == nil { missing.append("rttMs") }
        if session.networkMs == nil { missing.append("networkMs") }
        if session.remoteMs == nil { missing.append("remoteMs") }
        if session.deviceMs == nil { missing.append("deviceMs") }
        if session.loss == nil { missing.append("loss") }
        if session.judderCount == nil { missing.append("judderCount") }
        if session.cadenceHitPercent == nil { missing.append("cadenceHitPercent") }
        return missing
    }

    private static func redactSensitiveValue(_ text: String) -> String {
        var hasColon = false
        var hasSemicolon = false
        var hasEquals = false
        var hasAt = false
        var hasWhitespace = false
        for byte in text.utf8 {
            switch byte {
            case 0x3A: hasColon = true       // ':'
            case 0x3B: hasSemicolon = true   // ';'
            case 0x3D: hasEquals = true      // '='
            case 0x40: hasAt = true          // '@'
            case 0x20, 0x09, 0x0A, 0x0D: hasWhitespace = true
            default: break
            }
        }
        guard hasColon || hasEquals || hasAt || hasWhitespace else {
            return text
        }
        var output = text
        if hasColon && hasSemicolon {
            output = dataImageValueRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: "<redacted-image>"
            )
        }
        if hasWhitespace,
            output.range(of: "bearer", options: .caseInsensitive) != nil
                || output.range(of: "basic", options: .caseInsensitive) != nil
        {
            output = bearerValueRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: "$1 <redacted>"
            )
        }
        if hasColon || hasEquals {
            output = credentialPairValueRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: "$1$2<redacted>"
            )
        }
        if hasAt && hasColon {
            output = userInfoURLValueRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: "$1<redacted>@"
            )
        }
        return output
    }

    private static func truncate(_ text: String, maxLength: Int = maxFieldLength) -> String {
        guard text.count > maxLength else { return text }
        let prefixLength = max(0, maxLength - 3)
        return String(text.prefix(prefixLength)) + "..."
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    private static func maxFinite(_ lhs: Double?, _ rhs: Double?) -> Double? {
        guard let lhs = finite(lhs) else { return finite(rhs) }
        guard let rhs = finite(rhs) else { return lhs }
        return max(lhs, rhs)
    }

    private static func formatFields(_ fields: [String: String]) -> String {
        guard !fields.isEmpty else { return "" }
        return fields.keys.sorted().map { key in
            "\(key)=\(fields[key] ?? "")"
        }.joined(separator: " ")
    }

    private static let appVersion: String = {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }()

    private static let appBuild: String = {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }()

    private static let osVersion: String = {
        #if os(iOS)
        let platform = "iOS"
        #elseif os(macOS)
        let platform = "macOS"
        #else
        let platform = "Apple"
        #endif
        return "\(platform) \(ProcessInfo.processInfo.operatingSystemVersionString)"
    }()
}
