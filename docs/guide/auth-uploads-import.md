# Auth, Uploads, Imports & Updates

Specly handles production authentication flows, large streamed file uploads, presigned cloud URLs, and safe migration from other API clients.

---

## 1. Auth, Identities & OAuth 2.0

Configure authentication at the collection, folder, or request level (using `type: inherit` by default).

### Supported Auth Modes

- **Bearer Token** & **API Key** (header or query parameter)
- **HTTP Basic Auth**
- **Identities & Cookie Jars:** define multiple identities (for example `admin` and `member`) in your collection, each with its own isolated cookie jar, login flow, and automatic **401 Refresh + Retry** handling. Switch identities directly from the toolbar.
- **OAuth 2.0 Client Credentials:** automatic token fetch and caching against your token endpoint.
- **OAuth 2.0 Authorization Code + PKCE:** supports OIDC discovery (`.well-known/openid-configuration`), launches your system browser, captures the callback on a local loopback listener, exchanges the PKCE verifier, and stores tokens securely in macOS Keychain.
- **AWS Signature v4:** pure Swift 6 SigV4 signing for AWS API Gateway (`execute-api`), S3 (`s3`), OpenSearch (`es`), and IAM. Supports `Access Key ID`, `Secret Access Key` (recommended as a Keychain secret variable like `{{awsSecretKey}}`), optional STS `Session Token`, `Region`, `Service`, and adding signature parameters to either **Headers** (`Authorization`, `X-Amz-Date`, `X-Amz-Content-Sha256`) or **Query** (presigned URLs).

```yaml
auth:
  type: awsSigV4
  accessKeyID: "{{awsAccessKey}}"
  secretAccessKey: "{{awsSecretKey}}"
  sessionToken: "{{awsSessionToken}}"
  region: us-east-1
  service: execute-api
  addAuthDataTo: headers
```

### Production Write Guard

When an environment is marked as production, destructive or write methods (`POST`, `PUT`, `PATCH`, `DELETE`) require **hold-to-confirm** before sending so you never accidentally mutate production data with a stray `⌘↩`.

---

## 2. File Uploads & Presigned URLs (S3 / R2 / GCS)

Specly streams file and multipart uploads directly from disk over SwiftNIO with flat memory usage, even for 200 MB+ payloads over HTTP/1.1 or HTTP/2.

- **Body › Multipart:** mix text fields and file parts with automatic `Content-Type` detection and live upload progress.
- **Body › File:** send raw binary file contents directly as the request body (ideal for `PUT` object uploads).

### Uploading to Presigned URLs (AWS S3, Cloudflare R2, Google Cloud Storage)

Presigned URLs use cryptographic signatures (`X-Amz-Signature`, `X-Goog-Signature`) that break if any percent-encoded query value (`%2F`, `%3B`, `%2B`) is decoded or re-encoded.

1. Set the method to **`PUT`** (or **`POST`** for presigned form uploads).
2. Paste the full presigned URL (`https://bucket.s3.amazonaws.com/...&X-Amz-Signature=...`) into the URL bar.
   - Specly preserves the exact host, path, and raw percent-encoded query parameters verbatim without mutating SigV4 encoding.
3. Select **Body › File**, pick the file to upload, set matching headers if required by the signature (such as `Content-Type`), and press **`⌘↩`**.

---

## 3. Importing from Postman, Paw / RapidAPI & cURL

Press **`⇧⌘I`** (`File › Import…`) or right-click a file in Finder and choose **Open With › Specly**.

- **Postman Collections & Environments (v2.0 / v2.1):** imports folders, requests, GraphQL bodies, auth settings, and variables. Hardcoded common hosts are automatically extracted into `{{baseUrl}}` (with a default collection variable and matching environment, toggleable before import). Credentials go to your Keychain, not into the YAML, and imported Pre/Post scripts are preserved in disabled state until you explicitly enable them.
- **OpenAPI 3.0 / 3.1 & Swagger 2.0:** choose a local `.json` or `.yaml` spec in the **OpenAPI** tab (or choose **`File › Save as Collection…`** `⌥⌘S` from any open Live Mode API) to generate a plain-YAML collection where every request uses `{{baseUrl}}/path`, every declared server becomes an environment in `environments/*.yaml`, and the collection stays linked to the spec for live validation.
- **Custom Server Override in Live Mode:** testing a production OpenAPI spec against `localhost` or `dev`? Pick **`Custom Server…`** in the toolbar Server dropdown (or press `⇧⌘E`) to add any dev/staging base URL without leaving Live Mode.
- **Paw / RapidAPI (`.paw`):** choose the file in the **Paw** tab, drop it on the Import sheet, or open it from Finder. Imports environments, groups, requests, and headers. Credentials go to your Keychain, not into the YAML.
- **cURL:** paste any `curl` command to import headers, method, auth, query params, and body.

Before writing any files to disk, Specly displays an **Import Report** summarizing every imported request, skipped item, and secret that moves to your Keychain.

To go the other direction, press **`⌥⇧⌘C`** (`Request › Copy as cURL`) to copy the current request as a clean shell `curl` command.

---

## 4. In-App Self-Updates

Specly includes a built-in native updater (`Specly › Check for Updates…`) that checks `speclyapp/specly` GitHub Releases:

- Verifies downloaded `.dmg` checksums against the published `.sha256` file.
- For signed Apple Developer ID releases, verifies matching code-signing identity before performing an atomic rollback-safe bundle swap.
- For unsigned preview builds, opens the release page directly with clear installation steps.
- Automatic background checks can be toggled in **Settings (`⌘,`) › Updates**.

---

Back to: [**Specly User Guide Index**](README.md)
