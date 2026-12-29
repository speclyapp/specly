# Import fixtures

Cases for `SpeclyImport`:
- Postman v2.1 collections (and v2.0) and Postman environments
- cURL commands in
- "Copy as cURL" out

Every input here is synthetic and written from the public format docs. None of it is a real user's data, and every
credential-looking value ends in `not-real`.

Swift runners:
- `Tests/SpeclyImportTests/PostmanFixtureTests.swift` (`postman/`)
- `Tests/SpeclyImportTests/PostmanScriptFixtureTests.swift` (`postman-scripts/`)
- `Tests/SpeclyImportTests/CurlFixtureTests.swift` (`curl/`)

## The report

An import returns a model and an `ImportReport`, and nothing is written yet. The app shows the report first. Only
`ImportResult.write(to:secretStore:)` writes, and it refuses a folder that already has files, so an import never
replaces or prunes an existing collection. Importing into an existing collection goes through the re-import merge
below.

```yaml
source: postmanCollection | postmanEnvironment | curl
counts: {folders, requests, environments, variables, secrets, mapped, changed, dropped,
         convertedLines, coveredTests, keptScripts}    # the last three may be omitted (0)
items:
  - outcome: mapped | changed | dropped
    path: <display path in the new collection: "", "Pets/Get pet", "environment Dev">
    location: <JSON pointer into the source ("/item/0/request/auth"), "environments[0]/values/1", or "argument 3" for cURL>
    what: <request | folder | collection | environment | auth <type> | body | header X | variable X | script test | ...>
    why: <for changed and dropped>
secretKeys: [{collection, environment, name}]     # filled by ImportResult.secrets; the values are never in the report
secretCandidates: [{path, location, what}]        # cURL only: literal credentials in the command
movedSecrets: [{name, environment?, from: [text]}] # Postman and Paw: credentials that went to the secret store (may be
                                                  # omitted: none); no environment means every environment has it
scripts:                                          # one per Postman script, in source order (may be omitted: none)
  - path: <request or folder display path, "" for the collection>
    location: <JSON pointer of the event: /item/0/event/1>
    listen: prerequest | test
    converted: [{line, text, capture?, note?}]    # lines taken out; capture is the CaptureRule (none for an alias line)
    covered: [{line, text, status}]               # status-only tests, left in kept
    kept: [<line>]                                # the disabled script written to the file; [] when nothing is left
```

`convertedLines` counts the `converted` entries, `coveredTests` the `covered` entries, and `keptScripts` the scripts
written to files.

Every request, folder, environment and variable gets a `mapped` item. Anything converted gets a `changed` item with
the reason, and anything left out a `dropped` item with the reason.

A secret candidate is one of:
- a variable whose name contains `token`, `secret`, `password`, `passwd`, `apikey`, `accesskey`, `privatekey`,
  `credential`, `auth`, `session` or `cookie`, or ends in `key`, unless it ends in a word such as `url`, `type`,
  `expiresIn` or `author` (`SecretHeuristics.plainEndings`)
- a bearer token, basic password, API key value, client secret or refresh token in auth
- an `Authorization`, `Cookie`, `X-API-Key`-like header

A value made only of `{{templates}}` is never a candidate.

### Secrets of Postman and Paw imports

No credential is written to a file, `.specly/import-source.json` included. `SecretMover` replaces each one with
`{{name}}`, and its value goes to `ImportResult.secrets`.

- **Where it looks:** auth at every level; headers, query parameters (in the URL too), form fields, text parts and
  JSON string values with a credential's name; the password in `user:password@host`; variables at every level. In JSON
  a name that only ends in `key` does not count. Variables and fields whose value is a URL, `true` or `false` stay.
  Descriptions, scripts and other text bodies are not searched.
- **Only literal parts move:** `Bearer abc` becomes `Bearer {{authorization}}`, and references stay as they are.
- **Names** come from the field (`X-API-Key` gives `xApiKey`). The same value under the same name is one secret; another
  value, or a name the collection already uses, gets a number.
- **Environments:** a literal environment variable becomes `secret: true` in that environment. Every other secret is
  declared in every environment, or in a new one, `default`, when there is none.
- **Variables:** a collection variable moves to the environments under its own name. A folder or request variable stays
  and refers to the secret, because it wins over environments.
- **Captures** whose name looks like a credential get `secret: true`.
- **Re-import:** a secret keeps its name while it stays in the same place, so a stored value stays with its request.

## `postman/<case>/`

