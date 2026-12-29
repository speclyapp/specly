import Foundation
import SpeclyCore

/// Reads Postman collections (v2.1, and v2.0, whose only difference we meet is the auth shape) and Postman environment
/// exports. Scripts and tests are never run or converted: the report lists them. Rules in `fixtures/import/README.md`;
/// pinned by `fixtures/import/postman/`.
public enum PostmanImport {
    public struct Options: Sendable {
        /// The new collection's ``SpeclyCollection/id``. Nil: the Postman `_postman_id` (lower-cased), else a new UUID.
        public var collectionID: String?
        /// When true, extracts the most common literal HTTP/HTTPS origin into `{{baseUrl}}`,
        /// sets it as a default collection variable, and creates a matching environment if none defines `baseUrl`.
        public var extractBaseURL: Bool

        public init(collectionID: String? = nil, extractBaseURL: Bool = false) {
            self.collectionID = collectionID
            self.extractBaseURL = extractBaseURL
        }
    }

    /// Imports a collection export and any environment exports that go with it.
    /// - Throws: ``ImportError`` when a file is not JSON or not a Postman collection or environment, or is v1.
    public static func collection(_ data: Data, environments: [Data] = [], options: Options = Options()) throws -> ImportResult {
        try run(data, environments: environments, options: options, previous: [:])
    }

    /// Imports a newer export of the collection that made `current` and merges it in: items keep their files by
    /// Postman id, the user's edits are kept, and both-sides changes are reported in ``ImportReport/merge``.
    /// - Parameters:
    ///   - current: The collection as it is now (read from its folder), with the user's edits.
    ///   - source: What it remembers about the earlier import (``ImportSource/read(at:)``).
    /// - Throws: ``ImportError`` as for ``collection(_:environments:options:)``, and `differentSource` when the export is
    ///   another Postman collection.
    public static func reimport(_ data: Data, environments: [Data] = [], into current: SpeclyCollection,
                                source: ImportSource) throws -> ReimportResult {
        guard source.kind == .postmanCollection else {
            throw ImportError(.differentSource, "This collection was not imported from a Postman collection.")
        }
        let fresh = try run(data, environments: environments,
                            options: Options(collectionID: current.id ?? source.base.id), previous: source.items, base: source.base)
        let newID = fresh.source?.sourceID
        if let was = source.sourceID, let now = newID, was != now {
            throw ImportError(.differentSource,
                              "This is another Postman collection (id \(now)); this collection was imported from \(was).")
        }
        let diff = ReloadDiffer.diff(loaded: source.base, edited: current, disk: fresh.collection)
        var merged = diff.merged
        merged.id = current.id
        // An environment the user added needs the secrets the requests refer to as well.
        var secrets = fresh.secrets
        for i in merged.environments.indices {
            let name = merged.environments[i].name
            guard !fresh.collection.environments.contains(where: { $0.name == name }) else { continue }
            for shared in fresh.report.movedSecrets where shared.environment == nil {
                guard !merged.environments[i].variables.contains(where: { $0.name == shared.name }),
                      let value = fresh.secrets.first(where: { $0.key.name == shared.name })?.value else { continue }
                merged.environments[i].variables.append(EnvironmentVariable(name: shared.name, secret: true))
                secrets.append(ImportedSecret(key: SecretKey(collection: merged.secretScope, environment: name, name: shared.name),
                                              value: value))
            }
        }
        var report = fresh.report
        report.merge = MergeReport(diff)
        let next = ImportSource(kind: .postmanCollection, sourceID: newID ?? source.sourceID,
                                items: fresh.source?.items ?? [:], base: fresh.collection)
        return ReimportResult(collection: merged, report: report, secrets: secrets, source: next)
    }

