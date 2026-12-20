import Foundation
import JSONSchema
import SpeclyCore

/// Validates a JSON response body against a standalone JSON Schema (JSON or YAML text)
/// without requiring a full OpenAPI document.
public enum StandaloneSchemaValidator {
    /// Validates `body` against `schemaText` (Draft 2020-12, with format validators enabled).
    public static func validate(body: Data, againstSchemaText schemaText: String) -> ValidationReport {
        let trimmed = schemaText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ValidationReport(matchedStatus: nil, matchedMediaType: "application/json", schemaPointer: nil, findings: [])
        }

        let parsedSchema: JSONNode
        do {
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
                parsedSchema = try JSONNode.parseJSON(trimmed)
            } else {
                parsedSchema = try JSONNode.parseYAML(trimmed)
            }
        } catch {
            let finding = ValidationFinding(
                pointer: "",
                rule: "schemaError",
                message: "Invalid JSON Schema: \(error.localizedDescription)"
            )
            return ValidationReport(matchedMediaType: "application/json", schemaPointer: "#", findings: [finding])
        }

        guard let bodyNode = try? JSONNode.parseJSON(body),
              let instance = try? JSONValue.parse(body) else {
            let finding = ValidationFinding(
                pointer: "",
                rule: "invalidJSON",
                message: "Response body is not valid JSON"
            )
            return ValidationReport(matchedMediaType: "application/json", schemaPointer: "#", findings: [finding])
        }

        let validationRoot = parsedSchema
        let bundle: SchemaBundle
        do {
            bundle = try SchemaBundle(root: validationRoot, tokens: [], id: 1)
        } catch {
            let finding = ValidationFinding(
                pointer: "",
                rule: "schemaError",
                message: "Could not compile JSON Schema: \(error.localizedDescription)"
            )
            return ValidationReport(matchedMediaType: "application/json", schemaPointer: "#", findings: [finding])
        }

        let result = bundle.schema.validate(instance)
        guard !result.isValid else {
            return ValidationReport(matchedMediaType: "application/json", schemaPointer: "#", findings: [])
        }

        let rawFindings = collectFindings(from: result, body: bodyNode, root: validationRoot, bundle: bundle)
        let withMessages = ResponseValidator.withMessages(ResponseValidator.normalise(rawFindings), body: bodyNode)
        return ValidationReport(matchedMediaType: "application/json", schemaPointer: "#", findings: withMessages)
    }

    /// Quick syntax check for a standalone JSON Schema string; returns `nil` when valid, else an error message.
    public static func syntaxError(for schemaText: String) -> String? {
        let trimmed = schemaText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            let node: JSONNode
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
                node = try JSONNode.parseJSON(trimmed)
            } else {
                node = try JSONNode.parseYAML(trimmed)
            }
            _ = try SchemaBundle(root: node, tokens: [], id: 1)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Generates a starter Draft 2020-12 JSON Schema from a sample JSON response body.
    public static func inferSchema(from body: Data) -> String? {
        guard let node = try? JSONNode.parseJSON(body) else { return nil }
        var root = inferNode(node)
        if case .object(var dict) = root {
            var ordered = JSONObject()
            ordered["$schema"] = .string("https://json-schema.org/draft/2020-12/schema")
            for (k, v) in dict { ordered[k] = v }
            dict = ordered
            root = .object(dict)
        }
        return renderPrettyJSON(root, indent: 0)
    }

    private static func inferNode(_ node: JSONNode) -> JSONNode {
        func typed(_ name: String) -> JSONNode {
            var obj = JSONObject()
            obj["type"] = .string(name)
            return .object(obj)
        }
        switch node {
        case .null:
            return typed("null")
        case .bool:
            return typed("boolean")
        case .int:
            return typed("integer")
        case .double:
            return typed("number")
        case let .string(value):
            var obj = JSONObject()
            obj["type"] = .string("string")
            if let format = detectFormat(value) {
                obj["format"] = .string(format)
            }
            return .object(obj)
        case let .array(items):
            var obj = JSONObject()
            obj["type"] = .string("array")
            if let first = items.first {
                obj["items"] = inferNode(first)
            }
            return .object(obj)
        case let .object(dict):
            var obj = JSONObject()
            obj["type"] = .string("object")
            var props = JSONObject()
            var required: [JSONNode] = []
            for (key, val) in dict {
                props[key] = inferNode(val)
                if case .null = val { continue }
                required.append(.string(key))
            }
            obj["properties"] = .object(props)
            if !required.isEmpty {
                obj["required"] = .array(required)
            }
            return .object(obj)
        }
    }

    private static func detectFormat(_ value: String) -> String? {
        if value.contains("@"), value.contains("."), !value.contains(" "), value.count <= 254 {
            return "email"
        }
        if value.hasPrefix("https://") || value.hasPrefix("http://") {
            return "uri"
        }
        if value.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}"#, options: .regularExpression) != nil {
            return "date-time"
        }
        if value.range(of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#, options: .regularExpression) != nil {
            return "uuid"
        }
        return nil
    }

    private static func renderPrettyJSON(_ node: JSONNode, indent: Int) -> String {
        let pad = String(repeating: "  ", count: indent)
        let innerPad = String(repeating: "  ", count: indent + 1)
        switch node {
        case .null: return "null"
        case let .bool(b): return b ? "true" : "false"
        case let .int(i): return "\(i)"
        case let .double(d): return d.isFinite ? String(d) : "null"
        case let .string(s): return escapeJSONString(s)
        case let .array(items):
            if items.isEmpty { return "[]" }
            let rendered = items.map { innerPad + renderPrettyJSON($0, indent: indent + 1) }
            return "[\n" + rendered.joined(separator: ",\n") + "\n" + pad + "]"
        case let .object(dict):
            if dict.isEmpty { return "{}" }
            let rendered = dict.map { k, v in
                "\(innerPad)\(escapeJSONString(k)): \(renderPrettyJSON(v, indent: indent + 1))"
            }
            return "{\n" + rendered.joined(separator: ",\n") + "\n" + pad + "}"
        }
    }

    private static func escapeJSONString(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        out += "\""
        return out
    }

    // MARK: Error translation (mirrors ResponseValidator)

    private static func collectFindings(
        from result: ValidationResult,
        body: JSONNode,
        root: JSONNode,
        bundle: SchemaBundle
    ) -> [ValidationFinding] {
        guard let errors = result.errors else { return [] }
        return errors.flatMap { translate($0, body: body, root: root, bundle: bundle) }
    }

    private static func translate(
        _ error: ValidationError,
        body: JSONNode,
        root: JSONNode,
        bundle: SchemaBundle
    ) -> [ValidationFinding] {
        let instancePointer = error.instanceLocation.jsonPointerString
        let actual = body.value(at: instancePointer)
        let children = error.errors ?? []

        switch error.keyword {
        case "required":
            if let missing = missingKeys(from: error, body: body, root: root, bundle: bundle) {
                return missing.map { key in
                    ValidationFinding(
                        pointer: instancePointer + "/" + Pointer.escape(key),
                        rule: "required",
                        expected: .string(key),
                        actual: nil,
                        message: "Missing required property '\(key)'",
                        schemaPointer: schemaPointer(of: error, bundle: bundle)
                    )
                }
            }
        case "type":
            return [
                ValidationFinding(
                    pointer: instancePointer,
                    rule: "type",
                    expected: keywordValue(of: error, root: root, bundle: bundle),
                    actual: actual.map { .string($0.jsonTypeName) },
                    message: error.message,
                    schemaPointer: schemaPointer(of: error, bundle: bundle)
                )
            ]
        case "$ref" where children.isEmpty, "$dynamicRef" where children.isEmpty:
            return [
                ValidationFinding(
                    pointer: instancePointer,
                    rule: "unresolvedRef",
                    expected: keywordValue(of: error, root: root, bundle: bundle),
                    message: error.message,
                    schemaPointer: schemaPointer(of: error, bundle: bundle)
                )
            ]
        case "boolean":
            return [
                ValidationFinding(
                    pointer: instancePointer,
                    rule: "false",
                    actual: actual,
                    message: "No value is allowed here",
                    schemaPointer: schemaPointer(of: error, bundle: bundle)
                )
            ]
        default:
            break
        }

        if !children.isEmpty {
            return children.flatMap { translate($0, body: body, root: root, bundle: bundle) }
        }
        return [
            ValidationFinding(
                pointer: instancePointer,
                rule: error.keyword,
                expected: keywordValue(of: error, root: root, bundle: bundle),
                actual: actual,
                message: error.message,
                schemaPointer: schemaPointer(of: error, bundle: bundle)
            )
        ]
    }

    private static func missingKeys(
        from error: ValidationError,
        body: JSONNode,
        root: JSONNode,
        bundle: SchemaBundle
    ) -> [String]? {
        guard let required = keywordValue(of: error, root: root, bundle: bundle)?.arrayValue?.compactMap(\.stringValue),
              let object = body.value(at: error.instanceLocation.jsonPointerString)?.objectValue else {
            return nil
        }
        let missing = required.filter { object[$0] == nil }
        return missing.isEmpty ? nil : missing
    }

    private static func schemaTokens(of error: ValidationError, bundle: SchemaBundle) -> [String]? {
        error.absoluteKeywordLocation.flatMap { bundle.originalTokens(for: $0) }
    }

    private static func keywordValue(of error: ValidationError, root: JSONNode, bundle: SchemaBundle) -> JSONNode? {
        schemaTokens(of: error, bundle: bundle).flatMap { root.value(at: $0) }
    }

    private static func schemaPointer(of error: ValidationError, bundle: SchemaBundle) -> String? {
        schemaTokens(of: error, bundle: bundle).map(Pointer.fragment)
    }
}
