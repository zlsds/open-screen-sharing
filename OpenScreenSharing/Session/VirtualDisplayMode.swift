import CoreGraphics
import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

nonisolated struct VirtualDisplayMode: Hashable, Sendable {
    var width: Int
    var height: Int
    /// Protocol density sent to the remote host (`1` or `2` per RFB `CheckVirtualDisplay`).
    var density: Int
    /// Actual client screen native scale (e.g. `1`, `2`, `3`). Excluded from equality/hashing so
    /// identical wire modes never trigger duplicate renegotiations.
    var nativeScale: CGFloat

    var pixelWidth: Int { width * density }
    var pixelHeight: Int { height * density }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.width == rhs.width && lhs.height == rhs.height && lhs.density == rhs.density
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(width)
        hasher.combine(height)
        hasher.combine(density)
    }

    static let minimumLongSide: CGFloat = 800
    static let minimumShortSide: CGFloat = 525

    static let minimumWindowPoints = CGSize(width: minimumLongSide * 0.75, height: minimumShortSide * 0.75)

    static let resolutionScaleRange: ClosedRange<Double> = 1...2
    static let resolutionScaleStep = 0.25
    static let resolutionScales = Array(
        stride(from: resolutionScaleRange.lowerBound, through: resolutionScaleRange.upperBound, by: resolutionScaleStep))
    static let defaultResolutionScale: Double = 1

    init(width: Int, height: Int, density: Int, nativeScale: CGFloat? = nil) {
        self.width = width
        self.height = height
        self.density = density
        if let nativeScale, nativeScale.isFinite, nativeScale > 0 {
            self.nativeScale = nativeScale
        } else {
            self.nativeScale = CGFloat(max(1, density))
        }
    }

    init?(matching area: CGSize, screenScale: CGFloat, resolutionScale: CGFloat = 1) {
        guard area.width.isFinite, area.height.isFinite, area.width >= 1, area.height >= 1,
            screenScale.isFinite, screenScale > 0, resolutionScale.isFinite, resolutionScale > 0
        else { return nil }
        // RFB / macOS virtual displays only accept density 1 or 2 (`internal/rfb/messages.go:130`).
        // ScreenSharing's -[SSSessionView setDynamicSize:] requests two pixels per point (ScreenSharing 776.27,
        // macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50, -[SSSessionView setDynamicSize:]
        // 0x1cc0a3788..0x1cc0a37f0).
        // In landscape on @3x devices, preserve true native physical pixels by scaling logical points by
        // `screenScale / density` while keeping wire density at `2` and recording actual `nativeScale`.
        let density = screenScale >= 2 ? 2 : 1
        let isLandscape = area.width > area.height
        let pixelScale: CGFloat = (isLandscape && screenScale > CGFloat(density)) ? screenScale / CGFloat(density) : 1
        let points = CGSize(
            width: area.width * pixelScale * resolutionScale,
            height: area.height * pixelScale * resolutionScale
        )
        let grow = max(
            1, Self.minimumLongSide / max(points.width, points.height), Self.minimumShortSide / min(points.width, points.height))
        var rawWidth = (points.width * grow + 0.001).rounded(.down)
        var rawHeight = (points.height * grow + 0.001).rounded(.down)
        let maxPoints = CGFloat(NativeDisplayResolutionPlanner.protocolMaximumSide) / CGFloat(density)
        let rawMaxPoints = max(rawWidth, rawHeight)
        if rawMaxPoints > maxPoints {
            let shrink = maxPoints / rawMaxPoints
            rawWidth = max(1, (rawWidth * shrink).rounded(.down))
            rawHeight = max(1, (rawHeight * shrink).rounded(.down))
        }
        guard rawWidth.isFinite, rawHeight.isFinite, rawWidth >= 1, rawHeight >= 1,
            rawWidth < CGFloat(Int.max), rawHeight < CGFloat(Int.max)
        else { return nil }
        self.init(
            width: Int(rawWidth),
            height: Int(rawHeight),
            density: density,
            nativeScale: screenScale
        )
    }

    @MainActor
    static func largestSide(onScreen screen: CGSize, screenScale: CGFloat) -> Int {
        var displays = [(size: screen, scale: screenScale)]
        #if os(iOS)
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                displays.append((windowScene.screen.bounds.size, windowScene.screen.scale))
            }
        }
        // CoreSimulator iPhone Duo.simdevicetype capabilities.plist displays[1]: 2007×2853 at 3x.
        if DeviceModel.isDuo {
            displays.append((CGSize(width: 669, height: 951), 3))
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            displays.append((SmartVirtualDisplayPolicy.portraitBaseLogicalSize, max(screenScale, 2)))
        }
        #else
        for screen in NSScreen.screens {
            displays.append((screen.frame.size, screen.backingScaleFactor))
        }
        #endif
        var largest = 0
        for display in displays {
            if let mode = VirtualDisplayMode(
                matching: display.size, screenScale: display.scale, resolutionScale: resolutionScaleRange.upperBound)
            {
                largest = max(largest, mode.pixelWidth, mode.pixelHeight)
            }
            if let landscape = NativeDisplayResolutionPlanner.plan(
                NativeDisplayResolutionInput(
                    viewportSize: CGSize(
                        width: max(display.size.width, display.size.height),
                        height: min(display.size.width, display.size.height)
                    ),
                    screenSize: display.size,
                    screenScale: display.scale,
                    resolutionScale: resolutionScaleRange.upperBound
                )
            ) {
                largest = max(largest, landscape.mode.pixelWidth, landscape.mode.pixelHeight)
            }
        }
        return min(largest, NativeDisplayResolutionPlanner.protocolMaximumSide)
    }

    func aligned(toWidthMultiple multiple: Int) -> VirtualDisplayMode {
        guard multiple > 1, width > 0, density > 0 else { return self }
        var a = multiple
        var b = density
        while b != 0 {
            let remainder = a % b
            a = b
            b = remainder
        }
        let step = multiple / a
        guard step > 1 else { return self }
        var mode = self
        mode.width -= mode.width % step
        return mode
    }
}

