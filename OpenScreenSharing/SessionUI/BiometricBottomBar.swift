import Perception
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private enum BiometricPillStyle {
    static let height: CGFloat = 44
    static let gap: CGFloat = 8
    static let inkPrimary = Color(red: 0.08, green: 0.09, blue: 0.11)
    static let inkSecondary = Color(red: 0.30, green: 0.32, blue: 0.36)
    static let emeraldGreen = Color(red: 0.07, green: 0.62, blue: 0.32)

    static var prefersChinese: Bool {
        Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
    }
}

/// Split-pill floating top password banner inspired by FerryConnector.
/// Left pill: bright frosted Liquid Glass info pill with dismiss button.
/// Right pill: separate high-contrast solid accent CTA capsule.
/// All interactive hit targets are at least 44x44pt.
struct BiometricUnlockBottomBanner: View {
    let controller: SessionController
    var glassNamespace: Namespace.ID? = nil

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isLockedScreen: Bool {
        controller.isRemoteScreenLocked || controller.isPositivelyLocked
    }

    private var isWorking: Bool {
        controller.isUnlockingWithBiometrics || controller.isWakeDisplayWaiting
    }

    private var canCancelActiveWork: Bool {
        controller.isUnlockingWithBiometrics || controller.isWakeDisplayWaiting
    }

    private var infoIconName: String {
        isLockedScreen ? "lock.fill" : "key.fill"
    }

    private var infoTitle: String {
        let zh = BiometricPillStyle.prefersChinese
        if controller.isWakeDisplayWaiting {
            return zh ? "正在唤醒屏幕…" : String(localized: "Waking display…")
        }
        if controller.isUnlockingWithBiometrics {
            return zh ? "正在验证…" : String(localized: "Authenticating…")
        }
        if controller.isBiometricPasswordSubmitted {
            return zh ? "等待解锁…" : String(localized: "Waiting for unlock…")
        }
        if isLockedScreen {
            return zh ? "解锁 Mac" : String(localized: "Unlock Mac")
        }
        return zh ? "Mac 需要输入密码" : String(localized: "Password Required")
    }

    private var ctaSystemImage: String {
        if controller.isBiometricPasswordSubmitted {
            return "arrow.clockwise"
        }
        if !controller.hasUnlockPassword {
            return "key.fill"
        }
        return BiometricUnlock.biometryKind.systemImage
    }

    private var ctaTitle: String {
        let zh = BiometricPillStyle.prefersChinese
        if controller.isBiometricPasswordSubmitted {
            return zh ? "重试" : String(localized: "Retry")
        }
        if !controller.hasUnlockPassword {
            return zh ? "输入密码" : String(localized: "Enter")
        }
        let compact = dynamicTypeSize.isAccessibilitySize
        let biometry = BiometricUnlock.biometryKind
        if isLockedScreen {
            if !zh {
                return String(localized: "Unlock")
            }
            if compact {
                return "解锁"
            }
            switch biometry {
            case .faceID: return "面容 ID 解锁"
            case .touchID: return "触控 ID 解锁"
            case .opticID: return "光学 ID 解锁"
            case .none: return "解锁"
            }
        } else {
            if !zh {
                return String(localized: "Fill")
            }
            if compact {
                return "填充"
            }
            switch biometry {
            case .faceID: return "面容 ID 填充"
            case .touchID: return "触控 ID 填充"
            case .opticID: return "光学 ID 填充"
            case .none: return "填充"
            }
        }
    }

    private var cancelTitle: String {
        BiometricPillStyle.prefersChinese ? "取消" : String(localized: "Cancel")
    }

    var body: some View {
        WithPerceptionTracking {
            HStack(spacing: BiometricPillStyle.gap) {
                leftInfoPill
                    .optionalGlassEffectID("biometricPrimaryPill", in: glassNamespace)

                if canCancelActiveWork {
                    cancelActionPill
                        .optionalGlassEffectID("biometricActionPill", in: glassNamespace)
                } else {
                    primaryActionPill
                        .optionalGlassEffectID("biometricActionPill", in: glassNamespace)
                }
            }
        }
    }

