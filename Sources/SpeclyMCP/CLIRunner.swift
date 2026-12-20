import Foundation
import SpeclyCore
import SpeclyScript

// MARK: - Exit codes & JSON envelope

/// Standard CLI exit codes for `specly run` and `specly check`.
public enum CLIExitCode: Int32, Sendable, Equatable {
    /// All checks / requests passed.
    case ok = 0
    /// Execution finished, but one or more requests, assertions, spec checks, or drift gates failed.
    case failed = 1
    /// Usage error, invalid flags, unreadable CSV, or workspace/config load failure.
    case usageOrConfig = 2
    /// Interrupted by SIGINT (Ctrl-C).
    case interrupted = 130
}

public enum CLIOutputFormat: String, Sendable, Equatable {
    case text
    case json
}

public enum CLIErrorKind: String, Sendable, Equatable {
    case usage
    case config
    case io
    case network
    case auth
    case productionGuard = "production_guard"
    case interrupted
    case `internal`
}

public struct CLIError: Error, LocalizedError, Sendable, Equatable {
    public let kind: CLIErrorKind
    public let message: String
    public let exitCode: CLIExitCode

    public init(_ kind: CLIErrorKind, _ message: String, exitCode: CLIExitCode? = nil) {
        self.kind = kind
        self.message = message
        if let exitCode {
            self.exitCode = exitCode
        } else {
            switch kind {
            case .usage, .config, .io: self.exitCode = .usageOrConfig
            case .interrupted: self.exitCode = .interrupted
            case .network, .auth, .productionGuard, .internal: self.exitCode = .failed
            }
        }
    }

    public var errorDescription: String? { message }
}

/// Canonical `--output json` envelope: `{ "format": ..., "version": 1, "data": ... }`
/// or `{ "format": ..., "version": 1, "error": { "kind": ..., "message": ... } }`.
public enum CLIEnvelope {
    public static let version = 1

    public static func success(format: String, data: JSONNode) -> JSONNode {
        .object(JSONObject([
            ("format", .string(format)),
            ("version", .int(version)),
            ("data", data),
        ]))
    }

    public static func failure(format: String, kind: CLIErrorKind, message: String) -> JSONNode {
        .object(JSONObject([
            ("format", .string(format)),
            ("version", .int(version)),
            ("error", .object(JSONObject([
                ("kind", .string(kind.rawValue)),
                ("message", .string(message)),
            ]))),
        ]))
    }

    public static func encodeJSON(_ node: JSONNode) -> String {
        render(node, indent: 0)
    }

    private static func render(_ node: JSONNode, indent: Int) -> String {
        let pad = String(repeating: "  ", count: indent)
        let inner = String(repeating: "  ", count: indent + 1)
        switch node {
        case .null: return "null"
        case let .bool(b): return b ? "true" : "false"
        case let .int(i): return "\(i)"
        case let .double(d): return d.isFinite ? String(d) : "null"
        case let .string(s): return escape(s)
        case let .array(items):
            if items.isEmpty { return "[]" }
            return "[\n" + items.map { inner + render($0, indent: indent + 1) }.joined(separator: ",\n") + "\n" + pad + "]"
        case let .object(dict):
            if dict.isEmpty { return "{}" }
            return "{\n" + dict.map { "\(inner)\(escape($0.key)): \(render($0.value, indent: indent + 1))" }.joined(separator: ",\n") + "\n" + pad + "}"
        }
    }

    private static func escape(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00...0x1F: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}

// MARK: - RFC 4180 CSV parser

/// Minimal RFC 4180 CSV parser for data-driven `specly run --data <file.csv>`.
public enum CSVDataReader {
    public static func load(filePath: String) throws -> [[String: String]] {
        let url = URL(fileURLWithPath: (filePath as NSString).expandingTildeInPath)
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw CLIError(.io, "Could not read CSV file '\(filePath)': \(error.localizedDescription)")
        }
        return try parse(text)
    }

