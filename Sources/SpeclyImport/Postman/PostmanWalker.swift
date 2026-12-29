import Foundation
import SpeclyCore

/// Walks a Postman collection's JSON and builds the Specly model, writing the report as it goes.
struct Walker {
    let version: PostmanImport.Version
    var report = ImportReport(source: .postmanCollection)
    /// Variables Postman marks secret (``SecretMover/variableKey(_:_:)``), for the mover to take out.
    var markedSecret = Set<String>()
    /// Postman item id to where the item went (for the next import).
    var ids: [String: ImportSource.Entry] = [:]
    /// The previous import's ids: an item seen before keeps its name (and so its file) when it stays in the same folder.
    let previous: [String: ImportSource.Entry]

    init(version: PostmanImport.Version, previous: [String: ImportSource.Entry] = [:]) {
        self.version = version
        self.previous = previous
    }

    /// A Postman item's id (`id`, or `_postman_id` in older exports).
    static func itemID(_ o: JSONObject) -> String? {
        (o["id"] ?? o["_postman_id"])?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
    }

    mutating func note(_ outcome: ImportReport.Item.Outcome, _ path: String, _ ptr: String, _ what: String, _ why: String? = nil) {
        report.add(.init(outcome, path: path, location: ptr.isEmpty ? "/" : ptr, what: what, why: why))
    }

    // MARK: Collection, folders, items