```yaml
# case.yaml
description: <text>
collection: <file>            # a collection export, with
environments: [<file>]        #   the environment exports that go with it
environment: <file>           # or one environment on its own, keyed for
collectionScope: <text>       #   an existing collection's secret scope
collectionID: <text>          # optional: the new collection's id (default: Postman _postman_id, lower-cased)
secrets: [{environment, name, value}]   # ImportResult.secrets, in order
```

- `expected/` is the collection folder the import must equal, read with `CollectionReader`. For an `environment`
  case it is a collection holding just that environment.
- `report.yaml` is the whole `ImportReport`.

The runner also checks:
- writing the result puts the secrets in the store and nowhere in a file
- reading the written folder gives the same model
- writing again into the same folder is refused

`errors.yaml` lists inputs that are refused, as `[{description, input, as?: environment, kind, message, line?, column?}]`.
The kinds are `invalidJSON` (with line and column), `notPostman` and `unsupportedVersion` (v1).

### Postman rules

- **Names** become file names. `/` and `\` become `-`. `:`, `*?"<>|` and control characters are removed, along with
  leading dots and surrounding spaces. An empty name becomes `Request` or `Folder`.
- **Clashes.** Names are unique per folder, case-insensitively, so a request `x.yaml` and a folder `x` can sit side
  by side. A later name takes ` 2`, ` 3` and so on. Reserved entries are renamed the same way: `collection`,
  `environments` and `files` at the root, `folder` inside folders. Every rename is `changed`.
- **Order.** Postman order becomes `order`, and items are kept sorted by entry name, as `CollectionReader` returns them.
- **Auth:**
  - Missing auth, or `{type: inherit}`, inherits. At the collection, it is `none`. `noauth` is `none`.
  - `bearer`, `basic` and `apikey` map directly. An API key goes in the header unless `in: query`. A missing key
    name becomes `X-API-Key`, which is `changed`.
  - **OAuth 2:**
    - The fields map as follows: grant, `accessTokenUrl`, `clientId`, `clientSecret`, `scope`, `audience`, and
      `client_authentication` (`body`, else Basic).
    - `addTokenTo: queryParams` puts the token in the `access_token` query parameter. Otherwise it goes in
      `Authorization: <headerPrefix, default Bearer> {{accessToken}}`.
    - A grant other than `client_credentials` is kept and reported as `changed`, with the fields that were not kept.
      Postman's `password_credentials` becomes `password`, and `authorization_code_with_pkce` becomes
      `authorization_code`.
    - Postman's cached `accessToken` is dropped.
  - Every other type (digest, awsv4, hawk, oauth1, ntlm, ...) is dropped, and the request sends no auth.
  - v2.0 auth settings are objects instead of `[{key, value}]` lists. They are read the same way, and the report
    notes the format.
- **URL:**
  - `raw` is used as written, so enabled query items keep their spelling. When `raw` is missing, the URL is built
    from protocol, host, port, path, query (encoded leniently) and hash.
  - Disabled query items become disabled `query` rows.
  - Path variables `:name` (whole path segments only) become `{{name}}`. Each gets a request variable holding the
    Postman value, or empty if there is none.
- **Headers.** Disabled headers stay disabled. A header list given as one string (v2.0) is read as `Name: value` lines.
- **Body:**
  - **raw:** with `language: json` it is `json`. With `javascript`, `html` or `xml` it is `raw` with that
    content type. Otherwise it is `raw` with no content type (`text/plain`).
  - **urlencoded** becomes form fields, and **formdata** becomes multipart parts. Disabled rows stay disabled.
  - **File parts:**
    - A file part with several files becomes one part per file.
    - A part with no file becomes an empty file slot (`file: ""`).
    - File paths are kept, and the report asks the user to check them, because they come from the exporting
      machine.
  - **file** becomes a file body. With no `src`, it is an empty slot, or a raw body when `content` is inline.
  - **graphql** becomes a `graphql` body (`query`, optional `variables`, optional `operationName`).
  - A disabled body, or an unknown mode, is dropped.
- **Variables:**
  - Collection, folder and request variables are kept in order. Numbers and booleans become text.
  - Disabled variables, `@` names and repeated names are dropped.
  - A collection variable of type `secret` moves to the secret store whatever its name.
- **Environments:**
  - Values become environment variables. Disabled values, `@` names and repeated names are dropped, and globals
    are imported as an environment.
  - `type: secret` becomes `secret: true` with no value in the file. Its value goes to `ImportResult.secrets` under
    `SecretKey(collection id, environment name, variable)`. A secret with an empty value has no entry, and the
    report asks for one.
