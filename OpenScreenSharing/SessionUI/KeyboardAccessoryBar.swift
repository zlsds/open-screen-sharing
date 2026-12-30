#if os(iOS)
import Perception
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct KeyboardAccessoryBar: View {
    // On iPhone Duo, UITextEffectsWindow can keep its portrait bounds after the session rotates.
    // iPad's floating keyboard carries its own accessory with it.
    static var showsInSession: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    static let height: CGFloat = 56

    let controller: SessionController
    var divided = false
    var compact = false
    var showsCandidates = false
    var embedded = false

    private var barHeight: CGFloat { compact ? 30 : Self.height }
    private var keyHeight: CGFloat { compact ? 28 : ToolbarLayout.itemSize }

    var body: some View {
        WithPerceptionTracking {
            if !controller.isKeyboardVisible && (!divided || controller.isUnfoldedPhonePortrait) {
                EmptyView()
            } else {
                accessoryBody
            }
        }
    }

    private var showsAppScrubber: Bool {
        controller.info.platform == .mac && controller.isControlling
    }

    private var accessoryBody: some View {
        let gap: CGFloat = divided ? 8 : 10
        let showsScrubber = showsAppScrubber
        let compactModifierKeyWidth: CGFloat? = (divided && showsScrubber) ? 35 : nil
        return HStack(spacing: 0) {
                if #available(iOS 16, *), embedded, !showsCandidates, controller.canPasteImages {
                    PhotoPasteButton(controller: controller)
                }
                if showsScrubber {
                    AppScrubberControl(
                        controller: controller,
                        size: keyHeight,
                        glassTint: nil,
                        accessibilityID: "KeyboardAccessory.AppScrubber"
                    )
                    .padding(.leading, 10)
                    .opacity(showsCandidates ? 0 : 1)
                    .allowsHitTesting(!showsCandidates)
                    .accessibilityHidden(showsCandidates)
                    .zIndex(100)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainerCompat(spacing: gap) {
                        HStack(spacing: gap) {
                            if controller.canUnlockWithBiometrics {
                                biometricFillButton
                            }
                            group(horizontalPadding: compactModifierKeyWidth != nil ? 4 : nil) {
                                key("Escape", text: "esc", key: .escape, width: compactModifierKeyWidth)
                                if !controller.usesHardwareKeyboard {
                                    key("Tab", systemImage: "arrow.right.to.line", width: compactModifierKeyWidth) { controller.typeKey(.tab) }
                                }
                                ForEach(controller.info.platform == .pc ? ModifierKey.pcOrder : ModifierKey.allCases, id: \.self) { modifier in
                                    ModifierKeyButton(controller: controller, modifier: modifier, height: keyHeight, width: compactModifierKeyWidth ?? ToolbarLayout.itemSize)
                                }
                            }
                            if showsModifierChords {
                                group {
                                    chordKey("Shortcut C", label: "C", character: "c")
                                    chordKey("Shortcut V", label: "V", character: "v")
                                    chordKey("Shortcut Z", label: "Z", character: "z")
                                    chordKey("Shortcut A", label: "A", character: "a")
                                    if controller.info.platform != .pc {
                                        chordKey("Shortcut Space", label: "Space", key: .space)
                                        chordKey("Shortcut Tab", label: "Tab", key: .tab)
                                    }
                                }
                            }
                            if !controller.usesHardwareKeyboard {
                                group {
                                    RepeatingKeyButton(controller: controller, title: "Left Arrow", systemImage: "chevron.left", key: .left, height: keyHeight)
                                    RepeatingKeyButton(controller: controller, title: "Up Arrow", systemImage: "chevron.up", key: .up, height: keyHeight)
                                    RepeatingKeyButton(controller: controller, title: "Down Arrow", systemImage: "chevron.down", key: .down, height: keyHeight)
                                    RepeatingKeyButton(controller: controller, title: "Right Arrow", systemImage: "chevron.right", key: .right, height: keyHeight)
                                }
                            }
                            group {
                                menu("Function Keys", systemImage: "fn") { FunctionKeyItems(controller: controller) }
                                menu("Quick Input", systemImage: "text.insert") { QuickInputItems(controller: controller) }
                                if controller.isControlling {
                                    key("Paste", systemImage: "doc.on.clipboard") {
                                        controller.pasteFromDevice()
                                    }
                                }
                            }
                            if !divided, Self.showsInSession {
                                group {
                                    key("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") {
                                        controller.setKeyboardVisible(false)
                                    }
                                }
                            }
                        }
                        .padding(.leading, showsScrubber ? gap : 12)
                        .padding(.trailing, divided ? 14 : 12)
                        .padding(.vertical, (barHeight - keyHeight) / 2)
                    }
                }
                .mask {
                    if divided {
                        HStack(spacing: 0) {
                            Color.black
                            LinearGradient(
                                colors: [.black, .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 12)
                        }
                    } else {
                        Color.black
                    }
                }
                .opacity(showsCandidates ? 0 : 1)
                .allowsHitTesting(!showsCandidates)
                .accessibilityHidden(showsCandidates)
                if divided {
                    let visible = controller.isKeyboardVisible
                    key(visible ? "Hide Keyboard" : "Show Keyboard", systemImage: visible ? "keyboard.chevron.compact.down" : "keyboard") {
                        controller.toggleKeyboard()
                    }
                    .glassEffectCompat(interactive: true, in: Capsule())
                    .padding(.trailing, 10)
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.body.weight(.medium))
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .frame(height: barHeight)
    }

    private var showsModifierChords: Bool {
        guard controller.isControlling else { return false }
        let primary: ModifierKey = controller.info.platform == .pc ? .control : .command
        return controller.stickyModifiers.contains(primary)
            || controller.pressedModifiers.contains(primary)
            || controller.lockedModifiers.contains(primary)
    }

    @ViewBuilder
    private func chordKey(_ title: String.LocalizationValue, label: String, character: Character) -> some View {
        if let stroke = MacKey.usKeystroke(for: character) {
            chordKey(title, label: label, key: stroke.key)
        }
    }

    private func chordKey(_ title: String.LocalizationValue, label: String, key: MacKey) -> some View {
        Button {
            controller.typeKey(key)
        } label: {
            Text(verbatim: label)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 8)
                .frame(minWidth: ToolbarLayout.itemSize - 6)
                .frame(height: keyHeight)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(String(localized: title)))
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect()
        .accessibilityShowsLargeContentViewer()
    }

    private var biometricFillButton: some View {
        let highlighted = controller.secureInput || controller.isRemoteScreenLocked
        return Button {
            controller.unlockMacWithBiometrics(fromMenu: false)
        } label: {
            Group {
                if controller.isUnlockingWithBiometrics {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: controller.biometricActionSystemImage)
                        .font(.body.weight(highlighted ? .semibold : .medium))
                        .foregroundStyle(highlighted ? Color.accentColor : Color.primary)
                }
            }
            .frame(width: ToolbarLayout.itemSize, height: keyHeight)
            .contentShape(Circle())
        }
        .glassEffectCompat(
            tint: highlighted ? Color.accentColor.opacity(0.22) : nil,
            interactive: true,
            in: Capsule()
        )
        .disabled(controller.isUnlockingWithBiometrics)
        .accessibilityLabel(Text(controller.biometricActionTitle))
        .contentShape(.hoverEffect, Circle())
        .hoverEffect()
        .accessibilityShowsLargeContentViewer {
            Label(controller.biometricActionTitle, systemImage: controller.biometricActionSystemImage)
        }
    }

    private func group(horizontalPadding: CGFloat? = nil, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: ToolbarLayout.accessoryItemSpacing) {
            content()
        }
        .padding(.horizontal, horizontalPadding ?? (divided ? ToolbarLayout.capsuleGroupPadding : 6))
        .glassEffectCompat(interactive: true, in: Capsule())
    }

    private func key(_ title: String.LocalizationValue, systemImage: String, width: CGFloat? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(String(localized: title), systemImage: systemImage)
                .frame(width: width ?? ToolbarLayout.itemSize, height: keyHeight)
                .contentShape(Rectangle())
        }
        .contentShape(.hoverEffect, Circle())
        .hoverEffect()
        .accessibilityShowsLargeContentViewer()
    }

    private func key(_ title: String.LocalizationValue, text: String, key: MacKey, width: CGFloat? = nil) -> some View {
        Button {
            controller.typeKey(key)
        } label: {
            Text(verbatim: text)
                .font(.subheadline.weight(.semibold))
                .frame(width: width ?? ToolbarLayout.itemSize, height: keyHeight)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(String(localized: title)))
        .contentShape(.hoverEffect, Circle())
        .hoverEffect()
        .accessibilityShowsLargeContentViewer()
    }

    private func menu(_ title: String.LocalizationValue, systemImage: String, @ViewBuilder items: () -> some View) -> some View {
        Menu {
            items()
        } label: {
            Label(String(localized: title), systemImage: systemImage)
                .frame(width: ToolbarLayout.itemSize, height: keyHeight)
                .contentShape(Rectangle())
        }
        .contentShape(.hoverEffect, Circle())
        .hoverEffect()
        .accessibilityShowsLargeContentViewer()
    }
}

