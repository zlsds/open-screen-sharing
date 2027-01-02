import CryptoKit
import Darwin
import Foundation
import Network
import Security

// MARK: - Wire Protocol Constants

nonisolated enum LiveAppsProtocol {
    static let domain = "oss-live-apps-v1"
    static let initBootChallenge = "init"
    static let noSessionLeaseID = "none"
    static let currentProtocolVersion = 1
    static let maxResponseBytes = 64 * 1024
    static let maxHeaderBytes = 8 * 1024
    static let maxHeaderCount = 64
    static let defaultRequestTimeoutSeconds: TimeInterval = 5.0
    static let revokeTimeoutSeconds: TimeInterval = 2.0
    static let defaultCacheTTLNanoseconds: UInt64 = 30 * 1_000_000_000
    static let defaultLeaseTTLSeconds = 180
    static let maxLeaseTTLSeconds = 300
    static let keychainService = "io.nekohasekai.screensharing.liveapps-client.v1"

    static let independentAccessDisclosure =
        "Independent App Access: Once paired, this device can list and switch running GUI apps on this Mac whenever it is unlocked and on the active console—independently of an active VNC session. Window titles, screen contents, and passwords are never accessed. You can forget this device locally at any time; to fully revoke it on the Mac host, run `live-apps-companion revoke <clientID>` on the Mac."
}

nonisolated enum LiveAppsPairingCopy {
    static let forgetActionTitle = "Forget This Device"
    static let forgetAccessibilityLabel = "Forget This Device Live Apps Pairing"
    static let forgetConfirmationTitle = "Forget This Device?"
    static let forgetDisclosure =
        "Removes this device’s saved pairing key and ends the active session lease. To fully revoke this device on the Mac host, run `live-apps-companion revoke <clientID>` on the Mac."
    static let partialDeleteWarning =
        "This device forgot the pairing locally, but one or more Keychain slots could not be deleted right now. The old key stays blocked and will not be reused."

    static func forgetDisclosure(clientID: String?) -> String {
        if let clientID, !clientID.isEmpty, LiveAppsEndpointValidator.isSafeToken(clientID) {
            return "Removes this device’s saved pairing key and ends the active session lease. To fully revoke this device on the Mac host, run `live-apps-companion revoke \(clientID)` on the Mac."
        }
        return forgetDisclosure
    }
}

nonisolated struct LiveAppsFetchResult: Equatable, Sendable {
    let apps: [LiveAppsAppSummary]
    let fetchedAtNs: UInt64
    let validUntilNs: UInt64
}

nonisolated struct LiveAppsViewDisplayState: Equatable, Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var apps: [LiveAppsAppSummary] = []
    private(set) var validUntilNs: UInt64?
    private(set) var lastClearReason: String?

    init() {}

    mutating func beginFetch() -> UInt64 {
        generation &+= 1
        apps = []
        validUntilNs = nil
        lastClearReason = "refresh"
        return generation
    }

    @discardableResult
    mutating func publish(
        _ result: LiveAppsFetchResult,
        forGeneration: UInt64,
        nowNs: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC)
    ) -> Bool {
        guard forGeneration == generation, nowNs < result.validUntilNs else {
            return false
        }
        apps = result.apps
        validUntilNs = result.validUntilNs
        lastClearReason = nil
        return true
    }

    @discardableResult
    mutating func expireIfNeeded(nowNs: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC)) -> Bool {
        guard let validUntilNs else { return false }
        guard nowNs >= validUntilNs else { return false }
        generation &+= 1
        apps = []
        self.validUntilNs = nil
        lastClearReason = "expired"
        return true
    }

    @discardableResult
    mutating func clear(reason: String) -> UInt64 {
        generation &+= 1
        apps = []
        validUntilNs = nil
        lastClearReason = reason
        return generation
    }

    func remainingSeconds(nowNs: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC)) -> TimeInterval? {
        guard let validUntilNs else { return nil }
        guard nowNs < validUntilNs else { return 0 }
        return Double(validUntilNs - nowNs) / 1_000_000_000.0
    }
}

nonisolated enum LiveAppsHeaders {
    static let protocolDomain = "X-OSS-Protocol-Domain"
    static let clientID = "X-OSS-Client-ID"
    static let hostID = "X-OSS-Host-ID"
    static let bootChallenge = "X-OSS-Boot-Challenge"
    static let sessionLease = "X-OSS-Session-Lease"
    static let timestampMs = "X-OSS-Timestamp-Ms"
    static let nonce = "X-OSS-Nonce"
    static let signature = "X-OSS-Signature"
    static let correlationID = "X-OSS-Correlation-ID"
}

// MARK: - Wire Models (exact match with Companion v4)

nonisolated struct LiveAppsAppSummary: Codable, Equatable, Identifiable, Sendable {
    let bundleID: String
    let displayName: String
    let active: Bool

    var id: String { bundleID }
}

nonisolated struct LiveAppsAppsResponse: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let hostID: String
    let capturedAt: String
    let correlationID: String?
    let apps: [LiveAppsAppSummary]

    init(
        protocolVersion: Int = LiveAppsProtocol.currentProtocolVersion,
        hostID: String,
        capturedAt: String,
        correlationID: String? = nil,
        apps: [LiveAppsAppSummary]
    ) {
        self.protocolVersion = protocolVersion
        self.hostID = hostID
        self.capturedAt = capturedAt
        self.correlationID = correlationID
        self.apps = apps
    }
}

nonisolated struct LiveAppsSessionChallengeResponse: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let bootChallenge: String
}

nonisolated struct LiveAppsSessionLeaseResponse: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let leaseID: String
    let bootChallenge: String
    let expiresInSeconds: Int
}

nonisolated struct LiveAppsSessionLeaseRevokeResponse: Codable, Equatable, Sendable {
    let revoked: Bool
}

nonisolated struct LiveAppsActivateAppRequest: Codable, Equatable, Sendable {
    let bundleID: String
}

nonisolated struct LiveAppsActivateAppResponse: Codable, Equatable, Sendable {
    let bundleID: String
    let activated: Bool
}

nonisolated struct LiveAppsPairRequest: Codable, Equatable, Sendable {
    let token: String
    let publicKeyBase64: String
    let label: String?
}

nonisolated struct LiveAppsPairResponse: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let clientID: String
    let hostID: String
    let serverSPKISHA256: String
    let listenHint: String
}

// MARK: - Errors (Zero Secret Leakage)

nonisolated enum LiveAppsClientError: Error, Equatable, Sendable, CustomStringConvertible {
    case notPaired
    case invalidEndpointHost
    case invalidPort
    case invalidSPKIFingerprint
    case invalidPairingCode
    case hostIDMismatch
    case screenLocked
    case sessionUnavailable
    case unauthorized
    case tlsPinMismatch
    case responseTooLarge(Int)
    case timeout
    case networkUnavailable
    case protocolMismatch
    case staleOrExpiredLease
    case correlationIDMismatch
    case invalidJSON
    case bundleNotAllowlisted
    case activationDenied
    case keychainFailure(OSStatus)
    case keychainStateCorrupted
    case unsupportedKeyAlgorithm

    var description: String {
        switch self {
        case .notPaired:
            return "Live Apps is not paired for this Mac."
        case .invalidEndpointHost:
            return "Enter a valid host or IP address."
        case .invalidPort:
            return "Enter a port between 1 and 65535."
        case .invalidSPKIFingerprint:
            return "Enter a 64-character hex SPKI SHA-256 fingerprint."
        case .invalidPairingCode:
            return "Enter the one-time pairing code."
        case .hostIDMismatch:
            return "The host ID did not match the expected Mac."
        case .screenLocked:
            return "Mac is locked or unavailable."
        case .sessionUnavailable:
            return "Connect to this Mac to refresh running apps."
        case .unauthorized:
            return "Mac is locked, unpaired, or unavailable."
        case .tlsPinMismatch:
            return "TLS certificate fingerprint did not match."
        case .responseTooLarge:
            return "Response exceeded the 64 KiB safety limit."
        case .timeout:
            return "Companion request timed out."
        case .networkUnavailable:
            return "Companion service is unreachable."
        case .protocolMismatch:
            return "Unexpected Companion protocol response."
        case .staleOrExpiredLease:
            return "Session changed before response arrived."
        case .correlationIDMismatch:
            return "Response correlation check failed."
        case .invalidJSON:
            return "Invalid Companion response payload."
        case .bundleNotAllowlisted:
            return "Refresh running apps before switching to this app."
        case .activationDenied:
            return "The Mac did not activate that app."
        case .keychainFailure(let status):
            return "Keychain error (\(status))."
        case .keychainStateCorrupted:
            return "Pairing metadata is unreadable; please forget and re-pair this Mac."
        case .unsupportedKeyAlgorithm:
            return "Unsupported server certificate key type."
        }
    }
}

// MARK: - Monotonic Time Source (iOS 15+ / macOS 14+)

nonisolated protocol LiveAppsMonotonicClock: Sendable {
    func nowNanoseconds() -> UInt64
}

nonisolated struct SystemLiveAppsMonotonicClock: LiveAppsMonotonicClock {
    init() {}

    func nowNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC)
    }
}

// MARK: - Validation Helpers

nonisolated enum LiveAppsEndpointValidator {
    static func normalizeSPKISHA256(_ raw: String) -> String? {
        let stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard stripped.count == 64, stripped.allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return stripped
    }

    static func normalizeHost(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        guard !trimmed.isEmpty, trimmed.utf8.count <= 253 else {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v <= 0x20 || v == 0x7F { return nil }
            switch scalar {
            case "/", "?", "#", "@", "\\", "%":
                return nil
            default:
                break
            }
        }
        return trimmed
    }

    static func parsePort(_ raw: String) -> UInt16? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = UInt16(trimmed), value >= 1
        else {
            return nil
        }
        return value
    }

    static func formatHostHeader(host: String, port: UInt16) -> String {
        if host.contains(":") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }

    static func normalizePairingCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 256 else {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return nil
            }
        }
        return trimmed
    }

    static func isSafeToken(_ value: String, minLen: Int = 1, maxLen: Int = 128) -> Bool {
        guard value.utf8.count >= minLen, value.utf8.count <= maxLen else { return false }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D || v == 0x5F || v == 0x2E || v == 0x3A
            if !ok { return false }
        }
        return true
    }

    static func isValidBundleID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 255 else { return false }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D || v == 0x2E || v == 0x5F
            if !ok { return false }
        }
        return value.contains(".")
    }
}

// MARK: - Crypto, Canonical Signing & TLS 1.3 SPKI Pinning

