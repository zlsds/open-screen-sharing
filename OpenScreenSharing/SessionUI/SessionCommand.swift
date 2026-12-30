import Perception
import SwiftUI

enum SessionCommand: String, CaseIterable, Identifiable {
    case zoomMode, scale, displays, quality, resolution, hdr, sharpenText, streamMode, fullChroma
    case audio, sendAudio
    case nativeTouch
    case observe = "control"
    case pointerLock, keyboard, quickInput, remoteApps, unlockWithBiometrics
    case missionControl, appWindows, showDesktop, launchpad
    case clipboard, files, screenshot
    case debugInfo, diagnostics

    var id: Self { self }

    var title: String.LocalizationValue {
        switch self {
        case .zoomMode: "Zoom Mode"
        case .scale: "Scaling"
        case .displays: "Displays"
        case .quality: "Quality"
        case .resolution: "Resolution"
        case .hdr: "High Dynamic Range"
        case .sharpenText: "Text Sharpening"
        case .streamMode: "Stream Mode"
        case .fullChroma: "4:4:4 Full Chroma"
        case .audio: "Receive Audio"
        case .sendAudio: "Send Audio"
        case .observe: "Observe Mode"
        case .pointerLock: "Pointer Lock"
        case .nativeTouch: "Native Touch"
        case .keyboard: "Keyboard"
        case .quickInput: "Quick Input"
        case .remoteApps: "Remote Apps"
        case .unlockWithBiometrics: BiometricUnlock.biometryKind.unlockActionTitle
        case .launchpad: "Launchpad"
        case .missionControl, .appWindows, .showDesktop: systemCommand!.title
        case .clipboard: "Clipboard"
        case .files: "Files"
        case .screenshot: "Screenshot"
        case .debugInfo: "Debug Panel"
        case .diagnostics: "Collect Diagnostics"
        }
    }

    var localizedTitle: String {
        switch self {
        case .streamMode, .fullChroma:
            String(localized: title, table: "LocalOptimizations")
        default:
            String(localized: title)
        }
    }

    var systemImage: String {
        switch self {
        case .zoomMode: "plus.magnifyingglass"
        case .scale: "arrow.up.left.and.arrow.down.right"
        case .displays: "display.2"
        case .quality: "sparkles.tv"
        case .resolution: "aspectratio"
        case .hdr: "sun.max"
        case .sharpenText: "text.magnifyingglass"
        case .streamMode: "rectangle.split.1x2"
        case .fullChroma: "paintpalette"
        case .audio: "speaker.wave.2"
        case .sendAudio: "mic"
        case .observe: "eye"
        case .pointerLock: "computermouse"
        case .nativeTouch: "hand.tap"
        case .keyboard: "keyboard"
        case .quickInput: "text.insert"
        case .remoteApps: "app.badge"
        case .unlockWithBiometrics: BiometricUnlock.biometryKind.systemImage
        case .missionControl, .appWindows, .showDesktop, .launchpad: systemCommand!.systemImage
        case .clipboard: if #available(iOS 16, *) { "list.clipboard" } else { "doc.on.clipboard" }
        case .files: "folder.badge.plus"
        case .screenshot: "camera.viewfinder"
        case .debugInfo: if #available(iOS 17, *) { "gauge.with.dots.needle.67percent" } else { "gauge" }
        case .diagnostics: "waveform.path.ecg"
        }
    }

    var category: SessionCommandCategory {
        switch self {
        case .remoteApps, .files, .screenshot, .unlockWithBiometrics: .quickActions
        case .observe, .pointerLock, .nativeTouch, .keyboard, .quickInput, .missionControl, .appWindows, .showDesktop, .launchpad: .control
        case .zoomMode, .scale, .displays, .quality, .resolution, .hdr, .sharpenText, .streamMode, .fullChroma: .view
        case .audio, .sendAudio: .sound
        case .clipboard: .clipboard
        case .debugInfo, .diagnostics: .debug
        }
    }

    var systemCommand: SystemCommand? {
        switch self {
        case .missionControl: .missionControl
        case .appWindows: .appWindows
        case .showDesktop: .showDesktop
        case .launchpad: .launchpad
        default: nil
        }
    }

    func applies(to platform: RemotePlatform) -> Bool {
        switch self {
        case .missionControl, .appWindows, .showDesktop, .launchpad, .unlockWithBiometrics: platform == .mac
        case .zoomMode, .scale, .displays, .quality, .resolution, .hdr, .sharpenText, .streamMode, .fullChroma, .audio, .sendAudio, .observe, .pointerLock, .quickInput, .clipboard, .files, .screenshot,
            .debugInfo, .diagnostics:
            true
        #if os(iOS)
        case .keyboard, .nativeTouch, .remoteApps: true
        #else
        case .keyboard, .remoteApps: false
        case .nativeTouch:
            if #available(macOS 27, *) { NSScreen.screens.contains { $0.touchCapabilities.contains(.multiTouch) } } else { false }
        #endif
        }
    }