    public static func parse(_ raw: String) throws -> [[String: String]] {
        var content = raw
        if content.hasPrefix("\u{FEFF}") {
            content.removeFirst()
        }
        let rows = parseRows(content).filter { row in
            !(row.count == 1 && row[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        guard let headerRow = rows.first else {
            throw CLIError(.config, "CSV data file is empty (missing header row).")
        }
        let headers = headerRow.map { $0.trimmingCharacters(in: .whitespaces) }
        guard !headers.isEmpty, headers.allSatisfy({ !$0.isEmpty }) else {
            throw CLIError(.config, "CSV header row contains an empty column name.")
        }
        guard Set(headers).count == headers.count else {
            throw CLIError(.config, "CSV header row contains duplicate column names.")
        }

        var records: [[String: String]] = []
        for row in rows.dropFirst() {
            var dict: [String: String] = [:]
            for (index, key) in headers.enumerated() {
                dict[key] = index < row.count ? row[index] : ""
            }
            records.append(dict)
        }
        guard !records.isEmpty else {
            throw CLIError(.config, "CSV data file contains a header row but no data rows.")
        }
        return records
    }

    private static func parseRows(_ input: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(input)
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 2
                    } else {
                        inQuotes = false
                        i += 1
                    }
                } else {
                    field.append(c)
                    i += 1
                }
            } else {
                switch c {
                case "\"":
                    if field.isEmpty {
                        inQuotes = true
                    } else {
                        field.append(c)
                    }
                    i += 1
                case ",":
                    row.append(field)
                    field = ""
                    i += 1
                case "\r\n", "\r", "\n":
                    row.append(field)
                    field = ""
                    rows.append(row)
                    row = []
                    i += 1
                default:
                    field.append(c)
                    i += 1
                }
            }
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }
}

// MARK: - Latency percentiles (p50 / p95 / p99)

public struct LatencyStats: Sendable, Equatable {
    public let count: Int
    public let minMs: Double
    public let avgMs: Double
    public let p50Ms: Double
    public let p95Ms: Double
    public let p99Ms: Double
    public let maxMs: Double
    public let totalDurationMs: Double
    public let rps: Double
    public let errorRate: Double

    public static func compute(
        latenciesMs: [Double],
        totalRequests: Int,
        failedRequests: Int,
        totalDurationMs: Double
    ) -> LatencyStats {
        let sorted = latenciesMs.sorted()
        let count = sorted.count
        let minMs = sorted.first ?? 0
        let maxMs = sorted.last ?? 0
        let avgMs = count > 0 ? sorted.reduce(0, +) / Double(count) : 0
        let p50Ms = percentile(sorted, p: 0.50)
        let p95Ms = percentile(sorted, p: 0.95)
        let p99Ms = percentile(sorted, p: 0.99)
        let durationSec = max(totalDurationMs / 1000.0, 0.0001)
        let rps = totalRequests > 0 ? Double(totalRequests) / durationSec : 0
        let errorRate = totalRequests > 0 ? Double(failedRequests) / Double(totalRequests) : 0

        return LatencyStats(
            count: count,
            minMs: round2(minMs),
            avgMs: round2(avgMs),
            p50Ms: round2(p50Ms),
            p95Ms: round2(p95Ms),
            p99Ms: round2(p99Ms),
            maxMs: round2(maxMs),
            totalDurationMs: round2(totalDurationMs),
            rps: round2(rps),
            errorRate: round4(errorRate)
        )
    }

    /// Nearest-rank percentile over a sorted non-empty array (`p` in `0...1`).
    public static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let clamped = max(0, min(1, p))
        let rank = Int(ceil(clamped * Double(sorted.count)))
        let index = max(0, min(sorted.count - 1, rank - 1))
        return sorted[index]
    }

    private static func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }
    private static func round4(_ value: Double) -> Double { (value * 10000).rounded() / 10000 }

    public var jsonNode: JSONNode {
        .object(JSONObject([
            ("count", .int(count)),
            ("min_ms", .double(minMs)),
            ("avg_ms", .double(avgMs)),
            ("p50_ms", .double(p50Ms)),
            ("p95_ms", .double(p95Ms)),
            ("p99_ms", .double(p99Ms)),
            ("max_ms", .double(maxMs)),
            ("total_duration_ms", .double(totalDurationMs)),
            ("rps", .double(rps)),
            ("error_rate", .double(errorRate)),
        ]))
    }
}

// MARK: - Options

public struct CLIRunOptions: Sendable, Equatable {
    public var workspace: String?
    public var environment: String?
    public var identity: String?
    public var folder: String?
    public var endpoints: [String] = []
    public var dataFile: String?
    public var iterations: Int?
    public var concurrency: Int = 1
    public var output: CLIOutputFormat = .text
    public var runScripts: Bool = true
    public var validateSpec: Bool = true
    public var stopOnFailure: Bool = false
    public var allowProductionWrites: Bool = false
    public var useKeychain: Bool = true
    public var timeoutSeconds: Int = 30
    public var showHelp: Bool = false

