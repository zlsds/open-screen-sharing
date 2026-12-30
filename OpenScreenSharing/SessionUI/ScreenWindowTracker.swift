#if os(iOS)
import UIKit

final class ScreenWindowTracker {
    private static let emptyOcclusions: [CGRect] = []

    private struct ScreenAreaCache {
        weak var window: UIWindow?
        var windowBounds: CGRect
        var viewBounds: CGRect
        var viewInWindow: CGRect
        var effectiveFillsScreen: Bool
        var isPhone: Bool
        var safeAreaInsets: UIEdgeInsets
        var orientation: UIInterfaceOrientation
        var obstructionsVersion: UInt64
        var virtualDisplayHeight: CGFloat?
        var stableVirtualDisplayArea: CGSize?
        var scaleReferenceHeight: CGFloat?
        var allowsTopOverflowForKeyboard: Bool
        var screenArea: CGRect?
        var fitScaleArea: CGRect?
        var virtualDisplayArea: CGRect?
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
    private var virtualDisplayHeight: CGFloat?
    private var stableVirtualDisplayArea: CGSize?
    private var scaleReferenceHeight: CGFloat?
    private var allowsTopOverflowForKeyboard = false
    private(set) var fillsScreen = false
    private(set) var obstructions = ScreenObstructions()
    private var obstructionsVersion: UInt64 = 0
    private var screenAreaCache: ScreenAreaCache?
    private var displayShapeCache: DisplayShapeCache?
    private var cutoutConversionCache: CutoutConversionCache?
    private var replacedMinimumSize: CGSize?

    init(view: UIView, report: @escaping (_ area: CGSize, _ scale: CGFloat, _ screen: CGSize) -> Void) {
        self.view = view
        self.report = report
        if #available(iOS 26, *) {
            view.cornerConfiguration = .corners(radius: .containerConcentric())
        }
    }

    var screenArea: CGRect? {
        cachedAreas().screenArea
    }

    var fitScaleArea: CGRect? {
        cachedAreas().fitScaleArea
    }

    var virtualDisplayArea: CGRect? {
        cachedAreas().virtualDisplayArea
    }

    var effectiveFillsScreen: Bool {
        effectiveFillsScreen(windowBounds: view.window?.bounds)
    }

    private func effectiveFillsScreen(windowBounds: CGRect?) -> Bool {
        guard fillsScreen else { return false }
        return !isPhonePortrait(windowBounds: windowBounds)
    }

    private func isPhonePortrait(windowBounds: CGRect?) -> Bool {
        guard view.traitCollection.userInterfaceIdiom == .phone else { return false }
        if stableVirtualDisplayArea != nil {
            return true
        }
        if let windowBounds, windowBounds.width > 0, windowBounds.height > 0 {
            return windowBounds.height >= windowBounds.width
        }
        let viewBounds = view.bounds
        if viewBounds.width > 0, viewBounds.height > 0 {
            return viewBounds.height >= viewBounds.width
        }
        let orientation = (view.window?.windowScene ?? scene)?.interfaceOrientationCompat ?? .unknown
        switch orientation {
        case .landscapeLeft, .landscapeRight:
            return false
        default:
            return true
        }
    }

