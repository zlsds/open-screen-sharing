import Perception
import SwiftUI

struct ScaleButton: View {
    let controller: SessionController

    var body: some View {
        WithPerceptionTracking {
            if controller.scaleMode == .fit {
                Button { controller.setScale(.actualSize) } label: { Label("Zoom to Actual Size", systemImage: "arrow.up.left.and.arrow.down.right") }
            } else {
                Button { controller.setScale(.fit) } label: { Label("Zoom to Fit", systemImage: "arrow.down.right.and.arrow.up.left") }
            }
        }
    }
}

struct DisplayPicker: View {
    let controller: SessionController
    var inOwnMenu = false

    var body: some View {
        WithPerceptionTracking {
            Picker(selection: Binding(get: { controller.displaySelection }, set: { controller.selectDisplay($0) })) {
                ForEach(controller.displays) { display in
                    Text(display.name).tag(DisplaySelection.display(display.id))
                }
                Text(inOwnMenu ? "All" : "All Displays").tag(DisplaySelection.all)
            } label: {
                Label("Displays", systemImage: SessionCommand.displays.systemImage)
            }
        }
    }
}

extension SessionQuality {
    var title: String.LocalizationValue {
        switch self {
        case .adaptive: "Adaptive Quality"
        case .full: "Full Quality"
        }
    }

    var shortTitle: String.LocalizationValue {
        switch self {
        case .adaptive: "Adaptive"
        case .full: "Full"
        }
    }
}

struct QualityPicker: View {
    let controller: SessionController
    var inOwnMenu = false

    var body: some View {
        WithPerceptionTracking {
            Picker(selection: Binding(get: { controller.quality }, set: { controller.setQuality($0) })) {
                ForEach(SessionQuality.allCases) { quality in
                    Text(String(localized: inOwnMenu ? quality.shortTitle : quality.title)).tag(quality)
                }
            } label: {
                Label("Quality", systemImage: SessionCommand.quality.systemImage)
            }
        }
    }
}

extension StreamBandMode {
    var title: String.LocalizationValue {
        switch self {
        case .automatic: "Auto"
        case .multiBand: "4-Band (4:4:4)"
        case .singleBand: "Single-Band (Low Latency)"
        }
    }

    var shortTitle: String.LocalizationValue {
        switch self {
        case .automatic: "Auto"
        case .multiBand: "4-Band"
        case .singleBand: "Single-Band"
        }
    }
}

private func streamBandModeTitle(_ mode: StreamBandMode, controller: SessionController, short: Bool) -> String {
    if mode == .automatic, controller.phase == .connected, controller.streamBandMode == .automatic {
        return controller.effectiveStreamBands == 1
            ? String(localized: "Auto (Single-Band)", table: "LocalOptimizations")
            : String(localized: "Auto (4-Band)", table: "LocalOptimizations")
    }
    return String(localized: short ? mode.shortTitle : mode.title, table: "LocalOptimizations")
}

struct StreamModePicker: View {
    let controller: SessionController
    var inOwnMenu = false

    var body: some View {
        WithPerceptionTracking {
            Picker(selection: Binding(get: { controller.streamBandMode }, set: { controller.setStreamBandMode($0) })) {
                ForEach(StreamBandMode.allCases) { mode in
                    Text(streamBandModeTitle(mode, controller: controller, short: inOwnMenu)).tag(mode)
                }
            } label: {
                Label(String(localized: "Stream Mode", table: "LocalOptimizations"), systemImage: SessionCommand.streamMode.systemImage)
            }
        }
    }
}

struct StreamModeOptions: View {
    let controller: SessionController

    var body: some View {
        ForEach(StreamBandMode.allCases) { mode in
            WithPerceptionTracking {
                Toggle(
                    streamBandModeTitle(mode, controller: controller, short: false),
                    isOn: Binding(
                        get: { controller.streamBandMode == mode },
                        set: { _ in controller.setStreamBandMode(mode) }
                    )
                )
            }
        }
    }
}

struct BitrateLimitOptions: View {
    let controller: SessionController

    var body: some View {
        WithPerceptionTracking {
            Toggle(
                isOn: Binding(
                    get: { controller.networkConfiguration.localBitrateCapMbps == nil },
                    set: { _ in controller.setLocalBitrateCap(nil) }
                )
            ) {
                Text(String(localized: "Auto (Unlimited)", table: "LocalOptimizations"))
            }
        }
        ForEach(NetworkConfiguration.localBitrateCapPresetsMbps, id: \.self) { mbps in
            WithPerceptionTracking {
                Toggle(
                    isOn: Binding(
                        get: { controller.networkConfiguration.localBitrateCapMbps == mbps },
                        set: { _ in controller.setLocalBitrateCap(mbps) }
                    )
                ) {
                    Text(verbatim: "\(mbps) Mbps")
                }
            }
        }
    }
}

