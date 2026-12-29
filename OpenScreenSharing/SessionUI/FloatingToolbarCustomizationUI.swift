import Perception
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Canonical deduplicated session overflow menu driven by `SessionMenuHierarchy`.
/// Every offered `SessionCommand` appears in exactly one semantic group (zero duplicates).
struct SessionMoreMenuView: View {
    let controller: SessionController

    var body: some View {
        WithPerceptionTracking {
            let groups = SessionMenuHierarchy.canonicalGroups
            ForEach(groups) { group in
                let commands = group.commandIDs
                    .compactMap(SessionCommand.init(rawValue:))
                    .filter { $0.isOffered(by: controller) }
                if !commands.isEmpty {
                    if group.id == "quickActions" {
                        Section {
                            ForEach(commands) { command in
                                SessionCommandView(command: command, controller: controller)
                            }
                        }
                    } else if let category = SessionCommandCategory(rawValue: group.id) {
                        Menu {
                            ForEach(commands) { command in
                                SessionCommandView(command: command, controller: controller)
                            }
                        } label: {
                            Label(String(localized: category.title), systemImage: category.systemImage)
                        }
                    }
                }
            }
            Section {
                CustomizeToolbarButton(controller: controller)
            }
        }
    }
}

/// Customization sheet for the floating toolbar:
/// - Reorder items (drag or accessibility move up/down)
/// - Show / hide optional items
/// - Mandatory core controls (Disconnect & Collapse/Expand) remain locked & always shown
/// - Reset to Default restores canonical ordering and visibility
struct FloatingToolbarCustomizationSheet: View {
    let controller: SessionController
    var slots: Int? = nil
    var excluding: Set<SessionCommand> = []
    private let settings = AppSettings.shared

    @Environment(\.dismiss) private var dismiss
    @State private var isConfirmingReset = false

    private var platform: RemotePlatform { controller.info.platform }

    var body: some View {
        WithPerceptionTracking {
            let config = settings.floatingToolbarConfiguration(for: platform)
            let customItems = config.customizableItems
            let defaults = FloatingToolbarConfiguration.defaultConfiguration()
            let isDefault = config.items == defaults.items
            let excludedIDs = Set(excluding.map(\.rawValue))
            let offeredVisible = config.visibleCommandIDs(excluding: excludedIDs)
                .compactMap(SessionCommand.init(rawValue:))
                .filter { $0.isOffered(by: controller) && $0.isEnabled(in: controller) }
            let slotCount = slots.map { min(max($0, 0), offeredVisible.count) } ?? offeredVisible.count
            let overflowCommands = Set(offeredVisible.dropFirst(slotCount))

            NavigationStackCompat {
                SheetForm(Text("Customize Floating Toolbar")) {
                    Section {
                        coreRow(
                            title: "Disconnect",
                            systemImage: "xmark.circle.fill",
                            subtitle: "Always shown"
                        )
                        coreRow(
                            title: "Collapse / Expand",
                            systemImage: "sidebar.right",
                            subtitle: "Always shown"
                        )
                    } header: {
                        Text("Always Shown")
                    } footer: {
                        Text("Disconnect and Collapse/Expand stay visible so you can always control or exit the session.")
                    }

                    Section {
                        ForEach(customItems) { entry in
                            if let command = SessionCommand(rawValue: entry.id), command.applies(to: platform) {
                                HStack(spacing: 10) {
                                    Toggle(
                                        isOn: Binding(
                                            get: { entry.isVisible },
                                            set: { visible in
                                                var next = settings.floatingToolbarConfiguration(for: platform)
                                                next.setVisible(visible, forID: entry.id)
                                                settings.setFloatingToolbarConfiguration(next, for: platform)
                                            }
                                        )
                                    ) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            HStack(spacing: 6) {
                                                Label(command.localizedTitle, systemImage: command.systemImage)
                                                    .foregroundStyle(command.isOffered(by: controller) ? .primary : .secondary)
                                                if overflowCommands.contains(command) {
                                                    Text("In More")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            if !command.isOffered(by: controller) {
                                                Text("Not Available")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                                .accessibilityAction(named: Text("Move Up")) {
                                    var next = settings.floatingToolbarConfiguration(for: platform)
                                    next.moveCustomizable(id: entry.id, by: -1)
                                    settings.setFloatingToolbarConfiguration(next, for: platform)
                                }
                                .accessibilityAction(named: Text("Move Down")) {
                                    var next = settings.floatingToolbarConfiguration(for: platform)
                                    next.moveCustomizable(id: entry.id, by: 1)
                                    settings.setFloatingToolbarConfiguration(next, for: platform)
                                }
                            }
                        }
                        .onMove { source, destination in
                            var next = settings.floatingToolbarConfiguration(for: platform)
                            next.moveCustomizable(fromOffsets: Array(source), toOffset: destination)
                            settings.setFloatingToolbarConfiguration(next, for: platform)
                        }
                    } header: {
                        Text("Toolbar Items")
                    } footer: {
                        Text("Drag to reorder. Hidden items remain available in the More menu.")
                    }

                    Section {
                        Button("Reset to Default") {
                            isConfirmingReset = true
                        }
                        .disabled(isDefault)
                        .confirmationDialog("Reset Toolbar?", isPresented: $isConfirmingReset, titleVisibility: .visible) {
                            Button("Reset", role: .destructive) {
                                settings.resetFloatingToolbarConfiguration(for: platform)
                            }
                            Button("Cancel", role: .cancel) {}
                        }
                    }
                }
                #if os(iOS)
                .environment(\.editMode, .constant(.active))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        CloseButton { dismiss() }
                    }
                }
                #else
                .frame(width: 440, height: 580)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        CloseButton { dismiss() }
                    }
                }
                #endif
            }
            .phonePresentationDetents([.medium, .large])
        }
    }

