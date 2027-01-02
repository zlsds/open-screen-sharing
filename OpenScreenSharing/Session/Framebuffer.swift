import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO

nonisolated enum FramebufferError: Error, LocalizedError, Sendable {
    case lockFailed(CVReturn)
    case missingBaseAddress

    var errorDescription: String? {
        switch self {
        case .lockFailed(let status):
            "CVPixelBufferLockBaseAddress failed (\(status))"
        case .missingBaseAddress:
            "CVPixelBufferGetBaseAddress returned no address"
        }
    }
}

nonisolated final class Framebuffer: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let width: Int
    let height: Int
    let bytesPerRow: Int
    private let keepLocked: Bool
    private let lockedBaseAddress: UnsafeMutableRawPointer?

    var baseAddress: UnsafeMutableRawPointer {
        guard let lockedBaseAddress else {
            preconditionFailure("Framebuffer.baseAddress is only available when keepLocked == true")
        }
        return lockedBaseAddress
    }

    convenience init(width: Int, height: Int, keepLocked: Bool = true) throws {
        try self.init(width: width, height: height, clear: true, keepLocked: keepLocked)
    }

    convenience init(copying source: Framebuffer) throws {
        try self.init(width: source.width, height: source.height, clear: false, keepLocked: false)
        try copy(source.bounds, from: source)
    }

    private init(width: Int, height: Int, clear: Bool, keepLocked: Bool) throws {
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
        pixelBuffer = buffer
        self.width = width
        self.height = height
        self.keepLocked = keepLocked
        if keepLocked {
            let lockStatus = CVPixelBufferLockBaseAddress(buffer, [])
            guard lockStatus == kCVReturnSuccess else { throw MessageError("CVPixelBufferLockBaseAddress", status: lockStatus) }
            guard let address = CVPixelBufferGetBaseAddress(buffer) else {
                CVPixelBufferUnlockBaseAddress(buffer, [])
                throw MessageError("CVPixelBufferGetBaseAddress returned no address")
            }
            bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            lockedBaseAddress = address
            if clear {
                memset(address, 0, bytesPerRow * height)
            }
        } else {
            bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            lockedBaseAddress = nil
            if clear {
                let lockStatus = CVPixelBufferLockBaseAddress(buffer, [])
                guard lockStatus == kCVReturnSuccess else { throw MessageError("CVPixelBufferLockBaseAddress", status: lockStatus) }
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                guard let address = CVPixelBufferGetBaseAddress(buffer) else {
                    throw MessageError("CVPixelBufferGetBaseAddress returned no address")
                }
                memset(address, 0, bytesPerRow * height)
            }
        }
    }

    var bounds: CGRect {
        CGRect(x: 0, y: 0, width: width, height: height)
    }

    private func withLockedBaseAddress<T>(readOnly: Bool, _ body: (UnsafeMutableRawPointer) throws -> T) throws -> T {
        if let lockedBaseAddress {
            return try body(lockedBaseAddress)
        }
        let flags: CVPixelBufferLockFlags = readOnly ? .readOnly : []
        let status = CVPixelBufferLockBaseAddress(pixelBuffer, flags)
        guard status == kCVReturnSuccess else {
            throw FramebufferError.lockFailed(status)
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, flags) }
        guard let address = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw FramebufferError.missingBaseAddress
        }
        return try body(address)
    }

    private func copyRect(
        _ rect: CGRect,
        destinationBase: UnsafeMutableRawPointer,
        sourceBase: UnsafeMutableRawPointer,
        source: Framebuffer
    ) {
        let rect = rect.intersection(bounds).intersection(source.bounds)
        guard !rect.isEmpty else { return }
        let startX = Int(rect.minX)
        let pixelWidth = Int(rect.maxX) - startX
        let firstRow = Int(rect.minY)
        let rows = Int(rect.maxY) - firstRow
        guard pixelWidth > 0, rows > 0 else { return }
        let offset = startX * 4
        let destination = destinationBase + firstRow * bytesPerRow + offset
        let input = sourceBase + firstRow * source.bytesPerRow + offset
        if startX == 0, pixelWidth == width, width == source.width, bytesPerRow == source.bytesPerRow {
            memcpy(destination, input, rows * bytesPerRow)
            return
        }
        let length = pixelWidth * 4
        for row in 0..<rows {
            memcpy(destination + row * bytesPerRow, input + row * source.bytesPerRow, length)
        }
    }

    func copy(_ rect: CGRect, from source: Framebuffer) throws {
        guard self !== source else { return }
        let clipped = rect.intersection(bounds).intersection(source.bounds)
        guard !clipped.isEmpty else { return }
        try withLockedBaseAddress(readOnly: false) { dst in
            try source.withLockedBaseAddress(readOnly: true) { src in
                copyRect(clipped, destinationBase: dst, sourceBase: src, source: source)
            }
        }
    }

    func copy(_ rects: [CGRect], from source: Framebuffer) throws {
        guard self !== source, !rects.isEmpty else { return }
        try withLockedBaseAddress(readOnly: false) { dst in
            try source.withLockedBaseAddress(readOnly: true) { src in
                for rect in rects {
                    copyRect(rect, destinationBase: dst, sourceBase: src, source: source)
                }
            }
        }
    }

    deinit {
        if keepLocked {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        }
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

    func copy(into destination: Framebuffer, from source: Framebuffer) throws {
        guard !isEmpty else { return }
        if collapsed || rects.count <= 1 {
            try destination.copy(bounds, from: source)
            return
        }
        let boundsArea = bounds.width * bounds.height
        var totalArea: CGFloat = 0
        for rect in rects {
            totalArea += rect.width * rect.height
        }
        if boundsArea > 0 && totalArea * Self.collapseAreaDenominator > boundsArea * Self.collapseAreaNumerator {
            try destination.copy(bounds, from: source)
        } else {
            try destination.copy(rects, from: source)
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

    static func makeThumbnail(strips: [CVPixelBuffer], stripHeight: Int, canvasHeight: Int) -> Data? {
        guard let image = composed(strips: strips, stripHeight: stripHeight, canvasHeight: canvasHeight) else { return nil }
        return thumbnail(of: image)
    }

    private static func composed(strips: [CVPixelBuffer], stripHeight: Int, canvasHeight: Int) -> CIImage? {
        guard let width = strips.first.map(CVPixelBufferGetWidth), stripHeight > 0, canvasHeight > 0 else { return nil }
        var image = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: canvasHeight))
        for (band, strip) in strips.enumerated() {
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
