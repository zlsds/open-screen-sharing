import Foundation
import ImageIO
import Libsharing
import Perception

final class CursorTheme: Identifiable {
    private static let previewCount = 8
    private static let previewRoles = ["default", "pointer", "text", "grab", "not-allowed", "wait", "crosshair", "move", "ew-resize", "zoom-in"]
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let decodeOptions = [
        kCGImageSourceShouldCache: true,
        kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary

    private struct Manifest: Decodable {
        var name: String
        var cursors: [String: [Frame]]
    }

    private struct Frame: Decodable {
        var file: String
        var scale: CGFloat
        var hotspotX: CGFloat
        var hotspotY: CGFloat
    }

    private struct CursorCacheKey: Hashable {
        let cursorKey: UInt16
        let scaleBits: UInt64
    }

    private struct ResolvedCursor {
        let image: CGImage
        let hotspot: CGPoint
        let scale: CGFloat
    }

    let id: String
    let name: String
    let directory: URL
    private let cursors: [String: [Frame]]
    private var images: [String: CGImage] = [:]
    private var croppedImages: [String: CGImage] = [:]
    private var resolvedCursors: [CursorCacheKey: ResolvedCursor?] = [:]
    private var previewsByScale: [CGFloat: [(image: CGImage, scale: CGFloat)]] = [:]

    convenience init(directory: URL) throws {
        try self.init(directory: directory, decoder: JSONDecoder())
    }

    fileprivate init(directory: URL, decoder: JSONDecoder) throws {
        let manifest = try decoder.decode(Manifest.self, from: Data(contentsOf: directory.appendingPathComponent("theme.json")))
        id = directory.lastPathComponent
        name = manifest.name
        self.directory = directory
        cursors = manifest.cursors.mapValues { $0.sorted { $0.scale < $1.scale } }
    }

    func image(for cursor: StandardCursor, scale: CGFloat) -> (image: CGImage, hotspot: CGPoint, scale: CGFloat)? {
        let key = CursorCacheKey(cursorKey: Self.cursorKey(for: cursor), scaleBits: Double(scale).bitPattern)
        if let cached = resolvedCursors[key] {
            return cached.map { ($0.image, $0.hotspot, $0.scale) }
        }
        guard let frames = frames(for: cursor),
            let frame = frames.first(where: { $0.scale >= scale }) ?? frames.last,
            let image = image(named: frame.file)
        else {
            resolvedCursors[key] = .some(nil)
            return nil
        }
        let resolved = ResolvedCursor(
            image: image,
            hotspot: CGPoint(x: frame.hotspotX / frame.scale, y: frame.hotspotY / frame.scale),
            scale: frame.scale
        )
        resolvedCursors[key] = resolved
        return (resolved.image, resolved.hotspot, resolved.scale)
    }

    private static func cursorKey(for cursor: StandardCursor) -> UInt16 {
        switch cursor {
        case .arrow: 0
        case .contextualMenu: 1
        case .pointingHand: 2
        case .openHand: 3
        case .closedHand: 4
        case .dragLink: 5
        case .dragCopy: 6
        case .operationNotAllowed: 7
        case .iBeam: 8
        case .verticalIBeam: 9
        case .crosshair: 10
        case .zoomIn: 11
        case .zoomOut: 12
        case .resize(let directions): 0x0100 | UInt16(directions.rawValue)
        }
    }

    private func frames(for cursor: StandardCursor) -> [Frame]? {
        switch cursor {
        case .arrow:
            return cursors["default"]
        case .contextualMenu:
            return cursors["context-menu"] ?? cursors["default"]
        case .pointingHand:
            return cursors["pointer"] ?? cursors["default"]
        case .openHand:
            return cursors["grab"] ?? cursors["pointer"] ?? cursors["default"]
        case .closedHand:
            return cursors["grabbing"] ?? cursors["grab"] ?? cursors["pointer"] ?? cursors["default"]
        case .dragLink:
            return cursors["alias"] ?? cursors["default"]
        case .dragCopy:
            return cursors["copy"] ?? cursors["default"]
        case .operationNotAllowed:
            return cursors["not-allowed"] ?? cursors["default"]
        case .iBeam:
            return cursors["text"] ?? cursors["default"]
        case .verticalIBeam:
            return cursors["vertical-text"] ?? cursors["text"] ?? cursors["default"]
        case .crosshair:
            return cursors["crosshair"] ?? cursors["default"]
        case .zoomIn:
            return cursors["zoom-in"] ?? cursors["default"]
        case .zoomOut:
            return cursors["zoom-out"] ?? cursors["default"]
        case .resize(let directions):
            switch directions {
            case [.left, .right]:
                return cursors["ew-resize"] ?? cursors["col-resize"] ?? cursors["default"]
            case [.up, .down]:
                return cursors["ns-resize"] ?? cursors["row-resize"] ?? cursors["default"]
            case [.upLeft, .downRight]:
                return cursors["nwse-resize"] ?? cursors["default"]
            case [.upRight, .downLeft]:
                return cursors["nesw-resize"] ?? cursors["default"]
            case .left:
                return cursors["w-resize"] ?? cursors["ew-resize"] ?? cursors["col-resize"] ?? cursors["default"]
            case .right:
                return cursors["e-resize"] ?? cursors["ew-resize"] ?? cursors["col-resize"] ?? cursors["default"]
            case .up:
                return cursors["n-resize"] ?? cursors["ns-resize"] ?? cursors["row-resize"] ?? cursors["default"]
            case .down:
                return cursors["s-resize"] ?? cursors["ns-resize"] ?? cursors["row-resize"] ?? cursors["default"]
            case .upLeft:
                return cursors["nw-resize"] ?? cursors["nwse-resize"] ?? cursors["default"]
            case .downRight:
                return cursors["se-resize"] ?? cursors["nwse-resize"] ?? cursors["default"]
            case .upRight:
                return cursors["ne-resize"] ?? cursors["nesw-resize"] ?? cursors["default"]
            case .downLeft:
                return cursors["sw-resize"] ?? cursors["nesw-resize"] ?? cursors["default"]
            default:
                return cursors["move"] ?? cursors["all-scroll"] ?? cursors["default"]
            }
        }
    }

    func previewImages(scale: CGFloat) -> [(image: CGImage, scale: CGFloat)] {
        if let cached = previewsByScale[scale] { return cached }
        var images: [(image: CGImage, scale: CGFloat)] = []
        images.reserveCapacity(Self.previewCount)
        for role in Self.previewRoles {
            guard let frames = cursors[role], let frame = frames.first(where: { $0.scale >= scale }) ?? frames.last,
                let cropped = croppedImage(named: frame.file)
            else { continue }
            images.append((cropped, frame.scale))
            if images.count == Self.previewCount { break }
        }
        previewsByScale[scale] = images
        return images
    }

    private func croppedImage(named file: String) -> CGImage? {
        if let cropped = croppedImages[file] { return cropped }
        guard let image = image(named: file) else { return nil }
        let cropped = Self.croppedToContent(image)
        croppedImages[file] = cropped
        return cropped
    }

    private func image(named file: String) -> CGImage? {
        if let image = images[file] { return image }
        guard let source = CGImageSourceCreateWithURL(directory.appendingPathComponent(file) as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, Self.decodeOptions)
        else { return nil }
        images[file] = image
        return image
    }

    private static func croppedToContent(_ image: CGImage) -> CGImage {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return image }
        var pixels = [UInt32](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard
                let context = CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: sRGBColorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return image }
        let bounds: (minX: Int, minY: Int, maxX: Int, maxY: Int)? = pixels.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return nil }
            let alphaMask: UInt32 = 0xff00_0000

