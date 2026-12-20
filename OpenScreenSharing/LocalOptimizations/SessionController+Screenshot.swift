import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Perception
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct CapturedScreenshot: Identifiable {
    let id = UUID()
    let fileURL: URL?
    let pixelWidth: Int
    let pixelHeight: Int
    #if os(iOS)
    let previewImage: UIImage
    #else
    let previewImage: NSImage
    #endif
    let copiedToClipboard: Bool
}

@Perceptible
final class ScreenshotToastCenter {
    static let shared = ScreenshotToastCenter()

    private var screenshots: [UUID: CapturedScreenshot] = [:]
    @PerceptionIgnored private var dismissTasks: [UUID: Task<Void, Never>] = [:]
    @PerceptionIgnored private var pauseCounts: [UUID: Int] = [:]
    @PerceptionIgnored private var inFlightCaptureIDs: Set<UUID> = []
    @PerceptionIgnored private var captureGenerations: [UUID: UInt64] = [:]
    @PerceptionIgnored private var nextCaptureGeneration: UInt64 = 0
    @PerceptionIgnored private let autoDismissDelay: UInt64 = 4_500_000_000

    private init() {}

    func beginCapture(for controller: SessionController) -> UInt64? {
        let key = controller.local.screenshotToastID
        guard !inFlightCaptureIDs.contains(key) else { return nil }
        inFlightCaptureIDs.insert(key)
        nextCaptureGeneration &+= 1
        let generation = nextCaptureGeneration
        captureGenerations[key] = generation
        return generation
    }

    func finishCapture(for controller: SessionController, generation: UInt64) -> Bool {
        let key = controller.local.screenshotToastID
        guard captureGenerations[key] == generation else { return false }
        inFlightCaptureIDs.remove(key)
        return true
    }

    func screenshot(for controller: SessionController) -> CapturedScreenshot? {
        screenshots[controller.local.screenshotToastID]
    }

    func show(_ screenshot: CapturedScreenshot, for controller: SessionController) {
        let key = controller.local.screenshotToastID
        screenshots[key] = screenshot
        if (pauseCounts[key] ?? 0) == 0 {
            scheduleAutoDismiss(for: key, screenshotID: screenshot.id)
        }
    }

    func dismiss(for controller: SessionController) {
        let id = controller.local.screenshotToastID
        dismissTasks[id]?.cancel()
        dismissTasks[id] = nil
        pauseCounts[id] = nil
        screenshots[id] = nil
    }

    func remove(for id: UUID) {
        dismissTasks[id]?.cancel()
        dismissTasks[id] = nil
        pauseCounts[id] = nil
        screenshots[id] = nil
        inFlightCaptureIDs.remove(id)
        captureGenerations[id] = nil
    }

    func pauseAutoDismiss(for controller: SessionController) {
        let key = controller.local.screenshotToastID
        pauseCounts[key, default: 0] += 1
        dismissTasks[key]?.cancel()
        dismissTasks[key] = nil
    }

    func resumeAutoDismiss(for controller: SessionController) {
        let key = controller.local.screenshotToastID
        let remaining = max(0, (pauseCounts[key] ?? 0) - 1)
        if remaining == 0 {
            pauseCounts[key] = nil
            guard let current = screenshots[key] else { return }
            scheduleAutoDismiss(for: key, screenshotID: current.id)
        } else {
            pauseCounts[key] = remaining
        }
    }

    private func scheduleAutoDismiss(for key: UUID, screenshotID: UUID) {
        dismissTasks[key]?.cancel()
        dismissTasks[key] = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: self?.autoDismissDelay ?? 4_500_000_000)
            } catch {
                return
            }
            guard let self, (self.pauseCounts[key] ?? 0) == 0 else { return }
            if self.screenshots[key]?.id == screenshotID {
                self.screenshots[key] = nil
                self.dismissTasks[key] = nil
            }
        }
    }
}

private nonisolated struct RenderedScreenshot: Sendable {
    let fileURL: URL?
    let pngData: Data
    let thumbnail: CGImage?
    let pixelWidth: Int
    let pixelHeight: Int
}

