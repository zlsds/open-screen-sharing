#if os(iOS)
import Perception
import SwiftUI
import UIKit

@MainActor
private final class AppScrubberIconCache {
    static let shared = AppScrubberIconCache()
    private let cache = NSCache<NSString, UIImage>()

    init() {
        cache.countLimit = 128
    }

    func image(cacheKey: String, dataProvider: () -> Data?) -> UIImage? {
        let key = cacheKey as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let data = dataProvider(), !data.isEmpty,
              let decoded = UIImage(data: data) else {
            return nil
        }
        cache.setObject(decoded, forKey: key)
        return decoded
    }
}

/// Tactile iOS 27 Liquid Glass app trigger and dual-axis direction-locked scrubber.
///
/// - Displays the live full-color macOS icon of the currently active Mac app.
/// - Tap: triggers `onTap` (or quick-switches to the previous app / switcher when `onTap == nil`).
/// - Drag right (horizontal): reveals a floating horizontal Liquid Glass capsule dock above the toolbar
///   with an external floating app name pill centered above the focused icon.
/// - Drag up (vertical): reveals a floating vertical Liquid Glass capsule dock stacked bottom-to-top
///   directly above the trigger with an external floating app name pill tracking on the right.
/// - Commits app activation only on finger lift so scrubbing never flashes intermediate windows.
struct AppScrubberControl: View {
    private enum ScrubDirection: Equatable {
        case right
        case left
        case up
        case down

        var isHorizontal: Bool {
            self == .right || self == .left
        }
    }

    private static let tapMoveThreshold: CGFloat = 10
    private static let axisLockThreshold: CGFloat = 12
    private static let horizontalStepDistance: CGFloat = 34
    private static let verticalStepDistance: CGFloat = 28
    private static let minHorizontalStepDistance: CGFloat = 18
    private static let minVerticalStepDistance: CGFloat = 16
    private static let edgeFadeLength: CGFloat = 14
    private static let initialAppsRefreshGrace: TimeInterval = 0.8
    private static let initialAppsRefreshFallback: TimeInterval = 2.5

    private static let baseIconSize: CGFloat = 38
    private static let focusedScale: CGFloat = 1.21
    private static let focusLensSize: CGFloat = 50
    private static let slotSize: CGFloat = 46
    private static let dockInset: CGFloat = 10
    private static let horizontalDockHeight: CGFloat = 62
    private static let verticalDockWidth: CGFloat = 64

    private static let selectionFeedback = UISelectionFeedbackGenerator()
    private static let commitFeedback = UIImpactFeedbackGenerator(style: .light)
    private static let revealFeedback = UIImpactFeedbackGenerator(style: .soft)

