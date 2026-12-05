#if os(iOS)
import UIKit

final class ScreenWindowTracker {
    private static let emptyOcclusions: [CGRect] = []

    private struct ScreenAreaCache {
        weak var window: UIWindow?
        var windowBounds: CGRect
        var viewBounds: CGRect
        var viewInWindow: CGRect
        var fillsScreen: Bool
        var isPhone: Bool
        var safeAreaInsets: UIEdgeInsets
        var orientation: UIInterfaceOrientation
        var obstructionsVersion: UInt64
        var value: CGRect?
    }

    private struct DisplayShapeCache {
        weak var screen: UIScreen?
        var screenBounds: CGSize
        var orientation: UIInterfaceOrientation
        var shape: DisplayShape?
    }

    private struct CutoutConversionCache {
        weak var scene: UIWindowScene?
        var cutout: CGRect
        var screenBounds: CGSize
        var orientation: UIInterfaceOrientation
        var windowBounds: CGRect
        var viewBounds: CGRect
        var viewInScreen: CGRect
        var occlusions: [CGRect]
    }

    private unowned let view: UIView
    private let report: (_ area: CGSize, _ scale: CGFloat, _ screen: CGSize) -> Void
    private weak var scene: UIWindowScene?
    private var geometryObservation: NSKeyValueObservation?
    private var reportTask: Task<Void, Never>?
    private var reportedArea: CGSize?
    private var reportedScale: CGFloat?
    private var matchesWindow = false
    private(set) var fillsScreen = false
    private(set) var obstructions = ScreenObstructions()
    private var obstructionsVersion: UInt64 = 0
    private var screenAreaCache: ScreenAreaCache?
    private var displayShapeCache: DisplayShapeCache?
    private var cutoutConversionCache: CutoutConversionCache?
    private var replacedMinimumSize: CGSize?
    private var followsDeviceOrientation = false
    private var preferredOrientation: UIInterfaceOrientationMask?
    private var restoredOrientation: UIInterfaceOrientationMask?
    private var awaitsRotation = false

