import Foundation
import SpeclyAuth
import SpeclyCore
import SpeclyHTTP
import SpeclyOpenAPI
import SpeclyRunner
import SpeclyScript

/// Configuration for `WorkspaceEngine` and `SpeclyMCPServer`.
public struct MCPServerConfig: Sendable {
    /// Default collection directory or OpenAPI file/URL. Tool calls may override this via `workspace`.
    public var defaultWorkspace: String?
    /// When false (the default), state-mutating methods (POST/PUT/PATCH/DELETE) against production are blocked.
    public var allowProductionWrites: Bool
    /// Default cap on response bodies returned to AI agents (keeps tool responses token-friendly).
    public var defaultMaxBodyBytes: Int
    /// Request timeout for HTTP sends.
    public var requestTimeout: Duration

    public init(
        defaultWorkspace: String? = nil,
        allowProductionWrites: Bool = false,
        defaultMaxBodyBytes: Int = 8192,
        requestTimeout: Duration = .seconds(30)
    ) {
        self.defaultWorkspace = defaultWorkspace
        self.allowProductionWrites = allowProductionWrites
        self.defaultMaxBodyBytes = max(256, defaultMaxBodyBytes)
        self.requestTimeout = requestTimeout
    }
}

/// Errors produced while loading workspaces or executing MCP tool calls.
public enum MCPWorkspaceError: Error, LocalizedError, Sendable {
    case noWorkspace(String)
    case collectionLoadFailed(String)
    case specLoadFailed(String)
    case endpointNotFound(String)
    case environmentNotFound(String)
    case identityNotFound(String)
    case productionWriteBlocked(String)
    case invalidArguments(String)

    public var errorDescription: String? {
        switch self {
        case .noWorkspace(let msg): msg
        case .collectionLoadFailed(let msg): msg
        case .specLoadFailed(let msg): msg
        case .endpointNotFound(let msg): msg
        case .environmentNotFound(let msg): msg
        case .identityNotFound(let msg): msg
        case .productionWriteBlocked(let msg): msg
        case .invalidArguments(let msg): msg
        }
    }
}

/// A flattened saved request inside a Specly collection.
struct FlattenedRequest: Sendable {
    var path: String
    var folderPath: String
    var request: Request
    var folders: [Folder]
}

/// Cached state for one workspace (collection folder or standalone OpenAPI spec).
struct LoadedWorkspace: Sendable {
    var identifier: String
    var rootDirectory: URL?
    var collection: SpeclyCollection?
    var specSource: SpecSource?
    var parsedSpec: ParsedSpec?
    var validator: ResponseValidator?
    var specValidators: SpecValidators?
    var baseURLs: [String]
}