    func isOffered(by controller: SessionController) -> Bool {
        guard applies(to: controller.info.platform) else { return false }
        let capabilities = controller.capabilities
        let known = !capabilities.isEmpty
        func offers(_ capability: SessionCapabilities) -> Bool { !known || capabilities.contains(capability) }
        switch self {
        case .zoomMode, .sharpenText, .debugInfo, .diagnostics: return true
        case .scale: return !controller.pictureMatchesWindow
        case .quality: return !controller.usesHighPerformance && offers(.quality)
        case .audio: return controller.usesHighPerformance || capabilities.contains(.audio)
        case .sendAudio: return controller.route.remoteProtocol == .rdp
        case .displays: return controller.showsDisplayPicker
        case .resolution: return controller.offersResolution
        case .hdr:
            return controller.usesHighPerformance && controller.displaySupportsHDR && offers(.highPerformance)
                && controller.networkSupportsHDR
        case .streamMode:
            return controller.canSwitchStreamBandMode && offers(.highPerformance)
        case .fullChroma:
            return controller.canSwitchRemoteFullChroma && offers(.highPerformance)
        case .observe: return offers(.control) && offers(.observe)
        case .keyboard, .quickInput: return offers(.control)
        case .remoteApps:
            #if os(iOS)
            return !controller.isUnfoldedPhonePortrait && offers(.control)
            #else
            return false
            #endif
        case .nativeTouch: return capabilities.contains(.touch) && !controller.automaticallyUsesNativeTouch
        case .unlockWithBiometrics: return controller.canUnlockWithBiometrics || (BiometricUnlock.canAuthenticate && offers(.control))
        #if os(iOS)
        case .pointerLock: return offers(.control) && PointerLock.hasMouse
        #else
        case .pointerLock: return offers(.control)
        #endif
        case .missionControl, .appWindows, .showDesktop, .launchpad:
            return !known || controller.canPerform(systemCommand!)
        case .clipboard: return offers(.clipboard)
        case .files: return offers(.fileTransfer) || !controller.fileTransfers.isEmpty
        case .screenshot: return true
        }
    }

    func isEnabled(in controller: SessionController) -> Bool {
        let connected = controller.phase == .connected
        switch self {
        case .zoomMode, .scale, .quality, .sharpenText, .audio, .sendAudio, .debugInfo, .diagnostics: return true
        case .displays, .clipboard: return connected
        case .resolution: return controller.isControlling
        case .hdr: return controller.canUseHDR
        case .streamMode: return connected && controller.canSwitchStreamBandMode
        case .fullChroma: return connected && controller.canSwitchRemoteFullChroma
        case .observe: return controller.capabilities.contains(.control)
        case .pointerLock: return controller.canLockPointer
        case .nativeTouch, .keyboard, .quickInput, .remoteApps, .missionControl, .appWindows, .showDesktop, .launchpad:
            return controller.isControlling
        case .unlockWithBiometrics:
            return controller.canUnlockWithBiometrics
        case .files:
            return controller.canTransferFiles || !controller.fileTransfers.isEmpty
        case .screenshot:
            return controller.canCaptureCleanScreenshot
        }
    }
}

enum SessionCommandCategory: String, CaseIterable, Identifiable, Sendable {
    case quickActions, control, view, sound, clipboard, debug

    var id: Self { self }

    var title: String.LocalizationValue {
        switch self {
        case .quickActions: "Quick Actions"
        case .control: "Input & Control"
        case .view: "Display & Video"
        case .sound: "Audio"
        case .clipboard: "Clipboard"
        case .debug: "Diagnostics"
        }
    }

    var systemImage: String {
        switch self {
        case .quickActions: "bolt"
        case .control: "cursorarrow.rays"
        case .view: "display"
        case .sound: "speaker.wave.2"
        case .clipboard: if #available(iOS 16, *) { "list.clipboard" } else { "doc.on.clipboard" }
        case .debug: "waveform.path.ecg"
        }
    }

    var commands: [SessionCommand] {
        SessionCommand.allCases.filter { $0.category == self }
    }
}

nonisolated struct SessionMenuGroupDescriptor: Equatable, Identifiable, Sendable {
    let id: String
    let commandIDs: [String]
}

