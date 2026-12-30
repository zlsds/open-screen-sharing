import CoreGraphics
import Foundation
#if os(iOS)
import Perception
import SwiftUI
import UIKit
#endif

nonisolated enum KeyboardDockMode: Equatable, Sendable {
    /// Keyboard is dismissed, or waiting for the first real frame notification on open.
    case hidden
    /// Software keyboard is docked to the bottom edge with confirmed overlap height (> 0).
    case docked(height: CGFloat)
    /// Confirmed floating/split software keyboard (0 docked overlap) or hardware keyboard.
    case floatingOrHardware
}

/// Atomic keyboard presentation state shared between UIKit responder/frame notifications and
/// SwiftUI layout so open/close transitions perform a single step with zero -56pt intermediate flash.
nonisolated struct KeyboardPresentationState: Equatable, Sendable {
    var isVisible: Bool = false
    var hasReceivedFrame: Bool = false
    var dockedHeight: CGFloat = 0

    static let hidden = KeyboardPresentationState()

    func effectiveDockMode(usesHardwareKeyboard: Bool) -> KeyboardDockMode {
        guard isVisible else { return .hidden }
        let safeHeight = dockedHeight.isFinite ? max(0, dockedHeight) : 0
        if safeHeight > 0 {
            return .docked(height: safeHeight)
        }
        if usesHardwareKeyboard {
            return .floatingOrHardware
        }
        // Only treat zero docked overlap as floating/hardware when a real software keyboard frame
        // confirmed `isUp == true` without bottom edge docking. Otherwise remain `.hidden` so the
        // pre-frame transient on becomeFirstResponder and software dismiss frames never flash -56pt.
        return hasReceivedFrame ? .floatingOrHardware : .hidden
    }

    func effectiveDockedHeight(usesHardwareKeyboard: Bool) -> CGFloat {
        if case .docked(let height) = effectiveDockMode(usesHardwareKeyboard: usesHardwareKeyboard) {
            return height
        }
        return 0
    }

    mutating func beginFirstResponder() {
        isVisible = true
        if !hasReceivedFrame {
            dockedHeight = 0
        }
    }

    mutating func applyFrame(isUp: Bool, dockedHeight rawHeight: CGFloat, usesHardwareKeyboard: Bool) {
        let safeHeight = rawHeight.isFinite ? max(0, rawHeight) : 0
        if isUp {
            isVisible = true
            hasReceivedFrame = true
            dockedHeight = safeHeight
        } else if isVisible && usesHardwareKeyboard {
            // Hardware keyboard connected while input proxy holds focus: keep accessory bar mode.
            hasReceivedFrame = true
            dockedHeight = 0
        } else {
            // Software keyboard dismissing/hidden: collapse immediately to avoid -56pt flash.
            if hasReceivedFrame {
                isVisible = false
            }
            hasReceivedFrame = false
            dockedHeight = 0
        }
    }

    mutating func endFirstResponder() {
        self = .hidden
    }
}

nonisolated enum KeyboardViewportGeometry {
    /// Computes the vertical top edge of the region obscured by the keyboard (and optional
    /// in-session accessory bar) in the screen view's coordinate space.
    ///
    /// Anchors strictly to `keyboardLayoutMinY` when docked (or `viewMaxY - bottomSafeArea` when
    /// floating/hardware) so an already-inset `safeAreaLayoutGuide.maxY` never double-subtracts
    /// `accessoryBarHeight`.
    static func coveredKeyboardTop(
        isFirstResponder: Bool,
        hasInputArea: Bool,
        usesPortraitDock: Bool,
        keyboardDockMode: KeyboardDockMode,
        keyboardLayoutMinY: CGFloat,
        viewMaxY: CGFloat,
        bottomSafeArea: CGFloat,
        fitArea: CGRect,
        showsAccessoryBarInSession: Bool,
        accessoryBarHeight: CGFloat
    ) -> CGFloat? {
        guard isFirstResponder, !hasInputArea, !usesPortraitDock, keyboardDockMode != .hidden else {
            return nil
        }
        let safeKeyboardMinY = keyboardLayoutMinY.isFinite ? keyboardLayoutMinY : viewMaxY
        let safeBottomInset = bottomSafeArea.isFinite ? max(0, bottomSafeArea) : 0
        let safeAccessoryHeight = accessoryBarHeight.isFinite ? max(0, accessoryBarHeight) : 0
        let top: CGFloat
        if showsAccessoryBarInSession {
            let base: CGFloat
            switch keyboardDockMode {
            case .docked:
                base = min(safeKeyboardMinY, viewMaxY)
            case .floatingOrHardware:
                base = safeKeyboardMinY < viewMaxY - 1 ? safeKeyboardMinY : (viewMaxY - safeBottomInset)
            case .hidden:
                return nil
            }
            top = base - safeAccessoryHeight
        } else {
            top = safeKeyboardMinY
        }
        return top > fitArea.minY && top < fitArea.maxY ? top : nil
    }
}

