import Crypto
import Foundation
import Testing
@testable import SpeclyCore

@Suite("Offline Ed25519 Licensing")
struct LicenseVerifierTests {
    private static func makeDate(_ raw: String) -> LicenseDate {
        guard let date = LicenseDate(isoString: raw) else {
            fatalError("Invalid test date \(raw)")
        }
        return date
    }

    @Test("Valid Individual Pro key passes when updates_until >= buildDate (Perpetual Fallback)")
    func validProPerpetualFallback() throws {
        let currentKey = Curve25519.Signing.PrivateKey()
        let keyring = LicenseKeyring(publicKeys: ["current": currentKey.publicKey.rawRepresentation])
        let payload = LicensePayload(
            id: "lic_01JPRO",
            email: "dev@example.com",
            tier: .pro,
            seats: 1,
            updatesUntil: Self.makeDate("2027-12-31"),
            kid: "current"
        )
        let keyString = try LicenseVerifier.sign(payload, privateKey: currentKey)

        // Exact boundary date: buildDate == updates_until -> valid forever on this build
        let onBoundary = LicenseVerifier(keyring: keyring, buildDate: Self.makeDate("2027-12-31"))
        #expect(onBoundary.verify(keyString) == .valid(payload))

        // Earlier build date -> valid
        let earlier = LicenseVerifier(keyring: keyring, buildDate: Self.makeDate("2027-01-02"))
        #expect(earlier.verify(keyString) == .valid(payload))

        // Whitespace / line-wrap resilience (pasted from email)
        let wrapped = "  \(keyString.prefix(24))\n  \(keyString.dropFirst(24))  "
        #expect(earlier.verify(wrapped) == .valid(payload))
    }

    @Test("Newer build after updates_until reports updateRequiresRenewal while preserving payload")
    func newerBuildRequiresRenewal() throws {
        let currentKey = Curve25519.Signing.PrivateKey()
        let keyring = LicenseKeyring(publicKeys: ["current": currentKey.publicKey.rawRepresentation])
        let payload = LicensePayload(
            id: "lic_01JEXP",
            email: "dev@example.com",
            tier: .pro,
            seats: 1,
            updatesUntil: Self.makeDate("2027-12-31"),
            kid: "current"
        )
        let keyString = try LicenseVerifier.sign(payload, privateKey: currentKey)
        let futureBuild = Self.makeDate("2028-01-01")
        let verifier = LicenseVerifier(keyring: keyring, buildDate: futureBuild)

        #expect(verifier.verify(keyString) == .updateRequiresRenewal(payload: payload, buildDate: futureBuild))
        #expect(!verifier.verify(keyString).isEntitled)
    }

    @Test("Lifetime tier passes regardless of buildDate and without updates_until")
    func lifetimeValidForever() throws {
        let currentKey = Curve25519.Signing.PrivateKey()
        let keyring = LicenseKeyring(publicKeys: ["current": currentKey.publicKey.rawRepresentation])
        let payload = LicensePayload(
            id: "lic_01JLIFE",
            email: "indie@example.com",
            tier: .lifetime,
            seats: 1,
            updatesUntil: nil,
            kid: "current"
        )
        let keyString = try LicenseVerifier.sign(payload, privateKey: currentKey)
        let farFuture = LicenseVerifier(keyring: keyring, buildDate: Self.makeDate("2035-06-15"))

        #expect(farFuture.verify(keyString) == .valid(payload))
    }

    @Test("Key rotation verifies licenses signed with either current or next key by kid")
    func keyRotationCurrentAndNext() throws {
        let currentKey = Curve25519.Signing.PrivateKey()
        let nextKey = Curve25519.Signing.PrivateKey()
        let keyring = LicenseKeyring(publicKeys: [
            "current": currentKey.publicKey.rawRepresentation,
            "next": nextKey.publicKey.rawRepresentation,
        ])
        let verifier = LicenseVerifier(keyring: keyring, buildDate: Self.makeDate("2027-02-01"))

        let payloadNext = LicensePayload(
            id: "lic_01JNEXT",
            email: "team@example.com",
            tier: .team,
            seats: 5,
            updatesUntil: Self.makeDate("2028-02-01"),
            kid: "next"
        )
        let keyNext = try LicenseVerifier.sign(payloadNext, privateKey: nextKey)
        #expect(verifier.verify(keyNext) == .valid(payloadNext))

        // Signing with wrong private key for claimed kid fails
        let mismatched = try LicenseVerifier.sign(payloadNext, privateKey: currentKey)
        if case .invalidSignature = verifier.verify(mismatched) {
            // expected
        } else {
            Issue.record("Expected invalidSignature for mismatched kid/private key")
        }
    }

    @Test("Revoked license ID is rejected even with valid Ed25519 signature")
    func revokedIdRejected() throws {
        let currentKey = Curve25519.Signing.PrivateKey()
        let keyring = LicenseKeyring(
            publicKeys: ["current": currentKey.publicKey.rawRepresentation],
            revokedIds: ["lic_01JREVOKED"]
        )
        let payload = LicensePayload(
            id: "lic_01JREVOKED",
            email: "refunded@example.com",
            tier: .lifetime,
            seats: 1,
            updatesUntil: nil,
            kid: "current"
        )
        let keyString = try LicenseVerifier.sign(payload, privateKey: currentKey)
        let verifier = LicenseVerifier(keyring: keyring, buildDate: Self.makeDate("2027-01-02"))

        #expect(verifier.verify(keyString) == .revoked(payload))
        #expect(!verifier.verify(keyString).isEntitled)
    }

    @Test("Tampered payload or malformed key string is rejected")
    func tamperedAndMalformedRejected() throws {
        let currentKey = Curve25519.Signing.PrivateKey()
        let keyring = LicenseKeyring(publicKeys: ["current": currentKey.publicKey.rawRepresentation])
        let payload = LicensePayload(
            id: "lic_01JTAMP",
            email: "user@example.com",
            tier: .pro,
            seats: 1,
            updatesUntil: Self.makeDate("2027-12-31"),
            kid: "current"
        )
        let keyString = try LicenseVerifier.sign(payload, privateKey: currentKey)
        let parts = keyString.dropFirst("SPECLY-".count).split(separator: ".")
        let sig = String(parts[1])

        // Swap payload with lifetime tier keeping original signature
        let forgedPayload = LicensePayload(
            id: "lic_01JTAMP",
            email: "user@example.com",
            tier: .lifetime,
            seats: 99,
            updatesUntil: nil,
            kid: "current"
        )
        let forgedBytes = try JSONEncoder().encode(forgedPayload)
        let forgedKey = "SPECLY-\(LicenseBase64URL.encode(forgedBytes)).\(sig)"

        let verifier = LicenseVerifier(keyring: keyring, buildDate: Self.makeDate("2027-01-02"))
        if case .invalidSignature = verifier.verify(forgedKey) {
            // expected
        } else {
            Issue.record("Expected invalidSignature for tampered payload")
        }

        if case .malformed = verifier.verify("NOT-A-SPECLY-KEY") {
            // expected
        } else {
            Issue.record("Expected malformed for bad prefix")
        }
    }
}
