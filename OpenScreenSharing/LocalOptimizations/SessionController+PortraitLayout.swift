import Foundation
#if os(iOS)
import UIKit
#endif

nonisolated struct UIModifierReleaseResult: Equatable, Sendable {
    var clearedUIModifiers: Set<ModifierKey>
    var keysToSendUp: [ModifierKey]
}

nonisolated struct UIModifierOwnershipState: Equatable, Sendable {
    var physicallyHeld: Set<ModifierKey>
    var uiSticky: Set<ModifierKey>
    var uiPressed: Set<ModifierKey>
    var uiLocked: Set<ModifierKey>
    var syntheticSwitcherOwned: ModifierKey?

    init(
        physicallyHeld: Set<ModifierKey> = [],
        uiSticky: Set<ModifierKey> = [],
        uiPressed: Set<ModifierKey> = [],
        uiLocked: Set<ModifierKey> = [],
        syntheticSwitcherOwned: ModifierKey? = nil
    ) {
        self.physicallyHeld = physicallyHeld
        self.uiSticky = uiSticky
        self.uiPressed = uiPressed
        self.uiLocked = uiLocked
        self.syntheticSwitcherOwned = syntheticSwitcherOwned
    }

    func isRemotelyHeld(_ modifier: ModifierKey) -> Bool {
        physicallyHeld.contains(modifier)
            || uiPressed.contains(modifier)
            || uiLocked.contains(modifier)
            || syntheticSwitcherOwned == modifier
    }

    mutating func releaseUIModifier(_ modifier: ModifierKey) -> [ModifierKey] {
        releaseUIModifierWithResult(modifier).keysToSendUp
    }

    mutating func releaseUIModifierWithResult(_ modifier: ModifierKey) -> UIModifierReleaseResult {
        let wasHeldBefore = isRemotelyHeld(modifier)
        let removedSticky = uiSticky.remove(modifier) != nil
        let removedPressed = uiPressed.remove(modifier) != nil
        let removedLocked = uiLocked.remove(modifier) != nil
        let clearedUI: Set<ModifierKey> = (removedSticky || removedPressed || removedLocked) ? [modifier] : []
        let isHeldAfter = isRemotelyHeld(modifier)
        let keysToSendUp: [ModifierKey] = (wasHeldBefore && !isHeldAfter) ? [modifier] : []
        return UIModifierReleaseResult(
            clearedUIModifiers: clearedUI,
            keysToSendUp: keysToSendUp
        )
    }

    mutating func releaseAllUIModifiers() -> [ModifierKey] {
        releaseAllUIModifiersWithResult().keysToSendUp
    }

    mutating func releaseAllUIModifiersWithResult() -> UIModifierReleaseResult {
        let toClear = uiSticky.union(uiPressed).union(uiLocked)
        guard !toClear.isEmpty else {
            return UIModifierReleaseResult(clearedUIModifiers: [], keysToSendUp: [])
        }
        var clearedUI: Set<ModifierKey> = []
        var keysToSendUp: [ModifierKey] = []
        for modifier in ModifierKey.allCases where toClear.contains(modifier) {
            let result = releaseUIModifierWithResult(modifier)
            clearedUI.formUnion(result.clearedUIModifiers)
            keysToSendUp.append(contentsOf: result.keysToSendUp)
        }
        return UIModifierReleaseResult(
            clearedUIModifiers: clearedUI,
            keysToSendUp: keysToSendUp
        )
    }
}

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
        clearAllUIModifierOwnership()
    }

    func releaseUIHeldModifier(_ modifier: ModifierKey) {
        clearUIModifierOwnership(modifier)
    }
}
