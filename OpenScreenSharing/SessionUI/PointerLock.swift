#if os(iOS)
import Atomics
import GameController
import ObjectiveC
import Perception
import SwiftUI
import UIKit

enum PointerLock {
    private struct WeakScene {
        weak var value: UIWindowScene?
    }

    private struct WeakReceiver {
        weak var value: ScreenInput?
    }

    private struct WeakMouse {
        weak var value: GCMouse?
    }

    private static var requests: [WeakScene] = []
    private static var receivers: [WeakReceiver] = []
    private static var attachedMice: [WeakMouse] = []
    private static var lockedScenes: [WeakScene] = []
    private static var isInstalled = false
    nonisolated private static let hasMoveListener = ManagedAtomic<Bool>(false)

    static func request(_ locked: Bool, in scene: UIWindowScene) {
        install()
        pruneRequests()
        let existingIndex = requests.firstIndex { $0.value === scene }
        guard locked != (existingIndex != nil) else { return }
        if locked {
            requests.append(WeakScene(value: scene))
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

    private static func prefersLock(_ scene: UIWindowScene) -> Bool {
        mice.isConnected && requests.contains { $0.value === scene }
    }

    private static func pruneRequests() {
        requests.removeAll { $0.value == nil }
    }

    private static func updateMoveListenerFlag() {
        let active = receivers.contains { $0.value != nil }
            && (requests.contains { $0.value != nil } || lockedScenes.contains { $0.value != nil })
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
    }

    private static func updateRequestedScenes() {
        pruneRequests()
        for entry in requests {
            if let scene = entry.value {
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
                if let scene = controller.viewIfLoaded?.window?.windowScene, prefersLock(scene) { return true }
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

        private func report() {
            let current = window?.windowScene
            if let scene, scene !== current {
                PointerLock.request(false, in: scene)
            }
            scene = current
            if let current {
                PointerLock.request(locked, in: current)
            }
        }
    }
}
#endif
