#if os(macOS)
import AppKit
import Carbon
import SwiftUI
import UniformTypeIdentifiers

struct RemoteScreenView: NSViewRepresentable {
    let controller: SessionController
    let mode: SessionMode
    let isControlling: Bool
    let isZoomModeOn: Bool
    let touchesNatively: Bool

    init(controller: SessionController) {
        self.controller = controller
        mode = controller.mode
        isControlling = controller.isControlling
        isZoomModeOn = controller.isZoomModeOn
        touchesNatively = controller.touchesNatively
    }

    func makeNSView(context: Context) -> RemoteScreenNSView {
        RemoteScreenNSView(controller: controller)
    }

    func updateNSView(_ view: RemoteScreenNSView, context: Context) {
        view.updateAccessibilityMode(mode)
        view.refreshCursor()
        view.updateSymbolicHotKeys()
        view.setTakesTouches(touchesNatively && !isZoomModeOn)
    }
}

final class RemoteScreenNSView: NSView, RemoteScreen {
    private static let minimumZoom: CGFloat = 0.25
    private static let pointerMargin: CGFloat = 40
    private static let pointsPerLine: CGFloat = 10
    private static let wheelPointsPerZoomDoubling: CGFloat = 100
    private static let defaultPictureSize = CGSize(width: 1280, height: 800)
    private static let cameraHousingRevealHeight: CGFloat = 6
    private static let maxLocalCursorCacheEntries = 64
    private static let maxRemoteCursorCacheEntries = 16

    private struct WeakView {
        let id: ObjectIdentifier
        weak var value: RemoteScreenNSView?
    }

    private enum StandardCursorKey: Hashable {
        case arrow
        case contextualMenu
        case pointingHand
        case openHand
        case closedHand
        case dragLink
        case dragCopy
        case operationNotAllowed
        case iBeam
        case verticalIBeam
        case crosshair
        case zoomIn
        case zoomOut
        case resize(StandardCursor.ResizeDirections)

        init(_ cursor: StandardCursor) {
            switch cursor {
            case .arrow: self = .arrow
            case .contextualMenu: self = .contextualMenu
            case .pointingHand: self = .pointingHand
            case .openHand: self = .openHand
            case .closedHand: self = .closedHand
            case .dragLink: self = .dragLink
            case .dragCopy: self = .dragCopy
            case .operationNotAllowed: self = .operationNotAllowed
            case .iBeam: self = .iBeam
            case .verticalIBeam: self = .verticalIBeam
            case .crosshair: self = .crosshair
            case .zoomIn: self = .zoomIn
            case .zoomOut: self = .zoomOut
            case .resize(let directions): self = .resize(directions)
            }
        }
    }

    private struct LocalCursorKey: Hashable {
        let style: CursorStyle
        let cursor: StandardCursorKey
        let backingScaleBits: UInt64
    }

    private struct CachedLocalCursor {
        let cursor: NSCursor
        let image: CGImage
        let pointWidth: CGFloat
        let hotSpot: CGPoint
    }

    private struct ScrollSampleRing {
        private var storage: (
            (delta: CGPoint, time: TimeInterval), (delta: CGPoint, time: TimeInterval),
            (delta: CGPoint, time: TimeInterval), (delta: CGPoint, time: TimeInterval),
            (delta: CGPoint, time: TimeInterval), (delta: CGPoint, time: TimeInterval),
            (delta: CGPoint, time: TimeInterval), (delta: CGPoint, time: TimeInterval)
        ) = (
            (.zero, 0), (.zero, 0), (.zero, 0), (.zero, 0),
            (.zero, 0), (.zero, 0), (.zero, 0), (.zero, 0)
        )
        private var start = 0
        private var count = 0

        mutating func removeAll() {
            start = 0
            count = 0
        }

