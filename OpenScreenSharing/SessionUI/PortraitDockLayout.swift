import CoreGraphics
import Foundation
#if os(iOS)
import Perception
import SwiftUI
import UIKit
#endif

nonisolated struct PortraitDockMetrics: Equatable, Sendable {
    static let collapsedRailHeight: CGFloat = 48
    static let expandedRailHeight: CGFloat = 44
    static let switcherRowHeight: CGFloat = 44
    static let sectionSpacing: CGFloat = 6
    static let tileSpacing: CGFloat = 6
    static let drawerBottomPadding: CGFloat = 6
    static let minimumBottomPadding: CGFloat = 8
    static let keyboardAccessoryHeight: CGFloat = 56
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
        isControlling: Bool
    ) -> PortraitDockLayoutState {
        let safeWidth = totalSize.width.isFinite ? max(0, totalSize.width) : 0
        let safeTotalHeight = totalSize.height.isFinite ? max(0, totalSize.height) : 0
        let safeBottom = bottomSafeArea.isFinite ? max(0, bottomSafeArea) : 0
        let safeKeyboardHeight = softwareKeyboardHeight.isFinite ? max(0, softwareKeyboardHeight) : 0
        let bottomInset = effectiveBottomInset(bottomSafeArea: safeBottom)
        let tileH = tileHeight(bottomSafeArea: safeBottom)
        let bodyH = bodyHeight(bottomSafeArea: safeBottom)

        if isKeyboardVisible {
            if safeKeyboardHeight > 0 {
                let bottomChrome = safeKeyboardHeight + keyboardAccessoryHeight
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
                    showsDockDrawer: false,
                    showsKeyboardAccessoryBar: true,
                    showsCompactModifiers: false,
                    bottomChromeHeight: bottomChrome
                )
            } else {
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
                    showsDockDrawer: false,
                    showsKeyboardAccessoryBar: true,
                    showsCompactModifiers: false,
                    bottomChromeHeight: bottomChrome
                )
            }
        }

        if isExpanded {
            let dockH = expandedRailHeight
                + switcherRowHeight
                + sectionSpacing
                + bodyH
                + drawerBottomPadding
                + bottomInset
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
                showsDockDrawer: true,
                showsKeyboardAccessoryBar: false,
                showsCompactModifiers: false,
                bottomChromeHeight: dockH
            )
        }

        let dockH = collapsedRailHeight + bottomInset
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

    private var metrics: PortraitDockLayoutState {
        PortraitDockMetrics.layout(
            totalSize: controller.sessionGeometry.size,
            bottomSafeArea: bottomSafeArea,
            isExpanded: isExpanded,
            isKeyboardVisible: controller.isKeyboardVisible,
            softwareKeyboardHeight: controller.softwareKeyboardHeight,
            isControlling: controller.isControlling
        )
    }

    private var compactModifiers: [ModifierKey] {
        controller.info.platform == .pc ? [.control, .option] : [.command, .option]
    }

    private var showsCompactModifiersInRail: Bool {
        !isExpanded
            && controller.isControlling
            && !controller.isKeyboardVisible
            && railWidth >= PortraitDockMetrics.narrowWidthThreshold
    }

    var body: some View {
        WithPerceptionTracking {
            let layout = metrics
            let effectiveBottom = PortraitDockMetrics.effectiveBottomInset(bottomSafeArea: bottomSafeArea)
            VStack(spacing: 0) {
                rail(height: isExpanded ? PortraitDockMetrics.expandedRailHeight : PortraitDockMetrics.collapsedRailHeight)
                if isExpanded {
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
                ? (PortraitDockMetrics.expandedRailHeight
                    + PortraitDockMetrics.switcherRowHeight
                    + PortraitDockMetrics.sectionSpacing
                    + layout.bodyHeight
                    + PortraitDockMetrics.drawerBottomPadding
                    + effectiveBottom)
                : (PortraitDockMetrics.collapsedRailHeight + effectiveBottom))
            .background(Color.black)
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
        HStack(spacing: 0) {
            GlassEffectContainerCompat(spacing: 4) {
                HStack(spacing: 4) {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                            .contentShape(Capsule())
                            .glassEffectCompat(interactive: true, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Disconnect")
                    .accessibilityIdentifier("PortraitDock.Disconnect")

                    Button(action: onToggleExpanded) {
                        Group {
                            if isExpanded {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 16, weight: .semibold))
                            } else {
                                HStack(spacing: 2) {
                                    Image(systemName: selectedTab.systemImage)
                                        .font(.system(size: 14, weight: .semibold))
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 10, weight: .bold))
                                }
                            }
                        }
                        .foregroundStyle(.white)
                        .frame(minWidth: PortraitDockMetrics.minimumHitTarget, minHeight: PortraitDockMetrics.minimumHitTarget)
                        .contentShape(Capsule())
                        .glassEffectCompat(interactive: true, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse Panel" : "Expand Panel")
                    .accessibilityIdentifier("PortraitDock.Expand")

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
                        .font(.system(size: 16, weight: .medium))
                        .environment(\.colorScheme, .dark)
                        .glassEffectCompat(interactive: true, in: Capsule())
                    }
                }
            }

            Spacer(minLength: 0)

            hudContent()
                .frame(minHeight: PortraitDockMetrics.minimumHitTarget)

            Spacer(minLength: 0)

            let keyboardVisible = controller.isKeyboardVisible
            GlassEffectContainerCompat(spacing: 4) {
                HStack(spacing: 4) {
                    Button {
                        controller.toggleKeyboard()
                    } label: {
                        Image(systemName: keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                            .contentShape(Capsule())
                            .glassEffectCompat(interactive: true, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(keyboardVisible ? "Hide Keyboard" : "Show Keyboard")
                    .accessibilityIdentifier("PortraitDock.Keyboard")

                    Menu {
                        SessionMoreMenuContent(controller: controller)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                            .contentShape(Capsule())
                            .glassEffectCompat(interactive: true, in: Capsule())
                    }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("PortraitDock.More")
                }
            }
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }

    private var switcherRow: some View {
        GlassEffectContainerCompat(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    ForEach(PortraitDockTab.allCases, id: \.self) { tab in
                        let isSelected = selectedTab == tab
                        Button {
                            onSelectTab(tab)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: tab.systemImage)
                                    .font(.system(size: 15, weight: .medium))
                                if railWidth >= 375 && !dynamicTypeSize.isAccessibilitySize {
                                    Text(tab.title)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            .foregroundStyle(.white.opacity(isSelected ? 1 : 0.68))
                            .padding(.horizontal, 8)
                            .frame(minWidth: PortraitDockMetrics.minimumHitTarget, maxWidth: .infinity, minHeight: PortraitDockMetrics.minimumHitTarget)
                            .background {
                                if isSelected {
                                    Capsule()
                                        .fill(Color.accentColor.opacity(0.32))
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
                .glassEffectCompat(interactive: true, in: Capsule())
                .animation(.smoothCompat(duration: 0.18), value: selectedTab)

                if let onCustomize {
                    let showsCustomize = selectedTab == .controls || selectedTab == .apps
                    Button(action: onCustomize) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: PortraitDockMetrics.minimumHitTarget, height: PortraitDockMetrics.minimumHitTarget)
                            .contentShape(Capsule())
                            .glassEffectCompat(interactive: true, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .opacity(showsCustomize ? 1 : 0)
                    .allowsHitTesting(showsCustomize)
                    .accessibilityHidden(!showsCustomize)
                    .accessibilityLabel("Customize Panel")
                    .accessibilityIdentifier("PortraitDock.Customize")
                }
            }
        }
        .padding(.horizontal, 8)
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
#endif
