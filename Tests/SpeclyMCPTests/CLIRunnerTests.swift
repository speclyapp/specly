import Foundation
import NIOHTTP1
import SpeclyCore
import SpeclyHTTP
import SpeclyMCP
import Testing

@Suite("P0 CLI runner (specly run / check)")
struct CLIRunnerTests {

    @Test("RFC 4180 CSV parser handles quotes, escaped quotes, BOM, CRLF, and rejects malformed files")
    func csvParsing() throws {
        let raw = "\u{FEFF}id,name,note\r\n1,\"Ada, Lovelace\",\"She said \"\"hi\"\"\"\r\n2,Grace,Hopper\r\n"
        let rows = try CSVDataReader.parse(raw)
        #expect(rows.count == 2)
        #expect(rows[0]["id"] == "1")
        #expect(rows[0]["name"] == "Ada, Lovelace")
        #expect(rows[0]["note"] == #"She said "hi""#)
        #expect(rows[1]["id"] == "2")
        #expect(rows[1]["name"] == "Grace")

        #expect(throws: CLIError.self) {
            _ = try CSVDataReader.parse("id,name\n")
        }
        #expect(throws: CLIError.self) {
            _ = try CSVDataReader.parse("id,id\n1,2\n")
        }
    }

    @Test("LatencyStats computes exact p50, p95, p99, min, max, avg, rps, and error rate")
    func latencyPercentiles() {
        let samples = (1...100).map(Double.init)
        let stats = LatencyStats.compute(
            latenciesMs: samples,
            totalRequests: 100,
            failedRequests: 5,
            totalDurationMs: 2000
        )
        #expect(stats.count == 100)
        #expect(stats.minMs == 1)
        #expect(stats.maxMs == 100)
        #expect(stats.avgMs == 50.5)
        #expect(stats.p50Ms == 50)
        #expect(stats.p95Ms == 95)
        #expect(stats.p99Ms == 99)
        #expect(stats.rps == 50)
        #expect(stats.errorRate == 0.05)
    }

    @Test("Option parsing and JSON envelope error shape return exit code 2 on usage errors and 130 on SIGINT")
    func envelopeAndExitCodes() async throws {
        #expect(throws: CLIError.self) {
            _ = try CLIRunOptions.parse(["--concurrency", "0"])
        }
        #expect(throws: CLIError.self) {
            _ = try CLIRunOptions.parse(["--output", "xml"])
        }

        let engine = WorkspaceEngine(config: MCPServerConfig(), transport: NIOHTTPTransport(), secrets: InMemorySecretStore())
        var missingWorkspace = CLIRunOptions()
        missingWorkspace.output = .json
        let usageOutcome = await CLIRunner.executeRun(missingWorkspace, engine: engine)
        #expect(usageOutcome.exitCode == .usageOrConfig)
        let usageJSON = try JSONNode.parseJSON(usageOutcome.stdout)
        #expect(usageJSON["format"]?.stringValue == "specly.run")
        #expect(usageJSON["version"]?.intValue == 1)
        #expect(usageJSON["error"]?["kind"]?.stringValue == "usage")

        let interrupted = CLIRunner.interruptedOutcome(format: CLIRunner.runFormat, output: .json)
        #expect(interrupted.exitCode == .interrupted)
        let interruptedJSON = try JSONNode.parseJSON(interrupted.stdout)
        #expect(interruptedJSON["error"]?["kind"]?.stringValue == "interrupted")
    }

    @Test("specly run executes data-driven CSV + concurrent load test with p50/p95/p99 and scrubs secret columns")
    func runDataDrivenAndLoadTest() async throws {
        let server = try await SpeclyMCPTests.TestHTTPServer.start { req in
            if req.uri == "/users/fail" {
                return .init(status: .ok, body: #"{"id": "not-an-int", "name": "Bad"}"#)
            }
            let id = req.uri.split(separator: "/").last.map(String.init) ?? "0"
            let numId = Int(id) ?? 0
            return .init(status: .ok, body: #"{"id": \#(numId), "name": "User \#(id)"}"#)
        }
        defer { Task { await server.stop() } }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("specly-cli-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let specFile = tempDir.appendingPathComponent("openapi.json")
        let openAPI = """
        {
          "openapi": "3.0.3",
          "info": { "title": "CLI Test API", "version": "1.0.0" },
          "servers": [{ "url": "http://127.0.0.1:\(server.port)" }],
          "paths": {
            "/users/{userId}": {
              "get": {
                "operationId": "getUser",
                "parameters": [{ "name": "userId", "in": "path", "required": true, "schema": { "type": "string" } }],
                "responses": {
                  "200": {
                    "description": "OK",
                    "content": {
                      "application/json": {
                        "schema": {
                          "type": "object",
                          "required": ["id", "name"],
                          "properties": {
                            "id": { "type": "integer" },
                            "name": { "type": "string" }
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
        """
        try openAPI.write(to: specFile, atomically: true, encoding: .utf8)

        let collection = SpeclyCollection(
            name: "CLI Smoke",
            openAPI: OpenAPISource(source: "openapi.json"),
            items: [
                .request(Request(
                    name: "Get User",
                    method: "GET",
                    url: "{{baseUrl}}/users/{{userId}}",
                    headers: [Parameter(name: "X-Api-Key", value: "{{api_token}}", enabled: true)]
                ))
            ],
            environments: [
                Environment(name: "local", variables: [
                    EnvironmentVariable(name: "baseUrl", value: "http://127.0.0.1:\(server.port)")
                ])
            ]
        )
        try CollectionWriter().write(collection, to: tempDir)

        let csvFile = tempDir.appendingPathComponent("rows.csv")
        let csvContent = """
        userId,api_token
        10,super-secret-value-1
        20,super-secret-value-2
        30,super-secret-value-3
        """
        try csvContent.write(to: csvFile, atomically: true, encoding: .utf8)

        let engine = WorkspaceEngine(
            config: MCPServerConfig(defaultWorkspace: tempDir.path),
            transport: NIOHTTPTransport(),
            secrets: InMemorySecretStore()
        )

        // 1. Passing data-driven + concurrent load run (6 iterations across 3 CSV rows, concurrency 3)
        var passOpts = try CLIRunOptions.parse([
            tempDir.path,
            "--env", "local",
            "--data", csvFile.path,
            "--iterations", "6",
            "--concurrency", "3",
            "--output", "json",
            "--no-keychain",
        ])
        passOpts.workspace = tempDir.path
        let passOutcome = await CLIRunner.executeRun(passOpts, engine: engine)
        #expect(passOutcome.exitCode == .ok)
        #expect(!passOutcome.stdout.contains("super-secret-value-1"))
        #expect(!passOutcome.stdout.contains("super-secret-value-2"))

        let passEnvelope = try JSONNode.parseJSON(passOutcome.stdout)
        #expect(passEnvelope["format"]?.stringValue == "specly.run")
        #expect(passEnvelope["version"]?.intValue == 1)
        #expect(passEnvelope["data"]?["total"]?.intValue == 6)
        #expect(passEnvelope["data"]?["passed"]?.intValue == 6)
        #expect(passEnvelope["data"]?["failed"]?.intValue == 0)
        #expect(passEnvelope["data"]?["concurrency"]?.intValue == 3)
        #expect(passEnvelope["data"]?["latency"]?["count"]?.intValue == 6)
        #expect(passEnvelope["data"]?["latency"]?["p50_ms"]?.doubleValue != nil)
        #expect(passEnvelope["data"]?["latency"]?["p95_ms"]?.doubleValue != nil)
        #expect(passEnvelope["data"]?["latency"]?["p99_ms"]?.doubleValue != nil)
        // Secret CSV column must be redacted in emitted row metadata
        let firstDataRow = passEnvelope["data"]?["results"]?.arrayValue?.first?["data"]
        #expect(firstDataRow?["api_token"]?.stringValue == "[REDACTED]")
        #expect(firstDataRow?["userId"]?.stringValue == "10")

        // 2. Failing spec validation returns exit code 1
        let failCsv = tempDir.appendingPathComponent("fail.csv")
        try "userId,api_token\nfail,secret-abc-123\n".write(to: failCsv, atomically: true, encoding: .utf8)
        let failOpts = try CLIRunOptions.parse([
            tempDir.path,
            "--env", "local",
            "--data", failCsv.path,
            "--output", "json",
        ])
        let failOutcome = await CLIRunner.executeRun(failOpts, engine: engine)
        #expect(failOutcome.exitCode == .failed)
        let failEnvelope = try JSONNode.parseJSON(failOutcome.stdout)
        #expect(failEnvelope["data"]?["failed"]?.intValue == 1)
        #expect((failEnvelope["data"]?["total_spec_findings"]?.intValue ?? 0) >= 1)

        // 3. specly check (--output json) verifies coverage and passes (exit 0)
        let checkOpts = try CLICheckOptions.parse([
            tempDir.path,
            "--strict",
            "--output", "json",
        ])
        let checkOutcome = await CLIRunner.executeCheck(checkOpts, engine: engine)
        #expect(checkOutcome.exitCode == .ok)
        let checkEnvelope = try JSONNode.parseJSON(checkOutcome.stdout)
        #expect(checkEnvelope["format"]?.stringValue == "specly.check")
        #expect(checkEnvelope["version"]?.intValue == 1)
        #expect(checkEnvelope["data"]?["passed"]?.boolValue == true)
    }
}
