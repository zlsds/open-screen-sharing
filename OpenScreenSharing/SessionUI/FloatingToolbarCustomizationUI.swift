import Perception
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Canonical 2-level session More menu delegating to `SessionMoreMenuContent`.
struct SessionMoreMenuView: View {
    let controller: SessionController
    var overflowCommands: [SessionCommand] = []
    var inBarCommands: [SessionCommand] = []
    var onDisconnect: (() -> Void)? = nil

    var body: some View {
        SessionMoreMenuContent(
            controller: controller,
            overflowCommands: overflowCommands,
            inBarCommands: inBarCommands,
            onDisconnect: onDisconnect
        )
    }
}

/// Interactive customization sheet for the floating capsule control bar.
/// Works both live during a session (`controller != nil`) and standalone from Settings (`controller == nil`).
struct FloatingToolbarCustomizationSheet: View {
    private enum AddControlGroup: String, CaseIterable, Identifiable {
        case quickActions
        case inputControl
        case displayVideo
        case clipboardDiagnostics

        var id: Self { self }

        var title: String.LocalizationValue {
            switch self {
            case .quickActions: "Quick Actions"
            case .inputControl: "Input & Control"
            case .displayVideo: "Display & Video"
            case .clipboardDiagnostics: "Clipboard & Diagnostics"
            }
        }

        var commands: [SessionCommand] {
            switch self {
            case .quickActions:
                [.remoteApps, .files, .screenshot, .unlockWithBiometrics, .audio, .sendAudio]
            case .inputControl:
                [.observe, .nativeTouch, .pointerLock, .keyboard, .quickInput, .missionControl, .appWindows, .showDesktop, .launchpad]
            case .displayVideo:
                [.zoomMode, .scale, .resolution, .displays, .quality, .streamMode, .hdr, .sharpenText, .fullChroma]
            case .clipboardDiagnostics:
                [.clipboard, .debugInfo, .diagnostics]
            }
        }
    }

    let controller: SessionController?
    var slots: Int? = nil
    var excluding: Set<SessionCommand> = []
    var showsDoneButton: Bool = true

    private let settings = AppSettings.shared

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedPlatform: RemotePlatform
    @State private var isConfirmingReset = false

    init(
        controller: SessionController? = nil,
        slots: Int? = nil,
        excluding: Set<SessionCommand> = [],
        platform: RemotePlatform = .mac,
        showsDoneButton: Bool = true
    ) {
        self.controller = controller
        self.slots = slots
        self.excluding = excluding
        self.showsDoneButton = showsDoneButton
        _selectedPlatform = State(initialValue: controller?.info.platform ?? (platform == .pc ? .pc : .mac))
    }

    private var activePlatform: RemotePlatform {
        controller?.info.platform ?? selectedPlatform
    }