    let controller: SessionController
    var size: CGFloat = 44
    var glassTint: Color? = .black.opacity(0.24)
    var usesStandaloneGlass: Bool = true
    var hostAxis: Axis = .horizontal
    var accessibilityID: String = "AppScrubberControl"
    var onTap: (() -> Void)? = nil
    var onScrubbingChanged: ((Bool) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @GestureState private var isGestureActive = false
    @Namespace private var focusNamespace

    @State private var isTouching = false
    @State private var didExceedTapThreshold = false
    @State private var scrubDirection: ScrubDirection?
    @State private var activeScrubApps: [RemoteSSHAppItem] = []
    @State private var focusedIndex: Int = 0
    @State private var triggerGlobalMidX: CGFloat = 0
    @State private var triggerGlobalMidY: CGFloat = 0
    @State private var initialAppsRefreshTask: Task<Void, Never>?
    @State private var initialAppsRefreshGeneration: UInt64 = 0

    private var activeApp: RemoteSSHAppItem? {
        controller.sshRemoteApps.first(where: \.active) ?? controller.sshRemoteApps.first
    }

    private var orderedScrubApps: [RemoteSSHAppItem] {
        let raw = controller.sshRemoteApps
        guard !raw.isEmpty else { return [] }
        var seen = Set<String>()
        var result: [RemoteSSHAppItem] = []
        if let active = raw.first(where: \.active) {
            seen.insert(active.bundleID)
            result.append(active)
        }
        for app in raw where !seen.contains(app.bundleID) {
            seen.insert(app.bundleID)
            result.append(app)
        }
        return result
    }

    private var resolvedScreenWidth: CGFloat {
        let width = controller.sessionGeometry.size.width
        return width.isFinite && width > 0 ? width : 390
    }

    private var resolvedScreenHeight: CGFloat {
        let height = controller.sessionGeometry.size.height
        return height.isFinite && height > 0 ? height : 844
    }

    private var isInteractiveEnabled: Bool {
        controller.phase == .connected && !controller.local.isRemoteScreenLocked
    }

    private var accessibilityTitle: String {
        if let app = activeApp {
            return "\(app.name), \(String(localized: "App Switcher"))"
        }
        return String(localized: "App Switcher")
    }

    private var opensHorizontalBelow: Bool {
        guard triggerGlobalMidY > 0 else { return false }
        return (triggerGlobalMidY - size / 2) < (Self.horizontalDockHeight + 68)
    }

    private func overlayAlignment(for direction: ScrubDirection?) -> Alignment {
        switch direction {
        case .down:
            return .top
        case .right, .left:
            return opensHorizontalBelow ? .top : .bottom
        case .up, .none:
            return .bottom
        }
    }

    private func overlayScaleAnchor(for direction: ScrubDirection) -> UnitPoint {
        switch direction {
        case .down:
            return .top
        case .right, .left:
            return opensHorizontalBelow ? .top : .bottom
        case .up:
            return .bottom
        }
    }

    var body: some View {
        WithPerceptionTracking {
            let iconsRevision = controller.sshRemoteAppIconsRevision
            let currentApp = activeApp
            let isScrubbing = scrubDirection != nil

            triggerButton(activeApp: currentApp, iconsRevision: iconsRevision, isScrubbing: isScrubbing)
                .contentShape(Circle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .updating($isGestureActive) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            handleDragChanged(value)
                        }
                        .onEnded { value in
                            handleDragEnded(value)
                        }
                )
                .overlay(alignment: overlayAlignment(for: scrubDirection)) {
                    if let direction = scrubDirection, !activeScrubApps.isEmpty {
                        scrubberOverlay(direction: direction, apps: activeScrubApps, iconsRevision: iconsRevision)
                            .allowsHitTesting(false)
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .scale(scale: 0.88, anchor: overlayScaleAnchor(for: direction)).combined(with: .opacity)
                            )
                    }
                }
                .zIndex(isScrubbing ? 100 : 1)
                .onGeometryChangeCompat(for: CGPoint.self) { proxy in
                    let frame = proxy.frame(in: .global)
                    return CGPoint(x: frame.midX, y: frame.midY)
                } action: { center in
                    if center.x.isFinite, abs(triggerGlobalMidX - center.x) > 0.5 {
                        triggerGlobalMidX = center.x
                    }
                    if center.y.isFinite, abs(triggerGlobalMidY - center.y) > 0.5 {
                        triggerGlobalMidY = center.y
                    }
                }
                .onAppear {
                    scheduleInitialAppsRefreshIfNeeded()
                }
                .onChangeCompat(of: controller.phase) { phase in
                    if phase == .connected {
                        scheduleInitialAppsRefreshIfNeeded()
                    } else {
                        cancelInitialAppsRefresh()
                        if scrubDirection != nil {
                            dismissScrubberWithoutCommit()
                        }
                    }
                }
                .onChangeCompat(of: controller.computerID) { _ in
                    dismissScrubberWithoutCommit()
                    scheduleInitialAppsRefreshIfNeeded()
                }
                .onChangeCompat(of: controller.hasPicture) { hasPicture in
                    if hasPicture {
                        scheduleInitialAppsRefreshIfNeeded()
                    }
                }
                .onChangeCompat(of: controller.isControlling) { controlling in
                    if !controlling {
                        dismissScrubberWithoutCommit()
                    }
                }
                .onChangeCompat(of: isGestureActive) { active in
                    if !active && (scrubDirection != nil || isTouching) {
                        dismissScrubberWithoutCommit()
                    }
                }
                .onDisappear {
                    cancelInitialAppsRefresh()
                    dismissScrubberWithoutCommit()
                }
                .contentShape(.hoverEffect, Circle())
                .hoverEffect()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: accessibilityTitle))
                .accessibilityHint(Text("Tap to open apps. Drag right or up to scrub between running Mac apps."))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    handleTap()
                }
                .accessibilityIdentifier(accessibilityID)
        }
    }

    // MARK: - Trigger Button

    @ViewBuilder
    private func triggerButton(
        activeApp: RemoteSSHAppItem?,
        iconsRevision: Int,
        isScrubbing: Bool
    ) -> some View {
        let iconSize: CGFloat = size >= 40 ? 28 : max(18, size - 8)
        let cornerRadius: CGFloat = size >= 40 ? 7 : 5
        let iconShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        ZStack {
            if let app = activeApp {
                appIconImage(for: app, iconsRevision: iconsRevision, size: iconSize, cornerRadius: cornerRadius)
                    .overlay {
                        iconShape
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.22), radius: 2, x: 0, y: 1)
            } else {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: size >= 40 ? 15 : 13, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.92))
            }
        }
        .frame(width: size, height: size)
        .triggerGlassSurface(
            standalone: usesStandaloneGlass,
            opaque: reduceTransparency,
            tint: isScrubbing ? Color.white.opacity(0.24) : glassTint
        )
        .scaleEffect(!reduceMotion && isTouching && !isScrubbing ? 0.94 : 1.0)
        .animation(reduceMotion ? nil : .spring(duration: 0.20, bounce: 0.14), value: isTouching)
        .animation(reduceMotion ? nil : .spring(duration: 0.20, bounce: 0.14), value: isScrubbing)
    }

    // MARK: - Floating Liquid Glass Scrubber Overlays

    @ViewBuilder
    private func scrubberOverlay(
        direction: ScrubDirection,
        apps: [RemoteSSHAppItem],
        iconsRevision: Int
    ) -> some View {
        switch direction {
        case .right:
            horizontalScrubberOverlay(apps: apps, iconsRevision: iconsRevision, isLeftward: false, opensBelow: opensHorizontalBelow)
        case .left:
            horizontalScrubberOverlay(apps: apps, iconsRevision: iconsRevision, isLeftward: true, opensBelow: opensHorizontalBelow)
        case .up:
            verticalScrubberOverlay(apps: apps, iconsRevision: iconsRevision, opensBelow: false)
        case .down:
            verticalScrubberOverlay(apps: apps, iconsRevision: iconsRevision, opensBelow: true)
        }
    }

    private struct ScrubberViewport {
        let visibleCount: Int
        let dockLength: CGFloat
        let scrollOffset: CGFloat
        let maxScrollOffset: CGFloat

        var isScrollable: Bool { maxScrollOffset > 0.5 }
        var hasLowerIndexOverflow: Bool { scrollOffset > 0.5 }
        var hasHigherIndexOverflow: Bool { scrollOffset < maxScrollOffset - 0.5 }
    }

    private func scrubberViewport(
        appCount: Int,
        maxDockLength: CGFloat,
        focusedIndex: Int
    ) -> ScrubberViewport {
        let maxVisible = max(2, Int(floor((maxDockLength - Self.dockInset * 2) / Self.slotSize)))
        let visibleCount = min(appCount, maxVisible)
        let dockLength = CGFloat(visibleCount) * Self.slotSize + Self.dockInset * 2
        let maxScrollOffset = CGFloat(max(0, appCount - visibleCount)) * Self.slotSize
        let viewportLength = CGFloat(visibleCount) * Self.slotSize
        let idealOffset = (CGFloat(focusedIndex) + 0.5) * Self.slotSize - viewportLength / 2
        let scrollOffset = min(max(idealOffset, 0), maxScrollOffset)
        return ScrubberViewport(
            visibleCount: visibleCount,
            dockLength: dockLength,
            scrollOffset: scrollOffset,
            maxScrollOffset: maxScrollOffset
        )
    }

    private func horizontalScrubberOverlay(
        apps: [RemoteSSHAppItem],
        iconsRevision: Int,
        isLeftward: Bool,
        opensBelow: Bool
    ) -> some View {
        let clampedIndex = min(max(focusedIndex, 0), max(0, apps.count - 1))
        let visualIndex = isLeftward ? max(0, apps.count - 1 - clampedIndex) : clampedIndex
        let maxDockWidth = max(Self.slotSize * 2 + Self.dockInset * 2, resolvedScreenWidth - 24)
        let viewport = scrubberViewport(
            appCount: apps.count,
            maxDockLength: maxDockWidth,
            focusedIndex: visualIndex
        )
        let dockWidth = viewport.dockLength
        let dockOffsetX = horizontalDockOffsetX(dockWidth: dockWidth, alignTrailing: isLeftward)
        let focusedApp = apps[clampedIndex]
        let positionText = viewport.isScrollable ? "\(clampedIndex + 1)/\(apps.count)" : nil
        let pillOffsetX = horizontalPillOffsetX(
            dockWidth: dockWidth,
            dockOffsetX: dockOffsetX,
            focusedIndex: visualIndex,
            scrollOffset: viewport.scrollOffset,
            showsCounter: viewport.isScrollable
        )
        let orderedItems: [(offset: Int, element: RemoteSSHAppItem)] = isLeftward
            ? Array(apps.enumerated().reversed())
            : Array(apps.enumerated())

        let dockContent = HStack(spacing: 0) {
                ForEach(orderedItems, id: \.element.id) { index, app in
                    scrubberIconSlot(
                        app: app,
                        isFocused: index == clampedIndex,
                        iconsRevision: iconsRevision
                    )
                }
            }
            .padding(.horizontal, Self.dockInset)
            .fixedSize(horizontal: true, vertical: false)
            .offset(x: -viewport.scrollOffset)
            .frame(width: dockWidth, height: Self.horizontalDockHeight, alignment: .leading)
            .scrubberEdgeFadeMask(
                isEnabled: viewport.isScrollable,
                isHorizontal: true,
                length: dockWidth,
                fadeStart: viewport.hasLowerIndexOverflow,
                fadeEnd: viewport.hasHigherIndexOverflow,
                fadeLength: Self.edgeFadeLength
            )
            .clipShape(Capsule())
            .scrubberDockGlassSurface(opaque: reduceTransparency, usesNativeGlass: usesStandaloneGlass)
            .animation(reduceMotion ? nil : .spring(duration: 0.20, bounce: 0.18), value: clampedIndex)
            .overlay(alignment: opensBelow ? .top : .bottom) {
                // External floating app name pill centered directly above (or below) the focused icon.
                floatingAppNamePill(name: focusedApp.name, positionText: positionText)
                    .fixedSize()
                    .offset(
                        x: pillOffsetX,
                        y: opensBelow ? (Self.horizontalDockHeight + 10) : -(Self.horizontalDockHeight + 10)
                    )
                    .animation(reduceMotion ? nil : .spring(duration: 0.20, bounce: 0.14), value: clampedIndex)
            }

        return Group {
            if usesStandaloneGlass {
                GlassEffectContainerCompat { dockContent }
            } else {
                dockContent
            }
        }
        .offset(x: dockOffsetX, y: opensBelow ? (size + 16) : -(size + 21))
    }

    private func verticalScrubberOverlay(
        apps: [RemoteSSHAppItem],
        iconsRevision: Int,
        opensBelow: Bool
    ) -> some View {
        let clampedIndex = min(max(focusedIndex, 0), max(0, apps.count - 1))
        let offsetsBesideRail = hostAxis == .vertical
        let verticalAnchorOffset: CGFloat = offsetsBesideRail ? 0 : (opensBelow ? (size + 14) : -(size + 14))
        let availableSpace: CGFloat
        if triggerGlobalMidY > 0 {
            if offsetsBesideRail {
                availableSpace = opensBelow
                    ? (resolvedScreenHeight - (triggerGlobalMidY - size / 2) - 16)
                    : ((triggerGlobalMidY + size / 2) - 16)
            } else {
                availableSpace = opensBelow
                    ? (resolvedScreenHeight - triggerGlobalMidY - size / 2 - 28)
                    : (triggerGlobalMidY - size / 2 - 28)
            }
        } else {
            availableSpace = resolvedScreenHeight - size - 150
        }
        let availableHeight = max(Self.slotSize * 2 + Self.dockInset * 2, availableSpace)
        let viewport = scrubberViewport(
            appCount: apps.count,
            maxDockLength: availableHeight,
            focusedIndex: clampedIndex
        )
        let dockHeight = viewport.dockLength
        let dockOffsetX = verticalDockOffsetX()
        let focusedApp = apps[clampedIndex]
        let positionText = viewport.isScrollable ? "\(clampedIndex + 1)/\(apps.count)" : nil
        let placesPillOnLeft = shouldPlaceVerticalPillOnLeft(dockOffsetX: dockOffsetX)
        let focusedSlotOffset = Self.dockInset + CGFloat(clampedIndex) * Self.slotSize - viewport.scrollOffset
        let orderedItems: [(offset: Int, element: RemoteSSHAppItem)] = opensBelow
            ? Array(apps.enumerated())
            : Array(apps.enumerated().reversed())
        let pillAlignment: Alignment = opensBelow
            ? (placesPillOnLeft ? .topTrailing : .topLeading)
            : (placesPillOnLeft ? .bottomTrailing : .bottomLeading)

        let dockContent = VStack(spacing: 0) {
                ForEach(orderedItems, id: \.element.id) { index, app in
                    scrubberIconSlot(
                        app: app,
                        isFocused: index == clampedIndex,
                        iconsRevision: iconsRevision
                    )
                }
            }
            .padding(.vertical, Self.dockInset)
            .fixedSize(horizontal: false, vertical: true)
            .offset(y: opensBelow ? -viewport.scrollOffset : viewport.scrollOffset)
            .frame(width: Self.verticalDockWidth, height: dockHeight, alignment: opensBelow ? .top : .bottom)
            .scrubberEdgeFadeMask(
                isEnabled: viewport.isScrollable,
                isHorizontal: false,
                length: dockHeight,
                fadeStart: opensBelow ? viewport.hasLowerIndexOverflow : viewport.hasHigherIndexOverflow,
                fadeEnd: opensBelow ? viewport.hasHigherIndexOverflow : viewport.hasLowerIndexOverflow,
                fadeLength: Self.edgeFadeLength
            )
            .clipShape(Capsule())
            .scrubberDockGlassSurface(opaque: reduceTransparency, usesNativeGlass: usesStandaloneGlass)
            .animation(reduceMotion ? nil : .spring(duration: 0.20, bounce: 0.18), value: clampedIndex)
            .overlay(alignment: pillAlignment) {
                // External floating app name pill tracking vertically in lockstep with the focused icon.
                floatingAppNamePill(name: focusedApp.name, positionText: positionText)
                    .fixedSize()
                    .frame(height: Self.slotSize, alignment: .center)
                    .offset(
                        x: placesPillOnLeft ? -(Self.verticalDockWidth + 12) : (Self.verticalDockWidth + 12),
                        y: opensBelow ? focusedSlotOffset : -focusedSlotOffset
                    )
                    .animation(reduceMotion ? nil : .spring(duration: 0.20, bounce: 0.14), value: clampedIndex)
            }

        return Group {
            if usesStandaloneGlass {
                GlassEffectContainerCompat { dockContent }
            } else {
                dockContent
            }
        }
        .offset(x: dockOffsetX, y: verticalAnchorOffset)
    }

    private func scrubberIconSlot(
        app: RemoteSSHAppItem,
        isFocused: Bool,
        iconsRevision: Int
    ) -> some View {
        let iconShape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return ZStack {
            if isFocused {
                Circle()
                    .fill(reduceTransparency ? Color.white : Color.white.opacity(0.46))
                    .overlay {
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.90), Color.white.opacity(0.24)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1.0
                            )
                    }
                    .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 3)
                    .frame(width: Self.focusLensSize, height: Self.focusLensSize)
                    .matchedGeometryEffect(id: "scrubberFocusLens", in: focusNamespace)
            }

            appIconImage(for: app, iconsRevision: iconsRevision, size: Self.baseIconSize, cornerRadius: 9)
                .overlay {
                    iconShape
                        .strokeBorder(
                            Color.white.opacity(isFocused ? 0.34 : 0.14),
                            lineWidth: isFocused ? 0.75 : 0.5
                        )
                        .allowsHitTesting(false)
                }
                .scaleEffect(isFocused ? Self.focusedScale : 1.0)
                .shadow(
                    color: .black.opacity(isFocused ? 0.26 : 0.10),
                    radius: isFocused ? 7 : 2,
                    x: 0,
                    y: isFocused ? 3 : 1
                )
        }
        .frame(width: Self.slotSize, height: Self.slotSize)
    }

    private func floatingAppNamePill(
        name: String,
        positionText: String? = nil
    ) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.black.opacity(0.88))
                .lineLimit(1)

            if let positionText {
                Text(verbatim: positionText)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.black.opacity(0.46))
                    .lineLimit(1)
            }
        }
        .fixedSize()
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            if reduceTransparency {
                Capsule()
                    .fill(Color(white: 0.96))
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5)
                    }
            } else {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay {
                        Capsule()
                            .fill(Color.white.opacity(0.78))
                    }
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.88), lineWidth: 0.75)
                    }
            }
        }
        .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 4)
        .environment(\.colorScheme, .light)
    }

    // MARK: - App Icon Rendering

    @ViewBuilder
    private func appIconImage(
        for app: RemoteSSHAppItem,
        iconsRevision: Int,
        size: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        let _ = iconsRevision
        let hostPrefix = controller.computerID?.uuidString ?? controller.activeAddress.host
        let cacheKey = "\(hostPrefix):\(app.bundleID)"
        let decodedImage = AppScrubberIconCache.shared.image(cacheKey: cacheKey) {
            controller.cachedRemoteAppIconData(for: app.bundleID)
        }
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        Group {
            if let decodedImage {
                Image(uiImage: decodedImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                let tint = Self.fallbackTint(for: app.bundleID)
                ZStack {
                    LinearGradient(
                        colors: [tint.opacity(0.88), tint.opacity(0.58)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: Self.fallbackSymbol(for: app))
                        .font(.system(size: size * 0.48, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
    }

    // MARK: - Gesture Handling

    private func handleDragChanged(_ value: DragGesture.Value) {
        if !isTouching {
            isTouching = true
            didExceedTapThreshold = false
        }

        let dx = value.translation.width
        let dy = value.translation.height
        let distance = hypot(dx, dy)

        if distance >= Self.tapMoveThreshold {
            didExceedTapThreshold = true
        }

        if let direction = scrubDirection {
            updateFocusedIndex(for: direction, translation: value.translation)
            return
        }

        guard distance >= Self.axisLockThreshold, isInteractiveEnabled else { return }

        let nextDirection: ScrubDirection?
        if abs(dy) > abs(dx) && abs(dy) >= Self.axisLockThreshold {
            nextDirection = dy < 0 ? .up : .down
        } else if abs(dx) >= abs(dy) && abs(dx) >= Self.axisLockThreshold {
            nextDirection = dx >= 0 ? .right : .left
        } else {
            nextDirection = nil
        }

        guard let lockedDirection = nextDirection else { return }

        let candidates = orderedScrubApps
        guard !candidates.isEmpty else {
            scheduleInitialAppsRefreshIfNeeded()
            return
        }

        activeScrubApps = candidates
        focusedIndex = 0
        Self.selectionFeedback.prepare()
        Self.commitFeedback.prepare()
        Self.revealFeedback.impactOccurred(intensity: 0.55)
        onScrubbingChanged?(true)

        withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.22, bounce: 0.18)) {
            scrubDirection = lockedDirection
        }
        updateFocusedIndex(for: lockedDirection, translation: value.translation)
    }

    private func stepDistance(for direction: ScrubDirection, appCount: Int) -> CGFloat {
        let steps = max(1, appCount - 1)
        switch direction {
        case .right:
            let sweepBudget: CGFloat
            if triggerGlobalMidX > 0 {
                sweepBudget = max(140, resolvedScreenWidth - triggerGlobalMidX - 24 - Self.axisLockThreshold)
            } else {
                sweepBudget = max(140, resolvedScreenWidth - 96 - Self.axisLockThreshold)
            }
            let idealStep = sweepBudget / CGFloat(steps)
            return min(Self.horizontalStepDistance, max(Self.minHorizontalStepDistance, idealStep))
        case .left:
            let sweepBudget: CGFloat
            if triggerGlobalMidX > 0 {
                sweepBudget = max(140, triggerGlobalMidX - 24 - Self.axisLockThreshold)
            } else {
                sweepBudget = max(140, resolvedScreenWidth - 96 - Self.axisLockThreshold)
            }
            let idealStep = sweepBudget / CGFloat(steps)
            return min(Self.horizontalStepDistance, max(Self.minHorizontalStepDistance, idealStep))
        case .up:
            let available = triggerGlobalMidY > 0
                ? (triggerGlobalMidY - size / 2 - 28)
                : (resolvedScreenHeight - size - 150)
            let sweepBudget = max(120, min(320, available) - Self.axisLockThreshold)
            let idealStep = sweepBudget / CGFloat(steps)
            return min(Self.verticalStepDistance, max(Self.minVerticalStepDistance, idealStep))
        case .down:
            let available = triggerGlobalMidY > 0
                ? (resolvedScreenHeight - triggerGlobalMidY - size / 2 - 28)
                : (resolvedScreenHeight - size - 150)
            let sweepBudget = max(120, min(320, available) - Self.axisLockThreshold)
            let idealStep = sweepBudget / CGFloat(steps)
            return min(Self.verticalStepDistance, max(Self.minVerticalStepDistance, idealStep))
        }
    }

    private func updateFocusedIndex(for direction: ScrubDirection, translation: CGSize) {
        guard !activeScrubApps.isEmpty else { return }
        let step = stepDistance(for: direction, appCount: activeScrubApps.count)
        let travel: CGFloat
        switch direction {
        case .right:
            travel = max(0, translation.width - Self.axisLockThreshold)
        case .left:
            travel = max(0, -translation.width - Self.axisLockThreshold)
        case .up:
            travel = max(0, -translation.height - Self.axisLockThreshold)
        case .down:
            travel = max(0, translation.height - Self.axisLockThreshold)
        }
        let rawStep = Int(floor(travel / step))
        let nextIndex = min(max(rawStep, 0), activeScrubApps.count - 1)
        if nextIndex != focusedIndex {
            focusedIndex = nextIndex
            Self.selectionFeedback.selectionChanged()
            Self.selectionFeedback.prepare()
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value) {
        let committedDirection = scrubDirection
        let committedApps = activeScrubApps
        let committedIndex = focusedIndex
        let wasDrag = didExceedTapThreshold || committedDirection != nil

        isTouching = false
        didExceedTapThreshold = false

        if committedDirection != nil {
            withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.18, bounce: 0.08)) {
                scrubDirection = nil
            }
            activeScrubApps = []
            focusedIndex = 0
            onScrubbingChanged?(false)

            if isInteractiveEnabled, committedApps.indices.contains(committedIndex) {
                let targetApp = committedApps[committedIndex]
                if committedIndex > 0 || !targetApp.active {
                    Self.commitFeedback.impactOccurred()
                    controller.activateSSHRemoteApp(targetApp)
                }
            }
        } else if !wasDrag {
            handleTap()
        }
    }

    private func dismissScrubberWithoutCommit() {
        let wasScrubbing = scrubDirection != nil
        isTouching = false
        didExceedTapThreshold = false
        if scrubDirection != nil {
            withAnimation(reduceMotion ? .easeOut(duration: 0.14) : .spring(duration: 0.18, bounce: 0.08)) {
                scrubDirection = nil
            }
        }
        activeScrubApps = []
        focusedIndex = 0
        if wasScrubbing {
            onScrubbingChanged?(false)
        }
    }

    private func handleTap() {
        if let onTap {
            Self.commitFeedback.impactOccurred()
            onTap()
            return
        }

        let apps = orderedScrubApps
        if isInteractiveEnabled, apps.count >= 2 {
            Self.commitFeedback.impactOccurred()
            controller.activateSSHRemoteApp(apps[1])
        } else if controller.isControlling && !controller.secureInput && !controller.local.isRemoteScreenLocked {
            Self.commitFeedback.impactOccurred()
            controller.beginOrStepRemoteAppSwitcher(backward: false)
        } else {
            controller.refreshSSHRemoteApps(force: true)
        }
    }

    private func requestInitialAppsRefreshIfNeeded() {
        guard controller.info.platform == .mac, controller.phase == .connected else { return }
        controller.refreshSSHRemoteApps(force: false)
    }

    private func scheduleInitialAppsRefreshIfNeeded() {
        guard controller.info.platform == .mac, controller.phase == .connected else {
            cancelInitialAppsRefresh()
            return
        }
        initialAppsRefreshTask?.cancel()
        initialAppsRefreshGeneration &+= 1
        let generation = initialAppsRefreshGeneration
        let delay = controller.hasPicture ? Self.initialAppsRefreshGrace : Self.initialAppsRefreshFallback
        initialAppsRefreshTask = Task { @MainActor in
            try? await Task.sleep(seconds: delay)
            guard !Task.isCancelled, initialAppsRefreshGeneration == generation else { return }
            requestInitialAppsRefreshIfNeeded()
            initialAppsRefreshTask = nil
        }
    }

    private func cancelInitialAppsRefresh() {
        initialAppsRefreshGeneration &+= 1
        initialAppsRefreshTask?.cancel()
        initialAppsRefreshTask = nil
    }

    // MARK: - Positioning & Screen Clamping

    private func horizontalDockOffsetX(dockWidth: CGFloat, alignTrailing: Bool = false) -> CGFloat {
        guard triggerGlobalMidX > 0 else { return 0 }
        let screenW = resolvedScreenWidth
        let margin: CGFloat = 12
        if dockWidth + margin * 2 >= screenW {
            return screenW / 2 - triggerGlobalMidX
        }
        // Align index 0 above/below the trigger so thumb movement tracks across icons naturally.
        let index0LocalX = alignTrailing
            ? (dockWidth / 2 - Self.dockInset - Self.slotSize / 2)
            : (-dockWidth / 2 + Self.dockInset + Self.slotSize / 2)
        let desiredCenterX = triggerGlobalMidX - index0LocalX
        let minCenterX = margin + dockWidth / 2
        let maxCenterX = screenW - margin - dockWidth / 2
        let clampedCenterX = min(max(desiredCenterX, minCenterX), maxCenterX)
        return clampedCenterX - triggerGlobalMidX
    }

    private func horizontalPillOffsetX(
        dockWidth: CGFloat,
        dockOffsetX: CGFloat,
        focusedIndex: Int,
        scrollOffset: CGFloat,
        showsCounter: Bool
    ) -> CGFloat {
        let rawLocalX = -dockWidth / 2 + Self.dockInset + (CGFloat(focusedIndex) + 0.5) * Self.slotSize - scrollOffset
        guard triggerGlobalMidX > 0 else { return rawLocalX }
        let screenW = resolvedScreenWidth
        let dockGlobalCenterX = triggerGlobalMidX + dockOffsetX
        let edgeGuard: CGFloat = showsCounter ? 72 : 58
        guard screenW > edgeGuard * 2 else { return rawLocalX }
        let minLocalX = edgeGuard - dockGlobalCenterX
        let maxLocalX = (screenW - edgeGuard) - dockGlobalCenterX
        return min(max(rawLocalX, minLocalX), maxLocalX)
    }

    private func verticalDockOffsetX() -> CGFloat {
        guard triggerGlobalMidX > 0 else { return 0 }
        let screenW = resolvedScreenWidth
        let margin: CGFloat = 12
        let halfWidth = Self.verticalDockWidth / 2
        guard screenW > Self.verticalDockWidth + margin * 2 else {
            return screenW / 2 - triggerGlobalMidX
        }
        let desiredCenterX: CGFloat
        if hostAxis == .vertical {
            // Shift inward beside a vertical side rail so the scrubber never overlaps rail buttons or the collapse handle.
            let railClearance = size / 2 + halfWidth + 12
            desiredCenterX = triggerGlobalMidX > screenW / 2
                ? (triggerGlobalMidX - railClearance)
                : (triggerGlobalMidX + railClearance)
        } else {
            desiredCenterX = triggerGlobalMidX
        }
        let clampedCenterX = min(max(desiredCenterX, margin + halfWidth), screenW - margin - halfWidth)
        return clampedCenterX - triggerGlobalMidX
    }

    private func shouldPlaceVerticalPillOnLeft(dockOffsetX: CGFloat) -> Bool {
        guard triggerGlobalMidX > 0 else { return false }
        let dockRightEdge = triggerGlobalMidX + dockOffsetX + Self.verticalDockWidth / 2
        return (resolvedScreenWidth - dockRightEdge) < 120
    }

    // MARK: - Fallback Symbols & Tints

    private static func fallbackSymbol(for app: RemoteSSHAppItem) -> String {
        let lower = (app.bundleID + " " + app.name).lowercased()
        if lower.contains("safari") { return "safari" }
        if lower.contains("finder") { return "folder" }
        if lower.contains("terminal") || lower.contains("iterm") || lower.contains("ghostty") || lower.contains("warp") { return "terminal" }
        if lower.contains("xcode") { return "hammer" }
        if lower.contains("vscode") || lower.contains("code") || lower.contains("cursor") { return "chevron.left.forwardslash.chevron.right" }
        if lower.contains("chrome") || lower.contains("firefox") || lower.contains("arc") || lower.contains("edge") || lower.contains("brave") { return "globe" }
        if lower.contains("messages") || lower.contains("imessage") { return "message" }
        if lower.contains("wechat") || lower.contains("slack") || lower.contains("discord") || lower.contains("telegram") { return "bubble.left.and.bubble.right" }
        if lower.contains("mail") { return "envelope" }
        if lower.contains("notes") || lower.contains("obsidian") || lower.contains("notion") { return "note.text" }
        if lower.contains("calendar") { return "calendar" }
        if lower.contains("music") || lower.contains("spotify") { return "music.note" }
        if lower.contains("photos") { return "photo" }
        if lower.contains("settings") || lower.contains("preferences") { return "gearshape" }
        if lower.contains("activitymonitor") { return "waveform.path.ecg" }
        return "app.fill"
    }

    private static func fallbackTint(for seed: String) -> Color {
        let palette: [Color] = [.blue, .indigo, .teal, .mint, .orange, .pink, .purple, .cyan]
        var hash: UInt64 = 5381
        for byte in seed.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

private extension View {
    @ViewBuilder
    func scrubberEdgeFadeMask(
        isEnabled: Bool,
        isHorizontal: Bool,
        length: CGFloat,
        fadeStart: Bool,
        fadeEnd: Bool,
        fadeLength: CGFloat = 14
    ) -> some View {
        if isEnabled {
            let fraction = min(0.25, fadeLength / max(length, 1))
            let stops: [Gradient.Stop] = [
                .init(color: fadeStart ? .clear : .black, location: 0),
                .init(color: .black, location: fraction),
                .init(color: .black, location: 1 - fraction),
                .init(color: fadeEnd ? .clear : .black, location: 1)
            ]
            mask {
                LinearGradient(
                    gradient: Gradient(stops: stops),
                    startPoint: isHorizontal ? .leading : .top,
                    endPoint: isHorizontal ? .trailing : .bottom
                )
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func triggerGlassSurface(standalone: Bool, opaque: Bool, tint: Color?) -> some View {
        if !standalone {
            background {
                if let tint {
                    Circle()
                        .fill(tint)
                        .allowsHitTesting(false)
                }
            }
        } else if opaque {
            background(Color(white: 0.16), in: Circle())
                .overlay {
                    if let tint {
                        Circle()
                            .fill(tint)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        } else {
            glassEffectCompat(tint: tint, interactive: true, in: Circle())
        }
    }

    @ViewBuilder
    func scrubberDockGlassSurface(opaque: Bool, usesNativeGlass: Bool = true) -> some View {
        if opaque {
            background(Color(white: 0.94), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.black.opacity(0.14), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.26), radius: 18, x: 0, y: 8)
                .environment(\.colorScheme, .light)
        } else if usesNativeGlass, #available(iOS 26, *) {
            glassEffect(.regular.tint(Color.white.opacity(0.22)), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.62), Color.white.opacity(0.16)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.28), radius: 20, x: 0, y: 8)
                .environment(\.colorScheme, .light)
        } else {
            background {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay {
                        Capsule()
                            .fill(Color.white.opacity(0.24))
                    }
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.68), Color.white.opacity(0.18)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.28), radius: 20, x: 0, y: 8)
            .environment(\.colorScheme, .light)
        }
    }
}
#endif