        mutating func append(delta: CGPoint, time: TimeInterval) {
            let index: Int
            if count < 8 {
                index = (start + count) & 7
                count += 1
            } else {
                index = start
                start = (start + 1) & 7
            }
            withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: (delta: CGPoint, time: TimeInterval).self, capacity: 8) { buffer in
                    buffer[index] = (delta, time)
                }
            }
        }

        func velocity(at timestamp: TimeInterval) -> CGPoint {
            guard count > 1 else { return .zero }
            return withUnsafePointer(to: storage) { pointer in
                pointer.withMemoryRebound(to: (delta: CGPoint, time: TimeInterval).self, capacity: 8) { buffer in
                    var recentCount = 0
                    var firstTime: TimeInterval = 0
                    var lastTime: TimeInterval = 0
                    var distanceX: CGFloat = 0
                    var distanceY: CGFloat = 0
                    for offset in 0..<count {
                        let sample = buffer[(start + offset) & 7]
                        guard timestamp - sample.time < 0.1 else { continue }
                        if recentCount == 0 {
                            firstTime = sample.time
                        } else {
                            distanceX += sample.delta.x
                            distanceY += sample.delta.y
                        }
                        lastTime = sample.time
                        recentCount += 1
                    }
                    guard recentCount > 1 else { return .zero }
                    let interval = max(lastTime - firstTime, 0.008)
                    return CGPoint(x: distanceX / interval, y: distanceY / interval)
                }
            }
        }
    }

    private static var views: [WeakView] = []
    private static var localCursorCache: [LocalCursorKey: CachedLocalCursor?] = [:]

    private let controller: SessionController
    private let touchRecognizer: DirectTouchRecognizer
    private let metalLayer = CAMetalLayer()
    private let loupeLayer = CALayer()
    private var presenter: ScreenPresenter!
    private(set) var isOccluded = false
    private var fillsScreen = AppSettings.shared.pictureFillsScreen
    private weak var fullScreenToolbarWindow: NSWindow?
    private var hidWindowToolbar = false
    private var locksMenuBar = false
    private var cameraHousing: CGRect?
    private var cameraHousingLocalMonitor: Any?
    private var cameraHousingGlobalMonitor: Any?
    private var pointerAtCameraHousingTop = false
    private var menuBarIsRevealed = false

    private var zoom: CGFloat = 1
    private var viewportCenter: CGPoint?

    private var reportTask: Task<Void, Never>?
    private var reportedArea: CGSize?
    private var reportedScale: CGFloat?
    private var keyMonitor: Any?
    private var windowDelegate: DockHidingWindowDelegate?
    private var suspendsSymbolicHotKeys = false
    private var composedText = ""
    private var composedMarkedRange: NSRange?
    private var typedText = ""

    private var trackingArea: NSTrackingArea?
    private var systemPointerLocation: CGPoint?
    private var drawsCursorLocally = false
    private var appliedCursor: NSCursor?
    private var remoteCursor: (
        image: CGImage, kind: StandardCursor?, scale: CGFloat, backingScale: CGFloat, style: CursorStyle,
        local: CachedLocalCursor?, cursor: NSCursor, drawn: CursorShape
    )?
    private var remoteCursorCache: [(image: CGImage, scale: CGFloat, cursor: NSCursor)] = []
    private var remoteCursorVisible = true
    private var clickedButtons: PointerButtons = []
    private var panStart: CGPoint?
    private var locksPointer = false
    private var isPointerLocked = false
    private var isPointerReleased = false
    private static let chordModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command, .function]
    private var releaseChordFlags: NSEvent.ModifierFlags = []
    private var releaseChordSpoiled = false
    private var shapedImageSize: CGSize?
    private var windowToolbarHeight: CGFloat = 0
    private var cachedTitlebarHeight: (styleMask: NSWindow.StyleMask, height: CGFloat)?
    private var lastAccessibilityMode: SessionMode?
    private var hasSizedWindow = false
    private var keepsRememberedSize = false

    private static let scrollCoalesceInterval: CFTimeInterval = 0.010
    private static let scrollMinimumDeferredInterval: CFTimeInterval = 0.002

    private var scrollStarted = false
    private var scrollUsesPhases = false
    private var scrollPansView = false
    private var scrollRemainder = CGPoint.zero
    private var scrollPendingDelta = CGPoint.zero
    private var scrollLastFlushTime: CFTimeInterval = 0
    private var scrollFlushWork: DispatchWorkItem?
    private var scrollSamples = ScrollSampleRing()
    private var magnifyGoesToMac = false
    private var rotateGoesToMac = false

    private static let hiddenCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    init(controller: SessionController) {
        self.controller = controller
        touchRecognizer = DirectTouchRecognizer(controller: controller)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        metalLayer.backgroundColor = NSColor.black.cgColor
        loupeLayer.isHidden = true
        loupeLayer.borderWidth = LoupeSpot.borderWidth
        loupeLayer.borderColor = CGColor(gray: 1, alpha: 0.85)
        loupeLayer.allowsGroupOpacity = false
        loupeLayer.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        metalLayer.addSublayer(loupeLayer)
        presenter = ScreenPresenter(screen: self, controller: controller, layer: metalLayer)
        controller.screen = self
        Self.views.removeAll { $0.value == nil }
        Self.views.append(WeakView(id: ObjectIdentifier(self), value: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "Screen of \(controller.title)"))
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: String(localized: "Click")) { [weak self] in
                self?.controller.click(.primary)
                return self?.controller.isControlling ?? false
            },
            NSAccessibilityCustomAction(name: String(localized: "Right-Click")) { [weak self] in
                self?.controller.click(.secondary)
                return self?.controller.isControlling ?? false
            },
        ])
        registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
    }

    required init?(coder: NSCoder) {
        fatalError()
    }

    deinit {
        let id = ObjectIdentifier(self)
        MainActor.assumeIsolated {
            scrollFlushWork?.cancel()
            scrollFlushWork = nil
            Self.views.removeAll { $0.id == id || $0.value == nil }
            for monitor in [keyMonitor, cameraHousingLocalMonitor, cameraHousingGlobalMonitor].compactMap(\.self) {
                NSEvent.removeMonitor(monitor)
            }
            fullScreenToolbarWindow?.contentView?.isHidden = false
            fullScreenToolbarWindow?.ignoresMouseEvents = false
            if isPointerLocked {
                CGAssociateMouseAndMouseCursorPosition(1)
                NSCursor.unhide()
            }
            if suspendsSymbolicHotKeys {
                SymbolicHotKeys.resume()
            }
            if locksMenuBar {
                FullScreenCameraHousing.setMenuBarLocked(Self.views.contains { $0.value?.locksMenuBar == true })
            }
        }
    }

    func updateAccessibilityMode(_ mode: SessionMode) {
        guard mode != lastAccessibilityMode else { return }
        lastAccessibilityMode = mode
        setAccessibilityValue(mode == .control ? String(localized: "Controlling") : String(localized: "Observing"))
    }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {}

    override var isFlipped: Bool { true }

    override var isOpaque: Bool { true }

    override var acceptsFirstResponder: Bool { true }

    private var backingScale: CGFloat {
        window?.backingScaleFactor ?? 2
    }


    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard let window, newWindow !== window else { return }
        endScroll(velocity: .zero, cancelled: true)
        setPointerLocked(false)
        coverCameraHousing(false)
        if window.delegate === windowDelegate {
            window.delegate = windowDelegate?.base
        }
        windowDelegate = nil
        NotificationCenter.default.removeObserver(self, name: nil, object: window)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        presenter.stop()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        reportTask?.cancel()
        reportTask = nil
        reportedArea = nil
        reportedScale = nil
        guard let window else {
            controller.releaseAllKeys()
            updateSymbolicHotKeys()
            return
        }
        if window.delegate !== windowDelegate {
            windowDelegate = DockHidingWindowDelegate(base: window.delegate)
            window.delegate = windowDelegate
        }
        if !hasSizedWindow, !window.isVisible {
            window.alphaValue = 0
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: #selector(windowOcclusionDidChange), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        center.addObserver(self, selector: #selector(windowScreenDidChange), name: NSWindow.didChangeScreenNotification, object: window)
        center.addObserver(self, selector: #selector(windowScreenDidChange), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(windowDidMove), name: NSWindow.didMoveNotification, object: window)
        center.addObserver(self, selector: #selector(windowFullScreenDidChange), name: NSWindow.didEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(windowFullScreenDidChange), name: NSWindow.didExitFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(windowWillExitFullScreen), name: NSWindow.willExitFullScreenNotification, object: window)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(keyboardSourceDidChange), name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, suspensionBehavior: .deliverImmediately
        )
        presenter.start(displayLink(target:selector:))
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if self.detectsReleaseChord(event), self.isPointerLocked {
                self.isPointerReleased = true
                self.updatePointerLock()
            }
            guard self.capturesKey(event) else {
                guard event.type == .keyDown else { return event }
                self.controller.keyDownHandledLocally()
                return event.window === self.window && KeyShortcuts.shared.performAssigned(event) ? nil : event
            }
            return self.controller.handleKeyEvent(event) ? nil : event
        }
        isOccluded = !window.occlusionState.contains(.visible)
        controller.setScreenVisible(!isOccluded)
        updateDrawableSize()
        geometryDidChange()
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.sizeWindow()
            window.alphaValue = 1
            self.windowScreenDidChange()
            self.windowFullScreenDidChange()
            window.makeFirstResponder(self)
            if window.isKeyWindow { self.windowDidBecomeKey() }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = newSize != frame.size
        super.setFrameSize(newSize)
        let drawableChanged = updateDrawableSize()
        guard sizeChanged || drawableChanged else { return }
        geometryDidChange()
        if controller.isFullScreen {
            coverCameraHousing(true)
        }
        if controller.scaleMode == .actualSize {
            applyScale(.actualSize)
        }
        clampCenter()
        setNeedsRender()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        geometryDidChange()
        setNeedsRender()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        reportTask?.cancel()
        reportTask = nil
        reportArea()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea, trackingAreas.contains(trackingArea) {
            return
        }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    @discardableResult
    private func updateDrawableSize() -> Bool {
        let scale = backingScale
        let targetSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        var changed = false
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
            changed = true
        }
        if metalLayer.drawableSize != targetSize {
            metalLayer.drawableSize = targetSize
            changed = true
        }
        return changed
    }

    private func geometryDidChange() {
        guard let window, bounds.width > 0, bounds.height > 0 else { return }
        guard !inLiveResize else {
            reportTask?.cancel()
            reportTask = nil
            return
        }
        guard bounds.size != reportedArea || window.backingScaleFactor != reportedScale else {
            reportTask?.cancel()
            reportTask = nil
            return
        }
        guard reportTask == nil else { return }
        reportTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.reportTask = nil
            guard !self.inLiveResize else { return }
            self.reportArea()
        }
    }

    private func reportArea() {
        guard let window, bounds.width > 0, bounds.height > 0 else { return }
        guard bounds.size != reportedArea || window.backingScaleFactor != reportedScale else { return }
        reportedArea = bounds.size
        reportedScale = window.backingScaleFactor
        controller.displayAreaDidChange(bounds.size, scale: window.backingScaleFactor, screen: window.screen?.frame.size ?? bounds.size)
        if hasSizedWindow, !window.styleMask.contains(.fullScreen) {
            controller.windowSizeDidChange(bounds.size)
        }
    }

    private func sizeWindow() {
        guard !hasSizedWindow, let window, !window.styleMask.contains(.fullScreen), window.contentLayoutRect.width > 0,
            window.contentLayoutRect.height > 0
        else { return }
        hasSizedWindow = true
        keepsRememberedSize = controller.windowSize != nil
        resizeWindow(toPicture: controller.windowSize ?? Self.defaultPictureSize, animate: false)
    }

    private func resizeWindow(toPicture size: CGSize, animate: Bool) {
        guard let window, let screen = window.screen, size.width > 0, size.height > 0 else { return }
        let content = window.contentLayoutRect.size
        let toolbar = window.toolbar == nil ? windowToolbarHeight : 0
        let chrome = CGSize(width: window.frame.width - content.width, height: window.frame.height - content.height + toolbar)
        let available = CGSize(width: screen.visibleFrame.width - chrome.width, height: screen.visibleFrame.height - chrome.height)
        let fit = min(1, available.width / size.width, available.height / size.height)
        let target = CGSize(width: (size.width * fit).rounded(), height: (size.height * fit).rounded())
        guard abs(target.width - content.width) > 1 || abs(target.height - content.height) > 1 else { return }
        var frame = window.frame
        frame.size = CGSize(width: target.width + chrome.width, height: target.height + chrome.height)
        frame.origin.y = window.frame.maxY - frame.height
        window.setFrame(window.constrainFrameRect(frame, to: screen), display: true, animate: animate)
    }

    static func isSessionWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return views.contains { $0.value?.window === window }
    }

    static func fillsCameraHousing(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return views.contains { $0.value?.window === window && $0.value?.fillsScreen == true }
    }

    static func updateFillsScreen(_ fills: Bool) {
        for entry in views {
            entry.value?.setFillsScreen(fills)
        }
    }

    private func setFillsScreen(_ fills: Bool) {
        guard fills != fillsScreen else { return }
        fillsScreen = fills
        guard controller.isFullScreen, let window else { return }
        if !fills {
            coverCameraHousing(false)
        }
        FullScreenCameraHousing.update(window)
        coverCameraHousing(controller.isFullScreen)
        geometryDidChange()
        setNeedsRender()
    }

    private static func view(showing route: SessionRoute) -> RemoteScreenNSView? {
        for entry in views {
            guard let view = entry.value else { continue }
            if let id = route.computerID, let computerID = view.controller.computerID {
                if id == computerID { return view }
            } else if view.controller.route.address.matches(route.address) {
                return view
            }
        }
        return nil
    }

    static func isShowing(_ route: SessionRoute) -> Bool {
        switch view(showing: route)?.controller.phase {
        case nil, .disconnected, .failed:
            return false
        default:
            return true
        }
    }

    static func focusWindow(showing route: SessionRoute) -> Bool {
        guard let shown = view(showing: route), let window = shown.window else { return false }
        switch shown.controller.phase {
        case .disconnected, .failed:
            window.close()
            return false
        default:
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return true
        }
    }

    @objc private func windowDidBecomeKey() {
        guard window?.isKeyWindow == true else { return }
        controller.sceneDidBecomeActive()
        controller.syncCapsLock(NSEvent.modifierFlags.contains(.capsLock))
        updatePointerLock()
        updateSymbolicHotKeys()
        updatePointerAtCameraHousingTop()
        updateMenuBar()
    }

    @objc private func windowDidResignKey() {
        if isPointerLocked { isPointerReleased = true }
        setPointerLocked(false)
        releaseChordFlags = []
        releaseChordSpoiled = false
        controller.releaseAllKeys()
        if !clickedButtons.isEmpty {
            clickedButtons = []
            controller.setPressedButtons([])
        }
        panStart = nil
        endScroll(velocity: .zero, cancelled: true)
        systemPointerLocation = nil
        appliedCursor = nil
        controller.pointerLeftScreen()
        updateSymbolicHotKeys()
        updatePointerAtCameraHousingTop()
        updateMenuBar()
        setNeedsRender()
    }

    func updateSymbolicHotKeys() {
        let suspends = window?.isKeyWindow == true && controller.isControlling
        guard suspends != suspendsSymbolicHotKeys else { return }
        suspendsSymbolicHotKeys = suspends
        if suspends {
            SymbolicHotKeys.suspend()
        } else {
            SymbolicHotKeys.resume()
        }
    }

    @objc private func keyboardSourceDidChange() {
        guard let window, window.isKeyWindow, window.attachedSheet == nil, !(window.firstResponder is NSText),
            let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
            let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
        else { return }
        controller.followKeyboardSource(Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String)
    }

    @objc private func windowOcclusionDidChange() {
        guard let window else { return }
        isOccluded = !window.occlusionState.contains(.visible)
        controller.setScreenVisible(!isOccluded)
        updatePointerAtCameraHousingTop()
        updateMenuBar()
        if isOccluded {
            presenter.pause()
        } else {
            setNeedsRender()
        }
    }

    @objc private func windowScreenDidChange() {
        guard let screen = window?.screen else { return }
        controller.displaySupportsHDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1
        presenter.setRefreshRate(screen.maximumFramesPerSecond)
        let fullScreen = controller.isFullScreen
        coverCameraHousing(fullScreen)
        updateLetterbox()
        if fullScreen {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.coverCameraHousing(self.controller.isFullScreen)
                self.updateLetterbox()
            }
        }
    }

    @objc private func windowDidMove() {
        guard controller.isFullScreen else { return }
        coverCameraHousing(true)
    }

    // A click on the icon of the frontmost app makes Dock switch to the next Space holding one of the app's windows,
    // skipping windows whose WindowServer tags carry kCGSFollowsUserTagBit (bit 33), which AppKit sets for
    // moveToActiveSpace; a native full screen window keeps its own Space with it (Dock
    // UUID B947911A-CBB0-3AD7-9400-07B8C58CD146, switchToNextSpaceForApplication: from 0x10023a534; AppKit 2775.30.113;
    // macOS 27.3 26C5056a).
    @objc private func windowFullScreenDidChange() {
        let fullScreen = window?.styleMask.contains(.fullScreen) ?? false
        if fullScreen {
            window?.collectionBehavior.insert(.moveToActiveSpace)
        } else {
            window?.collectionBehavior.remove(.moveToActiveSpace)
        }
        controller.isFullScreen = fullScreen
        coverCameraHousing(fullScreen)
        updateLetterbox()
    }

    @objc private func windowWillExitFullScreen() {
        controller.isFullScreen = false
        coverCameraHousing(false)
    }

    static func fullScreenToolbarDidChange(_ window: NSWindow) {
        for entry in views {
            guard let view = entry.value, view.window === window, view.controller.isFullScreen else { continue }
            if let state = FullScreenCameraHousing.toolbarState(for: window), state.window === view.fullScreenToolbarWindow {
                guard state.isRevealed != view.menuBarIsRevealed else { continue }
                view.menuBarIsRevealed = state.isRevealed
                if !state.isRevealed {
                    view.pointerAtCameraHousingTop = view.isPointerAtCameraHousingTop(at: nil)
                }
                view.updateMenuBar()
                if view.cameraHousing != nil {
                    view.setNeedsRender()
                }
            } else {
                view.coverCameraHousing(true)
            }
        }
    }

    private func coverCameraHousing(_ fullScreen: Bool) {
        guard let window else { return }
        let childToolbarWindow = window.childWindows?.first { $0.className == "NSToolbarFullScreenWindow" }
        guard fullScreen else {
            let hadLoupe = !loupeLayer.isHidden
            loupeLayer.isHidden = true
            for monitor in [cameraHousingLocalMonitor, cameraHousingGlobalMonitor].compactMap(\.self) {
                NSEvent.removeMonitor(monitor)
            }
            cameraHousingLocalMonitor = nil
            cameraHousingGlobalMonitor = nil
            pointerAtCameraHousingTop = false
            menuBarIsRevealed = false
            cameraHousing = nil
            setMenuBarLocked(false)
            for barWindow in [fullScreenToolbarWindow, childToolbarWindow] {
                barWindow?.contentView?.isHidden = false
                barWindow?.ignoresMouseEvents = false
            }
            fullScreenToolbarWindow = nil
            window.level = .normal
            if hidWindowToolbar, let toolbar = window.toolbar {
                hidWindowToolbar = false
                toolbar.isVisible = true
                hidWindowToolbar = !toolbar.isVisible
            }
            if hadLoupe {
                setNeedsRender()
            }
            return
        }
        let housing = FullScreenCameraHousing.housing(coveredBy: window)
        var hadLoupe = false
        if housing != nil {
            if let toolbar = window.toolbar, toolbar.isVisible {
                toolbar.isVisible = false
                if !toolbar.isVisible {
                    hidWindowToolbar = true
                }
            }
            let pointerEvents: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            if cameraHousingLocalMonitor == nil {
                cameraHousingLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: pointerEvents) { [weak self] event in
                    self?.updatePointerAtCameraHousingTop(
                        screenPoint: event.window?.convertPoint(toScreen: event.locationInWindow))
                    return event
                }
            }
            if cameraHousingGlobalMonitor == nil {
                cameraHousingGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: pointerEvents) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.updatePointerAtCameraHousingTop()
                    }
                }
            }
        } else {
            hadLoupe = !loupeLayer.isHidden
            loupeLayer.isHidden = true
            for monitor in [cameraHousingLocalMonitor, cameraHousingGlobalMonitor].compactMap(\.self) {
                NSEvent.removeMonitor(monitor)
            }
            cameraHousingLocalMonitor = nil
            cameraHousingGlobalMonitor = nil
            pointerAtCameraHousingTop = false
            cameraHousing = nil
            setMenuBarLocked(false)
            window.level = .normal
            if hidWindowToolbar, let toolbar = window.toolbar {
                hidWindowToolbar = false
                toolbar.isVisible = true
                hidWindowToolbar = !toolbar.isVisible
            }
        }
        guard let state = FullScreenCameraHousing.toolbarState(for: window) else {
            for barWindow in [fullScreenToolbarWindow, childToolbarWindow] {
                barWindow?.contentView?.isHidden = false
                barWindow?.ignoresMouseEvents = false
            }
            fullScreenToolbarWindow = nil
            menuBarIsRevealed = false
            cameraHousing = nil
            setMenuBarLocked(false)
            window.level = .normal
            if hadLoupe {
                setNeedsRender()
            }
            return
        }
        if fullScreenToolbarWindow !== state.window {
            fullScreenToolbarWindow?.contentView?.isHidden = false
            fullScreenToolbarWindow?.ignoresMouseEvents = false
            fullScreenToolbarWindow = state.window
        }
        let needsRender = hadLoupe || (housing != nil && (housing != cameraHousing || state.isRevealed != menuBarIsRevealed))
        cameraHousing = housing
        menuBarIsRevealed = state.isRevealed
        if housing != nil {
            pointerAtCameraHousingTop = isPointerAtCameraHousingTop(at: nil)
        }
        updateMenuBar()
        if needsRender {
            setNeedsRender()
        }
    }

    private func isPointerAtCameraHousingTop(at screenPoint: CGPoint?) -> Bool {
        guard let cameraHousing, !isPointerLocked else { return false }
        let point = screenPoint ?? NSEvent.mouseLocation
        return point.x >= cameraHousing.minX && point.x <= cameraHousing.maxX
            && point.y >= cameraHousing.maxY - Self.cameraHousingRevealHeight && point.y <= cameraHousing.maxY + 2
    }

    private func setMenuBarLocked(_ locked: Bool) {
        guard locked != locksMenuBar else { return }
        locksMenuBar = locked
        FullScreenCameraHousing.setMenuBarLocked(Self.views.contains { $0.value?.locksMenuBar == true })
    }

    private func updateMenuBar() {
        guard let toolbarWindow = fullScreenToolbarWindow else {
            setMenuBarLocked(false)
            return
        }
        toolbarWindow.ignoresMouseEvents = !menuBarIsRevealed
        guard cameraHousing != nil else {
            toolbarWindow.contentView?.isHidden = false
            setMenuBarLocked(false)
            return
        }
        window?.level = menuBarIsRevealed ? .normal : FullScreenCameraHousing.windowLevel
        toolbarWindow.contentView?.isHidden = !menuBarIsRevealed
        setMenuBarLocked(!isOccluded && !menuBarIsRevealed && !pointerAtCameraHousingTop)
    }

    private func updatePointerAtCameraHousingTop(screenPoint: CGPoint? = nil) {
        guard cameraHousing != nil || pointerAtCameraHousingTop else { return }
        let atTop = isPointerAtCameraHousingTop(at: screenPoint)
        guard atTop != pointerAtCameraHousingTop else { return }
        pointerAtCameraHousingTop = atTop
        updateMenuBar()
    }

    private func setNeedsRender() {
        updateLetterbox()
        presenter.setNeedsRender()
    }

    private func updateLetterbox() {
        let letterbox = measureLetterbox()
        if controller.letterbox != letterbox {
            controller.letterbox = letterbox
        }
    }

    private func measureLetterbox() -> Letterbox? {
        guard let window, controller.imageSize.width > 0, controller.imageSize.height > 0 else { return nil }
        let styleMask = window.styleMask
        let fullScreen = styleMask.contains(.fullScreen)
        let titlebar: CGFloat
        if fullScreen {
            titlebar = 0
        } else if let cached = cachedTitlebarHeight, cached.styleMask == styleMask {
            titlebar = cached.height
        } else {
            let height = NSWindow.frameRect(forContentRect: .zero, styleMask: styleMask.subtracting(.fullSizeContentView)).height
            cachedTitlebarHeight = (styleMask, height)
            titlebar = height
        }
        let toolbar = max(0, window.frame.height - titlebar - bounds.height)
        if toolbar > 0, !fullScreen {
            windowToolbarHeight = toolbar
        }
        let area = CGRect(x: bounds.minX, y: bounds.minY - toolbar, width: bounds.width, height: bounds.height + toolbar)
        let picture = imageRect(in: area)
        return Letterbox(
            left: CGRect(x: area.minX, y: area.minY, width: max(0, picture.minX - area.minX), height: area.height),
            top: CGRect(x: area.minX, y: area.minY, width: area.width, height: max(0, picture.minY - area.minY))
        )
    }

    func imageSizeDidChange() {
        if controller.scaleMode == .actualSize {
            applyScale(.actualSize)
        } else if controller.scaleMode == .fit {
            zoom = 1
            viewportCenter = nil
        }
        clampCenter()
        setNeedsRender()
        shapeWindow()
    }

    private func shapeWindow() {
        let size = controller.imageSize
        guard let window, size.width > 0, size.height > 0, size != shapedImageSize,
            controller.scaleMode == .fit, !controller.pictureMatchesWindow, !window.styleMask.contains(.fullScreen), !inLiveResize,
            bounds.width > 0, bounds.height > 0
        else { return }
        shapedImageSize = size
        guard !keepsRememberedSize else {
            keepsRememberedSize = false
            return
        }
        resizeWindow(toPicture: CGSize(width: bounds.width, height: bounds.width * size.height / size.width), animate: true)
    }


    private var imageSize: CGSize {
        let size = controller.imageSize
        return size.width > 0 && size.height > 0 ? size : CGSize(width: 16, height: 10)
    }

    private func fitScale(in size: CGSize) -> CGFloat {
        let scale = min(size.width / imageSize.width, size.height / imageSize.height)
        let devicePixels = scale * backingScale
        return devicePixels >= 1 && devicePixels < 1.01 ? 1 / backingScale : scale
    }

    var displayScale: CGFloat {
        fitScale(in: bounds.size) * zoom
    }

    private var maximumZoom: CGFloat {
        max(4, (8 / backingScale) / max(fitScale(in: bounds.size), 0.0001))
    }

    private var actualSizeZoom: CGFloat {
        (1 / backingScale) / max(fitScale(in: bounds.size), 0.0001)
    }

    var imageRect: CGRect {
        imageMetrics(in: bounds).rect
    }

    fileprivate func imageMetrics() -> (rect: CGRect, scale: CGFloat) {
        imageMetrics(in: bounds)
    }

    private func imageRect(in area: CGRect) -> CGRect {
        imageMetrics(in: area).rect
    }

    private func imageMetrics(in area: CGRect) -> (rect: CGRect, scale: CGFloat) {
        let imgSize = imageSize
        let bScale = backingScale
        let fit = min(area.width / imgSize.width, area.height / imgSize.height)
        let devicePixels = fit * bScale
        let baseScale = devicePixels >= 1 && devicePixels < 1.01 ? 1 / bScale : fit
        let scale = baseScale * zoom
        let size = CGSize(width: imgSize.width * scale, height: imgSize.height * scale)
        var origin = CGPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2)
        if let center = viewportCenter {
            origin = CGPoint(x: area.midX - center.x * scale, y: area.midY - center.y * scale)
        }
        origin.x = (origin.x * bScale).rounded() / bScale
        origin.y = (origin.y * bScale).rounded() / bScale
        return (CGRect(origin: origin, size: size), scale)
    }

    private func clampCenter() {
        guard let center = viewportCenter else { return }
        let scale = displayScale
        guard scale > 0 else { return }
        let imgSize = imageSize
        func clamp(_ center: CGFloat, image: CGFloat, bounds: ClosedRange<CGFloat>) -> CGFloat {
            let size = image * scale
            let middle = (bounds.lowerBound + bounds.upperBound) / 2
            let origins: ClosedRange<CGFloat>
            if size > bounds.upperBound - bounds.lowerBound {
                origins = (bounds.upperBound - size)...bounds.lowerBound
            } else {
                origins = bounds.lowerBound...(bounds.upperBound - size)
            }
            let origin = min(max(middle - center * scale, origins.lowerBound), origins.upperBound)
            return (middle - origin) / scale
        }
        viewportCenter = CGPoint(
            x: clamp(center.x, image: imgSize.width, bounds: bounds.minX...bounds.maxX),
            y: clamp(center.y, image: imgSize.height, bounds: bounds.minY...bounds.maxY)
        )
    }

    private func currentCenter() -> CGPoint {
        let (rect, scale) = imageMetrics()
        guard scale > 0 else { return .zero }
        return CGPoint(x: (bounds.midX - rect.minX) / scale, y: (bounds.midY - rect.minY) / scale)
    }

    func imagePoint(for viewPoint: CGPoint) -> CGPoint {
        let (rect, scale) = imageMetrics()
        guard scale > 0 else { return .zero }
        return CGPoint(x: (viewPoint.x - rect.minX) / scale, y: (viewPoint.y - rect.minY) / scale)
    }

    func viewPoint(for imagePoint: CGPoint) -> CGPoint {
        let (rect, scale) = imageMetrics()
        return CGPoint(x: rect.minX + imagePoint.x * scale, y: rect.minY + imagePoint.y * scale)
    }

    func applyScale(_ scale: ScaleMode) {
        let previousRect = imageRect
        let previousScaleMode = controller.scaleMode
        switch scale {
        case .fit:
            zoom = 1
            viewportCenter = nil
        case .actualSize:
            let anchor = controller.pointerPosition
            zoom = max(actualSizeZoom, 0.0001)
            viewportCenter = nil
            let (rect, currentScale) = imageMetrics()
            if currentScale > 0 {
                let centered = CGPoint(x: (bounds.midX - rect.minX) / currentScale, y: (bounds.midY - rect.minY) / currentScale)
                viewportCenter = CGPoint(
                    x: imageSize.width * currentScale > bounds.width ? anchor.x : centered.x,
                    y: imageSize.height * currentScale > bounds.height ? anchor.y : centered.y
                )
                clampCenter()
            }
        case .custom:
            break
        }
        if controller.scaleMode != scale {
            controller.scaleMode = scale
        }
        if imageRect != previousRect || previousScaleMode != scale {
            setNeedsRender()
        }
    }

    private func toggleZoom(at viewPoint: CGPoint) {
        if controller.scaleMode != .fit {
            applyScale(.fit)
        } else {
            setZoom(max(actualSizeZoom, 2), keeping: imagePoint(for: viewPoint), at: viewPoint)
        }
    }

    private func setZoom(_ newZoom: CGFloat, keeping imageAnchor: CGPoint, at viewAnchor: CGPoint) {
        let previousRect = imageRect
        zoom = min(max(newZoom, Self.minimumZoom), maximumZoom)
        let scale = displayScale
        guard scale > 0 else { return }
        viewportCenter = CGPoint(
            x: imageAnchor.x + (bounds.midX - viewAnchor.x) / scale,
            y: imageAnchor.y + (bounds.midY - viewAnchor.y) / scale
        )
        clampCenter()
        let mode: ScaleMode = abs(zoom - 1) < 0.01 ? .fit : (abs(zoom - actualSizeZoom) < 0.01 ? .actualSize : .custom)
        if controller.scaleMode != mode {
            controller.scaleMode = mode
        }
        if imageRect != previousRect {
            setNeedsRender()
        }
    }

    private func keepPointerVisible() {
        guard zoom > 1.01 else { return }
        let (rect, scale) = imageMetrics()
        guard scale > 0 else { return }
        let pointer = controller.pointerPosition
        let point = CGPoint(x: rect.minX + pointer.x * scale, y: rect.minY + pointer.y * scale)
        let inset = bounds.insetBy(dx: min(80, bounds.width / 4), dy: min(80, bounds.height / 4))
        var shift = CGPoint.zero
        if point.x < inset.minX { shift.x = point.x - inset.minX } else if point.x > inset.maxX { shift.x = point.x - inset.maxX }
        if point.y < inset.minY { shift.y = point.y - inset.minY } else if point.y > inset.maxY { shift.y = point.y - inset.maxY }
        guard shift != .zero else { return }
        let current = CGPoint(x: (bounds.midX - rect.minX) / scale, y: (bounds.midY - rect.minY) / scale)
        viewportCenter = CGPoint(x: current.x + shift.x / scale, y: current.y + shift.y / scale)
        clampCenter()
        if imageRect != rect {
            setNeedsRender()
        }
    }

    private func panViewport(by delta: CGPoint) {
        guard delta != .zero else { return }
        let (rect, scale) = imageMetrics()
        guard scale > 0 else { return }
        let current = CGPoint(x: (bounds.midX - rect.minX) / scale, y: (bounds.midY - rect.minY) / scale)
        viewportCenter = CGPoint(x: current.x - delta.x / scale, y: current.y - delta.y / scale)
        clampCenter()
        if imageRect != rect {
            setNeedsRender()
        }
    }


    private var showsRemoteCursorLocally: Bool {
        guard let systemPointerLocation, !isPointerLocked, !controller.isZoomModeOn, controller.isControlling,
            window?.isKeyWindow == true
        else { return false }
        return imageRect.contains(systemPointerLocation)
    }

    var canSkipCursorPositionRedraw: Bool {
        drawsCursorLocally && showsRemoteCursorLocally && cameraHousing == nil && loupeLayer.isHidden
    }

    func drawnCursor(_ shape: CursorShape?, visible: Bool, scale: CGFloat) -> (shape: CursorShape, shownBySystem: Bool)? {
        updateRemoteCursor(shape, visible: visible, scale: scale)
        drawsCursorLocally = showsRemoteCursorLocally
        return remoteCursor.map { ($0.drawn, drawsCursorLocally) }
    }

    func loupe(for icon: CGRect?) -> LoupeSpot? {
        guard let window, let cameraHousing, !menuBarIsRevealed, let icon, bounds.intersects(icon) else {
            if !loupeLayer.isHidden {
                loupeLayer.isHidden = true
            }
            return nil
        }
        let occlusion = convert(window.convertFromScreen(cameraHousing), from: nil)
        guard imageRect.intersects(occlusion),
            let spot = ScreenObstructions.loupe(for: icon, occlusion: occlusion, in: bounds)
        else {
            if !loupeLayer.isHidden {
                loupeLayer.isHidden = true
            }
            return nil
        }
        let scale = backingScale
        func pixelAligned(_ rect: CGRect) -> CGRect {
            CGRect(
                x: (rect.minX * scale).rounded() / scale, y: (rect.minY * scale).rounded() / scale,
                width: (rect.width * scale).rounded() / scale, height: (rect.height * scale).rounded() / scale)
        }
        let aligned = LoupeSpot(source: pixelAligned(spot.source), frame: pixelAligned(spot.frame))
        guard bounds.contains(aligned.frame) else {
            if !loupeLayer.isHidden {
                loupeLayer.isHidden = true
            }
            return nil
        }
        let border = aligned.frame.insetBy(dx: -LoupeSpot.borderWidth, dy: -LoupeSpot.borderWidth)
        let targetFrame =
            metalLayer.contentsAreFlipped()
            ? border
            : CGRect(x: border.minX, y: metalLayer.bounds.height - border.maxY, width: border.width, height: border.height)
        if loupeLayer.frame != targetFrame {
            loupeLayer.frame = targetFrame
        }
        if loupeLayer.isHidden {
            loupeLayer.isHidden = false
        }
        return aligned
    }

    private static func cachedLocalCursor(style: CursorStyle, kind: StandardCursor, backingScale: CGFloat) -> CachedLocalCursor? {
        let key = LocalCursorKey(
            style: style,
            cursor: StandardCursorKey(kind),
            backingScaleBits: Double(backingScale).bitPattern
        )
        if let cached = localCursorCache[key] {
            return cached
        }
        var local: NSCursor?
        switch style {
        case .system:
            local = kind.systemCursor
        case .remote:
            break
        case .theme(let id):
            if let drawn = CursorThemeStore.shared.theme(id: id)?.image(for: kind, scale: backingScale) {
                let size = NSSize(width: CGFloat(drawn.image.width) / drawn.scale, height: CGFloat(drawn.image.height) / drawn.scale)
                local = NSCursor(image: NSImage(cgImage: drawn.image, size: size), hotSpot: drawn.hotspot)
            }
        }
        var resolved: CachedLocalCursor?
        if let local {
            let pointSize = local.image.size
            var rect = CGRect(
                origin: .zero,
                size: CGSize(width: pointSize.width * backingScale, height: pointSize.height * backingScale))
            if let image = local.image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
                resolved = CachedLocalCursor(cursor: local, image: image, pointWidth: pointSize.width, hotSpot: local.hotSpot)
            }
        }
        if localCursorCache.count >= maxLocalCursorCacheEntries {
            localCursorCache.removeAll(keepingCapacity: true)
        }
        localCursorCache[key] = resolved
        return resolved
    }

    private func cachedRemoteCursor(for shape: CursorShape, scale: CGFloat) -> NSCursor {
        if let cached = remoteCursorCache.first(where: { $0.image === shape.image && $0.scale == scale }) {
            return cached.cursor
        }
        let size = NSSize(width: CGFloat(shape.image.width) / shape.scale * scale, height: CGFloat(shape.image.height) / shape.scale * scale)
        let cursor = NSCursor(
            image: NSImage(cgImage: shape.image, size: size),
            hotSpot: NSPoint(x: shape.hotspot.x * scale, y: shape.hotspot.y * scale))
        if remoteCursorCache.count >= Self.maxRemoteCursorCacheEntries {
            remoteCursorCache.removeFirst()
        }
        remoteCursorCache.append((shape.image, scale, cursor))
        return cursor
    }

    private func updateRemoteCursor(_ shape: CursorShape?, visible: Bool, scale: CGFloat) {
        var cursorChanged = visible != remoteCursorVisible
        remoteCursorVisible = visible
        if let shape {
            let style = AppSettings.shared.cursorStyle
            let bScale = backingScale
            if let current = remoteCursor,
                shape.image === current.image, scale == current.scale, bScale == current.backingScale, style == current.style
            {
                if cursorChanged {
                    refreshCursor()
                }
                return
            }
            if style != .remote, let kind = shape.kind,
                let current = remoteCursor, let local = current.local,
                current.kind == kind, current.style == style, current.backingScale == bScale
            {
                let drawn = CursorShape(
                    image: local.image,
                    hotspot: CGPoint(x: local.hotSpot.x / scale, y: local.hotSpot.y / scale),
                    kind: kind,
                    scale: CGFloat(local.image.width) / local.pointWidth * scale)
                remoteCursor = (shape.image, kind, scale, bScale, style, local, local.cursor, drawn)
                if cursorChanged {
                    refreshCursor()
                }
                return
            }
            let local: CachedLocalCursor? =
                if style != .remote, let kind = shape.kind {
                    Self.cachedLocalCursor(style: style, kind: kind, backingScale: bScale)
                } else {
                    nil
                }
            let previousCursor = remoteCursor?.cursor
            if let local {
                let drawn = CursorShape(
                    image: local.image,
                    hotspot: CGPoint(x: local.hotSpot.x / scale, y: local.hotSpot.y / scale),
                    kind: shape.kind,
                    scale: CGFloat(local.image.width) / local.pointWidth * scale)
                remoteCursor = (shape.image, shape.kind, scale, bScale, style, local, local.cursor, drawn)
                if previousCursor !== local.cursor {
                    cursorChanged = true
                }
            } else {
                let cursor = cachedRemoteCursor(for: shape, scale: scale)
                remoteCursor = (shape.image, shape.kind, scale, bScale, style, nil, cursor, shape)
                if previousCursor !== cursor {
                    cursorChanged = true
                }
            }
        } else if remoteCursor != nil {
            remoteCursor = nil
            cursorChanged = true
        }
        if cursorChanged {
            refreshCursor()
        }
    }

    func refreshCursor(force: Bool = false) {
        guard systemPointerLocation != nil, !isPointerLocked else { return }
        refreshCursor(showsLocally: showsRemoteCursorLocally, force: force)
    }

    private func refreshCursor(showsLocally: Bool, force: Bool) {
        let target: NSCursor
        if controller.isZoomModeOn {
            target = panStart != nil ? .closedHand : .openHand
        } else if showsLocally {
            target = remoteCursorVisible ? remoteCursor?.cursor ?? .arrow : Self.hiddenCursor
        } else {
            target = .arrow
        }
        if force || appliedCursor !== target || NSCursor.current !== target {
            appliedCursor = target
            target.set()
        }
        if showsLocally != drawsCursorLocally {
            setNeedsRender()
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        systemPointerLocation = convert(event.locationInWindow, from: nil)
        refreshCursor(force: true)
    }

    override func mouseEntered(with event: NSEvent) {
        systemPointerLocation = convert(event.locationInWindow, from: nil)
        updatePointerAtCameraHousingTop(screenPoint: window?.convertPoint(toScreen: event.locationInWindow))
        refreshCursor(force: true)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isPointerLocked else { return }
        var movedPointer = false
        if let window, window.isKeyWindow, let previous = systemPointerLocation, controller.isControlling,
            clickedButtons.isEmpty, panStart == nil, !controller.isZoomModeOn
        {
            let (rect, scale) = imageMetrics()
            let activeRect = rect.insetBy(dx: -Self.pointerMargin, dy: -Self.pointerMargin)
            let location = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if !bounds.contains(location), activeRect.contains(previous) || activeRect.contains(location) {
                controller.movePointer(to: CGPoint(x: (location.x - rect.minX) / scale, y: (location.y - rect.minY) / scale))
                movedPointer = true
            }
        }
        systemPointerLocation = nil
        appliedCursor = nil
        updatePointerAtCameraHousingTop()
        if clickedButtons.isEmpty {
            controller.pointerLeftScreen()
        }
        if movedPointer || drawsCursorLocally || !loupeLayer.isHidden {
            setNeedsRender()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        pointerMoved(event)
    }

    override func mouseDragged(with event: NSEvent) {
        pointerMoved(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        pointerMoved(event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        pointerMoved(event)
    }

    private func pointerMoved(_ event: NSEvent) {
        if isPointerLocked {
            let scale = displayScale
            guard scale > 0 else { return }
            controller.movePointer(
                to: CGPoint(
                    x: controller.pointerPosition.x + event.deltaX / scale,
                    y: controller.pointerPosition.y + event.deltaY / scale
                ))
            keepPointerVisible()
            return
        }
        let windowLocation = event.locationInWindow
        let location = convert(windowLocation, from: nil)
        systemPointerLocation = location
        if cameraHousing != nil || pointerAtCameraHousingTop {
            updatePointerAtCameraHousingTop(screenPoint: window?.convertPoint(toScreen: windowLocation))
        }
        if clickedButtons == [.primary], !bounds.contains(location), let offer = controller.takeRemoteDrag() {
            controller.cancelRemoteDrag()
            clickedButtons = []
            dragOut(offer, event: event, at: location)
            return
        }
        if let panStart {
            panViewport(by: CGPoint(x: location.x - panStart.x, y: location.y - panStart.y))
            self.panStart = location
            return
        }
        let (rect, scale) = imageMetrics()
        let isZoomModeOn = controller.isZoomModeOn
        let showsLocally = !isZoomModeOn && controller.isControlling && window?.isKeyWindow == true && rect.contains(location)
        refreshCursor(showsLocally: showsLocally, force: false)
        guard !isZoomModeOn else { return }
        if !clickedButtons.isEmpty || rect.insetBy(dx: -Self.pointerMargin, dy: -Self.pointerMargin).contains(location) {
            controller.movePointer(to: CGPoint(x: (location.x - rect.minX) / scale, y: (location.y - rect.minY) / scale))
        } else {
            controller.pointerLeftScreen()
        }
    }

    override func mouseDown(with event: NSEvent) {
        buttonChanged(.primary, down: true, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        buttonChanged(.primary, down: false, event: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        buttonChanged(.secondary, down: true, event: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        buttonChanged(.secondary, down: false, event: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        buttonChanged(.middle, down: true, event: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        buttonChanged(.middle, down: false, event: event)
    }

    private func buttonChanged(_ button: PointerButtons, down: Bool, event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard down else {
            if button == .primary, panStart != nil {
                panStart = nil
                refreshCursor()
            }
            guard clickedButtons.remove(button) != nil else { return }
            controller.release(button)
            return
        }
        flushPendingScroll()
        controller.stopScrollMomentum()
        window?.makeFirstResponder(self)
        controller.syncModifiers(event.modifierFlags)
        if !event.modifierFlags.intersection(Self.chordModifiers).isEmpty { releaseChordSpoiled = true }
        if isPointerReleased, locksPointer, imageRect.contains(location) {
            isPointerReleased = false
            updatePointerLock()
        }
        if controller.isZoomModeOn, !isPointerLocked {
            guard button == .primary else { return }
            if event.clickCount == 2 {
                toggleZoom(at: location)
            } else {
                panStart = location
                refreshCursor()
            }
            return
        }
        if !isPointerLocked {
            guard !clickedButtons.isEmpty || imageRect.insetBy(dx: -Self.pointerMargin, dy: -Self.pointerMargin).contains(location)
            else { return }
            controller.movePointer(to: imagePoint(for: location))
        }
        clickedButtons.insert(button)
        controller.press(button, clickCount: event.clickCount)
    }


    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas else {
            let delta = CGPoint(x: event.scrollingDeltaX * Self.pointsPerLine, y: event.scrollingDeltaY * Self.pointsPerLine)
            if controller.isZoomModeOn {
                let location = convert(event.locationInWindow, from: nil)
                let factor = pow(2, delta.y / Self.wheelPointsPerZoomDoubling)
                setZoom(zoom * factor, keeping: imagePoint(for: location), at: location)
            } else {
                scrollRemainder = .zero
                sendScroll(delta)
            }
            return
        }
        let delta = CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
        if !event.momentumPhase.isEmpty {
            if !scrollUsesPhases, !scrollPansView {
                sendScroll(delta)
            }
            return
        }
        switch event.phase {
        case .mayBegin:
            controller.stopScrollMomentum()
        case .began:
            controller.stopScrollMomentum()
            if scrollStarted {
                endScroll(velocity: .zero, cancelled: true)
            }
            cancelPendingScrollFlush()
            scrollPendingDelta = .zero
            scrollStarted = false
            scrollUsesPhases = controller.sendsGesturesToMac
            scrollPansView = controller.isZoomModeOn
            scrollRemainder = .zero
            scrollSamples.removeAll()
            scrolled(by: delta, at: event.timestamp)
        case .changed:
            scrolled(by: delta, at: event.timestamp)
        case .ended:
            endScroll(velocity: scrollSamples.velocity(at: event.timestamp), cancelled: false)
        case .cancelled:
            endScroll(velocity: .zero, cancelled: true)
        default:
            scrollUsesPhases = false
            scrollPansView = false
            sendScroll(delta)
        }
    }

    private func cancelPendingScrollFlush() {
        scrollFlushWork?.cancel()
        scrollFlushWork = nil
    }

    private func flushPendingScroll() {
        cancelPendingScrollFlush()
        guard scrollStarted, scrollPendingDelta != .zero else { return }
        let flushed = scrollPendingDelta
        scrollPendingDelta = .zero
        let scale = displayScale
        guard scale > 0 else { return }
        scrollLastFlushTime = CACurrentMediaTime()
        controller.scroll(byPixels: CGPoint(x: flushed.x / scale, y: flushed.y / scale), phase: .changed)
    }

    private func scrolled(by delta: CGPoint, at time: TimeInterval) {
        scrollSamples.append(delta: delta, time: time)
        if scrollPansView {
            panViewport(by: delta)
        } else if scrollUsesPhases {
            let scale = displayScale
            guard scale > 0 else { return }
            let now = CACurrentMediaTime()
            if !scrollStarted {
                cancelPendingScrollFlush()
                scrollPendingDelta = .zero
                scrollLastFlushTime = now
                scrollStarted = true
                controller.scroll(byPixels: CGPoint(x: delta.x / scale, y: delta.y / scale), phase: .began)
                return
            }
            scrollPendingDelta.x += delta.x
            scrollPendingDelta.y += delta.y
            let elapsed = now - scrollLastFlushTime
            if elapsed >= Self.scrollCoalesceInterval {
                let flushed = scrollPendingDelta
                scrollPendingDelta = .zero
                scrollLastFlushTime = now
                cancelPendingScrollFlush()
                controller.scroll(byPixels: CGPoint(x: flushed.x / scale, y: flushed.y / scale), phase: .changed)
            } else if scrollFlushWork == nil {
                let delay = max(Self.scrollCoalesceInterval - elapsed, Self.scrollMinimumDeferredInterval)
                let work = DispatchWorkItem { [weak self] in
                    self?.flushPendingScroll()
                }
                scrollFlushWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        } else {
            sendScroll(delta)
        }
    }

    private func endScroll(velocity: CGPoint, cancelled: Bool) {
        cancelPendingScrollFlush()
        scrollSamples.removeAll()
        guard scrollStarted else {
            scrollPendingDelta = .zero
            return
        }
        if !cancelled, scrollPendingDelta != .zero {
            let flushed = scrollPendingDelta
            scrollPendingDelta = .zero
            let scale = displayScale
            if scale > 0 {
                controller.scroll(byPixels: CGPoint(x: flushed.x / scale, y: flushed.y / scale), phase: .changed)
            }
        } else {
            scrollPendingDelta = .zero
        }
        scrollStarted = false
        controller.scroll(byPixels: .zero, phase: cancelled ? .cancelled : .ended)
        if !cancelled {
            let scale = displayScale
            if scale > 0 {
                controller.startScrollMomentum(pixelsPerSecond: CGPoint(x: velocity.x / scale, y: velocity.y / scale))
            }
        }
    }

    private func sendScroll(_ delta: CGPoint) {
        scrollRemainder.x += delta.x
        scrollRemainder.y += delta.y
        let sendX = scrollRemainder.x.rounded(.towardZero)
        let sendY = scrollRemainder.y.rounded(.towardZero)
        guard sendX != 0 || sendY != 0 else { return }
        scrollRemainder.x -= sendX
        scrollRemainder.y -= sendY
        let scale = displayScale
        guard scale > 0 else { return }
        controller.scroll(byPixels: CGPoint(x: sendX / scale, y: sendY / scale))
    }

    override func magnify(with event: NSEvent) {
        if event.phase == .began {
            flushPendingScroll()
            magnifyGoesToMac = controller.sendsGesturesToMac && !controller.isZoomModeOn
        }
        if magnifyGoesToMac {
            guard let phase = GesturePhase(event.phase) else { return }
            controller.magnify(by: event.magnification, phase: phase)
            return
        }
        let location = convert(event.locationInWindow, from: nil)
        setZoom(zoom * (1 + event.magnification), keeping: imagePoint(for: location), at: location)
    }

    override func rotate(with event: NSEvent) {
        if event.phase == .began {
            flushPendingScroll()
            rotateGoesToMac = controller.sendsGesturesToMac && !controller.isZoomModeOn
        }
        guard rotateGoesToMac, let phase = GesturePhase(event.phase) else { return }
        controller.rotate(degrees: Double(event.rotation), phase: phase)
    }

    override func smartMagnify(with event: NSEvent) {
        guard controller.isZoomModeOn || !controller.sendsGesturesToMac else { return }
        toggleZoom(at: convert(event.locationInWindow, from: nil))
    }


    // AppKit hands the touches of a display to gesture recognizers only: __NSSendTouchEventToViews returns
    // unless the device is the Touch Bar, so the touches methods of NSResponder never see them. A recognizer
    // on the view that allows direct touches also changes which mouse emulation recognizers the view gets,
    // whether or not it is enabled
    // (AppKit 2775.20.133, macOS 27.2.1 26B131, UUID 84D3429A-075D-366D-95D1-36B2D44E8B5D,
    // __NSSendTouchEventToViews 0x18a933158..0x18a933164,
    // -[NSView _gestureRecognizersViewConfigForTouch] 0x18a93f264..0x18a93f380).
    func setTakesTouches(_ takes: Bool) {
        guard takes != (touchRecognizer.view != nil) else { return }
        if takes {
            addGestureRecognizer(touchRecognizer)
        } else {
            touchRecognizer.cancelTouches()
            removeGestureRecognizer(touchRecognizer)
        }
    }

    func setLocksPointer(_ locks: Bool) {
        if !controller.isPointerLockOn { isPointerReleased = false }
        guard locks != locksPointer else { return }
        locksPointer = locks
        updatePointerLock()
    }

    private func updatePointerLock() {
        setPointerLocked(locksPointer && !isPointerReleased && window?.isKeyWindow == true && NSApp.isActive)
    }

    private func detectsReleaseChord(_ event: NSEvent) -> Bool {
        guard event.window === window else { return false }
        let flags = event.modifierFlags.intersection(Self.chordModifiers)
        guard event.type == .flagsChanged else {
            if event.type == .keyDown, !flags.isEmpty { releaseChordSpoiled = true }
            return false
        }
        let chord = KeyShortcuts.shared.pointerRelease
        let detected = releaseChordFlags == chord && flags.isStrictSubset(of: chord) && !releaseChordSpoiled
        releaseChordFlags = flags
        if flags.isEmpty {
            releaseChordSpoiled = false
        } else if detected || !flags.isSubset(of: chord) {
            releaseChordSpoiled = true
        }
        return detected
    }

    private func setPointerLocked(_ locked: Bool) {
        guard locked != isPointerLocked, let window else { return }
        isPointerLocked = locked
        appliedCursor = nil
        controller.isPointerLocked = locked
        if locked {
            let location = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if imageRect.contains(location) {
                controller.movePointer(to: imagePoint(for: location))
            }
            warpCursor(to: CGPoint(x: bounds.midX, y: bounds.midY))
            CGAssociateMouseAndMouseCursorPosition(0)
            NSCursor.hide()
            systemPointerLocation = nil
        } else {
            CGAssociateMouseAndMouseCursorPosition(1)
            let point = viewPoint(for: controller.pointerPosition)
            if bounds.contains(point) {
                warpCursor(to: point)
            }
            NSCursor.unhide()
            if !clickedButtons.isEmpty {
                clickedButtons = []
                controller.setPressedButtons([])
            }
        }
        updatePointerAtCameraHousingTop()
        setNeedsRender()
    }

    private func warpCursor(to viewPoint: CGPoint) {
        guard let window, let primary = NSScreen.screens.first else { return }
        let point = window.convertPoint(toScreen: convert(viewPoint, to: nil))
        CGWarpMouseCursorPosition(CGPoint(x: point.x, y: primary.frame.maxY - point.y))
    }


    private func capturesKey(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil, !(window.firstResponder is NSText) else { return false }
        return event.type != .keyDown || !KeyShortcuts.shared.isAssigned(event)
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            controller.syncCapsLock(NSEvent.modifierFlags.contains(.capsLock))
        }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            composedText = ""
            composedMarkedRange = nil
            typedText = ""
            controller.releaseAllKeys()
        }
        return resigned
    }

    @objc func paste(_ sender: Any?) {
        controller.pasteFromDevice()
    }
}

extension RemoteScreenNSView: NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        replaceComposedText(in: replacementRange, with: string, marked: false)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        replaceComposedText(in: replacementRange, with: string, marked: true)
    }

    func unmarkText() {
        guard composedMarkedRange != nil else { return }
        composedMarkedRange = nil
        composedTextDidChange()
    }

    func selectedRange() -> NSRange {
        NSRange(location: composedMarkedRange.map(NSMaxRange) ?? (composedText as NSString).length, length: 0)
    }

    func markedRange() -> NSRange {
        composedMarkedRange ?? NSRange(location: NSNotFound, length: 0)
    }

    func hasMarkedText() -> Bool {
        composedMarkedRange != nil
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let range = clampedComposedRange(range)
        actualRange?.pointee = range
        return NSAttributedString(string: (composedText as NSString).substring(with: range))
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let point = viewPoint(for: controller.pointerPosition)
        let font = NSFont.preferredFont(forTextStyle: .body)
        let height = font.ascender - font.descender
        return window?.convertToScreen(convert(NSRect(x: point.x, y: point.y - height / 2, width: 0, height: height), to: nil)) ?? .zero
    }

    func characterIndex(for point: NSPoint) -> Int {
        NSNotFound
    }

    override func doCommand(by selector: Selector) {}

    func forgetTypedText() {
        typedText = ""
        guard let marked = composedMarkedRange else {
            composedText = ""
            return
        }
        composedText = (composedText as NSString).substring(with: marked)
        composedMarkedRange = NSRange(location: 0, length: marked.length)
    }

    private func replaceComposedText(in replacementRange: NSRange, with string: Any, marked: Bool) {
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        let range = clampedComposedRange(replacementRange.location == NSNotFound ? composedMarkedRange ?? selectedRange() : replacementRange)
        let length = (text as NSString).length
        composedText = (composedText as NSString).replacingCharacters(in: range, with: text)
        composedMarkedRange = marked && length > 0 ? NSRange(location: range.location, length: length) : nil
        composedTextDidChange()
    }

    private static let maxTypedTextLength = 512
    private static let retainedTypedTextLength = 256

    private func composedTextDidChange() {
        let text = composedMarkedRange.map { (composedText as NSString).replacingCharacters(in: $0, with: "") } ?? composedText
        if text != typedText {
            let kept = zip(typedText, text).prefix { $0 == $1 }.count
            let deleting = typedText.count - kept
            typedText = text
            if !controller.replaceText(deleting: deleting, with: String(text.dropFirst(kept))) {
                forgetTypedText()
                return
            }
        }
        trimTypedTextIfNeeded()
    }

    private func trimTypedTextIfNeeded() {
        guard !hasMarkedText(), typedText.count > Self.maxTypedTextLength else { return }
        let trimmed = String(typedText.suffix(Self.retainedTypedTextLength))
        typedText = trimmed
        composedText = trimmed
    }

    private func clampedComposedRange(_ range: NSRange) -> NSRange {
        let length = (composedText as NSString).length
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }
}

extension RemoteScreenNSView {
    private static let promiseQueue = OperationQueue()

    private func draggedItems(_ info: any NSDraggingInfo) -> [Any] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self, NSFilePromiseReceiver.self], options: [.urlReadingFileURLsOnly: true]) ?? []
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let items = draggedItems(sender)
        guard controller.canTransferFiles, sender.draggingSource == nil, !items.isEmpty else { return [] }
        controller.dropEntered(
            names: items.flatMap { item -> [String] in
                if let url = item as? URL {
                    return [(try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true ? url.lastPathComponent + "/" : url.lastPathComponent]
                }
                // -[NSFilePromiseReceiver initWithPasteboardPropertyList:ofType:] fills in only the file
                // types; the names arrive with the files (AppKit 2775.10.103.1, macOS 27.0.1 26A434,
                // UUID 2688AFBC-5C39-3132-BCF5-8D00D32D7615,
                // -[NSFilePromiseReceiver initWithPasteboardPropertyList:ofType:] 0x185b162c8..0x185b164d0,
                // -[NSFilePromiseReceiver receivePromisedFilesAtDestination:options:operationQueue:reader:] 0x185b169e4).
                return ((item as? NSFilePromiseReceiver)?.fileTypes ?? []).map { identifier in
                    let type = UTType(identifier)
                    let name = String(localized: "Item")
                    if type?.conforms(to: .directory) == true { return name + "/" }
                    return type?.preferredFilenameExtension.map { "\(name).\($0)" } ?? name
                }
            })
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        controller.dropMoved(to: imagePoint(for: convert(sender.draggingLocation, from: nil)))
        return controller.dropTarget == nil ? [] : .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        controller.dropExited()
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let items = draggedItems(sender)
        guard controller.dropTarget != nil, !items.isEmpty else { return false }
        let receivers = items.compactMap { $0 as? NSFilePromiseReceiver }
        let loaded = controller.drop(files: items.compactMap { $0 as? URL }, loading: receivers.reduce(0) { $0 + $1.fileTypes.count })
        guard !receivers.isEmpty else { return true }
        let folder = AppDirectory.caches.appendingPathComponent("Drops", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: Self.promiseQueue) { @Sendable url, error in
                Task { @MainActor in loaded(error == nil ? url : nil, url.lastPathComponent, error) }
            }
        }
        return true
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        controller.dropExited()
    }
}

extension RemoteScreenNSView: NSDraggingSource, NSFilePromiseProviderDelegate {
    private func dragOut(_ offer: RemoteDragOffer, event: NSEvent, at location: CGPoint) {
        let scale = displayScale
        let items = offer.items.enumerated().map { index, item in
            // -[NSFilePromiseProvider initWithFileType:delegate:] throws for a type conforming to neither
            // public.data nor public.directory (AppKit 2775.10.103.1, macOS 27.0.1 26A434,
            // UUID 2688AFBC-5C39-3132-BCF5-8D00D32D7615,
            // -[NSFilePromiseProvider initWithFileType:delegate:] 0x1859e5588..0x1859e566c).
            let extensionType = UTType(filenameExtension: (item.path as NSString).pathExtension).flatMap { type in
                type.isDeclared && (type.conforms(to: .data) || type.conforms(to: .directory)) ? type : nil
            }
            let type = item.isFolder ? .folder : extensionType ?? .data
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            provider.userInfo = item.path
            let draggingItem = NSDraggingItem(pasteboardWriter: provider)
            if let image = offer.image {
                let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                draggingItem.setDraggingFrame(
                    CGRect(origin: CGPoint(x: location.x - size.width / 2, y: location.y - size.height / 2), size: size),
                    contents: index == 0 ? NSImage(cgImage: image, size: size) : nil)
            } else {
                let offset = CGFloat(index) * 4
                draggingItem.setDraggingFrame(
                    CGRect(x: location.x - 24 + offset, y: location.y - 24 + offset, width: 48, height: 48),
                    contents: NSWorkspace.shared.icon(for: type))
            }
            return draggingItem
        }
        beginDraggingSession(with: items, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        ((provider.userInfo as? String ?? "") as NSString).lastPathComponent
    }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void
    ) {
        guard let path = provider.userInfo as? String else { return completionHandler(CocoaError(.fileNoSuchFile)) }
        let folder: URL
        do {
            folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        } catch {
            return completionHandler(error)
        }
        let progress = Progress(totalUnitCount: 0)
        progress.kind = .file
        progress.fileOperationKind = .downloading
        progress.fileURL = url
        progress.publish()
        controller.downloadFile(path, into: folder, progress: progress) { result in
            var moveError: (any Error)?
            do {
                try FileManager.default.moveItem(at: result.get(), to: url)
            } catch {
                moveError = error
            }
            try? FileManager.default.removeItem(at: folder)
            progress.unpublish()
            completionHandler(moveError)
        }
    }
}

extension RemoteScreenNSView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(paste(_:)) {
            return controller.isControlling && NSPasteboard.general.types?.isEmpty == false
        }
        return true
    }
}

