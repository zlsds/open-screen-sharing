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
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss screenshot notification")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.22), radius: 14, x: 0, y: 6)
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

#if os(iOS)
private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
