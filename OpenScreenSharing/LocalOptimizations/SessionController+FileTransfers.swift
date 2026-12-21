import Foundation

extension SessionController {
    static let commonRemoteFolders = ["~/Desktop", "~/Downloads", "~/Documents"]

    var isHeadlessFileTransfer: Bool {
        local.isHeadlessFileTransfer
    }

    var isShowingFileTransfers: Bool {
        get { local.isShowingFileTransfers }
        set {
            local.isShowingFileTransfers = newValue
            if !newValue {
                local.fileTransferAlert = nil
            }
        }
    }

    func presentFileTransferAlert(_ state: AlertState) {
        if local.isShowingFileTransfers {
            local.fileTransferAlert = state
        } else {
            alert = state
        }
    }

    var fileTransfers: [FileTransferItem] {
        local.fileTransfers
    }

    var activeFileTransferCount: Int {
        local.fileTransfers.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
    }

    var remoteUploadFolder: String {
        AppSettings.shared.remoteUploadFolder(for: computerID)
    }

    func setRemoteUploadFolder(_ folder: String) {
        AppSettings.shared.setRemoteUploadFolder(folder, for: computerID)
    }

    var smbBrowseURL: URL? {
        var host = activeAddress.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count > 2 {
            host = String(host.dropFirst().dropLast())
        }
        if let zoneIndex = host.firstIndex(of: "%") {
            host = String(host[..<zoneIndex])
        }
        guard !host.isEmpty else { return nil }
        let routeUser = route.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedUser = computerID.flatMap { store.stored($0)?.username.trimmingCharacters(in: .whitespacesAndNewlines) }
        let user = (routeUser?.isEmpty == false ? routeUser : nil) ?? (storedUser?.isEmpty == false ? storedUser : nil)
        if host.contains(":") {
            let encodedUser = user?.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed)
            let authority = encodedUser.map { "\($0)@[\(host)]" } ?? "[\(host)]"
            return URL(string: "smb://\(authority)")
        }
        var components = URLComponents()
        components.scheme = "smb"
        components.host = host
        if let user {
            components.user = user
        }
        return components.url
    }

    func uploadFiles(_ urls: [URL], to remoteFolder: String? = nil) {
        guard !urls.isEmpty else { return }
        guard canTransferFiles else {
            presentFileTransferAlert(AlertState(title: String(localized: "File Transfer Failed"), message: String(localized: "Not connected.")))
            return
        }
        let destination = AppSettings.normalizeRemoteFolder(remoteFolder ?? self.remoteUploadFolder)
        for url in urls {
            uploadFile(url, to: destination, temporary: false)
        }
    }

    func uploadFilesFromPicker(_ result: Result<[URL], any Error>) {
        switch result {
        case .success(let urls):
            uploadFiles(urls, to: remoteUploadFolder)
        case .failure(let error):
            if error is CancellationError { return }
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError { return }
            presentFileTransferAlert(AlertState(String(localized: "File Transfer Failed"), error: error))
        }
    }

    @discardableResult
    func downloadRemoteFileFromPath(_ remotePath: String) -> Bool {
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastComponent = (trimmed as NSString).lastPathComponent
        guard !trimmed.isEmpty,
              trimmed != "/",
              trimmed != ".",
              trimmed != "..",
              trimmed != "~",
              trimmed != "~/",
              !trimmed.hasSuffix("/"),
              !lastComponent.isEmpty,
              lastComponent != ".",
              lastComponent != "..",
              lastComponent != "~"
        else {
            return false
        }
        guard canTransferFiles else {
            presentFileTransferAlert(AlertState(title: String(localized: "File Transfer Failed"), message: String(localized: "Not connected.")))
            return false
        }
        let folder = AppDirectory.caches
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            presentFileTransferAlert(AlertState(String(localized: "File Transfer Failed"), item: (trimmed as NSString).lastPathComponent, error: error))
            return false
        }
        let progress = Progress()
        let beforeCount = fileTransfers.count
        downloadFile(trimmed, into: folder, progress: progress) { result in
            if case .failure = result {
                Self.removeDownloadCacheFolder(at: folder)
            }
        }
        if fileTransfers.count == beforeCount {
            Self.removeDownloadCacheFolder(at: folder)
            return false
        }
        return true
    }
}