nonisolated enum LiveAppsCrypto {
    /// Fixed ASN.1 DER SubjectPublicKeyInfo header for EC P-256 (`id-ecPublicKey` + `prime256v1`).
    /// Exact match with Companion `TLSIdentityManager.p256SPKIHeader`.
    private static let p256SPKIHeader: [UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86,
        0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x08, 0x2A,
        0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03,
        0x42, 0x00,
    ]

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let defaultVerifyQueue = DispatchQueue(label: "oss.liveapps.client.tls-verify", qos: .userInitiated)

    private static func hexEncode<S: Sequence>(_ bytes: S, count: Int) -> String where S.Element == UInt8 {
        var utf8 = [UInt8](repeating: 0, count: count * 2)
        var offset = 0
        for byte in bytes {
            utf8[offset] = hexDigits[Int(byte >> 4)]
            utf8[offset + 1] = hexDigits[Int(byte & 0x0F)]
            offset += 2
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return hexEncode(digest, count: SHA256.byteCount)
    }

    /// Constant-time string comparison hashed through SHA-256 so length timing is flattened.
    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let lHash = Data(SHA256.hash(data: Data(lhs.utf8)))
        let rHash = Data(SHA256.hash(data: Data(rhs.utf8)))
        var diff: UInt8 = 0
        for i in 0..<lHash.count {
            diff |= lHash[i] ^ rHash[i]
        }
        return diff == 0
    }

    static func canonicalRequestString(
        protocolDomain: String = LiveAppsProtocol.domain,
        method: String,
        path: String,
        clientID: String,
        hostID: String,
        bootChallenge: String,
        sessionLeaseID: String,
        timestampMs: String,
        nonce: String,
        body: Data
    ) -> String {
        let bodyHash = sha256Hex(body)
        return [
            protocolDomain,
            method.uppercased(),
            path,
            clientID,
            hostID,
            bootChallenge,
            sessionLeaseID,
            timestampMs,
            nonce,
            bodyHash,
        ].joined(separator: "\n")
    }

    static func signedHeaders(
        privateKey: Curve25519.Signing.PrivateKey,
        protocolDomain: String = LiveAppsProtocol.domain,
        clientID: String,
        method: String,
        path: String,
        hostID: String,
        bootChallenge: String,
        sessionLeaseID: String,
        timestampMs: Int64,
        nonce: String,
        body: Data = Data(),
        correlationID: String? = nil
    ) throws -> [String: String] {
        let tsString = String(timestampMs)
        let canonical = canonicalRequestString(
            protocolDomain: protocolDomain,
            method: method,
            path: path,
            clientID: clientID,
            hostID: hostID,
            bootChallenge: bootChallenge,
            sessionLeaseID: sessionLeaseID,
            timestampMs: tsString,
            nonce: nonce,
            body: body
        )
        let signature = try privateKey.signature(for: Data(canonical.utf8))
        var headers: [String: String] = [
            LiveAppsHeaders.protocolDomain: protocolDomain,
            LiveAppsHeaders.clientID: clientID,
            LiveAppsHeaders.hostID: hostID,
            LiveAppsHeaders.bootChallenge: bootChallenge,
            LiveAppsHeaders.sessionLease: sessionLeaseID,
            LiveAppsHeaders.timestampMs: tsString,
            LiveAppsHeaders.nonce: nonce,
            LiveAppsHeaders.signature: signature.base64EncodedString(),
        ]
        if let correlationID {
            headers[LiveAppsHeaders.correlationID] = correlationID
        }
        return headers
    }

    static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        precondition(status == errSecSuccess, "CSPRNG failure")
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        precondition(status == errSecSuccess, "CSPRNG failure")
        return hexEncode(bytes, count: byteCount)
    }

    /// Computes lowercase hex SHA-256 over the DER-encoded SubjectPublicKeyInfo of a P-256 `SecCertificate`.
    static func spkiSHA256Hex(from certificate: SecCertificate) throws -> String {
        guard let publicKey = SecCertificateCopyKey(certificate),
              let cfAttrs = SecKeyCopyAttributes(publicKey) as? [CFString: Any],
              let keyType = cfAttrs[kSecAttrKeyType] as? String,
              keyType == (kSecAttrKeyTypeECSECPrimeRandom as String),
              let keySize = cfAttrs[kSecAttrKeySizeInBits] as? Int,
              keySize == 256,
              let externalData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              externalData.count == 65,
              externalData.first == 0x04
        else {
            throw LiveAppsClientError.unsupportedKeyAlgorithm
        }

        var spki = Data(p256SPKIHeader)
        spki.append(externalData)
        return sha256Hex(spki)
    }

    /// Creates TLS 1.3-only client options pinning the leaf certificate's SPKI SHA-256 fingerprint.
    static func makeTLS13PinnedClientOptions(
        expectedSPKISHA256: String,
        queue: DispatchQueue = defaultVerifyQueue,
        onVerifyResult: (@Sendable (Bool) -> Void)? = nil
    ) throws -> NWProtocolTLS.Options {
        guard let normalizedPin = LiveAppsEndpointValidator.normalizeSPKISHA256(expectedSPKISHA256) else {
            throw LiveAppsClientError.invalidSPKIFingerprint
        }
        let tlsOptions = NWProtocolTLS.Options()
        let secOptions = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(secOptions, .TLSv13)

        sec_protocol_options_set_verify_block(secOptions, { _, trust, completion in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first,
                  let actualSPKI = try? LiveAppsCrypto.spkiSHA256Hex(from: leaf)
            else {
                onVerifyResult?(false)
                completion(false)
                return
            }
            let matched = LiveAppsCrypto.constantTimeEqual(actualSPKI, normalizedPin)
            onVerifyResult?(matched)
            completion(matched)
        }, queue)

        return tlsOptions
    }
}

// MARK: - Incremental Streaming Byte Cap (<= 64 KiB)

nonisolated struct LiveAppsBoundedResponseBuffer: Sendable {
    let maxBytes: Int
    private var buffer = Data()
    private var rejected = false

    init(maxBytes: Int = LiveAppsProtocol.maxResponseBytes) {
        self.maxBytes = max(1, min(maxBytes, LiveAppsProtocol.maxResponseBytes))
    }

    var byteCount: Int { buffer.count }
    var isRejected: Bool { rejected }

    /// Appends `chunk` only if `buffer.count + chunk.count <= maxBytes`.
    /// Rejects immediately WITHOUT buffering the offending chunk, releases accumulated memory,
    /// latches `isRejected = true`, and throws `.responseTooLarge`.
    mutating func append(_ chunk: Data) throws {
        guard !rejected else {
            throw LiveAppsClientError.responseTooLarge(maxBytes + 1)
        }
        let (nextCount, overflow) = buffer.count.addingReportingOverflow(chunk.count)
        guard !overflow, nextCount <= maxBytes else {
            let attempted = overflow ? Int.max : nextCount
            rejected = true
            buffer.removeAll(keepingCapacity: false)
            throw LiveAppsClientError.responseTooLarge(attempted)
        }
        buffer.append(chunk)
    }

    func finalize() throws -> Data {
        guard !rejected else {
            throw LiveAppsClientError.responseTooLarge(maxBytes + 1)
        }
        return buffer
    }
}

// MARK: - Bounded Incremental HTTP/1.1 Response Parser

nonisolated struct LiveAppsRawHTTPResponse: Equatable, Sendable {
    let statusCode: Int
    let body: Data
    let negotiatedTLSVersion: tls_protocol_version_t?
}

nonisolated struct LiveAppsHTTPResponseParser: Sendable {
    private static let headerTerminator = Data("\r\n\r\n".utf8)

    let maxHeaderBytes: Int
    let maxBodyBytes: Int

    private var headerBuffer = Data()
    private var bodyBuffer: LiveAppsBoundedResponseBuffer
    private var headerParsed = false
    private(set) var statusCode: Int = 0
    private var declaredContentLength: Int?
    private(set) var serverRequestedClose = false

    var hasReceivedAnyBytes: Bool {
        headerParsed || !headerBuffer.isEmpty || bodyBuffer.byteCount > 0
    }

    var hasCompletedMessage: Bool {
        guard headerParsed, let declaredContentLength else { return false }
        return bodyBuffer.byteCount == declaredContentLength
    }

    var isReusableForKeepAlive: Bool {
        hasCompletedMessage && !serverRequestedClose
    }

    init(
        maxHeaderBytes: Int = LiveAppsProtocol.maxHeaderBytes,
        maxBodyBytes: Int = LiveAppsProtocol.maxResponseBytes
    ) {
        self.maxHeaderBytes = max(64, min(maxHeaderBytes, LiveAppsProtocol.maxHeaderBytes))
        self.maxBodyBytes = max(1, min(maxBodyBytes, LiveAppsProtocol.maxResponseBytes))
        self.bodyBuffer = LiveAppsBoundedResponseBuffer(maxBytes: self.maxBodyBytes)
    }

    mutating func feed(_ chunk: Data) throws {
        guard !chunk.isEmpty else { return }

        if headerParsed {
            if let declaredContentLength, bodyBuffer.byteCount + chunk.count > declaredContentLength {
                throw LiveAppsClientError.protocolMismatch
            }
            try bodyBuffer.append(chunk)
            return
        }

        headerBuffer.append(chunk)
        guard let separatorRange = headerBuffer.range(of: Self.headerTerminator) else {
            if headerBuffer.count > maxHeaderBytes {
                headerBuffer.removeAll(keepingCapacity: false)
                throw LiveAppsClientError.responseTooLarge(maxHeaderBytes + 1)
            }
            return
        }

        let headerBytes = headerBuffer.subdata(in: 0..<separatorRange.lowerBound)
        guard headerBytes.count <= maxHeaderBytes else {
            headerBuffer.removeAll(keepingCapacity: false)
            throw LiveAppsClientError.responseTooLarge(headerBytes.count)
        }
        let bodyRemainder = headerBuffer.subdata(in: separatorRange.upperBound..<headerBuffer.count)
        headerBuffer.removeAll(keepingCapacity: false)

        try parseHeaders(headerBytes)
        headerParsed = true

        if !bodyRemainder.isEmpty {
            if let declaredContentLength, bodyRemainder.count > declaredContentLength {
                throw LiveAppsClientError.protocolMismatch
            }
            try bodyBuffer.append(bodyRemainder)
        }
    }

    mutating func finalize(negotiatedTLSVersion: tls_protocol_version_t?) throws -> LiveAppsRawHTTPResponse {
        guard headerParsed else {
            throw LiveAppsClientError.protocolMismatch
        }
        let body = try bodyBuffer.finalize()
        if let declaredContentLength, body.count != declaredContentLength {
            throw LiveAppsClientError.protocolMismatch
        }
        return LiveAppsRawHTTPResponse(
            statusCode: statusCode,
            body: body,
            negotiatedTLSVersion: negotiatedTLSVersion
        )
    }

    private mutating func parseHeaders(_ data: Data) throws {
        guard let headerText = String(data: data, encoding: .utf8) else {
            throw LiveAppsClientError.protocolMismatch
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first, lines.count - 1 <= LiveAppsProtocol.maxHeaderCount else {
            throw LiveAppsClientError.protocolMismatch
        }
        let parts = statusLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count >= 2,
              parts[0].hasPrefix("HTTP/1."),
              let parsedStatus = Int(parts[1]),
              (100...599).contains(parsedStatus)
        else {
            throw LiveAppsClientError.protocolMismatch
        }
        statusCode = parsedStatus

        var seenContentLength: Int?
        var sawClose = false
        var sawKeepAlive = false
        var seenHeaders = Set<String>()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                throw LiveAppsClientError.protocolMismatch
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                throw LiveAppsClientError.protocolMismatch
            }
            if name == "transfer-encoding" {
                throw LiveAppsClientError.protocolMismatch
            }
            guard seenHeaders.insert(name).inserted else {
                throw LiveAppsClientError.protocolMismatch
            }
            if name == "content-length" {
                guard let len = Int(value), len >= 0 else {
                    throw LiveAppsClientError.protocolMismatch
                }
                if len > maxBodyBytes {
                    throw LiveAppsClientError.responseTooLarge(len)
                }
                seenContentLength = len
            } else if name == "connection" {
                for token in value.split(separator: ",") {
                    let normalized = token.trimmingCharacters(in: .whitespaces).lowercased()
                    if normalized == "close" {
                        sawClose = true
                    } else if normalized == "keep-alive" {
                        sawKeepAlive = true
                    }
                }
            }
        }
        declaredContentLength = seenContentLength
        let isHTTP10 = parts[0] == "HTTP/1.0"
        serverRequestedClose = sawClose || (isHTTP10 && !sawKeepAlive)
    }
}

// MARK: - Device-Only Keychain Store

nonisolated protocol LiveAppsKeychainBackend: Sendable {
    func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, data: Data?)
    func add(_ attributes: [CFString: Any]) -> OSStatus
    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus
    func delete(_ query: [CFString: Any]) -> OSStatus
}

nonisolated struct SystemLiveAppsKeychainBackend: LiveAppsKeychainBackend {
    init() {}

    func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, data: Data?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return (status, nil)
        }
        return (status, data)
    }

    func add(_ attributes: [CFString: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func delete(_ query: [CFString: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

nonisolated struct LiveAppsPairedHostSummary: Equatable, Sendable {
    let computerID: UUID
    let hostID: String
    let endpointHost: String
    let port: UInt16
    let serverSPKISHA256: String
    let clientID: String
}

/// Persisted per-computer pairing record. Private key material is redacted in all string descriptions.
nonisolated struct LiveAppsPairedHostRecord: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let computerID: UUID
    let hostID: String
    let endpointHost: String
    let port: UInt16
    let serverSPKISHA256: String
    let clientID: String
    let privateKeyRawRepresentation: Data

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        computerID: UUID,
        hostID: String,
        endpointHost: String,
        port: UInt16,
        serverSPKISHA256: String,
        clientID: String,
        privateKeyRawRepresentation: Data
    ) {
        self.schemaVersion = schemaVersion
        self.computerID = computerID
        self.hostID = hostID
        self.endpointHost = endpointHost
        self.port = port
        self.serverSPKISHA256 = serverSPKISHA256.lowercased()
        self.clientID = clientID
        self.privateKeyRawRepresentation = privateKeyRawRepresentation
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case computerID
        case hostID
        case endpointHost
        case port
        case serverSPKISHA256
        case clientID
        case privateKeyRawRepresentation
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSchema = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        guard decodedSchema == 0 || decodedSchema == Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "Unsupported schema version"
            )
        }
        self.schemaVersion = decodedSchema
        self.computerID = try container.decode(UUID.self, forKey: .computerID)
        self.hostID = try container.decode(String.self, forKey: .hostID)
        self.endpointHost = try container.decode(String.self, forKey: .endpointHost)
        self.port = try container.decode(UInt16.self, forKey: .port)
        self.serverSPKISHA256 = (try container.decode(String.self, forKey: .serverSPKISHA256)).lowercased()
        self.clientID = try container.decode(String.self, forKey: .clientID)
        self.privateKeyRawRepresentation = try container.decode(Data.self, forKey: .privateKeyRawRepresentation)
    }

    var isValid: Bool {
        (schemaVersion == 0 || schemaVersion == Self.currentSchemaVersion)
            && !hostID.isEmpty
            && LiveAppsEndpointValidator.isSafeToken(hostID)
            && LiveAppsEndpointValidator.normalizeHost(endpointHost) == endpointHost
            && port >= 1
            && LiveAppsEndpointValidator.normalizeSPKISHA256(serverSPKISHA256) == serverSPKISHA256
            && !clientID.isEmpty
            && LiveAppsEndpointValidator.isSafeToken(clientID)
            && privateKeyRawRepresentation.count == 32
            && (try? Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyRawRepresentation)) != nil
    }

    var summary: LiveAppsPairedHostSummary {
        LiveAppsPairedHostSummary(
            computerID: computerID,
            hostID: hostID,
            endpointHost: endpointHost,
            port: port,
            serverSPKISHA256: serverSPKISHA256,
            clientID: clientID
        )
    }

    func signingKey() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyRawRepresentation)
    }

    var description: String {
        "LiveAppsPairedHostRecord(computerID: \(computerID.uuidString), hostID: \(hostID), endpoint: \(endpointHost):\(port), spkiPrefix: \(String(serverSPKISHA256.prefix(8))), privateKey: [REDACTED])"
    }

    var debugDescription: String { description }
}