struct BitrateLimitMenu: View {
    let controller: SessionController

    var body: some View {
        WithPerceptionTracking {
            Menu {
                BitrateLimitOptions(controller: controller)
            } label: {
                Label(String(localized: "Bitrate Limit", table: "LocalOptimizations"), systemImage: "speedometer")
            }
        }
    }
}

struct ResolutionOptions: View {
    let controller: SessionController

    var body: some View {
        ForEach(VirtualDisplayMode.resolutionScales, id: \.self) { scale in
            WithPerceptionTracking {
                Toggle(
                    resolutionScaleTitle(scale),
                    isOn: Binding(get: { controller.resolutionScale == scale }, set: { _ in controller.setResolutionScale(scale) }))
            }
        }
    }
}

func resolutionScaleTitle(_ scale: Double) -> String {
    scale == 1 ? String(localized: "Native") : String(localized: "\(scale.formatted(.number.precision(.fractionLength(0...2))))×")
}

struct ResolutionPanel: View {
    let controller: SessionController

    @State private var draggedScale: Double?

    private var scale: Double { draggedScale ?? controller.resolutionScale }

    var body: some View {
        WithPerceptionTracking {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Resolution")
                    Spacer()
                    Text(resolutionScaleTitle(scale))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { scale },
                        set: { value in
                            if draggedScale != nil {
                                draggedScale = value
                            } else {
                                controller.setResolutionScale(value)
                            }
                        }),
                    in: VirtualDisplayMode.resolutionScaleRange,
                    step: VirtualDisplayMode.resolutionScaleStep
                ) {
                    Text("Resolution")
                } onEditingChanged: { editing in
                    if editing {
                        draggedScale = controller.resolutionScale
                    } else if let draggedScale {
                        self.draggedScale = nil
                        controller.setResolutionScale(draggedScale)
                    }
                }
                Text("Raising the resolution by scaling reduces sharpness and increases bandwidth use and picture latency.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.body)
            .padding()
            .frame(width: 340)
        }
    }
}

extension View {
    func resolutionPopover(controller: SessionController, isPresented: Binding<Bool>) -> some View {
        popover(isPresented: isPresented) {
            ResolutionPanel(controller: controller)
                .popoverOnCompact()
        }
        .onDisappear { controller.isShowingResolution = false }
    }
}

struct ClipboardMenuItems: View {
    let controller: SessionController

    var body: some View {
        WithPerceptionTracking {
            Toggle(isOn: Binding(get: { controller.clipboardSharing }, set: { controller.setClipboardSharing($0) })) { Label("Sync Clipboard", systemImage: "arrow.up.arrow.down") }
            Section {
                if controller.isControlling {
                    Button { controller.pasteFromDeviceAsync() } label: { Label("Paste", systemImage: "doc.on.clipboard.fill") }
                }
                Button { controller.getClipboardFromMac() } label: { Label("Receive Clipboard", systemImage: "doc.on.clipboard") }
                    .disabled(!controller.capabilities.contains(.clipboardRequest))
                Button { controller.sendClipboardToMac() } label: { Label("Send Clipboard", systemImage: "arrow.up.doc.on.clipboard") }
            }
        }
    }
}

struct QuickInputItems: View {
    let controller: SessionController
    var flattenedInParentMenu = false

    private let inputs = QuickInputs.shared
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        WithPerceptionTracking {
            let target = controller.mappingTarget
            let applicableInputs = inputs.inputs.filter { !$0.steps(for: target).isEmpty }
            if flattenedInParentMenu {
                Section("Quick Input") {
                    ForEach(applicableInputs) { input in
                        Button {
                            controller.perform(input)
                        } label: {
                            Text(verbatim: input.name)
                        }
                        .disabled(!controller.isControlling)
                    }
                    Button {
                        openQuickInputEditor()
                    } label: {
                        Label("Manage Quick Inputs…", systemImage: "slider.horizontal.3")
                    }
                }
            } else {
                Section {
                    ForEach(applicableInputs) { input in
                        Button {
                            controller.perform(input)
                        } label: {
                            Text(verbatim: input.name)
                        }
                    }
                }
                Button("Edit…") {
                    openQuickInputEditor()
                }
            }
        }
    }

    private func openQuickInputEditor() {
        #if os(macOS)
        HomeRequest.shared.pending = .settings
        openWindow(id: "home")
        #else
        controller.isEditingQuickInputs = true
        #endif
    }
}

