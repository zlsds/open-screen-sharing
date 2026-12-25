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
                        favoritesSection
                    }
                }
            }
            .padding(.vertical, 2)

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
            HStack(spacing: 6) {
                ForEach(PortraitDeckTile.appPresets) { preset in
                    Button {
                        triggerHaptic()
                        controller.beginRemoteAppSearch(named: preset.name)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: preset.sfSymbol)
                                .font(.system(size: 15, weight: .medium))
                            Text(verbatim: preset.label)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.white.opacity(enabled ? 0.92 : 0.35))
                        .padding(.horizontal, 10)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(Color.white.opacity(0.08), in: actionShape)
                        .overlay {
                            actionShape
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .contentShape(actionShape)
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                    .accessibilityLabel(Text("Search \(preset.name)"))
                }
                Button {
                    triggerHaptic()
                    onEditDeck()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Edit")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.82))
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Color.white.opacity(0.06), in: actionShape)
                    .overlay {
                        actionShape
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    .contentShape(actionShape)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Edit App Shortcuts"))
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
