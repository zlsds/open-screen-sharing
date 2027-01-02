import Foundation
import Perception
import SwiftUI
#if os(iOS)
import UIKit
private typealias RemoteAppPlatformImage = UIImage
#else
import AppKit
private typealias RemoteAppPlatformImage = NSImage
#endif

@MainActor
private final class RemoteAppIconImageCache {
    static let shared = RemoteAppIconImageCache()
    private let cache = NSCache<NSString, RemoteAppPlatformImage>()

    init() {
        cache.countLimit = 128
    }

    func image(cacheKey: String, dataProvider: () -> Data?) -> RemoteAppPlatformImage? {
        let key = cacheKey as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let data = dataProvider(), !data.isEmpty,
              let decoded = RemoteAppPlatformImage(data: data) else {
            return nil
        }
        cache.setObject(decoded, forKey: key)
        return decoded
    }
}

struct RemoteAppsView: View {
    let controller: SessionController
    var onEditDeck: () -> Void
    var bodyHeight: CGFloat? = nil
    var showsBackground: Bool = false
    var showsHeaderEditButton: Bool = true

    private let settings = AppSettings.shared
    private let iconShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    private let bannerShape = RoundedRectangle(cornerRadius: 18, style: .continuous)
    private let actionShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
    private let gridColumns = Array(repeating: GridItem(.flexible(minimum: 48), spacing: 10), count: 5)

    #if os(iOS)
    private static let clickFeedback = UIImpactFeedbackGenerator(style: .light)
    #endif

    private struct PinnedFavoriteApp: Identifiable {
        let id: UUID
        let name: String
        let sfSymbol: String
        let openDelayMs: Int
    }

    private var isMacHost: Bool {
        controller.info.platform != .pc
    }

    private var isControllingUnlocked: Bool {
        controller.isControlling && !controller.secureInput && !controller.local.isRemoteScreenLocked
    }

    private var pinnedFavoriteApps: [PinnedFavoriteApp] {
        let sshNames = Set(controller.sshRemoteApps.map { $0.name.lowercased() })
        return settings.portraitControlDeck(for: controller.info.platform).compactMap { tile in
            guard case .openApp(let name, let sfSymbol, let openDelayMs, _) = tile.action else {
                return nil
            }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !sshNames.contains(trimmed.lowercased()) else {
                return nil
            }
            return PinnedFavoriteApp(
                id: tile.id,
                name: trimmed,
                sfSymbol: sfSymbol.isEmpty ? "app.fill" : sfSymbol,
                openDelayMs: openDelayMs
            )
        }
    }

    var body: some View {
        WithPerceptionTracking {
            let iconsRevision = controller.sshRemoteAppIconsRevision
            let sshApps = isMacHost ? controller.sshRemoteApps : []
            let pinnedApps = pinnedFavoriteApps

            let content = ZStack {
                if let pendingName = controller.local.pendingAppSearchName {
                    pendingSearchBanner(appName: pendingName)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else {
                    mainCanvas(
                        sshApps: sshApps,
                        pinnedApps: pinnedApps,
                        iconsRevision: iconsRevision
                    )
                }

                if controller.local.isRemoteSwitcherChordActive {
                    switcherChordOverlay
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                }
            }
            .onAppear {
                if isMacHost {
                    controller.refreshSSHRemoteApps(force: false)
                }
            }
            .onChangeCompat(of: controller.computerID) { _ in
                if isMacHost {
                    controller.refreshSSHRemoteApps(force: false)
                }
            }
            .onChangeCompat(of: controller.phase) { phase in
                if isMacHost, phase == .connected {
                    controller.refreshSSHRemoteApps(force: false)
                }
            }

            if let bodyHeight {
                content
                    .frame(height: bodyHeight)
                    .background(showsBackground ? Color(white: 0.065) : Color.clear)
            } else {
                content
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: 360)
                    .frame(minHeight: 156, idealHeight: 240, maxHeight: 320)
                    .padding(12)
                    .background(showsBackground ? Color(white: 0.065) : Color.clear)
                    .environment(\.colorScheme, .dark)
            }
        }
    }

