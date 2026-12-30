import Perception
import SwiftUI

struct PortraitDeckEditor: View {
    private enum ActionCategory: String, CaseIterable, Identifiable {
        case openApp
        case system
        case quickInput
        case empty

        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .openApp: "Open App"
            case .system: "System"
            case .quickInput: "Quick Input"
            case .empty: "Empty"
            }
        }
    }

    @State private var selectedPlatform: RemotePlatform
    @State private var selectedIndex: Int
    @State private var isConfirmingReset = false
    @State private var isTimingExpanded = false

    let showsPlatformPicker: Bool
    let showsDoneButton: Bool

    @Environment(\.dismiss) private var dismiss
    private let settings = AppSettings.shared
    private let quickInputs = QuickInputs.shared

    init(
        platform: RemotePlatform = .mac,
        initialSlotIndex: Int? = nil,
        showsPlatformPicker: Bool = false,
        showsDoneButton: Bool = true
    ) {
        _selectedPlatform = State(initialValue: platform == .pc ? .pc : .mac)
        let clamped = min(max(initialSlotIndex ?? 0, 0), PortraitDeckTile.tileCount - 1)
        _selectedIndex = State(initialValue: clamped)
        self.showsPlatformPicker = showsPlatformPicker
        self.showsDoneButton = showsDoneButton
    }

    var body: some View {
        WithPerceptionTracking {
            let tiles = settings.portraitControlDeck(for: selectedPlatform)
            let tile = tiles[selectedIndex]

            contentView(tiles: tiles, tile: tile)
                .confirmationDialog(
                    "Reset 4×3 Control Panel to Default?",
                    isPresented: $isConfirmingReset,
                    titleVisibility: .visible
                ) {
                    Button("Reset", role: .destructive) {
                        settings.resetPortraitControlDeck(for: selectedPlatform)
                    }
                }
        }
    }

    @ViewBuilder
    private func contentView(tiles: [PortraitDeckTile], tile: PortraitDeckTile) -> some View {
        if showsDoneButton {
            NavigationStackCompat {
                formBody(tiles: tiles, tile: tile)
                    .navigationTitle("Customize 4×3 Panel")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", role: .confirmCompat) {
                                dismiss()
                            }
                        }
                    }
            }
        } else {
            formBody(tiles: tiles, tile: tile)
                .navigationTitle("4×3 Control Panel")
        }
    }

    private func formBody(tiles: [PortraitDeckTile], tile: PortraitDeckTile) -> some View {
        let activeCategory = category(for: tile.action)
        return Form {
            if showsPlatformPicker {
                Section {
                    Picker("Platform", selection: $selectedPlatform) {
                        Text("Mac").tag(RemotePlatform.mac)
                        Text("PC").tag(RemotePlatform.pc)
                    }
                    .pickerStyle(.segmented)
                }
            }

            Section {
                deckGridPreview(tiles: tiles)
                    .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
                    .listRowBackground(Color(red: 0.08, green: 0.08, blue: 0.09))
            } header: {
                Text("Tap a Slot to Edit")
            }

            Section {
                let availableCategories = ActionCategory.allCases.filter {
                    $0 != .quickInput || !quickInputs.inputs.isEmpty || activeCategory == .quickInput
                }
                Picker("Action Type", selection: Binding(
                    get: { activeCategory },
                    set: { switchCategory($0) }
                )) {
                    ForEach(availableCategories) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                switch activeCategory {
                case .openApp:
                    openAppEditorRows(tile: tile)
                case .system:
                    systemActionEditorRows(tile: tile)
                case .quickInput:
                    quickInputEditorRows(tile: tile)
                case .empty:
                    Text("This slot will appear blank on the control panel.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Slot \(selectedIndex + 1)")
            }

            Section {
                Button("Reset to Default", role: .destructive) {
                    isConfirmingReset = true
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    private func deckGridPreview(tiles: [PortraitDeckTile]) -> some View {
        let inputs = quickInputs.inputs
        return VStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 8) {
                    ForEach(0..<4, id: \.self) { col in
                        let index = row * 4 + col
                        let item = tiles[index]
                        let isSelected = index == selectedIndex
                        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                        Button {
                            selectedIndex = index
                        } label: {
                            VStack(spacing: 4) {
                                if case .empty = item.action {
                                    Image(systemName: "plus")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.35))
                                } else {
                                    Image(systemName: previewSymbol(for: item.action))
                                        .font(.system(size: 15, weight: .medium))
                                    Text(item.displayTitle(quickInputs: inputs))
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                }
                            }
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(
                                Color.white.opacity(isSelected ? 0.2 : 0.08),
                                in: shape
                            )
                            .overlay {
                                shape.strokeBorder(
                                    isSelected ? Color.accentColor : Color.white.opacity(0.14),
                                    lineWidth: isSelected ? 2 : 1
                                )
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func openAppEditorRows(tile: PortraitDeckTile) -> some View {
        let params: (name: String, symbol: String, openDelay: Int, submitDelay: Int) = {
            if case .openApp(let name, let symbol, let openDelay, let submitDelay) = tile.action {
                return (name, symbol, openDelay, submitDelay)
            }
            return ("", "app.fill", PortraitDeckTile.defaultOpenDelayMs, PortraitDeckTile.defaultSubmitDelayMs)
        }()

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(PortraitDeckTile.appPresets) { preset in
                    Button {
                        updateSelectedTile { target in
                            target.label = preset.label
                            target.action = .openApp(
                                name: preset.name,
                                sfSymbol: preset.sfSymbol,
                                openDelayMs: params.openDelay,
                                submitDelayMs: params.submitDelay
                            )
                        }
                    } label: {
                        Label(preset.label, systemImage: preset.sfSymbol)
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.vertical, 2)
        }

        HStack {
            Text("App Name")
                .foregroundStyle(.secondary)
            TextField(
                "Safari, Terminal, WeChat…",
                text: Binding(
                    get: { params.name },
                    set: { newValue in
                        updateSelectedTile { target in
                            target.action = .openApp(
                                name: newValue,
                                sfSymbol: params.symbol,
                                openDelayMs: params.openDelay,
                                submitDelayMs: params.submitDelay
                            )
                        }
                    }
                )
            )
            #if os(iOS)
            .textInputAutocapitalization(.words)
            #endif
            .autocorrectionDisabled()
            .multilineTextAlignment(.trailing)
        }

        HStack {
            Text("Short Label")
                .foregroundStyle(.secondary)
            TextField("Optional", text: customLabelBinding(for: tile))
                .multilineTextAlignment(.trailing)
        }

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(PortraitDeckTile.appSymbolChoices, id: \.self) { symbol in
                    let isPicked = params.symbol == symbol
                    Button {
                        updateSelectedTile { target in
                            target.action = .openApp(
                                name: params.name,
                                sfSymbol: symbol,
                                openDelayMs: params.openDelay,
                                submitDelayMs: params.submitDelay
                            )
                        }
                    } label: {
                        Image(systemName: symbol)
                            .font(.system(size: 16, weight: .medium))
                            .frame(width: 34, height: 34)
                            .background(
                                isPicked ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(isPicked ? Color.accentColor : Color.clear, lineWidth: 1.5)
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }

        DisclosureGroup("Launch Timing", isExpanded: $isTimingExpanded) {
            Stepper(
                selectedPlatform == .pc
                    ? "Start Menu Delay: \(params.openDelay) ms"
                    : "Spotlight Delay: \(params.openDelay) ms",
                value: Binding(
                    get: { params.openDelay },
                    set: { newValue in
                        updateSelectedTile { target in
                            target.action = .openApp(
                                name: params.name,
                                sfSymbol: params.symbol,
                                openDelayMs: PortraitDeckTile.clampedOpenDelay(newValue),
                                submitDelayMs: params.submitDelay
                            )
                        }
                    }
                ),
                in: PortraitDeckTile.openDelayRange,
                step: 50
            )
            Stepper(
                "Return Delay: \(params.submitDelay) ms",
                value: Binding(
                    get: { params.submitDelay },
                    set: { newValue in
                        updateSelectedTile { target in
                            target.action = .openApp(
                                name: params.name,
                                sfSymbol: params.symbol,
                                openDelayMs: params.openDelay,
                                submitDelayMs: PortraitDeckTile.clampedSubmitDelay(newValue)
                            )
                        }
                    }
                ),
                in: PortraitDeckTile.submitDelayRange,
                step: 40
            )
        }
    }

    @ViewBuilder
    private func systemActionEditorRows(tile: PortraitDeckTile) -> some View {
        let currentBuiltIn = tile.action.builtIn ?? .spotlight
        let pickerActions = PortraitDeckTile.BuiltInAction.allCases.filter { item in
            (item != .leftClick && item != .rightClick) || item == currentBuiltIn
        }
        Picker("Command", selection: Binding(
            get: { currentBuiltIn },
            set: { newValue in
                updateSelectedTile { target in
                    target.action = newValue.action
                }
            }
        )) {
            ForEach(pickerActions) { item in
                Label(item.action.defaultTitle, systemImage: item.action.defaultSystemImage)
                    .tag(item)
            }
        }

        HStack {
            Text("Short Label")
                .foregroundStyle(.secondary)
            TextField("Default", text: customLabelBinding(for: tile))
                .multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder
    private func quickInputEditorRows(tile: PortraitDeckTile) -> some View {
        if quickInputs.inputs.isEmpty {
            Text("No Quick Inputs yet. Create one in Settings → Quick Input first.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            let selectedID: UUID = {
                if case .quickInput(let id) = tile.action,
                   quickInputs.inputs.contains(where: { $0.id == id }) {
                    return id
                }
                return quickInputs.inputs[0].id
            }()
            Picker("Quick Input", selection: Binding(
                get: { selectedID },
                set: { newID in
                    updateSelectedTile { target in
                        target.action = .quickInput(id: newID)
                    }
                }
            )) {
                ForEach(quickInputs.inputs) { input in
                    Text(verbatim: input.name).tag(input.id)
                }
            }
            HStack {
                Text("Short Label")
                    .foregroundStyle(.secondary)
                TextField("Default", text: customLabelBinding(for: tile))
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private func customLabelBinding(for tile: PortraitDeckTile) -> Binding<String> {
        Binding(
            get: { tile.label ?? "" },
            set: { newValue in
                updateSelectedTile { target in
                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    target.label = trimmed.isEmpty ? nil : trimmed
                }
            }
        )
    }

    private func category(for action: PortraitDeckTile.Action) -> ActionCategory {
        switch action {
        case .openApp: .openApp
        case .quickInput: .quickInput
        case .empty: .empty
        default: .system
        }
    }

    private func switchCategory(_ category: ActionCategory) {
        switch category {
        case .openApp:
            updateSelectedTile { target in
                if case .openApp = target.action { return }
                let preset = PortraitDeckTile.appPresets[0]
                target.label = preset.label
                target.action = .openApp(
                    name: preset.name,
                    sfSymbol: preset.sfSymbol,
                    openDelayMs: PortraitDeckTile.defaultOpenDelayMs,
                    submitDelayMs: PortraitDeckTile.defaultSubmitDelayMs
                )
            }
        case .system:
            updateSelectedTile { target in
                if target.action.builtIn == nil {
                    target.action = selectedPlatform == .pc ? .startMenu : .spotlight
                    target.label = nil
                }
            }
        case .quickInput:
            guard let first = quickInputs.inputs.first else { return }
            updateSelectedTile { target in
                target.action = .quickInput(id: first.id)
                target.label = nil
            }
        case .empty:
            updateSelectedTile { target in
                target.action = .empty
                target.label = nil
            }
        }
    }

    private func updateSelectedTile(_ mutate: (inout PortraitDeckTile) -> Void) {
        var tiles = settings.portraitControlDeck(for: selectedPlatform)
        guard tiles.indices.contains(selectedIndex) else { return }
        mutate(&tiles[selectedIndex])
        settings.setPortraitControlDeck(tiles, for: selectedPlatform)
    }

    private func previewSymbol(for action: PortraitDeckTile.Action) -> String {
        if case .unlockOrSwitch = action, BiometricUnlock.canAuthenticate {
            return BiometricUnlock.biometryKind.systemImage
        }
        return action.defaultSystemImage
    }
}
