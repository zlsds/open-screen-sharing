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
            let content = ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    switcherStrip
                    if let pendingName = controller.local.pendingAppSearchName {
                        pendingSearchBanner(appName: pendingName)
                    } else if let status = controller.local.pendingAppSearchStatus {
                        Text(verbatim: status)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.6))
                            .padding(.horizontal, 4)
                    }
                    favoritesSection
                }
                .padding(.vertical, 2)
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
                        tint: .accentColor
                    ) {
                        triggerHaptic()
                        controller.confirmRemoteAppSwitcher()
                    }
                    stripButton(
                        title: String(localized: "Cancel"),
                        systemImage: "xmark",
                        accessibilityLabel: String(localized: "Cancel Switcher"),
                        disabled: false,
                        tint: Color.white.opacity(0.16)
                    ) {
                        triggerHaptic()
                        controller.cancelRemoteAppSwitcher()
                    }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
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

    private func pendingSearchBanner(appName: String) -> some View {
        let canConfirm = controller.isControlling && !controller.secureInput && !controller.local.isRemoteScreenLocked
        return VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Launch “\(appName)”?"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            HStack(spacing: 8) {
                Button {
                    triggerHaptic()
                    controller.confirmPendingRemoteAppSearch()
                } label: {
                    Label("Confirm (Return)", systemImage: "return")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(canConfirm ? Color.green.opacity(0.68) : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canConfirm)

                Button {
                    triggerHaptic()
                    controller.cancelPendingRemoteAppSearch()
                } label: {
                    Label("Cancel (Esc)", systemImage: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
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
            if !hasConfiguredAppTile {
                presetSearchRow(isControlling: isControlling)
            }
            if !resolvedTiles.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 72, maximum: 120), spacing: 6)],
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
                                .font(.system(size: 13, weight: .medium))
                            Text(verbatim: preset.label)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.white.opacity(enabled ? 0.92 : 0.35))
                        .padding(.horizontal, 10)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .contentShape(Capsule())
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
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.82))
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Color.white.opacity(0.05), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    .contentShape(Capsule())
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
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                Text(verbatim: title)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(.white.opacity(disabled ? 0.35 : 0.94))
            .padding(.horizontal, 10)
            .frame(minWidth: 44, minHeight: 44)
            .background(tint ?? Color.white.opacity(0.1), in: shape)
            .overlay {
                shape
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(Text(verbatim: accessibilityLabel ?? title))
    }

    private func shortcutTileButton(_ tile: ResolvedTile) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button {
            triggerHaptic()
            tile.action()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: tile.systemImage)
                    .font(.system(size: 15, weight: .medium))
                Text(verbatim: tile.title)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
            .foregroundStyle(.white.opacity(tile.disabled ? 0.3 : 0.92))
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.white.opacity(0.075), in: shape)
            .overlay {
                shape
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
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
