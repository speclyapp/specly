import Foundation
import SpeclyCore

/// The secret store the whole app uses, chosen once from the launch arguments.
///
/// `--in-memory-secrets` (and every scripted run: `--snapshot`, `--live-snapshot`) selects an
/// ``InMemorySecretStore``, so test and scripted builds never read or write the Keychain and never
/// raise a Keychain prompt. Otherwise the Keychain (``KeychainSecretStore``). `--keychain-selftest`
/// keeps using the Keychain on purpose: it checks that store.
enum SecretStoreChoice {
    /// Whether this launch keeps secrets in memory only.
    static let inMemory: Bool = usesMemory(CommandLine.arguments)

    /// The shared store: one instance, so the sign-in flow and spec credentials see the same values.
    static let shared: any SecretStore = inMemory
        ? InMemorySecretStore()
        : KeychainSecretStore(synchronizable: {
            UserDefaults.standard.bool(forKey: "settings.sync.iCloudSecrets")
        })

    static func usesMemory(_ arguments: [String]) -> Bool {
        arguments.contains { ["--in-memory-secrets", "--snapshot", "--live-snapshot"].contains($0) }
    }
}