    public init() {}

    public static func parse(_ arguments: [String]) throws -> CLIRunOptions {
        var options = CLIRunOptions()
        var idx = 0
        func requireValue(_ flag: String) throws -> String {
            guard idx + 1 < arguments.count else {
                throw CLIError(.usage, "Missing value for \(flag).")
            }
            idx += 1
            return arguments[idx]
        }

        while idx < arguments.count {
            let arg = arguments[idx]
            switch arg {
            case "-w", "--workspace":
                options.workspace = try requireValue(arg)
            case "-e", "--env", "--environment":
                options.environment = try requireValue(arg)
            case "-i", "--identity", "-a", "--as":
                options.identity = try requireValue(arg)
            case "-f", "--folder":
                options.folder = try requireValue(arg)
            case "--endpoint":
                options.endpoints.append(try requireValue(arg))
            case "-d", "--data":
                options.dataFile = try requireValue(arg)
            case "-n", "--iterations":
                let raw = try requireValue(arg)
                guard let value = Int(raw), value > 0 else {
                    throw CLIError(.usage, "Invalid --iterations value '\(raw)': expected a positive integer.")
                }
                options.iterations = value
            case "-c", "--concurrency":
                let raw = try requireValue(arg)
                guard let value = Int(raw), value > 0 else {
                    throw CLIError(.usage, "Invalid --concurrency value '\(raw)': expected a positive integer.")
                }
                options.concurrency = value
            case "-o", "--output":
                let raw = try requireValue(arg).lowercased()
                guard let format = CLIOutputFormat(rawValue: raw) else {
                    throw CLIError(.usage, "Invalid --output format '\(raw)': expected 'text' or 'json'.")
                }
                options.output = format
            case "--no-scripts":
                options.runScripts = false
            case "--no-spec", "--no-spec-check":
                options.validateSpec = false
            case "--bail", "--stop-on-failure":
                options.stopOnFailure = true
            case "--allow-prod-writes":
                options.allowProductionWrites = true
            case "--no-keychain":
                options.useKeychain = false
            case "--timeout":
                let raw = try requireValue(arg)
                guard let value = Int(raw), value > 0 else {
                    throw CLIError(.usage, "Invalid --timeout value '\(raw)': expected positive seconds.")
                }
                options.timeoutSeconds = value
            case "-h", "--help":
                options.showHelp = true
            default:
                if arg.hasPrefix("-") {
                    throw CLIError(.usage, "Unknown option '\(arg)'. Run 'specly run --help' for usage.")
                } else if options.workspace == nil {
                    options.workspace = arg
                } else {
                    throw CLIError(.usage, "Unexpected positional argument '\(arg)'.")
                }
            }
            idx += 1
        }
        return options
    }
}

public struct CLICheckOptions: Sendable, Equatable {
    public var workspace: String?
    public var specSource: String?
    public var environment: String?
    public var identity: String?
    public var folder: String?
    public var endpoints: [String] = []
    public var live: Bool = false
    public var failOnDrift: Bool = false
    public var strict: Bool = false
    public var output: CLIOutputFormat = .text
    public var allowProductionWrites: Bool = false
    public var useKeychain: Bool = true
    public var timeoutSeconds: Int = 30
    public var showHelp: Bool = false

    public init() {}

