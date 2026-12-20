#if os(iOS)
import Atomics
import GameController
import ObjectiveC
import Perception
import SwiftUI
import UIKit

enum PointerLock {
    private struct RequestEntry {
        weak var scene: UIWindowScene?
        weak var controller: UIViewController?
        let isScopedToController: Bool
    }

    private struct WeakScene {
        weak var value: UIWindowScene?
    }

    private struct WeakReceiver {
        weak var value: ScreenInput?
    }

    private struct WeakMouse {
        weak var value: GCMouse?
    }

    private static var requests: [RequestEntry] = []
    private static var receivers: [WeakReceiver] = []
    private static var attachedMice: [WeakMouse] = []
    private static var lockedScenes: [WeakScene] = []
    private static var isInstalled = false
    nonisolated private static let hasMoveListener = ManagedAtomic<Bool>(false)

    static func request(_ locked: Bool, in scene: UIWindowScene, for controller: UIViewController? = nil) {
        install()
        pruneRequests()
        let scoped = controller != nil
        let existingIndex = requests.firstIndex {
            $0.scene === scene && $0.isScopedToController == scoped && $0.controller === controller
        }
        guard locked != (existingIndex != nil) else { return }
        if locked {
            requests.append(RequestEntry(scene: scene, controller: controller, isScopedToController: scoped))
        } else if let existingIndex {
            requests.remove(at: existingIndex)
        }
        updateMoveListenerFlag()
        update(scene)
    }

    static func addReceiver(_ receiver: ScreenInput) {
        install()
        receivers.removeAll { $0.value == nil || $0.value === receiver }
        receivers.append(WeakReceiver(value: receiver))
        updateMoveListenerFlag()
    }

    static func isLocked(_ scene: UIWindowScene?) -> Bool {
        scene?.pointerLockState?.isLocked == true
    }

    static var hasMouse: Bool {
        install()
        return mice.isConnected
    }

    static var hasTrackpad: Bool {
        install()
        return mice.hasTrackpad
    }

    private static let mice = ConnectedMice()

    private static func isAncestor(_ ancestor: UIViewController, of descendant: UIViewController) -> Bool {
        var current: UIViewController? = descendant
        while let candidate = current {
            if candidate === ancestor { return true }
            current = candidate.parent
        }
        return false
    }

    private static func hasPresentedModal(for controller: UIViewController) -> Bool {
        var current: UIViewController? = controller
        while let candidate = current {
            if candidate.presentedViewController != nil { return true }
            current = candidate.parent
        }
        return false
    }

    private static func prefersLock(for controller: UIViewController) -> Bool {
        pruneRequests()
        guard mice.isConnected,
            let scene = controller.viewIfLoaded?.window?.windowScene,
            !hasPresentedModal(for: controller)
        else { return false }
        return requests.contains { entry in
            guard entry.scene === scene else { return false }
            if entry.isScopedToController {
                guard let owner = entry.controller else { return false }
                return owner === controller || isAncestor(controller, of: owner)
            }
            return controller.viewIfLoaded?.window?.rootViewController === controller
        }
    }

    private static func pruneRequests() {
        requests.removeAll { $0.scene == nil || ($0.isScopedToController && $0.controller == nil) }
    }

    private static func updateMoveListenerFlag() {
        let active = receivers.contains { $0.value != nil }
            && (requests.contains { $0.scene != nil } || lockedScenes.contains { $0.value != nil })
        hasMoveListener.store(active, ordering: .relaxed)
    }

