<p align="center">
  <img src="docs/assets/icon.png" width="128" height="128" alt="Specly" />
</p>

<h1 align="center">Specly</h1>

<p align="center">
  API client viết native cho macOS, luôn đối chiếu trực tiếp với OpenAPI spec.<br />
  Miễn phí, local-first và mã nguồn mở.
</p>

<p align="center">
  <a href="https://specly.app">Trang chủ</a> ·
  <a href="https://specly.app/docs">Tài liệu</a> ·
  <a href="https://github.com/speclyapp/specly/releases/latest">Tải về</a> ·
  <a href="docs/guide/mcp.md">MCP Server</a>
</p>

<p align="center">
  <a href="https://github.com/speclyapp/specly/releases/latest"><img src="https://img.shields.io/github/v/release/speclyapp/specly" alt="Release" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0%20%7C%20Commercial-135F52.svg" alt="License: AGPL-3.0 | Commercial" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-informational.svg" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/Swift-6.0-F05138.svg" alt="Swift 6.0" />
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>Tiếng Việt</strong>
</p>

---

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/main-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/main-light.png" />
    <img alt="Specly trên macOS với kiểm tra OpenAPI trực tiếp trên response" src="docs/screenshots/main-light.png" width="860" />
  </picture>
</p>

## Giới thiệu

Specly là API client viết native hoàn toàn cho macOS bằng Swift 6, AppKit/SwiftUI và SwiftNIO. Không dùng Electron, mở lên chạy ngay, không cần tài khoản và không gửi telemetry.

Collection được lưu thành file YAML thuần (`format: 1`) để đưa thẳng vào Git, mật khẩu và token cất riêng trong macOS Keychain, còn file hoặc URL OpenAPI luôn gắn sống cạnh từng request để bắt lỗi lệch schema ngay khi bấm Send.

Phần lõi (`SpeclyCore`, `SpeclyHTTP`, `SpeclyOpenAPI`, `SpeclyAuth`, `SpeclyScript`, `SpeclyPlugins`, `SpeclyProxy`, `SpeclyRunner`, `SpeclyMCP`) và CLI `specly` đều build và chạy test được trên cả macOS 14+ lẫn Linux.

## Tại sao làm Specly

Các API client hiện nay thường rơi vào ba nhóm:

- **Nặng Electron và ép lên cloud:** Postman, Insomnia. Mở chậm, tốn RAM, bắt đăng nhập, và giới hạn số lần chạy Collection Runner ở gói miễn phí.
- **Local-first, thân thiện Git nhưng vẫn chạy WebView/Electron:** Bruno, Yaak, Hoppscotch. Gọn hơn Postman, nhưng chỉ coi OpenAPI là file import một lần thay vì đối chiếu liên tục.
- **Native macOS nhưng đóng nguồn:** Paw / RapidAPI. Mượt và đẹp, nhưng mã nguồn đóng, không theo dõi spec drift, không có CLI chạy CI hay MCP tích hợp sẵn.

Specly đi theo hướng thứ tư: app native cho macOS, lưu YAML thuần trong Git, kiểm tra OpenAPI trực tiếp trên từng response, chạy Collection Runner và CLI không giới hạn, đồng thời tích hợp sẵn MCP server cho các coding agent.

## Cài đặt