nonisolated struct SmartVirtualDisplayPolicy: Sendable {
    /// Target unfolded iPhone portrait virtual display aspect ratio (Width / Height = 4:5).
    static let portraitWorkspaceAspectRatio: CGFloat = 0.8
    /// Target unfolded iPhone portrait physical pixel dimensions (Width × Height = 2000×2500, 5.0 MP, 4:5).
    static let portraitPhysicalSize = CGSize(width: 2000, height: 2500)
    /// Default HiDPI (2×) logical dimensions producing 2000×2500 physical pixels.
    static let portraitBaseLogicalSize = CGSize(width: 1000, height: 1250)

    /// Returns the logical target size yielding 2000×2500 physical pixels for the given display scale:
    /// `1000×1250@2` when HiDPI (`screenScale >= 2`), or `2000×2500@1` when non-HiDPI (`screenScale < 2`).
    static func portraitLogicalSize(forScreenScale screenScale: CGFloat) -> CGSize {
        screenScale >= 2 ? portraitBaseLogicalSize : portraitPhysicalSize
    }

    static func targetArea(
        for area: CGSize,
        isUnfoldedPhonePortrait: Bool,
        screenScale: CGFloat = 2
    ) -> CGSize {
        guard isUnfoldedPhonePortrait else { return area }
        return portraitLogicalSize(forScreenScale: screenScale)
    }

    static func mode(
        matching area: CGSize,
        screenScale: CGFloat,
        resolutionScale: CGFloat = 1,
        isUnfoldedPhonePortrait: Bool,
        wantsVirtualDisplay: Bool = true
    ) -> VirtualDisplayMode? {
        guard wantsVirtualDisplay else { return nil }
        guard area.width.isFinite, area.height.isFinite, area.width >= 1, area.height >= 1 else {
            return nil
        }
        let target = targetArea(
            for: area,
            isUnfoldedPhonePortrait: isUnfoldedPhonePortrait,
            screenScale: screenScale
        )
        return VirtualDisplayMode(
            matching: target,
            screenScale: screenScale,
            resolutionScale: resolutionScale
        )
    }

    static func stableArea(
        windowSize: CGSize,
        safeAreaTop: CGFloat,
        safeAreaBottom: CGFloat,
        safeAreaLeft: CGFloat,
        safeAreaRight: CGFloat,
        fillsScreen: Bool,
        isUnfoldedPhonePortrait: Bool,
        screenScale: CGFloat = 2
    ) -> CGSize? {
        guard windowSize.width.isFinite, windowSize.height.isFinite,
            windowSize.width >= 1, windowSize.height >= 1
        else { return nil }
        if isUnfoldedPhonePortrait {
            return portraitLogicalSize(forScreenScale: screenScale)
        }
        if fillsScreen {
            return windowSize
        }
        let width = max(0, windowSize.width - max(0, safeAreaLeft) - max(0, safeAreaRight))
        let height = max(0, windowSize.height - max(0, safeAreaTop) - max(0, safeAreaBottom))
        guard width >= 1, height >= 1 else { return nil }
        return CGSize(width: width, height: height)
    }
}

