import AppKit
import Foundation
import Observation
import SpeclyCore

/// Auth settings for one spec opened in live mode. Live mode has no collection on disk, so the
/// non-secret parts (auth per level, environments, identities) are kept per spec source in
/// `~/Library/Application Support/Specly/LiveAuth/<hash>.json`, and every secret (password,
/// token, API key value, client secret) goes through the `SecretStore` (the Keychain), keyed
/// `(source, environment, name)` like a collection's secrets.
///
/// Levels follow the collection model: the API (collection), a tag (folder), the request.
struct LiveAuthSettings: Codable, Equatable, Sendable {
    /// The normalised spec URL these settings belong to.
    var source: String
    /// Default auth for the whole API. Never `.inherit`.
    var api: Auth = .none
    /// Auth per tag (sidebar group); missing means inherit.
    var tags: [String: Auth] = [:]
    /// Auth per operation (sidebar row id); missing means inherit.
    var operations: [String: Auth] = [:]
    /// One environment per server base URL, with its identities.
    var environments: [LiveEnvironment] = []
    /// Levels whose auth is switched off but kept (`api`, `tag:<name>`, `request:<id>`).
    var disabled: [String]?
    /// Public or anonymous-optional operations that explicitly opted in to inherit Whole API auth.
    var inheritAPIAuth: [String]?
    /// Multipart and file bodies per operation (sidebar row id): file paths and part settings,
    /// never file contents. Text bodies are not kept.
    var bodies: [String: Body]?
    /// Requests the user edited whose operation a newer spec removed: kept so nothing is dropped
    /// silently (the spec-change sheet lists them). Secrets are never in them: values are as typed.
    var removedRequests: [RemovedRequest]?
    /// "Save from response" rules per operation (sidebar row id), run after every send.
    var captures: [String: [CaptureRule]]?
    /// Variables of the whole API (a collection's variables), per tag (a folder's) and per operation (a
    /// request's). Plain values only; secrets belong to the account or the server.
    var apiVariables: [Variable]?
    var tagVariables: [String: [Variable]]?
    var operationVariables: [String: [Variable]]?
    /// Pre-request and post-response scripts at collection (whole API), tag (folder), and operation levels.
    var apiScripts: [Script]?
    var tagScripts: [String: [Script]]?
    var operationScripts: [String: [Script]]?
    /// Custom server base URLs added by the user in Live Mode (for example testing a prod spec against localhost or dev).
    var customServers: [String]?
    /// Standalone JSON Schema text per operation (sidebar row id) for response validation without/alongside OpenAPI.
    var operationSchemas: [String: String]?
}

/// An edited request whose operation the spec no longer has.
struct RemovedRequest: Codable, Equatable, Sendable {
    struct Row: Codable, Equatable, Sendable {
        var name: String
        var location: String
        /// As typed: `{{variables}}` stay unresolved. Empty when ``notKept``.
        var value: String
        var enabled: Bool
        /// The value looked like a credential (Authorization, Proxy-Authorization, Cookie, or a name the spec
        /// marks as an API key) and was not written to disk.
        var notKept: Bool?
    }

    /// The sidebar row id it had.
    var id: String
    var method: String
    var path: String
    var params: [Row]
    /// The text body as typed, when it was a text body.
    var body: String?
    var removedAt: Date
}

/// A server of the spec as an environment: its variables and the identities that can sign in.
struct LiveEnvironment: Codable, Equatable, Sendable {
    /// The base URL (`https://petstore.swagger.io/v2`).
    var name: String
    var variables: [EnvironmentVariable] = []
    var identities: [Identity] = []
    var defaultIdentity: String?
}

/// Where the auth that applies to a request comes from.
enum AuthLevel: Hashable, Sendable {
    case request
    case tag(String)
    case api

    var title: String {
        switch self {
        case .request: String(localized: "This request")
        case let .tag(name): String(localized: "Tag \(name)")
        case .api: String(localized: "Whole API")
        }
    }
}

/// Full result of resolving effective auth for an operation, including whether Whole API auth
/// was skipped because the OpenAPI spec marks the endpoint public or anonymous-optional.
struct EffectiveAuthResult: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case requestOverride
        case tagOverride
        case apiInherited
        case apiOptedIn
        case skippedForPublicEndpoint
        case noneConfigured
    }

    let auth: Auth
    let level: AuthLevel?
    let reason: Reason
    /// Whole API auth that was skipped for a public/optional OpenAPI endpoint, if any.
    let skippedAPIAuth: Auth?
}