    public static func parse(_ arguments: [String]) throws -> CLICheckOptions {
        var options = CLICheckOptions()
        var idx = 0
        func requireValue(_ flag: String) throws -> String {
            guard idx + 1 < arguments.count else {
                throw CLIError(.usage, "Missing value for \(flag).")
            }
            idx += 1
            return arguments[idx]
        }

        while idx < arguments.count {
            let arg = arguments[idx]
            switch arg {
            case "-w", "--workspace":
                options.workspace = try requireValue(arg)
            case "-s", "--spec":
                options.specSource = try requireValue(arg)
            case "-e", "--env", "--environment":
                options.environment = try requireValue(arg)
            case "-i", "--identity", "-a", "--as":
                options.identity = try requireValue(arg)
            case "-f", "--folder":
                options.folder = try requireValue(arg)
            case "--endpoint":
                options.endpoints.append(try requireValue(arg))
            case "--live":
                options.live = true
            case "--fail-on-drift":
                options.failOnDrift = true
            case "--strict":
                options.strict = true
            case "-o", "--output":
                let raw = try requireValue(arg).lowercased()
                guard let format = CLIOutputFormat(rawValue: raw) else {
                    throw CLIError(.usage, "Invalid --output format '\(raw)': expected 'text' or 'json'.")
                }
                options.output = format
            case "--allow-prod-writes":
                options.allowProductionWrites = true
            case "--no-keychain":
                options.useKeychain = false
            case "--timeout":
                let raw = try requireValue(arg)
                guard let value = Int(raw), value > 0 else {
                    throw CLIError(.usage, "Invalid --timeout value '\(raw)': expected positive seconds.")
                }
                options.timeoutSeconds = value
            case "-h", "--help":
                options.showHelp = true
            default:
                if arg.hasPrefix("-") {
                    throw CLIError(.usage, "Unknown option '\(arg)'. Run 'specly check --help' for usage.")
                } else if options.workspace == nil {
                    options.workspace = arg
                } else {
                    throw CLIError(.usage, "Unexpected positional argument '\(arg)'.")
                }
            }
            idx += 1
        }
        return options
    }
}

// MARK: - Outcome & Runner

public struct CLICommandOutcome: Sendable, Equatable {
    public let exitCode: CLIExitCode
    public let stdout: String
    public let stderr: String

