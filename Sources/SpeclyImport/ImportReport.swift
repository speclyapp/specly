import SpeclyCore

/// What an import did with each part of its source, shown to the user before anything is written.
///
/// Every request, folder, environment and variable gets a ``Item/Outcome-swift.enum/mapped`` entry; anything that
/// was converted gets a ``Item/Outcome-swift.enum/changed`` entry and anything left out a
/// ``Item/Outcome-swift.enum/dropped`` entry, each with the reason. Pinned by `fixtures/import/`.
public struct ImportReport: Codable, Equatable, Sendable {
    /// What was read.
    public enum Source: String, Codable, Sendable {
        case postmanCollection
        case postmanEnvironment
        case curl
        case paw
    }

    /// One entry of the report.
    public struct Item: Codable, Equatable, Sendable {
        public enum Outcome: String, Codable, Sendable {
            /// Imported as it was.
            case mapped
            /// Imported, but converted; ``Item/why`` says how.
            case changed
            /// Not imported; ``Item/why`` says why.
            case dropped
        }

        public var outcome: Outcome
        /// The item in the imported collection, by display names: `Users/Get user`, or `` for the collection itself,
        /// `environment Dev` for an environment.
        public var path: String
        /// Where it is in the source: a JSON pointer for Postman files (`/item/0/request/auth`), `argument 3` for cURL.
        public var location: String
        /// The part concerned: `request`, `folder`, `auth`, `body`, `header X-Trace`, `variable baseUrl`, `script prerequest`.
        public var what: String
        /// Why it changed or was dropped. Nil for mapped items.
        public var why: String?

        public init(_ outcome: Outcome, path: String, location: String, what: String, why: String? = nil) {
            self.outcome = outcome
            self.path = path
            self.location = location
            self.what = what
            self.why = why
        }
    }

    /// A credential the import keeps out of every file: a `secret: true` environment variable, its value in
    /// ``ImportResult/secrets``. Never holds the value.
    public struct MovedSecret: Codable, Equatable, Sendable {
        /// The variable that refers to it.
        public var name: String
        /// The one environment it belongs to. Nil: every environment has it.
        public var environment: String?
        /// Where it was: `Pets/Get pet · header X-API-Key`.
        public var from: [String]

        public init(name: String, environment: String? = nil, from: [String]) {
            self.name = name
            self.environment = environment
            self.from = from
        }
    }

    /// A value in a pasted cURL command that looks like a credential. Postman and Paw imports move theirs (``MovedSecret``).
    public struct SecretCandidate: Codable, Equatable, Sendable {
        public var path: String
        public var location: String
        /// `variable token`, `auth token`, `header Authorization`.
        public var what: String

        public init(path: String, location: String, what: String) {
            self.path = path
            self.location = location
            self.what = what
        }
    }

    /// How many of each thing the import produced.
    public struct Counts: Codable, Equatable, Sendable {
        public var folders = 0
        public var requests = 0
        public var environments = 0
        public var variables = 0
        /// Values that go to the secret store (``ImportResult/secrets``).
        public var secrets = 0
        public var mapped = 0
        public var changed = 0
        public var dropped = 0
        /// Script lines taken out of scripts: capture lines, and alias lines nothing kept uses (``ScriptReport/converted``).
        public var convertedLines = 0
        /// Status-only tests, covered by the spec check and left in the kept script.
        public var coveredTests = 0
        /// Scripts written to the collection disabled, with what could not be converted.
        public var keptScripts = 0

        public init() {}

        enum CodingKeys: String, CodingKey {
            case folders, requests, environments, variables, secrets, mapped, changed, dropped
            case convertedLines, coveredTests, keptScripts
        }