@available(iOS 16, *)
private struct PhotoPasteButton: View {
    let controller: SessionController
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasImage = false
    @State private var pastedChangeCount: Int?

    var body: some View {
        HStack(spacing: 0) {
            if hasImage {
                HStack(spacing: 4) {
                    Image(systemName: "photo")
                        .padding(.leading, 10)
                    PasteButton(payloadType: Photo.self) { photos in
                        guard !photos.isEmpty else { return }
                        controller.pasteFromDevice(photos.map { [UTType.png.identifier: $0.png] })
                        pastedChangeCount = ClipboardAccess.changeCount
                        hasImage = false
                    }
                    .labelStyle(.titleOnly)
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                }
                .padding(.trailing, 4)
                .frame(height: ToolbarLayout.itemSize)
                .glassEffectCompat(in: Capsule())
                .padding(.leading, ToolbarLayout.accessoryMargin)
            }
        }
        .onChangeCompat(of: scenePhase, initial: true) { phase in
            if phase == .active { refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in refresh() }
    }

    private func refresh() {
        let board = UIPasteboard.general
        hasImage = board.changeCount != pastedChangeCount && board.hasImages
    }

    private nonisolated struct Photo: Transferable {
        let png: Data

        static var transferRepresentation: some TransferRepresentation {
            DataRepresentation(importedContentType: .png) { Photo(png: $0) }
            DataRepresentation(importedContentType: .image) { data in
                guard let png = UIImage(data: data)?.pngData() else { throw CocoaError(.fileReadCorruptFile) }
                return Photo(png: png)
            }
        }
    }
}

struct ModifierKeyButton: View {
    private static let holdDelay: TimeInterval = 0.3
    private static let doubleTapInterval: TimeInterval = 0.35

