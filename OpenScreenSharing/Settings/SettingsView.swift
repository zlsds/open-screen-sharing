import Foundation
import Perception
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct SettingsView: View {
    private static let sourceCode = URL(string: "https://github.com/zlsds/open-screen-sharing")!

    private let settings = AppSettings.shared
    private let themes = CursorThemeStore.shared
    private let diagnosticsServer = DiagnosticsServer.shared
    @State private var defaultStreamBandMode = NetworkConfiguration.defaultStreamBandMode
    @State private var defaultInternetFullChroma = NetworkConfiguration.defaultInternetFullChroma
    @State private var defaultUploadFolder = AppSettings.shared.defaultRemoteUploadFolder
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var clipboardSetting: ClipboardAccess.Setting? = ClipboardAccess.shared.setting
    #endif

    private var offersPictureSettings: Bool {
        #if os(iOS)
        AppSettings.offersFullScreen || SessionTabs.isOffered
        #else
        AppSettings.offersFullScreen
        #endif
    }

    private static var clipboardSymbol: String {
        if #available(iOS 16, *) { "list.clipboard" } else { "doc.on.clipboard" }
    }

    private static var debugOverlaySymbol: String {
        if #available(iOS 17, *) { "gauge.with.dots.needle.67percent" } else { "gauge" }
    }

    private static var appVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if let build, !build.isEmpty, build != version {
            return "\(version) (\(build))"
        }
        return version
    }

    var body: some View {
        WithPerceptionTracking {
            Form {
                Section {
                    if offersPictureSettings {
                        NavigationLink {
                            PictureSettingsView()
                        } label: {
                            Label("Picture", systemImage: "rectangle.inset.filled")
                        }
                    }
                    NavigationLink {
                        KeyboardView()
                    } label: {
                        Label("Keyboard", systemImage: "keyboard")
                    }
                    NavigationLink {
                        QuickInputView()
                    } label: {
                        Label("Quick Input", systemImage: "text.insert")
                    }
                    #if os(iOS)
                    NavigationLink {
                        PortraitDeckEditor(showsPlatformPicker: true, showsDoneButton: false)
                    } label: {
                        Label("4×3 Control Panel", systemImage: "square.grid.3x3")
                    }
                    NavigationLink {
                        FloatingToolbarCustomizationSheet(controller: nil, showsDoneButton: false)
                    } label: {
                        Label("Floating Control Bar", systemImage: "circle.grid.2x2.fill")
                    }
                    #endif
                    NavigationLink {
                        ControlSettingsView()
                    } label: {
                        LabeledContentCompat {
                            cursorStyleSummary
                        } label: {
                            Label("Control & Cursor", systemImage: "slider.horizontal.3")
                        }
                    }
                    Toggle(isOn: Binding(get: { settings.sharpenText }, set: { settings.sharpenText = $0 })) {
                        Label("Text Sharpening", systemImage: "text.magnifyingglass")
                    }
                } header: {
                    Text("Display & Input")
                } footer: {
                    Text("Subtly sharpens scaled video text on the GPU.")
                }

                Section {
                    Picker(
                        selection: Binding(
                            get: { defaultStreamBandMode },
                            set: {
                                defaultStreamBandMode = $0
                                NetworkConfiguration.defaultStreamBandMode = $0
                            }
                        )
                    ) {
                        ForEach(StreamBandMode.allCases) { mode in
                            Text(String(localized: mode.title, table: "LocalOptimizations")).tag(mode)
                        }
                    } label: {
                        Label(String(localized: "Stream Mode", table: "LocalOptimizations"), systemImage: SessionCommand.streamMode.systemImage)
                    }
                    .pickerStyle(.menu)
                } header: {
                    Text("Local Network")
                } footer: {
                    Text("Default for local network connections. Auto uses 4-Band 4:4:4 on direct LAN and Single-Band 4:2:0 (35 Mbps) over proxy tunnels. Can be overridden per connection or switched live during a session.", tableName: "LocalOptimizations")
                }

                Section {
                    Toggle(
                        isOn: Binding(
                            get: { defaultInternetFullChroma },
                            set: {
                                defaultInternetFullChroma = $0
                                NetworkConfiguration.defaultInternetFullChroma = $0
                            }
                        )
                    ) {
                        Label(String(localized: "4:4:4 Full Chroma", table: "LocalOptimizations"), systemImage: SessionCommand.fullChroma.systemImage)
                    }
                } header: {
                    Text("Remote & Internet", tableName: "LocalOptimizations")
                } footer: {
                    Text("Default for Tailscale and Internet High Definition connections. Uses 4:2:0 by default to reduce packet loss and jitter; enable 4:4:4 for sharper colored text on fast, stable links. Can be overridden per connection or switched live during a session.", tableName: "LocalOptimizations")
                }

                Section {
                    HStack(spacing: 8) {
                        Label("Upload Folder", systemImage: "folder")
                        Spacer(minLength: 12)
                        TextField("~/Desktop", text: $defaultUploadFolder)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .submitLabel(.done)
                            .onSubmit {
                                let normalized = AppSettings.normalizeRemoteFolder(defaultUploadFolder)
                                defaultUploadFolder = normalized
                                settings.defaultRemoteUploadFolder = normalized
                            }
                        Menu {
                            ForEach(SessionController.commonRemoteFolders, id: \.self) { folder in
                                Button(folder) {
                                    defaultUploadFolder = folder
                                    settings.defaultRemoteUploadFolder = folder
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Preset Upload Folders")
                    }
                } header: {
                    Text("File Transfer")
                } footer: {
                    Text("Default remote destination folder for uploads. Can also be customized per computer in the File Transfers sheet.")
                }

                #if os(iOS)
                Section {
                    if BiometricUnlock.canAuthenticate {
                        biometricUnlockRow
                    }
                    LabeledContentCompat {
                        clipboardStatusText
                    } label: {
                        Label("Clipboard Sync", systemImage: Self.clipboardSymbol)
                    }
                    Button {
                        ClipboardAccess.shared.resetAskState()
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("Open iOS Settings", systemImage: "arrow.up.forward.app")
                    }
                } header: {
                    Text("Unlock & Clipboard")
                } footer: {
                    Text("Set Paste from Other Apps to Allow for seamless clipboard sync.")
                }
                #else
                if BiometricUnlock.canAuthenticate {
                    Section("Unlock") {
                        biometricUnlockRow
                    }
                }
                #endif

                Section("Diagnostics & Debug") {
                    NavigationLink {
                        DiagnosticsView()
                    } label: {
                        LabeledContentCompat {
                            diagnosticsStatusBadge
                        } label: {
                            Label("Diagnostics & Logs", systemImage: "waveform.path.ecg")
                        }
                    }
                    Toggle(isOn: Binding(get: { settings.showsDebugInfo }, set: { settings.showsDebugInfo = $0 })) {
                        Label("Show Performance Overlay", systemImage: Self.debugOverlaySymbol)
                    }
                }

                Section("General") {
                    NavigationLink {
                        AppSettingsView()
                    } label: {
                        Label("App Settings", systemImage: "gearshape")
                    }
                }

                CrashReportSection()
                Section("About") {
                    Link(destination: Self.sourceCode) {
                        Label("Source Code", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                    .formRowButtonStyleCompat()
                    LabeledContentCompat {
                        Text(verbatim: Self.appVersionText)
                            .monospacedDigit()
                    } label: {
                        Label("Version", systemImage: "info.circle")
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .unboundedFormWidth()
            #endif
            .navigationTitle("Settings")
            .onAppear {
                defaultStreamBandMode = NetworkConfiguration.defaultStreamBandMode
                defaultUploadFolder = settings.defaultRemoteUploadFolder
                #if os(iOS)
                clipboardSetting = ClipboardAccess.shared.setting
                #endif
            }
            .onDisappear {
                let normalized = AppSettings.normalizeRemoteFolder(defaultUploadFolder)
                if normalized != settings.defaultRemoteUploadFolder {
                    settings.defaultRemoteUploadFolder = normalized
                }
            }
            #if os(iOS)
            .onChangeCompat(of: scenePhase) { phase in
                if phase == .active {
                    defaultStreamBandMode = NetworkConfiguration.defaultStreamBandMode
                    clipboardSetting = ClipboardAccess.shared.setting
                }
            }
            #endif
        }
    }

    @ViewBuilder
    private var cursorStyleSummary: some View {
        switch settings.cursorStyle {
        case .system: Text(CursorStyleView.systemStyleName)
        case .remote: Text("Remote Style")
        case .theme(let id): Text(verbatim: themes.theme(id: id)?.name ?? "")
        }
    }

    private var biometricUnlockRow: some View {
        let biometry = BiometricUnlock.biometryKind
        return NavigationLink {
            BiometricUnlockSettingsView()
        } label: {
            LabeledContentCompat {
                if !settings.biometricUnlock {
                    Text("Off")
                } else if settings.biometricAutoUnlock {
                    Text("Auto", tableName: "LocalOptimizations")
                } else {
                    Text("On")
                }
            } label: {
                Label(String(localized: biometry.settingTitle), systemImage: biometry.systemImage)
            }
        }
    }

    #if os(iOS)
    @ViewBuilder
    private var clipboardStatusText: some View {
        switch clipboardSetting {
        case .allow:
            Text("Allowed")
                .foregroundStyle(.green)
        case .ask:
            Text("Ask")
                .foregroundStyle(.orange)
        case nil:
            Text("System Default")
        }
    }
    #endif

    @ViewBuilder
    private var diagnosticsStatusBadge: some View {
        if diagnosticsServer.isRunning {
            HStack(spacing: 6) {
                Circle()
                    .fill(.green)
                    .frame(width: 8, height: 8)
                Text("Live")
                    .foregroundStyle(.green)
            }
        } else if settings.collectDiagnostics {
            Text("On")
        } else {
            Text("Off")
        }
    }
}

private struct BiometricUnlockSettingsView: View {
    private let settings = AppSettings.shared
    @State private var savedPasswordCount = BiometricUnlock.savedUnlockPasswordCount()
    @State private var alert: AlertState?

    var body: some View {
        WithPerceptionTracking {
            let biometry = BiometricUnlock.biometryKind
            Form {
                Section {
                    Toggle(isOn: Binding(get: { settings.biometricUnlock }, set: { settings.biometricUnlock = $0 })) {
                        Label(String(localized: biometry.settingTitle), systemImage: biometry.systemImage)
                    }
                    if settings.biometricUnlock {
                        Toggle(isOn: Binding(get: { settings.biometricAutoUnlock }, set: { settings.biometricAutoUnlock = $0 })) {
                            Label("Auto-Unlock on Connect", systemImage: "lock.open")
                        }
                    }
                } footer: {
                    if settings.biometricUnlock {
                        Text("Automatically unlocks your Mac when connecting to the lock screen, with a one-tap unlock banner as fallback.")
                    } else {
                        Text("Shows an unlock prompt on the Mac lock screen.")
                    }
                }

                Section {
                    LabeledContentCompat {
                        Text("\(savedPasswordCount)")
                            .monospacedDigit()
                    } label: {
                        Label("Saved Unlock Passwords", systemImage: "key")
                    }
                    if savedPasswordCount > 0 {
                        Button(role: .destructive) {
                            confirmClearPasswords()
                        } label: {
                            Label {
                                Text("Clear Saved Unlock Passwords")
                            } icon: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.red)
                            }
                        }
                        .formRowButtonStyleCompat()
                    }
                } header: {
                    Text("Saved Passwords")
                } footer: {
                    Text("Unlock passwords are stored in the device Keychain and are never logged or exported.")
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .unboundedFormWidth()
            #else
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle(String(localized: biometry.settingTitle))
            .alert($alert)
            .onAppear {
                savedPasswordCount = BiometricUnlock.savedUnlockPasswordCount()
            }
        }
    }

    private func confirmClearPasswords() {
        alert = AlertState(
            title: String(localized: "Clear Saved Unlock Passwords?"),
            message: String(localized: "Removes unlock passwords saved separately in Keychain. Saved computer login passwords can still be managed in each computer’s settings."),
            actions: [
                AlertState.Action(label: String(localized: "Cancel"), role: .cancel) {},
                AlertState.Action(label: String(localized: "Clear"), role: .destructive) {
                    BiometricUnlock.deleteAllSavedUnlockPasswords()
                    savedPasswordCount = BiometricUnlock.savedUnlockPasswordCount()
                },
            ]
        )
    }
}

private struct ControlSettingsView: View {
    private let settings = AppSettings.shared
    private let themes = CursorThemeStore.shared

    var body: some View {
        WithPerceptionTracking {
            Form {
                Section("Customization") {
                    NavigationLink {
                        CursorStyleView()
                    } label: {
                        LabeledContentCompat {
                            switch settings.cursorStyle {
                            case .system: Text(CursorStyleView.systemStyleName)
                            case .remote: Text("Remote Style")
                            case .theme(let id): Text(verbatim: themes.theme(id: id)?.name ?? "")
                            }
                        } label: {
                            Label("Cursor Style", systemImage: "cursorarrow")
                        }
                    }
                }
                #if os(iOS)
                Section {
                    Toggle(isOn: Binding(get: { settings.pinchZooms }, set: { settings.pinchZooms = $0 })) {
                        Label("Pinch to Zoom", systemImage: "arrow.up.left.and.down.right.magnifyingglass")
                    }
                    Toggle(isOn: Binding(get: { settings.autoShowKeyboard }, set: { settings.autoShowKeyboard = $0 })) {
                        Label("Auto-Show Keyboard", systemImage: "keyboard")
                    }
                    if settings.autoShowKeyboard {
                        Toggle(isOn: Binding(get: { settings.autoHideKeyboard }, set: { settings.autoHideKeyboard = $0 })) {
                            Label("Auto-Hide Keyboard", systemImage: "keyboard.chevron.compact.down")
                        }
                    }
                } header: {
                    Text("Behavior")
                } footer: {
                    if settings.autoShowKeyboard {
                        Text("Automatically opens the on-screen keyboard when tapping a text field, and hides it when tapping outside.")
                    } else {
                        Text("Automatically opens the on-screen keyboard when tapping a text field.")
                    }
                }
                #endif
            }
            #if os(macOS)
            .formStyle(.grouped)
            .unboundedFormWidth()
            #else
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("Control & Cursor")
        }
    }
}

private struct PictureSettingsView: View {
    private let settings = AppSettings.shared

    var body: some View {
        WithPerceptionTracking {
            Form {
                if AppSettings.offersFullScreen {
                    Section {
                        Toggle(isOn: Binding(get: { settings.pictureFillsScreen }, set: { settings.pictureFillsScreen = $0 })) {
                            Label("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                    } header: {
                        Text("Behavior")
                    } footer: {
                        #if os(iOS)
                        Text(
                            "Extends the picture to the edges of the screen, where parts of it may be hidden by the rounded corners or the camera. When the pointer moves into a hidden part, that part is also shown nearby."
                        )
                        #else
                        Text(
                            "Extends the full-screen picture around the MacBook notch. Revealing the system menu bar requires moving the pointer to the top of the notch area."
                        )
                        #endif
                    }
                }
                #if os(iOS)
                if SessionTabs.isOffered {
                    Section {
                        Toggle(isOn: Binding(get: { settings.usesTabBar }, set: { settings.usesTabBar = $0 })) {
                            Label("Tab Bar", systemImage: "rectangle.topthird.inset.filled")
                        }
                    } header: {
                        if !AppSettings.offersFullScreen {
                            Text("Behavior")
                        }
                    } footer: {
                        Text("Keeps several connections open as tabs in a bar at the top of the screen, which also holds the toolbar.")
                    }
                }
                #endif
            }
            #if os(macOS)
            .formStyle(.grouped)
            .unboundedFormWidth()
            #else
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("Picture")
        }
    }
}

private struct AppSettingsView: View {
    private let store = ComputerStore.shared
    @State private var language = AppLanguage.selected
    @State private var cacheSize: Int64?
    @State private var alert: AlertState?
    #if os(iOS)
    private let settings = AppSettings.shared
    @State private var replayedTutorials: [SessionTutorial] = []
    #endif

    var body: some View {
        WithPerceptionTracking {
            Form {
            Section {
                Picker(selection: $language) {
                    Text(verbatim: AppLanguage.systemDefaultName(in: language)).tag(String?.none)
                    ForEach(AppLanguage.available, id: \.self) { code in
                        Text(verbatim: AppLanguage.name(of: code)).tag(String?.some(code))
                    }
                } label: {
                    Label("Language", systemImage: "globe")
                }
                .onChangeCompat(of: language) { language in
                    AppLanguage.select(language)
                    #if os(macOS)
                    let actions = [
                        AlertState.Action(label: String(localized: "Later"), role: .cancel) {},
                        AlertState.Action(label: String(localized: "Restart"), role: nil, isDefault: true, perform: relaunch),
                    ]
                    #else
                    let actions = [AlertState.Action(label: String(localized: "OK"), role: .cancel, isDefault: true) {}]
                    #endif
                    alert = AlertState(
                        title: String(localized: "Language Changed"),
                        message: String(localized: "Takes effect after you restart the app."),
                        actions: actions
                    )
                }
            }
            Section("Cache") {
                LabeledContentCompat {
                    if let cacheSize {
                        Text(cacheSize.formatted(.byteCount(style: .file)))
                    }
                } label: {
                    Label("Size", systemImage: "internaldrive")
                }
                if let cacheSize, cacheSize > 0 {
                    Button(role: .destructive) {
                        Task { await clearCache() }
                    } label: {
                        Label {
                            Text("Clear")
                        } icon: {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
                        }
                    }
                    .formRowButtonStyleCompat()
                }
                LabeledContentCompat {
                    Text(verbatim: "\(store.cachedThumbnailCount)")
                        .monospacedDigit()
                } label: {
                    Label("Cached Thumbnails", systemImage: "photo.on.rectangle")
                }
                if store.cachedThumbnailCount > 0 {
                    Button(role: .destructive) {
                        confirmClearThumbnails()
                    } label: {
                        Label {
                            Text("Clear Cached Thumbnails")
                        } icon: {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
                        }
                    }
                    .formRowButtonStyleCompat()
                }
            }
            #if os(iOS)
            Section("Tips") {
                Button {
                    setReplayedTutorials(SessionTutorial.allCases.filter(settings.seenTutorials.contains))
                } label: {
                    Label("Show Tips", systemImage: "lightbulb")
                }
                .disabled(settings.seenTutorials.isEmpty)
            }
            #endif
            #if os(macOS)
            UpdatesSection()
            #endif
        }
        #if os(macOS)
        .formStyle(.grouped)
        .unboundedFormWidth()
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle("App Settings")
        .alert($alert)
        #if os(iOS)
        .fullScreenCover(isPresented: Binding(get: { !replayedTutorials.isEmpty }, set: { if !$0 { replayedTutorials = [] } })) {
            SessionTutorialView(pages: replayedTutorials) {
                setReplayedTutorials([])
            }
            .presentationBackgroundCompat(.clear)
        }
        #endif
        .task {
            cacheSize = await Task.detached(priority: .utility) { AppDirectory.cacheSize() }.value
        }
        }
    }

    private func confirmClearThumbnails() {
        alert = AlertState(
            title: String(localized: "Clear Cached Thumbnails?"),
            message: String(localized: "Removes saved screen preview thumbnails for all connections. New previews will be captured next time you connect."),
            actions: [
                AlertState.Action(label: String(localized: "Cancel"), role: .cancel) {},
                AlertState.Action(label: String(localized: "Clear"), role: .destructive) {
                    do {
                        try store.clearAllThumbnails()
                    } catch {
                        Task { @MainActor in
                            alert = AlertState(String(localized: "Clearing Thumbnails Failed"), error: error)
                        }
                    }
                },
            ]
        )
    }

    #if os(iOS)
    private func setReplayedTutorials(_ tutorials: [SessionTutorial]) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            replayedTutorials = tutorials
        }
    }
    #endif

    private func clearCache() async {
        cacheSize = nil
        do {
            try await Task.detached(priority: .userInitiated) { try AppDirectory.clearCaches() }.value
        } catch {
            alert = AlertState(String(localized: "Clearing Cache Failed"), error: error)
        }
        cacheSize = await Task.detached(priority: .utility) { AppDirectory.cacheSize() }.value
    }

    #if os(macOS)
    private func relaunch() {
        Task {
            do {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
                NSApp.terminate(nil)
            } catch {
                alert = AlertState(String(localized: "Restart Failed"), error: error)
            }
        }
    }
    #endif
}

#if os(macOS)
private struct UpdatesSection: View {
    @SwiftUI.Bindable private var updates = UpdateManager.shared
    @State private var isEditingToken = false

    var body: some View {
        Section("Updates") {
            Toggle(isOn: $updates.checksAutomatically) {
                Label("Check Automatically", systemImage: "clock.arrow.circlepath")
            }
            Picker(selection: $updates.track) {
                Text("Stable").tag(UpdateTrack.stable)
                Text("Nightly").tag(UpdateTrack.nightly)
            } label: {
                Label("Track", systemImage: "arrow.triangle.branch")
            }
            LabeledContentCompat {
                Button("Set") { isEditingToken = true }
                    .sheet(isPresented: $isEditingToken) {
                        GitHubTokenSheet()
                    }
            } label: {
                Label("GitHub Token", systemImage: "key")
            }
            Button {
                Task { await updates.check(manually: true) }
            } label: {
                if updates.isChecking {
                    Label {
                        Text("Checking…")
                    } icon: {
                        ProgressView()
                            .controlSize(.small)
                    }
                } else {
                    Label("Check for Updates…", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .formRowButtonStyleCompat()
            .disabled(updates.isChecking)
        }
    }
}

private struct GitHubTokenSheet: View {
    private static let newToken = URL(string: "https://github.com/settings/personal-access-tokens/new")!

    private let updates = UpdateManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var token = UpdateManager.shared.githubToken
    @State private var isUsable = false

    var body: some View {
        Form {
            Section {
                LabeledContentCompat("GitHub Token") {
                    TextField("GitHub Token", text: $token, prompt: Text("Optional"))
                        .multilineTextAlignment(.trailing)
                        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity)
                        .autocorrectionDisabled()
                        .onSubmit(save)
                        .onChangeCompat(of: token) { newValue in
                            token = newValue.filter { !$0.isNewline }
                        }
                }
            } footer: {
                HStack {
                    Link("Generate a Token", destination: Self.newToken)
                    Spacer()
                    if isUsable {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            if !updates.githubToken.isEmpty {
                ToolbarItem(placement: .destructiveAction) {
                    Button("Delete", role: .destructive) {
                        updates.githubToken = ""
                        dismiss()
                    }
                }
            }
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", role: .confirmCompat, action: save)
            }
        }
        .task(id: trimmedToken) {
            isUsable = false
            guard !trimmedToken.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(500))
                _ = try await UpdateChecker.check(track: updates.track, token: trimmedToken)
                isUsable = true
            } catch {}
        }
    }

    private var trimmedToken: String {
        token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        updates.githubToken = trimmedToken
        dismiss()
    }
}
#endif