- **Dynamic variables.** `{{$guid}}` and `{{$randomUUID}}` become `{{$uuid}}`. `{{$timestamp}}` and
  `{{$isoTimestamp}}` stay. Any other `{{$x}}` is kept as text, and the report says it fails when sent.
- **Scripts** (`event`, at any level). Nothing is ever run: lines are matched as text (`postman-scripts/` below).
  - In a request's `test` script, simple top-level `set` lines become the request's `captures`, in line order, and
    are taken out of the script.
  - Status-only tests are reported as `covered` (the spec check already flags an unexpected status). They are not
    converted and stay in the script.
  - What is left is written, untouched, as a disabled script (`scripts: [{listen, enabled: false, exec}]`) on the
    request, folder or collection. Prerequest scripts, and folder and collection scripts, are kept whole. A script
    left with only blank lines is not written.
  - A script disabled in Postman is kept whole, and nothing in it converts or is covered.
  - An empty script is skipped. A `listen` other than `prerequest` and `test` is dropped.
  - `exec` given as one string is split into lines.
  - Each script gets one `changed` item saying how many lines became captures (saved on 2xx responses only, where
    Postman ran the script on any status), how many status tests are covered, and how many lines were kept.
- **Dropped with a report item:**
  - saved example responses
  - `protocolProfileBehavior` settings

## `postman-scripts/convert.yaml` (PostmanScripts.convert)

```yaml
cases:
  - description: <text>
    listen: test               # default test; prerequest
    convert: true              # default true; false for folder and collection scripts
    exec: |                    # the script, one Postman exec line per text line
      ...
    expect:
      converted: [{line, capture?, note?}]   # in line order; the runner checks each text is that exec line
      covered: [{line, status, text}]        # text: the whole statement, lines joined with \n
      kept: |                                # the script left; "" for none
        ...
```

The runner also checks that `kept` is exactly the script without the converted lines (or only blank lines were
left), and that every body capture is a JSONPath that parses.

**Scanning.** The script is read as text: brackets, `'...'` and `"..."` strings, template literals, `//` and
`/* */` comments, and regex literals (a `/` after an operator or at the start) are tracked across lines. A line is
**top level** when it starts and ends outside any bracket, string, template or comment. Only top-level lines
convert, and only when the line before does not end in an operator or `,` (so it is not a continuation) and the
next code line does not start with one of `.[(+-*/%?:&|=,` or a backtick.

**Set lines.** The whole line, without one trailing `;` and spaces, must be:

```
pm.<target>.set(<name>, <value>)
```

- `<name>`: a `'...'` or `"..."` string with no escapes. It must not be empty, start with `@` or `$`, or hold
  braces or spaces.
- `<target>` sets the capture's `scope`:

  | Postman | Specly scope | Why |
  |---|---|---|
  | `pm.environment` | `environment` | the same thing |
  | `pm.globals` | `environment` | globals are imported as an environment; the active one is the closest place. `note` says so |
  | `pm.collectionVariables` | `run` | a response cannot write `collection.yaml`; run values are shared by every request, need no active environment and write no file. `note`: in Postman an environment value of the same name would win; in Specly the run value wins |
  | `pm.variables` | `run` | Postman local variables last for the run |

