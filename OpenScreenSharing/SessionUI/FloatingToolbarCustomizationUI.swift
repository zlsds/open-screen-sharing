import Perception
import SwiftUI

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
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @GestureState private var isDragging = false
    @State private var dragStart: CGPoint?
    @State private var dragPoint: CGPoint?
    @State private var barInteractionRevision = 0
    private let settings = AppSettings.shared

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
        let fixedLength = itemSize * 2 + gap
        let estimatedExpandedLen = allCommands.isEmpty
            ? fixedLength
            : fixedLength + gap + 2 * ToolbarLayout.capsuleGroupPadding + CGFloat(min(allCommands.count, ToolbarLayout.maximumSlots)) * itemSize

        let pillGeometry = FloatingPillTransitionLayout.resolve(
            FloatingPillLayoutInput(
                containerSize: size,
                safeAreaInsets: safeAreaInsets,
                edge: pillEdge,
                normalizedLocation: anchor.location,
                pillSize: CGSize(width: itemSize, height: itemSize),
                expandedLength: estimatedExpandedLen,
                expandedCrossSize: itemSize,
                margin: margin,
                gap: gap,
                reduceMotion: reduceMotion
            )
        )

        let basePlacement = FloatingToolbarPlacement(
            size: size,
            anchor: anchor,
            itemWidth: itemSize,
            closes: true,
            commandCount: allCommands.count,
            obstructions: obstructions
        )

        let effectiveSlots = min(max(min(slots, basePlacement.slots), 0), allCommands.count)
        let inBar = Array(allCommands.prefix(effectiveSlots))
        let overflow = Array(allCommands.dropFirst(effectiveSlots))
        let resolvedPlan = ToolbarPlan(inBar: inBar, overflow: overflow)

        let center = dragPoint ?? CGPoint(x: pillGeometry.pillFrame.midX, y: pillGeometry.pillFrame.midY)
        let half = itemSize / 2
        let axis: Axis = (pillGeometry.direction == .left || pillGeometry.direction == .right) ? .horizontal : .vertical
        let barLeading = FloatingToolbarAnchor.clamp(center.x, margin + half, size.width - margin - half) - half
        let barTop = FloatingToolbarAnchor.clamp(center.y, margin + half, size.height - margin - half) - half
        let unitAnchor = UnitPoint(x: pillGeometry.anchorUnitPoint.x, y: pillGeometry.anchorUnitPoint.y)

        let barTransition: AnyTransition = switch pillGeometry.transition {
        case .reduceMotionCrossfade:
            .opacity
        case .anchoredScaleAndFade(_, let scale):
            .scale(scale: scale, anchor: unitAnchor).combined(with: .opacity)
        }

        let stashed = controller.isToolbarStashed && !controller.isToolbarVisible && dragPoint == nil
        let handleOpacity = stashed ? (reduceTransparency ? 0.78 : 0.48) : 1.0
        let handleShape = Circle()

        return ZStack(alignment: .topLeading) {
            if controller.isToolbarVisible, dragPoint == nil {
                expandedRailBar(
                    plan: resolvedPlan,
                    direction: pillGeometry.direction,
                    axis: axis,
                    center: center,
                    barLeading: barLeading,
                    barTop: barTop,
                    half: half,
                    gap: gap,
                    margin: margin,
                    size: size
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
                    if controller.isToolbarVisible {
                        Circle()
                            .fill(Color.accentColor)
                            .padding(4)
                    }
                    Image(systemName: controller.isToolbarVisible ? collapseSymbol(for: pillEdge) : "line.3.horizontal")
                        .font(.system(size: itemSize * 0.38, weight: .semibold))
                        .foregroundStyle(controller.isToolbarVisible ? Color.white : Color.primary)
                }
                .frame(width: itemSize, height: itemSize)
                .glassEffectCompat(tint: colorScheme == .dark ? .black.opacity(0.42) : nil, interactive: true, in: handleShape)
                .overlay {
                    if !controller.isToolbarVisible {
                        handleShape
                            .strokeBorder(.primary.opacity(0.16), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(handleShape)
                .hoverEffect(.highlight)
            }
            .buttonStyle(.plain)
            .opacity(handleOpacity)
            .accessibilityLabel(Text(controller.isToolbarVisible ? "Hide Toolbar" : "Show Toolbar"))
            .allowsHitTesting(!controller.isPointerLocked)
            .onGeometryChangeCompat(for: CGRect.self) { $0.frame(in: .global) } action: { controller.toolbarHandleFrame = $0 }
            .highPriorityGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.coordinateSpaceName))
                    .updating($isDragging) { _, state, _ in state = true }
                    .onChanged { value in
                        let start = dragStart ?? center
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
                            ballSize: itemSize,
                            obstructions: obstructions
                        )
                    }
                    .onEnded { value in
                        let start = dragStart ?? center
                        let projected = CGPoint(
                            x: start.x + value.translation.width + (value.predictedEndTranslation.width - value.translation.width) * 0.2,
                            y: start.y + value.translation.height + (value.predictedEndTranslation.height - value.translation.height) * 0.2
                        )
                        finishDrag(at: projected, in: size, obstructions: obstructions)
                    }
            )
            .onChangeCompat(of: isDragging) { dragging in
                if !dragging, let point = dragPoint {
                    finishDrag(at: point, in: size, obstructions: obstructions)
                }
            }
            .position(x: center.x, y: center.y)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .animation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24), value: controller.isToolbarVisible)
    }

    @ViewBuilder
    private func expandedRailBar(
        plan: ToolbarPlan,
        direction: FloatingPillExpandDirection,
        axis: Axis,
        center: CGPoint,
        barLeading: CGFloat,
        barTop: CGFloat,
        half: CGFloat,
        gap: CGFloat,
        margin: CGFloat,
        size: CGSize
    ) -> some View {
        let bar = GlassEffectContainerCompat(spacing: 0) {
            AxisStack(axis, spacing: ToolbarLayout.capsuleGroupSpacing) {
                // Mandatory core Disconnect control — always visible and cannot be hidden.
                Button(role: .closeCompat, action: onClose) {
                    Label("Disconnect", systemImage: "xmark")
                }
                .accessibilityShowsLargeContentViewer()
                .glassEffectCompat(tint: colorScheme == .dark ? .black.opacity(0.42) : nil, interactive: true, in: Circle())

                if !plan.inBar.isEmpty {
                    AxisStack(axis, spacing: 0) {
                        ForEach(plan.inBar) { command in
                            SessionCommandView(command: command, controller: controller, style: .barItem)
                                .accessibilityShowsLargeContentViewer()
                        }
                    }
                    .padding(axis == .vertical ? .vertical : .horizontal, ToolbarLayout.capsuleGroupPadding)
                    .glassEffectCompat(tint: colorScheme == .dark ? .black.opacity(0.42) : nil, in: Capsule())
                }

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
                .glassEffectCompat(tint: colorScheme == .dark ? .black.opacity(0.42) : nil, interactive: true, in: Circle())
            }
        }
        .menuOrderFixedCompat()
        .labelStyle(FloatingRailLabelStyle(size: itemSize))
        .environment(\.sessionBarStyle, .glass)
        .buttonStyle(.plain)
        .font(.body.weight(.medium))
        .fixedSize(horizontal: true, vertical: true)
        .environment(\.layoutDirection, layoutDirection)
        .simultaneousGesture(TapGesture().onEnded { barInteractionRevision &+= 1 })
        .onGeometryChangeCompat(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if controller.isToolbarVisible { controller.toolbarBarFrame = frame }
        }

        switch direction {
        case .right:
            bar
                .padding(.leading, max(margin, center.x + half + gap))
                .padding(.top, max(0, barTop))
                .frame(width: size.width, height: size.height, alignment: .topLeading)
        case .left:
            bar
                .padding(.trailing, max(margin, size.width - (center.x - half - gap)))
                .padding(.top, max(0, barTop))
                .frame(width: size.width, height: size.height, alignment: .topTrailing)
        case .down:
            bar
                .padding(.leading, max(0, barLeading))
                .padding(.top, max(margin, center.y + half + gap))
                .frame(width: size.width, height: size.height, alignment: .topLeading)
        case .up:
            bar
                .padding(.leading, max(0, barLeading))
                .padding(.bottom, max(margin, size.height - (center.y - half - gap)))
                .frame(width: size.width, height: size.height, alignment: .bottomLeading)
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

    private func finishDrag(at point: CGPoint, in size: CGSize, obstructions: ScreenObstructions) {
        let snapped = FloatingToolbarAnchor.snap(point: point, in: size, ballSize: itemSize, obstructions: obstructions)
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
#endif
