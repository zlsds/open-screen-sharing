import CoreGraphics
import Foundation
import QuartzCore

extension SessionController {
    var currentCursorKind: StandardCursor? { local.currentCursorKind }

    func setKeyboardVisible(_ visible: Bool, automatic: Bool) {
        #if os(iOS)
        if !visible {
            cancelAutoKeyboardPending()
            releaseUIHeldModifiers()
            if isKeyboardVisible {
                if automatic {
                    local.isAutoDismissingKeyboard = true
                } else {
                    local.isAutoDismissingKeyboard = false
                    let point = touchesNatively
                        ? (local.lastTapViewPoint ?? screen?.viewPoint(for: pointerPosition))
                        : (screen?.viewPoint(for: pointerPosition) ?? local.lastTapViewPoint)
                    local.keyboardManualDismiss = (ProcessInfo.processInfo.systemUptime, point)
                }
            }
        } else {
            local.isAutoDismissingKeyboard = false
            cancelAutoKeyboardPending()
        }
        screen?.setKeyboardVisible(visible)
        #endif
    }

    func keyboardVisibilityDidChange(_ visible: Bool) {
        #if os(iOS)
        if !visible {
            releaseUIHeldModifiers()
        }
        if !visible, isKeyboardVisible {
            if local.isAutoDismissingKeyboard {
                local.isAutoDismissingKeyboard = false
            } else {
                let now = ProcessInfo.processInfo.systemUptime
                if local.keyboardManualDismiss == nil || now - (local.keyboardManualDismiss?.time ?? 0) > 0.2 {
                    let point = touchesNatively
                        ? (local.lastTapViewPoint ?? screen?.viewPoint(for: pointerPosition))
                        : (screen?.viewPoint(for: pointerPosition) ?? local.lastTapViewPoint)
                    local.keyboardManualDismiss = (now, point)
                }
            }
        } else if visible {
            local.isAutoDismissingKeyboard = false
            local.keyboardManualDismiss = nil
            cancelAutoKeyboardPending()
        }
        if visible {
            keyboardPresentation.beginFirstResponder()
        } else {
            keyboardPresentation.endFirstResponder()
        }
        #endif
        isKeyboardVisible = visible
    }

    #if os(iOS)
    func wouldChangeKeyboardFrame(isUp: Bool, layout: SoftwareKeyboard?, dockedHeight: CGFloat) -> Bool {
        var next = keyboardPresentation
        next.applyFrame(isUp: isUp, dockedHeight: dockedHeight, usesHardwareKeyboard: usesHardwareKeyboard)
        let nextHeight = next.effectiveDockedHeight(usesHardwareKeyboard: usesHardwareKeyboard)
        return next != keyboardPresentation
            || layout != softwareKeyboard
            || nextHeight != softwareKeyboardHeight
            || (isUp && !isKeyboardVisible)
    }

    func applyKeyboardFrame(isUp: Bool, layout: SoftwareKeyboard?, dockedHeight: CGFloat) {
        var next = keyboardPresentation
        next.applyFrame(isUp: isUp, dockedHeight: dockedHeight, usesHardwareKeyboard: usesHardwareKeyboard)
        let nextHeight = next.effectiveDockedHeight(usesHardwareKeyboard: usesHardwareKeyboard)
        guard next != keyboardPresentation
            || layout != softwareKeyboard
            || nextHeight != softwareKeyboardHeight
            || (isUp && !isKeyboardVisible)
        else { return }
        keyboardPresentation = next
        softwareKeyboard = layout
        softwareKeyboardHeight = nextHeight
        if isUp, !isKeyboardVisible {
            keyboardVisibilityDidChange(true)
        }
    }

    func endKeyboardSession() {
        if softwareKeyboard != nil {
            softwareKeyboard = nil
        }
        if softwareKeyboardHeight != 0 {
            softwareKeyboardHeight = 0
        }
        keyboardVisibilityDidChange(false)
    }
    #endif

