import SpeclyCore

/// Finds values that look like credentials, for ``SecretMover`` to take out of an import and for the cURL report to
/// name. A value made only of `{{templates}}` is never a candidate (it already points elsewhere).
enum SecretHeuristics {
    /// Name parts that suggest a credential (compared lower-cased, with `-` and `_` removed).
    static let words = ["token", "secret", "password", "passwd", "apikey", "accesskey", "privatekey", "clientsecret",
                        "credential", "auth", "session", "cookie"]
    /// Header names whose value is a credential.
    static let headers: Set<String> = ["authorization", "proxy-authorization", "cookie", "x-api-key", "api-key", "apikey",
                                       "x-auth-token", "x-access-token"]

    /// Endings that say the value is about a credential, or is another kind of key.
    static let plainEndings = ["url", "uri", "endpoint", "host", "path", "type", "name", "expires", "expiry", "expiresin",
                               "expiresat", "ttl", "timeout", "prefix", "scheme", "method", "realm", "enabled", "author",
                               "authors", "authority", "idempotencykey", "sortkey", "partitionkey", "primarykey",
                               "foreignkey", "cachekey", "publickey", "websocketkey"]

    /// - Parameter anyKey: count every name ending in `key` (`subscription-key`), not only the ones in ``words``.
    static func looksSecret(name: String, anyKey: Bool = true) -> Bool {
        let n = name.lowercased().filter { $0 != "-" && $0 != "_" && $0 != "." }
        if plainEndings.contains(where: n.hasSuffix) { return false }
        return words.contains { n.contains($0) } || (anyKey && n.hasSuffix("key"))
    }

    /// A field or variable named like a credential, whose value could be one (not a URL, a flag or only templates).
    static func isSecretField(name: String, value: String, anyKey: Bool = true) -> Bool {
        if headers.contains(name.lowercased()) { return !isOnlyTemplates(value) }
        guard looksSecret(name: name, anyKey: anyKey) else { return false }
        return !value.contains("://") && !["true", "false", "null"].contains(value.lowercased()) && !isOnlyTemplates(value)
    }

    /// `value` with each literal part (outside `{{references}}`, spaces around it kept) replaced. Parts with no letter
    /// or digit, such as a `:` between two references, stay.
    static func mapLiterals(_ value: String, _ replace: (String) -> String) -> String {
        var out = ""
        func literal(_ text: Substring) {
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { out += text; return }
            let lead = text.prefix { $0.isWhitespace }
            let trail = String(text.reversed().prefix { $0.isWhitespace }.reversed())
            out += String(lead) + replace(String(text.dropFirst(lead.count).dropLast(trail.count))) + trail
        }
        var start = value.startIndex
        for m in value.matches(of: /\{\{\s*[^\s{}]+\s*\}\}/) {
            literal(value[start..<m.range.lowerBound])
            out += value[m.range]
            start = m.range.upperBound
        }
        literal(value[start...])
        return out
    }

    /// A header value with its credentials replaced: the scheme word stays, and each cookie is its own credential.
    /// `replace` gets a name for the credential and its text.
    static func mapHeader(_ name: String, _ value: String, _ replace: (String, String) -> String) -> String {
        if name.lowercased() == "cookie" {
            return value.split(separator: ";", omittingEmptySubsequences: false).map { pair in
                guard let eq = pair.firstIndex(of: "=") else { return String(pair) }
                let cookie = pair[..<eq].trimmingCharacters(in: .whitespaces)
                return String(pair[...eq]) + replace("cookie \(cookie)", String(pair[pair.index(after: eq)...]))
            }.joined(separator: ";")
        }
        let rest = literalPart(value)
        return String(value.dropLast(rest.count)) + replace(name, rest)
    }

