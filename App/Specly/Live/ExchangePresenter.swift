import Foundation
import SpeclyCore
import SpeclyOpenAPI
import SpeclyRunner

/// Turns a real exchange into what the response pane shows: pretty body with findings mapped
/// to lines, strip issues, timeline phases, the request head as sent.
///
/// Pure and `Sendable`: runs off the main actor (validation and pretty-printing a large body).
enum ExchangePresenter {
    /// Strip shows at most this many rows; the rest is "and N more".
    static let stripLimit = 6

    static func present(
        record: ResponseRecord,
        operationID: String?,
        api: LiveAPI,
        customSchema: String? = nil
    ) -> (ResponseDisplay, JSONDocument) {
        // A disk collection's requests carry no operation id: match what was sent, as the Collection Runner does.
        let operation = operationID.flatMap { api.operations[$0] }
            ?? (api.hasSpec && api.operations.isEmpty
                ? OpenAPIOperationMatcher.match(
                    method: record.sent.method, urlOrPath: record.sent.url, in: api.spec,
                    baseURLs: OpenAPIOperationMatcher.deriveBaseURLs(servers: api.spec.servers, specURL: api.specURL))
                : nil)
        let contentType = record.headers.first(named: "content-type")
        let trimmedCustomSchema = customSchema?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesCustomSchema = !(trimmedCustomSchema?.isEmpty ?? true)
        let report: ValidationReport?
        if let schemaText = trimmedCustomSchema, !schemaText.isEmpty {
            report = StandaloneSchemaValidator.validate(body: record.body, againstSchemaText: schemaText)
        } else {
            report = operation.map {
                api.validator.validate(SpeclyOpenAPI.ResponseSample(status: record.status, contentType: contentType, body: record.body), for: $0)
            }
        }
        let findings = report?.findings ?? []

        // Body: pretty JSON with pointer lines and ghost lines, else text.
        var missing: [String: [String]] = [:]
        for finding in findings where finding.rule == "required" {
            guard let slash = finding.pointer.lastIndex(of: "/") else { continue }
            let parent = String(finding.pointer[..<slash])
            let key = String(finding.pointer[finding.pointer.index(after: slash)...])
                .replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            missing[parent, default: []].append(key)
        }
        var text: String
        var annotations: [LineAnnotation] = []
        var pointerLines: [String: Int] = [:]
        if !record.body.isEmpty, let node = try? JSONNode.parseJSON(record.body) {
            let pretty = PrettyJSON(node, missing: missing)
            text = pretty.text
            pointerLines = pretty.lineOfPointer
            annotations = lineAnnotations(findings, pretty: pretty)
        } else if record.body.isEmpty {
            text = ""
        } else if let string = String(data: record.body, encoding: .utf8) {
            text = string
        } else {
            text = String(localized: "<\(record.body.count) bytes of binary data>")
        }
        if text.isEmpty { text = "// " + String(localized: "the response has no body") + "\n" }

        let issues = findings.map(issue(for:))
        let method = operation.map { $0.method.rawValue.uppercased() } ?? record.sent.method
        let checkedAgainst: String
        if usesCustomSchema {
            checkedAgainst = String(localized: "Custom JSON Schema")
        } else if let operation, let report {
            let status = report.matchedStatus ?? "\(record.status)"
            let schema = report.schemaPointer.map { "→ " + api.schemaLabel($0) } ?? String(localized: "(no schema)")
            checkedAgainst = "\(method) \(operation.path) → \(status) \(schema)"
        } else if !api.hasSpec {
            checkedAgainst = String(localized: "no OpenAPI spec linked")
        } else {
            checkedAgainst = String(localized: "this operation is not in the spec")
        }

        var display = ResponseDisplay(
            statusCode: record.status,
            statusText: record.reason,
            durationMs: Int((record.timings.total ?? 0).rounded()),
            sizeBytes: record.body.count,
            httpVersion: record.httpVersion,
            body: text,
            annotations: annotations,
            issues: Array(issues.prefix(stripLimit)),
            headers: record.headers.map { ($0.name, $0.value) },
            timeline: phases(record.timings),
            checkedAgainst: checkedAgainst,
            requestHead: requestHead(record.sent),
            connection: connection(record),
            totalIssueCount: issues.count,
            unchecked: !usesCustomSchema && (report == nil || (report?.schemaPointer == nil && findings.isEmpty)))
        display.notInSpec = !usesCustomSchema && (operation == nil || report == nil)
        display.rawData = record.body
        display.rawBody = record.body.isEmpty ? "" : String(data: record.body, encoding: .utf8)
            ?? String(localized: "<\(Int64(record.body.count).fileSizeText) of binary data>")
        display.pointerNotes = findings.filter { !$0.pointer.isEmpty }.map { finding in
            let kind: LineAnnotation.Kind = finding.rule == "required" ? .missing : isWarning(finding.rule) ? .warning : .mismatch
            return PointerNote(pointer: finding.pointer, kind: kind, note: shortNote(finding))
        }
        let document = JSONDocument(text: text, annotations: annotations, pointerLines: pointerLines)
        return (display, document)
    }