    var body: some View {
        WithPerceptionTracking {
            let platform = activePlatform
            let config = settings.floatingToolbarConfiguration(for: platform)
            let excludedIDs = Set(excluding.map(\.rawValue))
            let pinnedCommands = config.visibleCommandIDs(excluding: excludedIDs)
                .compactMap(SessionCommand.init(rawValue:))
                .filter { $0.applies(to: platform) }
            let pinnedSet = Set(pinnedCommands)

            // Offered pinned items determine what actually occupies slots on the rail.
            let effectivePinned: [SessionCommand] = {
                if let controller {
                    return pinnedCommands.filter { $0.isOffered(by: controller) }
                }
                return pinnedCommands
            }()
            let capacity = max(1, slots ?? (settings.floatingToolbarShowDisconnectOnRail ? 5 : 6))
            let visibleInBar = Array(effectivePinned.prefix(capacity))
            let overflowCommands = Array(effectivePinned.dropFirst(capacity))
            let overflowSet = Set(overflowCommands)

            let activePreset = config.matchingPreset(excluding: excludedIDs)
            let isDefault = activePreset == .balanced

            contentShell(
                platform: platform,
                pinnedCommands: pinnedCommands,
                pinnedSet: pinnedSet,
                effectivePinnedCount: effectivePinned.count,
                capacity: capacity,
                visibleInBar: visibleInBar,
                overflowCount: overflowCommands.count,
                overflowSet: overflowSet,
                activePreset: activePreset,
                isDefault: isDefault
            )
            .confirmationDialog(
                "Reset to Balanced Preset?",
                isPresented: $isConfirmingReset,
                titleVisibility: .visible
            ) {
                Button("Reset", role: .destructive) {
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.14)) {
                        settings.resetFloatingToolbarConfiguration(for: platform)
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private func contentShell(
        platform: RemotePlatform,
        pinnedCommands: [SessionCommand],
        pinnedSet: Set<SessionCommand>,
        effectivePinnedCount: Int,
        capacity: Int,
        visibleInBar: [SessionCommand],
        overflowCount: Int,
        overflowSet: Set<SessionCommand>,
        activePreset: FloatingToolbarPreset?,
        isDefault: Bool
    ) -> some View {
        let formContent = formBody(
            platform: platform,
            pinnedCommands: pinnedCommands,
            pinnedSet: pinnedSet,
            effectivePinnedCount: effectivePinnedCount,
            capacity: capacity,
            visibleInBar: visibleInBar,
            overflowCount: overflowCount,
            overflowSet: overflowSet,
            activePreset: activePreset,
            isDefault: isDefault
        )

        if showsDoneButton {
            NavigationStackCompat {
                SheetForm(Text("Floating Control Bar")) {
                    formContent
                }
                #if os(iOS)
                .environment(\.editMode, .constant(.active))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        CloseButton { dismiss() }
                    }
                }
                #else
                .frame(width: 480, height: 640)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        CloseButton { dismiss() }
                    }
                }
                #endif
            }
            .phonePresentationDetents([.large])
        } else {
            Form {
                formContent
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            .navigationBarTitleDisplayMode(.inline)
            #else
            .formStyle(.grouped)
            .unboundedFormWidth()
            #endif
            .navigationTitle("Floating Control Bar")
        }
    }

