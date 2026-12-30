<p align="center">
  <img src="docs/assets/icon.png" width="128" height="128" alt="Specly" />
</p>

<h1 align="center">Specly</h1>

<p align="center">
  Native macOS API client that knows your spec.<br />
  Free, local-first, and open source.
</p>

<p align="center">
  <a href="https://specly.app">Website</a> ·
  <a href="https://specly.app/docs">Docs</a> ·
  <a href="https://github.com/speclyapp/specly/releases/latest">Download</a> ·
  <a href="docs/guide/mcp.md">MCP Server</a>
</p>

<p align="center">
  <a href="https://github.com/speclyapp/specly/releases/latest"><img src="https://img.shields.io/github/v/release/speclyapp/specly" alt="Release" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0%20%7C%20Commercial-135F52.svg" alt="License: AGPL-3.0 | Commercial" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-informational.svg" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/Swift-6.0-F05138.svg" alt="Swift 6.0" />
</p>

<p align="center">
  <strong>English</strong> · <a href="README.vi.md">Tiếng Việt</a>
</p>

---

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/main-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/main-light.png" />
    <img alt="Specly native macOS API client showing live OpenAPI validation" src="docs/screenshots/main-light.png" width="860" />
  </picture>
</p>

## About

Specly is a native macOS API client written in Swift 6, AppKit/SwiftUI, and SwiftNIO. No Electron, no account, and zero telemetry.

Your collections live as plain `format: 1` YAML files in Git, your credentials stay in macOS Keychain, and your OpenAPI spec stays live next to every request so response mismatches show up the moment you hit Send.

The core engine (`SpeclyCore`, `SpeclyHTTP`, `SpeclyOpenAPI`, `SpeclyAuth`, `SpeclyScript`, `SpeclyPlugins`, `SpeclyProxy`, `SpeclyRunner`, `SpeclyMCP`) and the `specly` CLI build and test on both macOS 14+ and Linux.

## Why Specly

API clients today fall into three groups:

- **Cloud-first, heavy Electron:** Postman, Insomnia. Slow to launch, require accounts, sync secrets to proprietary clouds, and cap local Collection Runner executions on free tiers.
- **Local-first, Git-friendly, still WebView/Electron:** Bruno, Yaak, Hoppscotch. Better for Git workflows, but treat OpenAPI as a one-time import file instead of a live contract.
- **Native macOS, closed source:** Paw / RapidAPI. Fast and native, but proprietary, without live OpenAPI drift tracking, CLI CI runs, or native MCP integration.

Specly is the missing fourth: native on macOS, plain YAML in Git, live OpenAPI contract validation on every send, unlimited local Collection Runner & CLI, and a built-in MCP server for AI coding agents.

## Installation

