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
    var density: Int

    var pixelWidth: Int { width * density }
    var pixelHeight: Int { height * density }

    static let minimumLongSide: CGFloat = 800
    static let minimumShortSide: CGFloat = 525

    static let minimumWindowPoints = CGSize(width: minimumLongSide * 0.75, height: minimumShortSide * 0.75)

    static let resolutionScaleRange: ClosedRange<Double> = 1...2
    static let resolutionScaleStep = 0.25
    static let resolutionScales = Array(
        stride(from: resolutionScaleRange.lowerBound, through: resolutionScaleRange.upperBound, by: resolutionScaleStep))
    static let defaultResolutionScale: Double = 1

    init(width: Int, height: Int, density: Int) {
        self.width = width
        self.height = height
        self.density = density
    }

    init?(matching area: CGSize, screenScale: CGFloat, resolutionScale: CGFloat = 1) {
        guard area.width.isFinite, area.height.isFinite, area.width >= 1, area.height >= 1,
            screenScale.isFinite, resolutionScale.isFinite, resolutionScale > 0
        else { return nil }
        // ScreenSharing's -[SSSessionView setDynamicSize:] requests two pixels per point (ScreenSharing 776.27,
        // macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50, -[SSSessionView setDynamicSize:]
        // 0x1cc0a3788..0x1cc0a37f0).
        let density = screenScale >= 2 ? 2 : 1
        let points = CGSize(width: area.width * resolutionScale, height: area.height * resolutionScale)
        let grow = max(
            1, Self.minimumLongSide / max(points.width, points.height), Self.minimumShortSide / min(points.width, points.height))
        let rawWidth = (points.width * grow + 0.001).rounded(.down)
        let rawHeight = (points.height * grow + 0.001).rounded(.down)
        guard rawWidth.isFinite, rawHeight.isFinite, rawWidth >= 1, rawHeight >= 1,
            rawWidth < CGFloat(Int.max), rawHeight < CGFloat(Int.max)
        else { return nil }
        self.init(
            width: Int(rawWidth),
            height: Int(rawHeight),
            density: density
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
        }
        return largest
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
