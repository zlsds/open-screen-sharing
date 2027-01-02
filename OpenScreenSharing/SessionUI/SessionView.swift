import Perception
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct SessionView: View {
    @SwiftUI.Bindable private var controller: SessionController
    private let settings = AppSettings.shared
    private let hasOwnWindow: Bool
    private let isSelectedTab: Bool?
    private let onClose: () -> Void
    @ScaledMetric(relativeTo: .body) private var toolbarItemWidth = ToolbarLayout.itemSize
    #if os(macOS)
    @Namespace private var biometricGlassNamespace
    #endif

    private var dock: ToolbarDock? {
        controller.pictureMatchesWindow || isSelectedTab != nil
            ? nil : ToolbarDock(letterbox: controller.letterbox, itemWidth: toolbarItemWidth)
    }
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tabBarWidth: CGFloat = 0
    @State private var safeAreaInsets = DiagnosticEdgeInsets()
    @State private var toolbarArea = CGSize.zero

    private var bottomSafeArea: CGFloat { safeAreaInsets.bottom }

    private enum PortraitDeckMode: Hashable {
        case controls
        case trackpad
    }

    @State private var portraitDeckMode: PortraitDeckMode = .controls
    @State private var isEditingPortraitDeck = false
    @State private var editingDeckSlot: Int? = nil
    private let quickInputs = QuickInputs.shared

    private var usesPortraitDock: Bool {
        isSelectedTab == nil && controller.isUnfoldedPhonePortrait
    }

    private var showsPortraitDeck: Bool {
        controller.softwareKeyboard == nil || (controller.sessionGeometry.horizontalFold == nil && controller.softwareKeyboardHeight == 0)
    }

    private var isActive: Bool { isSelectedTab != false }

    private var closesToolbar: Bool { controller.isFullScreen || !hasOwnWindow }

    private var showsInputToolbar: Bool {
        guard controller.hasInputArea, isSelectedTab == nil else { return false }
        if controller.sessionGeometry.horizontalFold == nil { return true }
        #if DEBUG
        if controller.screen?.keyInput.embeddedKeyboardType != nil { return true }
        #endif
        return controller.softwareKeyboard == nil
    }

    private var isToolbarDocked: Bool { usesPortraitDock || showsInputToolbar || dock != nil || isSelectedTab != nil }

    private func offeredToolbarCommands(excluding: Set<SessionCommand>) -> [SessionCommand] {
        let config = settings.floatingToolbarConfiguration(for: controller.info.platform)
        let excludedIDs = Set(excluding.map(\.rawValue))
        return config.visibleCommandIDs(excluding: excludedIDs)
            .compactMap(SessionCommand.init(rawValue:))
            .filter { $0.isOffered(by: controller) }
    }

    private func unifiedToolbarPlan(offered: [SessionCommand], slots: Int) -> ToolbarPlan {
        let count = min(max(slots, 0), offered.count)
        return ToolbarPlan(inBar: Array(offered.prefix(count)), overflow: Array(offered.dropFirst(count)))
    }

    private func toolbarSlots(offeredCount: Int) -> Int {
        if isSelectedTab != nil {
            return ToolbarLayout.tabBarSlots(width: tabBarWidth, itemWidth: toolbarItemWidth)
        }
        if showsInputToolbar {
            return ToolbarLayout.accessorySlots(width: controller.sessionGeometry.size.width)
        }
        if let dock {
            return ToolbarLayout.capsuleSlots(width: dock.length, itemWidth: toolbarItemWidth)
        }
        let anchor = settings.floatingToolbarAnchor
        let pillEdge: FloatingPillEdge = switch anchor.edge {
        case .left: .left
        case .right: .right
        case .top: .top
        case .bottom: .bottom
        }
        return FloatingPillTransitionLayout.resolveRail(
            FloatingRailLayoutInput(
                containerSize: toolbarArea,
                safeAreaInsets: safeAreaInsets,
                edge: pillEdge,
                normalizedLocation: anchor.location,
                itemSize: toolbarItemWidth,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
                itemCount: offeredCount,
                maximumSlots: ToolbarLayout.maximumSlots,
                margin: ToolbarLayout.floatingMargin,
                gap: ToolbarLayout.capsuleGroupSpacing,
                capsulePadding: ToolbarLayout.capsuleGroupPadding,
                includesDisconnect: settings.floatingToolbarShowDisconnectOnRail,
                alwaysShowsMore: true,
                reduceMotion: reduceMotion,
                occlusions: controller.isFullScreen ? controller.screenObstructions.occlusions : [],
                clearance: ToolbarLayout.dockClearance
            )
        ).slots
    }

    private var toolbarSlots: Int {
        toolbarSlots(offeredCount: offeredToolbarCommands(excluding: controller.inputBarCommands).count)
    }

    private var locksPointer: Bool {
        isActive && controller.isPointerLockOn && pointerLockAvailable && !pointerLockPaused && !isEditingPortraitDeck && controller.pointerLockCanResume
            && (!isToolbarDocked || controller.isSystemPointerOverPicture)
    }
    #else
    @State private var showsPointerLockHint = false
    @State private var toolbarArea = CGSize.zero
    @State private var screenWidth: CGFloat = 0
    @State private var isDebugInfoExpanded = false
    @State private var isWindowToolbarVisible = true

    private var locksPointer: Bool {
        controller.isPointerLockOn && pointerLockAvailable && !pointerLockPaused
    }

    private var minimumWindowSize: CGSize {
        controller.pictureMatchesWindow ? VirtualDisplayMode.minimumWindowPoints : CGSize(width: 320, height: 200)
    }
    #endif

    private var pointerLockAvailable: Bool {
        SessionCommand.pointerLock.isOffered(by: controller) && controller.canLockPointer
    }

    private var pointerLockPaused: Bool {
        (controller.isToolbarVisible && !controller.isToolbarDocked) || controller.isZoomModeOn || !controller.isControlling
            || controller.isKeyboardVisible
            || controller.picture == .none
            || controller.isShowingResolution
            || controller.isCustomizingToolbar || controller.isEditingQuickInputs || controller.isShowingFileTransfers
            || controller.isPromptingUnlockPassword
            || controller.credentialPrompt != nil || controller.alert != nil
    }

    private var colorScheme: ColorScheme? {
        #if os(iOS)
        .dark
        #else
        controller.picture == .none ? .dark : nil
        #endif
    }

    init(controller: SessionController, hasOwnWindow: Bool = true, isSelectedTab: Bool? = nil, onClose: @escaping () -> Void) {
        self.controller = controller
        self.hasOwnWindow = hasOwnWindow
        self.isSelectedTab = isSelectedTab
        self.onClose = onClose
    }

    #if os(iOS)
    private var showsKeyboardBar: Bool {
        !controller.hasInputArea && !usesPortraitDock && KeyboardAccessoryBar.showsInSession && controller.keyboardDockMode != .hidden
    }

    private var showsDebugHUD: Bool {
        settings.showsDebugInfo && controller.phase.isActive
    }

    private var portraitDockLayout: PortraitDockLayoutState? {
        guard usesPortraitDock else { return nil }
        return PortraitDockMetrics.layout(
            totalSize: controller.sessionGeometry.size,
            bottomSafeArea: bottomSafeArea,
            isExpanded: settings.portraitDockExpanded,
            isKeyboardVisible: controller.isKeyboardVisible,
            softwareKeyboardHeight: controller.softwareKeyboardHeight,
            isControlling: controller.isControlling,
            keyboardDockMode: controller.keyboardDockMode
        )
    }

    private var biometricBannerTopInset: CGFloat {
        let base: CGFloat = 12
        let obstructions = controller.screenObstructions
        let topLimit = obstructions.areaHeight > 0 ? obstructions.areaHeight * 0.25 : 80
        let occlusionBottom = obstructions.occlusions
            .filter { $0.minY <= max(80, topLimit) }
            .map(\.maxY)
            .max() ?? 0
        let safeTop = safeAreaInsets.top > 0 ? safeAreaInsets.top + 6 : 0
        let topDockBottom = (dock?.edge == .top ? dock?.area.maxY : nil) ?? 0
        let containerHeight = portraitDockLayout?.screenHeight ?? inputLayout?.screenHeight ?? controller.sessionGeometry.size.height
        let effectiveHeight = containerHeight > 0 ? containerHeight : obstructions.areaHeight
        let rawInset = max(base, safeTop, occlusionBottom + 10, topDockBottom + base)
        if effectiveHeight > 0 {
            return min(rawInset, max(base, effectiveHeight - 120))
        }
        return rawInset
    }

    private var sessionSurface: some View {
        let portraitLayout = portraitDockLayout
        let split = portraitLayout == nil ? inputLayout : nil
        let inputToolbar = portraitLayout == nil && showsInputToolbar
        let offered = offeredToolbarCommands(excluding: controller.inputBarCommands)
        let plan = unifiedToolbarPlan(offered: offered, slots: toolbarSlots(offeredCount: offered.count))
        let isWaitingForFirstFrame = controller.picture == .none
        let screenHeight: CGFloat? = portraitLayout?.screenHeight ?? split?.screenHeight
        let scaleReferenceHeight: CGFloat? = portraitLayout?.unobscuredScreenHeight ?? split?.virtualDisplayHeight
        let stableVirtualArea: CGSize? = portraitLayout != nil ? SmartVirtualDisplayPolicy.portraitBaseLogicalSize : nil
        return Color.black
            .ignoresSafeArea()
            .overlay(alignment: .top) {
                screen(
                    virtualDisplayHeight: split?.virtualDisplayHeight,
                    stableVirtualDisplayArea: stableVirtualArea,
                    scaleReferenceHeight: scaleReferenceHeight,
                    showsStatusOverlay: !isWaitingForFirstFrame
                )
                    .ignoresSafeArea(portraitLayout == nil && split == nil ? .all : [])
                    .overlay(alignment: .top) {
                        SessionBiometricAndToastOverlay(
                            controller: controller,
                            topInset: biometricBannerTopInset
                        )
                    }
                    .overlay {
                        SessionDiagnosticOverlaysView(
                            controller: controller,
                            usesPortraitDock: usesPortraitDock,
                            hasPortraitLayout: portraitLayout != nil,
                            hasSplitLayout: split != nil,
                            screenHeight: screenHeight,
                            safeAreaInsets: safeAreaInsets,
                            toolbarItemWidth: toolbarItemWidth,
                            showsDebugHUD: showsDebugHUD
                        )
                    }
                    .overlay {
                        if !isWaitingForFirstFrame, portraitLayout == nil, isSelectedTab == nil, !inputToolbar {
                            Group {
                                if dock == nil {
                                    AnchoredFloatingRailView(
                                        controller: controller,
                                        plan: plan,
                                        onClose: controller.close,
                                        safeAreaInsets: safeAreaInsets
                                    )
                                } else {
                                    FloatingToolbar(controller: controller, plan: plan, dock: dock, closes: closesToolbar, onClose: controller.close)
                                }
                            }
                            .transition(.opacity)
                            .onGeometryChangeCompat(for: CGSize.self) { $0.size } action: { toolbarArea = $0 }
                            .ignoresSafeArea(
                                controller.isFullScreen && split == nil ? .container : [],
                                edges: showsKeyboardBar ? [.top, .horizontal] : .all
                            )
                        }
                    }
                    .animation(reduceMotion ? nil : .smoothCompat(duration: 0.22), value: isWaitingForFirstFrame)
                    .frame(height: screenHeight)
            }
            .overlay(alignment: .top) {
                if !isWaitingForFirstFrame {
                    if let portraitLayout {
                        portraitDockLowerArea(layout: portraitLayout)
                            .padding(.top, portraitLayout.screenHeight)
                            .transition(.opacity)
                    } else if let split {
                        lowerScreen(toolbar: inputToolbar ? plan : nil, topInset: split.inputInset)
                            .padding(.top, split.screenHeight)
                            .transition(.opacity)
                    }
                }
            }
            .overlay {
                if isWaitingForFirstFrame {
                    SessionStatusOverlay(controller: controller, onClose: controller.close)
                        .environment(\.colorScheme, .dark)
                        .ignoresSafeArea()
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .smoothCompat(duration: 0.22), value: isWaitingForFirstFrame)
            .ignoresSafeArea(.all)
            .background {
                FullScreenReader(isFullScreen: $controller.isFullScreen, safeAreaInsets: $safeAreaInsets)
                    .onGeometryChangeCompat(for: SessionGeometry.self) { proxy in
                        var geometry = SessionGeometry(size: proxy.size)
                        if #available(iOS 27.1, *) {
                            geometry.division = proxy.reservedRegions(kind: .division).first?.frame
                        }
                        return geometry
                    } action: { controller.sessionGeometry = $0 }
                    .ignoresSafeArea()
            }
    }

    @ViewBuilder
    private func portraitDockLowerArea(layout: PortraitDockLayoutState) -> some View {
        if layout.showsKeyboardAccessoryBar {
            VStack(spacing: 0) {
                KeyboardAccessoryBar(controller: controller, divided: true)
                    .frame(height: PortraitDockMetrics.keyboardAccessoryHeight)
            }
            .padding(.bottom, layout.effectiveBottomInset)
            .frame(maxWidth: .infinity)
            .frame(height: layout.dockHeight, alignment: .top)
            .background(Color(white: 0.065))
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 0.5)
            }
            .environment(\.colorScheme, .dark)
        } else {
            PortraitBottomDockView(
                controller: controller,
                isExpanded: settings.portraitDockExpanded,
                selectedTab: settings.portraitDockTab,
                bottomSafeArea: bottomSafeArea,
                onToggleExpanded: {
                    Self.clickFeedback.impactOccurred()
                    let nextExpanded = !settings.portraitDockExpanded
                    if !nextExpanded {
                        controller.invalidatePendingAppSearch()
                        controller.cancelRemoteSwitcherChordIfActive()
                    } else {
                        controller.releaseUIHeldModifiers()
                    }
                    withAnimation(reduceMotion ? nil : .smoothCompat(duration: 0.2)) {
                        settings.portraitDockExpanded = nextExpanded
                    }
                },
                onSelectTab: { tab in
                    guard settings.portraitDockTab != tab else { return }
                    Self.clickFeedback.impactOccurred()
                    if settings.portraitDockTab == .apps && tab != .apps {
                        controller.invalidatePendingAppSearch()
                        controller.cancelRemoteSwitcherChordIfActive()
                    }
                    withAnimation(reduceMotion ? nil : .smoothCompat(duration: 0.18)) {
                        settings.portraitDockTab = tab
                    }
                },
                onCustomize: {
                    Self.clickFeedback.impactOccurred()
                    controller.invalidatePendingAppSearch()
                    controller.cancelRemoteSwitcherChordIfActive()
                    controller.releaseUIHeldModifiers()
                    editingDeckSlot = nil
                    isEditingPortraitDeck = true
                },
                onClose: controller.close,
                controlsContent: {
                    compactPortraitControlGrid(tileHeight: layout.tileHeight)
                        .padding(.horizontal, 12)
                },
                trackpadContent: {
                    compactPortraitTrackpad(height: layout.bodyHeight)
                },
                appsContent: {
                    RemoteAppsView(
                        controller: controller,
                        onEditDeck: {
                            editingDeckSlot = nil
                            isEditingPortraitDeck = true
                        },
                        bodyHeight: layout.bodyHeight,
                        showsBackground: false,
                        showsHeaderEditButton: false
                    )
                    .padding(.horizontal, 12)
                },
                hudContent: {
                    EmptyView()
                }
            )
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(height: 0.5)
            }
            .environment(\.colorScheme, .dark)
        }
    }

    private func compactPortraitControlGrid(tileHeight: CGFloat) -> some View {
        let tiles = settings.portraitControlDeck(for: controller.info.platform)
        let inputs = quickInputs.inputs
        return VStack(spacing: PortraitDockMetrics.tileSpacing) {
            ForEach(0..<PortraitDockMetrics.gridRows, id: \.self) { row in
                HStack(spacing: PortraitDockMetrics.tileSpacing) {
                    ForEach(0..<PortraitDockMetrics.gridColumns, id: \.self) { col in
                        let index = row * PortraitDockMetrics.gridColumns + col
                        WithPerceptionTracking {
                            configuredDeckTile(tiles[index], index: index, quickInputs: inputs, fixedHeight: tileHeight)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func compactPortraitTrackpad(height: CGFloat) -> some View {
        precisionTrackpadSurface(height: height)
            .padding(.horizontal, 12)
    }

    private func precisionTrackpadSurface(height: CGFloat?) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return SessionTrackpad(controller: controller)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .frame(maxHeight: height == nil ? .infinity : nil)
            .background(Color(white: 0.115), in: shape)
            .clipShape(shape)
            .overlay {
                shape
                    .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }

    private var inputLayout: (screenHeight: CGFloat, virtualDisplayHeight: CGFloat?, inputInset: CGFloat)? {
        guard controller.hasInputArea else { return nil }
        let geometry = controller.sessionGeometry
        let rowInset = (KeyboardAccessoryBar.height - ToolbarLayout.itemSize) / 2
        if let fold = geometry.horizontalFold {
            if !showsInputToolbar, controller.softwareKeyboard == .withCandidates {
                return (fold.midY, nil, 0)
            }
            return (fold.maxY - rowInset, nil, rowInset)
        }
        let rows: CGFloat = showsInputToolbar ? 2 : 1
        let barHeight = rows * KeyboardAccessoryBar.height + rowInset
        let screenHeight = geometry.size.height - inputHeight(for: geometry.size.width) - barHeight
        let virtualDisplayHeight = geometry.size.height - baselineInputHeight(for: geometry.size.width) - barHeight
        return (max(0, screenHeight), max(0, virtualDisplayHeight), rowInset)
    }

    private func inputHeight(for width: CGFloat) -> CGFloat {
        if controller.softwareKeyboardHeight > 0 { return controller.softwareKeyboardHeight }
        return baselineInputHeight(for: width)
    }

    private func baselineInputHeight(for width: CGFloat) -> CGFloat {
        #if DEBUG
        if let input = controller.screen?.keyInput, input.embeddedKeyboardType != nil {
            return DuoKeyboard.keyAreaHeight(for: width) + (input.window?.safeAreaInsets.bottom ?? 0)
        }
        #endif
        // Before the first keyboard frame, use the 11-inch iPad's 340 pt docked keyboard at 834 pt wide.
        return UIDevice.current.userInterfaceIdiom == .pad ? (width * 340 / 834).rounded() : 291
    }

    private func lowerScreen(toolbar: ToolbarPlan?, topInset: CGFloat) -> some View {
        let onClose: (() -> Void)? = closesToolbar ? { controller.close() } : nil
        return VStack(spacing: 0) {
            if let toolbar {
                SessionCommandBar(controller: controller, plan: toolbar, style: .accessory, onClose: onClose)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .padding(.horizontal, ToolbarLayout.accessoryMargin)
                    .frame(height: KeyboardAccessoryBar.height)
            }
            lowerInput(keyboard: controller.softwareKeyboard)
        }
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(white: 0.065))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 0.5)
        }
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private func lowerInput(keyboard: SoftwareKeyboard?) -> some View {
        #if DEBUG
        if controller.isKeyboardVisible, let input = controller.screen?.keyInput, let keyboardType = input.embeddedKeyboardType {
            let composing = controller.isComposing
            DuoKeyboard(keyboardType: keyboardType, input: input, composing: composing)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    KeyboardAccessoryBar(controller: controller, divided: true, showsCandidates: composing, embedded: true)
                }
        } else {
            systemInputArea(keyboard: keyboard)
        }
        #else
        systemInputArea(keyboard: keyboard)
        #endif
    }

    private func systemInputArea(keyboard: SoftwareKeyboard?) -> some View {
        let folded = controller.sessionGeometry.horizontalFold != nil
        let compact = folded && keyboard == .withCandidates
        return VStack(spacing: 6) {
            if controller.isControlling || controller.isKeyboardVisible {
                KeyboardAccessoryBar(controller: controller, divided: true, compact: compact)
            }
            if showsPortraitDeck {
                portraitDeck
            }
        }
    }

    private static let clickFeedback = UIImpactFeedbackGenerator(style: .light)

    private var portraitDeck: some View {
        VStack(spacing: 8) {
            portraitDeckSwitcher
                .padding(.horizontal, 12)
            switch portraitDeckMode {
            case .controls:
                portraitControlGrid
                    .padding(.horizontal, 12)
                    .padding(.bottom, max(12, bottomSafeArea))
            case .trackpad:
                trackpad
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var portraitDeckSwitcher: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                portraitDeckSegment(title: "Controls", systemImage: "square.grid.2x2", mode: .controls)
                portraitDeckSegment(title: "Trackpad", systemImage: "rectangle.and.hand.point.up.left", mode: .trackpad)
            }
            .padding(3)
            .background(Color(white: 0.12), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            if portraitDeckMode == .controls {
                Button {
                    Self.clickFeedback.impactOccurred()
                    editingDeckSlot = nil
                    isEditingPortraitDeck = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.84))
                        .frame(width: 44, height: 44)
                        .background(Color(white: 0.14), in: Circle())
                        .overlay {
                            Circle()
                                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                                .allowsHitTesting(false)
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Customize 4×3 Panel")
            }
        }
    }

    private func portraitDeckSegment(title: LocalizedStringKey, systemImage: String, mode: PortraitDeckMode) -> some View {
        let isSelected = portraitDeckMode == mode
        return Button {
            guard portraitDeckMode != mode else { return }
            Self.clickFeedback.impactOccurred()
            withAnimation(reduceMotion ? nil : .smoothCompat(duration: 0.18)) {
                portraitDeckMode = mode
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.medium))
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
            }
            .foregroundStyle(.white.opacity(isSelected ? 0.98 : 0.64))
            .padding(.horizontal, 14)
            .frame(minHeight: 38)
            .background {
                if isSelected {
                    Capsule()
                        .fill(Color.white.opacity(0.18))
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                        }
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var portraitControlGrid: some View {
        let tiles = settings.portraitControlDeck(for: controller.info.platform)
        let inputs = quickInputs.inputs
        return VStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 8) {
                    ForEach(0..<4, id: \.self) { col in
                        let index = row * 4 + col
                        WithPerceptionTracking {
                            configuredDeckTile(tiles[index], index: index, quickInputs: inputs)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func configuredDeckTile(_ tile: PortraitDeckTile, index: Int, quickInputs: [QuickInput], fixedHeight: CGFloat? = nil) -> some View {
        let primaryModifier: ModifierKey = controller.info.platform == .pc ? .control : .command
        let isControlling = controller.isControlling
        let resolved = resolveDeckTile(tile, index: index, quickInputs: quickInputs, primaryModifier: primaryModifier, isControlling: isControlling)
        deckTile(
            title: resolved.title,
            systemImage: resolved.systemImage,
            accessibilityLabel: resolved.accessibilityLabel,
            disabled: resolved.disabled,
            isSubtleEmpty: resolved.isEmpty,
            fixedHeight: fixedHeight,
            action: resolved.action
        )
        .contextMenu {
            Button {
                editingDeckSlot = index
                isEditingPortraitDeck = true
            } label: {
                Label("Edit Tile…", systemImage: "slider.horizontal.3")
            }
        }
    }

    private struct ResolvedDeckTile {
        let title: String
        let systemImage: String
        let accessibilityLabel: String?
        let disabled: Bool
        let isEmpty: Bool
        let action: () -> Void
    }

    private func resolveDeckTile(
        _ tile: PortraitDeckTile,
        index: Int,
        quickInputs: [QuickInput],
        primaryModifier: ModifierKey,
        isControlling: Bool
    ) -> ResolvedDeckTile {
        let customLabel = tile.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayTitle = tile.displayTitle(quickInputs: quickInputs)
        switch tile.action {
        case .escapeKey:
            return ResolvedDeckTile(title: displayTitle, systemImage: "escape", accessibilityLabel: customLabel.isEmpty ? String(localized: "Escape") : customLabel, disabled: !isControlling, isEmpty: false) { controller.typeKey(.escape) }
        case .tabKey:
            return ResolvedDeckTile(title: displayTitle, systemImage: "arrow.right.to.line", accessibilityLabel: customLabel.isEmpty ? String(localized: "Tab") : customLabel, disabled: !isControlling, isEmpty: false) { controller.typeKey(.tab) }
        case .leftClick:
            return ResolvedDeckTile(title: displayTitle, systemImage: "cursorarrow.click", accessibilityLabel: customLabel.isEmpty ? String(localized: "Left Click") : customLabel, disabled: !isControlling, isEmpty: false) { controller.click(.primary) }
        case .rightClick:
            return ResolvedDeckTile(title: displayTitle, systemImage: "cursorarrow.click.2", accessibilityLabel: customLabel.isEmpty ? String(localized: "Right Click") : customLabel, disabled: !isControlling, isEmpty: false) { controller.click(.secondary) }
        case .returnKey:
            return ResolvedDeckTile(title: displayTitle, systemImage: "return", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { controller.typeKey(.returnKey) }
        case .deleteKey:
            return ResolvedDeckTile(title: displayTitle, systemImage: "delete.left", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { controller.typeKey(.backspace) }
        case .copy:
            return ResolvedDeckTile(title: displayTitle, systemImage: "doc.on.doc", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { sendDeckShortcut("c", modifier: primaryModifier) }
        case .paste:
            return ResolvedDeckTile(title: displayTitle, systemImage: "doc.on.clipboard", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { sendDeckShortcut("v", modifier: primaryModifier) }
        case .undo:
            return ResolvedDeckTile(title: displayTitle, systemImage: "arrow.uturn.backward", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { sendDeckShortcut("z", modifier: primaryModifier) }
        case .selectAll:
            return ResolvedDeckTile(title: displayTitle, systemImage: "checkmark.square", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { sendDeckShortcut("a", modifier: primaryModifier) }
        case .spotlight:
            return ResolvedDeckTile(title: displayTitle, systemImage: "magnifyingglass", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { controller.typeKey(.space, modifiers: [.command]) }
        case .missionControl:
            return ResolvedDeckTile(title: displayTitle, systemImage: "rectangle.3.group", accessibilityLabel: nil, disabled: !isControlling || !controller.canPerform(.missionControl), isEmpty: false) { controller.perform(.missionControl) }
        case .showDesktop:
            return ResolvedDeckTile(title: displayTitle, systemImage: "menubar.dock.rectangle", accessibilityLabel: nil, disabled: !isControlling || !controller.canPerform(.showDesktop), isEmpty: false) { controller.perform(.showDesktop) }
        case .unlockOrSwitch:
            if BiometricUnlock.canAuthenticate {
                let title = customLabel.isEmpty ? String(localized: "Unlock") : customLabel
                return ResolvedDeckTile(title: title, systemImage: BiometricUnlock.biometryKind.systemImage, accessibilityLabel: nil, disabled: !controller.canUnlockWithBiometrics || controller.isUnlockingWithBiometrics, isEmpty: false) { controller.unlockMacWithBiometrics(fromMenu: false) }
            } else {
                let title = customLabel.isEmpty ? String(localized: "Switch") : customLabel
                return ResolvedDeckTile(title: title, systemImage: "rectangle.on.rectangle", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { controller.typeKey(.tab, modifiers: [.command]) }
            }
        case .startMenu:
            return ResolvedDeckTile(title: displayTitle, systemImage: "magnifyingglass", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { controller.typeKey(.command) }
        case .switchApp:
            let modifier: ModifierKey = controller.info.platform == .pc ? .option : .command
            return ResolvedDeckTile(title: displayTitle, systemImage: "rectangle.on.rectangle", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { controller.typeKey(.tab, modifiers: [modifier]) }
        case .closeTab:
            return ResolvedDeckTile(title: displayTitle, systemImage: "xmark.square", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { sendDeckShortcut("w", modifier: primaryModifier) }
        case .pcDesktop:
            return ResolvedDeckTile(title: displayTitle, systemImage: "menubar.dock.rectangle", accessibilityLabel: nil, disabled: !isControlling, isEmpty: false) { sendDeckShortcut("d", modifier: .command) }
        case .openApp(let name, let symbol, let openDelayMs, let submitDelayMs):
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return ResolvedDeckTile(
                title: displayTitle,
                systemImage: symbol.isEmpty ? "app.fill" : symbol,
                accessibilityLabel: trimmedName.isEmpty ? nil : String(localized: "Open \(trimmedName)"),
                disabled: !isControlling || controller.secureInput || trimmedName.isEmpty,
                isEmpty: false
            ) {
                controller.openRemoteApp(named: trimmedName, openDelayMs: openDelayMs, submitDelayMs: submitDelayMs)
            }
        case .quickInput(let id):
            let matched = quickInputs.first(where: { $0.id == id })
            return ResolvedDeckTile(
                title: displayTitle,
                systemImage: "text.insert",
                accessibilityLabel: nil,
                disabled: !isControlling || matched == nil,
                isEmpty: false
            ) {
                if let matched { controller.perform(matched) }
            }
        case .empty:
            return ResolvedDeckTile(title: "", systemImage: "plus", accessibilityLabel: String(localized: "Configure Empty Slot"), disabled: false, isEmpty: true) {
                editingDeckSlot = index
                isEditingPortraitDeck = true
            }
        }
    }

    private func sendDeckShortcut(_ character: Character, modifier: ModifierKey) {
        guard let (key, shift) = MacKey.usKeystroke(for: character) else { return }
        var modifiers: Set<ModifierKey> = [modifier]
        if shift { modifiers.insert(.shift) }
        controller.typeKey(key, modifiers: modifiers)
    }

    private func deckTile(
        title: String,
        systemImage: String,
        accessibilityLabel: String? = nil,
        disabled: Bool,
        isSubtleEmpty: Bool = false,
        fixedHeight: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Button {
            Self.clickFeedback.impactOccurred()
            action()
        } label: {
            VStack(spacing: fixedHeight == nil ? 4 : 2) {
                Image(systemName: systemImage)
                    .font(.system(size: isSubtleEmpty ? 14 : 16, weight: .medium))
                    .foregroundStyle(.white.opacity(isSubtleEmpty ? 0.28 : (disabled ? 0.48 : 0.92)))
                if !title.isEmpty && (fixedHeight == nil || !dynamicTypeSize.isAccessibilitySize) {
                    Text(verbatim: title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(disabled ? 0.46 : 0.78))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: fixedHeight ?? 44, maxHeight: fixedHeight ?? .infinity)
            .background(isSubtleEmpty ? Color.white.opacity(0.04) : Color(white: 0.14), in: shape)
            .overlay {
                shape
                    .strokeBorder(Color.white.opacity(isSubtleEmpty ? 0.05 : 0.08), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
        }
        .buttonStyle(TrackpadClickButtonStyle(cornerRadius: 14))
        .disabled(disabled)
        .accessibilityLabel(Text(verbatim: accessibilityLabel ?? title))
    }

    private var trackpad: some View {
        precisionTrackpadSurface(height: nil)
            .padding(.horizontal, 12)
            .padding(.bottom, max(12, bottomSafeArea))
    }

    var body: some View {
        WithPerceptionTracking {
            sessionSurface
                .onGeometryChangeCompat(for: CGFloat.self) { proxy in
                    proxy.size.width - proxy.safeAreaInsets.leading - proxy.safeAreaInsets.trailing
                } action: { width in
                    tabBarWidth = width
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showsKeyboardBar {
                        KeyboardAccessoryBar(controller: controller)
                    }
                }
                .preferredColorScheme(isActive ? colorScheme : nil)
                .statusBarHidden(controller.isFullScreen)
                .persistentSystemOverlaysCompat(controller.isFullScreen ? .hidden : .automatic)
                .defersSystemGesturesCompat(on: isActive && controller.isControlling ? .all : [])
                .background { PointerLockRequest(locked: locksPointer) }
                .onChangeCompat(of: controller.touchesNatively) {
                    controller.updatePointerForTouchMode()
                }
                .onChangeCompat(of: pointerLockAvailable) { available in
                    controller.pointerLockAvailabilityDidChange(available)
                }
                .onChangeCompat(of: pointerLockPaused) { paused in
                    if !paused, !controller.pointerLockCanResume { controller.setPointerLock(false) }
                }
                .background {
                    if isActive {
                        Color.clear.focusedSceneValue(\.sessionController, controller)
                    }
                }
                .onChangeCompat(of: showsDebugHUD, initial: true) { visible in
                    controller.setDebugOverlayVisible(visible)
                    if !visible {
                        controller.debugOverlaySize = .zero
                    }
                }
                .onChangeCompat(of: controller.isKeyboardVisible) { visible in
                    if visible {
                        controller.invalidatePendingAppSearch()
                        controller.cancelRemoteSwitcherChordIfActive()
                        controller.releaseUIHeldModifiers()
                    }
                }
                .onChangeCompat(of: usesPortraitDock) { isPortrait in
                    if isPortrait {
                        controller.local.isShowingIPadAppsPopover = false
                    }
                    controller.invalidatePendingAppSearch()
                    controller.cancelRemoteSwitcherChordIfActive()
                    controller.releaseUIHeldModifiers()
                }
                .onChangeCompat(of: isEditingPortraitDeck) { editing in
                    if editing {
                        controller.invalidatePendingAppSearch()
                        controller.cancelRemoteSwitcherChordIfActive()
                        controller.releaseUIHeldModifiers()
                    }
                }
                .onDisappear {
                    controller.setDebugOverlayVisible(false)
                    controller.debugOverlaySize = .zero
                    controller.invalidatePendingAppSearch()
                    controller.cancelRemoteSwitcherChordIfActive()
                    controller.releaseUIHeldModifiers()
                }
                .popover(
                    isPresented: Binding(
                        get: { !usesPortraitDock && controller.local.isShowingIPadAppsPopover },
                        set: { presented in
                            controller.local.isShowingIPadAppsPopover = presented
                            if !presented {
                                controller.invalidatePendingAppSearch()
                                controller.cancelRemoteSwitcherChordIfActive()
                            }
                        }
                    )
                ) {
                    RemoteAppsView(
                        controller: controller,
                        onEditDeck: {
                            controller.invalidatePendingAppSearch()
                            controller.cancelRemoteSwitcherChordIfActive()
                            controller.local.isShowingIPadAppsPopover = false
                            editingDeckSlot = nil
                            isEditingPortraitDeck = true
                        },
                        bodyHeight: nil,
                        showsBackground: true
                    )
                    .popoverOnCompact()
                    .onDisappear {
                        controller.invalidatePendingAppSearch()
                        controller.cancelRemoteSwitcherChordIfActive()
                    }
                }
                .sheet(isPresented: $controller.isCustomizingToolbar) {
                    WithPerceptionTracking {
                        FloatingToolbarCustomizationSheet(
                            controller: controller,
                            slots: toolbarSlots,
                            excluding: controller.inputBarCommands
                        )
                    }
                }
                .sheet(isPresented: $controller.isShowingFileTransfers) {
                    WithPerceptionTracking {
                        FileTransfersSheet(controller: controller)
                    }
                }
                .sheet(isPresented: $isEditingPortraitDeck) {
                    WithPerceptionTracking {
                        PortraitDeckEditor(platform: controller.info.platform, initialSlotIndex: editingDeckSlot)
                    }
                }
                .sheet(isPresented: $controller.isEditingQuickInputs) {
                    NavigationStackCompat {
                        QuickInputView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    CloseButton { controller.isEditingQuickInputs = false }
                                }
                            }
                    }
                }
                .sheet(isPresented: $controller.isPromptingUnlockPassword) {
                    UnlockPasswordSheet(
                        computerName: controller.title,
                        canSave: controller.currentBiometricCredentialBinding() != nil,
                        legacyMigrationConsent: controller.pendingLegacyMigrationConsent,
                        onConfirmLegacyMigration: { token in
                            controller.confirmLegacyUnlockPasswordMigration(token: token)
                        },
                        onUseNormalKeyboard: {
                            controller.openNormalRemoteKeyboardForManualUnlock(afterSheetDismiss: true)
                        }
                    ) { password, remember in
                        controller.submitUnlockPassword(password, remember: remember)
                    } onCancel: {
                        controller.isPromptingUnlockPassword = false
                    }
                }
                .modifier(SessionLifecycle(controller: controller, onClose: onClose))
                .onChangeCompat(of: isToolbarDocked, initial: true) { docked in
                    controller.isToolbarDocked = docked
                }
                .onChangeCompat(of: isSelectedTab) { isSelected in
                    if isSelected == false {
                        controller.sceneDidEnterBackground()
                    } else {
                        controller.sceneDidBecomeActive()
                        controller.screen?.takeKeyFocus()
                    }
                }
                .onChangeCompat(of: scenePhase) { phase in
                    guard isActive else { return }
                    switch phase {
                    case .background: controller.sceneDidEnterBackground()
                    case .inactive: ClipboardAccess.shared.sceneDidBecomeInactive()
                    case .active: controller.sceneDidBecomeActive()
                    @unknown default: break
                    }
                }
        }
    }
    #else
    private func usesTitlebarDebugInfo(dock: ToolbarDock?, commandCount: Int) -> Bool {
        guard settings.showsDebugInfo,
              controller.phase.isActive,
              !controller.isFullScreen,
              dock == nil,
              isWindowToolbarVisible
        else { return false }
        let width = screenWidth > 0 ? screenWidth : toolbarArea.width
        guard width > 0 else { return false }
        let titleReserve: CGFloat = controller.mode == .observe ? 360 : 320
        let controlsReserve = CGFloat(commandCount + 1) * 40
        let readoutReserve: CGFloat = 150
        return width >= titleReserve + controlsReserve + readoutReserve
    }

    private func macTopBannerInset(dock: ToolbarDock?) -> CGFloat {
        let base: CGFloat = 12
        let topDockBottom = (dock?.edge == .top ? dock?.area.maxY : nil) ?? 0
        let width = screenWidth > 0 ? screenWidth : toolbarArea.width
        let debugClearance: CGFloat = (settings.showsDebugInfo && controller.phase.isActive && controller.debugOverlaySize.height > 0 && width > 0 && width < 760)
            ? controller.debugOverlaySize.height + 16
            : 0
        return max(base, topDockBottom + base, debugClearance)
    }

    var body: some View {
        let dock = controller.isFullScreen ? nil : self.dock
        let dockSlots = dock.map { ToolbarLayout.capsuleSlots(width: $0.length, itemWidth: toolbarItemWidth) }
        let plan = ToolbarLayout.layout(for: controller).plan(for: controller, slots: dockSlots)
        let showsDebug = settings.showsDebugInfo && controller.phase.isActive
        let inTitlebar = usesTitlebarDebugInfo(dock: dock, commandCount: plan.inBar.count)
        let showsDebugOverlay = showsDebug && (!inTitlebar || isDebugInfoExpanded)
        let placement = controller.isFullScreen
            ? MacSessionPanelPlacement(
                size: toolbarArea,
                anchor: settings.floatingToolbarAnchor,
                commandCount: plan.inBar.count,
                obstructions: controller.screenObstructions
            ) : nil
        screen
            .onGeometryChangeCompat(for: CGFloat.self) { $0.size.width } action: { screenWidth = $0 }
            .background(Color.black)
            .background(WindowToolbarVisibilityReader(isVisible: $isWindowToolbarVisible))
            .overlay(alignment: .topTrailing) {
                if showsDebugOverlay {
                    DebugInfoView(
                        controller: controller,
                        externalExpanded: $isDebugInfoExpanded,
                        managesVisibility: false,
                        showsCompactPill: !inTitlebar,
                        maxHeight: max(180, toolbarArea.height > 0 ? toolbarArea.height - 44 : 460)
                    )
                    .padding(8)
                }
            }
            .onChangeCompat(of: showsDebug, initial: true) { visible in
                controller.setDebugOverlayVisible(visible)
                if !visible {
                    isDebugInfoExpanded = false
                    controller.debugOverlaySize = .zero
                }
            }
            .onChangeCompat(of: showsDebugOverlay) { visible in
                if !visible {
                    controller.debugOverlaySize = .zero
                }
            }
            .onDisappear {
                controller.setDebugOverlayVisible(false)
                controller.debugOverlaySize = .zero
            }
            .overlay {
                if let placement {
                    MacSessionPanel(controller: controller, commands: plan.inBar, placement: placement, size: toolbarArea)
                        .onGeometryChangeCompat(for: CGSize.self) { $0.size } action: { toolbarArea = $0 }
                        .ignoresSafeArea()
                } else if let dock {
                    FloatingToolbar(controller: controller, plan: plan, dock: dock, closes: false, onClose: controller.close)
                }
            }
            .onChangeCompat(of: dock != nil, initial: true) { docked in
                controller.isToolbarDocked = docked
            }
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    if showsPointerLockHint {
                        Text("Press \(EventModifiers(KeyShortcuts.shared.pointerRelease).symbols) to release the pointer")
                            .font(.callout)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                    GlassEffectContainerCompat(spacing: 8) {
                        let status = controller.biometricUnlockStatusMessage
                        let isSuccessConfirmation = BiometricUnlockBottomStatusPill.successKind(for: status) != nil
                        if isSuccessConfirmation, let status {
                            BiometricUnlockBottomStatusPill(
                                message: status,
                                isWorking: false
                            )
                            .glassEffectIDCompat("biometricPrimaryPill", in: biometricGlassNamespace)
                            .transition(.scale(scale: 0.90, anchor: .top).combined(with: .opacity))
                        } else if controller.showsBiometricUnlockBanner {
                            BiometricUnlockBottomBanner(
                                controller: controller,
                                glassNamespace: biometricGlassNamespace
                            )
                            .transition(.move(edge: .top).combined(with: .opacity))
                        } else if let status {
                            let working = controller.isUnlockingWithBiometrics || controller.isWakeDisplayWaiting
                            let canOpenKeyboard = controller.isControlling && controller.phase == .connected && !working && !controller.isBiometricPasswordSubmitted
                            BiometricUnlockBottomStatusPill(
                                message: status,
                                isWorking: working,
                                onCancel: working ? { controller.cancelBiometricAuth() } : nil,
                                onUseNormalKeyboard: canOpenKeyboard ? { controller.openNormalRemoteKeyboardForManualUnlock() } : nil
                            )
                            .glassEffectIDCompat("biometricPrimaryPill", in: biometricGlassNamespace)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    if ScreenshotToastCenter.shared.screenshot(for: controller) != nil {
                        ScreenshotToastView(controller: controller)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .padding(.top, macTopBannerInset(dock: dock))
                .padding(.horizontal, 16)
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: controller.showsBiometricUnlockBanner)
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: controller.biometricUnlockStatusMessage)
            .animation(.spring(response: 0.32, dampingFraction: 0.85), value: ScreenshotToastCenter.shared.screenshot(for: controller)?.id)
            .frame(minWidth: minimumWindowSize.width, minHeight: minimumWindowSize.height)
            .navigationTitle(controller.title)
            .navigationSubtitle(controller.mode == .observe ? String(localized: "Observing") : "")
            .toolbar {
                if dock == nil {
                    SessionWindowToolbar(
                        controller: controller,
                        commands: plan.inBar,
                        showsTitlebarDebugInfo: inTitlebar,
                        isDebugInfoExpanded: $isDebugInfoExpanded
                    )
                }
            }
            .sheet(isPresented: $controller.isCustomizingToolbar) {
                CustomizeToolbarView(controller: controller, slots: placement?.slots ?? dockSlots)
            }
            .sheet(isPresented: $controller.isShowingFileTransfers) {
                WithPerceptionTracking {
                    FileTransfersSheet(controller: controller)
                }
            }
            .preferredColorScheme(colorScheme)
            .onChange(of: locksPointer, initial: true) { _, locks in
                controller.screen?.setLocksPointer(locks)
            }
            .task(id: controller.isPointerLocked) {
                guard controller.isPointerLocked else {
                    showsPointerLockHint = false
                    return
                }
                withAnimation { showsPointerLockHint = true }
                do {
                    try await Task.sleep(seconds: 3)
                } catch { return }
                withAnimation { showsPointerLockHint = false }
            }
            .focusedSceneValue(\.sessionController, controller)
            .sheet(isPresented: $controller.isPromptingUnlockPassword) {
                UnlockPasswordSheet(
                    computerName: controller.title,
                    canSave: controller.currentBiometricCredentialBinding() != nil,
                    legacyMigrationConsent: controller.pendingLegacyMigrationConsent,
                    onConfirmLegacyMigration: { token in
                        controller.confirmLegacyUnlockPasswordMigration(token: token)
                    },
                    onUseNormalKeyboard: {
                        controller.openNormalRemoteKeyboardForManualUnlock(afterSheetDismiss: true)
                    }
                ) { password, remember in
                    controller.submitUnlockPassword(password, remember: remember)
                } onCancel: {
                    controller.isPromptingUnlockPassword = false
                }
            }
            .modifier(SessionLifecycle(controller: controller, onClose: onClose))
    }
    #endif

    #if os(iOS)
    private func screen(
        virtualDisplayHeight: CGFloat?,
        stableVirtualDisplayArea: CGSize? = nil,
        scaleReferenceHeight: CGFloat? = nil,
        showsStatusOverlay: Bool = true
    ) -> some View {
        screenContent(
            RemoteScreenView(
                controller: controller,
                virtualDisplayHeight: virtualDisplayHeight,
                stableVirtualDisplayArea: stableVirtualDisplayArea,
                scaleReferenceHeight: scaleReferenceHeight
            ),
            showsStatusOverlay: showsStatusOverlay
        )
    }
    #else
    private var screen: some View {
        screenContent(RemoteScreenView(controller: controller))
    }
    #endif

    private func screenContent(_ remoteScreen: RemoteScreenView, showsStatusOverlay: Bool = true) -> some View {
        ZStack {
            remoteScreen
            if controller.dropTarget == .desktop {
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(Color.accentColor, lineWidth: 4)
                    .overlay {
                        Label("Send to Desktop", systemImage: "arrow.up.doc")
                            .font(.headline)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 14)
                            .glassEffectCompat(in: Capsule())
                    }
                    .allowsHitTesting(false)
            }
            if showsStatusOverlay {
                SessionStatusOverlay(controller: controller, onClose: controller.close)
                    .environment(\.colorScheme, .dark)
            }
        }
    }
}

private struct UnlockPasswordSheet: View {
    let computerName: String
    let canSave: Bool
    var onConfirmLegacyMigration: ((LegacyMigrationConsentToken) -> Void)?
    var onUseNormalKeyboard: (() -> Void)?
    let onSubmit: (String, Bool) -> Void
    let onCancel: () -> Void

    @State private var frozenLegacyMigrationConsent: LegacyMigrationConsentToken?
    @State private var password = ""
    @State private var remember = true
    @FocusState private var isPasswordFocused: Bool

    init(
        computerName: String,
        canSave: Bool,
        legacyMigrationConsent: LegacyMigrationConsentToken? = nil,
        onConfirmLegacyMigration: ((LegacyMigrationConsentToken) -> Void)? = nil,
        onUseNormalKeyboard: (() -> Void)? = nil,
        onSubmit: @escaping (String, Bool) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.computerName = computerName
        self.canSave = canSave
        self._frozenLegacyMigrationConsent = State(initialValue: legacyMigrationConsent)
        self.onConfirmLegacyMigration = onConfirmLegacyMigration
        self.onUseNormalKeyboard = onUseNormalKeyboard
        self.onSubmit = onSubmit
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationStackCompat {
            SheetForm(Text("Unlock “\(computerName)”")) {
                if let token = frozenLegacyMigrationConsent, let onConfirmLegacyMigration {
                    Section {
                        Button("Use Saved Password for \(token.binding.username) on \(token.computerName)") {
                            onConfirmLegacyMigration(token)
                        }
                    } footer: {
                        Text("An older saved password exists for this Mac. Confirm to link it to this verified host and account.")
                    }
                }
                Section {
                    SecureField("Mac Login Password", text: $password)
                        .textContentType(.password)
                        .focused($isPasswordFocused)
                        .onSubmit(submit)
                    if canSave {
                        Toggle("Save in Keychain", isOn: $remember)
                    }
                } footer: {
                    Text("Used to unlock the Mac lock screen after biometric authentication.")
                }
                if let onUseNormalKeyboard {
                    Section {
                        Button {
                            onUseNormalKeyboard()
                        } label: {
                            Label(
                                String(localized: "Type with Keyboard", table: "LocalOptimizations"),
                                systemImage: "keyboard"
                            )
                        }
                    } footer: {
                        Text(String(localized: "Opens the normal remote keyboard so you can tap the password field and type directly.", table: "LocalOptimizations"))
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel, action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Unlock", role: .confirmCompat, action: submit)
                        .disabled(password.isEmpty)
                }
            }
            #if os(macOS)
            .frame(width: 380)
            .fixedSize(horizontal: false, vertical: true)
            #endif
        }
        .phonePresentationDetents([.medium])
        .onAppear {
            isPasswordFocused = true
        }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        onSubmit(password, canSave && remember)
    }
}

#if os(iOS)
private struct SessionBiometricAndToastOverlay: View {
    let controller: SessionController
    let topInset: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var biometricGlassNamespace

    var body: some View {
        WithPerceptionTracking {
            let status = controller.biometricUnlockStatusMessage
            let isSuccessConfirmation = BiometricUnlockBottomStatusPill.successKind(for: status) != nil
            let toastID = ScreenshotToastCenter.shared.screenshot(for: controller)?.id
            VStack(spacing: 8) {
                GlassEffectContainerCompat(spacing: 8) {
                    if isSuccessConfirmation, let status {
                        BiometricUnlockBottomStatusPill(
                            message: status,
                            isWorking: false
                        )
                        .glassEffectIDCompat("biometricPrimaryPill", in: biometricGlassNamespace)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .scale(scale: 0.90, anchor: .top).combined(with: .opacity)
                        )
                    } else if controller.showsBiometricUnlockBanner {
                        BiometricUnlockBottomBanner(
                            controller: controller,
                            glassNamespace: biometricGlassNamespace
                        )
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .move(edge: .top).combined(with: .opacity)
                        )
                    } else if let status {
                        let working = controller.isUnlockingWithBiometrics || controller.isWakeDisplayWaiting
                        let canOpenKeyboard = controller.isControlling && controller.phase == .connected && !working && !controller.isBiometricPasswordSubmitted && !controller.isKeyboardVisible
                        BiometricUnlockBottomStatusPill(
                            message: status,
                            isWorking: working,
                            onCancel: working ? { controller.cancelBiometricAuth() } : nil,
                            onUseNormalKeyboard: canOpenKeyboard ? { controller.openNormalRemoteKeyboardForManualUnlock() } : nil
                        )
                        .glassEffectIDCompat("biometricPrimaryPill", in: biometricGlassNamespace)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .move(edge: .top).combined(with: .opacity)
                        )
                    }
                }
                if toastID != nil {
                    ScreenshotToastView(controller: controller)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, topInset)
            .padding(.horizontal, 16)
            .animation(
                reduceMotion ? .easeInOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 0.86),
                value: controller.showsBiometricUnlockBanner
            )
            .animation(
                reduceMotion ? .easeInOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 0.86),
                value: status
            )
            .animation(.spring(response: 0.32, dampingFraction: 0.85), value: toastID)
        }
    }
}

private struct SessionDiagnosticOverlaysView: View {
    let controller: SessionController
    let usesPortraitDock: Bool
    let hasPortraitLayout: Bool
    let hasSplitLayout: Bool
    let screenHeight: CGFloat?
    let safeAreaInsets: DiagnosticEdgeInsets
    let toolbarItemWidth: CGFloat
    let showsDebugHUD: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHUDExpanded = false
    @AppStorage("diagnosticPanelLandscapeX") private var diagnosticLandscapeX: Double = -1
    @AppStorage("diagnosticPanelLandscapeY") private var diagnosticLandscapeY: Double = -1
    @AppStorage("diagnosticPanelPortraitX") private var diagnosticPortraitX: Double = -1
    @AppStorage("diagnosticPanelPortraitY") private var diagnosticPortraitY: Double = -1
    @AppStorage("compactDiagnosticHUDLandscapeX") private var compactHUDLandscapeX: Double = -1
    @AppStorage("compactDiagnosticHUDLandscapeY") private var compactHUDLandscapeY: Double = -1
    @AppStorage("compactDiagnosticHUDPortraitX") private var compactHUDPortraitX: Double = -1
    @AppStorage("compactDiagnosticHUDPortraitY") private var compactHUDPortraitY: Double = -1
    @GestureState private var compactHUDTranslation: CGSize = .zero
    @State private var diagnosticDragStart: CGPoint? = nil
    @State private var diagnosticDragOffset: CGSize = .zero
    private let settings = AppSettings.shared

    private var bottomSafeArea: CGFloat { safeAreaInsets.bottom }

    private func diagnosticPreference(isPortrait: Bool) -> DiagnosticUnitPoint? {
        let x = isPortrait ? diagnosticPortraitX : diagnosticLandscapeX
        let y = isPortrait ? diagnosticPortraitY : diagnosticLandscapeY
        guard x >= 0, y >= 0, x.isFinite, y.isFinite else { return nil }
        return DiagnosticUnitPoint(x: CGFloat(x), y: CGFloat(y))
    }

    private func compactHUDPreference(isPortrait: Bool) -> DiagnosticUnitPoint? {
        let x = isPortrait ? compactHUDPortraitX : compactHUDLandscapeX
        let y = isPortrait ? compactHUDPortraitY : compactHUDLandscapeY
        guard x >= 0, y >= 0, x.isFinite, y.isFinite else { return nil }
        return DiagnosticUnitPoint(x: CGFloat(x), y: CGFloat(y))
    }

    private func saveCompactHUD(translation: CGSize, input: DiagnosticPanelPlacementInput, size: CGSize, isPortrait: Bool) {
        let existing = compactHUDPreference(isPortrait: isPortrait)
        let frame = DiagnosticPanelLayout.compactHUDFrame(
            input: input, panelSize: size, preference: existing, translation: translation
        )
        let travel = DiagnosticPanelLayout.dragTravel(input: input, panelSize: size)
        let point = DiagnosticPanelLayout.savedCompactHUDPreference(origin: frame.origin, travel: travel, existing: existing)
        if isPortrait {
            compactHUDPortraitX = Double(point.x)
            compactHUDPortraitY = Double(point.y)
        } else {
            compactHUDLandscapeX = Double(point.x)
            compactHUDLandscapeY = Double(point.y)
        }
    }

    private func floatingDiagnosticFrame(input: DiagnosticPanelPlacementInput, placement: DiagnosticPanelPlacementResult, isPortrait: Bool, compactHUDFrame: CGRect? = nil) -> CGRect {
        let travel = DiagnosticPanelLayout.dragTravel(input: input, panelSize: placement.frame.size)
        guard let start = diagnosticDragStart ?? diagnosticPreference(isPortrait: isPortrait).map({ DiagnosticPanelLayout.dragOrigin($0, travel: travel) }) else {
            if let compactHUDFrame {
                return DiagnosticPanelLayout.expandedHUDFrame(input: input, compactFrame: compactHUDFrame, defaultFrame: placement.frame)
            }
            return placement.frame
        }
        return DiagnosticPanelLayout.dragFrame(
            origin: CGPoint(x: start.x + diagnosticDragOffset.width, y: start.y + diagnosticDragOffset.height),
            input: input, defaultFrame: placement.frame
        )
    }

    private func moveDiagnosticPanel(translation: CGSize, ended: Bool, input: DiagnosticPanelPlacementInput, placement: DiagnosticPanelPlacementResult, isPortrait: Bool, compactHUDFrame: CGRect? = nil) {
        let start = diagnosticDragStart ?? floatingDiagnosticFrame(input: input, placement: placement, isPortrait: isPortrait, compactHUDFrame: compactHUDFrame).origin
        diagnosticDragStart = start
        diagnosticDragOffset = translation
        if ended {
            let frame = floatingDiagnosticFrame(input: input, placement: placement, isPortrait: isPortrait)
            let preference = DiagnosticPanelLayout.dragPreference(frame.origin, travel: DiagnosticPanelLayout.dragTravel(input: input, panelSize: frame.size))
            if isPortrait {
                diagnosticPortraitX = Double(preference.x)
                diagnosticPortraitY = Double(preference.y)
            } else {
                diagnosticLandscapeX = Double(preference.x)
                diagnosticLandscapeY = Double(preference.y)
            }
            diagnosticDragStart = nil
            diagnosticDragOffset = .zero
        }
    }

    var body: some View {
        WithPerceptionTracking {
            if showsDebugHUD {
                activeOverlays
            } else {
                Color.clear
                    .allowsHitTesting(false)
            }
        }
        .onChangeCompat(of: showsDebugHUD) { visible in
            if !visible {
                isHUDExpanded = false
                diagnosticDragStart = nil
                diagnosticDragOffset = .zero
            }
        }
    }

    private var activeOverlays: some View {
        let fullSize = controller.sessionGeometry.size
        let floatingDiagnostics = !usesPortraitDock && fullSize.width > 0 && fullSize.height > 0
            && (fullSize.width > fullSize.height || UIDevice.current.userInterfaceIdiom == .pad)
        let containerSize = CGSize(width: fullSize.width, height: min(fullSize.height, screenHeight ?? fullSize.height))
        let diagnosticPortrait = fullSize.width <= fullSize.height
        let diagnosticInput = DiagnosticPanelPlacementInput(
            containerSize: containerSize,
            safeAreaInsets: safeAreaInsets,
            panelSize: CGSize(
                width: containerSize.width < 700
                    ? DiagnosticPanelLayout.defaultPanelWidthCompact
                    : DiagnosticPanelLayout.defaultPanelWidthLandscape,
                height: min(390, max(DiagnosticPanelLayout.minimumPanelHeight, containerSize.height - 64))
            ),
            isPortrait: false,
            isRemoteMac: controller.info.platform == .mac,
            topRightCornerRadius: controller.screenObstructions.topRight,
            bottomRightCornerRadius: controller.screenObstructions.bottomRight,
            occlusions: controller.screenObstructions.occlusions,
            toolbarHandleFrame: controller.toolbarHandleFrame,
            toolbarBarFrame: controller.isToolbarVisible ? controller.toolbarBarFrame : nil,
            bottomInset: 0
        )
        let diagnosticPlacement = floatingDiagnostics ? DiagnosticPanelLayout.resolve(diagnosticInput) : nil
        let canShowFloatingDiagnostic = diagnosticPlacement.map {
            $0.frame.width >= DiagnosticPanelLayout.minimumPanelWidth && $0.frame.height >= 200
        } ?? false
        let compactHUDIconOnly = BottomHUDFormatter.usesCompactIconOnly(availableWidth: fullSize.width)
            || dynamicTypeSize.isAccessibilitySize
        let compactHUDSize = CGSize(width: compactHUDIconOnly ? 44 : BottomHUDView.labeledMinimumWidth, height: 44)
        let compactHUDTravel = DiagnosticPanelLayout.dragTravel(input: diagnosticInput, panelSize: compactHUDSize)
        let usesMovableCompactHUD = UIDevice.current.userInterfaceIdiom == .pad && !hasPortraitLayout
            && compactHUDTravel.maxX + compactHUDSize.width + safeAreaInsets.trailing <= containerSize.width + 0.5
            && compactHUDTravel.maxY + compactHUDSize.height + safeAreaInsets.bottom <= containerSize.height + 0.5
        let compactHUDFrame = usesMovableCompactHUD
            ? DiagnosticPanelLayout.compactHUDFrame(
                input: diagnosticInput, panelSize: compactHUDSize,
                preference: compactHUDPreference(isPortrait: diagnosticPortrait)
            ) : nil
        let draggedCompactHUDFrame = usesMovableCompactHUD
            ? DiagnosticPanelLayout.compactHUDFrame(
                input: diagnosticInput, panelSize: compactHUDSize,
                preference: compactHUDPreference(isPortrait: diagnosticPortrait), translation: compactHUDTranslation
            ) : nil

        return Color.clear
            .allowsHitTesting(false)
            .overlay(alignment: .bottom) {
                if hasPortraitLayout {
                    HStack {
                        Spacer(minLength: 0)
                        BottomHUDView(
                            controller: controller,
                            isExpanded: $isHUDExpanded,
                            isCompactIconOnly: false,
                            availableWidth: fullSize.width,
                            style: .minimalStrip
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !hasPortraitLayout, !usesMovableCompactHUD {
                    let rightOffset: CGFloat = (canShowFloatingDiagnostic && settings.floatingToolbarAnchor.edge == .right)
                        ? (toolbarItemWidth + ToolbarLayout.floatingMargin + 10)
                        : 0
                    BottomHUDView(
                        controller: controller,
                        isExpanded: $isHUDExpanded,
                        isCompactIconOnly: BottomHUDFormatter.usesCompactIconOnly(availableWidth: fullSize.width),
                        availableWidth: fullSize.width,
                        presentsPopover: !canShowFloatingDiagnostic
                    )
                    .padding(.trailing, 12 + rightOffset)
                    .padding(.bottom, !hasSplitLayout ? max(10, bottomSafeArea + 6) : 8)
                }
            }
            .overlay(alignment: .topLeading) {
                if let draggedCompactHUDFrame, usesMovableCompactHUD, !(isHUDExpanded && canShowFloatingDiagnostic) {
                    BottomHUDView(
                        controller: controller,
                        isExpanded: $isHUDExpanded,
                        isCompactIconOnly: compactHUDIconOnly,
                        availableWidth: fullSize.width,
                        presentsPopover: !canShowFloatingDiagnostic
                    )
                    .frame(width: compactHUDSize.width, height: compactHUDSize.height, alignment: .topLeading)
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 8, coordinateSpace: .global)
                            .updating($compactHUDTranslation) { value, state, _ in state = value.translation }
                            .onEnded { value in
                                saveCompactHUD(translation: value.translation, input: diagnosticInput, size: compactHUDSize, isPortrait: diagnosticPortrait)
                            }
                    )
                    .accessibilityHint(Text("Drag to reposition the diagnostics readout"))
                    .offset(x: draggedCompactHUDFrame.minX, y: draggedCompactHUDFrame.minY)
                }
            }
            .overlay(alignment: .topLeading) {
                if canShowFloatingDiagnostic, let placement = diagnosticPlacement, isHUDExpanded {
                    let frame = floatingDiagnosticFrame(input: diagnosticInput, placement: placement, isPortrait: diagnosticPortrait, compactHUDFrame: compactHUDFrame)
                    let transition: AnyTransition = reduceMotion
                        ? .opacity
                        : .scale(scale: 0.92, anchor: UnitPoint(x: placement.anchorUnitPoint.x, y: placement.anchorUnitPoint.y))
                            .combined(with: .opacity)
                    DebugInfoView(
                        controller: controller,
                        externalExpanded: $isHUDExpanded,
                        managesVisibility: false,
                        showsCompactPill: false,
                        maxWidth: max(1, placement.frame.width - 20),
                        maxHeight: placement.frame.height - 12,
                        onHeaderDrag: { translation, ended in
                            moveDiagnosticPanel(translation: translation, ended: ended, input: diagnosticInput, placement: placement, isPortrait: diagnosticPortrait, compactHUDFrame: compactHUDFrame)
                        }
                    )
                    .offset(x: frame.minX, y: frame.minY)
                    .transition(transition)
                    .onDisappear {
                        diagnosticDragStart = nil
                        diagnosticDragOffset = .zero
                    }
                    .onChangeCompat(of: containerSize) { _ in
                        diagnosticDragStart = nil
                        diagnosticDragOffset = .zero
                    }
                }
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.22), value: isHUDExpanded)
    }
}

private struct TrackpadClickButtonStyle: ButtonStyle {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(cornerRadius: CGFloat = 14) {
        self.cornerRadius = cornerRadius
    }

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        configuration.label
            .overlay {
                shape
                    .fill(Color.white.opacity(configuration.isPressed ? 0.10 : 0))
                    .allowsHitTesting(false)
            }
            .clipShape(shape)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.97 : 1)
            .animation(
                reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.14),
                value: configuration.isPressed
            )
    }
}

nonisolated struct SessionGeometry: Equatable {
    var size: CGSize = .zero
    var division: CGRect?

    var horizontalFold: CGRect? {
        guard let division, division.width >= division.height, division.minY > 0, division.maxY < size.height else { return nil }
        return division
    }
}

private struct FullScreenReader: UIViewRepresentable {
    @Binding var isFullScreen: Bool
    @Binding var safeAreaInsets: DiagnosticEdgeInsets

    func makeUIView(context: Context) -> ReaderView {
        ReaderView()
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = { value in
            if isFullScreen != value {
                isFullScreen = value
            }
        }
        view.onSafeAreaChange = { insets in
            if safeAreaInsets != insets {
                safeAreaInsets = insets
            }
        }
        view.report()
    }

    final class ReaderView: UIView {
        var onChange: ((Bool) -> Void)?
        var onSafeAreaChange: ((DiagnosticEdgeInsets) -> Void)?
        private var lastReportedValue: Bool?
        private var lastReportedSafeAreaInsets: DiagnosticEdgeInsets?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) {
            fatalError()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        func report() {
            guard let window, let screen = window.windowScene?.screen else { return }
            let windowSize = window.bounds.size
            let screenSize = screen.bounds.size
            func fills(_ width: CGFloat, _ height: CGFloat) -> Bool {
                windowSize.width >= width - 1 && windowSize.height >= height - 1
            }
            let value =
                traitCollection.userInterfaceIdiom == .phone || fills(screenSize.width, screenSize.height)
                || fills(screenSize.height, screenSize.width)
            if value != lastReportedValue {
                lastReportedValue = value
                DispatchQueue.main.async { [weak self] in
                    self?.onChange?(value)
                }
            }
            let windowInsets = window.safeAreaInsets
            let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let insets = DiagnosticEdgeInsets(
                top: windowInsets.top,
                leading: isRTL ? windowInsets.right : windowInsets.left,
                bottom: windowInsets.bottom,
                trailing: isRTL ? windowInsets.left : windowInsets.right
            )
            if insets != lastReportedSafeAreaInsets {
                lastReportedSafeAreaInsets = insets
                DispatchQueue.main.async { [weak self] in
                    self?.onSafeAreaChange?(insets)
                }
            }
        }
    }
}
#else
private struct SessionWindowToolbar: ToolbarContent {
    let controller: SessionController
    let commands: [SessionCommand]
    var showsTitlebarDebugInfo = false
    @Binding var isDebugInfoExpanded: Bool

    var body: some ToolbarContent {
        if showsTitlebarDebugInfo {
            if #available(macOS 26, *) {
                ToolbarItem(placement: .automatic) {
                    TitlebarDebugInfoItem(controller: controller, isExpanded: $isDebugInfoExpanded)
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .automatic) {
                    TitlebarDebugInfoItem(controller: controller, isExpanded: $isDebugInfoExpanded)
                }
            }
        }
        ForEach(commands) { command in
            ToolbarItem {
                SessionCommandView(command: command, controller: controller, style: .windowToolbarItem)
                    .help(String(localized: command.title))
            }
        }
        ToolbarItem {
            CustomizeToolbarButton(controller: controller)
                .help("Customize Toolbar")
        }
    }
}

private struct WindowToolbarVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> ObserverView {
        ObserverView()
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onChange = { visible in
            if isVisible != visible {
                isVisible = visible
            }
        }
        nsView.attachAndReport()
    }

    final class ObserverView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observation: NSKeyValueObservation?
        private weak var observedWindow: NSWindow?
        private weak var observedToolbar: NSToolbar?
        private var lastReportedVisible: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachAndReport()
        }

        func attachAndReport() {
            let currentToolbar = window?.toolbar
            guard observedWindow !== window || observedToolbar !== currentToolbar else {
                reportIfChanged(currentToolbar?.isVisible ?? true)
                return
            }
            observation?.invalidate()
            observation = nil
            observedWindow = window
            observedToolbar = currentToolbar
            if let toolbar = currentToolbar {
                observation = toolbar.observe(\.isVisible, options: [.initial, .new]) { [weak self] toolbar, _ in
                    let visible = toolbar.isVisible
                    DispatchQueue.main.async {
                        self?.deliverIfChanged(visible)
                    }
                }
            } else {
                reportIfChanged(true)
            }
        }

        private func reportIfChanged(_ visible: Bool) {
            guard lastReportedVisible != visible else { return }
            lastReportedVisible = visible
            DispatchQueue.main.async { [weak self] in
                self?.onChange?(visible)
            }
        }

        private func deliverIfChanged(_ visible: Bool) {
            guard lastReportedVisible != visible else { return }
            lastReportedVisible = visible
            onChange?(visible)
        }
    }
}
#endif

private struct SessionLifecycle: ViewModifier {
    @SwiftUI.Bindable var controller: SessionController
    let onClose: () -> Void

    func body(content: Content) -> some View {
        #if os(macOS)
        let willTerminate = NSApplication.willTerminateNotification
        #else
        let willTerminate = UIApplication.willTerminateNotification
        #endif
        WithPerceptionTracking {
            content
                .alert($controller.alert)
                .sheet(
                    item: Binding(
                        get: { controller.credentialPrompt },
                        set: { prompt in
                            if prompt == nil, controller.credentialPrompt != nil {
                                controller.cancelCredentials()
                            }
                        })
                ) { prompt in
                    WithPerceptionTracking {
                        CredentialsView(prompt: prompt, computerName: controller.title) { credentials, remember in
                            controller.submitCredentials(credentials, remember: remember)
                        } onCancel: {
                            controller.cancelCredentials()
                        }
                    }
                }
                .onAppear {
                    controller.onClose = onClose
                    controller.start()
                }
                .onDisappear {
                    controller.abort()
                }
                .onReceive(NotificationCenter.default.publisher(for: willTerminate)) { _ in
                    controller.abort()
                }
        }
    }
}