    @ViewBuilder
    private func formBody(
        platform: RemotePlatform,
        pinnedCommands: [SessionCommand],
        pinnedSet: Set<SessionCommand>,
        effectivePinnedCount: Int,
        capacity: Int,
        visibleInBar: [SessionCommand],
        overflowCount: Int,
        overflowSet: Set<SessionCommand>,
        activePreset: FloatingToolbarPreset?,
        isDefault: Bool
    ) -> some View {
        if controller == nil {
            Section {
                Picker("Platform", selection: $selectedPlatform) {
                    Text("Mac").tag(RemotePlatform.mac)
                    Text("PC").tag(RemotePlatform.pc)
                }
                .pickerStyle(.segmented)
                .deleteDisabled(true)
                .moveDisabled(true)
            }
        }

        // Hero: Live Interactive Capsule Preview + Capacity Meter
        Section {
            liveCapsuleHero(
                visibleInBar: visibleInBar,
                effectivePinnedCount: effectivePinnedCount,
                capacity: capacity,
                overflowCount: overflowCount,
                showsDisconnect: settings.floatingToolbarShowDisconnectOnRail
            )
            .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
            .listRowBackground(Color(red: 0.08, green: 0.09, blue: 0.115))
            .deleteDisabled(true)
            .moveDisabled(true)
        }

        // Quick Presets Strip
        Section {
            presetsStrip(activePreset: activePreset, platform: platform)
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                .deleteDisabled(true)
                .moveDisabled(true)
        } header: {
            HStack {
                Text("Presets")
                Spacer()
                if activePreset == nil {
                    Text("Custom")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.16), in: Capsule())
                        .textCase(nil)
                }
            }
        }

        // Pinned to Capsule (drag to reorder + 1-tap remove)
        Section {
            if pinnedCommands.isEmpty {
                Text("No pinned controls. Add controls below or pick a preset.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .deleteDisabled(true)
                    .moveDisabled(true)
            } else {
                ForEach(pinnedCommands, id: \.rawValue) { command in
                    pinnedRow(
                        command: command,
                        platform: platform,
                        pinnedCommands: pinnedCommands,
                        isOverflow: overflowSet.contains(command)
                    )
                }
                .onMove { source, destination in
                    reorderPinned(fromOffsets: source, toOffset: destination, current: pinnedCommands, platform: platform)
                }
                .onDelete { offsets in
                    unpin(atOffsets: offsets, current: pinnedCommands, platform: platform)
                }
            }
        } header: {
            HStack {
                Text("Pinned to Capsule")
                Spacer()
                Text("\(pinnedCommands.count)")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text("Drag to reorder. Pinned items beyond the edge slot capacity appear at the top of More.")
        }

        // Add Controls (Categorized, unpinned only, zero drag handles)
        let availableGroups: [(group: AddControlGroup, commands: [SessionCommand])] = AddControlGroup.allCases.compactMap { group in
            let unpinned = group.commands.filter { !pinnedSet.contains($0) && !excluding.contains($0) && $0.applies(to: platform) }
            return unpinned.isEmpty ? nil : (group, unpinned)
        }
        ForEach(availableGroups, id: \.group.id) { entry in
            Section {
                ForEach(entry.commands, id: \.rawValue) { command in
                    unpinnedRow(command: command, platform: platform)
                        .deleteDisabled(true)
                        .moveDisabled(true)
                }
            } header: {
                Text(String(localized: entry.group.title))
            }
        }

        // Capsule Behavior
        Section {
            Picker(
                selection: Binding(
                    get: { settings.floatingToolbarAutoHideMode },
                    set: { settings.floatingToolbarAutoHideMode = $0 }
                )
            ) {
                ForEach(FloatingToolbarAutoHideMode.allCases) { mode in
                    Text(String(localized: mode.title)).tag(mode)
                }
            } label: {
                Label("Auto-Hide", systemImage: "timer")
            }
            .deleteDisabled(true)
            .moveDisabled(true)

            Toggle(
                isOn: Binding(
                    get: { settings.floatingToolbarSingleTapExpand },
                    set: { settings.floatingToolbarSingleTapExpand = $0 }
                )
            ) {
                Label("Expand on First Tap", systemImage: "hand.tap")
            }
            .deleteDisabled(true)
            .moveDisabled(true)

            Toggle(
                isOn: Binding(
                    get: { settings.floatingToolbarShowDisconnectOnRail },
                    set: { value in
                        withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.14)) {
                            settings.floatingToolbarShowDisconnectOnRail = value
                        }
                    }
                )
            ) {
                Label("Show Disconnect on Rail", systemImage: "rectangle.portrait.and.arrow.right")
            }
            .deleteDisabled(true)
            .moveDisabled(true)

            Toggle(
                isOn: Binding(
                    get: { settings.floatingToolbarConfirmDisconnect },
                    set: { settings.floatingToolbarConfirmDisconnect = $0 }
                )
            ) {
                Label("Confirm Before Disconnecting", systemImage: "exclamationmark.shield")
            }
            .deleteDisabled(true)
            .moveDisabled(true)

            Button {
                settings.resetFloatingToolbarAnchor()
            } label: {
                Label("Reset Position", systemImage: "arrow.counterclockwise")
            }
            .disabled(settings.floatingToolbarAnchor == FloatingToolbarAnchor())
            .deleteDisabled(true)
            .moveDisabled(true)
        } header: {
            Text("Capsule Behavior")
        } footer: {
            Text("Disconnect always remains available at the bottom of the More menu even when hidden from the rail.")
        }

        // Reset Controls
        Section {
            Button("Reset to Balanced Preset") {
                isConfirmingReset = true
            }
            .disabled(isDefault)
            .deleteDisabled(true)
            .moveDisabled(true)
        }
    }

    // MARK: - Hero Capsule Preview

    private func liveCapsuleHero(
        visibleInBar: [SessionCommand],
        effectivePinnedCount: Int,
        capacity: Int,
        overflowCount: Int,
        showsDisconnect: Bool
    ) -> some View {
        let previewSignature = visibleInBar.map(\.rawValue) + [showsDisconnect ? "disconnect" : "no-disconnect", "\(overflowCount)"]
        return VStack(spacing: 12) {
            ZStack {
                // Subtle desktop wallpaper backdrop so Liquid Glass capsules read naturally.
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.12, green: 0.15, blue: 0.22),
                                Color(red: 0.08, green: 0.10, blue: 0.14),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                    )

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        // Fixed Handle
                        previewGlassCircle(tint: nil) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                        }

                        // Pinned Quick Controls Capsule
                        if !visibleInBar.isEmpty {
                            HStack(spacing: 2) {
                                ForEach(visibleInBar, id: \.rawValue) { command in
                                    Image(systemName: command.systemImage)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .frame(width: 32, height: 34)
                                        .transition(.scale(scale: 0.72).combined(with: .opacity))
                                }
                            }
                            .padding(.horizontal, 5)
                            .background(.white.opacity(0.14), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            )
                            .transition(.scale(scale: 0.88).combined(with: .opacity))
                        }

                        // Fixed More button
                        previewGlassCircle(tint: nil) {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                        }
                        .overlay(alignment: .topTrailing) {
                            if overflowCount > 0 {
                                Text("+\(overflowCount)")
                                    .font(.system(size: 9, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.orange, in: Capsule())
                                    .offset(x: 4, y: -4)
                                    .transition(.scale.combined(with: .opacity))
                            }
                        }

                        // Optional Disconnect at far outer end
                        if showsDisconnect {
                            previewGlassCircle(tint: Color(red: 0.78, green: 0.10, blue: 0.15)) {
                                Image(systemName: "rectangle.portrait.and.arrow.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            .transition(.scale(scale: 0.75).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                }
            }
            .frame(minHeight: 74)
            .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.16), value: previewSignature)

            // Tabular Slot Capacity Meter
            VStack(spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(0..<capacity, id: \.self) { index in
                        Capsule()
                            .fill(index < visibleInBar.count ? Color.accentColor : Color.white.opacity(0.18))
                            .frame(height: 4)
                    }
                    if overflowCount > 0 {
                        Capsule()
                            .fill(Color.orange)
                            .frame(width: 14, height: 4)
                    }
                }
                .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.1), value: previewSignature)

                HStack {
                    Text(
                        capacitySummaryText(
                            visibleCount: visibleInBar.count,
                            effectivePinnedCount: effectivePinnedCount,
                            capacity: capacity,
                            overflowCount: overflowCount
                        )
                    )
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(overflowCount > 0 ? Color.orange.opacity(0.95) : Color.white.opacity(0.76))
                    Spacer(minLength: 8)
                    Text("\(visibleInBar.count)/\(capacity)")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.56))
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func previewGlassCircle<Content: View>(tint: Color?, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(width: 34, height: 34)
            .background(tint ?? Color.white.opacity(0.14), in: Circle())
            .overlay(
                Circle()
                    .strokeBorder(tint != nil ? Color.red.opacity(0.45) : Color.white.opacity(0.18), lineWidth: 0.5)
            )
    }

    private func capacitySummaryText(
        visibleCount: Int,
        effectivePinnedCount: Int,
        capacity: Int,
        overflowCount: Int
    ) -> String {
        if overflowCount > 0 {
            if overflowCount == 1 {
                return String(localized: "\(effectivePinnedCount) pinned · \(visibleCount) fit, 1 overflows to More")
            }
            return String(localized: "\(effectivePinnedCount) pinned · \(visibleCount) fit, \(overflowCount) overflow to More")
        }
        if controller != nil {
            return String(localized: "\(visibleCount) of \(capacity) slots fit on current edge")
        }
        return String(localized: "\(visibleCount) of \(capacity) slots fit")
    }

    // MARK: - Quick Presets Strip

    private func presetsStrip(activePreset: FloatingToolbarPreset?, platform: RemotePlatform) -> some View {
        HStack(spacing: 8) {
            ForEach(FloatingToolbarPreset.allCases) { preset in
                let isSelected = activePreset == preset
                Button {
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.14)) {
                        var next = settings.floatingToolbarConfiguration(for: platform)
                        next.apply(preset: preset)
                        settings.setFloatingToolbarConfiguration(next, for: platform)
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: preset.systemImage)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        Text(String(localized: preset.title))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        Text(String(localized: preset.subtitle))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 6)
                    .background(
                        isSelected
                            ? Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.12)
                            : Color.secondary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.accentColor.opacity(0.75) : Color.primary.opacity(0.08),
                                lineWidth: isSelected ? 1.5 : 0.5
                            )
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .selectionFeedbackCompat(trigger: activePreset)
    }

    // MARK: - Pinned & Unpinned Rows

    private func pinnedRow(
        command: SessionCommand,
        platform: RemotePlatform,
        pinnedCommands: [SessionCommand],
        isOverflow: Bool
    ) -> some View {
        let isOffered = controller.map { command.isOffered(by: $0) } ?? true
        return HStack(spacing: 10) {
            #if os(macOS)
            Button {
                unpin(command, platform: platform)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .red)
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove \(command.localizedTitle)"))
            #endif

            Image(systemName: command.systemImage)
                .font(.body.weight(.medium))
                .foregroundStyle(isOffered ? Color.accentColor : Color.secondary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(command.localizedTitle)
                    .foregroundStyle(isOffered ? .primary : .secondary)
                if !isOffered {
                    Text("Unavailable in this session")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            if isOverflow {
                Text("Overflow → More")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }

            #if os(macOS)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            #endif
        }
        .accessibilityAction(named: Text("Move Up")) {
            movePinned(command, by: -1, platform: platform)
        }
        .accessibilityAction(named: Text("Move Down")) {
            movePinned(command, by: 1, platform: platform)
        }
        .accessibilityAction(named: Text("Remove")) {
            unpin(command, platform: platform)
        }
    }

    private func unpinnedRow(command: SessionCommand, platform: RemotePlatform) -> some View {
        let isOffered = controller.map { command.isOffered(by: $0) } ?? true
        return Button {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.14)) {
                var next = settings.floatingToolbarConfiguration(for: platform)
                next.pin(id: command.rawValue)
                settings.setFloatingToolbarConfiguration(next, for: platform)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "plus.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .green)
                    .font(.title3)
                    .accessibilityHidden(true)

                Image(systemName: command.systemImage)
                    .font(.body)
                    .foregroundStyle(isOffered ? .primary : .secondary)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(command.localizedTitle)
                        .foregroundStyle(isOffered ? .primary : .secondary)
                    if !isOffered {
                        Text("Unavailable in this session")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Add \(command.localizedTitle)"))
    }

    // MARK: - Mutations

    private func reorderPinned(
        fromOffsets source: IndexSet,
        toOffset destination: Int,
        current: [SessionCommand],
        platform: RemotePlatform
    ) {
        var reordered = current
        reordered.move(fromOffsets: source, toOffset: destination)
        let orderedIDs = reordered.map(\.rawValue)
        let orderedSet = Set(orderedIDs)
        var next = settings.floatingToolbarConfiguration(for: platform)
        let excludedIDs = Set(excluding.map(\.rawValue))
        let hiddenExcludedPinned = next.customizableItems.filter { $0.isVisible && excludedIDs.contains($0.id) }
        let unpinned = next.customizableItems.filter { !orderedSet.contains($0.id) && !($0.isVisible && excludedIDs.contains($0.id)) }
        next.items = next.coreItems
            + orderedIDs.map { FloatingToolbarItemConfig(id: $0, isVisible: true) }
            + hiddenExcludedPinned
            + unpinned
        withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.14)) {
            settings.setFloatingToolbarConfiguration(next, for: platform)
        }
    }

    private func movePinned(_ command: SessionCommand, by offset: Int, platform: RemotePlatform) {
        withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.14)) {
            var next = settings.floatingToolbarConfiguration(for: platform)
            next.movePinned(id: command.rawValue, by: offset)
            settings.setFloatingToolbarConfiguration(next, for: platform)
        }
    }

    private func unpin(atOffsets offsets: IndexSet, current: [SessionCommand], platform: RemotePlatform) {
        withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.14)) {
            var next = settings.floatingToolbarConfiguration(for: platform)
            for index in offsets where current.indices.contains(index) {
                next.unpin(id: current[index].rawValue)
            }
            settings.setFloatingToolbarConfiguration(next, for: platform)
        }
    }

    private func unpin(_ command: SessionCommand, platform: RemotePlatform) {
        withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.14)) {
            var next = settings.floatingToolbarConfiguration(for: platform)
            next.unpin(id: command.rawValue)
            settings.setFloatingToolbarConfiguration(next, for: platform)
        }
    }
}