nonisolated struct LiveAppsActiveKeychainSlot: Codable, Equatable, Sendable {
    let revision: UInt64
    let dataProtection: Bool
    let epoch: UInt64
}

nonisolated struct LiveAppsKeychainState: Codable, Equatable, Sendable {
    var nextRevision: UInt64 = 1
    var activeSlots: [String: LiveAppsActiveKeychainSlot] = [:]
    var revokedComputerEpochs: [String: UInt64] = [:]
    var knownRevisions: [String: [UInt64]] = [:]
    var failClosedCorrupted: Bool = false

    static let corrupted = LiveAppsKeychainState(
        nextRevision: 1,
        activeSlots: [:],
        revokedComputerEpochs: [:],
        knownRevisions: [:],
        failClosedCorrupted: true
    )

    private enum CodingKeys: String, CodingKey {
        case nextRevision
        case activeSlots
        case revokedComputerEpochs
        case knownRevisions
        case failClosedCorrupted
    }

    init(
        nextRevision: UInt64 = 1,
        activeSlots: [String: LiveAppsActiveKeychainSlot] = [:],
        revokedComputerEpochs: [String: UInt64] = [:],
        knownRevisions: [String: [UInt64]] = [:],
        failClosedCorrupted: Bool = false
    ) {
        self.nextRevision = nextRevision
        self.activeSlots = activeSlots
        self.revokedComputerEpochs = revokedComputerEpochs
        self.knownRevisions = knownRevisions
        self.failClosedCorrupted = failClosedCorrupted
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedNextRevision = try container.decode(UInt64.self, forKey: .nextRevision)
        guard decodedNextRevision >= 1 else {
            throw DecodingError.dataCorruptedError(
                forKey: .nextRevision,
                in: container,
                debugDescription: "nextRevision must be >= 1"
            )
        }
        self.nextRevision = decodedNextRevision
        self.activeSlots = try container.decode([String: LiveAppsActiveKeychainSlot].self, forKey: .activeSlots)
        self.revokedComputerEpochs = try container.decode([String: UInt64].self, forKey: .revokedComputerEpochs)
        self.knownRevisions = try container.decodeIfPresent([String: [UInt64]].self, forKey: .knownRevisions) ?? [:]
        self.failClosedCorrupted = try container.decodeIfPresent(Bool.self, forKey: .failClosedCorrupted) ?? false
    }
}

nonisolated protocol LiveAppsKeychainStateStore: Sendable {
    var coordinatorKey: String { get }
    func loadState() -> LiveAppsKeychainState
    func saveState(_ state: LiveAppsKeychainState) -> Bool
}

extension LiveAppsKeychainStateStore {
    var coordinatorKey: String {
        if type(of: self) is AnyClass {
            return "obj:\(ObjectIdentifier(self as AnyObject))"
        }
        return "val:\(String(reflecting: Self.self))"
    }
}

nonisolated struct UserDefaultsLiveAppsKeychainStateStore: LiveAppsKeychainStateStore, @unchecked Sendable {
    static let defaultKey = "io.nekohasekai.screensharing.liveapps-client-state.v1"

    let userDefaults: UserDefaults
    let key: String

    init(
        userDefaults: UserDefaults = .standard,
        key: String = Self.defaultKey
    ) {
        self.userDefaults = userDefaults
        self.key = key
    }

    var coordinatorKey: String {
        "ud:\(ObjectIdentifier(userDefaults)):\(key)"
    }

    func loadState() -> LiveAppsKeychainState {
        guard let raw = userDefaults.object(forKey: key) else {
            return LiveAppsKeychainState()
        }
        guard let data = raw as? Data else {
            return .corrupted
        }
        do {
            return try JSONDecoder().decode(LiveAppsKeychainState.self, from: data)
        } catch {
            return .corrupted
        }
    }

    func saveState(_ state: LiveAppsKeychainState) -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(state)
            userDefaults.set(data, forKey: key)
            return true
        } catch {
            return false
        }
    }
}

nonisolated struct LiveAppsForgetResult: Equatable, Sendable {
    let deletedAny: Bool
    let allSlotsCleared: Bool
    let failedStatuses: [OSStatus]
}

nonisolated final class LiveAppsKeychainCoordinator: @unchecked Sendable {
    typealias InvalidationObserver = @Sendable (_ computerID: UUID, _ newEpoch: UInt64, _ isForget: Bool) -> Void

    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var coordinators: [String: LiveAppsKeychainCoordinator] = [:]

        func coordinator(for key: String) -> LiveAppsKeychainCoordinator {
            lock.withLock {
                if let existing = coordinators[key] {
                    return existing
                }
                let created = LiveAppsKeychainCoordinator()
                coordinators[key] = created
                return created
            }
        }
    }

    private static let registry = Registry()

    static func shared(stateStoreKey: String, service: String) -> LiveAppsKeychainCoordinator {
        registry.coordinator(for: "\(service)|\(stateStoreKey)")
    }

    private let lock = NSLock()
    private var credentialEpochs: [String: UInt64] = [:]
    private var revokedEpochs: [String: UInt64] = [:]
    private var observers: [UUID: InvalidationObserver] = [:]

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func currentEpochLocked(for uuid: String, state: LiveAppsKeychainState) -> UInt64 {
        let persisted = state.failClosedCorrupted
            ? 0
            : max(state.revokedComputerEpochs[uuid] ?? 0, state.activeSlots[uuid]?.epoch ?? 0)
        return max(persisted, credentialEpochs[uuid] ?? 0, revokedEpochs[uuid] ?? 0)
    }

    func revokedEpochLocked(for uuid: String, state: LiveAppsKeychainState) -> UInt64 {
        let persisted = state.failClosedCorrupted ? 0 : (state.revokedComputerEpochs[uuid] ?? 0)
        return max(persisted, revokedEpochs[uuid] ?? 0)
    }

    func recordSavedEpochLocked(for uuid: String, epoch: UInt64) {
        if epoch > (credentialEpochs[uuid] ?? 0) {
            credentialEpochs[uuid] = epoch
        }
    }

    func recordForgottenEpochLocked(for uuid: String, epoch: UInt64) {
        if epoch > (credentialEpochs[uuid] ?? 0) {
            credentialEpochs[uuid] = epoch
        }
        if epoch > (revokedEpochs[uuid] ?? 0) {
            revokedEpochs[uuid] = epoch
        }
    }

    func registerObserver(token: UUID, _ observer: @escaping InvalidationObserver) {
        lock.withLock {
            observers[token] = observer
        }
    }

    func unregisterObserver(token: UUID) {
        lock.withLock {
            _ = observers.removeValue(forKey: token)
        }
    }

    func snapshotObserversLocked() -> [InvalidationObserver] {
        Array(observers.values)
    }
}

