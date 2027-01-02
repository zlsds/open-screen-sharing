import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

nonisolated enum TrackedModifier: String, Hashable, CaseIterable, Sendable {
    case command
    case option
    case control
    case shift
    case capsLock
    case function

    var modifierKey: ModifierKey? {
        switch self {
        case .command: .command
        case .option: .option
        case .control: .control
        case .shift: .shift
        case .capsLock, .function: nil
        }
    }

    var macKey: MacKey {
        switch self {
        case .command: .command
        case .option: .option
        case .control: .control
        case .shift: .shift
        case .capsLock: .capsLock
        case .function: MacKey(keyCode: 63, keysym: 0)
        }
    }

    init?(modifierKey: ModifierKey) {
        switch modifierKey {
        case .command: self = .command
        case .option: self = .option
        case .control: self = .control
        case .shift: self = .shift
        }
    }

    init?(macKey: MacKey) {
        if macKey.keyCode == MacKey.capsLock.keyCode {
            self = .capsLock
            return
        }
        if macKey.keyCode == 63 {
            self = .function
            return
        }
        guard let modifier = ModifierKey(keysym: macKey.keysym) else { return nil }
        self.init(modifierKey: modifier)
    }
}

#if os(iOS)
extension TrackedModifier {
    private nonisolated static let globeUsageCodes: Set<Int> = [0x03, 0x29D]

    nonisolated init?(hidUsage: UIKeyboardHIDUsage) {
        switch hidUsage {
        case .keyboardLeftGUI, .keyboardRightGUI:
            self = .command
        case .keyboardLeftAlt, .keyboardRightAlt:
            self = .option
        case .keyboardLeftControl, .keyboardRightControl:
            self = .control
        case .keyboardLeftShift, .keyboardRightShift:
            self = .shift
        case .keyboardCapsLock:
            self = .capsLock
        default:
            if Self.globeUsageCodes.contains(hidUsage.rawValue) {
                self = .function
            } else {
                return nil
            }
        }
    }

    nonisolated static func set(from flags: UIKeyModifierFlags) -> Set<TrackedModifier> {
        var result: Set<TrackedModifier> = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.alternate) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.alphaShift) { result.insert(.capsLock) }
        return result
    }
}
#elseif os(macOS)
extension TrackedModifier {
    nonisolated static func set(from flags: NSEvent.ModifierFlags) -> Set<TrackedModifier> {
        var result: Set<TrackedModifier> = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.capsLock) { result.insert(.capsLock) }
        if flags.contains(.function) { result.insert(.function) }
        return result
    }
}
#endif

nonisolated struct SessionInputTransitionEvent: Sendable {
    let sessionGeneration: UInt64
    let isGated: Bool
    let reason: String
}

/// Coordinates per-session input stability across disconnect, roaming, reconnect,
/// background transitions, and mid-session media renegotiations.
///
/// Separates "transport connected" from "fresh frame recovered": while a recovery
/// transition is in flight, the last rendered frame remains visible (no blank flash),
/// held modifiers are released immediately, active pointer/touch/scroll streams and
/// in-flight IME compositions are invalidated, and outbound input stays gated until
/// either the first fresh post-transition frame arrives or a bounded static-desktop
/// fallback timer fires after transport reconnects.
@MainActor
final class SessionInputStabilityGuard {
    static let defaultStaticDesktopFallbackDuration: Duration = .milliseconds(1800)
    static let postFormatStaticDesktopFallbackDuration: Duration = .milliseconds(1500)
    private static let suppressedDiagnosticThrottle: Duration = .milliseconds(500)

    private struct WeakEntry {
        weak var controller: SessionController?
        let stabilityGuard: SessionInputStabilityGuard
    }

    private static var registry: [ObjectIdentifier: WeakEntry] = [:]

    static func `for`(_ controller: SessionController) -> SessionInputStabilityGuard {
        let id = ObjectIdentifier(controller)
        if let existing = registry[id] {
            if existing.controller === controller {
                return existing.stabilityGuard
            }
            existing.stabilityGuard.invalidateForDeallocatedOwner()
            registry.removeValue(forKey: id)
        }
        if registry.count >= 16 {
            pruneDeadEntries()
        }
        let created = SessionInputStabilityGuard(controller: controller)
        registry[id] = WeakEntry(controller: controller, stabilityGuard: created)
        return created
    }

    private static func pruneDeadEntries() {
        var deadKeys: [ObjectIdentifier] = []
        for (key, entry) in registry where entry.controller == nil {
            entry.stabilityGuard.invalidateForDeallocatedOwner()
            deadKeys.append(key)
        }
        for key in deadKeys {
            registry.removeValue(forKey: key)
        }
    }

