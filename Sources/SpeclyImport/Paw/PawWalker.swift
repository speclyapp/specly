import Foundation
import SpeclyCore

/// Walks a parsed ``PawDocument`` and builds a ``SpeclyCollection`` alongside its ``ImportReport``.
struct PawWalker {
    let document: PawDocument
    var report = ImportReport(source: .paw)
    /// Paw item UUID to where the item went in the imported collection.
    var ids: [String: ImportSource.Entry] = [:]
    /// `LMEnvironmentVariable` UUID -> variable name.
    let envVariableNames: [String: String]
    /// `LMRequestVariable` UUID -> variable name.
    let requestVariableNames: [String: String]
    /// Guards against cyclic parent/children graphs in malformed files.
    private var visited = Set<Int64>()

    init(document: PawDocument) {
        self.document = document
        var envVars: [String: String] = [:]
        var reqVars: [String: String] = [:]
        for node in document.nodes.values {
            if node.entity == "LMEnvironmentVariable",
               let uuid = node.attrs["uuid"]?.string, !uuid.isEmpty,
               let name = node.attrs["name"]?.string, !name.isEmpty {
                envVars[uuid] = name
            } else if node.entity == "LMRequestVariable",
                      let uuid = node.attrs["uuid"]?.string, !uuid.isEmpty,
                      let name = node.attrs["name"]?.string, !name.isEmpty {
                reqVars[uuid] = name
            }
        }
        self.envVariableNames = envVars
        self.requestVariableNames = reqVars
    }

    mutating func note(_ outcome: ImportReport.Item.Outcome, _ path: String, _ location: String, _ what: String,
                       _ why: String? = nil) {
        report.add(.init(outcome, path: path, location: location, what: what, why: why))
    }

    // MARK: Collection

    mutating func build(options: PawImport.Options) -> ImportResult {
        let givenName = options.collectionName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let docName = document.documentName, !docName.isEmpty {
            name = docName
        } else if let givenName, !givenName.isEmpty {
            name = givenName
        } else {
            name = "Imported Paw document"
        }

        let id = options.collectionID ?? document.documentID?.lowercased() ?? UUID().uuidString.lowercased()
        note(.mapped, "", "/document", "collection")

        var collection = SpeclyCollection(id: id, name: name)
        let roots = document.nodes.values.filter { node in
            (node.entity == "LMRequest" || node.entity == "LMRequestGroup")
                && (node.rels["parent"] ?? []).isEmpty
        }.sorted(by: Self.byOrderThenPK)

        let (items, order) = buildItems(roots, ptr: "/items", parent: "", isRoot: true)
        collection.items = items
        collection.order = order
        collection.environments = buildEnvironments(collectionScope: collection.secretScope)

        let source = ImportSource(kind: .paw, sourceID: document.documentID?.lowercased(), items: ids, base: collection)
        return ImportResult(collection: collection, report: report, secrets: [], source: source)
    }

    // MARK: Groups and requests

    private static func byOrderThenPK(_ a: PawDocument.Node, _ b: PawDocument.Node) -> Bool {
        let oa = a.attrs["order"]?.int ?? 0
        let ob = b.attrs["order"]?.int ?? 0
        if oa != ob { return oa < ob }
        return a.pk < b.pk
    }

    private func orderedNodes(_ pks: [Int64]?) -> [PawDocument.Node] {
        (pks ?? []).compactMap { document.nodes[$0] }.sorted(by: Self.byOrderThenPK)
    }