        /// The script counts may be omitted (0), so reports from before them read unchanged.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            folders = try c.decode(Int.self, forKey: .folders)
            requests = try c.decode(Int.self, forKey: .requests)
            environments = try c.decode(Int.self, forKey: .environments)
            variables = try c.decode(Int.self, forKey: .variables)
            secrets = try c.decode(Int.self, forKey: .secrets)
            mapped = try c.decode(Int.self, forKey: .mapped)
            changed = try c.decode(Int.self, forKey: .changed)
            dropped = try c.decode(Int.self, forKey: .dropped)
            convertedLines = try c.decodeIfPresent(Int.self, forKey: .convertedLines) ?? 0
            coveredTests = try c.decodeIfPresent(Int.self, forKey: .coveredTests) ?? 0
            keptScripts = try c.decodeIfPresent(Int.self, forKey: .keptScripts) ?? 0
        }
    }

    /// A script line that became a capture (or an alias line no longer needed, with no ``capture``).
    public struct ConvertedLine: Codable, Equatable, Sendable {
        /// 1-based, in the Postman `exec` lines.
        public var line: Int
        public var text: String
        public var capture: CaptureRule?
        /// How the result differs from Postman, when it does beyond running only on 2xx responses.
        public var note: String?

        public init(line: Int, text: String, capture: CaptureRule?, note: String? = nil) {
            self.line = line
            self.text = text
            self.capture = capture
            self.note = note
        }
    }

    /// A status-only test. The spec check already flags an unexpected status, so it is not converted; it stays in
    /// the kept script.
    public struct CoveredTest: Codable, Equatable, Sendable {
        /// 1-based first line.
        public var line: Int
        /// The whole statement, lines joined with `\n`.
        public var text: String
        public var status: Int

        public init(line: Int, text: String, status: Int) {
            self.line = line
            self.text = text
            self.status = status
        }
    }

    /// What happened to one Postman script (event).
    public struct ScriptReport: Codable, Equatable, Sendable {
        /// Display path of the request or folder; `` for the collection.
        public var path: String
        /// JSON pointer of the event (`/item/0/event/1`).
        public var location: String
        public var listen: Script.Listen
        public var converted: [ConvertedLine]
        public var covered: [CoveredTest]
        /// The lines written to the disabled script, untouched. Empty when everything converted.
        public var kept: [String]

        public init(path: String, location: String, listen: Script.Listen, converted: [ConvertedLine] = [],
                    covered: [CoveredTest] = [], kept: [String] = []) {
            self.path = path
            self.location = location
            self.listen = listen
            self.converted = converted
            self.covered = covered
            self.kept = kept
        }
    }

    public var source: Source
    public var counts: Counts
    public var items: [Item]
    /// The secret store keys the import fills (values are in ``ImportResult/secrets``, never here).
    public var secretKeys: [SecretKey]
    public var secretCandidates: [SecretCandidate]
    /// The credentials that go to the secret store, in the order found.
    public var movedSecrets: [MovedSecret]
    /// For a re-import: how the source's changes merged with the user's collection.
    public var merge: MergeReport?
    /// Every Postman script, in source order: what converted to captures, what is covered, what was kept.
    public var scripts: [ScriptReport]

    public init(source: Source, counts: Counts = Counts(), items: [Item] = [], secretKeys: [SecretKey] = [],
                secretCandidates: [SecretCandidate] = [], movedSecrets: [MovedSecret] = [], merge: MergeReport? = nil,
                scripts: [ScriptReport] = []) {
        self.scripts = scripts
        self.source = source
        self.counts = counts
        self.items = items
        self.secretKeys = secretKeys
        self.secretCandidates = secretCandidates
        self.movedSecrets = movedSecrets
        self.merge = merge
    }

    enum CodingKeys: String, CodingKey { case source, counts, items, secretKeys, secretCandidates, movedSecrets, merge, scripts }

    /// `scripts` and `movedSecrets` may be omitted (none), so reports from before them read unchanged.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(Source.self, forKey: .source)
        counts = try c.decode(Counts.self, forKey: .counts)
        items = try c.decode([Item].self, forKey: .items)
        secretKeys = try c.decode([SecretKey].self, forKey: .secretKeys)
        secretCandidates = try c.decode([SecretCandidate].self, forKey: .secretCandidates)
        movedSecrets = try c.decodeIfPresent([MovedSecret].self, forKey: .movedSecrets) ?? []
        merge = try c.decodeIfPresent(MergeReport.self, forKey: .merge)
        scripts = try c.decodeIfPresent([ScriptReport].self, forKey: .scripts) ?? []
    }

    mutating func add(_ item: Item) {
        items.append(item)
        switch item.outcome {
        case .mapped: counts.mapped += 1
        case .changed: counts.changed += 1
        case .dropped: counts.dropped += 1
        }
    }

    /// Records what a ``SecretMover`` moved.
    mutating func add(_ mover: SecretMover) {
        movedSecrets += mover.moved
        secretKeys += mover.secrets.map(\.key)
        counts.secrets += mover.secrets.count
    }

    /// Items that changed or were dropped: what the user must look at.
    public var attention: [Item] { items.filter { $0.outcome != .mapped } }
}

/// Why an import could not start: the input is not something we read.
public struct ImportError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Kind: String, Codable, Sendable {
        /// Not valid JSON.
        case invalidJSON
        /// JSON, but not a Postman collection or environment.
        case notPostman
        /// A Postman format version we do not read (v1).
        case unsupportedVersion
        /// A re-import from another source than the one the collection was imported from.
        case differentSource
        /// Not a cURL command, or a command without a URL.
        case invalidCurl
        /// Not a Paw (.paw) document.
        case notPaw
        /// A corrupt or unreadable Paw (.paw) binary store.
        case invalidPaw
    }

    public var kind: Kind
    public var message: String
    /// 1-based line and column for ``Kind/invalidJSON``.
    public var line: Int?
    public var column: Int?

    public init(_ kind: Kind, _ message: String, line: Int? = nil, column: Int? = nil) {
        self.kind = kind
        self.message = message
        self.line = line
        self.column = column
    }

    public var description: String { message }
}
