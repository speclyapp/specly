import Crypto
import Foundation

/// A calendar date (`YYYY-MM-DD`, UTC) used for timezone-independent Perpetual Fallback checks.
public struct LicenseDate: Codable, Equatable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    public init?(year: Int, month: Int, day: Int) {
        guard (2000...2999).contains(year), (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        self.year = year
        self.month = month
        self.day = day
    }

    /// Parses either `YYYY-MM-DD` or an ISO-8601 timestamp prefix (`YYYY-MM-DDT...`).
    public init?(isoString: String) {
        let trimmed = isoString.trimmingCharacters(in: .whitespacesAndNewlines)
        let datePart: String
        if let tIndex = trimmed.firstIndex(of: "T") {
            datePart = String(trimmed[..<tIndex])
        } else {
            datePart = trimmed
        }
        let parts = datePart.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(String(parts[0])),
              let m = Int(String(parts[1])),
              let d = Int(String(parts[2])) else {
            return nil
        }
        self.init(year: y, month: m, day: d)
    }

    public var description: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func < (lhs: LicenseDate, rhs: LicenseDate) -> Bool {
        if lhs.year != rhs.year { return lhs.year < rhs.year }
        if lhs.month != rhs.month { return lhs.month < rhs.month }
        return lhs.day < rhs.day
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = LicenseDate(isoString: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected YYYY-MM-DD date string, got '\(raw)'"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// Specly license tier.
public enum LicenseTier: String, Codable, Equatable, Hashable, Sendable {
    case community
    case pro
    case lifetime
    case team

    public var isCommercial: Bool {
        self != .community
    }

    public var supportsICloudSync: Bool {
        switch self {
        case .pro, .lifetime, .team: true
        case .community: false
        }
    }

    public var displayName: String {
        switch self {
        case .community: "Community (AGPL-3.0)"
        case .pro: "Individual Pro"
        case .lifetime: "Individual Pro · Lifetime"
        case .team: "Team & Commercial"
        }
    }
}

/// Signed JSON payload embedded inside `SPECLY-<base64url(payload_json)>.<base64url(ed25519_sig)>`.
public struct LicensePayload: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let email: String
    public let tier: LicenseTier
    public let seats: Int
    public let updatesUntil: LicenseDate?
    public let kid: String

    enum CodingKeys: String, CodingKey {
        case id
        case email
        case tier
        case seats
        case updatesUntil = "updates_until"
        case kid
    }

    public init(
        id: String,
        email: String,
        tier: LicenseTier,
        seats: Int = 1,
        updatesUntil: LicenseDate?,
        kid: String = "current"
    ) {
        self.id = id
        self.email = email
        self.tier = tier
        self.seats = seats
        self.updatesUntil = updatesUntil
        self.kid = kid
    }
}

/// Bundles two Ed25519 public keys (`current` and `next`) for zero-downtime key rotation,
/// plus a local revocation list updated per release.
public struct LicenseKeyring: Equatable, Sendable {
    public let publicKeys: [String: Data]
    public let revokedIds: Set<String>

    public init(publicKeys: [String: Data], revokedIds: Set<String> = []) {
        self.publicKeys = publicKeys
        self.revokedIds = revokedIds
    }

    public init(
        currentKeyID: String = "current",
        currentPublicKeyBase64URL: String,
        nextKeyID: String = "next",
        nextPublicKeyBase64URL: String? = nil,
        revokedIds: Set<String> = []
    ) {
        var keys: [String: Data] = [:]
        if let current = LicenseBase64URL.decode(currentPublicKeyBase64URL), current.count == 32 {
            keys[currentKeyID] = current
        }
        if let nextB64 = nextPublicKeyBase64URL,
           let next = LicenseBase64URL.decode(nextB64), next.count == 32 {
            keys[nextKeyID] = next
        }
        self.publicKeys = keys
        self.revokedIds = revokedIds
    }

    /// Production verification keyring (`current` and `next` 32-byte raw Ed25519 public keys).
    ///
    /// Corresponding private keys live strictly offline in `~/.ssh/specly/` and Cloudflare Workers
    /// secret `SPECLY_LICENSE_PRIVATE_KEY` — never committed to this repository.
    public static let production = LicenseKeyring(
        currentKeyID: "current",
        currentPublicKeyBase64URL: "8l07BKk4A2iahLhQd4kbLbqfLGZwGmkYwhm_BypVik4",
        nextKeyID: "next",
        nextPublicKeyBase64URL: "mWBkQ3FOeV-TukMH7QGQIRKDZhFnEZXQ_V4yxTWZHj8",
        revokedIds: []
    )
}

/// Outcome of verifying an offline Ed25519 Specly license key against a compile-time build date.
public enum LicenseVerificationResult: Equatable, Sendable {
    /// Signature is valid, not revoked, and either `tier == .lifetime` or `updatesUntil >= buildDate`.
    case valid(LicensePayload)
    /// Signature is valid, but this binary's `buildDate` is newer than `payload.updatesUntil`.
    /// Under Perpetual Fallback, the user may keep using any version built on or before `updatesUntil`,
    /// or renew to unlock newer builds.
    case updateRequiresRenewal(payload: LicensePayload, buildDate: LicenseDate)
    /// Signature is valid, but `payload.id` is listed in `revokedIds`.
    case revoked(LicensePayload)
    /// Key format is malformed or payload JSON is invalid.
    case malformed(String)
    /// Unknown `kid` in keyring or cryptographic Ed25519 signature verification failed.
    case invalidSignature(String)

    public var isEntitled: Bool {
        if case .valid = self { return true }
        return false
    }

    public var payload: LicensePayload? {
        switch self {
        case let .valid(p), let .updateRequiresRenewal(p, _), let .revoked(p):
            return p
        case .malformed, .invalidSignature:
            return nil
        }
    }
}

/// 100% offline Ed25519 verifier (and test/CLI signer helper) for `SPECLY-<payload>.<sig>` license keys.
///
/// Uses `swift-crypto` (`Crypto.Curve25519.Signing`), which maps to Apple CryptoKit on macOS
/// and BoringSSL on Linux with zero network calls.
public struct LicenseVerifier: Sendable {
    public static let keyPrefix = "SPECLY-"

    public let keyring: LicenseKeyring
    public let buildDate: LicenseDate

    public init(keyring: LicenseKeyring = .production, buildDate: LicenseDate) {
        self.keyring = keyring
        self.buildDate = buildDate
    }

    /// Verifies a raw `SPECLY-<base64url(payload_json)>.<base64url(ed25519_sig)>` license string offline.
    public func verify(_ rawKey: String) -> LicenseVerificationResult {
        let cleaned = rawKey
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()

        guard cleaned.hasPrefix(Self.keyPrefix) else {
            return .malformed("License key must start with '\(Self.keyPrefix)'.")
        }

        let body = String(cleaned.dropFirst(Self.keyPrefix.count))
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return .malformed("License key must contain payload and signature separated by '.'.")
        }

        let payloadSegment = String(parts[0])
        let signatureSegment = String(parts[1])
        guard !payloadSegment.isEmpty, !signatureSegment.isEmpty else {
            return .malformed("License key payload or signature is empty.")
        }

        guard let payloadData = LicenseBase64URL.decode(payloadSegment) else {
            return .malformed("License payload is not valid base64url.")
        }
        guard let signatureData = LicenseBase64URL.decode(signatureSegment), signatureData.count == 64 else {
            return .malformed("License signature must be a 64-byte base64url-encoded Ed25519 signature.")
        }

        let payload: LicensePayload
        do {
            payload = try JSONDecoder().decode(LicensePayload.self, from: payloadData)
        } catch {
            return .malformed("License payload JSON is invalid: \(error.localizedDescription)")
        }

        guard !payload.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .malformed("License payload is missing 'id'.")
        }
        guard !payload.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .malformed("License payload is missing 'email'.")
        }
        guard payload.seats >= 1 else {
            return .malformed("License seat count must be at least 1.")
        }