    init(view: UIView, report: @escaping (_ area: CGSize, _ scale: CGFloat, _ screen: CGSize) -> Void) {
        self.view = view
        self.report = report
        if #available(iOS 26, *) {
            view.cornerConfiguration = .corners(radius: .containerConcentric())
        }
    }

    var screenArea: CGRect? {
        guard let window = view.window else { return nil }
        let windowBounds = window.bounds
        let viewBounds = view.bounds
        let viewInWindow = view.convert(viewBounds, to: window)
        let isPhone = !fillsScreen && view.traitCollection.userInterfaceIdiom == .phone
        let safeAreaInsets = isPhone ? window.safeAreaInsets : .zero
        let orientation: UIInterfaceOrientation = isPhone ? (window.windowScene?.interfaceOrientationCompat ?? .unknown) : .unknown

        if let cache = screenAreaCache,
            cache.window === window,
            cache.windowBounds == windowBounds,
            cache.viewBounds == viewBounds,
            cache.viewInWindow == viewInWindow,
            cache.fillsScreen == fillsScreen,
            cache.isPhone == isPhone,
            cache.obstructionsVersion == obstructionsVersion,
            !isPhone || (cache.safeAreaInsets == safeAreaInsets && cache.orientation == orientation)
        {
            return cache.value
        }

        var area = windowBounds
        if !fillsScreen {
            var insets = UIEdgeInsets.zero
            if isPhone {
                switch orientation {
                case .landscapeLeft, .landscapeRight:
                    insets.left = safeAreaInsets.left
                    insets.right = safeAreaInsets.right
                case .portraitUpsideDown: insets.bottom = safeAreaInsets.bottom
                default: insets.top = safeAreaInsets.top
                }
            }
            area = area.inset(by: obstructions.clearingCorners(insets))
        }
        let visible = view.convert(area, from: window).intersection(viewBounds)
        let result = visible.isNull || visible.isEmpty ? nil : visible
        screenAreaCache = ScreenAreaCache(
            window: window,
            windowBounds: windowBounds,
            viewBounds: viewBounds,
            viewInWindow: viewInWindow,
            fillsScreen: fillsScreen,
            isPhone: isPhone,
            safeAreaInsets: safeAreaInsets,
            orientation: orientation,
            obstructionsVersion: obstructionsVersion,
            value: result
        )
        return result
    }

    func windowDidChange() {
        screenAreaCache = nil
        cutoutConversionCache = nil
        let newScene = view.window?.windowScene
        if newScene !== scene {
            detach()
            scene = newScene
            if let newScene {
                if #available(iOS 16, *) {
                    geometryObservation = newScene.observe(\.effectiveGeometry) { [weak self] _, _ in
                        MainActor.assumeIsolated { self?.geometryDidChange() }
                    }
                }
                applySizeRestriction()
            }
        }
        geometryDidChange()
    }

    func geometryDidChange() {
        screenAreaCache = nil
        let orientation = scene?.interfaceOrientationCompat ?? .unknown
        let shape = cachedDisplayShape(for: scene, orientation: orientation)
        let occlusions: [CGRect]
        if let scene, let cutout = shape?.cutout {
            let screenBounds = scene.screen.bounds.size
            let windowBounds = view.window?.bounds ?? .zero
            let viewBounds = view.bounds
            let viewInScreen = view.convert(viewBounds, to: scene.screen.coordinateSpace)
            if let cache = cutoutConversionCache,
                cache.scene === scene,
                cache.cutout == cutout,
                cache.screenBounds == screenBounds,
                cache.orientation == orientation,
                cache.windowBounds == windowBounds,
                cache.viewBounds == viewBounds,
                cache.viewInScreen == viewInScreen
            {
                occlusions = cache.occlusions
            } else {
                let converted = [view.convert(cutout, from: scene.screen.coordinateSpace)]
                cutoutConversionCache = CutoutConversionCache(
                    scene: scene,
                    cutout: cutout,
                    screenBounds: screenBounds,
                    orientation: orientation,
                    windowBounds: windowBounds,
                    viewBounds: viewBounds,
                    viewInScreen: viewInScreen,
                    occlusions: converted
                )
                occlusions = converted
            }
        } else {
            cutoutConversionCache = nil
            occlusions = Self.emptyOcclusions
        }
        let nextObstructions: ScreenObstructions
        if #available(iOS 26, *) {
            nextObstructions = ScreenObstructions(
                occlusions: occlusions,
                topLeft: view.effectiveRadius(corner: .topLeft),
                topRight: view.effectiveRadius(corner: .topRight),
                bottomLeft: view.effectiveRadius(corner: .bottomLeft),
                bottomRight: view.effectiveRadius(corner: .bottomRight)
            )
        } else {
            let radius = windowCoversScreen ? shape?.cornerRadius ?? 0 : 0
            nextObstructions = ScreenObstructions(
                occlusions: occlusions, topLeft: radius, topRight: radius, bottomLeft: radius, bottomRight: radius)
        }
        if nextObstructions != obstructions {
            obstructions = nextObstructions
            obstructionsVersion &+= 1
        }
        guard let scene, let area = screenArea?.size, area.width > 0, area.height > 0 else { return }
        updateOrientation(scene, currentOrientation: orientation)
        let awaitsOrientation =
            view.traitCollection.userInterfaceIdiom == .phone && !followsDeviceOrientation && matchesWindow && preferredOrientation == nil
        guard !awaitsRotation, !awaitsOrientation, !scene.isInteractivelyResizingCompat else {
            reportTask?.cancel()
            reportTask = nil
            return
        }
        let scale = view.traitCollection.displayScale
        guard area != reportedArea || scale != reportedScale else {
            reportTask?.cancel()
            reportTask = nil
            return
        }
        guard reportTask == nil else { return }
        reportTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.reportTask = nil
            self.reportArea()
        }
    }

    private func cachedDisplayShape(for scene: UIWindowScene?, orientation: UIInterfaceOrientation) -> DisplayShape? {
        guard let screen = scene?.screen else {
            displayShapeCache = nil
            return nil
        }
        let screenBounds = screen.bounds.size
        if let cache = displayShapeCache,
            cache.screen === screen,
            cache.screenBounds == screenBounds,
            cache.orientation == orientation
        {
            return cache.shape
        }
        let shape = DisplayShape(screen: screen, orientation: orientation)
        displayShapeCache = DisplayShapeCache(
            screen: screen, screenBounds: screenBounds, orientation: orientation, shape: shape)
        return shape
    }

    func setFollowsDeviceOrientation(_ follows: Bool) {
        guard follows != followsDeviceOrientation else { return }
        followsDeviceOrientation = follows
        geometryDidChange()
    }

    func setPreferredOrientation(_ orientation: UIInterfaceOrientationMask?) {
        guard orientation != preferredOrientation else { return }
        preferredOrientation = orientation
        geometryDidChange()
    }

    func setFillsScreen(_ fills: Bool) {
        guard fills != fillsScreen else { return }
        fillsScreen = fills
        screenAreaCache = nil
        view.setNeedsLayout()
    }

    func setMatchesWindow(_ matches: Bool) {
        guard matches != matchesWindow else { return }
        matchesWindow = matches
        applySizeRestriction()
        geometryDidChange()
    }

    func detach() {
        geometryObservation = nil
        reportTask?.cancel()
        reportTask = nil
        reportedArea = nil
        reportedScale = nil
        screenAreaCache = nil
        displayShapeCache = nil
        cutoutConversionCache = nil
        awaitsRotation = false
        guard let scene else { return }
        if let replacedMinimumSize {
            scene.sizeRestrictions?.minimumSize = replacedMinimumSize
            self.replacedMinimumSize = nil
        }
        SessionOrientation.update(scene, to: nil)
        if let restoredOrientation {
            self.restoredOrientation = nil
            let device = UIInterfaceOrientationMask(rawValue: 1 << UIDevice.current.orientation.rawValue)
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            if #available(iOS 16, *) {
                let supported = SessionOrientation.supportedOrientations(for: scene)
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: supported.contains(device) ? device : restoredOrientation))
            }
        }
        self.scene = nil
    }

    private func reportArea() {
        guard let scene, !scene.isInteractivelyResizingCompat, let area = screenArea?.size else { return }
        let scale = view.traitCollection.displayScale
        guard area != reportedArea || scale != reportedScale else { return }
        reportedArea = area
        reportedScale = scale
        report(area, scale, scene.screen.bounds.size)
    }

    private func applySizeRestriction() {
        guard let restrictions = scene?.sizeRestrictions else { return }
        if matchesWindow {
            if replacedMinimumSize == nil {
                replacedMinimumSize = restrictions.minimumSize
            }
            restrictions.minimumSize = VirtualDisplayMode.minimumWindowPoints
        } else if let replacedMinimumSize {
            restrictions.minimumSize = replacedMinimumSize
            self.replacedMinimumSize = nil
        }
    }

    private var windowCoversScreen: Bool {
        guard let window = view.window, let screen = window.windowScene?.screen.bounds.size else { return false }
        let size = window.bounds.size
        return (abs(size.width - screen.width) < 1 && abs(size.height - screen.height) < 1)
            || (abs(size.width - screen.height) < 1 && abs(size.height - screen.width) < 1)
    }

    private func updateOrientation(_ scene: UIWindowScene, currentOrientation: UIInterfaceOrientation) {
        let orientation: UIInterfaceOrientationMask?
        if view.traitCollection.userInterfaceIdiom == .phone {
            orientation = followsDeviceOrientation ? nil : preferredOrientation
        } else {
            orientation = windowCoversScreen ? .landscape : nil
        }
        if orientation != nil, restoredOrientation == nil {
            restoredOrientation = UIInterfaceOrientationMask(rawValue: 1 << currentOrientation.rawValue)
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        }
        let requested: Bool
        if SessionOrientation.matches(scene, orientation: orientation) {
            requested = false
        } else {
            requested = SessionOrientation.update(scene, to: orientation) { [weak self] in
                self?.rotationRefused(in: scene)
            }
        }
        if requested || awaitsRotation {
            let current = UIInterfaceOrientationMask(rawValue: 1 << currentOrientation.rawValue)
            awaitsRotation = orientation.map { !$0.contains(current) } ?? false
        }
    }

    private func rotationRefused(in scene: UIWindowScene) {
        guard awaitsRotation, scene === self.scene else { return }
        var responder = view.next
        while let current = responder, !(current is UIViewController) {
            responder = current.next
        }
        if #available(iOS 16, *), let transition = (responder as? UIViewController)?.transitionCoordinator,
            transition.animate(alongsideTransition: nil, completion: { [weak self] _ in
                guard let self, self.awaitsRotation, scene === self.scene else { return }
                SessionOrientation.request(scene, to: SessionOrientation.supportedOrientations(for: scene)) { [weak self] in
                    self?.rotationRefused(in: scene)
                }
            })
        {
            return
        }
        awaitsRotation = false
        geometryDidChange()
    }
}