- `<value>`, the capture's source:
  - `pm.response.code` gives `status: true`.
  - `pm.response.headers.get('<h>')` gives `header: <h>`.
  - `pm.cookies.get('<c>')` gives `cookie: <c>`.
  - `pm.response.json()`, or an alias, followed by accessors, gives `body: <JSONPath>`. The accessors are `.name`,
    `[0]`, `['name']` and `["name"]`, with spaces allowed around them. With no accessor it is `$`. A name that is
    not a JSONPath name (one with `$`) goes in brackets, and `'` and `\` in a key are escaped.
  - `.length`, calls (`.toString()`), `?.`, computed indexes, operators, and anything else do not convert.
- Every capture has the defaults `when: success`, `secret: false` and `enabled: true`. The importer then sets
  `secret: true` on names that look like credentials.
- Two lines that set one name give two rules. The last one wins, as in Postman.

**Aliases.** A top-level `const|let|var <id> = pm.response.json()` declares an alias. It is used only on later lines,
and only when `<id>` is never assigned again (`=`, `+=`, `++` and the like). The alias line is taken out (a
`converted` entry with no `capture`) when a capture used it and no kept line still mentions `<id>`.

**Status tests.** A top-level statement is covered when it is only `pm.response.to.have.status(N)`,
`pm.expect(pm.response.code).to.eql(N)` or `.to.equal(N)`, with N from 100 to 599. A
`pm.test('<name>', function () { ... })` or `pm.test('<name>', () => { ... })` is covered when its body holds only
such checks, all with one N, as is `pm.test('<name>', () => <check>)`. Covered tests are only reported for `test`
scripts.

**Prerequest scripts** never convert, and nothing in them is covered.

## `postman-reimport/<case>/` (PostmanImport.reimport)

Importing a newer export into a collection that was imported before updates it instead of making a copy.

```yaml
# case.yaml
description: <text>
first: <export>             # imported and written first (as the app would)
second: <export>            # the newer export, imported into the user's version
sourceItems: {<Postman item id>: {kind: request | folder, path}}   # the import source afterwards
error: differentSource      # or: the re-import is refused
message: <text>
```

- `current/` is the collection folder as the user has it after editing the first import. It replaces the written
  collection files; the import source stays.
- `expected/` is the merged collection.
- `report.yaml` is the whole `ImportReport`, with `merge`.

The runner also writes the merge and checks that the folder reads back to it, and that the import source on disk is
the new one.

Rules:
- **What is remembered.** Every import writes `.specly/import-source.json` next to the collection. It holds the
  Postman `_postman_id`, each Postman item id with the path it went to, and `base`: the collection exactly as the
  import produced it. Hidden entries are never read as collection files and never pruned.
- **Matching by id.** On a re-import, an item whose Postman id was seen before, and that is still in the same folder,
  keeps its earlier name, and so its file. When Postman renamed it, the report says the name was kept. An item that
  moved to another folder, or has no id, is matched by path.
- **Merging.** The merge is a three-way comparison per item (the collection header, each folder's settings, each
  request, each environment): `base`, the user's collection, and the new import. It is the same comparison as the
  collection reload diff (`ReloadDiffer`).
  - An item only the import changed is updated, added or removed.
  - An item only the user changed keeps the edit.
  - When both changed an item, the user's fields win and the import's other fields are taken. An item one side
    deleted while the other edited it is kept.
  - A request the user added stays.
- **Merge report.** It is `{added, removed, updated: [{item, fields}], conflicts: [{item, kind, yourFields,
  importFields}], keptEdits}`. Items are written `kind:path`. The conflict kinds are `bothChanged`,
  `editedRemovedInImport`, `removedEditedInImport` and `bothAdded`.
- **Refusal.** An export with another `_postman_id` is refused (`differentSource`).
- **Writing.** `ReimportResult.write` writes the merge over the folder (files the merge removed are pruned) and the
  new import source. Secrets are stored only where the store has no value yet.

## `curl/import.yaml` (CurlImport)

```yaml
- {description, command, request: <request file text>, report: [item], secretCandidates?: [candidate]}
- {description, command, error: <message>}
```

**Words.** The command is split as a POSIX shell would:
- single quotes, double quotes, and `$'...'` ANSI-C quotes (as in Chrome's "Copy as cURL (bash)")
- backslash escapes and `\` line continuations
- a leading `$ ` prompt is ignored
- an unquoted `|`, `;` or `&` ends the command, and the rest is dropped

**Options.** Short options can be grouped (`-sSL`) and can carry their value in the same word (`-XPOST`, `-HX:1`).
`--opt=value` is accepted too.

| Option | Becomes |
|---|---|
| URL, `--url` | the URL. With no scheme, `http://` is added (`changed`). A second URL is dropped. |
| `-X`/`--request` | the method. Otherwise: `HEAD` with `-I`/`--head`, `POST` with data or a form, `PUT` with `-T`, else `GET` |
| `-H`/`--header` | a header row. `X;` is an empty value. `X:` (curl removes the header) and `@file` are dropped. |
| `-d`/`--data`/`--data-ascii`, `--data-raw`, `--data-binary`, `--data-urlencode`, `--json` | the body (below) |
| `-G`/`--get` | the data joined with `&` and added to the URL query |
| `-F`/`--form`, `--form-string` | multipart parts (below) |
| `-T`/`--upload-file` | a file body |
| `-u`/`--user` | Basic auth. With no `:`, the password is empty (`changed`). |
| `--oauth2-bearer` | Bearer auth |
| `-b`/`--cookie` | a `Cookie` header when it holds `=`. A cookie file is dropped. |
| `-A`, `-e`, `-r` | `User-Agent`, `Referer` and `Range: bytes=<value>` headers |
| `--compressed` | mapped: Specly always asks for gzip and deflate and decompresses |
| `--digest`, `--ntlm`, `--negotiate`, `--anyauth`, `--aws-sigv4` | dropped, and the request has no auth |
| `-k`, `-L`, `--http*`, `-4`/`-6`, output, timeout, proxy and certificate options | dropped with the reason. Options that take a value consume it. |
| anything else | dropped as an unknown option (its value, if any, is read as the URL or reported) |