@MainActor
final class VirtualDisplayRequests {
    private var send: ((VirtualDisplayMode) -> Void)?
    private var widthMultiple = 1
    private var sizedByConnection = false
    private var framebufferSize: CGSize?
    private var sent: VirtualDisplayMode?
    private var awaitsAnswer = false
    private(set) var isOpening = false
    var onIdle: (() -> Void)?

    var isIdle: Bool { !awaitsAnswer && !isOpening }

    func reset(widthMultiple: Int = 1, sizedByConnection: Bool = false, sender: ((VirtualDisplayMode) -> Void)?) {
        send = sender
        self.widthMultiple = widthMultiple
        self.sizedByConnection = sizedByConnection
        framebufferSize = nil
        sent = nil
        awaitsAnswer = false
        isOpening = false
    }

    func open() {
        isOpening = true
    }

    func connectionDidOpen(offersVirtualDisplay: Bool) {
        guard isOpening else { return }
        isOpening = false
        if sizedByConnection, let sent, framebufferSize == CGSize(width: sent.pixelWidth, height: sent.pixelHeight) {
            answered()
        } else if !offersVirtualDisplay {
            awaitsAnswer = false
            sent = nil
            reportIdle()
        } else {
            reportIdle()
        }
    }

    func request(_ requested: VirtualDisplayMode) {
        let mode = requested.aligned(toWidthMultiple: widthMultiple)
        guard mode != sent, let send else { return }
        sent = mode
        awaitsAnswer = true
        send(mode)
    }

    func framebufferDidChange(width: Int, height: Int, resized: Bool) {
        let size = CGSize(width: width, height: height)
        let previous = framebufferSize
        if resized {
            framebufferSize = size
        }
        guard awaitsAnswer, let sent else { return }
        if sent.pixelWidth == width && sent.pixelHeight == height || resized && previous != nil && previous != size {
            answered()
        }
    }

    func displaysDidChange(_ displays: [RemoteDisplay], framebufferWidth: Int, framebufferHeight: Int) {
        guard awaitsAnswer, let sent, sent.pixelWidth == framebufferWidth, sent.pixelHeight == framebufferHeight,
            displays.contains(where: { $0.isVirtual && $0.width == sent.width && $0.height == sent.height })
        else { return }
        answered()
    }

    private func answered() {
        awaitsAnswer = false
        reportIdle()
    }

    private func reportIdle() {
        if isIdle { onIdle?() }
    }
}

nonisolated enum DisplaySizingSource: Equatable, Sendable {
    /// Automatic virtual display sizing (client may adjust the virtual display mode).
    case automatic
    /// User explicitly selected a physical display or All Displays; never override or mutate.
    case manualSelection
}

