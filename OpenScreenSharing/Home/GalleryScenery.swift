import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
typealias PlatformWallpaperImage = UIImage
#else
import AppKit
typealias PlatformWallpaperImage = NSImage
#endif

nonisolated enum GalleryWallpaper: String, CaseIterable, Identifiable, Sendable {
    case tahoe
    case sequoiaDusk
    case auroraSilk
    case coastalMist
    case studioMinimal
    case customPhoto

    static let storageKey = "galleryWallpaper"
    static let defaultWallpaper: GalleryWallpaper = .tahoe
    static let presets: [GalleryWallpaper] = [.tahoe, .sequoiaDusk, .auroraSilk, .coastalMist, .studioMinimal]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tahoe: String(localized: "Tahoe Glass", table: "DeviceGallery")
        case .sequoiaDusk: String(localized: "Sequoia Dusk", table: "DeviceGallery")
        case .auroraSilk: String(localized: "Aurora Silk", table: "DeviceGallery")
        case .coastalMist: String(localized: "Coastal Mist", table: "DeviceGallery")
        case .studioMinimal: String(localized: "Studio", table: "DeviceGallery")
        case .customPhoto: String(localized: "Custom Photo", table: "DeviceGallery")
        }
    }

    var systemImage: String {
        switch self {
        case .tahoe: "mountain.2.fill"
        case .sequoiaDusk: "sun.horizon.fill"
        case .auroraSilk: "sparkles"
        case .coastalMist: "water.waves"
        case .studioMinimal: "circle.lefthalf.filled"
        case .customPhoto: "photo.fill"
        }
    }
}

@Observable
@MainActor
final class GalleryWallpaperStore {
    nonisolated enum WallpaperError: LocalizedError {
        case invalidImage
        case encodeFailed

        var errorDescription: String? {
            switch self {
            case .invalidImage: String(localized: "The selected file isn’t a supported image.")
            case .encodeFailed: String(localized: "The wallpaper image couldn’t be saved.")
            }
        }
    }

    static let shared = GalleryWallpaperStore()

    nonisolated static var customPhotoURL: URL {
        AppDirectory.support.appendingPathComponent("gallery-wallpaper.jpg")
    }

    private(set) var customImage: PlatformWallpaperImage?

    var hasCustomPhoto: Bool {
        customImage != nil
    }

    private init() {
        reloadCustomPhoto()
    }

    func reloadCustomPhoto() {
        let url = Self.customPhotoURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            customImage = nil
            return
        }
        customImage = Self.loadPlatformImage(from: url)
    }

    func saveCustomPhoto(from data: Data) async throws {
        let destinationURL = Self.customPhotoURL
        let encoded = try await Task.detached(priority: .userInitiated) {
            let jpeg = try Self.prepareJPEGData(from: data, maxPixelSize: 2200, quality: 0.85)
            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try jpeg.write(to: destinationURL, options: .atomic)
            return jpeg
        }.value
        guard let image = Self.makePlatformImage(from: encoded) else {
            throw WallpaperError.invalidImage
        }
        customImage = image
    }

    func clearCustomPhoto() throws {
        let url = Self.customPhotoURL
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        customImage = nil
    }

    private static func loadPlatformImage(from url: URL) -> PlatformWallpaperImage? {
        #if os(iOS)
        UIImage(contentsOfFile: url.path)
        #else
        NSImage(contentsOf: url)
        #endif
    }

    private static func makePlatformImage(from data: Data) -> PlatformWallpaperImage? {
        #if os(iOS)
        UIImage(data: data)
        #else
        NSImage(data: data)
        #endif
    }

    nonisolated private static func prepareJPEGData(from data: Data, maxPixelSize: Int, quality: CGFloat) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw WallpaperError.invalidImage
        }
        var targetMaxPixelSize = maxPixelSize
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int
        {
            let longest = max(width, height)
            if longest > 0 {
                targetMaxPixelSize = min(maxPixelSize, longest)
            }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMaxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw WallpaperError.invalidImage
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw WallpaperError.encodeFailed
        }
        let destinationOptions: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, cgImage, destinationOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw WallpaperError.encodeFailed
        }
        return output as Data
    }
}

