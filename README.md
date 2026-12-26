# d8ctl

Native agent CLI for the Camunda 8 Orchestration Cluster API. A greenfield
spike of the generated half of [c8ctl#767](https://github.com/camunda/c8ctl/issues/767):
one binary, no extra D packages, command surface locked to the
[D SDK](https://github.com/camunda/orchestration-cluster-api-dlang).

See [issue #1](https://github.com/camunda/d8ctl/issues/1) for the design.

## Status

Technical Preview of an idea, not a product. Every Orchestration Cluster REST
operation is a command. Help is progressive. Resource-then-verb and
verb-then-resource both parse.

## Build

LDC ≥ 1.43, dub, libcurl. The SDK comes from
code.dlang.org (`camunda-orchestration-sdk:runtime`, pinned in `dub.json` and
locked in `dub.selections.json`). To build against a local SDK checkout:
`dub add-local ../orchestration-cluster-api-dlang` (undo with `dub remove-local`).

```sh
make generate   # rebuild the catalog from the SDK's spec-metadata.json
make test
make build      # ./d8ctl
```

Same `@safe` contract as the SDK: DIP1000, nosharedaccess, bounds checks on
in release, and the shared [Safer D](https://github.com/camunda/safer-d)
checker (`safer-d-check`, budgets in `safer-d.json`) as a pre-build hook.
**Zero extra dub packages** in the binary: Phobos + the D SDK (which itself
only links libcurl); the checker runs as a tool, not a dependency.

## Usage

`d8` is a short alias for `d8ctl`: the installer and the npm package put both on
your PATH, and shell completion covers both names.

```sh
d8ctl --help
d8ctl cluster --help
d8ctl cluster topology --help
d8ctl cluster topology get --help
d8ctl cluster topology get          # live: GET /topology
d8ctl cluster get topology          # same command, verb-first
d8ctl cluster jobs activate --help
d8ctl cluster jobs activate --type=probe:x --timeout=1000 --maxJobsToActivate=1
d8ctl cluster topology get --dry-run
```

Path parameters are positional, in spec order. Query parameters are
`--name=value`. JSON bodies accept top-level fields as `--name=value`
(see `--help` on the command) and/or a full document via `--body='{…}'`.
`--body` wins on conflict. Nested objects and arrays are JSON strings
(`--filter='{"state":"ACTIVE"}'`). A `oneOf`/`anyOf` body of object
variants (create process instance: by key or by BPMN process id) offers
every variant's fields; a field is required only when every variant
requires it, and the server checks the combination. Other unions stay
`--body` only.

`--order=resource|verb` only changes how help lists commands. Both orders
always parse.

## Output contract

d8ctl is built for agents and scripts, so its output is a contract (#16):

- **stdout** is the API response, unchanged: no envelope, so the OpenAPI
  spec is the output schema. JSON is compact when stdout is not a terminal
  and pretty in one; `--pretty` / `--compact` override. A command whose
  response has no body prints nothing.
- **stderr** carries errors as one JSON line when stderr is not a terminal,
  and as `d8ctl: <message>` in one; `--output=json|text` overrides. An HTTP
  error carries the API's problem fields:

  ```json
  {"error":{"kind":"not-found","status":404,"operation":"getProcessInstance","message":"HTTP 404: Process instance not found","title":"Process instance not found","detail":"No process instance with key 2251799813685249.","type":"about:blank","instance":""}}
  ```

  Warnings are `{"warning":"…"}` lines.
- **Exit codes:**

  | code | `error.kind` |
  | --- | --- |
  | 0 | success |
  | 1 | `other` |
  | 2 | `usage`, `config` |
  | 3 | `auth`: 401 or 403, or token fetch failed |
  | 4 | `not-found`: 404 |
  | 5 | `conflict` (409), `client` (other 4xx) |
  | 6 | `server`: 5xx or backpressure |
  | 7 | `network`: connection, timeout or TLS |

- **Retries.** Every request — cluster and extension calls, and extension
  spec downloads — is retried on a network error (dropped connection, reset,
  TLS handshake failure, timeout) and on HTTP 429/502/503/504, with
  exponential backoff and full jitter. d8ctl uses a CLI-sized window: 6
  attempts, 250 ms base, 4 s cap — about 10 s worst case, ~5 s on average,
  so a few seconds of flaky link (a Tailscale Funnel TLS drop) does not fail
  the step. (The SDK's own defaults — 3 attempts, 100 ms, 2 s — give up within
  ~0.3 s; they suit long-running workers.) Precedence: `--camunda-*` switch >
  profile > environment > d8ctl default for cluster calls; extension calls
  and spec downloads ignore ambient `CAMUNDA_*` variables, so for them it is
  switch > profile > d8ctl default (exporting
  `CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS=1` does not disable their retries). Tune per call
  (`--camunda-sdk-http-retry-max-attempts=10
  --camunda-sdk-http-retry-max-delay-ms=5000`) or in the profile
  (`CAMUNDA_SDK_HTTP_RETRY_MAX_ATTEMPTS`, `…_BASE_DELAY_MS`, `…_MAX_DELAY_MS`).
  A failure after retries says so: the error has `"attempts":6,"elapsedMs":8123`
  and the message ends "(after 6 attempts over 8.1 s)"; a failure without
  them failed on the first attempt (not retryable).
  POST/PUT/PATCH are retried too, so a request that reached the server
  before the connection dropped can be applied twice — the same trade-off
  as `curl --retry`. A retried write's error adds "retried, the request may
  have been applied": check state before retrying a non-idempotent action.
- **`--fields=a,b.c`** trims the JSON response client-side (the API has no
  server-side selection). It applies to the operation's response schema: an
  array → each item; an object with one array of objects (`items`) → each item,
  other top-level fields (`page`) kept, unless you name one: then you get
  exactly the fields you named (`--fields=page.totalItems` prints only the
  count; add `items.x` or bare `items` to get items too); otherwise the
  object itself. With
  several arrays, prefix the array name (`--fields=prs.prKey,prs.status`).
  Dotted paths keep nesting. The whole selection is validated against the
  schema before the request is sent: unknown fields are a usage error
  (exit 2) listing the valid names — a typo never reaches the server, so a
  mutating command cannot create the resource and then hide its key.
  Undeclared fields the server sends are dropped. Not for non-JSON responses
  (usage error), nor for `x-idempotency-key` writes (their output may be the lookup response), and never applied to errors. `--dry-run` shows the selection;
  `--help` lists "Response fields" (`responseFields` in `--help --json`).

  ```sh
  d8ctl cluster process-instances search --filter='{"state":"ACTIVE"}' --fields=processInstanceKey,startDate
  ```
- **`--output=table`** prints a JSON response as an aligned table on stdout
  instead of JSON (JSON stays the default). Rows are a top-level array, the
  items of an `items`-style envelope (`page` and other fields are not shown),
  or the response object as one row. Columns are `--columns=a,b.c` (dotted
  item paths, checked against the item schema before the request is sent;
  a path may not reach inside an array, which shows as one JSON cell),
  else the operation's `x-cli.table.columns` hint, else the first six scalar
  item fields. Lines are cut to the terminal width (`…`); piped output is not
  cut. Cells: strings bare, null empty, objects and arrays as compact JSON.
  Wide characters count two columns. `--fields` does not combine with it
  (use `--columns`). When an operation has its own `columns` (or
  `table-columns`) query or body input, that flag sets the input; use
  `--output=table:a,b.c`, which no request input can own. Operations whose
  success response is declared non-JSON (XML, binary) reject `--output=table`
  before sending.
  Errors keep their usual format. Spec authors set the columns per operation:

  ```json
  "x-cli": {"table": {"columns": ["key", {"path": "spec.name", "header": "NAME"}]}}
  ```

  The `x-cli.table` hint is honoured for runtime extensions only for now: the
  pinned `camunda-schema-bundler` rejects it in the cluster spec (tracked in
  https://github.com/camunda/camunda-schema-bundler/issues/81). Cluster
  operations use `--columns` or the default columns.

  ```sh
  d8ctl cluster process-instances search --output=table --columns=processInstanceKey,state,processDefinitionId
  ```
- **`--help --json`** describes commands as JSON. On a command, it gives the
  invocation, operation, positional arguments, flags (query and body, with
  type and required), whether `--body` is accepted, and the output kind. On a
  namespace, resource or the root, it lists command summaries
  (`d8ctl --help --json` lists them all).

`--pretty`, `--compact`, `--output`, `--columns` and `--json` are reserved global flags.

## Runtime extensions

Beyond the built-in `cluster` namespace, d8ctl can install namespaces
generated at runtime from a running server's OpenAPI spec (first target:
Nano Workforce):

```sh
d8ctl extension add nwf --spec=http://merlin.local:8080/.../app/api-docs/openapi.json [--profile=merlin]
d8ctl nwf --help                    # the namespace, from the cached spec
d8ctl nwf escalations list          # live: GET …/api/escalations
d8ctl nwf feature start --body='{…}' --dry-run
d8ctl extension list [--check]      # installed extensions (age, sha256, source)
d8ctl extension update [nwf|--all]  # re-download (skips on a matching sha256)
d8ctl extension remove nwf
```

The spec is cached under `<configDir>/extensions/<name>/` (`spec.json` byte
for byte plus an `extension.json` manifest, written 0600 in a 0700 dir).
Ordinary `d8ctl <name> …` commands read only the cache — never the network.
The namespace has its own base URL (the spec's `servers[0].url` resolved
against the spec URL, or `--base-url`); a profile supplies only auth and
headers, never its cluster address.

**Profile-relative extensions.** When the same server is reachable by more
than one route (a LAN address at home, a Tailscale URL with basic auth away),
give `--spec` (and `--base-url`, if needed) as root-relative **paths**. The
extension then follows the selected profile, like `cluster` commands do:

```sh
d8ctl extension add nwf --spec=/console/app-view/Workforce/app/api-docs/openapi.json
d8ctl nwf escalations list                      # the active profile's host
d8ctl nwf escalations list --profile=merlin-ts  # same API, the Tailscale route
```

Each call resolves the paths against the origin (`scheme://host:port`) of the
selected profile's REST address: `--profile`, else `D8CTL_PROFILE`, else the
active profile. That profile's credentials go only to its own host, so
following the active profile cannot send them anywhere new. No profile is
stored with the extension; `add`, `update` and `list --check` fetch the spec
through the selected profile into one shared cache. A spec whose server is on
another host is refused (pass `--base-url=<path>`).

Command names come from the spec's `x-cli.command` when present, else from
splitting the `operationId`. `x-cli.command` is a non-empty array of
kebab-case words (nano-ide ADR 0068), used as an exact command path —
`d8ctl <name> w1 … wn`, never reordered; `x-cli.aliases` (arrays of words)
add more paths to the same operation. A string `command` or a duplicate path
is rejected. A path may prefix another (`guide` and `guide skill`): the
command is then also a group, the longest matching path wins, and its
`--help` lists the subcommands. Operations with `x-cli.audience: operator` (or
excluded from the MCP surface with no `x-cli`) are hidden from help and
refused unless you pass `--operator`; `x-cli.exclude` removes them
completely. Extension names are reserved against the built-ins (`cluster`,
`profile`, `extension`, …). See `d8ctl extension --help`.

### Safe retry: `x-idempotency-key`

An operation that is idempotent on a key can say so, and name the read
operation that returns the state for that key:

```yaml
x-idempotency-key:
  field: issue       # body field, path or query parameter holding the key
  lookup: getRun     # operationId of the lookup (same spec)
  lookupParam: key   # its parameter; optional when it has one path parameter
```

`field` can also be a list, when the body has alternative shapes, and a
selector can be a dotted path into a nested body field:

```yaml
x-idempotency-key:
  field: [pr, url]   # the first one present in the request is the key
  lookup: getRun
  lookupParam: key
---
x-idempotency-key:
  field: dispatch.idempotencyKey   # body.dispatch.idempotencyKey
  lookup: getRun
  lookupParam: key
```

A request that carries none of the selectors gets the plain retry and its
"may have been applied" note. An unusable `x-idempotency-key` in an extension
spec does not block the extension: `add`/`update` warn, and that operation
loads without safe retry. (The built-in `cluster` catalog stays strict.)

Failures that provably did not apply (connect/TLS, 429, 503) are retried as
usual. After an ambiguous failure (500, 502, 504, or a network error after
the request may have been sent) d8ctl does not resend blindly: it calls the
lookup with the key. Found (2xx): the request was **applied**, the lookup
response is the output, and a warning says so. Not found (404): **not
applied**, and the write is retried once if the retry limit allows. Any other lookup answer leaves the
state unknown and reports the original error. Operations without the
extension keep the plain retry and its "may have been applied" note. The
built-in `cluster` namespace reads the extension too.

**`x-cli` compatibility for spec authors.** An older d8ctl must keep working
when your spec gains a hint it does not know. When d8ctl loads an extension
spec (`add`, `update`, and each run):

- An unknown `x-cli` key is ignored and the rest loads. `add`/`update` print one
  warning on stderr naming the keys and suggesting an upgrade; commands do not.
- A malformed display hint (such as `table`) is dropped with the same kind of
  warning; the command still works.
- Keys that affect safety or naming (`command`, `aliases`, `audience`,
  `exclude`, `positional`, `mustUnderstand`) stay strict: a malformed one fails
  the install or update, and a failed update keeps the installed copy. An
  unknown key that looks like a typo of `audience` or `exclude` (`exlude`) is
  an error too.
- Unknown and display keys never change visibility: an operation excluded by
  `x-mcp` stays operator-only unless its `x-cli` is empty or sets a safety key.
- A new key that must not be ignored goes in `x-cli.mustUnderstand: ["key", …]`.
  A d8ctl that does not know one of the named keys leaves that operation out,
  with a warning, and loads the rest.

Build-time generation (`make generate`) stays strict: any unknown key is an error.

## Connecting to clusters

d8ctl uses the SDK's `CAMUNDA_*` settings (`CAMUNDA_REST_ADDRESS`,
`CAMUNDA_AUTH_STRATEGY`, `CAMUNDA_CLIENT_ID`, …). There are three ways to supply them.

**Explicit switches.** Every `CAMUNDA_*` key has a `--camunda-*` switch, so a
command can carry its own address and credentials, with no environment set up:

```sh
d8ctl --camunda-rest-address=https://bru-2.zeebe.camunda.io/<cluster-id> \
      --camunda-client-id=… --camunda-client-secret=… \
      --camunda-oauth-url=https://login.cloud.camunda.io/oauth/token \
      --camunda-token-audience=zeebe.camunda.io \
      cluster topology get
```

**Profiles.** Named sets of the same keys, for working with several clusters:

```sh
d8ctl profile add local --camunda-rest-address=http://localhost:8080 --camunda-auth-strategy=NONE
d8ctl profile add prod  --camunda-rest-address=https://… --camunda-client-id=… --camunda-client-secret=…
d8ctl profile add ci --from-env          # snapshot the current CAMUNDA_* variables
d8ctl profile list                       # * marks the active profile
d8ctl profile use prod                   # the default from now on
d8ctl --profile=local cluster topology get   # or D8CTL_PROFILE=local, for one command
d8ctl profile show prod                  # secrets are masked
d8ctl profile use --none                 # back to environment variables only
```

The first profile you add becomes active. Profiles live in
`~/.config/d8ctl/profiles.json` (`%APPDATA%\d8ctl` on Windows; `$XDG_CONFIG_HOME/d8ctl`
or `$D8CTL_CONFIG_DIR` override either), written with mode 0600 because they can
hold secrets. On Windows the file inherits the per-user permissions of `%APPDATA%`.

**Existing c8ctl profiles and Camunda Modeler connections** work as they are.
d8ctl reads them (never writes them) from the same places c8ctl does
(`C8CTL_DATA_DIR`, `C8CTL_MODELER_DIR`, or the platform default), so d8ctl can
replace c8ctl without reconfiguring:

```sh
d8ctl list profiles                          # c8ctl spelling works too
  local                    c8ctl    http://localhost:8080/v2
* modeler:c8run (local)    modeler  http://localhost:8080/v2
d8ctl --profile prod cluster topology get    # a c8ctl profile
d8ctl --profile "modeler:c8run (local)" …    # a Modeler connection (name, or its id)
d8ctl use profile prod                       # d8ctl's own active profile
```

- c8ctl's active profile and tenant (`c8 use profile`, `c8 use tenant`) apply
  until you pick one in d8ctl; `d8ctl profile use --none` ignores them.
- With no profile and no `CAMUNDA_REST_ADDRESS`, d8ctl falls back like c8ctl:
  c8ctl's `CAMUNDA_BASE_URL` / `CAMUNDA_USERNAME` / `CAMUNDA_PASSWORD` variables,
  then c8ctl's `local` profile.
- Auth is chosen as c8ctl chooses it: OAuth if a client id and secret are set,
  else Basic, else none. c8ctl's custom `headers` map to
  `CAMUNDA_DEFAULT_HEADERS`.
- A name resolves d8ctl first, then c8ctl, then Modeler.

**Environment variables.** As for every Camunda SDK.

When the same key comes from more than one place, the highest wins:

1. `--camunda-*` switches
2. the selected profile: `--profile`, else `D8CTL_PROFILE`, else d8ctl's active
   profile, else c8ctl's
3. `CAMUNDA_*` environment variables
4. c8ctl's `CAMUNDA_BASE_URL` variables, else c8ctl's `local` profile
5. SDK defaults

**Custom HTTP headers.** `--header 'Name: value'` (repeatable, curl syntax)
adds a header to every API request of one command, or stores it with
`profile add`. The SDK key is `CAMUNDA_DEFAULT_HEADERS`, a JSON object
(`--camunda-default-headers='{"X-Api-Key":"…"}'`, the env var, or
`--from-env`). Headers merge per name, case-insensitively: `--header` >
profile / `--camunda-default-headers` > env. They are applied last, so they
may replace `Authorization` (as in c8ctl), and are never sent to the OAuth
token endpoint. Values are masked in `profile show` and `--dry-run`.

**Caller label (`NANO_AGENT_ID`).** When `NANO_AGENT_ID` is set, its value is
sent as `X-Nano-Agent-Id` on extension operations, so a server can tell agents
and scripts that share credentials apart. It is a label, not a credential.
It is never sent to the Camunda API or on spec downloads, and like other
headers it reaches an extension only when a profile is selected for it (an
extension called with no profile gets no ambient headers). An explicitly
configured `X-Nano-Agent-Id` header wins. The value must be 1-128 characters
from `[A-Za-z0-9._:/@-]`; otherwise it is left out with a warning on stderr.
`--dry-run` lists it like other custom headers.

```sh
d8ctl --header 'X-Api-Key: …' cluster topology get
d8ctl profile add gw --camunda-rest-address=https://gw/v2 --header 'X-Api-Key: …'
```

`d8ctl profile --help` lists every switch.

## Install

```sh
brew install camunda/tap/d8ctl        # macOS, Linux
npm install -g @camunda8/d8ctl        # or: npx @camunda8/d8ctl …
curl -fsSL https://raw.githubusercontent.com/camunda/d8ctl/main/scripts/install.sh | sh   # Linux, macOS
```

The install script picks `d8ctl-{linux,darwin}-{amd64,arm64}` from the newest
release, checks it against its `.sha256`, and installs it to `/usr/local/bin`
if writable, else `~/.local/bin`. Options go after `sh -s --`:
`--version vX.Y.Z`, `--prefix DIR`, `--dry-run`.

Or download the binary for your platform from
[Releases](https://github.com/camunda/d8ctl/releases): `d8ctl-darwin-arm64`,
`d8ctl-darwin-amd64`, `d8ctl-linux-amd64`, `d8ctl-linux-arm64`, or
`d8ctl-windows-amd64.exe`. Each has a `.sha256` file to check it against. The
Linux binaries need glibc 2.31 or newer (Ubuntu 20.04) and `libcurl4`. On
Windows d8ctl uses the system's HTTP stack (WinHTTP), so nothing else is needed.

### Shell completion

Homebrew sets up completion for bash, zsh and fish. Otherwise:

```sh
d8ctl completion install                # adds it to ~/.bashrc or ~/.zshrc, or fish's completions dir
source <(d8ctl completion bash)         # or zsh; just this session
d8ctl completion fish | source
d8ctl completion powershell | Out-String | Invoke-Expression   # add to $PROFILE
```

Tab completes namespaces (including installed extensions), resources and
verbs in either order, each command's flags with their descriptions, values
the spec lists (`--ownerType=<Tab>`), `true`/`false`, profile names and
extension names. The script asks d8ctl on each Tab (`d8ctl __complete
<words…>`, a few milliseconds, never the network), so a new extension or
profile completes at once. Agents can call `__complete` too: it prints one
`value<TAB>description` per line, then a `:N` directive line (1 = no space after).

## Releases

Pushes to `main` cut a GitHub Release (`vX.Y.Z`) with the binaries above,
built after the version is resolved, so each reports its own version. The
same binaries go to npm ([npm/README.md](npm/README.md)), and the Homebrew
tap [camunda/homebrew-tap](https://github.com/camunda/homebrew-tap) picks
up new releases on its own. The explainer site is `docs/` →
[camunda.github.io/d8ctl](https://camunda.github.io/d8ctl/).

## Generation

The spec comes straight from [camunda/camunda](https://github.com/camunda/camunda)
(`zeebe/gateway-protocol/src/main/proto/v2`), fetched and bundled by
`camunda-schema-bundler`, the same pipeline as the JS and D SDKs:

```sh
npm install
make generate                          # bundle camunda/camunda main, then rebuild the catalog
SPEC_REF=<branch|tag|sha> make generate
make generate-local                    # rebuild from the committed external-spec/bundled/
```

`scripts/generate.d` (`dub run --single scripts/generate.d`; needs only LDC and
dub) reads `external-spec/bundled/{rest-api.bundle,spec-metadata}.json` and
writes `source/d8ctl/generated/catalog.d` (one row per operation; 247 today).
The naming and flag rules live in `source/d8ctl/specmodel.d`, which reads
the spec with `camunda-orchestration-sdk:openapi`. It also works on plain
OpenAPI documents without Camunda `spec-metadata.json`.
Do not hand-edit the catalog. There is no per-operation handler — dispatch
walks the table and calls `Transport.requestJson` / `requestVoid` / `requestText`
from `camunda-orchestration-sdk:runtime`.

Multipart operations (`createDeployment`, `createDocument`, `createDocuments`)
are refused until we add file flags.

## License

Apache-2.0.
