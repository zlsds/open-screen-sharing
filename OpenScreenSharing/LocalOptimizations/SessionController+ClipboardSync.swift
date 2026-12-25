import CoreGraphics
import Foundation

extension SessionController {
    var pastingClipboard: Bool { local.activePasteID != nil }

    func invalidateRemoteClipboardSyncState(resetAutoSyncSkip: Bool = false) {
        local.clipboardTicket &+= 1
        local.lastConfirmedClipboardTicket = local.clipboardTicket
        local.syncedClipboardChangeCount = nil
        local.lastRemoteClipboardFingerprint = nil
        if resetAutoSyncSkip {
            local.skippedAutoSyncClipboardChangeCount = nil
        }
    }

    func cancelPendingClipboardAndPasteState() {
        local.pasteDeferralTimeoutTask?.cancel()
        local.pasteDeferralTimeoutTask = nil
        local.activePasteID = nil
        local.pendingPasteID = nil
        local.deferredInputsAfterPaste.removeAll(keepingCapacity: true)
        local.inFlightClipboardChangeCount = nil
        local.inFlightClipboardTicket = 0
    }

    func handle(clipboard content: ClipboardContent, fingerprint: Data) {
        guard !content.isEmpty else { return }
        if let lastFingerprint = local.lastRemoteClipboardFingerprint,
            lastFingerprint == fingerprint,
            local.clipboardWriteInFlightCount > 0 || ClipboardAccess.changeCount == local.syncedClipboardChangeCount
        {
            return
        }
        #if os(iOS)
        local.pasteboardSyncTask?.cancel()
        local.pasteboardSyncTask = nil
        #endif
        local.clipboardTicket &+= 1
        local.lastConfirmedClipboardTicket = local.clipboardTicket
        local.inFlightClipboardChangeCount = nil
        local.inFlightClipboardTicket = 0
        local.skippedAutoSyncClipboardChangeCount = nil
        local.lastRemoteClipboardFingerprint = fingerprint
        local.clipboardWriteInFlightCount += 1
        let expectedLocalChangeCount = ClipboardAccess.changeCount
        let (expectedSessionGeneration, writeGeneration) = local.clipboardWriteGuard.withLock { state -> (UInt64, UInt64) in
            state.writeGeneration &+= 1
            return (state.sessionGeneration, state.writeGeneration)
        }
        let writeGuard = local.clipboardWriteGuard
        Diagnostics.record(category: "clipboard", event: "received", fields: Self.clipboardDiagnosticFields(content))
        local.clipboardQueue.async { [weak self] in
            let isStillValid: () -> Bool = { [weak self] in
                guard self != nil else { return false }
                let guardMatches = writeGuard.withLock { state in
                    state.sessionGeneration == expectedSessionGeneration
                        && state.writeGeneration == writeGeneration
                }
                return guardMatches && ClipboardAccess.changeCount == expectedLocalChangeCount
            }
            guard isStillValid(),
                let writtenChangeCount = ClipboardAccess.writeClipboard(content, shouldCommit: isStillValid)
            else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.local.clipboardWriteInFlightCount = max(0, self.local.clipboardWriteInFlightCount - 1)
                }
                return
            }
            Task { @MainActor [weak self] in
                ClipboardAccess.shared.noteOwnWrite(changeCount: writtenChangeCount)
                guard let self else { return }
                let stillCurrent = self.local.clipboardWriteGuard.withLock { state in
                    state.sessionGeneration == expectedSessionGeneration
                        && state.writeGeneration == writeGeneration
                }
                if stillCurrent {
                    self.local.syncedClipboardChangeCount = writtenChangeCount
                }
                self.local.clipboardWriteInFlightCount = max(0, self.local.clipboardWriteInFlightCount - 1)
            }
        }
    }

    func sendClipboardToMac() {
        guard !readingClipboard else { return }
        let changeCount = ClipboardAccess.changeCount
        let targetSession = session
        readingClipboard = true
        Task {
            let (content, explanation) = await ClipboardAccess.shared.read()
            let fingerprint = content.isEmpty ? Data() : await Task.detached(priority: .userInitiated) {
                ClipboardAccess.normalizedFingerprint(content)
            }.value
            readingClipboard = false
            if let explanation {
                alert = explanation
            }
            guard !content.isEmpty, phase == .connected,
                let targetSession, let currentSession = self.session,
                (currentSession as AnyObject) === (targetSession as AnyObject)
            else { return }
            sendClipboard(content, fingerprint: fingerprint, changeCount: changeCount)
        }
    }

    #if os(iOS)
    func pasteboardDidChange() {
        guard local.clipboardWriteInFlightCount == 0, !sceneInBackground, phase == .connected,
            clipboardSharing, capabilities.contains(.clipboard),
            ClipboardAccess.shared.allowsAutomaticReading
        else { return }
        let changeCount = ClipboardAccess.changeCount
        guard changeCount != local.syncedClipboardChangeCount,
            changeCount != local.skippedAutoSyncClipboardChangeCount,
            changeCount != local.inFlightClipboardChangeCount,
            !ClipboardAccess.isSyncSuppressed(for: changeCount)
        else { return }
        local.pasteboardSyncTask?.cancel()
        local.pasteboardSyncTask = Task { [weak self] in
            try? await Task.sleep(seconds: 0.15)
            guard !Task.isCancelled, let self, self.local.clipboardWriteInFlightCount == 0,
                !self.sceneInBackground, self.phase == .connected, self.clipboardSharing,
                ClipboardAccess.shared.allowsAutomaticReading
            else { return }
            self.sendChangedClipboard()
        }
    }
    #endif

    @discardableResult
    func sendChangedClipboard(completion: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) -> Bool {
        let changeCount = ClipboardAccess.changeCount
        guard clipboardSharing, phase == .connected, capabilities.contains(.clipboard),
            ClipboardAccess.shared.allowsAutomaticReading,
            !readingClipboard, local.clipboardWriteInFlightCount == 0,
            changeCount != local.syncedClipboardChangeCount,
            changeCount != local.skippedAutoSyncClipboardChangeCount,
            changeCount != local.inFlightClipboardChangeCount,
            !ClipboardAccess.isSyncSuppressed(for: changeCount)
        else { return false }
        let targetSession = session
        readingClipboard = true
        Task { [weak self] in
            let (content, explanation) = await ClipboardAccess.shared.read()
            guard let self else {
                completion(false)
                return
            }
            if let explanation {
                self.alert = explanation
            }
            if ClipboardAccess.containsConcealedOrTransient(in: content) {
                self.readingClipboard = false
                self.local.skippedAutoSyncClipboardChangeCount = changeCount
                Diagnostics.record(category: "clipboard", event: "auto_sync_skipped", fields: [
                    "reason": "concealed_or_transient",
                ])
                completion(false)
                return
            }
            let preHashChangeCount = ClipboardAccess.changeCount
            let sameSessionPreHash =
                targetSession != nil && self.session != nil
                && (self.session as AnyObject) === (targetSession as AnyObject)
            guard !content.isEmpty, self.phase == .connected, sameSessionPreHash,
                self.local.clipboardWriteInFlightCount == 0, preHashChangeCount == changeCount
            else {
                self.readingClipboard = false
                completion(false)
                self.retryAutoSyncIfChanged(currentChangeCount: preHashChangeCount, expectedChangeCount: changeCount)
                return
            }
            let nonTextBytes = ClipboardAccess.nonTextFlavorBytes(in: content)
            if nonTextBytes > ClipboardAccess.maxAutoSyncNonTextBytes {
                self.readingClipboard = false
                self.local.skippedAutoSyncClipboardChangeCount = changeCount
                var fields = Self.clipboardDiagnosticFields(content)
                fields["reason"] = "payload_too_large"
                fields["nonTextBytes"] = "\(nonTextBytes)"
                Diagnostics.record(category: "clipboard", event: "auto_sync_skipped", fields: fields)
                completion(false)
                return
            }
            let fingerprint = await Task.detached(priority: .userInitiated) {
                ClipboardAccess.normalizedFingerprint(content)
            }.value
            self.readingClipboard = false
            let currentChangeCount = ClipboardAccess.changeCount
            let sameSession =
                targetSession != nil && self.session != nil
                && (self.session as AnyObject) === (targetSession as AnyObject)
            guard self.phase == .connected, sameSession,
                self.local.clipboardWriteInFlightCount == 0, currentChangeCount == changeCount
            else {
                completion(false)
                self.retryAutoSyncIfChanged(currentChangeCount: currentChangeCount, expectedChangeCount: changeCount)
                return
            }
            if let lastFingerprint = self.local.lastRemoteClipboardFingerprint, lastFingerprint == fingerprint {
                self.local.syncedClipboardChangeCount = changeCount
                self.local.skippedAutoSyncClipboardChangeCount = nil
                Diagnostics.record(category: "clipboard", event: "auto_sync_skipped", fields: [
                    "reason": "matches_remote",
                ])
                completion(false)
                return
            }
            self.sendClipboard(content, fingerprint: fingerprint, changeCount: changeCount) { [weak self] sent in
                completion(sent)
                guard let self, self.phase == .connected, self.local.clipboardWriteInFlightCount == 0 else { return }
                let latestChangeCount = ClipboardAccess.changeCount
                if latestChangeCount != self.local.syncedClipboardChangeCount,
                    latestChangeCount != self.local.skippedAutoSyncClipboardChangeCount,
                    latestChangeCount != self.local.inFlightClipboardChangeCount,
                    !ClipboardAccess.isSyncSuppressed(for: latestChangeCount),
                    sent || latestChangeCount != changeCount
                {
                    self.sendChangedClipboard()
                }
            }
        }
        return true
    }

    private func retryAutoSyncIfChanged(currentChangeCount: Int, expectedChangeCount: Int) {
        if phase == .connected,
            local.clipboardWriteInFlightCount == 0,
            currentChangeCount != local.syncedClipboardChangeCount,
            currentChangeCount != local.skippedAutoSyncClipboardChangeCount,
            currentChangeCount != local.inFlightClipboardChangeCount,
            !ClipboardAccess.isSyncSuppressed(for: currentChangeCount),
            currentChangeCount != expectedChangeCount
        {
            sendChangedClipboard()
        }
    }

    private func sendPasteShortcut() {
        guard let session else { return }
        sendPasteShortcutBypassingDeferral(to: session)
    }

    private func sendPasteShortcutBypassingDeferral(to targetSession: any RemoteSession) {
        pipeline.noteKeyboardInput()
        let modifier: ModifierKey = (info.dialect == .apple || info.platform == .mac) ? .command : .control
        let modifierHeldRemotely =
            (info.platform == .pc
                ? sentModifiers[modifier] != nil
                : pressedKeys.values.contains { ModifierKey(keysym: $0.keysym) == modifier })
            || lockedModifiers.contains(modifier)
            || pressedModifiers.contains(modifier)
        let modifierKey = modifier.macKey
        let vKey = MacKey(keyCode: info.dialect == .rdp ? 9 : nil, keysym: UInt32(UInt8(ascii: "v")))
        let keyboardType = keyboardType
        let flushedMove = takePendingPointerMove()
        local.inputDispatchQueue.async {
            if let flushedMove {
                flushedMove.session.sendPointer(
                    x: flushedMove.x, y: flushedMove.y, buttons: flushedMove.buttons, clickCount: flushedMove.clickCount)
            }
            if !modifierHeldRemotely {
                targetSession.sendKey(modifierKey, keyboardType: keyboardType, down: true)
            }
            targetSession.sendKey(vKey, keyboardType: keyboardType, down: true)
            targetSession.sendKey(vKey, keyboardType: keyboardType, down: false)
            if !modifierHeldRemotely {
                targetSession.sendKey(modifierKey, keyboardType: keyboardType, down: false)
            }
        }
    }

    private func beginDeferredPaste(for targetSession: any RemoteSession) -> UInt64 {
        flushPendingPointerMoveNow()
        local.nextPasteID &+= 1
        let pasteID = local.nextPasteID
        local.activePasteID = pasteID
        local.pendingPasteID = pasteID
        local.pasteDeferralTimeoutTask?.cancel()
        local.pasteDeferralTimeoutTask = Task { [weak self] in
            try? await Task.sleep(seconds: 0.25)
            guard !Task.isCancelled, let self, self.local.activePasteID == pasteID else { return }
            self.releaseDeferredInputsAfterPaste(for: targetSession, timedOut: true)
        }
        return pasteID
    }

    private func finishDeferredPaste(
        _ pasteID: UInt64,
        for targetSession: any RemoteSession,
        discardMoveIfDifferentSession: Bool = false
    ) {
        if local.pendingPasteID == pasteID {
            local.pendingPasteID = nil
        }
        if local.activePasteID == pasteID {
            releaseDeferredInputsAfterPaste(for: targetSession)
        } else if discardMoveIfDifferentSession {
            discardPendingPointerMove()
        }
    }

    private func releaseDeferredInputsAfterPaste(for targetSession: any RemoteSession, timedOut: Bool = false) {
        local.pasteDeferralTimeoutTask?.cancel()
        local.pasteDeferralTimeoutTask = nil
        local.activePasteID = nil
        let deferred = local.deferredInputsAfterPaste
        local.deferredInputsAfterPaste.removeAll(keepingCapacity: true)
        if timedOut && deferred.contains(where: \.cancelsPendingPaste) {
            local.pendingPasteID = nil
        }
        let sameSessionObject =
            self.session != nil && (self.session as AnyObject) === (targetSession as AnyObject)
        guard sameSessionObject else {
            if timedOut {
                local.pendingPasteID = nil
            }
            discardPendingPointerMove()
            return
        }
        for item in deferred {
            local.inputDispatchQueue.async {
                if let move = item.move {
                    move.session.sendPointer(
                        x: move.x, y: move.y, buttons: move.buttons, clickCount: move.clickCount)
                }
                item.action(targetSession)
            }
        }
        flushPendingPointerMoveNow()
    }

    func pasteFromDevice(_ suppliedContent: ClipboardContent? = nil) {
        guard isControlling, !pastingClipboard, let targetSession = session else { return }
        commandTapPending = false
        let changeCount = ClipboardAccess.changeCount
        if let suppliedContent {
            guard !suppliedContent.isEmpty else { return }
            let pasteID = beginDeferredPaste(for: targetSession)
            textCursorMayHaveMoved()
            sendClipboard(suppliedContent, changeCount: changeCount, pasting: true) { [weak self] _ in
                self?.finishDeferredPaste(pasteID, for: targetSession)
            }
            return
        }
        if clipboardSharing,
            local.clipboardWriteInFlightCount == 0,
            changeCount == local.syncedClipboardChangeCount,
            local.lastRemoteClipboardFingerprint != nil
        {
            flushPendingPointerMoveNow()
            textCursorMayHaveMoved()
            sendPasteShortcut()
            return
        }
        let pasteID = beginDeferredPaste(for: targetSession)
        textCursorMayHaveMoved()
        let snapshot = ClipboardAccess.shared.captureDirectSnapshot()
        local.clipboardQueue.async { [weak self] in
            let content = ClipboardAccess.encodeSnapshot(snapshot)
            let fingerprint = content.isEmpty ? Data() : ClipboardAccess.normalizedFingerprint(content)
            Task { @MainActor [weak self] in
                guard let self, self.local.pendingPasteID == pasteID else { return }
                let sameSessionObject =
                    self.session != nil && (self.session as AnyObject) === (targetSession as AnyObject)
                guard sameSessionObject, self.isControlling, !content.isEmpty else {
                    self.finishDeferredPaste(pasteID, for: targetSession, discardMoveIfDifferentSession: !sameSessionObject)
                    return
                }
                if self.clipboardSharing,
                    let lastFingerprint = self.local.lastRemoteClipboardFingerprint,
                    lastFingerprint == fingerprint
                {
                    self.local.syncedClipboardChangeCount = changeCount
                    self.local.skippedAutoSyncClipboardChangeCount = nil
                    self.sendPasteShortcutBypassingDeferral(to: targetSession)
                    self.finishDeferredPaste(pasteID, for: targetSession)
                    return
                }
                self.sendClipboard(content, fingerprint: fingerprint, changeCount: changeCount, pasting: true) { [weak self] _ in
                    self?.finishDeferredPaste(pasteID, for: targetSession)
                }
            }
        }
    }

    func pasteFromDeviceAsync() {
        guard isControlling, !pastingClipboard, let targetSession = session else { return }
        commandTapPending = false
        let changeCount = ClipboardAccess.changeCount
        if clipboardSharing,
            local.clipboardWriteInFlightCount == 0,
            changeCount == local.syncedClipboardChangeCount,
            local.lastRemoteClipboardFingerprint != nil
        {
            flushPendingPointerMoveNow()
            textCursorMayHaveMoved()
            sendPasteShortcut()
            return
        }
        let pasteID = beginDeferredPaste(for: targetSession)
        Task { [weak self] in
            let (content, explanation) = await ClipboardAccess.shared.read()
            let fingerprint = content.isEmpty ? Data() : await Task.detached(priority: .userInitiated) {
                ClipboardAccess.normalizedFingerprint(content)
            }.value
            guard let self, self.local.pendingPasteID == pasteID else { return }
            if let explanation {
                self.alert = explanation
            }
            let sameSessionObject =
                self.session != nil && (self.session as AnyObject) === (targetSession as AnyObject)
            guard sameSessionObject else {
                self.finishDeferredPaste(pasteID, for: targetSession, discardMoveIfDifferentSession: true)
                return
            }
            if self.isControlling, !content.isEmpty {
                self.commandTapPending = false
                self.textCursorMayHaveMoved()
                if self.clipboardSharing,
                    let lastFingerprint = self.local.lastRemoteClipboardFingerprint,
                    lastFingerprint == fingerprint
                {
                    self.local.syncedClipboardChangeCount = changeCount
                    self.local.skippedAutoSyncClipboardChangeCount = nil
                    self.sendPasteShortcutBypassingDeferral(to: targetSession)
                    self.finishDeferredPaste(pasteID, for: targetSession)
                    return
                }
                self.sendClipboard(content, fingerprint: fingerprint, changeCount: changeCount, pasting: true) { [weak self] _ in
                    self?.finishDeferredPaste(pasteID, for: targetSession)
                }
                return
            }
            self.finishDeferredPaste(pasteID, for: targetSession)
        }
    }

    func sendClipboard(
        _ content: ClipboardContent,
        fingerprint: Data? = nil,
        changeCount: Int = ClipboardAccess.changeCount,
        pasting: Bool = false,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        guard let session else {
            alert = AlertState(title: String(localized: "Clipboard Sync Failed"), message: String(localized: "Not connected."))
            completion?(false)
            return
        }
        if pasting {
            pipeline.noteKeyboardInput()
        }
        local.clipboardTicket &+= 1
        let ticket = local.clipboardTicket
        local.inFlightClipboardChangeCount = changeCount
        local.inFlightClipboardTicket = ticket
        let finish: @Sendable ((any Error)?, Data) -> Void = { [weak self] error, resolvedFingerprint in
            Task { @MainActor in
                guard let self else { return }
                if self.local.inFlightClipboardTicket == ticket {
                    self.local.inFlightClipboardChangeCount = nil
                    self.local.inFlightClipboardTicket = 0
                }
                let sameSession =
                    self.session != nil && (self.session as AnyObject) === (session as AnyObject)
                if let error {
                    if sameSession {
                        self.alert = AlertState(String(localized: "Clipboard Sync Failed"), error: error)
                    }
                    completion?(false)
                    return
                }
                if sameSession {
                    if ticket > self.local.lastConfirmedClipboardTicket {
                        self.local.lastConfirmedClipboardTicket = ticket
                        self.local.syncedClipboardChangeCount = changeCount
                        self.local.skippedAutoSyncClipboardChangeCount = nil
                        self.local.lastRemoteClipboardFingerprint = resolvedFingerprint
                    }
                    var fields = Self.clipboardDiagnosticFields(content)
                    fields["pasting"] = pasting ? "true" : "false"
                    Diagnostics.record(category: "clipboard", event: "sent", fields: fields)
                    completion?(true)
                } else {
                    completion?(false)
                }
            }
        }
        local.clipboardQueue.async {
            let resolvedFingerprint = fingerprint ?? ClipboardAccess.normalizedFingerprint(content)
            do {
                try session.sendClipboard(content, pasting: pasting)
                finish(nil, resolvedFingerprint)
            } catch {
                finish(error, resolvedFingerprint)
            }
        }
    }

    func getClipboardFromMac() {
        local.lastRemoteClipboardFingerprint = nil
        guard let session else {
            alert = AlertState(title: String(localized: "Clipboard Sync Failed"), message: String(localized: "Not connected."))
            return
        }
        do {
            try session.requestClipboard()
        } catch {
            alert = AlertState(String(localized: "Clipboard Sync Failed"), error: error)
        }
    }

    // MARK: - Asynchronous Input Dispatch & Pointer Coalescing

    func takePendingPointerMove() -> LocalSessionState.PendingPointerMove? {
        local.pendingPointerMove.withLock { state in
            guard let move = state.move else { return nil }
            state.move = nil
            state.generation &+= 1
            return move
        }
    }

    func discardPendingPointerMove() {
        local.pendingPointerMove.withLock { state in
            state.move = nil
            state.generation &+= 1
        }
    }

    func flushPendingPointerMoveNow() {
        guard let flushedMove = takePendingPointerMove() else { return }
        local.inputDispatchQueue.async {
            flushedMove.session.sendPointer(
                x: flushedMove.x, y: flushedMove.y, buttons: flushedMove.buttons, clickCount: flushedMove.clickCount)
        }
    }

    func sendPointerMove(at position: CGPoint, buttons: PointerButtons) {
        guard !holdsPointer, let session else { return }
        let x = Int(position.x.rounded(.down))
        let y = Int(position.y.rounded(.down))
        let move = LocalSessionState.PendingPointerMove(session: session, x: x, y: y, buttons: buttons, clickCount: clickCount)
        if pastingClipboard {
            local.pendingPointerMove.withLock { state in
                state.move = move
                state.generation &+= 1
            }
            return
        }
        let scheduledGeneration = local.pendingPointerMove.withLock { state -> UInt64? in
            let wasEmpty = state.move == nil
            state.move = move
            if wasEmpty {
                state.generation &+= 1
                return state.generation
            }
            return nil
        }
        if let scheduledGeneration {
            let pendingState = local.pendingPointerMove
            local.inputDispatchQueue.async {
                let pending = pendingState.withLock { state -> LocalSessionState.PendingPointerMove? in
                    guard state.generation == scheduledGeneration, let move = state.move else { return nil }
                    state.move = nil
                    return move
                }
                if let pending {
                    pending.session.sendPointer(
                        x: pending.x, y: pending.y, buttons: pending.buttons, clickCount: pending.clickCount)
                }
            }
        }
    }

    func dispatchInput(
        cancelsPendingPaste: Bool = false,
        _ action: @escaping @Sendable (any RemoteSession) -> Void
    ) {
        guard let session else { return }
        let flushedMove = takePendingPointerMove()
        if pastingClipboard {
            local.deferredInputsAfterPaste.append((move: flushedMove, cancelsPendingPaste: cancelsPendingPaste, action: action))
            return
        }
        if cancelsPendingPaste && local.pendingPasteID != nil {
            local.pendingPasteID = nil
        }
        local.inputDispatchQueue.async {
            if let flushedMove {
                flushedMove.session.sendPointer(
                    x: flushedMove.x, y: flushedMove.y, buttons: flushedMove.buttons, clickCount: flushedMove.clickCount)
            }
            action(session)
        }
    }

    func flushPendingInput() {
        local.inputDispatchQueue.sync {}
    }
}
