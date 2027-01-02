#if os(iOS)
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

final class ScreenInput: NSObject, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    private static let tapSlop: CGFloat = 10
    private static let tapDuration: TimeInterval = 0.35
    private static let multiClickInterval: TimeInterval = 0.5
    private static let pressHold: TimeInterval = 0.3
    private static let pressIndicatorDelay: TimeInterval = 0.15
    private static let mouseCountsPerPoint: CGFloat = 2
    private static let touchMargin: CGFloat = 24
    private static let doubleTapDistance: CGFloat = 40
    private static let wheelPointsPerZoomDoubling: CGFloat = 100
    // Height of the I-beam of macOS 27.0.1 26A434, SkyLight CursorAsset IBeam and IBeamS.
    private static let iBeamPoints: CGFloat = 18
    private static let scrollCoalesceInterval: CFTimeInterval = 0.0155
    private static let scrollDeferredTargetInterval: CFTimeInterval = 0.016
    private static let lanScrollCoalesceInterval: CFTimeInterval = 0.0075
    private static let lanScrollDeferredTargetInterval: CFTimeInterval = 0.008
    private static let scrollMinimumDeferredInterval: CFTimeInterval = 0.002
    private static let nativeTouchMoveCoalesceInterval: CFTimeInterval = 0.008
    private static let nativeTouchMoveMinimumDeferredInterval: CFTimeInterval = 0.002

    private unowned let view: RemoteScreenUIView
    private unowned let controller: SessionController
    private weak var stabilityGuard: SessionInputStabilityGuard?
    private var stabilityObserverID: UUID?

    private var pointerInteraction: UIPointerInteraction!
    private var drag: ScreenDrag!
    private var drop: ScreenDrop!
    private var pinchGesture: UIPinchGestureRecognizer!
    private var rotationGesture: UIRotationGestureRecognizer!
    private var screenTwoFingerPanGesture: UIPanGestureRecognizer?

    private var fingers: Set<UITouch> = []
    private var finger: Finger? {
        didSet {
            if finger == nil { view.pressIndicator.dismiss() }
        }
    }
    private var holdTask: Task<Void, Never>?
    private var nativeTouches: [UITouch: Int64] = [:]
    private var nextNativeTouchID: Int64 = 0
    private var nativeTap: (touch: UITouch, start: CGPoint, time: TimeInterval, travel: CGFloat)?
    private var nativePan: (touch: UITouch, lastLocation: CGPoint, lastTime: TimeInterval, speed: CGFloat, isPanning: Bool)?
    private var pendingNativeTouchMove: (touch: RemoteTouch, isScrollPan: Bool)?
    private var lastNativeTouchMoveSendTime: CFTimeInterval = 0
    private var nativeTouchMoveFlushWork: DispatchWorkItem?
    private var tapStoppedScrollMomentum = false

    private var pointerTouches: Set<UITouch> = []
    private var lockedButtons: PointerButtons = []
    private var handleTouch: UITouch?
    private let systemPointerHover = UIHoverGestureRecognizer()
    private let windowTouches = TouchObserver(target: nil, action: nil)
    private var systemPointerLocation: CGPoint?
    private var suppressedHoverLocation: CGPoint?
    private var systemPointerOverPicture = false {
        didSet {
            if systemPointerOverPicture != oldValue { view.setNeedsRender() }
        }
    }
    private var pointerCursor: StandardCursor?
    private var pointerBeamLength: CGFloat = 0
    private var localPointerImage: (cursor: StandardCursor, beamLength: CGFloat, displayScale: CGFloat, image: CGImage, hotspot: CGPoint)?
    private var lastLockedMoveTime: TimeInterval = 0
    private var lockedMouseSpeed: CGFloat = 0

    private var twoFingerScroll = ScrollStream()
    private var twoFingerPansView = false
    private var twoFingerTranslation = CGPoint.zero
    private var hardwareScroll = ScrollStream()
    private var hardwareScrollPansView = false
    private var hardwareScrollTranslation = CGPoint.zero
    private var wheelScroll = ScrollStream()
    private var wheelZoomsView = false
    private var wheelTranslation = CGPoint.zero

    private var zoomTouches: [UITouch: CGPoint] = [:]
    private var zoomTap: (start: CGPoint, time: TimeInterval, travel: CGFloat)?
    private var lastZoomTap: (location: CGPoint, time: TimeInterval)?

    private var pinchGoesToMac = false
    private var macPinchStarted = false
    private var previousPinchScale: CGFloat = 1
    private var pinchStartZoom: CGFloat = 1
    private var pinchLocation = CGPoint.zero
    private var pinchAnchor = CGPoint.zero
    private var macRotationStarted = false
    private var previousRotation: CGFloat = 0

    init(view: RemoteScreenUIView, controller: SessionController) {
        self.view = view
        self.controller = controller
        super.init()
        installGestures(on: view)
        drag = ScreenDrag(view: view, controller: controller, input: self)
        drop = ScreenDrop(view: view, controller: controller, drag: drag)
        pointerInteraction = UIPointerInteraction(delegate: self)
        view.addInteraction(pointerInteraction)
        PointerLock.addReceiver(self)
        NotificationCenter.default.addObserver(
            self, selector: #selector(pointerLockDidChange(_:)), name: UIPointerLockState.didChangeNotification, object: nil)
        systemPointerHover.addTarget(self, action: #selector(trackSystemPointer(_:)))
        systemPointerHover.delegate = self
        windowTouches.touchBegan = { [weak self] touch in self?.windowTouchBegan(touch) }
        let guardObj = controller.inputStabilityGuard
        stabilityGuard = guardObj
        stabilityObserverID = guardObj.addTransitionObserver { [weak self] event in
            guard let self else { return }
            if event.isGated {
                self.cancelActiveInput(sendRemoteCancellation: false)
            }
        }
    }

    deinit {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let stabilityObserverID {
                    stabilityGuard?.removeTransitionObserver(stabilityObserverID)
                }
                holdTask?.cancel()
                twoFingerScroll.cancelFlush()
                hardwareScroll.cancelFlush()
                wheelScroll.cancelFlush()
                cancelPendingNativeTouchMove()
            }
        }
    }

    func cancelActiveInput() {
        cancelActiveInput(sendRemoteCancellation: !controller.isInputGated)
    }

    func cancelActiveInput(sendRemoteCancellation: Bool) {
        holdTask?.cancel()
        holdTask = nil
        if sendRemoteCancellation {
            endScroll(&twoFingerScroll, velocity: .zero, cancelled: true)
            endScroll(&hardwareScroll, velocity: .zero, cancelled: true)
        } else {
            twoFingerScroll.cancelFlush()
            twoFingerScroll = ScrollStream()
            hardwareScroll.cancelFlush()
            hardwareScroll = ScrollStream()
        }
        wheelScroll.cancelFlush()
        wheelScroll = ScrollStream()
        if macPinchStarted {
            macPinchStarted = false
            if sendRemoteCancellation {
                controller.magnify(by: 0, phase: .cancelled)
            }
        }
        if macRotationStarted {
            macRotationStarted = false
            if sendRemoteCancellation {
                controller.rotate(degrees: 0, phase: .cancelled)
            }
        }
        if !nativeTouches.isEmpty {
            cancelPendingNativeTouchMove()
            if sendRemoteCancellation {
                let active = Set(nativeTouches.keys)
                liftNativeTouches(active, phase: .cancelled)
            } else {
                nativeTouches.removeAll()
            }
        } else {
            cancelPendingNativeTouchMove()
        }
        nativeTap = nil
        nativePan = nil
        tapStoppedScrollMomentum = false
        handleTouch = nil
        zoomTouches.removeAll()
        zoomTap = nil
        fingers.removeAll()
        if let activeFinger = finger {
            if sendRemoteCancellation {
                end(activeFinger, liftedAt: nil)
            } else {
                finger = nil
            }
        }
        let heldLocked = lockedButtons
        lockedButtons = []
        let hadPointerTouches = !pointerTouches.isEmpty
        pointerTouches.removeAll()
        if sendRemoteCancellation {
            if hadPointerTouches {
                controller.setPressedButtons([])
            } else if !heldLocked.isEmpty {
                controller.release(heldLocked)
            }
        }
    }

    func windowDidChange() {
        if view.window == nil {
            cancelActiveInput()
        }
        for recognizer in [systemPointerHover, windowTouches] {
            recognizer.view?.removeGestureRecognizer(recognizer)
            view.window?.addGestureRecognizer(recognizer)
        }
    }


    func installGestures(on surface: UIView) {
        let secondaryTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleSecondaryTap(_:)))
        secondaryTapGesture.numberOfTouchesRequired = 2
        secondaryTapGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]

        let twoFingerPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        twoFingerPanGesture.minimumNumberOfTouches = 2
        twoFingerPanGesture.maximumNumberOfTouches = 2
        twoFingerPanGesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]

        var recognizers: [UIGestureRecognizer] = [secondaryTapGesture, twoFingerPanGesture]
        if surface === view {
            screenTwoFingerPanGesture = twoFingerPanGesture
            pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            rotationGesture = UIRotationGestureRecognizer(target: self, action: #selector(handleRotation(_:)))

            let scrollGesture = UIPanGestureRecognizer(target: self, action: #selector(handleHardwareScroll(_:)))
            scrollGesture.allowedScrollTypesMask = .continuous
            scrollGesture.allowedTouchTypes = []

            let wheelGesture = UIPanGestureRecognizer(target: self, action: #selector(handleWheel(_:)))
            wheelGesture.allowedScrollTypesMask = .discrete
            wheelGesture.allowedTouchTypes = []

            let hoverGesture = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))

            recognizers += [pinchGesture, rotationGesture, scrollGesture, wheelGesture, hoverGesture]
        }
        for recognizer in recognizers {
            recognizer.delegate = self
            recognizer.delaysTouchesEnded = false
            surface.addGestureRecognizer(recognizer)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === systemPointerHover || other === systemPointerHover { return true }
        let transforms: Set<UIGestureRecognizer> = [pinchGesture, rotationGesture]
        return transforms.contains(gestureRecognizer) && transforms.contains(other)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if drag.isDragging, !(gestureRecognizer is UIHoverGestureRecognizer) {
            return false
        }
        let touchesScreen = gestureRecognizer.view === view && gestureRecognizer.numberOfTouches > 0
        if controller.isZoomModeOn, touchesScreen || gestureRecognizer === rotationGesture {
            return false
        }
        if touchesScreen, controller.touchesNatively || !nativeTouches.isEmpty {
            let allowsPortraitKeyboardPan =
                gestureRecognizer === screenTwoFingerPanGesture
                && controller.touchesNatively
                && view.canPanPortraitKeyboardViewport
            if !allowsPortraitKeyboardPan {
                return false
            }
        }
        if gestureRecognizer === pinchGesture || gestureRecognizer === rotationGesture, gestureRecognizer.numberOfTouches > 0,
            !AppSettings.shared.pinchZooms
        {
            return controller.sendsGesturesToMac && !controller.inputStabilityGuard.checkInputGate(for: "gesture")
        }
        if gestureRecognizer === rotationGesture {
            return gestureRecognizer.numberOfTouches == 0
                && controller.sendsGesturesToMac
                && !controller.inputStabilityGuard.checkInputGate(for: "rotation")
        }
        if gestureRecognizer is UITapGestureRecognizer {
            return controller.isControlling && !controller.inputStabilityGuard.checkInputGate(for: "secondary_tap")
        }
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            guard pan.numberOfTouches <= pan.maximumNumberOfTouches else { return false }
            let isLocalViewportPan =
                (gestureRecognizer === screenTwoFingerPanGesture
                    && (!controller.isControlling || (controller.touchesNatively && view.canPanPortraitKeyboardViewport)))
                || (pan.numberOfTouches == 0 && controller.isZoomModeOn)
            if !isLocalViewportPan, controller.inputStabilityGuard.checkInputGate(for: "scroll") {
                return false
            }
            return true
        }
        return true
    }


    func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?, onTrackpad: Bool = false) {
        guard !drag.isDragging else { return }
        if !controller.isZoomModeOn, controller.inputStabilityGuard.checkInputGate(for: "touch_began") {
            if !onTrackpad {
                for touch in touches where touch.type == .direct || touch.type == .pencil {
                    if handleTouch == nil, isPointerLocked, controller.toolbarHandleFrame?.contains(touch.location(in: nil)) == true {
                        handleTouch = touch
                    }
                }
            }
            return
        }
        flushAllPendingScrolls()
        let stoppedMomentum = controller.noteScrollMomentumStopped()
        controller.stopScrollMomentum()
        if nativeTouches.isEmpty && fingers.isEmpty {
            tapStoppedScrollMomentum = stoppedMomentum
        } else if stoppedMomentum {
            tapStoppedScrollMomentum = true
        }
        view.takeKeyFocus()
        if onTrackpad {
            if let tap = view.lastNativeTap { controller.movePointer(to: tap) }
            for touch in touches { fingerBegan(touch) }
            return
        }
        var began: [RemoteTouch] = []
        for touch in touches {
            switch touch.type {
            case .indirectPointer where isPointerLocked:
                break
            case _ where controller.isZoomModeOn:
                zoomTouchBegan(touch)
            case .direct, .pencil:
                if handleTouch == nil, isPointerLocked, controller.toolbarHandleFrame?.contains(touch.location(in: nil)) == true {
                    handleTouch = touch
                } else if controller.touchesNatively {
                    guard view.imageRect.insetBy(dx: -Self.touchMargin, dy: -Self.touchMargin).contains(touch.location(in: view)) else { break }
                    if !nativeTouches.isEmpty {
                        flushPendingNativeTouchMove()
                    }
                    nextNativeTouchID += 1
                    nativeTouches[touch] = nextNativeTouchID
                    if nativeTouches.count == 1 {
                        let location = touch.location(in: view)
                        nativeTap = (touch, location, touch.timestamp, 0)
                        nativePan = (touch, location, touch.timestamp, 0, false)
                        lastNativeTouchMoveSendTime = CACurrentMediaTime()
                    } else {
                        nativeTap = nil
                        nativePan = nil
                    }
                    began.append(nativeTouch(touch, phase: .began))
                } else {
                    fingerBegan(touch)
                }
            case .indirectPointer: pointerBegan(touch, event: event)
            default: break
            }
        }
        controller.sendTouches(began)
    }

    func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !zoomTouches.isEmpty {
            zoomTouchesMoved(touches)
        }
        let hasRemoteTouches = !nativeTouches.isEmpty || !fingers.isEmpty || !pointerTouches.isEmpty
        if hasRemoteTouches, controller.inputStabilityGuard.checkInputGate(for: "touch_moved") {
            cancelActiveInput(sendRemoteCancellation: false)
            return
        }
        if !nativeTouches.isEmpty {
            var movedNative: [RemoteTouch] = []
            for touch in touches where nativeTouches[touch] != nil {
                let location = touch.location(in: view)
                if let tap = nativeTap, tap.touch === touch {
                    nativeTap?.travel = max(tap.travel, hypot(location.x - tap.start.x, location.y - tap.start.y))
                } else {
                    nativeTap = nil
                }
                if var pan = nativePan, pan.touch === touch, nativeTouches.count == 1 {
                    let dt = touch.timestamp - pan.lastTime
                    if dt > 0.001 {
                        let instantSpeed = hypot(location.x - pan.lastLocation.x, location.y - pan.lastLocation.y) / dt
                        pan.speed = pan.speed > 0 ? pan.speed * 0.5 + instantSpeed * 0.5 : instantSpeed
                    }
                    pan.lastLocation = location
                    pan.lastTime = touch.timestamp
                    if !pan.isPanning, let tap = nativeTap, tap.touch === touch, tap.travel > Self.tapSlop {
                        pan.isPanning = true
                    }
                    nativePan = pan
                } else if nativeTouches.count > 1 {
                    nativePan = nil
                }
                movedNative.append(nativeTouch(touch, phase: .moved))
            }
            if !movedNative.isEmpty {
                let isNativeScrollPan = nativePan?.isPanning == true && nativeTouches.count == 1
                if movedNative.count == 1, nativeTouches.count == 1 {
                    let touch = movedNative[0]
                    let now = CACurrentMediaTime()
                    let coalesceInterval = controller.usesLowLatencyScrollCoalescing
                        ? Self.nativeTouchMoveCoalesceInterval
                        : Self.scrollCoalesceInterval
                    let elapsed = now - lastNativeTouchMoveSendTime
                    if elapsed >= coalesceInterval {
                        cancelPendingNativeTouchMove()
                        lastNativeTouchMoveSendTime = now
                        controller.sendTouches([touch], isScrollPan: isNativeScrollPan)
                    } else {
                        pendingNativeTouchMove = (touch, isNativeScrollPan)
                        if nativeTouchMoveFlushWork == nil {
                            let delay = max(coalesceInterval - elapsed, Self.nativeTouchMoveMinimumDeferredInterval)
                            let work = DispatchWorkItem { [weak self] in
                                self?.flushPendingNativeTouchMove()
                            }
                            nativeTouchMoveFlushWork = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                        }
                    }
                } else {
                    flushPendingNativeTouchMove()
                    controller.sendTouches(movedNative, isScrollPan: isNativeScrollPan)
                }
            }
        }
        for touch in touches where zoomTouches[touch] == nil && nativeTouches[touch] == nil {
            switch touch.type {
            case .direct, .pencil: fingerMoved(touch)
            case .indirectPointer: pointerMoved(touch, event: event)
            default: break
            }
        }
    }

    func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if controller.isInputGated {
            for touch in touches {
                if zoomTouches[touch] != nil {
                    zoomTouchEnded(touch, cancelled: false)
                    continue
                }
                if touch === handleTouch {
                    handleTouch = nil
                    if controller.toolbarHandleFrame?.contains(touch.location(in: nil)) == true { controller.tapToolbarHandle() }
                }
            }
            if !nativeTouches.isEmpty || !fingers.isEmpty || !pointerTouches.isEmpty || finger != nil {
                cancelActiveInput(sendRemoteCancellation: false)
            }
            return
        }
        let remaining: Set<UITouch>
        if !nativeTouches.isEmpty {
            let native = touches.filter { nativeTouches[$0] != nil }
            if !native.isEmpty {
                liftNativeTouches(native, phase: .ended)
                remaining = touches.subtracting(native)
            } else {
                remaining = touches
            }
        } else {
            remaining = touches
        }
        for touch in remaining {
            if zoomTouches[touch] != nil {
                zoomTouchEnded(touch, cancelled: false)
                continue
            }
            switch touch.type {
            case .direct, .pencil:
                if touch === handleTouch {
                    handleTouch = nil
                    if controller.toolbarHandleFrame?.contains(touch.location(in: nil)) == true { controller.tapToolbarHandle() }
                } else {
                    fingerEnded(touch, cancelled: false)
                }
            case .indirectPointer: pointerEnded(touch)
            default: break
            }
        }
    }

    func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if controller.isInputGated {
            for touch in touches {
                if zoomTouches[touch] != nil {
                    zoomTouchEnded(touch, cancelled: true)
                    continue
                }
                if touch === handleTouch {
                    handleTouch = nil
                }
            }
            if !nativeTouches.isEmpty || !fingers.isEmpty || !pointerTouches.isEmpty || finger != nil {
                cancelActiveInput(sendRemoteCancellation: false)
            }
            return
        }
        let remaining: Set<UITouch>
        if !nativeTouches.isEmpty {
            let native = touches.filter { nativeTouches[$0] != nil }
            if !native.isEmpty {
                liftNativeTouches(native, phase: .cancelled)
                remaining = touches.subtracting(native)
            } else {
                remaining = touches
            }
        } else {
            remaining = touches
        }
        for touch in remaining {
            if touch === drag.takenTouch {
                fingers.remove(touch)
                pointerTouches.remove(touch)
                if touch === finger?.touch { finger = nil }
                continue
            }
            if zoomTouches[touch] != nil {
                zoomTouchEnded(touch, cancelled: true)
                continue
            }
            switch touch.type {
            case .direct, .pencil:
                if touch === handleTouch {
                    handleTouch = nil
                } else {
                    fingerEnded(touch, cancelled: true)
                }
            case .indirectPointer: pointerEnded(touch)
            default: break
            }
        }
    }


    private func nativeTouch(_ touch: UITouch, phase: TouchPhase) -> RemoteTouch {
        RemoteTouch(id: nativeTouches[touch] ?? 0, phase: phase, location: view.imagePoint(for: touch.location(in: view)))
    }


    private func cancelPendingNativeTouchMove() {
        nativeTouchMoveFlushWork?.cancel()
        nativeTouchMoveFlushWork = nil
        pendingNativeTouchMove = nil
    }

    private func flushPendingNativeTouchMove() {
        nativeTouchMoveFlushWork?.cancel()
        nativeTouchMoveFlushWork = nil
        guard let pending = pendingNativeTouchMove else { return }
        pendingNativeTouchMove = nil
        guard !controller.inputStabilityGuard.checkInputGate(for: "native_touch_flush") else { return }
        lastNativeTouchMoveSendTime = CACurrentMediaTime()
        controller.sendTouches([pending.touch], isScrollPan: pending.isScrollPan)
    }

    private func liftNativeTouches(_ touches: Set<UITouch>, phase: TouchPhase) {
        guard !touches.isEmpty else { return }
        if phase == .ended {
            flushPendingNativeTouchMove()
        } else {
            cancelPendingNativeTouchMove()
        }
        let isNativeScrollPan = nativePan.map { $0.isPanning && touches.contains($0.touch) && nativeTouches.count == 1 } ?? false
        var glideSpeed: Double?
        if phase == .ended, isNativeScrollPan, let pan = nativePan {
            let dt = pan.touch.timestamp - pan.lastTime
            let scale = view.displayScale
            if scale > 0, dt < 0.08, pan.speed > 60 {
                glideSpeed = Double(pan.speed / scale)
            }
        }
        controller.sendTouches(
            touches.map { nativeTouch($0, phase: phase) },
            isScrollPan: isNativeScrollPan,
            scrollGlideSpeed: glideSpeed
        )
        if isNativeScrollPan {
            controller.noteScrollPanEnded()
            if let speed = glideSpeed, speed > 50 {
                controller.noteScrollMomentumStarted(pixelsPerSecondSpeed: speed)
            }
        }
        var completedTapLocation: CGPoint?
        for touch in touches {
            if phase == .ended, let tap = nativeTap, tap.touch === touch {
                nativeTap = nil
                if tap.travel <= Self.tapSlop && touch.timestamp - tap.time <= Self.tapDuration {
                    completedTapLocation = touch.location(in: view)
                }
            } else if nativeTap?.touch === touch || phase == .cancelled {
                nativeTap = nil
            }
            if nativePan?.touch === touch || phase == .cancelled {
                nativePan = nil
            }
            nativeTouches[touch] = nil
        }
        if nativeTouches.isEmpty {
            let stoppedMomentum = tapStoppedScrollMomentum
            tapStoppedScrollMomentum = false
            if let completedTapLocation {
                guard controller.touchesNatively else { return }
                let imagePoint = view.imagePoint(for: completedTapLocation)
                view.lastNativeTap = imagePoint
                guard !view.hasInputArea else { return }
                if controller.isKeyboardVisible || (!stoppedMomentum && !controller.isWithinPostScrollAutoKeyboardCooldown) {
                    controller.handleNativeTouchTap(
                        at: completedTapLocation,
                        imagePoint: imagePoint
                    )
                }
            }
        }
    }


    private func zoomTouchBegan(_ touch: UITouch) {
        let location = touch.location(in: view)
        zoomTouches[touch] = location
        zoomTap = zoomTouches.count == 1 ? (location, touch.timestamp, 0) : nil
    }

    private func zoomTouchesMoved(_ touches: Set<UITouch>) {
        let previous = zoomTouches
        var current = previous
        for touch in touches where previous[touch] != nil {
            current[touch] = touch.location(in: view)
        }
        guard current != previous else { return }
        zoomTouches = current
        if let tap = zoomTap, let location = current.values.first {
            zoomTap?.travel = max(tap.travel, hypot(location.x - tap.start.x, location.y - tap.start.y))
        }
        let from = Self.centroid(of: previous.values)
        let to = Self.centroid(of: current.values)
        var factor: CGFloat = 1
        if current.count > 1 {
            let spreadBefore = Self.spread(of: previous.values, around: from)
            let spreadAfter = Self.spread(of: current.values, around: to)
            if spreadBefore > 0 { factor = spreadAfter / spreadBefore }
        }
        view.setZoom(view.zoom * factor, keeping: view.imagePoint(for: from), at: to)
    }

    private func zoomTouchEnded(_ touch: UITouch, cancelled: Bool) {
        zoomTouches[touch] = nil
        guard zoomTouches.isEmpty else { return }
        let tap = zoomTap
        zoomTap = nil
        guard !cancelled, let tap, tap.travel <= Self.tapSlop, touch.timestamp - tap.time <= Self.tapDuration else {
            lastZoomTap = nil
            return
        }
        let location = touch.location(in: view)
        if let last = lastZoomTap, touch.timestamp - last.time <= Self.multiClickInterval,
            hypot(location.x - last.location.x, location.y - last.location.y) <= Self.doubleTapDistance
        {
            lastZoomTap = nil
            view.toggleZoom(at: location)
        } else {
            lastZoomTap = (location, touch.timestamp)
        }
    }

    private static func centroid(of points: some Collection<CGPoint>) -> CGPoint {
        let count = CGFloat(points.count)
        return CGPoint(x: points.reduce(0) { $0 + $1.x } / count, y: points.reduce(0) { $0 + $1.y } / count)
    }

    private static func spread(of points: some Collection<CGPoint>, around center: CGPoint) -> CGFloat {
        points.reduce(0) { $0 + hypot($1.x - center.x, $1.y - center.y) } / CGFloat(points.count)
    }


    private final class Finger {
        enum Phase {
            case pending
            case pointing
            case dragging
        }

        let touch: UITouch
        let start: CGPoint
        let startTime: TimeInterval
        let startPointer: CGPoint
        var last: CGPoint
        var phase = Phase.pending
        var travel: CGFloat = 0
        private var samples: [(point: CGPoint, time: TimeInterval)]

        init(touch: UITouch, location: CGPoint, pointer: CGPoint) {
            self.touch = touch
            start = location
            startTime = touch.timestamp
            startPointer = pointer
            last = location
            samples = [(location, touch.timestamp)]
        }

        func record(_ location: CGPoint, at time: TimeInterval) {
            travel = max(travel, hypot(location.x - start.x, location.y - start.y))
            last = location
            samples.append((location, time))
            samples.removeAll { time - $0.time > 0.1 }
        }

        func velocity(at time: TimeInterval) -> CGPoint {
            guard let first = samples.first, let last = samples.last, time - last.time < 0.05, last.time - first.time > 0.008 else { return .zero }
            let interval = last.time - first.time
            return CGPoint(x: (last.point.x - first.point.x) / interval, y: (last.point.y - first.point.y) / interval)
        }

        func isTap(endedAt time: TimeInterval) -> Bool {
            travel <= ScreenInput.tapSlop && time - startTime <= ScreenInput.tapDuration
        }
    }

    private func fingerBegan(_ touch: UITouch) {
        fingers.insert(touch)
        guard fingers.count == 1 else {
            if let finger { end(finger, liftedAt: nil) }
            return
        }
        let next = Finger(touch: touch, location: touch.location(in: view), pointer: controller.pointerPosition)
        finger = next
        guard controller.isControlling else { return }
        view.pressIndicator.beginHold(delay: Self.pressIndicatorDelay, duration: Self.pressHold - Self.pressIndicatorDelay)
        holdTask = Task { [weak self] in
            try? await Task.sleep(seconds: Self.pressHold)
            guard !Task.isCancelled, let self, self.finger === next, next.phase == .pending else { return }
            self.beginDrag(next)
        }
    }

    private func fingerMoved(_ touch: UITouch) {
        guard let finger, finger.touch === touch else { return }
        let location = touch.location(in: view)
        let delta = CGPoint(x: location.x - finger.last.x, y: location.y - finger.last.y)
        finger.record(location, at: touch.timestamp)
        if finger.phase == .pending, finger.travel > Self.tapSlop {
            finger.phase = .pointing
            view.pressIndicator.dismiss()
        }
        let velocity = finger.velocity(at: touch.timestamp)
        movePointer(by: delta, speed: hypot(velocity.x, velocity.y))
        if finger.phase == .dragging { drag.begin(with: touch, relative: true) }
    }

    private func fingerEnded(_ touch: UITouch, cancelled: Bool) {
        fingers.remove(touch)
        guard let finger, finger.touch === touch else { return }
        end(finger, liftedAt: cancelled ? nil : touch.timestamp)
    }

    private func end(_ finger: Finger, liftedAt time: TimeInterval?) {
        self.finger = nil
        holdTask?.cancel()
        holdTask = nil
        let stoppedMomentum = tapStoppedScrollMomentum
        if fingers.isEmpty {
            tapStoppedScrollMomentum = false
        }
        switch finger.phase {
        case .pending:
            guard let time, finger.isTap(endedAt: time), controller.isControlling else { break }
            controller.movePointer(to: finger.startPointer)
            controller.click(.primary)
            if !view.hasInputArea,
               controller.isKeyboardVisible || (!stoppedMomentum && !controller.isWithinPostScrollAutoKeyboardCooldown)
            {
                controller.handleTrackpadPrimaryTap(at: view.viewPoint(for: finger.startPointer))
            }
        case .pointing:
            break
        case .dragging:
            controller.release(.primary)
        }
    }

    private func beginDrag(_ finger: Finger) {
        holdTask?.cancel()
        holdTask = nil
        guard !controller.inputStabilityGuard.checkInputGate(for: "drag_begin") else {
            self.finger = nil
            return
        }
        finger.phase = .dragging
        controller.press(.primary, clickCount: 1)
        view.pressIndicator.press()
        if #available(iOS 17.5, *) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred(at: finger.last)
        } else {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    func movePointer(by delta: CGPoint, speed: CGFloat, attenuateForZoom: Bool = true) {
        guard !controller.inputStabilityGuard.checkInputGate(for: "pointer_move") else { return }
        let zoomFactor = attenuateForZoom ? max(1, view.zoom) : 1
        let baseGain: CGFloat = attenuateForZoom ? max(1.0, 1.2 / zoomFactor.squareRoot()) : 1.2
        let gain = baseGain + min(speed / 1200, 1.8) / zoomFactor.squareRoot()
        let scale = view.displayScale
        guard scale > 0 else { return }
        controller.movePointer(
            to: CGPoint(
                x: controller.pointerPosition.x + delta.x * gain / scale,
                y: controller.pointerPosition.y + delta.y * gain / scale
            ))
        view.keepPointerVisible()
    }


    private nonisolated enum ScrollStreamKind: Sendable {
        case twoFinger
        case hardware
    }

    private struct ScrollStream {
        var usesPhases = false
        var lowLatencyCoalescing = false
        var started = false
        var remainder = CGPoint.zero
        var pendingDelta = CGPoint.zero
        var lastFlushTime: CFTimeInterval = 0
        var flushWork: DispatchWorkItem?

        mutating func cancelFlush() {
            flushWork?.cancel()
            flushWork = nil
        }
    }

    private func scroll(_ stream: inout ScrollStream, kind: ScrollStreamKind?, by delta: CGPoint) {
        guard !controller.inputStabilityGuard.checkInputGate(for: "scroll") else {
            stream.cancelFlush()
            stream.pendingDelta = .zero
            stream.remainder = .zero
            stream.started = false
            return
        }
        let scale = view.displayScale
        guard scale > 0 else { return }
        if stream.usesPhases {
            let now = CACurrentMediaTime()
            if !stream.started {
                stream.cancelFlush()
                stream.pendingDelta = .zero
                stream.lastFlushTime = now
                stream.started = true
                controller.scroll(byPixels: CGPoint(x: delta.x / scale, y: delta.y / scale), phase: .began)
                return
            }
            stream.pendingDelta.x += delta.x
            stream.pendingDelta.y += delta.y
            let coalesceInterval = stream.lowLatencyCoalescing
                ? Self.lanScrollCoalesceInterval
                : Self.scrollCoalesceInterval
            let deferredTargetInterval = stream.lowLatencyCoalescing
                ? Self.lanScrollDeferredTargetInterval
                : Self.scrollDeferredTargetInterval
            let elapsed = now - stream.lastFlushTime
            if elapsed >= coalesceInterval {
                let flushed = stream.pendingDelta
                stream.pendingDelta = .zero
                stream.lastFlushTime = now
                stream.cancelFlush()
                controller.scroll(byPixels: CGPoint(x: flushed.x / scale, y: flushed.y / scale), phase: .changed)
            } else if stream.flushWork == nil, let kind {
                let delay = max(deferredTargetInterval - elapsed, Self.scrollMinimumDeferredInterval)
                let work = DispatchWorkItem { [weak self] in
                    self?.flushDeferredScroll(kind)
                }
                stream.flushWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
            return
        }
        stream.remainder.x += delta.x
        stream.remainder.y += delta.y
        let sendX = stream.remainder.x.rounded(.towardZero)
        let sendY = stream.remainder.y.rounded(.towardZero)
        guard sendX != 0 || sendY != 0 else { return }
        stream.remainder.x -= sendX
        stream.remainder.y -= sendY
        controller.scroll(byPixels: CGPoint(x: sendX / scale, y: sendY / scale))
    }

    private func flushDeferredScroll(_ kind: ScrollStreamKind) {
        switch kind {
        case .twoFinger:
            flushPendingScroll(&twoFingerScroll)
        case .hardware:
            flushPendingScroll(&hardwareScroll)
        }
    }

    private func flushPendingScroll(_ stream: inout ScrollStream) {
        stream.cancelFlush()
        guard stream.started, stream.pendingDelta != .zero else { return }
        guard !controller.inputStabilityGuard.checkInputGate(for: "scroll_flush") else {
            stream.pendingDelta = .zero
            stream.started = false
            return
        }
        let scale = view.displayScale
        let flushed = stream.pendingDelta
        stream.pendingDelta = .zero
        guard scale > 0 else { return }
        stream.lastFlushTime = CACurrentMediaTime()
        controller.scroll(byPixels: CGPoint(x: flushed.x / scale, y: flushed.y / scale), phase: .changed)
    }

    private func flushAllPendingScrolls() {
        flushPendingScroll(&hardwareScroll)
        flushPendingScroll(&twoFingerScroll)
    }

    private func endScroll(_ stream: inout ScrollStream, velocity: CGPoint, cancelled: Bool) {
        stream.cancelFlush()
        guard stream.started else {
            stream.pendingDelta = .zero
            return
        }
        if controller.isInputGated {
            stream.pendingDelta = .zero
            stream.started = false
            return
        }
        if !cancelled, stream.pendingDelta != .zero {
            let scale = view.displayScale
            let flushed = stream.pendingDelta
            stream.pendingDelta = .zero
            if scale > 0 {
                controller.scroll(byPixels: CGPoint(x: flushed.x / scale, y: flushed.y / scale), phase: .changed)
            }
        } else {
            stream.pendingDelta = .zero
        }
        stream.started = false
        controller.scroll(byPixels: .zero, phase: cancelled ? .cancelled : .ended)
        controller.noteScrollPanEnded()
        if !cancelled {
            let scale = view.displayScale
            if scale > 0 {
                let pixelsPerSecond = CGPoint(x: velocity.x / scale, y: velocity.y / scale)
                let speed = Double(hypot(pixelsPerSecond.x, pixelsPerSecond.y))
                if controller.sendsGesturesToMac, speed > 50 {
                    controller.noteScrollMomentumStarted(pixelsPerSecondSpeed: speed)
                }
                controller.startScrollMomentum(pixelsPerSecond: pixelsPerSecond)
            }
        }
    }


    @objc private func handleSecondaryTap(_ gesture: UITapGestureRecognizer) {
        guard !controller.inputStabilityGuard.checkInputGate(for: "secondary_tap") else { return }
        flushAllPendingScrolls()
        controller.click(.secondary)
    }

    @objc private func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        switch gesture.state {
        case .began:
            flushPendingScroll(&hardwareScroll)
            if twoFingerScroll.started {
                endScroll(&twoFingerScroll, velocity: .zero, cancelled: true)
            }
            twoFingerTranslation = .zero
            twoFingerPansView =
                !controller.isControlling
                || (gesture === screenTwoFingerPanGesture
                    && controller.touchesNatively
                    && view.canPanPortraitKeyboardViewport)
            twoFingerScroll.cancelFlush()
            twoFingerScroll = ScrollStream(
                usesPhases: controller.sendsGesturesToMac,
                lowLatencyCoalescing: controller.usesLowLatencyScrollCoalescing
            )
            fallthrough
        case .changed:
            let delta = CGPoint(x: translation.x - twoFingerTranslation.x, y: translation.y - twoFingerTranslation.y)
            guard delta != .zero else { return }
            twoFingerTranslation = translation
            if twoFingerPansView {
                view.panViewport(by: delta)
            } else {
                scroll(&twoFingerScroll, kind: .twoFinger, by: delta)
            }
        case .ended:
            if !twoFingerPansView, !twoFingerScroll.started, twoFingerTranslation != .zero {
                controller.noteScrollPanEnded()
            }
            endScroll(&twoFingerScroll, velocity: gesture.velocity(in: view), cancelled: false)
        default:
            if !twoFingerPansView, !twoFingerScroll.started, twoFingerTranslation != .zero {
                controller.noteScrollPanEnded()
            }
            endScroll(&twoFingerScroll, velocity: .zero, cancelled: true)
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began {
            pinchGoesToMac =
                controller.sendsGesturesToMac && !controller.isZoomModeOn
                && (gesture.numberOfTouches == 0 || !AppSettings.shared.pinchZooms)
        }
        if pinchGoesToMac {
            handleMacPinch(gesture)
            return
        }
        switch gesture.state {
        case .began:
            pinchStartZoom = view.zoom / gesture.scale
            pinchLocation = gesture.location(in: view)
            pinchAnchor = view.imagePoint(for: pinchLocation)
        case .changed:
            let zoom = pinchStartZoom * gesture.scale
            if zoom > 1 {
                view.setZoom(zoom, keeping: pinchAnchor, at: pinchLocation)
            } else if view.zoom != 1 {
                view.applyScale(.fit)
                pinchAnchor = view.imagePoint(for: pinchLocation)
            }
        default:
            break
        }
    }

    private func handleMacPinch(_ gesture: UIPinchGestureRecognizer) {
        if controller.inputStabilityGuard.checkInputGate(for: "pinch") {
            macPinchStarted = false
            return
        }
        switch gesture.state {
        case .began:
            flushAllPendingScrolls()
            macPinchStarted = false
            previousPinchScale = 1
            fallthrough
        case .changed:
            if !macPinchStarted {
                macPinchStarted = true
                controller.magnify(by: gesture.scale - 1, phase: .began)
            } else {
                controller.magnify(by: gesture.scale / previousPinchScale - 1, phase: .changed)
            }
            previousPinchScale = gesture.scale
        default:
            if macPinchStarted {
                controller.magnify(by: 0, phase: gesture.state == .ended ? .ended : .cancelled)
            }
            macPinchStarted = false
        }
    }

    @objc private func handleRotation(_ gesture: UIRotationGestureRecognizer) {
        if controller.inputStabilityGuard.checkInputGate(for: "rotation") {
            macRotationStarted = false
            return
        }
        switch gesture.state {
        case .began:
            flushAllPendingScrolls()
            macRotationStarted = false
            previousRotation = 0
        case .changed:
            let phase: GesturePhase
            if !macRotationStarted {
                guard abs(gesture.rotation) > 0.08 else { return }
                macRotationStarted = true
                phase = .began
            } else {
                phase = .changed
            }
            controller.rotate(degrees: -(gesture.rotation - previousRotation) * 180 / .pi, phase: phase)
            previousRotation = gesture.rotation
        default:
            if macRotationStarted {
                controller.rotate(degrees: 0, phase: gesture.state == .ended ? .ended : .cancelled)
            }
            macRotationStarted = false
        }
    }


    @objc private func handleHardwareScroll(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        switch gesture.state {
        case .began:
            flushPendingScroll(&twoFingerScroll)
            if hardwareScroll.started {
                endScroll(&hardwareScroll, velocity: .zero, cancelled: true)
            }
            hardwareScrollTranslation = .zero
            hardwareScrollPansView = controller.isZoomModeOn
            hardwareScroll.cancelFlush()
            hardwareScroll = ScrollStream(
                usesPhases: controller.sendsGesturesToMac,
                lowLatencyCoalescing: controller.usesLowLatencyScrollCoalescing
            )
            fallthrough
        case .changed:
            let delta = CGPoint(x: translation.x - hardwareScrollTranslation.x, y: translation.y - hardwareScrollTranslation.y)
            guard delta != .zero else { return }
            hardwareScrollTranslation = translation
            if hardwareScrollPansView {
                view.panViewport(by: delta)
            } else {
                scroll(&hardwareScroll, kind: .hardware, by: delta)
            }
        case .ended:
            endScroll(&hardwareScroll, velocity: gesture.velocity(in: view), cancelled: false)
        default:
            endScroll(&hardwareScroll, velocity: .zero, cancelled: true)
        }
    }

    @objc private func handleWheel(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        switch gesture.state {
        case .began:
            flushAllPendingScrolls()
            wheelTranslation = .zero
            wheelScroll = ScrollStream()
            wheelZoomsView = controller.isZoomModeOn
            fallthrough
        case .changed:
            let delta = CGPoint(x: translation.x - wheelTranslation.x, y: translation.y - wheelTranslation.y)
            guard delta != .zero else { return }
            wheelTranslation = translation
            if wheelZoomsView {
                let location = gesture.location(in: view)
                let factor = pow(2, delta.y / Self.wheelPointsPerZoomDoubling)
                view.setZoom(view.zoom * factor, keeping: view.imagePoint(for: location), at: location)
            } else {
                scroll(&wheelScroll, kind: nil, by: delta)
            }
        default:
            break
        }
    }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        guard !isPointerLocked, !controller.isZoomModeOn else { return }
        if controller.inputStabilityGuard.checkInputGate(for: "pointer_hover") { return }
        switch gesture.state {
        case .began, .changed:
            guard !isSuppressedHover(gesture) else { return }
            let location = gesture.location(in: view)
            if view.imageRect.insetBy(dx: -40, dy: -40).contains(location) {
                controller.movePointer(to: view.imagePoint(for: location))
            }
        default:
            controller.pointerLeftScreen()
        }
    }


    private func pointerBegan(_ touch: UITouch, event: UIEvent?) {
        pointerTouches.insert(touch)
        controller.movePointer(to: view.imagePoint(for: touch.location(in: view)))
        controller.setPressedButtons(buttons(from: event))
    }

    private func pointerMoved(_ touch: UITouch, event: UIEvent?) {
        guard pointerTouches.contains(touch) else { return }
        controller.movePointer(to: view.imagePoint(for: touch.location(in: view)))
        let buttons = buttons(from: event)
        if buttons != controller.pointerButtons {
            controller.setPressedButtons(buttons)
        }
        drag.begin(with: touch, relative: false)
    }

    private func pointerEnded(_ touch: UITouch) {
        guard pointerTouches.remove(touch) != nil, pointerTouches.isEmpty else { return }
        controller.setPressedButtons([])
    }

    private func buttons(from event: UIEvent?) -> PointerButtons {
        guard let mask = event?.buttonMask else { return .primary }
        var buttons: PointerButtons = []
        if mask.contains(.primary) { buttons.insert(.primary) }
        if mask.contains(.secondary) { buttons.insert(.secondary) }
        if mask.contains(.button(3)) { buttons.insert(.middle) }
        return buttons.isEmpty ? .primary : buttons
    }


    private var isPointerLocked: Bool {
        !controller.sceneInBackground && PointerLock.isLocked(view.window?.windowScene)
    }

    func lockedMouseMoved(by counts: CGPoint) {
        guard isPointerLocked, counts.x.isFinite, counts.y.isFinite else { return }
        guard !controller.inputStabilityGuard.checkInputGate(for: "locked_mouse_move") else { return }
        if hardwareScroll.flushWork != nil || twoFingerScroll.flushWork != nil {
            flushAllPendingScrolls()
        }
        let delta = CGPoint(x: counts.x / Self.mouseCountsPerPoint, y: counts.y / Self.mouseCountsPerPoint)
        let now = CACurrentMediaTime()
        let interval = min(max(now - lastLockedMoveTime, 0.001), 0.1)
        lastLockedMoveTime = now
        lockedMouseSpeed += (hypot(delta.x, delta.y) / interval - lockedMouseSpeed) * min(1, interval / 0.05)
        movePointer(by: delta, speed: lockedMouseSpeed, attenuateForZoom: false)
    }

    func lockedMouseButton(_ button: PointerButtons, pressed: Bool) {
        guard isPointerLocked else { return }
        if controller.inputStabilityGuard.checkInputGate(for: "locked_mouse_button") {
            if !pressed {
                lockedButtons.remove(button)
            }
            return
        }
        flushAllPendingScrolls()
        if pressed {
            controller.noteScrollMomentumStopped()
            controller.stopScrollMomentum()
            view.takeKeyFocus()
            lockedButtons.insert(button)
            controller.press(button)
        } else if lockedButtons.remove(button) != nil {
            controller.release(button)
        }
    }

    @objc private func pointerLockDidChange(_ notification: Notification) {
        guard let scene = notification.userInfo?[UIPointerLockState.sceneUserInfoKey] as? UIScene,
            scene === view.window?.windowScene
        else { return }
        lockedMouseSpeed = 0
        let locked = isPointerLocked
        if controller.isPointerLocked != locked {
            controller.isPointerLocked = locked
        }
        let held = lockedButtons
        lockedButtons = []
        if !pointerTouches.isEmpty {
            pointerTouches.removeAll()
            controller.setPressedButtons([])
        } else if !held.isEmpty {
            controller.release(held)
        }
        if isPointerLocked, let systemPointerLocation {
            self.systemPointerLocation = nil
            controller.updateSystemPointerHover(nil)
            controller.movePointer(to: view.imagePoint(for: view.convert(systemPointerLocation, from: nil)))
            view.keepPointerVisible()
        } else if isPointerLocked {
            controller.updateSystemPointerHover(nil)
        }
        pointerInteraction.invalidate()
    }

    private func isSuppressedHover(_ gesture: UIHoverGestureRecognizer) -> Bool {
        if #available(iOS 16.1, *), gesture.zOffset > 0 {
            suppressedHoverLocation = nil
            return false
        }
        let location = gesture.location(in: nil)
        if let suppressedHoverLocation,
            hypot(location.x - suppressedHoverLocation.x, location.y - suppressedHoverLocation.y) < 1
        {
            return true
        }
        suppressedHoverLocation = nil
        return false
    }

    @objc private func trackSystemPointer(_ gesture: UIHoverGestureRecognizer) {
        guard !isPointerLocked else {
            controller.updateSystemPointerHover(nil)
            return
        }
        switch gesture.state {
        case .began, .changed:
            guard !isSuppressedHover(gesture) else { return }
            let location = gesture.location(in: nil)
            systemPointerLocation = location
            if controller.lastSystemPointerLocation != location {
                controller.lastSystemPointerLocation = location
            }
            let overPicture = view.imageRect.contains(gesture.location(in: view))
            if controller.isSystemPointerOverPicture != overPicture {
                controller.isSystemPointerOverPicture = overPicture
            }
            var fromPointer = true
            if #available(iOS 16.1, *) { fromPointer = gesture.zOffset == 0 }
            systemPointerOverPicture = overPicture && fromPointer
            controller.updateSystemPointerHover(fromPointer ? location : nil)
        default:
            controller.updateSystemPointerHover(nil)
        }
    }

    private func windowTouchBegan(_ touch: UITouch) {
        if touch.type != .indirectPointer {
            if let location = systemPointerLocation ?? controller.lastSystemPointerLocation {
                suppressedHoverLocation = location
            }
            if systemPointerOverPicture, controller.touchesNatively {
                controller.hidePointerForTouch()
            }
            systemPointerLocation = nil
            systemPointerOverPicture = false
            controller.updateSystemPointerHover(nil)
        } else {
            suppressedHoverLocation = nil
            if !isPointerLocked {
                systemPointerLocation = touch.location(in: nil)
                if controller.lastSystemPointerLocation != systemPointerLocation {
                    controller.lastSystemPointerLocation = systemPointerLocation
                }
            }
        }
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest, defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        guard view.imageRect.contains(request.location) else { return nil }
        return UIPointerRegion(rect: view.imageRect, identifier: (controller.isZoomModeOn ? "zoom" : "screen") as NSString)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        guard (region.identifier as? NSString) == "screen", controller.isControlling else { return nil }
        guard let pointerCursor else { return .hidden() }
        return PointerShape.style(for: pointerCursor, beamLength: pointerBeamLength)
    }

    func showsCursorAsPointer(_ shape: CursorShape?, visible: Bool, scale: CGFloat) -> Bool {
        let cursor = visible && AppSettings.shared.cursorStyle == .system ? shape?.kind : nil
        let beamLength = Self.iBeamPoints * scale * controller.info.cursorPixelsPerPoint
        if cursor != pointerCursor || (cursor == .iBeam || cursor == .verticalIBeam) && beamLength != pointerBeamLength {
            pointerCursor = cursor
            pointerBeamLength = beamLength
            pointerInteraction.invalidate()
        }
        return pointerCursor != nil && systemPointerOverPicture && !isPointerLocked && controller.isControlling
            && !controller.isZoomModeOn
    }

    var canSkipCursorPositionRedraw: Bool {
        pointerCursor != nil && systemPointerOverPicture && !isPointerLocked && controller.isControlling
            && !controller.isZoomModeOn && AppSettings.shared.cursorStyle == .system
    }

    func localPointer(for shape: CursorShape?, scale: CGFloat) -> CursorShape? {
        guard let shape, scale > 0 else { return nil }
        let displayScale = view.traitCollection.displayScale
        if case .theme(let id) = AppSettings.shared.cursorStyle {
            guard let kind = shape.kind, let drawn = CursorThemeStore.shared.theme(id: id)?.image(for: kind, scale: displayScale) else {
                return nil
            }
            return CursorShape(
                image: drawn.image, hotspot: CGPoint(x: drawn.hotspot.x / scale, y: drawn.hotspot.y / scale), kind: kind,
                scale: drawn.scale * scale)
        }
        guard let pointerCursor else { return nil }
        if localPointerImage?.cursor != pointerCursor || localPointerImage?.beamLength != pointerBeamLength
            || localPointerImage?.displayScale != displayScale
        {
            guard let drawn = PointerShape.mask(for: pointerCursor, beamLength: pointerBeamLength, scale: displayScale) else { return nil }
            localPointerImage = (pointerCursor, pointerBeamLength, displayScale, drawn.image, drawn.hotspot)
        }
        guard let localPointerImage else { return nil }
        return CursorShape(
            image: localPointerImage.image, hotspot: CGPoint(x: localPointerImage.hotspot.x / scale, y: localPointerImage.hotspot.y / scale),
            kind: shape.kind, scale: displayScale * scale,
            material: CursorMaterial(
                isDarkInterface: view.traitCollection.userInterfaceStyle == .dark,
                increasesContrast: UIAccessibility.isDarkerSystemColorsEnabled))
    }


    func accessibilityActions() -> [UIAccessibilityCustomAction] {
        [
            UIAccessibilityCustomAction(name: String(localized: "Click")) { [weak self] _ in
                guard let self, !self.controller.inputStabilityGuard.checkInputGate(for: "accessibility_click") else {
                    return false
                }
                self.controller.click(.primary)
                return self.controller.isControlling
            },
            UIAccessibilityCustomAction(name: String(localized: "Right-Click")) { [weak self] _ in
                guard let self, !self.controller.inputStabilityGuard.checkInputGate(for: "accessibility_click") else {
                    return false
                }
                self.controller.click(.secondary)
                return self.controller.isControlling
            },
            UIAccessibilityCustomAction(name: String(localized: "Show or Hide Keyboard")) { [weak self] _ in
                self?.controller.toggleKeyboard()
                return true
            },
        ]
    }
}

private final class TouchObserver: UIGestureRecognizer {
    var touchBegan: (UITouch) -> Void = { _ in }

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        touches.forEach(touchBegan)
        state = .failed
    }
}
#endif
