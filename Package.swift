// swift-tools-version:6.0
import PackageDescription

// Specly core, CLI and MCP. Builds on macOS 14+ and Linux. No AppKit, SwiftUI or CloudKit here:
// platform services come in through protocols (see ARCHITECTURE.md and the Knowns decision on the core).
let package = Package(
    name: "Specly",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SpeclyCore", targets: ["SpeclyCore"]),
        .library(name: "SpeclyHTTP", targets: ["SpeclyHTTP"]),
        .library(name: "SpeclyOpenAPI", targets: ["SpeclyOpenAPI"]),
        .library(name: "SpeclyAuth", targets: ["SpeclyAuth"]),
        .library(name: "SpeclyImport", targets: ["SpeclyImport"]),
        .library(name: "SpeclyScript", targets: ["SpeclyScript"]),
        .library(name: "SpeclyPlugins", targets: ["SpeclyPlugins"]),
        .library(name: "SpeclyRunner", targets: ["SpeclyRunner"]),
        .library(name: "SpeclyMCP", targets: ["SpeclyMCP"]),
        .library(name: "SpeclyProxy", targets: ["SpeclyProxy"]),
        .executable(name: "specly", targets: ["specly"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.29.0"),
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.35.0"),
        .package(url: "https://github.com/apple/swift-nio-extras.git", from: "1.24.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        .package(url: "https://github.com/ajevans99/swift-json-schema.git", from: "0.15.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"6.0.0"),
    ],
    targets: [
        // Domain model, YAML collection format, environments, platform protocols, and offline Ed25519 licensing. Depends on no other Specly target.
        .target(
            name: "SpeclyCore",
            dependencies: [
                .product(name: "Yams", package: "Yams"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        // HTTPTransport protocol and the SwiftNIO implementation (timing, exact bytes, HTTP/2, WebSocket, SSE).
        .target(
            name: "SpeclyHTTP",
            dependencies: [
                "SpeclyCore",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "NIOHPACK", package: "swift-nio-http2"),
                .product(name: "NIOHTTPCompression", package: "swift-nio-extras"),
            ]
        ),
        // OpenAPI 3.0/3.1 and Swagger 2.0: parse, discover, diff, validate responses.
        .target(
            name: "SpeclyOpenAPI",
            dependencies: [
                "SpeclyCore",
                .product(name: "Yams", package: "Yams"),
                .product(name: "JSONSchema", package: "swift-json-schema"),
                // SHA-256 of a fetched spec, so a refetch without validators can tell it is unchanged.
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        // Identities' sessions: login flows, OAuth 2 tokens, 401 refresh and one resend, per-identity cookie jars.
        .target(
            name: "SpeclyAuth",
            dependencies: [
                "SpeclyCore", "SpeclyHTTP",
                // The OAuth 2 loopback redirect listener, and SHA-256 for PKCE S256.
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            exclude: ["CONTRACT.md"]
        ),
        // Postman v2.1 collections and environments, cURL in and out, and the import report shown before writing.
        .target(name: "SpeclyImport", dependencies: ["SpeclyCore"]),
        // QuickJS-NG 0.18.0 (MIT) + sandbox C shim (memory ceiling, CPU timeout, no OS/network bindings).
        .target(
            name: "CQuickJS",
            exclude: ["LICENSE-quickjs-ng"],
            cSettings: [
                .define("_GNU_SOURCE"),
                .define("QUICKJS_NG_BUILD"),
                .unsafeFlags(["-Wno-shorten-64-to-32"], .when(platforms: [.macOS])),
            ],
            linkerSettings: [.linkedLibrary("m", .when(platforms: [.linux]))]
        ),
        // Sandboxed Pre-request & Post-response JS runner (QuickJS-NG + Chai, pm.* and specly.* APIs).
        .target(
            name: "SpeclyScript",
            dependencies: ["CQuickJS", "SpeclyCore"],
            resources: [
                .copy("Resources/chai.js"),
                .copy("Resources/prelude.js"),
                .copy("Resources/LICENSE-chai"),
            ]
        ),
        // Cross-platform sandboxed Plugin System (QuickJS-NG host, built-in code generators & dynamic template functions).
        .target(
            name: "SpeclyPlugins",
            dependencies: [
                "SpeclyCore",
                "CQuickJS",
                .product(name: "Yams", package: "Yams"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        // Cross-platform Collection Runner engine (sequential runs, captures, scripts, OpenAPI checks, JUnit/JSON/Markdown reports).
        .target(
            name: "SpeclyRunner",
            dependencies: [
                "SpeclyCore", "SpeclyHTTP", "SpeclyOpenAPI", "SpeclyAuth", "SpeclyScript",
            ]
        ),
        // Model Context Protocol (MCP) JSON-RPC 2.0 server over stdio.
        .target(
            name: "SpeclyMCP",
            dependencies: [
                "SpeclyCore", "SpeclyHTTP", "SpeclyOpenAPI", "SpeclyAuth", "SpeclyScript", "SpeclyRunner",
            ]
        ),
        // Cross-platform local HTTP/HTTPS MITM capture proxy with live OpenAPI validation and Map Local rules.
        .target(
            name: "SpeclyProxy",
            dependencies: [
                "SpeclyCore",
                "SpeclyHTTP",
                "SpeclyOpenAPI",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .executableTarget(
            name: "specly",
            dependencies: [
                "SpeclyCore", "SpeclyHTTP", "SpeclyOpenAPI", "SpeclyAuth", "SpeclyScript", "SpeclyRunner", "SpeclyMCP",
                // The hidden `dev-auth-server` subcommand (a local HTTP server for live auth checks).
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                // SHA-256 for the dev server's upload echo.
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        // Test-only helper: finds the language-neutral fixtures/ folder at the repo root.
        .target(name: "SpeclyTestSupport", path: "Tests/SpeclyTestSupport"),
        .testTarget(
            name: "SpeclyCoreTests",
            dependencies: [
                "SpeclyCore",
                "SpeclyTestSupport",
                .product(name: "Yams", package: "Yams"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .testTarget(
            name: "SpeclyHTTPTests",
            dependencies: [
                "SpeclyHTTP",
                // The effective-headers cases send through AuthenticatedSender to the in-process test server.
                "SpeclyAuth",
                "SpeclyTestSupport",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Yams", package: "Yams"),
            ]
        ),
        .testTarget(name: "SpeclyOpenAPITests", dependencies: ["SpeclyOpenAPI", "SpeclyTestSupport"]),
        .testTarget(
            name: "SpeclyImportTests",
            // SpeclyHTTP only to compare a round trip by the headers the transport would send.
            dependencies: ["SpeclyImport", "SpeclyHTTP", "SpeclyTestSupport", .product(name: "Yams", package: "Yams")]
        ),
        .testTarget(
            name: "SpeclyAuthTests",
            dependencies: ["SpeclyAuth", "SpeclyTestSupport", .product(name: "Yams", package: "Yams")]
        ),
        .testTarget(
            name: "SpeclyScriptTests",
            dependencies: ["SpeclyScript", "SpeclyCore"]
        ),
        .testTarget(
            name: "SpeclyPluginsTests",
            dependencies: ["SpeclyPlugins", "SpeclyCore"]
        ),
        .testTarget(
            name: "SpeclyRunnerTests",
            dependencies: [
                "SpeclyRunner", "SpeclyCore", "SpeclyHTTP", "SpeclyOpenAPI", "SpeclyAuth", "SpeclyScript",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ]
        ),
        .testTarget(
            name: "SpeclyMCPTests",
            dependencies: [
                "SpeclyMCP", "SpeclyCore", "SpeclyHTTP", "SpeclyOpenAPI", "SpeclyAuth", "SpeclyScript",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ]
        ),
        .testTarget(
            name: "SpeclyProxyTests",
            dependencies: [
                "SpeclyProxy",
                "SpeclyCore",
                "SpeclyHTTP",
                "SpeclyOpenAPI",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
    ]
)
