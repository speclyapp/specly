import Foundation
import SpeclyCore

/// Takes literal credentials out of an imported collection: each becomes a `{{name}}` reference to a `secret: true`
/// environment variable, and its value an ``ImportedSecret`` for the secret store. Runs before the collection is
/// written or remembered (``ImportSource/base``), so neither file ever holds a value. Rules in `fixtures/import/README.md`.
struct SecretMover {
    /// A place a literal can be, stable between two imports of one source: request path and field.
    typealias Site = String

    private let collectionScope: String
    /// Names a new secret must not take: any variable, capture or `{{reference}}` in the collection.
    private var taken: Set<String>
    /// Names an earlier import gave, by site: a re-import keeps them, so a stored value stays with its own request.
    private let previous: [Site: String]
    /// Secrets every environment needs, in the order found.
    private(set) var shared: [(name: String, value: String)] = []
    private(set) var moved: [ImportReport.MovedSecret] = []
    private(set) var secrets: [ImportedSecret] = []

    /// - Parameter previous: the collection an earlier import of the same source produced.
    init(_ collection: SpeclyCollection, previous: SpeclyCollection? = nil) {
        collectionScope = collection.secretScope
        taken = Self.names(in: collection).union(VariableNameRules.builtIn)
        guard let previous else { self.previous = [:]; return }
        var reader = SiteReader()
        reader.read(previous)
        self.previous = reader.names
        taken.formUnion(Self.names(in: previous))
    }

    // MARK: Moving

    /// Rewrites everything outside the environments. Call ``declare(in:)`` once the environments are final.
    /// - Parameter marked: variables the source itself marks secret, as ``variableKey(_:_:)``.
    mutating func rewrite(_ c: inout SpeclyCollection, marked: Set<String> = []) {
        // Environments win over collection variables, so a collection secret keeps its name and moves down to them.
        c.variables = c.variables.compactMap { v in
            guard Self.isSecret(v, path: "", marked: marked), !v.value.isEmpty else { return v }
            if !v.value.contains("{{"), !shared.contains(where: { $0.name == v.name }) {
                shared.append((v.name, v.value))
                moved.append(.init(name: v.name, from: ["variable \(v.name)"]))
                return nil
            }
            return Variable(name: v.name, value: literals(v.value, "\(v.name) secret", path: "", what: "variable \(v.name)"))
        }
        c.auth = auth(c.auth, path: "")
        rewrite(&c.items, parent: "", marked: marked)
    }

    /// Moves the environments' own secrets, then declares the shared ones in every environment (making one if there is
    /// none). Returns the name of an environment it made.
    mutating func declare(in c: inout SpeclyCollection) -> String? {
        for i in c.environments.indices { rewrite(&c.environments[i]) }
        guard !shared.isEmpty else { return nil }
        var made: String?
        if c.environments.isEmpty {
            c.environments = [Environment(name: "default", variables: [])]
            made = "default"
        }
        for i in c.environments.indices { declareShared(in: &c.environments[i]) }
        return made
    }

    /// Adds the shared secrets an environment does not define.
    mutating func declareShared(in env: inout Environment) {
        for s in shared where !env.variables.contains(where: { $0.name == s.name }) {
            env.variables.append(EnvironmentVariable(name: s.name, secret: true))
            store(s.name, s.value, in: env.name)
        }
    }

    /// Moves one environment's literal secrets, each kept for that environment only.
    mutating func rewrite(_ env: inout Environment) {
        var added: [EnvironmentVariable] = []
        for i in env.variables.indices {
            let v = env.variables[i]
            guard !v.secret, let value = v.value, SecretHeuristics.isSecretField(name: v.name, value: value) else { continue }
            let from = ["environment \(env.name) · variable \(v.name)"]
            if !value.contains("{{") {
                env.variables[i] = EnvironmentVariable(name: v.name, secret: true)
                store(v.name, value, in: env.name)
                moved.append(.init(name: v.name, environment: env.name, from: from))
                continue
            }
            // Secrets are used as they are, so only the literal parts move and the references stay.
            env.variables[i].value = SecretHeuristics.mapLiterals(value) { part in
                let name = claim(Self.camel("\(v.name) secret"))
                added.append(EnvironmentVariable(name: name, secret: true))
                store(name, part, in: env.name)
                moved.append(.init(name: name, environment: env.name, from: from))
                return "{{\(name)}}"
            }
        }
        env.variables += added
    }

