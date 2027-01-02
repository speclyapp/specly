import Foundation
import Observation
import SpeclyCore

/// Compile-time / bundle build metadata used for offline Perpetual Fallback license checks.
enum AppBuildInfo {
    /// Fallback compile-time build date (`YYYY-MM-DD`) when `SpeclyBuildDate` is absent from `Info.plist`.
    static let fallbackBuildDate = LicenseDate(year: 2027, month: 1, day: 2)!

    /// The build date embedded in `Info.plist` (`SpeclyBuildDate`) at archive/release time,
    /// falling back to `fallbackBuildDate` for local development builds.
    static var buildDate: LicenseDate {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "SpeclyBuildDate") as? String,
           let parsed = LicenseDate(isoString: raw) {
            return parsed
        }
        return fallbackBuildDate
    }
}

/// Manages Specly's 100% offline Ed25519 license state and macOS Keychain persistence.
///
/// Zero network calls are ever made during activation or verification.
@MainActor
@Observable
final class LicenseManager {
    static let shared = LicenseManager()

    private static let licenseSecretKey = SecretKey(
        collection: "app-license",
        environment: "default",
        name: "ed25519-license-key"
    )

    enum Status: Equatable {
        case community
        case active(LicensePayload)
        case updateRequiresRenewal(payload: LicensePayload, buildDate: LicenseDate)
        case revoked(LicensePayload)
        case invalid(String)
    }

    private let store: any SecretStore
    private let verifier: LicenseVerifier

    private(set) var status: Status = .community
    private(set) var storedRawKey: String?
    var lastFeedback: (message: String, isError: Bool)?

    init(
        store: any SecretStore = SecretStoreChoice.shared,
        keyring: LicenseKeyring = .production,
        buildDate: LicenseDate = AppBuildInfo.buildDate
    ) {
        self.store = store
        self.verifier = LicenseVerifier(keyring: keyring, buildDate: buildDate)
        reloadFromStore()
    }

    var activePayload: LicensePayload? {
        switch status {
        case let .active(payload), let .updateRequiresRenewal(payload, _), let .revoked(payload):
            return payload
        case .community, .invalid:
            return nil
        }
    }

    var tier: LicenseTier {
        if case let .active(payload) = status {
            return payload.tier
        }
        return .community
    }

    var isProOrHigher: Bool {
        tier.isCommercial
    }

    var canUseICloudSync: Bool {
        tier.supportsICloudSync
    }

    var buildDate: LicenseDate {
        verifier.buildDate
    }

    func reloadFromStore() {
        guard let raw = (try? store.secret(for: Self.licenseSecretKey)) ?? nil,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            storedRawKey = nil
            status = .community
            return
        }
        storedRawKey = raw
        applyVerificationResult(verifier.verify(raw))
    }

    /// Validates `rawKey` offline via Ed25519 and persists it to Keychain only when valid.
    @discardableResult
    func activate(rawKey: String) -> LicenseVerificationResult {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = verifier.verify(trimmed)
        switch result {
        case let .valid(payload):
            try? store.setSecret(trimmed, for: Self.licenseSecretKey)
            storedRawKey = trimmed
            status = .active(payload)
        case let .updateRequiresRenewal(payload, buildDate):
            try? store.setSecret(trimmed, for: Self.licenseSecretKey)
            storedRawKey = trimmed
            status = .updateRequiresRenewal(payload: payload, buildDate: buildDate)
        case let .revoked(payload):
            status = .revoked(payload)
        case let .malformed(message), let .invalidSignature(message):
            // Keep existing valid license intact if user pasted a bad key while already licensed.
            if case .active = status {
                return result
            }
            status = .invalid(message)
        }
        return result
    }

    @discardableResult
    func activateAndRecordFeedback(rawKey: String) -> LicenseVerificationResult {
        let result = activate(rawKey: rawKey)
        switch result {
        case let .valid(payload):
            lastFeedback = (String(localized: "Activated \(payload.tier.displayName) for \(payload.email)."), false)
        case let .updateRequiresRenewal(payload, buildDate):
            let cutoff = payload.updatesUntil?.description ?? "unknown"
            lastFeedback = (
                String(localized: "Key is valid for builds up to \(cutoff), but this build is \(buildDate.description). Renew or install a build from on or before \(cutoff)."),
                true
            )
        case .revoked:
            lastFeedback = (String(localized: "This license key has been revoked."), true)
        case let .malformed(reason), let .invalidSignature(reason):
            lastFeedback = (reason, true)
        }
        return result
    }

    func deactivate() {
        try? store.removeSecret(for: Self.licenseSecretKey)
        storedRawKey = nil
        status = .community
        lastFeedback = (String(localized: "License removed. Switched back to Community (AGPL-3.0)."), false)
    }

    private func applyVerificationResult(_ result: LicenseVerificationResult) {
        switch result {
        case let .valid(payload):
            status = .active(payload)
        case let .updateRequiresRenewal(payload, buildDate):
            status = .updateRequiresRenewal(payload: payload, buildDate: buildDate)
        case let .revoked(payload):
            status = .revoked(payload)
        case let .malformed(message), let .invalidSignature(message):
            status = .invalid(message)
        }
    }
}
