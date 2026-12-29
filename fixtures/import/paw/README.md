# Paw (`.paw`) import fixtures

Synthetic Core Data binary store (`.paw`) test fixtures for `PawImport` (run by `Tests/SpeclyImportTests/PawFixtureTests.swift`).
All values are synthetic; every credential-looking value ends in `not-real`.

- `full-v11/`: `LMDocumentVersion11` covering groups, ordering, name sanitization, query parameters, headers, request variables, Basic/Bearer/OAuth2/unsupported auth, JSON/form/multipart/file/GraphQL bodies, dynamic values, environments, Keychain secrets, and literal credentials.
- `legacy-v7/`: `LMDocumentVersion7` covering older entity attribute layouts, multiple environment domains, raw text bodies, and file-stem naming fallback.
- `errors.yaml` + `errors/`: invalid, truncated, corrupt, non-Paw Core Data, and unsupported model version inputs mapped to `ImportError`.
