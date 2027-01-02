import Perception
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct ToolbarDock: Equatable {
    enum Edge {
        case left
        case top
    }

    let edge: Edge
    let area: CGRect

    init?(letterbox: Letterbox?, itemWidth: CGFloat) {
        guard let letterbox else { return nil }
        let thickness = itemWidth + 2 * ToolbarLayout.dockClearance
        if letterbox.left.width >= thickness {
            edge = .left
            area = letterbox.left
        } else if letterbox.top.height >= thickness {
            edge = .top
            area = letterbox.top
        } else if let top = letterbox.topBetweenCorners, top.height >= thickness {
            edge = .top
            area = top
        } else {
            return nil
        }
    }

    var length: CGFloat {
        edge == .left ? area.height : area.width
    }
}

struct FloatingToolbar: View {
    #if os(iOS)
    private static let coordinateSpaceName = "floatingToolbar"

    private struct IdleKey: Equatable {
        var visible: Bool
        var dragging: Bool
        var hovered: Bool
        var showingResolution: Bool
        var showingApps: Bool
        var scrubbingApps: Bool
        var interaction: Int
        var anchor: FloatingToolbarAnchor
        var autoHideMode: FloatingToolbarAutoHideMode
    }
    #endif

    let controller: SessionController
    let plan: ToolbarPlan
    let dock: ToolbarDock?
    let closes: Bool
    let onClose: () -> Void

    @ScaledMetric(relativeTo: .body) private var itemSize = ToolbarLayout.itemSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    #if os(iOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var floatingGlassNamespace
    @GestureState private var isDragging = false
    @State private var dragStart: CGPoint?
    @State private var dragPoint: CGPoint?
    @State private var barInteractionRevision = 0
    @State private var isConfirmingDisconnect = false
    @State private var isScrubbingApp = false
    private let settings = AppSettings.shared

    private var hasActiveTouchMode: Bool {
        controller.isZoomModeOn
            || controller.mode == .observe
            || controller.isPointerLockOn
            || controller.isNativeTouchOn
    }

    private func requestDisconnect() {
        if settings.floatingToolbarConfirmDisconnect {
            isConfirmingDisconnect = true
        } else {
            onClose()
        }
    }
    #endif

    var body: some View {
        #if os(iOS)
        WithPerceptionTracking {
            if let dock {
                docked(in: dock)
            } else {
                floating
            }
        }
        #else
        if let dock {
            docked(in: dock)
        }
        #endif
    }

    private func docked(in dock: ToolbarDock) -> some View {
        let left = dock.edge == .left
        let margin = min(ToolbarLayout.dockMargin, ((left ? dock.area.width : dock.area.height) - itemSize) / 2)
        return SessionCommandBar(
            controller: controller,
            plan: plan,
            axis: left ? .vertical : .horizontal,
            onClose: closes ? onClose : nil
        )
            .environment(\.layoutDirection, layoutDirection)
            .padding(left ? .trailing : .bottom, margin)
            .frame(width: dock.area.width, height: dock.area.height, alignment: left ? .trailing : .bottom)
            .position(x: dock.area.midX, y: dock.area.midY)
            .environment(\.layoutDirection, .leftToRight)
            #if os(iOS)
            .ignoresSafeArea()
            #endif
    }

    #if os(iOS)
    private var floating: some View {
        GeometryReader { proxy in
            WithPerceptionTracking {
                floatingContent(in: proxy.size)
            }
        }
        .coordinateSpace(name: Self.coordinateSpaceName)
        .environment(\.layoutDirection, .leftToRight)
        .task(
            id: IdleKey(
                visible: controller.isToolbarVisible,
                dragging: dragPoint != nil,
                hovered: controller.isPointerNearToolbarHandle,
                showingResolution: controller.isShowingResolution,
                showingApps: controller.local.isShowingIPadAppsPopover,
                scrubbingApps: isScrubbingApp,
                interaction: barInteractionRevision,
                anchor: settings.floatingToolbarAnchor,
                autoHideMode: settings.floatingToolbarAutoHideMode
            )
        ) {
            guard dragPoint == nil,
                  !controller.isPointerNearToolbarHandle,
                  controller.isToolbarVisible,
                  !controller.isShowingResolution,
                  !controller.local.isShowingIPadAppsPopover,
                  !isScrubbingApp,
                  let collapseDelay = settings.floatingToolbarAutoHideMode.collapseDelaySeconds
            else { return }
            do {
                try await Task.sleep(seconds: collapseDelay)
            } catch { return }
            withAnimation(.smoothCompat(duration: 0.25)) {
                controller.isToolbarVisible = false
            }
        }
        .confirmationDialog(
            "Disconnect from \(controller.title)?",
            isPresented: $isConfirmingDisconnect,
            titleVisibility: .visible
        ) {
            Button("Disconnect", role: .destructive, action: onClose)
            Button("Cancel", role: .cancel) {}
        }
        .onDisappear {
            controller.toolbarHandleFrame = nil
        }
    }