    mutating func collection(_ obj: JSONObject, info: JSONObject) -> SpeclyCollection {
        let name = (info["name"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 } ?? "Imported collection"
        note(.mapped, "", "/info", "collection")
        var c = SpeclyCollection(name: name, description: Postman.description(info["description"]))
        c.variables = variables(obj["variable"], "/variable", "")
        c.scripts = events(obj["event"], "/event", "", convert: false).scripts
        let a = auth(obj["auth"], "/auth", "", isCollection: true)
        c.auth = a == .inherit ? .none : a
        let (items, order) = self.items(obj["item"]?.arrayValue ?? [], "/item", parent: "", isRoot: true)
        c.items = items
        c.order = order
        return c
    }

    mutating func items(_ list: [JSONNode], _ ptr: String, parent: String, isRoot: Bool) -> ([CollectionItem], [String]) {
        var names = NameTable(reserved: isRoot
            ? [CollectionFiles.environmentsDirectory, CollectionFiles.filesDirectory, "collection.yaml"]
            : [CollectionFiles.folderFileName])
        var out: [CollectionItem] = []
        var order: [String] = []
        // Items seen in the previous import, still in the same folder, take their old names first.
        var kept: [Int: String] = [:]
        for (i, node) in list.enumerated() {
            guard let o = node.objectValue, let id = Self.itemID(o), let before = previous[id] else { continue }
            let isFolder = o["item"]?.arrayValue != nil
            guard before.kind == (isFolder ? .folder : .request), Self.parent(of: before.path) == parent else { continue }
            let oldName = String(before.path.split(separator: "/").last ?? "")
            let suffix = isFolder ? "" : ".yaml"
            if !oldName.isEmpty, names.claim(oldName, suffix: suffix) == oldName { kept[i] = oldName }
        }
        for (i, node) in list.enumerated() {
            let p = "\(ptr)/\(i)"
            guard let o = node.objectValue else {
                note(.dropped, parent, p, "item", "not a request or folder")
                continue
            }
            let given = o["name"]?.stringValue ?? ""
            let isFolder = o["item"]?.arrayValue != nil
            let fallback = isFolder ? "Folder" : "Request"
            // Entries are unique per folder: a folder `x` and a request `x.yaml` can sit side by side.
            let safe = kept[i] ?? names.claim(Naming.fileSafe(given, fallback: fallback), suffix: isFolder ? "" : ".yaml")
            let path = parent.isEmpty ? safe : parent + "/" + safe
            if let id = Self.itemID(o) { ids[id] = ImportSource.Entry(kind: isFolder ? .folder : .request, path: path) }
            let renamed: String?
            if kept[i] != nil {
                renamed = safe == Naming.fileSafe(given, fallback: fallback) ? nil
                    : "kept the name '\(safe)' from the earlier import; Postman now calls it '\(given)'"
            } else {
                renamed = safe == given ? nil
                    : given.isEmpty ? "no name in Postman; named '\(safe)'"
                    : "'\(given)' became '\(safe)' (names are file names and unique in a folder)"
            }
            if isFolder {
                let f = folder(o, p, name: safe, path: path, renamed: renamed)
                out.append(.folder(f))
                order.append(f.name)
            } else {
                let r = request(o, p, name: safe, path: path, renamed: renamed)
                out.append(.request(r))
                order.append(r.name + ".yaml")
            }
        }
        // The model keeps items sorted by entry name; `order` carries Postman's order.
        return (out.sorted { $0.entryName < $1.entryName }, order)
    }

    mutating func folder(_ o: JSONObject, _ ptr: String, name: String, path: String, renamed: String?) -> Folder {
        note(.mapped, path, ptr, "folder")
        if let renamed { note(.changed, path, ptr + "/name", "name", renamed) }
        report.counts.folders += 1
        var f = Folder(name: name, description: Postman.description(o["description"]))
        f.variables = variables(o["variable"], ptr + "/variable", path)
        f.scripts = events(o["event"], ptr + "/event", path, convert: false).scripts
        f.auth = auth(o["auth"], ptr + "/auth", path, isCollection: false)
        let (items, order) = self.items(o["item"]?.arrayValue ?? [], ptr + "/item", parent: path, isRoot: false)
        f.items = items
        f.order = order
        return f
    }

    mutating func request(_ item: JSONObject, _ ptr: String, name: String, path: String, renamed: String?) -> Request {
        note(.mapped, path, ptr, "request")
        if let renamed { note(.changed, path, ptr + "/name", "name", renamed) }
        report.counts.requests += 1
        let (scripts, captures) = events(item["event"], ptr + "/event", path, convert: true)
        if let responses = item["response"]?.arrayValue, !responses.isEmpty {
            note(.dropped, path, ptr + "/response", "examples",
                 "\(responses.count) saved example response\(responses.count == 1 ? "" : "s"); examples are not imported")
        }
        if let ppb = item["protocolProfileBehavior"]?.objectValue, !ppb.isEmpty {
            note(.dropped, path, ptr + "/protocolProfileBehavior", "settings",
                 "Postman request settings (\(ppb.keys.joined(separator: ", "))) are not imported")
        }
        var vars = variables(item["variable"], ptr + "/variable", path)
        let rp = ptr + "/request"
        guard let reqNode = item["request"] else {
            note(.changed, path, ptr, "request", "no request in Postman; imported as GET with an empty URL")
            return Request(name: name, url: "", variables: vars, captures: captures, scripts: scripts)
        }
        if let s = reqNode.stringValue {
            return Request(name: name, url: text(s, path, rp, "URL"), variables: vars, captures: captures, scripts: scripts)
        }
        let r = reqNode.objectValue ?? JSONObject()
        let method = (r["method"]?.stringValue).flatMap { $0.isEmpty ? nil : $0.uppercased() } ?? "GET"
        var req = Request(name: name, method: method, url: "")
        req.description = Postman.description(r["description"]) ?? Postman.description(item["description"])
        let u = url(r["url"], rp + "/url", path)
        req.url = u.url
        req.query = u.disabledQuery
        vars += u.pathVariables.filter { pv in !vars.contains { $0.name == pv.name } }
        req.variables = vars
        req.headers = headers(r["header"], rp + "/header", path)
        req.auth = auth(r["auth"], rp + "/auth", path, isCollection: false)
        req.body = body(r["body"], rp + "/body", path)
        req.captures = captures
        req.scripts = scripts
        return req
    }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    // MARK: Variables, events

    mutating func variables(_ node: JSONNode?, _ ptr: String, _ path: String) -> [Variable] {
        guard let list = node?.arrayValue else { return [] }
        var out: [Variable] = []
        var seen = Set<String>()
        for (i, v) in list.enumerated() {
            let p = "\(ptr)/\(i)"
            guard let o = v.objectValue, let key = (o["key"] ?? o["id"])?.stringValue, !key.isEmpty else {
                note(.dropped, path, p, "variable", "it has no name")
                continue
            }
            let what = "variable \(key)"
            if o["disabled"]?.boolValue == true {
                note(.dropped, path, p, what, "it is disabled in Postman")
                continue
            }
            if key.hasPrefix(SecretKey.reservedPrefix) {
                note(.dropped, path, p, what, "names starting with '@' are reserved")
                continue
            }
            guard seen.insert(key).inserted else {
                note(.dropped, path, p, what, "a variable with this name comes earlier")
                continue
            }
            report.counts.variables += 1
            if o["type"]?.stringValue == "secret" {
                let value = text(Postman.text(o["value"]), path, p, what)
                out.append(Variable(name: key, value: value))
                markedSecret.insert(SecretMover.variableKey(path, key))
                note(.changed, path, p, what, value.isEmpty
                     ? "a secret with no value in the export; define it as a secret in an environment"
                     : "Postman marks it secret; its value goes to the secret store, not the file")
                continue
            }
            let value = text(Postman.text(o["value"]), path, p, what)
            out.append(Variable(name: key, value: value))
            note(.mapped, path, p, what)
        }
        return out
    }

    /// Postman events: simple lines of request `test` scripts become captures (``PostmanScripts``); the rest of
    /// every script is kept, disabled and untouched. Scripts are never run.
    mutating func events(_ node: JSONNode?, _ ptr: String, _ path: String, convert: Bool)
        -> (scripts: [Script], captures: [CaptureRule]) {
        guard let list = node?.arrayValue else { return ([], []) }
        var scripts: [Script] = []
        var captures: [CaptureRule] = []
        for (i, e) in list.enumerated() {
            let p = "\(ptr)/\(i)"
            let listenText = e["listen"]?.stringValue ?? "script"
            let exec = e["script"]?["exec"]
            // `exec` is a list of lines, or (in some exports) one string.
            let lines: [String] = exec?.arrayValue?.compactMap(\.stringValue)
                ?? exec?.stringValue.map { $0.components(separatedBy: "\n") } ?? []
            if lines.allSatisfy({ $0.allSatisfy(\.isWhitespace) }) { continue }
            let what = "script \(listenText)"
            guard let listen = Script.Listen(rawValue: listenText) else {
                note(.dropped, path, p, what, "Postman scripts listen for 'prerequest' or 'test'")
                continue
            }
            if e["disabled"]?.boolValue == true {
                // Not run in Postman either: kept as it is, nothing converts.
                report.scripts.append(.init(path: path, location: p, listen: listen, kept: lines))
                report.counts.keptScripts += 1
                scripts.append(Script(listen: listen, enabled: false, exec: lines))
                let n = lines.count
                note(.changed, path, p, what, "disabled in Postman; \(n) line\(n == 1 ? "" : "s") kept as a disabled script")
                continue
            }
            var r = PostmanScripts.convert(lines, listen: listen, convert: convert)
            // A captured credential goes to the secret store too, not into the environment's file.
            for i in r.converted.indices {
                if let name = r.converted[i].capture?.name, SecretHeuristics.looksSecret(name: name) {
                    r.converted[i].capture?.secret = true
                }
            }
            report.scripts.append(.init(path: path, location: p, listen: listen, converted: r.converted,
                                        covered: r.covered, kept: r.kept))
            report.counts.convertedLines += r.converted.count
            report.counts.coveredTests += r.covered.count
            captures += r.captures
            if !r.kept.isEmpty {
                report.counts.keptScripts += 1
                scripts.append(Script(listen: listen, enabled: false, exec: r.kept))
            }
            note(.changed, path, p, what, Self.scriptWhy(r, notConverted: !convert && listen == .test))
        }
        return (scripts, captures)
    }

    static func scriptWhy(_ r: PostmanScripts.Result, notConverted: Bool) -> String {
        func lines(_ n: Int) -> String { "\(n) line\(n == 1 ? "" : "s")" }
        var parts: [String] = []
        let rules = r.captures.count
        if rules > 0 {
            parts.append("\(rules) line\(rules == 1 ? "" : "s") became captures (saved on 2xx responses only; Postman ran the script on any status)")
        }
        if r.converted.count > rules {
            parts.append("the response alias line is no longer needed")
        }
        if !r.covered.isEmpty {
            let n = r.covered.count
            parts.append("\(n) status test\(n == 1 ? " is" : "s are") covered by the spec check")
        }
        if r.kept.isEmpty {
            parts.append("nothing else was left")
        } else {
            parts.append("\(lines(r.kept.count)) kept disabled for safety; enable in the Scripts tab to run")
            if notConverted { parts.append("only request test scripts convert to captures") }
        }
        return parts.joined(separator: "; ")
    }

    // MARK: URL, headers

    struct URLParts {
        var url: String
        var disabledQuery: [Parameter]
        var pathVariables: [Variable]
    }

    mutating func url(_ node: JSONNode?, _ ptr: String, _ path: String) -> URLParts {
        guard let node else { return URLParts(url: "", disabledQuery: [], pathVariables: []) }
        if let s = node.stringValue {
            return URLParts(url: pathVariables(in: text(s, path, ptr, "URL"), known: [], ptr, path).0, disabledQuery: [], pathVariables: [])
        }
        let o = node.objectValue ?? JSONObject()
        var raw = o["raw"]?.stringValue ?? ""
        let query = o["query"]?.arrayValue ?? []
        if raw.isEmpty {
            raw = built(o, query)
        }
        raw = text(raw, path, ptr + "/raw", "URL")
        var disabled: [Parameter] = []
        for (i, q) in query.enumerated() where q["disabled"]?.boolValue == true {
            let key = Postman.text(q["key"])
            disabled.append(Parameter(name: key, value: text(Postman.text(q["value"]), path, "\(ptr)/query/\(i)", "query \(key)"),
                                      enabled: false))
        }
        var known: [Variable] = []
        for (i, v) in (o["variable"]?.arrayValue ?? []).enumerated() {
            guard let key = (v["key"] ?? v["id"])?.stringValue, !key.isEmpty else { continue }
            known.append(Variable(name: key, value: text(Postman.text(v["value"]), path, "\(ptr)/variable/\(i)", "path variable \(key)")))
        }
        let (url, used) = pathVariables(in: raw, known: known, ptr, path)
        let vars = used.map { name in known.first { $0.name == name } ?? Variable(name: name, value: "") }
        return URLParts(url: url, disabledQuery: disabled, pathVariables: vars)
    }

    /// A URL from Postman's parts when `raw` is missing.
    func built(_ o: JSONObject, _ query: [JSONNode]) -> String {
        var s = ""
        if let p = o["protocol"]?.stringValue, !p.isEmpty { s += p + "://" }
        if let h = o["host"]?.arrayValue { s += h.map { Postman.text($0) }.joined(separator: ".") } else { s += Postman.text(o["host"]) }
        if let port = o["port"], !Postman.text(port).isEmpty { s += ":" + Postman.text(port) }
        if let p = o["path"]?.arrayValue {
            s += p.map { "/" + ($0.stringValue ?? Postman.text($0["value"])) }.joined()
        } else if let p = o["path"]?.stringValue, !p.isEmpty {
            s += p.hasPrefix("/") ? p : "/" + p
        }
        let enabled = query.filter { $0["disabled"]?.boolValue != true }
        if !enabled.isEmpty {
            s += "?" + enabled.map { q in
                let v = q["value"]
                return URLQuery.encode(Postman.text(q["key"])) + (v == nil || v == .null ? "" : "=" + URLQuery.encode(Postman.text(v)))
            }.joined(separator: "&")
        }
        if let hash = o["hash"]?.stringValue, !hash.isEmpty { s += "#" + hash }
        return s
    }

    /// Postman path variables (`/users/:id`) become templates (`/users/{{id}}`). Returns the URL and the names used.
    mutating func pathVariables(in url: String, known: [Variable], _ ptr: String, _ path: String) -> (String, [String]) {
        // Only the path: before `?` and `#`, after the scheme and host.
        let end = url.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? url.endIndex
        let head = String(url[..<end])
        let tail = String(url[end...])
        var start = head.startIndex
        if let scheme = head.range(of: "://") { start = scheme.upperBound }
        guard let firstSlash = head[start...].firstIndex(of: "/") else { return (url, []) }
        let prefix = String(head[..<firstSlash])
        var used: [String] = []
        let segments = head[firstSlash...].split(separator: "/", omittingEmptySubsequences: false).map { seg -> String in
            guard seg.hasPrefix(":"), seg.count > 1 else { return String(seg) }
            let name = String(seg.dropFirst())
            guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }) else { return String(seg) }
            if !used.contains(name) { used.append(name) }
            return "{{\(name)}}"
        }
        if !used.isEmpty {
            note(.changed, path, ptr, "URL",
                 "path variables " + used.map { ":\($0)" }.joined(separator: ", ")
                    + " became " + used.map { "{{\($0)}}" }.joined(separator: ", ") + " with request variables")
        }
        return (prefix + segments.joined(separator: "/") + tail, used)
    }

    mutating func headers(_ node: JSONNode?, _ ptr: String, _ path: String) -> [Parameter] {
        if let s = node?.stringValue {
            return BulkEdit.parseHeaderBlock(s).map { Parameter(name: $0.name, value: text($0.value, path, ptr, "header \($0.name)")) }
        }
        var out: [Parameter] = []
        for (i, h) in (node?.arrayValue ?? []).enumerated() {
            let key = Postman.text(h["key"])
            if key.isEmpty {
                note(.dropped, path, "\(ptr)/\(i)", "header", "it has no name")
                continue
            }
            out.append(Parameter(name: key, value: text(Postman.text(h["value"]), path, "\(ptr)/\(i)", "header \(key)"),
                                 enabled: h["disabled"]?.boolValue != true))
        }
        return out
    }

    // MARK: Body

    mutating func body(_ node: JSONNode?, _ ptr: String, _ path: String) -> Body {
        guard let o = node?.objectValue, let mode = o["mode"]?.stringValue else { return .none }
        if o["disabled"]?.boolValue == true {
            note(.dropped, path, ptr, "body", "the body is disabled in Postman")
            return .none
        }
        switch mode {
        case "raw":
            let raw = text(Postman.text(o["raw"]), path, ptr + "/raw", "body")
            let language = o["options"]?["raw"]?["language"]?.stringValue ?? "text"
            switch language {
            case "json": return .json(raw)
            case "javascript": return .raw(content: raw, contentType: "application/javascript")
            case "html": return .raw(content: raw, contentType: "text/html")
            case "xml": return .raw(content: raw, contentType: "application/xml")
            default: return .raw(content: raw, contentType: nil)
            }
        case "urlencoded":
            var fields: [Parameter] = []
            for (i, f) in (o["urlencoded"]?.arrayValue ?? []).enumerated() {
                let key = Postman.text(f["key"])
                fields.append(Parameter(name: key, value: text(Postman.text(f["value"]), path, "\(ptr)/urlencoded/\(i)", "body field \(key)"),
                                        enabled: f["disabled"]?.boolValue != true))
            }
            return .formURLEncoded(fields)
        case "formdata":
            var parts: [MultipartPart] = []
            for (i, f) in (o["formdata"]?.arrayValue ?? []).enumerated() {
                let p = "\(ptr)/formdata/\(i)"
                let key = Postman.text(f["key"])
                let enabled = f["disabled"]?.boolValue != true
                let ct = f["contentType"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                if f["type"]?.stringValue == "file" {
                    var sources: [String] = []
                    if let list = f["src"]?.arrayValue { sources = list.compactMap(\.stringValue) } else if let s = f["src"]?.stringValue { sources = [s] }
                    sources = sources.filter { !$0.isEmpty }
                    if sources.isEmpty {
                        parts.append(MultipartPart(name: key, content: .file(path: "", filename: nil), contentType: ct, enabled: enabled))
                        note(.changed, path, p, "body part \(key)", "no file chosen in Postman; imported as an empty file slot")
                        continue
                    }
                    if sources.count > 1 {
                        note(.changed, path, p, "body part \(key)", "\(sources.count) files became \(sources.count) parts named '\(key)'")
                    }
                    for s in sources {
                        parts.append(MultipartPart(name: key, content: .file(path: s, filename: nil), contentType: ct, enabled: enabled))
                    }
                    note(.changed, path, p + "/src", "body part \(key)",
                         "the file path comes from the machine that exported it; check it exists, or copy the file into files/")
                } else {
                    parts.append(MultipartPart(name: key, content: .text(text(Postman.text(f["value"]), path, p, "body part \(key)")),
                                               contentType: ct, enabled: enabled))
                }
            }
            return .multipart(parts)
        case "file":
            let src = o["file"]?["src"]?.stringValue ?? ""
            if src.isEmpty {
                if let content = o["file"]?["content"]?.stringValue, !content.isEmpty {
                    note(.changed, path, ptr + "/file", "body", "the inline file content was imported as a raw body")
                    return .raw(content: content, contentType: nil)
                }
                note(.changed, path, ptr + "/file", "body", "no file chosen in Postman; imported as an empty file slot")
                return .file(path: "", contentType: nil)
            }
            note(.changed, path, ptr + "/file/src", "body",
                 "the file path comes from the machine that exported it; check it exists, or copy the file into files/")
            return .file(path: src, contentType: nil)
        case "graphql":
            let g = o["graphql"]
            let query = text(Postman.text(g?["query"]), path, ptr + "/graphql/query", "body")
            let rawVariables = text(Postman.text(g?["variables"]), path, ptr + "/graphql/variables", "body")
            let variables = rawVariables.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : rawVariables
            let rawOp = Postman.text(g?["operationName"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let operationName = rawOp.isEmpty ? nil : rawOp
            return .graphql(query: query, variables: variables, operationName: operationName)
        default:
            note(.dropped, path, ptr + "/mode", "body", "body mode '\(mode)' is not supported")
            return .none
        }
    }

    // MARK: Auth

    /// Postman auth: `nil` or `{type: inherit}` inherits; `noauth` is none.
    mutating func auth(_ node: JSONNode?, _ ptr: String, _ path: String, isCollection: Bool) -> Auth {
        guard let o = node?.objectValue, let type = o["type"]?.stringValue else { return .inherit }
        let params = authParams(o, type)
        func p(_ key: String) -> String {
            text(Postman.text(params[key]), path, ptr + "/" + type, "auth")
        }
        let result: Auth
        switch type {
        case "inherit": return .inherit
        case "noauth": result = .none
        case "bearer": result = .bearer(token: p("token"))
        case "basic": result = .basic(username: p("username"), password: p("password"))
        case "apikey":
            let location: APIKeyLocation = Postman.text(params["in"]) == "query" ? .query : .header
            let key = p("key")
            result = .apiKey(name: key.isEmpty ? "X-API-Key" : key, value: p("value"), location: location)
            if key.isEmpty { note(.changed, path, ptr, "auth", "the API key had no name; 'X-API-Key' was used") }
        case "oauth2":
            result = .oauth2(oauth2(params, ptr, path))
        default:
            note(.dropped, path, ptr, "auth", "Postman auth type '\(type)' is not supported; the request sends no auth")
            return .none
        }
        note(.mapped, path, ptr, "auth \(result.typeName)")
        return result
    }

    /// v2.1: `[{key, value}]`; v2.0: `{key: value}`.
    func authParams(_ o: JSONObject, _ type: String) -> [String: JSONNode] {
        var out: [String: JSONNode] = [:]
        if let list = o[type]?.arrayValue {
            for kv in list { if let k = kv["key"]?.stringValue, out[k] == nil { out[k] = kv["value"] ?? .null } }
        } else if let obj = o[type]?.objectValue {
            for (k, v) in obj.members { out[k] = v }
        }
        return out
    }

    mutating func oauth2(_ params: [String: JSONNode], _ ptr: String, _ path: String) -> OAuth2Settings {
        func p(_ key: String) -> String? {
            let s = text(Postman.text(params[key]), path, ptr, "auth")
            return s.isEmpty ? nil : s
        }
        let postmanGrant = p("grant_type") ?? "authorization_code"
        let grant: String
        switch postmanGrant {
        case "client_credentials": grant = "client_credentials"
        case "password_credentials": grant = "password"
        case "authorization_code_with_pkce", "authorization_code": grant = "authorization_code"
        default: grant = postmanGrant
        }
        let placement: TokenPlacement
        if p("addTokenTo") == "queryParams" {
            placement = TokenPlacement(location: .query, name: "access_token", value: "{{accessToken}}")
        } else {
            let prefix = params["headerPrefix"].map { Postman.text($0) } ?? "Bearer"
            placement = TokenPlacement(location: .header, name: "Authorization",
                                       value: prefix.isEmpty ? "{{accessToken}}" : prefix + " {{accessToken}}")
        }
        let settings = OAuth2Settings(grantType: grant, tokenURL: p("accessTokenUrl"), clientID: p("clientId"),
                                      clientSecret: p("clientSecret"), scope: p("scope"), audience: p("audience"),
                                      clientAuthentication: p("client_authentication") == "body" ? .body : .basic,
                                      refreshToken: nil, apply: placement)
        if grant != "client_credentials" {
            let lost = ["authUrl", "redirect_uri", "state", "code_verifier", "challengeAlgorithm", "username", "password"]
                .filter { p($0) != nil }
            note(.changed, path, ptr, "auth",
                 "the OAuth 2 '\(postmanGrant)' grant was kept, but only client credentials can be sent today"
                    + (lost.isEmpty ? "" : "; not kept: " + lost.joined(separator: ", ")))
        }
        if p("accessToken") != nil {
            note(.dropped, path, ptr, "auth access token", "Postman's current token is not imported; Specly fetches its own")
        }
        return settings
    }

    // MARK: Text

    /// Postman dynamic variables Specly knows under another name.
    static let dynamicRenames = ["$guid": "$uuid", "$randomUUID": "$uuid"]

    /// Rewrites `{{$guid}}`-style dynamic variables and reports the ones Specly lacks.
    mutating func text(_ s: String, _ path: String, _ ptr: String, _ what: String) -> String {
        guard s.contains("{{$") else { return s }
        var out = ""
        var rest = Substring(s)
        var unknown: [String] = []
        var renamed: [String] = []
        while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
            out += rest[..<open.lowerBound]
            let name = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            if let to = Self.dynamicRenames[name] {
                out += "{{\(to)}}"
                if !renamed.contains(name) { renamed.append(name) }
            } else {
                if name.hasPrefix("$"), !DynamicValues.supportedNames.contains(name), !unknown.contains(name) { unknown.append(name) }
                out += rest[open.lowerBound..<close.upperBound]
            }
            rest = rest[close.upperBound...]
        }
        out += rest
        for name in renamed {
            note(.changed, path, ptr, what, "Postman's {{\(name)}} became {{\(Self.dynamicRenames[name] ?? name)}}")
        }
        for name in unknown {
            note(.changed, path, ptr, what, "Specly has no dynamic value {{\(name)}}; it is kept as text and fails when sent until replaced")
        }
        return out
    }
}