/// A credential an auth reads through `{{name}}`: the name, whether it is secret, its label.
/// Built from the auth's own templates, so a spec proposal's variable (`{{apiKey}}`,
/// `{{petstore_auth_token}}`) gets a field without a fixed list.
struct CredentialField: Hashable, Sendable {
    /// The variable name (kept as `rawValue` for the store's keys).
    let rawValue: String
    let isSecret: Bool

    init(_ name: String, secret: Bool? = nil) {
        rawValue = name
        isSecret = secret ?? Self.looksSecret(name)
    }

    static let username = CredentialField("username", secret: false)
    static let password = CredentialField("password", secret: true)
    static let token = CredentialField("token", secret: true)
    static let apiKey = CredentialField("apiKey", secret: true)
    static let clientId = CredentialField("clientId", secret: false)
    static let clientSecret = CredentialField("clientSecret", secret: true)

    var title: String {
        switch rawValue {
        case "username": String(localized: "Username")
        case "password": String(localized: "Password")
        case "token": String(localized: "Token")
        case "apiKey": String(localized: "Key")
        case "clientId": String(localized: "Client ID")
        case "clientSecret": String(localized: "Client secret")
        case "awsAccessKeyId": String(localized: "Access Key ID")
        case "awsSecretKey": String(localized: "Secret Access Key")
        case "awsSessionToken": String(localized: "Session Token")
        default: rawValue
        }
    }

    /// Passwords, secrets, tokens and keys are secret; names and ids are not.
    static func looksSecret(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.hasSuffix("id") || lower.contains("user") || lower.contains("email") { return false }
        return ["password", "secret", "token", "key", "pass"].contains { lower.contains($0) }
    }

    /// Variables the server or the session fill, never asked for.
    static let builtIn: Set<String> = ["baseUrl", "origin", "accessToken", "refreshToken", "tokenType"]

    /// The credentials an auth reads, in the order its templates name them.
    static func fields(for auth: Auth) -> [CredentialField] {
        var templates: [String] = []
        switch auth {
        case .none, .inherit: break
        case let .bearer(token): templates = [token]
        case let .basic(username, password): templates = [username, password]
        case let .apiKey(name, value, _): templates = [name, value]
        case let .oauth2(settings): templates = [settings.tokenURL, settings.clientID, settings.clientSecret, settings.scope, settings.audience, settings.refreshToken].compactMap { $0 }
        case let .login(flow):
            for request in [flow.request] + (flow.refresh.map { [$0] } ?? []) {
                templates.append(request.url)
                templates += request.headers.flatMap { [$0.name, $0.value] }
                switch request.body {
                case let .json(text), let .raw(text, _): templates.append(text)
                case let .formURLEncoded(fields): templates += fields.flatMap { [$0.name, $0.value] }
                default: break
                }
            }
        case let .awsSigV4(settings):
            templates = [settings.accessKeyID, settings.secretAccessKey, settings.sessionToken, settings.region, settings.service].compactMap { $0 }
        }
        var names: [String] = []
        for template in templates {
            var rest = Substring(template)
            while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
                let name = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, !name.hasPrefix("$"), !builtIn.contains(name), !names.contains(name) { names.append(name) }
                rest = rest[close.upperBound...]
            }
        }
        return names.map { CredentialField($0) }
    }
}

@MainActor
@Observable
final class AuthSettingsStore {
    var settings: LiveAuthSettings
    /// Bumped on every secret write so views that show "saved" re-read.
    var secretsVersion = 0
    let secrets: SecretStore
    private let fileURL: URL?
    /// Invoked whenever settings change on a disk-backed collection so YAML files stay in sync.
    var onSave: (() -> Void)?

    /// `directory` nil keeps everything in memory (snapshots and tests).
    init(source: URL, secrets: SecretStore, directory: URL? = AuthSettingsStore.defaultDirectory) {
        let normalised = Self.normalise(source)
        self.secrets = secrets
        self.fileURL = directory?.appendingPathComponent(Self.fileName(for: normalised))
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode(LiveAuthSettings.self, from: data), stored.source == normalised {
            settings = stored
        } else {
            settings = LiveAuthSettings(source: normalised)
        }
    }

