import CoreMedia
import Darwin
import Foundation
import VideoToolbox

nonisolated struct DecoderCapabilities: Sendable {
    static let hdrPixelFormats: Int32 = 1 << 5
    private struct CacheState {
        var capabilities: DecoderCapabilities?
        var isTransientFailure = false
        var lastProbeTime: TimeInterval = -.infinity
    }

    private static let retryCooldown: TimeInterval = 5.0
    private static let cacheState = LockedState(initialState: CacheState())
    private static let probeLock = NSLock()

    static var current: DecoderCapabilities {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = cacheState.withLock({ state -> DecoderCapabilities? in
            guard let capabilities = state.capabilities else { return nil }
            if !state.isTransientFailure || now - state.lastProbeTime < Self.retryCooldown {
                return capabilities
            }
            return nil
        }) {
            return cached
        }

        probeLock.lock()
        defer { probeLock.unlock() }

        let checkNow = ProcessInfo.processInfo.systemUptime
        if let cached = cacheState.withLock({ state -> DecoderCapabilities? in
            guard let capabilities = state.capabilities else { return nil }
            if !state.isTransientFailure || checkNow - state.lastProbeTime < Self.retryCooldown {
                return capabilities
            }
            return nil
        }) {
            return cached
        }

        let (probed, transient) = Self.probe()
        let finishedAt = ProcessInfo.processInfo.systemUptime
        cacheState.withLock { state in
            state.capabilities = probed
            state.isTransientFailure = transient
            state.lastProbeTime = finishedAt
        }
        return probed
    }

    private static let cacheKey = "io.nekohasekai.screensharing.decoderCapabilities.v1"
    private static let hardwareSpecification = ["RequireHardwareAcceleratedVideoDecoder": true]

    // Pre-encoded HEVC parameter sets and frames (avoids runtime hex string parsing on cold miss).
    private static let fullChromaParameterSets: [Data] = [
        Data([
            0x40, 0x01, 0x0c, 0x01, 0xff, 0xff, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00, 0x9e, 0x28, 0x00, 0x00,
            0x03, 0x00, 0x00, 0x1e, 0xba, 0x02, 0x40,
        ]),
        Data([
            0x42, 0x01, 0x01, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00, 0x9e, 0x28, 0x00, 0x00, 0x03, 0x00, 0x00,
            0x1e, 0x90, 0x04, 0x10, 0x20, 0xb2, 0xdd, 0x49, 0x26, 0x57, 0x80, 0xb4, 0x04, 0x00, 0x00, 0x03,
            0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0x04, 0x20,
        ]),
        Data([0x44, 0x01, 0xc1, 0x72, 0x86, 0x0c, 0x02, 0x24]),
    ]
    private static let fullChromaFrame = Data([
        0x00, 0x00, 0x00, 0x0c, 0x28, 0x01, 0xaf, 0x78, 0xeb, 0xae, 0xfb, 0xfe, 0x75, 0x57, 0xcb, 0x4f,
    ])

    private static let hdrParameterSets: [Data] = [
        Data([
            0x40, 0x01, 0x0c, 0x01, 0xff, 0xff, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00, 0x9c, 0x08, 0x00, 0x00,
            0x03, 0x00, 0x00, 0x1e, 0x95, 0x98, 0x09,
        ]),
        Data([
            0x42, 0x01, 0x01, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00, 0x9c, 0x08, 0x00, 0x00, 0x03, 0x00, 0x00,
            0x1e, 0x90, 0x04, 0x10, 0x20, 0x9b, 0x2c, 0xac, 0xd2, 0x49, 0x95, 0xe0, 0x2d, 0x01, 0x00, 0x00,
            0x03, 0x00, 0x01, 0x00, 0x00, 0x03, 0x00, 0x01, 0x08,
        ]),
        Data([0x44, 0x01, 0xc1, 0x72, 0x86, 0x0c, 0x42, 0x24]),
    ]
    private static let hdrFrame = Data([
        0x00, 0x00, 0x00, 0x0e, 0x28, 0x01, 0xaf, 0x13, 0x80, 0xe6, 0x68, 0xe3, 0xff, 0x1c, 0xfc, 0x7f,
        0x6c, 0xf0,
    ])

    // ScreenSharing's GetHEVCDecoderMaxSupportedFrameRate probes this 113-byte hvcC at 3840×2160
    // (ScreenSharing 776.27, macOS 27.0.1 26A434, UUID EC0B2C20-F816-3FCE-822D-F9403C09EB50,
    // _GetHEVCDecoderMaxSupportedFrameRate 0x1cc0fb880..0x1cc0fb930, _dummy_hvcc_mem 0x1cc1b62f8).
    private static let maxPixelRateHVCC = Data([
        0x01, 0x01, 0x60, 0x00, 0x00, 0x00, 0xb0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x99, 0xf0, 0x00, 0xfc,
        0xfd, 0xf8, 0xf8, 0x00, 0x00, 0x0f, 0x03, 0xa0, 0x00, 0x01, 0x00, 0x18, 0x40, 0x01, 0x0c, 0x01,
        0xff, 0xff, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0xb0, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00,
        0x99, 0x1b, 0x02, 0x40, 0xa1, 0x00, 0x01, 0x00, 0x2c, 0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00,
        0x03, 0x00, 0xb0, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x99, 0xa0, 0x01, 0xe0, 0x20, 0x02,
        0x1c, 0x58, 0x81, 0xbb, 0x91, 0x48, 0xcb, 0x9f, 0xc4, 0xfc, 0x2f, 0xe8, 0x6f, 0xd4, 0xa6, 0xa0,
        0x40, 0x40, 0x54, 0x80, 0x40, 0xa2, 0x00, 0x01, 0x00, 0x07, 0x44, 0x01, 0xc0, 0x72, 0xf0, 0x5b,
        0x24,
    ])

    let supportsHEVC: Bool
    let supportsH264: Bool
    let supportsFullChroma: Bool
    let supportsHDR: Bool
    let maximumPixelRate: Int64

    private static func probe() -> (capabilities: DecoderCapabilities, transient: Bool) {
        let fingerprint = Self.cacheFingerprint()
        if let fingerprint, let cached = Self.loadCached(fingerprint: fingerprint) {
            return (cached, false)
        }

        let hevc = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        let h264 = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)

        let fullChroma: Bool
        let hdr: Bool
        let maximumPixelRate: Int64
        let transient: Bool
        let canCache: Bool
        if hevc {
            // Run the three independent VideoToolbox hardware probes concurrently on cold miss.
            let results = LockedState(initialState: (fullChroma: false, fullChromaTransient: false, hdr: false, hdrTransient: false))
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)

            group.enter()
            queue.async {
                let probe = Self.decodesInHardware(parameterSets: Self.fullChromaParameterSets, frame: Self.fullChromaFrame)
                results.withLock {
                    $0.fullChroma = probe.supported
                    $0.fullChromaTransient = probe.transientFailure
                }
                group.leave()
            }

            group.enter()
            queue.async {
                let probe = Self.decodesInHardware(parameterSets: Self.hdrParameterSets, frame: Self.hdrFrame)
                results.withLock {
                    $0.hdr = probe.supported
                    $0.hdrTransient = probe.transientFailure
                }
                group.leave()
            }

            let pixelRateProbe = Self.decoderMaximumPixelRate()
            group.wait()

            let probed = results.withLock { $0 }
            fullChroma = probed.fullChroma
            hdr = probed.hdr
            maximumPixelRate = pixelRateProbe.rate
            transient = probed.fullChromaTransient || probed.hdrTransient || pixelRateProbe.transientFailure
            canCache = !transient && maximumPixelRate > 0
        } else {
            fullChroma = false
            hdr = false
            maximumPixelRate = 0
            transient = false
            canCache = true
        }

        if canCache, let fingerprint {
            Self.saveCached(
                fingerprint: fingerprint,
                hevc: hevc,
                h264: h264,
                fullChroma: fullChroma,
                hdr: hdr,
                maxPixelRate: maximumPixelRate
            )
        }

        return (
            DecoderCapabilities(
                supportsHEVC: hevc,
                supportsH264: h264,
                supportsFullChroma: fullChroma,
                supportsHDR: hdr,
                maximumPixelRate: maximumPixelRate
            ),
            transient
        )
    }

    private init(supportsHEVC: Bool, supportsH264: Bool, supportsFullChroma: Bool, supportsHDR: Bool, maximumPixelRate: Int64) {
        self.supportsHEVC = supportsHEVC
        self.supportsH264 = supportsH264
        self.supportsFullChroma = supportsFullChroma
        self.supportsHDR = supportsHDR
        self.maximumPixelRate = maximumPixelRate
    }

    var pixelFormats: Int32 {
        var formats: Int32 = (1 << 0) | (1 << 1)
        if supportsFullChroma { formats |= (1 << 3) | (1 << 4) }
        if supportsHDR { formats |= 1 << 5 }
        return formats
    }

    private static func sysctlString(_ name: String) -> String? {
        var length = 0
        guard sysctlbyname(name, nil, &length, nil, 0) == 0, length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctlbyname(name, &buffer, &length, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func cacheFingerprint() -> String? {
        #if os(macOS)
        var safeBoot: Int32 = 0
        var safeBootSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.safeboot", &safeBoot, &safeBootSize, nil, 0) == 0, safeBoot != 0 {
            return nil
        }
        #endif
        guard let osVersion = sysctlString("kern.osversion"), !osVersion.isEmpty else { return nil }
        let machine = sysctlString("hw.machine") ?? ""
        let model = sysctlString("hw.model") ?? ""
        let targetType = sysctlString("hw.targettype") ?? ""
        #if targetEnvironment(simulator)
        return "sim|\(osVersion)|\(machine)|\(model)|\(targetType)"
        #else
        return "\(osVersion)|\(machine)|\(model)|\(targetType)"
        #endif
    }

    private static func loadCached(fingerprint: String) -> DecoderCapabilities? {
        guard let dict = UserDefaults.standard.dictionary(forKey: cacheKey),
              let storedFingerprint = dict["f"] as? String,
              storedFingerprint == fingerprint,
              let hevc = dict["hevc"] as? Bool,
              let h264 = dict["h264"] as? Bool,
              let fullChroma = dict["fullChroma"] as? Bool,
              let hdr = dict["hdr"] as? Bool,
              let maxPixelRate = (dict["maxPixelRate"] as? NSNumber)?.int64Value,
              !hevc || maxPixelRate > 0
        else { return nil }
        return DecoderCapabilities(
            supportsHEVC: hevc,
            supportsH264: h264,
            supportsFullChroma: fullChroma,
            supportsHDR: hdr,
            maximumPixelRate: maxPixelRate
        )
    }

    private static func saveCached(
        fingerprint: String, hevc: Bool, h264: Bool, fullChroma: Bool, hdr: Bool, maxPixelRate: Int64
    ) {
        let dict: [String: Any] = [
            "f": fingerprint,
            "hevc": hevc,
            "h264": h264,
            "fullChroma": fullChroma,
            "hdr": hdr,
            "maxPixelRate": NSNumber(value: maxPixelRate),
        ]
        UserDefaults.standard.set(dict, forKey: cacheKey)
    }

    private static func isTransientVTError(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr
            || status == kVTVideoDecoderNotAvailableNowErr
            || status == kVTVideoDecoderMalfunctionErr
    }

    private static func decoderMaximumPixelRate() -> (rate: Int64, transientFailure: Bool) {
        let extensions = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["hvcC": maxPixelRateHVCC]] as CFDictionary
        var description: CMVideoFormatDescription?
        guard
            CMVideoFormatDescriptionCreate(
                allocator: nil, codecType: kCMVideoCodecType_HEVC, width: 3840, height: 2160,
                extensions: extensions, formatDescriptionOut: &description
            ) == noErr,
            let description
        else { return (0, false) }
        let (session, createStatus) = hardwareSession(description)
        guard let session else { return (0, isTransientVTError(createStatus)) }
        defer { VTDecompressionSessionInvalidate(session) }
        var value: Unmanaged<CFTypeRef>?
        let status = VTSessionCopyProperty(session, key: "MaxDecoderPixelRate" as CFString, allocator: nil, valueOut: &value)
        guard status == noErr,
            let number = value?.takeRetainedValue() as? NSNumber, number.int64Value > 0
        else { return (0, isTransientVTError(status)) }
        return (number.int64Value, false)
    }

    private static func decodesInHardware(parameterSets: [Data], frame: Data) -> (supported: Bool, transientFailure: Bool) {
        guard
            let description = try? VideoDecoder.makeFormatDescription(
                VideoFormat(codec: .hevc, parameterSets: parameterSets, bands: 1)),
            let sample = VideoDecoder.makeSampleBuffer(frame, time: .zero, format: description)
        else { return (false, false) }
        let (session, createStatus) = hardwareSession(description)
        guard let session else { return (false, isTransientVTError(createStatus)) }
        defer { VTDecompressionSessionInvalidate(session) }
        let decoded = LockedState(initialState: (succeeded: false, status: noErr))
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { cbStatus, _, imageBuffer, _, _ in
            let succeeded = cbStatus == noErr && imageBuffer != nil
            decoded.withLock {
                $0.succeeded = succeeded
                $0.status = cbStatus
            }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        let result = decoded.withLock { $0 }
        let transient = isTransientVTError(status) || isTransientVTError(result.status)
        return (status == noErr && result.succeeded, transient)
    }

    private static func hardwareSession(_ description: CMVideoFormatDescription) -> (VTDecompressionSession?, OSStatus) {
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description, decoderSpecification: hardwareSpecification as CFDictionary,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session
        )
        return (status == noErr ? session : nil, status)
    }
}