struct GalleryScenery: View {
    var wallpaperOverride: GalleryWallpaper? = nil
    var showsLuminanceGuard: Bool = true

    @AppStorage(GalleryWallpaper.storageKey) private var storedRawValue = GalleryWallpaper.defaultWallpaper.rawValue
    @Environment(\.colorScheme) private var colorScheme
    private let wallpaperStore = GalleryWallpaperStore.shared

    private var activeWallpaper: GalleryWallpaper {
        let resolved = wallpaperOverride ?? GalleryWallpaper(rawValue: storedRawValue) ?? .defaultWallpaper
        if resolved == .customPhoto, !wallpaperStore.hasCustomPhoto {
            return .tahoe
        }
        return resolved
    }

    var body: some View {
        ZStack {
            switch activeWallpaper {
            case .tahoe:
                tahoeLayer
            case .sequoiaDusk:
                sequoiaDuskLayer
            case .auroraSilk:
                auroraSilkLayer
            case .coastalMist:
                coastalMistLayer
            case .studioMinimal:
                studioMinimalLayer
            case .customPhoto:
                customPhotoLayer
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Tahoe Glass (Default)

    @ViewBuilder
    private var tahoeLayer: some View {
        let assetName = colorScheme == .dark ? "GalleryTahoeDark" : "GalleryTahoeLight"
        if let image = Self.bundledImage(named: assetName) {
            fullBleedPhoto(image)
                .overlay {
                    if showsLuminanceGuard {
                        adaptiveEdgeGuard(topOpacity: colorScheme == .dark ? 0.34 : 0.32, bottomOpacity: colorScheme == .dark ? 0.44 : 0.42)
                    }
                }
        } else {
            tahoeFallbackLayer
                .overlay {
                    if showsLuminanceGuard {
                        adaptiveEdgeGuard(topOpacity: colorScheme == .dark ? 0.22 : 0.20, bottomOpacity: colorScheme == .dark ? 0.28 : 0.26)
                    }
                }
        }
    }

    private var tahoeFallbackLayer: some View {
        let isDark = colorScheme == .dark
        let colors: [Color] = isDark
            ? [
                rgb(0x0B192C), rgb(0x102742), rgb(0x0D1E34),
                rgb(0x123254), rgb(0x1F5678), rgb(0x14385A),
                rgb(0x081322), rgb(0x0E2238), rgb(0x091525),
            ]
            : [
                rgb(0xE8F3FA), rgb(0xD3EAF7), rgb(0xE2F0F9),
                rgb(0xB8DDF2), rgb(0x8EC7E8), rgb(0xCBE4F4),
                rgb(0xEBF3F9), rgb(0xDFEEF8), rgb(0xEFF5FA),
            ]
        return ZStack {
            MeshGradient(
                width: 3,
                height: 3,
                points: [
                    [0.0, 0.0], [0.48, 0.0], [1.0, 0.0],
                    [0.0, 0.48], [0.56, 0.46], [1.0, 0.52],
                    [0.0, 1.0], [0.52, 1.0], [1.0, 1.0],
                ],
                colors: colors,
                smoothsColors: true
            )
            atmosphericBloom(
                color: isDark ? rgb(0x52B4E8).opacity(0.24) : rgb(0xFFFFFF).opacity(0.58),
                center: UnitPoint(x: 0.72, y: 0.28),
                endRadiusFactor: 0.72
            )
            atmosphericBloom(
                color: isDark ? rgb(0x2F7EA8).opacity(0.20) : rgb(0x7CC0E8).opacity(0.26),
                center: UnitPoint(x: 0.26, y: 0.62),
                endRadiusFactor: 0.65
            )
        }
    }

    // MARK: - Sequoia Dusk

    private var sequoiaDuskLayer: some View {
        let isDark = colorScheme == .dark
        let colors: [Color] = isDark
            ? [
                rgb(0x12132B), rgb(0x1E1A3D), rgb(0x161430),
                rgb(0x2E1F47), rgb(0x633258), rgb(0x3C224C),
                rgb(0x141225), rgb(0x201730), rgb(0x111021),
            ]
            : [
                rgb(0xEAEAF7), rgb(0xE0E5F8), rgb(0xF1E6F2),
                rgb(0xE8D8EE), rgb(0xF6D9CE), rgb(0xEAD8E8),
                rgb(0xF5F1F3), rgb(0xF7EDE8), rgb(0xF2EFF5),
            ]
        return ZStack {
            MeshGradient(
                width: 3,
                height: 3,
                points: [
                    [0.0, 0.0], [0.52, 0.0], [1.0, 0.0],
                    [0.0, 0.54], [0.46, 0.48], [1.0, 0.46],
                    [0.0, 1.0], [0.50, 1.0], [1.0, 1.0],
                ],
                colors: colors,
                smoothsColors: true
            )
            atmosphericBloom(
                color: isDark ? rgb(0xC96A6B).opacity(0.26) : rgb(0xFFD8B8).opacity(0.42),
                center: UnitPoint(x: 0.74, y: 0.44),
                endRadiusFactor: 0.68
            )
            atmosphericBloom(
                color: isDark ? rgb(0x5E4FA2).opacity(0.24) : rgb(0xC7D2FE).opacity(0.36),
                center: UnitPoint(x: 0.22, y: 0.24),
                endRadiusFactor: 0.64
            )
            if showsLuminanceGuard {
                adaptiveEdgeGuard(topOpacity: isDark ? 0.18 : 0.18, bottomOpacity: isDark ? 0.24 : 0.24)
            }
        }
    }

    // MARK: - Aurora Silk

    private var auroraSilkLayer: some View {
        let isDark = colorScheme == .dark
        let colors: [Color] = isDark
            ? [
                rgb(0x081524), rgb(0x0C2238), rgb(0x131736),
                rgb(0x0D3B46), rgb(0x1B5E68), rgb(0x312C68),
                rgb(0x07141D), rgb(0x0B1E29), rgb(0x0C1326),
            ]
            : [
                rgb(0xE6F4F7), rgb(0xDFF4F1), rgb(0xECEAFA),
                rgb(0xC9ECE6), rgb(0xC9E4F7), rgb(0xDDD7F7),
                rgb(0xEEF6F7), rgb(0xEBF3FA), rgb(0xF1EFF9),
            ]
        return ZStack {
            MeshGradient(
                width: 3,
                height: 3,
                points: [
                    [0.0, 0.0], [0.46, 0.0], [1.0, 0.0],
                    [0.0, 0.46], [0.54, 0.42], [1.0, 0.56],
                    [0.0, 1.0], [0.48, 1.0], [1.0, 1.0],
                ],
                colors: colors,
                smoothsColors: true
            )
            atmosphericBloom(
                color: isDark ? rgb(0x34D399).opacity(0.24) : rgb(0x6EE7B7).opacity(0.32),
                center: UnitPoint(x: 0.28, y: 0.36),
                endRadiusFactor: 0.66
            )
            atmosphericBloom(
                color: isDark ? rgb(0x8B5CF6).opacity(0.22) : rgb(0xC4B5FD).opacity(0.32),
                center: UnitPoint(x: 0.78, y: 0.58),
                endRadiusFactor: 0.62
            )
            if showsLuminanceGuard {
                adaptiveEdgeGuard(topOpacity: isDark ? 0.18 : 0.16, bottomOpacity: isDark ? 0.24 : 0.22)
            }
        }
    }

    // MARK: - Coastal Mist

    private var coastalMistLayer: some View {
        let isDark = colorScheme == .dark
        let colors: [Color] = isDark
            ? [
                rgb(0x0E1B28), rgb(0x162A3B), rgb(0x1D2838),
                rgb(0x1B3B48), rgb(0x49444B), rgb(0x5E4340),
                rgb(0x0D1924), rgb(0x132430), rgb(0x111E28),
            ]
            : [
                rgb(0xDFF0F8), rgb(0xDCEEEB), rgb(0xF6EBDD),
                rgb(0xCBE6E3), rgb(0xF5DFC9), rgb(0xFAD8BE),
                rgb(0xF3F5F4), rgb(0xF7F3EC), rgb(0xF4F2EE),
            ]
        return ZStack {
            MeshGradient(
                width: 3,
                height: 3,
                points: [
                    [0.0, 0.0], [0.54, 0.0], [1.0, 0.0],
                    [0.0, 0.50], [0.52, 0.54], [1.0, 0.48],
                    [0.0, 1.0], [0.50, 1.0], [1.0, 1.0],
                ],
                colors: colors,
                smoothsColors: true
            )
            atmosphericBloom(
                color: isDark ? rgb(0xE09B72).opacity(0.22) : rgb(0xFFE7BA).opacity(0.46),
                center: UnitPoint(x: 0.78, y: 0.42),
                endRadiusFactor: 0.64
            )
            atmosphericBloom(
                color: isDark ? rgb(0x4EA3B4).opacity(0.18) : rgb(0xB8E4E0).opacity(0.34),
                center: UnitPoint(x: 0.22, y: 0.58),
                endRadiusFactor: 0.60
            )
            if showsLuminanceGuard {
                adaptiveEdgeGuard(topOpacity: isDark ? 0.18 : 0.16, bottomOpacity: isDark ? 0.24 : 0.24)
            }
        }
    }

    // MARK: - Studio Minimal

    private var studioMinimalLayer: some View {
        let isDark = colorScheme == .dark
        return ZStack {
            studioBaseColor
            atmosphericBloom(
                color: isDark ? rgb(0x6C8EB5).opacity(0.14) : Color.white.opacity(0.65),
                center: UnitPoint(x: 0.22, y: 0.14),
                endRadiusFactor: 0.78
            )
            atmosphericBloom(
                color: isDark ? rgb(0x3B4C63).opacity(0.12) : rgb(0xCBDDF0).opacity(0.28),
                center: UnitPoint(x: 0.84, y: 0.76),
                endRadiusFactor: 0.68
            )
        }
    }

    private var studioBaseColor: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    // MARK: - Custom Photo

    @ViewBuilder
    private var customPhotoLayer: some View {
        if let platformImage = wallpaperStore.customImage {
            fullBleedPhoto(Self.swiftUIImage(from: platformImage))
                .overlay {
                    if showsLuminanceGuard {
                        ZStack {
                            (colorScheme == .dark ? Color.black.opacity(0.26) : Color.white.opacity(0.18))
                            adaptiveEdgeGuard(
                                topOpacity: colorScheme == .dark ? 0.44 : 0.44,
                                bottomOpacity: colorScheme == .dark ? 0.52 : 0.50
                            )
                        }
                    }
                }
        } else {
            tahoeLayer
        }
    }

    // MARK: - Rendering Primitives

    private func fullBleedPhoto(_ image: Image) -> some View {
        GeometryReader { proxy in
            image
                .resizable()
                .scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
        }
    }

    private func atmosphericBloom(color: Color, center: UnitPoint, endRadiusFactor: CGFloat) -> some View {
        GeometryReader { proxy in
            let radius = max(proxy.size.width, proxy.size.height) * endRadiusFactor
            RadialGradient(
                colors: [color, color.opacity(0.28), .clear],
                center: center,
                startRadius: 0,
                endRadius: max(1, radius)
            )
        }
    }

    private func adaptiveEdgeGuard(topOpacity: Double, bottomOpacity: Double) -> some View {
        let guardColor = colorScheme == .dark ? Color.black : Color.white
        return LinearGradient(
            stops: [
                .init(color: guardColor.opacity(topOpacity), location: 0.0),
                .init(color: guardColor.opacity(topOpacity * 0.42), location: 0.14),
                .init(color: .clear, location: 0.28),
                .init(color: .clear, location: 0.74),
                .init(color: guardColor.opacity(bottomOpacity * 0.46), location: 0.88),
                .init(color: guardColor.opacity(bottomOpacity), location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func rgb(_ hex: Int) -> Color {
        Color(
            red: Double((hex >> 16) & 255) / 255,
            green: Double((hex >> 8) & 255) / 255,
            blue: Double(hex & 255) / 255
        )
    }

    private static func swiftUIImage(from image: PlatformWallpaperImage) -> Image {
        #if os(iOS)
        Image(uiImage: image)
        #else
        Image(nsImage: image)
        #endif
    }

    private static func bundledImage(named name: String) -> Image? {
        #if os(iOS)
        UIImage(named: name).map { Image(uiImage: $0) }
        #else
        NSImage(named: NSImage.Name(name)).map { Image(nsImage: $0) }
        #endif
    }
}
