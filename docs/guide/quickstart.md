# Quickstart & Keyboard Shortcuts

Get from download to your first live OpenAPI check in under two minutes.

## 1. Install Specly

### Homebrew (Recommended)

```bash
brew install --cask speclyapp/tap/specly
```

Upgrade later with:

```bash
brew upgrade --cask speclyapp/tap/specly
```

### One-line Installer (clears Gatekeeper quarantine automatically)

```bash
curl -fsSL https://specly.app/install.sh | bash
```

### Download the macOS DMG (Apple Silicon)

1. Download the latest `Specly-*-arm64.dmg` from [GitHub Releases](https://github.com/speclyapp/specly/releases/latest).
2. Open the DMG and drag **Specly** into **Applications**.
3. Open Specly from Applications, Spotlight, or Finder. From v0.6.2, releases are signed with an Apple Developer ID and notarized by Apple, so Gatekeeper lets them open without a warning.

If you update from an earlier ad-hoc build, macOS may ask once whether Specly can use the items it saved in your Keychain: choose **Always Allow**.

### Build from Source

If you prefer compiling locally (macOS 14+, Xcode 16+, `brew install xcodegen`):

```bash
git clone https://github.com/speclyapp/specly.git
cd specly/App
xcodegen generate
xcodebuild -project Specly.xcodeproj -scheme Specly -configuration Debug -derivedDataPath build build
open build/Build/Products/Debug/Specly.app
```

---

## 2. First Launch & Built-in Offline Playground

On first launch, Specly opens an interactive onboarding walkthrough backed by an embedded local sample API (`127.0.0.1`), with no internet connection or backend setup required.

![Specly interactive onboarding hero](images/onboarding.png)

You can replay the tour or jump straight into the full interactive playground anytime from the menu bar:

- **Help › Show Welcome Tour:** replays the guided OpenAPI validation walkthrough.
- **Help › Open Sample Playground (REST, GraphQL, SSE, WS):** opens a live local workspace preloaded with REST OpenAPI checks, a `/graphql` endpoint with live `__schema` introspection, `/ai/stream` SSE token streaming, `/ws` WebSocket echo, and `/auth/token`.

---

## 3. Two Ways to Work

Specly supports two complementary workflows:

### Open an API (`⌘O`, Spec-First Discovery)

Point Specly at a running local server (such as `http://localhost:3000`) or pick a local OpenAPI file (`.json`, `.yaml`, `.yml`). Specly probes common spec paths (`/openapi.json`, `/swagger.json`, `/v3/api-docs`, `/docs/openapi.json`, etc.) and populates every endpoint immediately.

![Open an API discovery dialog](images/open-server.png)

### Open or Create a Collection Folder (`⇧⌘O` / `⇧⌘N`)

For day-to-day team work, save your requests as a plain folder of YAML files inside your Git repository.

- **`⇧⌘N`** (`File › New Collection…`) creates a new `format: 1` collection folder on disk.
- **`⌘N`** (`File › New Request…`) adds a new request to your active collection.
- **`⇧⌘O`** (`File › Open Folder…`) opens any existing Specly collection directory.
- **Finder integration:** Specly registers OpenAPI/Specly `.yaml`/`.yml`, Postman `.json`, `.paw` archives, and folders. Right-click any of them in Finder and choose **Open With › Specly**.

---

## 4. Keyboard Shortcuts

### File & Navigation

| Shortcut | Action |
| --- | --- |
| `⌘N` | New Request |
| `⇧⌘N` | New Collection |
| `⌘O` | Open Server or local OpenAPI spec |
| `⇧⌘O` | Open Collection Folder |
| `⇧⌘I` | Import from Postman, Paw, or cURL |
| `⌘K` | Quick Switch endpoints by method or path |
| `⌃⌘S` | Toggle Sidebar |
| `⇧⌘1` / `⇧⌘0` | Switch to Welcome Window / Collection Window |
| `⌘,` | Settings |

### Requests, Environments & Inspection

| Shortcut | Action |
| --- | --- |
| `⌘↩` | Send request (or send WebSocket message when focused in WS composer) |
| `⌘.` | Stop active request or stream |
| `⌥⌘E` | Edit Request metadata |
| `⌘E` | Switch Environment |
| `⌥⌘V` | Open Variables panel |
| `⇧⌘D` | Open Spec Drift / Compare window for response |
| `⇧⌘T` | Open HTTP Timing Waterfall & wire bytes window |
| `⌥⇧⌘C` | Copy current request as cURL |

### JSON Viewer & Editor

| Shortcut | Action |
| --- | --- |
| `⇧⌘F` | Filter response via JSONPath (in response) / Format JSON (in request body) |
| `⌥⌘←` / `⌥⌘→` | Fold / Unfold JSON block at cursor |
| `⌥⇧⌘←` / `⌥⇧⌘→` | Fold All / Unfold All JSON blocks |
| `⌘F` / `⌘G` | Find / Find Next |

---

Next: [**OpenAPI Validation, Drift & Timeline →**](openapi-and-drift.md)