private final class DirectTouchRecognizer: NSGestureRecognizer {
    private static let margin: CGFloat = 24

    private let controller: SessionController
    private var contacts: [(identity: any NSObjectProtocol, id: Int64, location: CGPoint)] = []
    private var lastID: Int64 = 0

    init(controller: SessionController) {
        self.controller = controller
        super.init(target: nil, action: nil)
        allowedTouchTypes = .direct
    }

    required init?(coder: NSCoder) {
        fatalError()
    }

    override func touchesBegan(with event: NSEvent) {
        super.touchesBegan(with: event)
        guard let screen = view as? RemoteScreenNSView else { return }
        let (rect, scale) = screen.imageMetrics()
        let activeRect = rect.insetBy(dx: -Self.margin, dy: -Self.margin)
        var began: [RemoteTouch] = []
        for touch in event.touches(matching: .began, in: screen) where !contacts.contains(where: { $0.identity.isEqual(touch.identity) }) {
            let location = touch.location(in: screen)
            guard activeRect.contains(location) else { continue }
            lastID += 1
            let imageLocation = CGPoint(x: (location.x - rect.minX) / scale, y: (location.y - rect.minY) / scale)
            contacts.append((touch.identity, lastID, imageLocation))
            began.append(RemoteTouch(id: lastID, phase: .began, location: imageLocation))
        }
        if !began.isEmpty {
            controller.stopScrollMomentum()
            screen.window?.makeFirstResponder(screen)
            controller.sendTouches(began)
        }
        if state == .possible {
            state = contacts.isEmpty ? .failed : .began
        }
    }

