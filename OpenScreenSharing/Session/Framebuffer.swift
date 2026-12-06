import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO

nonisolated final class Framebuffer: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let baseAddress: UnsafeMutableRawPointer

    convenience init(width: Int, height: Int) throws {
        try self.init(width: width, height: height, clear: true)
    }

    convenience init(copying source: Framebuffer) throws {
        try self.init(width: source.width, height: source.height, clear: false)
        copy(source.bounds, from: source)
    }

    private init(width: Int, height: Int, clear: Bool) throws {
        guard width > 0, height > 0 else { throw MessageError("framebuffer size \(width)x\(height)") }
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw MessageError("CVPixelBufferCreate", status: status) }
        let lockStatus = CVPixelBufferLockBaseAddress(buffer, [])
        guard lockStatus == kCVReturnSuccess else { throw MessageError("CVPixelBufferLockBaseAddress", status: lockStatus) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            throw MessageError("CVPixelBufferGetBaseAddress returned no address")
        }
        pixelBuffer = buffer
        self.width = width
        self.height = height
        bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        baseAddress = address
        if clear {
            memset(address, 0, bytesPerRow * height)
        }
    }

    var bounds: CGRect {
        CGRect(x: 0, y: 0, width: width, height: height)
    }

    func copy(_ rect: CGRect, from source: Framebuffer) {
        let rect = rect.intersection(bounds).intersection(source.bounds)
        guard !rect.isEmpty, self !== source else { return }
        let offset = Int(rect.minX) * 4
        let firstRow = Int(rect.minY)
        let rows = Int(rect.maxY) - firstRow
        guard rows > 0 else { return }
        let destination = baseAddress + firstRow * bytesPerRow + offset
        let input = source.baseAddress + firstRow * source.bytesPerRow + offset
        if offset == 0, rect.width == CGFloat(width), width == source.width, bytesPerRow == source.bytesPerRow {
            memcpy(destination, input, rows * bytesPerRow)
            return
        }
        let length = Int(rect.width) * 4
        for row in 0..<rows {
            memcpy(destination + row * bytesPerRow, input + row * source.bytesPerRow, length)
        }
    }

    func copy(_ rects: [CGRect], from source: Framebuffer) {
        guard self !== source else { return }
        for rect in rects {
            copy(rect, from: source)
        }
    }

    deinit {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
    }
}

nonisolated struct DirtyRegion: Sendable {
    static let maxRects = 16
    private static let collapseAreaNumerator: CGFloat = 65
    private static let collapseAreaDenominator: CGFloat = 100

    private(set) var bounds: CGRect = .null
    private var rects: [CGRect] = []
    private var collapsed = false

    var isEmpty: Bool {
        bounds.isNull || bounds.isEmpty
    }

    var estimatedArea: CGFloat {
        guard !isEmpty else { return 0 }
        if collapsed || rects.count <= 1 {
            return bounds.width * bounds.height
        }
        var total: CGFloat = 0
        for rect in rects {
            total += rect.width * rect.height
        }
        return total
    }

    mutating func removeAll(keepingCapacity: Bool = true) {
        bounds = .null
        rects.removeAll(keepingCapacity: keepingCapacity)
        collapsed = false
    }

    mutating func formUnion(_ rect: CGRect) {
        guard !rect.isNull, !rect.isEmpty else { return }
        let normalized = rect.standardized
        if bounds.isNull {
            bounds = normalized
            rects.removeAll(keepingCapacity: true)
            rects.append(normalized)
            collapsed = false
            return
        }
        bounds = bounds.union(normalized)
        guard !collapsed else { return }
        insert(normalized)
    }

    mutating func formUnion(_ incoming: [CGRect]) {
        for rect in incoming {
            formUnion(rect)
        }
    }

    private mutating func insert(_ incoming: CGRect) {
        var candidate = incoming
        var merged = true
        while merged {
            merged = false
            var index = 0
            while index < rects.count {
                let existing = rects[index]
                if existing.contains(candidate) {
                    return
                }
                if candidate.contains(existing) {
                    rects.swapAt(index, rects.count - 1)
                    rects.removeLast()
                    continue
                }
                if Self.shouldCoalesce(candidate, existing) {
                    candidate = candidate.union(existing)
                    rects.swapAt(index, rects.count - 1)
                    rects.removeLast()
                    merged = true
                    break
                }
                index += 1
            }
        }
        rects.append(candidate)
        if rects.count > Self.maxRects {
            collapsed = true
            rects.removeAll(keepingCapacity: true)
        }
    }

    private static func shouldCoalesce(_ a: CGRect, _ b: CGRect) -> Bool {
        if a.intersects(b) {
            return true
        }
        if a.minX == b.minX && a.maxX == b.maxX && (a.maxY == b.minY || b.maxY == a.minY) {
            return true
        }
        if a.minY == b.minY && a.maxY == b.maxY && (a.maxX == b.minX || b.maxX == a.minX) {
            return true
        }
        return false
    }

    func copy(into destination: Framebuffer, from source: Framebuffer) {
        guard !isEmpty else { return }
        if collapsed || rects.count <= 1 {
            destination.copy(bounds, from: source)
            return
        }
        let boundsArea = bounds.width * bounds.height
        var totalArea: CGFloat = 0
        for rect in rects {
            totalArea += rect.width * rect.height
        }
        if boundsArea > 0 && totalArea * Self.collapseAreaDenominator > boundsArea * Self.collapseAreaNumerator {
            destination.copy(bounds, from: source)
        } else {
            destination.copy(rects, from: source)
        }
    }
}

nonisolated enum PixelBufferImage {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private static let thumbnailWidth: CGFloat = 1280

    static func makeThumbnail(_ pixelBuffer: CVPixelBuffer) -> Data? {
        thumbnail(of: CIImage(cvPixelBuffer: pixelBuffer))
    }

    static func makeThumbnail(strips: [CVPixelBuffer?], stripHeight: Int, canvasHeight: Int) -> Data? {
        guard let image = composed(strips: strips, stripHeight: stripHeight, canvasHeight: canvasHeight) else { return nil }
        return thumbnail(of: image)
    }

    private static func composed(strips: [CVPixelBuffer?], stripHeight: Int, canvasHeight: Int) -> CIImage? {
        guard let width = strips.compactMap({ $0 }).first.map(CVPixelBufferGetWidth), stripHeight > 0, canvasHeight > 0 else { return nil }
        var image = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: canvasHeight))
        for (band, strip) in strips.enumerated() {
            guard let strip else { continue }
            let top = band * stripHeight
            let placed = CIImage(cvPixelBuffer: strip).transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(canvasHeight - top - stripHeight)))
            image = placed.composited(over: image)
        }
        return image.cropped(to: CGRect(x: 0, y: 0, width: width, height: canvasHeight))
    }

    private static func thumbnail(of image: CIImage) -> Data? {
        guard image.extent.width > 0, image.extent.height > 0 else { return nil }
        let scale = min(1, thumbnailWidth / image.extent.width)
        let scaled = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        guard let colorSpace else { return nil }
        return context.jpegRepresentation(
            of: scaled, colorSpace: colorSpace, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8])
    }
}