    public init(exitCode: CLIExitCode, stdout: String, stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Core runner for `specly run` and `specly check`, built directly on `WorkspaceEngine`
/// so auth sessions, QuickJS scripts, OpenAPI validation, ProductionWriteGuard, and secret
/// scrubbing match the MCP server identically.
public enum CLIRunner {
    public static let runFormat = "specly.run"
    public static let checkFormat = "specly.check"

    private struct WorkItem: Sendable {
        let index: Int
        let iteration: Int
        let endpoint: WorkspaceEngine.CollectionEndpointSummary
        let rowVariables: [String: String]
        let csvRowNumber: Int?
    }

    private struct ExecutedItem: Sendable {
        let index: Int
        let iteration: Int
        let endpoint: String
        let method: String
        let ok: Bool
        let status: Int?
        let durationMs: Double?
        let matchesSpec: Bool
        let findingCount: Int
        let scriptsPassed: Bool
        let findings: JSONNode?
        let scripts: JSONNode?
        let error: String?
        let csvRowNumber: Int?
        let redactedRow: [String: String]?
    }

    // MARK: - specly run

    public static func executeRun(
        _ options: CLIRunOptions,
        engine: WorkspaceEngine
    ) async -> CLICommandOutcome {
        do {
            guard let workspace = options.workspace, !workspace.isEmpty else {
                throw CLIError(.usage, "Missing workspace path. Usage: specly run <collection-dir> [options]")
            }

            let csvRows: [[String: String]]?
            if let dataFile = options.dataFile {
                csvRows = try CSVDataReader.load(filePath: dataFile)
            } else {
                csvRows = nil
            }

            let plan = try await engine.planCollectionRun(
                workspacePath: workspace,
                folder: options.folder,
                endpoints: options.endpoints.isEmpty ? nil : options.endpoints
            )
            guard !plan.endpoints.isEmpty else {
                throw CLIError(.config, "No endpoints matched the selected filter in collection '\(plan.collectionName)'.")
            }

            let iterationCount = options.iterations ?? csvRows?.count ?? 1
            var queue: [WorkItem] = []
            queue.reserveCapacity(iterationCount * plan.endpoints.count)
            var nextIndex = 0
            for iteration in 1...iterationCount {
                let rowVars: [String: String]
                let rowNumber: Int?
                if let csvRows, !csvRows.isEmpty {
                    let csvIdx = (iteration - 1) % csvRows.count
                    rowVars = csvRows[csvIdx]
                    rowNumber = csvIdx + 1
                } else {
                    rowVars = [:]
                    rowNumber = nil
                }
                for endpoint in plan.endpoints {
                    queue.append(WorkItem(
                        index: nextIndex,
                        iteration: iteration,
                        endpoint: endpoint,
                        rowVariables: rowVars,
                        csvRowNumber: rowNumber
                    ))
                    nextIndex += 1
                }
            }

            let startedAt = DispatchTime.now().uptimeNanoseconds
            let executed = try await executeWorkItems(
                queue,
                workspaceID: plan.workspaceID,
                options: options,
                engine: engine
            )
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000.0

            if Task.isCancelled {
                return interruptedOutcome(format: runFormat, output: options.output)
            }

            let sorted = executed.sorted { $0.index < $1.index }
            let passedCount = sorted.filter(\.ok).count
            let failedCount = sorted.count - passedCount
            let totalFindings = sorted.reduce(0) { $0 + $1.findingCount }
            let latencies = sorted.compactMap(\.durationMs)
            let stats = LatencyStats.compute(
                latenciesMs: latencies,
                totalRequests: sorted.count,
                failedRequests: failedCount,
                totalDurationMs: elapsedMs
            )

            let resultNodes: [JSONNode] = sorted.map { item in
                var fields: [(String, JSONNode)] = [
                    ("iteration", .int(item.iteration)),
                    ("endpoint", .string(item.endpoint)),
                    ("method", .string(item.method)),
                    ("ok", .bool(item.ok)),
                ]
                if let status = item.status { fields.append(("status", .int(status))) }
                if let ms = item.durationMs { fields.append(("duration_ms", .double((ms * 100).rounded() / 100))) }
                fields.append(("matches_spec", .bool(item.matchesSpec)))
                fields.append(("finding_count", .int(item.findingCount)))
                fields.append(("scripts_passed", .bool(item.scriptsPassed)))
                if let rowNum = item.csvRowNumber { fields.append(("csv_row", .int(rowNum))) }
                if let redacted = item.redactedRow, !redacted.isEmpty {
                    fields.append(("data", .object(JSONObject(redacted.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) }))))
                }
                if let findings = item.findings, item.findingCount > 0 { fields.append(("findings", findings)) }
                if let scripts = item.scripts, !item.scriptsPassed { fields.append(("scripts", scripts)) }
                if let err = item.error { fields.append(("error", .string(err))) }
                return .object(JSONObject(fields))
            }

            let dataNode = JSONNode.object(JSONObject([
                ("workspace", .string(plan.workspaceID)),
                ("collection", .string(plan.collectionName)),
                ("environment", options.environment.map(JSONNode.string) ?? .null),
                ("identity", options.identity.map(JSONNode.string) ?? .null),
                ("iterations", .int(iterationCount)),
                ("concurrency", .int(options.concurrency)),
                ("data_rows", csvRows.map { .int($0.count) } ?? .null),
                ("total", .int(sorted.count)),
                ("passed", .int(passedCount)),
                ("failed", .int(failedCount)),
                ("total_spec_findings", .int(totalFindings)),
                ("latency", stats.jsonNode),
                ("results", .array(resultNodes)),
            ]))

            let exitCode: CLIExitCode = failedCount == 0 ? .ok : .failed
            switch options.output {
            case .json:
                let envelope = CLIEnvelope.success(format: runFormat, data: dataNode)
                return CLICommandOutcome(exitCode: exitCode, stdout: CLIEnvelope.encodeJSON(envelope) + "\n")
            case .text:
                return CLICommandOutcome(
                    exitCode: exitCode,
                    stdout: renderRunText(
                        collection: plan.collectionName,
                        environment: options.environment,
                        iterations: iterationCount,
                        concurrency: options.concurrency,
                        items: sorted,
                        stats: stats,
                        passed: passedCount,
                        failed: failedCount,
                        findings: totalFindings
                    )
                )
            }
        } catch let err as CLIError {
            return errorOutcome(format: runFormat, output: options.output, error: err)
        } catch let err as MCPWorkspaceError {
            return errorOutcome(format: runFormat, output: options.output, error: mapWorkspaceError(err))
        } catch is CancellationError {
            return interruptedOutcome(format: runFormat, output: options.output)
        } catch {
            return errorOutcome(format: runFormat, output: options.output, error: CLIError(.internal, error.localizedDescription))
        }
    }