    /// Re-validates an already-loaded `ResponseDisplay` against a standalone JSON Schema string,
    /// rebuilding inline annotations, ghost missing-field lines, and strip findings.
    static func revalidate(display existing: ResponseDisplay, schemaText: String) -> (ResponseDisplay, JSONDocument) {
        let bodyData: Data
        if let rawData = existing.rawData {
            bodyData = rawData
        } else if let raw = existing.rawBody {
            bodyData = Data(raw.utf8)
        } else {
            bodyData = Data(JSONDocument.strippingGhostLines(existing.body).utf8)
        }
        let report = StandaloneSchemaValidator.validate(body: bodyData, againstSchemaText: schemaText)
        let findings = report.findings

        var missing: [String: [String]] = [:]
        for finding in findings where finding.rule == "required" {
            guard let slash = finding.pointer.lastIndex(of: "/") else { continue }
            let parent = String(finding.pointer[..<slash])
            let key = String(finding.pointer[finding.pointer.index(after: slash)...])
                .replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            missing[parent, default: []].append(key)
        }

        var text = JSONDocument.strippingGhostLines(existing.body)
        var annotations: [LineAnnotation] = []
        var pointerLines: [String: Int] = [:]
        if !bodyData.isEmpty, let node = try? JSONNode.parseJSON(bodyData) {
            let pretty = PrettyJSON(node, missing: missing)
            text = pretty.text
            pointerLines = pretty.lineOfPointer
            annotations = lineAnnotations(findings, pretty: pretty)
        }

        let issues = findings.map(issue(for:))
        var updated = ResponseDisplay(
            statusCode: existing.statusCode,
            statusText: existing.statusText,
            durationMs: existing.durationMs,
            sizeBytes: existing.sizeBytes,
            httpVersion: existing.httpVersion,
            body: text,
            annotations: annotations,
            issues: Array(issues.prefix(stripLimit)),
            headers: existing.headers,
            timeline: existing.timeline,
            checkedAgainst: String(localized: "Custom JSON Schema"),
            requestHead: existing.requestHead,
            connection: existing.connection,
            totalIssueCount: issues.count,
            unchecked: false,
            notInSpec: false,
            rawBody: existing.rawBody,
            rawData: existing.rawData,
            pointerNotes: findings.filter { !$0.pointer.isEmpty }.map { finding in
                let kind: LineAnnotation.Kind = finding.rule == "required" ? .missing : isWarning(finding.rule) ? .warning : .mismatch
                return PointerNote(pointer: finding.pointer, kind: kind, note: shortNote(finding))
            },
            authSteps: existing.authSteps,
            resent: existing.resent,
            stillUnauthorized: existing.stillUnauthorized,
            captures: existing.captures,
            scriptSummary: existing.scriptSummary
        )
        updated.notInSpec = false
        let document = JSONDocument(text: text, annotations: annotations, pointerLines: pointerLines)
        return (updated, document)
    }

    // MARK: Findings