    override func touchesMoved(with event: NSEvent) {
        super.touchesMoved(with: event)
        let moved = tracked(event, in: .moved, as: .moved)
        guard !moved.isEmpty else { return }
        controller.sendTouches(moved)
        state = .changed
    }

    override func touchesEnded(with event: NSEvent) {
        super.touchesEnded(with: event)
        let ended = tracked(event, in: .ended, as: .ended)
        guard !ended.isEmpty else { return }
        contacts.removeAll { contact in ended.contains { $0.id == contact.id } }
        controller.sendTouches(ended)
        state = contacts.isEmpty ? .ended : .changed
    }

    override func touchesCancelled(with event: NSEvent) {
        super.touchesCancelled(with: event)
        guard !contacts.isEmpty else { return }
        cancelTouches()
        state = .cancelled
    }

    override func reset() {
        super.reset()
        cancelTouches()
    }

    func cancelTouches() {
        guard !contacts.isEmpty else { return }
        controller.sendTouches(contacts.map { RemoteTouch(id: $0.id, phase: .cancelled, location: $0.location) })
        contacts.removeAll(keepingCapacity: true)
    }

    private func tracked(_ event: NSEvent, in phase: NSTouch.Phase, as remotePhase: TouchPhase) -> [RemoteTouch] {
        guard !contacts.isEmpty, let screen = view as? RemoteScreenNSView else { return [] }
        let (rect, scale) = screen.imageMetrics()
        return event.touches(matching: phase, in: screen).compactMap { touch in
            guard let index = contacts.firstIndex(where: { $0.identity.isEqual(touch.identity) }) else { return nil }
            let location = touch.location(in: screen)
            let imageLocation = CGPoint(x: (location.x - rect.minX) / scale, y: (location.y - rect.minY) / scale)
            contacts[index].location = imageLocation
            return RemoteTouch(id: contacts[index].id, phase: remotePhase, location: imageLocation)
        }
    }
}