nonisolated struct NativeDisplayResolutionInput: Equatable, Sendable {
    var viewportSize: CGSize
    var screenSize: CGSize = .zero
    var screenScale: CGFloat
    var resolutionScale: CGFloat = 1
    var isUnfoldedPhonePortrait: Bool = false
    var isPhone: Bool = false
    var wantsVirtualDisplay: Bool = true
    var hostSupportsHiDPI: Bool = true
    var sizingSource: DisplaySizingSource = .automatic
    var widthMultiple: Int = 1
    var protocolMaximumSide: Int = NativeDisplayResolutionPlanner.protocolMaximumSide
    var preservesFullChroma: Bool = false

    init(
        viewportSize: CGSize,
        screenSize: CGSize = .zero,
        screenScale: CGFloat,
        resolutionScale: CGFloat = 1,
        isUnfoldedPhonePortrait: Bool = false,
        isPhone: Bool = false,
        wantsVirtualDisplay: Bool = true,
        hostSupportsHiDPI: Bool = true,
        sizingSource: DisplaySizingSource = .automatic,
        widthMultiple: Int = 1,
        protocolMaximumSide: Int = NativeDisplayResolutionPlanner.protocolMaximumSide,
        preservesFullChroma: Bool = false
    ) {
        self.viewportSize = viewportSize
        self.screenSize = screenSize
        self.screenScale = screenScale
        self.resolutionScale = resolutionScale
        self.isUnfoldedPhonePortrait = isUnfoldedPhonePortrait
        self.isPhone = isPhone
        self.wantsVirtualDisplay = wantsVirtualDisplay
        self.hostSupportsHiDPI = hostSupportsHiDPI
        self.sizingSource = sizingSource
        self.widthMultiple = widthMultiple
        self.protocolMaximumSide = protocolMaximumSide
        self.preservesFullChroma = preservesFullChroma
    }
}

nonisolated struct PlannedVirtualDisplayResolution: Equatable, Sendable {
    var mode: VirtualDisplayMode
    var isLandscape: Bool
    var isHiDPI: Bool
    var preservesFullChroma: Bool

    var logicalSize: CGSize { CGSize(width: mode.width, height: mode.height) }
    var pixelSize: CGSize { CGSize(width: mode.pixelWidth, height: mode.pixelHeight) }
    var density: Int { mode.density }
    var nativeScale: CGFloat { mode.nativeScale }
}

nonisolated struct ViewportFitMetrics: Equatable, Sendable {
    var fitArea: CGRect
    var imageSize: CGSize
    var fitScale: CGFloat
    var imageRect: CGRect
    var aspectError: CGFloat
    var relativeAspectError: CGFloat
    var fillRatio: CGFloat
    var horizontalLetterbox: CGFloat
    var verticalLetterbox: CGFloat
    var cropArea: CGFloat
}