#if os(iOS)
/// Floating iOS session rail backed by:
/// - `FloatingToolbarConfiguration` (upgrade-stable reorder/hide/show + presets)
/// - `SessionMoreMenuView` (clean 2-level taxonomy with overflow surfacing)
/// - `FloatingPillTransitionLayout` (anchored pill collapse/expand + outward-from-handle ordering)
struct AnchoredFloatingRailView: View {
    let controller: SessionController
    let plan: ToolbarPlan
    let onClose: () -> Void
    var safeAreaInsets: DiagnosticEdgeInsets = .zero

    private static let coordinateSpaceName = "anchoredFloatingRail"

    private struct IdleKey: Equatable {
        var visible: Bool
        var dragging: Bool
        var hovered: Bool
        var stashed: Bool
        var showingResolution: Bool
        var showingApps: Bool
        var scrubbingApps: Bool
        var interaction: Int
        var anchor: FloatingToolbarAnchor
        var autoHideMode: FloatingToolbarAutoHideMode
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
    @State private var isConfirmingDisconnect = false
    @State private var isScrubbingApp = false
    private let settings = AppSettings.shared

    private var railGlassTint: Color? {
        colorScheme == .dark ? .black.opacity(0.38) : nil
    }

    private var disconnectGlassTint: Color {
        Color.red.opacity(colorScheme == .dark ? 0.24 : 0.14)
    }

