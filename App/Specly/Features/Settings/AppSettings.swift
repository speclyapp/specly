import AppKit
import Foundation
import SpeclyCore
import SpeclyHTTP

/// The app's own preferences (Settings window, ⌘,), kept in the app's user defaults.
///
/// Launch arguments (`--appearance`, `--accent`) win for that launch and are not saved.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    /// Customizable global shortcuts shown in Settings > Shortcuts and synced to the macOS Menu Bar.
    enum ShortcutAction: String, CaseIterable, Identifiable {
        case sendRequest
        case commandPalette
        case toggleSidebar
        case quickRequest
        case toggleSampleServer

        var id: String { rawValue }

        var title: String {
            switch self {
            case .sendRequest: String(localized: "Send Request")
            case .commandPalette: String(localized: "Command Palette")
            case .toggleSidebar: String(localized: "Toggle Sidebar")
            case .quickRequest: String(localized: "Quick Request (Scratchpad)")
            case .toggleSampleServer: String(localized: "Start / Stop Sample API")
            }
        }

        var subtitle: String {
            switch self {
            case .sendRequest: String(localized: "Send the active request in the open pane.")
            case .commandPalette: String(localized: "Fuzzy-search endpoints, environments, and commands.")
            case .toggleSidebar: String(localized: "Show or hide the collection sidebar.")
            case .quickRequest: String(localized: "Jump straight into the local YAML Scratchpad.")
            case .toggleSampleServer: String(localized: "Toggle the built-in offline loopback demo API server.")
            }
        }

        var defaultShortcut: SpeclyShortcut {
            switch self {
            case .sendRequest: SpeclyShortcut(key: "↩", modifiers: .command)
            case .commandPalette: SpeclyShortcut(key: "K", modifiers: .command)
            case .toggleSidebar: SpeclyShortcut(key: "S", modifiers: [.control, .command])
            case .quickRequest: SpeclyShortcut(key: "N", modifiers: [.option, .command])
            case .toggleSampleServer: SpeclyShortcut(key: "M", modifiers: [.option, .command])
            }
        }
    }

    enum ProductionGuardMode: String, CaseIterable, Identifiable {
        case smart
        case strict
        case off

        var id: String { rawValue }

        var title: String {
            switch self {
            case .smart: String(localized: "Smart")
            case .strict: String(localized: "Strict")
            case .off: String(localized: "Off")
            }
        }

        var footerDescription: String {
            switch self {
            case .smart:
                String(localized: "Requires Hold to send for writes in Production environments and for DELETE on public domains.")
            case .strict:
                String(localized: "Requires Hold to send for all POST, PUT, PATCH, and DELETE requests to any non-local, non-staging domain.")
            case .off:
                String(localized: "Always sends immediately with a single click.")
            }
        }
    }

    enum ProxyModeChoice: String, CaseIterable, Identifiable {
        case off
        case http
        case socks5

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: String(localized: "Off")
            case .http: String(localized: "HTTP / HTTPS")
            case .socks5: String(localized: "SOCKS5")
            }
        }
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var title: String {
            switch self {
            case .system: String(localized: "Match System")
            case .light: String(localized: "Light")
            case .dark: String(localized: "Dark")
            }
        }
        var appearanceName: NSAppearance.Name? {
            switch self {
            case .system: nil
            case .light: .aqua
            case .dark: .darkAqua
            }
        }
    }

    /// How often an open spec is fetched again to check for changes.
    enum RefetchInterval: Int, CaseIterable, Identifiable {
        case onOpenOnly = 0, oneMinute = 60, fiveMinutes = 300, fifteenMinutes = 900, oneHour = 3600
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .onOpenOnly: String(localized: "Only when the API opens")
            case .oneMinute: String(localized: "Every minute")
            case .fiveMinutes: String(localized: "Every 5 minutes")
            case .fifteenMinutes: String(localized: "Every 15 minutes")
            case .oneHour: String(localized: "Every hour")
            }
        }
        /// Seconds between checks, or nil for "only when the API opens".
        var seconds: Int? { rawValue == 0 ? nil : rawValue }
    }

    /// Where the Response pane sits relative to the Request pane.
    enum ResponseLayout: String, CaseIterable, Identifiable {
        case right, bottom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .right: String(localized: "Right")
            case .bottom: String(localized: "Bottom")
            }
        }
        var symbol: String {
            switch self {
            case .right: "rectangle.split.2x1"
            case .bottom: "rectangle.split.1x2"
            }
        }
    }

    private enum Key {
        static let appearance = "settings.appearance"
        static let accent = "settings.accent"
        static let responseLayout = "settings.responseLayout"
        static let timeout = "settings.requestTimeoutSeconds"
        static let followRedirects = "settings.followRedirects"
        static let maxRedirects = "settings.maxRedirects"
        static let productionGuardMode = "settings.productionGuardMode"
        static let postmanGuideShown = "onboarding.postmanGuideShown"
        static let onboardingCompleted = "onboarding.completed"
        static let refetch = "settings.specRefetchSeconds"
        static let autoCheckUpdates = "settings.checkForUpdatesAutomatically"
        static let skippedUpdateVersion = "settings.skippedUpdateVersion"
        static let verifySSLCertificates = "settings.network.verifySSLCertificates"
        static let proxyMode = "settings.network.proxyMode"
        static let proxyHost = "settings.network.proxyHost"
        static let proxyPort = "settings.network.proxyPort"
        static let proxyUseTLS = "settings.network.proxyUseTLS"
        static let proxyUsername = "settings.network.proxyUsername"
        static let proxyBypassHosts = "settings.network.proxyBypassHosts"
        static let clientCertificates = "settings.network.clientCertificates"
        static let disabledPluginIDs = "settings.plugins.disabledIDs"
        static let customShortcuts = "settings.shortcuts.v1"
        static let iCloudSyncEnabled = "settings.sync.iCloudEnabled"
        static let iCloudSyncSecrets = "settings.sync.iCloudSecrets"
    }

    private static let proxyPasswordKey = SecretKey(collection: "app-settings", environment: "network", name: "proxy.password")

    private static func certPassphraseKey(for id: UUID) -> SecretKey {
        SecretKey(collection: "app-settings", environment: "network", name: "mtls.passphrase.\(id.uuidString)")
    }

    private let defaults: UserDefaults
    private let secrets: SecretStore
    /// Set by launch arguments: the saved value is not applied this launch.
    private var appearanceOverridden = false
    private var accentOverridden = false

    var appearance: Appearance { didSet { defaults.set(appearance.rawValue, forKey: Key.appearance); applyAppearance() } }
    var accent: AccentChoice { didSet { defaults.set(accent.rawValue, forKey: Key.accent); Theme.shared.accentChoice = accent } }
    /// Preferred position of the Response pane (side-by-side on the right, or stacked below).
    var responseLayout: ResponseLayout {
        didSet {
            defaults.set(responseLayout.rawValue, forKey: Key.responseLayout)
            NotificationCenter.default.post(name: .speclyResponseLayoutChanged, object: nil)
        }
    }
    /// Seconds for the whole send; 0 waits forever.
    var requestTimeoutSeconds: Int { didSet { defaults.set(requestTimeoutSeconds, forKey: Key.timeout) } }
    /// Off by default, so the response shown is the one the server sent.
    var followRedirects: Bool { didSet { defaults.set(followRedirects, forKey: Key.followRedirects) } }
    var maxRedirects: Int { didSet { defaults.set(maxRedirects, forKey: Key.maxRedirects) } }
    /// Controls when the Send button requires hold-to-confirm protection.
    var productionGuardMode: ProductionGuardMode {
        didSet { defaults.set(productionGuardMode.rawValue, forKey: Key.productionGuardMode) }
    }
    /// Coming from Postman was shown after a Postman import: it is shown once.
    var postmanGuideShown: Bool { didSet { defaults.set(postmanGuideShown, forKey: Key.postmanGuideShown) } }
    /// True once the user finished or skipped the first-launch welcome tour.
    var onboardingCompleted: Bool { didSet { defaults.set(onboardingCompleted, forKey: Key.onboardingCompleted) } }
    var specRefetch: RefetchInterval { didSet { defaults.set(specRefetch.rawValue, forKey: Key.refetch) } }
    /// Checks `api.github.com/repos/speclyapp/specly/releases/latest` once after launch (zero telemetry).
    var checkForUpdatesAutomatically: Bool { didSet { defaults.set(checkForUpdatesAutomatically, forKey: Key.autoCheckUpdates) } }
    /// Version tag the user chose "Skip This Version" on.
    var skippedUpdateVersion: String? { didSet { defaults.set(skippedUpdateVersion, forKey: Key.skippedUpdateVersion) } }
    /// `--spec-refetch-seconds`: this launch's interval, not saved (checks and scripted runs).
    var specRefetchOverride: Int?
    /// Seconds between spec checks, or nil for "only when the API opens".
    var specRefetchSeconds: Int? { specRefetchOverride ?? specRefetch.seconds }

    // MARK: Network & TLS settings

    /// When true (default), server TLS certificates are verified strictly. When false, `allowInsecureTLS` is enabled.
    var verifySSLCertificates: Bool { didSet { defaults.set(verifySSLCertificates, forKey: Key.verifySSLCertificates) } }
    var proxyMode: ProxyModeChoice { didSet { defaults.set(proxyMode.rawValue, forKey: Key.proxyMode) } }
    var proxyHost: String { didSet { defaults.set(proxyHost, forKey: Key.proxyHost) } }
    var proxyPort: String { didSet { defaults.set(proxyPort, forKey: Key.proxyPort) } }
    var proxyUseTLS: Bool { didSet { defaults.set(proxyUseTLS, forKey: Key.proxyUseTLS) } }
    var proxyUsername: String { didSet { defaults.set(proxyUsername, forKey: Key.proxyUsername) } }
    /// Stored in the Keychain (never in UserDefaults).
    var proxyPassword: String {
        didSet {
            if proxyPassword.isEmpty {
                try? secrets.removeSecret(for: Self.proxyPasswordKey)
            } else {
                try? secrets.setSecret(proxyPassword, for: Self.proxyPasswordKey)
            }
        }
    }
    var proxyBypassHosts: String { didSet { defaults.set(proxyBypassHosts, forKey: Key.proxyBypassHosts) } }
    /// Per-host mTLS client certificates and optional custom CA bundles. Passphrases are stored in the Keychain only.
    var clientCertificates: [ClientCertificateConfig] {
        didSet { persistClientCertificates() }
    }

    // MARK: Plugins settings

    /// Plugin identifiers disabled by the user in Settings > Plugins.
    var disabledPluginIDs: Set<String> {
        didSet { defaults.set(disabledPluginIDs.sorted(), forKey: Key.disabledPluginIDs) }
    }

    // MARK: iCloud Sync settings (Individual Pro)

    /// Enables Layer 2 CloudKit Private DB sync across the user's Macs.
    var iCloudSyncEnabled: Bool {
        didSet { defaults.set(iCloudSyncEnabled, forKey: Key.iCloudSyncEnabled) }
    }
    /// Opt-in: stores new Keychain secrets with `kSecAttrSynchronizable = true` when signed with Keychain Access Group entitlement.
    var iCloudSyncSecrets: Bool {
        didSet { defaults.set(iCloudSyncSecrets, forKey: Key.iCloudSyncSecrets) }
    }

    /// Stored overrides for customizable shortcuts (`nil` value = explicitly cleared; missing key = default).
    private struct StoredShortcutOverride: Codable, Equatable {
        var shortcut: SpeclyShortcut?
    }
    private var shortcutOverrides: [String: StoredShortcutOverride] {
        didSet { persistShortcutOverrides() }
    }

    var hasCustomShortcuts: Bool {
        !shortcutOverrides.isEmpty
    }

    func shortcut(for action: ShortcutAction) -> SpeclyShortcut? {
        if let override = shortcutOverrides[action.rawValue] {
            return override.shortcut
        }
        return action.defaultShortcut
    }

    func setShortcut(_ value: SpeclyShortcut?, for action: ShortcutAction) {
        if value == action.defaultShortcut {
            shortcutOverrides.removeValue(forKey: action.rawValue)
        } else {
            shortcutOverrides[action.rawValue] = StoredShortcutOverride(shortcut: value)
        }
        MainMenu.applyCustomShortcuts()
    }

    func resetAllShortcuts() {
        shortcutOverrides = [:]
        MainMenu.applyCustomShortcuts()
    }

    private func persistShortcutOverrides() {
        if let data = try? JSONEncoder().encode(shortcutOverrides) {
            defaults.set(data, forKey: Key.customShortcuts)
        }
    }

    /// Test and scripted runs (``SecretStoreChoice/inMemory``) write to a throwaway suite that is
    /// removed when the app quits, so a check never changes the owner's saved settings.
    static func makeDefaults() -> UserDefaults {
        guard SecretStoreChoice.inMemory else { return .standard }
        removeStaleEphemeralSuites()
        let name = ephemeralPrefix + "\(ProcessInfo.processInfo.processIdentifier)"
        guard let suite = UserDefaults(suiteName: name) else { return .standard }
        suite.removePersistentDomain(forName: name)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        return suite
    }

    static let ephemeralPrefix = "dev.specly.ephemeral."

    /// Removes throwaway suites left by test runs that crashed: only names with ``ephemeralPrefix``
    /// whose process is no longer running. Nothing else in Preferences is touched.
    static func removeStaleEphemeralSuites() {
        guard let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let folder = library.appendingPathComponent("Preferences", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for file in files where file.hasPrefix(ephemeralPrefix) && file.hasSuffix(".plist") {
            let name = String(file.dropLast(".plist".count))
            guard let pid = Int32(name.dropFirst(ephemeralPrefix.count)), pid > 0 else { continue }
            // kill(pid, 0) fails with ESRCH when no such process exists.
            if kill(pid, 0) == 0 || errno != ESRCH { continue }
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(file))
        }
    }

    init(defaults: UserDefaults = AppSettings.makeDefaults(), secrets: SecretStore = SecretStoreChoice.shared) {
        self.defaults = defaults
        self.secrets = secrets
        appearance = defaults.string(forKey: Key.appearance).flatMap(Appearance.init(rawValue:)) ?? .system
        accent = defaults.string(forKey: Key.accent).flatMap(AccentChoice.init(rawValue:)) ?? .green
        responseLayout = defaults.string(forKey: Key.responseLayout).flatMap(ResponseLayout.init(rawValue:)) ?? .right
        requestTimeoutSeconds = defaults.object(forKey: Key.timeout) as? Int ?? 30
        followRedirects = defaults.bool(forKey: Key.followRedirects)
        maxRedirects = defaults.object(forKey: Key.maxRedirects) as? Int ?? 10
        productionGuardMode = defaults.string(forKey: Key.productionGuardMode).flatMap(ProductionGuardMode.init(rawValue:)) ?? .smart
        postmanGuideShown = defaults.bool(forKey: Key.postmanGuideShown)
        onboardingCompleted = defaults.bool(forKey: Key.onboardingCompleted)
        specRefetch = (defaults.object(forKey: Key.refetch) as? Int).flatMap(RefetchInterval.init(rawValue:)) ?? .fiveMinutes
        checkForUpdatesAutomatically = defaults.object(forKey: Key.autoCheckUpdates) as? Bool ?? true
        skippedUpdateVersion = defaults.string(forKey: Key.skippedUpdateVersion)

        verifySSLCertificates = defaults.object(forKey: Key.verifySSLCertificates) as? Bool ?? true
        proxyMode = defaults.string(forKey: Key.proxyMode).flatMap(ProxyModeChoice.init(rawValue:)) ?? .off
        proxyHost = defaults.string(forKey: Key.proxyHost) ?? ""
        proxyPort = defaults.string(forKey: Key.proxyPort) ?? ""
        proxyUseTLS = defaults.bool(forKey: Key.proxyUseTLS)
        proxyUsername = defaults.string(forKey: Key.proxyUsername) ?? ""
        proxyPassword = (try? secrets.secret(for: Self.proxyPasswordKey)) ?? ""
        proxyBypassHosts = defaults.string(forKey: Key.proxyBypassHosts) ?? "localhost, 127.0.0.1"

        if let data = defaults.data(forKey: Key.clientCertificates),
           let decoded = try? JSONDecoder().decode([ClientCertificateConfig].self, from: data) {
            clientCertificates = decoded.map { entry in
                var hydrated = entry
                if let pass = (try? secrets.secret(for: Self.certPassphraseKey(for: entry.id))) ?? nil, !pass.isEmpty {
                    hydrated.passphrase = pass
                }
                return hydrated
            }
        } else {
            clientCertificates = []
        }

        if let savedDisabled = defaults.stringArray(forKey: Key.disabledPluginIDs) {
            disabledPluginIDs = Set(savedDisabled)
        } else {
            disabledPluginIDs = []
        }

        iCloudSyncEnabled = defaults.bool(forKey: Key.iCloudSyncEnabled)
        iCloudSyncSecrets = defaults.bool(forKey: Key.iCloudSyncSecrets)

        if let data = defaults.data(forKey: Key.customShortcuts),
           let decoded = try? JSONDecoder().decode([String: StoredShortcutOverride].self, from: data) {
            shortcutOverrides = decoded
        } else {
            shortcutOverrides = [:]
        }
    }

    private func persistClientCertificates() {
        let stripped = clientCertificates.map { entry -> ClientCertificateConfig in
            let key = Self.certPassphraseKey(for: entry.id)
            if let pass = entry.passphrase, !pass.isEmpty {
                try? secrets.setSecret(pass, for: key)
            } else {
                try? secrets.removeSecret(for: key)
            }
            var copy = entry
            copy.passphrase = nil
            return copy
        }
        if let data = try? JSONEncoder().encode(stripped) {
            defaults.set(data, forKey: Key.clientCertificates)
        }
    }

    func removeClientCertificate(id: UUID) {
        try? secrets.removeSecret(for: Self.certPassphraseKey(for: id))
        clientCertificates.removeAll { $0.id == id }
    }

    /// Builds the active `ProxyConfiguration` from saved settings.
    var proxyConfiguration: ProxyConfiguration {
        let host = proxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(proxyPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard !host.isEmpty, (1...65535).contains(port) else { return .none }
        let user = proxyUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = proxyPassword
        let optUser: String? = user.isEmpty ? nil : user
        let optPass: String? = pass.isEmpty ? nil : pass
        let bypass = ProxyConfiguration.parseBypassHosts(proxyBypassHosts)
        switch proxyMode {
        case .off:
            return .none
        case .http:
            return .http(host: host, port: port, username: optUser, password: optPass, useTLS: proxyUseTLS, bypassHosts: bypass)
        case .socks5:
            return .socks5(host: host, port: port, username: optUser, password: optPass, bypassHosts: bypass)
        }
    }

    /// Applies the saved appearance and accent, unless a launch argument set them.
    func applyAtLaunch(appearanceOverride: Bool, accentOverride: Bool) {
        appearanceOverridden = appearanceOverride
        accentOverridden = accentOverride
        if !appearanceOverride { applyAppearance() }
        if !accentOverride { Theme.shared.accentChoice = accent }
    }

    private func applyAppearance() {
        NSApp.appearance = appearance.appearanceName.map { NSAppearance(named: $0) } ?? nil
    }

    /// Transport options for a request sent from the request pane.
    func transportOptions() -> TransportOptions {
        TransportOptions(
            timeout: requestTimeoutSeconds > 0 ? .seconds(requestTimeoutSeconds) : nil,
            allowInsecureTLS: !verifySSLCertificates,
            followRedirects: followRedirects,
            maxRedirects: maxRedirects,
            proxy: proxyConfiguration,
            clientCertificates: clientCertificates
        )
    }
}

extension Notification.Name {
    static let speclyResponseLayoutChanged = Notification.Name("dev.specly.responseLayoutChanged")
}