    /// Creates an in-memory auth/variable/capture store hydrated from a disk YAML collection.
    /// Secrets use `collection.secretScope` so Postman-imported secrets match automatically.
    init(collection: SpeclyCollection, secrets: SecretStore,
         requests: [DiskCollectionStore.RequestEntry], folders: [DiskCollectionStore.FolderEntry],
         onSave: (() -> Void)? = nil) {
        self.secrets = secrets
        self.fileURL = nil
        self.onSave = onSave

        var loaded = LiveAuthSettings(source: collection.secretScope)
        loaded.api = collection.auth == .inherit ? .none : collection.auth
        loaded.apiVariables = collection.variables.isEmpty ? nil : collection.variables
        loaded.apiScripts = collection.scripts.isEmpty ? nil : collection.scripts
        loaded.environments = collection.environments.map { env in
            LiveEnvironment(name: env.name, variables: env.variables, identities: env.identities, defaultIdentity: env.defaultIdentity)
        }

        var tagAuths: [String: Auth] = [:]
        var tagVars: [String: [Variable]] = [:]
        var tagScripts: [String: [Script]] = [:]
        for entry in folders {
            if entry.folder.auth != .inherit { tagAuths[entry.tag] = entry.folder.auth }
            if !entry.folder.variables.isEmpty { tagVars[entry.tag] = entry.folder.variables }
            if !entry.folder.scripts.isEmpty { tagScripts[entry.tag] = entry.folder.scripts }
        }
        loaded.tags = tagAuths
        loaded.tagVariables = tagVars.isEmpty ? nil : tagVars
        loaded.tagScripts = tagScripts.isEmpty ? nil : tagScripts

        var opAuths: [String: Auth] = [:]
        var opVars: [String: [Variable]] = [:]
        var opCaptures: [String: [CaptureRule]] = [:]
        var opScripts: [String: [Script]] = [:]
        for entry in requests {
            if entry.request.auth != .inherit { opAuths[entry.id] = entry.request.auth }
            if !entry.request.variables.isEmpty { opVars[entry.id] = entry.request.variables }
            if !entry.request.captures.isEmpty { opCaptures[entry.id] = entry.request.captures }
            if !entry.request.scripts.isEmpty { opScripts[entry.id] = entry.request.scripts }
        }
        loaded.operations = opAuths
        loaded.operationVariables = opVars.isEmpty ? nil : opVars
        loaded.captures = opCaptures.isEmpty ? nil : opCaptures
        loaded.operationScripts = opScripts.isEmpty ? nil : opScripts

        self.settings = loaded
    }

    /// `~/Library/Application Support/Specly/LiveAuth`, or for test and scripted runs
    /// (``SecretStoreChoice/inMemory``) a temporary folder removed at quit, so a check never changes
    /// the owner's saved auth settings.
    /// `--live-auth-dir <path>`: test runs use this folder instead of a throwaway one (relaunch checks).
    nonisolated(unsafe) static var directoryOverride: URL?

    static var defaultDirectory: URL? {
        if SecretStoreChoice.inMemory, let directoryOverride { return directoryOverride }
        if SecretStoreChoice.inMemory { return ephemeralDirectory }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Specly/LiveAuth", isDirectory: true)
    }

    private static let ephemeralDirectory: URL = {
        removeStaleEphemeralFolders()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("specly-ephemeral-\(ProcessInfo.processInfo.processIdentifier)/LiveAuth", isDirectory: true)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        return url
    }()

    /// Removes `specly-ephemeral-<pid>` folders of test runs that ended without quitting normally
    /// (killed or crashed): only that prefix in the temporary directory, only when the pid is gone.
    static func removeStaleEphemeralFolders() {
        let temp = FileManager.default.temporaryDirectory
        let prefix = "specly-ephemeral-"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? [] where name.hasPrefix(prefix) {
            guard let pid = Int32(name.dropFirst(prefix.count)), pid > 0 else { continue }
            if kill(pid, 0) == 0 || errno != ESRCH { continue }
            try? FileManager.default.removeItem(at: temp.appendingPathComponent(name, isDirectory: true))
        }
    }

    /// The secret scope (collection part of `SecretKey`).
    var sourceID: String { settings.source }

    // MARK: Levels

    func auth(at level: AuthLevel) -> Auth {
        switch level {
        case .request: .inherit
        case let .tag(name): settings.tags[name] ?? .inherit
        case .api: settings.api
        }
    }

    func auth(at level: AuthLevel, operation: String) -> Auth {
        level == .request ? (settings.operations[operation] ?? .inherit) : auth(at: level)
    }

