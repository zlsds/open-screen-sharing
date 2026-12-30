import CoreGraphics
import Foundation

nonisolated struct DiagnosticEdgeInsets: Equatable, Sendable {
    var top: CGFloat = 0
    var leading: CGFloat = 0
    var bottom: CGFloat = 0
    var trailing: CGFloat = 0

    static let zero = DiagnosticEdgeInsets()
}

nonisolated struct DiagnosticUnitPoint: Equatable, Sendable {
    var x: CGFloat
    var y: CGFloat

    static let topLeading = DiagnosticUnitPoint(x: 0, y: 0)
    static let topTrailing = DiagnosticUnitPoint(x: 1, y: 0)
    static let bottomLeading = DiagnosticUnitPoint(x: 0, y: 1)
    static let bottomTrailing = DiagnosticUnitPoint(x: 1, y: 1)
    static let leading = DiagnosticUnitPoint(x: 0, y: 0.5)
    static let trailing = DiagnosticUnitPoint(x: 1, y: 0.5)
    static let top = DiagnosticUnitPoint(x: 0.5, y: 0)
    static let bottom = DiagnosticUnitPoint(x: 0.5, y: 1)
    static let center = DiagnosticUnitPoint(x: 0.5, y: 0.5)
}

nonisolated enum DiagnosticMetricGroup: String, CaseIterable, Identifiable, Sendable {
    case connection
    case video
    case latency
    case audioInput

    var id: String { rawValue }
}

nonisolated struct DiagnosticPanelPlacementInput: Equatable, Sendable {
    var containerSize: CGSize
    var safeAreaInsets: DiagnosticEdgeInsets = .zero
    var panelSize: CGSize
    var isPortrait: Bool
    var isRemoteMac: Bool = true
    var remoteMenuBarHeight: CGFloat = DiagnosticPanelLayout.defaultRemoteMenuBarReserve
    var topRightCornerRadius: CGFloat = 0
    var bottomRightCornerRadius: CGFloat = 0
    var occlusions: [CGRect] = []
    var toolbarHandleFrame: CGRect? = nil
    var toolbarBarFrame: CGRect? = nil
    var bottomInset: CGFloat = 0
    var margin: CGFloat = 12
    var avoidanceGap: CGFloat = 8
}

nonisolated struct DiagnosticPanelPlacementResult: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case topRightLandscape
        case bottomPortrait
    }

    let mode: Mode
    let frame: CGRect
    let maxWidth: CGFloat
    let maxHeight: CGFloat
    let anchorUnitPoint: DiagnosticUnitPoint
    let avoidsRemoteMenuBar: Bool
    let avoidsToolbar: Bool
    let avoidsOcclusions: Bool
    let fitsSafeArea: Bool
}