            var minY = height
            topScan: for y in 0..<height {
                let row = base + y * width
                for x in 0..<width where (row[x] & alphaMask) != 0 {
                    minY = y
                    break topScan
                }
            }
            guard minY < height else { return nil }

            var maxY = minY
            bottomScan: for y in stride(from: height - 1, through: minY, by: -1) {
                let row = base + y * width
                for x in 0..<width where (row[x] & alphaMask) != 0 {
                    maxY = y
                    break bottomScan
                }
            }

            var minX = width
            var maxX = -1
            for y in minY...maxY {
                let row = base + y * width
                var x = 0
                while x < minX {
                    if (row[x] & alphaMask) != 0 {
                        minX = x
                        break
                    }
                    x += 1
                }
                x = width - 1
                while x > maxX {
                    if (row[x] & alphaMask) != 0 {
                        maxX = x
                        break
                    }
                    x -= 1
                }
                if minX == 0, maxX == width - 1 {
                    break
                }
            }
            guard maxX >= minX else { return nil }
            return (minX, minY, maxX, maxY)
        }
        guard let bounds else { return image }
        let cropWidth = bounds.maxX - bounds.minX + 1
        let cropHeight = bounds.maxY - bounds.minY + 1
        if bounds.minX == 0, bounds.minY == 0, cropWidth == width, cropHeight == height {
            return image
        }
        let content = CGRect(x: bounds.minX, y: bounds.minY, width: cropWidth, height: cropHeight)
        return image.cropping(to: content) ?? image
    }
}

@Perceptible
final class CursorThemeStore {
    static let shared = CursorThemeStore()

    private(set) var themes: [CursorTheme] = []
    private(set) var isImporting = false
    @PerceptionIgnored private var themesByID: [String: CursorTheme] = [:]

    static let directory = Result<URL, any Error> {
        #if os(iOS)
        let parent = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #else
        let parent = AppDirectory.group
        #endif
        let directory = parent.appendingPathComponent("CursorThemes", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    init() {
        reload()
    }

    func theme(id: String) -> CursorTheme? {
        guard !themes.isEmpty else { return nil }
        return themesByID[id]
    }

    func importFile(_ url: URL) async throws {
        let directory = try Self.directory.get()
        isImporting = true
        defer {
            isImporting = false
            reload()
        }
        try await Task.detached(priority: .userInitiated) {
            let staging = directory.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            try url.withPickedFile(options: .forUploading) { source in
                var error: NSError?
                LibsharingImportCursorTheme(source.path, staging.path, &error)
                if let error { throw error }
            }
            for theme in try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
                try FileManager.default.moveItem(at: theme, to: directory.appendingPathComponent(UUID().uuidString, isDirectory: true))
            }
        }.value
    }

    func delete(_ theme: CursorTheme) throws {
        try FileManager.default.removeItem(at: theme.directory)
        reload()
    }

    private func reload() {
        let entries =
            (try? Self.directory.get()).flatMap {
                try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            } ?? []
        let existing = themesByID
        let decoder = JSONDecoder()
        let loaded = entries.compactMap { existing[$0.lastPathComponent] ?? (try? CursorTheme(directory: $0, decoder: decoder)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        var byID: [String: CursorTheme] = [:]
        byID.reserveCapacity(loaded.count)
        for theme in loaded {
            byID[theme.id] = theme
        }
        themesByID = byID
        themes = loaded
        if case .theme(let id) = AppSettings.shared.cursorStyle, theme(id: id) == nil {
            AppSettings.shared.cursorStyle = .system
        }
    }
}