    private func cachedAreas() -> (screenArea: CGRect?, fitScaleArea: CGRect?, virtualDisplayArea: CGRect?) {
        guard let window = view.window else { return (nil, nil, nil) }
        let windowBounds = window.bounds
        let viewBounds = view.bounds
        let viewInWindow = view.convert(viewBounds, to: window)
        let effectiveFills = effectiveFillsScreen(windowBounds: windowBounds)
        let isPhone = !effectiveFills && view.traitCollection.userInterfaceIdiom == .phone
        let safeAreaInsets = isPhone ? window.safeAreaInsets : .zero
        let orientation: UIInterfaceOrientation = isPhone ? (window.windowScene?.interfaceOrientationCompat ?? .unknown) : .unknown

        if let cache = screenAreaCache,
            cache.window === window,
            cache.windowBounds == windowBounds,
            cache.viewBounds == viewBounds,
            cache.viewInWindow == viewInWindow,
            cache.effectiveFillsScreen == effectiveFills,
            cache.isPhone == isPhone,
            cache.obstructionsVersion == obstructionsVersion,
            cache.virtualDisplayHeight == virtualDisplayHeight,
            cache.stableVirtualDisplayArea == stableVirtualDisplayArea,
            cache.scaleReferenceHeight == scaleReferenceHeight,
            cache.allowsTopOverflowForKeyboard == allowsTopOverflowForKeyboard,
            !isPhone || (cache.safeAreaInsets == safeAreaInsets && cache.orientation == orientation)
        {
            return (cache.screenArea, cache.fitScaleArea, cache.virtualDisplayArea)
        }

        var baselineArea = windowBounds
        var screenBoundsArea = windowBounds
        if !effectiveFills {
            var insets = UIEdgeInsets.zero
            if isPhone {
                let isLandscape: Bool
                if windowBounds.width > 0 && windowBounds.height > 0 {
                    isLandscape = windowBounds.width > windowBounds.height
                } else {
                    isLandscape = orientation == .landscapeLeft || orientation == .landscapeRight
                }
                if isLandscape {
                    insets.left = safeAreaInsets.left
                    insets.right = safeAreaInsets.right
                    for occlusion in obstructions.occlusions {
                        let rect = window.convert(occlusion, from: view)
                        if rect.midX < baselineArea.midX {
                            insets.left = max(insets.left, rect.maxX - baselineArea.minX)
                        } else {
                            insets.right = max(insets.right, baselineArea.maxX - rect.minX)
                        }
                    }
                } else {
                    var cutoutBottom: CGFloat?
                    insets.top = safeAreaInsets.top
                    insets.bottom = safeAreaInsets.bottom
                    for occlusion in obstructions.occlusions {
                        let rect = window.convert(occlusion, from: view)
                        if rect.midY < baselineArea.midY {
                            let bottom = rect.maxY - baselineArea.minY
                            cutoutBottom = cutoutBottom.map { max($0, bottom) } ?? bottom
                        } else {
                            insets.bottom = max(insets.bottom, baselineArea.maxY - rect.minY)
                        }
                    }
                    if insets.top > 0 {
                        let reducedSafeTop = max(0, safeAreaInsets.top - 6)
                        if let cutoutBottom {
                            insets.top = max(cutoutBottom + 6, reducedSafeTop)
                        } else {
                            insets.top = reducedSafeTop
                        }
                    } else if let cutoutBottom {
                        insets.top = max(insets.top, cutoutBottom)
                    }
                }
            }
            var effectiveObstructions = obstructions
            if viewInWindow.maxY < windowBounds.maxY - 20 {
                effectiveObstructions.bottomLeft = 0
                effectiveObstructions.bottomRight = 0
            }
            baselineArea = baselineArea.inset(by: effectiveObstructions.clearingCorners(insets))

            if allowsTopOverflowForKeyboard {
                var overflowInsets = insets
                overflowInsets.top = 0
                var overflowObstructions = effectiveObstructions
                overflowObstructions.topLeft = 0
                overflowObstructions.topRight = 0
                overflowObstructions.bottomLeft = 0
                overflowObstructions.bottomRight = 0
                screenBoundsArea = screenBoundsArea.inset(by: overflowObstructions.clearingCorners(overflowInsets))
            } else {
                screenBoundsArea = baselineArea
            }
        }
        let baselineAreaInView = view.convert(baselineArea, from: window)
        let screenAreaInView = allowsTopOverflowForKeyboard && !effectiveFills
            ? view.convert(screenBoundsArea, from: window)
            : baselineAreaInView
        let visible = screenAreaInView.intersection(viewBounds)
        let screenResult = visible.isNull || visible.isEmpty ? nil : visible

        let fitScaleResult: CGRect?
        if let scaleReferenceHeight,
            scaleReferenceHeight.isFinite,
            scaleReferenceHeight >= viewBounds.height - 0.5,
            !viewBounds.isEmpty
        {
            let targetBounds = CGRect(
                x: viewBounds.minX,
                y: viewBounds.minY,
                width: viewBounds.width,
                height: scaleReferenceHeight
            )
            let referenceVisible = baselineAreaInView.intersection(targetBounds)
            fitScaleResult = referenceVisible.isNull || referenceVisible.isEmpty ? screenResult : referenceVisible
        } else {
            fitScaleResult = screenResult
        }

        let virtualDisplayResult: CGRect?
        if let stableVirtualDisplayArea,
            stableVirtualDisplayArea.width.isFinite, stableVirtualDisplayArea.height.isFinite,
            stableVirtualDisplayArea.width >= 1, stableVirtualDisplayArea.height >= 1
        {
            virtualDisplayResult = CGRect(origin: .zero, size: stableVirtualDisplayArea)
        } else if let virtualDisplayHeight, virtualDisplayHeight > 0, !viewBounds.isEmpty {
            let targetBounds = CGRect(
                x: viewBounds.minX,
                y: viewBounds.minY,
                width: viewBounds.width,
                height: virtualDisplayHeight
            )
            let virtualVisible = baselineAreaInView.intersection(targetBounds)
            virtualDisplayResult = virtualVisible.isNull || virtualVisible.isEmpty ? nil : virtualVisible
        } else {
            virtualDisplayResult = screenResult
        }

        screenAreaCache = ScreenAreaCache(
            window: window,
            windowBounds: windowBounds,
            viewBounds: viewBounds,
            viewInWindow: viewInWindow,
            effectiveFillsScreen: effectiveFills,
            isPhone: isPhone,
            safeAreaInsets: safeAreaInsets,
            orientation: orientation,
            obstructionsVersion: obstructionsVersion,
            virtualDisplayHeight: virtualDisplayHeight,
            stableVirtualDisplayArea: stableVirtualDisplayArea,
            scaleReferenceHeight: scaleReferenceHeight,
            allowsTopOverflowForKeyboard: allowsTopOverflowForKeyboard,
            screenArea: screenResult,
            fitScaleArea: fitScaleResult,
            virtualDisplayArea: virtualDisplayResult
        )
        return (screenResult, fitScaleResult, virtualDisplayResult)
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
            view.setNeedsLayout()
        }
        guard let scene, !scene.isInteractivelyResizingCompat else {
            reportTask?.cancel()
            reportTask = nil
            return
        }
        guard let area = virtualDisplayArea?.size else { return }
        let scale = view.traitCollection.displayScale
        guard area != reportedArea || scale != reportedScale else {
            reportTask?.cancel()
            reportTask = nil
            return
        }
        guard reportTask == nil else { return }
        reportTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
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