#if os(iOS)
struct FunctionKeyItems: View {
    let controller: SessionController

    var body: some View {
        WithPerceptionTracking {
            ForEach(KeyShortcut.KeyGroup.functionKeys.keys(for: controller.mappingTarget)) { key in
                WithPerceptionTracking {
                    if let output = key.output {
                        Button {
                            controller.typeKey(output)
                        } label: {
                            Text(verbatim: key.label(for: controller.mappingTarget))
                        }
                    }
                }
            }
        }
    }
}
#endif

extension SystemCommand {
    var title: String.LocalizationValue {
        switch self {
        case .missionControl: "Mission Control"
        case .appWindows: "App Windows"
        case .showDesktop: "Desktop"
        case .launchpad: "Launchpad"
        }
    }

    var systemImage: String {
        switch self {
        case .missionControl: "rectangle.3.group"
        case .appWindows: "rectangle.stack"
        case .showDesktop: "menubar.dock.rectangle"
        case .launchpad: "square.grid.3x3"
        }
    }
}

/// Clean 2-level session More menu shared across iOS and macOS:
/// 1. Overflowed pinned controls (when the rail ran out of horizontal/vertical slots)
/// 2. Inline Quick Actions (including Receive Audio when Send Audio is not offered)
/// 3. Domain submenus (max 2 levels deep, zero 1-item submenus, zero 3-level nesting)
/// 4. Footer: Customize Controls… + destructive Disconnect
struct SessionMoreMenuContent: View {
    let controller: SessionController
    var overflowCommands: [SessionCommand] = []
    var inBarCommands: [SessionCommand] = []
    var onDisconnect: (() -> Void)? = nil