    private func coreRow(title: LocalizedStringKey, systemImage: String, subtitle: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Label(title, systemImage: systemImage)
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Label(subtitle, systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .deleteDisabled(true)
        .moveDisabled(true)
    }
}

#if os(iOS)
/// Floating iOS session rail backed by:
/// - `FloatingToolbarConfiguration` (upgrade-stable reorder/hide/show + mandatory core controls)
/// - `SessionMoreMenuView` (deduplicated canonical menu)
/// - `FloatingPillTransitionLayout` (anchored pill collapse/expand animation + Reduce Motion fallback)
struct AnchoredFloatingRailView: View {
    let controller: SessionController
    let plan: ToolbarPlan
    let slots: Int
    let onClose: () -> Void
    var safeAreaInsets: DiagnosticEdgeInsets = .zero

    private static let coordinateSpaceName = "anchoredFloatingRail"

    private struct IdleKey: Equatable {
        var visible: Bool
        var dragging: Bool
        var hovered: Bool
        var stashed: Bool
        var showingResolution: Bool
        var interaction: Int
        var anchor: FloatingToolbarAnchor
    }

    @ScaledMetric(relativeTo: .body) private var itemSize = ToolbarLayout.itemSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var railGlassNamespace
    @GestureState private var isDragging = false
    @State private var dragStart: CGPoint?
    @State private var dragPoint: CGPoint?
    @State private var barInteractionRevision = 0
    private let settings = AppSettings.shared

    private var railGlassTint: Color? {
        colorScheme == .dark ? .black.opacity(0.38) : nil
    }

