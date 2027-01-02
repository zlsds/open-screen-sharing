#if os(iOS)
import SwiftUI
import UIKit

struct RemoteScreenView: UIViewRepresentable {
    let controller: SessionController
    let hasInputArea: Bool
    let usesPortraitDock: Bool
    let matchesWindow: Bool
    let fillsScreen: Bool
    let mode: SessionMode
    let keyboardDockMode: KeyboardDockMode
    let virtualDisplayHeight: CGFloat?
    let stableVirtualDisplayArea: CGSize?
    let scaleReferenceHeight: CGFloat?

    init(
        controller: SessionController,
        virtualDisplayHeight: CGFloat? = nil,
        stableVirtualDisplayArea: CGSize? = nil,
        scaleReferenceHeight: CGFloat? = nil
    ) {
        self.controller = controller
        hasInputArea = controller.hasInputArea
        usesPortraitDock = controller.isUnfoldedPhonePortrait
        matchesWindow = controller.wantsVirtualDisplay
        fillsScreen = AppSettings.shared.pictureFillsScreen
        mode = controller.mode
        keyboardDockMode = controller.keyboardDockMode
        self.virtualDisplayHeight = virtualDisplayHeight
        if let stableVirtualDisplayArea {
            self.stableVirtualDisplayArea = stableVirtualDisplayArea
        } else if usesPortraitDock {
            self.stableVirtualDisplayArea = SmartVirtualDisplayPolicy.portraitBaseLogicalSize
        } else {
            self.stableVirtualDisplayArea = nil
        }
        self.scaleReferenceHeight = scaleReferenceHeight
    }

    func makeUIView(context: Context) -> RemoteScreenUIView {
        RemoteScreenUIView(controller: controller)
    }

    func updateUIView(_ view: RemoteScreenUIView, context: Context) {
        view.hasInputArea = hasInputArea
        view.usesPortraitDock = usesPortraitDock
        if view.lastKeyboardDockMode != keyboardDockMode {
            view.lastKeyboardDockMode = keyboardDockMode
            view.needsTextInputFocusAfterLayout = keyboardDockMode != .hidden
            view.setNeedsLayout()
        }
        view.windowTracker.setMatchesWindow(matchesWindow)
        view.windowTracker.setFillsScreen(fillsScreen)
        view.windowTracker.setVirtualDisplayHeight(virtualDisplayHeight)
        view.windowTracker.setStableVirtualDisplayArea(stableVirtualDisplayArea)
        view.windowTracker.setScaleReferenceHeight(scaleReferenceHeight)
        view.windowTracker.setAllowsTopOverflowForKeyboard(usesPortraitDock && keyboardDockMode != .hidden)
        view.updateAccessibilityMode(mode)
    }
}

final class RemoteScreenUIView: UIView, RemoteScreen {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private static let minimumZoom: CGFloat = 0.25

    private unowned let controller: SessionController
    private var presenter: ScreenPresenter!
    let keyInput = KeyInputProxy()
    let pressIndicator = PressIndicatorView()
    private let loupe = PointerLoupeView()
    private let systemInput = KeyInputProxy(systemInput: true)
    private var systemInputReturnsToKeyboard = false
    private(set) var isTransitioningToSystemInput = false
    private(set) var isReturningFromSystemInputToKeyboard = false
    private var dictationPress: UIPress?
    private(set) var input: ScreenInput!
    private(set) var windowTracker: ScreenWindowTracker!

    private(set) var zoom: CGFloat = 1
    private var viewportCenter: CGPoint?
    private var keyboardLift: CGFloat = 0
    private var keyboardTop: CGFloat?
    var lastNativeTap: CGPoint? {
        didSet {
            if lastNativeTap != nil, usesPortraitDock, controller.keyboardDockMode != .hidden {
                keepTextInputVisible()
            }
        }
    }
    fileprivate(set) var hasInputArea = false {
        didSet {
            if oldValue != hasInputArea, keyInput.isFirstResponder {
                keyInput.reloadInputViews()
            }
        }
    }
    fileprivate(set) var usesPortraitDock = false
    fileprivate var lastKeyboardDockMode: KeyboardDockMode = .hidden
    fileprivate var needsTextInputFocusAfterLayout = false
    private var lastPortraitKeyboardFitHeight: CGFloat?

