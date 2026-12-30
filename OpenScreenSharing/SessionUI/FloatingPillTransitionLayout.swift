import CoreGraphics
import Foundation

nonisolated enum FloatingPillEdge: String, Codable, Equatable, Sendable {
    case left
    case right
    case top
    case bottom
}

nonisolated enum FloatingPillExpandDirection: String, Equatable, Sendable {
    case left
    case right
    case up
    case down

    var isHorizontal: Bool {
        self == .left || self == .right
    }

    /// Whether expanded rail segments ordered outward from the anchored handle
    /// must be laid out in reverse SwiftUI stack order (`.left` = right-to-left, `.up` = bottom-to-top).
    var expandsInReverseStackOrder: Bool {
        self == .left || self == .up
    }

    var transitionAnchor: DiagnosticUnitPoint {
        switch self {
        case .right: .leading
        case .left: .trailing
        case .down: .top
        case .up: .bottom
        }
    }
}

nonisolated enum FloatingPillTransitionMode: Equatable, Sendable {
    case anchoredScaleAndFade(anchor: DiagnosticUnitPoint, scale: CGFloat)
    case reduceMotionCrossfade
}

nonisolated struct FloatingPillLayoutInput: Equatable, Sendable {
    var containerSize: CGSize
    var safeAreaInsets: DiagnosticEdgeInsets = .zero
    var edge: FloatingPillEdge
    var normalizedLocation: Double
    var pillSize: CGSize
    var expandedLength: CGFloat
    var expandedCrossSize: CGFloat? = nil
    var margin: CGFloat = 8
    var gap: CGFloat = 8
    var reduceMotion: Bool = false
    var preferredDirection: FloatingPillExpandDirection? = nil
}

nonisolated struct FloatingPillStateGeometry: Equatable, Sendable {
    let pillFrame: CGRect
    let expandedFrame: CGRect
    let anchorPoint: CGPoint
    let anchorUnitPoint: DiagnosticUnitPoint
    let edge: FloatingPillEdge
    let direction: FloatingPillExpandDirection
    let transition: FloatingPillTransitionMode
    let remainsWithinSafeArea: Bool
    let coversCenterScreen: Bool
    /// Distance between the collapsed pill's anchor coordinate and the expanded bar's anchored edge midpoint.
    let anchorDelta: CGFloat
}

nonisolated struct FloatingRailLayoutInput: Equatable, Sendable {
    var containerSize: CGSize
    var safeAreaInsets: DiagnosticEdgeInsets = .zero
    var edge: FloatingPillEdge
    var normalizedLocation: Double
    var itemSize: CGFloat = 44
    var isAccessibilitySize: Bool = false
    var itemCount: Int
    var maximumSlots: Int = 8
    var margin: CGFloat = 8
    var gap: CGFloat = 8
    var capsulePadding: CGFloat = 4
    var includesDisconnect: Bool = true
    var alwaysShowsMore: Bool = true
    var reduceMotion: Bool = false
    var preferredDirection: FloatingPillExpandDirection? = nil
    var occlusions: [CGRect] = []
    var clearance: CGFloat = 4
}

nonisolated struct FloatingRailResolvedLayout: Equatable, Sendable {
    let geometry: FloatingPillStateGeometry
    let direction: FloatingPillExpandDirection
    let pillFrame: CGRect
    let expandedFrame: CGRect
    let itemSize: CGFloat
    let availableLength: CGFloat
    let slots: Int
    let visibleCount: Int
    let overflowCount: Int
    let showsMore: Bool
    let requiredTotalLength: CGFloat
    let fitsWithinExpandedFrame: Bool
    let anchorUnitPoint: DiagnosticUnitPoint
    let transition: FloatingPillTransitionMode
    let remainsWithinSafeArea: Bool
    let coversCenterScreen: Bool
    let anchorDelta: CGFloat
}

