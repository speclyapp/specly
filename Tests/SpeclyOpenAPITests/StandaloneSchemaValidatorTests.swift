import Foundation
import SpeclyOpenAPI
import Testing

@Suite("Standalone JSON Schema validation")
struct StandaloneSchemaValidatorTests {
    @Test("Passes when response matches standalone Draft 2020-12 JSON Schema")
    func matchesValidBody() {
        let schema = """
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "type": "object",
          "required": ["id", "email", "active"],
          "properties": {
            "id": { "type": "integer" },
            "email": { "type": "string", "format": "email" },
            "active": { "type": "boolean" }
          }
        }
        """
        let body = Data(#"{"id": 42, "email": "ada@example.com", "active": true}"#.utf8)
        let report = StandaloneSchemaValidator.validate(body: body, againstSchemaText: schema)
        #expect(report.matchesSpec)
        #expect(report.findings.isEmpty)
    }

    @Test("Reports type mismatch, missing required field, and invalid format with JSON pointers")
    func reportsFindingsWithPointers() {
        let schema = """
        {
          "type": "object",
          "required": ["id", "email", "role"],
          "properties": {
            "id": { "type": "integer" },
            "email": { "type": "string", "format": "email" },
            "role": { "type": "string", "enum": ["admin", "member"] }
          }
        }
        """
        let body = Data(#"{"id": "42", "email": "not-an-email"}"#.utf8)
        let report = StandaloneSchemaValidator.validate(body: body, againstSchemaText: schema)
        #expect(!report.matchesSpec)
        #expect(report.findings.contains { $0.pointer == "/id" && $0.rule == "type" })
        #expect(report.findings.contains { $0.pointer == "/email" && $0.rule == "format" })
        #expect(report.findings.contains { $0.pointer == "/role" && $0.rule == "required" })
    }

    @Test("Supports YAML JSON Schema input and reports syntax error cleanly")
    func yamlAndInvalidSchema() {
        let yamlSchema = """
        type: object
        required: [name]
        properties:
          name:
            type: string
        """
        let validReport = StandaloneSchemaValidator.validate(body: Data(#"{"name": "Specly"}"#.utf8), againstSchemaText: yamlSchema)
        #expect(validReport.matchesSpec)

        let brokenReport = StandaloneSchemaValidator.validate(body: Data(#"{}"#.utf8), againstSchemaText: "{ not valid json")
        #expect(!brokenReport.matchesSpec)
        #expect(brokenReport.findings.first?.rule == "schemaError")
        #expect(StandaloneSchemaValidator.syntaxError(for: "{ not valid json") != nil)
        #expect(StandaloneSchemaValidator.syntaxError(for: yamlSchema) == nil)
    }

    @Test("Infers starter JSON Schema from sample response body that validates the body")
    func inferSchemaFromResponse() {
        let sample = Data(#"{"id": 101, "email": "dev@specly.dev", "tags": ["api", "mac"], "createdAt": "2026-12-20T10:00:00Z"}"#.utf8)
        let inferred = StandaloneSchemaValidator.inferSchema(from: sample)
        #expect(inferred != nil)
        if let inferred {
            let report = StandaloneSchemaValidator.validate(body: sample, againstSchemaText: inferred)
            #expect(report.matchesSpec)
        }
    }
}