    private var keyboardVisible = false
    private var keyboardVisibilityGeneration: UInt64 = 0
    private var lastAccessibilityMode: SessionMode?

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    fileprivate func updateAccessibilityMode(_ mode: SessionMode) {
        guard mode != lastAccessibilityMode else { return }
        lastAccessibilityMode = mode
        accessibilityValue = String(localized: mode == .control ? "Controlling" : "Observing")
    }

    init(controller: SessionController) {
        self.controller = controller
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        presenter = ScreenPresenter(screen: self, controller: controller, layer: metalLayer)
        controller.screen = self
        for proxy in [keyInput, systemInput] {
            proxy.controller = controller
            proxy.screen = self
            addSubview(proxy)
        }
        if #available(iOS 17, *) {
            keyboardLayoutGuide.usesBottomSafeArea = false
        }
        let keyboardTracker = UIView()
        keyboardTracker.isHidden = true
        keyboardTracker.translatesAutoresizingMaskIntoConstraints = false
        addSubview(keyboardTracker)
        NSLayoutConstraint.activate([
            keyboardTracker.leadingAnchor.constraint(equalTo: leadingAnchor),
            keyboardTracker.widthAnchor.constraint(equalToConstant: 1),
            keyboardTracker.heightAnchor.constraint(equalToConstant: 1),
            keyboardTracker.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
        ])
        addSubview(pressIndicator)
        addSubview(loupe)
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "Screen of \(controller.title)")
        accessibilityTraits = .allowsDirectInteraction
        input = ScreenInput(view: self, controller: controller)
        windowTracker = ScreenWindowTracker(view: self) { [weak self] area, scale, screen in
            self?.controller.displayAreaDidChange(area, scale: scale, screen: screen)
        }
        accessibilityCustomActions = input.accessibilityActions()
        NotificationCenter.default.addObserver(self, selector: #selector(sceneWillDeactivate(_:)), name: UIScene.willDeactivateNotification, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window {
            window.windowScene?.title = controller.title
            if #available(iOS 16, *) {
                let supportsHDR = (window.windowScene?.screen.potentialEDRHeadroom ?? 1) > 1
                if controller.displaySupportsHDR != supportsHDR {
                    controller.displaySupportsHDR = supportsHDR
                }
            }
            presenter.start(CADisplayLink.init(target:selector:))
            presenter.setRefreshRate(window.windowScene?.screen.maximumFramesPerSecond ?? 0)
            DispatchQueue.main.async { [weak self] in
                self?.takeKeyFocus()
            }
        } else {
            input.cancelActiveInput()
            keyboardVisibilityGeneration &+= 1
            keyboardVisible = false
            presenter.stop()
            controller.releaseAllKeys()
        }
        windowTracker.windowDidChange()
        input.windowDidChange()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? traitCollection.displayScale
        if contentScaleFactor != scale {
            contentScaleFactor = scale
        }
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        let targetDrawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if metalLayer.drawableSize != targetDrawableSize {
            metalLayer.drawableSize = targetDrawableSize
        }
        presenter.setRefreshRate(window?.windowScene?.screen.maximumFramesPerSecond ?? 0)
        windowTracker.geometryDidChange()
        if controller.scaleMode == .actualSize {
            applyScale(.actualSize)
        } else if controller.scaleMode == .fit,
            imageSize.width * displayScale <= fitArea.width + 1,
            imageSize.height * displayScale <= fitArea.height + 1
        {
            viewportCenter = nil
        }
        clampCenter()
        if usesPortraitDock && controller.keyboardDockMode != .hidden {
            if needsTextInputFocusAfterLayout || lastPortraitKeyboardFitHeight != fitArea.height {
                needsTextInputFocusAfterLayout = false
                lastPortraitKeyboardFitHeight = fitArea.height
                keepTextInputVisible()
            }
        } else {
            needsTextInputFocusAfterLayout = false
            lastPortraitKeyboardFitHeight = nil
            if controller.scaleMode == .fit, imageSize.height * displayScale > fitArea.height + 1 {
                keepPointerVisible()
            }
        }
        let top = coveredKeyboardTop
        if top != keyboardTop {
            keyboardTop = top
            keyboardLift = 0
            liftAboveKeyboard()
        }
        setNeedsRender()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        windowTracker.geometryDidChange()
        setNeedsRender()
    }


    var isOccluded: Bool {
        controller.sceneInBackground
    }

    private var lastCursorShownBySystem = false
    private var lastDrawnCursor: (shape: CursorShape, scale: CGFloat)?

    private var needsLoupeRedrawForCurrentPointer: Bool {
        guard windowTracker.effectiveFillsScreen else { return false }
        let obstructions = windowTracker.obstructions
        let hasObstruction =
            !obstructions.occlusions.isEmpty
            || obstructions.topLeft > 0 || obstructions.topRight > 0
            || obstructions.bottomLeft > 0 || obstructions.bottomRight > 0
        guard hasObstruction else { return false }
        guard controller.phase == .connected else { return false }
        let scale = displayScale
        guard let lastDrawnCursor, scale > 0 else { return true }
        let resolutionScale = controller.pictureMatchesWindow ? controller.resolutionScale : 1
        let expectedCursorScale = max(
            scale * controller.info.framebufferPixelsPerCursorPixel,
            1 / (controller.info.cursorPixelsPerPoint * resolutionScale)
        )
        guard abs(lastDrawnCursor.scale - expectedCursorScale) < 0.01 else { return true }
        let rect = imageRect
        let cursor = lastDrawnCursor.shape
        let cursorScale = lastDrawnCursor.scale
        let position = controller.pointerPosition
        let origin = CGPoint(
            x: rect.minX + position.x * scale - cursor.hotspot.x * cursorScale,
            y: rect.minY + position.y * scale - cursor.hotspot.y * cursorScale
        )
        let cursorRect = CGRect(
            origin: origin,
            size: CGSize(
                width: CGFloat(cursor.image.width) / cursor.scale * cursorScale,
                height: CGFloat(cursor.image.height) / cursor.scale * cursorScale
            )
        )
        guard bounds.intersects(cursorRect) else { return false }
        return obstructions.loupe(for: cursorRect, in: bounds) != nil
    }

    var canSkipCursorPositionRedraw: Bool {
        lastCursorShownBySystem && input.canSkipCursorPositionRedraw
            && loupe.isHidden && !needsLoupeRedrawForCurrentPointer
            && pressIndicator.layer.opacity == 0 && pressIndicator.layer.animation(forKey: "opacity") == nil
    }

    func drawnCursor(_ shape: CursorShape?, visible: Bool, scale: CGFloat) -> (shape: CursorShape, shownBySystem: Bool)? {
        let shownBySystem = input.showsCursorAsPointer(shape, visible: visible, scale: scale)
        lastCursorShownBySystem = shownBySystem
        guard let cursor = input.localPointer(for: shape, scale: scale) ?? shape else {
            lastDrawnCursor = nil
            return nil
        }
        lastDrawnCursor = (cursor, scale)
        return (cursor, shownBySystem)
    }

    func cursorDidRender(in rect: CGRect?) {
        pressIndicator.center = rect.map { CGPoint(x: $0.midX, y: $0.midY) } ?? viewPoint(for: controller.pointerPosition)
    }

    func loupe(for icon: CGRect?) -> LoupeSpot? {
        guard windowTracker.effectiveFillsScreen, let icon, bounds.intersects(icon),
            let spot = windowTracker.obstructions.loupe(for: icon, in: bounds)
        else {
            loupe.isHidden = true
            return nil
        }
        let scale = contentScaleFactor
        func pixelAligned(_ rect: CGRect) -> CGRect {
            CGRect(
                x: (rect.minX * scale).rounded() / scale, y: (rect.minY * scale).rounded() / scale,
                width: (rect.width * scale).rounded() / scale, height: (rect.height * scale).rounded() / scale)
        }
        let aligned = LoupeSpot(source: pixelAligned(spot.source), frame: pixelAligned(spot.frame))
        loupe.show(content: aligned.frame)
        return aligned
    }

    func cancelActiveInput() {
        input.cancelActiveInput()
    }

    func backgroundStateDidChange() {
        keyboardVisibilityGeneration &+= 1
        if controller.sceneInBackground {
            input.cancelActiveInput()
            keyboardVisible = false
            presenter.pause()
        } else {
            setNeedsRender()
        }
    }

    func setNeedsRender() {
        renderFrame(updatingLetterbox: true)
    }

    private func renderFrame(updatingLetterbox: Bool) {
        if updatingLetterbox {
            updateLetterbox()
        }
        var obstructions = windowTracker.obstructions
        obstructions.areaHeight = bounds.height
        if controller.screenObstructions != obstructions {
            controller.screenObstructions = obstructions
        }
        let debugInfoInset =
            windowTracker.effectiveFillsScreen
            ? windowTracker.obstructions.topCornerInset(left: effectiveUserInterfaceLayoutDirection == .rightToLeft, in: bounds) : nil
        if controller.debugInfoInset != debugInfoInset {
            controller.debugInfoInset = debugInfoInset
        }
        presenter.setNeedsRender()
    }

    private func updateLetterbox() {
        if usesPortraitDock && controller.keyboardDockMode != .hidden {
            return
        }
        let letterbox = measureLetterbox()
        if zoom > 1.01, let current = controller.letterbox, let next = letterbox,
            Self.letterboxEquivalentlySized(current, next)
        {
            return
        }
        if controller.letterbox != letterbox {
            controller.letterbox = letterbox
        }
    }

    private static func letterboxEquivalentlySized(_ lhs: Letterbox, _ rhs: Letterbox) -> Bool {
        let dockThreshold: CGFloat = 24
        let lhsTopBetween = lhs.topBetweenCorners?.height ?? 0
        let rhsTopBetween = rhs.topBetweenCorners?.height ?? 0
        let lhsDockable = lhs.left.width >= dockThreshold || lhs.top.height >= dockThreshold || lhsTopBetween >= dockThreshold
        let rhsDockable = rhs.left.width >= dockThreshold || rhs.top.height >= dockThreshold || rhsTopBetween >= dockThreshold
        if !lhsDockable && !rhsDockable {
            return true
        }
        if lhsDockable != rhsDockable {
            return false
        }
        let tolerance: CGFloat = 8
        return abs(lhs.left.width - rhs.left.width) < tolerance
            && abs(lhs.left.height - rhs.left.height) < tolerance
            && abs(lhs.top.width - rhs.top.width) < tolerance
            && abs(lhs.top.height - rhs.top.height) < tolerance
            && abs(lhsTopBetween - rhsTopBetween) < tolerance
    }

    private func measureLetterbox() -> Letterbox? {
        guard window != nil, controller.imageSize.width > 0, controller.imageSize.height > 0 else { return nil }
        let picture = imageRect
        let column: CGRect
        let row: UIEdgeInsets
        if #available(iOS 26, *) {
            column = bounds.inset(by: edgeInsets(for: .safeArea(cornerAdaptation: .vertical)))
            row = edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
        } else {
            column = bounds.inset(by: safeAreaInsets)
            row = safeAreaInsets
        }
        let side = max(column.minX - bounds.minX, bounds.maxX - column.maxX)
        let cornerSide = max(row.left, row.right)
        let bottom = min(column.maxY, keyboardTop ?? column.maxY)
        return Letterbox(
            left: CGRect(x: column.minX, y: column.minY, width: max(0, picture.minX - column.minX), height: max(0, bottom - column.minY)),
            top: CGRect(x: side, y: column.minY, width: max(0, bounds.width - 2 * side), height: max(0, picture.minY - column.minY)),
            topBetweenCorners: CGRect(
                x: cornerSide, y: row.top, width: max(0, bounds.width - 2 * cornerSide), height: max(0, picture.minY - row.top))
        )
    }

    func imageSizeDidChange() {
        lastNativeTap = nil
        if controller.scaleMode == .actualSize {
            applyScale(.actualSize)
        } else if controller.scaleMode == .fit {
            zoom = 1
            viewportCenter = nil
        }
        clampCenter()
        liftAboveKeyboard()
        setNeedsRender()
    }


    private var imageSize: CGSize {
        let size = controller.imageSize
        return size.width > 0 && size.height > 0 ? size : CGSize(width: 16, height: 10)
    }

    private var fitArea: CGRect {
        windowTracker.screenArea ?? bounds
    }

    private var scaleArea: CGRect {
        windowTracker.fitScaleArea ?? fitArea
    }

    private var coveredKeyboardTop: CGFloat? {
        KeyboardViewportGeometry.coveredKeyboardTop(
            isFirstResponder: keyInput.isFirstResponder,
            hasInputArea: hasInputArea,
            usesPortraitDock: usesPortraitDock,
            keyboardDockMode: controller.keyboardDockMode,
            keyboardLayoutMinY: keyboardLayoutGuide.layoutFrame.minY,
            viewMaxY: bounds.maxY,
            bottomSafeArea: window?.safeAreaInsets.bottom ?? safeAreaInsets.bottom,
            fitArea: fitArea,
            showsAccessoryBarInSession: KeyboardAccessoryBar.showsInSession,
            accessoryBarHeight: KeyboardAccessoryBar.height
        )
    }

    var textInputPosition: CGPoint {
        lastNativeTap ?? controller.pointerPosition
    }

    private func liftAboveKeyboard() {
        guard let keyboardTop else {
            keyboardLift = 0
            return
        }
        let margin: CGFloat = 48
        let rect = imageRect
        let inputY = rect.minY + textInputPosition.y * displayScale
        let highest = max(0, rect.maxY + keyboardLift - keyboardTop)
        if inputY > keyboardTop - margin {
            keyboardLift += inputY - (keyboardTop - margin)
        } else if inputY < fitArea.minY + margin {
            keyboardLift += inputY - (fitArea.minY + margin)
        }
        keyboardLift = min(max(keyboardLift, 0), highest)
    }

    private var fitScale: CGFloat {
        let area = scaleArea
        let scale = min(area.width / imageSize.width, area.height / imageSize.height)
        let devicePixels = scale * contentScaleFactor
        return devicePixels >= 1 && devicePixels < 1.01 ? 1 / contentScaleFactor : scale
    }

    var displayScale: CGFloat {
        fitScale * zoom
    }

    var canPanPortraitKeyboardViewport: Bool {
        usesPortraitDock
            && controller.keyboardDockMode != .hidden
            && (imageSize.height * displayScale > fitArea.height + 1
                || imageSize.width * displayScale > fitArea.width + 1)
    }

    private var maximumZoom: CGFloat {
        max(4, (8 / contentScaleFactor) / max(fitScale, 0.0001))
    }

    private var actualSizeZoom: CGFloat {
        (1 / contentScaleFactor) / max(fitScale, 0.0001)
    }

    var imageRect: CGRect {
        let scale = displayScale
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let area = fitArea
        let defaultY = size.height > area.height ? area.minY : area.midY - size.height / 2
        var origin = CGPoint(x: area.midX - size.width / 2, y: defaultY)
        if let center = viewportCenter {
            origin = CGPoint(x: bounds.midX - center.x * scale, y: bounds.midY - center.y * scale)
        }
        origin.y -= keyboardLift
        origin.x = (origin.x * contentScaleFactor).rounded() / contentScaleFactor
        origin.y = (origin.y * contentScaleFactor).rounded() / contentScaleFactor
        return CGRect(origin: origin, size: size)
    }

    private func clampCenter() {
        guard let center = viewportCenter else { return }
        let scale = displayScale
        guard scale > 0 else { return }
        let area = fitArea
        let clampToArea = !windowTracker.effectiveFillsScreen && zoom <= 1.01
        func clamp(_ center: CGFloat, image: CGFloat, area: ClosedRange<CGFloat>, bounds: ClosedRange<CGFloat>) -> CGFloat {
            let size = image * scale
            let middle = (bounds.lowerBound + bounds.upperBound) / 2
            let origins: ClosedRange<CGFloat>
            if clampToArea {
                if size > area.upperBound - area.lowerBound {
                    origins = (area.upperBound - size)...area.lowerBound
                } else {
                    origins = area.lowerBound...(area.upperBound - size)
                }
            } else if size > bounds.upperBound - bounds.lowerBound {
                origins = (bounds.upperBound - size)...bounds.lowerBound
            } else if size > area.upperBound - area.lowerBound {
                origins = (area.upperBound - size)...area.lowerBound
            } else {
                origins = area.lowerBound...(area.upperBound - size)
            }
            let origin = min(max(middle - center * scale, origins.lowerBound), origins.upperBound)
            return (middle - origin) / scale
        }
        viewportCenter = CGPoint(
            x: clamp(center.x, image: imageSize.width, area: area.minX...area.maxX, bounds: bounds.minX...bounds.maxX),
            y: clamp(center.y, image: imageSize.height, area: area.minY...area.maxY, bounds: bounds.minY...bounds.maxY)
        )
    }

    private func currentCenter() -> CGPoint {
        let rect = imageRect.offsetBy(dx: 0, dy: keyboardLift)
        let scale = displayScale
        guard scale > 0 else { return .zero }
        return CGPoint(x: (bounds.midX - rect.minX) / scale, y: (bounds.midY - rect.minY) / scale)
    }

    func imagePoint(for viewPoint: CGPoint) -> CGPoint {
        let rect = imageRect
        let scale = displayScale
        guard scale > 0 else { return .zero }
        return CGPoint(x: (viewPoint.x - rect.minX) / scale, y: (viewPoint.y - rect.minY) / scale)
    }

    func viewPoint(for imagePoint: CGPoint) -> CGPoint {
        let rect = imageRect
        let scale = displayScale
        return CGPoint(x: rect.minX + imagePoint.x * scale, y: rect.minY + imagePoint.y * scale)
    }

    func applyScale(_ scale: ScaleMode) {
        switch scale {
        case .fit:
            zoom = 1
            viewportCenter = nil
        case .actualSize:
            let anchor = controller.pointerPosition
            zoom = max(actualSizeZoom, 0.0001)
            viewportCenter = nil
            let centered = currentCenter()
            let scale = displayScale
            viewportCenter = CGPoint(
                x: imageSize.width * scale > bounds.width ? anchor.x : centered.x,
                y: imageSize.height * scale > bounds.height ? anchor.y : centered.y
            )
            clampCenter()
        case .custom:
            break
        }
        if controller.scaleMode != scale {
            controller.scaleMode = scale
        }
        liftAboveKeyboard()
        setNeedsRender()
    }

    func toggleZoom(at viewPoint: CGPoint) {
        if controller.scaleMode != .fit {
            applyScale(.fit)
        } else {
            setZoom(max(actualSizeZoom, 2), keeping: imagePoint(for: viewPoint), at: viewPoint)
        }
    }

    func setZoom(_ newZoom: CGFloat, keeping imageAnchor: CGPoint, at viewAnchor: CGPoint) {
        zoom = min(max(newZoom, Self.minimumZoom), maximumZoom)
        let scale = displayScale
        guard scale > 0 else { return }
        viewportCenter = CGPoint(
            x: imageAnchor.x + (bounds.midX - viewAnchor.x) / scale,
            y: imageAnchor.y + (bounds.midY - viewAnchor.y - keyboardLift) / scale
        )
        clampCenter()
        updateScaleMode()
        liftAboveKeyboard()
        setNeedsRender()
    }

    private func updateScaleMode() {
        let mode: ScaleMode = abs(zoom - 1) < 0.01 ? .fit : (abs(zoom - actualSizeZoom) < 0.01 ? .actualSize : .custom)
        if controller.scaleMode != mode {
            controller.scaleMode = mode
        }
    }

    func keepPointerVisible() {
        defer {
            if keyboardTop != nil {
                let lift = keyboardLift
                liftAboveKeyboard()
                if lift != keyboardLift { setNeedsRender() }
            }
        }
        keepVisible(imagePoint: controller.pointerPosition, margin: 80, visible: zoom > 1.01 ? bounds : fitArea)
    }

    func keepTextInputVisible() {
        let portraitKeyboardActive = usesPortraitDock && controller.keyboardDockMode != .hidden
        keepVisible(
            imagePoint: textInputPosition,
            horizontalMargin: 48,
            topMargin: portraitKeyboardActive ? 58 : 28,
            bottomMargin: portraitKeyboardActive ? 16 : 40,
            visible: fitArea
        )
    }

    private func keepVisible(imagePoint: CGPoint, margin: CGFloat, visible: CGRect) {
        keepVisible(
            imagePoint: imagePoint,
            horizontalMargin: margin,
            topMargin: margin,
            bottomMargin: margin,
            visible: visible
        )
    }

    private func keepVisible(
        imagePoint: CGPoint,
        horizontalMargin: CGFloat,
        topMargin: CGFloat,
        bottomMargin: CGFloat,
        visible: CGRect
    ) {
        let overflowsX = imageSize.width * displayScale > visible.width + 1
        let overflowsY = imageSize.height * displayScale > visible.height + 1
        guard zoom > 1.01 || overflowsX || overflowsY else { return }
        let point = viewPoint(for: imagePoint)
        let dx = min(horizontalMargin, visible.width / 4)
        let top = min(topMargin, visible.height / 4)
        let bottom = min(bottomMargin, visible.height / 4)
        let minX = visible.minX + dx
        let maxX = visible.maxX - dx
        let minY = visible.minY + top
        let maxY = visible.maxY - bottom
        var shift = CGPoint.zero
        if overflowsX {
            if point.x < minX { shift.x = point.x - minX } else if point.x > maxX { shift.x = point.x - maxX }
        }
        if overflowsY {
            if point.y < minY { shift.y = point.y - minY } else if point.y > maxY { shift.y = point.y - maxY }
        }
        guard shift != .zero else { return }
        let scale = displayScale
        guard scale > 0 else { return }
        let current = viewportCenter ?? currentCenter()
        viewportCenter = CGPoint(x: current.x + shift.x / scale, y: current.y + shift.y / scale)
        clampCenter()
        setNeedsRender()
    }

    func panViewport(by delta: CGPoint) {
        let scale = displayScale
        guard scale > 0 else { return }
        let current = viewportCenter ?? currentCenter()
        viewportCenter = CGPoint(x: current.x - delta.x / scale, y: current.y - delta.y / scale)
        clampCenter()
        renderFrame(updatingLetterbox: !(zoom > 1.01 || usesPortraitDock))
    }


    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        input.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        input.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        input.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        input.touchesCancelled(touches, with: event)
    }

    override func accessibilityPerformMagicTap() -> Bool {
        controller.toggleKeyboard()
        return true
    }


    override var canBecomeFirstResponder: Bool { true }

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    func takeKeyFocus() {
        guard window != nil, !isFirstResponder, !keyInput.isFirstResponder else { return }
        if systemInput.isFirstResponder {
            endSystemInput()
        } else {
            becomeFirstResponder()
        }
    }

    func setKeyboardVisible(_ visible: Bool) {
        keyboardVisibilityGeneration &+= 1
        keyboardVisible = visible
        if !visible {
            if systemInput.isFirstResponder {
                systemInputReturnsToKeyboard = false
                endSystemInput()
            }
            if keyInput.isFirstResponder, !becomeFirstResponder() {
                keyInput.resignFirstResponder()
            }
            if controller.isKeyboardVisible {
                controller.endKeyboardSession()
            }
            return
        }
        guard window != nil else { return }
        if keyInput.isFirstResponder {
            if controller.keyboardDockMode == .hidden, !controller.usesHardwareKeyboard {
                keyInput.suppressesSessionEndOnResign = true
                let resigned = keyInput.resignFirstResponder()
                keyInput.suppressesSessionEndOnResign = false
                keyInput.reloadInputViews()
                if resigned, keyInput.becomeFirstResponder() {
                    return
                }
                let generation = keyboardVisibilityGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                        self.keyboardVisibilityGeneration == generation,
                        self.keyboardVisible,
                        !self.controller.sceneInBackground,
                        self.window != nil
                    else { return }
                    if !self.keyInput.isFirstResponder {
                        self.keyInput.becomeFirstResponder()
                    } else {
                        self.keyInput.reloadInputViews()
                    }
                }
            }
            return
        }
        guard !keyInput.becomeFirstResponder() else { return }
        let generation = keyboardVisibilityGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self,
                self.keyboardVisibilityGeneration == generation,
                self.keyboardVisible,
                !self.controller.sceneInBackground,
                self.window != nil,
                !self.keyInput.isFirstResponder
            else { return }
            self.keyInput.becomeFirstResponder()
        }
    }

    func forgetTypedText() {
        keyInput.forgetTypedText()
        systemInput.forgetTypedText()
    }

    private func beginSystemInput() -> Bool {
        guard window != nil, !systemInput.isFirstResponder else { return false }
        systemInputReturnsToKeyboard = keyInput.isFirstResponder
        systemInput.frame = CGRect(origin: viewPoint(for: textInputPosition), size: CGSize(width: 1, height: 1))
        isTransitioningToSystemInput = true
        defer { isTransitioningToSystemInput = false }
        let started = systemInput.beginSystemInput()
        if !started {
            systemInputReturnsToKeyboard = false
        }
        return started
    }

    func endSystemInput() {
        guard systemInput.isFirstResponder else { return }
        let shouldReturnToKeyboard = systemInputReturnsToKeyboard
        systemInputReturnsToKeyboard = false
        isReturningFromSystemInputToKeyboard = shouldReturnToKeyboard
        defer { isReturningFromSystemInputToKeyboard = false }
        let returned = shouldReturnToKeyboard ? keyInput.becomeFirstResponder() : becomeFirstResponder()
        if !returned {
            systemInput.resignFirstResponder()
        }
        if !keyInput.isFirstResponder, controller.isKeyboardVisible {
            controller.endKeyboardSession()
        }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, !keyInput.isFirstResponder, !systemInput.isFirstResponder {
            controller.releaseAllKeys()
        }
        return resigned
    }

    @objc private func sceneWillDeactivate(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === window?.windowScene else { return }
        input.cancelActiveInput()
        controller.releaseAllKeys()
    }

    // UIKit performs main menu key commands through this action, which then sends each command's own action.
    static let mainMenuShortcut = NSSelectorFromString("_performMainMenuShortcutKeyCommand:")

    override var keyCommands: [UIKeyCommand]? { KeyShortcuts.shared.passthroughKeyCommands(includingAssigned: false) }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = handlePresses(presses, phase: .began)
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = handlePresses(presses, phase: .ended)
        if !unhandled.isEmpty {
            super.pressesEnded(unhandled, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = handlePresses(presses, phase: .cancelled)
        if !unhandled.isEmpty {
            super.pressesCancelled(unhandled, with: event)
        }
    }

    func handlePresses(_ presses: Set<UIPress>, phase: UIPress.Phase) -> Set<UIPress> {
        let down = phase == .began
        return presses.filter { press in
            if let dictationPress, press == dictationPress {
                guard !down else { return false }
                self.dictationPress = nil
                if phase == .ended {
                    DispatchQueue.main.async { self.systemInput.startDictation() }
                }
                return false
            }
            let isGlobe = press.key.map { KeyInputProxy.globeKeyCodes.contains($0.keyCode.rawValue) } ?? false
            if down, controller.isControlling, !systemInput.isFirstResponder {
                if press.type.rawValue == KeyInputProxy.dictationPressType {
                    if beginSystemInput() { dictationPress = press }
                    return false
                }
                if isGlobe {
                    if beginSystemInput() { systemInput.awaitGlobe() }
                    return false
                }
            }
            guard let key = press.key else { return true }
            if down, systemInput.isFirstResponder, !isGlobe, ModifierKey(keysym: Keysym.special(for: key.keyCode) ?? 0) == nil,
                key.keyCode != .keyboardCapsLock
            {
                endSystemInput()
            }
            return !controller.handlePress(key, down: down)
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard action == #selector(paste(_:)) else { return false }
        let pasteboard = UIPasteboard.general
        return (controller.canPasteText && pasteboard.hasStrings) || (controller.canPasteImages && pasteboard.hasImages)
    }

    override func paste(_ sender: Any?) {
        controller.pasteFromDevice()
    }

    override func target(forAction action: Selector, withSender sender: Any?) -> Any? {
        if action == #selector(paste(_:)) {
            return canPerformAction(action, withSender: sender) ? self : nil
        }
        return controller.isControlling && action != Self.mainMenuShortcut ? nil : super.target(forAction: action, withSender: sender)
    }
}
#endif