    private static func isWarning(_ rule: String) -> Bool {
        ["undeclaredStatus", "undeclaredContentType", "format", "additionalProperties"].contains(rule)
    }

    private static func lineAnnotations(_ findings: [ValidationFinding], pretty: PrettyJSON) -> [LineAnnotation] {
        var byLine: [Int: (kind: LineAnnotation.Kind, notes: [String])] = [:]
        for finding in findings where !finding.pointer.isEmpty {
            guard let line = pretty.line(for: finding.pointer) else { continue }
            let kind: LineAnnotation.Kind = finding.rule == "required" ? .missing : isWarning(finding.rule) ? .warning : .mismatch
            var entry = byLine[line] ?? (kind, [])
            if kind == .mismatch || (kind == .missing && entry.kind == .warning) { entry.kind = kind }
            let note = shortNote(finding)
            if !entry.notes.contains(note) { entry.notes.append(note) }
            byLine[line] = entry
        }
        return byLine.sorted { $0.key < $1.key }.map { line, entry in
            let notes = entry.notes.prefix(2).joined(separator: " · ") + (entry.notes.count > 2 ? " +\(entry.notes.count - 2)" : "")
            return LineAnnotation(line: line, kind: entry.kind, note: notes)
        }
    }

    private static func shortNote(_ finding: ValidationFinding) -> String {
        switch finding.rule {
        case "type": String(localized: "spec: \(show(finding.expected))")
        case "required": String(localized: "missing required field")
        case "enum": String(localized: "not in enum")
        case "format": String(localized: "wrong format, expected \(show(finding.expected))")
        case "additionalProperties": String(localized: "unknown field")
        default: finding.rule
        }
    }

    private static func issue(for finding: ValidationFinding) -> SpecIssue {
        let kind: SpecIssue.Kind = isWarning(finding.rule) ? .warning : .mismatch
        let field = fieldName(finding.pointer)
        let message: String
        switch finding.rule {
        case "type":
            message = String(localized: "spec says \(show(finding.expected)), got \(show(finding.actual))")
        case "required":
            message = String(localized: "missing, but the spec requires it")
        case "enum":
            message = String(localized: "\(show(finding.actual)) is not in enum \(show(finding.expected))")
        case "format":
            message = String(localized: "not a valid \(show(finding.expected)): \(show(finding.actual))")
        case "additionalProperties":
            message = String(localized: "unknown field, not in the spec")
        case "undeclaredStatus":
            return SpecIssue(field: "status", message: String(localized: "status \(show(finding.actual)) is not declared in the spec (declared: \(show(finding.expected)))"), kind: .warning)
        case "undeclaredContentType":
            return SpecIssue(field: "content-type", message: String(localized: "\(finding.actual.map(show) ?? String(localized: "none")) is not declared (declared: \(show(finding.expected)))"), kind: .warning)
        case "invalidJSON":
            return SpecIssue(field: "body", message: String(localized: "not valid JSON"), kind: .mismatch)
        default:
            message = "\(finding.rule): \(finding.message)"
        }
        return SpecIssue(field: field, message: message, kind: kind)
    }

    /// `/0/category/id` → `[0].category.id`; empty → `body`.
    static func fieldName(_ pointer: String) -> String {
        guard let tokens = Pointer.tokens(pointer), !tokens.isEmpty else { return "body" }
        var out = ""
        for token in tokens {
            if Int(token) != nil { out += "[\(token)]" } else { out += out.isEmpty ? token : "." + token }
        }
        return out
    }

    /// Readable value: strings unquoted when they are type names, arrays as `[a, b]`.
    private static func show(_ node: JSONNode?) -> String {
        guard let node else { return String(localized: "nothing") }
        switch node {
        case let .array(items): return "[" + items.map { $0.stringValue ?? PrettyJSON.compact($0) }.joined(separator: ", ") + "]"
        case let .string(value): return value
        default: return PrettyJSON.compact(node)
        }
    }

    // MARK: Timeline and request