    func setAuth(_ auth: Auth, at level: AuthLevel, operation: String) {
        switch level {
        case .request:
            settings.operations[operation] = auth == .inherit ? nil : auth
            if auth != .inherit, var optedIn = settings.inheritAPIAuth {
                optedIn.removeAll { $0 == operation }
                settings.inheritAPIAuth = optedIn.isEmpty ? nil : optedIn
            }
        case let .tag(name): settings.tags[name] = auth == .inherit ? nil : auth
        case .api: settings.api = auth == .inherit ? .none : auth
        }
        save()
    }

    /// Whether a public or anonymous-optional OpenAPI operation explicitly opted in to inherit Whole API auth.
    func inheritsAPIAuth(for operation: String) -> Bool {
        settings.inheritAPIAuth?.contains(operation) ?? false
    }

    /// Persists whether a public or anonymous-optional OpenAPI operation opts in to Whole API auth.
    func setInheritsAPIAuth(_ enabled: Bool, for operation: String) {
        var list = settings.inheritAPIAuth ?? []
        list.removeAll { $0 == operation }
        if enabled { list.append(operation) }
        let next = list.isEmpty ? nil : list
        guard next != settings.inheritAPIAuth else { return }
        settings.inheritAPIAuth = next
        save()
    }

    /// Resolves effective auth for an operation with metadata explaining inheritance or public-endpoint skipping.
    ///
    /// - Parameters:
    ///   - operation: Sidebar row / operation id.
    ///   - tag: Optional tag / folder name.
    ///   - specRequiresAuth: `true` when OpenAPI requires auth, `false` when OpenAPI marks the endpoint
    ///     public or anonymous-optional, `nil` when no OpenAPI operation applies (e.g., spec-less collection).
    func resolveEffectiveAuth(operation: String, tag: String?, specRequiresAuth: Bool? = nil) -> EffectiveAuthResult {
        func at(_ auth: Auth, _ level: AuthLevel, _ reason: EffectiveAuthResult.Reason) -> EffectiveAuthResult {
            let effective = isDisabled(level, operation: operation) ? Auth.none : auth
            return EffectiveAuthResult(auth: effective, level: level, reason: reason, skippedAPIAuth: nil)
        }
        if let own = settings.operations[operation], own != .inherit {
            return at(own, .request, .requestOverride)
        }
        if let tag, let folder = settings.tags[tag], folder != .inherit {
            return at(folder, .tag(tag), .tagOverride)
        }
        if specRequiresAuth == false {
            if inheritsAPIAuth(for: operation) {
                guard settings.api != .none else {
                    return EffectiveAuthResult(auth: .none, level: nil, reason: .noneConfigured, skippedAPIAuth: nil)
                }
                return at(settings.api, .api, .apiOptedIn)
            }
            let skipped: Auth? = settings.api == .none ? nil : settings.api
            return EffectiveAuthResult(auth: .none, level: nil, reason: .skippedForPublicEndpoint, skippedAPIAuth: skipped)
        }
        guard settings.api != .none else {
            return EffectiveAuthResult(auth: .none, level: nil, reason: .noneConfigured, skippedAPIAuth: nil)
        }
        return at(settings.api, .api, .apiInherited)
    }

    /// The auth a request sends with, and the level it comes from (`nil` level: nothing set).
    /// A disabled level stops there and sends no auth, keeping its settings for later.
    func effectiveAuth(operation: String, tag: String?, specRequiresAuth: Bool? = nil) -> (auth: Auth, level: AuthLevel?) {
        let resolved = resolveEffectiveAuth(operation: operation, tag: tag, specRequiresAuth: specRequiresAuth)
        return (resolved.auth, resolved.level)
    }

    private func key(_ level: AuthLevel, operation: String) -> String {
        switch level {
        case .request: "request:" + operation
        case let .tag(name): "tag:" + name
        case .api: "api"
        }
    }

    func isDisabled(_ level: AuthLevel, operation: String) -> Bool {
        settings.disabled?.contains(key(level, operation: operation)) ?? false
    }

    func setDisabled(_ disabled: Bool, at level: AuthLevel, operation: String) {
        var list = settings.disabled ?? []
        list.removeAll { $0 == key(level, operation: operation) }
        if disabled { list.append(key(level, operation: operation)) }
        settings.disabled = list.isEmpty ? nil : list
        save()
    }

