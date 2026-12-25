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

nonisolated struct DiagnosticSessionMetrics: Codable, Sendable, Equatable {
    var sessionID: String
    var title: String
    var updatedAt: Date
    var readyFPS: Double?
    var shownFPS: Double?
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
    var judderCount: Int? = nil
    var cadenceHitPercent: Double? = nil
    var audioTargetMs: Double? = nil
    var audioSlackMs: Double? = nil
    var audioUnderruns: Int? = nil
    var audioSkips: Int? = nil
    var audioConceals: Int? = nil
    var audioLostPackets: Int? = nil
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
    private static let maxFieldLength = 512
    private static let maxFileBytes: UInt64 = 2 * 1024 * 1024
    private static let maxQueuedPersistenceLines = 2048
    private static let persistenceFlushThresholdBytes = 32 * 1024
    static let calmPersistenceFlushInterval: DispatchTimeInterval = .seconds(8)
    static let liveServerPersistenceFlushInterval: DispatchTimeInterval = .seconds(2)
    private static let sensitiveKeyFragments = [
        "password",
        "secret",
        "token",
        "credential",
        "clipboardtext",
        "clipboard_text",
        "plaintext",
        "plain_text",
    ]

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "OpenScreenSharing",
        category: "diagnostics"
    )

    private static let directoryURL = AppDirectory.caches.appendingPathComponent("Diagnostics", isDirectory: true)
    private static let currentLogURL = directoryURL.appendingPathComponent("session.jsonl", isDirectory: false)
    private static let backupLogURL = directoryURL.appendingPathComponent("session.1.jsonl", isDirectory: false)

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

    private let enabledFlag = ManagedAtomic<Bool>(false)
    private let liveServerFlag = ManagedAtomic<Bool>(false)
    private let queuedPersistenceLines = ManagedAtomic<Int>(0)
    private let launchUptime = ProcessInfo.processInfo.systemUptime
    private let state = LockedState(initialState: State())
    private let ioQueue = DispatchQueue(label: "io.nekohasekai.screensharing.diagnostics.io", qos: .utility)
    private var ioEncoder: JSONEncoder?
    private var ioFileHandle: FileHandle?
    private var ioFileSize: UInt64 = 0
    private var ioDirectoryCreated = false
    private var ioBuffer = Data()
    private var ioFlushWorkItem: DispatchWorkItem?
    private var ioLifecycleObservers: [any NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        #if os(iOS)
        let names: [Notification.Name] = [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification,
        ]
        #elseif os(macOS)
        let names: [Notification.Name] = [
            NSApplication.willTerminateNotification,
        ]
        #else
        let names: [Notification.Name] = []
        #endif
        ioLifecycleObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.flushPersistenceSync()
            }
        }
    }

    deinit {
        for observer in ioLifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        ioLifecycleObservers.removeAll()
        ioFlushWorkItem?.cancel()
        ioFlushWorkItem = nil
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

    static func removeSessionMetrics(sessionID: String) {
        shared.deleteSessionMetrics(sessionID: sessionID)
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
        return Self.currentLogURL
    }

    func flushPersistenceAsync() {
        ioQueue.async { [self] in
            self.flushBufferOnIOQueue()
        }
    }

    func flushPersistenceSync() {
        ioQueue.sync { [self] in
            self.flushBufferOnIOQueue()
        }
    }

    func clear() {
        state.withLock { state in
            state.clearGeneration &+= 1
            state.events.removeAll()
            state.logs.removeAll()
        }
        ioQueue.async { [self] in
            self.ioFlushWorkItem?.cancel()
            self.ioFlushWorkItem = nil
            self.ioBuffer.removeAll(keepingCapacity: true)
            self.closeIOFileHandle(flush: false)
            let fileManager = FileManager.default
            try? fileManager.removeItem(at: Self.currentLogURL)
            try? fileManager.removeItem(at: Self.backupLogURL)
        }
    }

    private func recordEvent(category: String, event: String, fields: [String: String]) {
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
        let safeMessage = Self.truncate(message)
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

    private func storeSessionMetrics(_ metrics: DiagnosticSessionMetrics) {
        guard isEnabled else { return }
        let sanitized = DiagnosticSessionMetrics(
            sessionID: Self.truncate(metrics.sessionID, maxLength: 128),
            title: Self.truncate(metrics.title, maxLength: 256),
            updatedAt: metrics.updatedAt,
            readyFPS: Self.finite(metrics.readyFPS),
            shownFPS: Self.finite(metrics.shownFPS),
            bitsPerSecond: Self.finite(metrics.bitsPerSecond),
            encoding: metrics.encoding.map { Self.truncate($0, maxLength: 128) },
            videoCodec: metrics.videoCodec.map { Self.truncate($0, maxLength: 128) },
            pixelFormat: metrics.pixelFormat.map { Self.truncate($0, maxLength: 32) },
            networkQuality: metrics.networkQuality.map { Self.truncate($0, maxLength: 64) },
            videoMode: metrics.videoMode.map { Self.truncate($0, maxLength: 64) },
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
            judderCount: metrics.judderCount,
            cadenceHitPercent: Self.finite(metrics.cadenceHitPercent),
            audioTargetMs: Self.finite(metrics.audioTargetMs),
            audioSlackMs: Self.finite(metrics.audioSlackMs),
            audioUnderruns: metrics.audioUnderruns,
            audioSkips: metrics.audioSkips,
            audioConceals: metrics.audioConceals,
            audioLostPackets: metrics.audioLostPackets
        )
        state.withLock { state in
            state.sessions[sanitized.sessionID] = sanitized
        }
    }

    private func deleteSessionMetrics(sessionID: String) {
        let key = Self.truncate(sessionID, maxLength: 128)
        state.withLock { state in
            _ = state.sessions.removeValue(forKey: key)
        }
        flushPersistenceAsync()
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
        let encoder: JSONEncoder
        if let existing = ioEncoder {
            encoder = existing
        } else {
            let created = JSONEncoder()
            created.dateEncodingStrategy = .iso8601
            ioEncoder = created
            encoder = created
        }
        guard let data = try? encoder.encode(value) else { return }
        if ioBuffer.isEmpty {
            ioBuffer.reserveCapacity(Self.persistenceFlushThresholdBytes)
        }
        ioBuffer.append(data)
        ioBuffer.append(0x0A)

        if flushImmediately || ioBuffer.count >= Self.persistenceFlushThresholdBytes {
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
        if !ioDirectoryCreated {
            if !fileManager.fileExists(atPath: Self.directoryURL.path) {
                try? fileManager.createDirectory(at: Self.directoryURL, withIntermediateDirectories: true)
            }
            ioDirectoryCreated = true
        }

        if ioFileHandle == nil {
            if !fileManager.fileExists(atPath: Self.currentLogURL.path) {
                fileManager.createFile(atPath: Self.currentLogURL.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: Self.currentLogURL) else {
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
        if ioFileSize + batchBytes > Self.maxFileBytes {
            closeIOFileHandle(flush: false)
            try? fileManager.removeItem(at: Self.backupLogURL)
            try? fileManager.moveItem(at: Self.currentLogURL, to: Self.backupLogURL)
            fileManager.createFile(atPath: Self.currentLogURL.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: Self.currentLogURL) else {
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

    private static func shouldFlushEventImmediately(event: String) -> Bool {
        let lowered = event.lowercased()
        return lowered.contains("disconnect")
            || lowered.contains("failed")
            || lowered.contains("error")
            || lowered.contains("crash")
            || lowered.contains("terminated")
    }

    private static func sanitizeFields(_ fields: [String: String]) -> [String: String] {
        guard !fields.isEmpty else { return [:] }
        var result: [String: String] = [:]
        result.reserveCapacity(fields.count)
        for (rawKey, rawValue) in fields {
            let key = truncate(rawKey, maxLength: 128)
            let lowered = key.lowercased()
            if sensitiveKeyFragments.contains(where: { lowered.contains($0) }) {
                result[key] = "<redacted>"
            } else {
                result[key] = truncate(rawValue)
            }
        }
        return result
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