enum SessionOrientation {
    private struct LockedScene {
        weak var scene: UIWindowScene?
        var rawValue: UInt
    }

    private static var lockedScenes: [LockedScene] = []

    static func supportedOrientations(for scene: UIWindowScene?) -> UIInterfaceOrientationMask {
        if let scene, let entry = lockedScenes.first(where: { $0.scene === scene }) {
            return UIInterfaceOrientationMask(rawValue: entry.rawValue)
        }
        return UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    static func matches(_ scene: UIWindowScene, orientation: UIInterfaceOrientationMask?) -> Bool {
        let existing = lockedScenes.first { $0.scene === scene }?.rawValue
        return existing == orientation?.rawValue
    }

    @discardableResult
    static func update(
        _ scene: UIWindowScene, to orientation: UIInterfaceOrientationMask?, refused: @escaping @MainActor @Sendable () -> Void = {}
    ) -> Bool {
        lockedScenes.removeAll { $0.scene == nil }
        let existingIndex = lockedScenes.firstIndex { $0.scene === scene }
        let existingRawValue = existingIndex.map { lockedScenes[$0].rawValue }
        guard existingRawValue != orientation?.rawValue else { return false }
        if let orientation {
            if let existingIndex {
                lockedScenes[existingIndex].rawValue = orientation.rawValue
            } else {
                lockedScenes.append(LockedScene(scene: scene, rawValue: orientation.rawValue))
            }
        } else if let existingIndex {
            lockedScenes.remove(at: existingIndex)
        }
        guard #available(iOS 16, *) else {
            UIViewController.attemptRotationToDeviceOrientation()
            return false
        }
        for window in scene.windows {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
        guard let orientation else { return false }
        request(scene, to: orientation, refused: refused)
        return true
    }

    @available(iOS 16, *)
    static func request(_ scene: UIWindowScene, to orientation: UIInterfaceOrientationMask, refused: @escaping @MainActor @Sendable () -> Void) {
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation)) { _ in
            Task { @MainActor in refused() }
        }
    }
}

extension UIWindowScene {
    fileprivate var interfaceOrientationCompat: UIInterfaceOrientation {
        if #available(iOS 16, *) {
            effectiveGeometry.interfaceOrientation
        } else {
            interfaceOrientation
        }
    }

    fileprivate var isInteractivelyResizingCompat: Bool {
        if #available(iOS 26, *) {
            effectiveGeometry.isInteractivelyResizing
        } else {
            false
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        SessionOrientation.supportedOrientations(for: window?.windowScene)
    }
}
#endif