    /// Moves a request's own auth up to the whole API; the request then inherits it.
    func moveToAPI(operation: String) {
        guard let own = settings.operations[operation], own != .inherit else { return }
        settings.api = own
        settings.operations[operation] = nil
        if isDisabled(.request, operation: operation) {
            setDisabled(false, at: .request, operation: operation)
            setDisabled(true, at: .api, operation: operation)
        }
        save()
    }

    /// Whether `name` is defined for templates where requests run now, and what it is.
    func variableInfo(_ name: String, identity: String?, environment: String, run: RunVariables = RunVariables(),
                      operation: String? = nil, tag: String? = nil) -> VariableInfo {
        if name.hasPrefix("$") { return .runtime(String(localized: "Filled in when sending")) }
        if ["accessToken", "refreshToken", "tokenType"].contains(name) {
            return .runtime(String(localized: "From the sign-in response"))
        }
        let found = definitions(of: name, operation: operation, tag: tag, identity: identity, environment: environment, run: run)
        if let first = found.first {
            let overrides = found.dropFirst().map(\.source.title)
            if first.secret {
                // A secret that is not stored yet does not resolve.
                guard first.value != nil else { return .undefined(scopeName(identity: identity, environment: environment)) }
                return .secret(from: first.source.title, overrides: overrides, inMemory: first.source == .run)
            }
            return .value(first.value ?? "", from: first.source.title, overrides: overrides)
        }
        if environment.contains("://") {
            var base = environment
            while base.hasSuffix("/") { base.removeLast() }
            if name == "baseUrl" { return .value(base, from: String(localized: "the server address")) }
            if name == "origin" {
                return .value(URL(string: base).map { "\($0.scheme ?? "https")://\($0.host ?? "")" + ($0.port.map { ":\($0)" } ?? "") } ?? base,
                              from: String(localized: "the server address"))
            }
        }
        return .undefined(scopeName(identity: identity, environment: environment))
    }

    private func scopeName(identity: String?, environment: String) -> String {
        identity.map { String(localized: "\(environment) as \($0)") } ?? environment
    }

    var customServers: [String] { settings.customServers ?? [] }

    /// Normalizes and remembers a custom server base URL for this spec (for example `http://localhost:3000` or `https://dev.api.com`).
    @discardableResult
    func addCustomServer(_ rawURL: String) throws -> String {
        let normalized = try Self.normalizeCustomServerURL(rawURL)
        var list = settings.customServers ?? []
        if !list.contains(normalized) {
            list.append(normalized)
            settings.customServers = list
            save()
        }
        return normalized
    }