nonisolated struct LiveAppsCompanionKeychainStore: Sendable {
    static let shared = LiveAppsCompanionKeychainStore()

    let backend: any LiveAppsKeychainBackend
    let stateStore: any LiveAppsKeychainStateStore
    let service: String
    let searchDataProtectionModes: [Bool]
    private let coordinator: LiveAppsKeychainCoordinator

    init(
        backend: any LiveAppsKeychainBackend = SystemLiveAppsKeychainBackend(),
        stateStore: any LiveAppsKeychainStateStore = UserDefaultsLiveAppsKeychainStateStore(),
        service: String = LiveAppsProtocol.keychainService,
        searchDataProtectionModes: [Bool] = Self.defaultDataProtectionModes()
    ) {
        self.backend = backend
        self.stateStore = stateStore
        self.service = service
        self.searchDataProtectionModes = searchDataProtectionModes.isEmpty ? [true] : searchDataProtectionModes
        self.coordinator = LiveAppsKeychainCoordinator.shared(
            stateStoreKey: stateStore.coordinatorKey,
            service: service
        )
    }

    func registerObserver(
        token: UUID,
        _ observer: @escaping LiveAppsKeychainCoordinator.InvalidationObserver
    ) {
        coordinator.registerObserver(token: token, observer)
    }

    func unregisterObserver(token: UUID) {
        coordinator.unregisterObserver(token: token)
    }

    func currentEpoch(for computerID: UUID) -> UInt64 {
        coordinator.withLock {
            let state = stateStore.loadState()
            return coordinator.currentEpochLocked(for: computerID.uuidString, state: state)
        }
    }

    func isEpochCurrent(_ expectedEpoch: UInt64, for computerID: UUID) -> Bool {
        coordinator.withLock {
            let state = stateStore.loadState()
            guard !state.failClosedCorrupted else {
                return false
            }
            return coordinator.currentEpochLocked(for: computerID.uuidString, state: state) == expectedEpoch
        }
    }

    static func defaultDataProtectionModes() -> [Bool] {
        #if os(macOS)
        return [true, false]
        #else
        return [true]
        #endif
    }

    static func legacyAccount(for computerID: UUID) -> String {
        "binding:\(computerID.uuidString)"
    }

    static func account(for computerID: UUID, revision: UInt64) -> String {
        "binding:\(computerID.uuidString):r\(revision)"
    }

    private static func parseRevision(from account: String, for computerID: UUID) -> UInt64? {
        let prefix = "binding:\(computerID.uuidString):r"
        guard account.hasPrefix(prefix) else { return nil }
        return UInt64(account.dropFirst(prefix.count))
    }

    private func baseQuery(account: String, dataProtection: Bool) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        #if os(macOS)
        if dataProtection {
            query[kSecUseDataProtectionKeychain] = true
        }
        #else
        _ = dataProtection
        #endif
        return query
    }

    @discardableResult
    func save(_ record: LiveAppsPairedHostRecord, expectedEpoch: UInt64? = nil) throws -> UInt64 {
        guard record.isValid else {
            throw LiveAppsClientError.invalidJSON
        }
        let (savedEpoch, observers) = try coordinator.withLock { () -> (UInt64, [LiveAppsKeychainCoordinator.InvalidationObserver]) in
            let epoch = try saveLocked(record, expectedEpoch: expectedEpoch)
            return (epoch, coordinator.snapshotObserversLocked())
        }
        for observer in observers {
            observer(record.computerID, savedEpoch, false)
        }
        return savedEpoch
    }

    private func saveLocked(_ record: LiveAppsPairedHostRecord, expectedEpoch: UInt64?) throws -> UInt64 {
        var state = stateStore.loadState()
        guard !state.failClosedCorrupted else {
            throw LiveAppsClientError.keychainStateCorrupted
        }
        let uuid = record.computerID.uuidString
        let currentMaxEpoch = coordinator.currentEpochLocked(for: uuid, state: state)
        if let expectedEpoch, currentMaxEpoch != expectedEpoch {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        guard state.nextRevision < UInt64.max else {
            throw LiveAppsClientError.keychainFailure(errSecIO)
        }
        let revision = max(state.nextRevision, 1)
        guard currentMaxEpoch < UInt64.max else {
            throw LiveAppsClientError.keychainFailure(errSecIO)
        }
        let nextEpoch = currentMaxEpoch + 1
        let upgraded = LiveAppsPairedHostRecord(
            schemaVersion: LiveAppsPairedHostRecord.currentSchemaVersion,
            computerID: record.computerID,
            hostID: record.hostID,
            endpointHost: record.endpointHost,
            port: record.port,
            serverSPKISHA256: record.serverSPKISHA256,
            clientID: record.clientID,
            privateKeyRawRepresentation: record.privateKeyRawRepresentation
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(upgraded)
        let newAccount = Self.account(for: record.computerID, revision: revision)

        var lastStatus: OSStatus = errSecMissingEntitlement
        var writtenDP: Bool?
        for dataProtection in searchDataProtectionModes {
            var addQuery = baseQuery(account: newAccount, dataProtection: dataProtection)
            addQuery[kSecValueData] = payload
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let status = backend.add(addQuery)
            if status == errSecSuccess {
                writtenDP = dataProtection
                break
            }
            lastStatus = status
            if status != errSecMissingEntitlement {
                break
            }
        }
        guard let writtenDataProtection = writtenDP else {
            throw LiveAppsClientError.keychainFailure(lastStatus)
        }

        let previousSlot = state.activeSlots[uuid]
        state.nextRevision = revision + 1
        state.activeSlots[uuid] = LiveAppsActiveKeychainSlot(
            revision: revision,
            dataProtection: writtenDataProtection,
            epoch: nextEpoch
        )
        var revs = Set(state.knownRevisions[uuid] ?? [])
        revs.insert(revision)
        if let previousSlot {
            revs.insert(previousSlot.revision)
        }
        state.knownRevisions[uuid] = Array(revs).sorted()

        guard stateStore.saveState(state) else {
            _ = backend.delete(baseQuery(account: newAccount, dataProtection: writtenDataProtection))
            throw LiveAppsClientError.keychainFailure(errSecIO)
        }
        coordinator.recordSavedEpochLocked(for: uuid, epoch: nextEpoch)

        // Best-effort cleanup of the previous active slot; it can never resurrect because activeSlots points to `revision`.
        if let previousSlot, previousSlot.revision != revision {
            let oldAccount = Self.account(for: record.computerID, revision: previousSlot.revision)
            var clearedOld = true
            for mode in searchDataProtectionModes {
                let status = backend.delete(baseQuery(account: oldAccount, dataProtection: mode))
                if status != errSecSuccess && status != errSecItemNotFound && status != errSecMissingEntitlement {
                    clearedOld = false
                }
            }
            if clearedOld {
                var refreshed = stateStore.loadState()
                if !refreshed.failClosedCorrupted, var tracked = refreshed.knownRevisions[uuid] {
                    tracked.removeAll { $0 == previousSlot.revision }
                    refreshed.knownRevisions[uuid] = tracked
                    _ = stateStore.saveState(refreshed)
                }
            }
        }
        return nextEpoch
    }

    /// Loads and strictly validates ONLY the single authoritative versioned pairing slot for `computerID`.
    /// Never falls back to another store or older revision. Fails closed on corrupted state or payload.
    func load(for computerID: UUID) throws -> LiveAppsPairedHostRecord? {
        try loadWithEpoch(for: computerID)?.record
    }

    /// Atomically loads the authoritative pairing record together with its current shared credential epoch.
    func loadWithEpoch(for computerID: UUID) throws -> (record: LiveAppsPairedHostRecord, epoch: UInt64)? {
        let outcome = try coordinator.withLock { () -> (result: (record: LiveAppsPairedHostRecord, epoch: UInt64)?, observers: [LiveAppsKeychainCoordinator.InvalidationObserver], upgradedEpoch: UInt64?) in
            let state = stateStore.loadState()
            guard !state.failClosedCorrupted else {
                throw LiveAppsClientError.keychainStateCorrupted
            }
            let uuid = computerID.uuidString
            guard let activeSlot = state.activeSlots[uuid] else {
                return (nil, [], nil)
            }
            let revokedEpoch = coordinator.revokedEpochLocked(for: uuid, state: state)
            guard activeSlot.epoch > revokedEpoch else {
                return (nil, [], nil)
            }

            let account = Self.account(for: computerID, revision: activeSlot.revision)
            var query = baseQuery(account: account, dataProtection: activeSlot.dataProtection)
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            let result = backend.copyMatching(query)
            if result.status == errSecItemNotFound {
                return (nil, [], nil)
            }
            guard result.status == errSecSuccess, let data = result.data else {
                throw LiveAppsClientError.keychainFailure(result.status)
            }
            let decoded: LiveAppsPairedHostRecord
            do {
                decoded = try JSONDecoder().decode(LiveAppsPairedHostRecord.self, from: data)
            } catch {
                throw LiveAppsClientError.invalidJSON
            }
            guard decoded.computerID == computerID, decoded.isValid else {
                throw LiveAppsClientError.invalidJSON
            }
            if decoded.schemaVersion == 0 {
                let upgraded = LiveAppsPairedHostRecord(
                    schemaVersion: LiveAppsPairedHostRecord.currentSchemaVersion,
                    computerID: decoded.computerID,
                    hostID: decoded.hostID,
                    endpointHost: decoded.endpointHost,
                    port: decoded.port,
                    serverSPKISHA256: decoded.serverSPKISHA256,
                    clientID: decoded.clientID,
                    privateKeyRawRepresentation: decoded.privateKeyRawRepresentation
                )
                if let newEpoch = try? saveLocked(upgraded, expectedEpoch: nil) {
                    return ((upgraded, newEpoch), coordinator.snapshotObserversLocked(), newEpoch)
                }
                return ((upgraded, coordinator.currentEpochLocked(for: uuid, state: state)), [], nil)
            }
            let epoch = coordinator.currentEpochLocked(for: uuid, state: state)
            return ((decoded, epoch), [], nil)
        }
        if let upgradedEpoch = outcome.upgradedEpoch {
            for observer in outcome.observers {
                observer(computerID, upgradedEpoch, false)
            }
        }
        return outcome.result
    }

    /// Tombstones `computerID` first (preventing resurrection even if delete fails),
    /// then deletes all matching `binding:<uuid>*` slots across both DP and legacy stores,
    /// all inside the shared cross-instance transaction lock before notifying all observers.
    @discardableResult
    func forget(for computerID: UUID) -> LiveAppsForgetResult {
        let (result, nextEpoch, observers) = coordinator.withLock { () -> (LiveAppsForgetResult, UInt64, [LiveAppsKeychainCoordinator.InvalidationObserver]) in
            let uuid = computerID.uuidString
            var state = stateStore.loadState()
            var failedStatuses: [OSStatus] = []
            var deletedAny = false

            let previousActiveSlot = state.activeSlots[uuid]
            let trackedRevs = state.knownRevisions[uuid] ?? []
            let currentMaxEpoch = coordinator.currentEpochLocked(for: uuid, state: state)
            let bumpedEpoch = currentMaxEpoch < UInt64.max ? currentMaxEpoch + 1 : UInt64.max
            coordinator.recordForgottenEpochLocked(for: uuid, epoch: bumpedEpoch)

            if state.failClosedCorrupted {
                failedStatuses.append(errSecDecode)
            } else {
                if currentMaxEpoch < UInt64.max {
                    state.revokedComputerEpochs[uuid] = bumpedEpoch
                }
                state.activeSlots.removeValue(forKey: uuid)
                if !stateStore.saveState(state) {
                    failedStatuses.append(errSecIO)
                }
            }

            var accountsToDelete = Set<String>()
            accountsToDelete.insert(Self.legacyAccount(for: computerID))
            if let activeRev = previousActiveSlot?.revision {
                accountsToDelete.insert(Self.account(for: computerID, revision: activeRev))
            }
            for rev in trackedRevs {
                accountsToDelete.insert(Self.account(for: computerID, revision: rev))
            }

            var survivingRevs = Set(trackedRevs)
            if let activeRev = previousActiveSlot?.revision {
                survivingRevs.insert(activeRev)
            }

            for account in accountsToDelete.sorted() {
                var accountHadError = false
                for dataProtection in searchDataProtectionModes {
                    let status = backend.delete(baseQuery(account: account, dataProtection: dataProtection))
                    if status == errSecSuccess {
                        deletedAny = true
                    } else if status != errSecItemNotFound && status != errSecMissingEntitlement {
                        failedStatuses.append(status)
                        accountHadError = true
                    }
                }
                if !accountHadError, let rev = Self.parseRevision(from: account, for: computerID) {
                    survivingRevs.remove(rev)
                }
            }

            if !state.failClosedCorrupted {
                let nextTracked = Array(survivingRevs).sorted()
                if nextTracked.isEmpty {
                    state.knownRevisions.removeValue(forKey: uuid)
                } else {
                    state.knownRevisions[uuid] = nextTracked
                }
                if !stateStore.saveState(state) && !failedStatuses.contains(errSecIO) {
                    failedStatuses.append(errSecIO)
                }
            }

            let forgetResult = LiveAppsForgetResult(
                deletedAny: deletedAny,
                allSlotsCleared: failedStatuses.isEmpty,
                failedStatuses: failedStatuses
            )
            return (forgetResult, bumpedEpoch, coordinator.snapshotObserversLocked())
        }

        for observer in observers {
            observer(computerID, nextEpoch, true)
        }
        return result
    }

    func isPaired(for computerID: UUID) -> Bool {
        (try? load(for: computerID)) != nil
    }
}

// MARK: - Monotonic Generation-Leased Client Session Cache

nonisolated struct LiveAppsCacheBinding: Equatable, Hashable, Sendable {
    let computerID: UUID
    let hostID: String
    let peerSPKISHA256: String
    let sessionScope: String

    init(computerID: UUID, hostID: String, peerSPKISHA256: String, sessionScope: String) {
        self.computerID = computerID
        self.hostID = hostID
        self.peerSPKISHA256 = peerSPKISHA256.lowercased()
        self.sessionScope = sessionScope
    }

    var isValid: Bool {
        !hostID.isEmpty && !peerSPKISHA256.isEmpty && !sessionScope.isEmpty
    }
}

nonisolated struct LiveAppsFetchLease: Equatable, Sendable {
    let generation: UInt64
    let scope: LiveAppsCacheBinding
    let expiresAtNs: UInt64
}

actor LiveAppsClientSessionCache {
    static let maxResponseBytes = LiveAppsProtocol.maxResponseBytes
    static let defaultMaxEntryAgeNs = LiveAppsProtocol.defaultCacheTTLNanoseconds

    private var sessionGeneration: UInt64 = 0
    private var activeScope: LiveAppsCacheBinding?
    private var activeLeaseExpiresAtNs: UInt64?
    private var cachedResponse: LiveAppsAppsResponse?
    private var cachedAtNs: UInt64?
    private let maxEntryAgeNs: UInt64
    private let clock: any LiveAppsMonotonicClock

    init(
        maxEntryAgeNs: UInt64 = LiveAppsClientSessionCache.defaultMaxEntryAgeNs,
        clock: any LiveAppsMonotonicClock = SystemLiveAppsMonotonicClock()
    ) {
        self.maxEntryAgeNs = maxEntryAgeNs
        self.clock = clock
    }

    var currentGeneration: UInt64 { sessionGeneration }
    var currentScope: LiveAppsCacheBinding? { activeScope }

    @discardableResult
    func beginSession(scope: LiveAppsCacheBinding, leaseExpiresAtNs: UInt64) -> UInt64 {
        sessionGeneration &+= 1
        cachedResponse = nil
        cachedAtNs = nil
        if scope.isValid, leaseExpiresAtNs > clock.nowNanoseconds() {
            activeScope = scope
            activeLeaseExpiresAtNs = leaseExpiresAtNs
        } else {
            activeScope = nil
            activeLeaseExpiresAtNs = nil
        }
        return sessionGeneration
    }

    func beginFetchLease(ttlSeconds: Int = LiveAppsProtocol.defaultLeaseTTLSeconds) -> LiveAppsFetchLease? {
        guard let activeScope, activeScope.isValid, let activeLeaseExpiresAtNs else {
            return nil
        }
        let clampedSeconds = UInt64(min(max(1, ttlSeconds), LiveAppsProtocol.maxLeaseTTLSeconds))
        let nowNs = clock.nowNanoseconds()
        guard nowNs < activeLeaseExpiresAtNs else {
            return nil
        }
        let (candidateExpiresAtNs, overflow) = nowNs.addingReportingOverflow(clampedSeconds * 1_000_000_000)
        let boundedByTTL = overflow ? UInt64.max : candidateExpiresAtNs
        let effectiveExpiresAtNs = min(boundedByTTL, activeLeaseExpiresAtNs)
        return LiveAppsFetchLease(
            generation: sessionGeneration,
            scope: activeScope,
            expiresAtNs: effectiveExpiresAtNs
        )
    }

    func decodeAndValidateResponse(
        data: Data,
        expectedProtocolVersion: Int = LiveAppsProtocol.currentProtocolVersion,
        expectedCorrelationID: String,
        lease: LiveAppsFetchLease,
        maxBytes: Int = LiveAppsClientSessionCache.maxResponseBytes
    ) throws -> LiveAppsAppsResponse {
        let effectiveMax = min(max(1, maxBytes), Self.maxResponseBytes)
        guard data.count <= effectiveMax else {
            throw LiveAppsClientError.responseTooLarge(data.count)
        }
        guard isLeaseFresh(lease) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let decoded: LiveAppsAppsResponse
        do {
            decoded = try JSONDecoder().decode(LiveAppsAppsResponse.self, from: data)
        } catch {
            throw LiveAppsClientError.invalidJSON
        }
        guard decoded.protocolVersion == expectedProtocolVersion else {
            throw LiveAppsClientError.protocolMismatch
        }
        guard decoded.hostID == lease.scope.hostID else {
            throw LiveAppsClientError.hostIDMismatch
        }
        guard !expectedCorrelationID.isEmpty,
              let actualCorr = decoded.correlationID,
              LiveAppsCrypto.constantTimeEqual(actualCorr, expectedCorrelationID)
        else {
            throw LiveAppsClientError.correlationIDMismatch
        }
        return decoded
    }

    @discardableResult
    func store(_ response: LiveAppsAppsResponse, lease: LiveAppsFetchLease) -> Bool {
        storeWithMetadata(response, lease: lease).stored
    }

    func storeWithMetadata(
        _ response: LiveAppsAppsResponse,
        lease: LiveAppsFetchLease
    ) -> (stored: Bool, fetchedAtNs: UInt64, validUntilNs: UInt64) {
        guard isLeaseFresh(lease) else {
            return (false, 0, 0)
        }
        guard response.hostID == lease.scope.hostID else {
            cachedResponse = nil
            cachedAtNs = nil
            return (false, 0, 0)
        }
        let fetchedAtNs = clock.nowNanoseconds()
        let (ttlDeadline, overflow) = fetchedAtNs.addingReportingOverflow(maxEntryAgeNs)
        let boundedByTTL = overflow ? UInt64.max : ttlDeadline
        let leaseCap = min(lease.expiresAtNs, activeLeaseExpiresAtNs ?? lease.expiresAtNs)
        let validUntilNs = min(boundedByTTL, leaseCap)
        guard fetchedAtNs < validUntilNs else {
            cachedResponse = nil
            cachedAtNs = nil
            return (false, 0, 0)
        }
        cachedResponse = response
        cachedAtNs = fetchedAtNs
        return (true, fetchedAtNs, validUntilNs)
    }

    func apps(for binding: LiveAppsCacheBinding) -> [LiveAppsAppSummary]? {
        evictIfExpired()
        guard let activeScope, activeScope == binding, let cachedResponse else {
            return nil
        }
        return cachedResponse.apps
    }

    func containsAllowlistedBundleID(_ bundleID: String, for binding: LiveAppsCacheBinding) -> Bool {
        guard let currentApps = apps(for: binding) else {
            return false
        }
        return currentApps.contains { $0.bundleID == bundleID }
    }

    var hasCachedData: Bool {
        evictIfExpired()
        return cachedResponse != nil
    }

    func handleDisconnect() { purgeAll() }

    func handleHostSwitch(to newBinding: LiveAppsCacheBinding?, leaseExpiresAtNs: UInt64? = nil) {
        sessionGeneration &+= 1
        cachedResponse = nil
        cachedAtNs = nil
        if let newBinding, newBinding.isValid, let leaseExpiresAtNs, leaseExpiresAtNs > clock.nowNanoseconds() {
            activeScope = newBinding
            activeLeaseExpiresAtNs = leaseExpiresAtNs
        } else {
            activeScope = nil
            activeLeaseExpiresAtNs = nil
        }
    }

    func handleScreenLock() { purgeAll() }
    func handleBackground() { purgeAll() }
    func purge() { purgeAll() }

    func purgeAll() {
        sessionGeneration &+= 1
        activeScope = nil
        activeLeaseExpiresAtNs = nil
        cachedResponse = nil
        cachedAtNs = nil
    }

    private func evictIfExpired() {
        guard cachedResponse != nil else { return }
        guard let cachedAt = cachedAtNs, let activeLeaseExpiresAtNs, maxEntryAgeNs > 0 else {
            cachedResponse = nil
            cachedAtNs = nil
            sessionGeneration &+= 1
            return
        }
        let nowNs = clock.nowNanoseconds()
        let withinAge = nowNs >= cachedAt && (nowNs - cachedAt) < maxEntryAgeNs
        let withinLease = nowNs < activeLeaseExpiresAtNs
        guard withinAge && withinLease else {
            cachedResponse = nil
            cachedAtNs = nil
            sessionGeneration &+= 1
            return
        }
    }

    private func isLeaseFresh(_ lease: LiveAppsFetchLease) -> Bool {
        guard lease.scope.isValid,
              let activeScope,
              let activeLeaseExpiresAtNs,
              lease.generation == sessionGeneration,
              lease.scope == activeScope
        else {
            return false
        }
        let nowNs = clock.nowNanoseconds()
        guard nowNs < activeLeaseExpiresAtNs, nowNs < lease.expiresAtNs else {
            return false
        }
        return true
    }
}

// MARK: - TLS 1.3 SPKI-Pinned Transport

nonisolated protocol LiveAppsHTTPTransport: Sendable {
    func send(
        endpointHost: String,
        port: UInt16,
        expectedSPKISHA256: String,
        method: String,
        path: String,
        headers: [String: String],
        body: Data,
        timeoutSeconds: TimeInterval
    ) async throws -> LiveAppsRawHTTPResponse
}

nonisolated final class LiveAppsNWConnectionTransport: LiveAppsHTTPTransport {
    private static let verifyQueue = DispatchQueue(label: "oss.liveapps.client.tls-verify", qos: .userInitiated)
    private static let ioQueue = DispatchQueue(label: "oss.liveapps.client.io", qos: .userInitiated)
    private let pool = IdleConnectionPool()

    init() {}

    func send(
        endpointHost: String,
        port: UInt16,
        expectedSPKISHA256: String,
        method: String,
        path: String,
        headers: [String: String],
        body: Data,
        timeoutSeconds: TimeInterval
    ) async throws -> LiveAppsRawHTTPResponse {
        guard let normalizedHost = LiveAppsEndpointValidator.normalizeHost(endpointHost) else {
            throw LiveAppsClientError.invalidEndpointHost
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port), port >= 1 else {
            throw LiveAppsClientError.invalidPort
        }
        guard let normalizedPin = LiveAppsEndpointValidator.normalizeSPKISHA256(expectedSPKISHA256) else {
            throw LiveAppsClientError.invalidSPKIFingerprint
        }

        let poolKey = PoolKey(host: normalizedHost, port: port, spkiPin: normalizedPin)
        let payload = Self.buildHTTP11Request(
            host: normalizedHost,
            port: port,
            method: method,
            path: path,
            headers: headers,
            body: body
        )
        let effectiveTimeout = max(0.05, timeoutSeconds)
        let overallDeadline = ProcessInfo.processInfo.systemUptime + effectiveTimeout

        if let pooled = pool.checkout(for: poolKey) {
            let state = TransportState()
            state.recordPinVerification(matched: true)
            state.recordTLSVersion(pooled.negotiatedTLS)
            do {
                return try await sendOnce(
                    connection: pooled.connection,
                    isPooled: true,
                    poolKey: poolKey,
                    payload: payload,
                    state: state,
                    timeoutSeconds: effectiveTimeout
                )
            } catch {
                let shouldRedial: Bool
                if Task.isCancelled || state.didPinFail || state.hasReceivedAnyBytes {
                    shouldRedial = false
                } else if let clientError = error as? LiveAppsClientError {
                    shouldRedial = clientError == .networkUnavailable || clientError == .protocolMismatch
                } else {
                    shouldRedial = false
                }
                guard shouldRedial else { throw error }
            }
        }

        let remainingTimeout = max(min(effectiveTimeout, 0.25), overallDeadline - ProcessInfo.processInfo.systemUptime)
        let state = TransportState()
        let verifyQueue = Self.verifyQueue
        let tlsOptions = try LiveAppsCrypto.makeTLS13PinnedClientOptions(
            expectedSPKISHA256: normalizedPin,
            queue: verifyQueue
        ) { matched in
            state.recordPinVerification(matched: matched)
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(1, Int(ceil(remainingTimeout)))
        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        // Bypass system HTTP/SOCKS proxies (e.g., Surge) for direct LAN/Tailscale companion probes.
        params.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(normalizedHost), port: nwPort, using: params)
        return try await sendOnce(
            connection: connection,
            isPooled: false,
            poolKey: poolKey,
            payload: payload,
            state: state,
            timeoutSeconds: remainingTimeout
        )
    }

    private func sendOnce(
        connection: NWConnection,
        isPooled: Bool,
        poolKey: PoolKey,
        payload: Data,
        state: TransportState,
        timeoutSeconds: TimeInterval
    ) async throws -> LiveAppsRawHTTPResponse {
        let ioQueue = Self.ioQueue
        let pool = self.pool
        state.attach(connection: connection)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard state.registerContinuation(continuation) else {
                    return
                }

                @Sendable func receiveNext() {
                    guard !state.isFinished else { return }
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            do {
                                try state.feed(data)
                            } catch {
                                state.finishError(error)
                                return
                            }
                        }
                        if state.hasCompletedMessage {
                            do {
                                let response = try state.finalizeResponse()
                                let canReuse = !isComplete && error == nil && state.isReusableForKeepAlive
                                state.finishSuccess(response, keepAlive: canReuse) { conn, tlsVersion in
                                    pool.park(connection: conn, negotiatedTLS: tlsVersion, for: poolKey, ioQueue: ioQueue)
                                }
                            } catch {
                                state.finishError(error)
                            }
                            return
                        }
                        if let error {
                            state.finishError(Self.mapNetworkError(error, state: state))
                            return
                        }
                        if isComplete {
                            do {
                                let response = try state.finalizeResponse()
                                state.finishSuccess(response, keepAlive: false)
                            } catch {
                                state.finishError(error)
                            }
                        } else {
                            receiveNext()
                        }
                    }
                }

                @Sendable func verifyTLSAndSend() {
                    // Defense in depth: confirm TLS 1.3 and SPKI pin BEFORE sending any HTTP bytes.
                    guard let meta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
                        state.finishError(LiveAppsClientError.tlsPinMismatch)
                        return
                    }
                    let negotiated = sec_protocol_metadata_get_negotiated_tls_protocol_version(meta.securityProtocolMetadata)
                    state.recordTLSVersion(negotiated)
                    guard negotiated == .TLSv13, state.isPinVerified else {
                        state.finishError(LiveAppsClientError.tlsPinMismatch)
                        return
                    }
                    connection.send(content: payload, completion: .contentProcessed { sendErr in
                        if let sendErr {
                            state.finishError(Self.mapNetworkError(sendErr, state: state))
                            return
                        }
                        receiveNext()
                    })
                }

                connection.stateUpdateHandler = { [weak connection] connState in
                    guard connection != nil else { return }
                    switch connState {
                    case .ready:
                        if !isPooled {
                            verifyTLSAndSend()
                        }
                    case .waiting(let err):
                        state.finishError(Self.mapNetworkError(err, state: state))
                    case .failed(let err):
                        state.finishError(Self.mapNetworkError(err, state: state))
                    case .cancelled:
                        state.finishError(state.cancellationError())
                    default:
                        break
                    }
                }

                let timeoutWork = DispatchWorkItem {
                    state.finishError(LiveAppsClientError.timeout)
                }
                guard state.setTimeoutWorkItem(timeoutWork) else {
                    connection.stateUpdateHandler = nil
                    return
                }
                ioQueue.asyncAfter(deadline: .now() + max(0.05, timeoutSeconds), execute: timeoutWork)
                if !state.isFinished {
                    if isPooled {
                        ioQueue.async {
                            guard !state.isFinished else { return }
                            verifyTLSAndSend()
                        }
                    } else {
                        connection.start(queue: ioQueue)
                    }
                }
            }
        } onCancel: {
            state.cancelConnection()
        }
    }

    private static func buildHTTP11Request(
        host: String,
        port: UInt16,
        method: String,
        path: String,
        headers: [String: String],
        body: Data
    ) -> Data {
        var lines = [
            "\(method.uppercased()) \(path) HTTP/1.1",
            "Host: \(LiveAppsEndpointValidator.formatHostHeader(host: host, port: port))",
        ]
        for (key, value) in headers {
            lines.append("\(key): \(value)")
        }
        if !body.isEmpty && !headers.keys.contains(where: { $0.lowercased() == "content-type" }) {
            lines.append("Content-Type: application/json")
        }
        lines.append("Content-Length: \(body.count)")
        lines.append("Connection: keep-alive")
        lines.append("")
        lines.append("")
        var requestData = Data(lines.joined(separator: "\r\n").utf8)
        requestData.append(body)
        return requestData
    }

    private static func mapNetworkError(_ error: NWError, state: TransportState) -> LiveAppsClientError {
        if state.didPinFail {
            return .tlsPinMismatch
        }
        if case .tls = error {
            return .tlsPinMismatch
        }
        return .networkUnavailable
    }

    private nonisolated struct PoolKey: Hashable, Sendable {
        let host: String
        let port: UInt16
        let spkiPin: String
    }

    private nonisolated final class IdleConnectionPool: @unchecked Sendable {
        private static let idleTTLSeconds: TimeInterval = 30.0
        private let lock = NSLock()
        private var slot: (
            id: UInt64,
            key: PoolKey,
            connection: NWConnection,
            negotiatedTLS: tls_protocol_version_t,
            expiresAt: TimeInterval,
            evictionWorkItem: DispatchWorkItem
        )?
        private var nextID: UInt64 = 0

        deinit {
            let old = lock.withLock { () -> (NWConnection, DispatchWorkItem)? in
                guard let current = slot else { return nil }
                slot = nil
                return (current.connection, current.evictionWorkItem)
            }
            old?.1.cancel()
            old?.0.stateUpdateHandler = nil
            old?.0.cancel()
        }

        func checkout(for key: PoolKey) -> (connection: NWConnection, negotiatedTLS: tls_protocol_version_t)? {
            let now = ProcessInfo.processInfo.systemUptime
            var expiredToCancel: (NWConnection, DispatchWorkItem)?
            let checkedOut: (NWConnection, tls_protocol_version_t, DispatchWorkItem)? = lock.withLock {
                guard let current = slot, current.key == key else { return nil }
                slot = nil
                if current.expiresAt <= now {
                    expiredToCancel = (current.connection, current.evictionWorkItem)
                    return nil
                }
                current.connection.stateUpdateHandler = nil
                return (current.connection, current.negotiatedTLS, current.evictionWorkItem)
            }
            if let expiredToCancel {
                expiredToCancel.1.cancel()
                expiredToCancel.0.stateUpdateHandler = nil
                expiredToCancel.0.cancel()
                return nil
            }
            guard let (conn, tlsVersion, timer) = checkedOut else { return nil }
            timer.cancel()
            return (conn, tlsVersion)
        }

        func park(
            connection: NWConnection,
            negotiatedTLS: tls_protocol_version_t,
            for key: PoolKey,
            ioQueue: DispatchQueue
        ) {
            let (workItem, evicted): (DispatchWorkItem, (NWConnection, DispatchWorkItem)?) = lock.withLock {
                nextID &+= 1
                let id = nextID
                let previous = slot.map { ($0.connection, $0.evictionWorkItem) }
                let item = DispatchWorkItem { [weak self] in
                    self?.evictIfMatching(id: id)
                }
                connection.stateUpdateHandler = { [weak self] connState in
                    switch connState {
                    case .failed, .cancelled, .waiting:
                        self?.evictIfMatching(id: id)
                    default:
                        break
                    }
                }
                slot = (
                    id: id,
                    key: key,
                    connection: connection,
                    negotiatedTLS: negotiatedTLS,
                    expiresAt: ProcessInfo.processInfo.systemUptime + Self.idleTTLSeconds,
                    evictionWorkItem: item
                )
                return (item, previous)
            }
            if let evicted {
                evicted.1.cancel()
                evicted.0.stateUpdateHandler = nil
                evicted.0.cancel()
            }
            ioQueue.asyncAfter(deadline: .now() + Self.idleTTLSeconds, execute: workItem)
        }

        private func evictIfMatching(id: UInt64) {
            let evicted = lock.withLock { () -> (NWConnection, DispatchWorkItem)? in
                guard let current = slot, current.id == id else { return nil }
                slot = nil
                return (current.connection, current.evictionWorkItem)
            }
            evicted?.1.cancel()
            evicted?.0.stateUpdateHandler = nil
            evicted?.0.cancel()
        }
    }

    private nonisolated final class TransportState: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var cancelled = false
        private var pinVerified = false
        private var pinFailed = false
        private var negotiatedTLS: tls_protocol_version_t?
        private var parser = LiveAppsHTTPResponseParser()
        private var connection: NWConnection?
        private var timeoutWorkItem: DispatchWorkItem?
        private var continuation: CheckedContinuation<LiveAppsRawHTTPResponse, Error>?

        var isFinished: Bool { lock.withLock { finished } }
        var isPinVerified: Bool { lock.withLock { pinVerified && !pinFailed } }
        var didPinFail: Bool { lock.withLock { pinFailed } }
        var hasReceivedAnyBytes: Bool { lock.withLock { parser.hasReceivedAnyBytes } }
        var hasCompletedMessage: Bool { lock.withLock { parser.hasCompletedMessage } }
        var isReusableForKeepAlive: Bool { lock.withLock { parser.isReusableForKeepAlive } }

        private func lockedCancellationError() -> Error {
            if pinFailed {
                return LiveAppsClientError.tlsPinMismatch
            }
            return cancelled ? CancellationError() : LiveAppsClientError.networkUnavailable
        }

        func attach(connection: NWConnection) {
            let shouldCancel = lock.withLock { () -> Bool in
                self.connection = connection
                return finished || cancelled
            }
            if shouldCancel {
                connection.cancel()
            }
        }

        func registerContinuation(_ continuation: CheckedContinuation<LiveAppsRawHTTPResponse, Error>) -> Bool {
            let immediateError: Error? = lock.withLock {
                if finished || cancelled {
                    finished = true
                    return lockedCancellationError()
                }
                self.continuation = continuation
                return nil
            }
            if let immediateError {
                continuation.resume(throwing: immediateError)
                return false
            }
            return true
        }

        func setTimeoutWorkItem(_ item: DispatchWorkItem) -> Bool {
            let shouldCancel = lock.withLock { () -> Bool in
                if finished || cancelled { return true }
                self.timeoutWorkItem = item
                return false
            }
            if shouldCancel {
                item.cancel()
                return false
            }
            return true
        }

        func recordPinVerification(matched: Bool) {
            lock.withLock {
                if matched {
                    pinVerified = true
                } else {
                    pinFailed = true
                    pinVerified = false
                }
            }
        }

        func recordTLSVersion(_ version: tls_protocol_version_t) {
            lock.withLock { negotiatedTLS = version }
        }

        func feed(_ chunk: Data) throws {
            try lock.withLock {
                try parser.feed(chunk)
            }
        }

        func finalizeResponse() throws -> LiveAppsRawHTTPResponse {
            try lock.withLock {
                try parser.finalize(negotiatedTLSVersion: negotiatedTLS)
            }
        }

        func finishSuccess(
            _ response: LiveAppsRawHTTPResponse,
            keepAlive: Bool = false,
            onKeepAlive: ((NWConnection, tls_protocol_version_t) -> Void)? = nil
        ) {
            let (conn, tlsVersion, item, cont) = lock.withLock {
                () -> (NWConnection?, tls_protocol_version_t?, DispatchWorkItem?, CheckedContinuation<LiveAppsRawHTTPResponse, Error>?) in
                guard !finished else { return (nil, nil, nil, nil) }
                finished = true
                let c = connection
                connection = nil
                let v = negotiatedTLS
                let t = timeoutWorkItem
                timeoutWorkItem = nil
                let k = continuation
                continuation = nil
                return (c, v, t, k)
            }
            item?.cancel()
            conn?.stateUpdateHandler = nil
            if keepAlive, let conn, let tlsVersion, let onKeepAlive {
                onKeepAlive(conn, tlsVersion)
            } else {
                conn?.cancel()
            }
            cont?.resume(returning: response)
        }

        func finishError(_ error: Error) {
            let (conn, item, cont) = lock.withLock {
                () -> (NWConnection?, DispatchWorkItem?, CheckedContinuation<LiveAppsRawHTTPResponse, Error>?) in
                guard !finished else { return (nil, nil, nil) }
                finished = true
                let c = connection
                connection = nil
                let t = timeoutWorkItem
                timeoutWorkItem = nil
                let k = continuation
                continuation = nil
                return (c, t, k)
            }
            item?.cancel()
            conn?.stateUpdateHandler = nil
            conn?.cancel()
            cont?.resume(throwing: error)
        }

        func cancelConnection() {
            let (conn, item, cont, error) = lock.withLock {
                () -> (NWConnection?, DispatchWorkItem?, CheckedContinuation<LiveAppsRawHTTPResponse, Error>?, Error?) in
                cancelled = true
                let c = connection
                connection = nil
                let t = timeoutWorkItem
                timeoutWorkItem = nil
                guard !finished else { return (c, t, nil, nil) }
                finished = true
                let k = continuation
                continuation = nil
                return (c, t, k, lockedCancellationError())
            }
            item?.cancel()
            conn?.stateUpdateHandler = nil
            conn?.cancel()
            if let cont, let error {
                cont.resume(throwing: error)
            }
        }

        func cancellationError() -> Error {
            lock.withLock {
                lockedCancellationError()
            }
        }
    }
}