private final class DockHidingWindowDelegate: NSObject, NSWindowDelegate {
    nonisolated(unsafe) weak var base: (any NSWindowDelegate)?

    // Entering a .hideDock full screen space puts its menu bar in kUIModeAllHidden, and the kEventAppSystemUIModeChanged
    // timer calls -[NSWindow _updateButtonsForModeChanged] across NSApp.windows, caching temporarilyDisabled on normal
    // windows' minimize buttons via __NSDockAllowsMinimize; switching back to a desktop space restores the menu bar mode
    // without posting kEventAppSystemUIModeChanged (AppKit 2775.30.113, macOS 27.3 26C5056a, __NSDockAllowsMinimize
    // 0x18a43d9d4, -[NSWindow _updateButtonsForModeChanged] 0x18a6bd280).
    private static let updateButtonsSelector = NSSelectorFromString("_updateButtonsForModeChanged")
    private static let minimizeButtonObservers = [
        (NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification),
        (NotificationCenter.default, NSWindow.didBecomeKeyNotification),
    ].map { center, name in
        center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows
                where window.isVisible && window.isOnActiveSpace && !window.styleMask.contains(.fullScreen)
                    && window.standardWindowButton(.miniaturizeButton)?.isEnabled == false
                    && window.responds(to: updateButtonsSelector)
                {
                    _ = window.perform(updateButtonsSelector)
                }
            }
        }
    }

    init(base: (any NSWindowDelegate)?) {
        self.base = base
        _ = Self.minimizeButtonObservers
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || base?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        base
    }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions
    {
        let options = base?.window?(window, willUseFullScreenPresentationOptions: proposedOptions) ?? proposedOptions
        return options.subtracting(.autoHideDock).union(.hideDock)
    }
}