    var body: some View {
        WithPerceptionTracking {
            let offeredOverflow = overflowCommands.filter { $0.isOffered(by: controller) }
            let overflowSet = Set(offeredOverflow)
            let inBarSet = Set(inBarCommands)

            // Section 1: Overflowed Pinned Controls
            if !offeredOverflow.isEmpty {
                Section("More Controls") {
                    ForEach(offeredOverflow) { command in
                        overflowItem(command)
                    }
                }
            }

            // Section 2: Inline Quick Actions (omit controls already pinned on the primary rail
            // so the 2-level menu stays compact and unclipped in iPhone landscape)
            let offersReceiveAudio = SessionCommand.audio.isOffered(by: controller)
            let offersSendAudio = SessionCommand.sendAudio.isOffered(by: controller)
            let hasAudioSubmenu = offersReceiveAudio && offersSendAudio
            let quickCandidates: [SessionCommand] = {
                var base: [SessionCommand] = [.remoteApps, .files, .screenshot, .unlockWithBiometrics]
                if !hasAudioSubmenu {
                    if offersReceiveAudio { base.append(.audio) }
                    if offersSendAudio { base.append(.sendAudio) }
                }
                return base
            }()
            let quickActions = quickCandidates.filter {
                $0.isOffered(by: controller) && !overflowSet.contains($0) && !inBarSet.contains($0)
            }
            if !quickActions.isEmpty {
                Section {
                    items(quickActions)
                }
            }

            // Section 3: Organized Domain Submenus (max 2 levels deep)
            Section {
                inputControlMenu
                displayVideoMenu
                if hasAudioSubmenu {
                    Menu {
                        items([.audio, .sendAudio])
                    } label: {
                        Label(String(localized: SessionCommandCategory.sound.title), systemImage: SessionCommandCategory.sound.systemImage)
                    }
                }
                if SessionCommand.clipboard.isOffered(by: controller) {
                    Menu {
                        ClipboardMenuItems(controller: controller)
                            .disabled(!SessionCommand.clipboard.isEnabled(in: controller))
                    } label: {
                        Label(String(localized: SessionCommandCategory.clipboard.title), systemImage: SessionCommandCategory.clipboard.systemImage)
                    }
                }
                diagnosticsMenu
            }

            // Section 4: Footer
            Section {
                Button {
                    controller.isCustomizingToolbar = true
                } label: {
                    Label("Customize Controls…", systemImage: "slider.horizontal.3")
                }
                Button(role: .destructive) {
                    (onDisconnect ?? controller.close)()
                } label: {
                    Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }
    }

    @ViewBuilder
    private var inputControlMenu: some View {
        let modeCommands = [SessionCommand.observe, .nativeTouch, .pointerLock].filter { $0.isOffered(by: controller) }
        let offersKeyboard = SessionCommand.keyboard.isOffered(by: controller)
        let offersQuickInput = SessionCommand.quickInput.isOffered(by: controller)
        let desktopCommands = [SessionCommand.missionControl, .appWindows, .showDesktop, .launchpad].filter { $0.isOffered(by: controller) }

        if !modeCommands.isEmpty || offersKeyboard || offersQuickInput || !desktopCommands.isEmpty {
            Menu {
                if !modeCommands.isEmpty {
                    Section {
                        items(modeCommands)
                    }
                }
                if offersKeyboard {
                    Section {
                        SessionCommandView(command: .keyboard, controller: controller)
                    }
                }
                if offersQuickInput {
                    QuickInputItems(controller: controller, flattenedInParentMenu: true)
                }
                if !desktopCommands.isEmpty {
                    Section("Mac Desktop") {
                        items(desktopCommands)
                    }
                }
            } label: {
                Label(String(localized: SessionCommandCategory.control.title), systemImage: SessionCommandCategory.control.systemImage)
            }
        }
    }

    @ViewBuilder
    private var displayVideoMenu: some View {
        let primaryDisplay = [SessionCommand.zoomMode, .scale, .resolution].filter { $0.isOffered(by: controller) }
        let streamDisplay = [SessionCommand.displays, .quality, .streamMode, .hdr, .sharpenText, .fullChroma].filter { $0.isOffered(by: controller) }

        if !primaryDisplay.isEmpty || !streamDisplay.isEmpty {
            Menu {
                if !primaryDisplay.isEmpty {
                    Section {
                        ForEach(primaryDisplay) { command in
                            #if os(macOS)
                            if command == .resolution {
                                Section("Resolution") {
                                    ResolutionOptions(controller: controller)
                                }
                                .disabled(!command.isEnabled(in: controller))
                            } else {
                                SessionCommandView(command: command, controller: controller)
                            }
                            #else
                            SessionCommandView(command: command, controller: controller)
                            #endif
                        }
                    }
                }
                if !streamDisplay.isEmpty {
                    Section {
                        ForEach(streamDisplay) { command in
                            SessionCommandView(command: command, controller: controller)
                            if command == .streamMode {
                                bitrateLimitMenuItem
                            }
                        }
                        if !streamDisplay.contains(.streamMode) {
                            bitrateLimitMenuItem
                        }
                    }
                }
            } label: {
                Label(String(localized: SessionCommandCategory.view.title), systemImage: SessionCommandCategory.view.systemImage)
            }
        }
    }

    @ViewBuilder
    private var bitrateLimitMenuItem: some View {
        if controller.offersStreamBandMode,
            controller.networkConfiguration.quality == .localNetwork
        {
            BitrateLimitMenu(controller: controller)
                .disabled(!controller.canSwitchStreamBandMode || controller.phase != .connected)
        }
    }

    @ViewBuilder
    private var diagnosticsMenu: some View {
        let commands = [SessionCommand.debugInfo, .diagnostics].filter { $0.isOffered(by: controller) }
        if !commands.isEmpty {
            Menu {
                items(commands)
            } label: {
                Label(String(localized: SessionCommandCategory.debug.title), systemImage: SessionCommandCategory.debug.systemImage)
            }
        }
    }

    @ViewBuilder
    private func overflowItem(_ command: SessionCommand) -> some View {
        switch command {
        case .clipboard:
            Menu {
                ClipboardMenuItems(controller: controller)
                    .disabled(!command.isEnabled(in: controller))
            } label: {
                Label(command.localizedTitle, systemImage: command.systemImage)
            }
        case .displays:
            Menu {
                DisplayPicker(controller: controller, inOwnMenu: true).pickerStyle(.inline)
            } label: {
                Label(command.localizedTitle, systemImage: command.systemImage)
            }
            .disabled(!command.isEnabled(in: controller))
        case .quality:
            Menu {
                QualityPicker(controller: controller, inOwnMenu: true).pickerStyle(.inline)
            } label: {
                Label(command.localizedTitle, systemImage: command.systemImage)
            }
            .disabled(!command.isEnabled(in: controller))
        case .streamMode:
            Menu {
                StreamModePicker(controller: controller, inOwnMenu: true).pickerStyle(.inline)
            } label: {
                Label(command.localizedTitle, systemImage: command.systemImage)
            }
            .disabled(!command.isEnabled(in: controller))
        default:
            SessionCommandView(command: command, controller: controller)
        }
    }

    private func items(_ commands: [SessionCommand]) -> some View {
        ForEach(commands) { command in
            SessionCommandView(command: command, controller: controller)
        }
    }
}