    private mutating func buildItems(_ list: [PawDocument.Node], ptr: String, parent: String, isRoot: Bool)
        -> ([CollectionItem], [String]) {
        var names = NameTable(reserved: isRoot
            ? [CollectionFiles.environmentsDirectory, CollectionFiles.filesDirectory, "collection.yaml"]
            : [CollectionFiles.folderFileName])
        var out: [CollectionItem] = []
        var order: [String] = []

        for (i, node) in list.enumerated() {
            let loc = "\(ptr)/\(i)"
            guard visited.insert(node.pk).inserted else {
                note(.dropped, parent, loc, "item", "cyclic group reference in Paw document")
                continue
            }
            let isFolder = node.entity == "LMRequestGroup"
            let given = node.attrs["name"]?.string ?? ""
            let fallback = isFolder ? "Folder" : "Request"
            let safe = names.claim(Naming.fileSafe(given, fallback: fallback), suffix: isFolder ? "" : ".yaml")
            let path = parent.isEmpty ? safe : parent + "/" + safe
            if let uuid = node.attrs["uuid"]?.string, !uuid.isEmpty {
                ids[uuid] = ImportSource.Entry(kind: isFolder ? .folder : .request, path: path)
            }
            let renamed: String? = safe == given ? nil
                : given.isEmpty ? "no name in Paw; named '\(safe)'"
                : "'\(given)' became '\(safe)' (names are file names and unique in a folder)"

            if isFolder {
                let folder = buildFolder(node, loc: loc, name: safe, path: path, renamed: renamed)
                out.append(.folder(folder))
                order.append(folder.name)
            } else {
                let request = buildRequest(node, loc: loc, name: safe, path: path, renamed: renamed)
                out.append(.request(request))
                order.append(request.name + ".yaml")
            }
        }
        return (out.sorted { $0.entryName < $1.entryName }, order)
    }