    private mutating func store(_ name: String, _ value: String, in environment: String) {
        secrets.append(ImportedSecret(key: SecretKey(collection: collectionScope, environment: environment, name: name),
                                      value: value))
    }

    private mutating func rewrite(_ items: inout [CollectionItem], parent: String, marked: Set<String>) {
        for i in items.indices {
            switch items[i] {
            case .folder(var f):
                let path = parent.isEmpty ? f.name : parent + "/" + f.name
                f.variables = variables(f.variables, path: path, marked: marked)
                f.auth = auth(f.auth, path: path)
                rewrite(&f.items, parent: path, marked: marked)
                items[i] = .folder(f)
            case .request(var r):
                rewrite(&r, path: parent.isEmpty ? r.name : parent + "/" + r.name, marked: marked)
                items[i] = .request(r)
            }
        }
    }

    private mutating func rewrite(_ r: inout Request, path: String, marked: Set<String>) {
        r.variables = variables(r.variables, path: path, marked: marked)
        r.auth = auth(r.auth, path: path)
        r.url = SecretHeuristics.mapURL(r.url) { name, value in
            literals(value, name, path: path, what: name == "url password" ? name : "query \(name)")
        }
        r.query = parameters(r.query, path: path, what: "query")
        for i in r.headers.indices where SecretHeuristics.isSecretField(name: r.headers[i].name, value: r.headers[i].value) {
            let name = r.headers[i].name
            r.headers[i].value = SecretHeuristics.mapHeader(name, r.headers[i].value) { hint, value in
                literals(value, hint, path: path, what: Self.headerSite(name, hint))
            }
        }
        switch r.body {
        case .json(let text): r.body = .json(json(text, path: path))
        case .raw(let text, let type) where text.drop(while: \.isWhitespace).first.map({ "{[".contains($0) }) == true:
            r.body = .raw(content: json(text, path: path), contentType: type)
        case .graphql(let query, let vars, let operation):
            r.body = .graphql(query: query, variables: vars.map { json($0, path: path) }, operationName: operation)
        case .formURLEncoded(let fields): r.body = .formURLEncoded(parameters(fields, path: path, what: "body field"))
        case .multipart(var parts):
            for i in parts.indices {
                guard case .text(let v) = parts[i].content, SecretHeuristics.isSecretField(name: parts[i].name, value: v) else { continue }
                parts[i].content = .text(literals(v, parts[i].name, path: path, what: "body part \(parts[i].name)"))
            }
            r.body = .multipart(parts)
        default: break
        }
    }

    private mutating func json(_ text: String, path: String) -> String {
        SecretHeuristics.mapJSON(text) { key, value in literals(value, key, path: path, what: "body \(key)") }
    }

    private mutating func parameters(_ list: [Parameter], path: String, what: String) -> [Parameter] {
        list.map { p in
            guard SecretHeuristics.isSecretField(name: p.name, value: p.value) else { return p }
            return Parameter(name: p.name, value: literals(p.value, p.name, path: path, what: "\(what) \(p.name)"), enabled: p.enabled)
        }
    }

    /// Folder and request variables win over environments, so they stay and point at a secret with another name.
    private mutating func variables(_ list: [Variable], path: String, marked: Set<String>) -> [Variable] {
        list.map { v in
            guard Self.isSecret(v, path: path, marked: marked) else { return v }
            return Variable(name: v.name, value: literals(v.value, "\(v.name) secret", path: path, what: "variable \(v.name)"))
        }
    }

