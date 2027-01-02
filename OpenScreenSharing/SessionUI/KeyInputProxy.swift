#if os(iOS)
import GameController
import SwiftUI
import UIKit

enum SoftwareKeyboard {
    case standard, withCandidates
}

final class KeyInputProxy: UIView, UITextInput {
    private static let onScreenKeysHeight: CGFloat = 100

    // UIKit reports the Voice Command key (consumer usage 0xCF) as this press type, without a key; the key starts dictation
    // and a Globe tap shows the input switcher only while a key input delegate exists, and the Globe key's key code is its raw
    // usage (UIKitCore 9127.1.13, iPadOS 27.2 24B5110a, UUID 56EB6C8F-D489-378F-AABA-81975A6D213E,
    // _UIEventHIDPressTypeForKeyboardHIDEvent 0x184d59e50, -[UIDictationController handleHardwareKeyboardGesture] 0x185751be8,
    // -[_UIKeyboardStateManager handleKeyCommand:repeatOkay:beforePublicKeyCommands:] 0x1851fc5d0,
    // -[UIPhysicalKeyboardEvent _keyCode] 0x185678f60, -[UIApplication startDictation:] 0x185a0ba28). The emoji keyboard's
    // input mode reports "emoji" as its primary language.
    static let dictationPressType = 504
    static let globeKeyCodes: Set<Int> = [0x03, 0x29D]
    private static let startDictationAction = NSSelectorFromString("startDictation:")

    private enum SystemInput {
        case dictation, dictationEnding, globe
    }

    private struct RecentCompositionCommit {
        let text: String
        let sessionGeneration: UInt64
        let focusGeneration: UInt64
        let timestamp: ContinuousClock.Instant
    }

    private static let duplicateCommitWindow: Duration = .milliseconds(60)

    weak var controller: SessionController? {
        didSet {
            if oldValue !== controller {
                rebindInputStabilityObserver()
            }
        }
    }
    weak var screen: RemoteScreenUIView?
    private weak var observedStabilityGuard: SessionInputStabilityGuard?
    private var stabilityObserverID: UUID?
    private var boundSessionGeneration: UInt64 = 0
    private var focusGeneration: UInt64 = 0
    private var compositionGeneration: (session: UInt64, focus: UInt64)?
    private var lastCompositionCommit: RecentCompositionCommit?
    private var isInvalidatingComposition = false
    private let isSystemInput: Bool
    private var systemInput: SystemInput?
    private var systemInputEnd: DispatchWorkItem?
    private var acceptsFocus = false
    private var isActivatingFirstResponder = false
    var suppressesSessionEndOnResign = false
    private var pendingTypedText: DispatchWorkItem?
    private var pendingTrimWorkItem: DispatchWorkItem?
    private var accessoryHost: UIHostingController<KeyboardAccessoryBar>?

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .default

    @available(iOS 17, *)
    var inlinePredictionType: UITextInlinePredictionType {
        get { .no }
        set {}
    }

    @available(iOS 18, *)
    var writingToolsBehavior: UIWritingToolsBehavior {
        get { .none }
        set {}
    }