    func setFillsScreen(_ fills: Bool) {
        guard fills != fillsScreen else { return }
        fillsScreen = fills
        screenAreaCache = nil
        view.setNeedsLayout()
        geometryDidChange()
    }

    func setMatchesWindow(_ matches: Bool) {
        guard matches != matchesWindow else { return }
        matchesWindow = matches
        applySizeRestriction()
        geometryDidChange()
    }

    func setVirtualDisplayHeight(_ height: CGFloat?) {
        guard height != virtualDisplayHeight else { return }
        virtualDisplayHeight = height
        geometryDidChange()
    }

    func setStableVirtualDisplayArea(_ area: CGSize?) {
        guard area != stableVirtualDisplayArea else { return }
        stableVirtualDisplayArea = area
        screenAreaCache = nil
        view.setNeedsLayout()
        geometryDidChange()
    }

    func setScaleReferenceHeight(_ height: CGFloat?) {
        let sanitized = height.flatMap { $0.isFinite ? $0 : nil }
        guard sanitized != scaleReferenceHeight else { return }
        scaleReferenceHeight = sanitized
        screenAreaCache = nil
        view.setNeedsLayout()
    }

    func setAllowsTopOverflowForKeyboard(_ allowed: Bool) {
        guard allowed != allowsTopOverflowForKeyboard else { return }
        allowsTopOverflowForKeyboard = allowed
        screenAreaCache = nil
        view.setNeedsLayout()
    }

    func detach() {
        screenAreaCache = nil
        displayShapeCache = nil
        cutoutConversionCache = nil
        geometryObservation = nil
        reportTask?.cancel()
        reportTask = nil
        reportedArea = nil
        reportedScale = nil
        guard let scene else { return }
        if let replacedMinimumSize {
            scene.sizeRestrictions?.minimumSize = replacedMinimumSize
            self.replacedMinimumSize = nil
        }
        self.scene = nil
    }

    private func reportArea() {
        guard let scene, !scene.isInteractivelyResizingCompat, let area = virtualDisplayArea?.size else { return }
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
}

extension UIWindowScene {
    // Duo uses 466×678 and 669×951 point canvases. The inner panel's native pixel size can differ from the canvas at 3x.
    fileprivate var isDuoInnerDisplay: Bool {
        guard DeviceModel.isDuo else { return false }
        let size = screen.bounds.size
        return min(size.width, size.height) >= 600
    }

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
        // On iOS 27.1–27.3, -[UIApplication _supportedInterfaceOrientationsForWindow:] strips upside-down
        // from .all on iPhone. With no app mask, -[UIViewController __supportedInterfaceOrientations] uses
        // the hosting controller's own four orientations on the Duo inner display.
        if #unavailable(iOS 27.4), window?.windowScene?.isDuoInnerDisplay == true { return [] }
        return .all
    }
}
#endif