**Body from data.**
- The pieces are joined with `&`, as curl does. `--json` pieces are joined with nothing.
- `--data-urlencode` follows curl: `name=value` encodes the value only, `=value` and `value` encode it all, and
  space becomes `%20`.
- The last `Content-Type` header is taken out of the rows and decides the body type:
  - none, or exactly `application/x-www-form-urlencoded`: form fields when every `&` segment has a `=`. Fields are
    decoded, and `+` becomes a space. The report says so when Specly's encoding of them differs from the text.
    Otherwise the text is raw with that content type.
  - exactly `application/json` (or `--json`): `json`
  - anything else: `raw` with that content type
- `--json` also adds an `Accept: application/json` row unless one is given.
- A single `@file` piece (from `-d`, `--data-binary` or `--json`) is a file body. With `-d`, curl would strip line
  breaks, and the report says Specly sends the file as it is. A file mixed with other data is dropped.

**Form parts.**
- `name=value` is a text part, and `;type=` sets its content type.
- `name=@path;type=..;filename=..` is a file part. The path may be in double quotes. Other part parameters are
  dropped.
- `name=<path` becomes a file part (`changed`).
- `--form-string` is always literal text.
- `-d` together with `-F` keeps the form.
- A `Content-Type` other than `multipart/form-data` is dropped.

## `curl/export.yaml` (CurlExport, "Copy as cURL")

```yaml
- description: <text>
  request: <request file text>
  collection: <collection.yaml text after format/name/id>   # its auth and variables
  environment: [{name, value?, secret?}]                    # environment "dev"
  secrets: {<name>: <value>}
  reveal: false              # show secret values
  accessToken: <text>        # with reveal: the session token to show
  singleLine: <text>
  multiLine: <text>
  placeholders: [<name>]     # names shown as {{name}}
```

**Resolving.** The request is resolved as it would be sent, with these differences:
- Every secret prints as `{{name}}` unless revealed. For an identity secret, `name` is the variable's own name.
- A variable with no value prints as `{{name}}` instead of failing.
- Session auth (login, OAuth 2) is placed as its `apply` says, with `{{accessToken}}` unless a token is given and
  revealed.
- `placeholders` lists every name shown this way.

**Printing:**
1. `curl` first, then the URL. `--globoff` follows when the URL has `[]{}`.
2. The method:
   - `-X <method>` only when curl would not use it anyway: `GET` without a body, `POST` with one.
   - `HEAD` without a body prints `--head`.
3. Each header as `-H 'Name: value'`, or `-H 'Name;'` for an empty value.
4. A last `Authorization: Basic` header that decodes to `user:password` prints as `-u 'user:password'`.
5. The body:
   - **json and raw:** `-H 'Content-Type: ..'` (unless a row has one), then `--data-raw`.
   - **form:** one `--data-raw name=value` per enabled field, encoded as Specly sends it (space as `+`).
   - **multipart:**
     - Text parts are `-F name=value`, with `;type=` when the part has a content type.
     - A text value that starts with `@` or `<`, holds `;type=`, or holds `;` without a content type prints as
       `--form-string`.
     - File parts are `-F name=@path;filename=..;type=..`. A path with `;,"\` goes in double quotes.
   - **file:** `-H 'Content-Type: <type or guessed>'`, then `--data-binary @path`. Paths stay relative to the
     collection root.

**Quoting.** Words are quoted the POSIX way: bare when they only hold `A-Za-z0-9-_./:@%+=,^`, else in single
quotes, with `'` written as `'\''`. The single-line form keeps a body's line breaks inside its quotes. The
multi-line form puts each option on its own line, joined by ` \`.

**Round trip.** For every case, the runner imports both forms with `CurlImport` and checks two things:
- The imported request prints the same single-line command again.
- It sends the same request: method, URL, the headers `NIOHTTPTransport.plannedHeaders` writes (names, values, and
  order apart from `Content-Type`) and the body bytes. When a body needs files, only the body type is compared.

A `Content-Type` row is the only thing that does not round-trip as a row: on import it becomes the body's type,
which sends the same header.