private nonisolated enum CleanScreenshotRenderer {
    private static let maxCachedFiles = 10
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private static let displayP3ColorSpace = CGColorSpace(name: CGColorSpace.displayP3)
    private static let filenameLock = NSLock()
    nonisolated(unsafe) private static let filenameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter
    }()

    static func renderAndSave(snapshot: DisplayPipeline.Snapshot) -> RenderedScreenshot? {
        withExtendedLifetime(snapshot.framebuffer) {
            guard let cgImage = makeCGImage(from: snapshot),
                  let pngData = encodePNG(cgImage)
            else {
                return nil
            }
            let fileURL = saveToCache(pngData)
            let thumbnail = makeThumbnail(from: cgImage)
            return RenderedScreenshot(
                fileURL: fileURL,
                pngData: pngData,
                thumbnail: thumbnail,
                pixelWidth: cgImage.width,
                pixelHeight: cgImage.height
            )
        }
    }

    private static func outputColorInfo(for pixelBuffer: CVPixelBuffer) -> (colorSpace: CGColorSpace, isHDR: Bool) {
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let transfer = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil)
        let primaries = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil)
        let isHDR: Bool = if pixelFormat == kCVPixelFormatType_64RGBAHalf {
            true
        } else if let transfer {
            CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
                || CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG)
        } else {
            false
        }
        let isWideGamut: Bool = if let primaries {
            CFEqual(primaries, kCVImageBufferColorPrimaries_P3_D65)
                || CFEqual(primaries, kCVImageBufferColorPrimaries_ITU_R_2020)
        } else {
            false
        }
        if isHDR || isWideGamut, let p3 = displayP3ColorSpace {
            return (p3, isHDR)
        }
        return (srgbColorSpace ?? CGColorSpaceCreateDeviceRGB(), isHDR)
    }

    private static func prepareForPNG(_ image: CIImage, isHDR: Bool) -> CIImage {
        guard isHDR else { return image }
        if #available(iOS 18.0, macOS 15.0, *),
           let filter = CIFilter(name: "CIToneMapHeadroom")
        {
            filter.setValue(image, forKey: kCIInputImageKey)
            filter.setValue(1.0, forKey: "inputTargetHeadroom")
            if let output = filter.outputImage {
                return output
            }
        }
        // Fallback for iOS 15–17 / macOS 14: CIToneCurve operates in gamma-2 space
        // (x = sqrt(linear * 0.25) = 0.5 * sqrt(linear)). Keep SDR shadows/midtones (0..0.5)
        // at 1:1 identity (y = 2x) and smoothly roll off HDR highlights (linear 1..4) into 0.92..1.0.
        var toneMapped = image
        if let exposure = CIFilter(name: "CIExposureAdjust") {
            exposure.setValue(toneMapped, forKey: kCIInputImageKey)
            exposure.setValue(-2.0, forKey: kCIInputEVKey)
            if let exposed = exposure.outputImage {
                toneMapped = exposed
            }
        }
        if let toneCurve = CIFilter(name: "CIToneCurve") {
            toneCurve.setValue(toneMapped, forKey: kCIInputImageKey)
            toneCurve.setValue(CIVector(x: 0.0, y: 0.0), forKey: "inputPoint0")
            toneCurve.setValue(CIVector(x: 0.125, y: 0.25), forKey: "inputPoint1")
            toneCurve.setValue(CIVector(x: 0.25, y: 0.50), forKey: "inputPoint2")
            toneCurve.setValue(CIVector(x: 0.50, y: 0.92), forKey: "inputPoint3")
            toneCurve.setValue(CIVector(x: 1.0, y: 1.0), forKey: "inputPoint4")
            if let curved = toneCurve.outputImage {
                return curved
            }
        }
        return toneMapped
    }

    private static func makeCGImage(from snapshot: DisplayPipeline.Snapshot) -> CGImage? {
        if let pixelBuffer = snapshot.pixelBuffer {
            return renderPixelBuffer(pixelBuffer, targetWidth: snapshot.width, targetHeight: snapshot.height)
        }
        if !snapshot.strips.isEmpty {
            return renderStrips(
                snapshot.strips,
                stripHeight: snapshot.stripHeight,
                canvasHeight: snapshot.canvasHeight,
                targetWidth: snapshot.width,
                targetHeight: snapshot.height
            )
        }
        if let framebuffer = snapshot.framebuffer {
            return renderFramebuffer(framebuffer)
        }
        return nil
    }

    private static func renderPixelBuffer(_ pixelBuffer: CVPixelBuffer, targetWidth: Int, targetHeight: Int) -> CGImage? {
        let colorInfo = outputColorInfo(for: pixelBuffer)
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let bufferExtent = image.extent
        let cropWidth = targetWidth > 0 ? min(CGFloat(targetWidth), bufferExtent.width) : bufferExtent.width
        let cropHeight = targetHeight > 0 ? min(CGFloat(targetHeight), bufferExtent.height) : bufferExtent.height
        let cropY = max(bufferExtent.origin.y, bufferExtent.maxY - cropHeight)
        let cropRect = CGRect(x: bufferExtent.origin.x, y: cropY, width: cropWidth, height: cropHeight).intersection(bufferExtent)
        let renderRect = cropRect.isEmpty ? bufferExtent : cropRect
        guard renderRect.width > 0, renderRect.height > 0 else { return nil }
        let prepared = prepareForPNG(image, isHDR: colorInfo.isHDR)
        return context.createCGImage(prepared, from: renderRect, format: .BGRA8, colorSpace: colorInfo.colorSpace)
    }

    private static func renderStrips(
        _ strips: [CVPixelBuffer],
        stripHeight: Int,
        canvasHeight: Int,
        targetWidth: Int,
        targetHeight: Int
    ) -> CGImage? {
        guard let first = strips.first else { return nil }
        let colorInfo = outputColorInfo(for: first)
        let stripWidth = CVPixelBufferGetWidth(first)
        let resolvedStripHeight = stripHeight > 0 ? stripHeight : CVPixelBufferGetHeight(first)
        let resolvedCanvasHeight = canvasHeight > 0 ? canvasHeight : resolvedStripHeight * strips.count
        guard stripWidth > 0, resolvedStripHeight > 0, resolvedCanvasHeight > 0 else { return nil }

        var image = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: stripWidth, height: resolvedCanvasHeight))
        for (band, strip) in strips.enumerated() {
            let top = band * resolvedStripHeight
            let actualHeight = CVPixelBufferGetHeight(strip)
            let placed = CIImage(cvPixelBuffer: strip).transformed(
                by: CGAffineTransform(translationX: 0, y: CGFloat(resolvedCanvasHeight - top - actualHeight))
            )
            image = placed.composited(over: image)
        }
        let fullExtent = CGRect(x: 0, y: 0, width: stripWidth, height: resolvedCanvasHeight)
        let outputWidth = targetWidth > 0 ? min(CGFloat(targetWidth), fullExtent.width) : fullExtent.width
        let outputHeight = targetHeight > 0 ? min(CGFloat(targetHeight), fullExtent.height) : fullExtent.height
        let cropRect = CGRect(
            x: 0,
            y: fullExtent.height - outputHeight,
            width: outputWidth,
            height: outputHeight
        )
        let cropped = image.cropped(to: cropRect)
        guard cropped.extent.width > 0, cropped.extent.height > 0 else { return nil }
        let prepared = prepareForPNG(cropped, isHDR: colorInfo.isHDR)
        return context.createCGImage(prepared, from: prepared.extent, format: .BGRA8, colorSpace: colorInfo.colorSpace)
    }

    private static func renderFramebuffer(_ framebuffer: Framebuffer) -> CGImage? {
        guard CVPixelBufferLockBaseAddress(framebuffer.pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(framebuffer.pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(framebuffer.pixelBuffer) else { return nil }
        let width = framebuffer.width
        let height = framebuffer.height
        let bytesPerRow = framebuffer.bytesPerRow
        guard width > 0, height > 0, bytesPerRow > 0 else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        let cs = outputColorInfo(for: framebuffer.pixelBuffer).colorSpace
        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        return ctx.makeImage()
    }

    private static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private static func makeThumbnail(from image: CGImage, maxPixelSize: Int = 160) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let maxDimension = max(width, height)
        if maxDimension <= maxPixelSize {
            return image
        }
        let scale = CGFloat(maxPixelSize) / CGFloat(maxDimension)
        let thumbWidth = max(1, Int((CGFloat(width) * scale).rounded()))
        let thumbHeight = max(1, Int((CGFloat(height) * scale).rounded()))
        let colorSpace: CGColorSpace
        if let imageCS = image.colorSpace, imageCS.model == .rgb {
            colorSpace = imageCS
        } else {
            colorSpace = srgbColorSpace ?? CGColorSpaceCreateDeviceRGB()
        }
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: thumbWidth,
            height: thumbHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: thumbWidth, height: thumbHeight))
        return ctx.makeImage()
    }

    private static func formattedTimestamp() -> String {
        filenameLock.lock()
        defer { filenameLock.unlock() }
        return filenameFormatter.string(from: Date())
    }

    private static func saveToCache(_ pngData: Data) -> URL? {
        let directory = AppDirectory.caches.appendingPathComponent("Screenshots", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let shortID = String(UUID().uuidString.prefix(8))
            let filename = "OpenScreenSharing-\(formattedTimestamp())-\(shortID).png"
            let fileURL = directory.appendingPathComponent(filename)
            try pngData.write(to: fileURL, options: .atomic)
            pruneOldScreenshots(in: directory)
            return fileURL
        } catch {
            return nil
        }
    }

    private static func pruneOldScreenshots(in directory: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let pngFiles = files.filter { $0.pathExtension.lowercased() == "png" }
        guard pngFiles.count > maxCachedFiles else { return }
        let sorted = pngFiles.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }
        for url in sorted.prefix(pngFiles.count - maxCachedFiles) {
            try? fm.removeItem(at: url)
        }
    }
}