nonisolated struct PortraitDockMetrics: Equatable, Sendable {
    static let railTopPadding: CGFloat = 10
    static let collapsedRailHeight: CGFloat = 44
    static let expandedRailHeight: CGFloat = 44
    static let railToSwitcherSpacing: CGFloat = 10
    static let switcherRowHeight: CGFloat = 44
    static let sectionSpacing: CGFloat = 10
    static let tileSpacing: CGFloat = 8
    static let drawerBottomPadding: CGFloat = 8
    static let minimumBottomPadding: CGFloat = 8
    static let keyboardAccessoryHeight: CGFloat = 48
    static let minimumHitTarget: CGFloat = 44
    static let narrowWidthThreshold: CGFloat = 340
    static let gridRows: Int = 3
    static let gridColumns: Int = 4
    static let largeBottomSafeAreaThreshold: CGFloat = 20
    static let compactTileHeight: CGFloat = 44
    static let regularTileHeight: CGFloat = 46

    static func isUnfoldedPhonePortrait(
        isPhone: Bool,
        horizontalFoldPresent: Bool,
        size: CGSize
    ) -> Bool {
        isPhone && !horizontalFoldPresent && size.width.isFinite && size.height.isFinite
            && size.width > 0 && size.height > size.width
    }

    static func tileHeight(bottomSafeArea: CGFloat) -> CGFloat {
        let safeBottom = bottomSafeArea.isFinite ? max(0, bottomSafeArea) : 0
        return safeBottom >= largeBottomSafeAreaThreshold ? compactTileHeight : regularTileHeight
    }

    static func bodyHeight(bottomSafeArea: CGFloat) -> CGFloat {
        let tileH = tileHeight(bottomSafeArea: bottomSafeArea)
        return CGFloat(gridRows) * tileH + CGFloat(gridRows - 1) * tileSpacing
    }

    static func effectiveBottomInset(bottomSafeArea: CGFloat) -> CGFloat {
        let safeBottom = bottomSafeArea.isFinite ? max(0, bottomSafeArea) : 0
        return max(minimumBottomPadding, safeBottom)
    }

    static func layout(
        totalSize: CGSize,
        bottomSafeArea: CGFloat,
        isExpanded: Bool,
        isKeyboardVisible: Bool,
        softwareKeyboardHeight: CGFloat,
        isControlling: Bool,
        keyboardDockMode: KeyboardDockMode? = nil
    ) -> PortraitDockLayoutState {
        let safeWidth = totalSize.width.isFinite ? max(0, totalSize.width) : 0
        let safeTotalHeight = totalSize.height.isFinite ? max(0, totalSize.height) : 0
        let safeBottom = bottomSafeArea.isFinite ? max(0, bottomSafeArea) : 0
        let safeKeyboardHeight = softwareKeyboardHeight.isFinite ? max(0, softwareKeyboardHeight) : 0
        let bottomInset = effectiveBottomInset(bottomSafeArea: safeBottom)
        let tileH = tileHeight(bottomSafeArea: safeBottom)
        let bodyH = bodyHeight(bottomSafeArea: safeBottom)

        let collapsedDockH = railTopPadding + collapsedRailHeight + bottomInset
        let expandedDockH = railTopPadding
            + expandedRailHeight
            + railToSwitcherSpacing
            + switcherRowHeight
            + sectionSpacing
            + bodyH
            + drawerBottomPadding
            + bottomInset
        let unobscuredScreenH = max(0, safeTotalHeight - collapsedDockH)

        let resolvedKeyboardMode: KeyboardDockMode
        if let keyboardDockMode {
            resolvedKeyboardMode = keyboardDockMode
        } else if isKeyboardVisible {
            resolvedKeyboardMode = safeKeyboardHeight > 0 ? .docked(height: safeKeyboardHeight) : .floatingOrHardware
        } else {
            resolvedKeyboardMode = .hidden
        }

        switch resolvedKeyboardMode {
        case .docked(let height):
            let dockedHeight = height.isFinite ? max(0, height) : 0
            let bottomChrome = dockedHeight + keyboardAccessoryHeight
            let screenH = max(0, safeTotalHeight - bottomChrome)
            return PortraitDockLayoutState(
                mode: .keyboardDocked,
                totalSize: CGSize(width: safeWidth, height: safeTotalHeight),
                bottomSafeArea: safeBottom,
                effectiveBottomInset: 0,
                railHeight: 0,
                switcherHeight: 0,
                tileHeight: tileH,
                bodyHeight: 0,
                dockHeight: keyboardAccessoryHeight,
                screenHeight: screenH,
                unobscuredScreenHeight: unobscuredScreenH,
                showsDockDrawer: false,
                showsKeyboardAccessoryBar: true,
                showsCompactModifiers: false,
                bottomChromeHeight: bottomChrome
            )
        case .floatingOrHardware:
            let bottomChrome = keyboardAccessoryHeight + safeBottom
            let screenH = max(0, safeTotalHeight - bottomChrome)
            return PortraitDockLayoutState(
                mode: .keyboardFloatingOrHardware,
                totalSize: CGSize(width: safeWidth, height: safeTotalHeight),
                bottomSafeArea: safeBottom,
                effectiveBottomInset: safeBottom,
                railHeight: 0,
                switcherHeight: 0,
                tileHeight: tileH,
                bodyHeight: 0,
                dockHeight: bottomChrome,
                screenHeight: screenH,
                unobscuredScreenHeight: unobscuredScreenH,
                showsDockDrawer: false,
                showsKeyboardAccessoryBar: true,
                showsCompactModifiers: false,
                bottomChromeHeight: bottomChrome
            )
        case .hidden:
            break
        }

        if isExpanded {
            let dockH = expandedDockH
            let screenH = max(0, safeTotalHeight - dockH)
            return PortraitDockLayoutState(
                mode: .expandedDrawer,
                totalSize: CGSize(width: safeWidth, height: safeTotalHeight),
                bottomSafeArea: safeBottom,
                effectiveBottomInset: bottomInset,
                railHeight: expandedRailHeight,
                switcherHeight: switcherRowHeight,
                tileHeight: tileH,
                bodyHeight: bodyH,
                dockHeight: dockH,
                screenHeight: screenH,
                unobscuredScreenHeight: unobscuredScreenH,
                showsDockDrawer: true,
                showsKeyboardAccessoryBar: false,
                showsCompactModifiers: false,
                bottomChromeHeight: dockH
            )
        }

        let dockH = collapsedDockH
        let screenH = max(0, safeTotalHeight - dockH)
        return PortraitDockLayoutState(
            mode: .collapsedRail,
            totalSize: CGSize(width: safeWidth, height: safeTotalHeight),
            bottomSafeArea: safeBottom,
            effectiveBottomInset: bottomInset,
            railHeight: collapsedRailHeight,
            switcherHeight: 0,
            tileHeight: tileH,
            bodyHeight: 0,
            dockHeight: dockH,
            screenHeight: screenH,
            unobscuredScreenHeight: unobscuredScreenH,
            showsDockDrawer: false,
            showsKeyboardAccessoryBar: false,
            showsCompactModifiers: isControlling,
            bottomChromeHeight: dockH
        )
    }
}