    /// A URL with a password (`user:password@host`) and credential query values replaced. The text is as it is in the
    /// URL, still percent-encoded, which is how a reference in a URL is filled in.
    /// - Parameter all: visit every query value, whatever its name.
    static func mapURL(_ url: String, all: Bool = false, _ replace: (String, String) -> String) -> String {
        var url = url
        if let scheme = url.range(of: "://") {
            let end = url[scheme.upperBound...].firstIndex { "/?#".contains($0) } ?? url.endIndex
            if let at = url[scheme.upperBound..<end].lastIndex(of: "@"),
               let colon = url[scheme.upperBound..<at].firstIndex(of: ":") {
                let range = url.index(after: colon)..<at
                url.replaceSubrange(range, with: replace("url password", String(url[range])))
            }
        }
        guard let mark = url.firstIndex(of: "?") else { return url }
        let end = url[mark...].firstIndex(of: "#") ?? url.endIndex
        let query = url[url.index(after: mark)..<end].split(separator: "&", omittingEmptySubsequences: false).map { pair in
            guard let eq = pair.firstIndex(of: "=") else { return String(pair) }
            let name = String(pair[..<eq]), value = String(pair[pair.index(after: eq)...])
            let plain = name.removingPercentEncoding ?? name
            return all || isSecretField(name: plain, value: value) ? "\(name)=\(replace(plain, value))" : String(pair)
        }.joined(separator: "&")
        return String(url[...mark]) + query + String(url[end...])
    }

    /// JSON text with the string values of credential fields replaced. The text is as it is in the JSON, still escaped,
    /// so the rest of the body stays as written and templates outside strings do no harm.
    /// - Parameter all: visit every string value, whatever its key.
    static func mapJSON(_ text: String, all: Bool = false, _ replace: (String, String) -> String) -> String {
        text.replacing(/"((?:[^"\\]|\\.)*)"(\s*:\s*)"((?:[^"\\]|\\.)*)"/) { m in
            let key = String(m.1), value = String(m.3)
            guard all || isSecretField(name: key, value: value, anyKey: false) else { return String(m.0) }
            return "\"\(key)\"\(m.2)\"\(replace(key, value))\""
        }
    }

    /// True when the value is empty or only templates and spaces.
    static func isOnlyTemplates(_ value: String) -> Bool {
        var rest = Substring(value)
        while let open = rest.range(of: "{{") {
            if !rest[..<open.lowerBound].allSatisfy({ $0 == " " }) { return false }
            guard let close = rest[open.upperBound...].range(of: "}}") else { return false }
            rest = rest[close.upperBound...]
        }
        return rest.allSatisfy { $0 == " " }
    }

    /// Literal credential values in a request's auth and headers.
    static func candidates(in request: Request, path: String, location: String) -> [ImportReport.SecretCandidate] {
        var out = authCandidates(request.auth, path: path, location: location)
        for h in request.headers where headers.contains(h.name.lowercased()) && !isOnlyTemplates(literalPart(h.value)) {
            out.append(.init(path: path, location: location, what: "header \(h.name)"))
        }
        return out
    }

    static func authCandidates(_ auth: Auth, path: String, location: String) -> [ImportReport.SecretCandidate] {
        func check(_ value: String?, _ what: String) -> [ImportReport.SecretCandidate] {
            guard let value, !isOnlyTemplates(value) else { return [] }
            return [.init(path: path, location: location, what: what)]
        }
        switch auth {
        case .bearer(let t): return check(t, "auth token")
        case .basic(_, let p): return check(p, "auth password")
        case .apiKey(_, let v, _): return check(v, "auth API key")
        case .oauth2(let o): return check(o.clientSecret, "auth client secret") + check(o.refreshToken, "auth refresh token")
        case .awsSigV4(let s): return check(s.secretAccessKey, "auth AWS secret access key") + check(s.sessionToken, "auth AWS session token")
        default: return []
        }
    }

    /// `Bearer abc` -> `abc`, `Basic xyz` -> `xyz`: the part after a scheme word.
    static func literalPart(_ value: String) -> String {
        let parts = value.split(separator: " ", maxSplits: 1)
        if parts.count == 2, ["bearer", "basic", "token", "digest"].contains(parts[0].lowercased()) { return String(parts[1]) }
        return value
    }
}