    @ViewBuilder
    private func mainCanvas(
        sshApps: [RemoteSSHAppItem],
        pinnedApps: [PinnedFavoriteApp],
        iconsRevision: Int
    ) -> some View {
        if isMacHost && sshApps.isEmpty && pinnedApps.isEmpty {
            emptyMacState
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 10) {
                    LazyVGrid(columns: gridColumns, spacing: 10) {
                        ForEach(sshApps) { app in
                            sshAppTile(app, iconsRevision: iconsRevision)
                        }
                        ForEach(pinnedApps) { favorite in
                            pinnedFavoriteTile(favorite)
                        }
                        if isMacHost {
                            refreshGridTile
                        } else {
                            pcSwitcherGridTile
                            editDeckGridTile
                        }
                    }
                    .padding(.horizontal, bodyHeight == nil ? 0 : 4)
                    .padding(.vertical, 6)

                    if isMacHost && sshApps.isEmpty && controller.sshRemoteAppsError != nil {
                        sshErrorCompactHint
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var emptyMacState: some View {
        if controller.isLoadingSSHRemoteApps {
            ProgressView()
                .controlSize(.regular)
                .tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if controller.sshRemoteAppsError != nil {
            VStack(spacing: 10) {
                Image(systemName: "terminal")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                Text(String(localized: "开启 Mac「远程登录 (SSH)」即可自动同步应用与图标"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                Button {
                    triggerHaptic()
                    controller.refreshSSHRemoteApps(force: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                        .glassEffectCompat(tint: .black.opacity(0.24), interactive: true, in: Circle())
                }
                .buttonStyle(RemoteAppsPressStyle(cornerRadius: 22))
                .accessibilityLabel(Text("Refresh Apps"))
                .contextMenu {
                    utilityContextMenuItems
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Button {
                triggerHaptic()
                controller.refreshSSHRemoteApps(force: true)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .glassEffectCompat(tint: .black.opacity(0.24), interactive: true, in: Circle())
            }
            .buttonStyle(RemoteAppsPressStyle(cornerRadius: 22))
            .accessibilityLabel(Text("Refresh Apps"))
            .contextMenu {
                utilityContextMenuItems
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var sshErrorCompactHint: some View {
        HStack(spacing: 8) {
            Text(String(localized: "开启 Mac「远程登录 (SSH)」即可自动同步应用与图标"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
                .truncationMode(.tail)
            Button {
                triggerHaptic()
                controller.refreshSSHRemoteApps(force: true)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Refresh Apps"))
        }
        .padding(.horizontal, 8)
    }

    private func sshAppTile(_ app: RemoteSSHAppItem, iconsRevision: Int) -> some View {
        let _ = iconsRevision
        let hostPrefix = controller.computerID?.uuidString ?? controller.activeAddress.host
        let cacheKey = "\(hostPrefix):\(app.bundleID)"
        let platformImage = RemoteAppIconImageCache.shared.image(cacheKey: cacheKey) {
            controller.cachedRemoteAppIconData(for: app.bundleID)
        }
        let disabled = controller.phase != .connected || controller.local.isRemoteScreenLocked

        return Button {
            triggerHaptic()
            controller.activateSSHRemoteApp(app)
        } label: {
            VStack(spacing: 3) {
                Group {
                    if let platformImage {
                        #if os(iOS)
                        Image(uiImage: platformImage)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                        #else
                        Image(nsImage: platformImage)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                        #endif
                    } else {
                        fallbackIconTile(symbol: Self.fallbackSymbol(for: app), tint: Self.fallbackTint(for: app.bundleID))
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(iconShape)
                .overlay {
                    iconShape
                        .strokeBorder(
                            Color.white.opacity(app.active ? 0.28 : 0.10),
                            lineWidth: app.active ? 1 : 0.5
                        )
                        .allowsHitTesting(false)
                }

                Circle()
                    .fill(app.active ? Color.white.opacity(0.95) : Color.clear)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(RemoteAppsPressStyle(cornerRadius: 12))
        .disabled(disabled)
        .opacity(disabled ? 0.48 : 1)
        .accessibilityLabel(Text(verbatim: app.active ? "\(app.name), \(String(localized: "Active"))" : app.name))
        .contextMenu {
            Text(verbatim: app.name)
            Button {
                triggerHaptic()
                controller.activateSSHRemoteApp(app)
            } label: {
                Label(String(localized: "Switch to \(app.name)"), systemImage: "arrow.up.forward.app")
            }
            Divider()
            utilityContextMenuItems
        }
    }

    private func pinnedFavoriteTile(_ favorite: PinnedFavoriteApp) -> some View {
        let disabled = !isControllingUnlocked
        return Button {
            triggerHaptic()
            controller.beginRemoteAppSearch(named: favorite.name, openDelayMs: favorite.openDelayMs)
        } label: {
            VStack(spacing: 3) {
                fallbackIconTile(symbol: favorite.sfSymbol, tint: Self.fallbackTint(for: favorite.name))
                    .frame(width: 48, height: 48)
                    .clipShape(iconShape)
                    .overlay {
                        iconShape
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }

                Circle()
                    .fill(Color.clear)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(RemoteAppsPressStyle(cornerRadius: 12))
        .disabled(disabled)
        .opacity(disabled ? 0.48 : 1)
        .accessibilityLabel(Text(verbatim: favorite.name))
        .contextMenu {
            Text(verbatim: favorite.name)
            Button {
                triggerHaptic()
                controller.beginRemoteAppSearch(named: favorite.name, openDelayMs: favorite.openDelayMs)
            } label: {
                Label(String(localized: "Launch \(favorite.name)"), systemImage: favorite.sfSymbol)
            }
            Divider()
            utilityContextMenuItems
        }
    }

    private var refreshGridTile: some View {
        Button {
            triggerHaptic()
            controller.refreshSSHRemoteApps(force: true)
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    Color.white.opacity(0.08)
                    if controller.isLoadingSSHRemoteApps {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(iconShape)
                .overlay {
                    iconShape
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }

                Circle()
                    .fill(Color.clear)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(RemoteAppsPressStyle(cornerRadius: 12))
        .disabled(controller.isLoadingSSHRemoteApps)
        .accessibilityLabel(Text("Refresh Apps"))
        .contextMenu {
            utilityContextMenuItems
        }
    }

    private var pcSwitcherGridTile: some View {
        Button {
            triggerHaptic()
            controller.beginOrStepRemoteAppSwitcher(backward: false)
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    Color.white.opacity(0.09)
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white.opacity(isControllingUnlocked ? 0.90 : 0.35))
                }
                .frame(width: 48, height: 48)
                .clipShape(iconShape)
                .overlay {
                    iconShape
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }

                Circle()
                    .fill(Color.clear)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(RemoteAppsPressStyle(cornerRadius: 12))
        .disabled(!isControllingUnlocked)
        .accessibilityLabel(Text("Switch Windows"))
    }

    private var editDeckGridTile: some View {
        Button {
            triggerHaptic()
            onEditDeck()
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    Color.white.opacity(0.08)
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white.opacity(0.84))
                }
                .frame(width: 48, height: 48)
                .clipShape(iconShape)
                .overlay {
                    iconShape
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }

                Circle()
                    .fill(Color.clear)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(RemoteAppsPressStyle(cornerRadius: 12))
        .accessibilityLabel(Text("Edit App Shortcuts"))
    }

    private var switcherChordOverlay: some View {
        GlassEffectContainerCompat(spacing: 8) {
            HStack(spacing: 8) {
                chordIconButton(
                    systemImage: "chevron.left",
                    accessibilityLabel: String(localized: "Previous App"),
                    disabled: !isControllingUnlocked,
                    tint: nil
                ) {
                    controller.beginOrStepRemoteAppSwitcher(backward: true)
                }
                chordIconButton(
                    systemImage: "chevron.right",
                    accessibilityLabel: String(localized: "Next App"),
                    disabled: !isControllingUnlocked,
                    tint: nil
                ) {
                    controller.beginOrStepRemoteAppSwitcher(backward: false)
                }
                chordIconButton(
                    systemImage: "checkmark",
                    accessibilityLabel: String(localized: "Select App"),
                    disabled: false,
                    tint: Color.accentColor.opacity(0.42)
                ) {
                    controller.confirmRemoteAppSwitcher()
                }
                chordIconButton(
                    systemImage: "xmark",
                    accessibilityLabel: String(localized: "Cancel Switcher"),
                    disabled: false,
                    tint: nil
                ) {
                    controller.cancelRemoteAppSwitcher()
                }
            }
            .padding(8)
            .background(Color(white: 0.08).opacity(0.92), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.35))
    }

    private func chordIconButton(
        systemImage: String,
        accessibilityLabel: String,
        disabled: Bool,
        tint: Color?,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            triggerHaptic()
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(disabled ? 0.35 : 0.96))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .glassEffectCompat(tint: tint, interactive: true, in: Circle())
        }
        .buttonStyle(RemoteAppsPressStyle(cornerRadius: 22))
        .disabled(disabled)
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
    }

    @ViewBuilder
    private var utilityContextMenuItems: some View {
        if isMacHost {
            Button {
                triggerHaptic()
                controller.refreshSSHRemoteApps(force: true)
            } label: {
                Label("Refresh Apps", systemImage: "arrow.clockwise")
            }
        }

        Button {
            triggerHaptic()
            controller.beginOrStepRemoteAppSwitcher(backward: false)
        } label: {
            Label(
                isMacHost ? String(localized: "Cmd+Tab Switcher") : String(localized: "Alt+Tab Switcher"),
                systemImage: "rectangle.on.rectangle"
            )
        }
        .disabled(!isControllingUnlocked)

        if controller.canPerform(.missionControl) {
            Button {
                triggerHaptic()
                controller.perform(.missionControl)
            } label: {
                Label("Mission Control", systemImage: "rectangle.3.group")
            }
            .disabled(!isControllingUnlocked)
        }

        if controller.canPerform(.appWindows) {
            Button {
                triggerHaptic()
                controller.perform(.appWindows)
            } label: {
                Label("App Windows", systemImage: "rectangle.stack")
            }
            .disabled(!isControllingUnlocked)
        }

        Divider()

        Button {
            triggerHaptic()
            onEditDeck()
        } label: {
            Label("Edit Favorites…", systemImage: "slider.horizontal.3")
        }

        if isMacHost {
            Button(role: .destructive) {
                triggerHaptic()
                controller.resetSSHRemoteAppsHostKey()
            } label: {
                Label("Reset SSH Host Key", systemImage: "key.slash")
            }
        }
    }

    private func pendingSearchBanner(appName: String) -> some View {
        let canConfirm = controller.isControlling
            && !controller.secureInput
            && !controller.local.isRemoteScreenLocked
            && !controller.pastingClipboard
            && controller.local.deferredInputsAfterPaste.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Launch “\(appName)”?"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Button {
                    triggerHaptic()
                    controller.confirmPendingRemoteAppSearch()
                } label: {
                    Label("Confirm", systemImage: "return")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(canConfirm ? Color.accentColor.opacity(0.82) : Color.white.opacity(0.12), in: actionShape)
                        .contentShape(actionShape)
                }
                .buttonStyle(.plain)
                .disabled(!canConfirm)
                .accessibilityLabel(Text("Confirm (Return)"))

                Button {
                    triggerHaptic()
                    controller.cancelPendingRemoteAppSearch()
                } label: {
                    Label("Cancel", systemImage: "xmark")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.white.opacity(0.14), in: actionShape)
                        .contentShape(actionShape)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Cancel (Esc)"))
            }
        }
        .padding(12)
        .background(Color(white: 0.115), in: bannerShape)
        .overlay {
            bannerShape
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private func fallbackIconTile(symbol: String, tint: Color) -> some View {
        ZStack {
            LinearGradient(
                colors: [tint.opacity(0.42), tint.opacity(0.22)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: symbol)
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(.white.opacity(0.94))
        }
    }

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

    private func triggerHaptic() {
        #if os(iOS)
        Self.clickFeedback.impactOccurred()
        #endif
    }
}

private struct RemoteAppsPressStyle: ButtonStyle {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        configuration.label
            .overlay {
                shape
                    .fill(Color.white.opacity(configuration.isPressed ? 0.12 : 0))
                    .allowsHitTesting(false)
            }
            .clipShape(shape)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.94 : 1)
            .animation(
                reduceMotion ? nil : .spring(duration: 0.20, bounce: 0.16),
                value: configuration.isPressed
            )
    }
}

extension View {
    func remoteAppsPopover(controller: SessionController, isPresented: Binding<Bool>) -> some View {
        popover(
            isPresented: Binding(
                get: { isPresented.wrappedValue },
                set: { presented in
                    isPresented.wrappedValue = presented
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
                    controller.local.requestedEditPortraitDeck = true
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
        .onDisappear {
            if isPresented.wrappedValue {
                isPresented.wrappedValue = false
            }
        }
    }
}