nonisolated enum SessionMenuHierarchy {
    /// Canonical single-source-of-truth menu grouping ensuring each command ID appears once.
    static let canonicalGroups: [SessionMenuGroupDescriptor] = [
        SessionMenuGroupDescriptor(
            id: "quickActions",
            commandIDs: ["remoteApps", "files", "screenshot", "unlockWithBiometrics"]
        ),
        SessionMenuGroupDescriptor(
            id: "control",
            commandIDs: ["control", "pointerLock", "nativeTouch", "keyboard", "quickInput", "missionControl", "appWindows", "showDesktop", "launchpad"]
        ),
        SessionMenuGroupDescriptor(
            id: "view",
            commandIDs: ["zoomMode", "scale", "displays", "quality", "resolution", "hdr", "sharpenText", "streamMode", "fullChroma"]
        ),
        SessionMenuGroupDescriptor(
            id: "sound",
            commandIDs: ["audio", "sendAudio"]
        ),
        SessionMenuGroupDescriptor(
            id: "clipboard",
            commandIDs: ["clipboard"]
        ),
        SessionMenuGroupDescriptor(
            id: "debug",
            commandIDs: ["debugInfo", "diagnostics"]
        ),
    ]

    static func allCommandIDs(in groups: [SessionMenuGroupDescriptor] = canonicalGroups) -> [String] {
        groups.flatMap(\.commandIDs)
    }

    static func duplicateCommandIDs(in groups: [SessionMenuGroupDescriptor] = canonicalGroups) -> [String] {
        var seen = Set<String>()
        var duplicates: [String] = []
        for id in allCommandIDs(in: groups) {
            if !seen.insert(id).inserted && !duplicates.contains(id) {
                duplicates.append(id)
            }
        }
        return duplicates
    }

    static func group(forCommandID id: String, in groups: [SessionMenuGroupDescriptor] = canonicalGroups) -> String? {
        groups.first(where: { $0.commandIDs.contains(id) })?.id
    }
}

extension SessionController {
    var showsDisplayPicker: Bool {
        displays.count > 1 && !usesHighPerformance
    }

    var offersResolution: Bool {
        wantsVirtualDisplay && (capabilities.isEmpty || capabilities.contains(.virtualDisplay))
    }
}

enum SessionCommandStyle {
    case barItem
    case windowToolbarItem
    case menuItem

    var isBar: Bool { self != .menuItem }
}

struct SessionCommandView: View {
    let command: SessionCommand
    let controller: SessionController
    var style: SessionCommandStyle = .menuItem

    private let settings = AppSettings.shared

    var body: some View {
        WithPerceptionTracking {
            content
                .disabled(!command.isEnabled(in: controller))
        }
    }