nonisolated struct PortraitDockLayoutState: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case collapsedRail
        case expandedDrawer
        case keyboardDocked
        case keyboardFloatingOrHardware
    }

    let mode: Mode
    let totalSize: CGSize
    let bottomSafeArea: CGFloat
    let effectiveBottomInset: CGFloat
    let railHeight: CGFloat
    let switcherHeight: CGFloat
    let tileHeight: CGFloat
    let bodyHeight: CGFloat
    let dockHeight: CGFloat
    let screenHeight: CGFloat
    let unobscuredScreenHeight: CGFloat
    let showsDockDrawer: Bool
    let showsKeyboardAccessoryBar: Bool
    let showsCompactModifiers: Bool
    let bottomChromeHeight: CGFloat
}

#if os(iOS)
extension PortraitDockTab {
    var title: LocalizedStringKey {
        switch self {
        case .controls: "Controls"
        case .trackpad: "Trackpad"
        case .apps: "Apps"
        }
    }

    var systemImage: String {
        switch self {
        case .controls: "square.grid.2x2"
        case .trackpad: "rectangle.and.hand.point.up.left"
        case .apps: "app.badge"
        }
    }
}

struct PortraitBottomDockView<
    ControlsContent: View,
    TrackpadContent: View,
    AppsContent: View,
    HUDContent: View