// MARK: - Live Apps Companion Client Actor

nonisolated struct LiveAppsForgetPairingOutcome: Equatable, Sendable {
    let localResult: LiveAppsForgetResult
    let remoteLeaseEnded: Bool
}

actor LiveAppsCompanionClient {
    private struct ActiveLeaseContext: Sendable {
        let computerID: UUID
        let credentialEpoch: UInt64
        let hostID: String
        let endpointHost: String
        let port: UInt16
        let serverSPKISHA256: String
        let clientID: String
        let privateKeyRaw: Data
        let bootChallenge: String
        let leaseID: String
        let expiresAtNs: UInt64
        let binding: LiveAppsCacheBinding
    }

    private nonisolated final class InFlightCancellationHub: @unchecked Sendable {
        private struct Entry {
            let computerID: UUID?
            let cancel: @Sendable () -> Void
        }

        private let lock = NSLock()
        private var nextID: UInt64 = 0
        private var entries: [UInt64: Entry] = [:]

        func register(computerID: UUID?, cancel: @escaping @Sendable () -> Void) -> UInt64 {
            lock.withLock {
                nextID &+= 1
                entries[nextID] = Entry(computerID: computerID, cancel: cancel)
                return nextID
            }
        }

        func remove(id: UInt64) {
            lock.withLock {
                _ = entries.removeValue(forKey: id)
            }
        }

        func cancelAll() {
            let cancellers = lock.withLock { () -> [@Sendable () -> Void] in
                let list = entries.values.map(\.cancel)
                entries.removeAll()
                return list
            }
            for cancel in cancellers {
                cancel()
            }
        }

        func cancel(for computerID: UUID) {
            let cancellers = lock.withLock { () -> [@Sendable () -> Void] in
                var matched: [@Sendable () -> Void] = []
                for (id, entry) in entries where entry.computerID == computerID {
                    matched.append(entry.cancel)
                    entries.removeValue(forKey: id)
                }
                return matched
            }
            for cancel in cancellers {
                cancel()
            }
        }
    }

    let keychainStore: LiveAppsCompanionKeychainStore
    let transport: any LiveAppsHTTPTransport
    let clock: any LiveAppsMonotonicClock
    let cache: LiveAppsClientSessionCache
    let requestTimeoutSeconds: TimeInterval
    let revokeTimeoutSeconds: TimeInterval
    private let nowProvider: @Sendable () -> Date
    private let invalidationToken: UUID
    private let inFlightHub: InFlightCancellationHub

    private var lifecycleGeneration: UInt64 = 0
    private var activeLease: ActiveLeaseContext?
    private var sessionEpochs: [UUID: UInt64] = [:]
    private var leaseRevocationTasks: [Task<Void, Never>] = []

    init(
        keychainStore: LiveAppsCompanionKeychainStore = .shared,
        transport: any LiveAppsHTTPTransport = LiveAppsNWConnectionTransport(),
        clock: any LiveAppsMonotonicClock = SystemLiveAppsMonotonicClock(),
        cacheTTLNanoseconds: UInt64 = LiveAppsProtocol.defaultCacheTTLNanoseconds,
        requestTimeoutSeconds: TimeInterval = LiveAppsProtocol.defaultRequestTimeoutSeconds,
        revokeTimeoutSeconds: TimeInterval = LiveAppsProtocol.revokeTimeoutSeconds,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.keychainStore = keychainStore
        self.transport = transport
        self.clock = clock
        self.cache = LiveAppsClientSessionCache(maxEntryAgeNs: cacheTTLNanoseconds, clock: clock)
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.revokeTimeoutSeconds = revokeTimeoutSeconds
        self.nowProvider = nowProvider
        let token = UUID()
        self.invalidationToken = token
        let hub = InFlightCancellationHub()
        self.inFlightHub = hub
        keychainStore.registerObserver(token: token) { [weak self, hub] computerID, newEpoch, isForget in
            hub.cancel(for: computerID)
            guard let self else { return }
            Task {
                await self.handleExternalInvalidation(for: computerID, newEpoch: newEpoch, isForget: isForget)
            }
        }
    }

    deinit {
        keychainStore.unregisterObserver(token: invalidationToken)
        inFlightHub.cancelAll()
    }

    func pairedSummary(for computerID: UUID) throws -> LiveAppsPairedHostSummary? {
        try keychainStore.load(for: computerID)?.summary
    }

    func isPaired(for computerID: UUID) -> Bool {
        keychainStore.isPaired(for: computerID)
    }

    func cachedApps(for computerID: UUID) async -> [LiveAppsAppSummary]? {
        guard let activeLease, activeLease.computerID == computerID else {
            return nil
        }
        let opGen = lifecycleGeneration
        let opEpoch = activeLease.credentialEpoch
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            await invalidateSession(sendRemoteRevoke: false)
            return nil
        }
        let apps = await cache.apps(for: activeLease.binding)
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            if opGen == lifecycleGeneration {
                await invalidateSession(sendRemoteRevoke: false)
            }
            return nil
        }
        return apps
    }

    /// Explicit opt-in pairing over TLS 1.3 with strict leaf SPKI-SHA256 verification.
    @discardableResult
    func pair(
        computerID: UUID,
        endpointHost rawHost: String,
        port rawPort: String,
        serverSPKISHA256 rawSPKI: String,
        pairingCode rawCode: String,
        expectedHostID rawExpectedHostID: String? = nil,
        deviceLabel: String? = nil
    ) async throws -> LiveAppsPairedHostSummary {
        guard let host = LiveAppsEndpointValidator.normalizeHost(rawHost) else {
            throw LiveAppsClientError.invalidEndpointHost
        }
        guard let port = LiveAppsEndpointValidator.parsePort(rawPort) else {
            throw LiveAppsClientError.invalidPort
        }
        guard let spki = LiveAppsEndpointValidator.normalizeSPKISHA256(rawSPKI) else {
            throw LiveAppsClientError.invalidSPKIFingerprint
        }
        guard let code = LiveAppsEndpointValidator.normalizePairingCode(rawCode) else {
            throw LiveAppsClientError.invalidPairingCode
        }
        let expectedHostID = rawExpectedHostID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let expectedHostID, !expectedHostID.isEmpty, !LiveAppsEndpointValidator.isSafeToken(expectedHostID) {
            throw LiveAppsClientError.hostIDMismatch
        }

        let opGen = lifecycleGeneration
        let capturedEpoch = keychainStore.currentEpoch(for: computerID)
        sessionEpochs[computerID] = capturedEpoch
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKeyBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let reqBody = try JSONEncoder().encode(LiveAppsPairRequest(
            token: code,
            publicKeyBase64: publicKeyBase64,
            label: deviceLabel
        ))

        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: capturedEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let response = try await runTracked(for: computerID) { [transport, requestTimeoutSeconds] in
            try await transport.send(
                endpointHost: host,
                port: port,
                expectedSPKISHA256: spki,
                method: "POST",
                path: "/v1/pair",
                headers: ["Content-Type": "application/json"],
                body: reqBody,
                timeoutSeconds: requestTimeoutSeconds
            )
        }
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: capturedEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }

        guard response.statusCode == 200 else {
            if response.statusCode == 401 {
                throw LiveAppsClientError.unauthorized
            }
            throw LiveAppsClientError.protocolMismatch
        }
        let pairResponse: LiveAppsPairResponse
        do {
            pairResponse = try JSONDecoder().decode(LiveAppsPairResponse.self, from: response.body)
        } catch {
            throw LiveAppsClientError.invalidJSON
        }
        guard pairResponse.protocolVersion == LiveAppsProtocol.currentProtocolVersion,
              LiveAppsCrypto.constantTimeEqual(pairResponse.serverSPKISHA256.lowercased(), spki),
              LiveAppsEndpointValidator.isSafeToken(pairResponse.clientID),
              LiveAppsEndpointValidator.isSafeToken(pairResponse.hostID)
        else {
            throw LiveAppsClientError.protocolMismatch
        }
        if let expectedHostID, !expectedHostID.isEmpty,
           !LiveAppsCrypto.constantTimeEqual(pairResponse.hostID, expectedHostID) {
            throw LiveAppsClientError.hostIDMismatch
        }

        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: capturedEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let record = LiveAppsPairedHostRecord(
            computerID: computerID,
            hostID: pairResponse.hostID,
            endpointHost: host,
            port: port,
            serverSPKISHA256: spki,
            clientID: pairResponse.clientID,
            privateKeyRawRepresentation: privateKey.rawRepresentation
        )
        let savedEpoch = try keychainStore.save(record, expectedEpoch: capturedEpoch)
        sessionEpochs[computerID] = savedEpoch
        await invalidateSession(sendRemoteRevoke: false)
        return record.summary
    }

    /// Fetches live `.regular` running apps for `computerID`.
    /// Acquires a bootChallenge + server session lease if absent/expired/host-changed.
    func fetchApps(for computerID: UUID) async throws -> [LiveAppsAppSummary] {
        try await fetchAppsWithMetadata(for: computerID).apps
    }

    /// Fetches live `.regular` running apps along with the conservative monotonic validity deadline.
    func fetchAppsWithMetadata(for computerID: UUID) async throws -> LiveAppsFetchResult {
        guard let (record, opEpoch) = try keychainStore.loadWithEpoch(for: computerID) else {
            await invalidateSession(sendRemoteRevoke: false)
            throw LiveAppsClientError.notPaired
        }

        // If switching hosts/computers or credential epoch changed, invalidate prior session first.
        if let current = activeLease,
           (current.computerID != record.computerID
               || current.credentialEpoch != opEpoch
               || current.hostID != record.hostID
               || current.serverSPKISHA256 != record.serverSPKISHA256
               || current.endpointHost != record.endpointHost
               || current.port != record.port) {
            let canRevokeOld = current.computerID != record.computerID
                || current.credentialEpoch == opEpoch
            await invalidateSession(sendRemoteRevoke: canRevokeOld)
        }

        let opGen = lifecycleGeneration
        sessionEpochs[computerID] = opEpoch
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }

        let leaseContext = try await ensureActiveLease(for: record, opGen: opGen, expectedEpoch: opEpoch)
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        guard let fetchLease = await cache.beginFetchLease() else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let correlationID = LiveAppsCrypto.randomHex(byteCount: 16)
        let privateKey = try record.signingKey()
        let headers = try LiveAppsCrypto.signedHeaders(
            privateKey: privateKey,
            clientID: record.clientID,
            method: "GET",
            path: "/v1/apps",
            hostID: record.hostID,
            bootChallenge: leaseContext.bootChallenge,
            sessionLeaseID: leaseContext.leaseID,
            timestampMs: currentEpochMs(),
            nonce: LiveAppsCrypto.randomBase64URL(byteCount: 16),
            body: Data(),
            correlationID: correlationID
        )

        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let raw = try await runTracked(for: computerID) { [transport, requestTimeoutSeconds] in
            try await transport.send(
                endpointHost: record.endpointHost,
                port: record.port,
                expectedSPKISHA256: record.serverSPKISHA256,
                method: "GET",
                path: "/v1/apps",
                headers: headers,
                body: Data(),
                timeoutSeconds: requestTimeoutSeconds
            )
        }
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }

        if raw.statusCode == 401 {
            if opGen == lifecycleGeneration {
                await invalidateSession(sendRemoteRevoke: false)
            }
            throw LiveAppsClientError.unauthorized
        }
        guard raw.statusCode == 200 else {
            throw LiveAppsClientError.protocolMismatch
        }

        let decoded = try await cache.decodeAndValidateResponse(
            data: raw.body,
            expectedCorrelationID: correlationID,
            lease: fetchLease
        )
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let storeOutcome = await cache.storeWithMetadata(decoded, lease: fetchLease)
        guard storeOutcome.stored else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            await cache.purgeAll()
            throw LiveAppsClientError.staleOrExpiredLease
        }
        return LiveAppsFetchResult(
            apps: decoded.apps,
            fetchedAtNs: storeOutcome.fetchedAtNs,
            validUntilNs: storeOutcome.validUntilNs
        )
    }

    /// Activates an allowlisted running app present in the current non-expired live `apps` response.
    /// Rejects non-allowlisted bundle IDs locally WITHOUT issuing any network request.
    @discardableResult
    func activateApp(bundleID: String, for computerID: UUID) async throws -> Bool {
        let opGen = lifecycleGeneration
        guard LiveAppsEndpointValidator.isValidBundleID(bundleID),
              let leaseContext = activeLease,
              leaseContext.computerID == computerID,
              clock.nowNanoseconds() < leaseContext.expiresAtNs,
              keychainStore.isEpochCurrent(leaseContext.credentialEpoch, for: computerID),
              await cache.containsAllowlistedBundleID(bundleID, for: leaseContext.binding)
        else {
            if let leaseContext = activeLease,
               leaseContext.computerID == computerID,
               !keychainStore.isEpochCurrent(leaseContext.credentialEpoch, for: computerID) {
                await invalidateSession(sendRemoteRevoke: false)
                throw LiveAppsClientError.staleOrExpiredLease
            }
            throw LiveAppsClientError.bundleNotAllowlisted
        }
        let opEpoch = leaseContext.credentialEpoch
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch),
              let currentLease = activeLease,
              currentLease.binding == leaseContext.binding,
              currentLease.credentialEpoch == opEpoch,
              clock.nowNanoseconds() < currentLease.expiresAtNs
        else {
            throw LiveAppsClientError.staleOrExpiredLease
        }

        guard let (record, recordEpoch) = try keychainStore.loadWithEpoch(for: computerID),
              record.hostID == leaseContext.hostID,
              record.serverSPKISHA256 == leaseContext.serverSPKISHA256,
              recordEpoch == opEpoch
        else {
            if opGen == lifecycleGeneration {
                await invalidateSession(sendRemoteRevoke: false)
            }
            throw LiveAppsClientError.notPaired
        }

        let body = try JSONEncoder().encode(LiveAppsActivateAppRequest(bundleID: bundleID))
        let privateKey = try record.signingKey()
        var headers = try LiveAppsCrypto.signedHeaders(
            privateKey: privateKey,
            clientID: record.clientID,
            method: "POST",
            path: "/v1/apps/activate",
            hostID: record.hostID,
            bootChallenge: leaseContext.bootChallenge,
            sessionLeaseID: leaseContext.leaseID,
            timestampMs: currentEpochMs(),
            nonce: LiveAppsCrypto.randomBase64URL(byteCount: 16),
            body: body
        )
        headers["Content-Type"] = "application/json"
        let requestHeaders = headers

        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let raw = try await runTracked(for: computerID) { [transport, requestTimeoutSeconds] in
            try await transport.send(
                endpointHost: record.endpointHost,
                port: record.port,
                expectedSPKISHA256: record.serverSPKISHA256,
                method: "POST",
                path: "/v1/apps/activate",
                headers: requestHeaders,
                body: body,
                timeoutSeconds: requestTimeoutSeconds
            )
        }
        guard isOperationCurrent(opGen, computerID: computerID, expectedEpoch: opEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }

        if raw.statusCode == 401 {
            if opGen == lifecycleGeneration {
                await invalidateSession(sendRemoteRevoke: false)
            }
            throw LiveAppsClientError.unauthorized
        }
        guard raw.statusCode == 200 else {
            throw LiveAppsClientError.protocolMismatch
        }
        let result: LiveAppsActivateAppResponse
        do {
            result = try JSONDecoder().decode(LiveAppsActivateAppResponse.self, from: raw.body)
        } catch {
            throw LiveAppsClientError.invalidJSON
        }
        guard result.bundleID == bundleID else {
            throw LiveAppsClientError.protocolMismatch
        }
        if !result.activated {
            throw LiveAppsClientError.activationDenied
        }
        return true
    }

    /// Immediately bumps `lifecycleGeneration`, cancels all in-flight tasks, purges cached apps,
    /// clears the active lease, and fires a best-effort short-timeout `DELETE /v1/session/lease`.
    func invalidateSession(sendRemoteRevoke: Bool = true) async {
        lifecycleGeneration &+= 1
        let leaseToRevoke = activeLease
        activeLease = nil
        sessionEpochs.removeAll()
        inFlightHub.cancelAll()
        await cache.purgeAll()

        if sendRemoteRevoke, let leaseToRevoke,
           keychainStore.isEpochCurrent(leaseToRevoke.credentialEpoch, for: leaseToRevoke.computerID) {
            scheduleBestEffortLeaseRevoke(leaseToRevoke)
        }
    }

    private func handleExternalInvalidation(for computerID: UUID, newEpoch: UInt64, isForget: Bool) async {
        if let activeLease, activeLease.computerID == computerID, activeLease.credentialEpoch < newEpoch {
            lifecycleGeneration &+= 1
            self.activeLease = nil
            sessionEpochs.removeValue(forKey: computerID)
            inFlightHub.cancel(for: computerID)
            await cache.purgeAll()
        } else if let trackedEpoch = sessionEpochs[computerID], trackedEpoch < newEpoch {
            lifecycleGeneration &+= 1
            sessionEpochs.removeValue(forKey: computerID)
            inFlightHub.cancel(for: computerID)
            await cache.purgeAll()
        } else if isForget, activeLease?.computerID == computerID {
            lifecycleGeneration &+= 1
            self.activeLease = nil
            sessionEpochs.removeValue(forKey: computerID)
            inFlightHub.cancel(for: computerID)
            await cache.purgeAll()
        }
    }

    /// Atomically bumps the shared per-computer credential epoch, removes/tombstones local pairing state,
    /// cancels all in-flight work and invalidates all sibling client instances for `computerID`
    /// BEFORE any `await` or network call, purges local cache, and sends best-effort `DELETE /v1/session/lease`.
    /// Note: This does NOT revoke this device from the Mac host's pairing registry.
    func forgetPairing(for computerID: UUID) async -> LiveAppsForgetPairingOutcome {
        lifecycleGeneration &+= 1
        let leaseToRevoke = activeLease?.computerID == computerID ? activeLease : nil
        if leaseToRevoke != nil {
            activeLease = nil
        }
        sessionEpochs.removeValue(forKey: computerID)
        inFlightHub.cancelAll()
        let localResult = keychainStore.forget(for: computerID)
        await cache.purgeAll()

        var remoteLeaseEnded = false
        if let leaseToRevoke {
            remoteLeaseEnded = await Self.sendBestEffortLeaseRevoke(
                lease: leaseToRevoke,
                transport: transport,
                timeoutSeconds: revokeTimeoutSeconds,
                nowProvider: nowProvider
            )
        }

        return LiveAppsForgetPairingOutcome(localResult: localResult, remoteLeaseEnded: remoteLeaseEnded)
    }

    private func isOperationCurrent(_ opGen: UInt64, computerID: UUID, expectedEpoch: UInt64) -> Bool {
        opGen == lifecycleGeneration
            && !Task.isCancelled
            && keychainStore.isEpochCurrent(expectedEpoch, for: computerID)
    }

    private func scheduleBestEffortLeaseRevoke(_ lease: ActiveLeaseContext) {
        let revokeTask = Task<Void, Never> { [transport, revokeTimeoutSeconds, nowProvider] in
            _ = await Self.sendBestEffortLeaseRevoke(
                lease: lease,
                transport: transport,
                timeoutSeconds: revokeTimeoutSeconds,
                nowProvider: nowProvider
            )
        }
        leaseRevocationTasks.append(revokeTask)
        if leaseRevocationTasks.count > 8 {
            leaseRevocationTasks.removeFirst(leaseRevocationTasks.count - 8)
        }
    }

    private func ensureActiveLease(
        for record: LiveAppsPairedHostRecord,
        opGen: UInt64,
        expectedEpoch: UInt64
    ) async throws -> ActiveLeaseContext {
        guard isOperationCurrent(opGen, computerID: record.computerID, expectedEpoch: expectedEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let nowNs = clock.nowNanoseconds()
        if let activeLease,
           activeLease.computerID == record.computerID,
           activeLease.credentialEpoch == expectedEpoch,
           activeLease.hostID == record.hostID,
           activeLease.serverSPKISHA256 == record.serverSPKISHA256,
           nowNs < activeLease.expiresAtNs {
            return activeLease
        }

        let privateKey = try record.signingKey()

        // 1. POST /v1/session/challenge
        let challengeHeaders = try LiveAppsCrypto.signedHeaders(
            privateKey: privateKey,
            clientID: record.clientID,
            method: "POST",
            path: "/v1/session/challenge",
            hostID: record.hostID,
            bootChallenge: LiveAppsProtocol.initBootChallenge,
            sessionLeaseID: LiveAppsProtocol.noSessionLeaseID,
            timestampMs: currentEpochMs(),
            nonce: LiveAppsCrypto.randomBase64URL(byteCount: 16),
            body: Data()
        )
        guard isOperationCurrent(opGen, computerID: record.computerID, expectedEpoch: expectedEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let challengeRaw = try await runTracked(for: record.computerID) { [transport, requestTimeoutSeconds] in
            try await transport.send(
                endpointHost: record.endpointHost,
                port: record.port,
                expectedSPKISHA256: record.serverSPKISHA256,
                method: "POST",
                path: "/v1/session/challenge",
                headers: challengeHeaders,
                body: Data(),
                timeoutSeconds: requestTimeoutSeconds
            )
        }
        guard isOperationCurrent(opGen, computerID: record.computerID, expectedEpoch: expectedEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        if challengeRaw.statusCode == 401 {
            throw LiveAppsClientError.unauthorized
        }
        guard challengeRaw.statusCode == 200 else {
            throw LiveAppsClientError.protocolMismatch
        }
        let challengeResp: LiveAppsSessionChallengeResponse
        do {
            challengeResp = try JSONDecoder().decode(LiveAppsSessionChallengeResponse.self, from: challengeRaw.body)
        } catch {
            throw LiveAppsClientError.invalidJSON
        }
        guard challengeResp.protocolVersion == LiveAppsProtocol.currentProtocolVersion,
              LiveAppsEndpointValidator.isSafeToken(challengeResp.bootChallenge)
        else {
            throw LiveAppsClientError.protocolMismatch
        }

        // 2. POST /v1/session/lease
        guard isOperationCurrent(opGen, computerID: record.computerID, expectedEpoch: expectedEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        let leaseHeaders = try LiveAppsCrypto.signedHeaders(
            privateKey: privateKey,
            clientID: record.clientID,
            method: "POST",
            path: "/v1/session/lease",
            hostID: record.hostID,
            bootChallenge: challengeResp.bootChallenge,
            sessionLeaseID: LiveAppsProtocol.noSessionLeaseID,
            timestampMs: currentEpochMs(),
            nonce: LiveAppsCrypto.randomBase64URL(byteCount: 16),
            body: Data()
        )
        // Capture monotonic start time BEFORE sending so network RTT shrinks the client window conservatively.
        let leaseRequestStartedAtNs = clock.nowNanoseconds()
        let leaseRaw = try await runTracked(for: record.computerID) { [transport, requestTimeoutSeconds] in
            try await transport.send(
                endpointHost: record.endpointHost,
                port: record.port,
                expectedSPKISHA256: record.serverSPKISHA256,
                method: "POST",
                path: "/v1/session/lease",
                headers: leaseHeaders,
                body: Data(),
                timeoutSeconds: requestTimeoutSeconds
            )
        }
        if leaseRaw.statusCode == 200 {
            let leaseResp: LiveAppsSessionLeaseResponse
            do {
                leaseResp = try JSONDecoder().decode(LiveAppsSessionLeaseResponse.self, from: leaseRaw.body)
            } catch {
                guard isOperationCurrent(opGen, computerID: record.computerID, expectedEpoch: expectedEpoch) else {
                    throw LiveAppsClientError.staleOrExpiredLease
                }
                throw LiveAppsClientError.invalidJSON
            }
            guard leaseResp.protocolVersion == LiveAppsProtocol.currentProtocolVersion,
                  LiveAppsEndpointValidator.isSafeToken(leaseResp.leaseID),
                  LiveAppsCrypto.constantTimeEqual(leaseResp.bootChallenge, challengeResp.bootChallenge),
                  leaseResp.expiresInSeconds > 0
            else {
                guard isOperationCurrent(opGen, computerID: record.computerID, expectedEpoch: expectedEpoch) else {
                    throw LiveAppsClientError.staleOrExpiredLease
                }
                throw LiveAppsClientError.protocolMismatch
            }

            let clampedSeconds = UInt64(min(leaseResp.expiresInSeconds, LiveAppsProtocol.maxLeaseTTLSeconds))
            let (expiresAtNs, overflow) = leaseRequestStartedAtNs.addingReportingOverflow(clampedSeconds * 1_000_000_000)
            let effectiveLeaseExpiresAtNs = overflow ? UInt64.max : expiresAtNs
            let binding = LiveAppsCacheBinding(
                computerID: record.computerID,
                hostID: record.hostID,
                peerSPKISHA256: record.serverSPKISHA256,
                sessionScope: leaseResp.leaseID
            )
            let context = ActiveLeaseContext(
                computerID: record.computerID,
                credentialEpoch: expectedEpoch,
                hostID: record.hostID,
                endpointHost: record.endpointHost,
                port: record.port,
                serverSPKISHA256: record.serverSPKISHA256,
                clientID: record.clientID,
                privateKeyRaw: record.privateKeyRawRepresentation,
                bootChallenge: challengeResp.bootChallenge,
                leaseID: leaseResp.leaseID,
                expiresAtNs: effectiveLeaseExpiresAtNs,
                binding: binding
            )

            guard isOperationCurrent(opGen, computerID: record.computerID, expectedEpoch: expectedEpoch),
                  clock.nowNanoseconds() < effectiveLeaseExpiresAtNs
            else {
                if keychainStore.isEpochCurrent(expectedEpoch, for: record.computerID) {
                    scheduleBestEffortLeaseRevoke(context)
                }
                throw LiveAppsClientError.staleOrExpiredLease
            }
            await cache.beginSession(scope: binding, leaseExpiresAtNs: effectiveLeaseExpiresAtNs)
            guard isOperationCurrent(opGen, computerID: record.computerID, expectedEpoch: expectedEpoch),
                  clock.nowNanoseconds() < effectiveLeaseExpiresAtNs
            else {
                await cache.purgeAll()
                if keychainStore.isEpochCurrent(expectedEpoch, for: record.computerID) {
                    scheduleBestEffortLeaseRevoke(context)
                }
                throw LiveAppsClientError.staleOrExpiredLease
            }
            activeLease = context
            return context
        }

        guard isOperationCurrent(opGen, computerID: record.computerID, expectedEpoch: expectedEpoch) else {
            throw LiveAppsClientError.staleOrExpiredLease
        }
        if leaseRaw.statusCode == 401 {
            throw LiveAppsClientError.unauthorized
        }
        throw LiveAppsClientError.protocolMismatch
    }

    private func runTracked<T: Sendable>(
        for computerID: UUID? = nil,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let inner = Task { try await operation() }
        let taskID = inFlightHub.register(computerID: computerID) {
            inner.cancel()
        }
        defer {
            inFlightHub.remove(id: taskID)
        }
        return try await withTaskCancellationHandler {
            try await inner.value
        } onCancel: {
            inner.cancel()
        }
    }

    private func currentEpochMs() -> Int64 {
        Int64((nowProvider().timeIntervalSince1970 * 1000).rounded())
    }

    @discardableResult
    private static func sendBestEffortLeaseRevoke(
        lease: ActiveLeaseContext,
        transport: any LiveAppsHTTPTransport,
        timeoutSeconds: TimeInterval,
        nowProvider: @Sendable () -> Date
    ) async -> Bool {
        guard let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: lease.privateKeyRaw) else {
            return false
        }
        let tsMs = Int64((nowProvider().timeIntervalSince1970 * 1000).rounded())
        guard let headers = try? LiveAppsCrypto.signedHeaders(
            privateKey: privateKey,
            clientID: lease.clientID,
            method: "DELETE",
            path: "/v1/session/lease",
            hostID: lease.hostID,
            bootChallenge: lease.bootChallenge,
            sessionLeaseID: lease.leaseID,
            timestampMs: tsMs,
            nonce: LiveAppsCrypto.randomBase64URL(byteCount: 16),
            body: Data()
        ) else {
            return false
        }
        do {
            let response = try await transport.send(
                endpointHost: lease.endpointHost,
                port: lease.port,
                expectedSPKISHA256: lease.serverSPKISHA256,
                method: "DELETE",
                path: "/v1/session/lease",
                headers: headers,
                body: Data(),
                timeoutSeconds: timeoutSeconds
            )
            return response.statusCode == 200
        } catch {
            return false
        }
    }
}

// MARK: - Per-Session Registry (zero edits required in SessionController.swift)

@MainActor
final class LiveAppsCompanionClientRegistry {
    static let shared = LiveAppsCompanionClientRegistry()

    nonisolated static let didInvalidateNotification = Notification.Name("io.nekohasekai.screensharing.liveapps.didInvalidate")

    private struct Entry {
        weak var owner: AnyObject?
        let client: LiveAppsCompanionClient
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private let observerToken = UUID()

    private init() {
        LiveAppsCompanionKeychainStore.shared.registerObserver(token: observerToken) { computerID, _, isForget in
            guard isForget else { return }
            Task { @MainActor in
                NotificationCenter.default.post(
                    name: Self.didInvalidateNotification,
                    object: nil,
                    userInfo: ["computerID": computerID, "reason": "forget"]
                )
            }
        }
    }

    func client(for owner: AnyObject) -> LiveAppsCompanionClient {
        pruneDeadEntries()
        let key = ObjectIdentifier(owner)
        if let existing = entries[key], existing.owner === owner {
            return existing.client
        }
        let created = LiveAppsCompanionClient()
        entries[key] = Entry(owner: owner, client: created)
        return created
    }

    func invalidateSession(for owner: AnyObject, sendRemoteRevoke: Bool = true) {
        pruneDeadEntries()
        let key = ObjectIdentifier(owner)
        if let existing = entries[key], existing.owner === owner {
            let client = existing.client
            Task {
                await client.invalidateSession(sendRemoteRevoke: sendRemoteRevoke)
            }
        }
        NotificationCenter.default.post(
            name: Self.didInvalidateNotification,
            object: nil,
            userInfo: ["ownerID": key]
        )
    }

    private func pruneDeadEntries() {
        entries = entries.filter { $0.value.owner != nil }
    }
}