    @ViewBuilder
    private var content: some View {
        switch command {
        case .zoomMode:
            toggle(isOn: Binding(get: { controller.isZoomModeOn }, set: { controller.setZoomMode($0) }))
        case .scale:
            ScaleButton(controller: controller)
        case .displays:
            items { DisplayPicker(controller: controller, inOwnMenu: style.isBar).pickerStyle(.inline) }
        case .quality:
            items { QualityPicker(controller: controller, inOwnMenu: style.isBar).pickerStyle(.inline) }
        case .resolution:
            switch style {
            case .barItem, .windowToolbarItem:
                Button { controller.isShowingResolution = true } label: { label }
                    .resolutionPopover(
                        controller: controller,
                        isPresented: Binding(get: { controller.isShowingResolution }, set: { controller.isShowingResolution = $0 }))
            case .menuItem:
                #if os(iOS)
                Button { controller.isShowingResolution = true } label: { Label("Resolution…", systemImage: command.systemImage) }
                #else
                Menu { ResolutionOptions(controller: controller) } label: { label }
                #endif
            }
        case .hdr:
            toggle(isOn: Binding(get: { controller.hdrEnabled && controller.canUseHDR }, set: { controller.setHDR($0) }))
        case .sharpenText:
            toggle(isOn: Binding(get: { settings.sharpenText }, set: { settings.sharpenText = $0 }))
        case .streamMode:
            items(isOn: controller.effectiveStreamBands == 1) {
                StreamModePicker(controller: controller, inOwnMenu: style.isBar).pickerStyle(.inline)
            }
        case .fullChroma:
            toggle(isOn: Binding(get: { controller.isRemoteFullChromaEnabled }, set: { controller.setRemoteFullChroma($0) }))
        case .audio:
            toggle(isOn: Binding(get: { controller.receivesAudio }, set: { controller.setReceivesAudio($0) }))
        case .sendAudio:
            toggle(isOn: Binding(get: { controller.sendsAudio }, set: { controller.setSendsAudio($0) }))
        case .observe:
            toggle(isOn: Binding(get: { controller.mode == .observe }, set: { controller.setMode($0 ? .observe : .control) }))
        case .pointerLock:
            toggle(isOn: Binding(get: { controller.isPointerLockOn }, set: { controller.setPointerLock($0) }))
        case .nativeTouch:
            toggle(isOn: Binding(get: { controller.isNativeTouchOn }, set: { controller.setNativeTouch($0) }))
        case .keyboard:
            Button {
                controller.toggleKeyboard()
            } label: {
                Label(
                    controller.isKeyboardVisible ? "Hide Keyboard" : "Show Keyboard",
                    systemImage: controller.isKeyboardVisible ? "keyboard.chevron.compact.down" : "keyboard"
                )
            }
        case .missionControl, .appWindows, .showDesktop, .launchpad:
            let systemCommand = command.systemCommand!
            Button {
                controller.perform(systemCommand)
            } label: { label }
        case .quickInput:
            Menu { QuickInputItems(controller: controller) } label: { label }
        case .remoteApps:
            Button {
                controller.local.isShowingIPadAppsPopover.toggle()
            } label: { label }
            .barItemSelected(style == .barItem && controller.local.isShowingIPadAppsPopover)
        case .unlockWithBiometrics:
            Button {
                controller.unlockMacWithBiometrics(fromMenu: style == .menuItem)
            } label: {
                Label(biometricActionLabel, systemImage: command.systemImage)
            }
        case .clipboard:
            items(isOn: controller.clipboardSharing) { ClipboardMenuItems(controller: controller) }
        case .files:
            Button {
                controller.isShowingFileTransfers = true
            } label: {
                if !style.isBar, controller.activeFileTransferCount > 0 {
                    Label(String(localized: "Files (\(controller.activeFileTransferCount))"), systemImage: command.systemImage)
                } else {
                    label
                }
            }
            .barItemSelected(style == .barItem && controller.activeFileTransferCount > 0)
        case .screenshot:
            Button {
                controller.captureCleanScreenshot()
            } label: {
                label
            }
        case .debugInfo:
            toggle(isOn: Binding(get: { settings.showsDebugInfo }, set: { settings.showsDebugInfo = $0 }))
        case .diagnostics:
            toggle(isOn: Binding(get: { settings.collectDiagnostics }, set: { settings.collectDiagnostics = $0 }))
        }
    }

    private var label: some View {
        Label(command.localizedTitle, systemImage: command.systemImage)
    }

    private var biometricActionLabel: String {
        if controller.isPositivelyLocked || controller.isRemoteScreenLocked {
            return String(localized: BiometricUnlock.biometryKind.unlockActionTitle)
        }
        switch BiometricUnlock.biometryKind {
        case .faceID: return String(localized: "Fill Password with Face ID")
        case .touchID: return String(localized: "Fill Password with Touch ID")
        case .opticID: return String(localized: "Fill Password with Optic ID")
        case .none: return String(localized: "Fill Password")
        }
    }

    @ViewBuilder
    private func toggle(isOn: Binding<Bool>) -> some View {
        switch style {
        case .barItem: Toggle(isOn: isOn) { label }.toggleStyle(BarToggleStyle())
        case .windowToolbarItem: Toggle(isOn: isOn) { label }.toggleStyle(.button)
        case .menuItem: Toggle(isOn: isOn) { label }
        }
    }

    @ViewBuilder
    private func items(isOn: Bool = false, @ViewBuilder _ items: () -> some View) -> some View {
        if style.isBar {
            Menu {
                items()
            } label: {
                label
            }
            .barItemSelected(style == .barItem && isOn)
        } else {
            items()
        }
    }
}

struct BarToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            configuration.label
        }
        .barItemSelected(configuration.isOn)
    }
}

private struct BarItemSelection: ViewModifier {
    let isSelected: Bool

    @Environment(\.sessionBarStyle) private var style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background {
                if isSelected {
                    switch style {
                    case .glass, .accessory:
                        Circle()
                            .fill(Color.accentColor.opacity(reduceTransparency ? 1.0 : 0.88))
                            .overlay {
                                if !reduceTransparency {
                                    Circle()
                                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                                }
                            }
                            .padding(5)
                    case .flat:
                        SessionBarStyle.flatItemShape.fill(Color.accentColor)
                    }
                }
            }
            .animation(reduceMotion ? nil : .smoothCompat(duration: 0.16), value: isSelected)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension View {
    func barItemSelected(_ isSelected: Bool) -> some View {
        modifier(BarItemSelection(isSelected: isSelected))
    }
}