nonisolated enum DiagnosticPanelLayout {
    static let defaultPanelWidthLandscape: CGFloat = 300
    static let defaultPanelWidthCompact: CGFloat = 284
    static let defaultPopoverMaxHeight: CGFloat = 640
    static let defaultPopoverCompactHeight: CGFloat = 320
    static let minimumPanelWidth: CGFloat = 200
    static let minimumPanelHeight: CGFloat = 120
    static let defaultRemoteMenuBarReserve: CGFloat = 28

    /// Legal top-left coordinates for a fixed-size floating card. Positions are
    /// normalized against this travel rectangle so resizing never stores off-screen points.
    static func dragTravel(input: DiagnosticPanelPlacementInput, panelSize: CGSize) -> CGRect {
        let margin = max(0, input.margin)
        let left = max(0, input.safeAreaInsets.leading + margin)
        let top = max(input.safeAreaInsets.top + margin, input.isRemoteMac ? input.remoteMenuBarHeight + input.avoidanceGap : 0)
        let right = input.containerSize.width - input.safeAreaInsets.trailing - margin - panelSize.width
        let bottom = input.containerSize.height - input.safeAreaInsets.bottom - margin - input.bottomInset - panelSize.height
        return CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }

    static func dragOrigin(_ preference: DiagnosticUnitPoint, travel: CGRect) -> CGPoint {
        CGPoint(x: travel.minX + min(max(preference.x, 0), 1) * travel.width,
                y: travel.minY + min(max(preference.y, 0), 1) * travel.height)
    }

    static func dragPreference(_ origin: CGPoint, travel: CGRect) -> DiagnosticUnitPoint {
        DiagnosticUnitPoint(x: travel.width > 0 ? min(max((origin.x - travel.minX) / travel.width, 0), 1) : 0,
                            y: travel.height > 0 ? min(max((origin.y - travel.minY) / travel.height, 0), 1) : 0)
    }

    /// Keep toolbar and hardware occlusions operable without changing card size.
    static func dragFrame(origin: CGPoint, input: DiagnosticPanelPlacementInput, defaultFrame: CGRect) -> CGRect {
        let travel = dragTravel(input: input, panelSize: defaultFrame.size)
        let desired = dragOrigin(dragPreference(origin, travel: travel), travel: travel)
        let gap = max(0, input.avoidanceGap)
        let obstacles = (input.occlusions + [input.toolbarHandleFrame, input.toolbarBarFrame].compactMap { $0 })
            .filter { isValid($0) && $0.width > 0 && $0.height > 0 }
            .map { $0.insetBy(dx: -gap, dy: -gap) }
        var xs = [desired.x, travel.minX, travel.maxX]
        var ys = [desired.y, travel.minY, travel.maxY]
        for obstacle in obstacles {
            xs += [obstacle.minX - defaultFrame.width - 0.5, obstacle.maxX + 0.5]
            ys += [obstacle.minY - defaultFrame.height - 0.5, obstacle.maxY + 0.5]
        }
        let candidates = xs.flatMap { x in ys.map { y in
            CGRect(origin: dragOrigin(dragPreference(CGPoint(x: x, y: y), travel: travel), travel: travel), size: defaultFrame.size)
        } }.filter { candidate in obstacles.allSatisfy { !$0.intersects(candidate) } }
        return candidates.min { lhs, rhs in
            hypot(lhs.minX - desired.x, lhs.minY - desired.y) < hypot(rhs.minX - desired.x, rhs.minY - desired.y)
        } ?? defaultFrame
    }

    /// The compact readout is fixed-size; its saved point is relative to its own
    /// travel range, independent of the expanded card and current display dimensions.
    static func compactHUDFrame(input: DiagnosticPanelPlacementInput, panelSize: CGSize,
                                preference: DiagnosticUnitPoint?, translation: CGSize = .zero) -> CGRect {
        let travel = dragTravel(input: input, panelSize: panelSize)
        let preferred = dragOrigin(preference ?? .topTrailing, travel: travel)
        let defaultFrame = CGRect(origin: dragOrigin(.topTrailing, travel: travel), size: panelSize)
        let current = dragFrame(origin: preferred, input: input, defaultFrame: defaultFrame)
        guard translation != .zero else { return current }
        return dragFrame(origin: CGPoint(x: current.minX + translation.width, y: current.minY + translation.height),
                         input: input, defaultFrame: current)
    }

    /// Persists a normalized compact HUD coordinate without clobbering an axis whose
    /// temporary travel range collapsed to zero (e.g. narrow Split View or short keyboard).
    static func savedCompactHUDPreference(
        origin: CGPoint,
        travel: CGRect,
        existing: DiagnosticUnitPoint?
    ) -> DiagnosticUnitPoint {
        let fallback = existing ?? .topTrailing
        let computed = dragPreference(origin, travel: travel)
        return DiagnosticUnitPoint(
            x: travel.width > 0 ? computed.x : min(max(fallback.x, 0), 1),
            y: travel.height > 0 ? computed.y : min(max(fallback.y, 0), 1)
        )
    }

    /// Anchor the default expanded card to the same screen edge as the compact readout.
    /// On the right it grows leftward, on the bottom upward, and stays clear of obstacles.
    static func expandedHUDFrame(input: DiagnosticPanelPlacementInput, compactFrame: CGRect,
                                 defaultFrame: CGRect) -> CGRect {
        let x = compactFrame.midX >= input.containerSize.width / 2
            ? compactFrame.maxX - defaultFrame.width : compactFrame.minX
        let y = compactFrame.midY >= input.containerSize.height / 2
            ? compactFrame.maxY - defaultFrame.height : compactFrame.minY
        return dragFrame(origin: CGPoint(x: x, y: y), input: input, defaultFrame: defaultFrame)
    }

    /// Computes a safe, unobstructed placement rect for the expanded diagnostic panel.
    /// - Landscape (iPad & iPhone landscape): top-right inside safe area, avoiding the remote macOS
    ///   menu bar, Dynamic Island/camera occlusions, rounded screen corners, and the right-edge toolbar.
    /// - Portrait: bottom-adapted placement above the dock/safe-area bottom inset.
    static func resolve(_ input: DiagnosticPanelPlacementInput) -> DiagnosticPanelPlacementResult {
        let width = sanitize(input.containerSize.width)
        let height = sanitize(input.containerSize.height)
        let margin = max(0, sanitize(input.margin))
        let gap = max(0, sanitize(input.avoidanceGap))

        let safeTopBase = max(sanitize(input.safeAreaInsets.top), 0)
        let safeLeadingBase = max(sanitize(input.safeAreaInsets.leading), 0)
        let safeBottomBase = max(sanitize(input.safeAreaInsets.bottom), 0)
        let safeTrailingBase = max(sanitize(input.safeAreaInsets.trailing), 0)

        let minXBound = min(safeLeadingBase + margin, max(0, width / 2))
        let maxYBound = max(min(height - safeBottomBase - margin - max(0, sanitize(input.bottomInset)), height), 0)
        let remoteReserve = input.isRemoteMac ? max(0, sanitize(input.remoteMenuBarHeight)) : 0
        let toolbarRects = [input.toolbarHandleFrame, input.toolbarBarFrame]
            .compactMap { $0 }
            .filter { isValid($0) && $0.width > 0 && $0.height > 0 }

        if input.isPortrait {
            return resolvePortrait(
                containerSize: CGSize(width: width, height: height),
                input: input,
                margin: margin,
                gap: gap,
                safeTopBase: safeTopBase,
                safeBottomBase: safeBottomBase,
                safeTrailingBase: safeTrailingBase,
                minXBound: minXBound,
                maxYBound: maxYBound,
                toolbarRects: toolbarRects
            )
        }

        let topCornerInset = cornerHorizontalInset(
            radius: sanitize(input.topRightCornerRadius),
            verticalOffset: max(safeTopBase + margin, remoteReserve + gap),
            baseMargin: safeTrailingBase + margin
        )
        let safeRightBound = max(minXBound, width - max(safeTrailingBase + margin, topCornerInset))
        let safeTopBound = max(safeTopBase + margin, input.isRemoteMac ? (remoteReserve + gap) : (safeTopBase + margin))
        let clampedTopBound = min(safeTopBound, max(safeTopBase, height - minimumPanelHeight))

        let availW = max(0, safeRightBound - minXBound)
        let availH = max(0, maxYBound - clampedTopBound)
        let desiredW = sanitize(input.panelSize.width) > 0 ? sanitize(input.panelSize.width) : defaultPanelWidthLandscape
        let desiredH = sanitize(input.panelSize.height) > 0 ? sanitize(input.panelSize.height) : 260

        var panelW = min(desiredW, max(availW, 0))
        var panelH = min(desiredH, max(availH, 0))
        var originX = safeRightBound - panelW
        var originY = clampedTopBound

        // Avoid camera/Dynamic Island occlusions overlapping the top-right candidate frame.
        let validOcclusions = input.occlusions.filter { isValid($0) && $0.width > 0 && $0.height > 0 }
        for _ in 0..<2 {
            var candidate = CGRect(x: originX, y: originY, width: panelW, height: panelH)
            for occ in validOcclusions {
                let padded = occ.insetBy(dx: -gap, dy: -gap)
                guard candidate.intersects(padded) else { continue }
                let shiftedLeftX = padded.minX - panelW
                let shiftedDownY = padded.maxY

                let canShiftLeft = shiftedLeftX >= minXBound
                let canShiftDown = shiftedDownY + min(panelH, minimumPanelHeight) <= maxYBound
                // Prefer shifting left for right-edge islands; push down for top-edge notches.
                let isRightEdgeOcclusion = occ.maxX >= width - max(safeTrailingBase + margin + 40, 80)
                if isRightEdgeOcclusion && canShiftLeft {
                    originX = shiftedLeftX
                } else if !isRightEdgeOcclusion && canShiftDown {
                    originY = shiftedDownY
                    let remH = max(0, maxYBound - originY)
                    if panelH > remH { panelH = remH }
                } else if canShiftLeft {
                    originX = shiftedLeftX
                } else if canShiftDown {
                    originY = shiftedDownY
                    let remH = max(0, maxYBound - originY)
                    if panelH > remH { panelH = remH }
                } else {
                    // Constrain width/height into the larger remaining pocket.
                    let widthLeft = max(0, padded.minX - minXBound)
                    let heightBelow = max(0, maxYBound - padded.maxY)
                    if widthLeft >= minimumPanelWidth && widthLeft >= heightBelow {
                        panelW = min(panelW, widthLeft)
                        originX = padded.minX - panelW
                    } else if heightBelow > 0 {
                        originY = padded.maxY
                        panelH = min(panelH, heightBelow)
                    }
                }
                candidate = CGRect(x: originX, y: originY, width: panelW, height: panelH)
            }

            // Re-evaluate rounded corner horizontal inset at the chosen Y if we moved.
            let updatedCornerInset = cornerHorizontalInset(
                radius: sanitize(input.topRightCornerRadius),
                verticalOffset: originY,
                baseMargin: safeTrailingBase + margin
            )
            let updatedRightBound = max(minXBound, width - max(safeTrailingBase + margin, updatedCornerInset))
            if originX + panelW > updatedRightBound {
                originX = max(minXBound, updatedRightBound - panelW)
            }

            // Avoid right-side floating toolbar (handle pill and expanded rail).
            let rightHalfToolbars = toolbarRects.filter { $0.maxX >= width * 0.5 }
            if !rightHalfToolbars.isEmpty {
                var union = rightHalfToolbars[0]
                for rect in rightHalfToolbars.dropFirst() {
                    union = union.union(rect)
                }
                let paddedToolbar = union.insetBy(dx: -gap, dy: -gap)
                if candidate.intersects(paddedToolbar) {
                    let leftWidth = max(0, paddedToolbar.minX - minXBound)
                    let belowHeight = max(0, maxYBound - paddedToolbar.maxY)
                    if leftWidth >= min(panelW, minimumPanelWidth) {
                        panelW = min(panelW, leftWidth)
                        originX = paddedToolbar.minX - panelW
                    } else if belowHeight >= min(panelH, minimumPanelHeight) {
                        originY = paddedToolbar.maxY
                        panelH = min(panelH, belowHeight)
                    } else if leftWidth > 0 {
                        panelW = leftWidth
                        originX = paddedToolbar.minX - panelW
                    } else if belowHeight > 0 {
                        originY = paddedToolbar.maxY
                        panelH = belowHeight
                    }
                }
            }
        }

        // Final safe bounds clamp.
        let finalMaxWidth = max(0, safeRightBound - minXBound)
        let finalMaxHeight = max(0, maxYBound - originY)
        panelW = min(panelW, finalMaxWidth)
        panelH = min(panelH, finalMaxHeight)
        originX = min(max(originX, minXBound), max(minXBound, safeRightBound - panelW))
        originY = min(max(originY, safeTopBound), max(safeTopBound, maxYBound - panelH))

        let finalFrame = CGRect(x: originX, y: originY, width: panelW, height: panelH)
        let avoidsMenuBar = !input.isRemoteMac || finalFrame.minY >= remoteReserve - 0.5
        let avoidsToolbar = toolbarRects.allSatisfy { !$0.intersects(finalFrame) }
        let avoidsOcclusions = validOcclusions.allSatisfy { !$0.intersects(finalFrame) }
        let fitsSafeArea = finalFrame.minX >= minXBound - 0.5
            && finalFrame.maxX <= safeRightBound + 0.5
            && finalFrame.minY >= safeTopBase - 0.5
            && finalFrame.maxY <= height - safeBottomBase + 0.5

        return DiagnosticPanelPlacementResult(
            mode: .topRightLandscape,
            frame: finalFrame,
            maxWidth: finalMaxWidth,
            maxHeight: finalMaxHeight,
            anchorUnitPoint: .topTrailing,
            avoidsRemoteMenuBar: avoidsMenuBar,
            avoidsToolbar: avoidsToolbar,
            avoidsOcclusions: avoidsOcclusions,
            fitsSafeArea: fitsSafeArea
        )
    }

    private static func resolvePortrait(
        containerSize: CGSize,
        input: DiagnosticPanelPlacementInput,
        margin: CGFloat,
        gap: CGFloat,
        safeTopBase: CGFloat,
        safeBottomBase: CGFloat,
        safeTrailingBase: CGFloat,
        minXBound: CGFloat,
        maxYBound: CGFloat,
        toolbarRects: [CGRect]
    ) -> DiagnosticPanelPlacementResult {
        let width = containerSize.width
        let height = containerSize.height
        let bottomCornerInset = cornerHorizontalInset(
            radius: sanitize(input.bottomRightCornerRadius),
            verticalOffset: max(safeBottomBase + margin + max(0, sanitize(input.bottomInset)), margin),
            baseMargin: safeTrailingBase + margin
        )
        let safeRightBound = max(minXBound, width - max(safeTrailingBase + margin, bottomCornerInset))
        let safeTopBound = safeTopBase + margin

        let maxW = max(0, safeRightBound - minXBound)
        let maxH = max(0, maxYBound - safeTopBound)
        let desiredW = sanitize(input.panelSize.width) > 0 ? sanitize(input.panelSize.width) : defaultPanelWidthCompact
        let desiredH = sanitize(input.panelSize.height) > 0 ? sanitize(input.panelSize.height) : 260

        let panelW = min(desiredW, maxW)
        let panelH = min(desiredH, maxH)
        let originX = max(minXBound, safeRightBound - panelW)
        let originY = max(safeTopBound, maxYBound - panelH)
        let finalFrame = CGRect(x: originX, y: originY, width: panelW, height: panelH)

        let validOcclusions = input.occlusions.filter { isValid($0) && $0.width > 0 && $0.height > 0 }
        let avoidsMenuBar = !input.isRemoteMac || finalFrame.minY >= sanitize(input.remoteMenuBarHeight) - 0.5
        let avoidsToolbar = toolbarRects.allSatisfy { !$0.intersects(finalFrame) }
        let avoidsOcclusions = validOcclusions.allSatisfy { !$0.intersects(finalFrame) }
        let fitsSafeArea = finalFrame.minX >= minXBound - 0.5
            && finalFrame.maxX <= safeRightBound + 0.5
            && finalFrame.minY >= safeTopBase - 0.5
            && finalFrame.maxY <= height - safeBottomBase + 0.5

        return DiagnosticPanelPlacementResult(
            mode: .bottomPortrait,
            frame: finalFrame,
            maxWidth: maxW,
            maxHeight: maxH,
            anchorUnitPoint: .bottomTrailing,
            avoidsRemoteMenuBar: avoidsMenuBar,
            avoidsToolbar: avoidsToolbar,
            avoidsOcclusions: avoidsOcclusions,
            fitsSafeArea: fitsSafeArea
        )
    }

    private static func cornerHorizontalInset(radius: CGFloat, verticalOffset: CGFloat, baseMargin: CGFloat) -> CGFloat {
        guard radius > 0, verticalOffset < radius else { return baseMargin }
        let dy = radius - verticalOffset
        let chord = radius - max(0, (radius * radius - dy * dy)).squareRoot()
        return max(baseMargin, chord + 4)
    }

    private static func sanitize(_ value: CGFloat) -> CGFloat {
        value.isFinite ? value : 0
    }

    private static func isValid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
    }
}