    private mutating func auth(_ a: Auth, path: String) -> Auth {
        switch a {
        case .bearer(let t): return .bearer(token: literals(t, "auth token", path: path, what: "auth token"))
        case .basic(let u, let p):
            return .basic(username: u, password: literals(p, "basic password", path: path, what: "auth password"))
        case .apiKey(let n, let v, let l):
            let hint = n.isEmpty || n.contains("{{") ? "api key" : n
            return .apiKey(name: n, value: literals(v, hint, path: path, what: "auth API key"), location: l)
        case .oauth2(var o):
            o.clientSecret = o.clientSecret.map { literals($0, "client secret", path: path, what: "auth client secret") }
            o.refreshToken = o.refreshToken.map { literals($0, "oauth refresh token", path: path, what: "auth refresh token") }
            o.authorizationParameters = parameters(o.authorizationParameters, path: path, what: "auth parameter")
            return .oauth2(o)
        case .awsSigV4(var s):
            s.secretAccessKey = literals(s.secretAccessKey, "aws secret access key", path: path, what: "auth AWS secret access key")
            s.sessionToken = s.sessionToken.map { literals($0, "aws session token", path: path, what: "auth AWS session token") }
            return .awsSigV4(s)
        case .none, .inherit, .login: return a  // imports never make a login flow
        }
    }

    /// `value` with its literal parts replaced by references. The same value under the same name is one secret.
    private mutating func literals(_ value: String, _ hint: String, path: String, what: String) -> String {
        var part = 0
        return SecretHeuristics.mapLiterals(value) { literal in
            defer { part += 1 }
            let base = Self.camel(hint)
            let from = path.isEmpty ? what : "\(path) · \(what)"
            let old = previous[SiteReader.site(path: path, what: what, part: part)]
            let name: String
            if let old, !shared.contains(where: { $0.name == old && $0.value != literal }) {
                name = old
            } else if let same = shared.first(where: { $0.value == literal && Self.isName($0.name, from: base) }) {
                name = same.name
            } else {
                name = claim(base)
            }
            if shared.contains(where: { $0.name == name }) {
                if let i = moved.firstIndex(where: { $0.name == name && $0.environment == nil }), !moved[i].from.contains(from) {
                    moved[i].from.append(from)
                }
            } else {
                shared.append((name, literal))
                moved.append(.init(name: name, from: [from]))
            }
            return "{{\(name)}}"
        }
    }

    // MARK: Names

    /// `header X-API-Key`, or `cookie sid` for one cookie of a `Cookie` header.
    static func headerSite(_ name: String, _ hint: String) -> String { hint == name ? "header \(name)" : hint }

    static func variableKey(_ path: String, _ name: String) -> String { path + "\u{0}" + name }

    private static func isSecret(_ v: Variable, path: String, marked: Set<String>) -> Bool {
        marked.contains(variableKey(path, v.name)) || SecretHeuristics.isSecretField(name: v.name, value: v.value)
    }

    private mutating func claim(_ base: String) -> String {
        var name = base
        var n = 2
        while !taken.insert(name).inserted { name = "\(base)\(n)"; n += 1 }
        return name
    }

    /// `name` is `base`, or `base` with a number from ``claim(_:)``.
    private static func isName(_ name: String, from base: String) -> Bool {
        name.hasPrefix(base) && name.dropFirst(base.count).allSatisfy(\.isNumber)
    }

    /// `X-API-Key` -> `xApiKey`, `auth token` -> `authToken`, `clientSecret` stays.
    static func camel(_ text: String) -> String {
        let words = text.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
        guard let first = words.first else { return "secret" }
        func isUpper(_ w: String) -> Bool { w == w.uppercased() }
        let head = isUpper(first) ? first.lowercased() : first.prefix(1).lowercased() + first.dropFirst()
        return head + words.dropFirst().map { w in
            w.prefix(1).uppercased() + (isUpper(w) ? w.dropFirst().lowercased() : String(w.dropFirst()))
        }.joined()
    }