    private mutating func buildFolder(_ node: PawDocument.Node, loc: String, name: String, path: String,
                                      renamed: String?) -> Folder {
        note(.mapped, path, loc, "folder")
        if let renamed { note(.changed, path, loc + "/name", "name", renamed) }
        report.counts.folders += 1

        let notes = node.attrs["notes"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        var folder = Folder(name: name, description: notes)

        let baseURL = render(node.attrs["baseUrl"], path: path, location: loc + "/baseUrl", what: "baseUrl")
        if !baseURL.isEmpty {
            // The group's URL can build on the environment variable `baseUrl`, which the requests use too: a folder
            // variable with that name would hide it and refer to itself.
            let name = baseURL.contains("{{baseUrl}}") ? "groupBaseUrl" : "baseUrl"
            folder.variables.append(Variable(name: name, value: baseURL))
            report.counts.variables += 1
            note(.changed, path, loc + "/baseUrl", "variable \(name)",
                 "Paw group baseUrl was imported as folder variable '\(name)'")
        }

        let children = orderedNodes(node.rels["children"]).filter {
            $0.entity == "LMRequest" || $0.entity == "LMRequestGroup"
        }
        let (items, order) = buildItems(children, ptr: loc + "/children", parent: path, isRoot: false)
        folder.items = items
        folder.order = order
        return folder
    }

    private mutating func buildRequest(_ node: PawDocument.Node, loc: String, name: String, path: String,
                                       renamed: String?) -> Request {
        note(.mapped, path, loc, "request")
        if let renamed { note(.changed, path, loc + "/name", "name", renamed) }
        report.counts.requests += 1

        let methodRaw = render(node.attrs["method"], path: path, location: loc + "/method", what: "method")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let method = methodRaw.isEmpty ? "GET" : methodRaw.uppercased()
        let url = render(node.attrs["url"], path: path, location: loc + "/url", what: "URL")
        let notes = node.attrs["notes"]?.string.flatMap { $0.isEmpty ? nil : $0 }

        var req = Request(name: name, method: method, url: url, description: notes)
        req.query = buildQuery(node.rels["urlParameters"], loc: loc + "/urlParameters", path: path)
        let (headers, auth) = buildHeadersAndAuth(node.rels["headers"], loc: loc + "/headers", path: path)
        req.headers = headers
        req.auth = auth
        req.body = buildBody(node.attrs["body"], headers: headers, loc: loc + "/body", path: path)
        req.variables = buildRequestVariables(node.rels["variables"], loc: loc + "/variables", path: path)

        if let cert = node.attrs["clientCertificate"]?.string, !cert.isEmpty {
            note(.dropped, path, loc + "/clientCertificate", "clientCertificate",
                 "client certificates are Specly settings, not imported from Paw")
        }
        if let test = node.attrs["test"]?.string, !test.isEmpty {
            note(.dropped, path, loc + "/test", "test", "Paw request tests are not imported")
        }

        report.secretCandidates += SecretHeuristics.candidates(in: req, path: path, location: loc)
        return req
    }

    // MARK: Query, headers, auth, request variables

    private mutating func buildQuery(_ pks: [Int64]?, loc: String, path: String) -> [Parameter] {
        var out: [Parameter] = []
        for (i, kv) in orderedNodes(pks).enumerated() {
            let itemLoc = "\(loc)/\(i)"
            let key = render(kv.attrs["name"], path: path, location: itemLoc, what: "query")
            if key.isEmpty {
                note(.dropped, path, itemLoc, "query", "it has no name")
                continue
            }
            let value = render(kv.attrs["value"], path: path, location: itemLoc, what: "query \(key)")
            let enabled = (kv.attrs["enabled"]?.int ?? 1) != 0
            out.append(Parameter(name: key, value: value, enabled: enabled))
        }
        return out
    }

    private mutating func buildHeadersAndAuth(_ pks: [Int64]?, loc: String, path: String) -> ([Parameter], Auth) {
        var headers: [Parameter] = []
        var auth: Auth = .inherit

        for (i, kv) in orderedNodes(pks).enumerated() {
            let itemLoc = "\(loc)/\(i)"
            let key = render(kv.attrs["name"], path: path, location: itemLoc, what: "header")
            if key.isEmpty {
                note(.dropped, path, itemLoc, "header", "it has no name")
                continue
            }
            let enabled = (kv.attrs["enabled"]?.int ?? 1) != 0

            if enabled, auth == .inherit, key.caseInsensitiveCompare("Authorization") == .orderedSame {
                if let extracted = extractAuth(from: kv.attrs["value"], loc: itemLoc, path: path) {
                    auth = extracted
                    continue
                }
            }

            let value = render(kv.attrs["value"], path: path, location: itemLoc, what: "header \(key)")
            headers.append(Parameter(name: key, value: value, enabled: enabled))
        }
        return (headers, auth)
    }

    /// Extracts Paw's Authorization-header auth dynamic values (or `Bearer <token>`) into Specly ``Auth``.
    /// Returns `nil` when the header should stay a regular `Authorization` header.
    private mutating func extractAuth(from rawValue: PawPValue?, loc: String, path: String) -> Auth? {
        if let dv = Self.singleDynamicValue(from: rawValue),
           let id = dv["identifier"]?.stringValue {
            switch id {
            case "com.luckymarmot.BasicAuthDynamicValue":
                let user = renderField(dv["username"], path: path, location: loc, what: "auth")
                let pass = renderField(dv["password"], path: path, location: loc, what: "auth")
                note(.mapped, path, loc, "auth basic")
                return .basic(username: user, password: pass)

            case "com.luckymarmot.BearerAuthDynamicValue",
                 "com.luckymarmot.BearerTokenDynamicValue",
                 "com.paw.BearerAuthDynamicValue":
                let token = renderField(dv["token"] ?? dv["accessToken"], path: path, location: loc, what: "auth")
                note(.mapped, path, loc, "auth bearer")
                return .bearer(token: token)

            case "com.luckymarmot.OAuth2DynamicValue":
                let settings = buildOAuth2(dv, loc: loc, path: path)
                note(.mapped, path, loc, "auth oauth2")
                return .oauth2(settings)

            case "com.luckymarmot.OAuth1DynamicValue",
                 "com.luckymarmot.HawkAuthDynamicValue",
                 "com.luckymarmot.AWSSig4DynamicValue",
                 "com.luckymarmot.DigestAuthDynamicValue",
                 "com.luckymarmot.AmazonS3AuthDynamicValue":
                let short = Self.shortDynamicName(id)
                note(.dropped, path, loc, "auth", "Paw auth '\(short)' is not supported; the request sends no auth")
                return Auth.none

            default:
                return nil
            }
        }

        // Plain `Authorization: Bearer <token>` (how Paw's Bearer auth tab stores tokens in many versions).
        if let text = previewPlainBearer(rawValue, path: path, location: loc) {
            note(.mapped, path, loc, "auth bearer")
            return .bearer(token: text)
        }
        return nil
    }

    private mutating func previewPlainBearer(_ rawValue: PawPValue?, path: String, location: String) -> String? {
        guard let s = rawValue?.string else { return nil }
        // Only inspect if there are no unsupported auth dynamic values; check prefix `"Bearer "` before mutating report.
        if s.hasPrefix("{"), let obj = try? JSONNode.parseJSON(Data(s.utf8)).objectValue,
           let parts = obj["strings"]?.arrayValue, let first = parts.first?.stringValue,
           first.lowercased().hasPrefix("bearer ") {
            let rendered = renderDynamicString(obj, path: path, location: location, what: "auth")
            return String(rendered.dropFirst("bearer ".count))
        }
        if !s.hasPrefix("{"), s.lowercased().hasPrefix("bearer ") {
            return String(s.dropFirst("bearer ".count))
        }
        return nil
    }

    private mutating func buildOAuth2(_ dv: JSONObject, loc: String, path: String) -> OAuth2Settings {
        func opt(_ keys: String...) -> String? {
            for k in keys {
                if let node = dv[k] {
                    let s = renderField(node, path: path, location: loc, what: "auth")
                    if !s.isEmpty { return s }
                }
            }
            return nil
        }

        let grantType: String
        if let grantInt = dv["grantType"]?.intValue {
            switch grantInt {
            case 0: grantType = "authorization_code"
            case 1: grantType = "implicit"
            case 2: grantType = "password"
            case 3: grantType = "client_credentials"
            case 4: grantType = "refresh_token"
            default: grantType = "grant_\(grantInt)"
            }
        } else if let grantStr = opt("grantType", "grant_type") {
            switch grantStr {
            case "authorization_code_with_pkce": grantType = "authorization_code"
            case "password_credentials": grantType = "password"
            default: grantType = grantStr
            }
        } else {
            grantType = "authorization_code"
        }

        let prefix = opt("tokenPrefix", "headerPrefix") ?? "Bearer"
        let placement = TokenPlacement(location: .header, name: "Authorization",
                                       value: prefix.isEmpty ? "{{accessToken}}" : "\(prefix) {{accessToken}}")

        let clientAuth: OAuth2ClientAuthentication
        if dv["sendCredentialsInBody"]?.boolValue == true
            || dv["clientAuthentication"]?.stringValue?.lowercased() == "body" {
            clientAuth = .body
        } else {
            clientAuth = .basic
        }

        let settings = OAuth2Settings(
            grantType: grantType,
            authorizationURL: opt("authorizationUrl", "authorizationURL", "authUrl"),
            tokenURL: opt("accessTokenUrl", "accessTokenURL", "tokenUrl", "tokenURL"),
            clientID: opt("clientId", "clientID", "client_id"),
            clientSecret: opt("clientSecret", "client_secret"),
            scope: opt("scope"),
            audience: opt("audience"),
            clientAuthentication: clientAuth,
            refreshToken: opt("refreshToken", "refresh_token"),
            redirectURI: opt("redirectUrl", "redirectUri", "redirectURL", "redirect_uri"),
            apply: placement
        )

        if settings.grant == nil {
            note(.changed, path, loc, "auth",
                 "the OAuth 2 '\(grantType)' grant was kept, but Specly sends only client_credentials, authorization_code and refresh_token")
        }
        if opt("accessToken", "access_token") != nil {
            note(.dropped, path, loc, "auth access token",
                 "Paw's cached access token is not imported; Specly fetches its own")
        }
        return settings
    }

    private mutating func buildRequestVariables(_ pks: [Int64]?, loc: String, path: String) -> [Variable] {
        var out: [Variable] = []
        var seen = Set<String>()
        for (i, node) in orderedNodes(pks).enumerated() {
            let itemLoc = "\(loc)/\(i)"
            guard let name = node.attrs["name"]?.string, !name.isEmpty else {
                note(.dropped, path, itemLoc, "variable", "it has no name")
                continue
            }
            let what = "variable \(name)"
            if name.hasPrefix(SecretKey.reservedPrefix) {
                note(.dropped, path, itemLoc, what, "names starting with '@' are reserved")
                continue
            }
            guard seen.insert(name).inserted else {
                note(.dropped, path, itemLoc, what, "a variable with this name comes earlier")
                continue
            }
            let value = render(node.attrs["value"], path: path, location: itemLoc, what: what)
            out.append(Variable(name: name, value: value))
            report.counts.variables += 1
            note(.mapped, path, itemLoc, what)
            if SecretHeuristics.looksSecret(name: name), !SecretHeuristics.isOnlyTemplates(value) {
                report.secretCandidates.append(.init(path: path, location: itemLoc, what: what))
            }
        }
        return out
    }

    // MARK: Body

    private mutating func buildBody(_ rawValue: PawPValue?, headers: [Parameter], loc: String, path: String) -> Body {
        guard let rawValue, case .string(let rawString) = rawValue, !rawString.isEmpty else { return .none }

        if let dv = Self.singleDynamicValue(from: rawValue),
           let id = dv["identifier"]?.stringValue {
            switch id {
            case "com.luckymarmot.JSONDynamicValue":
                let jsonText = renderJSONDynamicValue(dv, path: path, location: loc)
                return .json(jsonText)

            case "com.luckymarmot.BodyFormKeyValueDynamicValue":
                var fields: [Parameter] = []
                for (i, entry) in Self.keyValueEntries(from: dv["keyValues"]).enumerated() {
                    let k = renderField(entry.key, path: path, location: "\(loc)/keyValues/\(i)", what: "body field")
                    let v = renderField(entry.value, path: path, location: "\(loc)/keyValues/\(i)", what: "body field \(k)")
                    fields.append(Parameter(name: k, value: v, enabled: entry.enabled))
                }
                return .formURLEncoded(fields)

            case "com.luckymarmot.BodyMultipartFormDataDynamicValue":
                var parts: [MultipartPart] = []
                for (i, entry) in Self.keyValueEntries(from: dv["keyValues"]).enumerated() {
                    let pLoc = "\(loc)/keyValues/\(i)"
                    let k = renderField(entry.key, path: path, location: pLoc, what: "body part")
                    if let fileDV = Self.singleDynamicValue(from: entry.value),
                       fileDV["identifier"]?.stringValue == "com.luckymarmot.FileContentDynamicValue" {
                        let filePath = renderField(fileDV["filePath"] ?? fileDV["path"], path: path, location: pLoc,
                                                   what: "body part \(k)")
                        let filename = fileDV["filename"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                        let ct = fileDV["contentType"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                        parts.append(MultipartPart(name: k, content: .file(path: filePath, filename: filename),
                                                   contentType: ct, enabled: entry.enabled))
                        if filePath.isEmpty {
                            note(.changed, path, pLoc, "body part \(k)",
                                 "Paw stores a macOS file bookmark without a plain path; imported as an empty file slot")
                        } else {
                            note(.changed, path, pLoc, "body part \(k)",
                                 "the file path comes from the machine that exported it; check it exists, or copy the file into files/")
                        }
                    } else {
                        let v = renderField(entry.value, path: path, location: pLoc, what: "body part \(k)")
                        parts.append(MultipartPart(name: k, content: .text(v), contentType: nil, enabled: entry.enabled))
                    }
                }
                return .multipart(parts)

            case "com.luckymarmot.FileContentDynamicValue":
                let filePath = renderField(dv["filePath"] ?? dv["path"], path: path, location: loc, what: "body")
                let ct = dv["contentType"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                    ?? Self.contentTypeHeader(in: headers)
                if filePath.isEmpty {
                    note(.changed, path, loc, "body",
                         "Paw stores a macOS file bookmark without a plain path; imported as an empty file slot")
                } else {
                    note(.changed, path, loc, "body",
                         "the file path comes from the machine that exported it; check it exists, or copy the file into files/")
                }
                return .file(path: filePath, contentType: ct)

            case "com.luckymarmot.GraphQLDynamicValue":
                let query = renderField(dv["query"], path: path, location: loc + "/query", what: "body")
                var vars = renderField(dv["variables"], path: path, location: loc + "/variables", what: "body")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if vars.isEmpty { vars = "{}" }
                note(.changed, path, loc, "body", "the GraphQL body became a JSON body with 'query' and 'variables'")
                return .json("{\n  \"query\": " + JSONNode.string(query).jsonText() + ",\n  \"variables\": " + vars + "\n}")

            default:
                break
            }
        }

        let text = render(rawValue, path: path, location: loc, what: "body")
        if text.isEmpty { return .none }

        let ct = Self.contentTypeHeader(in: headers)
        if let media = ct.map({ $0.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces).lowercased() ?? "" }),
           media == "application/json" || media.hasSuffix("+json") {
            return .json(text)
        }
        return .raw(content: text, contentType: ct)
    }

    private mutating func renderJSONDynamicValue(_ dv: JSONObject, path: String, location: String) -> String {
        guard let jsonNode = dv["json"] else { return "" }
        switch jsonNode {
        case .string(let s):
            if s.hasPrefix("{"), let inner = try? JSONNode.parseJSON(Data(s.utf8)).objectValue,
               inner["strings"]?.arrayValue != nil {
                return renderDynamicString(inner, path: path, location: location, what: "body")
            }
            return s
        case .null:
            return ""
        default:
            return jsonNode.jsonText()
        }
    }

    private static func contentTypeHeader(in headers: [Parameter]) -> String? {
        headers.last { $0.enabled && $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
    }

    private struct KVEntry {
        var key: JSONNode?
        var value: JSONNode?
        var enabled: Bool
    }

    /// Supports both Paw's object form (`{"key": ..., "value": ..., "enabled": true}`) and 3-element array form
    /// (`[key, value, enabled]`).
    private static func keyValueEntries(from node: JSONNode?) -> [KVEntry] {
        guard let list = node?.arrayValue else { return [] }
        return list.compactMap { item -> KVEntry? in
            if let o = item.objectValue {
                let enabled = o["enabled"]?.boolValue ?? ((o["enabled"]?.intValue ?? 1) != 0)
                return KVEntry(key: o["key"], value: o["value"], enabled: enabled)
            }
            if let arr = item.arrayValue, !arr.isEmpty {
                let key = arr[0]
                let value = arr.count > 1 ? arr[1] : nil
                let enabled: Bool
                if arr.count > 2 {
                    enabled = arr[2].boolValue ?? ((arr[2].intValue ?? 1) != 0)
                } else {
                    enabled = true
                }
                return KVEntry(key: key, value: value, enabled: enabled)
            }
            return nil
        }
    }

    // MARK: Environments

    private mutating func buildEnvironments(collectionScope: String) -> [Environment] {
        struct RawEnv {
            let node: PawDocument.Node
            let domainName: String
            let domainOrder: Int64
            let envName: String
            let envOrder: Int64
        }

        let rawEnvs: [RawEnv] = document.nodes.values
            .filter { $0.entity == "LMEnvironment" }
            .map { env in
                let domainNode = env.rels["domain"]?.first.flatMap { document.nodes[$0] }
                let domainName = domainNode?.attrs["name"]?.string ?? ""
                let domainOrder = domainNode?.attrs["order"]?.int ?? 0
                let envName = env.attrs["name"]?.string ?? ""
                let envOrder = env.attrs["order"]?.int ?? 0
                return RawEnv(node: env, domainName: domainName, domainOrder: domainOrder,
                              envName: envName, envOrder: envOrder)
            }
            .sorted { a, b in
                if a.domainOrder != b.domainOrder { return a.domainOrder < b.domainOrder }
                if a.domainName != b.domainName { return a.domainName < b.domainName }
                if a.envOrder != b.envOrder { return a.envOrder < b.envOrder }
                if a.envName != b.envName { return a.envName < b.envName }
                return a.node.pk < b.node.pk
            }

        let distinctDomains = Set(rawEnvs.map(\.domainName).filter { !$0.isEmpty })
        let includeDomainPrefix = distinctDomains.count > 1

        var envNames = NameTable()
        var out: [Environment] = []

        for (index, raw) in rawEnvs.enumerated() {
            let envLoc = "/environments/\(index)"
            let given: String
            if includeDomainPrefix, !raw.domainName.isEmpty {
                let base = raw.envName.isEmpty ? "Environment" : raw.envName
                given = "\(raw.domainName) - \(base)"
            } else {
                given = raw.envName
            }
            let safe = envNames.claim(Naming.fileSafe(given, fallback: "Environment"))
            let path = "environment \(safe)"
            note(.mapped, path, envLoc, "environment")
            if safe != given {
                let why = given.isEmpty
                    ? "no name in Paw; named '\(safe)'"
                    : "'\(given)' became '\(safe)' (environment names are file names)"
                note(.changed, path, envLoc + "/name", "name", why)
            }

            var vars: [EnvironmentVariable] = []
            var seen = Set<String>()
            let valueNodes = orderedNodes(raw.node.rels["variablesValues"])

            for (vi, vv) in valueNodes.enumerated() {
                let varLoc = "\(envLoc)/variables/\(vi)"
                let varNode = vv.rels["variable"]?.first.flatMap { document.nodes[$0] }
                guard let key = varNode?.attrs["name"]?.string, !key.isEmpty else {
                    note(.dropped, path, varLoc, "variable", "it has no name")
                    continue
                }
                let what = "variable \(key)"
                if key.hasPrefix(SecretKey.reservedPrefix) {
                    note(.dropped, path, varLoc, what, "names starting with '@' are reserved")
                    continue
                }
                guard seen.insert(key).inserted else {
                    note(.dropped, path, varLoc, what, "a variable with this name comes earlier")
                    continue
                }

                if let dv = Self.singleDynamicValue(from: vv.attrs["value"]),
                   let id = dv["identifier"]?.stringValue,
                   id.contains("Keychain") {
                    vars.append(EnvironmentVariable(name: key, value: nil, secret: true))
                    report.secretKeys.append(SecretKey(collection: collectionScope, environment: safe, name: key))
                    report.counts.variables += 1
                    note(.changed, path, varLoc, what,
                         "Paw Keychain variable has no value in the .paw file; set the secret before sending")
                    continue
                }

                let value = render(vv.attrs["value"], path: path, location: varLoc, what: what)
                vars.append(EnvironmentVariable(name: key, value: value))
                report.counts.variables += 1
                note(.mapped, path, varLoc, what)
                if SecretHeuristics.looksSecret(name: key), !SecretHeuristics.isOnlyTemplates(value) {
                    report.secretCandidates.append(.init(path: path, location: varLoc, what: what))
                }
            }

            report.counts.environments += 1
            out.append(Environment(name: safe, variables: vars))
        }

        return out.sorted { $0.name < $1.name }
    }

    // MARK: Dynamic strings

    mutating func render(_ value: PawPValue?, path: String, location: String, what: String) -> String {
        guard let s = value?.string else { return "" }
        guard s.hasPrefix("{"), let obj = try? JSONNode.parseJSON(Data(s.utf8)).objectValue,
              obj["strings"]?.arrayValue != nil else { return s }
        return renderDynamicString(obj, path: path, location: location, what: what)
    }

    private mutating func renderField(_ node: JSONNode?, path: String, location: String, what: String) -> String {
        guard let node else { return "" }
        switch node {
        case .string(let s):
            if s.hasPrefix("{"), let obj = try? JSONNode.parseJSON(Data(s.utf8)).objectValue,
               obj["strings"]?.arrayValue != nil {
                return renderDynamicString(obj, path: path, location: location, what: what)
            }
            return s
        case .object(let obj):
            if obj["strings"]?.arrayValue != nil {
                return renderDynamicString(obj, path: path, location: location, what: what)
            }
            if obj["identifier"]?.stringValue != nil {
                return renderDynamicValue(obj, path: path, location: location, what: what)
            }
            return node.jsonText()
        case .bool(let b):
            return b ? "true" : "false"
        case .null:
            return ""
        default:
            return node.jsonText()
        }
    }

    private mutating func renderDynamicString(_ obj: JSONObject, path: String, location: String, what: String) -> String {
        guard let parts = obj["strings"]?.arrayValue else { return "" }
        var out = ""
        for part in parts {
            switch part {
            case .string(let lit):
                out += lit
            case .object(let dv):
                out += renderDynamicValue(dv, path: path, location: location, what: what)
            default:
                break
            }
        }
        return out
    }

    private mutating func renderDynamicValue(_ dv: JSONObject, path: String, location: String, what: String) -> String {
        let id = dv["identifier"]?.stringValue ?? "unknown"
        switch id {
        case "com.luckymarmot.EnvironmentVariableDynamicValue":
            let uuid = dv["environmentVariable"]?.stringValue ?? ""
            if let name = envVariableNames[uuid] {
                return "{{\(name)}}"
            }
            note(.changed, path, location, what,
                 "Paw environment variable '\(uuid)' was not found; kept as '{{\(uuid)}}'")
            return "{{\(uuid)}}"

        case "com.luckymarmot.RequestVariableDynamicValue":
            let uuid = dv["variableUUID"]?.stringValue ?? dv["requestVariable"]?.stringValue ?? ""
            if let name = requestVariableNames[uuid] {
                return "{{\(name)}}"
            }
            note(.changed, path, location, what,
                 "Paw request variable '\(uuid)' was not found; kept as '{{\(uuid)}}'")
            return "{{\(uuid)}}"

        case "com.luckymarmot.TimestampDynamicValue":
            let isISO = dv["format"]?.intValue == 1
                || dv["format"]?.stringValue?.lowercased().contains("iso") == true
            return isISO ? "{{$isoTimestamp}}" : "{{$timestamp}}"

        case "com.luckymarmot.UUIDDynamicValue":
            return "{{$uuid}}"

        case "com.luckymarmot.JSONDynamicValue":
            return renderJSONDynamicValue(dv, path: path, location: location)

        default:
            let short = Self.shortDynamicName(id)
            let placeholder = "{{dyn:\(short)}}"
            note(.changed, path, location, what,
                 "Paw dynamic value '\(id)' is not supported; kept as '\(placeholder)' until replaced")
            return placeholder
        }
    }

    private static func singleDynamicValue(from value: PawPValue?) -> JSONObject? {
        guard let s = value?.string, s.hasPrefix("{"),
              let obj = try? JSONNode.parseJSON(Data(s.utf8)).objectValue else { return nil }
        return singleDynamicValue(from: .object(obj))
    }

    private static func singleDynamicValue(from node: JSONNode?) -> JSONObject? {
        guard let node else { return nil }
        let obj: JSONObject
        switch node {
        case .object(let o):
            if o["identifier"]?.stringValue != nil { return o }
            obj = o
        case .string(let s) where s.hasPrefix("{"):
            guard let parsed = try? JSONNode.parseJSON(Data(s.utf8)).objectValue else { return nil }
            if parsed["identifier"]?.stringValue != nil { return parsed }
            obj = parsed
        default:
            return nil
        }
        guard let parts = obj["strings"]?.arrayValue else { return nil }
        let nonEmpty = parts.filter { part in
            if case .string(let s) = part { return !s.isEmpty }
            return true
        }
        guard nonEmpty.count == 1, case .object(let dv) = nonEmpty[0], dv["identifier"]?.stringValue != nil else {
            return nil
        }
        return dv
    }

    private static func shortDynamicName(_ id: String) -> String {
        let last = id.split(separator: ".").last.map(String.init) ?? id
        return last.isEmpty ? "Unknown" : last
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
