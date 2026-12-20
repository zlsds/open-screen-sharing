import Perception
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct FileTransfersSheet: View {
    let controller: SessionController

    @Environment(\.dismiss) private var dismiss
    @State private var isImportingFiles = false
    @State private var isDownloadExpanded = false
    @State private var remotePath = ""
    #if os(iOS)
    @State private var sharedFile: SharedDownloadFile?
    #endif

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        return formatter
    }()

    var body: some View {
        WithPerceptionTracking {
            let activeTransfers = controller.fileTransfers.filter(\.isActive)
            let finishedTransfers = controller.fileTransfers.filter { !$0.isActive }.reversed()
            let hasTransfers = !controller.fileTransfers.isEmpty

            NavigationStackCompat {
                SheetForm(Text("File Transfers")) {
                    Section {
                        Button {
                            isImportingFiles = true
                        } label: {
                            Label("Upload Files to Desktop…", systemImage: "arrow.up.doc")
                        }
                        .disabled(!controller.canTransferFiles)
                    } footer: {
                        Text("Selected files are uploaded to ~/Desktop on the remote Mac.")
                    }

                    Section {
                        DisclosureGroup("Download from Remote Path", isExpanded: $isDownloadExpanded) {
                            TextField("~/Desktop/file.pdf", text: $remotePath)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                                .submitLabel(.go)
                                .onSubmit(startDownload)
                            Button {
                                startDownload()
                            } label: {
                                Label("Download", systemImage: "arrow.down.doc")
                            }
                            .disabled(!controller.canTransferFiles || trimmedRemotePath.isEmpty)
                        }
                    }

                    if !activeTransfers.isEmpty {
                        Section("Active") {
                            ForEach(activeTransfers) { transfer in
                                activeRow(transfer)
                            }
                        }
                    }

                    if !finishedTransfers.isEmpty {
                        Section {
                            ForEach(Array(finishedTransfers)) { transfer in
                                finishedRow(transfer)
                            }
                        } header: {
                            HStack {
                                Text("Finished")
                                Spacer()
                                Button("Clear Finished") {
                                    controller.clearFinishedFileTransfers()
                                }
                                .font(.caption)
                                .textCase(nil)
                            }
                        }
                    }

                    if !hasTransfers {
                        Section {
                            VStack(spacing: 8) {
                                Image(systemName: "arrow.up.arrow.down.circle")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                                Text("No File Transfers")
                                    .font(.headline)
                                Text("Uploaded files are saved to ~/Desktop on the remote Mac. You can also drag and drop files directly onto the session.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 20)
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 420, idealWidth: 460, minHeight: 340, idealHeight: 460)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", role: .confirmCompat) {
                            dismiss()
                        }
                    }
                }
                #if os(iOS)
                .sheet(item: $sharedFile) { item in
                    FileTransferShareSheet(url: item.url)
                }
                #endif
            }
            .background {
                Color.clear
                    .fileImporter(
                        isPresented: $isImportingFiles,
                        allowedContentTypes: [.item],
                        allowsMultipleSelection: true
                    ) { result in
                        controller.uploadFilesFromPicker(result)
                    }
            }
            .alert(
                Binding(
                    get: { controller.local.fileTransferAlert },
                    set: { controller.local.fileTransferAlert = $0 }
                )
            )
        }
    }

    private var trimmedRemotePath: String {
        remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func startDownload() {
        let path = trimmedRemotePath
        guard controller.canTransferFiles, !path.isEmpty else { return }
        if controller.downloadRemoteFileFromPath(path) {
            remotePath = ""
        }
    }

    @ViewBuilder
    private func activeRow(_ transfer: FileTransferItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                directionIcon(transfer.direction)
                Text(transfer.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button(transfer.isCancelling ? "Cancelling…" : "Cancel") {
                    controller.cancelFileTransfer(uid: transfer.uid)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(transfer.isCancelling ? Color.secondary : Color.red)
                .font(.caption)
                .disabled(transfer.isCancelling)
            }

            if transfer.total > 0 {
                ProgressView(
                    value: min(max(0, Double(transfer.transferred)), Double(transfer.total)),
                    total: Double(transfer.total)
                )
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            Text(progressLabel(for: transfer))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func finishedRow(_ transfer: FileTransferItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            directionIcon(transfer.direction)
            VStack(alignment: .leading, spacing: 2) {
                Text(transfer.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                statusLabel(for: transfer)
            }
            Spacer()
            if transfer.direction == .download,
               transfer.state == .finished,
               let localURL = transfer.localURL,
               FileManager.default.fileExists(atPath: localURL.path) {
                shareOrRevealButton(for: localURL)
            }
        }
        .padding(.vertical, 2)
    }

    private func directionIcon(_ direction: FileTransfer.Direction) -> some View {
        Image(systemName: direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
            .foregroundStyle(direction == .upload ? Color.accentColor : Color.green)
            .font(.title3)
    }

    private func progressLabel(for transfer: FileTransferItem) -> String {
        if transfer.isCancelling {
            return String(localized: "Cancelling…")
        }
        let transferred = Self.byteFormatter.string(fromByteCount: max(0, transfer.transferred))
        if transfer.total > 0 {
            let total = Self.byteFormatter.string(fromByteCount: transfer.total)
            return "\(transferred) / \(total)"
        }
        return transfer.transferred > 0 ? transferred : String(localized: "Preparing…")
    }

    @ViewBuilder
    private func statusLabel(for transfer: FileTransferItem) -> some View {
        switch transfer.state {
        case .running:
            Text("In Progress")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .finished:
            if transfer.total > 0 {
                Text("Completed · \(Self.byteFormatter.string(fromByteCount: transfer.total))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Completed")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        case .cancelled:
            Text("Cancelled")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let error):
            Text(error.message.isEmpty ? String(localized: "Failed") : error.message)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private func shareOrRevealButton(for url: URL) -> some View {
        #if os(macOS)
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
        .buttonStyle(.borderless)
        .font(.caption)
        #else
        if #available(iOS 16.0, *) {
            ShareLink(item: url) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderless)
            .font(.caption)
        } else {
            Button {
                sharedFile = SharedDownloadFile(url: url)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        #endif
    }
}

#if os(iOS)
private struct SharedDownloadFile: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct FileTransferShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