    private static func names(in c: SpeclyCollection) -> Set<String> {
        var out = Set(c.variables.map(\.name))
        for e in c.environments { out.formUnion(e.variables.map(\.name)) }
        func walk(_ items: [CollectionItem]) {
            for item in items {
                switch item {
                case .folder(let f): out.formUnion(f.variables.map(\.name)); walk(f.items)
                case .request(let r): out.formUnion(r.variables.map(\.name)); out.formUnion(r.captures.map(\.name))
                }
            }
        }
        walk(c.items)
        // References too: a name nothing defines must stay unresolved, not pick up a secret.
        for data in CollectionWriter.files(for: c).values {
            for m in String(decoding: data, as: UTF8.self).matches(of: /\{\{\s*([^\s{}]+)\s*\}\}/) { out.insert(String(m.1)) }
        }
        return out
    }
}

/// Reads which secret each site of an already moved collection refers to.
private struct SiteReader {
    private(set) var names: [SecretMover.Site: String] = [:]

    static func site(path: String, what: String, part: Int) -> SecretMover.Site { "\(path)\u{0}\(what)\u{0}\(part)" }

    mutating func read(_ c: SpeclyCollection) {
        // A name counts only when every environment that has it says it is secret.
        let vars = c.environments.flatMap(\.variables)
        let secret = Set(vars.filter(\.secret).map(\.name)).subtracting(vars.filter { !$0.secret }.map(\.name))
        guard !secret.isEmpty else { return }
        func add(_ value: String?, _ path: String, _ what: String) {
            guard let value else { return }
            for (i, m) in value.matches(of: /\{\{([^\s{}]+)\}\}/).map({ String($0.1) }).filter(secret.contains).enumerated() {
                let site = Self.site(path: path, what: what, part: i)
                if names[site] == nil { names[site] = m }
            }
        }
        func auth(_ a: Auth, _ path: String) {
            switch a {
            case .bearer(let t): add(t, path, "auth token")
            case .basic(_, let p): add(p, path, "auth password")
            case .apiKey(_, let v, _): add(v, path, "auth API key")
            case .oauth2(let o):
                add(o.clientSecret, path, "auth client secret")
                add(o.refreshToken, path, "auth refresh token")
                for p in o.authorizationParameters { add(p.value, path, "auth parameter \(p.name)") }
            case .awsSigV4(let s):
                add(s.secretAccessKey, path, "auth AWS secret access key")
                add(s.sessionToken, path, "auth AWS session token")
            case .none, .inherit, .login: break
            }
        }
        func json(_ text: String, _ path: String) {
            _ = SecretHeuristics.mapJSON(text, all: true) { key, value in add(value, path, "body \(key)"); return value }
        }
        func walk(_ items: [CollectionItem], _ parent: String) {
            for item in items {
                switch item {
                case .folder(let f):
                    let path = parent.isEmpty ? f.name : parent + "/" + f.name
                    for v in f.variables { add(v.value, path, "variable \(v.name)") }
                    auth(f.auth, path)
                    walk(f.items, path)
                case .request(let r):
                    let path = parent.isEmpty ? r.name : parent + "/" + r.name
                    for v in r.variables { add(v.value, path, "variable \(v.name)") }
                    auth(r.auth, path)
                    _ = SecretHeuristics.mapURL(r.url, all: true) { name, value in
                        add(value, path, name == "url password" ? name : "query \(name)")
                        return value
                    }
                    for q in r.query { add(q.value, path, "query \(q.name)") }
                    for h in r.headers {
                        _ = SecretHeuristics.mapHeader(h.name, h.value) { hint, value in
                            add(value, path, SecretMover.headerSite(h.name, hint))
                            return value
                        }
                    }
                    switch r.body {
                    case .json(let t), .raw(let t, _): json(t, path)
                    case .graphql(_, let v, _): if let v { json(v, path) }
                    case .formURLEncoded(let fields): for f in fields { add(f.value, path, "body field \(f.name)") }
                    case .multipart(let parts):
                        for p in parts { if case .text(let v) = p.content { add(v, path, "body part \(p.name)") } }
                    default: break
                    }
                }
            }
        }
        for v in c.variables { add(v.value, "", "variable \(v.name)") }
        auth(c.auth, "")
        walk(c.items, "")
    }
}