    private var hasActiveTouchMode: Bool {
        controller.isZoomModeOn
            || controller.mode == .observe
            || controller.isPointerLockOn
            || controller.isNativeTouchOn
    }

    private var activeTouchModeAccessibilityValue: String {
        var modes: [String] = []
        if controller.isZoomModeOn { modes.append(String(localized: "Zoom Mode")) }
        if controller.mode == .observe { modes.append(String(localized: "Observe Mode")) }
        if controller.isPointerLockOn { modes.append(String(localized: "Pointer Lock")) }
        if controller.isNativeTouchOn { modes.append(String(localized: "Native Touch")) }
        return modes.joined(separator: ", ")
    }

    private func requestDisconnect() {
        if settings.floatingToolbarConfirmDisconnect {
            isConfirmingDisconnect = true
        } else {
            onClose()
        }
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
                showingApps: controller.local.isShowingIPadAppsPopover,
                scrubbingApps: isScrubbingApp,
                interaction: barInteractionRevision,
                anchor: settings.floatingToolbarAnchor,
                autoHideMode: settings.floatingToolbarAutoHideMode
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
                guard !controller.isShowingResolution,
                      !controller.local.isShowingIPadAppsPopover,
                      !isScrubbingApp,
                      let collapseDelay = settings.floatingToolbarAutoHideMode.collapseDelaySeconds
                else { return }
                do {
                    try await Task.sleep(seconds: collapseDelay)
                } catch { return }
                withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24)) {
                    controller.isToolbarVisible = false
                }
                return
            }
            if controller.isToolbarStashed {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.22)) {
                    controller.isToolbarStashed = false
                }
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
            controller.toolbarBarFrame = nil
            controller.isToolbarStashed = false
        }
    }

    private func railContent(in size: CGSize) -> some View {
        let anchor = settings.floatingToolbarAnchor
        let obstructions = controller.isFullScreen ? controller.screenObstructions : ScreenObstructions()
        let showsDisconnectOnRail = settings.floatingToolbarShowDisconnectOnRail

        // Single-source-of-truth offered pinned commands from SessionView / FloatingToolbarConfiguration.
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
                includesDisconnect: showsDisconnectOnRail,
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
                        axis: axis,
                        showsDisconnect: showsDisconnectOnRail
                    )
                    .zIndex(isScrubbingApp ? 20 : 0)
                    .transition(barTransition)
                }

                // Anchored collapse / expand orb handle — always visible and never collides with More `•••`.
                Button {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.14) : .smoothCompat(duration: 0.24)) {
                        controller.tapToolbarHandle()
                    }
                } label: {
                    ZStack {
                        ZStack {
                            Image(systemName: controller.isToolbarVisible ? collapseSymbol(for: pillEdge) : "circle.grid.2x2.fill")
                                .font(.system(size: resolvedItemSize * 0.38, weight: .medium))
                                .foregroundStyle(.primary)
                                .opacity(stashedAsTab ? 0 : 1)
                                .scaleEffect(stashedAsTab ? 0.65 : 1)

                            Image(systemName: anchor.edge.stashChevronSymbol)
                                .font(.system(size: 14 * scale, weight: .semibold))
                                .foregroundStyle(.primary.opacity(0.86))
                                .offset(chevronOffset)
                                .opacity(stashedAsTab ? 1 : 0)

                            if !controller.isToolbarVisible && hasActiveTouchMode {
                                activeModeStatusDot(stashedAsTab: stashedAsTab, edge: anchor.edge, chevronOffset: chevronOffset)
                            }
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
                .opacity(isScrubbingApp ? 0.32 : handleOpacity)
                .zIndex(1)
                .accessibilityLabel(Text(controller.isToolbarVisible ? "Hide Toolbar" : "Show Toolbar"))
                .accessibilityValue(Text(activeTouchModeAccessibilityValue))
                .contextMenu {
                    handleContextMenu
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
    private func activeModeStatusDot(
        stashedAsTab: Bool,
        edge: FloatingToolbarEdge,
        chevronOffset: CGSize
    ) -> some View {
        let dot = Circle()
            .fill(Color.accentColor)
            .frame(width: 6, height: 6)
            .allowsHitTesting(false)
        if stashedAsTab {
            dot
                .offset(x: chevronOffset.width, y: chevronOffset.height + 11)
        } else {
            VStack {
                HStack {
                    Spacer(minLength: 0)
                    dot
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var handleContextMenu: some View {
        if hasActiveTouchMode {
            Section {
                if controller.isZoomModeOn {
                    Button {
                        controller.setZoomMode(false)
                    } label: {
                        Label("Exit Zoom Mode", systemImage: "minus.magnifyingglass")
                    }
                }
                if controller.mode == .observe && controller.capabilities.contains(.control) {
                    Button {
                        controller.setMode(.control)
                    } label: {
                        Label("Switch to Control Mode", systemImage: "cursorarrow.rays")
                    }
                }
                if controller.isPointerLockOn {
                    Button {
                        controller.setPointerLock(false)
                    } label: {
                        Label("Release Pointer Lock", systemImage: "computermouse")
                    }
                }
                if controller.isNativeTouchOn {
                    Button {
                        controller.setNativeTouch(false)
                    } label: {
                        Label("Exit Native Touch", systemImage: "hand.tap")
                    }
                }
            }
        }

        Section {
            Button {
                controller.isCustomizingToolbar = true
            } label: {
                Label("Customize Controls…", systemImage: "slider.horizontal.3")
            }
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
            Button(role: .destructive) {
                requestDisconnect()
            } label: {
                Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right")
            }
        }
    }

    @ViewBuilder
    private func expandedRailBar(
        plan: ToolbarPlan,
        resolved: FloatingRailResolvedLayout,
        axis: Axis,
        showsDisconnect: Bool
    ) -> some View {
        // Always order segments outward from the anchored handle:
        // [Handle] -> [Pinned Quick Controls Capsule] -> [More •••] -> optional [Red Disconnect].
        let reverseOrder = resolved.direction.expandsInReverseStackOrder
        let bar = AxisStack(axis, spacing: ToolbarLayout.capsuleGroupSpacing) {
            if reverseOrder {
                if showsDisconnect { disconnectSegment.opacity(isScrubbingApp ? 0.35 : 1) }
                if resolved.showsMore { moreSegment(plan: plan).opacity(isScrubbingApp ? 0.35 : 1) }
                if !plan.inBar.isEmpty { pinnedCapsuleSegment(plan: plan, axis: axis, itemSize: resolved.itemSize) }
            } else {
                if !plan.inBar.isEmpty { pinnedCapsuleSegment(plan: plan, axis: axis, itemSize: resolved.itemSize) }
                if resolved.showsMore { moreSegment(plan: plan).opacity(isScrubbingApp ? 0.35 : 1) }
                if showsDisconnect { disconnectSegment.opacity(isScrubbingApp ? 0.35 : 1) }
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

        if resolved.fitsWithinExpandedFrame || isScrubbingApp {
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

    private func pinnedCapsuleSegment(plan: ToolbarPlan, axis: Axis, itemSize: CGFloat) -> some View {
        AxisStack(axis, spacing: 0) {
            ForEach(plan.inBar) { command in
                if command == .remoteApps {
                    AppScrubberControl(
                        controller: controller,
                        size: itemSize,
                        glassTint: nil,
                        usesStandaloneGlass: false,
                        hostAxis: axis,
                        accessibilityID: "FloatingToolbar.AppScrubber",
                        onTap: { controller.local.isShowingIPadAppsPopover.toggle() },
                        onScrubbingChanged: { isScrubbingApp = $0 }
                    )
                    .zIndex(isScrubbingApp ? 20 : 1)
                    .remoteAppsPopover(
                        controller: controller,
                        isPresented: Binding(
                            get: { controller.local.isShowingIPadAppsPopover && plan.inBar.contains(.remoteApps) },
                            set: { controller.local.isShowingIPadAppsPopover = $0 }
                        )
                    )
                } else {
                    SessionCommandView(command: command, controller: controller, style: .barItem)
                        .opacity(isScrubbingApp ? 0.35 : 1)
                        .accessibilityShowsLargeContentViewer()
                }
            }
        }
        .padding(axis == .vertical ? .vertical : .horizontal, ToolbarLayout.capsuleGroupPadding)
        .background {
            Color.clear
                .floatingRailSurface(
                    in: Capsule(),
                    tint: railGlassTint,
                    interactive: true,
                    opaque: reduceTransparency
                )
                .glassEffectIDCompat("floatingRailCommands", in: railGlassNamespace)
        }
    }

    private func moreSegment(plan: ToolbarPlan) -> some View {
        Menu {
            SessionMoreMenuView(
                controller: controller,
                overflowCommands: plan.overflow,
                inBarCommands: plan.inBar,
                onDisconnect: requestDisconnect
            )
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
        .remoteAppsPopover(
            controller: controller,
            isPresented: Binding(
                get: { controller.local.isShowingIPadAppsPopover && !plan.inBar.contains(.remoteApps) },
                set: { controller.local.isShowingIPadAppsPopover = $0 }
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

    private var disconnectSegment: some View {
        Button(action: requestDisconnect) {
            Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right")
                .foregroundStyle(.white)
        }
        .accessibilityShowsLargeContentViewer()
        .floatingRailSurface(
            in: Circle(),
            tint: Color(red: 0.78, green: 0.10, blue: 0.15).opacity(0.94),
            interactive: true,
            opaque: reduceTransparency
        )
        .glassEffectIDCompat("floatingRailDisconnect", in: railGlassNamespace)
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