    static func run(_ data: Data, environments: [Data], options: Options, previous: [String: ImportSource.Entry],
                    base: SpeclyCollection? = nil) throws
        -> ImportResult {
        let root = try parse(data)
        guard let obj = root.objectValue else { throw ImportError(.notPostman, "A Postman collection must be a JSON object.") }
        if obj["requests"] != nil, obj["order"] != nil || obj["folders"] != nil {
            throw ImportError(.unsupportedVersion,
                              "This is a Postman collection v1; export it from Postman as Collection v2.1 and import that.")
        }
        guard let info = obj["info"]?.objectValue, obj["item"]?.arrayValue != nil else {
            if obj["values"] != nil {
                throw ImportError(.notPostman, "This is a Postman environment; add it with Add Environment File… alongside its collection.")
            }
            throw ImportError(.notPostman, "This is not a Postman collection (no 'info' and 'item').")
        }
        let schema = info["schema"]?.stringValue ?? ""
        let version: Version
        if schema.contains("v2.1") { version = .v21 } else if schema.contains("v2.0") { version = .v20 } else if schema.isEmpty {
            version = .v21
        } else if schema.contains("v1") {
            throw ImportError(.unsupportedVersion, "Postman collection format '\(schema)' is not supported; export as Collection v2.1")
        } else {
            version = .v21
        }
        var w = Walker(version: version, previous: previous)
        if version == .v20 {
            w.report.add(.init(.changed, path: "", location: "/info/schema", what: "format",
                               why: "Postman collection v2.0 was read as v2.1 (auth settings converted)"))
        }
        var collection = w.collection(obj, info: info)
        let id = options.collectionID ?? info["_postman_id"]?.stringValue?.lowercased() ?? UUID().uuidString.lowercased()
        collection.id = id
        var secrets: [ImportedSecret] = []
        var envNames = NameTable()
        for (n, envData) in environments.enumerated() {
            let e = try environmentResult(envData, collectionScope: collection.secretScope, index: n, names: &envNames)
            collection.environments.append(e.environment)
            secrets += e.secrets
            w.report.counts.environments += 1
            w.report.counts.variables += e.environment.variables.count
            w.report.counts.secrets += e.secrets.count
            for item in e.report.items { w.report.add(item) }
            w.report.secretKeys += e.report.secretKeys
            w.report.movedSecrets += e.report.movedSecrets
        }
        collection.environments.sort { $0.name < $1.name }
        var mover = SecretMover(collection, previous: base)
        mover.rewrite(&collection, marked: w.markedSecret)
        if options.extractBaseURL, let extracted = BaseURLExtractor.extract(into: &collection) {
            w.report.counts.variables += 1
            if let envName = extracted.environmentName {
                w.report.counts.environments += 1
                w.report.add(.init(
                    .mapped,
                    path: "environments/\(envName).yaml",
                    location: "/item",
                    what: "variable baseUrl",
                    why: "Extracted \(extracted.baseURL) from \(extracted.rewrittenCount) request(s) into {{baseUrl}} and environment '\(envName)'"
                ))
            } else {
                w.report.add(.init(
                    .mapped,
                    path: "collection.yaml",
                    location: "/item",
                    what: "variable baseUrl",
                    why: "Extracted \(extracted.baseURL) from \(extracted.rewrittenCount) request(s) into {{baseUrl}}"
                ))
            }
        }
        if let made = mover.declare(in: &collection) {
            w.report.counts.environments += 1
            w.note(.changed, "environment \(made)", "/item", "environment", "made to hold the secrets the requests use")
        }
        w.report.add(mover)
        secrets += mover.secrets
        let source = ImportSource(kind: .postmanCollection, sourceID: info["_postman_id"]?.stringValue?.lowercased(),
                                  items: w.ids, base: collection)
        return ImportResult(collection: collection, report: w.report, secrets: secrets, source: source)
    }

    /// Imports one environment export for an existing collection whose ``SpeclyCollection/secretScope`` is
    /// `collectionScope` (secret values are keyed with it).
    public static func environment(_ data: Data, collectionScope: String) throws -> EnvironmentImportResult {
        var names = NameTable()
        var result = try environmentResult(data, collectionScope: collectionScope, index: nil, names: &names)
        var mover = SecretMover(SpeclyCollection(id: collectionScope, name: "", environments: [result.environment]))
        mover.rewrite(&result.environment)
        result.report.add(mover)
        result.secrets += mover.secrets
        return result
    }

    // MARK: Environment