/// Pure anchor and collapse/expand transition geometry for floating toolbars & diagnostic pills.
/// Ensures the expanded rail/panel collapses straight back into the pill's actual current anchor
/// without jumping across the screen or obscuring the center remote desktop region.
nonisolated enum FloatingPillTransitionLayout {
    static let defaultCollapsedScale: CGFloat = 0.88
    static let minimumAccessibilityItemSize: CGFloat = 56

    static func resolvedItemSize(baseItemSize: CGFloat, isAccessibilitySize: Bool) -> CGFloat {
        let base = max(0, sanitize(baseItemSize))
        guard isAccessibilitySize else { return base }
        return max(base, minimumAccessibilityItemSize)
    }

    static func requiredRailLength(
        visibleItems: Int,
        itemSize: CGFloat,
        gap: CGFloat,
        capsulePadding: CGFloat,
        includesDisconnect: Bool = true,
        showsMore: Bool = true
    ) -> CGFloat {
        let count = max(0, visibleItems)
        let size = max(0, sanitize(itemSize))
        let spacing = max(0, sanitize(gap))
        let padding = max(0, sanitize(capsulePadding))
        var segments: [CGFloat] = []
        if includesDisconnect {
            segments.append(size)
        }
        if count > 0 {
            segments.append(2 * padding + CGFloat(count) * size)
        }
        if showsMore {
            segments.append(size)
        }
        guard !segments.isEmpty else { return 0 }
        return segments.reduce(0, +) + CGFloat(segments.count - 1) * spacing
    }

    /// Single source of truth for floating rail direction, safe-area-clamped `expandedFrame`,
    /// slot budget, overflow count, and anchored collapse/expand transition geometry.
    static func resolveRail(_ input: FloatingRailLayoutInput) -> FloatingRailResolvedLayout {
        let width = sanitize(input.containerSize.width)
        let height = sanitize(input.containerSize.height)
        let margin = max(0, sanitize(input.margin))
        let gap = max(0, sanitize(input.gap))
        let capsulePadding = max(0, sanitize(input.capsulePadding))
        let clearance = max(0, sanitize(input.clearance))
        let itemCount = max(0, input.itemCount)
        let maxSlots = max(0, input.maximumSlots)
        let itemSize = resolvedItemSize(
            baseItemSize: input.itemSize,
            isAccessibilitySize: input.isAccessibilitySize
        )

        let safeLeft = max(0, sanitize(input.safeAreaInsets.leading)) + margin
        let safeRight = max(safeLeft, width - max(0, sanitize(input.safeAreaInsets.trailing)) - margin)
        let safeTop = max(0, sanitize(input.safeAreaInsets.top)) + margin
        let safeBottom = max(safeTop, height - max(0, sanitize(input.safeAreaInsets.bottom)) - margin)

        let pillW = min(itemSize, max(0, safeRight - safeLeft))
        let pillH = min(itemSize, max(0, safeBottom - safeTop))
        let effectiveItemSize = min(pillW, pillH)
        let t = CGFloat(min(max(input.normalizedLocation.isFinite ? input.normalizedLocation : 0.2, 0), 1))

        let pillOrigin: CGPoint
        switch input.edge {
        case .left:
            let yRange = max(0, (safeBottom - pillH) - safeTop)
            pillOrigin = CGPoint(x: safeLeft, y: safeTop + t * yRange)
        case .right:
            let yRange = max(0, (safeBottom - pillH) - safeTop)
            pillOrigin = CGPoint(x: safeRight - pillW, y: safeTop + t * yRange)
        case .top:
            let xRange = max(0, (safeRight - pillW) - safeLeft)
            pillOrigin = CGPoint(x: safeLeft + t * xRange, y: safeTop)
        case .bottom:
            let xRange = max(0, (safeRight - pillW) - safeLeft)
            pillOrigin = CGPoint(x: safeLeft + t * xRange, y: safeBottom - pillH)
        }
        let pillFrame = CGRect(origin: pillOrigin, size: CGSize(width: pillW, height: pillH))

        func availableLength(for dir: FloatingPillExpandDirection) -> CGFloat {
            switch dir {
            case .right:
                let start = min(safeRight, pillFrame.maxX + gap)
                var limit = safeRight
                for occ in input.occlusions
                where occ.maxY + clearance - 0.01 > pillFrame.minY && occ.minY - clearance + 0.01 < pillFrame.maxY
                    && occ.maxX > pillFrame.midX
                {
                    limit = min(limit, occ.minX - clearance)
                }
                return max(0, limit - start)
            case .left:
                let start = max(safeLeft, pillFrame.minX - gap)
                var limit = safeLeft
                for occ in input.occlusions
                where occ.maxY + clearance - 0.01 > pillFrame.minY && occ.minY - clearance + 0.01 < pillFrame.maxY
                    && occ.minX < pillFrame.midX
                {
                    limit = max(limit, occ.maxX + clearance)
                }
                return max(0, start - limit)
            case .down:
                let start = min(safeBottom, pillFrame.maxY + gap)
                var limit = safeBottom
                for occ in input.occlusions
                where occ.maxX + clearance - 0.01 > pillFrame.minX && occ.minX - clearance + 0.01 < pillFrame.maxX
                    && occ.maxY > pillFrame.midY
                {
                    limit = min(limit, occ.minY - clearance)
                }
                return max(0, limit - start)
            case .up:
                let start = max(safeTop, pillFrame.minY - gap)
                var limit = safeTop
                for occ in input.occlusions
                where occ.maxX + clearance - 0.01 > pillFrame.minX && occ.minX - clearance + 0.01 < pillFrame.maxX
                    && occ.minY < pillFrame.midY
                {
                    limit = max(limit, occ.maxY + clearance)
                }
                return max(0, start - limit)
            }
        }

        let primary: FloatingPillExpandDirection
        let opposite: FloatingPillExpandDirection
        let inward: FloatingPillExpandDirection
        switch input.edge {
        case .left, .right:
            primary = pillFrame.midY <= (safeTop + safeBottom) / 2 ? .down : .up
            opposite = primary == .down ? .up : .down
            inward = input.edge == .left ? .right : .left
        case .top, .bottom:
            primary = pillFrame.midX <= (safeLeft + safeRight) / 2 ? .right : .left
            opposite = primary == .right ? .left : .right
            inward = input.edge == .top ? .down : .up
        }

        let targetItems = min(itemCount, maxSlots)
        let needed = requiredRailLength(
            visibleItems: targetItems,
            itemSize: effectiveItemSize,
            gap: gap,
            capsulePadding: capsulePadding,
            includesDisconnect: input.includesDisconnect,
            showsMore: input.alwaysShowsMore || targetItems < itemCount
        )

        let chosenDirection: FloatingPillExpandDirection
        let usableLength: CGFloat
        if let preferred = input.preferredDirection {
            chosenDirection = preferred
            usableLength = availableLength(for: preferred)
        } else {
            var chosen = primary
            var longest: CGFloat = -1
            for candidate in [primary, opposite, inward] {
                let len = availableLength(for: candidate)
                if len > longest {
                    chosen = candidate
                    longest = len
                }
                if longest >= needed {
                    break
                }
            }
            chosenDirection = chosen
            usableLength = max(0, longest)
        }

        let slots = (0...maxSlots).last { count in
            let needsMore = input.alwaysShowsMore || count < itemCount
            return requiredRailLength(
                visibleItems: count,
                itemSize: effectiveItemSize,
                gap: gap,
                capsulePadding: capsulePadding,
                includesDisconnect: input.includesDisconnect,
                showsMore: needsMore
            ) <= usableLength + 0.001
        } ?? 0

        let visibleCount = min(slots, itemCount)
        let overflowCount = max(0, itemCount - visibleCount)
        let showsMore = input.alwaysShowsMore || overflowCount > 0
        let requiredTotalLength = requiredRailLength(
            visibleItems: visibleCount,
            itemSize: effectiveItemSize,
            gap: gap,
            capsulePadding: capsulePadding,
            includesDisconnect: input.includesDisconnect,
            showsMore: showsMore
        )
        let clampedExpandedLength = min(requiredTotalLength, usableLength)

        let geometry = resolve(
            FloatingPillLayoutInput(
                containerSize: input.containerSize,
                safeAreaInsets: input.safeAreaInsets,
                edge: input.edge,
                normalizedLocation: input.normalizedLocation,
                pillSize: CGSize(width: pillW, height: pillH),
                expandedLength: clampedExpandedLength,
                expandedCrossSize: effectiveItemSize,
                margin: margin,
                gap: gap,
                reduceMotion: input.reduceMotion,
                preferredDirection: chosenDirection
            )
        )

        let expandedAxisLength = chosenDirection.isHorizontal
            ? geometry.expandedFrame.width
            : geometry.expandedFrame.height
        let fitsWithinExpandedFrame = requiredTotalLength <= expandedAxisLength + 0.001

        return FloatingRailResolvedLayout(
            geometry: geometry,
            direction: chosenDirection,
            pillFrame: geometry.pillFrame,
            expandedFrame: geometry.expandedFrame,
            itemSize: effectiveItemSize,
            availableLength: usableLength,
            slots: slots,
            visibleCount: visibleCount,
            overflowCount: overflowCount,
            showsMore: showsMore,
            requiredTotalLength: requiredTotalLength,
            fitsWithinExpandedFrame: fitsWithinExpandedFrame,
            anchorUnitPoint: geometry.anchorUnitPoint,
            transition: geometry.transition,
            remainsWithinSafeArea: geometry.remainsWithinSafeArea,
            coversCenterScreen: geometry.coversCenterScreen,
            anchorDelta: geometry.anchorDelta
        )
    }

    static func resolve(_ input: FloatingPillLayoutInput) -> FloatingPillStateGeometry {
        let width = sanitize(input.containerSize.width)
        let height = sanitize(input.containerSize.height)
        let margin = max(0, sanitize(input.margin))
        let gap = max(0, sanitize(input.gap))

        let safeLeft = max(0, sanitize(input.safeAreaInsets.leading)) + margin
        let safeRight = max(safeLeft, width - max(0, sanitize(input.safeAreaInsets.trailing)) - margin)
        let safeTop = max(0, sanitize(input.safeAreaInsets.top)) + margin
        let safeBottom = max(safeTop, height - max(0, sanitize(input.safeAreaInsets.bottom)) - margin)

        let pillW = min(max(0, sanitize(input.pillSize.width)), max(0, safeRight - safeLeft))
        let pillH = min(max(0, sanitize(input.pillSize.height)), max(0, safeBottom - safeTop))
        let crossSize = max(0, sanitize(input.expandedCrossSize ?? (input.edge == .left || input.edge == .right ? pillW : pillH)))
        let t = CGFloat(min(max(input.normalizedLocation.isFinite ? input.normalizedLocation : 0.2, 0), 1))

        let pillOrigin: CGPoint
        switch input.edge {
        case .left:
            let yRange = max(0, (safeBottom - pillH) - safeTop)
            pillOrigin = CGPoint(x: safeLeft, y: safeTop + t * yRange)
        case .right:
            let yRange = max(0, (safeBottom - pillH) - safeTop)
            pillOrigin = CGPoint(x: safeRight - pillW, y: safeTop + t * yRange)
        case .top:
            let xRange = max(0, (safeRight - pillW) - safeLeft)
            pillOrigin = CGPoint(x: safeLeft + t * xRange, y: safeTop)
        case .bottom:
            let xRange = max(0, (safeRight - pillW) - safeLeft)
            pillOrigin = CGPoint(x: safeLeft + t * xRange, y: safeBottom - pillH)
        }
        let pillFrame = CGRect(origin: pillOrigin, size: CGSize(width: pillW, height: pillH))

        let direction: FloatingPillExpandDirection
        if let preferred = input.preferredDirection {
            direction = preferred
        } else {
            switch input.edge {
            case .left, .right:
                direction = pillFrame.midY <= (safeTop + safeBottom) / 2 ? .down : .up
            case .top, .bottom:
                direction = pillFrame.midX <= (safeLeft + safeRight) / 2 ? .right : .left
            }
        }

        let desiredLen = max(0, sanitize(input.expandedLength))
        let expandedFrame: CGRect
        let anchorPoint: CGPoint
        let expandedAnchorPoint: CGPoint

        switch direction {
        case .down:
            let minY = min(safeBottom, pillFrame.maxY + gap)
            let avail = max(0, safeBottom - minY)
            let len = min(desiredLen, avail)
            let x = clamp(pillFrame.midX - crossSize / 2, min: safeLeft, max: max(safeLeft, safeRight - crossSize))
            expandedFrame = CGRect(x: x, y: minY, width: min(crossSize, safeRight - safeLeft), height: len)
            anchorPoint = CGPoint(x: pillFrame.midX, y: pillFrame.maxY + gap)
            expandedAnchorPoint = CGPoint(x: expandedFrame.midX, y: expandedFrame.minY)

        case .up:
            let maxY = max(safeTop, pillFrame.minY - gap)
            let avail = max(0, maxY - safeTop)
            let len = min(desiredLen, avail)
            let x = clamp(pillFrame.midX - crossSize / 2, min: safeLeft, max: max(safeLeft, safeRight - crossSize))
            expandedFrame = CGRect(x: x, y: maxY - len, width: min(crossSize, safeRight - safeLeft), height: len)
            anchorPoint = CGPoint(x: pillFrame.midX, y: pillFrame.minY - gap)
            expandedAnchorPoint = CGPoint(x: expandedFrame.midX, y: expandedFrame.maxY)

        case .right:
            let minX = min(safeRight, pillFrame.maxX + gap)
            let avail = max(0, safeRight - minX)
            let len = min(desiredLen, avail)
            let y = clamp(pillFrame.midY - crossSize / 2, min: safeTop, max: max(safeTop, safeBottom - crossSize))
            expandedFrame = CGRect(x: minX, y: y, width: len, height: min(crossSize, safeBottom - safeTop))
            anchorPoint = CGPoint(x: pillFrame.maxX + gap, y: pillFrame.midY)
            expandedAnchorPoint = CGPoint(x: expandedFrame.minX, y: expandedFrame.midY)

        case .left:
            let maxX = max(safeLeft, pillFrame.minX - gap)
            let avail = max(0, maxX - safeLeft)
            let len = min(desiredLen, avail)
            let y = clamp(pillFrame.midY - crossSize / 2, min: safeTop, max: max(safeTop, safeBottom - crossSize))
            expandedFrame = CGRect(x: maxX - len, y: y, width: len, height: min(crossSize, safeBottom - safeTop))
            anchorPoint = CGPoint(x: pillFrame.minX - gap, y: pillFrame.midY)
            expandedAnchorPoint = CGPoint(x: expandedFrame.maxX, y: expandedFrame.midY)
        }

        let anchorUnitPoint = direction.transitionAnchor
        let transition: FloatingPillTransitionMode = input.reduceMotion
            ? .reduceMotionCrossfade
            : .anchoredScaleAndFade(anchor: anchorUnitPoint, scale: defaultCollapsedScale)

        let safeRect = CGRect(x: safeLeft - 0.5, y: safeTop - 0.5, width: max(0, safeRight - safeLeft) + 1, height: max(0, safeBottom - safeTop) + 1)
        let remainsWithinSafeArea = safeRect.contains(pillFrame) && safeRect.contains(expandedFrame)

        // Central 40% x 40% remote desktop core area must not be covered by either pill or expanded bar.
        let centerZone = CGRect(
            x: width * 0.3,
            y: height * 0.3,
            width: width * 0.4,
            height: height * 0.4
        )
        let coversCenterScreen = pillFrame.intersects(centerZone) || expandedFrame.intersects(centerZone)
        let anchorDelta = hypot(anchorPoint.x - expandedAnchorPoint.x, anchorPoint.y - expandedAnchorPoint.y)

        return FloatingPillStateGeometry(
            pillFrame: pillFrame,
            expandedFrame: expandedFrame,
            anchorPoint: anchorPoint,
            anchorUnitPoint: anchorUnitPoint,
            edge: input.edge,
            direction: direction,
            transition: transition,
            remainsWithinSafeArea: remainsWithinSafeArea,
            coversCenterScreen: coversCenterScreen,
            anchorDelta: anchorDelta
        )
    }

    private static func clamp(_ value: CGFloat, min low: CGFloat, max high: CGFloat) -> CGFloat {
        low > high ? (low + high) / 2 : Swift.min(Swift.max(value, low), high)
    }

    private static func sanitize(_ value: CGFloat) -> CGFloat {
        value.isFinite ? value : 0
    }
}