    private static func phases(_ timings: Timings) -> [TimelinePhase] {
        let entries: [(TimelinePhase.Kind, String, Double?)] = [
            (.dns, String(localized: "DNS lookup"), timings.dns),
            (.connect, String(localized: "TCP connect"), timings.connect),
            (.tls, String(localized: "TLS handshake"), timings.tls),
            (.send, String(localized: "Send request"), timings.send),
            (.wait, String(localized: "Wait for server (TTFB)"), timings.wait),
            (.download, String(localized: "Download response"), timings.download),
        ]
        return entries.compactMap { kind, title, ms in ms.map { TimelinePhase(kind: kind, title: title, ms: max(0, $0)) } }
    }

    private static func requestHead(_ sent: SentRequest) -> String {
        var head = sent.head ?? {
            var lines = ["\(sent.method) \(sent.url) \(sent.httpVersion)"]
            lines += sent.headers.map { "\($0.name): \($0.value)" }
            return lines.joined(separator: "\n")
        }()
        head = head.replacingOccurrences(of: "\r\n", with: "\n")
        while head.hasSuffix("\n") { head.removeLast() }
        let size = UploadBridge.bodySize(sent)
        if !sent.body.isEmpty {
            // Binary bytes (an image part) are not shown as text; the size says what was sent.
            let body = String(data: sent.body, encoding: .utf8) ?? multipartText(sent)
                ?? String(localized: "<\(Int64(sent.body.count).fileSizeText) of binary data>")
            head += "\n\n" + body
        }
        if size.truncated {
            head += "\n\n" + String(localized: "… first \(Int64(sent.body.count).fileSizeText) of \(size.size.fileSizeText) shown. The whole body was sent; only its start is kept.")
        }
        return head
    }

    /// A multipart body as text with each binary part's bytes replaced by its size, so text
    /// parts and part headers stay readable next to an image part.
    private static func multipartText(_ sent: SentRequest) -> String? {
        guard let type = sent.headers.first(where: { $0.name.lowercased() == "content-type" })?.value,
              type.lowercased().hasPrefix("multipart/"),
              let boundary = type.components(separatedBy: "boundary=").last?.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")),
              !boundary.isEmpty else { return nil }
        let delimiter = Data("--\(boundary)".utf8)
        let separator = Data("\r\n\r\n".utf8)
        var out = ""
        var rest = sent.body[...]
        while let range = rest.range(of: delimiter) {
            let segment = rest[rest.startIndex..<range.lowerBound]
            if !segment.isEmpty {
                if let split = segment.range(of: separator) {
                    let head = String(decoding: segment[segment.startIndex..<split.upperBound], as: UTF8.self)
                    let content = segment[split.upperBound...]
                    out += head + (String(data: Data(content), encoding: .utf8)
                        ?? String(localized: "<\(Int64(content.count).fileSizeText) of binary data>") + "\r\n")
                } else {
                    out += String(decoding: segment, as: UTF8.self)
                }
            }
            out += "--\(boundary)"
            rest = rest[range.upperBound...]
        }
        out += String(decoding: rest, as: UTF8.self)
        return out.replacingOccurrences(of: "\r\n", with: "\n")
    }

    private static func connection(_ record: ResponseRecord) -> [(String, String)] {
        var facts: [(String, String)] = [(String(localized: "Protocol"), record.httpVersion + (record.alpn.map { " · ALPN \($0)" } ?? ""))]
        if let remote = record.remoteAddress { facts.append(("IP", remote)) }
        var size = ByteCountFormatter.string(fromByteCount: Int64(record.body.count), countStyle: .file)
        if let encoding = record.decodedContentEncoding {
            size += String(localized: " (\(encoding), \(ByteCountFormatter.string(fromByteCount: Int64(record.wireBodySize), countStyle: .file)) on the wire)")
        }
        let sentSize = UploadBridge.bodySize(record.sent).size
        if sentSize > 0 { facts.append((String(localized: "Request body"), sentSize.fileSizeText)) }
        facts.append((String(localized: "Response body"), size))
        facts.append((String(localized: "Redirects"), record.redirects.isEmpty ? String(localized: "none") : "\(record.redirects.count)"))
        return facts
    }
}
