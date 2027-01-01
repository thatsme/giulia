# Giulia REST API Reference

> **Document version**: Build 317 · v0.5.0 · 2026-12-30

Complete reference for all REST API endpoints exposed by the Giulia daemon on port 4000.

**Base URL:** `http://localhost:4000`

**Content-Type:** All POST endpoints accept `application/json`. All responses return `application/json` unless otherwise noted.

**Path Convention:** Most GET endpoints under `/api/index` and `/api/knowledge` require `?path=P` where `P` is the project path: either the host-side path (for example `/path/to/my_app`), which `PathMapper` translates to the container path, or the container path itself (`/projects/my_app`). POST endpoints take `path` in the JSON body. The examples use the container path `/projects/Giulia`.

**Authentication:** REST endpoints have no authentication. The MCP endpoint (`/mcp`) requires a Bearer token via the `GIULIA_MCP_KEY` environment variable. Giulia is a local development tool designed for localhost access only. It is not designed for network exposure -- do not bind to 0.0.0.0 or expose port 4000 to untrusted networks. See [SECURITY.md](../SECURITY.md) for the full threat model.

**MCP Access:** All tool endpoints except [Project sources](#project-sources) are also available via the Model Context Protocol at `/mcp`. See the [MCP](#mcp) section for setup and usage.

---

## Table of Contents

1. [Core](#core) (6 endpoints)
2. [Index](#index) (10 endpoints)
3. [Knowledge](#knowledge) (31 endpoints)
4. [Intelligence](#intelligence) (6 endpoints)
5. [Runtime](#runtime) (16 endpoints)
6. [Search](#search) (3 endpoints)
7. [Monitor](#monitor) (5 endpoints, and the monitor interface pages)
8. [Discovery](#discovery) (5 endpoints)
9. [Project sources](#project-sources) (4 endpoints, and 3 for [access tokens](#access-tokens))
10. [MCP](#mcp) (Model Context Protocol)

---

## Core

Root-level endpoints defined in `Giulia.Daemon.Endpoint`. These handle health checks, command execution, project management, and debugging.

### GET /health

Health check. Returns daemon status, Erlang node name, version, and the active
host↔container path mappings.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/health
```

**Response:**

```json
{
  "status": "ok",
  "node": "worker@giulia-worker.local",
  "version": "v0.5.0.317",
  "paths": {
    "in_container": true,
    "mappings": [
      { "host": "/srv/code", "container": "/projects" }
    ],
    "warning": null
  }
}
```

`paths.warning` is `null` while path translation is configured. It carries a
message when the daemon runs in a container with no mapping to translate
against — the condition under which host paths sent by clients resolve to
themselves and every scan silently returns nothing.

---

### POST /api/ping

Lightweight ping. Checks whether a project context is active for the given path.

**Parameters (JSON body):**

| Field  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl -X POST http://localhost:4000/api/ping \
  -H "Content-Type: application/json" \
  -d '{"path": "/projects/Giulia"}'
```

**Response:**

```json
{
  "status": "ok",
  "path": "/projects/Giulia"
}
```

---

### GET /api/status

Daemon status. Returns node name, uptime, and active project count.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/status
```

**Response:**

```json
{
  "node": "worker@giulia-worker.local",
  "started_at": "2026-03-16T10:00:00Z",
  "uptime_seconds": 0,
  "active_projects": 2
}
```

---

### GET /api/projects

List all active project contexts managed by the daemon.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/projects
```

**Response:**

```json
{
  "projects": [
    {
      "alive": true,
      "pid": "#PID<0.86157.0>",
      "path": "/projects/Giulia",
      "started_at": "2026-12-14T15:34:50.472133Z"
    },
    {
      "alive": true,
      "pid": null,
      "path": "/projects/plug",
      "started_at": null,
      "source": "scanned"
    }
  ]
}
```

---

### POST /api/init

Initialize a project context. Reads `GIULIA.md` and starts a `ProjectContext` GenServer. A project that is not yet indexed is scanned; one already indexed and ready is not rescanned.

**Parameters (JSON body):**

| Field  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |
| `opts` | No       | Initialization options (map) |

**Example:**

```bash
curl -X POST http://localhost:4000/api/init \
  -H "Content-Type: application/json" \
  -d '{"path": "/path/to/my_app"}'
```

**Response:**

```json
{
  "status": "initialized",
  "path": "/projects/MyApp"
}
```

---

### GET /api/debug/paths

Debug endpoint. Shows current path mappings between host and container paths.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/debug/paths
```

**Response:**

```json
{
  "mappings": [
    {
      "host": "/path/to/projects",
      "container": "/projects"
    }
  ],
  "in_container": true
}
```

---

## Index

AST index endpoints backed by ETS. Managed by `Giulia.Daemon.Routers.Index`.

### GET /api/index/modules

List all indexed modules in a project.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/index/modules?path=/projects/Giulia"
```

**Response:**

```json
{
  "count": 403,
  "modules": [
    {
      "line": 15,
      "name": "Fixture.Conditional.Application",
      "file": "/projects/Giulia/test/fixtures/extraction/supervision_conditional.ex"
    },
    {
      "line": 11,
      "name": "Fixture.Dynamic.Application",
      "file": "/projects/Giulia/test/fixtures/extraction/supervision_dynamic.ex"
    }
  ]
}
```

---

### GET /api/index/functions

List functions in a project, optionally filtered by module.

**Parameters (query string):**

| Param    | Required | Description                        |
|----------|----------|------------------------------------|
| `path`   | Yes      | Host-side project path             |
| `module` | No       | Filter by module name (e.g., `Giulia.Context.ScanLog`) |

**Example:**

```bash
curl "http://localhost:4000/api/index/functions?path=/projects/Giulia&module=Giulia.Context.ScanLog"
```

**Response:**

```json
{
  "count": 7,
  "functions": [
    {
      "arity": 3,
      "line": 87,
      "module": "Giulia.Context.ScanLog",
      "name": "add",
      "type": "defp",
      "file": "/projects/Giulia/lib/giulia/context/scan_log.ex",
      "complexity": 0
    },
    {
      "arity": 2,
      "line": 74,
      "module": "Giulia.Context.ScanLog",
      "name": "entries",
      "type": "def",
      "file": "/projects/Giulia/lib/giulia/context/scan_log.ex",
      "complexity": 0
    }
  ],
  "module": "Giulia.Context.ScanLog"
}
```

Two keys appear only on some entries: `generated` (`defrecord`, `defrecordp` or `defexception`) on functions a record or exception macro defines, and `impl: true` on a definition that follows `@impl true` or `@impl Mod` (a behaviour callback; `dead_code` does not report it).

---

### GET /api/index/module_details

Full module metadata including file path, moduledoc, functions, types, specs, callbacks, struct fields, behaviours and implementers.

`details` is plain text. The moduledoc, struct, types, callbacks, behaviours and implementers lines are omitted when empty. `Behaviours:` lists the module's `@behaviour` declarations, external ones included; a short name is resolved through the file's `alias` entries. `Implementers:`, on a behaviour module, lists the project modules that declare `@behaviour` for it, sorted. Only `@behaviour` counts as implementing — `use` does not. Imports are recorded per file, so a file's `@behaviour` lines belong to its first module.

**Parameters (query string):**

| Param    | Required | Description            |
|----------|----------|------------------------|
| `path`   | Yes      | Host-side project path |
| `module` | Yes      | Module name            |

**Example:**

```bash
curl "http://localhost:4000/api/index/module_details?path=/projects/Giulia&module=Giulia.Enrichment.Source"
```

**Response:**

```json
{
  "module": "App.Channel",
  "details": "=== App.Channel ===\nFile: /projects/app/lib/app/channel.ex\n..."
}
```

`details`, rendered, for a behaviour module:

```text
=== App.Channel ===
File: /projects/app/lib/app/channel.ex

Moduledoc:
  Secure channel operations shared by client and server.

Callbacks: channel_id/1, lock/3, unlock/3

Implementers: App.Client.Channel, App.Server.Channel

Public functions (0):

Private functions (0):

Specs defined: 0
```

and for one of its implementers, the same layout with `Behaviours: App.Channel, GenServer` in place of `Callbacks:` and `Implementers:`.

---

### GET /api/index/summary

Project shape overview with aggregate counts.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/index/summary?path=/projects/Giulia"
```

**Response:**

```json
{
  "summary": "138 modules, 1418 functions, 95 types, 312 specs, 14 structs, 28 callbacks"
}
```

---

### GET /api/index/status

Indexer status including scan state, cache warmth, Merkle root and, for a
project, compile coverage.

**Parameters:** `path` (optional, query): project path for per-project status.
Without `path`, the status of the most recently active project is returned.

`status` is the project's scan state:

| `status` | Meaning |
|---|---|
| `scanning` | Source files are being parsed and indexed. |
| `building` | Files are indexed; the xref compile and the knowledge graph build are running, and the graph is not yet published. |
| `idle` | The project is ready: its index and knowledge graph are published. Metric caches and embeddings may still be filling in. |
| `empty` | The scan completed with zero source files (wrong path or over-aggressive ignore rules). |
| `failed` | The scan or the graph build failed; `error` holds the reason. |

Target projects are compiled once with `MIX_ENV=test`, so test-only
`elixirc_paths` entries such as `test/support` have BEAMs. `compile_coverage`
compares the `:dev` and `:test` clauses of `elixirc_paths` in `mix.exs`:
`missing_paths` lists paths that `:dev` compiles and `:test` leaves out, and
`complete` is `false` when any exist, when either clause cannot be resolved
statically, or when the project has no `mix.exs`. `reason` explains a
`false`.

`compile` reports the outcome of the project's last compile for xref
analysis since the daemon started:

| `status` | Meaning |
|---|---|
| `ok` | `mix compile` succeeded; xref call edges come from this compile. |
| `failed` | `mix compile` exited non-zero, or could not be run. The xref call edges come from BEAM files of an earlier compile, if any exist, and may not match the current source. `exit_code` holds the exit status (`null` when the command could not be run) and `output` the last 500 characters of the compiler output, where Mix prints the error. |
| `skipped` | No compile was attempted: the project has no `mix.exs`, or it is the source tree the daemon itself runs from. |
| `not_run` | No compile has run for the project since the daemon started, for example after a restore from the persistent cache. |

`at` is the time of the compile, `null` for `not_run`.

`freshness` reports how far the index is behind the files on disk (see
[Index freshness](#index-freshness)); `null` while the project is not
indexed or a scan of it is running.

`enrichments` lists the external-tool output ingested for the project
(`POST /api/index/enrichment`), one entry per tool: `tool`, `run_at` (the
last ingest), `findings` (how many it stored) and `by_check` (findings per
check, e.g. `{"uncovered": 831, "partially_covered": 77}` for coverage).
`run_at` and `findings` are `null` and `by_check` empty for an ingest
recorded by an earlier build. An empty list: nothing ingested.

`toolchain` compares the Elixir and OTP versions the project declares with
the daemon's own: `project` (`elixir_requirement` from `mix.exs`, pinned
`elixir` and `otp` from `.tool-versions` or `mise.toml`, and the `sources`
read), `daemon` (`elixir`, `otp`), and `mismatches`: the daemon's Elixir does
not satisfy the requirement, a pinned Elixir differs in major or minor
version, or a pinned OTP release differs. The files are read as text, never
executed. A project that only states a requirement the daemon satisfies has
no mismatch.

`refreshing` is present while a refresh runs (`{"started_at": ...}`); the
project stays `idle` and answers from its current index meanwhile.
`last_refresh` describes the last refresh: `status` `ok` (with `reindexed`
and `removed` file counts), `unchanged` (nothing to re-index) or `failed`
(with `error`; the previous index stayed in place), and `at`. A refresh that
dies while writing its result leaves the project `failed` and starts a full
scan.

**Example:**

```bash
curl http://localhost:4000/api/index/status
```

**Response:**

```json
{
  "status": "idle",
  "project_path": "/projects/Giulia",
  "file_count": 138,
  "last_scan": "2026-03-16T10:05:00Z",
  "cache_status": "warm",
  "merkle_root": "a1b2c3d4e5f6",
  "compile_coverage": {
    "env": "test",
    "complete": true,
    "missing_paths": [],
    "reason": null
  },
  "compile": {
    "status": "ok",
    "exit_code": 0,
    "output": null,
    "at": "2026-03-16T10:05:04Z"
  },
  "freshness": {
    "stale": 2,
    "changed": 1,
    "added": 1,
    "deleted": 0,
    "sample": ["lib/giulia/context/indexer.ex", "lib/giulia/context/freshness.ex"],
    "checked_at": "2026-03-16T10:20:41Z"
  }
}
```

---

### POST /api/index/scan

Bring a project's index up to date.

- **Refresh** (`force` absent or `false`, project already indexed and idle): only the files changed, added or deleted since they were indexed are re-indexed, in the background. The project keeps answering from its current index meanwhile (no 409; responses carry `x-giulia-index-refreshing: true`); the new ASTs, file list and graph replace the old ones in one step once the graph is built. The response says `"status": "refreshing"`.
- **Scan** (`force: true`, or a project not indexed yet): a full scan; scan-gated endpoints answer 409 until it completes. The response says `"status": "scanning"`.

A request while a scan or refresh of the project is running is ignored and reports the one running.

**Parameters (JSON body):**

| Field  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |
| `force` | No      | `true`: full scan, re-extracting every file and bypassing the persistent AST cache (default `false`: refresh of an indexed project) |

**Example:**

```bash
curl -X POST http://localhost:4000/api/index/scan \
  -H "Content-Type: application/json" \
  -d '{"path": "/projects/Giulia"}'
```

**Response:**

```json
{
  "status": "scanning",
  "path": "/projects/Giulia",
  "force": false
}
```

---

### POST /api/index/verify

Merkle tree integrity verification. Recomputes hashes and compares against stored tree.

**Parameters (JSON body):**

| Field  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl -X POST http://localhost:4000/api/index/verify \
  -H "Content-Type: application/json" \
  -d '{"path": "/projects/Giulia"}'
```

**Response:**

```json
{
  "status": "ok",
  "verified": true,
  "root": "a1b2c3d4e5f6",
  "leaf_count": 138
}
```

---

### POST /api/index/compact

Trigger CubDB compaction to reclaim disk space from the persistence layer. With `include: "arcade"`, also prune stale build_id rows from ArcadeDB (`CALLS` + `DEPENDS_ON` edges older than the configured retention window in `priv/config/scan_defaults.json :arcade_history_builds`).

**Parameters (JSON body):**

| Field     | Required | Description                                                                                |
|-----------|----------|--------------------------------------------------------------------------------------------|
| `path`    | Yes      | Host-side project path                                                                     |
| `include` | No       | Set to `"arcade"` to additionally prune stale ArcadeDB build_id rows. Default: CubDB only. |

**Example (CubDB only):**

```bash
curl -X POST http://localhost:4000/api/index/compact \
  -H "Content-Type: application/json" \
  -d '{"path": "/projects/Giulia"}'
```

**Response:**

```json
{
  "status": "compacting",
  "path": "/projects/Giulia"
}
```

**Example (with Arcade prune):**

```bash
curl -X POST http://localhost:4000/api/index/compact \
  -H "Content-Type: application/json" \
  -d '{"path": "/projects/Giulia", "include": "arcade"}'
```

**Response (with Arcade prune):**

```json
{
  "status": "compacting",
  "path": "/projects/Giulia",
  "arcade": {
    "retention": 10,
    "pruned": {
      "kept": 10,
      "pruned": 3,
      "keep_from": 157,
      "calls": "ok",
      "depends_on": "ok"
    }
  }
}
```

When fewer builds exist than the retention window, `pruned.pruned` is `0` and the `keep_from` field is omitted. The retention window is configurable via `arcade_history_builds` (default 10, clamped ≥3). Without periodic pruning, `verify_l3.count_parity` would report `l3_exceeds_l1` reliably even on a healthy system as builds accumulate.

---

### POST /api/index/enrichment

Ingest output from external Elixir tools (Credo, Dialyzer, Sobelow, test coverage) and attach findings to graph vertices. Replaces all prior findings for the `(tool, project)` pair atomically — re-running an ingest is idempotent. Findings persist across source rescans (decoupled lifecycle: tool ingest cadence is typically per-PR, source scan cadence is per-edit).

The project must be indexed: findings are resolved to functions through the index. While the project is being scanned, or rebuilt from its cache after a daemon restart, the ingest is refused with 409; a project with a cache but no index in memory starts that rebuild. Poll `GET /api/index/status` until the project is ready, then ingest again. The same rule applies to the MCP `index_enrichment` tool, whose error message carries the hint.

**Parameters (JSON body):**

| Field          | Required | Description                                                                                              |
|----------------|----------|----------------------------------------------------------------------------------------------------------|
| `tool`         | Yes      | Tool name as registered in `priv/config/enrichment_sources.json` (`"credo"`, `"dialyzer"`, `"sobelow"`, `"coverage"`) |
| `project`      | Yes      | Host-side project path                                                                                   |
| `payload_path` | Yes      | Absolute or project-relative path to the tool's JSON output. Must fall under one of `enrichment_payload_roots` from `scan_defaults.json` (rejects with HTTP 422 otherwise — prevents arbitrary file read) |

**Example:**

```bash
mix credo --format json > /tmp/credo.json
curl -X POST http://localhost:4000/api/index/enrichment \
  -H "Content-Type: application/json" \
  -d '{"tool": "credo", "project": "/projects/Giulia", "payload_path": "/tmp/credo.json"}'
```

Payload formats per tool:

| Tool | Command | Severity |
|---|---|---|
| `credo` | `mix credo --format json` | Credo category, mapped in `enrichment_sources.json` |
| `dialyzer` | `mix dialyzer --format short` | Warning name (47 dialyxir names) |
| `sobelow` | `mix sobelow --format json` | Confidence group: high → error, medium → warning, low → info. The check is the finding type's prefix (`Misc.BinToTerm`, `SQL.Query`); a finding in a configuration file or without a line attaches to a module |
| `coverage` | `mix coveralls.json` (ExCoveralls; report at `cover/excoveralls.json`) | Per function: `uncovered` (warning) when no executable line of it ran in the tests, `partially_covered` (info) when some did; each finding carries `covered_lines` and `relevant_lines`. A function's lines run from its first line to the line before the next function. Fully covered functions and files absent from the report give no finding |

**Response:**

```json
{
  "tool": "credo",
  "ingested": 98,
  "targets": 81,
  "replaced": 0
}
```

`ingested` is the total finding count; `targets` is the number of unique graph vertices the findings attach to (multiple findings can share a target); `replaced` is the prior count that was overwritten by the new ingest (0 on first run).

**Errors:**

| HTTP | Reason                                                                            |
|------|-----------------------------------------------------------------------------------|
| 422  | Missing or invalid `:tool` / `:project` / `:payload_path`                         |
| 422  | Project path doesn't resolve to an existing directory                             |
| 422  | `payload_path` not under any allowed root (`enrichment_payload_roots`)            |
| 422  | `payload_path` is not a regular file (directory, symlink to dir, missing)         |
| 422  | Tool not registered in `enrichment_sources.json`                                  |
| 422  | Tool's parser failed on the payload (malformed JSON, unexpected schema)           |
| 409  | Project not ready: `state` `scan_in_progress` (scan or rebuild running; poll `GET /api/index/status`) or `not_indexed` (never scanned: `POST /api/index/scan` first), with `error`, `path` and `hint` |

---

### GET /api/index/complexity

Rank functions by cognitive complexity (Sonar-style, nesting-aware scoring).
The score of a function with several clauses is the sum over its clauses. A function with its own `rescue`, `catch`, `else` or `after` scores like the same body in a `try`.

**Parameters (query string):**

| Param    | Required | Description                              |
|----------|----------|------------------------------------------|
| `path`   | Yes      | Host-side project path                   |
| `module` | No       | Filter by module name                    |
| `min`    | No       | Minimum complexity threshold (default: 0) |
| `limit`  | No       | Max results to return (default: 50)      |

**Example:**

```bash
curl "http://localhost:4000/api/index/complexity?path=/projects/Giulia&min=5&limit=10"
```

**Response:**

```json
{
  "count": 10,
  "functions": [
    {
      "arity": 3,
      "line": 347,
      "module": "Giulia.Knowledge.Metrics",
      "name": "dead_code_with_asts",
      "type": "def",
      "file": "/projects/Giulia/lib/giulia/knowledge/metrics.ex",
      "complexity": 30
    },
    {
      "arity": 3,
      "line": 181,
      "module": "Giulia.Knowledge.Insights",
      "name": "find_unprotected_hubs",
      "type": "def",
      "file": "/projects/Giulia/lib/giulia/knowledge/insights.ex",
      "complexity": 15
    }
  ],
  "module": null,
  "min_complexity": 5
}
```

---

## Knowledge

Property Graph topology analysis endpoints. Managed by `Giulia.Daemon.Routers.Knowledge`. This is the largest category with 31 endpoints.

All GET endpoints require `?path=P` in the query string.

### GET /api/knowledge/stats

Graph statistics: vertex/edge counts, connected components, top hub modules.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/stats?path=/projects/Giulia"
```

**Response:**

```json
{
  "vertices": 3235,
  "edges": 4153,
  "components": 802,
  "hubs": [
    {
      "module": "GenServer",
      "degree": 84
    },
    {
      "module": "Giulia.Context.Store",
      "degree": 61
    }
  ],
  "type_counts": {
    "functions": 2799,
    "modules": 408,
    "behaviours": 4,
    "structs": 0
  }
}
```

---

### GET /api/knowledge/dependents

Find all modules that depend on a given module (downstream blast radius).

**Parameters (query string):**

| Param    | Required | Description            |
|----------|----------|------------------------|
| `path`   | Yes      | Host-side project path |
| `module` | Yes      | Target module name     |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/dependents?path=/projects/Giulia&module=Giulia.Daemon.Helpers"
```

**Response:**

```json
{
  "module": "Giulia.Daemon.Helpers",
  "dependents": [
    "Giulia.Daemon.Routers.Index",
    "Giulia.Daemon.Routers.Knowledge",
    "Giulia.Daemon.Routers.Runtime"
  ],
  "count": 9
}
```

---

### GET /api/knowledge/dependencies

Find all modules that a given module depends on (upstream dependencies).

**Parameters (query string):**

| Param    | Required | Description            |
|----------|----------|------------------------|
| `path`   | Yes      | Host-side project path |
| `module` | Yes      | Target module name     |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/dependencies?path=/projects/Giulia&module=Giulia.Daemon.Routers.Index"
```

**Response:**

```json
{
  "module": "Giulia.Daemon.Routers.Index",
  "dependencies": [
    "Giulia.Daemon.Helpers",
    "Giulia.Context.Store",
    "Giulia.Context.Indexer",
    "Giulia.Core.PathMapper"
  ],
  "count": 4
}
```

---

### GET /api/knowledge/centrality

Hub detection score for a module: in-degree, out-degree, and dependent list.
Out-degree counts modules, not the functions a router or a behaviour
dispatches to.

**Parameters (query string):**

| Param    | Required | Description            |
|----------|----------|------------------------|
| `path`   | Yes      | Host-side project path |
| `module` | Yes      | Target module name     |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/centrality?path=/projects/Giulia&module=Giulia.Knowledge.Store"
```

**Response:**

```json
{
  "module": "Giulia.Knowledge.Store",
  "in_degree": 28,
  "out_degree": 5,
  "dependents": ["Giulia.Daemon.Routers.Knowledge", "..."]
}
```

---

### GET /api/knowledge/impact

Full impact map: upstream and downstream dependencies at a given depth, with function-level edges.

**Parameters (query string):**

| Param    | Required | Description                      |
|----------|----------|----------------------------------|
| `path`   | Yes      | Host-side project path           |
| `module` | Yes      | Target module name               |
| `depth`  | No       | Traversal depth (default: 2)     |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/impact?path=/projects/Giulia&module=Giulia.Context.Freshness&depth=2"
```

**Response:**

```json
{
  "depth": 2,
  "vertex": "Giulia.Context.Freshness",
  "upstream": [
    {
      "module": "Giulia.Context.Generation",
      "depth": 1
    },
    {
      "module": "Giulia.Context.Indexer",
      "depth": 1
    }
  ],
  "downstream": [
    {
      "module": "Giulia.MCP.Server",
      "depth": 1
    },
    {
      "module": "Giulia.Daemon.Endpoint",
      "depth": 1
    }
  ],
  "function_edges": [
    {
      "function": "stored_lookup/1",
      "calls": [
        "Giulia.Persistence.Store.get_db/1"
      ]
    },
    {
      "function": "check/3",
      "calls": [
        "Giulia.Context.Freshness.changes/3"
      ]
    }
  ]
}
```

`function_edges` lists what each function of the module calls, not who calls it. In a
test module it has each `test`, `property`, `setup` and `setup_all` block too, under the
name ExUnit gives its function (`test <describe> <name>/1`). A block without a literal
name, such as `setup` or a name with an interpolation, is `<kind> at line <n>/1`. For the
callers of one function, tests included, use
[`call_sites`](#get-apiknowledgecall_sites); for functions nothing calls,
[`dead_code`](#get-apiknowledgedead_code).

---

### GET /api/knowledge/integrity

Behaviour-implementer integrity check. Detects missing or extra callbacks.

`behaviours_checked` counts the project modules that declare `@callback`; `implementers_checked` counts the implementer–behaviour pairs examined. A `consistent` status with both at 0 means nothing was checked.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |
| `include_single_impl` | No | `true` adds `behaviours` (each project behaviour with its `implementer_count` and `callbacks`) and `single_impl` (the behaviours exactly one module implements). Default `false`: the response is as below |

A behaviour with a single implementer is an abstraction without polymorphism:
the indirection through the behaviour buys nothing until a second
implementation exists. Only the project's own behaviours (modules declaring
`@callback`) are listed; external ones such as `GenServer` are not. Only
implementers in the project count: in a library, a behaviour meant to be
implemented by other packages (an adapter contract) can show a single
in-project implementer, typically a test double, by design.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/integrity?path=/projects/Giulia"
curl "http://localhost:4000/api/knowledge/integrity?path=/projects/Giulia&include_single_impl=true"
```

**Response:**

```json
{
  "status": "fractured",
  "fractures": [
    {
      "behaviour": "MyApp.Notifier",
      "fractures": [
        {"implementor": "MyApp.Notifier.Email", "missing": ["deliver/2"], "extra": []}
      ]
    }
  ],
  "behaviours_checked": 3,
  "implementers_checked": 9
}
```

**Additional fields with `include_single_impl=true`:**

```json
{
  "behaviours": [
    {"behaviour": "MyApp.Cache", "implementer_count": 1, "callbacks": 3},
    {"behaviour": "MyApp.Notifier", "implementer_count": 2, "callbacks": 1}
  ],
  "single_impl": [
    {"behaviour": "MyApp.Cache", "implementer": "MyApp.Cache.ETS", "callbacks": 3}
  ]
}
```

---

### GET /api/knowledge/dead_code

Detect functions that are defined but never called anywhere in the project.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |
| `relevance` | No  | `high`: `genuine` entries only; `medium`: `genuine` + `uncategorized`; `all` (default): unfiltered |
| `group_by` | No  | `mfa` adds `unused_variants` (see below). Absent: the response is as below |

A function is not dead while it is called at any arity, since a definition
with default arguments accepts several. `unused_variants` judges each arity on
its own: a function defined at several arities where some are used (called
within that definition's default-argument range, or reached as a callback,
router action, dispatch pattern or reference) and others are not. These are
generalizations nobody uses. A function whose arities are all unused is plain
dead code and appears in `dead` instead. Functions referenced only from tests
are already reported in `dead` with the category `test_only`.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/dead_code?path=/projects/Giulia"
curl "http://localhost:4000/api/knowledge/dead_code?path=/projects/Giulia&group_by=mfa"
```

**Response:**

```json
{
  "count": 120,
  "total": 2657,
  "dead": [
    {
      "arity": 2,
      "line": 109,
      "module": "Giulia.Core.PathMapper",
      "name": "add_mapping",
      "type": "def",
      "file": "/projects/Giulia/lib/giulia/core/path_mapper.ex",
      "mfa": "Giulia.Core.PathMapper.add_mapping/2",
      "category": "genuine",
      "enrichments": {}
    },
    {
      "arity": 0,
      "line": 48,
      "module": "Giulia.Storage.Arcade.Consolidator",
      "name": "consolidate",
      "type": "def",
      "file": "/projects/Giulia/lib/giulia/storage/arcade/consolidator.ex",
      "mfa": "Giulia.Storage.Arcade.Consolidator.consolidate/0",
      "category": "genuine",
      "enrichments": {}
    }
  ],
  "summary": {
    "actionable": 118,
    "by_category": {
      "library_public_api": 0,
      "genuine": 118,
      "test_only": 2,
      "uncategorized": 0
    },
    "irreducible": 2
  }
}
```

**Additional field with `group_by=mfa`:**

```json
{
  "unused_variants": [
    {"module": "MyApp.Repo", "function": "fetch", "arities": [1, 2, 3], "called_arities": [1, 2]}
  ]
}
```

---

### GET /api/knowledge/cycles

Detect circular dependencies (strongly connected components with more than one member).

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/cycles?path=/projects/Giulia"
```

**Response:**

```json
{
  "cycles": [
    ["Giulia.Context.Store", "Giulia.Knowledge.Store"]
  ],
  "count": 1
}
```

---

### GET /api/knowledge/god_modules

Detect god modules: high complexity, high centrality, and high function count.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |
| `include_facades` | No | `true` adds `facades` (see below). Default `false`: the response is as below |

A facade is a shallow pass-through module: no private functions, at least
`min_fan_out` module dependencies (default 3), a total function complexity of
at most `max_complexity` (default 5), and at least `min_delegation_ratio`
(default 0.75) of its public functions being delegations: a `defdelegate`, or
a function whose every clause is a single call to a function of another module
(or a single pipe of an argument into one). Thresholds in `scoring.json` under
`god_modules.facades`. Small modules that build their own data (schemas,
exceptions, controllers) are not facades. A facade is not a defect in itself (it can simplify a
public API); a chain of facades is indirection a request passes through before
reaching real logic. `delegates_to` lists the modules a facade depends on;
`delegation_depth` counts the facades on the longest facade -> facade chain
starting at it (1 when it delegates to no facade). Facades are sorted by depth,
then fan-out.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/god_modules?path=/projects/Giulia"
curl "http://localhost:4000/api/knowledge/god_modules?path=/projects/Giulia&include_facades=true"
```

**Response:**

```json
{
  "count": 20,
  "modules": [
    {
      "functions": 82,
      "module": "Giulia.Knowledge.Builder",
      "file": "/projects/Giulia/lib/giulia/knowledge/builder.ex",
      "centrality": 8,
      "score": 576,
      "complexity": 235
    },
    {
      "functions": 51,
      "module": "Giulia.AST.Extraction",
      "file": "/projects/Giulia/lib/giulia/ast/extraction.ex",
      "centrality": 13,
      "score": 458,
      "complexity": 184
    }
  ]
}
```

**Additional field with `include_facades=true`:**

```json
{
  "facades": [
    {
      "module": "Giulia.Knowledge.Analyzer",
      "file": "/projects/Giulia/lib/giulia/knowledge/analyzer.ex",
      "public_functions": 33,
      "private_functions": 0,
      "fan_out": 5,
      "complexity": 0,
      "delegation_ratio": 1.0,
      "delegates_to": ["Giulia.Knowledge.Behaviours", "Giulia.Knowledge.Conventions", "Giulia.Knowledge.Insights", "Giulia.Knowledge.Metrics", "Giulia.Knowledge.Topology"],
      "delegation_depth": 1
    }
  ]
}
```

---

### GET /api/knowledge/orphan_specs

Detect orphan specs: `@spec` declarations without a matching function definition.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/orphan_specs?path=/projects/Giulia"
```

**Response:**

```json
{
  "count": 1,
  "orphans": [
    {
      "line": 112,
      "module": "Giulia.Daemon.SkillRouter",
      "file": "/projects/Giulia/lib/giulia/daemon/skill_router.ex",
      "spec_function": "__skills__",
      "spec_arity": 0
    }
  ]
}
```

---

### GET /api/knowledge/fan_in_out

Analyze fan-in/fan-out per module. Reveals dependency direction imbalance.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/fan_in_out?path=/projects/Giulia"
```

**Response:**

```json
{
  "count": 408,
  "modules": [
    {
      "module": "GenServer",
      "total": 84,
      "file": "unknown",
      "fan_in": 0,
      "fan_out": 84
    },
    {
      "module": "Giulia.Context.Store",
      "total": 61,
      "file": "/projects/Giulia/lib/giulia/context/store.ex",
      "fan_in": 59,
      "fan_out": 2
    }
  ]
}
```

---

### GET /api/knowledge/coupling

Function-level dependency strength between module pairs.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/coupling?path=/projects/Giulia"
```

**Response:**

```json
{
  "count": 50,
  "pairs": [
    {
      "call_count": 102,
      "caller": "Giulia.AST.ProcessorTest",
      "functions": [
        "analyze",
        "count_lines"
      ],
      "callee": "Processor",
      "distinct_functions": 18
    },
    {
      "call_count": 95,
      "caller": "Giulia.Knowledge.Otp",
      "functions": [
        "all?",
        "any?"
      ],
      "callee": "Enum",
      "distinct_functions": 18
    }
  ]
}
```

---

### GET /api/knowledge/api_surface

Public vs private function ratio per module.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/api_surface?path=/projects/Giulia"
```

**Response:**

```json
{
  "count": 380,
  "modules": [
    {
      "module": "Giulia.Config.Files",
      "private": 0,
      "public": 6,
      "total": 6,
      "file": "/projects/Giulia/lib/giulia/config/files.ex",
      "ratio": 1.0
    }
  ]
}
```

---

### GET /api/knowledge/change_risk

Composite refactoring priority score per module. Combines centrality, complexity, coupling, and coverage.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/change_risk?path=/projects/Giulia"
```

**Response:**

```json
{
  "count": 20,
  "modules": [
    {
      "module": "Giulia.Knowledge.Store",
      "file": "/projects/Giulia/lib/giulia/knowledge/store.ex",
      "breakdown": {
        "centrality": 43,
        "fan_in": 43,
        "fan_out": 9,
        "complexity": 50,
        "max_coupling": 21,
        "api_ratio": 0.88,
        "private_functions": 7,
        "public_functions": 53
      },
      "score": 6142
    },
    {
      "module": "Giulia.Context.Indexer",
      "file": "/projects/Giulia/lib/giulia/context/indexer.ex",
      "breakdown": {
        "centrality": 27,
        "fan_in": 27,
        "fan_out": 11,
        "complexity": 97,
        "max_coupling": 36,
        "api_ratio": 0.49,
        "private_functions": 23,
        "public_functions": 22
      },
      "score": 5147
    }
  ]
}
```

---

### GET /api/knowledge/path

Shortest path between two modules in the dependency graph.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |
| `from` | Yes      | Source module name     |
| `to`   | Yes      | Target module name     |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/path?path=/projects/Giulia&from=Giulia.Daemon.Routers.Knowledge&to=Giulia.Knowledge.Store"
```

**Response:**

```json
{
  "path": [
    "Giulia.Daemon.Routers.Knowledge",
    "Giulia.Knowledge.Store"
  ],
  "to": "Giulia.Knowledge.Store",
  "from": "Giulia.Daemon.Routers.Knowledge",
  "hops": 1
}
```

---

### GET /api/knowledge/logic_flow

Function-level Dijkstra path between two MFA (Module.function/arity) vertices.

**Parameters (query string):**

| Param  | Required | Description                               |
|--------|----------|-------------------------------------------|
| `path` | Yes      | Host-side project path                    |
| `from` | Yes      | Source MFA (e.g., `Giulia.Client.main/1`) |
| `to`   | Yes      | Target MFA                                |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/logic_flow?path=/projects/Giulia&from=Giulia.Context.Indexer.status_with_cache/1&to=Giulia.Context.Freshness.report/1"
```

**Response:**

```json
{
  "to": "Giulia.Context.Freshness.report/1",
  "steps": [
    {
      "arity": 1,
      "function": "status_with_cache",
      "line": 186,
      "module": "Giulia.Context.Indexer",
      "file": "/projects/Giulia/lib/giulia/context/indexer.ex",
      "mfa": "Giulia.Context.Indexer.status_with_cache/1"
    },
    {
      "arity": 1,
      "function": "report",
      "line": 50,
      "module": "Giulia.Context.Freshness",
      "file": "/projects/Giulia/lib/giulia/context/freshness.ex",
      "mfa": "Giulia.Context.Freshness.report/1"
    }
  ],
  "from": "Giulia.Context.Indexer.status_with_cache/1",
  "hop_count": 1
}
```

---

### GET /api/knowledge/style_oracle

Find exemplar functions by concept with a quality gate (requires both `@spec` and `@doc`).

**Parameters (query string):**

| Param   | Required | Description                             |
|---------|----------|-----------------------------------------|
| `path`  | Yes      | Host-side project path                  |
| `q`     | Yes      | Concept to search for                   |
| `top_k` | No       | Number of results to return (default: 3) |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/style_oracle?path=/projects/Giulia&q=scan%20a%20project&top_k=10"
```

**Response:**

```json
{
  "count": 7,
  "query": "scan a project",
  "exemplars": [
    {
      "line": 25,
      "file": "/projects/Giulia/lib/giulia/context/scan_config.ex",
      "mfa": "Giulia.Context.ScanConfig.source_roots/0",
      "spec": "source_roots() :: [String.t()]",
      "doc": "Return the list of relative directory paths to scan in a target\nproject. Resolution order:\n\n1. Read `priv/config/scan_defaults.json`, return its `source_root…",
      "source": "def source_roots do\n  case read_config() do\n    %{\"source_roots\" => roots} when is_list(roots) and roots != [] ->\n      Enum.filter(roots, &is_binary/1)\n\n   …",
      "score": 0.8476
    },
    {
      "line": 49,
      "file": "/projects/Giulia/lib/giulia/core/context_manager.ex",
      "mfa": "Giulia.Core.ContextManager.init_project/2",
      "spec": "init_project(String.t(), keyword()) ::\n  {:ok, pid()}\n  | {:error, :supervisor_unavailable | :supervisor_shutting_down | term()}",
      "doc": "Initialize a new project at the given path.\nCreates GIULIA.md and starts a ProjectContext.\n",
      "source": "def init_project(path, opts \\\\ []) do\n  GenServer.call(__MODULE__, {:init_project, path, opts}, :infinity)\nend",
      "score": 0.7633
    }
  ],
  "quality_gate": "Functions with both @spec and @doc"
}
```

---

### POST /api/knowledge/pre_impact_check

Analyze rename/remove risk with callers, risk score, and phased migration plan.

A caller can be a module: the router of a controller action, or the behaviour
or protocol that calls an implementation. Its `function`, `arity` and `line`
are `null`. A behaviour outside the project also has a `null` `file` and is in
no phase.

For the function actions, `test_callers` lists the `test`, `property`, `setup`
and `setup_all` blocks that call the function (`mfa`, `module`, `test`,
`file`), and `test_caller_count` their number. They have a warning and an
`Update tests` phase, and do not count in `affected_count` or the risk score.
Each caller counts once, however often it calls. Calls outside functions and
tests, such as in an attribute's value, and in guards are not counted, as
`notes` says; [`call_sites`](#get-apiknowledgecall_sites) lists every call.

**Parameters (JSON body):**

| Field      | Required | Description                                                      |
|------------|----------|------------------------------------------------------------------|
| `path`     | Yes      | Host-side project path                                           |
| `module`   | Yes      | Target module name                                               |
| `action`   | Yes      | One of: `rename_function`, `remove_function`, `rename_module`    |
| `target`   | No       | Function target in `name/arity` format (for function actions)    |
| `new_name` | No       | New name (for rename actions)                                    |

**Example:**

```bash
curl -X POST http://localhost:4000/api/knowledge/pre_impact_check \
  -H "Content-Type: application/json" \
  -d '{"path": "/projects/Giulia", "module": "Giulia.Context.ScanLog", "action": "rename_function", "target": "entries/2", "new_name": "history"}'
```

**Response:**

```json
{
  "target": "Giulia.Context.ScanLog.entries/2",
  "action": "rename_function",
  "warnings": [
    "HUB CALLER: Giulia.Context.Indexer has 41 dependents"
  ],
  "new_name": "Giulia.Context.ScanLog.history/2",
  "schema_version": 13,
  "risk_level": "low",
  "risk_score": 17,
  "affected_callers": [
    {
      "arity": 3,
      "function": "handle_call",
      "line": 875,
      "module": "Giulia.Context.Indexer",
      "file": "/projects/Giulia/lib/giulia/context/indexer.ex",
      "mfa": "Giulia.Context.Indexer.handle_call/3",
      "enrichments": {}
    }
  ],
  "affected_count": 1,
  "affected_modules": 1,
  "test_callers": [
    {
      "mfa": "Giulia.Context.ScanLogTest.test entries are newest first/1",
      "module": "Giulia.Context.ScanLogTest",
      "test": "test entries are newest first",
      "file": "/projects/Giulia/test/giulia/context/scan_log_test.exs"
    }
  ],
  "test_caller_count": 1,
  "notes": ["Callers are functions, modules and test blocks, each counted once. ..."],
  "phases": [
    {
      "description": "Update target definition",
      "modules": [
        "Giulia.Context.ScanLog"
      ],
      "phase": 1
    },
    {
      "description": "Update leaf callers",
      "modules": [
        "Giulia.Context.Indexer"
      ],
      "phase": 2
    }
  ]
}
```

---

### GET /api/knowledge/heatmap

Composite module health scores on a 0-100 scale with red/yellow/green zone classification.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |
| `risk_type` | No | `isolated_complexity`: only the modules with high complexity and low fan-in (see below). Any other value answers 400 |

**`risk_type=isolated_complexity`** keeps the modules whose own complexity
(the sum of their functions' complexity) is at least `min_complexity` (default
10) and whose fan-in (modules depending on them) is at most `max_fan_in`
(default 1); thresholds in `scoring.json` under `heatmap.isolated_complexity`.
Complex code few modules rely on is a candidate for simplification, removal or
inlining into its one caller. Modules in test files are left out. Entry points
(an `Application`, a LiveView, a controller) naturally have a low fan-in and
can appear. The heatmap's own `complexity` is its file's, shared by every
module the file defines; this filter uses each module's own instead. The
response carries `risk_type`, the `thresholds` used, `modules` (each with
`module`, `file`, `score`, `zone`, `complexity`, `fan_in`, `has_test`) sorted
by complexity, and `count`.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/heatmap?path=/projects/Giulia"
curl "http://localhost:4000/api/knowledge/heatmap?path=/projects/Giulia&risk_type=isolated_complexity"
```

**Response:**

```json
{
  "count": 408,
  "modules": [
    {
      "module": "Giulia.AST.Extraction",
      "file": "/projects/Giulia/lib/giulia/ast/extraction.ex",
      "breakdown": {
        "centrality": 13,
        "complexity": 184,
        "has_test": true,
        "max_coupling": 61
      },
      "score": 68,
      "zone": "red"
    },
    {
      "module": "Giulia.Knowledge.Builder",
      "file": "/projects/Giulia/lib/giulia/knowledge/builder.ex",
      "breakdown": {
        "centrality": 8,
        "complexity": 235,
        "has_test": true,
        "max_coupling": 90
      },
      "score": 60,
      "zone": "red"
    }
  ],
  "zones": {
    "green": 227,
    "red": 2,
    "yellow": 179
  }
}
```

---

### GET /api/knowledge/supervision

The OTP supervision tree — process architecture, not module structure. Answers questions the call graph cannot: what dies when this crashes, and in what order things start.

Supervisors are read from `Supervisor.start_link/2`, `Supervisor.init/2` and `DynamicSupervisor.start_link` call sites, and, for modules declaring `@behaviour :supervisor` or `use Supervisor`, from the `{:ok, {flags, child_specs}}` returned by `init/1`. Flags may be a map or the `{strategy, intensity, period}` tuple; child specs may be maps or `{id, {m, f, a}, restart, shutdown, type, modules}` tuples.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/supervision?path=/projects/Giulia"
```

**Response:**

```json
{
  "roots": [
    {
      "key": "Giulia.Supervisor",
      "children": [
        {"key": "Giulia.Context.Store", "order": 0, "restart": "unknown", "conditional": false, "children": []},
        {"key": "Giulia.Intelligence.EmbeddingServing", "order": 1, "restart": "unknown", "conditional": true, "children": []}
      ]
    }
  ],
  "edges": [
    {"from": "Giulia.Supervisor", "to": "Giulia.Context.Store", "order": 0, "restart": "unknown", "strategy": "one_for_one", "conditional": false}
  ],
  "supervisor_count": 3,
  "supervised_count": 29
}
```

`roots` is the nested tree; `edges` is the flat, Cytoscape-ready form of the same data.

Two fields matter for consumers reasoning about the tree:

- `conditional: true` — the child may not be running. Children behind `if`/`case` (an env-gated tier, say) are captured as the **union** of all branches and flagged, rather than one branch being silently chosen.
- `children_unresolved: true` on a supervisor — its child list is not complete: it, or one of its entries, could not be read from the source (built by a call that is not followed, a comprehension, or config). The children that were read are listed; an empty list here is an explicit gap, not a claim of childlessness.

A child spec may be built by a function of the same module, when that function has one clause and either is one expression (`worker(Mod, args)`) or returns the spec it is given with `Map.put/3`, `Map.put_new/3`, `Map.merge/2`, `%{spec | ...}` or `Supervisor.child_spec/2`. `Mod.child_spec(args)` is a child of `Mod`. Lists joined with `++`, `Enum.concat/2` or `[child | list]`, and `Enum.map(list, &helper/1)`, are followed. Module names are given in full.

### GET /api/knowledge/otp_risks

OTP process-architecture findings. Credo checks style and Dialyzer checks types; this checks how processes start and talk to each other.

**Parameters (query string):**

| Param      | Required | Description                                                       |
|------------|----------|-------------------------------------------------------------------|
| `path`     | Yes      | Host-side project path                                            |
| `check`    | No       | Filter to one rule (e.g. `blocking_init`)                         |
| `suppress` | No       | `rule:Module.A,Module.B` — suppress a rule for the named modules   |

**Checks:**

| Rule | Severity | Detects |
|---|---|---|
| `cross_process_call_cycle` | error / warning | Synchronous `GenServer.call` cycles — a guaranteed deadlock. `error` only at `high` confidence, when every module in the cycle is a `name: __MODULE__` singleton |
| `blocking_init` | error / warning | Blocking calls in `init/1`, including via same-module private helpers |
| `missing_catch_all_handle_info` | warning | `handle_info/2` clauses with no catch-all — defining any clause overrides the default `use GenServer` injects |
| `sync_call_chain_depth` | warning | Chains deeper than the threshold, with the summed timeout budget |
| `singleton_bottleneck` | warning / error | Singletons with high synchronous fan-in; escalates to `error` when runtime queue depth confirms |
| `infinity_call_timeout` | info | `GenServer.call` with `:infinity` |
| `one_for_all_amplification` | info | `:one_for_all` with more children than the threshold |
| `unlinked_start` | info | `GenServer.start` / `Agent.start` rather than `start_link` |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/otp_risks?path=/projects/Giulia&check=blocking_init"
```

**Response:**

```json
{
  "by_severity": {
    "error": 0,
    "info": 0,
    "warning": 0
  },
  "checks_run": [
    "blocking_init",
    "missing_catch_all_handle_info"
  ],
  "by_check": {},
  "total_findings": 0,
  "check_filter": "blocking_init"
}
```

`singleton_bottleneck` findings additionally carry `runtime`: either
`%{max_queue_len, window}` when Collector snapshots are available, or
`"unavailable"` when no runtime data exists (the monitor role may not be
running). Static findings are unchanged in that case — absence of telemetry
never suppresses or fails the check.

### GET /api/knowledge/call_sites

Every call site of a remote function — a project module, a dependency,
Elixir or OTP — with one of its arguments resolved to a value where the
source allows. Sites are found in the AST, so formatting does not matter:
piped calls (the piped value is argument 0), calls split across lines,
calls through an alias (`as:` included) or `__MODULE__`, and calls inside
`test`, `setup` and `describe` blocks. An unqualified call `fun(...)`
matches `Mod.fun` when it is inside `Mod` (a local call, private functions
included) or `Mod` is imported in its scope. A call on a module attribute
that holds a module (`@m.fun()`) counts, as do calls in attribute values and
in the guards, patterns and default values of a function head. For
unqualified calls `Mod.*` means the functions `Mod` defines and, where `Mod`
is imported, calls that are neither the module's own nor Kernel's. A capture, `&Mod.fun/n` or
`&fun/n`, is a site of that arity. Each site's `form` is `remote`, `local`,
`imported` or `capture`. Code inside `quote` and typespecs are not counted.

**Parameters (query string):**

| Param  | Required | Description |
|--------|----------|-------------|
| `path` | Yes      | Host-side project path |
| `mfa`  | Yes      | Comma-separated patterns: `:ranch.procs/2`, `:ranch.procs` (any arity), `:ranch.*`, `GenServer.call` |
| `arg`  | No       | 0-based argument position to resolve (default `0`) |

The argument is resolved through literals, aliases, `__MODULE__`, module
attributes set earlier in the module, variables bound earlier in the same
function, `test` or `setup` block (`name = expr`, latest binding), and
tuples and lists of those; `via` lists the steps taken. Otherwise it is
unresolved, with a reason: `parameter` (function parameter or test
context), `destructured` (bound by a pattern match), `expression` (the
result of a call or other expression), `unbound`, `attribute` (not set
before use), `absent` (the call has fewer arguments) or `capture` (the
function is passed, not called). `unresolved > 0`
means the list of values is not complete; `notes` says so. An empty result
is never a bare zero: `notes` names the forms that are not seen (`apply/3`
and other dynamic calls, calls generated by macros, imports injected by
`use`). Files that cannot be
parsed are listed in `files_skipped`. `not_scanned` counts, per top-level
folder, the `.ex`, `.exs` and `.erl` files Git tracks that are not in the
index (`"."` is the project folder itself), and `notes` names the folders:
calls in them are not found. It is `null` when the project is not a Git
repository. An invalid `mfa` or `arg` is a 400.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/call_sites?path=/projects/my_app&mfa=:ranch.*"
```

**Response:**

```json
{
  "patterns": [":ranch.*"],
  "argument_position": 0,
  "sites": [
    {
      "path": "/projects/app/test/ranch_protocol_test.exs",
      "line": 108,
      "start_line": 107,
      "end_line": 108,
      "call": ":ranch.procs/2",
      "module": "App.RanchProtocolTest",
      "form": "remote",
      "piped": true,
      "argument": {"resolved": true, "value": "{App.RanchProtocol, App.Server}", "via": ["@m", "alias"]},
      "text": "{@m, App.Server} |> :ranch.procs(:connections)"
    }
  ],
  "total": 25,
  "resolved": 20,
  "unresolved": 5,
  "unresolved_by_reason": {"absent": 1, "expression": 3, "parameter": 1},
  "files_scanned": 488,
  "files_skipped": [],
  "not_scanned": [{"folder": ".", "files": 2}, {"folder": "scripts", "files": 3}],
  "notes": [
    "5 sites have an argument that could not be resolved: the list of values is not complete.",
    "Calls in source files outside the index are not found (scripts: 3)."
  ],
  "schema_version": 13
}
```

---

### GET /api/knowledge/dependency_audit

Known vulnerabilities of the packages in the project's `mix.lock`, from the OSV
advisories of the Hex ecosystem. The advisories are matched on each request; no
result is stored. Neither `mix.lock` nor `mix.exs` is evaluated.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Status:**

| `status` | Meaning |
|---|---|
| `vulnerable` | An advisory affects a locked version. It stays so whatever is in `reasons` |
| `clean` | No advisory affects a package that was checked, and `reasons` is empty |
| `unknown` | No match was found, but `reasons` says why that proves nothing |

| Reason | Meaning |
|---|---|
| `no_lock`, `unreadable_lock` | There is no `mix.lock`, or it holds something other than literal values |
| `no_database` | This node has no advisory database (the monitor never has one), or the first download failed |
| `stale_database` | The last successful check for new advisories is more than 48 hours ago |
| `undetermined_advisory` | An advisory for a locked package cannot be read in a way that settles the locked version; it is in `undetermined` |

`coverage` is `full` when every dependency was compared with the advisories, else
`partial`: `clean` then says nothing about the dependencies in `skipped`. Those come
from Git, from a path (read from `mix.exs`), or from a repository other than the
public one, such as that of a private organisation. `unread_mix_files` lists the
`mix.exs` files whose dependency list is computed: their path dependencies are not
known.

Records of the same vulnerability (Erlang Ecosystem Foundation, GitHub) are one
entry with all `ids`; `matched_by` names the records whose ranges hold the version.
`severity.rating` is `unscored` when no CVSS vector can be scored.

`used_by` says which of the project's modules refer to the package, with file and
lines, from the compile of the last scan. The modules of a package are those its
`.app` file lists. `module` is `null` for code outside a module.

`lines` holds only lines that contain a reference or what brings it in: a `use`,
`import` or `alias`, another macro call, or HEEx. When the line of a reference cannot
be determined, it is left out and `note` is `generated code`; `lines` is `null` when no
line is known. This is so for code that a macro adds at the end of a module or to a
function head. `note` is `behaviour`, without lines, for a behaviour that is an Erlang
module.

`templates` holds the file and line of references inside the project's templates, for
those that the compiler names, such as the `.heex` files of `embed_templates` and
Phoenix views. A reference made for the template as a whole has its first line. Some
libraries compile a template without giving its file to the compiler, `MjmlEEx` for
example: such a reference has only the line of the `use`.

A remote type such as `Plug.Conn.t()` in a `@type` or `@spec` is not a reference, as
the compiler does not report it. A struct in a type is one.

| `used_by.status` | Meaning |
|---|---|
| `references_found` | `modules` lists them. References in changed files are left out and the files are in `stale_files` |
| `no_static_reference_found` | No compiled file refers to the package. This does not mean unused: a module named in the configuration or only at run time is not seen, nor is an Erlang module in a tuple such as `{module, function, args}`, nor `.exs` files and source files outside the compile paths |
| `unknown` | `reason` says why: `compile_failed` (the project does not compile; `detail` has the error and any Elixir or OTP version the project asks for that the daemon does not run), `no_records` (no compile by a scan of this version), `changed_lock` (`mix.lock` is not the one compiled with), `not_built` (the build is made with `MIX_ENV=test`), `other_lock` (a nested project) and `stale_files` (nothing found, but source files are not as compiled) |

`stale_files` compares the files on disk with those of the last successful compile, at
the time of the request and without a cache: `changed`, `deleted`, `new` (in the
`elixirc_paths` of the project or of an umbrella application, not compiled yet) or
`not_compiled` (in a path that only `:dev` compiles). The templates and other
`@external_resource` files that a source file was compiled with count as well: when
one changed, the references of that source file are left out. A template added to the
folder of a compiled one is `new`. Source files outside these paths,
such as fixtures, are not among them; `detail` gives their number.

`required_by` says how the package gets into the project. `direct` is true when a
`mix.exs` of the project declares it, with the environments of `only:` in `only`
(`null` for all). `paths` holds a shortest path from every direct dependency that
brings it in. Optional dependencies of a package bring nothing in.

| `required_by.status` | Meaning |
|---|---|
| `found` | The package is a direct dependency or `paths` is not empty |
| `not_reached_from_mix_exs` | Every list of dependencies was read and none leads to the package, usually an entry left over in the lock file |
| `unknown` | No path was found, but `unread` names packages or files whose dependencies are not known |

`database.last_failure` is the last refresh that failed since the last successful
one, with its date (`at`) and `reason`. When a new dump was refused for having lost
more than a fifth of its records, `refused` holds its `etag`, the time it was
downloaded (`at`), its number of `records` and `present_records`; see
[POST /api/advisories/accept](#post-apiadvisoriesaccept). `database.accepted` is set
while the database in use is a dump accepted that way: the time (`at`), its number of
`records` and the `previous_records` of the one it replaced.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/dependency_audit?path=/projects/my_project"
```

**Response:**

```json
{
  "status": "vulnerable",
  "reasons": [],
  "coverage": "partial",
  "packages_checked": 61,
  "vulnerabilities": [
    {
      "app": "plug",
      "package": "plug",
      "version": "1.20.6",
      "lock": "mix.lock",
      "ids": ["CVE-2026-155471", "EEF-CVE-2026-155471", "GHSA-98gh-x2cw-f3v8"],
      "matched_by": ["EEF-CVE-2026-155471"],
      "summary": "Uploaded files can be read by every local user (Plug.Upload temporary directory)",
      "url": "https://github.com/elixir-plug/plug/security/advisories/GHSA-98gh-x2cw-f3v8",
      "severity": {
        "rating": "low",
        "score": 2.0,
        "vectors": [{"vector": "CVSS:4.0/AV:L/AC:L/AT:P/PR:L/UI:N/VC:L/VI:N/VA:N/SC:N/SI:N/SA:N", "score": 2.0}]
      },
      "fixed_in": ["1.21.0"],
      "used_by": {
        "status": "references_found",
        "reason": null,
        "detail": null,
        "modules": [{"module": "MyApp.Router", "file": "lib/my_app/router.ex", "lines": [2, 14], "note": null, "templates": []}],
        "stale_files": []
      },
      "required_by": {
        "status": "found",
        "direct": true,
        "only": null,
        "paths": [{"path": ["bandit", "plug"], "only": null}],
        "unread": []
      }
    }
  ],
  "undetermined": [],
  "skipped": [{"app": "local", "path": "../local", "file": "mix.exs", "reason": "path"}],
  "unread_mix_files": [],
  "database": {
    "available": true,
    "records": 571,
    "checked_at": "2026-12-28T09:07:09.423513Z",
    "dump_date": "Sat, 26 Dec 2026 23:03:40 GMT",
    "stale": false,
    "accepted": null,
    "last_failure": null
  },
  "schema_version": 13
}
```

### POST /api/advisories/accept

Put the advisory dump that was refused for its number of records in use, when the
loss is genuine. `etag` is `database.last_failure.refused.etag` of the audit, quotes
included. The file saved when the dump was refused is used; nothing is downloaded.
Only the limit on lost records is skipped: the file must be the one that was refused,
and it is read and checked in full again. The limit stays for the next dump. The
acceptance is logged and shown as `database.accepted` in every audit.

The endpoint is hidden, not protected. It is missing from the discovery API and from
MCP, but it asks for no key: any program that reaches the port can call it. The
`Origin` and `Host` checks only stop web pages of other sites.

```bash
curl -X POST http://localhost:4000/api/advisories/accept \
  -H "Content-Type: application/json" \
  -d '{"etag": "\"b33a4c4207bda14a730f69229616eafd\""}'
```

**200** with `records`, `checked_at`, `dump_date` and `accepted` of the database now in
use. `checked_at` is the time the accepted dump was downloaded.

| Status | When |
|---|---|
| 403 | The request has a foreign `Origin` or an unknown `Host` |
| 409 | No refused dump has this ETag, or this node keeps no database |
| 415 | The body is not JSON |
| 422 | The body is not `{"etag": "..."}` |
| 500 | The saved file is missing, is not the dump that was refused, or cannot be read |

### GET /api/knowledge/undefined_calls

Calls whose target function does not exist: a function that is not defined,
defined with another arity, or private and called from another module.
Calls into Elixir, OTP and dependencies are not checked.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

Every indexed file is checked by one of two routes:

- **compiled** — files whose modules have a `.beam` that is newer than the
  source and carries debug information. `:xref` reports the undefined
  calls; `use`, imports, records and computed definitions are already
  expanded, and the compiler has rejected undefined local calls. Target
  projects are compiled with `MIX_ENV=test`, so `test/support` is covered.
- **source** — every other file (`*_test.exs`, paths only `MIX_ENV=dev`
  compiles, stale or missing BEAMs). Calls are resolved from the AST
  through the lexical scope of each call: aliases, imports with
  `only:`/`except:`, `Kernel`, `use` and `@before_compile`. A `use` of a
  project module is read from its `__using__` quote bodies (an
  `ExUnit.CaseTemplate` from its `using` blocks); a `use` of an Elixir or
  OTP module is expanded in the daemon; a `use` or `import` of a
  dependency is read from the dependency's source in the project's
  dependency folder (the versions of the project's lock file), the same
  way as a project module's: its `__using__` and `__before_compile__`
  quote bodies and its public functions and macros. Dependency code is
  never run.

On the source route a call that matches no definition is **unverified**,
not a finding, when something in its scope can define functions that
source analysis cannot see. Each such cause is reported:

| Cause | Meaning |
|---|---|
| `use X` | `X` is a project or dependency module without a readable `__using__`, or a dependency whose source is not found |
| `import X` | `X` is a module outside the project and Elixir/OTP whose source is not found, imported without a literal `only:` |
| `dependency_macro_argument M.f/n` | the call is inside the arguments of the dependency macro `M.f/n`, which may take them as syntax rather than code (`gen all x <- ...`, query DSLs) |
| `before_compile X` | `@before_compile` of a module outside the project and outside Elixir/OTP |
| `computed_def M` / `computed_record M` / `computed_exception_fields M` | `M` defines functions whose name is computed (`def unquote(name)(...)`) |
| `unquote_in_using X` | `X`'s `__using__` injects code through a statement-level `unquote` |
| `use_expansion_failed X (reason)` | expanding an Elixir/OTP `use` raised, threw, exited or timed out; the module is also listed in `skipped` |

`unverified` groups calls by cause: `calls` counts the calls a cause could
explain, `only_cause` those nothing else explains. A call with several
causes counts in each group, so the counts can add up to more than
`calls_unverified`. An empty `findings` list with `calls_unverified > 0` is
not a clean result; `notes` says so.

Expansions and Elixir/OTP export lists come from the daemon's Elixir and
OTP versions, which may differ from the analysed project's. When the project
declares versions the daemon does not run (see `toolchain` in
`GET /api/index/status`), `notes` says so and names the mismatches.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/undefined_calls?path=/projects/Giulia"
```

**Response:**

```json
{
  "calls_checked": 24227,
  "calls_unverified": 137,
  "findings": [
    {
      "path": "/projects/app/test/app/widget_test.exs",
      "line": 42,
      "call": "App.Widget.render/2",
      "reason": "render defined with arity 1, called with 2",
      "text": "assert App.Widget.render(w, :compact) =~ \"x\"",
      "route": "source"
    }
  ],
  "unverified": [
    {
      "reason": "use ExUnitProperties",
      "calls": 94,
      "only_cause": 94,
      "example": {"path": "/projects/app/test/app/prop_test.exs", "line": 12, "call": "check/2", "text": "check all x <- integer() do"}
    }
  ],
  "modules_skipped": 0,
  "skipped": [],
  "routes": {"compiled": ["/projects/app/lib/app/widget.ex"], "source": ["/projects/app/test/app/widget_test.exs"]},
  "compile_coverage": {"env": "test", "complete": true, "missing_paths": [], "reason": null},
  "notes": ["A call with several causes counts in each of its unverified groups; group counts can add up to more than calls_unverified."],
  "schema_version": 9
}
```

---

### GET /api/knowledge/unprotected_hubs

Find hub modules with low `@spec`/`@doc` coverage. High-traffic modules that lack contracts are risky.

**Parameters (query string):**

| Param            | Required | Description                                 |
|------------------|----------|---------------------------------------------|
| `path`           | Yes      | Host-side project path                      |
| `hub_threshold`  | No       | Minimum in-degree to qualify as hub (default: 3) |
| `spec_threshold` | No       | Minimum spec coverage ratio (default: 0.5)  |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/unprotected_hubs?path=/projects/Giulia&hub_threshold=5"
```

**Response:**

```json
{
  "count": 10,
  "modules": [
    {
      "module": "Giulia.Monitor.Store",
      "severity": "yellow",
      "in_degree": 12,
      "has_test": true,
      "public_functions": 9,
      "spec_ratio": 0.56,
      "doc_count": 4,
      "doc_ratio": 0.44,
      "spec_count": 5
    },
    {
      "module": "Giulia.Knowledge.Topology",
      "severity": "yellow",
      "in_degree": 6,
      "has_test": true,
      "public_functions": 11,
      "spec_ratio": 0.73,
      "doc_count": 0,
      "doc_ratio": 0.0,
      "spec_count": 8
    }
  ],
  "severity_counts": {
    "red": 1,
    "yellow": 9
  }
}
```

---

### GET /api/knowledge/struct_lifecycle

Which modules write each project struct. `users` are the modules whose code contains `%Struct{...}` (construction or pattern), each credited to the module that encloses it: `%__MODULE__{}` and `%__MODULE__.Sub{}` name the enclosing module's struct, and a nested `defmodule Inner` inside `Outer` is `Outer.Inner`. `logic_leaks` are the users other than the defining module. Construction and pattern matching are not told apart; a short name resolves through the file's `alias` lines.

**Parameters (query string):**

| Param    | Required | Description                         |
|----------|----------|-------------------------------------|
| `path`   | Yes      | Host-side project path              |
| `struct` | No       | Filter to a specific struct name    |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/struct_lifecycle?path=/projects/Giulia"
```

**Response:**

```json
{
  "count": 5,
  "structs": [
    {
      "fields": [
        "running",
        "entries"
      ],
      "struct": "Giulia.Context.ScanLog",
      "leak_count": 0,
      "defining_module": "Giulia.Context.ScanLog",
      "logic_leaks": [],
      "user_count": 1,
      "users": ["Giulia.Context.ScanLog"]
    },
    {
      "fields": [
        "path",
        "constitution",
        "started_at"
      ],
      "struct": "Giulia.Core.ProjectContext",
      "leak_count": 0,
      "defining_module": "Giulia.Core.ProjectContext",
      "logic_leaks": [],
      "user_count": 1,
      "users": ["Giulia.Core.ProjectContext"]
    }
  ]
}
```

---

### GET /api/knowledge/duplicates

Find public functions that describe themselves alike, using embedding cosine similarity. What is compared is the module, name and arity of each function with its `@doc` and `@spec`; the body is not read. Copied code under another name and documentation is therefore not found, and two functions with similar names and documentation are listed even when their code differs. Private functions are not compared. [code_copies](#get-apiknowledgecode_copies) compares code. Requires active `EmbeddingServing`.

**Parameters (query string):**

| Param       | Required | Description                                     |
|-------------|----------|-------------------------------------------------|
| `path`      | Yes      | Host-side project path                          |
| `threshold` | No       | Similarity threshold 0.0-1.0 (default: 0.85)   |
| `max`       | No       | Maximum clusters to return (default: 20)        |
| `relevance` | No       | Tightens the threshold: `high` = 0.95, `medium` = 0.90, `all` = no change. A higher `threshold` given explicitly wins |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/duplicates?path=/projects/Giulia&threshold=0.9"
```

**Response:**

```json
{
  "count": 20,
  "clusters": [
    {
      "size": 2,
      "avg_similarity": 0.9892,
      "members": [
        {
          "id": "Giulia.Config.DispatchInvariants.router_verbs/0",
          "metadata": {
            "arity": 0,
            "function": "router_verbs",
            "line": 55,
            "module": "Giulia.Config.DispatchInvariants",
            "file": "/projects/Giulia/lib/giulia/config/dispatch_invariants.ex"
          }
        },
        {
          "id": "Giulia.Config.DispatchInvariants.router_verb?/1",
          "metadata": {
            "arity": 1,
            "function": "router_verb?",
            "line": 58,
            "module": "Giulia.Config.DispatchInvariants",
            "file": "/projects/Giulia/lib/giulia/config/dispatch_invariants.ex"
          }
        }
      ]
    },
    {
      "size": 2,
      "avg_similarity": 0.988,
      "members": [
        {
          "id": "Giulia.Daemon.SkillRouter.__using__/1",
          "metadata": {
            "arity": 1,
            "function": "__using__",
            "line": 87,
            "module": "Giulia.Daemon.SkillRouter",
            "file": "/projects/Giulia/lib/giulia/daemon/skill_router.ex"
          }
        },
        {
          "id": "Giulia.Daemon.SkillRouter.__before_compile__/1",
          "metadata": {
            "arity": 1,
            "function": "__before_compile__",
            "line": 114,
            "module": "Giulia.Daemon.SkillRouter",
            "file": "/projects/Giulia/lib/giulia/daemon/skill_router.ex"
          }
        }
      ]
    }
  ]
}
```

---

### GET /api/knowledge/code_copies

Functions with the same code, `def` and `defp`, under any name. A group is exact: there is no score, and no embedding model is needed.

A function is compared as a whole: all its clauses in order, each with its argument patterns, default values, guard and body. Ignored are the names of variables, the function's own name (a recursive call is "itself"), `def` against `defp`, docs, specs, comments and layout. `x |> f(a)` equals `f(x, a)`, and `_name` equals `_`. Literals count: the same shape with another number, string, atom or key is not a copy. Module names are compared in full, through the aliases in effect.

Not listed: code inside `quote`, functions brought in by `use`, `defrecord` and `defexception` functions, `def unquote(name)`, and files whose opening comment says both "generated" and "do not edit". A `defimpl` for several types is one function.

**Parameters (query string):**

| Param      | Required | Description |
|------------|----------|-------------|
| `path`     | Yes      | Host-side project path |
| `min_size` | No       | Smallest function listed (default: `code_copies.min_size` in `relevance.json`, 15) |
| `max`      | No       | Maximum groups to return (default: 20) |
| `all`      | No       | `true` also lists the groups whose members are all in test files |

A `min_size` or `max` that is not a number above 0 gives the default.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/code_copies?path=/projects/my_project"
```

**Response:**

```json
{
  "min_size": 15,
  "total": 7,
  "count": 7,
  "tests_only_left_out": 3,
  "groups": [
    {
      "copies": 2,
      "size": 17,
      "where": "product",
      "module_names": ["@timeout", "headers/1"],
      "members": [
        {
          "module": "Shop.Invoices",
          "function": "fetch",
          "arity": 2,
          "file": "/projects/my_project/lib/shop/invoices.ex",
          "line": 40,
          "end_line": 52
        },
        {
          "module": "Shop.Orders",
          "function": "download",
          "arity": 2,
          "file": "/projects/my_project/lib/shop/orders.ex",
          "line": 18,
          "end_line": 30
        }
      ]
    }
  ]
}
```

- `size` counts the variables, literals, module names, calls and operators of all clauses. Groups are ordered by copies times size.
- `where` is `product`, `tests` or `both`. A test file is under the project's `test/`, or under `apps/<app>/test/` of an umbrella, or its name ends in `_test.exs`.
- `tests_only_left_out` counts the groups found only in tests, which are left out by default.
- `module_names` lists what each module gives a meaning of its own: attributes, `__MODULE__`, and calls to local or imported functions. They are written alike in every copy but can differ in effect, so they need a look before the copies are merged.
- `total` counts the groups; `count` those in the answer.

Copied blocks inside larger functions, single clauses that are alike, and near copies are not found.

---

### GET /api/knowledge/audit

Unified audit combining all four Principal Consultant analyses: unprotected hubs, struct lifecycle, semantic duplicates, and behaviour integrity.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/audit?path=/projects/Giulia"
```

**Response:**

```json
{
  "audit_version": "build_90",
  "unprotected_hubs": {"modules": [...], "count": 3, "severity_counts": {"red": 2, "yellow": 1}},
  "struct_lifecycle": {"structs": [...], "count": 14},
  "semantic_duplicates": {"clusters": [...], "count": 3},
  "behaviour_integrity": {"status": "consistent", "fractures": []}
}
```

### GET /api/knowledge/conventions

Detect coding convention violations via AST analysis. 12 rules across 2 tiers: Tier 1 (metadata — instant, ETS-only) checks missing moduledoc, spec, and enforce_keys. Tier 2 (AST walk — Sourceror parse) detects anti-patterns: try-rescue flow control, silent rescue, runtime atom creation, process dictionary usage, unsupervised tasks, unless-else, single-value pipes, append-in-reduce, if-not.

**Parameters (query string):**

| Param      | Required | Description                          |
|------------|----------|--------------------------------------|
| `path`     | Yes      | Host project path                    |
| `module`   | No       | Filter violations to a single module |
| `relevance` | No      | `high`: error severity only; `medium`: error + warning; `all` (default): unfiltered |
| `suppress` | No       | Suppress specific rules for specific modules. Format: `rule:Mod1,Mod2;rule2:Mod3,Mod4`. Semicolons separate rules, colons separate rule from modules, commas separate modules. Example: `suppress=process_dictionary:MyApp.Auth.Context,MyApp.Auth.Token` |

**Example:**

```bash
# All violations
curl "http://localhost:4000/api/knowledge/conventions?path=/projects/Giulia"

# Filter to one module
curl "http://localhost:4000/api/knowledge/conventions?path=/projects/Giulia&module=Giulia.Daemon.Helpers"

# Suppress process_dictionary for auth modules (intentional usage)
curl "http://localhost:4000/api/knowledge/conventions?path=/projects/my_app&suppress=process_dictionary:MyApp.Executor,MyApp.AuthContext"
```

**Response:**

```json
{
  "total_violations": 3,
  "by_severity": {"error": 1, "warning": 0, "info": 2},
  "by_category": {
    "atoms": [
      {
        "rule": "runtime_atom_creation",
        "message": "String.to_atom/1 creates atoms from runtime strings",
        "category": "atoms",
        "severity": "error",
        "file": "/projects/Giulia/lib/giulia/daemon/helpers.ex",
        "line": 47,
        "module": "Giulia.Daemon.Helpers",
        "convention_ref": "Atoms > Never create atoms from runtime strings"
      }
    ]
  },
  "by_file": { ... },
  "suppressions_applied": {"process_dictionary": ["AlexClaw.AuthContext", "AlexClaw.CapabilityToken"]},
  "rules_checked": [
    {"rule": "missing_moduledoc", "category": "documentation", "severity": "warning", "tier": 1},
    {"rule": "missing_spec", "category": "documentation", "severity": "warning", "tier": 1},
    {"rule": "missing_enforce_keys", "category": "structs", "severity": "info", "tier": 1},
    {"rule": "try_rescue_flow_control", "category": "error_handling", "severity": "error", "tier": 2},
    {"rule": "silent_rescue", "category": "error_handling", "severity": "error", "tier": 2},
    {"rule": "runtime_atom_creation", "category": "atoms", "severity": "error", "tier": 2},
    {"rule": "process_dictionary", "category": "otp", "severity": "warning", "tier": 2},
    {"rule": "unsupervised_task", "category": "otp", "severity": "warning", "tier": 2},
    {"rule": "unless_else", "category": "control_flow", "severity": "warning", "tier": 2},
    {"rule": "single_value_pipe", "category": "pipes", "severity": "info", "tier": 2},
    {"rule": "append_in_reduce", "category": "lists", "severity": "warning", "tier": 2},
    {"rule": "if_not", "category": "control_flow", "severity": "info", "tier": 2}
  ]
}
```

When `module` filter is provided, the response also includes `"module_filter": "Module.Name"`.
When `suppress` is provided, the response includes `"suppressions_applied"` showing which rules/modules were suppressed.

---

### GET /api/knowledge/verify_l2

L1↔L2 round-trip integrity check across the graph, AST, and metric caches. For each requested payload, runs vertex/edge parity, stratified sample identity, and per-payload pass/fail. Backed by `Giulia.Persistence.Verifier.verify_l2/2`.

**Parameters (query string):**

| Param               | Required | Description                                                                                              |
|---------------------|----------|----------------------------------------------------------------------------------------------------------|
| `path`              | Yes      | Host project path                                                                                        |
| `check`             | No       | One of `graph`, `ast`, `metrics`, `all` (default `all`)                                                  |
| `sample_per_label`  | No       | Per-label edge sample size for the graph + AST identity checks (default 10)                              |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/verify_l2?path=/projects/Giulia&check=all"
```

**Response (healthy):**

```json
{
  "project": "/projects/Giulia",
  "checks": {
    "metrics": {
      "project": "/projects/Giulia",
      "overall": "pass",
      "l1_keys": 5,
      "l1_only": [],
      "l2_keys": 5,
      "l2_only": [],
      "mismatched_keys": []
    },
    "graph": {
      "project": "/projects/Giulia",
      "edge_parity": {
        "status": "match",
        "l1": 4153,
        "l2": 4153,
        "delta": 0
      },
      "l1_present": true,
      "l2_present": true,
      "overall": "pass",
      "sample_identity": {
        "overall": "pass",
        "per_label": {
          "references": {
            "ok": 10,
            "missing": 0,
            "sampled": 10,
            "total_in_label": 249
          },
          "calls": {
            "ok": 10,
            "missing": 0,
            "sampled": 10,
            "total_in_label": 3256
          },
          "depends_on": {
            "ok": 10,
            "missing": 0,
            "sampled": 10,
            "total_in_label": 558
          },
          "implements": {
            "ok": 10,
            "missing": 0,
            "sampled": 10,
            "total_in_label": 40
          },
          "supervises": {
            "ok": 10,
            "missing": 0,
            "sampled": 10,
            "total_in_label": 50
          }
        }
      },
      "vertex_parity": {
        "status": "match",
        "extra_in_l2": 0,
        "l1": 3235,
        "l2": 3235,
        "missing_in_l2": 0
      }
    },
    "ast": {
      "project": "/projects/Giulia",
      "overall": "pass",
      "sample_identity": {
        "ok": 10,
        "mismatched": 0,
        "mismatched_files": [],
        "sampled": 10
      },
      "file_set_parity": {
        "status": "match",
        "extra_in_l2": 0,
        "missing_in_l2": 0,
        "l1_count": 395,
        "l2_count": 395
      }
    }
  },
  "overall": "pass"
}
```

`overall: "fail"` indicates real cross-store divergence — investigate the failing sub-check's `mismatched_files` / `mismatched_keys` / `extra_in_l2` / `missing_in_l2` lists.

---

### GET /api/knowledge/verify_l3

L1→L3 CALLS edge integrity. Stratified sample of function-level :calls edges from L1 (libgraph in ETS) is looked up in L3 (ArcadeDB CALLS edges) by MFA endpoints; orthogonal count_parity check compares L1's current-build edges against L3's most-recent-build edges. Backed by `Giulia.Storage.Arcade.Verifier.verify/2`.

**Parameters (query string):**

| Param                | Required | Description                                                                  |
|----------------------|----------|------------------------------------------------------------------------------|
| `path`               | Yes      | Host project path                                                            |
| `sample_per_bucket`  | No       | Per-bucket sample size across the resolution-path strata (default 10)        |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/verify_l3?path=/projects/Giulia&sample_per_bucket=10"
```

**Response (healthy):**

```json
{
  "report": {
    "local": {
      "ok": 10,
      "missing": 0,
      "errors": 0,
      "sampled": 10,
      "total_in_bucket": 1485
    },
    "import": {
      "ok": 10,
      "missing": 0,
      "errors": 0,
      "sampled": 10,
      "total_in_bucket": 61
    },
    "direct": {
      "ok": 10,
      "missing": 0,
      "errors": 0,
      "sampled": 10,
      "total_in_bucket": 299
    },
    "alias_resolved": {
      "ok": 10,
      "missing": 0,
      "errors": 0,
      "sampled": 10,
      "total_in_bucket": 734
    },
    "use_import_ref": {
      "ok": 1,
      "missing": 0,
      "errors": 0,
      "sampled": 1,
      "total_in_bucket": 1
    },
    "mfa_ref": {
      "ok": 3,
      "missing": 0,
      "errors": 0,
      "sampled": 3,
      "total_in_bucket": 3
    },
    "capture_ref": {
      "ok": 10,
      "missing": 0,
      "errors": 0,
      "sampled": 10,
      "total_in_bucket": 11
    },
    "apply_ref": {
      "ok": 1,
      "missing": 0,
      "errors": 0,
      "sampled": 1,
      "total_in_bucket": 1
    },
    "predicate_bang": {
      "ok": 10,
      "missing": 0,
      "errors": 0,
      "sampled": 10,
      "total_in_bucket": 149
    }
  },
  "project": "/projects/Giulia",
  "overall": "pass",
  "count_parity": {
    "status": "match",
    "l1": 2595,
    "delta": 0,
    "l3": 2595
  },
  "l1_calls_total": 2595,
  "l3_calls_total": 2595
}
```

`count_parity.l3` is scoped to the most-recent build_id for the project (not cumulative across history), so `match` is achievable on a healthy system regardless of how many prior scans have run. ArcadeDB retention is controlled by `priv/config/scan_defaults.json :arcade_history_builds` and pruned periodically by `Giulia.Storage.Arcade.Consolidator`.

---

### GET /api/knowledge/topology

Full module dependency graph in Cytoscape.js-ready format. Returns nodes with heatmap scores, centrality (fan-in/fan-out), complexity breakdown, and edges with dependency labels. Ready to load into Cytoscape.js.

**Parameters (query string):**

| Param  | Required | Description       |
|--------|----------|-------------------|
| `path` | Yes      | Host project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/topology?path=/projects/Giulia"
```

**Response:**

```json
{
  "nodes": [
    {
      "data": {
        "id": "Giulia.AST.Extraction",
        "label": "AST.Extraction",
        "score": 68,
        "zone": "red",
        "fan_in": 13,
        "fan_out": 1,
        "complexity": 184,
        "has_test": true
      }
    },
    {
      "data": {
        "id": "Giulia.Knowledge.Builder",
        "label": "Knowledge.Builder",
        "score": 60,
        "zone": "red",
        "fan_in": 8,
        "fan_out": 5,
        "complexity": 235,
        "has_test": true
      }
    }
  ],
  "edges": [
    {
      "data": {
        "label": "depends_on",
        "source": "Giulia.Context.IndexerTest",
        "target": "Giulia.Context.Indexer"
      }
    },
    {
      "data": {
        "label": "depends_on",
        "source": "Giulia.Context.IndexerTest",
        "target": "Giulia.Context.Store"
      }
    }
  ],
  "node_count": 408,
  "edge_count": 1494
}
```

---

## Intelligence

Higher-order analysis: briefings, preflight checks, architect briefs, and plan validation. Managed by `Giulia.Daemon.Routers.Intelligence`.

Note: These endpoints are forwarded from multiple path prefixes (`/api/intelligence`, `/api/briefing`, `/api/brief`, `/api/plan`) due to historical path conventions.

### GET /api/intelligence/briefing

Surgical briefing for a prompt. Combines semantic search with graph pre-processing to identify relevant modules and context.

**Parameters (query string):**

| Param    | Required | Description                       |
|----------|----------|-----------------------------------|
| `path`   | Yes      | Host-side project path            |
| `prompt` | Yes      | The prompt to build context for (alias: `q`) |

**Example:**

```bash
curl "http://localhost:4000/api/intelligence/briefing?path=/projects/Giulia&prompt=add%20a%20new%20tool"
```

**Response:**

```json
{
  "status": "ok",
  "briefing": "--- SURGICAL BRIEFING (auto-generated) ---\n\nRelevant modules for your request:\n1. Giulia.Context.Indexer (relevance: 0.84)\n   - Hub score: 4 in / 7 ou…"
}
```

---

### POST /api/briefing/preflight

Preflight contract checklist. Returns 6 contract sections per relevant module plus `suggested_tools` ranked by semantic similarity to the prompt.

**Parameters (JSON body):**

| Field   | Required | Description                                |
|---------|----------|--------------------------------------------|
| `prompt`| Yes      | The task description                       |
| `path`  | Yes      | Host-side project path                     |
| `top_k` | No       | Number of modules to analyze (default: 5)  |
| `depth` | No       | Graph traversal depth (default: 2)         |

**Example:**

```bash
curl -X POST http://localhost:4000/api/briefing/preflight \
  -H "Content-Type: application/json" \
  -d '{"prompt": "Add caching to the knowledge store", "path": "/projects/Giulia", "top_k": 3}'
```

**Response:**

```json
{
  "timestamp": "2026-12-14T15:45:37.194265Z",
  "modules": [
    {
      "module": "Giulia.Knowledge.Facade",
      "file": "/projects/Giulia/lib/giulia/knowledge/facade.ex",
      "behaviour_contract": {
        "optional_callbacks": [],
        "implements": [],
        "optional_omitted": [],
        "heuristic_injected": [],
        "integrity": "not_a_behaviour",
        "defines_callbacks": [],
        "missing_callbacks": []
      },
      "type_contract": {
        "specs": [
          {
            "function": "impact/2",
            "spec": "impact(String.t(), map()) ::\n  {:ok, map()} | {:error, {:not_found, map()}}"
          },
          {
            "function": "pre_impact_check/2",
            "spec": "pre_impact_check(String.t(), map()) :: {:ok, map()} | {:error, term()}"
          }
        ],
        "types": [],
        "spec_coverage": 1.0
      },
      "data_contract": {
        "fields": null,
        "dependents_count": 2,
        "has_struct": false
      },
      "macro_contract": {
        "known_implications": [],
        "use_directives": []
      },
      "semantic_integrity": {
        "drift_flag": false,
        "moduledoc_excerpt": "The protocol edge for knowledge endpoints, shared by the REST router and MCP\ndispatch. It holds — ONCE — what was previously re-implemented per protocol:…",
        "similarity_to_prompt": 0.7724
      },
      "runtime_alert": null,
      "topology": {
        "dependents": [
          "Giulia.Daemon.Routers.Knowledge",
          "Giulia.MCP.Dispatch.Knowledge"
        ],
        "centrality": {
          "out_degree": 7,
          "in_degree": 2
        },
        "impact": {
          "upstream": [
            {
              "module": "Giulia.Daemon.Helpers",
              "depth": 1
            },
            {
              "module": "Giulia.Persistence.Store",
              "depth": 1
            }
          ],
          "downstream": [
            {
              "module": "Giulia.Daemon.Routers.Knowledge",
              "depth": 1
            },
            {
              "module": "Giulia.MCP.Dispatch.Knowledge",
              "depth": 1
            }
          ]
        },
        "change_risk": null
      },
      "relevance_score": 0.7724
    },
    {
      "module": "Giulia.Knowledge.Insights",
      "file": "/projects/Giulia/lib/giulia/knowledge/insights.ex",
      "behaviour_contract": {
        "optional_callbacks": [],
        "implements": [],
        "optional_omitted": [],
        "heuristic_injected": [],
        "integrity": "not_a_behaviour",
        "defines_callbacks": [],
        "missing_callbacks": []
      },
      "type_contract": {
        "specs": [
          {
            "function": "orphan_specs/1",
            "spec": "orphan_specs(String.t()) :: {:ok, list()} | {:error, term()}"
          },
          {
            "function": "test_targets/3",
            "spec": "test_targets(term(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}"
          }
        ],
        "types": [],
        "spec_coverage": 0.88
      },
      "data_contract": {
        "fields": null,
        "dependents_count": 3,
        "has_struct": false
      },
      "macro_contract": {
        "known_implications": [],
        "use_directives": []
      },
      "semantic_integrity": {
        "drift_flag": false,
        "moduledoc_excerpt": "High-level code insights and refactoring analysis for the Knowledge Graph.\n\nOrphan spec detection, test target mapping, logic flow tracing,\nstyle oracle, pre…",
        "similarity_to_prompt": 0.77
      },
      "runtime_alert": null,
      "topology": {
        "dependents": [
          "Giulia.Knowledge.Analyzer",
          "Giulia.Knowledge.InsightsTest"
        ],
        "centrality": {
          "out_degree": 8,
          "in_degree": 3
        },
        "impact": {
          "upstream": [
            {
              "module": "Giulia.AST.Processor",
              "depth": 1
            },
            {
              "module": "Giulia.Context.Store",
              "depth": 1
            }
          ],
          "downstream": [
            {
              "module": "Giulia.Knowledge.Analyzer",
              "depth": 1
            },
            {
              "module": "Giulia.Knowledge.InsightsTest",
              "depth": 1
            }
          ]
        },
        "change_risk": null
      },
      "relevance_score": 0.77
    }
  ],
  "prompt": "Add caching to the knowledge store",
  "summary": {
    "high_risk_count": 0,
    "hub_count": 2,
    "integrity_status": "consistent",
    "semantic_drift_count": 0,
    "total_modules": 3
  },
  "project_path": "/projects/Giulia",
  "semantic_available": true,
  "suggested_tools": [
    {
      "category": "knowledge",
      "params": {
        "path": {
          "in": "query",
          "doc": "Absolute project path",
          "required": true
        }
      },
      "returns": "JSON graph stats with top hub modules",
      "endpoint": "GET /api/knowledge/stats",
      "intent": "Get Knowledge Graph statistics (vertices, edges, components, hubs)",
      "relevance": 0.7599
    },
    {
      "category": "knowledge",
      "params": {
        "max": {
          "default": "20",
          "in": "query",
          "doc": "Max clusters returned",
          "required": false
        },
        "path": {
          "in": "query",
          "doc": "Absolute project path",
          "required": true
        },
        "threshold": {
          "default": "0.85",
          "in": "query",
          "doc": "Cosine similarity floor (0.0-1.0)",
          "required": false
        },
        "relevance": {
          "in": "query",
          "values": [
            "high",
            "medium"
          ],
          "doc": "Shorthand that TIGHTENS threshold: high -> 0.95, medium -> 0.90. A user-supplied threshold higher than the bucket wins -- relevance only tightens, never loos…",
          "required": false
        }
      },
      "returns": "JSON clusters of semantically similar functions",
      "endpoint": "GET /api/knowledge/duplicates",
      "intent": "Find semantic duplicates (redundant logic via embedding similarity)",
      "notes": "Requires EmbeddingServing; returns [] if unavailable OR not loaded for this role (the monitor skips it by design -- query the worker on :4000).",
      "relevance": 0.7582
    }
  ]
}
```

---

### GET /api/brief/architect

Single-call session briefing. Returns project topology, health heatmap, constitution summary, and runtime info. Recommended as the first call in any session.

`vulnerabilities` is the [dependency audit](#get-apiknowledgedependency_audit) in one
line: the number of advisories that affect a locked package, followed by what limits
the answer (`partial: 11 dependencies not checked`). When the status of the audit is
`unknown` it starts with `unknown`, gives the reason and no number.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/brief/architect?path=/projects/Giulia"
```

**Response:**

```json
{
  "runtime": {
    "available": true,
    "pulse": {
      "ets": {
        "tables": 81,
        "total_memory_mb": 9.0,
        "god_tables": [
          {
            "name": "Giulia.Context.Store",
            "size": 559,
            "memory_mb": 2.53
          },
          {
            "name": ":giulia_knowledge_graphs",
            "size": 6,
            "memory_mb": 2.471
          }
        ]
      },
      "node": "worker@giulia-worker.local",
      "timestamp": "2026-12-14T15:45:26.247521Z",
      "warnings": [],
      "beam": {
        "processes": 606,
        "run_queue": 0,
        "schedulers": 24,
        "uptime_seconds": 1734,
        "memory_mb": 175.02,
        "memory_breakdown": {
          "atom_mb": 1.46,
          "binary_mb": 11.32,
          "code_mb": 34.22,
          "ets_mb": 7.77,
          "processes_mb": 77.34
        }
      }
    },
    "hot_spots": [
      {
        "module": ":proc_lib",
        "process_count": 312,
        "reductions": 94634801,
        "message_queue": 0,
        "memory_kb": 13949.7,
        "knowledge_graph": null,
        "reductions_pct": 61.7
      },
      {
        "module": "Giulia.Runtime.Collector",
        "process_count": 1,
        "reductions": 38607603,
        "message_queue": 0,
        "memory_kb": 5559.5,
        "knowledge_graph": {
          "out_degree": 2,
          "in_degree": 10,
          "score": 58,
          "zone": "yellow",
          "complexity": 55,
          "total_degree": null
        },
        "reductions_pct": 25.2
      }
    ],
    "alerts": []
  },
  "timestamp": "2026-12-14T15:45:24.105010Z",
  "project": {
    "functions": 2657,
    "callbacks": 11,
    "modules": 403,
    "specs": 1136,
    "structs": 8,
    "types": 114,
    "files": 395
  },
  "health": {
    "unprotected_hubs": {
      "count": 26,
      "modules": [
        {
          "module": "Giulia.Monitor.Store",
          "severity": "yellow",
          "in_degree": 12,
          "has_test": true,
          "public_functions": 9,
          "spec_ratio": 0.56,
          "doc_count": 4,
          "doc_ratio": 0.44,
          "spec_count": 5
        },
        {
          "module": "Giulia.Knowledge.Topology",
          "severity": "yellow",
          "in_degree": 6,
          "has_test": true,
          "public_functions": 11,
          "spec_ratio": 0.73,
          "doc_count": 0,
          "doc_ratio": 0.0,
          "spec_count": 8
        }
      ]
    },
    "integrity": "consistent",
    "heatmap_summary": {
      "green": 227,
      "red": 2,
      "yellow": 179
    },
    "red_zones": [
      {
        "module": "Giulia.AST.Extraction",
        "score": 68
      },
      {
        "module": "Giulia.Knowledge.Builder",
        "score": 60
      }
    ]
  },
  "constitution": null,
  "vulnerabilities": "1 known vulnerability in 1 of 61 packages",
  "topology": {
    "vertices": 3235,
    "edges": 4153,
    "components": 802,
    "hubs": [
      {
        "module": "GenServer",
        "degree": 84
      },
      {
        "module": "Giulia.Context.Store",
        "degree": 61
      }
    ],
    "cycles": [
      [
        "Giulia.Context.Freshness",
        "Giulia.Context.Indexer"
      ]
    ],
    "god_modules": [
      {
        "functions": 82,
        "module": "Giulia.Knowledge.Builder",
        "file": "/projects/Giulia/lib/giulia/knowledge/builder.ex",
        "centrality": 8,
        "score": 576,
        "complexity": 235
      },
      {
        "functions": 51,
        "module": "Giulia.AST.Extraction",
        "file": "/projects/Giulia/lib/giulia/ast/extraction.ex",
        "centrality": 13,
        "score": 458,
        "complexity": 184
      }
    ]
  },
  "brief_version": "build_91"
}
```

---

### POST /api/plan/validate

Validate a proposed plan against the Property Graph. Checks for dependency violations, blast radius, and risk.

**Parameters (JSON body):**

| Field  | Required | Description                                           |
|--------|----------|-------------------------------------------------------|
| `path` | Yes      | Host-side project path                                |
| `plan` | Yes      | Plan map: `modules_touched` (module names the change modifies) and `actions` (list of maps; `{"type": "create" \| "add_dependency", "module": ..., "depends_on": [...]}` entries add proposed edges for the cycle check, other action types are ignored) |

**Example:**

```bash
curl -X POST http://localhost:4000/api/plan/validate \
  -H "Content-Type: application/json" \
  -d '{"path": "/projects/Giulia", "plan": {"modules_touched": ["Giulia.Daemon.Helpers"], "actions": [{"type": "add_dependency", "module": "Giulia.Daemon.Helpers", "depends_on": ["Giulia.Knowledge.Store"]}]}}'
```

**Response:**

```json
{
  "checks": [
    {
      "status": "pass",
      "check": "cycle_detection",
      "detail": "No new cycles (existing cycles unchanged)"
    },
    {
      "status": "pass",
      "check": "red_zone_collision",
      "detail": "No red-zone modules in plan"
    },
    {
      "status": "pass",
      "check": "hub_risk",
      "detail": "Total degree: 26"
    },
    {
      "status": "info",
      "check": "blast_radius",
      "detail": "45 downstream modules affected"
    },
    {
      "status": "pass",
      "check": "unprotected_write",
      "detail": "No unprotected hubs in plan"
    }
  ],
  "modules_touched": [
    "Giulia.Daemon.Helpers"
  ],
  "recommendations": [],
  "risk_score": 0,
  "verdict": "approved"
}
```

---

### GET /api/intelligence/enrichments

Drill-down query for external-tool enrichment findings (Credo, Dialyzer, Sobelow, test coverage) attached to a specific function MFA or module. Uncapped — returns the full set of findings for the requested target. Used by agents that need full context for a specific decision; the consumer surfaces (`/api/knowledge/dead_code`, `POST /api/knowledge/pre_impact_check`) inline a capped subset.

**Parameters (query string):**

| Param    | Required          | Description                                                                                  |
|----------|-------------------|----------------------------------------------------------------------------------------------|
| `path`   | Yes               | Host project path                                                                            |
| `mfa`    | One of mfa/module | Function MFA in `Module.function/arity` form (e.g., `Giulia.Knowledge.Store.audit/1`)        |
| `module` | One of mfa/module | Module-level findings (e.g., `Giulia.Knowledge.Store`)                                       |
| `include_functions` | No     | With `module`: `true` adds the findings on the module's own functions (not those of modules nested in it). Default `false` |

Exactly one of `mfa` or `module` must be provided. Providing neither returns HTTP 400.
Which tools were ingested, when, and how many findings per check: `enrichments`
in `GET /api/index/status`.

**Example (MFA-level):**

```bash
curl "http://localhost:4000/api/intelligence/enrichments?path=/projects/Giulia&mfa=Giulia.Knowledge.Store.audit/1"
```

**Response:**

```json
{
  "target": "Giulia.Knowledge.Store.audit/1",
  "findings": {
    "credo": [
      {
        "scope": "function",
        "module": "Giulia.Knowledge.Store",
        "function": "audit",
        "arity": 1,
        "check": "Credo.Check.Refactor.CyclomaticComplexity",
        "severity": "warning",
        "message": "...",
        "file": "lib/giulia/knowledge/store.ex",
        "line": 245,
        "column": 7,
        "column_end": 12,
        "resolution_ambiguous": false,
        "provenance": {
          "tool": "credo",
          "tool_version": "1.7.19",
          "run_at": "2026-12-21T05:30:00Z",
          "source_digest_at_run": "9b2f0c…"
        }
      }
    ],
    "dialyzer": []
  }
}
```

`file` is the source file as the tool reported it. `provenance.source_digest_at_run` is the lowercase hex MD5 of that file's content at ingest (`null` when the finding has no file or the file could not be read): a different digest of the current file means the finding may describe code that has since changed. `provenance.tool_version` is the version of the tool's package (`credo`, `dialyxir`, `sobelow`, `excoveralls`) in the project's `mix.lock`, or `"unknown"` when the lock does not list it (a tool installed as an archive or escript).

`findings` is a map keyed by tool name. An empty list (`"credo": []`) means the tool was ingested for the project but has no findings on this target. An entirely missing tool key means that tool was never ingested for the project (different signal).

---

### GET /api/intelligence/report_rules

Get canonical report generation rules (section order, scoring formulas, formatting, and Elixir idiom rules): the daemon's own copy of `docs/REPORT_RULES.md`, embedded at build time. `GET /api/discovery/report_rules` returns the same rules, or a project's own copy.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/intelligence/report_rules
```

**Response:**

```json
{
  "status": "ok",
  "rules": "# Report Generation Rules\n..."
}
```

---

## Runtime

BEAM runtime introspection endpoints. Managed by `Giulia.Daemon.Routers.Runtime`. Supports both self-introspection and remote node inspection via the optional `?node` parameter.

### GET /api/runtime/pulse

BEAM health snapshot: memory breakdown, process count, scheduler utilization, ETS table count. `beam.reductions` (build 239) is the node's total reductions since it started (`:erlang.statistics(:reductions)`); the monitor's burst detection compares it between samples as reductions per second.

**Parameters (query string):**

| Param  | Required | Description                                      |
|--------|----------|--------------------------------------------------|
| `node` | No       | Remote node name (default: self-introspection)   |

**Example:**

```bash
curl http://localhost:4000/api/runtime/pulse
```

**Response:**

```json
{
  "ets": {
    "tables": 81,
    "total_memory_mb": 9.0,
    "god_tables": [
      {
        "name": "Giulia.Context.Store",
        "size": 559,
        "memory_mb": 2.53
      },
      {
        "name": ":giulia_knowledge_graphs",
        "size": 6,
        "memory_mb": 2.471
      }
    ]
  },
  "node": "worker@giulia-worker.local",
  "timestamp": "2026-12-14T15:45:27.134116Z",
  "warnings": [],
  "beam": {
    "processes": 606,
    "run_queue": 0,
    "schedulers": 24,
    "uptime_seconds": 1735,
    "reductions": 1462033871,
    "memory_mb": 166.42,
    "memory_breakdown": {
      "atom_mb": 1.46,
      "binary_mb": 11.45,
      "code_mb": 34.22,
      "ets_mb": 7.78,
      "processes_mb": 68.62
    }
  }
}
```

---

### GET /api/runtime/top_processes

Top 10 processes sorted by a given metric.

**Parameters (query string):**

| Param    | Required | Description                                               |
|----------|----------|-----------------------------------------------------------|
| `metric` | No       | One of: `reductions`, `memory`, `message_queue` (default: `reductions`) |
| `node`   | No       | Remote node name                                          |

**Example:**

```bash
curl "http://localhost:4000/api/runtime/top_processes?metric=memory"
```

**Response:**

```json
{
  "count": 10,
  "processes": [
    {
      "current_function": ":gen_server.loop/5",
      "module": "Giulia.Persistence.WarmRestore",
      "pid": "#PID<0.340.0>",
      "reductions": 3404582,
      "registered_name": "Giulia.Persistence.WarmRestore",
      "message_queue": 0,
      "memory_kb": 10531.2,
      "metric_value": 10783968
    },
    {
      "current_function": ":gen_server.loop/5",
      "module": "Giulia.Knowledge.Store",
      "pid": "#PID<0.339.0>",
      "reductions": 328638,
      "registered_name": "Giulia.Knowledge.Store",
      "message_queue": 0,
      "memory_kb": 8045.3,
      "metric_value": 8238416
    }
  ],
  "metric": "memory"
}
```

---

### GET /api/runtime/hot_spots

Top runtime modules fused with Property Graph data. Combines process reduction counts with static analysis metrics.

**Parameters (query string):**

| Param  | Required | Description                                    |
|--------|----------|------------------------------------------------|
| `path` | No       | Host-side project path (enables graph fusion)  |
| `node` | No       | Remote node name                               |

**Example:**

```bash
curl "http://localhost:4000/api/runtime/hot_spots?path=/projects/Giulia"
```

**Response:**

```json
{
  "count": 5,
  "hot_spots": [
    {
      "module": "Giulia.Runtime.Collector",
      "process_count": 1,
      "reductions": 38642148,
      "message_queue": 0,
      "memory_kb": 6509.0,
      "knowledge_graph": {
        "out_degree": 2,
        "in_degree": 10,
        "score": 58,
        "zone": "yellow",
        "complexity": 55,
        "total_degree": null
      },
      "reductions_pct": 54.9
    },
    {
      "module": "Giulia.Supervisor",
      "process_count": 1,
      "reductions": 14714032,
      "message_queue": 0,
      "memory_kb": 9.8,
      "knowledge_graph": {
        "out_degree": 30,
        "in_degree": 0,
        "score": null,
        "zone": null,
        "complexity": null,
        "total_degree": null
      },
      "reductions_pct": 20.9
    }
  ]
}
```

---

### GET /api/runtime/trace

Short-lived per-module function call trace. Traces all calls to the specified module for the given duration.

**Parameters (query string):**

| Param      | Required | Description                                   |
|------------|----------|-----------------------------------------------|
| `module`   | Yes      | Module name to trace                          |
| `duration` | No       | Trace duration in milliseconds (default: 5000) |
| `node`     | No       | Remote node name                              |

**Example:**

```bash
curl "http://localhost:4000/api/runtime/trace?module=Giulia.Knowledge.Store&duration=3000"
```

**Response:**

```json
{
  "module": "Giulia.Knowledge.Store",
  "aborted": false,
  "calls": [
    {
      "arity": 1,
      "count": 12,
      "function": "stats"
    }
  ],
  "duration_ms": 3000,
  "total_calls": 12,
  "calls_per_second": 4.0
}
```

---

### GET /api/runtime/history

Last N runtime snapshots from the Collector.

**Parameters (query string):**

| Param  | Required | Description                           |
|--------|----------|---------------------------------------|
| `last` | No       | Number of snapshots (default: 20)     |
| `node` | No       | Remote node name                      |

**Example:**

```bash
curl "http://localhost:4000/api/runtime/history?last=5"
```

**Response:**

```json
{
  "count": 5,
  "snapshots": [
    {
      "timestamp": "2026-12-14T15:45:06.375059Z",
      "pulse": {
        "ets": {
          "tables": 81,
          "total_memory_mb": 8.99,
          "god_tables": [
            {
              "name": "Giulia.Context.Store",
              "size": 559,
              "memory_mb": 2.53
            },
            {
              "name": ":giulia_knowledge_graphs",
              "size": 6,
              "memory_mb": 2.471
            }
          ]
        },
        "node": "worker@giulia-worker.local",
        "timestamp": "2026-12-14T15:45:06.375059Z",
        "warnings": [],
        "beam": {
          "processes": 606,
          "run_queue": 0,
          "schedulers": 24,
          "uptime_seconds": 1714,
          "memory_mb": 160.8,
          "memory_breakdown": {
            "atom_mb": 1.46,
            "binary_mb": 11.12,
            "code_mb": 34.22,
            "ets_mb": 7.76,
            "processes_mb": 63.41
          }
        }
      },
      "top_processes": []
    },
    {
      "timestamp": "2026-12-14T15:45:11.379140Z",
      "pulse": {
        "ets": {
          "tables": 81,
          "total_memory_mb": 8.99,
          "god_tables": [
            {
              "name": "Giulia.Context.Store",
              "size": 559,
              "memory_mb": 2.53
            },
            {
              "name": ":giulia_knowledge_graphs",
              "size": 6,
              "memory_mb": 2.471
            }
          ]
        },
        "node": "worker@giulia-worker.local",
        "timestamp": "2026-12-14T15:45:11.379140Z",
        "warnings": [],
        "beam": {
          "processes": 606,
          "run_queue": 1,
          "schedulers": 24,
          "uptime_seconds": 1719,
          "memory_mb": 183.86,
          "memory_breakdown": {
            "atom_mb": 1.46,
            "binary_mb": 11.95,
            "code_mb": 34.22,
            "ets_mb": 7.77,
            "processes_mb": 85.63
          }
        }
      },
      "top_processes": []
    }
  ]
}
```

---

### GET /api/runtime/trend

Time-series for a single runtime metric.

**Parameters (query string):**

| Param    | Required | Description                                                     |
|----------|----------|-----------------------------------------------------------------|
| `metric` | No       | One of: `memory`, `processes`, `run_queue`, `ets_memory` (default: `memory`) |
| `node`   | No       | Remote node name                                                |

**Example:**

```bash
curl "http://localhost:4000/api/runtime/trend?metric=memory"
```

**Response:**

```json
{
  "metric": "memory",
  "points": [
    {"timestamp": "2026-03-16T10:00:00Z", "value": 240},
    {"timestamp": "2026-03-16T10:05:00Z", "value": 256}
  ],
  "count": 12
}
```

---

### GET /api/runtime/alerts

Active runtime warnings with duration (e.g., high memory, run queue buildup).

**Parameters (query string):**

| Param  | Required | Description          |
|--------|----------|----------------------|
| `node` | No       | Remote node name     |

**Example:**

```bash
curl http://localhost:4000/api/runtime/alerts
```

**Response:**

```json
{
  "alerts": [
    {"type": "high_memory", "value": 580, "threshold": 512, "unit": "MB", "duration_snapshots": 4}
  ],
  "count": 1
}
```

---

### POST /api/runtime/connect

Connect to a remote BEAM node for distributed introspection. Both nodes must share the same Erlang cookie.

**Parameters (JSON body):**

| Field    | Required | Description                                          |
|----------|----------|------------------------------------------------------|
| `node`   | Yes      | Remote node name (e.g., `myapp@192.168.1.50`)       |
| `cookie` | No       | Erlang cookie (default: uses daemon's cookie)        |

**Example:**

```bash
curl -X POST http://localhost:4000/api/runtime/connect \
  -H "Content-Type: application/json" \
  -d '{"node": "myapp@192.168.1.50", "cookie": "giulia_dev"}'
```

**Response:**

```json
{
  "status": "connected",
  "node": "myapp@192.168.1.50"
}
```

---

### GET /api/runtime/monitor/status

Monitor lifecycle status: current phase, profile count, burst detection state.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/runtime/monitor/status
```

**Response:**

```json
{
  "source_path": "/projects/Giulia",
  "phase": "watch",
  "profiles_count": 0,
  "burst_active": false
}
```

---

### GET /api/runtime/profiles

List saved performance profiles from burst analysis.

**Parameters (query string):**

| Param   | Required | Description                        |
|---------|----------|------------------------------------|
| `limit` | No       | Maximum profiles to return (default: 20) |

**Example:**

```bash
curl "http://localhost:4000/api/runtime/profiles?limit=5"
```

**Response:**

```json
{
  "profiles": [
    {
      "id": "2026-03-16T10:00:00Z",
      "timestamp": "2026-03-16T10:00:00Z",
      "duration_ms": 15000,
      "snapshot_count": 30,
      "hot_modules_count": 5,
      "bottleneck_count": 2
    }
  ],
  "count": 5
}
```

---

### GET /api/runtime/profile/latest

Most recent performance profile with full detail.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/runtime/profile/latest
```

**Response:**

```json
{
  "timestamp": "2026-12-14T15:23:46.512001Z",
  "duration_ms": 15000,
  "snapshot_count": 30,
  "peak": {
    "memory_mb": 1450.2,
    "memory_delta_mb": 210.4,
    "process_count": 812,
    "run_queue": 4
  },
  "hot_modules": [
    {
      "module": "Giulia.Knowledge.Store",
      "reductions_pct": 61.3,
      "memory_mb": 182.5,
      "sample_count": 30,
      "knowledge_graph": {
        "in_degree": 41,
        "out_degree": 22,
        "zone": "red",
        "score": 71
      },
      "hottest_functions": [
        {
          "name": "rebuild",
          "arity": 1,
          "cognitive_complexity": 6
        }
      ]
    }
  ],
  "bottleneck_analysis": [
    "Giulia.Knowledge.Store consumed 61.3% of CPU. rebuild/1 has complexity 6 — consider splitting.",
    "Memory grew by 210.4MB during burst — investigate allocations."
  ]
}
```

---

### GET /api/runtime/profile/:id

Retrieve a specific performance profile by its timestamp ID.

**Parameters (path):**

| Param | Required | Description               |
|-------|----------|---------------------------|
| `id`  | Yes      | Profile timestamp ID      |

**Example:**

```bash
curl http://localhost:4000/api/runtime/profile/2026-03-16T10:00:00Z
```

**Response:** Same structure as `/api/runtime/profile/latest`.

---

### POST /api/runtime/ingest

Receive a runtime snapshot pushed by the Monitor container. Used in the dual-container (worker + monitor) architecture.

**Parameters (JSON body):**

| Field        | Required | Description                              |
|--------------|----------|------------------------------------------|
| `node`       | Yes      | Source node name                         |
| `session_id` | Yes      | Observation session identifier           |
| `timestamp`  | Yes      | Snapshot timestamp                       |
| `metrics`    | Yes      | Runtime metrics object                   |

**Example:**

```bash
curl -X POST http://localhost:4000/api/runtime/ingest \
  -H "Content-Type: application/json" \
  -d '{"node": "myapp@host", "session_id": "abc123", "timestamp": "2026-03-16T10:00:00Z", "metrics": {"memory_mb": 256, "processes": 312}}'
```

**Response:**

```json
{
  "status": "ok",
  "session_id": "abc123",
  "snapshot_count": 15
}
```

---

### POST /api/runtime/ingest/finalize

Finalize an observation session. Produces a fused profile combining runtime snapshots with static analysis.

**Parameters (JSON body):**

| Field        | Required | Description                    |
|--------------|----------|--------------------------------|
| `session_id` | Yes      | Observation session identifier |
| `node`       | Yes      | Source node name               |

**Example:**

```bash
curl -X POST http://localhost:4000/api/runtime/ingest/finalize \
  -H "Content-Type: application/json" \
  -d '{"session_id": "abc123", "node": "myapp@host"}'
```

**Response:**

```json
{
  "status": "finalized",
  "session_id": "obs_20261214152301123456",
  "node": "myapp@192.168.1.50",
  "duration_seconds": 150,
  "snapshots_processed": 30,
  "fused_profile": {
    "hot_modules": [
      "MyApp.Worker",
      "MyApp.Repo"
    ],
    "peak_memory_mb": 412.6,
    "avg_memory_mb": 388.1,
    "peak_run_queue": 3,
    "correlation_count": 2,
    "trace_hotspot_count": 0
  }
}
```

---

### GET /api/runtime/observations

List all available fused observation sessions.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/runtime/observations
```

**Response:**

```json
{
  "observations": [
    {
      "session_id": "abc123",
      "node": "myapp@host",
      "started_at": "2026-03-16T10:00:00Z",
      "stopped_at": "2026-03-16T10:15:00Z",
      "status": "available",
      "snapshots_processed": 30,
      "duration_ms": 900000
    }
  ],
  "count": 1
}
```

---

### GET /api/runtime/observation/:session_id

Full fused observation profile with static + runtime correlation data.

**Parameters (path):**

| Param        | Required | Description                    |
|--------------|----------|--------------------------------|
| `session_id` | Yes      | Observation session identifier |

**Example:**

```bash
curl http://localhost:4000/api/runtime/observation/abc123
```

**Response:**

```json
{
  "session_id": "obs_20261214152301123456",
  "node": "myapp@192.168.1.50",
  "started_at": "2026-12-14T15:23:01.123456Z",
  "stopped_at": "2026-12-14T15:25:31.402117Z",
  "status": "available",
  "snapshots_processed": 30,
  "duration_ms": 150000,
  "profile": {...}
}
```

`profile` has the same structure as the response of `GET /api/runtime/profile/latest`.

---

## Search

Code search endpoints: text pattern matching and embedding-based semantic search. Managed by `Giulia.Daemon.Routers.Search`.

### GET /api/search

Direct text pattern search across project source files. No LLM involved.

**Parameters (query string):**

| Param     | Required | Description                         |
|-----------|----------|-------------------------------------|
| `pattern` | Yes      | Search pattern (alias: `q`)         |
| `path`    | No       | Host-side project path (default: cwd) |
| `file_pattern` | No  | File glob: `*.ex` (default), `*.exs`, or a brace list such as `*.{ex,exs}` |
| `max_results`  | No  | Maximum number of matching lines returned (default: 20) |

**Example:**

```bash
curl "http://localhost:4000/api/search?pattern=defmodule.*Router&path=/projects/Giulia"
```

**Response:**

```json
{
  "status": "ok",
  "results": "lib/giulia/daemon/routers/discovery.ex:1: defmodule Giulia.Daemon.Routers.Discovery do\nlib/giulia/daemon/routers/index.ex:1: defmodule Giulia.Daemon.Router…"
}
```

---

### GET /api/search/semantic

Semantic search by concept using embedding cosine similarity. Requires active `EmbeddingServing`.

**Parameters (query string):**

| Param     | Required | Description                               |
|-----------|----------|-------------------------------------------|
| `concept` | Yes      | Concept to search for (alias: `q`)        |
| `path`    | Yes      | Host-side project path                    |
| `top_k`   | No       | Number of results (default: 5)            |

**Example:**

```bash
curl "http://localhost:4000/api/search/semantic?concept=file%20reading&path=/projects/Giulia&top_k=3"
```

**Response:**

```json
{
  "count": 6,
  "functions": [
    {
      "arity": 2,
      "function": "fetch",
      "line": 37,
      "module": "Giulia.Intelligence.BundledDocs",
      "file": "/projects/Giulia/lib/giulia/intelligence/bundled_docs.ex",
      "score": 0.777
    },
    {
      "arity": 0,
      "function": "names",
      "line": 23,
      "module": "Giulia.Intelligence.BundledDocs",
      "file": "/projects/Giulia/lib/giulia/intelligence/bundled_docs.ex",
      "score": 0.747
    }
  ],
  "modules": [
    {
      "module": "Giulia.Intelligence.BundledDocs",
      "moduledoc": "The client-facing documents the daemon serves through\n`GET /api/discovery/docs` and the `discovery_docs` MCP tool: `SKILL.md`\n(how to use the API) and `docs/REPORT_RULES.md` (how to write a report).\n\nBoth are embedded at compile time…",
      "score": 0.8111
    },
    {
      "module": "Giulia.Knowledge.Conventions",
      "moduledoc": "Convention violation detection via AST analysis.\n\nChecks Elixir source files against a defined set of coding conventions,\nreturning structured violations gro…",
      "score": 0.7981
    }
  ],
  "concept": "file reading"
}
```

---

### GET /api/search/semantic/status

Check semantic search index status (whether embeddings are loaded for a project).

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/search/semantic/status?path=/projects/Giulia"
```

**Response:**

```json
{
  "available": true,
  "model": "all-MiniLM-L6-v2",
  "module_vectors": 403,
  "function_vectors": 1338,
  "embedding_in_progress": false
}
```

---

## Monitor

The monitor interface (`/ui`, on the monitor node), the request event feed and observation sessions. The `/api/monitor/*` routes are managed by `Giulia.Daemon.Routers.Monitor`.

### GET /ui (monitor node, port 4001)

The monitor interface, a Phoenix LiveView page served by the monitor node only
(`Giulia.MonitorWeb.Endpoint`, which passes every other path to the daemon API,
so the monitor's `/api/...` routes are unchanged). The worker does not serve it.

It shows one project of the worker: index status, a dependency graph that opens on a focus module and grows on double-click,
the selected module's details (heatmap, change risk, unresolved calls, runtime
hot spots) and one analysis at a time (cycles, god modules, facades, dead code,
unprotected hubs, OTP risks, single-implementer behaviours, isolated
complexity, orphan specs, duplicates, unresolved calls), whose modules are
highlighted in the graph. The page reads the worker over Erlang distribution
and updates after each scan of the project without a reload.

**Parameters (query):**

| Name | Required | Description |
|---|---|---|
| `project` | no | Project path as the worker indexes it (e.g. `/projects/Giulia`); without it the page asks for one |
| `focus` | no | Module the graph opens on; default: the project's most connected module |

**Example:**

```bash
# Open in browser
http://localhost:4001/ui?project=/projects/Giulia&focus=Giulia.Context.Indexer
```

**Response:** HTML page; the LiveView connects over a WebSocket at `/live`.

### GET /ui/config (monitor node, port 4001)

The configuration page of the monitor interface: the `priv/config/*.json`
files, for each whether the shipped default or a local version is in use
and what a change affects, and one file edited as a form or as JSON text.
*Validate* checks the edit (the default's shape, then the file's loader);
*Save locally* writes it to the override folder (`GIULIA_CONFIG_DIR`) and
applies it on the worker and the monitor; *Back to default* removes it.
For files that shape the index the page offers to rescan projects. See
[CONFIGURATION.md](CONFIGURATION.md#local-overrides).

**Parameters (query):** `file` (optional, e.g. `scoring.json`), `project`
(optional, kept for the other pages).

**Response:** HTML page (LiveView).

---

### GET /ui/projects (monitor node, port 4001)

The projects page of the monitor interface: the project sources of the worker
(see [Project sources](#project-sources)) with their repository, branch, commit,
last and next update, state and error; a form to add one, and *Update now* and
*Remove* for each, and a choice of the token it is read with. Removal asks first and
keeps the files unless told otherwise. A second part lists the
[access tokens](#access-tokens) by name, stores or replaces one, and deletes an
unused one; a stored token is never shown.
Says so, and offers no action, when the worker runs without
`GIULIA_MANAGED_PROJECTS=true`. In both cases a last part has one line on the known
vulnerabilities of each project the worker knows, the same as `vulnerabilities` in the
[architect brief](#get-apibriefarchitect).

**Parameters (query):** `project` (optional, kept for the other pages).

**Response:** HTML page (LiveView).

---

### GET /ui/requests (monitor node, port 4001)

The request feed of the monitor interface: the worker's recorded HTTP
events, newest first, as they happen, filtered to one project (by default)
and by path prefixes to hide. A menu in the header switches between this
page and the graph page, keeping the project.

**Parameters (query):** `project` (optional), as for `GET /ui`.

**Response:** HTML page (LiveView).

---

### GET /ui/runtime (monitor node, port 4001)

The runtime page of the monitor interface: the worker's pulse (memory,
processes, run queue, ETS, uptime, warnings), the collector's alerts, a
trend of memory, processes and run queue over the last 20 samples, and the
top processes by reductions, memory or message queue; the burst profiles
recorded by the monitor (peak usage, hot modules, bottleneck notes); the
monitor's phase and its observation of another node, started (node,
optional cookie, interval) and stopped from the page. Read every 5 s.

**Parameters (query):** `project` (optional, kept for the other pages).

**Response:** HTML page (LiveView).

---

### GET /ui/storage (monitor node, port 4001)

The storage page of the monitor interface, for one project ready on the
worker, each action on demand, with its verdict and full report: the L2
cache check (as `POST /api/index/verify`), L1 against L2 (as
`GET /api/knowledge/verify_l2?check=all`), L1 against L3 (as
`GET /api/knowledge/verify_l3`) and the L2 compaction (as
`POST /api/index/compact`, optionally `include=arcade`), which the browser
asks to confirm first.

**Parameters (query):** `project` (optional; without it the page asks for one).

**Response:** HTML page (LiveView).

---

### GET /api/monitor/stream

SSE endpoint for real-time telemetry events. Subscribe to receive OODA loop events, LLM calls, tool executions, and API requests as they happen.

**Parameters:** None.

**Example:**

```bash
curl -N http://localhost:4000/api/monitor/stream
```

**Response (SSE):**

```
event: connected
data: {"status":"ok"}

event: event
data: {"event":"ooda.step","measurements":{"duration_ms":150},"metadata":{"step":"think"},"timestamp":"2026-03-16T10:00:00Z"}
```

---

### GET /api/monitor/history

Recent telemetry events from the rolling buffer (last N events, default 50).

**Parameters (query string):**

| Param | Required | Description                          |
|-------|----------|--------------------------------------|
| `n`   | No       | Number of events to return (default: 50) |

**Example:**

```bash
curl "http://localhost:4000/api/monitor/history?n=10"
```

**Response:**

```json
{
  "events": [
    {
      "event": "ooda.step",
      "measurements": {"duration_ms": 150},
      "metadata": {"step": "think"},
      "timestamp": "2026-03-16T10:00:00Z"
    }
  ],
  "count": 10
}
```

---

### POST /api/monitor/observe/start

Start an async observation session targeting a remote BEAM node. The Monitor container will periodically push runtime snapshots to the Worker.

**Parameters (JSON body):**

| Field           | Required | Description                                           |
|-----------------|----------|-------------------------------------------------------|
| `node`          | Yes      | Target node name (e.g., `myapp@192.168.1.50`)        |
| `cookie`        | No       | Erlang cookie for authentication                      |
| `worker_url`    | No       | Worker URL for snapshot push (default: auto-detected) |
| `interval_ms`   | No       | Snapshot interval in milliseconds                     |
| `trace_modules` | No       | List of module names to trace during observation      |

**Example:**

```bash
curl -X POST http://localhost:4000/api/monitor/observe/start \
  -H "Content-Type: application/json" \
  -d '{"node": "myapp@192.168.1.50", "cookie": "giulia_dev", "interval_ms": 5000}'
```

**Response:**

```json
{
  "status": "observing",
  "node": "myapp@192.168.1.50",
  "session_id": "obs_20261214152301123456",
  "interval_ms": 5000,
  "trace_modules": [],
  "started_at": "2026-12-14T15:23:01.123456Z"
}
```

---

### POST /api/monitor/observe/stop

Stop the active observation and trigger Worker-side finalization.

**Parameters (JSON body):**

| Field  | Required | Description                                 |
|--------|----------|---------------------------------------------|
| `node` | No       | Node name (for multi-target disambiguation) |

**Example:**

```bash
curl -X POST http://localhost:4000/api/monitor/observe/stop \
  -H "Content-Type: application/json" \
  -d '{}'
```

**Response:**

```json
{
  "status": "stopped",
  "node": "myapp@192.168.1.50",
  "session_id": "obs_20261214152301123456",
  "started_at": "2026-12-14T15:23:01.123456Z",
  "stopped_at": "2026-12-14T15:25:31.402117Z",
  "snapshots_pushed": 30,
  "finalize": {
    "status": "finalized",
    "session_id": "obs_20261214152301123456",
    "node": "myapp@192.168.1.50",
    "duration_seconds": 150,
    "snapshots_processed": 30,
    "fused_profile": {
      "hot_modules": [
        "MyApp.Worker",
        "MyApp.Repo"
      ],
      "peak_memory_mb": 412.6,
      "avg_memory_mb": 388.1,
      "peak_run_queue": 3,
      "correlation_count": 2,
      "trace_hotspot_count": 0
    }
  }
}
```

---

### GET /api/monitor/observe/status

Check whether an observation is currently running.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/monitor/observe/status
```

**Response:**

```json
{
  "status": "observing",
  "node": "myapp@192.168.1.50",
  "session_id": "obs_20261214152301123456",
  "started_at": "2026-12-14T15:23:01.123456Z",
  "snapshots_pushed": 9,
  "trace_modules": [],
  "elapsed_seconds": 45
}
```

---

## Discovery

Self-describing API discovery. Aggregates `__skills__/0` from all 8 domain sub-routers at runtime. Managed by `Giulia.Daemon.Routers.Discovery`.

### GET /api/discovery/skills

List all available API skills (endpoints) with optional category filter.

**Parameters (query string):**

| Param      | Required | Description                           |
|------------|----------|---------------------------------------|
| `category` | No       | Filter by category name               |

**Example:**

```bash
curl "http://localhost:4000/api/discovery/skills?category=knowledge"
```

**Response:**

```json
{
  "skills": [
    {
      "intent": "Get Property Graph statistics (vertices, edges, components, hubs)",
      "endpoint": "GET /api/knowledge/stats",
      "params": {"path": "required"},
      "returns": "JSON graph stats with top hub modules",
      "category": "knowledge"
    }
  ],
  "count": 23
}
```

---

### GET /api/discovery/categories

List all skill categories with endpoint counts.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/discovery/categories
```

**Response:**

```json
{
  "categories": [
    {"category": "discovery", "count": 5},
    {"category": "index", "count": 10},
    {"category": "intelligence", "count": 6},
    {"category": "knowledge", "count": 31},
    {"category": "monitor", "count": 5},
    {"category": "runtime", "count": 16},
    {"category": "search", "count": 3}
  ],
  "total": 7
}
```

---

### GET /api/discovery/search

Search skills by keyword. Case-insensitive substring match on the `intent` field.

**Parameters (query string):**

| Param | Required | Description       |
|-------|----------|-------------------|
| `q`   | Yes      | Search keyword    |

**Example:**

```bash
curl "http://localhost:4000/api/discovery/search?q=dead%20code"
```

**Response:**

```json
{
  "count": 1,
  "query": "dead code",
  "skills": [
    {
      "category": "knowledge",
      "params": {
        "path": {
          "in": "query",
          "doc": "Absolute project path",
          "required": true
        },
        "relevance": {
          "default": "all",
          "in": "query",
          "values": [
            "high",
            "medium"
          ],
          "doc": "high -> :genuine only; medium -> :genuine + :uncategorized (= :actionable); all/absent -> unfiltered",
          "required": false
        }
      },
      "returns": "JSON list of unused functions",
      "endpoint": "GET /api/knowledge/dead_code",
      "intent": "Detect dead code (functions defined but never called)",
      "notes": "Excludes OTP callbacks, behaviour implementations, framework entry points. :enrichments appear per entry only when external-tool findings are ingested (POST …"
    }
  ]
}
```

### GET /api/discovery/report_rules

Get the REPORT_RULES.md location and content. Used by clients to retrieve the canonical report generation rules without hardcoding paths.

**Parameters (query string):**

| Param  | Required | Description                              |
|--------|----------|------------------------------------------|
| `path` | No       | Host project path (checks for local copy)|

**Example:**

```bash
curl "http://localhost:4000/api/discovery/report_rules"
```

**Response:**

```json
{
  "host_path": "~/.claude/REPORT_RULES.md",
  "local_path": null,
  "content": "# Report Generation Rules\n...",
  "hint": "host_path uses ~ (client resolves). Content included as fallback."
}
```

### GET /api/discovery/docs

The client documentation of the running build: `SKILL.md` (how to use the API) and `REPORT_RULES.md` (how to write an analysis report). Both are embedded in the daemon at compile time, so the text always matches the build that serves it, whatever copy a client keeps locally. Each document carries the SHA-256 of its bytes. A client hashes its local copy and passes the hash: the answer says whether the copy is current and includes the text only when it is not.

**Parameters (query string):**

| Param    | Required | Description |
|----------|----------|-------------|
| `name`   | No       | `skill` or `report_rules`. Without it the documents are listed with their hashes, without text |
| `sha256` | No       | Hex SHA-256 of the local copy (case and surrounding whitespace ignored) |

**Examples:**

```bash
curl "http://localhost:4000/api/discovery/docs"
curl "http://localhost:4000/api/discovery/docs?name=skill"
curl "http://localhost:4000/api/discovery/docs?name=skill&sha256=$(sha256sum SKILL.md | cut -d' ' -f1)"
```

**Response (list):**

```json
{
  "build": 208,
  "docs": [
    {"name": "skill", "sha256": "3f2a…", "bytes": 38675, "build": 208},
    {"name": "report_rules", "sha256": "9c41…", "bytes": 48550, "build": 208}
  ]
}
```

**Response (one document, local copy stale):**

```json
{
  "name": "skill",
  "sha256": "3f2a…",
  "bytes": 38675,
  "build": 208,
  "current": false,
  "content": "# Giulia …"
}
```

`current` appears only when `sha256` is given; when it is `true`, `content` is omitted. An unknown `name` answers **404** with `{"error": "unknown document: <name>", "available": ["skill", "report_rules"]}`. The MCP tool is `discovery_docs`, with the same parameters.

---

## Project sources

GitHub repositories, public or private, that the worker clones, updates every 5 minutes and
scans itself. Managed by `Giulia.Daemon.Routers.Projects`.

Off by default: every endpoint answers **403** unless the worker runs with
`GIULIA_MANAGED_PROJECTS=true`, and always on the monitor. See
[Managed projects](INSTALLATION.md#managed-projects) for when to enable it.

A request that changes something needs `Content-Type: application/json` or no
body (**415** otherwise), and is refused with **403** when it carries the
`Origin` of another host. Every request, reading included, must name the daemon by
`localhost`, an IP address or a name in `GIULIA_ALLOWED_HOSTS`; any other `Host`
answers **403**.

Every answer about a source has this form:

```json
{
  "name": "app",
  "url": "https://github.com/example/app.git",
  "branch": null,
  "followed_branch": "main",
  "credential": null,
  "paused": false,
  "path": "/projects/app",
  "state": "up_to_date",
  "commit": "0f3c1e0b6a4d2c9e8f7a6b5c4d3e2f1a0b9c8d7e",
  "analysable": true,
  "last_update": "2026-12-24T14:05:12.345678Z",
  "next_update": "2026-12-24T14:10:12.345678Z",
  "error": null
}
```

| Field | Meaning |
|---|---|
| `branch` | The branch followed; `null` follows the repository's default branch |
| `followed_branch` | The name of that branch, also when it is the default one. `null` until the first update, and when the repository's `HEAD` is no branch |
| `credential` | Name of the [token](#access-tokens) it is read with; `null` for a public repository |
| `path` | The project path for the other endpoints |
| `state` | `waiting`, `cloning`, `updating`, `scanning`, `up_to_date`, `access_refused`, `failed` or `paused`. `access_refused`: the address is wrong, or the repository is private and its token is missing, not valid or not permitted to read it; GitHub does not tell these apart |
| `analysable` | `false` when the repository has no project marker; `accepted_markers` then lists them. `null` before the first clone |
| `paused` | `true`: the source is listed, without files, index or updates ([pause](#post-apiprojectssourcesnamepause)) |
| `next_update` | `null` for a paused source. After a failure the wait doubles, up to one hour |
| `error` | Why the last clone or update failed |

### GET /api/projects/sources

Every source with its state: `{"sources": [...], "count": 1}`.

### PUT /api/projects/sources/:name

Add a source, or replace its address, branch and token: a field left out is cleared. `:name` is the folder under
`/projects`: letters, digits, `.`, `_` and `-`, starting with a letter or digit,
at most 100 characters.

| Body field | Required | Description |
|---|---|---|
| `url` | yes | `https://github.com/<owner>/<repository>`, with or without `.git` |
| `branch` | no | The default branch when absent |
| `credential` | no | Name of a stored token, for a private repository |

```bash
curl -X PUT http://localhost:4000/api/projects/sources/app \
  -H "Content-Type: application/json" \
  -d '{"url": "https://github.com/example/app"}'
```

**202** with `{"source": {...}}`: the clone and the scan go on in the background,
and a wrong address or an unreachable repository appears in the source's `error`.
Repeating the same request changes nothing.

| Status | When |
|---|---|
| 409 | A folder or source of that name exists (letter case ignored), or the name holds a clone of another repository |
| 422 | The name, address or branch is not accepted, no token of that name is stored, or the body has an unknown field |

### GET /api/projects/sources/save

The list of sources, to keep in a file and load after a new installation or on another
daemon. `credential` is the name of a token; the tokens are not part of it. A paused
source has `"paused": true` and is loaded as paused.

```json
{
  "sources": [
    {"name": "app", "url": "https://github.com/example/app.git", "branch": null, "credential": "team"}
  ]
}
```

### POST /api/projects/sources/load

Add the sources of a saved list. A name already listed is skipped and stays as it is; an
entry that cannot be added is reported and does not stop the others. A source whose
token is not stored is added, fails with `no token named <name> is stored`, and is tried
again as soon as the token is stored.

```bash
curl -s http://localhost:4000/api/projects/sources/save > giulia_projects.json
curl -X POST http://localhost:4000/api/projects/sources/load \
  -H "Content-Type: application/json" --data-binary @giulia_projects.json
```

```json
{
  "added": ["app"],
  "skipped": [],
  "refused": [{"name": "old", "error": "a folder named old already exists"}],
  "missing_tokens": ["team"]
}
```

**202**: the clones and scans go on in the background. With `?dry_run=true` the answer
is the same with **200**, and nothing is added. **422** when the body is not a saved list.
The `name` of a refused entry is `null` when it has none.

### POST /api/projects/sources/:name/update

Update now and reset the wait after failures. **202** with `{"source": {...}}`;
**404** for an unknown source, **409** for a paused one.

### POST /api/projects/sources/:name/pause

Free the space of a source and keep its definition: its clone, its index, its compiled
files and its fetched dependencies are deleted, and it is not updated until it is
resumed. Until then its project cannot be queried. **200** with `{"source": {...}}`;
pausing it again changes nothing. A `PUT` can change a paused source, which stays paused.

| Status | When |
|---|---|
| 404 | Unknown source |
| 409 | The source is being updated, scanned or compiled, or its folder is not a clone made by the daemon |

### POST /api/projects/sources/:name/resume

Clone and scan a paused source again; its dependencies are fetched and everything is
compiled anew. **202** with `{"source": {...}}`; **404** for an unknown source. A source
that is not paused stays as it is.

### DELETE /api/projects/sources/:name

Stop updating a source. The clone stays unless `?delete_files=true` is given,
which deletes it with the cached index inside it, its compiled files and its fetched
dependencies; the project's ArcadeDB history
is left to the normal retention. A clone that stays has to be deleted by hand
before its name can be added again.

**200** with `{"status": "removed", "name": "app", "files_deleted": false}`.

| Status | When |
|---|---|
| 404 | Unknown source |
| 409 | The source is being updated; or, with `delete_files=true`, it is being scanned or its folder is not a clone made by the daemon |

### Access tokens

Tokens for private repositories, stored by name. The endpoints follow the rules
above (**403** when the feature is off, JSON bodies only). They are left out of
endpoint discovery and of MCP, no answer contains a token, and the request feed
keeps neither their query string nor their answer. The API has no encryption of its
own: see [Private repositories](INSTALLATION.md#private-repositories).

| Endpoint | Answer |
|---|---|
| `GET /api/projects/credentials` | **200** with the names |
| `PUT /api/projects/credentials/:name` | Store or replace a token: **204**. The projects using it are updated at once |
| `DELETE /api/projects/credentials/:name` | **204**; **404** for an unknown name; **409** while a project uses it |

A name holds lower-case letters, digits, `_` and `-`, starts with a letter or digit,
and has at most 40 characters. The body of the `PUT` is `{"token": "..."}`, 20 to 1000
characters without spaces; anything else answers **422**.

```bash
# Reads the token without showing it or leaving it in the shell history.
read -rs TOKEN
printf '{"token": "%s"}' "$TOKEN" | curl -X PUT --data-binary @- \
  -H "Content-Type: application/json" http://localhost:4000/api/projects/credentials/team
```

```json
{
  "credentials": [
    {"name": "team", "projects": ["app"],
     "last_use": {"at": "2026-12-24T14:05:12.345678Z", "result": "ok"}}
  ],
  "count": 1
}
```

`last_use` is the last answer to this token since the worker started: `ok`, `refused`,
or `null` before the first.

---

## Index freshness

The index changes only when a project is scanned. Between scans, every
answer describes the files as they were at the last scan. The daemon
compares the index with the files on disk and reports the difference:

| Field | Meaning |
|---|---|
| `changed` | Indexed files whose content differs from what was indexed. A file whose modification time changed but whose content did not (a checkout, a copy) is not counted. |
| `added` | Files a scan would index that are not in the index. |
| `deleted` | Indexed files that no longer exist. |
| `stale` | `changed + added + deleted`. |
| `sample` | Up to five of those files, relative to the project. |
| `checked_at` | When the comparison ran. |
| `refreshing` | `true` while a refresh of the project runs. |

The comparison walks the project's scan roots, so it is cached per
project and dropped when a scan of the project completes. A report older
than 15 seconds is still returned while a new comparison runs in the
background, so `checked_at` can be a few seconds behind the request; only
a project with no report for its current index waits for one.

- **REST:** a response for an indexed project (`path` in the query string
  or JSON body) carries the header `x-giulia-index-stale: <stale>` when
  `stale > 0`, and `x-giulia-index-refreshing: true` while a refresh runs.
  The response body is unchanged.
- **MCP:** a tool result for an indexed project (`path` argument) carries
  the full report in `_meta` under `giulia/index_freshness` when
  `stale > 0` or a refresh runs. The result content is unchanged.
- `GET /api/index/status` includes the report as `freshness`.

`POST /api/index/scan` brings the index up to date; for an indexed project
it is a refresh, which re-indexes only the files that changed and keeps the
project answering meanwhile. Projects in use are also refreshed
automatically: a project named by a request in the last 30 minutes is checked
every 5 seconds and refreshed once its changed files have stopped changing for
two checks (`priv/config/live_reindex.json`).

---

## Error Responses

All endpoints return errors in a consistent format:

```json
{
  "error": "Description of what went wrong"
}
```

Common HTTP status codes:

| Code | Meaning                                                    |
|------|------------------------------------------------------------|
| 200  | Success                                                    |
| 400  | Bad request (missing required parameters)                  |
| 404  | Resource not found (module not in graph, profile missing)  |
| 409  | Project not ready (scan in progress, never scanned), or its index changed while the request ran and kept changing over three attempts (`"error": "the index of <path> changed during the request"`): retry |
| 422  | Unprocessable entity (valid request but processing failed) |
| 500  | Internal server error                                      |
| 503  | Service unavailable (EmbeddingServing not loaded)          |

---

## MCP

Giulia exposes a native Model Context Protocol (MCP) server at `/mcp`. MCP allows AI assistants and other MCP clients to discover and invoke Giulia's analysis tools as structured tool calls, without constructing HTTP requests manually.

### Setup

**1. Set the MCP key** in `.env` next to `docker-compose.yml` (or in the environment); the compose file passes it through and has no default:

```bash
GIULIA_MCP_KEY=your-secret-key-here
```

The MCP server only starts if `GIULIA_MCP_KEY` is set to a non-empty value. Without it, `/mcp` returns 401.

**2. Configure the client** by creating `.mcp.json` in your project root:

```json
{
  "mcpServers": {
    "giulia": {
      "type": "http",
      "url": "http://localhost:4000/mcp",
      "headers": {
        "Authorization": "Bearer your-secret-key-here"
      }
    }
  }
}
```

### How It Works

The 86 `@skill`-annotated sub-router endpoints are exposed as MCP tools, minus the SSE endpoint and the 8 project source endpoints (see [Excluded Endpoints](#excluded-endpoints) below) — 77 tools in total. The mapping is generated at boot by `Giulia.MCP.ToolSchema` from the same `@skill` annotations that power the Discovery API.

**Tool naming convention** — endpoint path maps to tool name:

| REST Endpoint | MCP Tool Name |
|---|---|
| `GET /api/knowledge/stats` | `knowledge_stats` |
| `GET /api/index/modules` | `index_modules` |
| `POST /api/runtime/connect` | `runtime_connect` |
| `GET /api/brief/architect` | `brief_architect` |
| `POST /api/knowledge/pre_impact_check` | `knowledge_pre_impact_check` |

Rule: strip `METHOD /api/`, replace `/` with `_`. Path params like `:id` become `by_id`.

**Parameter mapping** — REST query params and body fields become flat tool arguments:

| REST | MCP Tool Call |
|---|---|
| `GET /api/knowledge/impact?path=P&module=M&depth=2` | `knowledge_impact(path="P", module="M", depth="2")` |
| `POST /api/index/scan` with body `{"path":"P"}` | `index_scan(path="P")` |

All arguments are strings. The server parses integers and floats internally.

### Calling MCP Tools from LLMs

When an LLM client connects via MCP, it sees each tool with its description and parameter schema. The LLM calls tools by name with a flat argument map:

```json
{
  "name": "knowledge_stats",
  "arguments": {
    "path": "/projects/my_project"
  }
}
```

**Required vs optional parameters:** The tool schema declares which parameters are required. The `path` parameter is required for most tools (exceptions: `discovery_categories`, `runtime_pulse`, `runtime_monitor_status`). Optional parameters can be omitted.

**The `path` parameter** accepts either the host-side project path (for example `/path/to/my_project`), which `PathMapper` translates to the container path, or the container path itself (`/projects/my_project`), just like the REST API.

### MCP Resources

Five resource templates are available via the `giulia://` URI scheme:

| URI Pattern | Description |
|---|---|
| `giulia://projects/{path}` | Project summary and index stats (use `list` for all projects) |
| `giulia://modules/{path}` | List indexed modules for a project |
| `giulia://graph/{path}` | Knowledge Graph statistics |
| `giulia://skills/{category}` | Available API skills (use `list` for all) |
| `giulia://status` | Daemon status (node, version, role, active projects) |

### Excluded Endpoints

The SSE stream (`/api/monitor/stream`) is excluded from MCP: it is not compatible with the tool call/response model. The project source endpoints (`/api/projects/sources`) are excluded because they add code that the worker compiles and runs, and the token endpoints (`/api/projects/credentials`) because they handle secrets. `POST /api/advisories/accept` is excluded because a person has to decide it.

The gap between the 92 REST endpoints and the 77 MCP tools is the 6 core endpoints (defined directly in the Endpoint module, not `@skill`-annotated sub-router routes) plus the SSE endpoint and the 8 project source endpoints. The static `/favicon.ico` route is not an API endpoint and is excluded from the REST count.

---

## Quick Reference

| Category     | Count | Prefix               |
|--------------|-------|-----------------------|
| Core         | 6     | `/health`, `/api/*`   |
| Index        | 10    | `/api/index/*`        |
| Knowledge    | 33    | `/api/knowledge/*`    |
| Intelligence | 6     | `/api/intelligence/*`, `/api/briefing/*`, `/api/brief/*`, `/api/plan/*` |
| Runtime      | 16    | `/api/runtime/*`      |
| Search       | 3     | `/api/search/*`       |
| Monitor      | 5     | `/api/monitor/*`      |
| Discovery    | 5     | `/api/discovery/*`    |
| Projects     | 8     | `/api/projects/sources/*` |
| MCP          | 77    | `/mcp` (tools) + `giulia://` (resources) |
| **Total**    | **92 REST + 77 MCP tools** |                |

Note: The 92 REST total includes 6 core endpoints defined in the Endpoint module. The 8 sub-routers contribute 86 self-describing skills via the `@skill` decorator pattern, queryable at runtime through the Discovery API. The 77 MCP tools are auto-generated from these same skills (minus the SSE endpoint and the project source endpoints; core endpoints are not exposed via MCP).
