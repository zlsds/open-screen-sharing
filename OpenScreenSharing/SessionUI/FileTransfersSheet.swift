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
    @State private var destinationFolder = ""
    @State private var copiedSMBFeedback = false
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
            let effectiveDestination = controller.remoteUploadFolder
            let canTransfer = controller.canTransferFiles

            NavigationStackCompat {
                SheetForm(controller.isHeadlessFileTransfer ? Text(verbatim: controller.title) : Text("File Transfers")) {
                    if controller.isHeadlessFileTransfer {
                        headlessConnectionSection
                    }

                    Section {
                        HStack(spacing: 8) {
                            Text("Destination")
                                .foregroundStyle(.secondary)
                            TextField("~/Desktop", text: $destinationFolder)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                                .multilineTextAlignment(.trailing)
                                .submitLabel(.done)
                                .onSubmit(commitDestinationFolder)
                            Menu {
                                ForEach(SessionController.commonRemoteFolders, id: \.self) { folder in
                                    Button(folder) {
                                        destinationFolder = folder
                                        controller.setRemoteUploadFolder(folder)
                                    }
                                }
                            } label: {
                                Image(systemName: "folder.badge.gearshape")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Choose Preset Folder")
                        }

                        Button {
                            commitDestinationFolder()
                            isImportingFiles = true
                        } label: {
                            Label("Upload from Device, iCloud, or SMB…", systemImage: "arrow.up.doc")
                        }
                        .disabled(!canTransfer)
                    } header: {
                        Text("Upload")
                    } footer: {
                        Text("Files are uploaded to \(effectiveDestination) on the remote Mac. On iOS and iPadOS, you can pick from Local storage, iCloud Drive, or any SMB share mounted in Files.")
                    }

                    if let smbURL = controller.smbBrowseURL {
                        Section {
                            #if os(macOS)
                            Button {
                                NSWorkspace.shared.open(smbURL)
                            } label: {
                                Label("Open Remote Files in Finder (SMB)…", systemImage: "externaldrive.connected.to.line.below")
                            }
                            #else
                            Button {
                                copySMBAddress(smbURL.absoluteString)
                                if let filesURL = URL(string: "shareddocuments://") {
                                    UIApplication.shared.open(filesURL)
                                }
                            } label: {
                                Label("Browse via Files App (SMB)…", systemImage: "folder.badge.person.crop")
                            }
                            #endif
                            Button {
                                copySMBAddress(smbURL.absoluteString)
                            } label: {
                                HStack {
                                    Label(copiedSMBFeedback ? "Copied SMB Address" : "Copy SMB Address", systemImage: copiedSMBFeedback ? "checkmark" : "doc.on.doc")
                                    Spacer()
                                    Text(verbatim: smbURL.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        } header: {
                            Text("Remote Files (SMB)")
                        } footer: {
                            #if os(macOS)
                            Text("Opens \(smbURL.absoluteString) directly in Finder without starting a screen sharing video stream.")
                            #else
                            Text("Copies the SMB address and opens the Files app. Use Connect to Server in Files to browse remote folders, then select files from there for upload or direct copying.")
                            #endif
                        }
                    }

                    Section {
                        DisclosureGroup("Download from Remote Path", isExpanded: $isDownloadExpanded) {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(SessionController.commonRemoteFolders, id: \.self) { folder in
                                        Button("\(folder)/") {
                                            remotePath = "\(folder)/"
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            TextField("\(effectiveDestination)/file.pdf", text: $remotePath)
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
                            .disabled(!canTransfer || trimmedRemotePath.isEmpty)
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
                                Text(controller.isHeadlessFileTransfer
                                    ? "Upload files to \(effectiveDestination) or download by path without streaming the remote screen."
                                    : "Uploaded files are saved to \(effectiveDestination) on the remote Mac. You can also drag and drop files directly onto the session.")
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
                .frame(minWidth: 440, idealWidth: 480, minHeight: 380, idealHeight: 520)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", role: .confirmCompat) {
                            commitDestinationFolder()
                            dismiss()
                        }
                    }
                }
                #if os(iOS)
                .sheet(item: $sharedFile) { item in
                    FileTransferShareSheet(url: item.url)
                }
                #endif
                .modifier(HeadlessTransferLifecycle(controller: controller))
                .onAppear {
                    destinationFolder = controller.remoteUploadFolder
                }
                .onDisappear {
                    commitDestinationFolder()
                }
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

    @ViewBuilder
    private var headlessConnectionSection: some View {
        Section {
            HStack(spacing: 10) {
                switch controller.phase {
                case .connected:
                    Image(systemName: controller.canTransferFiles ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(controller.canTransferFiles ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(controller.canTransferFiles ? "Connected for File Transfer" : "Connected (No RFB File Transfer)")
                            .font(.subheadline.weight(.medium))
                        Text(controller.canTransferFiles
                            ? "Screen stream is off; file channel is ready."
                            : "This host does not advertise Apple Screen Sharing file transfer. Use SMB below to browse files.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                case .failed(let failure):
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Connection Failed")
                            .font(.subheadline.weight(.medium))
                        Text(failure.message.isEmpty ? failure.presentation(computerName: controller.title, remoteProtocol: controller.route.remoteProtocol).reason ?? "Connection failed." : failure.message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        switch failure.kind {
                        case .certificateChanged(let fingerprint):
                            Button("Trust & Retry") {
                                controller.trustCertificate(fingerprint)
                            }
                            .buttonStyle(.borderedProminent)
                        case .unverifiedServer:
                            Button("Allow & Retry") {
                                controller.allowUnverifiedLogin()
                            }
                            .buttonStyle(.borderedProminent)
                        default:
                            EmptyView()
                        }
                        Button("Retry") {
                            controller.retry()
                        }
                        .buttonStyle(.bordered)
                    }
                    .controlSize(.small)
                case .disconnected:
                    Image(systemName: "bolt.slash.circle")
                        .foregroundStyle(.secondary)
                    Text("Disconnected")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reconnect") {
                        controller.retry()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                case .choosingSession(let prompt):
                    Image(systemName: "person.2.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Choose Session")
                            .font(.subheadline.weight(.medium))
                        if !prompt.consoleUser.isEmpty {
                            Text("\(prompt.consoleUser) is already logged in.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            if prompt.allowsOwnSession {
                                Button("Own Session") {
                                    controller.answerSessionChoice(.ownSession)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            if prompt.allowsShareConsole {
                                Button("Share Console") {
                                    controller.answerSessionChoice(.shareConsole)
                                }
                                .buttonStyle(.bordered)
                            }
                            Button("Cancel", role: .cancel) {
                                controller.answerSessionChoice(.cancel)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                case .idle, .connecting, .authenticating, .waitingForPermission, .preparingCursors, .reconnecting:
                    ProgressView()
                        .controlSize(.small)
                    Text("Connecting to \(controller.title)…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var trimmedRemotePath: String {
        remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commitDestinationFolder() {
        let normalized = AppSettings.normalizeRemoteFolder(destinationFolder)
        destinationFolder = normalized
        if normalized != controller.remoteUploadFolder {
            controller.setRemoteUploadFolder(normalized)
        }
    }

    private func copySMBAddress(_ address: String) {
        #if os(iOS)
        UIPasteboard.general.string = address
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address, forType: .string)
        #endif
        copiedSMBFeedback = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            copiedSMBFeedback = false
        }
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

private struct HeadlessTransferLifecycle: ViewModifier {
    let controller: SessionController

    func body(content: Content) -> some View {
        WithPerceptionTracking {
            if controller.isHeadlessFileTransfer {
                content
                    .alert(Binding(get: { controller.alert }, set: { controller.alert = $0 }))
                    .sheet(
                        item: Binding(
                            get: { controller.credentialPrompt },
                            set: { prompt in
                                if prompt == nil, controller.credentialPrompt != nil {
                                    controller.cancelCredentials()
                                }
                            }
                        )
                    ) { prompt in
                        CredentialsView(prompt: prompt, computerName: controller.title) { credentials, remember in
                            controller.submitCredentials(credentials, remember: remember)
                        } onCancel: {
                            controller.cancelCredentials()
                        }
                    }
                    .onAppear {
                        if controller.phase == .idle {
                            controller.start()
                        }
                    }
            } else {
                content
            }
        }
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