    private var leftInfoPill: some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: infoIconName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(BiometricPillStyle.inkPrimary)
                }
                Text(infoTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BiometricPillStyle.inkPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .padding(.leading, 14)
            .padding(.trailing, canCancelActiveWork ? 14 : 2)

            if !canCancelActiveWork {
                Button {
                    controller.dismissUnlockBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(BiometricPillStyle.inkSecondary)
                        .frame(width: 24, height: 24)
                        .background(Color.black.opacity(0.08), in: Circle())
                        .frame(width: 44, height: BiometricPillStyle.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Dismiss"))
            }
        }
        .frame(minHeight: BiometricPillStyle.height)
        .biometricLightGlassSurface(interactive: !canCancelActiveWork, opaque: reduceTransparency)
    }

    private var primaryActionPill: some View {
        Button {
            controller.unlockMacWithBiometrics()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: ctaSystemImage)
                    .font(.subheadline.weight(.semibold))
                Text(ctaTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 14)
            .frame(minWidth: 44, minHeight: BiometricPillStyle.height)
            .background(Color.accentColor, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.38), .white.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
            .contentShape(Capsule())
        }
        .buttonStyle(BiometricCTAButtonStyle(reduceMotion: reduceMotion))
        .layoutPriority(1)
        .disabled(isWorking)
        .accessibilityLabel(Text(ctaTitle))
    }

    private var cancelActionPill: some View {
        Button {
            controller.cancelBiometricAuth()
        } label: {
            Text(cancelTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(BiometricPillStyle.inkPrimary)
                .padding(.horizontal, 14)
                .frame(minWidth: 56, minHeight: BiometricPillStyle.height)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .biometricLightGlassSurface(interactive: true, opaque: reduceTransparency)
        .layoutPriority(1)
        .accessibilityLabel(Text("Cancel"))
    }
}

struct BiometricUnlockBottomStatusPill: View {
    enum SuccessKind: Equatable {
        case filled
        case submitted
    }

    let message: String
    let isWorking: Bool
    var onCancel: (() -> Void)? = nil
    var onUseNormalKeyboard: (() -> Void)? = nil

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static func successKind(for message: String?) -> SuccessKind? {
        guard let raw = message?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if raw == String(localized: "Password filled")
            || lower == "password filled"
            || raw == "已填充密码"
            || raw == "已填充"
        {
            return .filled
        }
        if raw == String(localized: "Password submitted")
            || lower == "password submitted"
            || raw == "已提交密码"
            || raw == "已提交"
        {
            return .submitted
        }
        return nil
    }

    private func confirmationLabel(for kind: SuccessKind) -> String {
        let zh = BiometricPillStyle.prefersChinese
        switch kind {
        case .filled:
            return zh ? "已填充" : String(localized: "Filled")
        case .submitted:
            return zh ? "已提交" : String(localized: "Submitted")
        }
    }

    var body: some View {
        if !isWorking, let success = Self.successKind(for: message) {
            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BiometricPillStyle.emeraldGreen)
                Text(confirmationLabel(for: success))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BiometricPillStyle.inkPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: BiometricPillStyle.height)
            .biometricLightGlassSurface(interactive: false, opaque: reduceTransparency)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
        } else {
            let hasAction = onCancel != nil || onUseNormalKeyboard != nil
            HStack(spacing: 8) {
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: BiometricUnlock.biometryKind.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(BiometricPillStyle.inkSecondary)
                }
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(BiometricPillStyle.inkPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if let onCancel {
                    Button(action: onCancel) {
                        Text(BiometricPillStyle.prefersChinese ? "取消" : String(localized: "Cancel"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(BiometricPillStyle.inkSecondary)
                            .padding(.horizontal, 8)
                            .frame(minWidth: 44, minHeight: BiometricPillStyle.height)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Cancel"))
                } else if let onUseNormalKeyboard {
                    Button(action: onUseNormalKeyboard) {
                        Text(String(localized: "Type with Keyboard", table: "LocalOptimizations"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .frame(minHeight: BiometricPillStyle.height)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(String(localized: "Type with Keyboard", table: "LocalOptimizations")))
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, hasAction ? 6 : 16)
            .padding(.vertical, hasAction ? 0 : 10)
            .frame(minHeight: BiometricPillStyle.height)
            .biometricLightGlassSurface(interactive: hasAction, opaque: reduceTransparency)
            .allowsHitTesting(hasAction)
        }
    }
}

private struct BiometricCTAButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                Capsule()
                    .fill(Color.white.opacity(configuration.isPressed ? 0.14 : 0))
                    .allowsHitTesting(false)
            }
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.96 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.8),
                value: configuration.isPressed
            )
    }
}

private extension View {
    @ViewBuilder
    func biometricLightGlassSurface(interactive: Bool, opaque: Bool) -> some View {
        if opaque {
            environment(\.colorScheme, .light)
                .background(Color(white: 0.96), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.black.opacity(0.12), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.20), radius: 10, y: 4)
        } else {
            environment(\.colorScheme, .light)
                .glassEffectCompat(tint: .white.opacity(0.84), interactive: interactive, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.75), .black.opacity(0.09)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.5
                        )
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        }
    }

    @ViewBuilder
    func optionalGlassEffectID(_ id: String, in namespace: Namespace.ID?) -> some View {
        if let namespace {
            glassEffectIDCompat(id, in: namespace)
        } else {
            self
        }
    }
}
