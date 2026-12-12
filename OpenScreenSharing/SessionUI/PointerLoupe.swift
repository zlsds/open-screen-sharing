import CoreGraphics
#if os(iOS)
import UIKit
#endif

struct LoupeSpot: Equatable {
    static let borderWidth: CGFloat = 2

    var source: CGRect
    var frame: CGRect
}

#if os(iOS)
final class PointerLoupeView: UIView {
    private static let disabledActions: [String: any CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "hidden": NSNull(),
    ]

    private var lastContentFrame: CGRect = .null

    init() {
        super.init(frame: .zero)
        super.isHidden = true
        isUserInteractionEnabled = false
        layer.borderWidth = LoupeSpot.borderWidth
        layer.borderColor = UIColor(white: 1, alpha: 0.85).cgColor
        layer.allowsGroupOpacity = false
        layer.actions = Self.disabledActions
    }

    required init?(coder: NSCoder) {
        fatalError()
    }

    override var isHidden: Bool {
        get { super.isHidden }
        set {
            guard newValue != super.isHidden else { return }
            super.isHidden = newValue
        }
    }

    func show(content frame: CGRect) {
        if frame != lastContentFrame {
            lastContentFrame = frame
            let target = frame.insetBy(dx: -LoupeSpot.borderWidth, dy: -LoupeSpot.borderWidth)
            if self.frame != target {
                self.frame = target
            }
        }
        if super.isHidden {
            super.isHidden = false
        }
    }
}
#endif

struct ScreenObstructions: Equatable {
    private static let occlusionGap: CGFloat = 8
    private static let cornerInsetFactor: CGFloat = 1 - 1 / 2.squareRoot()

    var occlusions: [CGRect] = []
    var topLeft: CGFloat = 0
    var topRight: CGFloat = 0
    var bottomLeft: CGFloat = 0
    var bottomRight: CGFloat = 0
    var areaHeight: CGFloat = 0

    #if os(iOS)
    func clearingCorners(_ insets: UIEdgeInsets) -> UIEdgeInsets {
        guard topLeft > 0 || topRight > 0 || bottomLeft > 0 || bottomRight > 0 else { return insets }
        var cleared = insets
        @inline(__always)
        func clearCorner(radius: CGFloat, horizontal: inout CGFloat, vertical: inout CGFloat) {
            guard Self.hides(radius: radius, horizontal: horizontal, vertical: vertical) else { return }
            let outer = max(horizontal, vertical, Self.cornerInset(radius: radius))
            let delta = radius - outer
            let inner = radius - (radius * radius - delta * delta).squareRoot()
            if horizontal >= vertical {
                horizontal = outer
                vertical = inner
            } else {
                horizontal = inner
                vertical = outer
            }
        }
        clearCorner(radius: topLeft, horizontal: &cleared.left, vertical: &cleared.top)
        clearCorner(radius: topRight, horizontal: &cleared.right, vertical: &cleared.top)
        clearCorner(radius: bottomLeft, horizontal: &cleared.left, vertical: &cleared.bottom)
        clearCorner(radius: bottomRight, horizontal: &cleared.right, vertical: &cleared.bottom)
        return cleared
    }
    #endif

    func topCornerInset(left: Bool, in area: CGRect) -> CGFloat? {
        let radius = left ? topLeft : topRight
        let side = CGRect(x: left ? area.minX : area.midX, y: area.minY, width: area.width / 2, height: area.height / 2)
        guard radius > 0, !occlusions.contains(where: { $0.intersects(side) }) else { return nil }
        return Self.cornerInset(radius: radius)
    }

    @inline(__always)
    static func loupe(for icon: CGRect, occlusion: CGRect, in area: CGRect) -> LoupeSpot? {
        let offset = Self.occlusionGap + LoupeSpot.borderWidth
        let leftGap = occlusion.minX - area.minX
        let rightGap = area.maxX - occlusion.maxX
        let topGap = occlusion.minY - area.minY
        let bottomGap = area.maxY - occlusion.maxY

        var minIndex = 0
        var minGap = leftGap
        if rightGap < minGap {
            minGap = rightGap
            minIndex = 1
        }
        if topGap < minGap {
            minGap = topGap
            minIndex = 2
        }
        if bottomGap < minGap {
            minIndex = 3
        }

        var source = occlusion
        let frame: CGRect
        switch minIndex {
        case 0:
            source.origin.x = area.minX
            source.size.width += leftGap
            frame = source.offsetBy(dx: source.width + offset, dy: 0)
        case 1:
            source.size.width += rightGap
            frame = source.offsetBy(dx: -source.width - offset, dy: 0)
        case 2:
            source.origin.y = area.minY
            source.size.height += topGap
            frame = source.offsetBy(dx: 0, dy: source.height + offset)
        default:
            source.size.height += bottomGap
            frame = source.offsetBy(dx: 0, dy: -source.height - offset)
        }
        return source.intersects(icon) ? LoupeSpot(source: source, frame: frame) : nil
    }

    func loupe(for icon: CGRect, in area: CGRect) -> LoupeSpot? {
        for occlusion in occlusions {
            if let spot = Self.loupe(for: icon, occlusion: occlusion, in: area) {
                return spot
            }
        }
        guard topLeft > 0 || topRight > 0 || bottomLeft > 0 || bottomRight > 0 else { return nil }
        @inline(__always)
        func cornerLoupe(radius: CGFloat, left: Bool, top: Bool) -> LoupeSpot? {
            guard radius > 0 else { return nil }
            let horizontal = left ? max(icon.minX, area.minX) - area.minX : area.maxX - min(icon.maxX, area.maxX)
            let vertical = top ? max(icon.minY, area.minY) - area.minY : area.maxY - min(icon.maxY, area.maxY)
            guard Self.hides(radius: radius, horizontal: horizontal, vertical: vertical) else { return nil }
            let source = CGRect(
                x: left ? area.minX : area.maxX - radius, y: top ? area.minY : area.maxY - radius, width: radius, height: radius)
            let inset = Self.cornerInset(radius: radius) + LoupeSpot.borderWidth
            let offset = Self.occlusionGap + LoupeSpot.borderWidth
            var frame = source.offsetBy(dx: left ? inset : -inset, dy: top ? inset : -inset)
            for occlusion in occlusions where frame.insetBy(dx: -offset, dy: -offset).intersects(occlusion) {
                let shiftedX = left ? occlusion.maxX + offset : occlusion.minX - offset - frame.width
                let shiftedY = top ? occlusion.maxY + offset : occlusion.minY - offset - frame.height
                if abs(shiftedX - frame.minX) <= abs(shiftedY - frame.minY) {
                    frame.origin.x = shiftedX
                } else {
                    frame.origin.y = shiftedY
                }
            }
            return LoupeSpot(source: source, frame: frame)
        }
        if let spot = cornerLoupe(radius: topLeft, left: true, top: true) { return spot }
        if let spot = cornerLoupe(radius: topRight, left: false, top: true) { return spot }
        if let spot = cornerLoupe(radius: bottomLeft, left: true, top: false) { return spot }
        return cornerLoupe(radius: bottomRight, left: false, top: false)
    }

    @inline(__always)
    private static func hides(radius: CGFloat, horizontal: CGFloat, vertical: CGFloat) -> Bool {
        guard radius > 0, horizontal < radius, vertical < radius else { return false }
        let dx = radius - horizontal
        let dy = radius - vertical
        return dx * dx + dy * dy > radius * radius
    }

    @inline(__always)
    private static func cornerInset(radius: CGFloat) -> CGFloat {
        radius * cornerInsetFactor
    }
}