    private static func executeWorkItems(
        _ items: [WorkItem],
        workspaceID: String,
        options: CLIRunOptions,
        engine: WorkspaceEngine
    ) async throws -> [ExecutedItem] {
        let concurrency = max(1, min(options.concurrency, items.count))
        if concurrency == 1 {
            var results: [ExecutedItem] = []
            results.reserveCapacity(items.count)
            for item in items {
                if Task.isCancelled { break }
                let executed = await runOne(item, workspaceID: workspaceID, options: options, engine: engine)
                results.append(executed)
                if !executed.ok && options.stopOnFailure { break }
            }
            return results
        }

        // Bounded concurrent worker pool for load tests.
        let cursor = WorkCursor(items: items, stopOnFailure: options.stopOnFailure)
        return await withTaskGroup(of: [ExecutedItem].self) { group in
            for _ in 0..<concurrency {
                group.addTask {
                    var workerResults: [ExecutedItem] = []
                    while !Task.isCancelled, let item = await cursor.next() {
                        let executed = await runOne(item, workspaceID: workspaceID, options: options, engine: engine)
                        workerResults.append(executed)
                        if !executed.ok {
                            await cursor.noteFailure()
                        }
                    }
                    return workerResults
                }
            }
            var merged: [ExecutedItem] = []
            for await chunk in group {
                merged.append(contentsOf: chunk)
            }
            return merged
        }
    }

    private static func runOne(
        _ item: WorkItem,
        workspaceID: String,
        options: CLIRunOptions,
        engine: WorkspaceEngine
    ) async -> ExecutedItem {
        let redactedRow: [String: String]? = item.rowVariables.isEmpty ? nil : redactRowVariables(item.rowVariables)
        let started = DispatchTime.now().uptimeNanoseconds
        do {
            let outcome = try await engine.sendRequest(
                WorkspaceEngine.SendRequestInput(
                    workspace: workspaceID,
                    endpoint: item.endpoint.path,
                    environment: options.environment,
                    identity: options.identity,
                    variableOverrides: item.rowVariables,
                    runScripts: options.runScripts,
                    validateSpec: options.validateSpec,
                    maxBodyBytes: 1024
                )
            )
            let fallbackMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000.0
            let status = outcome["status"]?.intValue ?? 0
            let durationMs = outcome["duration_ms"]?.doubleValue ?? outcome["duration_ms"]?.intValue.map(Double.init) ?? fallbackMs
            let matchesSpec = outcome["spec_validation"]?["matches_spec"]?.boolValue ?? true
            let findingCount = outcome["spec_validation"]?["finding_count"]?.intValue ?? 0
            let scriptsPassed = outcome["scripts"]?["all_passed"]?.boolValue ?? true
            let ok = (200...399).contains(status) && matchesSpec && scriptsPassed

            return ExecutedItem(
                index: item.index,
                iteration: item.iteration,
                endpoint: item.endpoint.path,
                method: item.endpoint.method,
                ok: ok,
                status: status,
                durationMs: durationMs,
                matchesSpec: matchesSpec,
                findingCount: findingCount,
                scriptsPassed: scriptsPassed,
                findings: outcome["spec_validation"]?["findings"],
                scripts: outcome["scripts"],
                error: nil,
                csvRowNumber: item.csvRowNumber,
                redactedRow: redactedRow
            )
        } catch {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000.0
            let scrubbedError = scrubInlineSecrets(error.localizedDescription, variables: item.rowVariables)
            return ExecutedItem(
                index: item.index,
                iteration: item.iteration,
                endpoint: item.endpoint.path,
                method: item.endpoint.method,
                ok: false,
                status: nil,
                durationMs: elapsedMs,
                matchesSpec: false,
                findingCount: 0,
                scriptsPassed: false,
                findings: nil,
                scripts: nil,
                error: scrubbedError,
                csvRowNumber: item.csvRowNumber,
                redactedRow: redactedRow
            )
        }
    }

    // MARK: - specly check