private extension GesturePhase {
    init?(_ phase: NSEvent.Phase) {
        switch phase {
        case .mayBegin: self = .mayBegin
        case .began: self = .began
        case .changed: self = .changed
        case .ended: self = .ended
        case .cancelled: self = .cancelled
        default: return nil
        }
    }
}

extension StandardCursor {
    var systemCursor: NSCursor? {
        switch self {
        case .arrow: return .arrow
        case .contextualMenu: return .contextualMenu
        case .pointingHand: return .pointingHand
        case .openHand: return .openHand
        case .closedHand: return .closedHand
        case .dragLink: return .dragLink
        case .dragCopy: return .dragCopy
        case .operationNotAllowed: return .operationNotAllowed
        case .iBeam: return .iBeam
        case .verticalIBeam: return .iBeamCursorForVerticalLayout
        case .crosshair: return .crosshair
        case .zoomIn:
            guard #available(macOS 15, *) else { return nil }
            return .zoomIn
        case .zoomOut:
            guard #available(macOS 15, *) else { return nil }
            return .zoomOut
        case .resize(let directions):
            if #available(macOS 15, *) {
                switch directions {
                case .up: return .frameResize(position: .top, directions: .outward)
                case .down: return .frameResize(position: .bottom, directions: .outward)
                case .left: return .frameResize(position: .left, directions: .outward)
                case .right: return .frameResize(position: .right, directions: .outward)
                case .upLeft: return .frameResize(position: .topLeft, directions: .outward)
                case .upRight: return .frameResize(position: .topRight, directions: .outward)
                case .downLeft: return .frameResize(position: .bottomLeft, directions: .outward)
                case .downRight: return .frameResize(position: .bottomRight, directions: .outward)
                case [.up, .down]: return .frameResize(position: .top, directions: .all)
                case [.left, .right]: return .frameResize(position: .left, directions: .all)
                case [.upLeft, .downRight]: return .frameResize(position: .topLeft, directions: .all)
                case [.upRight, .downLeft]: return .frameResize(position: .topRight, directions: .all)
                default: return nil
                }
            }
            switch directions {
            case .up: return .resizeUp
            case .down: return .resizeDown
            case .left: return .resizeLeft
            case .right: return .resizeRight
            case [.up, .down]: return .resizeUpDown
            case [.left, .right]: return .resizeLeftRight
            default: return nil
            }
        }
    }
}
#endif