    let controller: SessionController
    let modifier: ModifierKey
    let height: CGFloat
    var width: CGFloat = ToolbarLayout.itemSize

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @GestureState private var isTouching = false
    @State private var isHolding = false
    @State private var moved = false
    @State private var holdTask: Task<Void, Never>?
    @State private var holdGeneration: UInt64 = 0
    @State private var lastTap: TimeInterval?

    private var isLocked: Bool { controller.lockedModifiers.contains(modifier) }
    private var isActive: Bool {
        isLocked || controller.pressedModifiers.contains(modifier) || controller.stickyModifiers.contains(modifier)
    }

    private var pcLabel: (text: String, title: String.LocalizationValue)? {
        guard controller.info.platform == .pc else { return nil }
        return modifier.pcLabel
    }

    private var face: some View {
        Group {
            if let pcLabel {
                Text(verbatim: pcLabel.text)
                    .font(.subheadline.weight(.semibold))
            } else {
                Label(String(localized: modifier.title), systemImage: modifier.systemImage)
            }
        }
        .frame(width: width, height: height)
        .foregroundStyle(isActive ? Color.white : Color.primary)
        .background {
            if isActive {
                Capsule()
                    .fill(Color.accentColor.opacity(reduceTransparency ? 1.0 : 0.88))
                    .overlay {
                        if !reduceTransparency {
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                        }
                    }
                    .padding(5)
            }
        }
        .overlay(alignment: .bottom) {
            if isLocked {
                Capsule()
                    .fill(Color.white.opacity(0.95))
                    .frame(width: 10, height: 2.5)
                    .padding(.bottom, height < ToolbarLayout.itemSize ? 3 : 8)
            }
        }
        .animation(reduceMotion ? nil : .smoothCompat(duration: 0.16), value: isActive)
        .contentShape(Capsule())
        .opacity(controller.isControlling ? 1 : 0.4)
    }