    private weak var controller: SessionController?

    private(set) var sessionGeneration: UInt64 = 1
    private(set) var isInputGated = false
    private(set) var gateReason: String?
    private(set) var gatedAt: ContinuousClock.Instant?
    private(set) var activeModifiers: Set<TrackedModifier> = []

    private var gateBaselineFrame: DisplayPipeline.RealFrameGeneration?
    private var requiredMediaConfigGeneration: UInt64?
    private var suppressedInputCount = 0
    private var suppressedKinds: Set<String> = []
    private var lastSuppressedDiagAt: ContinuousClock.Instant?
    private var recoveryFallbackTask: Task<Void, Never>?
    private var observers: [UUID: (SessionInputTransitionEvent) -> Void] = [:]

    init(controller: SessionController) {
        self.controller = controller
    }

    private func invalidateForDeallocatedOwner() {
        recoveryFallbackTask?.cancel()
        recoveryFallbackTask = nil
        observers.removeAll()
        activeModifiers.removeAll()
    }

    // MARK: - Observers

    @discardableResult
    func addTransitionObserver(_ observer: @escaping (SessionInputTransitionEvent) -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    func removeTransitionObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func notifyObservers(reason: String) {
        let event = SessionInputTransitionEvent(
            sessionGeneration: sessionGeneration,
            isGated: isInputGated,
            reason: reason
        )
        let currentObservers = Array(observers.values)
        for observer in currentObservers {
            observer(event)
        }
    }

    // MARK: - Generation & Recovery Gate Lifecycle

    func advanceGeneration(reason: String, cancelActiveInputs: Bool = false) {
        sessionGeneration &+= 1
        if cancelActiveInputs {
            cancelActiveInputsAndReleaseModifiers(reason: reason)
        }
        notifyObservers(reason: reason)
    }

    /// Engages the input gate for a disconnect, roaming, reconnect, suspend, or media renegotiation.
    /// Does not blank the displayed frame (callers rely on `DisplayPipeline.holdPicture()` or the
    /// existing rendered video frame remaining onscreen until a fresh frame promotes).
    func beginRecoveryGate(
        reason: String,
        requiredMediaConfigGeneration: UInt64? = nil,
        armFallbackIfConnected: Bool = false,
        fallbackDuration: Duration = defaultStaticDesktopFallbackDuration
    ) {
        recoveryFallbackTask?.cancel()
        recoveryFallbackTask = nil

        sessionGeneration &+= 1
        let baseline = controller?.pipeline.currentRealFrameGeneration
        gateBaselineFrame = baseline
        self.requiredMediaConfigGeneration = requiredMediaConfigGeneration

        // Best-effort cancellation of active remote drags/scrolls and held modifiers
        // before locking out further outbound events.
        cancelActiveInputsAndReleaseModifiers(reason: reason)

        let wasGated = isInputGated
        isInputGated = true
        gateReason = reason
        if !wasGated {
            gatedAt = ContinuousClock.now
            suppressedInputCount = 0
            suppressedKinds.removeAll()
            lastSuppressedDiagAt = nil
        }

        var fields: [String: String] = [
            "reason": reason,
            "generation": "\(sessionGeneration)",
            "reentered": wasGated ? "true" : "false",
        ]
        if let requiredMediaConfigGeneration {
            fields["mediaConfigGeneration"] = "\(requiredMediaConfigGeneration)"
        }
        if let controller {
            fields["sessionID"] = controller.debugInfo.sessionID
            fields["phase"] = Self.phaseLabel(controller.phase)
        }
        Diagnostics.shared.recordEvent(category: "input", event: "input_gate_engaged", fields: fields)

        notifyObservers(reason: reason)

        if armFallbackIfConnected {
            armRecoveryFallbackIfConnected(duration: fallbackDuration)
        }
    }

    func noteTransportConnected(fallbackDuration: Duration = defaultStaticDesktopFallbackDuration) {
        guard isInputGated else { return }
        if tryReleaseIfFreshFrameAvailable(source: "transport_connected") {
            return
        }
        armRecoveryFallbackIfConnected(duration: fallbackDuration)
    }

    func noteMediaConfigFormatApplied(generation: UInt64) {
        guard isInputGated else { return }
        if let required = requiredMediaConfigGeneration {
            guard generation >= required else { return }
            requiredMediaConfigGeneration = nil
            // Reset frame baseline at format switch so we wait for a frame from the new format
            // rather than releasing on a pre-switch frame still in flight, while arming a bounded
            // static-desktop fallback so static screens never deadlock.
            gateBaselineFrame = controller?.pipeline.currentRealFrameGeneration
            armRecoveryFallbackIfConnected(duration: Self.postFormatStaticDesktopFallbackDuration)
        }
    }

    func noteFreshFramePresented() {
        guard isInputGated else { return }
        _ = tryReleaseIfFreshFrameAvailable(source: "fresh_frame")
    }

    /// Returns `true` when outbound remote input should be suppressed.
    /// Automatically releases the gate if a genuine fresh post-transition frame has already promoted.
    func checkInputGate(for kind: String) -> Bool {
        guard isInputGated else { return false }
        if tryReleaseIfFreshFrameAvailable(source: "fresh_frame_on_input") {
            return false
        }
        if recoveryFallbackTask == nil,
           let controller,
           controller.phase == .connected,
           !controller.sceneInBackground
        {
            armRecoveryFallbackIfConnected(duration: Self.defaultStaticDesktopFallbackDuration)
        }
        recordSuppressedInput(kind: kind)
        return true
    }

    // MARK: - Modifier Tracking & Guaranteed Release

    func noteModifierState(_ modifier: TrackedModifier, down: Bool) {
        if down {
            activeModifiers.insert(modifier)
        } else {
            activeModifiers.remove(modifier)
        }
    }

    #if os(iOS)
    func noteHardwareKeyPress(_ key: UIKey, down: Bool) {
        if let modifier = TrackedModifier(hidUsage: key.keyCode) {
            noteModifierState(modifier, down: down)
        }
        if down {
            let flags = TrackedModifier.set(from: key.modifierFlags)
            if !flags.isEmpty {
                activeModifiers.formUnion(flags)
            }
        }
    }
    #endif

    func releaseTrackedModifiers(reason: String) {
        var held = activeModifiers
        if let controller {
            for key in controller.pressedKeys.values {
                if let tracked = TrackedModifier(macKey: key) {
                    held.insert(tracked)
                }
            }
            for mod in controller.sentModifiers.keys {
                if let tracked = TrackedModifier(modifierKey: mod) {
                    held.insert(tracked)
                }
            }
            for mod in controller.lockedModifiers.union(controller.pressedModifiers).union(controller.stickyModifiers) {
                if let tracked = TrackedModifier(modifierKey: mod) {
                    held.insert(tracked)
                }
            }
        }

        let hadFunction = activeModifiers.contains(.function)
        activeModifiers.removeAll()

        if let controller {
            controller.releaseAllKeys()
            if hadFunction, controller.session != nil {
                let keyboardType = controller.keyboardType
                let fnKey = TrackedModifier.function.macKey
                controller.dispatchInput { session in
                    session.sendKey(fnKey, keyboardType: keyboardType, down: false)
                }
            }
        }

        if !held.isEmpty {
            let names = held.map(\.rawValue).sorted().joined(separator: ",")
            var fields: [String: String] = [
                "reason": reason,
                "modifiers": names,
                "generation": "\(sessionGeneration)",
            ]
            if let controller {
                fields["sessionID"] = controller.debugInfo.sessionID
            }
            Diagnostics.shared.recordEvent(category: "input", event: "modifiers_released", fields: fields)
        }
    }

    // MARK: - Internals

    private func cancelActiveInputsAndReleaseModifiers(reason: String) {
        if let controller {
            controller.stopScrollMomentum()
            #if os(iOS)
            controller.screen?.cancelActiveInput()
            #endif
        }
        releaseTrackedModifiers(reason: reason)
    }

    private func hasFreshFrameSinceGate() -> Bool {
        guard let controller else { return false }
        guard controller.phase == .connected, !controller.sceneInBackground else { return false }
        guard requiredMediaConfigGeneration == nil else { return false }
        let shownPicture = controller.pipeline.currentPicture.picture
        guard shownPicture == .current else { return false }
        let currentFrame = controller.pipeline.currentRealFrameGeneration
        guard let baseline = gateBaselineFrame else { return true }
        return currentFrame.frameGeneration > baseline.frameGeneration
    }

    @discardableResult
    private func tryReleaseIfFreshFrameAvailable(source: String) -> Bool {
        guard isInputGated, hasFreshFrameSinceGate() else { return false }
        releaseGate(via: source, frameAdvanced: true)
        return true
    }

    private func armRecoveryFallbackIfConnected(duration: Duration) {
        guard isInputGated,
              let controller,
              controller.phase == .connected,
              !controller.sceneInBackground
        else { return }
        let expectedGeneration = sessionGeneration
        recoveryFallbackTask?.cancel()
        recoveryFallbackTask = Task { [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.recoveryFallbackTask = nil
            guard self.isInputGated,
                  self.sessionGeneration == expectedGeneration,
                  let controller = self.controller,
                  controller.phase == .connected,
                  !controller.sceneInBackground
            else { return }
            let frameAdvanced = self.hasFreshFrameSinceGate()
            self.releaseGate(
                via: frameAdvanced ? "fresh_frame_fallback_check" : "static_desktop_fallback",
                frameAdvanced: frameAdvanced
            )
        }
    }

    private func releaseGate(via releaseSource: String, frameAdvanced: Bool) {
        recoveryFallbackTask?.cancel()
        recoveryFallbackTask = nil

        let previousReason = gateReason ?? "unknown"
        let durationMs: Int64 = {
            guard let gatedAt else { return 0 }
            let elapsed = ContinuousClock.now - gatedAt
            let seconds = elapsed.components.seconds
            let attoseconds = elapsed.components.attoseconds
            return seconds * 1000 + attoseconds / 1_000_000_000_000_000
        }()
        let suppressedCount = suppressedInputCount
        let kinds = suppressedKinds.sorted().joined(separator: ",")

        isInputGated = false
        gateReason = nil
        gatedAt = nil
        gateBaselineFrame = nil
        requiredMediaConfigGeneration = nil
        suppressedInputCount = 0
        suppressedKinds.removeAll()
        lastSuppressedDiagAt = nil

        var fields: [String: String] = [
            "via": releaseSource,
            "gateReason": previousReason,
            "generation": "\(sessionGeneration)",
            "durationMs": "\(max(0, durationMs))",
            "suppressedCount": "\(suppressedCount)",
            "frameAdvanced": frameAdvanced ? "true" : "false",
        ]
        if !kinds.isEmpty {
            fields["suppressedKinds"] = kinds
        }
        if let controller {
            fields["sessionID"] = controller.debugInfo.sessionID
        }
        Diagnostics.shared.recordEvent(category: "input", event: "input_gate_released", fields: fields)

        notifyObservers(reason: releaseSource)
    }

    private func recordSuppressedInput(kind: String) {
        suppressedInputCount += 1
        suppressedKinds.insert(kind)
        let now = ContinuousClock.now
        let shouldLog: Bool
        if suppressedInputCount == 1 {
            shouldLog = true
        } else if let last = lastSuppressedDiagAt, now - last >= Self.suppressedDiagnosticThrottle {
            shouldLog = true
        } else {
            shouldLog = false
        }
        guard shouldLog else { return }
        lastSuppressedDiagAt = now
        var fields: [String: String] = [
            "kind": kind,
            "gateReason": gateReason ?? "unknown",
            "generation": "\(sessionGeneration)",
            "suppressedCount": "\(suppressedInputCount)",
        ]
        if let controller {
            fields["sessionID"] = controller.debugInfo.sessionID
        }
        Diagnostics.shared.recordEvent(category: "input", event: "input_suppressed", fields: fields)
    }

    private static func phaseLabel(_ phase: SessionPhase) -> String {
        switch phase {
        case .idle: "idle"
        case .connecting: "connecting"
        case .authenticating: "authenticating"
        case .waitingForPermission: "waitingForPermission"
        case .choosingSession: "choosingSession"
        case .preparingCursors: "preparingCursors"
        case .connected: "connected"
        case .reconnecting(let attempt): "reconnecting(\(attempt))"
        case .disconnected: "disconnected"
        case .failed: "failed"
        }
    }
}

extension SessionController {
    var inputStabilityGuard: SessionInputStabilityGuard {
        SessionInputStabilityGuard.for(self)
    }

    var inputSessionGeneration: UInt64 {
        inputStabilityGuard.sessionGeneration
    }

    var isInputGated: Bool {
        inputStabilityGuard.isInputGated
    }

    func beginRecoveryGate(
        reason: String,
        requiredMediaConfigGeneration: UInt64? = nil,
        armFallbackIfConnected: Bool = false
    ) {
        inputStabilityGuard.beginRecoveryGate(
            reason: reason,
            requiredMediaConfigGeneration: requiredMediaConfigGeneration,
            armFallbackIfConnected: armFallbackIfConnected
        )
    }

    func noteTransportConnectedForInputGate() {
        inputStabilityGuard.noteTransportConnected()
    }

    func noteFreshFramePresented() {
        inputStabilityGuard.noteFreshFramePresented()
    }

    func noteInputTargetChanged(reason: String = "target_changed") {
        inputStabilityGuard.advanceGeneration(reason: reason, cancelActiveInputs: false)
    }
}
