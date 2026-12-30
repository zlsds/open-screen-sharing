import Perception
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Portrait-bottom reachable biometric unlock banner & status pill.
/// Also reusable at the top on macOS/landscape with matching style.
/// All interactive hit targets are at least 44x44pt.
struct BiometricUnlockBottomBanner: View {
    let controller: SessionController
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    private var isLockedScreen: Bool {
        controller.isRemoteScreenLocked || controller.isPositivelyLocked
    }

    private var titleText: String {
        if controller.isBiometricPasswordSubmitted {
            return String(localized: "Password submitted — waiting for unlock…")
        }
        if controller.isWakeDisplayWaiting {
            return String(localized: "Waking display…")
        }
        let biometry = BiometricUnlock.biometryKind
        if isLockedScreen {
            return String(localized: biometry.unlockBannerTitle)
        }
        return String(localized: biometry.fillPasswordBannerTitle)
    }

    private var subtitleText: String? {
        if controller.isBiometricPasswordSubmitted {
            return String(localized: "Tap to retry")
        }
        if controller.isWakeDisplayWaiting {
            return String(localized: "Waiting for Mac login screen")
        }
        if let status = controller.biometricUnlockStatusMessage, !status.isEmpty {
            return status
        }
        if !controller.hasUnlockPassword {
            return isLockedScreen
                ? String(localized: "Tap to save & unlock")
                : String(localized: "Tap to enter & save password")
        }
        if !isLockedScreen && controller.secureInput {
            return String(localized: "Password prompt detected")
        }
        return nil
    }

    private var isWorking: Bool {
        controller.isUnlockingWithBiometrics || controller.isWakeDisplayWaiting
    }

    private var canCancelActiveWork: Bool {
        controller.isUnlockingWithBiometrics || controller.isWakeDisplayWaiting
    }

    var body: some View {
        WithPerceptionTracking {
            let biometry = BiometricUnlock.biometryKind
            HStack(spacing: 4) {
                Button {
                    controller.unlockMacWithBiometrics()
                } label: {
                    HStack(spacing: 10) {
                        if isWorking {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 24, height: 24)
                        } else {
                            Image(systemName: biometry.systemImage)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 24, height: 24)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(titleText)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if let subtitleText {
                                Text(subtitleText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 8)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isWorking)

                if canCancelActiveWork {
                    Button {
                        controller.cancelBiometricAuth()
                    } label: {
                        Text("Cancel")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Cancel"))
                } else {
                    Button {
                        controller.dismissUnlockBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Dismiss"))
                }
            }
            .biometricCapsuleSurface(
                tint: colorScheme == .dark ? .black.opacity(0.32) : nil,
                interactive: true,
                opaque: reduceTransparency
            )
        }
    }
}

struct BiometricUnlockBottomStatusPill: View {
    let message: String
    let isWorking: Bool
    var onCancel: (() -> Void)? = nil
    var onUseNormalKeyboard: (() -> Void)? = nil

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let hasAction = onCancel != nil || onUseNormalKeyboard != nil
        HStack(spacing: 8) {
            if isWorking {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: BiometricUnlock.biometryKind.systemImage)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Text(message)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            if let onCancel {
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Cancel"))
            } else if let onUseNormalKeyboard {
                Button(action: onUseNormalKeyboard) {
                    Text(String(localized: "Type with Keyboard", table: "LocalOptimizations"))
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(String(localized: "Type with Keyboard", table: "LocalOptimizations")))
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, hasAction ? 6 : 16)
        .padding(.vertical, hasAction ? 0 : 10)
        .frame(minHeight: 44)
        .biometricCapsuleSurface(
            tint: colorScheme == .dark ? .black.opacity(0.32) : nil,
            interactive: hasAction,
            opaque: reduceTransparency
        )
        .allowsHitTesting(hasAction)
    }
}

private extension View {
    private var opaqueCapsuleFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    @ViewBuilder
    func biometricCapsuleSurface(tint: Color?, interactive: Bool, opaque: Bool) -> some View {
        if opaque {
            background(opaqueCapsuleFill, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        } else {
            glassEffectCompat(tint: tint, interactive: interactive, in: Capsule())
        }
    }
}
