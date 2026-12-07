import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

final class ClipboardAccess {
    enum Setting: String, Codable {
        case allow
        case ask
    }

    static let shared = ClipboardAccess()

    #if os(iOS)
    private(set) var setting: Setting? = PreferenceStore.shared.value(Setting.self, for: Key.setting)

    private var reading = false
    private var systemAsked = false
    private var inFlightRead: Task<(content: ClipboardContent, found: Setting?), Never>?
    #endif
    private let store = PreferenceStore.shared

    private enum Key {
        static let setting = "pasteFromOtherApps"
        static let ownChangeCount = "ownClipboardChangeCount"
        static let explained = "explainedPasteFromOtherApps"
    }

    private var explained: Bool { store.value(Bool.self, for: Key.explained) == true }

    nonisolated static var changeCount: Int {
        #if os(iOS)
        UIPasteboard.general.changeCount
        #else
        NSPasteboard.general.changeCount
        #endif
    }

    func noteOwnWrite(changeCount: Int = ClipboardAccess.changeCount) {
        store.set(changeCount, for: Key.ownChangeCount)
    }

    private static let suppressedSyncChangeCount = LockedState<Int?>(initialState: nil)

    static func isSyncSuppressed(for changeCount: Int) -> Bool {
        suppressedSyncChangeCount.withLock { $0 == changeCount }
    }

    func writeSensitiveLocal(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        let count = Self.changeCount
        Self.suppressedSyncChangeCount.withLock { $0 = count }
        noteOwnWrite()
    }

    func write(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        noteOwnWrite()
    }

    nonisolated static func writeClipboard(
        _ content: ClipboardContent,
        shouldCommit: (() -> Bool)? = nil
    ) -> Int? {
        #if os(iOS)
        let items = content.map { item -> [String: Any] in
            var converted: [String: Any] = [:]
            for (type, data) in item {
                if type == UTType.utf8PlainText.identifier, let text = String(data: data, encoding: .utf8) {
                    converted[type] = text
                } else {
                    converted[type] = data
                }
            }
            if !(converted[UTType.utf8PlainText.identifier] is String), let text = Self.extractPlainText(from: item) {
                converted[UTType.utf8PlainText.identifier] = text
            }
            return converted
        }
        guard shouldCommit?() ?? true else { return nil }
        UIPasteboard.general.setItems(items, options: [.localOnly: true])
        return UIPasteboard.general.changeCount
        #else
        let items = content.map { item -> NSPasteboardItem in
            let pasteboardItem = NSPasteboardItem()
            for (type, data) in item {
                pasteboardItem.setData(data, forType: NSPasteboard.PasteboardType(type))
            }
            return pasteboardItem
        }
        guard shouldCommit?() ?? true else { return nil }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(items)
        return NSPasteboard.general.changeCount
        #endif
    }

    func write(_ content: ClipboardContent) {
        if let count = Self.writeClipboard(content) {
            noteOwnWrite(changeCount: count)
        }
    }

    #if os(iOS)
    var allowsReading: Bool { setting == .allow }

    func sceneDidBecomeInactive() {
        if reading {
            systemAsked = true
        }
    }

    func resetAskState() {
        if setting == .ask {
            setting = nil
            store.set(nil as Setting?, for: Key.setting)
        }
    }

    func readDirect() -> ClipboardContent {
        Self.readClipboard().content
    }

    func read() async -> (content: ClipboardContent, explanation: AlertState?) {
        let (content, found) = await readAndRecord()
        guard found == .ask, !explained else { return (content, nil) }
        store.set(true, for: Key.explained)
        return (content, explanation)
    }

    func check() async -> AlertState? {
        let pasteboard = UIPasteboard.general
        guard pasteboard.numberOfItems > 0, pasteboard.changeCount != store.value(Int.self, for: Key.ownChangeCount),
            setting != .ask || !explained
        else { return nil }
        return await read().explanation
    }

    private func readAndRecord() async -> (content: ClipboardContent, found: Setting?) {
        if let inFlightRead {
            return await inFlightRead.value
        }
        let task = Task<(content: ClipboardContent, found: Setting?), Never> {
            let own = UIPasteboard.general.changeCount == store.value(Int.self, for: Key.ownChangeCount)
            reading = true
            systemAsked = false
            let (content, readable) = await Task.detached { Self.readClipboard() }.value
            reading = false
            var found: Setting?
            if systemAsked {
                found = .ask
                record(.ask)
            } else if readable, !own {
                found = .allow
                record(.allow)
            }
            return (content, found)
        }
        inFlightRead = task
        let result = await task.value
        inFlightRead = nil
        return result
    }