/// Pure, UIKit/SwiftUI-free planner for virtual display resolution matching.
///
/// - Preserves the approved unfolded iPhone portrait `2000×2500` (`1000×1250@2` HiDPI / `2000×2500@1`) rule.
/// - In landscape on iPhone/iPad, matches actual native physical pixels using RFB-valid density (`2` for HiDPI, `1` fallback)
///   with even-pixel alignment and protocol maximum clamping (`16384`), respecting the exact aspect ratio of `viewportSize`.
/// - Never overrides manual physical display or All Displays selection.
/// - Preserves caller `preservesFullChroma` (4:4:4) intent without downgrade.
nonisolated enum NativeDisplayResolutionPlanner {
    /// Matches `rfb.VirtualDisplayLargestSide` / SkyLight `IOSurfaceGetPropertyMaximum`.
    static let protocolMaximumSide = 16384

    /// Computes aspect-fit rendering metrics matching `RemoteScreenUIView.fitScale` / `imageRect`
    /// against `fitArea`. Pass `displayScale > 0` to mirror pixel-snapped UIKit layout; leave `0`
    /// for exact geometric fill/aspect verification without sub-point rounding jitter.
    static func viewportFitMetrics(
        imageSize: CGSize,
        fitArea: CGRect,
        displayScale: CGFloat = 0
    ) -> ViewportFitMetrics? {
        guard imageSize.width.isFinite, imageSize.height.isFinite, imageSize.width > 0, imageSize.height > 0,
            fitArea.width.isFinite, fitArea.height.isFinite, fitArea.width > 0, fitArea.height > 0
        else { return nil }
        var scale = min(fitArea.width / imageSize.width, fitArea.height / imageSize.height)
        if displayScale.isFinite, displayScale > 0 {
            let devicePixels = scale * displayScale
            if devicePixels >= 1 && devicePixels < 1.01 {
                scale = 1 / displayScale
            }
        }
        let renderedSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        var origin = CGPoint(
            x: fitArea.midX - renderedSize.width / 2,
            y: renderedSize.height > fitArea.height ? fitArea.minY : fitArea.midY - renderedSize.height / 2
        )
        if displayScale.isFinite, displayScale > 0 {
            origin.x = (origin.x * displayScale).rounded() / displayScale
            origin.y = (origin.y * displayScale).rounded() / displayScale
        }
        let imageRect = CGRect(origin: origin, size: renderedSize)
        let intersection = imageRect.intersection(fitArea)
        let visibleArea = (intersection.isNull || intersection.isEmpty) ? 0 : intersection.width * intersection.height
        let totalImageArea = imageRect.width * imageRect.height
        let fitTotalArea = fitArea.width * fitArea.height
        let imageAspect = imageSize.width / imageSize.height
        let fitAspect = fitArea.width / fitArea.height
        let aspectError = abs(imageAspect - fitAspect)
        let relativeAspectError = aspectError / fitAspect
        let fillRatio = visibleArea / fitTotalArea
        let horizontalLetterbox = max(0, (fitArea.width - renderedSize.width) / 2)
        let verticalLetterbox = max(0, (fitArea.height - renderedSize.height) / 2)
        let cropArea = max(0, totalImageArea - visibleArea)
        return ViewportFitMetrics(
            fitArea: fitArea,
            imageSize: imageSize,
            fitScale: scale,
            imageRect: imageRect,
            aspectError: aspectError,
            relativeAspectError: relativeAspectError,
            fillRatio: fillRatio,
            horizontalLetterbox: horizontalLetterbox,
            verticalLetterbox: verticalLetterbox,
            cropArea: cropArea
        )
    }

    static func plan(_ input: NativeDisplayResolutionInput) -> PlannedVirtualDisplayResolution? {
        guard input.wantsVirtualDisplay, input.sizingSource == .automatic else { return nil }
        let viewport = input.viewportSize
        guard viewport.width.isFinite, viewport.height.isFinite, viewport.width >= 1, viewport.height >= 1,
            input.screenScale.isFinite, input.screenScale > 0,
            input.resolutionScale.isFinite, input.resolutionScale > 0
        else { return nil }

        let maxSide = max(1, min(input.protocolMaximumSide, protocolMaximumSide))
        let isLandscape = viewport.width > viewport.height
        // Guard against stale portrait geometry during rotation: once viewport is landscape, never apply portrait 2000×2500.
        let effectiveUnfoldedPhonePortrait = input.isUnfoldedPhonePortrait && !isLandscape
        let useHiDPI = input.hostSupportsHiDPI && input.screenScale >= 2
        let rfbDensity = useHiDPI ? 2 : 1
        let effectiveScale: CGFloat = useHiDPI ? input.screenScale : 1

        if effectiveUnfoldedPhonePortrait {
            let targetScale: CGFloat = useHiDPI ? input.screenScale : 1
            let target = SmartVirtualDisplayPolicy.portraitLogicalSize(forScreenScale: targetScale)
            guard var mode = VirtualDisplayMode(
                matching: target,
                screenScale: targetScale,
                resolutionScale: input.resolutionScale
            ) else { return nil }
            mode.nativeScale = input.screenScale
            mode = clamp(mode, maxSide: maxSide)
            mode = align(mode, widthMultiple: input.widthMultiple, ensureEvenPixels: true)
            guard mode.width >= 1, mode.height >= 1 else { return nil }
            return PlannedVirtualDisplayResolution(
                mode: mode,
                isLandscape: false,
                isHiDPI: mode.density >= 2,
                preservesFullChroma: input.preservesFullChroma
            )
        }

        if isLandscape {
            let basePoints = resolvedLandscapePoints(
                viewport: viewport,
                screenSize: input.screenSize
            )
            var rawPixelWidth = basePoints.width * effectiveScale * input.resolutionScale
            var rawPixelHeight = basePoints.height * effectiveScale * input.resolutionScale
            let rawMaxPixel = max(rawPixelWidth, rawPixelHeight)
            if rawMaxPixel > CGFloat(maxSide) {
                let shrink = CGFloat(maxSide) / rawMaxPixel
                rawPixelWidth *= shrink
                rawPixelHeight *= shrink
            }

            let densityCG = CGFloat(rfbDensity)
            var logicalWidth = rawPixelWidth / densityCG
            var logicalHeight = rawPixelHeight / densityCG
            let grow = max(
                1,
                VirtualDisplayMode.minimumLongSide / max(logicalWidth, logicalHeight),
                VirtualDisplayMode.minimumShortSide / min(logicalWidth, logicalHeight)
            )
            logicalWidth *= grow
            logicalHeight *= grow

            let grownMaxPixel = max(logicalWidth, logicalHeight) * densityCG
            if grownMaxPixel > CGFloat(maxSide) {
                let shrink = CGFloat(maxSide) / grownMaxPixel
                logicalWidth *= shrink
                logicalHeight *= shrink
            }

            let rawWidth = (logicalWidth + 0.001).rounded(.down)
            let rawHeight = (logicalHeight + 0.001).rounded(.down)
            guard rawWidth.isFinite, rawHeight.isFinite, rawWidth >= 1, rawHeight >= 1,
                rawWidth < CGFloat(Int.max), rawHeight < CGFloat(Int.max)
            else { return nil }

            var mode = VirtualDisplayMode(
                width: Int(rawWidth),
                height: Int(rawHeight),
                density: rfbDensity,
                nativeScale: input.screenScale
            )
            mode = align(mode, widthMultiple: input.widthMultiple, ensureEvenPixels: true)
            guard mode.width >= 1, mode.height >= 1 else { return nil }
            return PlannedVirtualDisplayResolution(
                mode: mode,
                isLandscape: true,
                isHiDPI: mode.density >= 2,
                preservesFullChroma: input.preservesFullChroma
            )
        }

        // Non-unfolded portrait (e.g. iPad portrait, resizable window).
        guard var mode = VirtualDisplayMode(
            matching: viewport,
            screenScale: effectiveScale,
            resolutionScale: input.resolutionScale
        ) else { return nil }
        mode.nativeScale = input.screenScale
        mode = clamp(mode, maxSide: maxSide)
        mode = align(mode, widthMultiple: input.widthMultiple, ensureEvenPixels: true)
        guard mode.width >= 1, mode.height >= 1 else { return nil }
        return PlannedVirtualDisplayResolution(
            mode: mode,
            isLandscape: false,
            isHiDPI: mode.density >= 2,
            preservesFullChroma: input.preservesFullChroma
        )
    }

    private static func resolvedLandscapePoints(
        viewport: CGSize,
        screenSize: CGSize
    ) -> CGSize {
        guard screenSize.width.isFinite, screenSize.height.isFinite,
            screenSize.width >= 1, screenSize.height >= 1
        else { return viewport }
        let screenLandscape = CGSize(
            width: max(screenSize.width, screenSize.height),
            height: min(screenSize.width, screenSize.height)
        )
        let matchesFullScreen =
            abs(viewport.width - screenLandscape.width) <= 1
            && abs(viewport.height - screenLandscape.height) <= 1
        if matchesFullScreen {
            return screenLandscape
        }
        // Always preserve the exact aspect ratio of the actual viewport (safe-area inset when
        // fillsScreen is false, or Split View bounds) so aspect-fit never adds extra letterboxing.
        return viewport
    }

    private static func clamp(_ mode: VirtualDisplayMode, maxSide: Int) -> VirtualDisplayMode {
        let currentMax = max(mode.pixelWidth, mode.pixelHeight)
        guard currentMax > maxSide, currentMax > 0, mode.density > 0 else { return mode }
        let shrink = CGFloat(maxSide) / CGFloat(currentMax)
        let width = max(1, Int((CGFloat(mode.width) * shrink).rounded(.down)))
        let height = max(1, Int((CGFloat(mode.height) * shrink).rounded(.down)))
        return VirtualDisplayMode(width: width, height: height, density: mode.density, nativeScale: mode.nativeScale)
    }

    private static func align(
        _ mode: VirtualDisplayMode,
        widthMultiple: Int,
        ensureEvenPixels: Bool
    ) -> VirtualDisplayMode {
        var result = mode
        if ensureEvenPixels && result.density == 1 {
            if result.width > 1 { result.width -= result.width % 2 }
            if result.height > 1 { result.height -= result.height % 2 }
        }
        if widthMultiple > 1 {
            result = result.aligned(toWidthMultiple: widthMultiple)
        }
        return result
    }
}