    var body: some View {
        GeometryReader { proxy in
            WithPerceptionTracking {
                railContent(in: proxy.size)
            }
        }
        .coordinateSpace(name: Self.coordinateSpaceName)
        .environment(\.layoutDirection, .leftToRight)
        .task(
            id: IdleKey(
                visible: controller.isToolbarVisible,
                dragging: dragPoint != nil,
                hovered: controller.isPointerNearToolbarHandle,
                stashed: controller.isToolbarStashed,
                showingResolution: controller.isShowingResolution,
                interaction: barInteractionRevision,
                anchor: settings.floatingToolbarAnchor
            )
        ) {
            if dragPoint != nil || controller.isPointerNearToolbarHandle {
                if controller.isToolbarStashed {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.22)) {
                        controller.isToolbarStashed = false
                    }
                }
                return
            }
            if controller.isToolbarVisible {
                if controller.isToolbarStashed {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.22)) {
                        controller.isToolbarStashed = false
                    }
                }
                guard !controller.isShowingResolution else { return }
                do {
                    try await Task.sleep(seconds: 10.0)
                } catch { return }
                withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24)) {
                    controller.isToolbarVisible = false
                }
                return
            }
            guard !controller.isToolbarStashed else { return }
            do {
                try await Task.sleep(seconds: 4.0)
            } catch { return }
            withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24)) {
                controller.isToolbarStashed = true
            }
        }
        .onDisappear {
            controller.toolbarHandleFrame = nil
            controller.toolbarBarFrame = nil
            controller.isToolbarStashed = false
        }
    }

    private func railContent(in size: CGSize) -> some View {
        let anchor = settings.floatingToolbarAnchor
        let obstructions = controller.isFullScreen ? controller.screenObstructions : ScreenObstructions()

        // Use the single-source-of-truth plan computed by SessionView from FloatingToolbarConfiguration.
        let allCommands = plan.inBar + plan.overflow

        let pillEdge: FloatingPillEdge = switch anchor.edge {
        case .left: .left
        case .right: .right
        case .top: .top
        case .bottom: .bottom
        }

        let gap = ToolbarLayout.capsuleGroupSpacing
        let margin = ToolbarLayout.floatingMargin
        let resolvedRail = FloatingPillTransitionLayout.resolveRail(
            FloatingRailLayoutInput(
                containerSize: size,
                safeAreaInsets: safeAreaInsets,
                edge: pillEdge,
                normalizedLocation: anchor.location,
                itemSize: itemSize,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
                itemCount: allCommands.count,
                maximumSlots: ToolbarLayout.maximumSlots,
                margin: margin,
                gap: gap,
                capsulePadding: ToolbarLayout.capsuleGroupPadding,
                includesDisconnect: true,
                alwaysShowsMore: true,
                reduceMotion: reduceMotion,
                occlusions: obstructions.occlusions,
                clearance: ToolbarLayout.dockClearance
            )
        )

        let inBar = Array(allCommands.prefix(resolvedRail.visibleCount))
        let overflow = Array(allCommands.dropFirst(resolvedRail.visibleCount))
        let resolvedPlan = ToolbarPlan(inBar: inBar, overflow: overflow)

        let resolvedItemSize = resolvedRail.itemSize
        let center = dragPoint ?? CGPoint(x: resolvedRail.pillFrame.midX, y: resolvedRail.pillFrame.midY)
        let axis: Axis = resolvedRail.direction.isHorizontal ? .horizontal : .vertical
        let unitAnchor = UnitPoint(x: resolvedRail.anchorUnitPoint.x, y: resolvedRail.anchorUnitPoint.y)

        let barTransition: AnyTransition = switch resolvedRail.transition {
        case .reduceMotionCrossfade:
            .opacity
        case .anchoredScaleAndFade(_, let scale):
            .scale(scale: scale, anchor: unitAnchor).combined(with: .opacity)
        }

        let stashed = controller.isToolbarStashed && !controller.isToolbarVisible && dragPoint == nil
        let scale = max(1, resolvedItemSize / ToolbarLayout.itemSize)
        let stashVisibleThickness: CGFloat = 20 * scale
        let stashCornerRadius: CGFloat = 10 * scale
        let stashOverhang: CGFloat = stashCornerRadius
        let stashLength: CGFloat = max(48 * scale, resolvedItemSize)
        let stashHitThickness: CGFloat = max(44, 44 * scale)
        let stashedAlong = stashed
            ? anchor.stashedAlong(
                from: CGPoint(x: resolvedRail.pillFrame.midX, y: resolvedRail.pillFrame.midY),
                in: size,
                length: stashLength,
                thickness: stashHitThickness,
                obstructions: obstructions
            )
            : nil
        let stashedAsTab = stashed && stashedAlong != nil
        let dimmedAsOrb = stashed && !stashedAsTab
        let handleOpacity = dimmedAsOrb ? (reduceTransparency ? 0.80 : 0.50) : 1.0

        let hitRect: CGRect
        let visualSize: CGSize
        let visualOffset: CGSize
        let chevronOffset: CGSize
        if let along = stashedAlong, stashedAsTab {
            let totalThickness = stashVisibleThickness + stashOverhang
            let glassShift = (stashVisibleThickness - stashOverhang - stashHitThickness) / 2
            let chevronShift = stashOverhang / 2
            switch anchor.edge {
            case .left:
                hitRect = CGRect(x: 0, y: along - stashLength / 2, width: stashHitThickness, height: stashLength)
                visualSize = CGSize(width: totalThickness, height: stashLength)
                visualOffset = CGSize(width: glassShift, height: 0)
                chevronOffset = CGSize(width: chevronShift, height: 0)
            case .right:
                hitRect = CGRect(x: size.width - stashHitThickness, y: along - stashLength / 2, width: stashHitThickness, height: stashLength)
                visualSize = CGSize(width: totalThickness, height: stashLength)
                visualOffset = CGSize(width: -glassShift, height: 0)
                chevronOffset = CGSize(width: -chevronShift, height: 0)
            case .top:
                hitRect = CGRect(x: along - stashLength / 2, y: 0, width: stashLength, height: stashHitThickness)
                visualSize = CGSize(width: stashLength, height: totalThickness)
                visualOffset = CGSize(width: 0, height: glassShift)
                chevronOffset = CGSize(width: 0, height: chevronShift)
            case .bottom:
                hitRect = CGRect(x: along - stashLength / 2, y: size.height - stashHitThickness, width: stashLength, height: stashHitThickness)
                visualSize = CGSize(width: stashLength, height: totalThickness)
                visualOffset = CGSize(width: 0, height: -glassShift)
                chevronOffset = CGSize(width: 0, height: -chevronShift)
            }
        } else {
            hitRect = CGRect(
                x: center.x - resolvedItemSize / 2,
                y: center.y - resolvedItemSize / 2,
                width: resolvedItemSize,
                height: resolvedItemSize
            )
            visualSize = CGSize(width: resolvedItemSize, height: resolvedItemSize)
            visualOffset = .zero
            chevronOffset = .zero
        }
        let handleShape = RoundedRectangle(
            cornerRadius: stashedAsTab ? stashCornerRadius : resolvedItemSize / 2,
            style: .continuous
        )

        return GlassEffectContainerCompat(spacing: ToolbarLayout.capsuleGroupSpacing) {
            ZStack(alignment: .topLeading) {
                if controller.isToolbarVisible, dragPoint == nil {
                    expandedRailBar(
                        plan: resolvedPlan,
                        resolved: resolvedRail,
                        axis: axis
                    )
                    .transition(barTransition)
                }

                // Anchored collapse / expand pill handle — always visible and cannot be hidden.
                Button {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24)) {
                        controller.tapToolbarHandle()
                    }
                } label: {
                    ZStack {
                        ZStack {
                            Image(systemName: controller.isToolbarVisible ? collapseSymbol(for: pillEdge) : "ellipsis")
                                .font(.system(size: resolvedItemSize * 0.38, weight: .medium))
                                .foregroundStyle(.primary)
                                .opacity(stashedAsTab ? 0 : 1)
                                .scaleEffect(stashedAsTab ? 0.65 : 1)

                            Image(systemName: anchor.edge.stashChevronSymbol)
                                .font(.system(size: 14 * scale, weight: .semibold))
                                .foregroundStyle(.primary.opacity(0.86))
                                .offset(chevronOffset)
                                .opacity(stashedAsTab ? 1 : 0)
                        }
                        .frame(width: visualSize.width, height: visualSize.height)
                        .floatingRailSurface(
                            in: handleShape,
                            tint: railGlassTint,
                            interactive: true,
                            opaque: reduceTransparency
                        )
                        .glassEffectIDCompat("floatingRailHandle", in: railGlassNamespace)
                        .contentShape(.hoverEffect, handleShape)
                        .hoverEffect(.highlight)
                        .offset(visualOffset)
                    }
                    .frame(width: hitRect.width, height: hitRect.height)
                    .contentShape(Rectangle())
                }
                .buttonStyle(FloatingOrbPressStyle())
                .opacity(handleOpacity)
                .accessibilityLabel(Text(controller.isToolbarVisible ? "Hide Toolbar" : "Show Toolbar"))
                .allowsHitTesting(!controller.isPointerLocked)
                .onGeometryChangeCompat(for: CGRect.self) { $0.frame(in: .global) } action: { controller.toolbarHandleFrame = $0 }
                .highPriorityGesture(
                    DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.coordinateSpaceName))
                        .updating($isDragging) { _, state, _ in state = true }
                        .onChanged { value in
                            let start = dragStart ?? CGPoint(x: hitRect.midX, y: hitRect.midY)
                            if dragStart == nil {
                                dragStart = start
                                if controller.isToolbarStashed {
                                    withAnimation(reduceMotion ? .easeInOut(duration: 0.12) : .smoothCompat(duration: 0.2)) {
                                        controller.isToolbarStashed = false
                                    }
                                }
                            }
                            dragPoint = FloatingToolbarAnchor.clampBall(
                                CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height),
                                in: size,
                                ballSize: resolvedItemSize,
                                obstructions: obstructions
                            )
                        }
                        .onEnded { value in
                            let start = dragStart ?? center
                            let projected = CGPoint(
                                x: start.x + value.translation.width + (value.predictedEndTranslation.width - value.translation.width) * 0.2,
                                y: start.y + value.translation.height + (value.predictedEndTranslation.height - value.translation.height) * 0.2
                            )
                            finishDrag(at: projected, in: size, ballSize: resolvedItemSize, obstructions: obstructions)
                        }
                )
                .onChangeCompat(of: isDragging) { dragging in
                    if !dragging, let point = dragPoint {
                        finishDrag(at: point, in: size, ballSize: resolvedItemSize, obstructions: obstructions)
                    }
                }
                .position(x: hitRect.midX, y: hitRect.midY)
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24), value: controller.isToolbarVisible)
        .animation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24), value: stashedAsTab)
    }

    @ViewBuilder
    private func expandedRailBar(
        plan: ToolbarPlan,
        resolved: FloatingRailResolvedLayout,
        axis: Axis
    ) -> some View {
        let bar = AxisStack(axis, spacing: ToolbarLayout.capsuleGroupSpacing) {
            // Mandatory core Disconnect control — always visible and cannot be hidden.
            Button(role: .closeCompat, action: onClose) {
                Label("Disconnect", systemImage: "xmark")
            }
            .accessibilityShowsLargeContentViewer()
            .floatingRailSurface(
                in: Circle(),
                tint: railGlassTint,
                interactive: true,
                opaque: reduceTransparency
            )
            .glassEffectIDCompat("floatingRailDisconnect", in: railGlassNamespace)

            if !plan.inBar.isEmpty {
                AxisStack(axis, spacing: 0) {
                    ForEach(plan.inBar) { command in
                        SessionCommandView(command: command, controller: controller, style: .barItem)
                            .accessibilityShowsLargeContentViewer()
                    }
                }
                .padding(axis == .vertical ? .vertical : .horizontal, ToolbarLayout.capsuleGroupPadding)
                .floatingRailSurface(
                    in: Capsule(),
                    tint: railGlassTint,
                    interactive: true,
                    opaque: reduceTransparency
                )
                .glassEffectIDCompat("floatingRailCommands", in: railGlassNamespace)
            }

            if resolved.showsMore {
                Menu {
                    SessionMoreMenuView(controller: controller)
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
                .resolutionPopover(
                    controller: controller,
                    isPresented: Binding(
                        get: { controller.isShowingResolution && !plan.inBar.contains(.resolution) },
                        set: { controller.isShowingResolution = $0 }
                    )
                )
                .accessibilityShowsLargeContentViewer()
                .floatingRailSurface(
                    in: Circle(),
                    tint: railGlassTint,
                    interactive: true,
                    opaque: reduceTransparency
                )
                .glassEffectIDCompat("floatingRailMore", in: railGlassNamespace)
            }
        }
        .menuOrderFixedCompat()
        .labelStyle(FloatingRailLabelStyle(size: resolved.itemSize))
        .environment(\.sessionBarStyle, .glass)
        .buttonStyle(.plain)
        .font(.body.weight(.medium))
        .environment(\.layoutDirection, layoutDirection)
        .simultaneousGesture(TapGesture().onEnded { barInteractionRevision &+= 1 })
        .onGeometryChangeCompat(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if controller.isToolbarVisible { controller.toolbarBarFrame = frame }
        }

        let barAlignment: Alignment = switch resolved.direction {
        case .right: .leading
        case .left: .trailing
        case .down: .top
        case .up: .bottom
        }

        if resolved.fitsWithinExpandedFrame {
            bar
                .frame(width: resolved.expandedFrame.width, height: resolved.expandedFrame.height, alignment: barAlignment)
                .offset(x: resolved.expandedFrame.minX, y: resolved.expandedFrame.minY)
        } else {
            bar
                .frame(width: resolved.expandedFrame.width, height: resolved.expandedFrame.height, alignment: barAlignment)
                .clipped()
                .offset(x: resolved.expandedFrame.minX, y: resolved.expandedFrame.minY)
        }
    }

    private func collapseSymbol(for edge: FloatingPillEdge) -> String {
        switch edge {
        case .left: "chevron.left"
        case .right: "chevron.right"
        case .top: "chevron.up"
        case .bottom: "chevron.down"
        }
    }

    private func finishDrag(at point: CGPoint, in size: CGSize, ballSize: CGFloat, obstructions: ScreenObstructions) {
        let snapped = FloatingToolbarAnchor.snap(point: point, in: size, ballSize: ballSize, obstructions: obstructions)
        dragStart = nil
        withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24)) {
            settings.floatingToolbarAnchor = snapped
            dragPoint = nil
        }
    }

    private struct FloatingRailLabelStyle: LabelStyle {
        let size: CGFloat

        func makeBody(configuration: Configuration) -> some View {
            Label(configuration)
                .labelStyle(.iconOnly)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight)
        }
    }
}

private struct FloatingOrbPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.84 : 1)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.95 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.14), value: configuration.isPressed)
    }
}

private extension View {
    @ViewBuilder
    func floatingRailSurface<S: InsettableShape>(
        in shape: S,
        tint: Color?,
        interactive: Bool,
        opaque: Bool
    ) -> some View {
        if opaque {
            background(Color(uiColor: .secondarySystemGroupedBackground), in: shape)
                .overlay(
                    shape
                        .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
        } else {
            glassEffectCompat(tint: tint, interactive: interactive, in: shape)
        }
    }
}
#endif