extension SessionController {
    var canCaptureCleanScreenshot: Bool {
        phase == .connected && picture != .none
    }

    func captureCleanScreenshot() {
        guard canCaptureCleanScreenshot,
              let captureGeneration = ScreenshotToastCenter.shared.beginCapture(for: self)
        else { return }
        let snapshot = pipeline.snapshot()
        Task { [weak self] in
            let rendered = await Task.detached(priority: .userInitiated) {
                CleanScreenshotRenderer.renderAndSave(snapshot: snapshot)
            }.value
            guard let self else { return }
            guard ScreenshotToastCenter.shared.finishCapture(for: self, generation: captureGeneration),
                  !self.isClosing,
                  self.phase.isActive,
                  let rendered
            else { return }

            #if os(iOS)
            let previewImage: UIImage
            if let thumbnail = rendered.thumbnail {
                previewImage = UIImage(cgImage: thumbnail)
            } else if let fallback = UIImage(data: rendered.pngData) {
                previewImage = fallback
            } else {
                return
            }
            let copied: Bool
            if UIApplication.shared.applicationState != .background {
                UIPasteboard.general.setItems([[UTType.png.identifier: rendered.pngData]])
                copied = UIPasteboard.general.contains(pasteboardTypes: [UTType.png.identifier])
            } else {
                copied = false
            }
            #else
            let previewImage: NSImage
            if let thumbnail = rendered.thumbnail {
                previewImage = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
            } else if let fallback = NSImage(data: rendered.pngData) {
                previewImage = fallback
            } else {
                return
            }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let copied = pasteboard.setData(rendered.pngData, forType: .png)
            #endif

            let captured = CapturedScreenshot(
                fileURL: rendered.fileURL,
                pixelWidth: rendered.pixelWidth,
                pixelHeight: rendered.pixelHeight,
                previewImage: previewImage,
                copiedToClipboard: copied
            )
            ScreenshotToastCenter.shared.show(captured, for: self)
        }
    }
}