    init(systemInput: Bool = false) {
        isSystemInput = systemInput
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        NotificationCenter.default.addObserver(self, selector: #selector(inputModeDidChange), name: UITextInputMode.currentInputModeDidChangeNotification, object: nil)
        if systemInput {
            inputAssistantItem.leadingBarButtonGroups = []
            inputAssistantItem.trailingBarButtonGroups = []
            return
        }
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "Keyboard Input for Mac")
        accessibilityTraits = .allowsDirectInteraction
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(hardwareKeyboardDidConnect), name: .GCKeyboardDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(hardwareKeyboardDidDisconnect), name: .GCKeyboardDidDisconnect, object: nil)
    }

    deinit {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let stabilityObserverID {
                    observedStabilityGuard?.removeTransitionObserver(stabilityObserverID)
                }
                pendingTypedText?.cancel()
                pendingTrimWorkItem?.cancel()
            }
        }
    }

    private func rebindInputStabilityObserver() {
        if let stabilityObserverID {
            observedStabilityGuard?.removeTransitionObserver(stabilityObserverID)
            self.stabilityObserverID = nil
        }
        observedStabilityGuard = nil
        guard let controller else { return }
        let guardObj = controller.inputStabilityGuard
        observedStabilityGuard = guardObj
        boundSessionGeneration = guardObj.sessionGeneration
        stabilityObserverID = guardObj.addTransitionObserver { [weak self] event in
            guard let self else { return }
            if event.sessionGeneration != self.boundSessionGeneration || event.isGated {
                self.invalidateCompositionForTransition(
                    newSessionGeneration: event.sessionGeneration,
                    reason: event.reason
                )
            }
        }
    }

    private func invalidateCompositionForTransition(newSessionGeneration: UInt64, reason: String) {
        guard !isInvalidatingComposition else { return }
        isInvalidatingComposition = true
        defer { isInvalidatingComposition = false }

        pendingTypedText?.cancel()
        pendingTypedText = nil
        cancelPendingTrim()
        lastCompositionCommit = nil
        compositionGeneration = nil
        boundSessionGeneration = newSessionGeneration

        let hadInFlightState =
            markedRange != nil
            || !document.isEmpty
            || !typedText.isEmpty
            || selection != NSRange(location: 0, length: 0)
        guard hadInFlightState else { return }

        let hadMarkedText = markedRange != nil
        if isFirstResponder {
            inputDelegate?.selectionWillChange(self)
            inputDelegate?.textWillChange(self)
        }
        markedRange = nil
        document = ""
        typedText = ""
        selection = NSRange(location: 0, length: 0)
        if isFirstResponder {
            inputDelegate?.textDidChange(self)
            inputDelegate?.selectionDidChange(self)
        }

        if hadMarkedText {
            var fields: [String: String] = [
                "reason": reason,
                "sessionGeneration": "\(newSessionGeneration)",
                "focusGeneration": "\(focusGeneration)",
                "systemInput": isSystemInput ? "true" : "false",
            ]
            if let controller {
                fields["sessionID"] = controller.debugInfo.sessionID
            }
            Diagnostics.shared.recordEvent(category: "input", event: "ime_composition_invalidated", fields: fields)
        }
    }

    private func syncGenerationAndCheckGate(for kind: String) -> Bool {
        guard !isInvalidatingComposition else { return false }
        if let controller {
            let currentGen = controller.inputStabilityGuard.sessionGeneration
            if currentGen != boundSessionGeneration {
                invalidateCompositionForTransition(
                    newSessionGeneration: currentGen,
                    reason: "session_generation_drift"
                )
            }
            if controller.inputStabilityGuard.checkInputGate(for: kind) {
                invalidateCompositionForTransition(
                    newSessionGeneration: currentGen,
                    reason: "input_gated"
                )
                return false
            }
        }
        return true
    }

    func beginSystemInput() -> Bool {
        acceptsFocus = true
        if !becomeFirstResponder() { acceptsFocus = false }
        return isFirstResponder
    }

    func startDictation() {
        guard isSystemInput, isFirstResponder else { return }
        systemInput = .dictation
        UIApplication.shared.perform(Self.startDictationAction, with: nil)
    }

    func awaitGlobe() {
        guard isSystemInput, isFirstResponder else { return }
        systemInput = .globe
    }

    @objc private func inputModeDidChange() {
        guard isFirstResponder else { return }
        if let controller {
            let currentGen = controller.inputStabilityGuard.sessionGeneration
            if currentGen != boundSessionGeneration || controller.isInputGated {
                invalidateCompositionForTransition(newSessionGeneration: currentGen, reason: "input_mode_change")
            }
        }
        if case .globe = systemInput, textInputMode?.primaryLanguage != "emoji" {
            screen?.endSystemInput()
        } else if !isSystemInput, controller?.softwareKeyboard != nil {
            controller?.softwareKeyboard = keyboardLayout
        }
    }

    private var keyboardLayout: SoftwareKeyboard {
        // On Duo (24C65) the keyboard guide and frame notifications both end at the fold.
        // Switching between English and Pinyin changes only the input mode, not that frame.
        let language = textInputMode?.primaryLanguage?.split(separator: "-").first
        return language == "en" ? .standard : .withCandidates
    }

    private func endSystemInputSoon() {
        systemInputEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.screen?.endSystemInput() }
        systemInputEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: end)
    }

    func dictationRecordingDidEnd() {
        systemInput = .dictationEnding
        endSystemInputSoon()
    }

    func dictationRecognitionFailed() {
        systemInput = .dictationEnding
        endSystemInputSoon()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if !isSystemInput, gestureRecognizer.allowedPressTypes.contains(NSNumber(value: Self.dictationPressType)) {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard let controller, let window, let screen = window.windowScene?.screen,
              let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        else { return }
        let barHeight = accessoryHost?.view.bounds.height ?? 0
        let isUp = frame.intersection(screen.bounds).height > barHeight + Self.onScreenKeysHeight
        let ownsKeyboard = isFirstResponder || isActivatingFirstResponder || (isUp && controller.isKeyboardVisible)
        guard ownsKeyboard else { return }
        if isUp, controller.softwareKeyboard == nil {
            controller.setUsesHardwareKeyboard(false)
            updateKeyboardType(deferReload: true)
        }
        let wasSoftwareKeyboardUp = controller.keyboardPresentation.hasReceivedFrame || controller.softwareKeyboard != nil
        if !isUp, isFirstResponder, !isActivatingFirstResponder, !controller.usesHardwareKeyboard, inputView == nil, wasSoftwareKeyboardUp {
            let applyDismiss = {
                controller.applyKeyboardFrame(isUp: false, layout: nil, dockedHeight: 0)
                controller.endKeyboardSession()
            }
            if let animation = Self.keyboardAnimation(from: notification.userInfo) {
                withAnimation(animation, applyDismiss)
            } else {
                applyDismiss()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isFirstResponder,
                      let controller = self.controller,
                      !controller.usesHardwareKeyboard,
                      !controller.isKeyboardVisible
                else { return }
                if self.screen?.becomeFirstResponder() != true {
                    self.resignFirstResponder()
                }
            }
            return
        }
        let localFrame = window.convert(frame, from: screen.coordinateSpace)
        let isDocked = isUp && localFrame.maxY >= window.bounds.maxY - 1
        let dockedHeight = isDocked ? localFrame.intersection(window.bounds).height : 0
        let nextLayout: SoftwareKeyboard? = isUp ? keyboardLayout : nil
        guard controller.wouldChangeKeyboardFrame(isUp: isUp, layout: nextLayout, dockedHeight: dockedHeight) else {
            return
        }
        if let animation = Self.keyboardAnimation(from: notification.userInfo) {
            withAnimation(animation) {
                controller.applyKeyboardFrame(isUp: isUp, layout: nextLayout, dockedHeight: dockedHeight)
            }
        } else {
            controller.applyKeyboardFrame(isUp: isUp, layout: nextLayout, dockedHeight: dockedHeight)
        }
    }

    private static func keyboardAnimation(from userInfo: [AnyHashable: Any]?) -> Animation? {
        let duration = (userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0
        guard duration.isFinite, duration > 0 else { return nil }
        let rawCurve = (userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.intValue
        switch rawCurve.flatMap(UIView.AnimationCurve.init(rawValue:)) {
        case .linear: return .linear(duration: duration)
        case .easeIn: return .easeIn(duration: duration)
        case .easeOut: return .easeOut(duration: duration)
        case .easeInOut: return .easeInOut(duration: duration)
        default: return .smoothCompat(duration: duration)
        }
    }

    @objc private func hardwareKeyboardDidConnect() {
        controller?.setUsesHardwareKeyboard(true)
        updateKeyboardType()
    }

    @objc private func hardwareKeyboardDidDisconnect() {
        controller?.inputStabilityGuard.releaseTrackedModifiers(reason: "hardware_keyboard_disconnect")
        controller?.setUsesHardwareKeyboard(false)
        updateKeyboardType()
    }

    private func updateKeyboardType(deferReload: Bool = false) {
        let type: UIKeyboardType = !isSystemInput && controller?.usesHardwareKeyboard == true ? .asciiCapable : .default
        guard type != keyboardType else { return }
        keyboardType = type
        guard isFirstResponder else { return }
        if deferReload {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isFirstResponder else { return }
                self.reloadInputViews()
            }
        } else {
            reloadInputViews()
        }
    }

    required init?(coder: NSCoder) {
        fatalError()
    }

    override var canBecomeFirstResponder: Bool { !isSystemInput || acceptsFocus }

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    #if DEBUG
    private lazy var emptyInputView = UIView(frame: .zero)

    var embeddedKeyboardType: UIViewController.Type? {
        !isSystemInput && DeviceModel.isDuo && GCKeyboard.coalesced == nil ? DuoKeyboard.availableType : nil
    }

    override var inputView: UIView? {
        screen?.hasInputArea == true && embeddedKeyboardType != nil ? emptyInputView : nil
    }
    #endif

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            invalidateCompositionForTransition(newSessionGeneration: boundSessionGeneration, reason: "detached_from_window")
            controller?.inputStabilityGuard.releaseTrackedModifiers(reason: "key_input_detached")
            cancelPendingTrim()
            accessoryHost = nil
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            accessoryHost = nil
        }
    }

    override var inputAccessoryView: UIView? {
        guard !isSystemInput, window != nil, !KeyboardAccessoryBar.showsInSession,
            screen?.hasInputArea != true, let controller else { return nil }
        if let accessoryHost { return accessoryHost.view }
        let host = UIHostingController(rootView: KeyboardAccessoryBar(controller: controller))
        if #available(iOS 16, *) {
            host.sizingOptions = .intrinsicContentSize
        }
        host.view.backgroundColor = .clear
        host.view.autoresizingMask = [.flexibleHeight]
        host.view.translatesAutoresizingMaskIntoConstraints = true
        host.view.frame = CGRect(x: 0, y: 0, width: 320, height: KeyboardAccessoryBar.height)
        accessoryHost = host
        return host.view
    }


    private static let maxDocumentUTF16Length = 512
    private static let trimmedDocumentUTF16Length = 256

    private var document = ""
    private var markedRange: NSRange? {
        didSet {
            #if DEBUG
            if !isSystemInput, (oldValue == nil) != (markedRange == nil) {
                controller?.isComposing = markedRange != nil
            }
            #endif
        }
    }
    private var selection = NSRange(location: 0, length: 0)
    private var typedText = ""

    weak var inputDelegate: UITextInputDelegate?
    var markedTextStyle: [NSAttributedString.Key: Any]?

    lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)

    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard syncGenerationAndCheckGate(for: "ime_insert_text") else { return }
        if markedRange != nil,
           let compGen = compositionGeneration,
           compGen != (boundSessionGeneration, focusGeneration)
        {
            invalidateCompositionForTransition(
                newSessionGeneration: boundSessionGeneration,
                reason: "stale_composition_insert"
            )
            return
        }
        let hadMarkedText = markedRange != nil
        if !hadMarkedText,
           !text.isEmpty,
           let recent = lastCompositionCommit,
           recent.text == text,
           recent.sessionGeneration == boundSessionGeneration,
           recent.focusGeneration == focusGeneration,
           ContinuousClock.now - recent.timestamp <= Self.duplicateCommitWindow
        {
            lastCompositionCommit = nil
            var fields: [String: String] = [
                "length": "\(text.count)",
                "sessionGeneration": "\(boundSessionGeneration)",
                "focusGeneration": "\(focusGeneration)",
            ]
            if let controller {
                fields["sessionID"] = controller.debugInfo.sessionID
            }
            Diagnostics.shared.recordEvent(category: "input", event: "ime_duplicate_commit_suppressed", fields: fields)
            return
        }
        let range = markedRange ?? selection
        document = (document as NSString).replacingCharacters(in: range, with: text)
        markedRange = nil
        compositionGeneration = nil
        selection = NSRange(location: range.location + (text as NSString).length, length: 0)
        if hadMarkedText && !text.isEmpty {
            lastCompositionCommit = RecentCompositionCommit(
                text: text,
                sessionGeneration: boundSessionGeneration,
                focusGeneration: focusGeneration,
                timestamp: .now
            )
        } else {
            lastCompositionCommit = nil
        }
        documentDidChange()
        if !isSystemInput, text.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
            forgetTypedText()
        }
    }

    func deleteBackward() {
        guard syncGenerationAndCheckGate(for: "ime_delete_backward") else { return }
        lastCompositionCommit = nil
        if markedRange != nil,
           let compGen = compositionGeneration,
           compGen != (boundSessionGeneration, focusGeneration)
        {
            invalidateCompositionForTransition(
                newSessionGeneration: boundSessionGeneration,
                reason: "stale_composition_delete"
            )
            return
        }
        var deleted = selection
        if deleted.length == 0 {
            guard deleted.location > 0 else {
                if markedRange == nil { deleteBeforeDocument() }
                return
            }
            deleted = (document as NSString).rangeOfComposedCharacterSequence(at: deleted.location - 1)
        }
        if let marked = markedRange {
            deleted = NSIntersectionRange(deleted, marked)
            guard deleted.length > 0 else { return }
            markedRange = marked.length > deleted.length ? NSRange(location: marked.location, length: marked.length - deleted.length) : nil
            if markedRange == nil {
                compositionGeneration = nil
            }
        }
        document = (document as NSString).replacingCharacters(in: deleted, with: "")
        selection = NSRange(location: deleted.location, length: 0)
        documentDidChange()
    }

    private func deleteBeforeDocument() {
        guard syncGenerationAndCheckGate(for: "ime_delete_before_document") else { return }
        if controller?.replaceText(deleting: typedText.count + 1, with: typedText) != true {
            dropTypedText()
        }
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard syncGenerationAndCheckGate(for: "ime_marked_text") else { return }
        lastCompositionCommit = nil
        let text = markedText ?? ""
        let range = markedRange ?? selection
        let length = (text as NSString).length
        document = (document as NSString).replacingCharacters(in: range, with: text)
        markedRange = length > 0 ? NSRange(location: range.location, length: length) : nil
        compositionGeneration = length > 0 ? (session: boundSessionGeneration, focus: focusGeneration) : nil
        let location = min(max(selectedRange.location, 0), length)
        selection = NSRange(location: range.location + location, length: min(max(selectedRange.length, 0), length - location))
        documentDidChange()
    }

    func unmarkText() {
        guard syncGenerationAndCheckGate(for: "ime_unmark_text") else { return }
        guard let marked = markedRange else { return }
        if let compGen = compositionGeneration,
           compGen != (boundSessionGeneration, focusGeneration)
        {
            invalidateCompositionForTransition(
                newSessionGeneration: boundSessionGeneration,
                reason: "stale_composition_unmark"
            )
            return
        }
        let committed = (document as NSString).substring(with: clamped(marked))
        markedRange = nil
        compositionGeneration = nil
        if !committed.isEmpty {
            lastCompositionCommit = RecentCompositionCommit(
                text: committed,
                sessionGeneration: boundSessionGeneration,
                focusGeneration: focusGeneration,
                timestamp: .now
            )
        }
        documentDidChange()
    }

    func replace(_ range: UITextRange, withText text: String) {
        guard syncGenerationAndCheckGate(for: "ime_replace_text") else { return }
        guard let range = nsRange(range) else { return }
        if markedRange == nil, selection == NSRange(location: NSMaxRange(range), length: 0),
           (document as NSString).substring(with: range) == " ", text == "." || text == "。" {
            insertText(" ")
            return
        }
        let length = (text as NSString).length
        let delta = length - range.length
        document = (document as NSString).replacingCharacters(in: range, with: text)
        var clearedMarked = false
        if let marked = markedRange {
            if NSMaxRange(range) <= marked.location {
                markedRange = NSRange(location: marked.location + delta, length: marked.length)
            } else if range.location < NSMaxRange(marked) {
                markedRange = nil
                compositionGeneration = nil
                clearedMarked = true
            }
        }
        if clearedMarked && !text.isEmpty {
            lastCompositionCommit = RecentCompositionCommit(
                text: text,
                sessionGeneration: boundSessionGeneration,
                focusGeneration: focusGeneration,
                timestamp: .now
            )
        } else {
            lastCompositionCommit = nil
        }
        if NSMaxRange(range) <= selection.location {
            selection.location += delta
        } else if range.location < NSMaxRange(selection) {
            selection = NSRange(location: range.location + length, length: 0)
        }
        documentDidChange()
    }

    private func documentDidChange() {
        if case .dictationEnding = systemInput {
            endSystemInputSoon()
        }
        guard isSystemInput else {
            sendTypedText()
            return
        }
        pendingTypedText?.cancel()
        let expectedSessionGen = boundSessionGeneration
        let expectedFocusGen = focusGeneration
        let send = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.boundSessionGeneration == expectedSessionGen,
                  self.focusGeneration == expectedFocusGen,
                  self.controller?.inputStabilityGuard.sessionGeneration == expectedSessionGen,
                  self.controller?.inputStabilityGuard.checkInputGate(for: "ime_deferred_commit") != true
            else {
                self.invalidateCompositionForTransition(
                    newSessionGeneration: self.controller?.inputStabilityGuard.sessionGeneration ?? self.boundSessionGeneration,
                    reason: "deferred_commit_stale_generation"
                )
                return
            }
            self.sendTypedText(notifyDelegateOnTrim: true)
        }
        pendingTypedText = send
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: send)
    }

    private func sendTypedText(notifyDelegateOnTrim: Bool = false) {
        pendingTypedText = nil
        if let controller {
            let currentGen = controller.inputStabilityGuard.sessionGeneration
            if currentGen != boundSessionGeneration || controller.inputStabilityGuard.checkInputGate(for: "ime_commit") {
                invalidateCompositionForTransition(
                    newSessionGeneration: currentGen,
                    reason: "send_typed_text_gated"
                )
                return
            }
        }
        let text = markedRange.map { (document as NSString).replacingCharacters(in: $0, with: "") } ?? document
        if text != typedText {
            let kept = zip(typedText, text).prefix { $0 == $1 }.count
            let deleting = typedText.count - kept
            typedText = text
            if controller?.replaceText(deleting: deleting, with: String(text.dropFirst(kept))) != true {
                dropTypedText()
                return
            }
        }
        if notifyDelegateOnTrim {
            cancelPendingTrim()
            trimCommittedDocumentIfNeeded(notifyDelegate: isFirstResponder)
        } else {
            scheduleTrimIfNeeded()
        }
    }

    private var canTrimCommittedDocument: Bool {
        let length = document.utf16.count
        return markedRange == nil
            && selection.length == 0
            && selection.location == length
            && length > Self.maxDocumentUTF16Length
            && document == typedText
    }

    private func scheduleTrimIfNeeded() {
        guard canTrimCommittedDocument, pendingTrimWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingTrimWorkItem = nil
            guard self.canTrimCommittedDocument else { return }
            self.trimCommittedDocumentIfNeeded(notifyDelegate: self.isFirstResponder)
        }
        pendingTrimWorkItem = work
        DispatchQueue.main.async(execute: work)
    }

    private func cancelPendingTrim() {
        pendingTrimWorkItem?.cancel()
        pendingTrimWorkItem = nil
    }

    private func trimCommittedDocumentIfNeeded(notifyDelegate: Bool) {
        guard canTrimCommittedDocument else { return }
        let nsDocument = document as NSString
        let length = nsDocument.length
        guard length > Self.maxDocumentUTF16Length else { return }
        let targetTrim = length - Self.trimmedDocumentUTF16Length
        let composed = nsDocument.rangeOfComposedCharacterSequence(at: targetTrim)
        let trimUTF16 = NSMaxRange(composed) < length ? NSMaxRange(composed) : composed.location
        guard trimUTF16 > 0, selection.location >= trimUTF16 else { return }
        let trimmed = nsDocument.substring(from: trimUTF16)
        let newLocation = selection.location - trimUTF16
        let newEnd = NSMaxRange(selection) - trimUTF16
        if notifyDelegate {
            inputDelegate?.selectionWillChange(self)
            inputDelegate?.textWillChange(self)
        }
        document = trimmed
        typedText = trimmed
        selection = NSRange(location: newLocation, length: newEnd - newLocation)
        if notifyDelegate {
            inputDelegate?.textDidChange(self)
            inputDelegate?.selectionDidChange(self)
        }
    }

    func forgetTypedText() {
        focusGeneration &+= 1
        lastCompositionCommit = nil
        guard !typedText.isEmpty || markedRange != nil || !document.isEmpty else { return }
        dropTypedText(notifyDelegate: true, clearMarkedText: true)
    }

    private func dropTypedText(notifyDelegate: Bool = true, clearMarkedText: Bool = false) {
        cancelPendingTrim()
        let shouldNotify = notifyDelegate
            && isFirstResponder
            && (clearMarkedText || markedRange == nil)
            && (markedRange != nil || !document.isEmpty || !typedText.isEmpty || selection != NSRange(location: 0, length: 0))
        if shouldNotify {
            inputDelegate?.selectionWillChange(self)
            inputDelegate?.textWillChange(self)
        }
        typedText = ""
        if clearMarkedText {
            markedRange = nil
            compositionGeneration = nil
            document = ""
            selection = NSRange(location: 0, length: 0)
        } else if let marked = markedRange {
            document = (document as NSString).substring(with: marked)
            markedRange = NSRange(location: 0, length: marked.length)
            selection = clamped(NSRange(location: selection.location - marked.location, length: selection.length))
        } else {
            document = ""
            selection = NSRange(location: 0, length: 0)
        }
        if shouldNotify {
            inputDelegate?.textDidChange(self)
            inputDelegate?.selectionDidChange(self)
        }
    }

    func text(in range: UITextRange) -> String? {
        nsRange(range).map { (document as NSString).substring(with: $0) }
    }

    var markedTextRange: UITextRange? {
        markedRange.map(ComposingTextRange.init)
    }

    var selectedTextRange: UITextRange? {
        get { ComposingTextRange(selection) }
        set { if let range = newValue.flatMap(nsRange) { selection = range } }
    }

    var beginningOfDocument: UITextPosition { ComposingTextPosition(0) }

    var endOfDocument: UITextPosition { ComposingTextPosition(documentLength) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = fromPosition as? ComposingTextPosition, let to = toPosition as? ComposingTextPosition else { return nil }
        return ComposingTextRange(NSRange(location: min(from.offset, to.offset), length: abs(to.offset - from.offset)))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let position = position as? ComposingTextPosition else { return nil }
        let offset = position.offset + offset
        return (0...documentLength).contains(offset) ? ComposingTextPosition(offset) : nil
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .left, .up: self.position(from: position, offset: -offset)
        default: self.position(from: position, offset: offset)
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let offset = offset(from: other, to: position)
        return offset < 0 ? .orderedAscending : offset > 0 ? .orderedDescending : .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let from = from as? ComposingTextPosition, let to = toPosition as? ComposingTextPosition else { return 0 }
        return to.offset - from.offset
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        switch direction {
        case .left, .up: range.start
        default: range.end
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        switch direction {
        case .left, .up: textRange(from: beginningOfDocument, to: position)
        default: textRange(from: position, to: endOfDocument)
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .natural
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}


    func firstRect(for range: UITextRange) -> CGRect {
        caretRect
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        caretRect
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        []
    }

    func closestPosition(to point: CGPoint) -> UITextPosition? {
        endOfDocument
    }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        range.end
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        nil
    }

    private var caretRect: CGRect {
        guard let screen, controller != nil else { return .zero }
        let point = screen.convert(screen.viewPoint(for: screen.textInputPosition), to: self)
        let height = UIFont.preferredFont(forTextStyle: .body).lineHeight
        return CGRect(x: point.x, y: point.y - height / 2, width: 2, height: height)
    }

    private var documentLength: Int {
        (document as NSString).length
    }

    private func clamped(_ range: NSRange) -> NSRange {
        let location = min(max(range.location, 0), documentLength)
        return NSRange(location: location, length: min(max(range.length, 0), documentLength - location))
    }

    private func nsRange(_ range: UITextRange) -> NSRange? {
        guard let range = range as? ComposingTextRange else { return nil }
        return clamped(range.range)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if controller?.inputStabilityGuard.checkInputGate(for: "hardware_key_down") == true {
            updateKeyboardType()
            return
        }
        for press in presses {
            if let key = press.key {
                controller?.inputStabilityGuard.noteHardwareKeyPress(key, down: true)
            }
        }
        let unhandled = screen?.handlePresses(presses, phase: .began) ?? presses
        updateKeyboardType()
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key {
                controller?.inputStabilityGuard.noteHardwareKeyPress(key, down: false)
            }
        }
        if controller?.isInputGated == true {
            return
        }
        let unhandled = screen?.handlePresses(presses, phase: .ended) ?? presses
        if !unhandled.isEmpty {
            super.pressesEnded(unhandled, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key {
                controller?.inputStabilityGuard.noteHardwareKeyPress(key, down: false)
            }
        }
        if controller?.isInputGated == true {
            return
        }
        let unhandled = screen?.handlePresses(presses, phase: .cancelled) ?? presses
        if !unhandled.isEmpty {
            super.pressesCancelled(unhandled, with: event)
        }
    }


    override func becomeFirstResponder() -> Bool {
        focusGeneration &+= 1
        lastCompositionCommit = nil
        compositionGeneration = nil
        if let controller {
            boundSessionGeneration = controller.inputStabilityGuard.sessionGeneration
        }
        dropTypedText(notifyDelegate: false, clearMarkedText: true)
        updateKeyboardType()
        isActivatingFirstResponder = true
        let became = super.becomeFirstResponder()
        isActivatingFirstResponder = false
        if became, !isSystemInput {
            controller?.keyboardVisibilityDidChange(true)
        }
        return became
    }

    override func resignFirstResponder() -> Bool {
        cancelPendingTrim()
        if let pendingTypedText {
            pendingTypedText.cancel()
            self.pendingTypedText = nil
            let currentGen = controller?.inputStabilityGuard.sessionGeneration ?? boundSessionGeneration
            if controller?.isInputGated != true, currentGen == boundSessionGeneration {
                sendTypedText()
            }
        }
        focusGeneration &+= 1
        lastCompositionCommit = nil
        compositionGeneration = nil
        cancelPendingTrim()
        let resigned = super.resignFirstResponder()
        if resigned {
            acceptsFocus = false
            dropTypedText(notifyDelegate: false, clearMarkedText: true)
            if isSystemInput {
                systemInput = nil
                systemInputEnd?.cancel()
                systemInputEnd = nil
                if screen?.isReturningFromSystemInputToKeyboard != true,
                   screen?.keyInput.isFirstResponder != true,
                   controller?.isKeyboardVisible == true
                {
                    controller?.endKeyboardSession()
                }
            } else if screen?.isTransitioningToSystemInput != true, !suppressesSessionEndOnResign {
                controller?.inputStabilityGuard.releaseTrackedModifiers(reason: "key_input_resign")
                controller?.endKeyboardSession()
            }
        }
        return resigned
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        screen?.canPerformAction(action, withSender: sender) ?? false
    }

    override func paste(_ sender: Any?) {
        controller?.pasteFromDevice()
    }

    override func target(forAction action: Selector, withSender sender: Any?) -> Any? {
        if action == #selector(paste(_:)) {
            return canPerformAction(action, withSender: sender) ? self : nil
        }
        return controller?.isControlling == true && action != RemoteScreenUIView.mainMenuShortcut ? nil : super.target(forAction: action, withSender: sender)
    }
}

private final class ComposingTextPosition: UITextPosition {
    let offset: Int

    init(_ offset: Int) {
        self.offset = offset
    }
}

private final class ComposingTextRange: UITextRange {
    let range: NSRange

    init(_ range: NSRange) {
        self.range = range
    }

    override var start: UITextPosition { ComposingTextPosition(range.location) }
    override var end: UITextPosition { ComposingTextPosition(NSMaxRange(range)) }
    override var isEmpty: Bool { range.length == 0 }
}
#endif