    private var currentCursorIsNonTextPointer: Bool {
        StandardCursor.isNonTextPointer(kind: local.currentCursorKind, hasCursor: currentCursorHasBitmap)
    }

    func noteScrollPanEnded() {
        local.lastScrollPanEndTime = CACurrentMediaTime()
    }

    func noteScrollMomentumStarted(pixelsPerSecondSpeed speed: Double) {
        guard speed > 50 else { return }
        let glideDuration = min(
            max((log(max(speed, 10.0) / 10.0) / -log(0.994)) / 1000.0 + 0.15, 0.25),
            2.5
        )
        local.isScrollMomentumActive = true
        local.scrollMomentumExpiresAt = CACurrentMediaTime() + glideDuration
    }

    @discardableResult
    func noteScrollMomentumStopped() -> Bool {
        let now = CACurrentMediaTime()
        let wasActive = local.isScrollMomentumActive
            && (local.scrollMomentumExpiresAt <= 0 || now < local.scrollMomentumExpiresAt)
        local.isScrollMomentumActive = false
        local.scrollMomentumExpiresAt = 0
        return wasActive
    }

    var isWithinPostScrollAutoKeyboardCooldown: Bool {
        let now = CACurrentMediaTime()
        return local.lastScrollPanEndTime > 0 && now - local.lastScrollPanEndTime < 0.38
    }

    func handle(cursorKind kind: StandardCursor?, hasCursor: Bool = false) {
        let updateTime = CACurrentMediaTime()
        local.currentCursorKind = kind
        currentCursorHasBitmap = hasCursor || kind != nil
        let isNonText = StandardCursor.isNonTextPointer(kind: kind, hasCursor: currentCursorHasBitmap)
        #if os(iOS)
        let isSettledReply = local.autoKeyboardNudgeReturnTask == nil && updateTime >= local.stealthProbeIgnoreHideUntil
        if isSettledReply {
            local.lastCursorUpdateTime = updateTime
        }
        if kind?.isTextInput != true, isSettledReply {
            local.autoKeyboardIBeamConfirmTask?.cancel()
            local.autoKeyboardIBeamConfirmTask = nil
        }
        if isNonText, isSettledReply {
            local.keyboardManualDismiss = nil
            local.lastIBeamTapTime = 0
            local.lastIBeamTapPoint = nil
            local.autoKeyboardSSHQueryTask?.cancel()
            local.autoKeyboardSSHQueryTask = nil
        }
        if !isNonText {
            autoKeyboardNonTextConfirmTask?.cancel()
            autoKeyboardNonTextConfirmTask = nil
        }
        guard let pending = local.autoKeyboardPendingAction else { return }
        let pendingName: String
        switch pending {
        case .show: pendingName = "show"
        case .maybeHide: pendingName = "maybeHide"
        }
        Diagnostics.record(category: "cursor", event: "probe_reply", fields: [
            "kind": kind?.diagnosticName ?? (currentCursorHasBitmap ? "unknown_visible" : "nil"),
            "pending": pendingName,
        ])
        switch pending {
        case .show(let tapPoint, let tapTime):
            if kind?.isTextInput == true {
                guard isSettledReply else { return }
                triggerAutoKeyboardForIBeam(
                    at: tapPoint,
                    tapTime: tapTime,
                    mode: touchesNatively ? "native" : "trackpad",
                    trigger: "cursor_update"
                )
            } else if isNonText, isSettledReply {
                cancelAutoKeyboardPending()
            } else if isSettledReply {
                // First settled probe already elicited a cursor update; skip redundant 95ms follow-up probe.
                local.autoKeyboardFollowUpProbeTask?.cancel()
                local.autoKeyboardFollowUpProbeTask = nil
            }
        case .maybeHide(_, let tapTime):
            if isNonText,
                allowsAutoKeyboardForLayout,
                !secureInput,
                AppSettings.shared.autoShowKeyboard,
                AppSettings.shared.autoHideKeyboard,
                !usesHardwareKeyboard,
                updateTime >= local.stealthProbeIgnoreHideUntil
            {
                let latencyMs = Int(((updateTime - tapTime) * 1000).rounded())
                Diagnostics.record(category: "keyboard", event: "auto_hide", fields: [
                    "mode": touchesNatively ? "native" : "trackpad",
                    "cursorKind": kind?.diagnosticName ?? "unknown_visible",
                    "latencyMs": "\(latencyMs)",
                ])
                setKeyboardVisible(false, automatic: true)
            } else if kind?.isTextInput == true {
                cancelAutoKeyboardPending()
            } else if isSettledReply {
                local.autoKeyboardFollowUpProbeTask?.cancel()
                local.autoKeyboardFollowUpProbeTask = nil
            }
        }
        #else
        local.lastCursorUpdateTime = updateTime
        #endif
    }