    private func floatingContent(in size: CGSize) -> some View {
        let anchor = settings.floatingToolbarAnchor
        let obstructions = controller.isFullScreen ? controller.screenObstructions : ScreenObstructions()
        let allCommands = plan.inBar + plan.overflow
        let placement = FloatingToolbarPlacement(
            size: size,
            anchor: anchor,
            itemWidth: itemSize,
            closes: closes,
            commandCount: allCommands.count,
            obstructions: obstructions
        )
        let floatingCount = min(max(placement.slots, 0), allCommands.count)
        let floatingPlan = ToolbarPlan(
            inBar: Array(allCommands.prefix(floatingCount)),
            overflow: Array(allCommands.dropFirst(floatingCount))
        )
        let center = dragPoint ?? placement.ballCenter
        let half = itemSize / 2
        let gap = ToolbarLayout.capsuleGroupSpacing
        let margin = ToolbarLayout.floatingMargin
        let barLeading = FloatingToolbarAnchor.clamp(center.x, margin + half, size.width - margin - half) - half
        let barTop = FloatingToolbarAnchor.clamp(center.y, margin + half, size.height - margin - half) - half
        let hitRect = CGRect(x: center.x - half, y: center.y - half, width: itemSize, height: itemSize)
        let shape = RoundedRectangle(cornerRadius: half, style: .continuous)

        return GlassEffectContainerCompat(spacing: ToolbarLayout.capsuleGroupSpacing) {
            ZStack(alignment: .topLeading) {
                if controller.isToolbarVisible, dragPoint == nil {
                    floatingBar(
                        plan: floatingPlan,
                        direction: placement.direction,
                        center: center,
                        barLeading: barLeading,
                        barTop: barTop,
                        half: half,
                        gap: gap,
                        margin: margin,
                        size: size
                    )
                    .zIndex(isScrubbingApp ? 20 : 0)
                }
                Button {
                    controller.tapToolbarHandle()
                } label: {
                    AssistiveBallLabel(size: itemSize, isExpanded: controller.isToolbarVisible, edge: anchor.edge)
                        .overlay(alignment: .topTrailing) {
                            if !controller.isToolbarVisible && hasActiveTouchMode {
                                Circle()
                                    .fill(Color.accentColor)
                                    .frame(width: 6, height: 6)
                                    .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                                    .offset(x: -6, y: 6)
                                    .allowsHitTesting(false)
                            }
                        }
                        .frame(width: itemSize, height: itemSize)
                        .toolbarGlassSurface(
                            in: shape,
                            tint: colorScheme.barGlassTint,
                            interactive: true,
                            opaque: reduceTransparency
                        )
                        .glassEffectIDCompat("floatingToolbarHandle", in: floatingGlassNamespace)
                        .contentShape(.hoverEffect, shape)
                        .hoverEffect(.highlight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(controller.isToolbarVisible ? "Hide Toolbar" : "Show Toolbar"))
                .contextMenu {
                    if controller.isZoomModeOn {
                        Button { controller.setZoomMode(false) } label: { Label("Exit Zoom Mode", systemImage: "minus.magnifyingglass") }
                    }
                    if controller.mode == .observe && controller.capabilities.contains(.control) {
                        Button { controller.setMode(.control) } label: { Label("Switch to Control Mode", systemImage: "cursorarrow.rays") }
                    }
                    if controller.isPointerLockOn {
                        Button { controller.setPointerLock(false) } label: { Label("Release Pointer Lock", systemImage: "computermouse") }
                    }
                    if controller.isNativeTouchOn {
                        Button { controller.setNativeTouch(false) } label: { Label("Exit Native Touch", systemImage: "hand.tap") }
                    }
                    Section {
                        Button { controller.isCustomizingToolbar = true } label: { Label("Customize Controls…", systemImage: "slider.horizontal.3") }
                        Button {
                            withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24)) {
                                settings.resetFloatingToolbarAnchor()
                            }
                        } label: {
                            Label("Reset Position", systemImage: "arrow.counterclockwise")
                        }
                        .disabled(settings.floatingToolbarAnchor == FloatingToolbarAnchor())
                    }
                    Section {
                        Button(role: .destructive) { requestDisconnect() } label: {
                            Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                }
                .allowsHitTesting(!controller.isPointerLocked)
                .onGeometryChangeCompat(for: CGRect.self) { $0.frame(in: .global) } action: { controller.toolbarHandleFrame = $0 }
                .highPriorityGesture(
                    DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.coordinateSpaceName))
                        .updating($isDragging) { _, state, _ in state = true }
                        .onChanged { value in
                            let start = dragStart ?? CGPoint(x: hitRect.midX, y: hitRect.midY)
                            if dragStart == nil {
                                dragStart = start
                            }
                            dragPoint = FloatingToolbarAnchor.clampBall(
                                CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height),
                                in: size,
                                ballSize: itemSize,
                                obstructions: obstructions
                            )
                        }
                        .onEnded { value in
                            let start = dragStart ?? placement.ballCenter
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
                .position(x: hitRect.midX, y: hitRect.midY)
                .frame(width: size.width, height: size.height)
                .clipped()
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func floatingBar(
        plan: ToolbarPlan,
        direction: FloatingToolbarDirection,
        center: CGPoint,
        barLeading: CGFloat,
        barTop: CGFloat,
        half: CGFloat,
        gap: CGFloat,
        margin: CGFloat,
        size: CGSize
    ) -> some View {
        let bar = SessionCommandBar(
            controller: controller,
            plan: plan,
            axis: direction.axis,
            onClose: closes ? onClose : nil,
            usesGlassContainer: false,
            glassNamespace: floatingGlassNamespace,
            onScrubbingChanged: { isScrubbingApp = $0 }
        )
        .environment(\.layoutDirection, layoutDirection)
        .simultaneousGesture(TapGesture().onEnded { barInteractionRevision &+= 1 })
        .onGeometryChangeCompat(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if controller.isToolbarVisible { controller.toolbarBarFrame = frame }
        }
        .transition(
            reduceMotion
                ? .opacity
                : .scale(scale: 0.85, anchor: direction.transitionAnchor).combined(with: .opacity)
        )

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

    private func finishDrag(at point: CGPoint, in size: CGSize, obstructions: ScreenObstructions) {
        let anchor = FloatingToolbarAnchor.snap(point: point, in: size, ballSize: itemSize, obstructions: obstructions)
        dragStart = nil
        withAnimation(.smoothCompat(duration: 0.25)) {
            settings.floatingToolbarAnchor = anchor
            dragPoint = nil
        }
    }
    #endif
}

#if os(iOS)
private struct AssistiveBallLabel: View {
    let size: CGFloat
    let isExpanded: Bool
    let edge: FloatingToolbarEdge

    private var collapseSymbol: String {
        switch edge {
        case .left: "chevron.left"
        case .right: "chevron.right"
        case .top: "chevron.up"
        case .bottom: "chevron.down"
        }
    }

    var body: some View {
        Image(systemName: isExpanded ? collapseSymbol : "circle.grid.2x2.fill")
            .font(.system(size: size * 0.38, weight: .medium))
            .foregroundStyle(.primary)
    }
}

private extension View {
    @ViewBuilder
    func toolbarGlassSurface<S: InsettableShape>(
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

enum SessionBarStyle {
    case glass
    case accessory
    case flat

    static var flatItemShape: some Shape {
        #if os(macOS)
        RoundedRectangle(cornerRadius: 6, style: .continuous)
        #else
        RoundedRectangle(cornerRadius: 15, style: .continuous).inset(by: 4)
        #endif
    }
}

private extension ColorScheme {
    var barGlassTint: Color? {
        self == .dark ? .black.opacity(0.38) : nil
    }
}

nonisolated private struct SessionBarStyleKey: EnvironmentKey {
    static let defaultValue = SessionBarStyle.glass
}

nonisolated extension EnvironmentValues {
    var sessionBarStyle: SessionBarStyle {
        get { self[SessionBarStyleKey.self] }
        set { self[SessionBarStyleKey.self] = newValue }
    }
}

struct SessionCommandBar: View {
    let controller: SessionController
    let plan: ToolbarPlan
    var axis = Axis.horizontal
    var style = SessionBarStyle.glass
    var onClose: (() -> Void)?
    var usesGlassContainer = true
    var glassNamespace: Namespace.ID? = nil
    #if os(iOS)
    var onScrubbingChanged: ((Bool) -> Void)? = nil
    #endif

    @ScaledMetric(relativeTo: .body) private var itemSize = ToolbarLayout.itemSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    #if os(iOS)
    @State private var isConfirmingDisconnect = false
    private let settings = AppSettings.shared

    private func requestDisconnect() {
        guard let onClose else { return }
        if settings.floatingToolbarConfirmDisconnect {
            isConfirmingDisconnect = true
        } else {
            onClose()
        }
    }
    #endif

    var body: some View {
        WithPerceptionTracking {
            Group {
                if usesGlassContainer {
                    GlassEffectContainerCompat(spacing: style == .flat ? 0 : ToolbarLayout.capsuleGroupSpacing) {
                        barItems
                    }
                } else {
                    barItems
                }
            }
            .menuOrderFixedCompat()
            .labelStyle(ItemLabelStyle(size: style == .accessory ? ToolbarLayout.itemSize : itemSize, style: style))
            .environment(\.sessionBarStyle, style)
            .buttonStyle(.plain)
            #if os(iOS)
            .font(.body.weight(.medium))
            .confirmationDialog(
                "Disconnect from \(controller.title)?",
                isPresented: $isConfirmingDisconnect,
                titleVisibility: .visible
            ) {
                Button("Disconnect", role: .destructive) { onClose?() }
                Button("Cancel", role: .cancel) {}
            }
            #else
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .font(.title2.weight(.medium))
            #endif
            .fixedSize(horizontal: style != .accessory, vertical: true)
        }
    }

    private var barItems: some View {
        AxisStack(axis, spacing: style == .glass ? ToolbarLayout.capsuleGroupSpacing : 0) {
            #if os(iOS)
            disconnectBarItem
            if style == .accessory {
                Spacer(minLength: ToolbarLayout.capsuleGroupSpacing)
            }
            #endif
            commandsBarItem
            #if os(iOS)
            if style == .accessory {
                Spacer(minLength: ToolbarLayout.capsuleGroupSpacing)
            }
            moreBarItem
            #else
            backdrop(CustomizeToolbarButton(controller: controller).help("Customize Toolbar"), in: Circle(), glassID: "commandBarCustomize")
            #endif
        }
    }

    #if os(iOS)
    @ViewBuilder
    private var disconnectBarItem: some View {
        if onClose != nil {
            disconnectBackdrop(
                Button(action: { requestDisconnect() }) {
                    Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right")
                        .foregroundStyle(style == .flat ? Color.red : Color.white)
                }
                .accessibilityShowsLargeContentViewer()
            )
        } else if style == .accessory {
            Color.clear.frame(width: ToolbarLayout.itemSize, height: ToolbarLayout.itemSize)
        }
    }

    private var moreBarItem: some View {
        let disconnectHandler: (() -> Void)? = onClose != nil ? { requestDisconnect() } : nil
        return backdrop(
            Menu {
                SessionMoreMenuView(
                    controller: controller,
                    overflowCommands: plan.overflow,
                    inBarCommands: plan.inBar,
                    onDisconnect: disconnectHandler
                )
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .resolutionPopover(
                controller: controller,
                isPresented: Binding(
                    get: { controller.isShowingResolution && !plan.inBar.contains(.resolution) },
                    set: { controller.isShowingResolution = $0 }))
            .remoteAppsPopover(
                controller: controller,
                isPresented: Binding(
                    get: { controller.local.isShowingIPadAppsPopover && !plan.inBar.contains(.remoteApps) },
                    set: { controller.local.isShowingIPadAppsPopover = $0 }))
            .accessibilityShowsLargeContentViewer(),
            in: Circle(),
            glassID: "commandBarMore"
        )
    }
    #endif

    @ViewBuilder
    private var commandsBarItem: some View {
        if !plan.inBar.isEmpty {
            let stack = AxisStack(axis, spacing: style == .accessory ? ToolbarLayout.accessoryItemSpacing : 0) {
                ForEach(plan.inBar) { command in
                    #if os(iOS)
                    if command == .remoteApps {
                        AppScrubberControl(
                            controller: controller,
                            size: style == .accessory ? ToolbarLayout.itemSize : itemSize,
                            glassTint: nil,
                            usesStandaloneGlass: false,
                            hostAxis: axis,
                            accessibilityID: "FloatingToolbar.AppScrubber",
                            onTap: { controller.local.isShowingIPadAppsPopover.toggle() },
                            onScrubbingChanged: onScrubbingChanged
                        )
                        .remoteAppsPopover(
                            controller: controller,
                            isPresented: Binding(
                                get: { controller.local.isShowingIPadAppsPopover && plan.inBar.contains(.remoteApps) },
                                set: { controller.local.isShowingIPadAppsPopover = $0 }
                            )
                        )
                    } else {
                        SessionCommandView(command: command, controller: controller, style: .barItem)
                            .accessibilityShowsLargeContentViewer()
                    }
                    #else
                    SessionCommandView(command: command, controller: controller, style: .barItem)
                        .help(String(localized: command.title))
                    #endif
                }
            }
            .padding(axis == .vertical ? .vertical : .horizontal, style == .flat ? 0 : ToolbarLayout.capsuleGroupPadding)

            #if os(iOS)
            if style == .flat {
                stack
            } else {
                stack.background {
                    backdrop(Color.clear, in: Capsule(), glassID: "commandBarCommands")
                }
            }
            #else
            backdrop(stack, in: Capsule(), glassID: "commandBarCommands")
            #endif
        }
    }

    #if os(iOS)
    @ViewBuilder
    private func disconnectBackdrop(_ content: some View) -> some View {
        let tint: Color? = switch style {
        case .glass, .accessory: Color(red: 0.78, green: 0.10, blue: 0.15).opacity(0.94)
        case .flat: nil
        }
        switch style {
        case .glass, .accessory:
            content
                .toolbarGlassSurface(in: Circle(), tint: tint, interactive: true, opaque: reduceTransparency)
                .optionalGlassEffectID("commandBarDisconnect", in: glassNamespace)
        case .flat:
            content
        }
    }
    #endif

    @ViewBuilder
    private func backdrop<S: InsettableShape>(_ content: some View, in shape: S, glassID: String) -> some View {
        switch style {
        case .glass:
            #if os(iOS)
            content
                .toolbarGlassSurface(in: shape, tint: colorScheme.barGlassTint, interactive: true, opaque: reduceTransparency)
                .optionalGlassEffectID(glassID, in: glassNamespace)
            #else
            content
                .glassEffectCompat(tint: colorScheme.barGlassTint, interactive: true, in: shape)
                .optionalGlassEffectID(glassID, in: glassNamespace)
            #endif
        case .accessory:
            #if os(iOS)
            content
                .toolbarGlassSurface(in: shape, tint: nil, interactive: true, opaque: reduceTransparency)
                .optionalGlassEffectID(glassID, in: glassNamespace)
            #else
            content
                .glassEffectCompat(interactive: true, in: shape)
                .optionalGlassEffectID(glassID, in: glassNamespace)
            #endif
        case .flat:
            content
        }
    }

    private struct ItemLabelStyle: LabelStyle {
        let size: CGFloat
        let style: SessionBarStyle

        func makeBody(configuration: Configuration) -> some View {
            let label = Label(configuration)
                .labelStyle(.iconOnly)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
            #if os(iOS)
            switch style {
            case .glass, .accessory: label.contentShape(.hoverEffect, Circle()).hoverEffect(.highlight)
            case .flat: label.contentShape(.hoverEffect, SessionBarStyle.flatItemShape).hoverEffect(.highlight)
            }
            #else
            label
            #endif
        }
    }
}

private extension View {
    @ViewBuilder
    func optionalGlassEffectID(_ id: String, in namespace: Namespace.ID?) -> some View {
        if let namespace {
            glassEffectIDCompat(id, in: namespace)
        } else {
            self
        }
    }
}