| Nền tảng | Thành phần | Cách cài |
| --- | --- | --- |
| macOS 14+ (Apple Silicon) | App desktop qua Homebrew | `brew install --cask speclyapp/tap/specly` |
| macOS 14+ (Apple Silicon) | App desktop (script 1 dòng / DMG) | `curl -fsSL https://specly.app/install.sh \| bash` hoặc [GitHub Releases](https://github.com/speclyapp/specly/releases/latest) |
| macOS 14+ & Linux | CLI (`specly run`, `specly mcp`) | Build từ mã nguồn bằng Swift 6 (`swift build -c release --product specly`) |

> Từ bản v0.6.2, Specly được ký bằng Apple Developer ID và đã được Apple notarize, nên mở được ngay, không bị Gatekeeper chặn. Nếu bạn cập nhật từ một bản ký ad-hoc trước đây, macOS có thể hỏi một lần xem Specly có được dùng các mục nó đã lưu trong Keychain không: chọn **Always Allow** (Luôn cho phép).

## Giao thức và định dạng hỗ trợ

| Nhóm | Hỗ trợ |
| --- | --- |
| Giao thức | REST (HTTP/1.1, HTTP/2 ALPN, TLS), GraphQL + Schema Explorer, SSE (tự gom chữ cho stream OpenAI, Anthropic, Gemini), WebSocket (`ws://` / `wss://`) |
| Spec | OpenAPI 3.0, OpenAPI 3.1, Swagger 2.0 (validate trực tiếp, kéo lại bằng ETag / SHA-256, rebase 3 chiều) |
| Xác thực & Bảo mật | Bearer, Basic, API Key, OAuth 2.0 (Client Credentials, Auth Code + PKCE, OIDC discovery), Login Flow + tự refresh khi 401, AWS Signature v4, Cookie Jar tách riêng theo từng tài khoản, macOS Keychain |
| Mạng & TLS | Local Capture Proxy (`⌥⌘P`, kiểu Proxyman với ECDSA Root CA nội bộ, kiểm tra OpenAPI drift trực tiếp & Map Local), Proxy HTTP / HTTPS CONNECT & SOCKS5, chứng chỉ client mTLS (`.pem` / `.p12`) + Custom CA, bật/tắt SSL |
| Mở rộng & Plugin | Hệ thống Plugin QuickJS sandbox (`~/.specly/plugins/`), 6 bộ sinh Code Snippet sẵn có (`⌥⌘G`), 11 hàm Dynamic Template (`{{$uuid}}`, `{{$hmacSha256(...)}}`...) |
| Import / Export | Postman v2.0 / v2.1 (tự rút `{{baseUrl}}` + tạo environment), OpenAPI sang Collection (`{{baseUrl}}` + environments), hướng dẫn chuyển từ Bruno & Yaak, Paw / RapidAPI, cURL hai chiều, Copy for AI (Markdown đã che secret) |

## Tính năng chính

- **Kiểm tra OpenAPI & theo dõi drift trực tiếp:** tô sáng sai kiểu dữ liệu, thiếu field bắt buộc hoặc lệch enum ngay trong JSON response, kèm màn hình Compare (`⇧⌘D`) và rebase request khi backend đổi spec.
- **Collection Runner & CLI (`⇧⌘R` / `specly run`):** chạy nối tiếp nhiều request, truyền capture và cookie giữa các bước, lặp theo dữ liệu CSV/JSON, chạy test QuickJS, check OpenAPI và xuất JUnit XML / JSON / Markdown không giới hạn lượt chạy.
- **Response Preview & Response Diff:** xem trực tiếp HTML (sandboxed `WKWebView`, mặc định chặn JS), ảnh PNG/JPEG/GIF/WebP, SVG, PDF (`PDFKit`), và so sánh 2 response theo Semantic JSON / Unified Diff / Headers.
- **Script Pre/Post chạy trong sandbox QuickJS-NG + Chai:** hỗ trợ cú pháp `pm.*` và `specly.*`, có giới hạn CPU và bộ nhớ cứng.
- **MCP Server tích hợp sẵn (`SpeclyMCP`):** cài 1 chạm cho Claude Code, Cursor, Antigravity, Codex, Windsurf; agent gửi được request bằng secret trong Keychain mà không bao giờ thấy giá trị secret thật, kèm [Agent Skill](skills/specly/SKILL.md).
- **Local Capture Proxy (`⌥⌘P`):** bắt và soi lưu lượng HTTP/HTTPS kiểu Proxyman ngay trong app với ECDSA Root CA nội bộ, tự đối chiếu OpenAPI drift trên request vừa bắt, hỗ trợ Map Local, lưu thẳng vào Collection và Copy for AI.
- **Hệ thống Plugin sandbox & Code Snippets (`⌥⌘G`):** sinh code sẵn cho cURL, JS Fetch, Node Axios, Python Requests, Go net/http, Swift URLSession, 11 hàm Dynamic Template (`{{$uuid}}`, `{{$timestamp}}`, `{{$hmacSha256(...)}}`...) và hỗ trợ cài plugin QuickJS riêng tại `~/.specly/plugins/`.
- **Quản lý mạng và Cookie trực quan:** Cookie Manager (`⌥⌘K`), cấu hình Proxy HTTP/SOCKS5, chứng chỉ mTLS, thêm `Custom Server…` ngay ở Live Mode, và Production Write Guard giữ nút để xác nhận khi ghi lên production.

<details>
<summary>GIF minh họa (OpenAPI discovery, validate trực tiếp, GraphQL, AI SSE, WebSocket)</summary>
<br />
<p align="center">
  <img src="docs/assets/demo.gif" alt="Video demo Specly" width="100%" />
</p>
</details>

## Build từ mã nguồn và đóng góp

### Yêu cầu

- **App macOS:** macOS 14+, Xcode 16+ (Swift 6.0+) và [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- **Core & CLI (macOS hoặc Linux):** Swift 6.0+ toolchain

### Lệnh build và chạy

```bash
git clone https://github.com/speclyapp/specly.git
cd specly

# Chạy test core & CLI (macOS hoặc Linux)
swift test --skip "LargeUploadTests|HTTPStressRuns|HTTPWireCases"

# Build & mở app macOS
cd App && xcodegen generate
xcodebuild -project Specly.xcodeproj -scheme Specly -configuration Debug -derivedDataPath build build CODE_SIGN_IDENTITY="-"
open build/Build/Products/Debug/Specly.app
```

Xem thêm [ARCHITECTURE.md](ARCHITECTURE.md) để nắm ranh giới từng module và [CONTRIBUTING.md](CONTRIBUTING.md) trước khi mở pull request.

## Tài liệu hướng dẫn

Toàn bộ hướng dẫn có hình minh họa tại [**specly.app/docs**](https://specly.app/docs) hoặc trong thư mục [`docs/guide/`](docs/guide/README.md):

- [Bắt đầu nhanh & Phím tắt](docs/guide/quickstart.md)
- [Kiểm tra OpenAPI, Drift & Timeline](docs/guide/openapi-and-drift.md)
- [Collection, YAML & Biến môi trường](docs/guide/collections-and-yaml.md)
- [Collection Runner & CLI (`specly run`)](docs/guide/collection-runner.md)
- [Response Preview & Response Diff](docs/guide/response-preview-and-diff.md)
- [GraphQL, SSE & WebSocket](docs/guide/graphql-sse-websocket.md)
- [Script Pre & Post-Request](docs/guide/scripts.md)
- [Auth, AWS SigV4, Upload & Import](docs/guide/auth-uploads-import.md)
- [Network, Proxy, mTLS & Cookies](docs/guide/network-proxy-cookies.md)
- [Plugin, Code Snippets & Dynamic Helpers](docs/guide/plugins-and-code-snippets.md)
- [Local Capture Proxy (Soi HTTP/HTTPS kiểu Proxyman)](docs/guide/capture-proxy.md)
- [Hướng dẫn chuyển từ Postman, Bruno & Yaak sang Specly](docs/guide/migrate-from-postman-bruno-yaak.md)
- [MCP Server cho AI Agents](docs/guide/mcp.md)

## Đóng góp

<a href="https://github.com/speclyapp/specly/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=speclyapp/specly" alt="Người đóng góp cho Specly" />
</a>

## Biểu đồ Star

<a href="https://www.star-history.com/#speclyapp/specly&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=speclyapp/specly&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=speclyapp/specly&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=speclyapp/specly&type=Date" />
  </picture>
</a>

## Giấy phép

Phát hành song song dưới [GNU Affero General Public License v3.0 (AGPL-3.0)](LICENSE) và [Commercial License](COMMERCIAL-LICENSE.md).