    public static func executeCheck(
        _ options: CLICheckOptions,
        engine: WorkspaceEngine
    ) async -> CLICommandOutcome {
        do {
            guard let workspace = options.workspace, !workspace.isEmpty else {
                throw CLIError(.usage, "Missing workspace path. Usage: specly check <collection-dir|spec> [options]")
            }

            let drift = try await engine.checkSpecDrift(
                workspacePath: workspace,
                specSourceOverride: options.specSource
            )
            if Task.isCancelled {
                return interruptedOutcome(format: checkFormat, output: options.output)
            }

            let status = drift["status"]?.stringValue ?? "unknown"
            let removedCount = drift["diff"]?["removed"]?.arrayValue?.count ?? 0
            let unmappedCount = drift["collection_coverage"]?["unmapped_collection_requests"]?.arrayValue?.count ?? 0
            let missingCount = drift["collection_coverage"]?["spec_operations_missing_from_collection"]?.arrayValue?.count ?? 0

            var liveRunNode: JSONNode? = nil
            var liveFailed = 0
            var liveFindings = 0
            if options.live {
                let runResult = try await engine.runCollection(
                    workspacePath: workspace,
                    folder: options.folder,
                    endpoints: options.endpoints.isEmpty ? nil : options.endpoints,
                    environment: options.environment,
                    identity: options.identity,
                    runScripts: false,
                    validateSpec: true,
                    stopOnFailure: false
                )
                liveRunNode = runResult
                liveFailed = runResult["failed"]?.intValue ?? 0
                liveFindings = runResult["total_spec_findings"]?.intValue ?? 0
            }

            var failReasons: [String] = []
            if options.failOnDrift && status == "changed" {
                failReasons.append("OpenAPI spec changed from baseline.")
            }
            if options.strict && removedCount > 0 {
                failReasons.append("\(removedCount) operation(s) were removed from the OpenAPI spec.")
            }
            if options.strict && unmappedCount > 0 {
                failReasons.append("\(unmappedCount) collection request(s) do not match any OpenAPI operation.")
            }
            if options.strict && missingCount > 0 {
                failReasons.append("\(missingCount) OpenAPI operation(s) are missing from the collection.")
            }
            if options.live && (liveFailed > 0 || liveFindings > 0) {
                failReasons.append("Live contract check found \(liveFailed) failed request(s) and \(liveFindings) spec finding(s).")
            }

            let passed = failReasons.isEmpty
            var fields: [(String, JSONNode)] = [
                ("passed", .bool(passed)),
                ("drift", drift),
                ("fail_reasons", .array(failReasons.map(JSONNode.string))),
            ]
            if let liveRunNode {
                fields.append(("live_validation", liveRunNode))
            }
            let dataNode = JSONNode.object(JSONObject(fields))
            let exitCode: CLIExitCode = passed ? .ok : .failed

            switch options.output {
            case .json:
                let envelope = CLIEnvelope.success(format: checkFormat, data: dataNode)
                return CLICommandOutcome(exitCode: exitCode, stdout: CLIEnvelope.encodeJSON(envelope) + "\n")
            case .text:
                return CLICommandOutcome(
                    exitCode: exitCode,
                    stdout: renderCheckText(
                        drift: drift,
                        liveRun: liveRunNode,
                        passed: passed,
                        failReasons: failReasons
                    )
                )
            }
        } catch let err as CLIError {
            return errorOutcome(format: checkFormat, output: options.output, error: err)
        } catch let err as MCPWorkspaceError {
            return errorOutcome(format: checkFormat, output: options.output, error: mapWorkspaceError(err))
        } catch is CancellationError {
            return interruptedOutcome(format: checkFormat, output: options.output)
        } catch {
            return errorOutcome(format: checkFormat, output: options.output, error: CLIError(.internal, error.localizedDescription))
        }
    }

    // MARK: - Formatting & Error Mapping

    private static func mapWorkspaceError(_ error: MCPWorkspaceError) -> CLIError {
        switch error {
        case .noWorkspace(let msg), .invalidArguments(let msg):
            return CLIError(.usage, msg, exitCode: .usageOrConfig)
        case .collectionLoadFailed(let msg), .environmentNotFound(let msg), .identityNotFound(let msg), .endpointNotFound(let msg):
            return CLIError(.config, msg, exitCode: .usageOrConfig)
        case .specLoadFailed(let msg):
            return CLIError(.config, msg, exitCode: .usageOrConfig)
        case .productionWriteBlocked(let msg):
            return CLIError(.productionGuard, msg, exitCode: .failed)
        }
    }

    public static func errorOutcome(format: String, output: CLIOutputFormat, error: CLIError) -> CLICommandOutcome {
        switch output {
        case .json:
            let envelope = CLIEnvelope.failure(format: format, kind: error.kind, message: error.message)
            return CLICommandOutcome(exitCode: error.exitCode, stdout: CLIEnvelope.encodeJSON(envelope) + "\n")
        case .text:
            return CLICommandOutcome(exitCode: error.exitCode, stdout: "", stderr: "error [\(error.kind.rawValue)]: \(error.message)\n")
        }
    }