| Platform | Component | Install |
| --- | --- | --- |
| macOS 14+ (Apple Silicon) | Desktop App via Homebrew | `brew install --cask speclyapp/tap/specly` |
| macOS 14+ (Apple Silicon) | Desktop App (one-line script / DMG) | `curl -fsSL https://specly.app/install.sh \| bash` or [GitHub Releases](https://github.com/speclyapp/specly/releases/latest) |
| macOS 14+ & Linux | CLI (`specly run`, `specly mcp`) | Build from source with Swift 6 (`swift build -c release --product specly`) |

> From v0.6.2, Specly releases are signed with an Apple Developer ID and notarized by Apple, so they open without a Gatekeeper warning. If you update from an earlier ad-hoc build, macOS may ask once whether Specly can use the items it saved in your Keychain: choose **Always Allow**.

## Supported protocols and formats

| Area | Support |
| --- | --- |
| Protocols | REST (HTTP/1.1, HTTP/2 ALPN, TLS), GraphQL + `__schema` Explorer, SSE (with AI token coalescing for OpenAI, Anthropic, Gemini), WebSocket (`ws://` / `wss://`) |
| Specs | OpenAPI 3.0, OpenAPI 3.1, Swagger 2.0 (live validation, conditional refetch via ETag / SHA-256, 3-way rebase) |
| Auth & Security | Bearer, Basic, API Key, OAuth 2.0 (Client Credentials, Auth Code + PKCE, OIDC discovery), Login Flows + 401 refresh, AWS Signature v4, per-identity Cookie Jars, macOS Keychain |
| Networking | Local HTTP/HTTPS Capture Proxy (`⌥⌘P`, Proxyman-style with ECDSA Root CA, live OpenAPI drift & Map Local), HTTP / HTTPS CONNECT & SOCKS5 outbound proxy, per-host mTLS client certificates (`.pem` / `.p12`) + custom CA, SSL verification toggle |
| Extensibility | Sandboxed QuickJS Plugin System (`~/.specly/plugins/`), 6 built-in Code Snippet generators (`⌥⌘G`), 11 Dynamic Template Functions (`{{$uuid}}`, `{{$hmacSha256(...)}}`...) |
| Import / Export | Postman v2.0 / v2.1 (with auto `{{baseUrl}}` extraction), OpenAPI to Collection (`{{baseUrl}}` + environments), Bruno & Yaak migration paths, Paw / RapidAPI, cURL in/out, Copy for AI (redacted Markdown) |

## Features

- **Live OpenAPI validation & drift:** inline type, missing-field, and enum mismatches on every response, plus Compare (`⇧⌘D`) and three-way request rebase.
- **Collection Runner & CLI (`⇧⌘R` / `specly run`):** sequential runs, chained captures, CSV/JSON data-driven iterations, QuickJS assertions, OpenAPI checks, and JUnit XML / JSON / Markdown export with zero run limits.
- **Native Response Preview & Diff:** sandboxed HTML (`WKWebView`, JS blocked by default), PNG/JPEG/GIF/WebP images, vector SVG, PDF (`PDFKit`), and side-by-side Semantic JSON / Unified / Header diffs.
- **Sandboxed QuickJS-NG + Chai scripts:** `pm.*` and `specly.*` pre/post-request scripting with hard CPU and memory ceilings.
- **Native MCP server (`SpeclyMCP`):** one-click setup for Claude Code, Cursor, Antigravity, Codex, and Windsurf using your macOS Keychain without ever exposing secrets to the model, plus a companion [Agent Skill](skills/specly/SKILL.md).
- **Local Capture Proxy (`⌥⌘P`):** Proxyman-style HTTP/HTTPS MITM inspector with local ECDSA Root CA, live OpenAPI drift validation on intercepted traffic, Map Local mocking, and one-click Save to Collection / Copy for AI.
- **Sandboxed Plugin System & Code Snippets (`⌥⌘G`):** built-in generators for cURL, JS Fetch, Node Axios, Python Requests, Go net/http, and Swift URLSession, 11 Dynamic Template Functions (`{{$uuid}}`, `{{$timestamp}}`, `{{$hmacSha256(...)}}`...), plus custom QuickJS plugins in `~/.specly/plugins/`.
- **Network & Cookie controls:** Cookie Manager UI (`⌥⌘K`), HTTP/SOCKS5 proxy, per-host mTLS certificates, Live Mode custom server overrides, and Production Write Guard.

<details>
<summary>Walkthrough GIF (OpenAPI discovery, live validation, GraphQL, AI SSE, WebSocket)</summary>
<br />
<p align="center">
  <img src="docs/assets/demo.gif" alt="Specly interactive walkthrough" width="100%" />
</p>
</details>

## Build and contribute

### Prerequisites

- **macOS app:** macOS 14+, Xcode 16+ (Swift 6.0+), and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- **Core package & CLI (macOS or Linux):** Swift 6.0+ toolchain

### Build and run

```bash
git clone https://github.com/speclyapp/specly.git
cd specly

# Core & CLI tests (macOS or Linux)
swift test --skip "LargeUploadTests|HTTPStressRuns|HTTPWireCases"

# Build & open macOS app
cd App && xcodegen generate
xcodebuild -project Specly.xcodeproj -scheme Specly -configuration Debug -derivedDataPath build build CODE_SIGN_IDENTITY="-"
open build/Build/Products/Debug/Specly.app
```

See [ARCHITECTURE.md](ARCHITECTURE.md) for module boundaries and [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.

## Docs

Full illustrated handbook at [**specly.app/docs**](https://specly.app/docs) and in [`docs/guide/`](docs/guide/README.md):

- [Quickstart & Shortcuts](docs/guide/quickstart.md)
- [OpenAPI Validation, Drift & Timeline](docs/guide/openapi-and-drift.md)
- [Collections, YAML & Variables](docs/guide/collections-and-yaml.md)
- [Collection Runner & CLI (`specly run`)](docs/guide/collection-runner.md)
- [Response Preview & Response Diff](docs/guide/response-preview-and-diff.md)
- [GraphQL, SSE & WebSocket](docs/guide/graphql-sse-websocket.md)
- [Pre & Post-Request Scripts](docs/guide/scripts.md)
- [Auth, AWS SigV4, Uploads & Import](docs/guide/auth-uploads-import.md)
- [Network, Proxy, mTLS & Cookies](docs/guide/network-proxy-cookies.md)
- [Plugins, Code Snippets & Dynamic Helpers](docs/guide/plugins-and-code-snippets.md)
- [Local Capture Proxy (HTTP/HTTPS Inspector)](docs/guide/capture-proxy.md)
- [Migrating from Postman, Bruno & Yaak](docs/guide/migrate-from-postman-bruno-yaak.md)
- [MCP Server for AI Agents](docs/guide/mcp.md)

## Contributors

<a href="https://github.com/speclyapp/specly/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=speclyapp/specly" alt="Specly contributors" />
</a>

## Star History

<a href="https://www.star-history.com/#speclyapp/specly&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=speclyapp/specly&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=speclyapp/specly&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=speclyapp/specly&type=Date" />
  </picture>
</a>

## License

Dual-licensed under the [GNU Affero General Public License v3.0 (AGPL-3.0)](LICENSE) and a [Commercial License](COMMERCIAL-LICENSE.md).