    static func environmentResult(_ data: Data, collectionScope: String, index: Int?, names: inout NameTable) throws
        -> EnvironmentImportResult {
        let root = try parse(data)
        guard let obj = root.objectValue, let values = obj["values"]?.arrayValue else {
            throw ImportError(.notPostman, "This is not a Postman environment (no 'values').")
        }
        var report = ImportReport(source: .postmanEnvironment)
        let file = index.map { "environments[\($0)]" } ?? ""
        let given = obj["name"]?.stringValue ?? "Environment"
        let name = names.claim(Naming.fileSafe(given, fallback: "Environment"))
        let path = "environment \(name)"
        report.add(.init(.mapped, path: path, location: file + "/name", what: "environment"))
        if name != given {
            report.add(.init(.changed, path: path, location: file + "/name", what: "name",
                             why: "'\(given)' became '\(name)' (environment names are file names)"))
        }
        if obj["_postman_variable_scope"]?.stringValue == "globals" {
            report.add(.init(.changed, path: path, location: file + "/_postman_variable_scope", what: "environment",
                             why: "Postman globals were imported as an environment"))
        }
        var vars: [EnvironmentVariable] = []
        var secrets: [ImportedSecret] = []
        var seen = Set<String>()
        for (i, v) in values.enumerated() {
            let loc = file + "/values/\(i)"
            guard let o = v.objectValue, let key = o["key"]?.stringValue, !key.isEmpty else {
                report.add(.init(.dropped, path: path, location: loc, what: "variable", why: "it has no name"))
                continue
            }
            let what = "variable \(key)"
            if o["enabled"]?.boolValue == false {
                report.add(.init(.dropped, path: path, location: loc, what: what, why: "it is disabled in Postman"))
                continue
            }
            if key.hasPrefix(SecretKey.reservedPrefix) {
                report.add(.init(.dropped, path: path, location: loc, what: what, why: "names starting with '@' are reserved"))
                continue
            }
            guard seen.insert(key).inserted else {
                report.add(.init(.dropped, path: path, location: loc, what: what, why: "a variable with this name comes earlier"))
                continue
            }
            let value = Postman.text(o["value"])
            if o["type"]?.stringValue == "secret" {
                vars.append(EnvironmentVariable(name: key, value: nil, secret: true))
                let skey = SecretKey(collection: collectionScope, environment: name, name: key)
                report.secretKeys.append(skey)
                if value.isEmpty {
                    report.add(.init(.changed, path: path, location: loc, what: what,
                                     why: "a secret with no value in the export; set it before sending"))
                } else {
                    secrets.append(ImportedSecret(key: skey, value: value))
                    report.movedSecrets.append(.init(name: key, environment: name, from: ["\(path) · \(what)"]))
                    report.add(.init(.changed, path: path, location: loc, what: what,
                                     why: "Postman marks it secret; its value goes to the secret store, not the file"))
                }
            } else {
                vars.append(EnvironmentVariable(name: key, value: value))
                report.add(.init(.mapped, path: path, location: loc, what: what))
            }
        }
        report.counts.environments = 1
        report.counts.variables = vars.count
        report.counts.secrets = secrets.count
        return EnvironmentImportResult(environment: Environment(name: name, variables: vars), report: report, secrets: secrets)
    }

    static func parse(_ data: Data) throws -> JSONNode {
        do {
            return try JSONNode.parseJSON(data)
        } catch {
            throw ImportError(.invalidJSON, "Not valid JSON: \(error.message).", line: error.line, column: error.column)
        }
    }

    enum Version { case v20, v21 }
}

/// Small helpers over Postman's JSON shapes.
enum Postman {
    /// A value as text: strings as they are, numbers and booleans as JSON, null or missing as empty.
    static func text(_ node: JSONNode?) -> String {
        guard let node else { return "" }
        switch node {
        case .string(let s): return s
        case .null: return ""
        case .bool(let b): return b ? "true" : "false"
        default: return node.jsonText()
        }
    }

    /// A description: a string, or `{content, type}`.
    static func description(_ node: JSONNode?) -> String? {
        guard let node else { return nil }
        let s = node.stringValue ?? node["content"]?.stringValue
        return (s?.isEmpty ?? true) ? nil : s
    }

    /// JSON pointer token escaping (RFC 6901).
    static func token(_ s: String) -> String {
        s.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }
}

/// File-safe, unique names within one folder (compared case-insensitively, as on macOS file systems).
struct NameTable {
    private var used = Set<String>()

    init(reserved: [String] = []) {
        for r in reserved { used.insert(r.lowercased()) }
    }

    /// `name`, or `name 2`, `name 3`, ... when `name + suffix` is taken. Returns the name without the suffix.
    mutating func claim(_ name: String, suffix: String = "") -> String {
        var candidate = name
        var n = 2
        while used.contains((candidate + suffix).lowercased()) {
            candidate = "\(name) \(n)"
            n += 1
        }
        used.insert((candidate + suffix).lowercased())
        return candidate
    }
}

enum Naming {
    /// A name usable as a file name on macOS, Linux and Windows: `/` and `\` become `-`, `:` and the other characters
    /// Windows refuses (`*?"<>|`) and control characters are removed, leading dots and surrounding spaces go, and an
    /// empty result becomes `fallback`.
    static func fileSafe(_ name: String, fallback: String) -> String {
        var out = ""
        for c in name {
            if c == "/" || c == "\\" {
                out.append("-")
            } else if ":*?\"<>|".contains(c) || c.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                continue
            } else {
                out.append(c)
            }
        }
        out = out.trimmingCharacters(in: .whitespaces)
        while out.hasPrefix(".") { out.removeFirst() }
        out = out.trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? fallback : out
    }
}
