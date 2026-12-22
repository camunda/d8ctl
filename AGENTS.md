# AGENTS.md

> This repo follows the central Camunda AGENTS guidelines:
> https://raw.githubusercontent.com/camunda/.github/refs/heads/main/AGENTS.md
> The instructions below extend those and take precedence on conflict.

## Role & boundary

**d8ctl** is a greenfield spike of a native, generated CLI for the Camunda 8
Orchestration Cluster API. Design: https://github.com/camunda/d8ctl/issues/1.
It is not a replacement for c8ctl.

The command surface is generated from the Orchestration Cluster spec, fetched
from camunda/camunda and bundled by `camunda-schema-bundler` (`npm run
bundle:spec`, `SPEC_REF` default `main`) into the committed `external-spec/bundled/`.
There is no hand-written per-operation handler.

Transport: `camunda-orchestration-sdk:runtime` from
[orchestration-cluster-api-dlang](https://github.com/camunda/orchestration-cluster-api-dlang)
(code.dlang.org `camunda-orchestration-sdk:runtime` and `:openapi` `~>11.0.0`, the `main`/11.x line; bump it in `dub.json` and refresh `dub.selections.json` with `dub upgrade`). The SDK is not a spec source; `:openapi` is only its hardened OpenAPI reader.

## Path map

| Path | Ownership |
| --- | --- |
| `source/d8ctl/app.d` | Entry + `run`. |
| `source/d8ctl/parse.d` | Argv. Accepts both resource-verb and verb-resource. |
| `source/d8ctl/help.d` | Progressive help. |
| `source/d8ctl/profiles.d` | Profiles (`profiles.json`) and `--camunda-*` switches → SDK config overrides. Precedence: switches > profile > env. |
| `source/d8ctl/compat.d` | Read-only c8ctl profiles/session and Camunda Modeler connections, mapped to SDK keys as c8ctl maps them. |
| `source/d8ctl/dispatch.d` | Generic live HTTP via `Transport.request*` (`camunda-orchestration-sdk:runtime`). |
| `source/d8ctl/catalog.d` | Lookups over the generated table. |
| `source/d8ctl/generated/catalog.d` | **Generated.** `make generate`. Never hand-edit. |
| `source/d8ctl/version_.d` | SemVer stamp (`scripts/prepare-release.sh`). |
| `source/d8ctl/specmodel.d` | OpenAPI (+ optional Camunda spec-metadata) → command model: kebab flags, body flags, root server, `x-cli`. Bundled cluster names come from `spec-metadata.json` `operations[].cli` (camunda-schema-bundler ≥ 2.6.0; missing `cli` fails generation). `computeCliNaming` (verb/resource split, deterministic collisions) names runtime extensions only, held to the bundler's vectors (`test/fixtures/naming/cli-naming.json`) and to the 0.13.0 golden names (`test/fixtures/naming/catalog-0.13.0.json`). Throws, never exits. |
| `source/d8ctl/completion.d` | Shell completion (#34): `completion bash/zsh/fish/powershell/install` scripts and the dynamic `__complete` answerer (catalog, extensions, profiles; offline). `complete --json` (#46) is the program protocol over the same answers; `catalog --json` (#46, `help.d`) is the loaded surface as one tree. Argv stays the only eval: no `d8ctl eval`. Smoke-tested by `scripts/test-completion.sh`. |
| `source/d8ctl/extensions.d` | Runtime extensions (#9): `extension add/list/update/remove`, the `<configDir>/extensions/<name>/` cache (spec + manifest, 0600/0700, atomic), and the model built from it. Profile-relative extensions (#25) resolve path `--spec`/`--base-url` against the selected profile's origin per call. |
| `scripts/generate.d` | Thin catalog generator (`dub run --single`). Reads `external-spec/bundled/`, calls `specmodel`. |
| `external-spec/bundled/` | Bundled spec + `spec-metadata.json` (`npm run bundle:spec`). Committed. |
| `test/fixtures/naming/` | `cli-naming.json`: vendored from the `camunda-schema-bundler` package's `fixtures/` (refresh on a bundler bump). `catalog-0.13.0.json`: golden 0.13.0 names; a naming difference must be listed with its reason in the golden unittest in `specmodel.d`. |
| `safer-d.json` | [Safer D](https://github.com/camunda/safer-d) checker config: `ioModules` and budgets. Budgets only go down (`dub run -q "safer-d:check@~>2.0" -- --ratchet`); raising one needs a reason in the PR. |
| `scripts/test-wire.sh`, `scripts/wire-listener.py` | Wire-level custom-header test (#11): an out-of-process python3 loopback listener records requests; `make test-wire` (part of `make check`) and CI. Skips when python3 or loopback is unavailable. |
| `scripts/test-idempotency.sh`, `scripts/idempotency-listener.py` | `x-idempotency-key` (#42) wire test: ambiguous 504, then the lookup decides applied / not applied. Runs in `make test-wire` and CI. |
| `scripts/prepare-release.sh` | Stamps `dub.json` + `version_.d` (the release builds, then semantic-release). |
| `scripts/install.sh` | `curl \| sh` installer (#3): POSIX sh, picks the release asset by `uname`, verifies `.sha256`. "Latest" comes from the releases list (releases are pre-releases, `/releases/latest` 404s). |
| `scripts/npm-stage.sh`, `npm/` | npm packages from the release binaries: `@camunda8/d8ctl` (launcher `npm/d8ctl/bin/d8ctl.js`) + one per platform. `npm/README.md` has the first-publish steps. |
| `docs/` | GitHub Pages explainer (`camunda.github.io/d8ctl`). |

## Strictness

LDC ≥ 1.43 only. Every module `@safe:`. `-preview=dip1000 -preview=nosharedaccess`.
Release keeps `-boundscheck=on`. No extra dub packages beyond the SDK's `:runtime` and `:openapi`. No raw threads,
`__gshared`, or `union` outside `safeio.d`.

The rules are Safer D's (SD001–SD024, see
https://github.com/camunda/safer-d/blob/main/SAFER-D.md), run by
`safer-d-check` as the `dub.json` pre-build hook, in `make lint` and in CI.
It runs as a tool (`dub run -q "safer-d:check@~>2.0"`, quote the version or
the shell reads `>2` as a redirect), not as a library dependency.

## Releases

Pushes to `main` run `.github/workflows/release.yml`:
1. `version` dry-runs semantic-release to get the next version (none due means nothing else runs).
2. `build` stamps it and builds linux/darwin amd64+arm64 and windows amd64; each binary must report that version.
3. `release` (semantic-release) tags `vX.Y.Z` and attaches the binaries to a GitHub Release.
4. `npm` publishes the same binaries to npm when the repo variable `NPM_PUBLISH` is `true`.

Homebrew lives in [camunda/homebrew-tap](https://github.com/camunda/homebrew-tap), which picks up new releases itself. `curl | sh` is `scripts/install.sh`.

## Commands

```bash
make generate        # bundle from camunda/camunda + rebuild catalog
make generate-local  # rebuild from the committed bundle (CI drift gate)
make test
make lint
make check
```
