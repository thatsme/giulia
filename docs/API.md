# Giulia REST API Reference

> **Document version**: Build 191 · v0.3.14 · 2026-12-14

Complete reference for all REST API endpoints exposed by the Giulia daemon on port 4000.

**Base URL:** `http://localhost:4000`

**Content-Type:** All POST endpoints accept `application/json`. All responses return `application/json` unless otherwise noted.

**Path Convention:** Most GET endpoints under `/api/index` and `/api/knowledge` require `?path=P` where `P` is the host-side project path (e.g., `C:/Development/GitHub/MyApp`). POST endpoints take `path` in the JSON body. The `PathMapper` translates host paths to container paths automatically.

**Authentication:** REST endpoints have no authentication. The MCP endpoint (`/mcp`) requires a Bearer token via the `GIULIA_MCP_KEY` environment variable. Giulia is a local development tool designed for localhost access only. It is not designed for network exposure -- do not bind to 0.0.0.0 or expose port 4000 to untrusted networks. See [SECURITY.md](../SECURITY.md) for the full threat model.

**MCP Access:** All tool endpoints are also available via the Model Context Protocol at `/mcp`. See the [MCP](#mcp) section for setup and usage.

---

## Table of Contents

1. [Core](#core) (10 endpoints)
2. [Index](#index) (10 endpoints)
3. [Knowledge](#knowledge) (31 endpoints)
4. [Intelligence](#intelligence) (6 endpoints)
5. [Runtime](#runtime) (16 endpoints)
6. [Search](#search) (3 endpoints)
7. [Transaction](#transaction) (3 endpoints)
8. [Approval](#approval) (2 endpoints)
9. [Monitor](#monitor) (7 endpoints)
10. [Discovery](#discovery) (4 endpoints)
11. [MCP](#mcp) (Model Context Protocol)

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
  "version": "v0.3.14.191",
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

### POST /api/command

Main command endpoint. Accepts either a structured command or a free-text chat message for LLM inference.

**Parameters (JSON body):**

| Field     | Required | Description                                    |
|-----------|----------|------------------------------------------------|
| `message` | Yes*     | Free-text prompt for LLM inference             |
| `command` | Yes*     | Structured command (`init`, `status`, `projects`) |
| `path`    | Yes      | Host-side project path                         |

*One of `message` or `command` is required.

**Example (chat):**

```bash
curl -X POST http://localhost:4000/api/command \
  -H "Content-Type: application/json" \
  -d '{"message": "List all modules", "path": "C:/Development/GitHub/Giulia"}'
```

**Response:**

```json
{
  "status": "ok",
  "response": "Indexed modules:\n- Giulia.Application\n- Giulia.Client\n..."
}
```

---

### POST /api/command/stream

SSE streaming inference. Returns a chunked `text/event-stream` response with real-time inference steps.

**Parameters (JSON body):**

| Field     | Required | Description                |
|-----------|----------|----------------------------|
| `message` | Yes      | Free-text prompt           |
| `path`    | Yes      | Host-side project path     |

**Example:**

```bash
curl -N -X POST http://localhost:4000/api/command/stream \
  -H "Content-Type: application/json" \
  -d '{"message": "Explain the supervision tree", "path": "C:/Development/GitHub/Giulia"}'
```

**Response (SSE):**

```
event: start
data: {"request_id": "#Ref<0.1234.5.6>"}

event: step
data: {"type": "think", "content": "..."}

event: complete
data: {"type": "complete", "response": "The supervision tree..."}
```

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
  -d '{"path": "C:/Development/GitHub/Giulia"}'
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
    {"path": "/projects/Giulia", "pid": "#PID<0.500.0>"},
    {"path": "/projects/MyApp", "pid": "#PID<0.600.0>"}
  ]
}
```

---

### POST /api/init

Initialize a project context. Scans for `GIULIA.md` and starts a `ProjectContext` GenServer.

**Parameters (JSON body):**

| Field  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |
| `opts` | No       | Initialization options (map) |

**Example:**

```bash
curl -X POST http://localhost:4000/api/init \
  -H "Content-Type: application/json" \
  -d '{"path": "C:/Development/GitHub/MyApp"}'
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
  "in_container": true,
  "mappings": [
    {"host": "C:/Development/GitHub", "container": "/projects"}
  ]
}
```

---

### GET /api/agent/last_trace

Returns the last inference trace (OODA loop steps, tool calls, timing).

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/agent/last_trace
```

**Response:**

```json
{
  "trace": {
    "steps": ["think", "validate", "execute"],
    "tool_calls": [...],
    "duration_ms": 2340
  }
}
```

---

### GET /api/approvals

List all pending approval requests from the inference consent gate.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/approvals
```

**Response:**

```json
{
  "pending": [],
  "count": 0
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
curl "http://localhost:4000/api/index/modules?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "modules": [
    {"name": "Giulia.Application", "file": "lib/giulia/application.ex"},
    {"name": "Giulia.Client", "file": "lib/giulia/client.ex"}
  ],
  "count": 138
}
```

---

### GET /api/index/functions

List functions in a project, optionally filtered by module.

**Parameters (query string):**

| Param    | Required | Description                        |
|----------|----------|------------------------------------|
| `path`   | Yes      | Host-side project path             |
| `module` | No       | Filter by module name (e.g., `Giulia.Tools.Registry`) |

**Example:**

```bash
curl "http://localhost:4000/api/index/functions?path=C:/Development/GitHub/Giulia&module=Giulia.Tools.Registry"
```

**Response:**

```json
{
  "functions": [
    {"name": "register", "arity": 1, "module": "Giulia.Tools.Registry", "type": "def", "line": 42},
    {"name": "list_tools", "arity": 0, "module": "Giulia.Tools.Registry", "type": "def", "line": 55}
  ],
  "count": 2,
  "module": "Giulia.Tools.Registry"
}
```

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
curl "http://localhost:4000/api/index/module_details?path=C:/Development/GitHub/Giulia&module=Giulia.Tools.Registry"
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
curl "http://localhost:4000/api/index/summary?path=C:/Development/GitHub/Giulia"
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

Trigger a full re-index of a project. Scans all `.ex` files, builds AST entries, property graph, and embeddings.

**Parameters (JSON body):**

| Field  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl -X POST http://localhost:4000/api/index/scan \
  -H "Content-Type: application/json" \
  -d '{"path": "C:/Development/GitHub/Giulia"}'
```

**Response:**

```json
{
  "status": "scanning",
  "path": "/projects/Giulia"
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
  -d '{"path": "C:/Development/GitHub/Giulia"}'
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
  -d '{"path": "C:/Development/GitHub/Giulia"}'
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
  -d '{"path": "C:/Development/GitHub/Giulia", "include": "arcade"}'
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

Ingest output from external Elixir tools (Credo, Dialyzer, …) and attach findings to graph vertices. Replaces all prior findings for the `(tool, project)` pair atomically — re-running an ingest is idempotent. Findings persist across source rescans (decoupled lifecycle: tool ingest cadence is typically per-PR, source scan cadence is per-edit).

**Parameters (JSON body):**

| Field          | Required | Description                                                                                              |
|----------------|----------|----------------------------------------------------------------------------------------------------------|
| `tool`         | Yes      | Tool name as registered in `priv/config/enrichment_sources.json` (e.g., `"credo"`, `"dialyzer"`)         |
| `project`      | Yes      | Host-side project path                                                                                   |
| `payload_path` | Yes      | Absolute or project-relative path to the tool's JSON output. Must fall under one of `enrichment_payload_roots` from `scan_defaults.json` (rejects with HTTP 422 otherwise — prevents arbitrary file read) |

**Example:**

```bash
mix credo --format json > /tmp/credo.json
curl -X POST http://localhost:4000/api/index/enrichment \
  -H "Content-Type: application/json" \
  -d '{"tool": "credo", "project": "C:/Development/GitHub/Giulia", "payload_path": "/tmp/credo.json"}'
```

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

---

### GET /api/index/complexity

Rank functions by cognitive complexity (Sonar-style, nesting-aware scoring).

**Parameters (query string):**

| Param    | Required | Description                              |
|----------|----------|------------------------------------------|
| `path`   | Yes      | Host-side project path                   |
| `module` | No       | Filter by module name                    |
| `min`    | No       | Minimum complexity threshold (default: 0) |
| `limit`  | No       | Max results to return (default: 50)      |

**Example:**

```bash
curl "http://localhost:4000/api/index/complexity?path=C:/Development/GitHub/Giulia&min=5&limit=10"
```

**Response:**

```json
{
  "functions": [
    {"name": "build", "arity": 2, "module": "Giulia.Knowledge.Store", "complexity": 24, "line": 150},
    {"name": "run", "arity": 3, "module": "Giulia.Intelligence.Preflight", "complexity": 18, "line": 42}
  ],
  "count": 10,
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
curl "http://localhost:4000/api/knowledge/stats?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "vertices": 1243,
  "edges": 1544,
  "components": 3,
  "hubs": [
    {"module": "Giulia.Knowledge.Store", "degree": 28},
    {"module": "Giulia.Daemon.Helpers", "degree": 15}
  ]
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
curl "http://localhost:4000/api/knowledge/dependents?path=C:/Development/GitHub/Giulia&module=Giulia.Daemon.Helpers"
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
curl "http://localhost:4000/api/knowledge/dependencies?path=C:/Development/GitHub/Giulia&module=Giulia.Daemon.Routers.Index"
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

**Parameters (query string):**

| Param    | Required | Description            |
|----------|----------|------------------------|
| `path`   | Yes      | Host-side project path |
| `module` | Yes      | Target module name     |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/centrality?path=C:/Development/GitHub/Giulia&module=Giulia.Knowledge.Store"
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
curl "http://localhost:4000/api/knowledge/impact?path=C:/Development/GitHub/Giulia&module=Giulia.Tools.Registry&depth=2"
```

**Response:**

```json
{
  "module": "Giulia.Tools.Registry",
  "upstream": [
    {"module": "Giulia.Context.Builder", "depth": 1}
  ],
  "downstream": [
    {"module": "Giulia.Inference.Orchestrator", "depth": 1},
    {"module": "Giulia.Inference.Pool", "depth": 2}
  ],
  "function_edges": [
    {"function": "register/1", "calls": ["Giulia.Tools.ReadFile"]}
  ]
}
```

---

### GET /api/knowledge/integrity

Behaviour-implementer integrity check. Detects missing or extra callbacks.

`behaviours_checked` counts the project modules that declare `@callback`; `implementers_checked` counts the implementer–behaviour pairs examined. A `consistent` status with both at 0 means nothing was checked.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/integrity?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "status": "fractured",
  "fractures": [
    {
      "behaviour": "Giulia.Provider",
      "fractures": [
        {"implementor": "Giulia.Provider.Ollama", "missing": ["stream/3"], "extra": []}
      ]
    }
  ],
  "behaviours_checked": 3,
  "implementers_checked": 9
}
```

---

### GET /api/knowledge/dead_code

Detect functions that are defined but never called anywhere in the project.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/dead_code?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "dead_functions": [
    {"module": "Giulia.Tools.Think", "function": "unused_helper", "arity": 1, "line": 45}
  ],
  "count": 12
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
curl "http://localhost:4000/api/knowledge/cycles?path=C:/Development/GitHub/Giulia"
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

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/god_modules?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "god_modules": [
    {"module": "Giulia.Knowledge.Store", "function_count": 45, "complexity": 320, "degree": 28}
  ],
  "count": 1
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
curl "http://localhost:4000/api/knowledge/orphan_specs?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "orphan_specs": [
    {"module": "Giulia.Provider.Ollama", "spec": "stream/3"}
  ],
  "count": 1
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
curl "http://localhost:4000/api/knowledge/fan_in_out?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "modules": [
    {"module": "Giulia.Daemon.Helpers", "fan_in": 9, "fan_out": 2, "ratio": 4.5}
  ],
  "count": 138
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
curl "http://localhost:4000/api/knowledge/coupling?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "pairs": [
    {"from": "Giulia.Daemon.Endpoint", "to": "Giulia.Daemon.Helpers", "strength": 12}
  ],
  "count": 45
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
curl "http://localhost:4000/api/knowledge/api_surface?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "modules": [
    {"module": "Giulia.Knowledge.Store", "public": 23, "private": 12, "ratio": 0.66}
  ],
  "count": 138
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
curl "http://localhost:4000/api/knowledge/change_risk?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "modules": [
    {"module": "Giulia.Knowledge.Store", "risk_score": 87, "factors": {"centrality": 28, "complexity": 320}}
  ],
  "count": 138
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
curl "http://localhost:4000/api/knowledge/path?path=C:/Development/GitHub/Giulia&from=Giulia.Client&to=Giulia.Tools.Registry"
```

**Response:**

```json
{
  "from": "Giulia.Client",
  "to": "Giulia.Tools.Registry",
  "path": ["Giulia.Client", "Giulia.Daemon.Endpoint", "Giulia.Tools.Registry"],
  "hops": 2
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
curl "http://localhost:4000/api/knowledge/logic_flow?path=C:/Development/GitHub/Giulia&from=Giulia.Client.main/1&to=Giulia.Tools.Registry.list_tools/0"
```

**Response:**

```json
{
  "from": "Giulia.Client.main/1",
  "to": "Giulia.Tools.Registry.list_tools/0",
  "steps": [
    "Giulia.Client.main/1",
    "Giulia.Client.send_request/2",
    "Giulia.Tools.Registry.list_tools/0"
  ],
  "hop_count": 2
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
curl "http://localhost:4000/api/knowledge/style_oracle?path=C:/Development/GitHub/Giulia&q=error%20handling&top_k=5"
```

**Response:**

```json
{
  "exemplars": [
    {
      "module": "Giulia.Core.PathSandbox",
      "function": "validate/2",
      "score": 0.92,
      "has_spec": true,
      "has_doc": true
    }
  ],
  "count": 3
}
```

---

### POST /api/knowledge/pre_impact_check

Analyze rename/remove risk with callers, risk score, and phased migration plan.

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
  -d '{"path": "C:/Development/GitHub/Giulia", "module": "Giulia.Tools.Registry", "action": "rename_function", "target": "register/1", "new_name": "register_tool"}'
```

**Response:**

```json
{
  "action": "rename_function",
  "target": "register/1",
  "risk_score": "medium",
  "affected_callers": [
    {"module": "Giulia.Tools.ReadFile", "function": "init/0", "line": 12}
  ],
  "migration_plan": [
    "Step 1: Add register_tool/1 as alias",
    "Step 2: Update 3 callers",
    "Step 3: Remove register/1"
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

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/heatmap?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "modules": [
    {"module": "Giulia.Knowledge.Store", "score": 82, "zone": "red", "factors": {"complexity": 0.9, "centrality": 0.8}},
    {"module": "Giulia.Tools.ReadFile", "score": 15, "zone": "green", "factors": {"complexity": 0.1, "centrality": 0.1}}
  ],
  "count": 138,
  "zones": {"red": 5, "yellow": 18, "green": 115}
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
curl "http://localhost:4000/api/knowledge/supervision?path=/Users/you/Development/GitHub/giulia"
```

**Response:**

```json
{
  "roots": [
    {
      "key": "Giulia.Supervisor",
      "children": [
        {"key": "Giulia.Context.Store", "order": 0, "restart": "unknown", "conditional": false, "children": []},
        {"key": "Giulia.Inference.Trace", "order": 1, "restart": "unknown", "conditional": true, "children": []}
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
- `children_unresolved: true` on a supervisor — its child list could not be statically bounded (built by a function call, `Enum.*`, or config). Children are omitted deliberately; this is an explicit gap, not a claim of childlessness.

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
curl "http://localhost:4000/api/knowledge/otp_risks?path=/Users/you/Development/GitHub/giulia&check=blocking_init"
```

**Response:**

```json
{
  "total_findings": 9,
  "by_severity": {"error": 0, "warning": 9, "info": 0},
  "by_check": {
    "missing_catch_all_handle_info": [
      {
        "rule": "missing_catch_all_handle_info",
        "severity": "warning",
        "module": "Giulia.EtsKeeper",
        "file": "lib/giulia/ets_keeper.ex",
        "line": 103,
        "message": "…defines 1 handle_info/2 clause(s) but no catch-all…"
      }
    ]
  },
  "checks_run": ["blocking_init", "missing_catch_all_handle_info", "…"]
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
included) or `Mod` is imported in its scope; each site's `form` is
`remote`, `local` or `imported`. Code inside `quote` is not counted.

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
before use) or `absent` (the call has fewer arguments). `unresolved > 0`
means the list of values is not complete; `notes` says so. An empty result
is never a bare zero: `notes` names the forms that are not seen (`apply/3`
and other dynamic calls, function references such as `&fun/n`, calls
generated by macros, imports injected by `use`). Files that cannot be
parsed are listed in `files_skipped`. An invalid `mfa` or `arg` is a 400.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/call_sites?path=/Users/you/Development/GitHub/app&mfa=:ranch.*"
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
  "notes": ["5 sites have an argument that could not be resolved: the list of values is not complete."],
  "schema_version": 9
}
```

---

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
OTP versions, which may differ from the analysed project's.

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/undefined_calls?path=/Users/you/Development/GitHub/giulia"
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
curl "http://localhost:4000/api/knowledge/unprotected_hubs?path=C:/Development/GitHub/Giulia&hub_threshold=5"
```

**Response:**

```json
{
  "modules": [
    {"module": "Giulia.Daemon.Helpers", "in_degree": 9, "spec_coverage": 0.2, "severity": "red"}
  ],
  "count": 3,
  "severity_counts": {"red": 1, "yellow": 2}
}
```

---

### GET /api/knowledge/struct_lifecycle

Trace struct data flow across modules: creation points, usage, and transformations.

**Parameters (query string):**

| Param    | Required | Description                         |
|----------|----------|-------------------------------------|
| `path`   | Yes      | Host-side project path              |
| `struct` | No       | Filter to a specific struct name    |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/struct_lifecycle?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "structs": [
    {
      "name": "Giulia.Core.PathSandbox",
      "created_in": ["Giulia.Core.PathSandbox"],
      "used_in": ["Giulia.Tools.ReadFile", "Giulia.Tools.WriteFile"],
      "transformed_in": []
    }
  ],
  "count": 14
}
```

---

### GET /api/knowledge/duplicates

Find semantically similar functions using embedding cosine similarity. Requires active `EmbeddingServing`.

**Parameters (query string):**

| Param       | Required | Description                                     |
|-------------|----------|-------------------------------------------------|
| `path`      | Yes      | Host-side project path                          |
| `threshold` | No       | Similarity threshold 0.0-1.0 (default: 0.85)   |
| `max`       | No       | Maximum clusters to return (default: 20)        |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/duplicates?path=C:/Development/GitHub/Giulia&threshold=0.9"
```

**Response:**

```json
{
  "clusters": [
    {
      "similarity": 0.95,
      "functions": [
        {"module": "Giulia.Daemon.Routers.Knowledge", "function": "parse_int_param/2"},
        {"module": "Giulia.Daemon.Routers.Runtime", "function": "parse_int_param/2"}
      ]
    }
  ],
  "count": 3
}
```

---

### GET /api/knowledge/audit

Unified audit combining all four Principal Consultant analyses: unprotected hubs, struct lifecycle, semantic duplicates, and behaviour integrity.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/audit?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "audit_version": "build_90",
  "unprotected_hubs": {"modules": [...], "count": 3},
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
| `suppress` | No       | Suppress specific rules for specific modules. Format: `rule:Mod1,Mod2;rule2:Mod3,Mod4`. Semicolons separate rules, colons separate rule from modules, commas separate modules. Example: `suppress=process_dictionary:MyApp.Auth.Context,MyApp.Auth.Token` |

**Example:**

```bash
# All violations
curl "http://localhost:4000/api/knowledge/conventions?path=C:/Development/GitHub/Giulia"

# Filter to one module
curl "http://localhost:4000/api/knowledge/conventions?path=C:/Development/GitHub/Giulia&module=Giulia.Daemon.Helpers"

# Suppress process_dictionary for auth modules (intentional usage)
curl "http://localhost:4000/api/knowledge/conventions?path=D:/Development/GitHub/AlexClaw&suppress=process_dictionary:AlexClaw.Executor,AlexClaw.SafeExecutor,AlexClaw.SkillAPI,AlexClaw.AuthContext,AlexClaw.CapabilityToken"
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
curl "http://localhost:4000/api/knowledge/verify_l2?path=D:/Development/GitHub/Giulia&check=all"
```

**Response (healthy):**

```json
{
  "project": "/projects/Giulia",
  "overall": "pass",
  "checks": {
    "graph": {"overall": "pass", "vertex_parity": {"status": "match"}, "edge_parity": {"status": "match"}, "sample_identity": {"overall": "pass"}},
    "ast":   {"overall": "pass", "file_set_parity": {"status": "match", "l1_count": 180, "l2_count": 180}, "sample_identity": {"ok": 10, "sampled": 10}},
    "metrics": {"overall": "pass", "l1_keys": 9, "l2_keys": 9, "mismatched_keys": []}
  }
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
curl "http://localhost:4000/api/knowledge/verify_l3?path=D:/Development/GitHub/Giulia&sample_per_bucket=10"
```

**Response (healthy):**

```json
{
  "project": "/projects/Giulia",
  "overall": "pass",
  "l1_calls_total": 1863,
  "l3_calls_total": 1863,
  "count_parity": {"status": "match", "l1": 1863, "l3": 1863, "delta": 0},
  "report": {
    "direct":          {"total_in_bucket": 1100, "sampled": 10, "ok": 10, "missing": 0, "errors": 0},
    "alias_resolved":  {"total_in_bucket": 320,  "sampled": 10, "ok": 10, "missing": 0, "errors": 0},
    "local":           {"total_in_bucket": 280,  "sampled": 10, "ok": 10, "missing": 0, "errors": 0},
    "mfa_ref":         {"total_in_bucket": 38,   "sampled": 10, "ok": 10, "missing": 0, "errors": 0},
    "capture_ref":     {"total_in_bucket": 64,   "sampled": 10, "ok": 10, "missing": 0, "errors": 0},
    "use_import_ref":  {"total_in_bucket": 12,   "sampled": 10, "ok": 10, "missing": 0, "errors": 0},
    "predicate_bang":  {"total_in_bucket": 49,   "sampled": 10, "ok": 10, "missing": 0, "errors": 0}
  }
}
```

`count_parity.l3` is scoped to the most-recent build_id for the project (not cumulative across history), so `match` is achievable on a healthy system regardless of how many prior scans have run. ArcadeDB retention is controlled by `priv/config/scan_defaults.json :arcade_history_builds` and pruned periodically by `Giulia.Storage.Arcade.Consolidator`.

---

### GET /api/knowledge/topology

Full module dependency graph in Cytoscape.js-ready format. Returns nodes with heatmap scores, centrality (fan-in/fan-out), complexity breakdown, and edges with dependency labels. Designed for direct consumption by the Graph Explorer visualization.

**Parameters (query string):**

| Param  | Required | Description       |
|--------|----------|-------------------|
| `path` | Yes      | Host project path |

**Example:**

```bash
curl "http://localhost:4000/api/knowledge/topology?path=D:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "nodes": [
    {
      "id": "Giulia.Knowledge.Store",
      "fan_in": 12,
      "fan_out": 5,
      "score": 85,
      "zone": "red",
      "complexity": 42,
      "breakdown": {"specs": 15, "functions": 20, "dependencies": 5, "complexity": 10, "test_status": 5}
    }
  ],
  "edges": [
    {"source": "Giulia.Daemon.Routers.Knowledge", "target": "Giulia.Knowledge.Store", "label": "alias"}
  ],
  "meta": {"node_count": 143, "edge_count": 617}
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
curl "http://localhost:4000/api/intelligence/briefing?path=C:/Development/GitHub/Giulia&prompt=add%20a%20new%20tool"
```

**Response:**

```json
{
  "status": "ok",
  "briefing": {
    "relevant_modules": ["Giulia.Tools.Registry", "Giulia.Tools.ReadFile"],
    "context": "..."
  }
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
  -d '{"prompt": "Add caching to the knowledge store", "path": "C:/Development/GitHub/Giulia", "top_k": 3}'
```

**Response:**

```json
{
  "modules": [
    {
      "module": "Giulia.Knowledge.Store",
      "contracts": {
        "public_api": ["stats/1", "dependents/2"],
        "specs": ["stats/1 :: map()"],
        "behaviours": [],
        "callbacks": [],
        "struct": null,
        "dependents": ["Giulia.Daemon.Routers.Knowledge"]
      }
    }
  ],
  "suggested_tools": [
    {"endpoint": "GET /api/knowledge/stats", "intent": "Get Property Graph statistics", "score": 0.87}
  ],
  "module_count": 3
}
```

---

### GET /api/brief/architect

Single-call session briefing. Returns project topology, health heatmap, constitution summary, and runtime info. Recommended as the first call in any session.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/brief/architect?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "project": "Giulia",
  "shape": {
    "modules": 138,
    "functions": 1418,
    "edges": 1544,
    "components": 3
  },
  "heatmap_summary": {
    "red": 5,
    "yellow": 18,
    "green": 115
  },
  "top_hubs": [
    {"module": "Giulia.Knowledge.Store", "degree": 28}
  ],
  "constitution": {
    "taboos": ["Never use umbrella projects"],
    "preferred_patterns": ["Use context modules for business logic"]
  },
  "runtime": {
    "node": "worker@giulia-worker.local",
    "memory_mb": 256,
    "process_count": 312
  }
}
```

---

### POST /api/plan/validate

Validate a proposed plan against the Property Graph. Checks for dependency violations, blast radius, and risk.

**Parameters (JSON body):**

| Field  | Required | Description                                           |
|--------|----------|-------------------------------------------------------|
| `path` | Yes      | Host-side project path                                |
| `plan` | Yes      | Plan description (string or structured list of steps) |

**Example:**

```bash
curl -X POST http://localhost:4000/api/plan/validate \
  -H "Content-Type: application/json" \
  -d '{"path": "C:/Development/GitHub/Giulia", "plan": "Rename Giulia.Daemon.Helpers to Giulia.Daemon.Utils"}'
```

**Response:**

```json
{
  "valid": false,
  "risk": "high",
  "issues": [
    "Giulia.Daemon.Helpers has 9 dependents — renaming will break all sub-routers"
  ],
  "blast_radius": 9,
  "suggestion": "Consider adding an alias instead of a full rename"
}
```

---

### GET /api/intelligence/enrichments

Drill-down query for external-tool enrichment findings (Credo, Dialyzer, …) attached to a specific function MFA or module. Uncapped — returns the full set of findings for the requested target. Used by agents that need full context for a specific decision; the consumer surfaces (`/api/knowledge/dead_code`, `POST /api/knowledge/pre_impact_check`) inline a capped subset.

**Parameters (query string):**

| Param    | Required          | Description                                                                                  |
|----------|-------------------|----------------------------------------------------------------------------------------------|
| `path`   | Yes               | Host project path                                                                            |
| `mfa`    | One of mfa/module | Function MFA in `Module.function/arity` form (e.g., `Giulia.Knowledge.Store.audit/1`)        |
| `module` | One of mfa/module | Module-level findings (e.g., `Giulia.Knowledge.Store`)                                       |

Exactly one of `mfa` or `module` must be provided. Providing neither returns HTTP 400.

**Example (MFA-level):**

```bash
curl "http://localhost:4000/api/intelligence/enrichments?path=C:/Development/GitHub/Giulia&mfa=Giulia.Knowledge.Store.audit/1"
```

**Response:**

```json
{
  "target": "Giulia.Knowledge.Store.audit/1",
  "findings": {
    "credo": [
      {
        "check": "Credo.Check.Refactor.CyclomaticComplexity",
        "severity": "warning",
        "message": "...",
        "line": 245,
        "tool_version": "1.7.5",
        "run_at": "2026-04-29T05:30:00Z",
        "source_digest_at_run": "abc123…"
      }
    ],
    "dialyzer": []
  }
}
```

`findings` is a map keyed by tool name. An empty list (`"credo": []`) means the tool was ingested for the project but has no findings on this target. An entirely missing tool key means that tool was never ingested for the project (different signal).

---

### GET /api/intelligence/report_rules

Get canonical report generation rules (section order, scoring formulas, formatting, and Elixir idiom rules).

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

BEAM health snapshot: memory breakdown, process count, scheduler utilization, ETS table count.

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
  "memory": {
    "total_mb": 256,
    "processes_mb": 45,
    "ets_mb": 38,
    "binary_mb": 12,
    "atom_mb": 1
  },
  "processes": 312,
  "schedulers": 8,
  "scheduler_utilization": 0.15,
  "ets_tables": 42,
  "run_queue": 0,
  "uptime_seconds": 3600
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
  "processes": [
    {"pid": "#PID<0.500.0>", "registered_name": "Giulia.Knowledge.Store", "memory": 8388608},
    {"pid": "#PID<0.501.0>", "registered_name": "Giulia.Context.Store", "memory": 4194304}
  ],
  "count": 10,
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
curl "http://localhost:4000/api/runtime/hot_spots?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "hot_spots": [
    {
      "module": "Giulia.Knowledge.Store",
      "reductions": 15000000,
      "in_degree": 28,
      "complexity": 320,
      "zone": "red"
    }
  ],
  "count": 10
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
  "duration_ms": 3000,
  "calls": [
    {"function": "stats/1", "count": 5},
    {"function": "dependents/2", "count": 2}
  ],
  "total_calls": 7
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
  "snapshots": [
    {"timestamp": "2026-03-16T10:05:00Z", "memory_mb": 256, "processes": 312, "run_queue": 0}
  ],
  "count": 5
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
    {"type": "high_memory", "threshold_mb": 512, "current_mb": 580, "duration_seconds": 120}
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
  "phase": "idle",
  "profiles_count": 5,
  "burst_state": "waiting",
  "last_burst_at": "2026-03-16T10:00:00Z"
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
  "id": "2026-03-16T10:00:00Z",
  "duration_ms": 15000,
  "hot_modules": [
    {"module": "Giulia.Knowledge.Store", "peak_reductions": 15000000}
  ],
  "bottleneck_analysis": [
    {"module": "Giulia.AST.Processor", "reason": "high_cpu_sustained"}
  ],
  "peak_metrics": {"memory_mb": 300, "run_queue": 4}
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
  "session_id": "abc123",
  "snapshots_processed": 30,
  "duration_ms": 15000,
  "hot_modules": [...],
  "correlation": [...]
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
      "status": "finalized",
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
  "session_id": "abc123",
  "node": "myapp@host",
  "status": "finalized",
  "duration_ms": 900000,
  "fused_profile": {
    "hot_modules": [...],
    "bottleneck_analysis": [...],
    "peak_metrics": {...}
  }
}
```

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
curl "http://localhost:4000/api/search?pattern=defmodule.*Router&path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "status": "ok",
  "results": [
    {"file": "lib/giulia/daemon/routers/index.ex", "line": 1, "content": "defmodule Giulia.Daemon.Routers.Index do"}
  ]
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
curl "http://localhost:4000/api/search/semantic?concept=file%20reading&path=C:/Development/GitHub/Giulia&top_k=3"
```

**Response:**

```json
{
  "concept": "file reading",
  "modules": [
    {"module": "Giulia.Tools.ReadFile", "score": 0.94, "moduledoc": "Sandboxed file reading"}
  ],
  "functions": [
    {"module": "Giulia.Tools.ReadFile", "function": "execute", "arity": 2, "score": 0.91, "file": "lib/giulia/tools/read_file.ex", "line": 25}
  ],
  "count": 3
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
curl "http://localhost:4000/api/search/semantic/status?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "available": true,
  "module_embeddings": 138,
  "function_embeddings": 626,
  "serving_loaded": true
}
```

---

## Transaction

Transactional exoskeleton endpoints for safe write operations. Managed by `Giulia.Daemon.Routers.Transaction`.

### POST /api/transaction/enable

Toggle transaction mode for a project. When enabled, file writes are staged for approval before committing.

**Parameters (JSON body):**

| Field  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl -X POST http://localhost:4000/api/transaction/enable \
  -H "Content-Type: application/json" \
  -d '{"path": "C:/Development/GitHub/Giulia"}'
```

**Response:**

```json
{
  "status": "enabled",
  "transaction_mode": true
}
```

---

### GET /api/transaction/staged

View transaction preference and staged files. Staged files exist only during active inference sessions.

**Parameters (query string):**

| Param  | Required | Description            |
|--------|----------|------------------------|
| `path` | No       | Host-side project path |

**Example:**

```bash
curl "http://localhost:4000/api/transaction/staged?path=C:/Development/GitHub/Giulia"
```

**Response:**

```json
{
  "transaction_mode": true,
  "staged_files": [],
  "count": 0,
  "note": "Staged files exist only during active inference sessions"
}
```

---

### POST /api/transaction/rollback

Reset transaction mode (disable). Reverts to direct write behavior.

**Parameters (JSON body):**

| Field  | Required | Description            |
|--------|----------|------------------------|
| `path` | Yes      | Host-side project path |

**Example:**

```bash
curl -X POST http://localhost:4000/api/transaction/rollback \
  -H "Content-Type: application/json" \
  -d '{"path": "C:/Development/GitHub/Giulia"}'
```

**Response:**

```json
{
  "status": "reset",
  "transaction_mode": false
}
```

---

## Approval

Consent gate for tool execution during inference. Managed by `Giulia.Daemon.Routers.Approval`.

### POST /api/approval/:approval_id

Respond to an approval request (approve or deny).

**Parameters:**

| Location | Param         | Required | Description                      |
|----------|---------------|----------|----------------------------------|
| Path     | `approval_id` | Yes      | Approval request identifier      |
| Body     | `approved`    | Yes      | Boolean: `true` to approve, `false` to deny |

**Example:**

```bash
curl -X POST http://localhost:4000/api/approval/abc123 \
  -H "Content-Type: application/json" \
  -d '{"approved": true}'
```

**Response:**

```json
{
  "status": "ok",
  "approval_id": "abc123",
  "approved": true
}
```

---

### GET /api/approval/:approval_id

Get details of a pending approval request.

**Parameters (path):**

| Param         | Required | Description                 |
|---------------|----------|-----------------------------|
| `approval_id` | Yes      | Approval request identifier |

**Example:**

```bash
curl http://localhost:4000/api/approval/abc123
```

**Response:**

```json
{
  "approval_id": "abc123",
  "tool": "write_file",
  "args": {"path": "lib/giulia/new_module.ex", "content": "..."},
  "created_at": "2026-03-16T10:00:00Z"
}
```

---

## Monitor

Logic Monitor dashboard and telemetry streaming. Managed by `Giulia.Daemon.Routers.Monitor`.

### GET /api/monitor

Serve the Logic Monitor HTML dashboard. Opens in a browser for real-time inference telemetry visualization.

**Parameters:** None.

**Example:**

```bash
curl http://localhost:4000/api/monitor
# Or open in browser: http://localhost:4000/api/monitor
```

**Response:** HTML page (not JSON).

---

### GET /api/monitor/graph

Serve the Graph Explorer HTML page. Interactive dependency graph visualization powered by Cytoscape.js. Fetches data from `/api/knowledge/topology` and provides four view modes: Dependency, Heatmap, Blast Radius, and Hub Map.

**Parameters:** None.

**Example:**

```bash
# Open in browser
http://localhost:4000/api/monitor/graph
```

**Response:** HTML page (not JSON).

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
  "session_id": "obs_abc123",
  "node": "myapp@192.168.1.50",
  "interval_ms": 5000,
  "trace_modules": []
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
  "snapshots_pushed": 30,
  "duration_ms": 150000,
  "finalize_result": {"status": "finalized", "session_id": "obs_abc123"}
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
  "session_id": "obs_abc123",
  "elapsed_ms": 45000,
  "snapshots_pushed": 9
}
```

---

## Discovery

Self-describing API discovery. Aggregates `__skills__/0` from all 9 domain sub-routers at runtime. Managed by `Giulia.Daemon.Routers.Discovery`.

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
    {"category": "approval", "count": 2},
    {"category": "discovery", "count": 3},
    {"category": "index", "count": 9},
    {"category": "intelligence", "count": 5},
    {"category": "knowledge", "count": 23},
    {"category": "monitor", "count": 6},
    {"category": "runtime", "count": 16},
    {"category": "search", "count": 3},
    {"category": "transaction", "count": 3}
  ],
  "total": 9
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
  "skills": [
    {
      "intent": "Detect dead code (functions defined but never called)",
      "endpoint": "GET /api/knowledge/dead_code",
      "params": {"path": "required"},
      "returns": "JSON list of unused functions",
      "category": "knowledge"
    }
  ],
  "count": 1,
  "query": "dead code"
}
```

### GET /api/discovery/report_rules

Get the REPORT_RULES.md location and content. Used by clients (e.g., Claude Code) to retrieve the canonical report generation rules without hardcoding paths.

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

The comparison walks the project's scan roots, so it is cached per
project for 15 seconds and dropped when a scan of the project completes.

- **REST:** a response for an indexed project (`path` in the query string
  or JSON body) carries the header `x-giulia-index-stale: <stale>` when
  `stale > 0`. The response body is unchanged.
- **MCP:** a tool result for an indexed project (`path` argument) carries
  the full report in `_meta` under `giulia/index_freshness` when
  `stale > 0`. The result content is unchanged.
- `GET /api/index/status` includes the report as `freshness`.

`POST /api/index/scan` brings the index up to date; a non-forced scan
re-indexes only the files that changed.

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
| 422  | Unprocessable entity (valid request but processing failed) |
| 500  | Internal server error                                      |
| 503  | Service unavailable (EmbeddingServing not loaded)          |

---

## MCP

Giulia exposes a native Model Context Protocol (MCP) server at `/mcp`. MCP allows AI assistants (Claude Code, Cursor, etc.) to discover and invoke Giulia's analysis tools as structured tool calls, without constructing HTTP requests manually.

### Setup

**1. Set the MCP key** in `docker-compose.yml` (or your environment):

```yaml
GIULIA_MCP_KEY: "your-secret-key-here"
```

The MCP server only starts if `GIULIA_MCP_KEY` is set. Without it, `/mcp` returns 401.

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

The 82 `@skill`-annotated sub-router endpoints are exposed as MCP tools, minus 3 HTML/SSE endpoints (see [Excluded Endpoints](#excluded-endpoints) below) — 79 tools in total. The mapping is generated at boot by `Giulia.MCP.ToolSchema` from the same `@skill` annotations that power the Discovery API.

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

When an LLM (Claude Code, etc.) connects via MCP, it sees each tool with its description and parameter schema. The LLM calls tools by name with a flat argument map:

```json
{
  "name": "knowledge_stats",
  "arguments": {
    "path": "D:/Development/GitHub/MyProject"
  }
}
```

**Required vs optional parameters:** The tool schema declares which parameters are required. The `path` parameter is required for most tools (exceptions: `discovery_categories`, `runtime_pulse`, `runtime_monitor_status`). Optional parameters can be omitted.

**The `path` parameter** must be the **host-side project path** (e.g., `D:/Development/GitHub/MyProject`), not the container path. The MCP server uses `PathMapper` for translation, just like the REST API.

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

HTML pages (`/api/monitor`, `/api/monitor/graph`) and SSE streams (`/api/monitor/stream`) are excluded from MCP — they are not compatible with the tool call/response model.

The gap between the 92 REST endpoints and the 79 MCP tools is the 10 core endpoints (defined directly in the Endpoint module, not `@skill`-annotated sub-router routes) plus these 3 HTML/SSE endpoints. The static `/favicon.ico` route is not an API endpoint and is excluded from the REST count.

---

## Quick Reference

| Category     | Count | Prefix               |
|--------------|-------|-----------------------|
| Core         | 10    | `/health`, `/api/*`   |
| Index        | 10    | `/api/index/*`        |
| Knowledge    | 31    | `/api/knowledge/*`    |
| Intelligence | 6     | `/api/intelligence/*`, `/api/briefing/*`, `/api/brief/*`, `/api/plan/*` |
| Runtime      | 16    | `/api/runtime/*`      |
| Search       | 3     | `/api/search/*`       |
| Transaction  | 3     | `/api/transaction/*`  |
| Approval     | 2     | `/api/approval/*`     |
| Monitor      | 7     | `/api/monitor/*`      |
| Discovery    | 4     | `/api/discovery/*`    |
| MCP          | 79    | `/mcp` (tools) + `giulia://` (resources) |
| **Total**    | **92 REST + 79 MCP tools** |                |

Note: The 92 REST total includes 10 core endpoints defined in the Endpoint module. The 9 sub-routers contribute 82 self-describing skills via the `@skill` decorator pattern, queryable at runtime through the Discovery API. The 79 MCP tools are auto-generated from these same skills (minus 3 HTML/SSE endpoints; core endpoints are not exposed via MCP).
