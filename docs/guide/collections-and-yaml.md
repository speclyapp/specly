# Collections, YAML & Variables

Specly stores every collection as a clean directory of plain YAML files designed to live directly in Git alongside your source code, with no proprietary database, no binary blobs, and no cloud sync required.

## 1. Directory Layout (`format: 1`)

A Specly collection is a regular folder validated by [`schemas/collection.v1.json`](../../schemas/collection.v1.json):

```text
my-api-collection/
├── collection.yaml          # Root metadata, default auth, OpenAPI source, collection variables
├── environments/
│   ├── local.yaml           # Environment variables (e.g. baseUrl: http://localhost:3000)
│   └── staging.yaml
├── users/
│   ├── folder.yaml          # Optional folder description, auth override, scripts, ordering
│   ├── list-users.yaml
│   └── get-user.yaml
├── orders/
│   └── create-order.yaml
└── files/                   # Optional static files referenced by multipart or binary uploads
```

### Example `collection.yaml`

```yaml
format: 1
name: Acme API
description: Core product endpoints
openapi:
  source: http://localhost:3000/openapi.json
variables:
  - name: apiVersion
    value: v1
```

### Example Request (`users/get-user.yaml`)

```yaml
method: GET
url: "{{baseUrl}}/{{apiVersion}}/users/{{userId}}"
query:
  - name: include
    value: profile,teams
    enabled: false
headers:
  - name: Accept
    value: application/json
auth:
  type: inherit
```

### Example Environment (`environments/local.yaml`)

```yaml
variables:
  - name: baseUrl
    value: http://localhost:3000
  - name: userId
    value: "42"
```

---

## 2. Live FSEvents Reload & Conflict Resolution

Specly watches your open collection folder using macOS **FSEvents**:

- When you edit a YAML file in your code editor, switch Git branches, or `git pull` teammates' updates, Specly reloads changed files automatically.
- If a file changes on disk while you also have unsaved edits open in Specly, a **Reload Conflict** sheet lets you inspect the diff and choose whether to keep your changes or load disk state. Nothing is silently overwritten.

---

## 3. Variables, Environments & Captures

Use `{{variableName}}` anywhere in URLs, query parameters, headers, auth fields, or request bodies.

- **Switch Environment (`⌘E`):** switch between `environments/*.yaml` files from the toolbar or keyboard.
- **Edit Variables (`⌥⌘V`):** inspect and update environment, collection, and local variables in one panel.
- **Save as Variable from JSON:** right-click any value inside a JSON response and select **Save as Variable…** (or configure declarative **Captures** on the request's **Captures** tab using JSONPath such as `$.access_token`) to populate variables automatically on every response.

### Resolution Precedence

Variables resolve in order from most specific to most general:

1. **Local / Runtime variables** (set by scripts or captures during the session)
2. **Active Environment variables** (`environments/<active>.yaml`)
3. **Collection variables** (`collection.yaml` and folder overrides)

---

## 4. Secrets in macOS Keychain (Safe for Git)

Sensitive values (API keys, Bearer tokens, OAuth client secrets, passwords) are stored in your **macOS Keychain** keyed by the collection's stable `id`, and are **never written into YAML files**.

- When importing from Postman or Paw, Specly detects secret fields and keeps their raw values out of the generated YAML.
- In **Copy for AI**, **Script Results**, and the **Timeline** wire preview, secret values are automatically redacted before display or copy.

---

Next: [**GraphQL, SSE & WebSocket →**](graphql-sse-websocket.md)
