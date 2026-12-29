import Crypto
import Foundation
import SpeclyCore

// Checks whether a spec changed at its source (the sync pill). Rules are pinned by fixtures/openapi/refetch/.

/// Where a spec was opened from.
public enum SpecSource: Sendable, Codable, Equatable {
    /// An HTTP(S) URL, fetched with GET through a ``SpecFetcher``.
    case url(URL)
    /// A local file.
    case file(URL)

    /// What a collection's `openapi.source` points at: an HTTP(S) URL, or a file that is absolute, under `~`, a
    /// `file://` URL or relative to the collection's folder. Nil when it is blank or has another scheme.
    public init?(linked raw: String, relativeTo root: URL) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.contains("://") {
            guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return nil }
            switch scheme {
            case "http", "https": self = .url(url)
            case "file": self = .file(url)
            default: return nil
            }
            return
        }
        let path = (text as NSString).expandingTildeInPath
        self = .file((path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)).standardizedFileURL)
    }

    /// The URL or file it is read from.
    public var location: URL {
        switch self {
        case .url(let url), .file(let url): url
        }
    }
}

/// A spec as just read from its source.
public struct SpecCopy: Sendable {
    public let parsed: ParsedSpec
    public let validators: SpecValidators
    public let checkedAt: Date
}

/// What is remembered about the last copy of a spec, to ask the source whether it changed.
public struct SpecValidators: Sendable, Codable, Equatable {
    /// The last response's `ETag`, sent back as `If-None-Match`.
    public var etag: String?
    /// The last response's `Last-Modified`, sent back as `If-Modified-Since`.
    public var lastModified: String?
    /// SHA-256 of the last copy's bytes, lower-case hex. Used when the source has no validators, or ignores them.
    public var contentHash: String

    public init(etag: String? = nil, lastModified: String? = nil, contentHash: String) {
        self.etag = etag
        self.lastModified = lastModified
        self.contentHash = contentHash
    }

    /// The validators of a copy just fetched (for example on the first open).
    public static func from(headers: [HTTPHeader], body: Data) -> SpecValidators {
        SpecValidators(
            etag: headers.first(named: "ETag")?.nilIfBlank,
            lastModified: headers.first(named: "Last-Modified")?.nilIfBlank,
            contentHash: hash(body))
    }

    /// SHA-256 of the bytes, lower-case hex.
    public static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The outcome of a refetch.
public enum SpecRefetchResult: Sendable, Equatable {
    /// The source has the same copy (`304 Not Modified`, or the same bytes). `validators` may carry a newer `ETag`.
    case unchanged(checkedAt: Date, validators: SpecValidators)
    /// The source has a different copy. When `diff` is empty only text the diff ignores changed (descriptions,
    /// examples, servers): the app stores the new copy and `validators` quietly and shows "In sync".
    case changed(ParsedSpec, SpecDiff, checkedAt: Date, validators: SpecValidators)
    /// The check could not be made. The previous copy is still the one in use.
    case failed(SpecRefetchFailure)
}

/// Why a refetch failed, with a short reason the app can show.
public struct SpecRefetchFailure: Error, Sendable, Equatable {
    public enum Kind: String, Sendable, Codable, Equatable {
        /// The fetcher threw: refused, DNS, timeout, TLS.
        case network
        /// A status other than 200 or 304, or too many redirects.
        case httpStatus
        /// A redirect from https to plain http (or another scheme), refused.
        case insecureRedirect
        /// `304` although no validator was sent, so there is no copy to compare.
        case notModifiedWithoutCopy
        /// A file source could not be read.
        case fileUnreadable
        /// The new copy is not a spec Specly can read.
        case parse
        /// The task was cancelled.
        case cancelled
    }

    public var kind: Kind
    /// One short sentence, for example `Server answered 503` or `Not a spec: The document is not an object`.
    public var reason: String
    public var checkedAt: Date
    /// What was read: the URL that answered (after redirects) or the file.
    public var url: URL?
    /// The HTTP status, when the server answered.
    public var status: Int?
    /// The underlying error as text, when there is one (`connect: Connection refused`).
    public var detail: String?

    public init(kind: Kind, reason: String, checkedAt: Date, url: URL? = nil, status: Int? = nil, detail: String? = nil) {
        self.kind = kind
        self.reason = reason
        self.checkedAt = checkedAt
        self.url = url
        self.status = status
        self.detail = detail
    }
}

/// Fetches a spec again and compares it with the copy in use. Only GET requests are made.
public struct SpecRefetcher: Sendable {
    /// Redirects followed before giving up.
    public static let maxRedirects = 5
    /// Sent when the caller gives no `Accept` (the same one discovery uses).
    public static var accept: String { SpecDiscovery.accept }

    private let fetcher: SpecFetcher
    private let now: @Sendable () -> Date

    public init(fetcher: SpecFetcher, now: @escaping @Sendable () -> Date = { Date() }) {
        self.fetcher = fetcher
        self.now = now
    }

    /// Reads a spec there is no earlier copy of (a collection was just opened).
    public func firstCopy(of source: SpecSource, headers: [HTTPHeader] = []) async -> Result<SpecCopy, SpecRefetchFailure> {
        let nothing = ParsedSpec(
            spec: APISpec(format: .openapi31, declaredVersion: "3.1.0", title: "", version: ""),
            document: SpecDocument(format: .openapi31, root: .object(JSONObject())))
        switch await refetch(source, previous: nothing, validators: nil, headers: headers) {
        case let .changed(parsed, _, checkedAt, validators):
            return .success(SpecCopy(parsed: parsed, validators: validators, checkedAt: checkedAt))
        case let .unchanged(checkedAt, validators):
            return .success(SpecCopy(parsed: nothing, validators: validators, checkedAt: checkedAt))
        case let .failed(failure):
            return .failure(failure)
        }
    }

