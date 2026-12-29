import Perception
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct ScreenshotToastView: View {
    let controller: SessionController
    @State private var shareItem: CapturedScreenshot?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        WithPerceptionTracking {
            let screenshot = ScreenshotToastCenter.shared.screenshot(for: controller)
            ZStack {
                if let screenshot {
                    toastCard(for: screenshot)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.32, dampingFraction: 0.85), value: screenshot?.id)
            #if os(iOS)
            .sheet(item: $shareItem, onDismiss: {
                ScreenshotToastCenter.shared.resumeAutoDismiss(for: controller)
            }) { item in
                if let fileURL = item.fileURL {
                    ActivityShareSheet(items: [fileURL])
                }
            }
            #endif
        }
    }

    @ViewBuilder
    private func toastCard(for screenshot: CapturedScreenshot) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        HStack(spacing: 12) {
            thumbnail(for: screenshot)

            VStack(alignment: .leading, spacing: 2) {
                Text(statusTitle(for: screenshot))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(
                    screenshot.copiedToClipboard || screenshot.fileURL != nil
                        ? "\(screenshot.pixelWidth) × \(screenshot.pixelHeight)"
                        : "Could not save or copy"
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Spacer(minLength: 4)

            if let fileURL = screenshot.fileURL {
                actionButton(for: screenshot, fileURL: fileURL)
            }

            Button {
                ScreenshotToastCenter.shared.dismiss(for: controller)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss screenshot notification")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 8)
        .screenshotToastSurface(
            in: shape,
            tint: colorScheme == .dark ? .black.opacity(0.32) : nil,
            opaque: reduceTransparency
        )
        .frame(maxWidth: 380)
    }

    private func statusTitle(for screenshot: CapturedScreenshot) -> String {
        if screenshot.copiedToClipboard {
            return "Screenshot Copied"
        }
        if screenshot.fileURL != nil {
            return "Screenshot Saved"
        }
        return "Screenshot Failed"
    }

    @ViewBuilder
    private func actionButton(for screenshot: CapturedScreenshot, fileURL: URL) -> some View {
        #if os(iOS)
        Button {
            guard shareItem == nil else { return }
            ScreenshotToastCenter.shared.pauseAutoDismiss(for: controller)
            shareItem = screenshot
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
                .font(.caption.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        #else
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            ScreenshotToastCenter.shared.dismiss(for: controller)
        } label: {
            Label("Reveal", systemImage: "folder")
                .font(.caption.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        #endif
    }

    @ViewBuilder
    private func thumbnail(for screenshot: CapturedScreenshot) -> some View {
        Group {
            #if os(iOS)
            Image(uiImage: screenshot.previewImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
            #else
            Image(nsImage: screenshot.previewImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
            #endif
        }
        .frame(width: 56, height: 38)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.5)
        )
    }
}

private extension View {
    private var opaqueToastFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    @ViewBuilder
    func screenshotToastSurface<S: InsettableShape>(in shape: S, tint: Color?, opaque: Bool) -> some View {
        if opaque {
            background(opaqueToastFill, in: shape)
                .overlay {
                    shape
                        .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        } else {
            glassEffectCompat(tint: tint, interactive: true, in: shape)
        }
    }
}

#if os(iOS)
private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
