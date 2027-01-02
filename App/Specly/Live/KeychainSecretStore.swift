import Foundation
import Security
import SpeclyCore
import SpeclyOpenAPI

/// `SecretStore` over the macOS Keychain: one generic password per secret.
///
/// - Service: ``service`` (`dev.specly.secrets`). Every item this app writes uses it, and every query is limited to
///   it, so the app never reads, changes or deletes another app's items.
/// - Account: the key's three parts joined as `collection/environment/name`, each part percent-encoded so `/` in a
///   name cannot collide with the separator.
/// - The login keychain (file-based), so an ad-hoc signed build works without a keychain entitlement. macOS may ask
///   once per new build signature before it reads an item an older build wrote.
/// - Accessible after first unlock (`kSecAttrAccessibleAfterFirstUnlock`), on this Mac only by default
///   (`kSecAttrSynchronizable` false). When the user opts into iCloud Keychain sync (Individual Pro) on a
///   signed build with `keychain-access-groups`, writes can synchronize via `kSecAttrSynchronizable = true`
///   and `kSecUseDataProtectionKeychain = true`.
struct KeychainSecretStore: SecretStore {
    static let service = "dev.specly.secrets"

    let service: String
    /// Optional dynamic flag controlling whether secrets synchronize via iCloud Keychain.
    let synchronizableProvider: @Sendable () -> Bool

    init(
        service: String = KeychainSecretStore.service,
        synchronizable: @escaping @Sendable () -> Bool = { false }
    ) {
        self.service = service
        self.synchronizableProvider = synchronizable
    }

    private var effectiveSynchronizable: Bool {
        synchronizableProvider() && CloudKitEntitlementProbe.hasKeychainAccessGroupEntitlement()
    }

    func secret(for key: SecretKey) throws -> String? {
        var query = baseQuery(for: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let text = String(data: data, encoding: .utf8) else {
                throw SecretStoreError.failure("The Keychain item for \(key) is not UTF-8 text")
            }
            return text
        case errSecItemNotFound:
            return nil
        default:
            throw Self.failure(status, "read", key)
        }
    }

    func setSecret(_ value: String, for key: SecretKey) throws {
        let data = Data(value.utf8)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(baseQuery(for: key) as CFDictionary, update as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var add = baseQuery(for: key)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            add[kSecAttrLabel as String] = "Specly: \(key.name)"
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw Self.failure(added, "save", key) }
        default:
            throw Self.failure(status, "save", key)
        }
    }

    func removeSecret(for key: SecretKey) throws {
        let status = SecItemDelete(baseQuery(for: key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure(status, "remove", key) }
    }

    /// The account string for a key: `collection/environment/name`, each part percent-encoded.
    static func account(for key: SecretKey) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/%")
        func part(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text }
        return [key.collection, key.environment, key.name].map(part).joined(separator: "/")
    }

    private func baseQuery(for key: SecretKey) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account(for: key),
            kSecAttrSynchronizable as String: effectiveSynchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
        ]
        if effectiveSynchronizable {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    private static func failure(_ status: OSStatus, _ action: String, _ key: SecretKey) -> SecretStoreError {
        let message = SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "OSStatus \(status)"
        return .failure("Could not \(action) the Keychain item for \(key): \(message)")
    }
}

// MARK: - Spec source credentials

/// Credentials for spec URLs that need sign-in, kept in the secret store per origin.
///
/// Key: `SecretKey(collection: "spec-source", environment: <origin>, name: "credentials")`, where the origin is
/// ``SpecCredentials/origin(of:)`` (`http://localhost:18090`). The value is the credentials as JSON.
/// Auto-sync of a collection's spec reads them back for the same origin.
struct SpecCredentialStore: Sendable {
    static let collection = "spec-source"
    static let name = "credentials"

    let store: any SecretStore

    init(store: any SecretStore = SecretStoreChoice.shared) {
        self.store = store
    }

    static func key(for origin: String) -> SecretKey {
        SecretKey(collection: collection, environment: origin, name: name)
    }

    /// Saved credentials for a URL's origin, or `nil`. An unreadable item counts as none.
    func credentials(for url: URL) -> SpecCredentials? {
        let origin = SpecCredentials.origin(of: url)
        guard let text = try? store.secret(for: Self.key(for: origin)) else { return nil }
        return try? JSONDecoder().decode(SpecCredentials.self, from: Data(text.utf8))
    }

    /// Discovery's `credentials` argument for a pasted URL: the saved credentials for its origin, if any.
    func discoveryCredentials(for url: URL) -> [String: SpecCredentials] {
        credentials(for: url).map { [SpecCredentials.origin(of: url): $0] } ?? [:]
    }

    func save(_ credentials: SpecCredentials, for url: URL) throws {
        let data = try JSONEncoder().encode(credentials)
        try store.setSecret(String(decoding: data, as: UTF8.self), for: Self.key(for: SpecCredentials.origin(of: url)))
    }

    func remove(for url: URL) throws {
        try store.removeSecret(for: Self.key(for: SpecCredentials.origin(of: url)))
    }
}

// MARK: - Self-test

enum KeychainSelfTest {
    /// Creates, reads, updates and deletes one item of its own (collection `specly-selftest`), and checks that a
    /// missing item reads as nil. Returns the lines to print; the last is `PASS` or `FAIL: ...`.
    /// Run with `--keychain-selftest` (prints and quits). Touches nothing but its own item.
    static func run(store: KeychainSecretStore = KeychainSecretStore()) -> [String] {
        let key = SecretKey(collection: "specly-selftest", environment: "selftest", name: "item-\(UUID().uuidString.prefix(8))")
        var lines = ["service \(store.service), account \(KeychainSecretStore.account(for: key))"]
        func check(_ label: String, _ ok: Bool) throws {
            lines.append("\(ok ? "ok  " : "FAIL") \(label)")
            if !ok { throw SecretStoreError.failure(label) }
        }
        do {
            try check("missing item reads nil", try store.secret(for: key) == nil)
            try store.setSecret("first value ✓", for: key)
            try check("create then read", try store.secret(for: key) == "first value ✓")
            try store.setSecret("second", for: key)
            try check("update then read", try store.secret(for: key) == "second")
            try store.removeSecret(for: key)
            try check("delete then read nil", try store.secret(for: key) == nil)
            try store.removeSecret(for: key)
            try check("delete again is fine", true)
            let credentials = SpecCredentialStore(store: store)
            guard let url = URL(string: "http://selftest.localhost:18090/private/openapi.json") else { throw SecretStoreError.failure("bad URL") }
            try credentials.save(.basic(username: "spec", password: "spec-pass"), for: url)
            try check("spec credentials round-trip", credentials.credentials(for: url) == .basic(username: "spec", password: "spec-pass"))
            try credentials.remove(for: url)
            try check("spec credentials removed", credentials.credentials(for: url) == nil)
            lines.append("PASS")
        } catch {
            try? store.removeSecret(for: key)
            if let url = URL(string: "http://selftest.localhost:18090/") { try? SpecCredentialStore(store: store).remove(for: url) }
            lines.append("FAIL: \(error)")
        }
        return lines
    }
}
