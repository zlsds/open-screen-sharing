import SwiftUI
#if os(macOS)
import AppKit
private typealias PlatformArtwork = NSImage
#else
import UIKit
private typealias PlatformArtwork = UIImage
#endif

/// Hardware positioning adapted from Orbit's DeviceIcon (MIT, see Orbit-LICENSE.txt).
struct HardwarePortrait: View {
    private static let artworkCache = NSCache<NSString, PlatformArtwork>()
    private static var missingArtwork: Set<String> = []

    let device: DeviceAppearance
    var dimmed = false

    @AppStorage(GalleryWallpaper.storageKey) private var galleryWallpaperRaw = GalleryWallpaper.defaultWallpaper.rawValue
    @Environment(\.colorScheme) private var colorScheme

    // The icon images include different amounts of transparent padding.
    private var placement: (name: String, side: CGFloat, centerY: CGFloat)? {
        switch device.kind {
        case .generic: nil
        case .macMini: ("mini", 264, 0.50)
        case .macStudio: ("studio", 326, 0.52)
        case .laptop: ("book", 350, 0.56)
        case .iMac: ("imac", 228, 0.52)
        case .macPro(let generation):
            (generation == 1 ? "classic" : generation == 2 ? "cylinder" : "tower", 194, 0.49)
        }
    }

    private func artwork(_ name: String) -> Image? {
        let key = name as NSString
        if let cached = Self.artworkCache.object(forKey: key) {
            return Self.image(from: cached)
        }
        if Self.missingArtwork.contains(name) {
            return nil
        }
        let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "MacIcons")
        #if os(macOS)
        let loaded = url.flatMap { NSImage(contentsOf: $0) }
        #else
        let loaded =
            url.flatMap { UIImage(contentsOfFile: $0.path) }
            ?? UIImage(named: "MacIcons/\(name).png")
        #endif
        guard let loaded else {
            Self.missingArtwork.insert(name)
            return nil
        }
        Self.artworkCache.setObject(loaded, forKey: key)
        return Self.image(from: loaded)
    }

    private static func image(from artwork: PlatformArtwork) -> Image {
        #if os(macOS)
        Image(nsImage: artwork)
        #else
        Image(uiImage: artwork)
        #endif
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            Group {
                if size.width > 0, size.height > 0 {
                    if let placement, let image = artwork(placement.name) {
                        let side = placement.side * min(size.width / 300, size.height / 200)
                        image
                            .resizable()
                            .interpolation(.high)
                            .frame(width: side, height: side)
                            .overlay {
                                if device.kind == .laptop || device.kind == .iMac {
                                    wallpaper(unit: side / 400)
                                }
                            }
                            .saturation(dimmed ? 0.45 : 1)
                            .opacity(dimmed ? 0.72 : 1)
                            .position(x: size.width / 2, y: size.height / 2 + side * (0.5 - placement.centerY))
                    } else {
                        DeviceIcon(device: device, size: size, dimmed: dimmed)
                            .frame(width: size.width, height: size.height)
                    }
                }
            }
            .transaction { $0.animation = nil }
        }
        .aspectRatio(1.5, contentMode: .fit)
        .clipped()
        .accessibilityHidden(true)
    }

    // Screen bounds in the hardware icons' 400 × 400 coordinate space.
    private func wallpaper(unit: CGFloat) -> some View {
        let laptop = device.kind == .laptop
        let rect = laptop
            ? CGRect(x: 84, y: 135.5, width: 232, height: 151)
            : CGRect(x: 19, y: 55, width: 362, height: 203)
        return Group {
            if laptop {
                macBookScreen(unit: unit)
            } else {
                iMacScreen(unit: unit)
            }
        }
        .frame(width: rect.width * unit, height: rect.height * unit)
        .clipShape(RoundedRectangle(cornerRadius: laptop ? 4 * unit : 0))
        .position(x: rect.midX * unit, y: rect.midY * unit)
    }

    private var activeWallpaper: GalleryWallpaper {
        GalleryWallpaper(rawValue: galleryWallpaperRaw) ?? .defaultWallpaper
    }

    private func macBookScreen(unit: CGFloat) -> some View {
        ZStack(alignment: .top) {
            miniatureWallpaperBackdrop
            screenGlassSheen
            Rectangle()
                .fill(colorScheme == .dark ? Color.white.opacity(0.10) : Color.white.opacity(0.28))
                .frame(height: 5.5 * unit)
            RoundedRectangle(cornerRadius: 3 * unit)
                .fill(.black)
                .frame(width: 29 * unit, height: 6 * unit)
        }
    }

    private func iMacScreen(unit: CGFloat) -> some View {
        ZStack(alignment: .top) {
            miniatureWallpaperBackdrop
            screenGlassSheen
            Rectangle()
                .fill(colorScheme == .dark ? Color.white.opacity(0.12) : Color.white.opacity(0.30))
                .frame(height: 6.5 * unit)
        }
    }

    @ViewBuilder
    private var miniatureWallpaperBackdrop: some View {
        if activeWallpaper == .studioMinimal {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.14, green: 0.22, blue: 0.34), Color(red: 0.08, green: 0.11, blue: 0.18)]
                    : [Color(red: 0.80, green: 0.89, blue: 0.97), Color(red: 0.92, green: 0.95, blue: 0.99)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            GalleryScenery(showsLuminanceGuard: false)
        }
    }

    private var screenGlassSheen: some View {
        LinearGradient(
            colors: [
                Color.white.opacity(colorScheme == .dark ? 0.14 : 0.22),
                Color.white.opacity(0.02),
                .clear,
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}
