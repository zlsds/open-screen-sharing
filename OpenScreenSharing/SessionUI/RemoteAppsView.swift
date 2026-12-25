import Perception
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct RemoteAppsView: View {
    let controller: SessionController
    var onEditDeck: () -> Void
    var bodyHeight: CGFloat? = nil
    var showsBackground: Bool = false
    var showsHeaderEditButton: Bool = true

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption) private var tileWidth: CGFloat = 78
    @ScaledMetric(relativeTo: .caption) private var shortcutLabelSize: CGFloat = 12
    private let actionShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    private let bannerShape = RoundedRectangle(cornerRadius: 20, style: .continuous)
    private let settings = AppSettings.shared
    private let quickInputs = QuickInputs.shared

    @State private var liveAppsPairedSummary: LiveAppsPairedHostSummary?
    @State private var liveApps: [LiveAppsAppSummary] = []
    @State private var liveAppsStatusMessage: String?
    @State private var liveAppsHasFetchedOnce = false
    @State private var liveAppsIsLoading = false
    @State private var liveAppsActivatingBundleID: String?
    @State private var isShowingLiveAppsPairSheet = false
    @State private var liveAppsBoundComputerID: UUID?

    #if os(iOS)
    private static let clickFeedback = UIImpactFeedbackGenerator(style: .light)
    #endif

    private struct ResolvedTile: Identifiable {
        let id: UUID
        let title: String
        let systemImage: String
        let accessibilityLabel: String?
        let disabled: Bool
        let action: () -> Void
    }

    var body: some View {
        WithPerceptionTracking {
            // Keep the irreversible confirmation in view, even when favorites scroll.
            // While a query is pending, avoid leaving unrelated shortcuts next to its Return action.
            let content = VStack(alignment: .leading, spacing: 8) {
                if let pendingName = controller.local.pendingAppSearchName {
                    pendingSearchBanner(appName: pendingName)
                        .frame(maxHeight: .infinity, alignment: .top)
                } else {
                    switcherStrip
                    if let status = controller.local.pendingAppSearchStatus {
                        Text(verbatim: status)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                            .padding(.horizontal, 4)
                    }
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 12) {
                            favoritesSection
                            if supportsLiveAppsCompanion {
                                runningAppsSection
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 2)
            .onAppear {
                reloadLiveAppsStateAndFetchIfAllowed()
            }
            .onChangeCompat(of: controller.computerID) { _ in
                handleLiveAppsHostChanged()
            }
            .onChangeCompat(of: controller.local.isRemoteScreenLocked) { locked in
                if locked {
                    clearLiveAppsUIState(status: liveAppsPairedSummary == nil ? nil : String(localized: "Mac is locked or unavailable."))
                    controller.invalidateLiveAppsSession()
                }
            }
            .onChangeCompat(of: controller.phase) { phase in
                if phase != .connected {
                    clearLiveAppsUIState(status: liveAppsPairedSummary == nil ? nil : String(localized: "Connect to this Mac to refresh running apps."))
                    controller.invalidateLiveAppsSession()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: LiveAppsCompanionClientRegistry.didInvalidateNotification)) { notification in
                if let ownerID = notification.userInfo?["ownerID"] as? ObjectIdentifier,
                   ownerID == ObjectIdentifier(controller) {
                    let message: String? = liveAppsPairedSummary == nil
                        ? nil
                        : (controller.local.isRemoteScreenLocked
                            ? String(localized: "Mac is locked or unavailable.")
                            : String(localized: "Session refreshed. Tap Refresh to load running apps."))
                    clearLiveAppsUIState(status: message)
                }
            }
            .onDisappear {
                clearLiveAppsUIState(status: nil)
            }
            .sheet(isPresented: $isShowingLiveAppsPairSheet) {
                if let computerID = controller.computerID {
                    LiveAppsPairingSheet(
                        computerID: computerID,
                        suggestedHost: controller.activeAddress.host,
                        client: liveAppsClient
                    ) { summary in
                        liveAppsPairedSummary = summary
                        liveAppsBoundComputerID = computerID
                        liveAppsStatusMessage = nil
                        liveAppsHasFetchedOnce = false
                        isShowingLiveAppsPairSheet = false
                        refreshLiveAppsIfAllowed()
                    } onCancel: {
                        isShowingLiveAppsPairSheet = false
                    }
                }
            }

            if let bodyHeight {
                content
                    .frame(height: bodyHeight)
                    .background(showsBackground ? Color.black.opacity(0.88) : Color.clear)
            } else {
                content
                    .frame(minWidth: 280, maxWidth: 360)
                    .frame(maxHeight: 360)
                    .padding(12)
                    .background(showsBackground ? Color.black.opacity(0.92) : Color.clear)
                    .environment(\.colorScheme, .dark)
            }
        }
    }

    private var switcherStrip: some View {
        let isControlling = controller.isControlling && !controller.secureInput && !controller.local.isRemoteScreenLocked
        let isPC = controller.info.platform == .pc
        return Group {
            if controller.local.isRemoteSwitcherChordActive {
                GlassEffectContainerCompat(spacing: 6) {
                    HStack(spacing: 6) {
                        stripButton(
                            title: String(localized: "Prev"),
                            systemImage: "chevron.left",
                            accessibilityLabel: String(localized: "Previous App"),
                            disabled: !isControlling,
                            tint: nil
                        ) {
                            triggerHaptic()
                            controller.beginOrStepRemoteAppSwitcher(backward: true)
                        }
                        stripButton(
                            title: String(localized: "Next"),
                            systemImage: "chevron.right",
                            accessibilityLabel: String(localized: "Next App"),
                            disabled: !isControlling,
                            tint: nil
                        ) {
                            triggerHaptic()
                            controller.beginOrStepRemoteAppSwitcher(backward: false)
                        }
                        stripButton(
                            title: String(localized: "Select"),
                            systemImage: "checkmark",
                            accessibilityLabel: String(localized: "Select App"),
                            disabled: false,
                            tint: .accentColor.opacity(0.42)
                        ) {
                            triggerHaptic()
                            controller.confirmRemoteAppSwitcher()
                        }
                        stripButton(
                            title: String(localized: "Cancel"),
                            systemImage: "xmark",
                            accessibilityLabel: String(localized: "Cancel Switcher"),
                            disabled: false,
                            tint: nil
                        ) {
                            triggerHaptic()
                            controller.cancelRemoteAppSwitcher()
                        }
                    }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainerCompat(spacing: 6) {
                        HStack(spacing: 6) {
                            stripButton(
                                title: isPC ? "Alt+Tab" : "Cmd+Tab",
                                systemImage: "rectangle.on.rectangle",
                                accessibilityLabel: isPC ? String(localized: "Switch Windows") : String(localized: "Switch Apps"),
                                disabled: !isControlling,
                                tint: nil
                            ) {
                                triggerHaptic()
                                controller.beginOrStepRemoteAppSwitcher(backward: false)
                            }
                            if controller.canPerform(.missionControl) {
                                stripButton(
                                    title: String(localized: "Mission Control"),
                                    systemImage: "rectangle.3.group",
                                    accessibilityLabel: nil,
                                    disabled: !isControlling,
                                    tint: nil
                                ) {
                                    triggerHaptic()
                                    controller.perform(.missionControl)
                                }
                            }
                            if controller.canPerform(.appWindows) {
                                stripButton(
                                    title: String(localized: "App Windows"),
                                    systemImage: "rectangle.stack",
                                    accessibilityLabel: nil,
                                    disabled: !isControlling,
                                    tint: nil
                                ) {
                                    triggerHaptic()
                                    controller.perform(.appWindows)
                                }
                            }
                            if showsHeaderEditButton {
                                stripButton(
                                    title: String(localized: "Edit"),
                                    systemImage: "slider.horizontal.3",
                                    accessibilityLabel: String(localized: "Edit App Shortcuts"),
                                    disabled: false,
                                    tint: nil
                                ) {
                                    triggerHaptic()
                                    onEditDeck()
                                }
                            }
                        }
                    }
                }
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
        .padding(8)
        .background(Color.white.opacity(0.08), in: bannerShape)
        .overlay {
            bannerShape
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var favoritesSection: some View {
        let tiles = settings.portraitControlDeck(for: controller.info.platform)
        let inputs = quickInputs.inputs
        let primaryModifier: ModifierKey = controller.info.platform == .pc ? .control : .command
        let isControlling = controller.isControlling
        let appAndQuickTiles = tiles.filter {
            switch $0.action {
            case .openApp(let name, _, _, _):
                return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .quickInput:
                return true
            default:
                return false
            }
        }
        let hasConfiguredAppTile = appAndQuickTiles.contains {
            if case .openApp = $0.action { return true }
            return false
        }
        let resolvedTiles = appAndQuickTiles.compactMap {
            resolveTile($0, quickInputs: inputs, primaryModifier: primaryModifier, isControlling: isControlling)
        }

        return VStack(alignment: .leading, spacing: 6) {
            Text("Favorites")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
                .padding(.leading, 2)
            if !hasConfiguredAppTile {
                presetSearchRow(isControlling: isControlling)
            }
            if !resolvedTiles.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: min(tileWidth, 144), maximum: max(120, min(tileWidth, 144))), spacing: 6)],
                    spacing: 6
                ) {
                    ForEach(resolvedTiles) { tile in
                        shortcutTileButton(tile)
                    }
                }
            }
        }
    }

    private func presetSearchRow(isControlling: Bool) -> some View {
        let enabled = isControlling && !controller.secureInput && !controller.local.isRemoteScreenLocked
        return ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainerCompat(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(PortraitDeckTile.appPresets) { preset in
                        stripButton(
                            title: preset.label,
                            systemImage: preset.sfSymbol,
                            accessibilityLabel: String(localized: "Search \(preset.name)"),
                            disabled: !enabled,
                            tint: nil
                        ) {
                            triggerHaptic()
                            controller.beginRemoteAppSearch(named: preset.name)
                        }
                    }
                    stripButton(
                        title: String(localized: "Edit"),
                        systemImage: "plus",
                        accessibilityLabel: String(localized: "Edit App Shortcuts"),
                        disabled: false,
                        tint: nil
                    ) {
                        triggerHaptic()
                        onEditDeck()
                    }
                }
            }
        }
    }

    private func stripButton(
        title: String,
        systemImage: String,
        accessibilityLabel: String?,
        disabled: Bool,
        tint: Color?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Group {
                if controller.local.isRemoteSwitcherChordActive {
                    VStack(spacing: 3) {
                        Image(systemName: systemImage)
                            .font(.system(size: 15, weight: .medium))
                        if !dynamicTypeSize.isAccessibilitySize {
                            Text(verbatim: title)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: systemImage)
                            .font(.system(size: 15, weight: .medium))
                        Text(verbatim: title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                }
            }
            .foregroundStyle(.white.opacity(disabled ? 0.35 : 0.94))
            .padding(.horizontal, controller.local.isRemoteSwitcherChordActive ? 4 : 12)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Capsule())
            .glassEffectCompat(tint: tint, interactive: true, in: Capsule())
            .opacity(disabled ? 0.65 : 1)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(Text(verbatim: accessibilityLabel ?? title))
    }

    private func shortcutTileButton(_ tile: ResolvedTile) -> some View {
        Button {
            triggerHaptic()
            tile.action()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: tile.systemImage)
                    .font(.system(size: 15, weight: .medium))
                Text(verbatim: tile.title)
                    .font(.system(size: shortcutLabelSize, weight: .medium))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(.white.opacity(tile.disabled ? 0.3 : 0.92))
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.white.opacity(0.08), in: actionShape)
            .overlay {
                actionShape
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(actionShape)
        }
        .buttonStyle(.plain)
        .disabled(tile.disabled)
        .accessibilityLabel(Text(verbatim: tile.accessibilityLabel ?? tile.title))
    }

    private func resolveTile(
        _ tile: PortraitDeckTile,
        quickInputs: [QuickInput],
        primaryModifier: ModifierKey,
        isControlling: Bool
    ) -> ResolvedTile? {
        let customLabel = tile.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayTitle = tile.displayTitle(quickInputs: quickInputs)
        switch tile.action {
        case .empty:
            return nil
        case .openApp(let name, let symbol, let openDelayMs, _):
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else { return nil }
            return ResolvedTile(
                id: tile.id,
                title: displayTitle,
                systemImage: symbol.isEmpty ? "app.fill" : symbol,
                accessibilityLabel: String(localized: "Search \(trimmedName)"),
                disabled: !isControlling || controller.secureInput || controller.local.isRemoteScreenLocked
            ) {
                controller.beginRemoteAppSearch(named: trimmedName, openDelayMs: openDelayMs)
            }
        case .quickInput(let id):
            let matched = quickInputs.first(where: { $0.id == id })
            return ResolvedTile(
                id: tile.id,
                title: displayTitle,
                systemImage: "text.insert",
                accessibilityLabel: nil,
                disabled: !isControlling || matched == nil
            ) {
                if let matched { controller.perform(matched) }
            }
        case .leftClick:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "cursorarrow.click", accessibilityLabel: customLabel.isEmpty ? String(localized: "Left Click") : customLabel, disabled: !isControlling) {
                controller.click(.primary)
            }
        case .rightClick:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "cursorarrow.click.2", accessibilityLabel: customLabel.isEmpty ? String(localized: "Right Click") : customLabel, disabled: !isControlling) {
                controller.click(.secondary)
            }
        case .returnKey:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "return", accessibilityLabel: nil, disabled: !isControlling) {
                controller.typeKey(.returnKey)
            }
        case .deleteKey:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "delete.left", accessibilityLabel: nil, disabled: !isControlling) {
                controller.typeKey(.backspace)
            }
        case .copy:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "doc.on.doc", accessibilityLabel: nil, disabled: !isControlling) {
                sendDeckShortcut("c", modifier: primaryModifier)
            }
        case .paste:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "doc.on.clipboard", accessibilityLabel: nil, disabled: !isControlling) {
                sendDeckShortcut("v", modifier: primaryModifier)
            }
        case .undo:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "arrow.uturn.backward", accessibilityLabel: nil, disabled: !isControlling) {
                sendDeckShortcut("z", modifier: primaryModifier)
            }
        case .selectAll:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "checkmark.square", accessibilityLabel: nil, disabled: !isControlling) {
                sendDeckShortcut("a", modifier: primaryModifier)
            }
        case .spotlight:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "magnifyingglass", accessibilityLabel: nil, disabled: !isControlling) {
                controller.typeKey(.space, modifiers: [.command])
            }
        case .missionControl:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "rectangle.3.group", accessibilityLabel: nil, disabled: !isControlling || !controller.canPerform(.missionControl)) {
                controller.perform(.missionControl)
            }
        case .showDesktop:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "menubar.dock.rectangle", accessibilityLabel: nil, disabled: !isControlling || !controller.canPerform(.showDesktop)) {
                controller.perform(.showDesktop)
            }
        case .unlockOrSwitch:
            if BiometricUnlock.canAuthenticate {
                let title = customLabel.isEmpty ? String(localized: "Unlock") : customLabel
                return ResolvedTile(id: tile.id, title: title, systemImage: BiometricUnlock.biometryKind.systemImage, accessibilityLabel: nil, disabled: !controller.canUnlockWithBiometrics || controller.isUnlockingWithBiometrics) {
                    controller.unlockMacWithBiometrics(fromMenu: false)
                }
            } else {
                let title = customLabel.isEmpty ? String(localized: "Switch") : customLabel
                return ResolvedTile(id: tile.id, title: title, systemImage: "rectangle.on.rectangle", accessibilityLabel: nil, disabled: !isControlling || controller.secureInput || controller.local.isRemoteScreenLocked) {
                    controller.beginOrStepRemoteAppSwitcher(backward: false)
                }
            }
        case .startMenu:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "magnifyingglass", accessibilityLabel: nil, disabled: !isControlling) {
                controller.typeKey(.command)
            }
        case .switchApp:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "rectangle.on.rectangle", accessibilityLabel: nil, disabled: !isControlling || controller.secureInput || controller.local.isRemoteScreenLocked) {
                controller.beginOrStepRemoteAppSwitcher(backward: false)
            }
        case .closeTab:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "xmark.square", accessibilityLabel: nil, disabled: !isControlling) {
                sendDeckShortcut("w", modifier: primaryModifier)
            }
        case .pcDesktop:
            return ResolvedTile(id: tile.id, title: displayTitle, systemImage: "menubar.dock.rectangle", accessibilityLabel: nil, disabled: !isControlling) {
                sendDeckShortcut("d", modifier: .command)
            }
        }
    }

    private var supportsLiveAppsCompanion: Bool {
        controller.computerID != nil && controller.info.platform != .pc
    }

    private var liveAppsClient: LiveAppsCompanionClient {
        LiveAppsCompanionClientRegistry.shared.client(for: controller)
    }

    private var canQueryLiveApps: Bool {
        controller.computerID != nil
            && controller.info.platform != .pc
            && controller.phase == .connected
            && controller.screenVisible
            && !controller.sceneInBackground
            && !controller.local.isRemoteScreenLocked
    }

    private var runningAppsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Running Apps")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                Spacer(minLength: 4)
                if liveAppsPairedSummary != nil {
                    Button {
                        triggerHaptic()
                        refreshLiveAppsIfAllowed(forceManualMessage: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(canQueryLiveApps && !liveAppsIsLoading ? 0.85 : 0.35))
                            .frame(minWidth: 30, minHeight: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canQueryLiveApps || liveAppsIsLoading)
                    .accessibilityLabel(Text("Refresh Running Apps"))

                    Button {
                        triggerHaptic()
                        revokeLiveAppsPairing()
                    } label: {
                        Text("Revoke")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                            .padding(.horizontal, 8)
                            .frame(minHeight: 30)
                            .background(Color.white.opacity(0.08), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Revoke Live Apps Pairing"))
                }
            }
            .padding(.leading, 2)

            if liveAppsPairedSummary == nil {
                Button {
                    triggerHaptic()
                    isShowingLiveAppsPairSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 13, weight: .medium))
                        Text("Pair Live Apps…")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(Color.white.opacity(0.08), in: actionShape)
                    .overlay {
                        actionShape
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    .contentShape(actionShape)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Pair Live Apps"))
            } else if controller.local.isRemoteScreenLocked {
                liveAppsNeutralRow(String(localized: "Mac is locked or unavailable."))
            } else if controller.phase != .connected {
                liveAppsNeutralRow(String(localized: "Connect to this Mac to refresh running apps."))
            } else if liveAppsIsLoading && liveApps.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading running apps…")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            } else {
                if let status = liveAppsStatusMessage, !status.isEmpty {
                    liveAppsNeutralRow(status)
                }
                if !liveApps.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(liveApps) { app in
                            liveAppRow(app)
                        }
                    }
                } else if liveAppsHasFetchedOnce && liveAppsStatusMessage == nil {
                    liveAppsNeutralRow(String(localized: "No running GUI apps reported."))
                }
            }
        }
    }

    private func liveAppsNeutralRow(_ message: String) -> some View {
        Text(verbatim: message)
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.62))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.05), in: actionShape)
    }

    private func liveAppRow(_ app: LiveAppsAppSummary) -> some View {
        let isBusy = liveAppsActivatingBundleID == app.bundleID
        let disabled = !canQueryLiveApps || liveAppsActivatingBundleID != nil
        return Button {
            triggerHaptic()
            activateLiveApp(bundleID: app.bundleID)
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(app.active ? Color.white.opacity(0.92) : Color.white.opacity(0.24))
                    .frame(width: 6, height: 6)
                Text(verbatim: app.displayName)
                    .font(.system(size: 12, weight: app.active ? .semibold : .medium))
                    .foregroundStyle(.white.opacity(disabled ? 0.45 : 0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                } else if app.active {
                    Text("Active")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .background(Color.white.opacity(app.active ? 0.14 : 0.08), in: actionShape)
            .overlay {
                actionShape
                    .strokeBorder(Color.white.opacity(app.active ? 0.22 : 0.10), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(actionShape)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(Text(verbatim: app.active ? "\(app.displayName), active" : app.displayName))
    }

    private func clearLiveAppsUIState(status: String?) {
        liveApps = []
        liveAppsStatusMessage = status
        liveAppsIsLoading = false
        liveAppsActivatingBundleID = nil
    }

    private func handleLiveAppsHostChanged() {
        let currentID = controller.computerID
        if liveAppsBoundComputerID != currentID {
            clearLiveAppsUIState(status: nil)
            liveAppsPairedSummary = nil
            liveAppsHasFetchedOnce = false
            controller.invalidateLiveAppsSession()
            reloadLiveAppsStateAndFetchIfAllowed()
        }
    }

    private func reloadLiveAppsStateAndFetchIfAllowed() {
        guard supportsLiveAppsCompanion, let computerID = controller.computerID else {
            liveAppsBoundComputerID = nil
            liveAppsPairedSummary = nil
            clearLiveAppsUIState(status: nil)
            return
        }
        liveAppsBoundComputerID = computerID
        let client = liveAppsClient
        Task { @MainActor in
            do {
                let summary = try await client.pairedSummary(for: computerID)
                guard controller.computerID == computerID else { return }
                liveAppsPairedSummary = summary
                guard summary != nil else {
                    clearLiveAppsUIState(status: nil)
                    liveAppsHasFetchedOnce = false
                    return
                }
                if canQueryLiveApps {
                    refreshLiveAppsIfAllowed()
                } else if controller.local.isRemoteScreenLocked {
                    clearLiveAppsUIState(status: String(localized: "Mac is locked or unavailable."))
                } else {
                    clearLiveAppsUIState(status: String(localized: "Connect to this Mac to refresh running apps."))
                }
            } catch {
                guard controller.computerID == computerID else { return }
                liveAppsPairedSummary = nil
                clearLiveAppsUIState(status: String(describing: error))
            }
        }
    }

    private func refreshLiveAppsIfAllowed(forceManualMessage: Bool = false) {
        guard let computerID = controller.computerID, liveAppsPairedSummary != nil else { return }
        guard canQueryLiveApps else {
            if forceManualMessage {
                let msg = controller.local.isRemoteScreenLocked
                    ? String(localized: "Mac is locked or unavailable.")
                    : String(localized: "Connect to this Mac to refresh running apps.")
                clearLiveAppsUIState(status: msg)
            }
            return
        }
        let client = liveAppsClient
        liveAppsIsLoading = true
        liveAppsStatusMessage = nil
        Task { @MainActor in
            do {
                let fetched = try await client.fetchApps(for: computerID)
                guard controller.computerID == computerID, canQueryLiveApps else {
                    clearLiveAppsUIState(status: nil)
                    return
                }
                liveApps = fetched
                liveAppsHasFetchedOnce = true
                liveAppsIsLoading = false
                liveAppsStatusMessage = nil
            } catch is CancellationError {
                guard controller.computerID == computerID else { return }
                liveAppsIsLoading = false
            } catch {
                guard controller.computerID == computerID else { return }
                liveApps = []
                liveAppsHasFetchedOnce = true
                liveAppsIsLoading = false
                liveAppsStatusMessage = String(describing: error)
            }
        }
    }

    private func activateLiveApp(bundleID: String) {
        guard let computerID = controller.computerID,
              canQueryLiveApps,
              liveApps.contains(where: { $0.bundleID == bundleID })
        else { return }
        let client = liveAppsClient
        liveAppsActivatingBundleID = bundleID
        liveAppsStatusMessage = nil
        Task { @MainActor in
            defer {
                if liveAppsActivatingBundleID == bundleID {
                    liveAppsActivatingBundleID = nil
                }
            }
            do {
                _ = try await client.activateApp(bundleID: bundleID, for: computerID)
                guard controller.computerID == computerID, canQueryLiveApps else { return }
                refreshLiveAppsIfAllowed()
            } catch {
                guard controller.computerID == computerID else { return }
                liveAppsStatusMessage = String(describing: error)
            }
        }
    }

    private func revokeLiveAppsPairing() {
        guard let computerID = controller.computerID else { return }
        let client = liveAppsClient
        clearLiveAppsUIState(status: nil)
        liveAppsPairedSummary = nil
        liveAppsHasFetchedOnce = false
        Task { @MainActor in
            _ = await client.revokePairing(for: computerID)
        }
    }

    private func sendDeckShortcut(_ character: Character, modifier: ModifierKey) {
        guard let (key, shift) = MacKey.usKeystroke(for: character) else { return }
        var modifiers: Set<ModifierKey> = [modifier]
        if shift { modifiers.insert(.shift) }
        controller.typeKey(key, modifiers: modifiers)
    }

    private func triggerHaptic() {
        #if os(iOS)
        Self.clickFeedback.impactOccurred()
        #endif
    }
}

private struct LiveAppsPairingSheet: View {
    let computerID: UUID
    let suggestedHost: String
    let client: LiveAppsCompanionClient
    let onPaired: (LiveAppsPairedHostSummary) -> Void
    let onCancel: () -> Void

    @State private var endpointHost: String = ""
    @State private var portText: String = "8443"
    @State private var spkiFingerprint: String = ""
    @State private var pairingCode: String = ""
    @State private var expectedHostID: String = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Pair Live Apps")
                    .font(.headline)
                Spacer()
                Button("Cancel") {
                    pairingCode = ""
                    onCancel()
                }
                .disabled(isSubmitting)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: LiveAppsProtocol.independentAccessDisclosure)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    labeledField("Host / IP", placeholder: "192.168.1.10", text: $endpointHost)
                    labeledField("Port", placeholder: "8443", text: $portText, numeric: true)
                    labeledField("Server SPKI SHA-256", placeholder: "64 hex characters", text: $spkiFingerprint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("One-Time Pairing Code")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SecureField("Pairing code", text: $pairingCode)
                            .textFieldStyle(.roundedBorder)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                    }
                    labeledField("Expected Host ID (optional)", placeholder: "host-...", text: $expectedHostID)

                    if let errorMessage {
                        Text(verbatim: errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            HStack {
                Spacer()
                Button {
                    submitPairing()
                } label: {
                    if isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Pair")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSubmitting)
            }
        }
        .padding(16)
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 440, minHeight: 420)
        #endif
        .onAppear {
            if endpointHost.isEmpty {
                endpointHost = suggestedHost
            }
        }
    }

    private func labeledField(
        _ title: String,
        placeholder: String,
        text: Binding<String>,
        numeric: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(numeric ? .numberPad : .default)
                #endif
                .autocorrectionDisabled()
        }
    }

    private func submitPairing() {
        errorMessage = nil
        let host = endpointHost
        let port = portText
        let spki = spkiFingerprint
        let code = pairingCode
        let hostID = expectedHostID.trimmingCharacters(in: .whitespacesAndNewlines)
        isSubmitting = true
        Task { @MainActor in
            do {
                let summary = try await client.pair(
                    computerID: computerID,
                    endpointHost: host,
                    port: port,
                    serverSPKISHA256: spki,
                    pairingCode: code,
                    expectedHostID: hostID.isEmpty ? nil : hostID,
                    deviceLabel: "OpenScreenSharing"
                )
                pairingCode = ""
                isSubmitting = false
                onPaired(summary)
            } catch {
                pairingCode = ""
                isSubmitting = false
                errorMessage = String(describing: error)
            }
        }
    }
}