>: View {
    let controller: SessionController
    let isExpanded: Bool
    let selectedTab: PortraitDockTab
    let bottomSafeArea: CGFloat
    let onToggleExpanded: () -> Void
    let onSelectTab: (PortraitDockTab) -> Void
    var onCustomize: (() -> Void)? = nil
    let onClose: () -> Void
    @ViewBuilder let controlsContent: () -> ControlsContent
    @ViewBuilder let trackpadContent: () -> TrackpadContent
    @ViewBuilder let appsContent: () -> AppsContent
    @ViewBuilder let hudContent: () -> HUDContent

    @State private var railWidth: CGFloat = PortraitDockMetrics.narrowWidthThreshold
    @Namespace private var tabNamespace
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var metrics: PortraitDockLayoutState {
        PortraitDockMetrics.layout(
            totalSize: controller.sessionGeometry.size,
            bottomSafeArea: bottomSafeArea,
            isExpanded: isExpanded,
            isKeyboardVisible: controller.isKeyboardVisible,
            softwareKeyboardHeight: controller.softwareKeyboardHeight,
            isControlling: controller.isControlling,
            keyboardDockMode: controller.keyboardDockMode
        )
    }

    private var compactModifiers: [ModifierKey] {
        controller.info.platform == .pc ? [.control, .option] : [.command, .option]
    }

    private var showsCompactModifiersInRail: Bool {
        !isExpanded
            && controller.isControlling
            && controller.keyboardDockMode == .hidden
            && railWidth >= PortraitDockMetrics.narrowWidthThreshold
    }

    var body: some View {
        WithPerceptionTracking {
            let layout = metrics
            let effectiveBottom = PortraitDockMetrics.effectiveBottomInset(bottomSafeArea: bottomSafeArea)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                    .frame(height: PortraitDockMetrics.railTopPadding)
                rail(height: isExpanded ? PortraitDockMetrics.expandedRailHeight : PortraitDockMetrics.collapsedRailHeight)
                if isExpanded {
                    Spacer(minLength: 0)
                        .frame(height: PortraitDockMetrics.railToSwitcherSpacing)
                    switcherRow
                        .frame(height: PortraitDockMetrics.switcherRowHeight)
                    Spacer(minLength: 0)
                        .frame(height: PortraitDockMetrics.sectionSpacing)
                    drawerBody(height: layout.bodyHeight)
                    Spacer(minLength: 0)
                        .frame(height: PortraitDockMetrics.drawerBottomPadding)
                }
            }
            .padding(.bottom, effectiveBottom)
            .frame(maxWidth: .infinity)
            .frame(height: isExpanded
                ? (PortraitDockMetrics.railTopPadding
                    + PortraitDockMetrics.expandedRailHeight
                    + PortraitDockMetrics.railToSwitcherSpacing
                    + PortraitDockMetrics.switcherRowHeight
                    + PortraitDockMetrics.sectionSpacing
                    + layout.bodyHeight
                    + PortraitDockMetrics.drawerBottomPadding
                    + effectiveBottom)
                : (PortraitDockMetrics.railTopPadding + PortraitDockMetrics.collapsedRailHeight + effectiveBottom))
            .background(Color(white: 0.065))
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .onGeometryChangeCompat(for: CGFloat.self) { $0.size.width } action: { railWidth = $0 }
            .onChangeCompat(of: showsCompactModifiersInRail) { visible in
                if !visible {
                    controller.releaseUIHeldModifiers()
                }
            }
            .onChangeCompat(of: controller.isControlling) { controlling in
                if !controlling {
                    controller.releaseUIHeldModifiers()
                }
            }
            .onDisappear {
                controller.releaseUIHeldModifiers()
            }
            .accessibilityIdentifier("PortraitDock")
        }
    }

    private func rail(height: CGFloat) -> some View {
        GlassEffectContainerCompat(spacing: 8) {
            HStack(spacing: 8) {
                // Leading cluster: Disconnect + Expand grouped in a single calm glass capsule.
                HStack(spacing: 0) {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(DockPressStyle())
                    .accessibilityLabel("Disconnect")
                    .accessibilityIdentifier("PortraitDock.Disconnect")

                    railClusterDivider

                    Button(action: onToggleExpanded) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                            .animation(
                                reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.14),
                                value: isExpanded
                            )
                            .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(DockPressStyle())
                    .accessibilityLabel(isExpanded ? "Collapse Panel" : "Expand Panel")
                    .accessibilityIdentifier("PortraitDock.Expand")
                }
                .dockGlassSurface(in: Capsule(), interactive: true, opaque: reduceTransparency)

                Spacer(minLength: 0)

                // Center group: compact modifiers (when collapsed), dedicated Level-1 biometric
                // password-fill pill/button, and/or subtle HUD readout, centered symmetrically
                // between the leading and trailing action clusters.
                HStack(spacing: 8) {
                    if showsCompactModifiersInRail {
                        HStack(spacing: 0) {
                            ForEach(compactModifiers, id: \.self) { modifier in
                                ModifierKeyButton(
                                    controller: controller,
                                    modifier: modifier,
                                    height: PortraitDockMetrics.minimumHitTarget
                                )
                            }
                        }
                        .labelStyle(.iconOnly)
                        .font(.system(size: 15, weight: .medium))
                        .environment(\.colorScheme, .dark)
                        .dockGlassSurface(in: Capsule(), interactive: true, opaque: reduceTransparency)
                    }

                    if controller.canUnlockWithBiometrics {
                        biometricRailButton
                    }

                    hudContent()
                        .frame(minHeight: PortraitDockMetrics.minimumHitTarget)
                }

                Spacer(minLength: 0)

                // Trailing cluster: Keyboard + More grouped in a symmetric glass capsule.
                let keyboardVisible = controller.isKeyboardVisible
                HStack(spacing: 0) {
                    Button {
                        controller.toggleKeyboard()
                    } label: {
                        Image(systemName: keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(DockPressStyle())
                    .accessibilityLabel(keyboardVisible ? "Hide Keyboard" : "Show Keyboard")
                    .accessibilityIdentifier("PortraitDock.Keyboard")

                    railClusterDivider

                    Menu {
                        SessionMoreMenuView(controller: controller)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("PortraitDock.More")
                }
                .dockGlassSurface(in: Capsule(), interactive: true, opaque: reduceTransparency)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }

    @ViewBuilder
    private var biometricRailButton: some View {
        let highlighted = controller.secureInput || controller.isRemoteScreenLocked
        let isWorking = controller.isUnlockingWithBiometrics
        let accentTint: Color? = highlighted ? Color.accentColor.opacity(0.28) : nil
        let showsCapsuleLabel = isExpanded
            && railWidth >= PortraitDockMetrics.narrowWidthThreshold
            && !dynamicTypeSize.isAccessibilitySize
        let pillLabel = controller.isRemoteScreenLocked
            ? String(localized: "Unlock")
            : String(localized: "Fill Password")

        if isExpanded {
            Button {
                controller.unlockMacWithBiometrics(fromMenu: true)
            } label: {
                HStack(spacing: 6) {
                    if isWorking {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: controller.biometricActionSystemImage)
                            .font(.system(size: 15, weight: .semibold))
                    }
                    if showsCapsuleLabel {
                        Text(verbatim: pillLabel)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
                .foregroundStyle(.white.opacity(highlighted ? 0.98 : 0.92))
                .padding(.horizontal, showsCapsuleLabel ? 14 : 0)
                .frame(minWidth: PortraitDockMetrics.minimumHitTarget, minHeight: PortraitDockMetrics.minimumHitTarget)
                .contentShape(Capsule())
            }
            .buttonStyle(DockPressStyle())
            .dockGlassSurface(in: Capsule(), interactive: true, opaque: reduceTransparency, tint: accentTint)
            .disabled(isWorking)
            .accessibilityLabel(Text(controller.biometricActionTitle))
            .accessibilityIdentifier("PortraitDock.BiometricFill")
        } else {
            Button {
                controller.unlockMacWithBiometrics(fromMenu: true)
            } label: {
                Group {
                    if isWorking {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: controller.biometricActionSystemImage)
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
                .foregroundStyle(.white.opacity(highlighted ? 0.98 : 0.92))
                .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                .contentShape(Circle())
            }
            .buttonStyle(DockPressStyle())
            .dockGlassSurface(in: Circle(), interactive: true, opaque: reduceTransparency, tint: accentTint)
            .disabled(isWorking)
            .accessibilityLabel(Text(controller.biometricActionTitle))
            .accessibilityIdentifier("PortraitDock.BiometricFill")
        }
    }

    private var railClusterDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.10))
            .frame(width: 0.5, height: 18)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var switcherRow: some View {
        let showsCustomize = onCustomize != nil && (selectedTab == .controls || selectedTab == .apps)
        return GlassEffectContainerCompat(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    ForEach(PortraitDockTab.allCases, id: \.self) { tab in
                        let isSelected = selectedTab == tab
                        Button {
                            onSelectTab(tab)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tab.systemImage)
                                    .font(.system(size: 14, weight: .medium))
                                if railWidth >= 375 && !dynamicTypeSize.isAccessibilitySize {
                                    Text(tab.title)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            .foregroundStyle(.white.opacity(isSelected ? 0.98 : 0.64))
                            .padding(.horizontal, 8)
                            .frame(minWidth: PortraitDockMetrics.minimumHitTarget, maxWidth: .infinity, minHeight: PortraitDockMetrics.minimumHitTarget)
                            .background {
                                if isSelected {
                                    Group {
                                        if reduceTransparency {
                                            Capsule()
                                                .fill(Color(white: 0.28))
                                                .overlay(
                                                    Capsule()
                                                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                                                )
                                        } else {
                                            Capsule()
                                                .fill(Color.white.opacity(0.18))
                                                .overlay(
                                                    Capsule()
                                                        .strokeBorder(
                                                            LinearGradient(
                                                                colors: [Color.white.opacity(0.26), Color.white.opacity(0.06)],
                                                                startPoint: .top,
                                                                endPoint: .bottom
                                                            ),
                                                            lineWidth: 0.5
                                                        )
                                                )
                                        }
                                    }
                                    .padding(3)
                                    .matchedGeometryEffect(id: "activeTab", in: tabNamespace)
                                }
                            }
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(tab.title))
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityIdentifier("PortraitDock.Tab.\(tab.rawValue)")
                    }
                }
                .dockGlassSurface(in: Capsule(), interactive: true, opaque: reduceTransparency)

                if let onCustomize, showsCustomize {
                    Button(action: onCustomize) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                            .contentShape(Circle())
                            .dockGlassSurface(in: Circle(), interactive: true, opaque: reduceTransparency)
                    }
                    .buttonStyle(DockPressStyle())
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.86).combined(with: .opacity))
                    .accessibilityLabel("Customize Panel")
                    .accessibilityIdentifier("PortraitDock.Customize")
                }
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.12), value: selectedTab)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func drawerBody(height: CGFloat) -> some View {
        Group {
            switch selectedTab {
            case .controls:
                controlsContent()
            case .trackpad:
                trackpadContent()
            case .apps:
                appsContent()
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
    }
}

private struct DockPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.95 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.14), value: configuration.isPressed)
    }
}

private extension View {
    @ViewBuilder
    func dockGlassSurface<S: InsettableShape>(in shape: S, interactive: Bool, opaque: Bool, tint: Color? = nil) -> some View {
        if opaque {
            background(Color(white: 0.16), in: shape)
                .overlay {
                    if let tint {
                        shape
                            .fill(tint)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(
                    shape
                        .strokeBorder(Color.white.opacity(tint != nil ? 0.28 : 0.16), lineWidth: 0.5)
                        .allowsHitTesting(false)
                )
        } else {
            glassEffectCompat(tint: tint ?? .black.opacity(0.24), interactive: interactive, in: shape)
        }
    }
}
#endif
