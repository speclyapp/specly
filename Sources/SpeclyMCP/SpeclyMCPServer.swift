import Foundation
import SpeclyCore

/// MCP JSON-RPC 2.0 server exposing Specly's workspace inspection, authenticated request
/// execution, live OpenAPI response validation, spec drift checking, and collection runner.
public actor SpeclyMCPServer {
    public static let serverName = "specly"
    public static let serverVersion = "0.6.1"
    public static let protocolVersion = "2024-11-05"

    public let engine: WorkspaceEngine

    public init(engine: WorkspaceEngine) {
        self.engine = engine
    }

    /// All tools exposed by `tools/list`.
    public static let tools: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "inspect_workspace",
            description: "Inspect a Specly collection folder or OpenAPI spec (file path or URL): lists environments, identities, secret variable names (never values), linked OpenAPI status, and production write policy.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "workspace": [
                        "type": "string",
                        "description": "Path to a Specly collection folder (containing collection.yaml), an OpenAPI .yaml/.json file, or an HTTP(S) server/spec URL. Optional if --workspace was provided at server startup."
                    ]
                ]
            ]
        ),
        MCPToolDefinition(
            name: "list_endpoints",
            description: "List endpoints in a Specly collection or OpenAPI spec. Filter by folder, HTTP method, tag, or free-text query.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "workspace": ["type": "string", "description": "Optional workspace path or URL override."],
                    "folder": ["type": "string", "description": "Filter by collection folder path or OpenAPI tag."],
                    "method": ["type": "string", "description": "Filter by HTTP method (GET, POST, PUT, PATCH, DELETE)."],
                    "tag": ["type": "string", "description": "Filter by OpenAPI tag."],
                    "query": ["type": "string", "description": "Case-insensitive substring match against endpoint name, path, operationId, or summary."]
                ]
            ]
        ),
        MCPToolDefinition(
            name: "get_endpoint",
            description: "Inspect one saved request or OpenAPI operation in detail: URL, params, headers (with secrets redacted), body template, auth type, captures, scripts, and matched OpenAPI schema summary.",
            inputSchema: [
                "type": "object",
                "required": ["endpoint"],
                "properties": [
                    "workspace": ["type": "string", "description": "Optional workspace path or URL override."],
                    "endpoint": ["type": "string", "description": "Collection request path (e.g. 'users/get-user'), operationId, or 'METHOD /path' (e.g. 'GET /users/{id}')."]
                ]
            ]
        ),
        MCPToolDefinition(
            name: "send_request",
            description: "Send an HTTP request through Specly (using configured environment, identity/Keychain auth, cookies, captures, and enabled scripts) and automatically validate the live response against the linked OpenAPI spec. Secrets and credentials are always scrubbed before returning. Write methods against production are blocked unless the server was started with --allow-prod-writes.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "workspace": ["type": "string", "description": "Optional workspace path or URL override."],
                    "endpoint": ["type": "string", "description": "Saved request path (e.g. 'users/get-user') or OpenAPI operation ('GET /users/{id}')."],
                    "method": ["type": "string", "description": "HTTP method (overrides endpoint method or specifies method for an ad-hoc URL)."],
                    "url": ["type": "string", "description": "Full URL or path relative to server base URL (for ad-hoc requests or overriding a saved request)."],
                    "environment": ["type": "string", "description": "Environment name (e.g. 'local', 'staging'). Defaults to the collection's first environment."],
                    "identity": ["type": "string", "description": "Identity ('as') name inside the environment (e.g. 'admin', 'member'). Uses the environment default if omitted."],
                    "query": ["type": "object", "additionalProperties": ["type": "string"], "description": "Query parameter overrides."],
                    "headers": ["type": "object", "additionalProperties": ["type": "string"], "description": "Header overrides."],
                    "body": ["type": "string", "description": "Request body override (JSON or raw text)."],
                    "variables": ["type": "object", "additionalProperties": ["type": "string"], "description": "Ephemeral variable or {pathParam} overrides for this call."],
                    "run_scripts": ["type": "boolean", "description": "Run enabled pre/post QuickJS scripts (default true)."],
                    "validate_spec": ["type": "boolean", "description": "Validate the response against the linked OpenAPI spec (default true)."],
                    "max_body_bytes": ["type": "integer", "description": "Maximum response body bytes returned (default 8192)."]
                ]
            ]
        ),
        MCPToolDefinition(
            name: "check_spec_drift",
            description: "Refetch or re-read the linked OpenAPI spec (using ETag / Last-Modified / SHA-256), diff it against the previously loaded version, and report collection coverage gaps (unmapped requests and missing operations).",
            inputSchema: [
                "type": "object",
                "properties": [
                    "workspace": ["type": "string", "description": "Optional workspace path or URL override."],
                    "spec_source": ["type": "string", "description": "Optional override OpenAPI file path or URL to compare against."]
                ]
            ]
        ),
        MCPToolDefinition(
            name: "run_collection",
            description: "Execute all requests in a collection (or a specific folder / subset of endpoints) sequentially with shared run variables and auth sessions, validating each response against the linked OpenAPI spec and running enabled scripts.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "workspace": ["type": "string", "description": "Optional workspace path override."],
                    "folder": ["type": "string", "description": "Optional folder path to limit execution."],
                    "endpoints": ["type": "array", "items": ["type": "string"], "description": "Optional explicit list of endpoint paths to run."],
                    "environment": ["type": "string", "description": "Environment name."],
                    "identity": ["type": "string", "description": "Identity ('as') name."],
                    "run_scripts": ["type": "boolean", "description": "Run enabled pre/post scripts (default true)."],
                    "validate_spec": ["type": "boolean", "description": "Validate responses against OpenAPI spec (default true)."],
                    "stop_on_failure": ["type": "boolean", "description": "Stop immediately on first failed request or spec mismatch (default false)."]
                ]
            ]
        ),
    ]

    /// Handles a single decoded JSON-RPC 2.0 request. Returns `nil` for notifications.
    public func handle(_ request: MCPRequest) async -> MCPResponse? {
        switch request.method {
        case "initialize":
            let requestedVersion = request.params?["protocolVersion"]?.stringValue ?? Self.protocolVersion
            let result: JSONNode = .object(JSONObject([
                ("protocolVersion", .string(requestedVersion)),
                ("capabilities", .object(JSONObject([
                    ("tools", .object(JSONObject([("listChanged", .bool(false))]))),
                ]))),
                ("serverInfo", .object(JSONObject([
                    ("name", .string(Self.serverName)),
                    ("version", .string(Self.serverVersion)),
                ]))),
                ("instructions", .string(
                    "Specly MCP lets you inspect API collections and OpenAPI specs, send authenticated requests without exposing secrets, validate live responses against OpenAPI schemas, check spec drift, and run collections."
                )),
            ]))
            return MCPResponse(id: request.id, result: result)

        case "notifications/initialized", "notifications/cancelled":
            return nil

        case "ping":
            return MCPResponse(id: request.id, result: .object(JSONObject()))

        case "tools/list":
            let list: JSONNode = .object(JSONObject([
                ("tools", .array(Self.tools.map { $0.toJSONNode() })),
            ]))
            return MCPResponse(id: request.id, result: list)

        case "tools/call":
            guard !request.isNotification else { return nil }
            guard let name = request.params?["name"]?.stringValue else {
                return MCPResponse(
                    id: request.id,
                    error: MCPErrorObject(code: MCPErrorObject.invalidParams, message: "Missing tool 'name' in tools/call params.")
                )
            }
            let args = request.params?["arguments"]?.objectValue ?? JSONObject()
            let callResult = await callTool(name: name, arguments: args)
            return MCPResponse(id: request.id, result: callResult.toJSONNode())

        default:
            guard !request.isNotification else { return nil }
            return MCPResponse(
                id: request.id,
                error: MCPErrorObject(code: MCPErrorObject.methodNotFound, message: "Unknown MCP method '\(request.method)'.")
            )
        }
    }

    private func callTool(name: String, arguments args: JSONObject) async -> MCPToolCallResult {
        do {
            let payload: JSONNode
            switch name {
            case "inspect_workspace":
                payload = try await engine.inspectWorkspace(workspacePath: args["workspace"]?.stringValue)

            case "list_endpoints":
                payload = try await engine.listEndpoints(
                    workspacePath: args["workspace"]?.stringValue,
                    folder: args["folder"]?.stringValue,
                    method: args["method"]?.stringValue,
                    tag: args["tag"]?.stringValue,
                    query: args["query"]?.stringValue
                )

            case "get_endpoint":
                let endpoint = args["endpoint"]?.stringValue ?? ""
                payload = try await engine.getEndpoint(
                    workspacePath: args["workspace"]?.stringValue,
                    endpoint: endpoint
                )

            case "send_request":
                let input = WorkspaceEngine.SendRequestInput(
                    workspace: args["workspace"]?.stringValue,
                    endpoint: args["endpoint"]?.stringValue,
                    method: args["method"]?.stringValue,
                    url: args["url"]?.stringValue,
                    environment: args["environment"]?.stringValue,
                    identity: args["identity"]?.stringValue,
                    queryOverrides: Self.stringMap(args["query"]),
                    headerOverrides: Self.stringMap(args["headers"]),
                    bodyOverride: args["body"]?.stringValue,
                    variableOverrides: Self.stringMap(args["variables"]),
                    runScripts: args["run_scripts"]?.boolValue ?? true,
                    validateSpec: args["validate_spec"]?.boolValue ?? true,
                    maxBodyBytes: args["max_body_bytes"]?.intValue
                )
                payload = try await engine.sendRequest(input)

            case "check_spec_drift":
                payload = try await engine.checkSpecDrift(
                    workspacePath: args["workspace"]?.stringValue,
                    specSourceOverride: args["spec_source"]?.stringValue
                )

            case "run_collection":
                let endpointList: [String]? = args["endpoints"]?.arrayValue?.compactMap(\.stringValue)
                payload = try await engine.runCollection(
                    workspacePath: args["workspace"]?.stringValue,
                    folder: args["folder"]?.stringValue,
                    endpoints: endpointList,
                    environment: args["environment"]?.stringValue,
                    identity: args["identity"]?.stringValue,
                    runScripts: args["run_scripts"]?.boolValue ?? true,
                    validateSpec: args["validate_spec"]?.boolValue ?? true,
                    stopOnFailure: args["stop_on_failure"]?.boolValue ?? false
                )

            default:
                return MCPToolCallResult(text: "Unknown tool '\(name)'.", isError: true)
            }

            let prettyText = Self.encodePrettyJSON(payload)
            return MCPToolCallResult(text: prettyText, isError: false, structuredContent: payload)
        } catch {
            return MCPToolCallResult(text: error.localizedDescription, isError: true)
        }
    }

    private static func stringMap(_ node: JSONNode?) -> [String: String] {
        guard let obj = node?.objectValue else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in obj {
            if let s = v.stringValue {
                out[k] = s
            } else if let i = v.intValue {
                out[k] = String(i)
            } else if let d = v.doubleValue {
                out[k] = String(d)
            } else if let b = v.boolValue {
                out[k] = b ? "true" : "false"
            }
        }
        return out
    }

    private static func encodePrettyJSON(_ node: JSONNode) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        if let data = try? encoder.encode(node), let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "{}"
    }
}