    var body: some View {
        WithPerceptionTracking {
            face
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isTouching) { _, state, _ in state = true }
                        .onChanged { value in
                            if hypot(value.translation.width, value.translation.height) > 10 {
                                moved = true
                            }
                        }
                        .onEnded { _ in
                            guard !isHolding, !moved else { return }
                            tapped()
                        }
                )
                .onChangeCompat(of: isTouching) { touching in
                    touching ? touchBegan() : touchEnded()
                }
                .onChangeCompat(of: controller.isControlling) { controlling in
                    if !controlling {
                        cancelHoldAndReleaseUI(clearAllUIForModifier: true)
                    }
                }
                .onDisappear {
                    cancelHoldAndReleaseUI(clearAllUIForModifier: true)
                }
                .allowsHitTesting(controller.isControlling)
                .selectionFeedbackCompat(trigger: isActive)
                .contentShape(.hoverEffect, Circle())
                .hoverEffect()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(String(localized: pcLabel?.title ?? modifier.title)))
                .accessibilityValue(Text(String(localized: accessibilityValue)))
                .accessibilityAddTraits(.isButton)
                .accessibilityAddTraits(isActive ? AccessibilityTraits.isSelected : [])
                .accessibilityHint(Text("Applies to the next key or click."))
                .accessibilityAction { controller.toggleSticky(modifier) }
                .accessibilityAction(named: Text(isLocked ? "Unlock" : "Lock")) { controller.setModifier(modifier, locked: !isLocked) }
                .accessibilityShowsLargeContentViewer {
                    Label(String(localized: modifier.title), systemImage: modifier.systemImage)
                }
                .disabled(!controller.isControlling)
        }
    }

    private var accessibilityValue: String.LocalizationValue {
        if isLocked { return "Locked" }
        if isActive { return "On" }
        return "Off"
    }

    private func touchBegan() {
        moved = false
        holdTask?.cancel()
        holdTask = nil
        holdGeneration &+= 1
        let gen = holdGeneration
        holdTask = Task {
            try? await Task.sleep(seconds: Self.holdDelay)
            guard !Task.isCancelled, holdGeneration == gen, !moved, isTouching, controller.isControlling else { return }
            isHolding = true
            controller.setModifier(modifier, pressed: true)
        }
    }

    private func touchEnded() {
        holdGeneration &+= 1
        holdTask?.cancel()
        holdTask = nil
        guard isHolding else { return }
        isHolding = false
        controller.setModifier(modifier, pressed: false)
    }

    private func cancelHoldAndReleaseUI(clearAllUIForModifier: Bool = false) {
        holdGeneration &+= 1
        holdTask?.cancel()
        holdTask = nil
        if isHolding || clearAllUIForModifier {
            isHolding = false
            controller.releaseUIHeldModifier(modifier)
        }
    }

    private func tapped() {
        let now = ProcessInfo.processInfo.systemUptime
        if isLocked {
            controller.setModifier(modifier, locked: false)
        } else if let lastTap, now - lastTap < Self.doubleTapInterval, controller.stickyModifiers.contains(modifier) {
            controller.setModifier(modifier, locked: true)
        } else {
            controller.toggleSticky(modifier)
        }
        lastTap = now
    }
}

private struct RepeatingKeyButton: View {
    private static let initialDelay: TimeInterval = 0.35
    private static let repeatInterval: TimeInterval = 0.065

    let controller: SessionController
    let title: String.LocalizationValue
    let systemImage: String
    let key: MacKey
    let height: CGFloat

    @GestureState private var isTouching = false
    @State private var moved = false
    @State private var didRepeat = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        WithPerceptionTracking {
            Label(String(localized: title), systemImage: systemImage)
                .frame(width: ToolbarLayout.itemSize, height: height)
                .background {
                    if isTouching && !moved && controller.isControlling {
                        Circle().fill(Color.primary.opacity(0.14)).padding(5)
                    }
                }
                .contentShape(Rectangle())
                .opacity(controller.isControlling ? 1 : 0.4)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isTouching) { _, state, _ in state = true }
                        .onChanged { value in
                            if hypot(value.translation.width, value.translation.height) > 10 {
                                moved = true
                                stopRepeating()
                            }
                        }
                        .onEnded { _ in
                            let shouldTap = !moved && !didRepeat
                            stopRepeating()
                            if shouldTap, controller.isControlling {
                                controller.typeKey(key)
                            }
                        }
                )
                .onChangeCompat(of: isTouching) { touching in
                    touching ? touchBegan() : touchEnded()
                }
                .onDisappear {
                    stopRepeating()
                }
                .allowsHitTesting(controller.isControlling)
                .contentShape(.hoverEffect, Circle())
                .hoverEffect()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(String(localized: title)))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { controller.typeKey(key) }
                .accessibilityShowsLargeContentViewer {
                    Label(String(localized: title), systemImage: systemImage)
                }
                .disabled(!controller.isControlling)
        }
    }

    private func touchBegan() {
        moved = false
        didRepeat = false
        stopRepeating()
        repeatTask = Task {
            try? await Task.sleep(seconds: Self.initialDelay)
            guard !Task.isCancelled, !moved, controller.isControlling else { return }
            didRepeat = true
            while !Task.isCancelled, !moved, controller.isControlling {
                controller.typeKey(key)
                try? await Task.sleep(seconds: Self.repeatInterval)
            }
        }
    }

    private func touchEnded() {
        stopRepeating()
    }

    private func stopRepeating() {
        repeatTask?.cancel()
        repeatTask = nil
    }
}
#endif