    /// Checks `source` for a newer copy of `previous`.
    ///
    /// - Parameters:
    ///   - headers: the request headers the first open used (an API key, `Authorization`, a custom `Accept`). They are
    ///     sent to the source's origin only: a redirect to another origin gets just `Accept` and the conditional
    ///     headers. `If-None-Match` / `If-Modified-Since` are added from `validators`. Ignored for files. A redirect
    ///     from https to http is refused.
    ///   - validators: what the last copy had; nil compares by parsing and diffing only.
    public func refetch(
        _ source: SpecSource, previous: ParsedSpec, validators: SpecValidators?, headers: [HTTPHeader] = []
    ) async -> SpecRefetchResult {
        switch source {
        case .file(let url):
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                return .failed(failure(.fileUnreadable, "Could not read \(url.lastPathComponent)", url: url, detail: error.localizedDescription))
            }
            return compare(data, headers: [], previous: previous, validators: validators, url: url)
        case .url(let url):
            return await fetch(url, previous: previous, validators: validators, headers: headers)
        }
    }

    private func fetch(_ start: URL, previous: ParsedSpec, validators: SpecValidators?, headers: [HTTPHeader]) async -> SpecRefetchResult {
        // Same origin: the caller's headers, then ours. Another origin: only Accept and ours, since any caller header
        // may be a credential (the transport's redirect rule, NIOHTTPTransport.redirected).
        let own = headers.filter { !["if-none-match", "if-modified-since"].contains($0.name.lowercased()) }
        var ours: [HTTPHeader] = []
        if let etag = validators?.etag { ours.append(HTTPHeader("If-None-Match", etag)) }
        if let date = validators?.lastModified { ours.append(HTTPHeader("If-Modified-Since", date)) }
        let accept = HTTPHeader("Accept", own.first(named: "Accept") ?? Self.accept)
        let sameOriginHeaders = own + (own.contains(named: "Accept") ? [] : [accept]) + ours
        let otherOriginHeaders = [accept] + ours
        let conditional = !ours.isEmpty

        var url = start
        for _ in 0...Self.maxRedirects {
            if Task.isCancelled { return .failed(failure(.cancelled, "Cancelled")) }
            let sent = Self.origin(of: url) == Self.origin(of: start) ? sameOriginHeaders : otherOriginHeaders
            let response: FetchResponse
            do {
                response = try await fetcher.fetch(FetchRequest(url: url, headers: sent))
            } catch is CancellationError {
                return .failed(failure(.cancelled, "Cancelled"))
            } catch {
                return .failed(failure(.network, "Could not reach \(url.host ?? url.absoluteString)", url: url, detail: String(describing: error)))
            }
            switch response.status {
            case 200:
                return compare(response.body, headers: response.headers, previous: previous, validators: validators, url: url, status: 200)
            case 304:
                guard conditional, var kept = validators else {
                    return .failed(failure(.notModifiedWithoutCopy, "Server answered 304 to a plain request", url: url, status: 304))
                }
                // A 304 may carry a newer ETag (RFC 9110, 15.4.5).
                if let etag = response.header("ETag")?.nilIfBlank { kept.etag = etag }
                if let date = response.header("Last-Modified")?.nilIfBlank { kept.lastModified = date }
                return .unchanged(checkedAt: now(), validators: kept)
            case 301, 302, 303, 307, 308:
                guard let location = response.header("Location"), let next = URL(string: location, relativeTo: url)?.absoluteURL else {
                    return .failed(failure(.httpStatus, "Server answered \(response.status) without a Location", url: url, status: response.status))
                }
                if url.scheme?.lowercased() == "https" && next.scheme?.lowercased() != "https" {
                    return .failed(failure(.insecureRedirect, "Refused a redirect from https to \(next.scheme ?? "another scheme")", url: url, status: response.status))
                }
                url = next
            default:
                return .failed(failure(.httpStatus, "Server answered \(response.status)", url: url, status: response.status))
            }
        }
        return .failed(failure(.httpStatus, "Too many redirects", url: url))
    }

    /// Scheme, lower-cased host and port (default ports filled in).
    public static func origin(of url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
        return "\(scheme)://\(url.host?.lowercased() ?? ""):\(port)"
    }

    private func compare(_ data: Data, headers: [HTTPHeader], previous: ParsedSpec, validators: SpecValidators?,
                         url: URL, status: Int? = nil) -> SpecRefetchResult {
        let fresh = SpecValidators.from(headers: headers, body: data)
        if let validators, validators.contentHash == fresh.contentHash {
            var kept = validators
            kept.etag = fresh.etag ?? validators.etag
            kept.lastModified = fresh.lastModified ?? validators.lastModified
            return .unchanged(checkedAt: now(), validators: kept)
        }
        let parsed: ParsedSpec
        do {
            parsed = try SpecParser.parse(data)
        } catch {
            return .failed(failure(.parse, "Not a spec: \(error.message)", url: url, status: status))
        }
        // Without a stored hash, the same document (as read) is unchanged too.
        if validators == nil, parsed == previous { return .unchanged(checkedAt: now(), validators: fresh) }
        return .changed(parsed, SpecDiffer.diff(from: previous, to: parsed), checkedAt: now(), validators: fresh)
    }

    private func failure(_ kind: SpecRefetchFailure.Kind, _ reason: String, url: URL? = nil, status: Int? = nil,
                         detail: String? = nil) -> SpecRefetchFailure {
        SpecRefetchFailure(kind: kind, reason: reason, checkedAt: now(), url: url, status: status, detail: detail)
    }
}

extension String {
    fileprivate var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}
