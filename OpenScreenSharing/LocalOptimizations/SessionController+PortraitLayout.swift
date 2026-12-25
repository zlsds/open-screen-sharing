import Foundation
#if os(iOS)
import UIKit
#endif

extension SessionController {
    var isUnfoldedPhonePortrait: Bool {
        #if os(iOS)
        PortraitDockMetrics.isUnfoldedPhonePortrait(
            isPhone: UIDevice.current.userInterfaceIdiom == .phone,
            horizontalFoldPresent: sessionGeometry.horizontalFold != nil,
            size: sessionGeometry.size
        )
        #else
        false
        #endif
    }

    func releaseUIHeldModifiers() {
        let physicallyHeld = Set(pressedKeys.values.compactMap { ModifierKey(keysym: $0.keysym) })
        stickyModifiers.formIntersection(physicallyHeld)
        let pressedToRelease = pressedModifiers.subtracting(physicallyHeld)
        let lockedToRelease = lockedModifiers.subtracting(physicallyHeld)
        for modifier in pressedToRelease {
            setModifier(modifier, pressed: false)
        }
        for modifier in lockedToRelease {
            setModifier(modifier, locked: false)
        }
    }
}