    private func record(_ setting: Setting) {
        guard setting != self.setting else { return }
        self.setting = setting
        store.set(setting, for: Key.setting)
    }
    #else
    private var setting: Setting {
        guard #available(macOS 15.4, *) else { return .allow }
        switch NSPasteboard.general.accessBehavior {
        case .alwaysAllow:
            return .allow
        case .default:
            if #available(macOS 26, *) {
                return .ask
            }
            return .allow
        default:
            return .ask
        }
    }

    var allowsReading: Bool { setting == .allow }

    func readDirect() -> ClipboardContent {
        Self.readClipboard().content
    }

    func read() async -> (content: ClipboardContent, explanation: AlertState?) {
        let content = await Task.detached { Self.readClipboard().content }.value
        return (content, await check())
    }

    func check() async -> AlertState? {
        guard setting == .ask, !explained else { return nil }
        store.set(true, for: Key.explained)
        return explanation
    }
    #endif

    private var explanation: AlertState {
        #if os(iOS)
        AlertState(
            title: String(localized: "Clipboard Sync Off by Default"),
            message: String(
                localized: "The system asks for confirmation every time this app reads it. To turn it on, set Paste from Other Apps to Allow in Settings."),
            actions: [
                AlertState.Action(label: String(localized: "Open Settings"), role: nil) {
                    self.resetAskState()
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                },
                AlertState.Action(label: String(localized: "OK"), role: .cancel) {},
            ]
        )
        #else
        AlertState(
            title: String(localized: "Clipboard Sync Off by Default"),
            message: String(
                localized:
                    "The system asks for confirmation every time this app reads it. To turn it on, turn on Screen Sharing in Privacy & Security > Paste from Other Apps in System Settings."
            ),
            actions: [
                AlertState.Action(label: String(localized: "Open System Settings"), role: nil) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard") {
                        NSWorkspace.shared.open(url)
                    }
                },
                AlertState.Action(label: String(localized: "OK"), role: .cancel) {},
            ]
        )
        #endif
    }

    #if os(iOS)
    nonisolated enum RawClipboardValue: @unchecked Sendable {
        case data(Data)
        case text(String)
        case url(URL)
        case image(UIImage)
    }

    nonisolated struct DirectSnapshot: Sendable {
        let items: [[String: RawClipboardValue]]
    }

    func captureDirectSnapshot() -> DirectSnapshot {
        let pasteboard = UIPasteboard.general
        guard pasteboard.numberOfItems > 0 else { return DirectSnapshot(items: []) }
        let rawItems = pasteboard.items
        let items: [[String: RawClipboardValue]] = rawItems.map { item in
            let hasCompressedImage = item[UTType.png.identifier] != nil || item[UTType.jpeg.identifier] != nil
            var captured: [String: RawClipboardValue] = [:]
            captured.reserveCapacity(item.count)
            for (type, value) in item {
                guard !type.hasPrefix("dyn.") else { continue }
                if type == UTType.tiff.identifier, hasCompressedImage { continue }
                switch value {
                case let data as Data: captured[type] = .data(data)
                case let text as String: captured[type] = .text(text)
                case let url as URL: captured[type] = .url(url)
                case let image as UIImage: captured[type] = .image(image)
                default: break
                }
            }
            return captured
        }
        return DirectSnapshot(items: items)
    }

    nonisolated static func encodeSnapshot(_ snapshot: DirectSnapshot) -> ClipboardContent {
        snapshot.items.compactMap { item in
            let hasCompressedImage = item[UTType.png.identifier] != nil || item[UTType.jpeg.identifier] != nil
            var flavors: [String: Data] = [:]
            for (type, value) in item {
                guard !type.hasPrefix("dyn.") else { continue }
                if type == UTType.tiff.identifier, hasCompressedImage { continue }
                switch value {
                case .data(let data): flavors[type] = data
                case .text(let text): flavors[type] = Data(text.utf8)
                case .url(let url): flavors[type] = Data(url.absoluteString.utf8)
                case .image(let image):
                    if type == UTType.jpeg.identifier {
                        if let jpeg = image.jpegData(compressionQuality: 0.9) {
                            flavors[UTType.jpeg.identifier] = jpeg
                        }
                    } else if flavors[UTType.png.identifier] == nil, let png = image.pngData() {
                        if png.count <= maxFlavorBytes {
                            flavors[UTType.png.identifier] = png
                        } else if flavors[UTType.jpeg.identifier] == nil,
                            let jpeg = image.jpegData(compressionQuality: 0.85), jpeg.count <= maxFlavorBytes
                        {
                            flavors[UTType.jpeg.identifier] = jpeg
                        }
                    }
                }
            }
            if flavors[UTType.utf8PlainText.identifier] == nil {
                if case .text(let text) = item[UTType.plainText.identifier] {
                    flavors[UTType.utf8PlainText.identifier] = Data(text.utf8)
                } else if case .text(let text) = item[UTType.text.identifier] {
                    flavors[UTType.utf8PlainText.identifier] = Data(text.utf8)
                } else if let text = extractPlainText(from: flavors) {
                    flavors[UTType.utf8PlainText.identifier] = Data(text.utf8)
                }
            }
            return boundedFlavors(flavors)
        }
    }
    #else
    nonisolated struct DirectSnapshot: Sendable {}

    func captureDirectSnapshot() -> DirectSnapshot {
        DirectSnapshot()
    }

    nonisolated static func encodeSnapshot(_ snapshot: DirectSnapshot) -> ClipboardContent {
        readClipboard().content
    }
    #endif

    nonisolated static let maxAutoSyncNonTextBytes = 1_048_576
    private nonisolated static let maxNonTextFlavorBytesWhenTextPresent = 2 * 1024 * 1024
    private nonisolated static let maxFlavorBytes = 10 * 1024 * 1024
    private nonisolated static let maxItemBytes = 16 * 1024 * 1024
    private nonisolated static let textFlavorIdentifiers: Set<String> = [
        UTType.utf8PlainText.identifier,
        UTType.plainText.identifier,
        UTType.text.identifier,
        UTType.utf16PlainText.identifier,
        UTType.utf16ExternalPlainText.identifier,
        UTType.url.identifier,
        UTType.html.identifier,
        UTType.rtf.identifier,
    ]
    private nonisolated static let redundantPlainTextFlavorIdentifiers: Set<String> = [
        UTType.plainText.identifier,
        UTType.text.identifier,
        UTType.utf16PlainText.identifier,
        UTType.utf16ExternalPlainText.identifier,
        "NSStringPboardType",
    ]
    private nonisolated static let ignoredWrapperFlavorIdentifiers: Set<String> = [
        "com.apple.uikit.image",
    ]

    nonisolated static func nonTextFlavorBytes(in content: ClipboardContent) -> Int {
        var bytes = 0
        for item in content {
            for (type, data) in item where !textFlavorIdentifiers.contains(type) {
                bytes += data.count
            }
        }
        return bytes
    }

    nonisolated static func normalizedFingerprint(_ content: ClipboardContent) -> Data {
        var hasher = SHA256()
        var normalizedItems: [[String: Data]] = []
        normalizedItems.reserveCapacity(content.count)
        for item in content {
            let hasCompressedImage = item[UTType.png.identifier] != nil || item[UTType.jpeg.identifier] != nil
            var flavors: [String: Data] = [:]
            flavors.reserveCapacity(item.count)
            for (type, data) in item {
                guard !type.hasPrefix("dyn."), !ignoredWrapperFlavorIdentifiers.contains(type) else { continue }
                if type == UTType.tiff.identifier, hasCompressedImage { continue }
                flavors[type] = data
            }
            if flavors[UTType.utf8PlainText.identifier] == nil, let text = extractPlainText(from: flavors) {
                flavors[UTType.utf8PlainText.identifier] = Data(text.utf8)
            }
            if flavors[UTType.utf8PlainText.identifier] != nil {
                for redundant in redundantPlainTextFlavorIdentifiers {
                    flavors.removeValue(forKey: redundant)
                }
            }
            if let bounded = boundedFlavors(flavors) {
                normalizedItems.append(bounded)
            }
        }
        func feedInt(_ value: Int) {
            var v = UInt64(value).bigEndian
            withUnsafeBytes(of: &v) { hasher.update(bufferPointer: $0) }
        }
        feedInt(normalizedItems.count)
        for item in normalizedItems {
            let sortedKeys = item.keys.sorted()
            feedInt(sortedKeys.count)
            for key in sortedKeys {
                let keyBytes = Data(key.utf8)
                feedInt(keyBytes.count)
                hasher.update(data: keyBytes)
                if let data = item[key] {
                    feedInt(data.count)
                    hasher.update(data: data)
                }
            }
        }
        return Data(hasher.finalize())
    }

    private nonisolated static func decodeUTF16(_ data: Data, requireBOM: Bool = false) -> String? {
        guard !data.isEmpty else { return nil }
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(after: data.startIndex)]
            if b0 == 0xFE && b1 == 0xFF {
                return String(data: data.dropFirst(2), encoding: .utf16BigEndian)
            }
            if b0 == 0xFF && b1 == 0xFE {
                return String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
            }
        }
        guard !requireBOM else { return nil }
        return String(data: data, encoding: .utf16LittleEndian) ?? String(data: data, encoding: .utf16)
    }

    private nonisolated static func extractPlainText(from item: [String: Data]) -> String? {
        if let data = item[UTType.utf8PlainText.identifier], let text = String(data: data, encoding: .utf8) {
            return text
        }
        if let data = item[UTType.utf16PlainText.identifier], let text = decodeUTF16(data) {
            return text
        }
        if let data = item[UTType.utf16ExternalPlainText.identifier], let text = decodeUTF16(data) {
            return text
        }
        if let data = item[UTType.plainText.identifier],
            let text = String(data: data, encoding: .utf8) ?? decodeUTF16(data, requireBOM: true) ?? String(data: data, encoding: .macOSRoman)
        {
            return text
        }
        if let data = item["NSStringPboardType"],
            let text = String(data: data, encoding: .utf8) ?? decodeUTF16(data, requireBOM: true) ?? String(data: data, encoding: .macOSRoman)
        {
            return text
        }
        if let data = item[UTType.text.identifier],
            let text = String(data: data, encoding: .utf8) ?? decodeUTF16(data, requireBOM: true) ?? String(data: data, encoding: .macOSRoman)
        {
            return text
        }
        return nil
    }

    private nonisolated static func boundedFlavors(_ flavors: [String: Data]) -> [String: Data]? {
        let hasPlainText = flavors[UTType.utf8PlainText.identifier] != nil
        var bounded: [String: Data] = [:]
        var totalBytes = 0
        let sortedKeys = flavors.keys.sorted { lhs, rhs in
            let lhsText = textFlavorIdentifiers.contains(lhs)
            let rhsText = textFlavorIdentifiers.contains(rhs)
            if lhsText != rhsText { return lhsText }
            return (flavors[lhs]?.count ?? 0) < (flavors[rhs]?.count ?? 0)
        }
        for key in sortedKeys {
            guard let data = flavors[key] else { continue }
            let isText = textFlavorIdentifiers.contains(key)
            let limit = (hasPlainText && !isText) ? maxNonTextFlavorBytesWhenTextPresent : maxFlavorBytes
            guard data.count <= limit, totalBytes + data.count <= maxItemBytes else { continue }
            bounded[key] = data
            totalBytes += data.count
        }
        return bounded.isEmpty ? nil : bounded
    }

    nonisolated static func readClipboard() -> (content: ClipboardContent, readable: Bool) {
        #if os(iOS)
        let items = UIPasteboard.general.items
        let content: ClipboardContent = items.compactMap { item in
            let hasCompressedImage = item[UTType.png.identifier] != nil || item[UTType.jpeg.identifier] != nil
            var flavors: [String: Data] = [:]
            for (type, value) in item {
                guard !type.hasPrefix("dyn.") else { continue }
                if type == UTType.tiff.identifier, hasCompressedImage { continue }
                switch value {
                case let data as Data: flavors[type] = data
                case let text as String: flavors[type] = Data(text.utf8)
                case let url as URL: flavors[type] = Data(url.absoluteString.utf8)
                case let image as UIImage:
                    if type == UTType.jpeg.identifier {
                        if let jpeg = image.jpegData(compressionQuality: 0.9) {
                            flavors[UTType.jpeg.identifier] = jpeg
                        }
                    } else if flavors[UTType.png.identifier] == nil, let png = image.pngData() {
                        if png.count <= maxFlavorBytes {
                            flavors[UTType.png.identifier] = png
                        } else if flavors[UTType.jpeg.identifier] == nil,
                            let jpeg = image.jpegData(compressionQuality: 0.85), jpeg.count <= maxFlavorBytes
                        {
                            flavors[UTType.jpeg.identifier] = jpeg
                        }
                    }
                default: break
                }
            }
            if flavors[UTType.utf8PlainText.identifier] == nil {
                if let text = item[UTType.plainText.identifier] as? String ?? item[UTType.text.identifier] as? String {
                    flavors[UTType.utf8PlainText.identifier] = Data(text.utf8)
                } else if let text = extractPlainText(from: flavors) {
                    flavors[UTType.utf8PlainText.identifier] = Data(text.utf8)
                }
            }
            return boundedFlavors(flavors)
        }
        return (content, items.contains { !$0.isEmpty })
        #else
        let items = NSPasteboard.general.pasteboardItems ?? []
        let content: ClipboardContent = items.compactMap { item in
            let types = item.types
            let hasCompressedImage = types.contains {
                $0.rawValue == UTType.png.identifier || $0.rawValue == UTType.jpeg.identifier
            }
            var flavors: [String: Data] = [:]
            for type in types where !type.rawValue.hasPrefix("dyn.") {
                if type.rawValue == UTType.tiff.identifier, hasCompressedImage { continue }
                if let data = item.data(forType: type) {
                    flavors[type.rawValue] = data
                }
            }
            if flavors[UTType.utf8PlainText.identifier] == nil, let text = extractPlainText(from: flavors) {
                flavors[UTType.utf8PlainText.identifier] = Data(text.utf8)
            }
            return boundedFlavors(flavors)
        }
        return (content, !content.isEmpty)
        #endif
    }
}