    public static func interruptedOutcome(format: String, output: CLIOutputFormat) -> CLICommandOutcome {
        errorOutcome(format: format, output: output, error: CLIError(.interrupted, "Interrupted by signal (SIGINT).", exitCode: .interrupted))
    }

    private static func redactRowVariables(_ row: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in row {
            out[key] = ScriptSecretRedaction.isSecretLike(key) ? "[REDACTED]" : value
        }
        return out
    }

    private static func scrubInlineSecrets(_ text: String, variables: [String: String]) -> String {
        var out = text
        for (key, value) in variables where ScriptSecretRedaction.isSecretLike(key) && value.count >= 4 {
            out = out.replacingOccurrences(of: value, with: "[REDACTED]")
        }
        return out
    }

    private static func renderRunText(
        collection: String,
        environment: String?,
        iterations: Int,
        concurrency: Int,
        items: [ExecutedItem],
        stats: LatencyStats,
        passed: Int,
        failed: Int,
        findings: Int
    ) -> String {
        var lines: [String] = []
        let envPart = environment.map { " · env=\($0)" } ?? ""
        lines.append("specly run · \(collection)\(envPart) · iterations=\(iterations) · concurrency=\(concurrency)")
        lines.append("")
        for item in items {
            let mark = item.ok ? "PASS" : "FAIL"
            let statusPart = item.status.map { "\($0)" } ?? "ERR"
            let msPart = item.durationMs.map { String(format: "%.1f ms", $0) } ?? "-"
            let rowPart = item.csvRowNumber.map { " [row \($0)]" } ?? ""
            let specPart = item.findingCount > 0 ? " · \(item.findingCount) spec finding(s)" : ""
            let errPart = item.error.map { " · \($0)" } ?? ""
            lines.append("  [\(mark)] \(item.method) \(item.endpoint)\(rowPart) → \(statusPart) (\(msPart))\(specPart)\(errPart)")
        }
        lines.append("")
        lines.append("Summary: \(passed)/\(items.count) passed, \(failed) failed, \(findings) spec finding(s)")
        lines.append(String(
            format: "Latency: min=%.1f ms  avg=%.1f ms  p50=%.1f ms  p95=%.1f ms  p99=%.1f ms  max=%.1f ms  rps=%.1f",
            stats.minMs, stats.avgMs, stats.p50Ms, stats.p95Ms, stats.p99Ms, stats.maxMs, stats.rps
        ))
        return lines.joined(separator: "\n") + "\n"
    }

    private static func renderCheckText(
        drift: JSONNode,
        liveRun: JSONNode?,
        passed: Bool,
        failReasons: [String]
    ) -> String {
        var lines: [String] = []
        let source = drift["spec_source"]?.stringValue ?? "-"
        let status = drift["status"]?.stringValue ?? "unknown"
        lines.append("specly check · \(source) · status=\(status)")
        if let cov = drift["collection_coverage"] {
            let reqs = cov["collection_requests"]?.intValue ?? 0
            let matched = cov["matched_operations"]?.intValue ?? 0
            let ops = cov["spec_operations"]?.intValue ?? 0
            let unmapped = cov["unmapped_collection_requests"]?.arrayValue?.count ?? 0
            let missing = cov["spec_operations_missing_from_collection"]?.arrayValue?.count ?? 0
            lines.append("Coverage: \(matched)/\(ops) spec operations covered by \(reqs) collection request(s) (\(unmapped) unmapped, \(missing) missing)")
        }
        if let liveRun {
            let p = liveRun["passed"]?.intValue ?? 0
            let t = liveRun["total"]?.intValue ?? 0
            let f = liveRun["total_spec_findings"]?.intValue ?? 0
            lines.append("Live contract check: \(p)/\(t) passed, \(f) spec finding(s)")
        }
        if passed {
            lines.append("Result: PASS")
        } else {
            lines.append("Result: FAIL")
            for reason in failReasons {
                lines.append("  - \(reason)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

private actor WorkCursor<Item: Sendable> {
    private let items: [Item]
    private let stopOnFailure: Bool
    private var offset = 0
    private var stopped = false

    init(items: [Item], stopOnFailure: Bool) {
        self.items = items
        self.stopOnFailure = stopOnFailure
    }

    func next() -> Item? {
        guard !stopped, offset < items.count else { return nil }
        let item = items[offset]
        offset += 1
        return item
    }

    func noteFailure() {
        if stopOnFailure { stopped = true }
    }
}
