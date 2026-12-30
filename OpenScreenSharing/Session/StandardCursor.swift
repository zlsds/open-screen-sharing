import Foundation

nonisolated enum StandardCursor: Equatable, Sendable {
    case arrow
    case contextualMenu
    case pointingHand
    case openHand
    case closedHand
    case dragLink
    case dragCopy
    case operationNotAllowed
    case iBeam
    case verticalIBeam
    case crosshair
    case zoomIn
    case zoomOut
    case resize(ResizeDirections)

    var isTextInput: Bool {
        self == .iBeam || self == .verticalIBeam
    }

    var isNonTextPointer: Bool {
        !isTextInput
    }

    static func isNonTextPointer(kind: StandardCursor?, hasCursor: Bool) -> Bool {
        if let kind {
            return kind.isNonTextPointer
        }
        return hasCursor
    }

    var diagnosticName: String {
        switch self {
        case .arrow: "arrow"
        case .contextualMenu: "contextualMenu"
        case .pointingHand: "pointingHand"
        case .openHand: "openHand"
        case .closedHand: "closedHand"
        case .dragLink: "dragLink"
        case .dragCopy: "dragCopy"
        case .operationNotAllowed: "operationNotAllowed"
        case .iBeam: "iBeam"
        case .verticalIBeam: "verticalIBeam"
        case .crosshair: "crosshair"
        case .zoomIn: "zoomIn"
        case .zoomOut: "zoomOut"
        case .resize: "resize"
        }
    }

    nonisolated struct ResizeDirections: OptionSet, Hashable, Sendable {
        let rawValue: UInt8

        static let up = ResizeDirections(rawValue: 1 << 0)
        static let down = ResizeDirections(rawValue: 1 << 1)
        static let left = ResizeDirections(rawValue: 1 << 2)
        static let right = ResizeDirections(rawValue: 1 << 3)
        static let upLeft = ResizeDirections(rawValue: 1 << 4)
        static let upRight = ResizeDirections(rawValue: 1 << 5)
        static let downLeft = ResizeDirections(rawValue: 1 << 6)
        static let downRight = ResizeDirections(rawValue: 1 << 7)
    }

    // Cursor images the Mac sends for the AppKit cursors of macOS 27.0.1 26A434: ScreensharingAgent passes the
    // CGSGetGlobalCursorData image and hotspot to screensharingd unscaled (ScreensharingAgent 756.36.5.2,
    // UUID DA1CD9BA-97A1-3758-B425-00FA34B428A3, sub_100029818 0x100029860..0x10002991c).
    private static let known: [UInt64: StandardCursor] = [
        0x550c_f3e1_2f82_e290: .arrow,
        0xa1d0_4e5d_7b36_38c1: .contextualMenu,
        0x794a_89c5_f925_811d: .pointingHand,
        0x5064_4df7_03aa_9698: .openHand,
        0xbee3_f9de_b429_0ac6: .closedHand,
        0xc45e_03a9_8e56_c597: .dragLink,
        0x404d_0f11_c243_6172: .dragCopy,
        0x95ad_88c4_cc9e_3d42: .operationNotAllowed,
        0x892a_7ece_621a_c8c5: .iBeam,
        0x9ae3_c16e_5e50_bde8: .verticalIBeam,
        0xbb6e_1a08_616b_a322: .crosshair,
        0x099f_7efb_ca83_ccba: .zoomIn,
        0x1343_3771_90e9_03aa: .zoomOut,
        0xd39b_94f8_38be_4e58: .resize(.left),
        0x42d8_bbc7_a95a_09ca: .resize(.right),
        0x95e8_7116_9704_c06d: .resize([.left, .right]),
        0xc462_9ef7_e72b_4692: .resize(.up),
        0xddef_b65d_0e8d_7aa3: .resize(.down),
        0x99fa_f011_b1d1_672a: .resize([.up, .down]),
        0xc272_dbe8_fb06_c3b0: .resize([.up, .down]),
        0x8d1c_c66a_b524_f521: .resize(.up),
        0x2168_3648_e46f_acfc: .resize(.down),
        0xbf87_b07e_efdd_81bf: .resize([.left, .right]),
        0x96f9_141f_df6a_48f0: .resize(.left),
        0x248f_9773_6835_ac0d: .resize(.right),
        0x36a3_3a21_5de7_2d90: .resize([.upLeft, .downRight]),
        0xe533_934d_212c_e831: .resize(.upLeft),
        0x1427_a75f_c243_7d9a: .resize(.downRight),
        0x8c24_bd91_dffa_9649: .resize([.upRight, .downLeft]),
        0x5764_40b0_b8e8_5e5b: .resize(.upRight),
        0x1653_1b30_a60c_ab6b: .resize(.downLeft),
        0x355b_7cb0_1599_7adc: .resize([.upLeft, .downRight]),
        0x6f4f_0072_c53c_6f0a: .resize([.upLeft, .downRight]),
        0xd739_435c_b04b_b4c2: .resize([.upRight, .downLeft]),
        0x7659_61df_f520_bfd4: .resize([.upRight, .downLeft]),
        // RDP pointer updates from Windows 11 26200 for the IDC_* cursors at desktop scale 200.
        0xb2f7_1b96_3f1e_d1e4: .arrow,
        0x067a_adb2_834f_6e3b: .iBeam,
        0xc5c5_8c55_5943_12a3: .crosshair,
        0x0813_db11_b868_f101: .pointingHand,
        0xa196_06bd_3c41_0ec1: .operationNotAllowed,
        0x8898_abd5_9d4e_c795: .resize([.upLeft, .downRight]),
        0x0155_8509_6f91_42dd: .resize([.upRight, .downLeft]),
        0xca86_7364_a1e8_0c4c: .resize([.left, .right]),
        0x42df_45dc_09d5_4621: .resize([.up, .down]),
        0x5047_ed4a_7be5_e306: .resize([.up, .down, .left, .right]),
    ]

    static func fingerprint(width: Int, height: Int, hotspotX: Int, hotspotY: Int, pixels: Data) -> UInt64? {
        guard width >= 0, height >= 0 else { return nil }
        let (count, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, count <= pixels.count / 4 else { return nil }

        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x100_0000_01b3
        // Keep the two little-endian bytes per field and the alpha/opaque-luma stream used by known.
        func mixField(_ value: Int) {
            hash = (hash ^ UInt64(value & 0xff)) &* prime
            hash = (hash ^ UInt64((value >> 8) & 0xff)) &* prime
        }
        mixField(width)
        mixField(height)
        mixField(hotspotX)
        mixField(hotspotY)
        guard count > 0 else { return hash }
        func mixPixel(_ word: UInt32) {
            let alpha = word >> 24
            hash = (hash ^ UInt64(alpha)) &* prime
            if alpha == 255 {
                let luma = (word & 0xff) + 2 * ((word >> 8) & 0xff) + ((word >> 16) & 0xff)
                hash = (hash ^ (luma >= 512 ? 1 : 0)) &* prime
            }
        }
        pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var pixel = bytes.baseAddress!
            // Transparent pixels mix a zero alpha byte each, regardless of their RGB bytes.
            let groupEnd = pixel + (count / 4) * 16
            while pixel != groupEnd {
                let first = UInt64(littleEndian: pixel.loadUnaligned(as: UInt64.self))
                let second = UInt64(littleEndian: (pixel + 8).loadUnaligned(as: UInt64.self))
                if (first | second) & 0xff00_0000_ff00_0000 == 0 {
                    hash &*= prime &* prime &* prime &* prime
                } else {
                    mixPixel(UInt32(truncatingIfNeeded: first))
                    mixPixel(UInt32(first >> 32))
                    mixPixel(UInt32(truncatingIfNeeded: second))
                    mixPixel(UInt32(second >> 32))
                }
                pixel += 16
            }
            for _ in 0..<(count % 4) {
                mixPixel(UInt32(littleEndian: pixel.loadUnaligned(as: UInt32.self)))
                pixel += 4
            }
        }
        return hash
    }

    static func identify(width: Int, height: Int, hotspotX: Int, hotspotY: Int, pixels: Data)
        -> (fingerprint: UInt64?, kind: StandardCursor?)
    {
        guard let fingerprint = fingerprint(width: width, height: height, hotspotX: hotspotX, hotspotY: hotspotY, pixels: pixels)
        else { return (nil, nil) }
        return (fingerprint, known[fingerprint] ?? inferKind(
            width: width, height: height, hotspotX: hotspotX, hotspotY: hotspotY, pixels: pixels))
    }

    static func inferKind(width: Int, height: Int, hotspotX: Int, hotspotY: Int, pixels: Data) -> StandardCursor? {
        guard (3...256).contains(width), (3...256).contains(height), (0..<width).contains(hotspotX),
            (0..<height).contains(hotspotY), pixels.count >= width * height * 4
        else { return nil }

        return pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            // Ignore faint shadows and antialiasing. Alpha is the fourth byte in the wire bitmap.
            let alpha = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self) + 3
            let rowStride = width * 4
            var minX = width, minY = height, maxX = -1, maxY = -1
            for y in 0..<height {
                let row = alpha + y * rowStride
                var left = 0
                while left < width, row[left * 4] < 128 { left += 1 }
                guard left < width else { continue }
                var right = width - 1
                while right > left, row[right * 4] < 128 { right -= 1 }
                minX = min(minX, left)
                maxX = max(maxX, right)
                minY = min(minY, y)
                maxY = y
            }
            let occupiedWidth = maxX - minX + 1
            let occupiedHeight = maxY - minY + 1
            let vertical = occupiedHeight >= occupiedWidth
            let length = vertical ? occupiedHeight : occupiedWidth
            let breadth = vertical ? occupiedWidth : occupiedHeight
            guard length >= 7, breadth >= 3, length * 3 >= breadth * 4,
                abs(2 * hotspotX - minX - maxX) <= max(3, occupiedWidth / 3),
                abs(2 * hotspotY - minY - maxY) <= max(3, occupiedHeight / 3)
            else { return nil }

            let first = alpha + minY * rowStride + minX * 4
            let along = vertical ? rowStride : 4
            let across = vertical ? 4 : rowStride
            let middle = (breadth - 1) / 2
            let endDepth = max(1, length / 8)
            let shaftInset = length / 4
            // Allow anti-aliased white outlines on Retina / Electron / Chrome / Terminal I-beams
            // (shaft up to 3/5 of serif breadth) while keeping the shaft centered and narrower than serifs.
            let maxShaftSpan = max((breadth + 1) / 2, (breadth * 3) / 5)
            // Both ends must reach both sides early. Pointed resize arrows flare farther in.
            var firstSerif = false
            var lastSerif = false
            for i in 0..<length {
                let line = first + i * along
                let inShaft = i >= shaftInset && i < length - shaftInset
                let nearStart = i < endDepth
                let nearEnd = i >= length - endDepth
                guard inShaft || nearStart || nearEnd else { continue }
                var left = breadth, right = -1
                for j in 0..<breadth where line[j * across] >= 128 {
                    left = min(left, j)
                    right = j
                }
                let hasCenter = breadth.isMultiple(of: 2)
                    ? (line[middle * across] >= 128 || line[(middle + 1) * across] >= 128)
                    : (line[middle * across] >= 128)
                let span = right - left + 1
                if (i == 0 || i == length - 1), hasCenter, span < (breadth + 1) / 2 { return nil }
                if inShaft {
                    guard hasCenter, span <= maxShaftSpan,
                        abs((left + right) - (breadth - 1)) <= max(2, breadth / 3)
                    else { return nil }
                } else if left <= breadth / 4, right >= breadth - 1 - breadth / 4 {
                    if nearStart { firstSerif = true }
                    if nearEnd { lastSerif = true }
                }
            }
            guard firstSerif, lastSerif else { return nil }
            return vertical ? .iBeam : .verticalIBeam
        }
    }

    init?(fingerprint: UInt64) {
        guard let cursor = Self.known[fingerprint] else { return nil }
        self = cursor
    }
}