/// Orchestrates collections, OpenAPI specs, authenticated HTTP sends, scripts, captures,
/// secret redaction, and production write guards for Specly MCP.
public actor WorkspaceEngine {
    public let config: MCPServerConfig
    private let transport: any HTTPTransport
    private let secrets: any SecretStore
    private let scriptRunner: ScriptRunner

    private var workspaces: [String: LoadedWorkspace] = [:]
    private var authSessions: [AuthSessionKey: AuthSession] = [:]
    private var runVariablesByWorkspace: [String: RunVariables] = [:]

    public init(
        config: MCPServerConfig = MCPServerConfig(),
        transport: any HTTPTransport = NIOHTTPTransport(),
        secrets: any SecretStore = EnvironmentSecretStore(),
        scriptRunner: ScriptRunner = ScriptRunner()
    ) {
        self.config = config
        self.transport = transport
        self.secrets = secrets
        self.scriptRunner = scriptRunner
    }

    // MARK: - Tool 1: inspect_workspace

    public func inspectWorkspace(workspacePath: String?) async throws -> JSONNode {
        let ws = try await resolveWorkspace(workspacePath, forceReloadCollection: true)

        var members: [(String, JSONNode)] = [
            ("workspace", .string(ws.identifier)),
            ("allow_production_writes", .bool(config.allowProductionWrites)),
        ]

        if let collection = ws.collection {
            let flat = flattenRequests(collection)
            members.append(("kind", .string("collection")))
            members.append(("name", .string(collection.name)))
            if let desc = collection.description, !desc.isEmpty {
                members.append(("description", .string(desc)))
            }
            members.append(("collection_id", .string(collection.secretScope)))
            members.append(("format", .int(collection.format)))
            members.append(("request_count", .int(flat.count)))
            members.append(("auth_type", .string(collection.auth.typeName)))

            let envNodes: [JSONNode] = collection.environments.map { env in
                let baseVar = env.variables.first { $0.name.lowercased() == "baseurl" || $0.name.lowercased() == "base_url" }?.value
                let classification = ProductionWriteGuard.classify(environmentName: env.name, url: baseVar)
                let idNodes: [JSONNode] = env.identities.map { id in
                    .object(JSONObject([
                        ("name", .string(id.name)),
                        ("secret_variables", .array(id.variables.filter(\.secret).map { .string($0.name) })),
                        ("plain_variables", .array(id.variables.filter { !$0.secret }.map { .string($0.name) })),
                    ]))
                }
                var envFields: [(String, JSONNode)] = [
                    ("name", .string(env.name)),
                    ("classification", .string(classification.rawValue)),
                    ("secret_variables", .array(env.variables.filter(\.secret).map { .string($0.name) })),
                    ("plain_variables", .array(env.variables.filter { !$0.secret }.map { .string($0.name) })),
                    ("identities", .array(idNodes)),
                ]
                if let defId = env.defaultIdentity {
                    envFields.append(("default_identity", .string(defId)))
                }
                return .object(JSONObject(envFields))
            }
            members.append(("environments", .array(envNodes)))
        } else {
            members.append(("kind", .string("openapi")))
        }

        if let parsed = ws.parsedSpec {
            var specFields: [(String, JSONNode)] = [
                ("title", .string(parsed.spec.title)),
                ("version", .string(parsed.spec.version)),
                ("format", .string(parsed.spec.format.rawValue)),
                ("declared_version", .string(parsed.spec.declaredVersion)),
                ("operation_count", .int(parsed.spec.operations.count)),
                ("servers", .array(ws.baseURLs.map { .string($0) })),
                ("tags", .array(parsed.spec.tags.map { .string($0.name) })),
            ]
            if let source = ws.specSource {
                specFields.append(("source", .string(Self.describeSource(source))))
            }
            if let hash = ws.specValidators?.contentHash {
                specFields.append(("sha256", .string(hash)))
            }
            members.append(("openapi", .object(JSONObject(specFields))))
        } else {
            members.append(("openapi", .null))
        }

        return .object(JSONObject(members))
    }

    // MARK: - Tool 2: list_endpoints

    public func listEndpoints(
        workspacePath: String?,
        folder: String? = nil,
        method: String? = nil,
        tag: String? = nil,
        query: String? = nil
    ) async throws -> JSONNode {
        let ws = try await resolveWorkspace(workspacePath, forceReloadCollection: true)
        let methodFilter = method?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let folderFilter = folder?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tagFilter = tag?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let queryFilter = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var items: [JSONNode] = []

        if let collection = ws.collection {
            let flat = flattenRequests(collection)
            for entry in flat {
                if let methodFilter, !methodFilter.isEmpty, entry.request.method.uppercased() != methodFilter {
                    continue
                }
                if let folderFilter, !folderFilter.isEmpty {
                    let fp = entry.folderPath.lowercased()
                    if fp != folderFilter && !fp.hasPrefix(folderFilter + "/") { continue }
                }
                let matchedOp = ws.parsedSpec.flatMap { Self.matchOperation(method: entry.request.method, urlOrPath: entry.request.url, in: $0.spec, baseURLs: ws.baseURLs) }
                if let tagFilter, !tagFilter.isEmpty {
                    let opTags = matchedOp?.tags.map { $0.lowercased() } ?? []
                    if !opTags.contains(tagFilter) && entry.folderPath.lowercased() != tagFilter { continue }
                }
                if let queryFilter, !queryFilter.isEmpty {
                    let haystack = [
                        entry.path,
                        entry.request.name,
                        entry.request.method,
                        entry.request.url,
                        entry.request.description ?? "",
                        matchedOp?.operationId ?? "",
                        matchedOp?.summary ?? "",
                    ].joined(separator: " ").lowercased()
                    if !haystack.contains(queryFilter) { continue }
                }
                let effectiveAuth = VariableResolver.effectiveAuth(request: entry.request, folders: entry.folders, collection: collection)
                var fields: [(String, JSONNode)] = [
                    ("id", .string(entry.path)),
                    ("source", .string("collection")),
                    ("name", .string(entry.request.name)),
                    ("folder", .string(entry.folderPath)),
                    ("method", .string(entry.request.method.uppercased())),
                    ("url", .string(BugReportExport.redactURL(entry.request.url))),
                    ("auth", .string(effectiveAuth.typeName)),
                    ("body_type", .string(entry.request.body.typeName)),
                    ("has_captures", .bool(!entry.request.captures.isEmpty)),
                    ("enabled_scripts", .int(entry.request.scripts.filter(\.enabled).count)),
                ]
                if let desc = entry.request.description, !desc.isEmpty {
                    fields.append(("description", .string(desc)))
                }
                if let op = matchedOp {
                    fields.append(("openapi_operation", .string("\(op.method.rawValue.uppercased()) \(op.path)")))
                    if let opId = op.operationId { fields.append(("operation_id", .string(opId))) }
                    if !op.tags.isEmpty { fields.append(("tags", .array(op.tags.map { .string($0) }))) }
                }
                items.append(.object(JSONObject(fields)))
            }
        } else if let parsed = ws.parsedSpec {
            for op in parsed.spec.operations {
                let upper = op.method.rawValue.uppercased()
                if let methodFilter, !methodFilter.isEmpty, upper != methodFilter { continue }
                if let tagFilter, !tagFilter.isEmpty, !op.tags.map({ $0.lowercased() }).contains(tagFilter) { continue }
                if let folderFilter, !folderFilter.isEmpty, !op.tags.map({ $0.lowercased() }).contains(folderFilter) { continue }
                if let queryFilter, !queryFilter.isEmpty {
                    let haystack = [
                        upper, op.path, op.operationId ?? "", op.summary ?? "", op.description ?? "", op.tags.joined(separator: " "),
                    ].joined(separator: " ").lowercased()
                    if !haystack.contains(queryFilter) { continue }
                }
                var fields: [(String, JSONNode)] = [
                    ("id", .string("\(upper) \(op.path)")),
                    ("source", .string("openapi")),
                    ("method", .string(upper)),
                    ("path", .string(op.path)),
                    ("tags", .array(op.tags.map { .string($0) })),
                    ("deprecated", .bool(op.deprecated)),
                    ("response_statuses", .array(op.responses.map { .string($0.status) })),
                ]
                if let opId = op.operationId { fields.append(("operation_id", .string(opId))) }
                if let summary = op.summary, !summary.isEmpty { fields.append(("summary", .string(summary))) }
                items.append(.object(JSONObject(fields)))
            }
        }

        return .object(JSONObject([
            ("workspace", .string(ws.identifier)),
            ("count", .int(items.count)),
            ("endpoints", .array(items)),
        ]))
    }

    // MARK: - Tool 3: get_endpoint

    public func getEndpoint(workspacePath: String?, endpoint: String) async throws -> JSONNode {
        let ws = try await resolveWorkspace(workspacePath, forceReloadCollection: true)
        let target = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            throw MCPWorkspaceError.invalidArguments("Missing required argument 'endpoint'.")
        }

        var members: [(String, JSONNode)] = [
            ("workspace", .string(ws.identifier)),
            ("endpoint", .string(target)),
        ]

        var matchedOp: APIOperation?

        if let collection = ws.collection, let found = findCollectionRequest(target, in: collection) {
            let req = found.request
            let effectiveAuth = VariableResolver.effectiveAuth(request: req, folders: found.folders, collection: collection)
            let redactedHeaders: [JSONNode] = req.headers.map { param in
                let redacted = BugReportExport.redactHeader(HTTPHeader(param.name, param.value))
                return .object(JSONObject([
                    ("name", .string(redacted.name)),
                    ("value", .string(redacted.value)),
                    ("enabled", .bool(param.enabled)),
                ]))
            }
            let queryNodes: [JSONNode] = req.query.map { param in
                .object(JSONObject([
                    ("name", .string(param.name)),
                    ("value", .string(param.value)),
                    ("enabled", .bool(param.enabled)),
                ]))
            }

            var reqFields: [(String, JSONNode)] = [
                ("path", .string(found.path)),
                ("name", .string(req.name)),
                ("folder", .string(found.folderPath)),
                ("method", .string(req.method.uppercased())),
                ("url", .string(BugReportExport.redactURL(req.url))),
                ("auth_type", .string(effectiveAuth.typeName)),
                ("query", .array(queryNodes)),
                ("headers", .array(redactedHeaders)),
                ("body_type", .string(req.body.typeName)),
                ("variables", .array(req.variables.map { .object(JSONObject([("name", .string($0.name)), ("value", .string($0.value))])) })),
                ("captures", .array(req.captures.map { c in
                    .object(JSONObject([
                        ("name", .string(c.name)),
                        ("scope", .string(c.scope.rawValue)),
                        ("secret", .bool(c.secret)),
                        ("enabled", .bool(c.enabled)),
                    ]))
                })),
                ("scripts", .array(req.scripts.map { s in
                    .object(JSONObject([
                        ("listen", .string(s.listen.rawValue)),
                        ("enabled", .bool(s.enabled)),
                        ("lines", .int(s.exec.count)),
                    ]))
                })),
            ]
            if let desc = req.description, !desc.isEmpty {
                reqFields.append(("description", .string(desc)))
            }
            if let bodyPreview = Self.redactedBodyPreview(req.body, secrets: []) {
                reqFields.append(("body", .string(bodyPreview)))
            }
            members.append(("request", .object(JSONObject(reqFields))))

            if let parsed = ws.parsedSpec {
                matchedOp = Self.matchOperation(method: req.method, urlOrPath: req.url, in: parsed.spec, baseURLs: ws.baseURLs)
            }
        } else if let parsed = ws.parsedSpec {
            matchedOp = Self.findOperationByIdentifier(target, in: parsed.spec)
            if matchedOp == nil {
                throw MCPWorkspaceError.endpointNotFound("Endpoint '\(target)' was not found in the OpenAPI spec.")
            }
        } else {
            throw MCPWorkspaceError.endpointNotFound("Endpoint '\(target)' was not found in workspace '\(ws.identifier)'.")
        }

        if let op = matchedOp {
            let paramNodes: [JSONNode] = op.parameters.map { p in
                var pFields: [(String, JSONNode)] = [
                    ("name", .string(p.name)),
                    ("in", .string(p.location.rawValue)),
                    ("required", .bool(p.required)),
                ]
                if let desc = p.description, !desc.isEmpty { pFields.append(("description", .string(desc))) }
                if let types = p.schema?.types, !types.isEmpty { pFields.append(("type", .string(types.joined(separator: " | ")))) }
                if let fmt = p.schema?.format { pFields.append(("format", .string(fmt))) }
                return .object(JSONObject(pFields))
            }
            let responseNodes: [JSONNode] = op.responses.map { r in
                .object(JSONObject([
                    ("status", .string(r.status)),
                    ("media_types", .array(r.content.map { .string($0.mediaType) })),
                ]))
            }
            var opFields: [(String, JSONNode)] = [
                ("method", .string(op.method.rawValue.uppercased())),
                ("path", .string(op.path)),
                ("tags", .array(op.tags.map { .string($0) })),
                ("deprecated", .bool(op.deprecated)),
                ("parameters", .array(paramNodes)),
                ("responses", .array(responseNodes)),
                ("pointer", .string(op.pointer)),
            ]
            if let opId = op.operationId { opFields.append(("operation_id", .string(opId))) }
            if let summary = op.summary, !summary.isEmpty { opFields.append(("summary", .string(summary))) }
            if let desc = op.description, !desc.isEmpty { opFields.append(("description", .string(desc))) }
            if let reqBody = op.requestBody {
                opFields.append(("request_body", .object(JSONObject([
                    ("required", .bool(reqBody.required)),
                    ("media_types", .array(reqBody.content.map { .string($0.mediaType) })),
                ]))))
            }
            members.append(("openapi_operation", .object(JSONObject(opFields))))
        }

        return .object(JSONObject(members))
    }

    // MARK: - Tool 4: send_request

    public struct SendRequestInput: Sendable {
        public var workspace: String?
        /// Collection request path (e.g. "users/get-user") or OpenAPI operation id ("GET /users/{id}").
        public var endpoint: String?
        /// Ad-hoc HTTP method (required if `endpoint` is omitted).
        public var method: String?
        /// Ad-hoc URL or path relative to server base URL (required if `endpoint` is omitted).
        public var url: String?
        public var environment: String?
        public var identity: String?
        public var queryOverrides: [String: String]
        public var headerOverrides: [String: String]
        public var bodyOverride: String?
        public var variableOverrides: [String: String]
        public var runScripts: Bool
        public var validateSpec: Bool
        public var maxBodyBytes: Int?

        public init(
            workspace: String? = nil,
            endpoint: String? = nil,
            method: String? = nil,
            url: String? = nil,
            environment: String? = nil,
            identity: String? = nil,
            queryOverrides: [String: String] = [:],
            headerOverrides: [String: String] = [:],
            bodyOverride: String? = nil,
            variableOverrides: [String: String] = [:],
            runScripts: Bool = true,
            validateSpec: Bool = true,
            maxBodyBytes: Int? = nil
        ) {
            self.workspace = workspace
            self.endpoint = endpoint
            self.method = method
            self.url = url
            self.environment = environment
            self.identity = identity
            self.queryOverrides = queryOverrides
            self.headerOverrides = headerOverrides
            self.bodyOverride = bodyOverride
            self.variableOverrides = variableOverrides
            self.runScripts = runScripts
            self.validateSpec = validateSpec
            self.maxBodyBytes = maxBodyBytes
        }
    }

    public func sendRequest(_ input: SendRequestInput) async throws -> JSONNode {
        let ws = try await resolveWorkspace(input.workspace, forceReloadCollection: true)
        return try await executeSingleRequest(ws: ws, input: input)
    }

    // MARK: - Tool 5: check_spec_drift

    public func checkSpecDrift(workspacePath: String?, specSourceOverride: String? = nil) async throws -> JSONNode {
        var ws = try await resolveWorkspace(workspacePath, forceReloadCollection: true)

        let sourceToCheck: SpecSource
        if let override = specSourceOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            sourceToCheck = try Self.parseSpecSource(override, relativeTo: ws.rootDirectory)
        } else if let existing = ws.specSource {
            sourceToCheck = existing
        } else {
            throw MCPWorkspaceError.specLoadFailed("No OpenAPI spec is linked to this workspace. Pass 'spec_source' (file path or URL) or add 'openapi:' to collection.yaml.")
        }

        let fetcher = MCPSpecFetcher(transport: transport)
        let refetcher = SpecRefetcher(fetcher: fetcher)

        var members: [(String, JSONNode)] = [
            ("workspace", .string(ws.identifier)),
            ("spec_source", .string(Self.describeSource(sourceToCheck))),
        ]

        var currentParsed: ParsedSpec? = ws.parsedSpec

        if let previous = ws.parsedSpec {
            let outcome = await refetcher.refetch(sourceToCheck, previous: previous, validators: ws.specValidators)
            switch outcome {
            case .unchanged(_, let validators):
                ws.specValidators = validators
                workspaces[ws.identifier] = ws
                members.append(("status", .string("in_sync")))
                members.append(("sha256", .string(validators.contentHash)))
                members.append(("diff", Self.encodeSpecDiff(SpecDiff())))

            case .changed(let updated, let diff, _, let validators):
                ws.parsedSpec = updated
                ws.validator = ResponseValidator(updated)
                ws.specValidators = validators
                ws.specSource = sourceToCheck
                workspaces[ws.identifier] = ws
                currentParsed = updated
                members.append(("status", .string(diff.isEmpty ? "in_sync" : "changed")))
                members.append(("sha256", .string(validators.contentHash)))
                members.append(("diff", Self.encodeSpecDiff(diff)))

            case .failed(let failure):
                throw MCPWorkspaceError.specLoadFailed("Spec refetch failed (\(failure.kind.rawValue)): \(failure.reason)")
            }
        } else {
            let (parsed, validators) = try await loadSpec(from: sourceToCheck)
            ws.parsedSpec = parsed
            ws.validator = ResponseValidator(parsed)
            ws.specValidators = validators
            ws.specSource = sourceToCheck
            workspaces[ws.identifier] = ws
            currentParsed = parsed
            members.append(("status", .string("loaded")))
            members.append(("sha256", .string(validators.contentHash)))
            members.append(("diff", Self.encodeSpecDiff(SpecDiff())))
        }

        // Also report collection coverage against the current OpenAPI spec when a collection is present.
        if let collection = ws.collection, let parsed = currentParsed {
            let flat = flattenRequests(collection)
            var matchedOperations = Set<String>()
            var unmappedRequests: [JSONNode] = []

            for entry in flat {
                if let op = Self.matchOperation(method: entry.request.method, urlOrPath: entry.request.url, in: parsed.spec, baseURLs: ws.baseURLs) {
                    matchedOperations.insert("\(op.method.rawValue.uppercased()) \(op.path)")
                } else {
                    unmappedRequests.append(.object(JSONObject([
                        ("endpoint", .string(entry.path)),
                        ("method", .string(entry.request.method.uppercased())),
                        ("url", .string(BugReportExport.redactURL(entry.request.url))),
                    ])))
                }
            }

            let missingFromCollection: [JSONNode] = parsed.spec.operations.compactMap { op in
                let key = "\(op.method.rawValue.uppercased()) \(op.path)"
                guard !matchedOperations.contains(key) else { return nil }
                return .object(JSONObject([
                    ("method", .string(op.method.rawValue.uppercased())),
                    ("path", .string(op.path)),
                    ("operation_id", op.operationId.map(JSONNode.string) ?? .null),
                ]))
            }

            members.append(("collection_coverage", .object(JSONObject([
                ("collection_requests", .int(flat.count)),
                ("matched_operations", .int(matchedOperations.count)),
                ("spec_operations", .int(parsed.spec.operations.count)),
                ("unmapped_collection_requests", .array(unmappedRequests)),
                ("spec_operations_missing_from_collection", .array(missingFromCollection)),
            ]))))
        }

        return .object(JSONObject(members))
    }

    // MARK: - Tool 6: run_collection

    public func runCollection(
        workspacePath: String?,
        folder: String? = nil,
        endpoints: [String]? = nil,
        environment: String? = nil,
        identity: String? = nil,
        runScripts: Bool = true,
        validateSpec: Bool = true,
        stopOnFailure: Bool = false
    ) async throws -> JSONNode {
        let ws = try await resolveWorkspace(workspacePath, forceReloadCollection: true)
        guard let collection = ws.collection else {
            throw MCPWorkspaceError.collectionLoadFailed("Workspace '\(ws.identifier)' is an OpenAPI spec without a saved collection. Use send_request to call individual operations.")
        }

        let target: CollectionRunTarget
        if let endpoints, !endpoints.isEmpty {
            target = .requests(endpoints)
        } else if let folder, !folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            target = .folder(folder)
        } else {
            target = .all
        }

        let timeoutSeconds = Double(config.requestTimeout.components.seconds)
            + Double(config.requestTimeout.components.attoseconds) / 1e18
        let options = CollectionRunOptions(
            target: target,
            environment: environment,
            identity: identity,
            iterations: 1,
            delayMs: 0,
            stopOnFailure: stopOnFailure,
            runScripts: runScripts,
            validateSpec: validateSpec,
            allowProductionWrites: config.allowProductionWrites,
            requestTimeoutSeconds: max(1, timeoutSeconds),
            maxBodyBytes: 1024,
            fileRootPath: ws.rootDirectory?.path
        )

        let runner = CollectionRunner(
            transport: transport,
            secrets: secrets,
            scriptRunner: scriptRunner
        )
        let initialRunVars = runVariablesByWorkspace[ws.identifier] ?? RunVariables()
        let report: CollectionRunReport
        let updatedRunVars: RunVariables
        do {
            (report, updatedRunVars) = try await runner.runWithVariables(
                collection: collection,
                parsedSpec: ws.parsedSpec,
                baseURLs: ws.baseURLs,
                options: options,
                initialRunVariables: initialRunVars
            )
        } catch let err as CollectionRunnerError {
            switch err {
            case .environmentNotFound(let msg):
                throw MCPWorkspaceError.environmentNotFound(msg)
            case .identityNotFound(let msg):
                throw MCPWorkspaceError.identityNotFound(msg)
            case .noRequestsMatched:
                return .object(JSONObject([
                    ("workspace", .string(ws.identifier)),
                    ("collection", .string(collection.name)),
                    ("environment", environment.map(JSONNode.string) ?? .null),
                    ("identity", identity.map(JSONNode.string) ?? .null),
                    ("total", .int(0)),
                    ("passed", .int(0)),
                    ("failed", .int(0)),
                    ("total_spec_findings", .int(0)),
                    ("results", .array([])),
                ]))
            default:
                throw MCPWorkspaceError.collectionLoadFailed(err.localizedDescription)
            }
        }
        runVariablesByWorkspace[ws.identifier] = updatedRunVars

        let results: [JSONNode] = report.results.map { item in
            if let error = item.error, item.status == nil {
                return .object(JSONObject([
                    ("endpoint", .string(item.endpoint)),
                    ("method", .string(item.method)),
                    ("ok", .bool(false)),
                    ("error", .string(error)),
                ]))
            }
            let matchesSpec = item.specValidation?.matchesSpec ?? true
            let findingCount = item.specValidation?.findings.count ?? 0
            let scriptsPassed = item.scripts?.allPassed ?? true
            var row: [(String, JSONNode)] = [
                ("endpoint", .string(item.endpoint)),
                ("method", .string(item.method)),
                ("ok", .bool(item.passed)),
                ("status", .int(item.status ?? 0)),
                ("duration_ms", .int(item.durationMs)),
                ("matches_spec", .bool(matchesSpec)),
                ("finding_count", .int(findingCount)),
                ("scripts_passed", .bool(scriptsPassed)),
            ]
            if let spec = item.specValidation, !spec.findings.isEmpty {
                let findingNodes: [JSONNode] = spec.findings.map { f in
                    var fFields: [(String, JSONNode)] = [
                        ("pointer", .string(f.pointer)),
                        ("rule", .string(f.rule)),
                        ("message", .string(f.message)),
                    ]
                    if let sp = f.schemaPointer { fFields.append(("schema_pointer", .string(sp))) }
                    return .object(JSONObject(fFields))
                }
                row.append(("findings", .array(findingNodes)))
            }
            if !scriptsPassed, let scripts = item.scripts {
                row.append(("scripts", .object(JSONObject([
                    ("all_passed", .bool(scripts.allPassed)),
                    ("passed_count", .int(scripts.passedCount)),
                    ("failed_count", .int(scripts.failedCount)),
                    ("script_error", scripts.scriptError.map(JSONNode.string) ?? .null),
                    ("tests", .array(scripts.tests.map { t in
                        .object(JSONObject([
                            ("name", .string(t.name)),
                            ("passed", .bool(t.passed)),
                            ("error", t.error.map(JSONNode.string) ?? .null),
                        ]))
                    })),
                    ("logs", .array(scripts.logs.map { l in
                        .object(JSONObject([
                            ("level", .string(l.level)),
                            ("message", .string(l.message)),
                        ]))
                    })),
                ]))))
            }
            return .object(JSONObject(row))
        }

        return .object(JSONObject([
            ("workspace", .string(ws.identifier)),
            ("collection", .string(collection.name)),
            ("environment", environment.map(JSONNode.string) ?? .null),
            ("identity", identity.map(JSONNode.string) ?? .null),
            ("total", .int(report.summary.totalRequests)),
            ("passed", .int(report.summary.passedRequests)),
            ("failed", .int(report.summary.failedRequests)),
            ("total_spec_findings", .int(report.summary.totalSpecFindings)),
            ("results", .array(results)),
        ]))
    }

    // MARK: - CLI runner helpers

    public struct CollectionEndpointSummary: Sendable, Equatable {
        public let path: String
        public let method: String
    }

    public struct CollectionRunPlan: Sendable, Equatable {
        public let workspaceID: String
        public let collectionName: String
        public let endpoints: [CollectionEndpointSummary]
    }

    /// Resolves a collection workspace and returns the ordered list of endpoints matching optional filters.
    public func planCollectionRun(
        workspacePath: String?,
        folder: String? = nil,
        endpoints: [String]? = nil
    ) async throws -> CollectionRunPlan {
        let ws = try await resolveWorkspace(workspacePath, forceReloadCollection: true)
        guard let collection = ws.collection else {
            throw MCPWorkspaceError.collectionLoadFailed("Workspace '\(ws.identifier)' is an OpenAPI spec without a saved collection.")
        }
        let flat = flattenRequests(collection)
        let folderFilter = folder?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let selected: [FlattenedRequest]
        if let endpoints, !endpoints.isEmpty {
            let wanted = Set(endpoints)
            selected = flat.filter { wanted.contains($0.path) || wanted.contains($0.request.name) }
        } else if let folderFilter, !folderFilter.isEmpty {
            selected = flat.filter {
                let fp = $0.folderPath.lowercased()
                return fp == folderFilter || fp.hasPrefix(folderFilter + "/")
            }
        } else {
            selected = flat
        }
        return CollectionRunPlan(
            workspaceID: ws.identifier,
            collectionName: collection.name,
            endpoints: selected.map { CollectionEndpointSummary(path: $0.path, method: $0.request.method.uppercased()) }
        )
    }

    // MARK: - Execution core

    private func executeSingleRequest(ws: LoadedWorkspace, input: SendRequestInput) async throws -> JSONNode {
        let collection = ws.collection ?? SpeclyCollection(name: ws.parsedSpec?.spec.title ?? "OpenAPI")
        var runVars = runVariablesByWorkspace[ws.identifier] ?? RunVariables()

        // Pick environment
        var activeEnv: Environment?
        if let envName = input.environment?.trimmingCharacters(in: .whitespacesAndNewlines), !envName.isEmpty {
            guard let found = collection.environment(named: envName) else {
                let available = collection.environments.map(\.name).joined(separator: ", ")
                throw MCPWorkspaceError.environmentNotFound("Environment '\(envName)' not found. Available: \(available.isEmpty ? "none" : available)")
            }
            activeEnv = found
        } else {
            activeEnv = collection.environments.first
        }

        // Pick identity
        var activeIdentity: Identity?
        if let idName = input.identity?.trimmingCharacters(in: .whitespacesAndNewlines), !idName.isEmpty {
            guard let env = activeEnv, let found = env.identity(named: idName) else {
                let available = activeEnv?.identities.map(\.name).joined(separator: ", ") ?? "none"
                throw MCPWorkspaceError.identityNotFound("Identity '\(idName)' not found in environment '\(activeEnv?.name ?? "none")'. Available: \(available)")
            }
            activeIdentity = found
        } else if let defId = activeEnv?.defaultIdentity {
            activeIdentity = activeEnv?.identity(named: defId)
        }

        // Build base Request + folders + optional OpenAPI operation
        var request: Request
        var folders: [Folder] = []
        var matchedOp: APIOperation?

        if let endpoint = input.endpoint?.trimmingCharacters(in: .whitespacesAndNewlines), !endpoint.isEmpty {
            if let col = ws.collection, let found = findCollectionRequest(endpoint, in: col) {
                request = found.request
                folders = found.folders
                if let parsed = ws.parsedSpec {
                    matchedOp = Self.matchOperation(method: request.method, urlOrPath: request.url, in: parsed.spec, baseURLs: ws.baseURLs)
                }
            } else if let parsed = ws.parsedSpec, let op = Self.findOperationByIdentifier(endpoint, in: parsed.spec) {
                matchedOp = op
                let base = ws.baseURLs.first ?? "http://localhost:3000"
                let fullURL = Self.joinBaseURL(base, path: op.path)
                request = Request(name: op.operationId ?? op.path, method: op.method.rawValue.uppercased(), url: fullURL)
            } else {
                throw MCPWorkspaceError.endpointNotFound("Endpoint '\(endpoint)' was not found in workspace '\(ws.identifier)'.")
            }
        } else {
            guard let rawURL = input.url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty else {
                throw MCPWorkspaceError.invalidArguments("Provide either 'endpoint' (saved request path or OpenAPI operation) or 'url'.")
            }
            let method = (input.method ?? "GET").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let resolvedRawURL: String
            if rawURL.contains("://") || rawURL.hasPrefix("{{") {
                resolvedRawURL = rawURL
            } else if let base = ws.baseURLs.first {
                resolvedRawURL = Self.joinBaseURL(base, path: rawURL)
            } else {
                resolvedRawURL = rawURL
            }
            request = Request(name: "\(method) \(rawURL)", method: method, url: resolvedRawURL)
            if let parsed = ws.parsedSpec {
                matchedOp = Self.matchOperation(method: method, urlOrPath: resolvedRawURL, in: parsed.spec, baseURLs: ws.baseURLs)
            }
        }

        // Apply caller overrides onto the ephemeral Request copy
        if let methodOverride = input.method?.trimmingCharacters(in: .whitespacesAndNewlines), !methodOverride.isEmpty {
            request.method = methodOverride.uppercased()
        }
        if let urlOverride = input.url?.trimmingCharacters(in: .whitespacesAndNewlines), !urlOverride.isEmpty {
            request.url = urlOverride
        }
        for (k, v) in input.queryOverrides.sorted(by: { $0.key < $1.key }) {
            if let idx = request.query.firstIndex(where: { $0.name == k }) {
                request.query[idx] = Parameter(name: k, value: v, enabled: true)
            } else {
                request.query.append(Parameter(name: k, value: v, enabled: true))
            }
        }
        for (k, v) in input.headerOverrides.sorted(by: { $0.key < $1.key }) {
            if let idx = request.headers.firstIndex(where: { $0.name.caseInsensitiveCompare(k) == .orderedSame }) {
                request.headers[idx] = Parameter(name: k, value: v, enabled: true)
            } else {
                request.headers.append(Parameter(name: k, value: v, enabled: true))
            }
        }
        if let bodyOverride = input.bodyOverride {
            let trimmed = bodyOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
                request.body = .json(bodyOverride)
            } else {
                request.body = .raw(content: bodyOverride, contentType: "text/plain")
            }
        }
        // Apply per-call variable overrides into ephemeral run variables copy (and interpolate {param} OpenAPI path params!)
        var callRunVars = runVars
        for (k, v) in input.variableOverrides {
            callRunVars.set(v, for: k, secret: ScriptSecretRedaction.isSecretLike(k))
            request.url = Self.replaceSingleBraceParam(k, with: VariableResolver.percentEncode(v), in: request.url)
        }

        // Resolve request templates + static auth (defer session auth to AuthSession)
        let resolver = VariableResolver(
            request: request,
            folders: folders,
            collection: collection,
            environment: activeEnv,
            identity: activeIdentity,
            run: callRunVars,
            secrets: secrets
        )
        var (resolved, sessionAuth) = try resolver.resolveRequestDeferringSessionAuth(request, folders: folders, collection: collection)

        // Collect all known secrets BEFORE execution so even errors/responses never leak them.
        var secretEntries = collectSecretEntries(
            collection: collection,
            environment: activeEnv,
            identity: activeIdentity,
            run: callRunVars,
            tokenState: nil
        )

        // Execute enabled pre-request scripts (collection -> folders -> request)
        var preScriptResult = ScriptExecutionResult()
        if input.runScripts {
            let preScripts = Self.collectScripts(phase: .prerequest, collection: collection, folders: folders, request: request)
            if !preScripts.isEmpty {
                var ctx = Self.makeScriptContext(
                    phase: .prerequest,
                    collection: collection,
                    environment: activeEnv,
                    run: callRunVars,
                    request: ScriptRequestSnapshot(resolved: resolved),
                    response: nil
                )
                for script in preScripts {
                    let res = await scriptRunner.run(source: script.exec.joined(separator: "\n"), context: ctx)
                    preScriptResult = Self.mergeScriptResults(preScriptResult, res)
                    ctx.apply(res.variableChanges)
                    ctx.request = ctx.request.applying(res.requestMutations)
                    resolved = res.requestMutations.applying(to: resolved)
                    for change in res.variableChanges {
                        if let val = change.value {
                            callRunVars.set(val, for: change.key, secret: ScriptSecretRedaction.isSecretLike(change.key))
                        } else {
                            callRunVars.remove(change.key)
                        }
                    }
                }
            }
        }

        // Production Write Guard (evaluated AFTER variable resolution and pre-request script URL/method overrides!)
        let guardDecision = ProductionWriteGuard.evaluate(
            method: resolved.method,
            url: resolved.url,
            environmentName: activeEnv?.name,
            allowProductionWrites: config.allowProductionWrites
        )
        if case .blocked(let reason) = guardDecision {
            throw MCPWorkspaceError.productionWriteBlocked(reason)
        }

        // Obtain or reuse AuthSession for (collection, environment, identity)
        let sessionKey = AuthSessionKey(
            source: collection.secretScope,
            environment: activeEnv?.name,
            identity: activeIdentity?.name
        )
        let session: AuthSession
        if let existing = authSessions[sessionKey] {
            session = existing
        } else {
            let opts = AuthSessionOptions(
                cacheTokens: true,
                transportOptions: TransportOptions(timeout: config.requestTimeout, fileRoot: ws.rootDirectory)
            )
            session = AuthSession(key: sessionKey, transport: transport, secrets: secrets, options: opts)
            authSessions[sessionKey] = session
        }

        let sendOptions = TransportOptions(
            timeout: config.requestTimeout,
            followRedirects: false,
            fileRoot: ws.rootDirectory
        )
        let authResponse = try await session.send(resolved, flow: sessionAuth, resolver: resolver, options: sendOptions)
        let record = authResponse.response

        if let sessionAuth, let tokenState = await session.state(for: sessionAuth) {
            secretEntries.append(contentsOf: Self.tokenSecrets(tokenState))
        }

        // Apply response captures (into workspace RunVariables so chained requests can reuse them)
        var capturedSummary: [JSONNode] = []
        if !request.captures.isEmpty {
            let captureResult = Captures.apply(request.captures, to: record)
            var envCopy = activeEnv
            let stored = CaptureStore.store(
                captureResult.values,
                run: &runVars,
                environment: &envCopy,
                identity: activeIdentity?.name,
                secrets: secrets,
                collectionID: collection.secretScope
            )
            // Keep run-scoped captures in session memory
            for val in captureResult.values where val.secret {
                secretEntries.append(.init(value: val.value, placeholderName: val.name))
            }
            for item in stored {
                capturedSummary.append(.object(JSONObject([
                    ("name", .string(item.name)),
                    ("scope", .string(item.scope.rawValue)),
                    ("secret", .bool(item.secret)),
                    ("status", .string(item.kind.rawValue)),
                ])))
            }
        }

        // Execute enabled post-response scripts (collection -> folders -> request)
        var postScriptResult = ScriptExecutionResult()
        if input.runScripts {
            let postScripts = Self.collectScripts(phase: .test, collection: collection, folders: folders, request: request)
            if !postScripts.isEmpty {
                var ctx = Self.makeScriptContext(
                    phase: .test,
                    collection: collection,
                    environment: activeEnv,
                    run: runVars,
                    request: ScriptRequestSnapshot(sent: record.sent),
                    response: ScriptResponseSnapshot(record: record)
                )
                for script in postScripts {
                    let res = await scriptRunner.run(source: script.exec.joined(separator: "\n"), context: ctx)
                    postScriptResult = Self.mergeScriptResults(postScriptResult, res)
                    ctx.apply(res.variableChanges)
                    for change in res.variableChanges {
                        let isSec = ScriptSecretRedaction.isSecretLike(change.key)
                        if let val = change.value {
                            runVars.set(val, for: change.key, secret: isSec)
                            if isSec { secretEntries.append(.init(value: val, placeholderName: change.key)) }
                        } else {
                            runVars.remove(change.key)
                        }
                    }
                }
            }
        }
        runVariablesByWorkspace[ws.identifier] = runVars

        // Re-attempt OpenAPI operation match on final resolved URL if not matched earlier
        if matchedOp == nil, let parsed = ws.parsedSpec {
            matchedOp = Self.matchOperation(method: record.sent.method, urlOrPath: record.sent.url, in: parsed.spec, baseURLs: ws.baseURLs)
        }

        // Validate response against OpenAPI spec
        var validationReport: ValidationReport?
        if input.validateSpec, let validator = ws.validator, let op = matchedOp {
            let sample = ResponseSample(
                status: record.status,
                contentType: record.headers.first(named: "Content-Type"),
                body: record.body
            )
            validationReport = validator.validate(sample, for: op)
        }

        // Redact everything before building the MCP response
        let maxBytes = input.maxBodyBytes ?? config.defaultMaxBodyBytes
        let safeURL = Self.scrub(BugReportExport.redactURL(record.sent.url), secrets: secretEntries)
        let redactedReqHeaders = record.sent.headers.map { BugReportExport.redactHeader($0, secrets: secretEntries) }
        let redactedResHeaders = record.headers.map { BugReportExport.redactHeader($0, secrets: secretEntries) }

        let rawBodyString = String(data: record.body, encoding: .utf8)
        let (safeBody, bodyTruncated): (String, Bool)
        if let rawBodyString {
            let scrubbed = Self.scrub(rawBodyString, secrets: secretEntries)
            let (cut, truncated) = Self.truncateUTF8(scrubbed, maxBytes: maxBytes)
            safeBody = cut
            bodyTruncated = truncated
        } else if record.body.isEmpty {
            safeBody = ""
            bodyTruncated = false
        } else {
            safeBody = "<binary body: \(record.body.count) bytes>"
            bodyTruncated = false
        }

        var output: [(String, JSONNode)] = [
            ("method", .string(record.sent.method)),
            ("url", .string(safeURL)),
            ("status", .int(record.status)),
            ("reason", .string(record.reason)),
            ("http_version", .string(record.httpVersion)),
            ("duration_ms", record.timings.total.map { .int(Int($0.rounded())) } ?? .null),
            ("body_bytes", .int(record.body.count)),
            ("body_truncated", .bool(bodyTruncated)),
            ("request_headers", .array(redactedReqHeaders.map { .object(JSONObject([("name", .string($0.name)), ("value", .string($0.value))])) })),
            ("response_headers", .array(redactedResHeaders.map { .object(JSONObject([("name", .string($0.name)), ("value", .string($0.value))])) })),
            ("response_body", .string(safeBody)),
        ]

        if let env = activeEnv {
            output.append(("environment", .string(env.name)))
        }
        if let id = activeIdentity {
            output.append(("identity", .string(id.name)))
        }

        if let report = validationReport, let op = matchedOp {
            let findingNodes: [JSONNode] = report.findings.map { f in
                var fFields: [(String, JSONNode)] = [
                    ("pointer", .string(f.pointer.isEmpty ? "/" : f.pointer)),
                    ("rule", .string(f.rule)),
                    ("message", .string(Self.scrub(f.message, secrets: secretEntries))),
                ]
                if let sp = f.schemaPointer { fFields.append(("schema_pointer", .string(sp))) }
                return .object(JSONObject(fFields))
            }
            output.append(("spec_validation", .object(JSONObject([
                ("operation", .string("\(op.method.rawValue.uppercased()) \(op.path)")),
                ("matches_spec", .bool(report.matchesSpec)),
                ("matched_status", report.matchedStatus.map(JSONNode.string) ?? .null),
                ("matched_media_type", report.matchedMediaType.map(JSONNode.string) ?? .null),
                ("finding_count", .int(report.findings.count)),
                ("findings", .array(findingNodes)),
            ]))))

            if !report.matchesSpec {
                let bugReport = BugReportExport.Report(
                    method: record.sent.method,
                    url: record.sent.url,
                    statusCode: record.status,
                    statusText: record.reason,
                    durationMs: record.timings.total.map { Int($0.rounded()) },
                    httpVersion: record.httpVersion,
                    checkedAgainst: "\(op.method.rawValue.uppercased()) \(op.path)",
                    findings: report.findings.map {
                        BugReportExport.Finding(field: $0.pointer.isEmpty ? "response" : $0.pointer, message: $0.message)
                    },
                    requestHeaders: record.sent.headers,
                    requestBody: record.sent.body.isEmpty ? nil : String(data: record.sent.body, encoding: .utf8),
                    responseHeaders: record.headers,
                    responseBody: rawBodyString,
                    responseBodyByteCount: record.body.count,
                    secrets: secretEntries,
                    maxBodyBytes: min(maxBytes, BugReportExport.defaultMaxBodyBytes)
                )
                output.append(("bug_report_markdown", .string(BugReportExport.markdown(bugReport))))
            }
        }

        if !capturedSummary.isEmpty {
            output.append(("captures", .array(capturedSummary)))
        }

        let combinedScripts = Self.mergeScriptResults(preScriptResult, postScriptResult)
        if combinedScripts.hasOutput {
            output.append(("scripts", .object(JSONObject([
                ("all_passed", .bool(combinedScripts.allPassed)),
                ("passed_count", .int(combinedScripts.passedCount)),
                ("failed_count", .int(combinedScripts.failedCount)),
                ("script_error", combinedScripts.scriptError.map { .string(Self.scrub($0, secrets: secretEntries)) } ?? .null),
                ("tests", .array(combinedScripts.tests.map { t in
                    .object(JSONObject([
                        ("name", .string(t.name)),
                        ("passed", .bool(t.passed)),
                        ("error", t.error.map { .string(Self.scrub($0, secrets: secretEntries)) } ?? .null),
                    ]))
                })),
                ("logs", .array(combinedScripts.logs.map { l in
                    .object(JSONObject([
                        ("level", .string(l.level.rawValue)),
                        ("message", .string(Self.scrub(l.message, secrets: secretEntries))),
                    ]))
                })),
            ]))))
        }

        return .object(JSONObject(output))
    }

    // MARK: - Workspace loading

    private func resolveWorkspace(_ requestedPath: String?, forceReloadCollection: Bool) async throws -> LoadedWorkspace {
        let raw = requestedPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target: String
        if let raw, !raw.isEmpty {
            target = raw
        } else if let def = config.defaultWorkspace?.trimmingCharacters(in: .whitespacesAndNewlines), !def.isEmpty {
            target = def
        } else {
            // Auto-detect collection.yaml or openapi.{yaml,yml,json} in current working directory
            let cwd = FileManager.default.currentDirectoryPath
            if FileManager.default.fileExists(atPath: (cwd as NSString).appendingPathComponent("collection.yaml")) {
                target = cwd
            } else if let specFile = ["openapi.yaml", "openapi.yml", "openapi.json", "swagger.json", "swagger.yaml"]
                .first(where: { FileManager.default.fileExists(atPath: (cwd as NSString).appendingPathComponent($0)) }) {
                target = (cwd as NSString).appendingPathComponent(specFile)
            } else {
                throw MCPWorkspaceError.noWorkspace("No workspace configured. Pass 'workspace' (path to a Specly collection folder, an OpenAPI file, or a server/spec URL) or start Specly MCP with --workspace <path>.")
            }
        }

        let normalizedId = Self.normalizeWorkspaceIdentifier(target)
        if let existing = workspaces[normalizedId] {
            if forceReloadCollection, let rootDir = existing.rootDirectory, existing.collection != nil {
                var refreshed = existing
                refreshed.collection = try CollectionReader().read(at: rootDir)
                workspaces[normalizedId] = refreshed
                return refreshed
            }
            return existing
        }

        let loaded = try await loadWorkspaceFresh(target: target, identifier: normalizedId)
        workspaces[normalizedId] = loaded
        return loaded
    }

    private func loadWorkspaceFresh(target: String, identifier: String) async throws -> LoadedWorkspace {
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            guard let url = URL(string: target) else {
                throw MCPWorkspaceError.specLoadFailed("Invalid URL '\(target)'.")
            }
            let fetcher = MCPSpecFetcher(transport: transport)
            let discovery = SpecDiscovery(fetcher: fetcher)
            let result = await discovery.discover(from: url)
            guard result.outcome == .found, let parsed = result.spec, let specURL = result.specURL else {
                throw MCPWorkspaceError.specLoadFailed("Could not discover an OpenAPI spec at '\(target)' (outcome: \(result.outcome.rawValue)).")
            }
            let baseURLs = Self.deriveBaseURLs(servers: parsed.spec.servers, specURL: specURL)
            return LoadedWorkspace(
                identifier: identifier,
                rootDirectory: nil,
                collection: nil,
                specSource: .url(specURL),
                parsedSpec: parsed,
                validator: ResponseValidator(parsed),
                specValidators: nil,
                baseURLs: baseURLs
            )
        }

        let expanded = (target as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw MCPWorkspaceError.collectionLoadFailed("Path does not exist: \(url.path)")
        }

        if isDir.boolValue {
            let collectionFile = url.appendingPathComponent("collection.yaml")
            guard FileManager.default.fileExists(atPath: collectionFile.path) else {
                throw MCPWorkspaceError.collectionLoadFailed("Directory '\(url.path)' does not contain a collection.yaml file.")
            }
            let collection: SpeclyCollection
            do {
                collection = try CollectionReader().read(at: url)
            } catch {
                throw MCPWorkspaceError.collectionLoadFailed("Failed to read collection at '\(url.path)': \(error)")
            }

            var specSource: SpecSource?
            var parsedSpec: ParsedSpec?
            var validator: ResponseValidator?
            var specValidators: SpecValidators?
            var baseURLs: [String] = []

            if let openAPISource = collection.openAPI?.source, !openAPISource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let source = try Self.parseSpecSource(openAPISource, relativeTo: url)
                specSource = source
                if let (parsed, validators) = try? await loadSpec(from: source) {
                    parsedSpec = parsed
                    validator = ResponseValidator(parsed)
                    specValidators = validators
                    let refURL: URL = switch source { case .file(let u), .url(let u): u }
                    baseURLs = Self.deriveBaseURLs(servers: parsed.spec.servers, specURL: refURL)
                }
            }

            return LoadedWorkspace(
                identifier: identifier,
                rootDirectory: url,
                collection: collection,
                specSource: specSource,
                parsedSpec: parsedSpec,
                validator: validator,
                specValidators: specValidators,
                baseURLs: baseURLs
            )
        } else {
            let source = SpecSource.file(url)
            let (parsed, validators) = try await loadSpec(from: source)
            let baseURLs = Self.deriveBaseURLs(servers: parsed.spec.servers, specURL: url)
            return LoadedWorkspace(
                identifier: identifier,
                rootDirectory: url.deletingLastPathComponent(),
                collection: nil,
                specSource: source,
                parsedSpec: parsed,
                validator: ResponseValidator(parsed),
                specValidators: validators,
                baseURLs: baseURLs
            )
        }
    }

    private func loadSpec(from source: SpecSource) async throws -> (ParsedSpec, SpecValidators) {
        switch source {
        case .file(let url):
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw MCPWorkspaceError.specLoadFailed("Could not read spec file '\(url.path)': \(error.localizedDescription)")
            }
            do {
                let parsed = try SpecParser.parse(data)
                return (parsed, SpecValidators.from(headers: [], body: data))
            } catch {
                throw MCPWorkspaceError.specLoadFailed("Could not parse OpenAPI spec '\(url.lastPathComponent)': \(error.message)")
            }

        case .url(let url):
            let fetcher = MCPSpecFetcher(transport: transport)
            let response: FetchResponse
            do {
                response = try await fetcher.fetch(FetchRequest(url: url, headers: [HTTPHeader("Accept", SpecRefetcher.accept)]))
            } catch {
                throw MCPWorkspaceError.specLoadFailed("Could not fetch OpenAPI spec from '\(url.absoluteString)': \(error)")
            }
            guard response.status == 200 else {
                throw MCPWorkspaceError.specLoadFailed("Spec URL '\(url.absoluteString)' returned HTTP \(response.status).")
            }
            do {
                let parsed = try SpecParser.parse(response.body)
                return (parsed, SpecValidators.from(headers: response.headers, body: response.body))
            } catch {
                throw MCPWorkspaceError.specLoadFailed("Could not parse OpenAPI spec from '\(url.absoluteString)': \(error.message)")
            }
        }
    }

    // MARK: - Helpers

    private func flattenRequests(_ collection: SpeclyCollection) -> [FlattenedRequest] {
        var out: [FlattenedRequest] = []
        func walk(_ items: [CollectionItem], folders: [Folder]) {
            for item in items {
                switch item {
                case .request(let r):
                    let folderPath = folders.map(\.name).joined(separator: "/")
                    let path = folderPath.isEmpty ? r.name : "\(folderPath)/\(r.name)"
                    out.append(FlattenedRequest(path: path, folderPath: folderPath, request: r, folders: folders))
                case .folder(let f):
                    walk(f.orderedItems, folders: folders + [f])
                }
            }
        }
        walk(collection.orderedItems, folders: [])
        return out
    }

    private func findCollectionRequest(_ target: String, in collection: SpeclyCollection) -> FlattenedRequest? {
        if let exact = collection.request(at: target) {
            let folderPath = exact.folders.map(\.name).joined(separator: "/")
            return FlattenedRequest(path: target, folderPath: folderPath, request: exact.request, folders: exact.folders)
        }
        let stripped = target.hasSuffix(".yaml") ? String(target.dropLast(5)) : (target.hasSuffix(".yml") ? String(target.dropLast(4)) : target)
        if let exact = collection.request(at: stripped) {
            let folderPath = exact.folders.map(\.name).joined(separator: "/")
            return FlattenedRequest(path: stripped, folderPath: folderPath, request: exact.request, folders: exact.folders)
        }
        let flat = flattenRequests(collection)
        return flat.first { $0.path.caseInsensitiveCompare(stripped) == .orderedSame || $0.request.name.caseInsensitiveCompare(stripped) == .orderedSame }
    }

    private func collectSecretEntries(
        collection: SpeclyCollection,
        environment: Environment?,
        identity: Identity?,
        run: RunVariables,
        tokenState: TokenState?
    ) -> [BugReportExport.SecretEntry] {
        var entries: [BugReportExport.SecretEntry] = []
        for (name, val) in run.values where val.secret && !val.value.isEmpty {
            entries.append(.init(value: val.value, placeholderName: name))
        }
        let scope = collection.secretScope
        if let env = environment {
            for variable in env.variables where variable.secret {
                let key = SecretKey(collection: scope, environment: env.name, name: variable.name)
                if let value = (try? secrets.secret(for: key)) ?? nil, !value.isEmpty {
                    entries.append(.init(value: value, placeholderName: variable.name))
                }
            }
            if let identity {
                for variable in identity.variables where variable.secret {
                    let key = SecretKey.identity(collection: scope, environment: env.name, identity: identity.name, name: variable.name)
                    if let value = (try? secrets.secret(for: key)) ?? nil, !value.isEmpty {
                        entries.append(.init(value: value, placeholderName: variable.name))
                    }
                }
            }
        }
        if let tokenState {
            entries.append(contentsOf: Self.tokenSecrets(tokenState))
        }
        return entries
    }

    private static func tokenSecrets(_ token: TokenState) -> [BugReportExport.SecretEntry] {
        var entries: [BugReportExport.SecretEntry] = []
        if let access = token.accessToken, !access.isEmpty {
            entries.append(.init(value: access, placeholderName: "accessToken"))
        }
        if let refresh = token.refreshToken, !refresh.isEmpty {
            entries.append(.init(value: refresh, placeholderName: "refreshToken"))
        }
        for cookie in token.cookies where !cookie.value.isEmpty {
            entries.append(.init(value: cookie.value))
        }
        return entries
    }

    private static func collectScripts(phase: Script.Listen, collection: SpeclyCollection, folders: [Folder], request: Request) -> [Script] {
        var out: [Script] = []
        out.append(contentsOf: collection.scripts.filter { $0.enabled && $0.listen == phase })
        for folder in folders {
            out.append(contentsOf: folder.scripts.filter { $0.enabled && $0.listen == phase })
        }
        out.append(contentsOf: request.scripts.filter { $0.enabled && $0.listen == phase })
        return out
    }

    private static func makeScriptContext(
        phase: Script.Listen,
        collection: SpeclyCollection,
        environment: Environment?,
        run: RunVariables,
        request: ScriptRequestSnapshot,
        response: ScriptResponseSnapshot?
    ) -> ScriptContext {
        var envMap: [String: String] = [:]
        if let env = environment {
            for v in env.variables where !v.secret {
                if let val = v.value { envMap[v.name] = val }
            }
        }
        var colMap: [String: String] = [:]
        for v in collection.variables {
            colMap[v.name] = v.value
        }
        var localMap: [String: String] = [:]
        for (k, v) in run.values where !v.secret {
            localMap[k] = v.value
        }
        return ScriptContext(
            phase: phase,
            environment: envMap,
            collectionVariables: colMap,
            localVariables: localMap,
            request: request,
            response: response
        )
    }

    private static func mergeScriptResults(_ a: ScriptExecutionResult, _ b: ScriptExecutionResult) -> ScriptExecutionResult {
        ScriptExecutionResult(
            tests: a.tests + b.tests,
            variableChanges: a.variableChanges + b.variableChanges,
            requestMutations: a.requestMutations.merging(b.requestMutations),
            logs: a.logs + b.logs,
            durationMs: a.durationMs + b.durationMs,
            scriptError: a.scriptError ?? b.scriptError
        )
    }

    private static func findOperationByIdentifier(_ identifier: String, in spec: APISpec) -> APIOperation? {
        if let byId = spec.operations.first(where: { $0.operationId == identifier }) {
            return byId
        }
        let parts = identifier.split(separator: " ", maxSplits: 1).map(String.init)
        if parts.count == 2, let m = HTTPMethod(rawValue: parts[0].lowercased()) {
            let path = parts[1].trimmingCharacters(in: .whitespaces)
            if let exact = spec.operation(method: m, path: path) { return exact }
            return matchOperation(method: parts[0], urlOrPath: path, in: spec, baseURLs: [])
        }
        return spec.operations.first { $0.path == identifier }
    }

    /// Matches a concrete or templated URL/path (`{{baseUrl}}/users/42?a=1`, `http://localhost:3000/users/42`)
    /// against an OpenAPI operation (`GET /users/{id}`).
    static func matchOperation(method: String, urlOrPath: String, in spec: APISpec, baseURLs: [String]) -> APIOperation? {
        OpenAPIOperationMatcher.match(method: method, urlOrPath: urlOrPath, in: spec, baseURLs: baseURLs)
    }

    private static func deriveBaseURLs(servers: [Server], specURL: URL) -> [String] {
        OpenAPIOperationMatcher.deriveBaseURLs(servers: servers, specURL: specURL)
    }

    private static func joinBaseURL(_ base: String, path: String) -> String {
        let trimmedBase = base.hasSuffix("/") ? String(base.dropLast()) : base
        let trimmedPath = path.hasPrefix("/") ? path : "/" + path
        return trimmedBase + trimmedPath
    }

    /// Replaces single-brace `{name}` path placeholders without touching double-brace `{{name}}` variable templates.
    private static func replaceSingleBraceParam(_ name: String, with replacement: String, in url: String) -> String {
        let needle = "{\(name)}"
        guard url.contains(needle) else { return url }
        var result = ""
        var searchStart = url.startIndex
        while let range = url.range(of: needle, range: searchStart..<url.endIndex) {
            let precededByBrace = range.lowerBound > url.startIndex && url[url.index(before: range.lowerBound)] == "{"
            let followedByBrace = range.upperBound < url.endIndex && url[range.upperBound] == "}"
            result.append(contentsOf: url[searchStart..<range.lowerBound])
            if precededByBrace && followedByBrace {
                result.append(contentsOf: url[range])
            } else {
                result.append(contentsOf: replacement)
            }
            searchStart = range.upperBound
        }
        result.append(contentsOf: url[searchStart..<url.endIndex])
        return result
    }

    private static func parseSpecSource(_ raw: String, relativeTo rootDir: URL?) throws -> SpecSource {
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            guard let url = URL(string: raw) else {
                throw MCPWorkspaceError.specLoadFailed("Invalid OpenAPI spec URL: '\(raw)'")
            }
            return .url(url)
        }
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return .file(URL(fileURLWithPath: expanded).standardizedFileURL)
        }
        let base = rootDir ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return .file(base.appendingPathComponent(expanded).standardizedFileURL)
    }

    private static func describeSource(_ source: SpecSource) -> String {
        switch source {
        case .file(let url): url.path
        case .url(let url): url.absoluteString
        }
    }

    private static func normalizeWorkspaceIdentifier(_ raw: String) -> String {
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    private static func encodeSpecDiff(_ diff: SpecDiff) -> JSONNode {
        .object(JSONObject([
            ("is_empty", .bool(diff.isEmpty)),
            ("added", .array(diff.added.map { op in
                .object(JSONObject([
                    ("method", .string(op.method.rawValue.uppercased())),
                    ("path", .string(op.path)),
                    ("operation_id", op.operationId.map(JSONNode.string) ?? .null),
                    ("summary", op.summary.map(JSONNode.string) ?? .null),
                ]))
            })),
            ("removed", .array(diff.removed.map { op in
                .object(JSONObject([
                    ("method", .string(op.method.rawValue.uppercased())),
                    ("path", .string(op.path)),
                    ("operation_id", op.operationId.map(JSONNode.string) ?? .null),
                    ("summary", op.summary.map(JSONNode.string) ?? .null),
                ]))
            })),
            ("changed", .array(diff.changed.map { op in
                .object(JSONObject([
                    ("method", .string(op.method.rawValue.uppercased())),
                    ("path", .string(op.path)),
                    ("operation_id", op.operationId.map(JSONNode.string) ?? .null),
                    ("changes", .array(op.changes.map { ch in
                        var fields: [(String, JSONNode)] = [
                            ("kind", .string(ch.kind.rawValue)),
                            ("area", .string(ch.area.rawValue)),
                        ]
                        if let name = ch.name { fields.append(("name", .string(name))) }
                        if let status = ch.status { fields.append(("status", .string(status))) }
                        if let ptr = ch.pointer, !ptr.isEmpty { fields.append(("pointer", .string(ptr))) }
                        if let before = ch.before { fields.append(("before", before)) }
                        if let after = ch.after { fields.append(("after", after)) }
                        return .object(JSONObject(fields))
                    })),
                ]))
            })),
        ]))
    }

    private static func redactedBodyPreview(_ body: Body, secrets: [BugReportExport.SecretEntry]) -> String? {
        switch body {
        case .none: return nil
        case .json(let text): return scrub(text, secrets: secrets)
        case .raw(let text, _): return scrub(text, secrets: secrets)
        case .formURLEncoded(let fields):
            return fields.filter(\.enabled).map { "\($0.name)=\(BugReportExport.isSensitiveHeader($0.name) ? BugReportExport.redactedToken : $0.value)" }.joined(separator: "&")
        case .multipart(let parts):
            return parts.filter(\.enabled).map { p in
                switch p.content {
                case .text(let v): "\(p.name)=\(v)"
                case .file(let path, _): "\(p.name)=@\(path)"
                }
            }.joined(separator: ", ")
        case .file(let path, _): return "@file:\(path)"
        case .graphql(let query, _, _): return query
        }
    }

    private static func scrub(_ text: String, secrets: [BugReportExport.SecretEntry]) -> String {
        guard !secrets.isEmpty, !text.isEmpty else { return text }
        let sorted = secrets
            .filter { !$0.value.isEmpty }
            .sorted { $0.value.utf8.count > $1.value.utf8.count }
        var out = text
        for entry in sorted where out.contains(entry.value) {
            let replacement = entry.placeholderName.map { "{{\($0)}}" } ?? BugReportExport.redactedToken
            out = out.replacingOccurrences(of: entry.value, with: replacement)
        }
        return out
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> (String, Bool) {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return (text, false) }
        var end = utf8.index(utf8.startIndex, offsetBy: maxBytes)
        while end > utf8.startIndex, end.samePosition(in: text) == nil {
            end = utf8.index(before: end)
        }
        return (String(text[..<end]) + "\n... (truncated at \(maxBytes) bytes)", true)
    }
}