        guard let publicKeyBytes = keyring.publicKeys[payload.kid] else {
            return .invalidSignature("Unknown signing key id '\(payload.kid)'.")
        }

        let publicKey: Curve25519.Signing.PublicKey
        do {
            publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyBytes)
        } catch {
            return .invalidSignature("Bundled public key '\(payload.kid)' is invalid.")
        }

        guard publicKey.isValidSignature(signatureData, for: payloadData) else {
            return .invalidSignature("Ed25519 signature verification failed.")
        }

        if keyring.revokedIds.contains(payload.id) {
            return .revoked(payload)
        }

        // Perpetual Fallback: valid if lifetime, or if updates_until >= App.buildDate.
        if payload.tier == .lifetime {
            return .valid(payload)
        }
        guard let updatesUntil = payload.updatesUntil else {
            return .malformed("Non-lifetime license is missing 'updates_until'.")
        }
        if updatesUntil >= buildDate {
            return .valid(payload)
        }
        return .updateRequiresRenewal(payload: payload, buildDate: buildDate)
    }

    /// Encodes and signs a `LicensePayload` into `SPECLY-<base64url(payload_json)>.<base64url(ed25519_sig)>`.
    /// Intended for unit tests and offline key-generation tooling.
    public static func sign(
        _ payload: LicensePayload,
        privateKey: Curve25519.Signing.PrivateKey
    ) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(payload)
        let signature = try privateKey.signature(for: payloadData)
        let encodedPayload = LicenseBase64URL.encode(payloadData)
        let encodedSignature = LicenseBase64URL.encode(signature)
        return "\(keyPrefix)\(encodedPayload).\(encodedSignature)"
    }
}

/// RFC 4648 §5 base64url encoder/decoder without padding.
public enum LicenseBase64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ text: String) -> Data? {
        var base64 = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}