nonisolated enum VirtualDisplayRenegotiationDecision: Equatable, Sendable {
    case send(VirtualDisplayMode)
    case debounce(mode: VirtualDisplayMode, deadline: TimeInterval)
    case skip
}

/// Deterministic rotation-settle debounce and duplicate renegotiation guard.
/// Ensures rapid intermediate geometry callbacks during one rotation trigger at most one renegotiation
/// and identical dimensions are never re-sent.
nonisolated struct VirtualDisplayRenegotiationPlanner: Sendable {
    static let defaultRotationDebounceSeconds: TimeInterval = 0.25

    let debounceSeconds: TimeInterval
    private(set) var activeMode: VirtualDisplayMode?
    private(set) var pendingMode: VirtualDisplayMode?
    private(set) var pendingDeadline: TimeInterval?

    init(debounceSeconds: TimeInterval = Self.defaultRotationDebounceSeconds) {
        self.debounceSeconds = max(0, debounceSeconds)
    }

    mutating func reset(activeMode: VirtualDisplayMode? = nil) {
        self.activeMode = activeMode
        pendingMode = nil
        pendingDeadline = nil
    }

    mutating func evaluate(
        _ requested: VirtualDisplayMode?,
        at now: TimeInterval,
        immediate: Bool = false
    ) -> VirtualDisplayRenegotiationDecision {
        guard let requested else {
            pendingMode = nil
            pendingDeadline = nil
            return .skip
        }
        if requested == activeMode {
            pendingMode = nil
            pendingDeadline = nil
            return .skip
        }
        if immediate || debounceSeconds == 0 {
            activeMode = requested
            pendingMode = nil
            pendingDeadline = nil
            return .send(requested)
        }
        if pendingMode == requested, let deadline = pendingDeadline {
            if now >= deadline {
                activeMode = requested
                pendingMode = nil
                pendingDeadline = nil
                return .send(requested)
            }
            return .debounce(mode: requested, deadline: deadline)
        }
        let deadline = now + debounceSeconds
        pendingMode = requested
        pendingDeadline = deadline
        return .debounce(mode: requested, deadline: deadline)
    }

    mutating func flush(at now: TimeInterval) -> VirtualDisplayMode? {
        guard let mode = pendingMode, let deadline = pendingDeadline, now >= deadline else {
            return nil
        }
        pendingMode = nil
        pendingDeadline = nil
        guard mode != activeMode else { return nil }
        activeMode = mode
        return mode
    }
}