    func handleAutoKeyboardSecureInputEntered(wasSecureInput: Bool) {
        #if os(iOS)
        if !secureInput {
            autoKeyboardSecureInputConfirmTask?.cancel()
            autoKeyboardSecureInputConfirmTask = nil
            return
        }
        if !wasSecureInput, case .show(let tapPoint, let tapTime) = local.autoKeyboardPendingAction,
            allowsAutoKeyboardForLayout, !isRemoteScreenLocked, !showsBiometricUnlockBanner, !isUnlockingWithBiometrics
        {
            let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
            Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                "mode": touchesNatively ? "native" : "trackpad",
                "trigger": "secure_input_update",
                "latencyMs": "\(latencyMs)",
            ])
            triggerAutoKeyboardIfAllowed(at: tapPoint)
        }
        #endif
    }

    func teardownAutoKeyboardState() {
        local.currentCursorKind = nil
        currentCursorHasBitmap = false
        local.suppressRemotePointerUntil = 0
        local.lastCursorUpdateTime = 0
        local.lastGamingTouchActivityTime = 0
        local.sshAXTrusted = nil
        local.lastScrollPanEndTime = 0
        local.isScrollMomentumActive = false
        local.scrollMomentumExpiresAt = 0
        #if os(iOS)
        cancelAutoKeyboardPending()
        cancelStealthProbeReturn()
        local.lastTouchImagePoint = nil
        local.lastIBeamTapTime = 0
        local.lastIBeamTapPoint = nil
        local.keyboardManualDismiss = nil
        local.recentNativeTapTimes.removeAll()
        local.isAutoDismissingKeyboard = false
        softwareKeyboard = nil
        softwareKeyboardHeight = 0
        keyboardPresentation = .hidden
        #endif
    }

    #if os(iOS)
    private var allowsAutoKeyboardForLayout: Bool {
        !hasInputArea || isUnfoldedPhonePortrait
    }

    private var canAutoShowForSecureInput: Bool {
        secureInput && !isRemoteScreenLocked && !showsBiometricUnlockBanner && !isUnlockingWithBiometrics
    }

    func cancelAutoKeyboardPending() {
        local.autoKeyboardWindowTask?.cancel()
        local.autoKeyboardWindowTask = nil
        local.autoKeyboardFollowUpProbeTask?.cancel()
        local.autoKeyboardFollowUpProbeTask = nil
        local.autoKeyboardIBeamConfirmTask?.cancel()
        local.autoKeyboardIBeamConfirmTask = nil
        local.autoKeyboardSSHQueryTask?.cancel()
        local.autoKeyboardSSHQueryTask = nil
        autoKeyboardNonTextConfirmTask?.cancel()
        autoKeyboardNonTextConfirmTask = nil
        autoKeyboardSecureInputConfirmTask?.cancel()
        autoKeyboardSecureInputConfirmTask = nil
        local.autoKeyboardPendingAction = nil
    }

    func cancelStealthProbeReturn() {
        local.autoKeyboardNudgeReturnTask?.cancel()
        local.autoKeyboardNudgeReturnTask = nil
        local.stealthProbeIgnoreHideUntil = 0
    }

    private func scheduleAutoKeyboardSecureInputConfirm(mode: String) {
        autoKeyboardSecureInputConfirmTask?.cancel()
        let confirmDelay = autoKeyboardIBeamConfirmDelay
        autoKeyboardSecureInputConfirmTask = Task { [weak self] in
            try? await Task.sleep(seconds: confirmDelay)
            guard !Task.isCancelled, let self else { return }
            self.autoKeyboardSecureInputConfirmTask = nil
            guard self.allowsAutoKeyboardForLayout,
                self.canAutoShowForSecureInput,
                !self.currentCursorIsNonTextPointer,
                case .show(let tapPoint, let tapTime) = self.local.autoKeyboardPendingAction
            else { return }
            let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
            Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                "mode": mode,
                "trigger": "secure_input_retained",
                "latencyMs": "\(latencyMs)",
            ])
            self.triggerAutoKeyboardIfAllowed(at: tapPoint)
        }
    }

    func handleTrackpadPrimaryTap(at viewPoint: CGPoint) {
        local.lastTapViewPoint = viewPoint
        guard allowsAutoKeyboardForLayout else { return }
        let now = CACurrentMediaTime()
        Diagnostics.record(category: "keyboard", event: "trackpad_tap", fields: [
            "cursorKind": local.currentCursorKind?.diagnosticName ?? (currentCursorHasBitmap ? "unknown_visible" : "nil"),
            "secureInput": secureInput ? "true" : "false",
            "isKeyboardVisible": isKeyboardVisible ? "true" : "false",
            "usesHardwareKeyboard": usesHardwareKeyboard ? "true" : "false",
            "autoShow": AppSettings.shared.autoShowKeyboard ? "true" : "false",
            "autoHide": AppSettings.shared.autoHideKeyboard ? "true" : "false",
        ])
        if !isKeyboardVisible {
            guard canAutoShowKeyboard(at: viewPoint) else { return }
            let confirmedTextCursor = local.currentCursorKind?.isTextInput == true
            if confirmedTextCursor {
                triggerAutoKeyboardForIBeam(
                    at: viewPoint,
                    tapTime: now,
                    mode: "trackpad",
                    trigger: "cursor_immediate"
                )
            } else {
                beginAutoKeyboardObservationWindow(action: .show(viewPoint: viewPoint, tapTime: now))
                if canAutoShowForSecureInput, !currentCursorIsNonTextPointer {
                    scheduleAutoKeyboardSecureInputConfirm(mode: "trackpad")
                }
            }
        } else if AppSettings.shared.autoShowKeyboard, AppSettings.shared.autoHideKeyboard, isControlling, !usesHardwareKeyboard, !sceneInBackground, !secureInput {
            if currentCursorIsNonTextPointer {
                Diagnostics.record(category: "keyboard", event: "auto_hide", fields: [
                    "mode": "trackpad",
                    "cursorKind": local.currentCursorKind?.diagnosticName ?? "unknown_visible",
                    "latencyMs": "0",
                ])
                setKeyboardVisible(false, automatic: true)
            } else {
                beginAutoKeyboardObservationWindow(action: .maybeHide(viewPoint: viewPoint, tapTime: now))
            }
        }
    }

    private var autoKeyboardIBeamConfirmDelay: TimeInterval {
        let rttMs = debugInfo.figures?.networkMilliseconds.map { $0 * 2 } ?? local.lastKnownRoundTripMilliseconds ?? 0
        let rttSeconds = rttMs / 1000
        let isInternet = local.sessionNetworkConfiguration?.quality == .internet
        return isInternet ? min(max(0.28, rttSeconds * 2 + 0.16), 0.50) : min(max(0.24, rttSeconds * 2 + 0.14), 0.40)
    }

    private var stealthProbeIgnoreHideWindow: TimeInterval {
        let rttMs = debugInfo.figures?.networkMilliseconds.map { $0 * 2 } ?? local.lastKnownRoundTripMilliseconds ?? 0
        let rttSeconds = rttMs / 1000
        let isInternet = local.sessionNetworkConfiguration?.quality == .internet
        return isInternet ? min(max(0.12, rttSeconds + 0.05), 0.25) : min(max(0.06, rttSeconds + 0.04), 0.18)
    }

    private func shouldSuppressStealthCursorProbe(now: CFTimeInterval) -> Bool {
        if isPointerLocked {
            return true
        }
        if local.currentCursorKind?.isTextInput == true {
            return false
        }
        return local.lastGamingTouchActivityTime > 0 && now - local.lastGamingTouchActivityTime < 0.5
    }

    func handleNativeTouchTap(at viewPoint: CGPoint, imagePoint: CGPoint) {
        local.lastTapViewPoint = viewPoint
        local.lastTouchImagePoint = imagePoint
        guard allowsAutoKeyboardForLayout else { return }
        let now = CACurrentMediaTime()
        local.recentNativeTapTimes.removeAll { now - $0 > 1.0 }
        local.recentNativeTapTimes.append(now)
        if local.recentNativeTapTimes.count >= 5 {
            local.lastGamingTouchActivityTime = now
        }
        Diagnostics.record(category: "keyboard", event: "native_tap", fields: [
            "cursorKind": local.currentCursorKind?.diagnosticName ?? "nil",
            "secureInput": secureInput ? "true" : "false",
            "isKeyboardVisible": isKeyboardVisible ? "true" : "false",
            "usesHardwareKeyboard": usesHardwareKeyboard ? "true" : "false",
            "autoShow": AppSettings.shared.autoShowKeyboard ? "true" : "false",
            "autoHide": AppSettings.shared.autoHideKeyboard ? "true" : "false",
            "x": "\(Int(imagePoint.x.rounded()))",
            "y": "\(Int(imagePoint.y.rounded()))",
        ])

        if !isKeyboardVisible {
            guard canAutoShowKeyboard(at: viewPoint) else { return }
            guard !shouldSuppressStealthCursorProbe(now: now) else { return }
            let wasIBeam = local.currentCursorKind?.isTextInput == true
            let wasSecureInput = canAutoShowForSecureInput
            beginAutoKeyboardObservationWindow(action: .show(viewPoint: viewPoint, tapTime: now))
            let probeSent = sendStealthCursorProbe(at: imagePoint, now: now)
            if wasIBeam && probeSent {
                let confirmDelay = autoKeyboardIBeamConfirmDelay
                local.autoKeyboardIBeamConfirmTask = Task { [weak self] in
                    try? await Task.sleep(seconds: confirmDelay)
                    guard !Task.isCancelled, let self else { return }
                    self.local.autoKeyboardIBeamConfirmTask = nil
                    guard self.allowsAutoKeyboardForLayout,
                        case .show(let tapPoint, let tapTime) = self.local.autoKeyboardPendingAction,
                        self.local.autoKeyboardNudgeReturnTask == nil,
                        self.local.currentCursorKind?.isTextInput == true
                    else { return }
                    self.triggerAutoKeyboardForIBeam(
                        at: tapPoint,
                        tapTime: tapTime,
                        mode: "native",
                        trigger: "ibeam_retained"
                    )
                }
            } else if wasSecureInput {
                scheduleAutoKeyboardSecureInputConfirm(mode: "native")
            }
        } else if AppSettings.shared.autoShowKeyboard, AppSettings.shared.autoHideKeyboard, isControlling, !usesHardwareKeyboard, !sceneInBackground, !secureInput {
            guard !shouldSuppressStealthCursorProbe(now: now) else { return }
            let wasNonTextPointer = currentCursorIsNonTextPointer
            beginAutoKeyboardObservationWindow(action: .maybeHide(viewPoint: viewPoint, tapTime: now))
            let probeSent = sendStealthCursorProbe(at: imagePoint, now: now)
            if wasNonTextPointer && probeSent {
                let confirmDelay = autoKeyboardIBeamConfirmDelay
                autoKeyboardNonTextConfirmTask = Task { [weak self] in
                    try? await Task.sleep(seconds: confirmDelay)
                    guard !Task.isCancelled, let self else { return }
                    self.autoKeyboardNonTextConfirmTask = nil
                    guard self.allowsAutoKeyboardForLayout,
                        self.isKeyboardVisible,
                        AppSettings.shared.autoShowKeyboard,
                        AppSettings.shared.autoHideKeyboard,
                        !self.usesHardwareKeyboard,
                        !self.sceneInBackground,
                        !self.secureInput,
                        case .maybeHide(_, let tapTime) = self.local.autoKeyboardPendingAction,
                        self.currentCursorIsNonTextPointer
                    else { return }
                    let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
                    Diagnostics.record(category: "keyboard", event: "auto_hide", fields: [
                        "mode": "native",
                        "trigger": "non_text_retained",
                        "cursorKind": self.local.currentCursorKind?.diagnosticName ?? "unknown_visible",
                        "latencyMs": "\(latencyMs)",
                    ])
                    self.setKeyboardVisible(false, automatic: true)
                }
            }
        }
    }

    @discardableResult
    private func sendStealthCursorProbe(at imagePoint: CGPoint, now: CFTimeInterval, scheduleFollowUp: Bool = true) -> Bool {
        guard isControlling, !holdsPointer, pointerButtons.isEmpty, nativeTouchIDs.isEmpty,
            !shouldSuppressStealthCursorProbe(now: now),
            imageSize.width > 0, imageSize.height > 0
        else { return false }
        let clamped = clampToImage(imagePoint)
        // Skip probing in screen corners to avoid accidentally triggering macOS hot corners.
        let cornerMargin: CGFloat = min(28, min(imageSize.width, imageSize.height) / 4)
        let nearLeftOrRight = clamped.x < cornerMargin || clamped.x > imageSize.width - 1 - cornerMargin
        let nearTopOrBottom = clamped.y < cornerMargin || clamped.y > imageSize.height - 1 - cornerMargin
        if nearLeftOrRight && nearTopOrBottom {
            return false
        }
        local.suppressRemotePointerUntil = max(local.suppressRemotePointerUntil, now + 0.65)
        if remotePointerVisible {
            hidePointerForTouch()
        }
        // ScreensharingAgent deduplicates 1px moves on 2x Retina displays and WindowServer/Chromium
        // coalesce 0ms back-to-back nudges. Nudge by at least 1 logical point (>= 2 framebuffer px
        // at 2x) and return 25ms later while staying clear of hot corners.
        let nudgeStep = max(2, ceil(info.framebufferPixelsPerCursorPixel))
        let edgeMargin: CGFloat = imageSize.width > 32 ? 12 : 0
        let minSafeX = edgeMargin
        let maxSafeX = max(minSafeX, imageSize.width - 1 - edgeMargin)
        let nudgedX: CGFloat
        if clamped.x + nudgeStep <= maxSafeX {
            nudgedX = clamped.x + nudgeStep
        } else if clamped.x - nudgeStep >= minSafeX {
            nudgedX = clamped.x - nudgeStep
        } else if clamped.x + nudgeStep < imageSize.width {
            nudgedX = clamped.x + nudgeStep
        } else {
            nudgedX = max(0, clamped.x - nudgeStep)
        }
        let needsSeparatedNudge = !scheduleFollowUp || hypot(clamped.x - pointerPosition.x, clamped.y - pointerPosition.y) < nudgeStep
        local.autoKeyboardNudgeReturnTask?.cancel()
        local.autoKeyboardNudgeReturnTask = nil
        if needsSeparatedNudge {
            // Briefly ignore non-text auto-hide replies that may originate from the offset nudge pixel.
            local.stealthProbeIgnoreHideUntil = max(local.stealthProbeIgnoreHideUntil, now + stealthProbeIgnoreHideWindow)
            let nudgedPoint = CGPoint(x: nudgedX, y: clamped.y)
            setPointerPositionState(nudgedPoint)
            lastPointerMoveTime = now
            sendPointer(at: nudgedPoint, buttons: [])
            local.autoKeyboardNudgeReturnTask = Task { [weak self] in
                try? await Task.sleep(seconds: 0.025)
                guard !Task.isCancelled, let self,
                    self.isControlling,
                    self.pointerButtons.isEmpty,
                    self.nativeTouchIDs.isEmpty,
                    !self.holdsPointer
                else { return }
                self.local.autoKeyboardNudgeReturnTask = nil
                self.local.stealthProbeIgnoreHideUntil = 0
                let returnNow = CACurrentMediaTime()
                self.local.suppressRemotePointerUntil = max(self.local.suppressRemotePointerUntil, returnNow + 0.55)
                self.setPointerPositionState(clamped)
                self.lastPointerMoveTime = returnNow
                self.sendPointer(at: clamped, buttons: [])
            }
        } else {
            local.stealthProbeIgnoreHideUntil = 0
            setPointerPositionState(clamped)
            lastPointerMoveTime = now
            sendPointer(at: clamped, buttons: [])
        }

        if scheduleFollowUp {
            let probeStartTime = max(now, local.lastCursorUpdateTime)
            local.autoKeyboardFollowUpProbeTask?.cancel()
            local.autoKeyboardFollowUpProbeTask = Task { [weak self] in
                try? await Task.sleep(seconds: 0.095)
                guard !Task.isCancelled, let self,
                    self.local.autoKeyboardPendingAction != nil,
                    self.local.lastCursorUpdateTime <= probeStartTime,
                    self.pointerButtons.isEmpty,
                    self.nativeTouchIDs.isEmpty,
                    !self.holdsPointer
                else { return }
                self.local.autoKeyboardFollowUpProbeTask = nil
                let followUpNow = CACurrentMediaTime()
                self.local.suppressRemotePointerUntil = max(self.local.suppressRemotePointerUntil, followUpNow + 0.55)
                self.sendStealthCursorProbe(at: clamped, now: followUpNow, scheduleFollowUp: false)
            }
        }
        return true
    }

    private func canAutoShowKeyboard(at viewPoint: CGPoint) -> Bool {
        _ = viewPoint
        guard allowsAutoKeyboardForLayout,
            AppSettings.shared.autoShowKeyboard,
            isControlling,
            !usesHardwareKeyboard,
            !isKeyboardVisible,
            !sceneInBackground,
            !isWithinPostScrollAutoKeyboardCooldown
        else { return false }
        if let dismiss = local.keyboardManualDismiss {
            let elapsed = ProcessInfo.processInfo.systemUptime - dismiss.time
            if elapsed < 4.0 {
                return false
            } else {
                local.keyboardManualDismiss = nil
            }
        }
        return true
    }

    private func beginAutoKeyboardObservationWindow(action: LocalSessionState.AutoKeyboardPendingAction) {
        cancelAutoKeyboardPending()
        local.autoKeyboardPendingAction = action
        local.autoKeyboardWindowTask = Task { [weak self] in
            try? await Task.sleep(seconds: 0.65)
            guard !Task.isCancelled, let self else { return }
            self.cancelAutoKeyboardPending()
        }
    }

    private func triggerAutoKeyboardIfAllowed(at viewPoint: CGPoint) {
        cancelAutoKeyboardPending()
        guard canAutoShowKeyboard(at: viewPoint) else { return }
        local.lastIBeamTapTime = 0
        local.lastIBeamTapPoint = nil
        setKeyboardVisible(true, automatic: true)
    }

    private func triggerAutoKeyboardForIBeam(
        at viewPoint: CGPoint,
        tapTime: CFTimeInterval,
        mode: String,
        trigger: String
    ) {
        cancelAutoKeyboardPending()
        guard canAutoShowKeyboard(at: viewPoint) else { return }

        if canAutoShowForSecureInput {
            let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
            Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                "mode": mode,
                "trigger": trigger,
                "gate": "secure_input",
                "latencyMs": "\(latencyMs)",
            ])
            local.lastIBeamTapTime = 0
            local.lastIBeamTapPoint = nil
            setKeyboardVisible(true, automatic: true)
            return
        }

        if canQueryFocusedInputViaSSH, local.sshAXTrusted != false {
            let requestHostKey = "\(activeAddress.host.lowercased()):\(activeAddress.port)"
            local.autoKeyboardSSHQueryTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let state = await self.queryFocusedInputViaSSH()
                guard !Task.isCancelled else { return }
                self.local.autoKeyboardSSHQueryTask = nil
                guard self.phase == .connected,
                      "\(self.activeAddress.host.lowercased()):\(self.activeAddress.port)" == requestHostKey,
                      self.canAutoShowKeyboard(at: viewPoint)
                else { return }

                if let state, state.trusted {
                    if state.editable || state.secure {
                        let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
                        Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                            "mode": mode,
                            "trigger": trigger,
                            "gate": state.secure ? "ssh_ax_secure" : "ssh_ax_editable",
                            "bundleID": state.frontmostBundleID,
                            "latencyMs": "\(latencyMs)",
                        ])
                        self.local.lastIBeamTapTime = 0
                        self.local.lastIBeamTapPoint = nil
                        self.setKeyboardVisible(true, automatic: true)
                    } else {
                        Diagnostics.record(category: "keyboard", event: "auto_show_suppressed", fields: [
                            "mode": mode,
                            "trigger": trigger,
                            "reason": "ssh_ax_readonly",
                            "bundleID": state.frontmostBundleID,
                        ])
                    }
                    return
                }

                // AX is untrusted (cached in queryFocusedInputViaSSH) or SSH query timed out/failed -> safe non-AX gate.
                self.applyNonAXIBeamDoubleTapGate(at: viewPoint, tapTime: tapTime, mode: mode, trigger: trigger)
            }
            return
        }

        applyNonAXIBeamDoubleTapGate(at: viewPoint, tapTime: tapTime, mode: mode, trigger: trigger)
    }

    private func applyNonAXIBeamDoubleTapGate(
        at viewPoint: CGPoint,
        tapTime: CFTimeInterval,
        mode: String,
        trigger: String
    ) {
        let dt = tapTime - local.lastIBeamTapTime
        if local.lastIBeamTapTime > 0,
           dt >= 0,
           dt <= 0.55,
           let prevPoint = local.lastIBeamTapPoint,
           hypot(viewPoint.x - prevPoint.x, viewPoint.y - prevPoint.y) <= 44
        {
            local.lastIBeamTapTime = 0
            local.lastIBeamTapPoint = nil
            let latencyMs = Int(((CACurrentMediaTime() - tapTime) * 1000).rounded())
            Diagnostics.record(category: "keyboard", event: "auto_show", fields: [
                "mode": mode,
                "trigger": trigger,
                "gate": "ibeam_double_tap",
                "latencyMs": "\(latencyMs)",
            ])
            setKeyboardVisible(true, automatic: true)
        } else {
            local.lastIBeamTapTime = tapTime
            local.lastIBeamTapPoint = viewPoint
            Diagnostics.record(category: "keyboard", event: "auto_show_suppressed", fields: [
                "mode": mode,
                "trigger": trigger,
                "reason": "ibeam_awaiting_second_tap",
            ])
        }
    }
    #endif
}