    static func normalizeCustomServerURL(_ rawURL: String) throws -> String {
        var text = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw NSError(domain: "Specly.CustomServer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Enter a base URL such as http://localhost:3000 or https://dev.api.com."),
            ])
        }
        if !text.contains("://") {
            let lower = text.lowercased()
            let isLocal = lower.hasPrefix("localhost") || lower.hasPrefix("127.0.0.1") || lower.hasPrefix("[::1]")
            text = (isLocal ? "http://" : "https://") + text
        }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            throw NSError(domain: "Specly.CustomServer", code: 2, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Enter a valid HTTP or HTTPS base URL."),
            ])
        }
        return text
    }

    // MARK: Environments and identities

    func environment(_ name: String) -> LiveEnvironment {
        settings.environments.first { $0.name == name } ?? LiveEnvironment(name: name)
    }

    func updateEnvironment(_ name: String, _ change: (inout LiveEnvironment) -> Void) {
        var environment = environment(name)
        change(&environment)
        if let index = settings.environments.firstIndex(where: { $0.name == name }) {
            settings.environments[index] = environment
        } else {
            settings.environments.append(environment)
        }
        save()
    }

    func identities(in environment: String) -> [Identity] { self.environment(environment).identities }

    /// Adds an identity and makes it the default; returns the name used (made unique).
    @discardableResult
    func addIdentity(_ proposed: String, in environment: String) -> String {
        let name = Self.uniqueName(Self.identityName(proposed), taken: identities(in: environment).map(\.name))
        updateEnvironment(environment) {
            $0.identities.append(Identity(name: name))
            $0.defaultIdentity = name
        }
        return name
    }

    /// Renames an identity and moves its secrets to the new name.
    @discardableResult
    func renameIdentity(_ old: String, to proposed: String, in environment: String) -> String {
        let others = identities(in: environment).map(\.name).filter { $0 != old }
        let name = Self.uniqueName(Self.identityName(proposed), taken: others)
        guard name != old else { return old }
        for variable in secretVariables(identity: old, environment: environment) {
            let from = SecretKey.identity(collection: sourceID, environment: environment, identity: old, name: variable)
            if let value = (try? secrets.secret(for: from)) ?? nil {
                try? secrets.setSecret(value, for: .identity(collection: sourceID, environment: environment, identity: name, name: variable))
                try? secrets.removeSecret(for: from)
            }
        }
        updateEnvironment(environment) { env in
            if let index = env.identities.firstIndex(where: { $0.name == old }) { env.identities[index].name = name }
            if env.defaultIdentity == old { env.defaultIdentity = name }
        }
        return name
    }

    /// Deletes an identity and its secrets.
    func deleteIdentity(_ name: String, in environment: String) {
        for variable in secretVariables(identity: name, environment: environment) {
            try? secrets.removeSecret(for: .identity(collection: sourceID, environment: environment, identity: name, name: variable))
        }
        updateEnvironment(environment) { env in
            env.identities.removeAll { $0.name == name }
            if env.defaultIdentity == name { env.defaultIdentity = env.identities.first?.name }
        }
        secretsVersion += 1
    }

    func selectIdentity(_ name: String?, in environment: String) {
        updateEnvironment(environment) { $0.defaultIdentity = name }
    }

    // MARK: Credentials

    /// A credential's value: from the identity when one is given, else from the environment.
    /// Secret values come from the Keychain.
    func credential(_ field: CredentialField, identity: String?, environment: String) -> String {
        if field.isSecret {
            return (try? secrets.secret(for: secretKey(field, identity: identity, environment: environment))) ?? ""
        }
        let variables = identity.flatMap { name in self.environment(environment).identities.first { $0.name == name }?.variables }
            ?? self.environment(environment).variables
        return variables.first { $0.name == field.rawValue }?.value ?? ""
    }

    /// Stores a credential. Secrets go to the Keychain only; the settings file keeps their name
    /// with `secret: true` and no value.
    func setCredential(_ value: String, for field: CredentialField, identity: String?, environment: String) {
        let variable: EnvironmentVariable
        if field.isSecret {
            let key = secretKey(field, identity: identity, environment: environment)
            if value.isEmpty { try? secrets.removeSecret(for: key) } else { try? secrets.setSecret(value, for: key) }
            variable = EnvironmentVariable(name: field.rawValue, value: nil, secret: true)
            secretsVersion += 1
        } else {
            variable = EnvironmentVariable(name: field.rawValue, value: value, secret: false)
        }
        updateEnvironment(environment) { env in
            func put(_ list: inout [EnvironmentVariable]) {
                if let index = list.firstIndex(where: { $0.name == field.rawValue }) { list[index] = variable } else { list.append(variable) }
            }
            if let identity, let index = env.identities.firstIndex(where: { $0.name == identity }) {
                put(&env.identities[index].variables)
            } else {
                put(&env.variables)
            }
        }
    }

    func secretKey(_ field: CredentialField, identity: String?, environment: String) -> SecretKey {
        if let identity {
            return .identity(collection: sourceID, environment: environment, identity: identity, name: field.rawValue)
        }
        return SecretKey(collection: sourceID, environment: environment, name: field.rawValue)
    }

    /// The resolver for a request's templates (URL, headers, body, auth), built by SpeclyCore's one scope
    /// builder: this session's captures, the request, its category (one folder per tag), the account, the
    /// server, the whole API; then the server's `baseUrl` and `origin`.
    func resolver(identity: String?, environment: String, run: RunVariables = RunVariables(),
                  operation: String? = nil, tag: String? = nil) -> VariableResolver {
        let env = self.environment(environment)
        let request = operation.map { Request(name: $0, url: "", variables: settings.operationVariables?[$0] ?? []) }
        let folders = tag.map { [Folder(name: $0, variables: settings.tagVariables?[$0] ?? [])] } ?? []
        let collection = SpeclyCollection(name: sourceID, variables: settings.apiVariables ?? [])
        let core = VariableResolver(
            request: request, folders: folders, collection: collection,
            environment: Environment(name: env.name, variables: env.variables, identities: env.identities, defaultIdentity: env.defaultIdentity),
            identity: identity.flatMap { name in env.identities.first { $0.name == name } },
            run: run, secrets: secrets, collectionID: sourceID)
        guard environment.contains("://") else { return core }
        var base = environment
        while base.hasSuffix("/") { base.removeLast() }
        let origin = URL(string: base).map { url in
            "\(url.scheme ?? "https")://\(url.host ?? "")" + (url.port.map { ":\($0)" } ?? "")
        } ?? base
        let server = VariableResolver.Scope(label: "server", values: ["baseUrl": .plain(base), "origin": .plain(origin)])
        return VariableResolver(scopes: core.scopes + [server], secrets: secrets, dynamic: core.dynamic)
    }

    /// Names of the secret variables an identity (or, with nil, the server) has stored.
    private func secretVariables(identity: String?, environment: String) -> [String] {
        let env = self.environment(environment)
        let variables = identity.flatMap { name in env.identities.first { $0.name == name }?.variables } ?? env.variables
        return variables.filter(\.secret).map(\.name)
    }

    /// Forgets every auth setting of this spec and removes its secrets from the Keychain.
    func removeAll() {
        for environment in settings.environments {
            for variable in environment.variables where variable.secret {
                try? secrets.removeSecret(for: SecretKey(collection: sourceID, environment: environment.name, name: variable.name))
            }
            for identity in environment.identities {
                for variable in identity.variables where variable.secret {
                    try? secrets.removeSecret(for: .identity(collection: sourceID, environment: environment.name, identity: identity.name, name: variable.name))
                }
            }
        }
        settings = LiveAuthSettings(source: settings.source)
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        secretsVersion += 1
    }

    // MARK: Upload bodies

    /// The multipart or file body kept for an operation, if any.
    func storedBody(operation: String) -> Body? { settings.bodies?[operation] }

    /// Keeps a multipart or file body (paths only); any other body removes the entry.
    func setStoredBody(_ body: Body?, operation: String) {
        var bodies = settings.bodies ?? [:]
        switch body {
        case .multipart?, .file?: bodies[operation] = body
        default: bodies[operation] = nil
        }
        guard (bodies.isEmpty ? nil : bodies) != settings.bodies else { return }
        settings.bodies = bodies.isEmpty ? nil : bodies
        save()
    }

    /// Requests kept for operations a newer spec removed.
    var removedRequests: [RemovedRequest] { settings.removedRequests ?? [] }

    /// Keeps requests whose operation the spec removed (same id replaces an older copy).
    func keepRemoved(_ requests: [RemovedRequest]) {
        guard !requests.isEmpty else { return }
        var kept = (settings.removedRequests ?? []).filter { old in !requests.contains { $0.id == old.id } }
        kept += requests
        settings.removedRequests = kept
        save()
    }

    /// The settings file, for checks that no secret value is in it.
    var settingsFileURL: URL? { fileURL }

    // MARK: Disk

    func save() {
        onSave?()
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(settings).write(to: fileURL, options: .atomic)
        } catch {
            // Settings are a convenience; a failed write keeps them for this session.
        }
    }

    // MARK: Standalone JSON Schema

    func customSchema(operation: String) -> String {
        settings.operationSchemas?[operation] ?? ""
    }

    func setCustomSchema(_ text: String, operation: String) {
        guard !operation.isEmpty else { return }
        var map = settings.operationSchemas ?? [:]
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            map.removeValue(forKey: operation)
        } else {
            map[operation] = text
        }
        settings.operationSchemas = map.isEmpty ? nil : map
        save()
    }

    /// `HTTPS://Api.Example.com:443/v1/openapi.json?x#y` → `https://api.example.com/v1/openapi.json`.
    static func normalise(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if (components.scheme == "https" && components.port == 443) || (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        var text = components.string ?? url.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// FNV-1a 64 of the normalised source: a stable file name with no URL characters in it.
    static func fileName(for source: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in source.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return String(format: "%016llx.json", hash)
    }

    /// Identity names are `[A-Za-z0-9_-]+` (contract); other characters become `-`.
    static func identityName(_ proposed: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let mapped = proposed.trimmingCharacters(in: .whitespaces).unicodeScalars
            .map { allowed.contains($0) && $0.isASCII ? Character($0) : "-" }
        let name = String(mapped)
        return name.isEmpty ? "identity" : name
    }

    private static func uniqueName(_ name: String, taken: [String]) -> String {
        guard taken.contains(name) else { return name }
        var index = 2
        while taken.contains("\(name)-\(index)") { index += 1 }
        return "\(name)-\(index)"
    }
}