    private static func update(_ scene: UIWindowScene) {
        for window in scene.windows {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfPrefersPointerLocked()
                controller = current.presentedViewController
            }
        }
        for entry in requests where entry.scene === scene {
            var current = entry.controller
            while let controller = current {
                controller.setNeedsUpdateOfPrefersPointerLocked()
                current = controller.parent
            }
        }
    }

    private static func updateRequestedScenes() {
        pruneRequests()
        for entry in requests {
            if let scene = entry.scene {
                update(scene)
            }
        }
    }

    private static func install() {
        guard !isInstalled else { return }
        isInstalled = true
        let selector = #selector(getter: UIViewController.prefersPointerLocked)
        if let method = class_getInstanceMethod(UIViewController.self, selector) {
            typealias Getter = @convention(c) (UIViewController, Selector) -> Bool
            let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
            let getter: @convention(block) (UIViewController) -> Bool = { controller in
                if prefersLock(for: controller) { return true }
                return original(controller, selector)
            }
            method_setImplementation(method, imp_implementationWithBlock(getter))
        }
        updateMice()
        refreshLockedScenes()
        NotificationCenter.default.addObserver(
            forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                refreshLockedScenes()
            }
        }
        for name in [Notification.Name.GCMouseDidConnect, .GCMouseDidDisconnect] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { updateMice() }
            }
        }
    }

    private static func updateMice() {
        let devices = GCMouse.mice()
        attachedMice.removeAll { entry in !devices.contains { $0 === entry.value } }
        devices.forEach(attach)
        mice.isConnected = !devices.isEmpty
        mice.hasTrackpad = devices.contains { device in
            if device.mouseInput?.allTouchpads.isEmpty == false { return true }
            let name = device.vendorName?.lowercased() ?? ""
            return name.contains("trackpad") || name.contains("touchpad") || name.contains("magic keyboard")
        }
        updateRequestedScenes()
    }

    private static func refreshLockedScenes() {
        lockedScenes.removeAll(keepingCapacity: true)
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene, windowScene.pointerLockState?.isLocked == true {
                lockedScenes.append(WeakScene(value: windowScene))
            }
        }
        updateMoveListenerFlag()
    }

    private static func attach(_ mouse: GCMouse) {
        attachedMice.removeAll { $0.value == nil }
        guard !attachedMice.contains(where: { $0.value === mouse }) else { return }
        guard let input = mouse.mouseInput else { return }
        if mouse.handlerQueue !== DispatchQueue.main {
            mouse.handlerQueue = .main
        }
        attachedMice.append(WeakMouse(value: mouse))
        input.mouseMovedHandler = { _, deltaX, deltaY in
            guard (deltaX != 0 || deltaY != 0), hasMoveListener.load(ordering: .relaxed) else { return }
            MainActor.assumeIsolated {
                dispatchMouseMove(deltaX: deltaX, deltaY: deltaY)
            }
        }
        let buttons: [(GCControllerButtonInput?, PointerButtons)] = [
            (input.leftButton, .primary), (input.rightButton, .secondary), (input.middleButton, .middle),
        ]
        for case (let buttonInput?, let button) in buttons {
            buttonInput.pressedChangedHandler = { _, _, pressed in
                MainActor.assumeIsolated {
                    dispatchMouseButton(button, pressed: pressed)
                }
            }
        }
    }

    private static func dispatchMouseMove(deltaX: Float, deltaY: Float) {
        let count = receivers.count
        guard count > 0 else { return }
        let delta = CGPoint(x: CGFloat(deltaX), y: -CGFloat(deltaY))
        if count == 1 {
            if let receiver = receivers[0].value {
                receiver.lockedMouseMoved(by: delta)
            } else {
                receivers.removeAll(keepingCapacity: true)
                updateMoveListenerFlag()
            }
            return
        }
        var hasNil = false
        for index in 0..<count {
            if let receiver = receivers[index].value {
                receiver.lockedMouseMoved(by: delta)
            } else {
                hasNil = true
            }
        }
        if hasNil {
            receivers.removeAll { $0.value == nil }
            updateMoveListenerFlag()
        }
    }

    private static func dispatchMouseButton(_ button: PointerButtons, pressed: Bool) {
        let count = receivers.count
        guard count > 0 else { return }
        var hasNil = false
        for index in 0..<count {
            if let receiver = receivers[index].value {
                receiver.lockedMouseButton(button, pressed: pressed)
            } else {
                hasNil = true
            }
        }
        if hasNil {
            receivers.removeAll { $0.value == nil }
            updateMoveListenerFlag()
        }
    }
}

@Perceptible
final class ConnectedMice {
    fileprivate(set) var isConnected = false
    fileprivate(set) var hasTrackpad = false
}

struct PointerLockRequest: UIViewRepresentable {
    let locked: Bool

    func makeUIView(context: Context) -> RequestView {
        RequestView()
    }

    func updateUIView(_ view: RequestView, context: Context) {
        view.locked = locked
    }

    final class RequestView: UIView {
        private weak var scene: UIWindowScene?
        private weak var owningController: UIViewController?

        var locked = false {
            didSet {
                if locked != oldValue { report() }
            }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) {
            fatalError()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        private func findOwningViewController() -> UIViewController? {
            var responder: UIResponder? = next
            while let current = responder {
                if let controller = current as? UIViewController { return controller }
                responder = current.next
            }
            return nil
        }

        private func report() {
            let current = window?.windowScene
            let controller = current != nil ? findOwningViewController() : nil
            if let scene, scene !== current || owningController !== controller {
                PointerLock.request(false, in: scene, for: owningController)
            }
            scene = current
            owningController = controller
            if let current {
                PointerLock.request(locked, in: current, for: controller)
            }
        }
    }
}
#endif
