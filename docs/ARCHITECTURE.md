# Giulia Architecture

> **Document version**: Build 320 · v0.5.0 · 2027-01-01
>
> This document describes the architecture as of the build above. If the build
> counter in `mix.exs` is higher, sections may be out of date — re-audit against
> the codebase.

## 1. Overview

Giulia is a persistent, local-first code intelligence daemon built in Elixir/OTP.
It runs as a persistent background daemon inside Docker, exposing an HTTP REST API
on port 4000. Any client -- an MCP client, an editor plugin, a script with
`curl` -- talks to the daemon over plain HTTP/JSON or MCP. The daemon never restarts between terminal
sessions; it keeps AST caches, property graphs, and embedding vectors warm in
memory across invocations.

```
 +-----------+   +-----------+   +----------------+
 | MCP       |   | Scripts   |   | Editor Plugin  |
 | client    |   | (curl)    |   | (future)       |
 +-----+-----+   +-----+-----+   +-------+--------+
       |               |                 |
       +-------+-------+-----------------+
               |
          HTTP / JSON  or  MCP
               |
               v
 +-----------------------------+
 |   giulia-worker  :4000      |
 |   (Bandit + Plug.Router)    |
 |   92 API endpoints          |
 |   MCP server (/mcp)         |
 +-----------------------------+
```

The daemon holds per-project state in ETS tables, a libgraph-based property graph,
CubDB persistence for warm restarts, and an optional ArcadeDB connection for
the graph history across builds.


## 2. Two-Node Model

Giulia ships as a single Docker image (`giulia/core:latest`). Two containers are
started from that image, differentiated by the `GIULIA_ROLE` environment variable:

```
+-------------------------------------------------------------------+
|  Docker Network                                                   |
|                                                                   |
|  +-----------------------------+    +---------------------------+ |
|  | giulia-worker               |    | giulia-monitor            | |
|  | GIULIA_ROLE=worker          |    | GIULIA_ROLE=monitor       | |
|  | Port 4000 (HTTP API)        |    | Port 4001 (HTTP API)      | |
|  | Port 4369 (EPMD)            |    | Port 4369 (EPMD)          | |
|  | Ports 19100-19105 (dist)    |    | Ports 19110-19115 (dist)  | |
|  |                             |    |                           | |
|  | - AST indexing              |    | - Distributed Erlang      | |
|  | - Property Graph           |    |   connection to worker    | |
|  | - Semantic search           |    | - Burst detection         | |
|  | - EmbeddingServing          |    | - High-frequency runtime  | |
|  | - 92 API endpoints          |    |   snapshots               | |
|  | - MCP server (77 tools)     |    | - Performance profiling   | |
|  | - CubDB persistence         |    |                           | |
|  | - ArcadeDB L3 snapshots     |    | Skips:                    | |
|  |                             |    |  EmbeddingServing (~90MB) | |
|  |                             |    |  SemanticIndex            | |
|  |                             |    |  ArcadeDB L3              | |
|  +-------------+---------------+    +-------------+-------------+ |
|                |                                  |               |
|                +---- Erlang Distribution ----------+               |
|                      (cookie-authenticated)                       |
+-------------------------------------------------------------------+
                         |
                         | HTTP (host.docker.internal:2480)
                         v
               +-------------------+
               | ArcadeDB          |
               | (standalone)      |
               | Port 2480         |
               +-------------------+
```

**Worker** (`giulia-worker`): The primary daemon. Runs all static analysis (AST
scanning, property graph construction, semantic embeddings) and serves all 86
API endpoints. Memory limit: 4GB.

**Monitor** (`giulia-monitor`): A lightweight observer node. Connects to the worker
via distributed Erlang on startup (AutoConnect GenServer). Its job is runtime
introspection: periodic BEAM health snapshots, burst detection (spikes in
reductions/memory), and performance profiling triggered by bursts. It also
serves the monitor interface (`/ui`, Phoenix LiveView; Section 16), which reads
the worker's index over the same connection. It skips
EmbeddingServing, SemanticIndex and the ArcadeDB L3 children to save approximately
200MB of RAM. Memory limit: 2GB.

The monitor `depends_on` the worker being healthy (curl health check on :4000 with
30s interval). Both containers share the same Erlang cookie (`GIULIA_COOKIE`,
default `giulia_dev`) for authenticated distribution.


## 3. OTP Supervision Tree

`Giulia.Application.start/2` starts the daemon's children under a single
`:one_for_one` supervisor (`Giulia.Supervisor`) in four tiers:

```
Giulia.Supervisor (:one_for_one)
|
|-- TIER 1: Base (always started)
|   |-- Registry (Elixir.Registry, :unique, name: Giulia.Registry)
|   |-- Task.Supervisor (name: Giulia.TaskSupervisor)
|   |-- Phoenix.PubSub (name: Giulia.PubSub; notices across worker and monitor)
|   |-- EtsKeeper (heir of the Context.Store / Knowledge.Store ETS tables)
|   |-- Context.Store (ETS tables for AST data)
|   |-- Persistence.Store (CubDB lifecycle, one instance per project)
|   |-- Persistence.Writer (async write-behind, 100ms debounce)
|   |-- Context.Freshness (cached index-vs-disk comparison, owns its ETS table)
|   |-- Context.Indexer (background AST scanner, Task.async_stream)
|   |-- Knowledge.Store (libgraph in-memory directed graph)
|   |-- Persistence.WarmRestore (boot-time L2→L1 restore, non-blocking)
|   |-- Context.LiveReindex (polls active projects, requests refreshes; owns its ETS table)
|   |-- Storage.Arcade.Indexer (L3 graph sync on {:graph_ready}; not on the monitor)
|   +-- Storage.Arcade.Consolidator (periodic pruning of old builds; not on the monitor)
|
|-- TIER 2: Heavy (skipped when GIULIA_ROLE=monitor)
|   |-- Intelligence.EmbeddingServing (Bumblebee + all-MiniLM-L6-v2)
|   +-- Intelligence.SemanticIndex (cosine similarity search)
|
|-- TIER 3: Tail (always started)
|   |-- Monitor.Store (rolling event buffer + SSE pub/sub)
|   |-- Core.ProjectSupervisor (DynamicSupervisor for per-project contexts)
|   |-- Core.ContextManager (routes requests to correct ProjectContext)
|   |-- Runtime.Collector (periodic BEAM health snapshots)
|   |-- Runtime.IngestStore (Monitor->Worker snapshot pipeline)
|   |-- Runtime.Observer (async observation controller)
|   |-- Runtime.AutoConnect (returns :ignore if GIULIA_CONNECT_NODE unset)
|   +-- Runtime.Monitor (returns :ignore unless GIULIA_ROLE=monitor)
|
|-- Project sources (only if GIULIA_MANAGED_PROJECTS=true, never on the monitor)
|   +-- Projects.Sources (clones, updates and scans listed GitHub repositories)
|
|-- Advisories (never on the monitor, not in MIX_ENV=test)
|   +-- Advisories.Database (refreshes the OSV dump; :ignore without GIULIA_HOME)
|
|-- TIER 4: MCP (only started if GIULIA_MCP_KEY is set and not empty)
|   +-- Giulia.MCP.Server (Anubis StreamableHTTP transport)
|
+-- HTTP endpoint (skipped in MIX_ENV=test), port GIULIA_PORT (default 4000)
    worker, standalone: Bandit, plug: Giulia.Daemon.Endpoint
    monitor: Giulia.MonitorWeb.Endpoint (Phoenix; /ui and the LiveView
             socket, every other path to Giulia.Daemon.Endpoint)
```

After the supervisor starts successfully, `Giulia.Monitor.Telemetry.attach/0` hooks
the `:telemetry` handler that records every HTTP request in `Monitor.Store`
(Section 16).

### Restart strategy

`Giulia.Supervisor` uses `:one_for_one`: a crash in one child restarts only that
child, not its siblings. A failure in `Intelligence.SemanticIndex` does not take
down `Knowledge.Store` or the HTTP endpoint, so the daemon stays available
through partial failures.

The trade-off is that a restarted child loses its in-memory state, and
downstream consumers may briefly hold stale references. Two mechanisms close
that gap, both required by the GIULIA.md "Restart-time state recovery"
invariant:

- **ETS survival via `EtsKeeper`.** ETS tables owned by `Context.Store` and
  `Knowledge.Store` register `Giulia.EtsKeeper` as their `:heir`. When an owner
  crashes, BEAM transfers the table to the keeper instead of deleting it; the
  restarted owner reclaims it via `EtsKeeper.claim/1`. Cache data survives the
  common case — an owner crash — without a rebuild.

- **Lost `{:graph_ready}` messages.** `Knowledge.Store` notifies
  `Storage.Arcade.Indexer` of completed builds with a bare `send/2` to a
  `whereis` lookup, which drops silently if the Indexer is mid-restart.
  `Arcade.Indexer` compensates with a 5-minute reconcile pass that walks every
  active project and re-snapshots any whose current build is missing from
  ArcadeDB.

If `EtsKeeper` itself is restarted, its inherited tables are lost; that case is
covered by `Persistence.WarmRestore`, which rebuilds L1 from the L2 CubDB cache
on boot, verifying each entry against its SHA-256 content hash.


## 4. Storage Architecture

Giulia uses a three-tier storage model. Each tier serves a different latency and
durability requirement.

### L1 -- ETS + libgraph (sub-millisecond, volatile)

The hot path. All API reads hit L1 first.

- **Context.Store**: ETS table keyed by `{:ast, project_path, file_path}`. Stores
  parsed AST data, module metadata, function signatures, specs, callbacks, and
  struct definitions. A full scan rebuilds it; an incremental scan replaces the
  entries of changed files only.

- **Knowledge.Store**: An in-memory `Graph` (libgraph directed graph) holding module
  dependency relationships. Supports queries like dependents, dependencies,
  centrality, impact maps, and shortest path. Rebuilt after every scan from the AST
  data in Context.Store.

- **Metric caches**: Computed lazily and cached in Knowledge.Store's ETS table under
  `{:metrics, project_path}`, tagged with the version of the graph they were
  computed from (`{:metrics_version, project_path}`). Every graph written
  (publish, restore, semantic edge) gets a new version, in the same insert as
  the graph; a cached metric is served only while its version is the current
  one, and a computation that finishes after a newer graph was published is
  not stored. Five cached metrics: `heatmap`, `change_risk`, `god_modules`, `dead_code`,
  `coupling`. Warmed eagerly after graph rebuild via a background Task. Sub-10ms on
  warm reads (was 570-1166ms before caching).

### L2 -- CubDB (warm starts, per-project)

On-disk key-value store for surviving restarts without re-scanning.

- **Location**: `{project}/.giulia/cache/cubdb_<role>/` — one CubDB instance per
  project and per node (`cubdb_worker`, `cubdb_monitor`; `cubdb` for a standalone
  daemon), so the two containers never open the same files. In test mode
  (`MIX_ENV=test`), routed to `/tmp` to avoid corrupting the dev daemon's data.

- **Contents**: AST entries with, per file, the fingerprint of the exact
  version the AST was parsed from: the modification time (taken before the
  read), the SHA-256 of the bytes parsed and the time of the read (the indexer
  stats a file, reads it once, and parses and hashes those same bytes; the
  Writer never reads source files). Also the serialized property graph, metric
  caches and embedding vectors (module + function).

- **Writer**: `Persistence.Writer` batches writes with a 100ms debounce. Multiple
  writes within the window are coalesced into a single CubDB transaction.

- **Loader**: `Persistence.Loader` restores L1 from L2. A file is stale when its
  modification time differs from the recorded one, or, when the recorded time is
  unchanged or missing, when its content hash differs. Valid entries go back into
  L1; stale, new and deleted files are returned for an incremental scan rather
  than a full rebuild.

- **WarmRestore**: `Persistence.WarmRestore` is the startup driver. On boot it
  walks `/projects/*` (and `GIULIA_PROJECTS_PATH` if set) for directories
  containing the role-specific cache layout. For each project whose graph
  restores, it restores the metric caches and the embedding vectors and loads
  the cached ASTs of unchanged
  files into L1, and only then reports the project ready to the Indexer, so no
  AST-backed answer reads an empty index. If files changed, it then requests a
  non-forced scan with the list of changed files (`Indexer.scan/2`,
  `:stale_files`), so the cache is checked once. A project whose scan is already
  running (the monitor's boot scan) is left to that scan. The work runs in
  `handle_info(:run, _)` scheduled from `init/1` via `send/2` so supervisor start
  isn't blocked on I/O. This is what keeps `/api/projects` populated across
  `docker compose restart` without forcing a scan.

- **Merkle tree**: `Persistence.Merkle` builds a SHA-256 Merkle tree over all cached
  entries, used for integrity verification (`POST /api/index/verify`). Leaf hashes
  use deterministic term encoding, so the worker and the monitor compute the same
  root for the same content.

- **Compatibility**: the AST cache is unusable, and a cold scan follows, when its
  schema version differs from the current one or when it was written by a newer
  build (a downgrade). An older build's cache is reused.

- **Code-digest envelope**: graph and metrics are persisted wrapped in a
  `%{digest: <12-char hex>, payload: <data>}` envelope. The digest is
  computed by `Knowledge.CodeDigest` from the BEAM md5 of 33 code-tier
  modules (`Builder`, `Metrics` and every module they compute with, directly
  or not, plus the enrichment tier; a test derives the list from the compiled
  code) and the content md5 of six config files (`scoring.json`,
  `dispatch_patterns.json`, `scan_defaults.json`, `enrichment_sources.json`,
  `dispatch_invariants.json`, `otp_checks.json`). On warm-restore, the loader
  compares the stored digest against the current digest:

  - Match → load cache as-is
  - Mismatch → log `"Code digest changed (X -> Y) — invalidating … cache"` and
    drop the cached graph and metrics. The project stays out of memory until a
    request needs it: the readiness gate (`Daemon.Helpers.ready_state/1`) then
    starts a non-forced scan, which restores the cached ASTs and rebuilds the
    graph. Only projects that are actually requested are rebuilt.

  This automates the "I edited the builder/scoring.json, restart, expect
  fresh metrics" workflow without per-edit ceremony. The AST cache is
  intentionally not governed by the digest — re-extracting 580+ files takes
  seconds-to-tens-of-seconds, so ASTs are re-extracted only when the cache
  schema version changes or on `?force=true` on `/api/index/scan`. Only the cheap downstream path
  (graph rebuild + metric recompute from existing ASTs) is auto-invalidated.

  See [`CONFIGURATION.md`](CONFIGURATION.md) for the full
  invalidation contract and the operator workflow for tuning each config
  surface.

### L3 -- ArcadeDB (history)

External multi-model graph database for the graph history across builds. Not on the hot path.

- **Deployment**: Standalone container on port 2480. Not managed by the Giulia
  docker-compose file, which documents the `docker run` command
  (`arcadedata/arcadedb:26.12.1`). The worker reaches it via `ARCADEDB_URL`,
  which `docker-compose.yml` sets to `http://host.docker.internal:2480`
  (without it: `http://arcadedb:2480` in a container, `http://localhost:2480`
  outside). The L3 history belongs to the node that analyses projects: the
  monitor starts neither the snapshot indexer nor the consolidator and
  sends no snapshot notices, so two nodes
  never write and prune the same project's history.

- **Query languages**: Cypher, SQL, and sqlscript. The Req-based HTTP client
  (`Giulia.Storage.Arcade.Client`) supports all three.

- **Schema**:
  - Vertex types: `Module`, `Function`, `File`
  - Edge types: `DEPENDS_ON`, `CALLS`, `DEFINED_IN`
  - All records carry `project`, `build_id`, and `indexed_at` fields
  - Composite unique indexes on `(project, name)` per vertex type

- **Indexer**: `Giulia.Storage.Arcade.Indexer` hooks into the `{:graph_ready}` event
  and snapshots the entire L1 graph into ArcadeDB after every successful build.
  A `Module` row holds `complexity_score` (the sum over its functions),
  `function_count`, `dep_in` and `dep_out`; a `Function` row holds `complexity`.

- **Consolidator**: `Giulia.Storage.Arcade.Consolidator` runs on a 30-minute
  schedule (or on-demand via `POST /api/index/compact` with `"include": "arcade"`
  in the JSON body).
  It deletes the `CALLS` and `DEPENDS_ON` edges of builds older than the
  retention window (`prune_old_builds/2`), set by `arcade_history_builds` in
  `priv/config/scan_defaults.json` (default `10`, clamped ≥3).

- **What the history holds**: edges are kept per build. `Module` and
  `Function` rows are unique on `(project, name)` and hold the values of the
  latest snapshot only, so there is no history of complexity or coupling
  scores. `build_id` is the daemon's build number, not a version of the
  analysed project. No analysis runs on the history.

- **Purpose**: ETS + libgraph stays L1 for real-time queries. ArcadeDB is for
  the graph edges of past builds. Typical
  warm query latency is ~100ms, acceptable for L2/L3 but not the hot path.

## 5. Configuration Surface

Tunable behaviour lives in JSON, not in module attributes. The contract:

- **Edit + restart, no recompile.** Daemon restart picks up changes in
  seconds; the BEAM and ETS state aren't rebuilt.
- **Local overrides.** The files in `priv/config/` are the shipped
  defaults; a file of the same name in the override folder
  (`GIULIA_CONFIG_DIR`, mounted from `config.local/` by
  `docker-compose.yml`) takes the default's place. Loaders and the code
  digest resolve the file in use through `Config.Files`.
  `Config.Editor` checks an edit (the default's shape, then the loader's
  own checks), saves or removes the override, and applies it on a node
  without a restart: loader reloaded, digest recomputed, and metric caches
  recomputed or a rescan needed, depending on the file
  ([`CONFIGURATION.md`](CONFIGURATION.md#local-overrides)). The monitor
  interface edits them (`/ui/config`): `Config.Form` shows a file as form
  fields and puts submitted values back through `Config.JsonText`, which
  replaces only the text of the changed values, so a hand-formatted file
  keeps its layout.
- **`:persistent_term` cache.** Each loader reads its file once at boot
  and stores the parsed structure in `:persistent_term`. Reads are free
  (no copy, no message-passing).
- **CodeDigest envelope tracking.** Config files are part of the digest
  that decides whether L2 caches survive a restart. Edit a config file,
  the next warm-start invalidates derived metrics so they're recomputed
  against the new values.
- **Exception: `live_reindex.json`.** The live re-indexing settings decide
  when a project is refreshed, never what an analysis returns, so they are
  read once by `Context.LiveReindex` at startup and are not in the digest:
  tuning them does not drop any cache.
- **Universal defaults.** The shipped values must produce correct output
  on every codebase, no per-project opt-in. Tightening a default that's
  wrong somewhere is a release-gating bug, not a "user can override" out.
- **Fail-loud on missing/malformed.** Loaders raise at boot rather than
  silently degrade — a typo in JSON should crash the daemon at startup,
  not produce wrong-but-running analysis hours later.

This pattern is why v0.3.x extracted four module-attribute datasets to
JSON across multiple releases (scoring constants in v0.3.0, dispatch
patterns in v0.3.x, dispatch invariants and relevance buckets in v0.3.8).
The architectural commitment is "configuration is data, not code."

Seven JSON files in `priv/config/` control behaviour that should be tunable
without recompilation:

| File | Loader | Controls |
|---|---|---|
| `scoring.json` | `Knowledge.ScoringConfig` | Heatmap weights/normalization/zones, change_risk weights, god_modules weights, unprotected_hubs thresholds |
| `dispatch_patterns.json` | `Knowledge.DispatchPatterns` | Runtime-dispatch patterns the AST walker can't see (release shell scripts, ExMachina factories, the Phoenix-style `__using__/apply` idiom) |
| `scan_defaults.json` | `Context.ScanConfig` | Universal source-root list for Mix projects (`lib`, `test`, `test/support`, `test/test_helper.exs`), unioned with the project's own `elixirc_paths`; allowed roots for enrichment payloads; ArcadeDB history retention |
| `enrichment_sources.json` | `Enrichment.Registry` | Registered enrichment sources: parser module and per-source severity map (Credo categories, the 47 Dialyzer warning names, Sobelow confidence groups, coverage checks) |
| `otp_checks.json` | `Config.OtpChecks` | MFA patterns and thresholds of the OTP process-architecture checks (`GET /api/knowledge/otp_risks`): blocking calls in `init/1`, missing catch-all `handle_info/2`, synchronous call chains, singleton bottlenecks, `:one_for_all` use |
| `dispatch_invariants.json` | `Config.DispatchInvariants` | Project-root markers, OTP/framework implicit functions, known external behaviour callback signatures, Phoenix HTTP verbs (v0.3.8+) |
| `relevance.json` | `Config.Relevance` | Bucket boundaries for `?relevance=high\|medium\|all` on `dead_code` / `conventions` / `duplicates` (v0.3.8+), and `code_copies.min_size` |

All are loaded once at daemon startup and cached in `:persistent_term`.
All except `relevance.json` are tracked by the CodeDigest envelope (see
L2 section above), so edits propagate via daemon restart + automatic cache
invalidation on warm-restore. `relevance.json` is excluded deliberately:
its buckets filter a response at read time and are never baked into the
cached graph or metrics, so an edit takes effect on the next request with
no invalidation needed.

See [`CONFIGURATION.md`](CONFIGURATION.md) for the per-variable
reference and operator workflow.


## 6. AST + Runtime Fusion

Giulia merges two views of the project that most analysis tools keep
separate: a static call graph extracted from source via Sourceror, and a
live BEAM-runtime feed (process counts, message-queue lengths, reduction
deltas, memory) collected by the monitor node. The Knowledge layer reads
both and answers questions like "this hub function has 47 callers AND its
process accumulated 200k reductions in the last burst" in one query — the
caller-count comes from the AST graph, the burst signal comes from the
runtime collector, the join happens at the function-vertex level.

### Static Analysis Pipeline

```
.ex source files
    |
    v
Sourceror.parse_string/1        (pure Elixir AST parser)
    |
    v
Giulia.AST.Extraction           Macro.traverse/4 with enclosing-module
    |                           stack — recognizes defmodule / defprotocol
    |                           / defimpl; nested names qualified
    |                           (Outer.Inner, three levels deep);
    |                           function_info carries :module so sibling
    |                           modules don't collapse on {name, arity}
    v
Giulia.AST.BodyFingerprint      per def/defp: hash and size of its code
    |                           without names and layout
    v
Context.Store (ETS)             {:ast, project_path, file_path}
    |                           modules, functions, specs, structs
    v
Knowledge.Store (libgraph)      module dependency graph
    |                           edges from alias/import/use analysis
    v
Metric caches                   heatmap, complexity, coupling,
                                dead_code, god_modules, change_risk
```

### Scan Lifecycle

`Context.Indexer` owns each project's scan status: `scanning` (files being
parsed), `building` (files indexed, post-scan work running), `idle` (ready),
`empty` (no source files found) or `failed` (with the reason). Rules:

- **One scan per project at a time.** A scan request, forced or not, for a
  project that is `scanning` or `building` is ignored and logged. A ready mark
  from the warm restore does not change the status of a project being scanned.
- **Which files.** The scan roots of `scan_defaults.json` unioned with the
  project's `elixirc_paths`, plus `mix.exs` (`Indexer.source_files/1`).
- **Forced, non-forced, incremental.** A forced scan re-extracts every file. A
  non-forced scan restores unchanged files from L2 and re-parses only the stale
  ones; a caller that has already checked the cache passes the changed files
  (`:stale_files`) and the cache is not checked again. A file found missing
  when it is read is removed from L1 and L2, and so from the graph; a file
  that fails to parse keeps its previous AST and fingerprint, so it still
  counts as changed and is retried.
- **Post-scan pipeline**, run in a supervised task after the files are indexed:
  1. Flush pending AST writes to L2.
  2. Compile the project for xref with `MIX_ENV=test` (so `test/support` has
     BEAMs), in folders of its own per project and per node:
     `/tmp/giulia_build/targets/<hash>-<role>/test` (`MIX_BUILD_PATH`) and
     `/tmp/giulia_build/deps/<hash>-<role>` (`MIX_DEPS_PATH`); the role suffix
     is absent on a standalone daemon. No other project builds beside that
     folder: `mix deps.get` clears the build marks of what it fetches in every
     folder next to its own. Skipped for a project without `mix.exs`
     and for the source tree the daemon itself runs from. `mix deps.get` can
     rewrite the project's `mix.lock` (a dependency not locked yet, or the
     daemon's Hex writing entries differently): the lock is put back, or
     removed if `deps.get` created it, once the compile is done, unless
     something else changed it meanwhile. Worker and monitor take turns per
     project for the fetch, compile and restore, through a lock directory on
     the shared volume (`/tmp/giulia_build/locks/<hash>`). The holder writes
     its node name and a token drawn once per boot into the lock: a node that
     finds a lock held by its own name from an earlier boot (a container
     restarted mid-compile) takes it over at once; a lock held by another
     node is treated as abandoned after an hour. The outcome (`ok`,
     `failed` with exit code and the last 500 characters of output, `skipped`,
     `not_run`) is reported in the index status as `compile`, and the start time
     of the last successful compile is kept (`Indexer.compiled_since/1`) for the
     compiled route of undefined-call checking.
     The compile runs with a tracer (`priv/call_tracer.ex`);
     `Compiled.Records` stores per source file the content hash, the traced
     events and what `Compiled.BeamReader` reads from the compiled modules, in
     `call_records/records.etf` of the build folder. A source file without a
     record for its present content, or compiled with a template that changed since,
     forces one full compile of the project's own files. A record also has the
     hashes of the `@external_resource` files and templates inside the project
     that the file was compiled with, and the places in templates that the
     compiler gives. The line of an event is `nil` where the compiler gives one
     that is not of the source file and the call that brings the code in cannot
     be told. A compile that fails with the tracer is repeated without it, and that
     outcome counts; a failed compile leaves the records as they were. They also
     hold the hash of `mix.lock` at compile time and the `elixirc_paths` of each
     application, which the tracer reads from the running Mix project. A failed
     compile is kept beside them with its error until one succeeds. `Advisories.Usage` reads from
     them which modules refer to a package (`docs/plans/compiled-call-records.md`).
  3. Build the knowledge graph from the ASTs and publish it (ETS, L2, ArcadeDB
     notice). The build runs in the pipeline task; the publish is a synchronous
     call to `Knowledge.Store`.
  4. Start the embedding of the project (asynchronous).
  5. Report the project `idle`. Metric caches are warmed in the background after
     the publish and computed on demand until then.

  A pipeline that crashes leaves the project `failed` with the reason, never
  `idle` with a missing or empty graph.
- **Refresh.** A non-forced scan request for a project that is `idle` with an
  index is a refresh (`Indexer.request_scan/2` reports which one started). It
  runs in a supervised task while the project stays `idle`, with `refreshing`
  in its status: the changed, added and deleted files (`Freshness.changes/1`,
  or the list the warm restore passes) are parsed aside with the same
  read-once rules; the project is compiled for xref; the graph is built from
  the current ASTs plus the staged ones minus the deleted ones. Only then is
  the result written (ASTs and fingerprints to L1 and L2, deletions, file
  list, L2 flush, graph publish) inside one change of the index generation,
  opened and closed by the Indexer. A refresh that fails before writing
  leaves the previous index in place (`last_refresh` says why); one that dies
  while writing leaves the project `failed` and starts a forced scan, which
  opens its change before the refresh's closes, so the generation stays odd
  until the index is rebuilt. A scan or refresh request for a project being
  refreshed is ignored.
- **Scan history.** The Indexer keeps the newest 20 scans, refreshes and
  warm restores of each project in its state (`Context.ScanLog`,
  `Indexer.scan_history/1`): kind, start, duration from start to final
  status, outcome (`ok`, `empty`, `unchanged`, `failed`, with the reason),
  and files indexed. It is not persisted and starts empty with the daemon.
- **Readiness for requests.** Scan-gated endpoints answer 409 while a project is
  `scanning` or `building` (not while it is refreshing). A project not in memory but with an L2 cache on disk
  (typically after a code-digest change) is scanned on its first request
  (`Daemon.Helpers.ready_state/1`), which answers 409 "scan in progress".

### Index Freshness

The index changes only when a project is scanned. `Context.Freshness` compares
it with the files on disk:

- **changed** — an indexed file whose content hash differs from the one
  recorded at indexing (a file touched but not changed is not counted). An
  unchanged modification time skips the hash only when it is at least two
  seconds older than the read that produced the fingerprint: file times have
  one-second resolution, so an edit in the same second as the read would leave
  the time unchanged (the "racily clean" rule; the margin also covers a small
  clock difference between the host and the container);
- **added** — a file the scan would index that is not in the index;
- **deleted** — an indexed file that no longer exists.

A check walks the scan roots and stats every file. On a folder shared from
the host into a container a stat can cost milliseconds (5–13 s for about 330
files on a Windows host), so no request waits for a check it can avoid: the
result is cached per project, a report older than 15 seconds is still
answered while a new check runs in the background, and the requests that
find no report for the current index (never checked, or dropped when a scan
of the project completed) wait for one shared check. It is reported as
`freshness` in `GET /api/index/status`, as the `x-giulia-index-stale` header on
REST responses for the project, and in `_meta` on MCP tool results. The index
is refreshed in the background (see Refresh above): on request
(`POST /api/index/scan`), and by `Context.LiveReindex` for the projects in use.
While a refresh runs, REST responses carry `x-giulia-index-refreshing: true`
and the MCP `_meta` report `refreshing: true`.

**Live re-indexing.** File events from the host do not reach the container on
every platform, so `Context.LiveReindex` polls. A project is *active* while it
has been named by a REST request or MCP tool call within `active_minutes`
(recorded in an ETS table on every such request). Every `poll_seconds`, for
each active project that is indexed, idle and not being refreshed, it computes
the files behind the index with an uncached check
(`Freshness.changes_with_report/1`, which also stores the result as the
project's report, so requests are answered from the poller's walk) and a
signature of them (path, modification time,
size). When the signature is non-empty and identical over `quiet_polls`
consecutive polls, it asks the Indexer for a refresh, so a save burst, a
checkout or a formatter run is one refresh. It never asks twice for the same
signature: a file that fails to parse is retried only after it changes. The
Indexer decides, so a project already being scanned or refreshed is left
alone. Settings: `priv/config/live_reindex.json` (defaults 5 s, 2 polls, 30
minutes; `enabled`), not part of the code digest since they never change what
an analysis returns; the test environment turns the poller off. On a project of
about 400 files an edit reaches the index about 30 seconds after the last save
(two quiet polls, then the refresh); the project answers from the previous
index meanwhile.

### Project Sources

On a shared server the projects are not a developer's source tree: the daemon
clones them itself. `Projects.Sources` owns a list of GitHub
repositories, kept in `project_sources.json` in the data folder (`GIULIA_HOME`)
and managed through `/api/projects/sources`. The process exists only with
`GIULIA_MANAGED_PROJECTS=true` and never on the monitor; without it no Git
command runs, and every function of `Projects.Sources` refuses, whether called by
the endpoints (403) or by the monitor's projects page (Section 16).

- **Schedule.** Every source is updated every 5 minutes, in tasks linked to the
  process, at most two at a time and one per project. Each failure in a row
  doubles the wait, up to an hour; a manual update resets it.
- **Clone.** Into a temporary folder beside the destination, renamed when
  complete. Then a forced scan. Only the newest commit is fetched.
- **Default branch.** For a source without a branch, `git ls-remote --symref` gives the
  name of the default one at every update; it is kept in the clone's Git configuration.
- **Update.** `git fetch`, then `git reset --hard` to the fetched commit. When
  neither the commit nor a tracked file changed, nothing else happens;
  otherwise a refresh is requested. Files never change while the project is
  scanned: the update is tried again ten seconds later, and so is a scan
  request that a running scan hid.
- **Ownership.** A clone carries the address it was made from in its Git
  configuration (`giulia.source`). A folder without that mark, or a symbolic
  link, is never updated or deleted, even when its name is on the list. Adding
  a name whose folder exists is refused.
- **Pause.** The entry stays on the list with `paused`, and the schedule leaves it out.
  Pausing, and removing with files, delete the clone, the index and the folders under
  `/tmp/giulia_build` of both nodes, while holding the project's compile lock
  (`Indexer.unless_compiling/2`): a project being updated, scanned or compiled is
  refused with nothing deleted.
- **Saved list.** `Sources.saved/1` keeps the name, address, branch and token name of
  each source; `Sources.load/2` adds those not listed yet, in one write of the list,
  and changes none that is. A source whose token is not stored is accepted here,
  unlike in `put/2`, and waits for it.
- **Git** (`Projects.Git`) runs through `timeout` with an argument list, without
  prompts, over HTTPS only, without submodules.
- **Tokens** of private repositories are in `git_credentials.json` in the data
  folder (`Projects.Credentials`, mode `0600`, replaced by rename). The list and
  the process hold token names only. The task that fetches reads the token from the
  file and passes it in the environment of that one `git fetch` or `git ls-remote`, where
  `priv/git_askpass.sh` answers Git's password question with it, for the GitHub
  host only. Git's credential helpers and traces are off and its output is filtered
  for the token. Elsewhere it travels as a `Projects.Token`, which inspects without
  its value, so crash reports do not show it; Phoenix leaves the field out of its
  logs, and the request feed (`Monitor.Telemetry`) records neither query string nor
  answer of `/api/projects/credentials`.
- **Access.** A refusal by GitHub is a state of its own (`access_refused`), with or
  without a token. Replacing a token makes its projects due at once; one in use
  cannot be deleted.
- **Removal** with files first drops the project from the Indexer, the AST and
  graph stores and CubDB, then deletes the folder with the L2 cache inside it.
  Its ArcadeDB history is left to the normal retention.

Analysis compiles a project, which runs its `mix.exs` and macros in the worker
container, and the API has no login: only trusted repositories may be added, and
the port must be reachable from trusted machines only. That code runs as the
daemon's user and can read the token file. The token serves the project's own
repository only: private Git dependencies are not fetched, and a project that has
them does not compile.

### Dependency Advisories

`Advisories` matches the packages a project locks against known vulnerabilities.
Nothing is matched ahead of time and no result is stored: a new advisory counts
from the next question on.

- **Database.** `Advisories.Database` keeps the OSV dump of the Hex ecosystem
  (`hex.zip` in `advisories/` of the data folder; the address is in
  `config/config.exs`). The process only refreshes it: every six hours with
  `If-None-Match`, after a failure from five minutes up to an hour later. The
  parsed index is in `:persistent_term`, so readers never wait for a download.
  `hex.json` beside it holds the ETag and the time of the last successful check; a
  304 renews that time. The data is stale 48 hours after the last successful check,
  whatever the date of the dump.
- **Refusal.** A new dump replaces the present one only when the zip file and every
  record in it can be read and it has at least 80% of the present number of
  records. Otherwise the present one stays, its ETag and the time of the last
  successful check are left as they are, and the failure is kept with them, also
  across a restart. A dump refused for its number of records is saved
  (`hex.refused.zip`) and can be accepted by its ETag (`POST /api/advisories/accept`,
  `Database.accept/2`): the saved file, checked again in full, comes into use, and
  every audit says so until another dump is taken. The route is left out of discovery
  and MCP but is not protected.
- **Status** (`Advisories.audit/3`, `GET /api/knowledge/dependency_audit`). A match is
  `vulnerable` whatever else is missing. Without one, a missing or unreadable lock
  file, no database, stale data or an undetermined advisory turn `clean` into
  `unknown`. `coverage` is `partial` when a dependency could not be compared.
- **One line** (`Advisories.summary/3`): the number of advisories found and what
  limits the answer, or `unknown` with the reasons and no number. It is
  `vulnerabilities` in the architect brief, and the projects page of the monitor shows
  it for each project the worker knows. It does not read the compile records.
- **Path dependencies** (`Advisories.MixFile`) are not in a lock file. They are read
  from `mix.exs`, parsed and never evaluated, of the project, its umbrella
  applications and its path dependencies inside the project. A dependency list that
  is computed is reported as unread.
- **Users of a package** (`Advisories.Usage`), for the packages with an advisory only.
  The targets of the traced events are compared with the module list of the package's
  `.app` file. Nothing is said when `mix.lock` is not the one compiled with. Each audit
  that found an advisory hashes the compiled files on disk and compares them with the
  records, not with the index: a scan can be newer than the last compile that
  succeeded. Templates and external resources are compared too, and a changed one
  leaves out the source files compiled with it. A file in the compile paths without a record is new; files outside them,
  such as fixtures, are only counted. Files that differ are left out and listed; with any of them, no reference
  found is `unknown`.
- **Origin of a package** (`Advisories.Origin`): paths from the direct dependencies
  through the dependency lists of the lock file. For Git packages, which have none
  there, the `mix.exs` of the fetched source is parsed. An unreached package is
  reported as left over only when every list was read.
- **Index** (`Advisories.Dump`). Advisories by package, for the ecosystem `Hex`
  only. Withdrawn records are left out. Records joined by an id or alias are one
  advisory: the Erlang Ecosystem Foundation and GitHub often publish the same one,
  sometimes with different ranges.
- **Lock file** (`Advisories.Lock`). `mix.lock` is parsed and only literals are
  accepted; it is never evaluated, and its names do not become atoms. Advisories
  are matched on the package name inside the entry, not on its key, which is the
  application name. Only packages of the public repository are matched, and an entry
  that names no repository is one of them. Packages of private organisations, other
  repositories and Git are returned as skipped, with the reason.
- **Matching** (`Advisories.Matcher`). A version is affected when it is listed or
  inside a SEMVER range. An advisory is undetermined when a bound that is not a
  version could change the answer for the locked version, or when its entry has no
  SEMVER range and lists no versions.
- **Severity** (`Advisories.Severity`). Scored from the CVSS vectors with the
  `cvss` library, the highest of several; `unscored` when no vector can be scored.

### Toolchain Alignment

Some answers depend on the daemon's Elixir and OTP versions rather than the
project's: the Elixir/OTP export lists and `use` expansions behind
`undefined_calls`, and the xref compile, which runs with the daemon's Elixir.
`Context.Toolchain` reads what a project declares, as text: the `elixir:`
requirement in `mix.exs`, and pinned versions in `.tool-versions` or
`mise.toml` / `.mise.toml` (the OTP release from the `erlang` entry or the
`-otp-NN` suffix). It reports a mismatch when the daemon's Elixir does not
satisfy the requirement, when a pinned Elixir differs in major or minor
version, or when a pinned OTP release differs. The report is `toolchain` in the
index status; `undefined_calls` adds a note naming the mismatches. Exact
per-version export tables are out of scope.

### Consistent Answers (Index Generation)

A request reads a project's index through many separate lookups (ASTs, file
list, graph, metric caches); a scan changing the index meanwhile could make one
answer mix the old index and the new one. `Context.Generation` keeps a
per-project counter in the `Context.Store` ETS table that is odd while the
index is being changed and even otherwise. `Context.Indexer` is its only
writer: it counts the changes open on a project (a scan from its start to its
final status, a single-file update) and advances the counter when the first
opens and when the last closes, so every way out of a scan closes its change.
A refresh writes its result inside one such change.
A generation left odd by an Indexer crash is closed when the Indexer starts.

The counter is the sequence number of a seqlock (`Daemon.Consistency`): the
generation is recorded before a request's handler runs, and a 2xx answer is
sent only if it is unchanged and even when the answer is about to go out;
otherwise the request runs again once the change completes, up to three times,
then answers 409 "index changed during the request". REST requests are guarded
in `SkillRouter` (`call/2` of every sub-router, the check in a `before_send`
callback); MCP tool calls in `MCP.Server`. Only requests that read are guarded
(every `GET`, and `POST` `briefing/preflight`, `plan/validate`,
`knowledge/pre_impact_check`); a request that changes state is never run
twice, and non-2xx answers carry no index data and pass unchanged. Only a
ready project (`idle` with an index) is guarded: during a scan the generation
stays odd for the whole scan, the endpoints that need the index answer their
own 409, and the others (the index status a client polls, runtime,
discovery) must answer normally. A refresh keeps the project `idle`, so its
write is guarded; a request that started before a scan is refused once and
then answered unguarded. The
freshness report cache is tagged with the generation in the same way.

### Runtime Introspection Pipeline

```
Target BEAM node (self or remote)
    |
    v
Runtime.Inspector               :erlang.memory/0, Process.info/2,
    |                           :erlang.statistics/1, :erlang.trace/3
    v
Runtime.Collector               periodic snapshots (configurable interval)
    |
    v
Burst detection                 reductions per second above 3x the idle
    |                           baseline (learnt over 6 samples first)
    |                           trigger high-frequency capture mode; 3
    |                           samples under 1.5x, or 240 samples, end it;
    |                           fewer than 2 capture samples above 1.5x:
    |                           no profile
    v
Performance profiling           function-level trace during burst window
```

## 7. External Tool Enrichment

Four sources ship today: **Credo** (JSON, 5-entry severity map),
**Dialyzer** (text, 47-entry severity map covering dialyxir's full warning
catalogue), **Sobelow** (JSON, security findings; severity from the
confidence group) and **coverage** (ExCoveralls JSON, test coverage per
function). Adding a new source = parser module + JSON entry; no core
changes.

```
External tool (Credo, Dialyzer, ...)
    |
    | mix credo --format json > /tmp/credo.json
    | ~/.mix/escripts/credo --format json --working-dir . > ...    (escript form)
    | mix dialyzer --format short > /tmp/dialyzer.out
    | mix sobelow --format json > tmp/sobelow.json
    | mix coveralls.json                     (cover/excoveralls.json)
    v
POST /api/index/enrichment        validates payload_path against allowlist
    |                              (priv/config/scan_defaults.json
    |                              :enrichment_payload_roots)
    v
Giulia.Enrichment.Ingest          dispatches to source module via Registry
    |
    v
Giulia.Enrichment.Sources.{Credo,Dialyzer,Sobelow,Coverage}
    |                              parse tool output into normalized
    |                              finding/0 records. Three-path arity-
    |                              resolution waterfall (same shape across
    |                              sources):
    |                              1. line-range against function vertices
    |                                 (single match, multi-arity, ambiguous)
    |                              2. all-arities fallback for the named fn
    |                              3. module-only attach (with
    |                                 :resolution_ambiguous flag when
    |                                 multiple different-name candidates
    |                                 cover the line)
    |                              severity_map per source lives in
    |                              priv/config/enrichment_sources.json;
    |                              parser asks Registry.severity_for/2.
    v
Giulia.Enrichment.Writer          replace-on-ingest inside CubDB.transaction:
    |                              delete prior {:enrichment, tool, project, *}
    |                              keys, write new ones, stamp per-finding
    |                              provenance (tool_version, run_at,
    |                              source_digest_at_run), write sentinel
    v
CubDB                              {:enrichment, tool, project_path, target}
                                   target = "Mod.fn/N" | "Mod" | :__ingested__
                                   preserved across clear_project (source
                                   rescans don't wipe enrichments)
```

Read side:

```
GET /api/intelligence/enrichments?mfa=...
    |                                          (uncapped drill-down for agents
    |                                           wanting full per-MFA findings)
    v
Giulia.Enrichment.Reader          fetch_for_mfa / fetch_for_module:
                                   distinguishes %{} (never ingested for
                                   project) from %{credo: []} (ingested,
                                   no findings on this MFA) via sentinel
                                   key probe — different signals, agent
                                   reasons differently about each.

POST /api/knowledge/pre_impact_check
    |
    v
Knowledge.Insights.Impact         attaches :enrichments per affected_caller
                                   via Giulia.Enrichment.Consumer.attach/2

GET /api/knowledge/dead_code
    |
    v
Knowledge.Metrics.dead_code       attaches :enrichments per dead entry via
                                   the same Consumer.attach/2

(both call) Giulia.Enrichment.Consumer.apply_response_cap/1
                                   shared cap logic from priv/config/scoring.json
                                   (errors uncapped, top-3 warnings/entry,
                                   drop info, per-response cap of 30
                                   dedup'd by {check, severity}; capped
                                   responses get a project-wide
                                   :enrichments_summary on the first entry)
```

Because `dead_code` embeds findings, an ingest drops its cached result
(telemetry `[:giulia, :enrichment, :ingest]` → `Knowledge.Store`) from L1
and from the L2 metrics cache; the other cached metrics stay. The next
`dead_code` read recomputes it against the current findings.

| Module | Responsibility |
|--------|---------------|
| `Enrichment.Source` | Behaviour contract — `tool_name/0`, `target_granularity/0`, `parse/2` |
| `Enrichment.Registry` | Loads `priv/config/enrichment_sources.json`, caches in `:persistent_term`. Exposes `sources/0`, `fetch_source/1`, `config_for/1`, `severity_for/2` (translates tool-emitted category/check string into canonical severity using per-source `severity_map`) |
| `Enrichment.Sources.Credo` | JSON parser; 5-entry severity map; three-path arity resolution: the function covering `filename:line_no` through `Enrichment.FunctionIndex`, else the function named by Credo's `scope` in that file, else the module |
| `Enrichment.Sources.Dialyzer` | Text parser for `--format short`; 47-entry severity map covering dialyxir's full catalogue; same three-path resolution, with its own line index |
| `Enrichment.Sources.Sobelow` | JSON parser for `mix sobelow --format json`; check from the finding type, severity from the confidence group (`high_confidence` error, `medium_confidence` warning, `low_confidence` info); location through `Enrichment.FunctionIndex` |
| `Enrichment.Sources.Coverage` | ExCoveralls JSON parser (tool `coverage`): per indexed function, the executable lines of its range and how many a test ran; `uncovered` (none) and `partially_covered` findings carry `covered_lines` / `relevant_lines`; fully covered functions and files absent from the report give none |
| `Enrichment.FunctionIndex` | `file:line` to function for sources that report locations (Credo, Sobelow, coverage), with paths absolute or relative to the project: a function's range runs from its first line to the line before the next function of the file (the index has no end lines); otherwise the file's module, flagged ambiguous when functions of different names cover the line |
| `Enrichment.Writer` | Replace-on-ingest CubDB writes, provenance stamping, sentinel marker |
| `Enrichment.Reader` | Per-MFA / per-module lookups with never-ingested vs no-findings distinction; a module with its own functions (`fetch_for_module_and_functions/2`, `include_functions=true`); the ingests with time and counts per check (`ingests/1`, read from the per-tool sentinel the Writer stores) |
| `Enrichment.Ingest` | Orchestrator: `validate/3` (inputs), `run/3` (parse, write); emits `[:giulia, :enrichment, :ingest \| :parse_error \| :read]` telemetry. REST and MCP check the project's readiness between the two (`Daemon.Edge.resolve_ready/1`), so findings are never resolved against a project with no index in memory |
| `Enrichment.Consumer` | Shared helper used by `pre_impact_check` and `dead_code` to attach `:enrichments` per entry and apply per-entry / per-response caps |

Architectural commitment: tool ingest cadence is **decoupled** from source-extraction cadence. CI may push Credo findings on every PR; the daemon scans source on a different schedule. Findings persist independently — `Persistence.Writer.clear_project/1` filters out enrichment keys precisely so re-extraction doesn't force re-ingestion.

### Fusion Point

The `/api/runtime/hot_spots` endpoint is the fusion point. It:

1. Reads top processes from the target BEAM node (by reductions or memory)
2. Resolves PIDs to module names via `Process.info(pid, :dictionary)`
3. Looks up each module in the Property Graph for centrality, complexity, and zone
4. Returns a merged view: runtime activity annotated with static analysis metadata

The Observer (running on the monitor node) pushes snapshots to the worker via HTTP.
The worker finalizes each snapshot with static+runtime correlation.

## 8. Knowledge Graph

The Knowledge layer is not a single module. `Knowledge.Store` is the GenServer
coordinator, but the actual logic is split across purpose-built modules:

| Module | Responsibility |
|--------|---------------|
| `Knowledge.Builder` | Graph construction from AST data (12-pass pure functions — see Builder Passes below) |
| `Knowledge.Topology` | Pure graph traversal: stats, centrality, reachability, cycles, paths |
| `Knowledge.Metrics` | Quantitative metrics: heatmap, change_risk, god_modules, dead_code, coupling |
| `Knowledge.Behaviours` | Behaviour integrity checking (callback validation, macro-aware) |
| `Knowledge.Conventions` | Convention violation detection via AST (Tier 1 metadata + Tier 2 patterns) |
| `Knowledge.Insights` | High-level code insights: orphan specs, logic flow, style oracle |
| `Knowledge.CodeCopies` | Functions with the same code (`GET /api/knowledge/code_copies`): groups equal fingerprints at request time and says whether a group is in product code, tests or both (`TestFiles.test_file?/1`) |
| `Knowledge.CallSites` | Call sites of any remote function (Elixir, OTP, dependencies, project) in any formatting, with one argument resolved through aliases, `__MODULE__`, module attributes and block-local variables; counts the tracked source files outside the index |
| `Knowledge.UndefinedCalls` | Undefined-call detection: compiled route (`UndefinedCalls.Compiled`, `:xref` over the project's BEAMs; a module is fresh when its `.beam` is newer than its source, or when the source was last modified before the start of the project's last successful compile) and source route (`Walker` call collection with enclosing-call ids, `Scope` definition table, `Using`/`Expansions` for `use` and `@before_compile`, `Dependencies` for dependency modules read from the project's dependency source, never run; a call inside a dependency macro's arguments is unverified, never a finding) |
| `Knowledge.Otp` | OTP process-architecture checks (`GET /api/knowledge/otp_risks`) |
| `Knowledge.Supervision` | Supervision topology extraction from source (backs Builder Pass 12; `GET /api/knowledge/supervision` builds its tree from these declarations) |
| `Knowledge.TemplateReferences` | Function references in `.heex`/`.eex` templates, bound to their module by path convention (colocated `<name>.ex`, a `<dir>.ex` next to the template's folder for `embed_templates`, legacy `templates/<view>/`); also the unresolved parts of an inline `~H` template |
| `Knowledge.ModuleImports` | The modules each module imports (explicit `import`, and imports written in the `quote` of a used project module), for dead-code detection |
| `Knowledge.DeadCodeClassifier` | Routes dead-code candidates into `:test_only`, `:library_public_api`, `:genuine`, `:uncategorized` (Section 18) |
| `Knowledge.Facade` | Per-domain coercion, defaults and response shape shared by REST and MCP (Section 13) |
| `Knowledge.Insights.Impact` | Pre-impact risk analysis for rename/remove/refactor operations |
| `Knowledge.Analyzer` | Facade delegating to Topology, Metrics, Behaviours, Insights |
| `Knowledge.MacroMap` | Static mapping of `use Module` to injected function signatures |
| `Knowledge.DispatchPatterns` | Runtime-dispatch patterns loaded from `priv/config/dispatch_patterns.json` |
| `Knowledge.ScoringConfig` | Heatmap/change_risk/god_modules/unprotected_hubs constants from `priv/config/scoring.json` |
| `Knowledge.CodeDigest` | Identity hash of code-tier modules + config files for L2 cache invalidation |
| `Knowledge.Store.Reader` | Direct ETS reads bypassing GenServer (concurrent bulk reads) |

#### Builder Passes

The graph is built in 15 sequential passes over the file-keyed AST data
map. The files are read and parsed once, before the first pass
(`AST.SourceTree`), and the passes share the trees. Each pass is a pure function that takes a graph and returns a graph;
all intermediate state lives in the function arguments. Passes 7-11 and 13-16
synthesize edges for runtime-dispatched call sites that the static AST
walker cannot resolve directly.

| Pass | What it does | Edge label |
|---|---|---|
| 1. Vertices | Adds module, function, struct, behaviour vertices | (none — vertices) |
| 2. Dependency / implements edges | `import`/`alias`/`use`/`require` → `:depends_on`; `use`/`require` of a project module → `:implements` | `:depends_on`, `:implements` |
| 3. xref call edges | Optional, requires compiled BEAMs in target project | `{:calls, :xref}` |
| 4. Function-level call edges (AST) | Walks each function body for remote and local calls, from every `def`/`defp` clause, guarded (`when`) or not; module-stack-aware so def nodes attribute to their real enclosing `defmodule`. Names resolve through the def's lexical scope: `alias` (including `as:` and alias groups), `import` (honouring `only:`/`except:`) and `require ..., as:` declared at module level apply to the rest of that module and to modules nested after it; `defmodule Inner` in `Outer` makes `Inner` an alias of `Outer.Inner` from there on; directives inside a function body apply to that function only. A piped call counts the piped value as its first argument (`x |> f(a)` is `f/2`, `x |> f` is `f/1`), and `__MODULE__.f(...)` resolves to the enclosing module. `raise Mod` and `reraise Mod`, with or without arguments, call `Mod.exception/1`. A `defdelegate f(args), to: M, as: :g` is `f/n` calling `M.g/n` (`:direct` or `:alias_resolved`). An unqualified call is a candidate both locally and in every imported project module; so is a local capture `&name/N`, labelled `:capture_ref`. A function with default arguments (`def f(a, b \\ 1)`, on a clause or a bodyless head) gets a `:local` edge from each shorter arity to the full one, as the compiler implements it; a call in a default value belongs to the arities that evaluate it (for `f(a \\ x(), b, c \\ y())`, `f/1` calls `x/0` and `y/0`, `f/2` only `y/0`), and passes 10 and 11 read default values the same way. Calls in an inline `~H` template are read with `TemplateReferences.template_parts/1`, the reader dead-code detection uses: a component (`<.name>`, `<Mod.name>`) is `name/1`, resolved like a call, and each `{expr}` is parsed and walked as code; the number of expressions that do not parse (calls in them have no edge) is logged once per build | `{:calls, :direct \| :alias_resolved \| :erlang_atom \| :local \| :import \| :capture_ref}` |
| 5. Module edge promotion | Adds a `:depends_on` edge per `defdelegate` target first, then collapses MFA → MFA `:calls` edges into module-level edges for module pairs that have none yet. L3 persists `:depends_on` but not promoted `:calls`, so a delegate's module edge stays `:depends_on` | `:depends_on`, `:calls` |
| 6. Module-reference edges | Catches modules passed as atom args to framework macros (Phoenix router, plug, supervision children, struct literals) | `:references` |
| 7. Protocol-dispatch edges | `defimpl` impl modules → protocol module: synthesizes function-level edges from the protocol to each impl's function vertices | `{:calls, :protocol_impl}` |
| 8. Behaviour-dispatch edges | External-framework behaviours (GenServer, Ecto.Type, Phoenix.LiveView, etc.) → callback functions in implementer modules | `{:calls, :behaviour_impl}` |
| 9. Phoenix router-dispatch edges | Parses `get/post/put/...`, `resources`, scoped routes; emits edges from router module to each controller action, and to `init/1` and `call/2` of a plug it forwards to | `{:calls, :router_dispatch}` |
| 10. Function-reference edges | Resolves aliases through the same lexical scope as pass 4. Detects four runtime-reference forms: literal MFA tuples `{Mod, :fn, [args]}`, function captures `&Mod.fn/N` (local captures are pass 4), `apply/3`, and any 3-arg call carrying MFA-shape args (`Task.start_link(M, F, A)`, supervisor child specs, etc.). `:logger.add_handler(id, Mod, config)` references the handler callbacks `Mod` defines (`log/2`, `adding_handler/1`, `removing_handler/1`, `changing_config/3`, `filter_config/1`) | `{:calls, :mfa_ref \| :capture_ref \| :apply_ref \| :mfa_arg_ref \| :logger_handler}` |
| 11. Use-injected import edges | Detects modules whose `defmacro __using__/1` injects `import N` directives (credited to the module that defines `__using__`), then resolves unqualified calls in each consumer module against the imports injected by the `use` directives in its lexical scope, counting a piped value as the first argument as pass 4 does | `{:calls, :use_import_ref}` |
| 12. Supervision topology | Parses `Supervisor.start_link/2`, `Supervisor.init/2` and `DynamicSupervisor.start_link/1,2` into the supervision tree. Every endpoint is keyed `name_option \|\| module`, because supervision identity is not module identity — a root supervisor is typically a registered name with no `defmodule`, several children are external modules, and two `{DynamicSupervisor, name: X}` declarations share one module | `{:supervises, %{restart, order, strategy, conditional}}` |
| 13. Route-body and plug edges | A `Plug.Router` route body (`get "/x" do ... end`) compiles into a generated function that is no vertex, so the router module is the caller of what the body calls or references. Names resolve as in passes 4, 10 and 11. A module is a router through `use Plug.Router`, directly or in the `__using__` of a project module it uses. `plug :name` at module level or in a `pipeline` block, with or without options or a `when` guard, is a call to `name/2` whose caller is the module; `plug Mod`, and in a `Plug.Router` a route or `forward` with `to: Mod`, is a call to `Mod.init/1` and `Mod.call/2` where the source defines them. `pipe_through` with a plug, alone or in a list, is the same call. A mount hook (`on_mount Mod` in a LiveView, `live_session ..., on_mount:` in a router; `Mod`, `{Mod, arg}` or a list) is a call to `Mod.on_mount/4`. `live_dashboard ..., metrics:` with `Mod` or `{Mod, :name}` is a call to `Mod.metrics/0` or `Mod.name/0`. The option `body_reader: {Mod, :name, args}` of a plug is a call to `Mod.name` with the connection and the options before `args`. Dead-code detection takes the targets of plugs, hooks, dashboards and body readers as used | `{:calls, :route_body \| :function_plug \| :module_plug \| :on_mount \| :live_dashboard \| :body_reader}` |
| 14. Injected-def edges | A `def` in the quote of a project's `__using__` is compiled into each module that uses it and is no vertex there, so the using module is the caller of what the body calls or references. Names of the quote resolve in the scope of the module that defines the macro, local calls in the using module. Functions the using module defines itself are skipped; `__before_compile__` is not read | `{:calls, :injected_def}` |
| 15. Template-render edges | `render(conn, :name)` in a module named `XController`, piped or not, with or without assigns, is a call from the function that holds it to `XHTML.name/1` and `XJSON.name/1`, the view modules Phoenix derives from the controller's name, where the source defines them. A view set with `put_view`, a template named by a string or a variable, and `.heex` files behind `embed_templates` get no edge. Dead-code detection takes the targets as used | `{:calls, :view_render}` |
| 16. Test-block edges | `test`, `property`, `setup` and `setup_all` blocks are compiled by ExUnit into functions the source does not define. Each block that calls or references a project function is a vertex named as ExUnit names it, with the label `:test`. Names resolve as in passes 4, 10 and 11; an alias inside a block holds in that block, and modules defined in it are left out. The label keeps blocks out of what is computed from function and module vertices: dead code, coupling, L3, and the callers and risk score of `pre_impact_check`, which lists them apart. Imports injected by the `using` of an `ExUnit.CaseTemplate` are not read | `{:calls, :test_block}` |

Pass 12 only ever *adds*. It never re-labels an existing vertex, because
`Topology.stats/1`, `Topology.blast_radius/3` and `Insights` filter with exact
equality (`labels == [:module]`), so a second label would silently drop the
vertex from those results. The `:supervisor` / `:process` labels are minted only
for vertices Pass 12 creates — registered names and external modules, which no
existing filter sees.

The libgraph mechanism, verified rather than assumed:

| call | on a NEW vertex | on an EXISTING vertex |
|---|---|---|
| `Graph.add_vertex/3` | sets the label | **no-op** — the label is silently discarded |
| `Graph.label_vertex/3` | — | **accumulates** — `[:module]` becomes `[:module, :x]` |

An earlier version of this section claimed `add_vertex/3` accumulates. It does
not, and the distinction is load-bearing in both directions: `add_vertex/3`
cannot corrupt an existing vertex's labels, which is what makes Pass 12 safe —
and it equally cannot *add* one, which is why an attempt to mark supervisors
with a `:children_unresolved` label silently did nothing.

**Consequence: the graph cannot carry supervision metadata.** A supervisor whose
key collides with a vertex an earlier pass already minted keeps that pass's
labels, so any label-based query is blind to it. `Plausible.Supervisor` is the
worked example — not a `defmodule`, appearing exactly once as a `name:` option,
yet already a vertex by the time Pass 12 ran, which made the whole tree report
`supervisor_count: 0, roots: []`. Whether the tree worked depended on whether an
unrelated pass happened to mint the same key first.

`GET /api/knowledge/supervision` therefore builds from extraction declarations
(`Supervision.tree_from_declarations/1`), which carry `strategy`, `dynamic`,
`children_unresolved` and `registered_name` directly. Pass 12's edges remain for
graph-shaped consumers — blast radius, traversal — where the flags do not
matter.

Edges from Passes 7-11 are consumed by `dead_code_with_asts/3` via a
single `reference_targets` set (functions referenced via any of the
synthesized edge labels are exempted from the dead-code report). They
are also visible in `verify_l3`'s stratified sample-identity check —
the bucket names match the edge sub-labels.

`dead_code` collects calls with its own walker (`Metrics.collect_all_calls/1`),
which also counts what reaches a function without a call-shaped node:

- **Inline `~H` templates.** Their content is a string to the parser. The
  expressions in it (`{helper(@x)}`, `:for={... <- items()}`) are parsed as
  Elixir and the components (`<.name>`, `<Alias.name>`, as calls to `name/1`)
  read, all resolved in the scope of the module holding the template.
- **Aliases with `as:`** (`alias A.Store, as: KStore`, `require A.B, as: C`).
- **Imports.** A local call also counts as a call to the function of that name
  in each module the caller imports (`Knowledge.ModuleImports`): the file's
  `import` lines (honouring a literal `only:`) and the imports written in a
  `quote` of each project module the file `use`s (`use MyAppWeb, :html`
  importing `CoreComponents`). Local names in a `.heex` template count in the
  imports of the module the template is bound to.
- **Aliases in `.heex` templates.** `<Panel.show>` and `{Panel.title(@x)}`
  resolve through the aliases in the file of the module the template is bound
  to, and those in the files of the project modules it `use`s.
- **Names given to the compiler or a framework:** `plug :name` (a function
  plug, `name/2`), `use X` (`X.__using__/1`), `@before_compile X`
  (`X.__before_compile__/1`).

Besides calls, a function is not reported when the extractor marked it
`impl: true` (it follows an `@impl true` or `@impl Mod`: a callback of a
behaviour the compiler checks, defined in the project or in a dependency),
or when a `dispatch_patterns.json` entry names it (`render/2` of the modules
in a Phoenix endpoint's `render_errors`, `{Module, :name}` layout tuples,
functions a shell script in the project root or `rel/overlays/` runs with
`eval`).

`Knowledge.Store` orchestrates: it owns the `Graph` struct in its state, delegates
computation to the pure modules above, and caches results in its state map. The
`Store.Reader` module provides a fast path for bulk extraction (all_modules,
all_functions, all_dependencies) that reads directly from ETS without going through
the GenServer mailbox.

## 9. Intelligence Layer

Beyond embedding and search, the Intelligence layer provides four briefing and
validation modules used by the API:

| Module | Responsibility |
|--------|---------------|
| `Intelligence.ArchitectBrief` | Single-call project briefing with topology, health metrics and known vulnerabilities |
| `Intelligence.Preflight` | Contract checklist pipeline (6 sections) with semantic tool ranking |
| `Intelligence.SurgicalBriefing` | Layer 1+2 preprocessing: semantic search + knowledge graph enrichment |
| `Intelligence.PlanValidator` | Graph-aware validation for code change plans (cycles, hub risk, blast radius) |

## 10. MCP Layer (Build 155)

**Canonical LLM integration path.** Giulia is the eyes; the LLM lives in the
client. External clients (Claude Code, Claude Desktop, or anything speaking
MCP / REST) call Giulia for read-only data; reasoning happens client-side.
Giulia itself calls no language model.

Giulia exposes a native Model Context Protocol (MCP) server alongside the REST API.
MCP enables AI assistants like Claude Code to discover and call Giulia's tools
directly as structured tool calls, without constructing HTTP requests.

| Module | Responsibility |
|--------|---------------|
| `MCP.Server` | Anubis MCP server — handles `tools/call`, `tools/list`, `resources/read` |
| `MCP.ToolSchema` | Auto-generates 77 MCP tool definitions from `@skill` annotations on sub-routers (77 skills minus `GET /api/monitor/stream`, an SSE event stream and so not MCP-compatible) |
| `MCP.ResourceProvider` | 5 resource templates (`giulia://projects/`, `giulia://modules/`, `giulia://graph/`, `giulia://skills/`, `giulia://status`) |
| `Daemon.Plugs.McpAuth` | Bearer token authentication via `GIULIA_MCP_KEY` env var (constant-time comparison) |
| `Daemon.Plugs.McpForward` | Runtime forwarder to Anubis StreamableHTTP transport (defers init to avoid persistent_term race) |

The MCP server is conditional — it only starts if `GIULIA_MCP_KEY` is set.
A tool result for an indexed project (`path` argument) whose files differ from
the index carries the freshness report in `_meta` under
`giulia/index_freshness` (Section 6, Index freshness); the result content is
unchanged.
Tool schemas are generated at boot from the same `@skill` annotations that power
the Discovery API, ensuring REST and MCP always expose identical capabilities.

Client configuration (`.mcp.json`):
```json
{
  "mcpServers": {
    "giulia": {
      "type": "http",
      "url": "http://localhost:4000/mcp",
      "headers": {
        "Authorization": "Bearer <GIULIA_MCP_KEY value>"
      }
    }
  }
}
```

## 11. Runtime Layer

The Runtime subsystem has grown beyond the core Inspector + Collector pair:

| Module | Responsibility |
|--------|---------------|
| `Runtime.Inspector` | BEAM introspection via :erlang APIs (memory, stats, processes) |
| `Runtime.Inspector.Trace` | Short-lived per-module call tracing with 5-second kill switch |
| `Runtime.Collector` | Periodic snapshot collector with burst detection (IDLE/CAPTURING FSM) |
| `Runtime.Profiler` | Performance profile generator (template-based, offline, pure functions) |
| `Runtime.IngestStore` | Buffers runtime snapshots from Monitor, fuses with static knowledge data |
| `Runtime.Observer` | Observation controller for async collection sessions and HTTP push |
| `Runtime.AutoConnect` | Auto-connect to target BEAM node on startup with exponential backoff |
| `Runtime.Monitor` | Monitor lifecycle orchestrator (BOOT -> CONNECT -> WATCH -> PROFILING). BOOT scans the monitored project and ends when that project's own status is `idle` (graph published); a scan that ends `failed` or `empty` is logged as a warning and the monitor connects anyway |


## 12. Request Flow

A typical API request follows this path:

```
HTTP request
    |
    v
Bandit (HTTP server)
    |
    v
Plug.Telemetry                  emits [:giulia, :http] telemetry event
    |
    v
Plug.Logger
    |
    v
Plug.Router (:match, :fetch_query_params, Plug.Parsers — skipped for /mcp)
    |
    v
index freshness hook            register_before_send: a response for an indexed
    |                           project (`path` in query or JSON body) gets
    |                           `x-giulia-index-stale: <n>` when n > 0
    v
Endpoint.ex                     core routes + forward declarations
    |
    +-- forward "/api/index"        --> Routers.Index
    +-- forward "/api/knowledge"    --> Routers.Knowledge
    +-- forward "/api/intelligence" --> Routers.Intelligence
    +-- forward "/api/briefing"     --> Routers.Intelligence  (alias)
    +-- forward "/api/brief"        --> Routers.Intelligence  (alias)
    +-- forward "/api/plan"         --> Routers.Intelligence  (alias)
    +-- forward "/api/runtime"      --> Routers.Runtime
    +-- forward "/api/search"       --> Routers.Search
    +-- forward "/api/monitor"      --> Routers.Monitor
    +-- forward "/api/discovery"    --> Routers.Discovery
    +-- forward "/mcp"             --> Plugs.McpForward (MCP protocol)
    |
    v
Sub-router (e.g., Routers.Knowledge)
    |
    v
Daemon.Consistency.call/2        records the project's index generation; a 2xx
    |                            answer is sent only if it is unchanged, else the
    |                            request runs again (Section 6, Consistent Answers)
    v
Daemon.Edge.resolve_ready/1     path resolution + scan-readiness (shared with MCP dispatch);
                                a cached project not in memory is scanned here
                                (Helpers.ready_state/1) and answered 409 pending
Knowledge.Facade / Search.Facade  string->typed coercion, defaults, response shape (shared with MCP)
    |  (the per-domain facade is the single place these live; the REST route
    |   and the MCP dispatch handler are thin renderers over the same call)
    v
GenServer.call to Knowledge.Store / Context.Store
    |
    v
ETS / libgraph lookup
    |
    v
Helpers.send_json/3   (REST renders the facade result as JSON / 4xx / 409;
                        MCP renders the same result as {:ok, _} | {:error, msg})
```

Core routes that remain in Endpoint.ex (not forwarded):
- `GET /health` -- health check (node name, version)
- `POST /api/ping` -- lightweight path validation
- `GET /api/status` -- uptime, active project count
- `GET /api/projects` -- list active projects
- `POST /api/init` -- initialize a project context
- `GET /api/debug/paths` -- path mapping diagnostics
- `GET /favicon.ico` -- static favicon


## 13. Sub-Router Architecture (Build 94)

Before Build 94, Endpoint.ex was 1,331 lines containing all route handlers. The
refactoring split it into domain-specific sub-routers (eight today), reducing Endpoint
to forwarding declarations plus core route handlers.

Each sub-router uses the `Giulia.Daemon.SkillRouter` macro:

```elixir
defmodule Giulia.Daemon.Routers.Knowledge do
  use Giulia.Daemon.SkillRouter

  @skill %{
    intent: "Get modules that depend on a given module",
    endpoint: "GET /api/knowledge/dependents",
    params: %{module: "Elixir module name"},
    returns: "List of dependent modules",
    category: "knowledge"
  }
  get "/dependents" do
    # ...
  end
end
```

The `use Giulia.Daemon.SkillRouter` macro provides:
- `use Plug.Router` with standard plugs (match, fetch_query_params, JSON parser)
- `import Giulia.Daemon.Helpers` for shared response/path functions
- `@skill` as an accumulate attribute for route metadata
- `__skills__/0` function generated at compile time (via `@before_compile`)

The `__skills__/0` function powers the Discovery Engine (`/api/discovery/skills`,
`/categories`, `/search`), which allows clients to discover available endpoints
at runtime without hardcoding route tables.

Sub-routers and their domains:

| Prefix              | Router                 | Routes | Domain                              |
|---------------------|------------------------|--------|-------------------------------------|
| /api/index          | Routers.Index          | 10     | Module/function index, status, scan, enrichment ingest, verify, compact, complexity |
| /api/knowledge      | Routers.Knowledge      | 33     | Graph queries, metrics, insights, topology, conventions, OTP risks, supervision, call sites, undefined calls |
| /api/intelligence   | Routers.Intelligence   | 6      | Briefing, preflight, architect, validate, report_rules |
| /api/runtime        | Routers.Runtime        | 16     | BEAM introspection, trace, connect, profiles, ingest, observations |
| /api/search         | Routers.Search         | 3      | Text search, semantic search, semantic status |
| /api/monitor        | Routers.Monitor        | 5      | SSE stream, history, observe start/stop/status |
| /api/discovery      | Routers.Discovery      | 5      | Skill introspection, search, report rules, client documentation |
| /api/projects/credentials | Routers.Credentials | 3 | Access tokens by name: list, store, delete (in neither discovery nor MCP) |
| /api/projects/sources | Routers.Projects     | 8      | Project sources: list, save, load, add or change, update, pause, resume, remove (not offered over MCP). Both routers share `Daemon.ProjectRequests`: error statuses, and the refusal of requests a web page could send: another `Origin`, or a `Host` unknown to `Daemon.KnownHost` |
| *(core endpoint)*   | Endpoint               | 7      | health, ping, status, projects, init, debug, favicon |

Note: `/api/briefing`, `/api/brief`, and `/api/plan` all forward to
`Routers.Intelligence` as aliases.

### Edge / Facade layer (Build 163)

REST and MCP both front the same internal handlers, but originally each
re-implemented param required-ness, defaults, and coercion (the MCP dispatch
was meant to be a thin proxy and had drifted into a parallel implementation).
That let the two protocols' param contracts diverge independently. Build 163
introduced a shared edge + per-domain facades so the contract lives once:

| Module | Responsibility |
|--------|---------------|
| `Daemon.Edge` | Domain-agnostic protocol edge: `resolve_ready/1` (host->container path resolution + scan-readiness via `Helpers.ready_state/1`, returns plain data + actionable hint) and `not_ready_message/1`. Shared by every domain and both protocols. |
| `Knowledge.Facade` | Per-domain coerce + Store call for knowledge endpoints (impact, style_oracle, unprotected_hubs, duplicates, code_copies, pre_impact_check): owns defaults (depth/top_k/thresholds), response normalization, the `schema_version` stamp, and the embedding-availability check. |
| `Search.Facade` | Same for the search domain (semantic): canonical result shape + `top_k` default. |

Three layers: **edge** (resolve + readiness) -> **domain facade** (coerce +
defaults + Store call) -> **`Store`** (typed, pure semantics — never learns
about strings, HTTP, or defaults). A REST route body and the matching MCP
dispatch handler are now thin renderers over the same facade call, each
rendering the result in its own idiom (REST: JSON + 4xx/409; MCP: `{:ok, _}` |
`{:error, message}` with the hint preserved as a binary string).

`test/giulia/mcp/rest_mcp_parity_test.exs` is the standing guarantee: for every
facade-routed endpoint, the same input through REST and through MCP must agree.
This also closed pre-existing divergences — MCP gained the scan-readiness and
embedding-availability signals it lacked, and `search/semantic` converged on one
canonical shape (it previously emitted raw structs via MCP and a functions-only
`count`).


## 14. Semantic Search

Giulia embeds module and function descriptions into a vector space for semantic
similarity search.

**Model**: `sentence-transformers/all-MiniLM-L6-v2`, loaded via Bumblebee into an
`Nx.Serving` (`Intelligence.EmbeddingServing`). The model is approximately 90MB and
is the primary reason the monitor node skips this child.

**Indexing**: On every scan, `Intelligence.SemanticIndex` embeds all module
descriptions and function signatures. Vectors are stored in ETS and persisted to
CubDB (L2) for warm restarts.

**Search**: Given a query string, the serving generates an embedding vector. The
SemanticIndex computes cosine similarity against all stored vectors using `Nx.dot`,
then ranks results with `Nx.top_k`.

**Preflight integration**: The `/api/briefing/preflight` endpoint uses semantic
search to match a user's prompt against the skill intents declared across all
sub-routers. The response includes a `suggested_tools` list ranked by cosine
similarity, allowing clients to discover which API endpoints are most relevant to
their current task. Graceful degradation: if EmbeddingServing is unavailable (model
failed to load, or running on monitor node), `suggested_tools` returns an empty list.


## 15. Path Translation

Giulia runs inside Docker but receives file paths from clients on the host machine.
Two modules handle path security and translation.

### PathMapper

`Giulia.Core.PathMapper` translates between host paths and container paths using a
prefix swap strategy.

```
Host:      /srv/code/MyProject/lib/foo.ex
Container: /projects/MyProject/lib/foo.ex

Mapping:   GIULIA_HOST_PROJECTS_PATH="/srv/code"
           Container prefix: /projects
```

The translation:
1. Normalizes Windows backslashes to forward slashes
2. Performs case-insensitive prefix matching for Windows drive letters only
3. Swaps the host prefix with the mapped container prefix

`GIULIA_PATH_MAPPING` adds further prefixes beyond `/projects`, written
`host=container` and separated by `;`. Where several mappings could apply, the
longest prefix wins, and a prefix matches only on a path-segment boundary, so
`/srv/code` claims `/srv/code/app` but never `/srv/codex`.

No host path is compiled into the module: every mapping is supplied by the
environment. One image therefore behaves the same under Docker Desktop on
Windows, OrbStack on macOS, and native Linux, and a difference in behaviour can
only follow from a difference in configuration. Case-insensitivity is confined
to Windows drive-letter prefixes because `/Users` and `/users` are distinct
directories on the Linux filesystem inside the container.

An unmapped path is returned unchanged. `diagnostics/0` reports the active table
and is surfaced on `GET /health`, so a misconfigured mount is visible in a single
request rather than as an empty scan result later.

The reverse translation (`to_host/1`) inverts the same table for responses that
include file paths, so clients see paths they can open locally.

### PathSandbox

`Giulia.Core.PathSandbox` ensures Giulia can only access files under the project
root -- the directory containing `GIULIA.md` (the project constitution). It:

1. Expands the requested path to an absolute path (resolving `..`, symlinks)
2. Verifies the expanded path starts with the sandbox root
3. Rejects any path that escapes containment

This prevents the LLM from requesting reads of `/etc/passwd`, `~/.ssh/config`, or
any file outside the project boundary, regardless of how the path is constructed.


## 16. Visual Dashboards (Build 95, 151, 152, 222–238)

The browser interface is the monitor node's `/ui` (below). The static pages
that preceded it, the Logic Monitor (`/api/monitor`) and the Graph Explorer
(`/api/monitor/graph`), were removed in build 238, once `/ui` covered their
views.

### Request events

Every HTTP request emits a `:telemetry` event, captured by `Monitor.Telemetry`
handlers and pushed to `Monitor.Store`, a rolling 50-event buffer with
subscribers. Events carry a `project` field (extracted from HTTP `?path=`
params via PathMapper), so they can be filtered per project. The buffer is
served as `GET /api/monitor/history` and streamed as Server-Sent Events by
`GET /api/monitor/stream`; the monitor interface's request page reads it over
distribution (`Monitor.Notices`, below).

### Notices and panel data for the monitor interface (Build 222)

The monitor interface planned in the roadmap (item 5) runs on the monitor
node and shows the worker's index. Two modules on the worker side serve it:

- `Monitor.Notices` publishes on `Phoenix.PubSub` (`Giulia.PubSub`, started
  on both nodes; its process groups span the connected nodes).
  `Knowledge.Store` publishes `{:graph_ready, project_path}` once the metric
  cache of a rebuilt graph is filled (so a reader reacting to it does not
  compute the metrics itself while the warm-up runs) and after it restores a
  graph from the L2 cache, and `Monitor.Store` publishes
  `{:monitor_event, event}` for each event it records. Topics carry the
  publishing node (`graph_ready:<node>`, `monitor_events:<node>`): both
  nodes index projects and record their own events, and a subscriber on
  the monitor chooses the worker's.
- `Monitor.Panels` returns the data of one panel per call, for the monitor
  to call on the worker with `:erpc`: `status/1` (index status and graph
  counts, and whether the metric cache of the current graph is filled,
  from `Knowledge.Store.metrics_current?/1`), `neighbourhood/3` (a focus
  module and the modules within a
  depth of 0 to 3 edges, in either direction, leaving out modules whose
  project-relative file starts with an excluded prefix and, unless asked
  for, modules outside the project, such as the `GenServer` behaviour the
  graph holds because project modules implement it), `modules/1` (the
  project's own modules), `module_details/2`
  (details text, heatmap and change-risk entries, this node's runtime hot
  spots for the module) and `analysis/2` (the result of one analysis and
  the modules it names). It reads through `Daemon.Edge` and the
  facades or `Knowledge.Store`, like the REST and MCP surfaces, and each
  read is guarded by `Daemon.Consistency` under the matching endpoint.
  Failures are returned as values (missing path, project not ready,
  module not found, depth out of range, unknown analysis), never raised
  across `:erpc`.

### Projects page (`/ui/projects`, Build 306)

`MonitorWeb.ProjectsLive` lists the worker's project sources (Section 6) and adds,
updates and removes them; since Build 307 it also stores and deletes access
tokens and chooses the one of each project. A typed token is wrapped on arrival,
passed on, and never part of the page's state. The page holds no rule of its own: it calls `Projects.Sources`
on the worker through `MonitorWeb.Remote`, in the background, and shows the answer.
The worker publishes `:sources_changed` (`Monitor.Notices`, topic
`project_sources:<node>`) whenever a source or its state changes; the page then
reads the list again, as it does after a graph-ready notice and every 10 seconds.
When the worker manages no projects the page says so and offers no action. Since Build
318 it saves the list as a link holding the file, and loads one: the upload is sent to
the worker as a dry run, shown, and loaded when confirmed. The known
vulnerabilities of every project the worker knows (`Panels.vulnerabilities/0`) are shown
in both cases; they are read when a graph is ready and one minute after each answer.

### Monitor interface (`/ui`, Build 223)

On the monitor node, `Giulia.MonitorWeb.Endpoint` (Phoenix, Bandit adapter)
takes the place of the plain Bandit endpoint: it serves `/ui`, the LiveView
socket (`/live`) and the page assets, and passes every other path to
`Giulia.Daemon.Endpoint`, so the monitor's REST API is unchanged. Pages and socket
answer only to a known host (`Daemon.KnownHost`, Build 308): `localhost`, an IP
address or a name in `GIULIA_ALLOWED_HOSTS`. The socket's own check compares
`Origin` with `Host`, which DNS rebinding makes agree. Its secrets
(`secret_key_base`, session and LiveView signing salts) are drawn at each
boot; open pages reconnect after a restart. There is no asset build: the
Phoenix and LiveView browser scripts are served from their packages, and
Cytoscape.js is vendored under `priv/static/ui/vendor/`. Every asset
address carries the build number (`?v=<build>`), so an upgraded monitor is
not shown with a browser's cached copies of the previous build's files.

Six pages share a header with a menu, the project choice and, on the
right, the daemon's version and build: `MonitorWeb.MonitorLive` (`/ui`,
the graph page), `MonitorWeb.RequestsLive` (`/ui/requests`, the
worker's request feed, filtered by project and path prefixes),
`MonitorWeb.RuntimeLive` (`/ui/runtime`: the worker's pulse, alerts, a
trend of memory, processes and run queue, and top processes; the burst
profiles; the monitor's phase and observation sessions, started and
stopped from a form, with the running observation's last 20 samples
(memory, processes, run queue, reductions per second, ETS, trend and
hottest processes) and the finished observations, each opening its
profile; read every 5 s in the background, from this node's
`Runtime.Collector`, `Runtime.Monitor` and `Runtime.Observer`, and from
the worker with `Runtime.Inspector` and `Runtime.IngestStore`), `MonitorWeb.StorageLive`
(`/ui/storage`: on demand, for a project ready on the worker, the L2 Merkle
check, L1 against L2, L1 against L3 and the L2 compaction, optionally with
ArcadeDB pruning, through `Monitor.Storage`; compaction is confirmed in the
browser first) and `MonitorWeb.ConfigLive` (`/ui/config`, the configuration files: the
version in use of each, and one file edited as a draft, in a form built
from the file by `Config.Form` or as JSON text; checks and saving go to
`Config.Editor` on the worker, and the change is applied on the worker
and on the monitor; see Section 5). Both read
the worker through `MonitorWeb.Remote`: the worker node is
`Runtime.AutoConnect.target_node/0` (the local node when the daemon runs
standalone), every read is one `:erpc` call, and an unreachable worker is
shown as an error in the panel. Choosing a project shows it at once,
clears the previous graph and says the graph is loading; its status,
modules, focus neighbourhood and focus details are read in one
background task, whose result is dropped if another project or a focus
was chosen meanwhile. The graph page subscribes to the worker's
graph-ready notices: any notice reads the project list again (a project
scanned elsewhere appears without a reload); one for the project shown
reads status, graph and the current analysis again; a page opened before
the project was ready chooses its focus then. Its status is also read every 10 s in the
background; if the page still waits for the project and that status shows
the metrics ready (a notice missed), the page reloads as on a notice. A
project ready whose metrics are still being computed is shown as such. A project not
ready is shown as a passing state, not an error, and a completed scan as
such. Calls to the worker wait up to 60 s: a page opened right after a
rebuild may find the worker still computing the metrics it reads.

Phase 1 panels: project status, request feed, graph canvas, module details
and analysis lists. The status panel also lists the project's recent scans
(`Indexer.scan_history/1`), refreshed with the status, and the external-tool
output ingested for it (tool, findings, time; `Enrichment.Reader.ingests/1`).
The module details panel lists the findings of Credo, Dialyzer, Sobelow and
the coverage report on the module and its functions, errors first, with a
count per severity. The supervision
tree panel shows the project's static supervision tree as
`GET /api/knowledge/supervision` serves it (strategy, restart type other than
`permanent`, dynamic, conditional and unresolved children), read in the
background once per graph; a project module in it focuses the graph. The canvas is a client hook (`phx-update="ignore"`) that
owns a Cytoscape instance. It opens on a focus module and its neighbours to
the chosen depth; a click on a module spreads its neighbours around it and
dims the rest (a second click restores them); a double-click adds a module's
neighbours; test paths (or
any project-relative prefixes) and modules outside the project are left
out unless asked for; modules can be grouped by name prefix, a group
opening on click. Filters act on the modules already loaded, without a new
read: edge kinds (the label up to its first `:`, so `calls:xref` is a
`calls` edge), a minimum fan-in and fan-out, and a cap on the modules drawn
(300 by default, highest heatmap scores first); the focus and the selected
module pass every filter, and the page reports how many loaded modules it
leaves out. `MonitorWeb.GraphView` draws the view
(filters, grouping, edges following their ends) and computes the patch from what the
browser holds: per viewer the server keeps the modules and edges loaded and
the elements sent, and pushes only elements added or changed and the ids
removed, also after a rescan. One analysis at a time highlights its modules.
Unresolved calls take seconds to compute, so they are read once per graph
in the background and shown per module from that result.


## 17. Correctness-Floor Invariants

Giulia enforces cross-store sync and extraction-output stability through three
test-surface layers that ship alongside the code. Each catches a different
class of regression that property-style or example-style tests miss on their
own.

### L1↔L2↔L3 Verifier Endpoints

`Giulia.Persistence.Verifier` and `Giulia.Storage.Arcade.Verifier` implement
round-trip integrity checks between the three storage tiers. They're exposed
both as HTTP endpoints for live-daemon use and as mix-test jobs for CI:

- `GET /api/knowledge/verify_l2?path=...&check=all` — L1 ETS ↔ L2 CubDB
  round-trip for graph, AST, and metric caches. Vertex-set parity, edge-count
  parity, and stratified sample identity per payload.
- `GET /api/knowledge/verify_l3?path=...&sample_per_bucket=N` — L1 → L3
  ArcadeDB CALLS. Stratified sample across `:via` buckets (`:direct`,
  `:alias_resolved`, `:erlang_atom`, `:local`, `:import`) plus a `?`/`!` orthogonal
  cross-cut, and total-count parity.
- `test/giulia/persistence/verifier_test.exs` (16 tests) and
  `test/giulia/storage/arcade/verifier_test.exs` (4 tests) drive the same
  verifier functions from mix test, with both happy-path assertions and
  drift-detection cases (deliberately corrupted L2/L3 state that the
  verifier must classify correctly).

### Filter-Accountability Regression Tests

For every filter predicate in a cross-store pipeline, both sides are tested:
**drop-side fixtures** parametric over the filter's criteria, AND
**pass-through fixtures** strictly larger than the drop set. Pass-through is
what catches silent over-match — a predicate that rejects more than it claims
to. Applied to four surfaces, this pattern caught 11 distinct silent-over-match
bugs on first run (`Indexer.ignored?/1` multi-segment dir, `ToolSchema.mcp_
compatible?/1` `/stream` substring, `Conventions.check_try_rescue_flow_control/
3` source-text `String.contains?`, `Topology.fuzzy_score/2` empty-needle
`String.contains?(_, "") == true`).

### Property Tests + Golden Fixtures

`StreamData` properties cover the pure-function layer: `Knowledge.Builder.
build_graph/1` (determinism, module vertex parity, function vertex coverage,
label sanity), `Topology.fuzzy_score/2` (bounded tier set, empty-needle
absorbent, reflexive 100), `Conventions.walk_ast/3` (determinism, no-crash on
generated Elixir, violations well-formed), and the extraction passes
themselves (module/function shape, per-module attribution).

Golden fixtures in `test/fixtures/extraction/` freeze the full `file_info`
output from `Processor.analyze/2` for six curated source cases (predicate/
bang names, default args, moduledoc variants, framework callbacks, protocols
+ defimpl, nested modules, macros + guards). Any drift in extraction output
produces a visible diff against the frozen `.expected.exs` that the reviewer
must ratify. Regeneration: `GOLDEN_UPDATE=1 mix test test/giulia/ast/golden_
fixtures_test.exs`.


## 18. Known Blind Spots

Static analysis cannot see everything that happens at runtime. The
12-pass builder + the dispatch-patterns config close most of the gap;
this section names what remains, deliberately, so consumers know where
"this looks dead" is a tool limitation rather than a real finding.

### What the AST passes structurally cannot resolve

| Pattern | Example | Why it's invisible | Mitigation |
|---|---|---|---|
| Variable-bound module dispatch | `mod = pick_provider(); mod.run(args)` | The callee module is a runtime value, not a literal `__aliases__` AST node | Out of scope — the call graph cannot be sound here |
| `Module.concat/1,2` runtime construction | `apply(Module.concat([prefix, suffix]), :run, [])` | The atom is composed at runtime from arbitrary inputs | Out of scope |
| Telemetry handler attachment | `:telemetry.attach(:id, [:event], &Mod.fn/4, _)` | Captures are stored in `:telemetry`'s ETS table at runtime; the static walker sees the `&Mod.fn/4` capture (Pass 10 picks it up as `:capture_ref`) but not the activation site | Pass 10 covers the capture; activation invisible by design |
| Mox / dynamic mocks | `Mox.defmock(MockedX, for: X); MockedX.fn()` | Mock modules are created at runtime by the test code, only exist in `:test` env, and are routed via Mox at runtime; there is no `defmodule` to resolve them to | The `:test_only` category surfaces residuals when a function is referenced from tests but called nowhere else |
| `apply/2,3` with a computed atom argument | `apply(@modules, mod, args)` | Pass 10 handles literal `apply(M, :f, [_, _])` but not when `M` is a variable | Out of scope — covered by `library_public_api` / `genuine` classification when residuals surface |
| Macro-injected calls outside known behaviours | A library's `__using__/1` injects `def x, do: ...` plus calls into another library not in `MacroMap` | The injected definition isn't in the source AST; the call site is also injected | `priv/config/dispatch_invariants.json` (`known_behaviour_callbacks`) covers ~24 stdlib/ecosystem behaviours; library-specific macros need a project-side `@dead_code_ignore` or a `dispatch_patterns.json` entry |
| Imports that depend on the `use` option | `use MyAppWeb, :live_view` expands only the `live_view` quote, but every quote of `MyAppWeb` is read | Which quote a `use` expands is decided by the macro at compile time | All quoted imports of the used module count: a function can be counted as reached through an import its caller never gets (never reported dead wrongly, possibly missed) |
| Runtime-registered routes | `Phoenix.Router` macros are AST-visible (Pass 9 covers them); custom routers building routes from a config map at boot time are not | The route table is data computed at runtime | Out of scope; manual `dispatch_patterns.json` entry if the project uses one |

### Supervision topology (Pass 12)

| Pattern | Example | Why it's invisible | Mitigation |
|---|---|---|---|
| DynamicSupervisor children | `DynamicSupervisor.start_child(sup, spec)` | Children are started at runtime, never declared | Supervisor vertex emitted with `dynamic: true`; an empty child list here is correct, not unresolved |
| Child list built by a function call, comprehension or config | `Supervisor.start_link(List.flatten(children), opts)` — Plausible's actual shape | Outside the bounded resolution: single-assignment variables, literal lists, `++`, `Enum.concat/2`, `[child \| list]` and `Enum.map(list, &helper/1)` in the enclosing function; child specs through a one-clause function of the same module, or `Mod.child_spec(args)` | Supervisor emitted with `children_unresolved: true` — an explicit gap, surfaced on the supervisor node in `/api/knowledge/supervision`, beside the children that were read. A partial list presented as complete would become a false negative in every check reasoning over the tree |
| Children of external supervisors | `{Registry, …}`, `{Bandit, …}` | Defined in dependency source, outside the scanned project | Vertex emitted with `external: true`; the tree stops there rather than descending into deps |
| Registry-based via-tuples | `{:via, Registry, {R, id}}` | Process identity is runtime data | Module-level resolution only; dependent checks carry a confidence flag |
| Process identity vs module identity | one module started N times | A module started repeatedly is one vertex | `cross_process_call_cycle` reports `high` confidence only when every endpoint is a `name: __MODULE__` singleton, `medium` otherwise |

### How residuals get classified

After detection, every dead-code candidate is routed through
`Giulia.Knowledge.DeadCodeClassifier`. Categories in precedence order:

1. **`:test_only`** — referenced from `*_test.exs` files only: the
   function is reachable from tests but unreached from production code.
2. **`:library_public_api`** — `def` (public, not `defp`) on a project
   whose `mix.exs` has no `application/0 :mod` entry (i.e. a library,
   not an OTP app). Public functions in a library are exported for
   downstream consumers the analyzer cannot see.
3. **`:genuine`** — none of the above. Most likely real dead code.
4. **`:uncategorized`** — reserved. Future signals (variable-bound
   dispatch detectors, etc.) can land additively.

The `?relevance=high|medium|all` filter (v0.3.8+) on `/api/knowledge/dead_code`
maps directly: `high` = `:genuine` only; `medium` = `:genuine + :uncategorized`
(matches the `actionable` rollup); `all` = unfiltered.

### Canonical residual baseline (2026-04-29)

Reference points captured during the empirical-refactor loop. These
are the residuals the tool considers irreducible against well-known
codebases — useful as smoke-test signal that a new detector pass
hasn't regressed:

| Codebase | Residuals | Categorized as |
|---|---|---|
| Plausible CE (analytics-master) | 3 | 2 true positives + 1 SiteEncrypt accept |
| AlexClaw | 0 | — |
| Plug 1.19.1 | 1 | 1 `:library_public_api` |
| Bandit 1.10.4 | 2 | 2 `:library_public_api` |

A new detector or scoring change that moves these numbers warrants a
slice-skeptical sanity check (per the empirical-refactor loop in
`GIULIA.md`) before being declared an improvement.

### Project-side escape hatches

- **`@dead_code_ignore true`** module attribute — opt-out for an entire
  module, used when the static analyzer demonstrably cannot resolve a
  project-specific runtime dispatch pattern. Used sparingly — the
  default is to extend `dispatch_patterns.json` with a universal pattern
  rather than per-module suppression. The analyzer reads the attribute
  from source, so nothing reads it at compile time; register it as
  persisted to avoid the compiler's unused-attribute warning:

      Module.register_attribute(__MODULE__, :dead_code_ignore, persist: true)
      @dead_code_ignore true
- **`?suppress=rule:Mod1,Mod2;rule2:Mod3`** on `/api/knowledge/conventions` —
  per-rule per-module suppression for conventions that legitimately
  don't apply (e.g. `process_dictionary:Auth.Context` for code that
  has documented reasons to use it).
- **`GIULIA.md`** in the project root — the project constitution. Used
  by the indexer for project-root detection and as a free-form notes
  surface for human/agent context that doesn't fit any of the above.


## Document History

One-line per release listing what changed in this document. The codebase
itself is the source of truth; this is a navigation aid for readers
returning after a few releases.

| Doc version | Date | Highlights |
|---|---|---|
| Build 259 (unreleased after v0.4.0) | 2026-12-18 | Enrichment ingest refused (409) until the project is indexed; `Enrichment.Ingest.validate/3` (Section 7). |
| Build 261 (unreleased after v0.4.0) | 2026-12-21 | Dead code: functions marked `@impl` (extractor `impl: true`) and the Phoenix `render_errors` / layout-tuple dispatch patterns are not reported. |
| Build 262 (unreleased after v0.4.0) | 2026-12-21 | `struct_lifecycle` credits `%__MODULE__{}` and every struct to its enclosing module; `extract_structs/1` names nested modules in full. |
| Build 263 (unreleased after v0.4.0) | 2026-12-21 | An enrichment ingest drops `dead_code` from the L2 metrics cache as well as from L1 (Section 7). |
| Build 299 (unreleased after v0.4.0) | 2026-12-24 | Dead-code detection resolves the module names in `.heex` templates through the aliases of the module the template is bound to. |
| Build 300 (unreleased after v0.4.0) | 2026-12-24 | The compile of an analysed project stores the calls the compiler resolved (`Compiled.Records`, `Compiled.BeamReader`); not used by any analysis (Section 6). |
| Build 301 (unreleased after v0.4.0) | 2026-12-24 | `Compiled.Edges` and `Compiled.Comparison`: temporary comparison of the graph with the one the call records give (Section 6). |
| Build 302 (unreleased after v0.4.0) | 2026-12-24 | `Compiled.Comparison` counts edges without a resolved call as inferred and compares dev by default (Section 6). |
| Build 303 (unreleased after v0.4.0) | 2026-12-24 | `Compiled.Comparison` counts modules nothing starts and names that occur only as an atom apart; `Compiled.CallbackCheck` checks callback edges against the loaded modules (Section 6). |
| Build 304 (unreleased after v0.4.0) | 2026-12-24 | The build folder of each analysed project has a parent folder of its own, so compiles of different projects no longer disturb each other (Section 6). |
| Build 305 (unreleased after v0.4.0) | 2026-12-24 | Project sources: `Projects.Sources` clones, updates and scans listed GitHub repositories (Sections 3, 6, 13); off unless `GIULIA_MANAGED_PROJECTS=true`. |
| Build 306 (unreleased after v0.4.0) | 2026-12-24 | Monitor interface: projects page `/ui/projects` (`ProjectsLive`), following the worker's `:sources_changed` notices (Section 16). |
| Build 307 (unreleased after v0.4.0) | 2026-12-24 | Private repositories: token file `git_credentials.json` (`Projects.Credentials`), `/api/projects/credentials`, state `access_refused`, token part of the projects page (Sections 6, 13, 16). |
| Build 308 (unreleased after v0.4.0) | 2026-12-24 | `Daemon.KnownHost`: the monitor interface and the project and token endpoints refuse unknown host names (Sections 13, 16). |
| Build 309 / v0.5.0 | 2026-12-24 | Release of builds 250 to 308. |
| Build 310 (unreleased after v0.5.0) | 2026-12-28 | `Advisories`: the OSV dump of the Hex ecosystem, the lock file reader and the matcher (Sections 3, 6). |
| Build 311 (unreleased after v0.5.0) | 2026-12-28 | `GET /api/knowledge/dependency_audit`: status, coverage, path dependencies from `mix.exs`; a refused advisory dump can be accepted by its ETag (Section 6). |
| Build 314 (unreleased after v0.5.0) | 2026-12-28 | Known vulnerabilities in one line (`Advisories.summary/3`): in the architect brief and, for each project the worker knows, on the projects page (Section 6) |
| Build 315 (unreleased after v0.5.0) | 2026-12-28 | Call records version 4: lines only where they hold what brings the reference in, places in templates, hashes of templates and external resources, structs in types (Section 6) |
| Build 320 (unreleased after v0.5.0) | 2027-01-01 | `AST.BodyFingerprint` records a fingerprint of each `def` and `defp` when its file is parsed (AST cache schema 14), and `Knowledge.CodeCopies` groups them. The temporary `Compiled.Edges`, `Compiled.Comparison` and `Compiled.CallbackCheck` are removed; the call records stay, for `Advisories.Usage`. Sections 4, 5, 6, 8 and 13. |
| Build 319 (unreleased after v0.5.0) | 2026-12-31 | `CallSites` follows calls on attributes, before a field and in function heads, and counts tracked files outside the index; `Supervision` reads child specs built by functions of the module; `pre_impact_check` lists test callers. Sections 8 and 18. |
| Build 318 (unreleased after v0.5.0) | 2026-12-30 | The list of project sources can be saved and loaded, and a source paused, over REST and on the projects page; removing a source with its files deletes its compiled files too (Sections 6, 13, 16) |
| Build 317 (unreleased after v0.5.0) | 2026-12-30 | Builder pass 16: test blocks are callers in the graph (Section 8) |
| Build 316 (unreleased after v0.5.0) | 2026-12-29 | Call records version 5: a line names a reference only by a whole word, and never where a module starts (Section 6) |
| Build 313 (unreleased after v0.5.0) | 2026-12-28 | Call records version 3: a reference from a `quote location: :keep` has the line of the file being compiled, not of the file with the macro (Section 6) |
| Build 312 (unreleased after v0.5.0) | 2026-12-28 | `used_by` and `required_by` for each advisory found; call records version 2 hold the hash of `mix.lock` (Section 6). |
| Build 298 (unreleased after v0.4.0) | 2026-12-24 | Pass 13: the `body_reader:` option of a plug gets an edge (`:body_reader`) to the function it names; dead-code detection reads it. |
| Build 297 (unreleased after v0.4.0) | 2026-12-24 | Pass 10: `:logger.add_handler` gets edges (`:logger_handler`) to the handler callbacks of the module it names; dead-code detection reads them. |
| Build 296 (unreleased after v0.4.0) | 2026-12-24 | `dispatch_patterns.json`: release scripts in the project root, and `eval "Mod.fun()"` with quotes and parentheses, name functions in use. |
| Build 295 (unreleased after v0.4.0) | 2026-12-24 | Pass 13: `live_dashboard` with `metrics:` gets an edge (`:live_dashboard`) to the metrics function; dead-code detection reads it. |
| Build 294 (unreleased after v0.4.0) | 2026-12-23 | Pass 15: `render(conn, :name)` in a controller gets edges to its view modules (`:view_render`), read by dead-code detection. |
| Build 293 (unreleased after v0.4.0) | 2026-12-23 | Pass 13: plugs in `pipe_through` and mount hooks (`:on_mount`) get edges from the module; dead-code detection reads the plug and hook edges. |
| Build 292 (unreleased after v0.4.0) | 2026-12-23 | The code digest covers every module the graph and the metrics are computed with (32 code-tier modules, Section 4). |
| Build 291 (unreleased after v0.4.0) | 2026-12-23 | Cached metrics: the source trees are read and parsed once and shared by heatmap, change risk, god modules, dead code and coupling. |
| Build 290 (unreleased after v0.4.0) | 2026-12-23 | Graph build: each file is read and parsed once (`AST.SourceTree`) and shared by all passes. |
| Build 289 (unreleased after v0.4.0) | 2026-12-23 | Cognitive complexity counts the `rescue`, `catch`, `else` and `after` sections of a function; cache schema version 13. |
| Build 288 (unreleased after v0.4.0) | 2026-12-23 | L3: the complexity-drift, coupling-drift and hotspot analyses, described here but never run, are removed with the `Insight` type. The section states what the history holds. |
| Build 287 (unreleased after v0.4.0) | 2026-12-23 | Pass 14: functions injected by a project `__using__` get their call edges from the using module (`:injected_def`). |
| Build 286 (unreleased after v0.4.0) | 2026-12-23 | Passes 9 and 13: plugs named in routes (`to: Mod`, `forward`) get edges from the router. |
| Build 285 (unreleased after v0.4.0) | 2026-12-23 | Cognitive complexity counts nested blocks and all clauses of a function; cache schema version 12. |
| Build 284 (unreleased after v0.4.0) | 2026-12-23 | Section 4, L3: snapshots store the metrics of modules and functions, which were 0 in every row. |
| Build 283 (unreleased after v0.4.0) | 2026-12-23 | Pass 13: `plug Mod` gets edges from the module to `Mod.init/1` and `Mod.call/2` (`:module_plug`). |
| Build 282 (unreleased after v0.4.0) | 2026-12-23 | Pass 13: `plug :name` gets an edge from the module to `name/2` (`:function_plug`). |
| Build 281 (unreleased after v0.4.0) | 2026-12-23 | Pass 4: `raise Mod` and `reraise Mod` get a call edge to `Mod.exception/1`. The lexical scope of passes 4, 10, 11 and 13 knows a nested module by its short name. |
| Build 280 (unreleased after v0.4.0) | 2026-12-23 | Pass 13: calls in `Plug.Router` route bodies get edges from the router module (`:route_body`). |
| Build 279 (unreleased after v0.4.0) | 2026-12-23 | Hubs, out-degree, fan-out, `dependencies` and `dep_out` leave out the functions a module dispatches to (`Topology.dependency_targets/2`). |
| Build 278 (unreleased after v0.4.0) | 2026-12-23 | `pre_impact_check` reports callers that are modules (router, behaviour and protocol dispatch edges). |
| Build 276 (unreleased after v0.4.0) | 2026-12-22 | Pass 5 adds defdelegate `:depends_on` edges before promotion, so they reach L3 again. |
| Build 275 (unreleased after v0.4.0) | 2026-12-22 | Each graph build logs how many `~H` template expressions did not parse. |
| Build 274 (unreleased after v0.4.0) | 2026-12-22 | Pass 4 reads calls in inline `~H` templates (components and `{expr}`). |
| Build 273 (unreleased after v0.4.0) | 2026-12-22 | Calls in default-argument values are credited to the shorter arities that evaluate them. |
| Build 272 (unreleased after v0.4.0) | 2026-12-22 | Pass 4 gives each `defdelegate` an edge to its target, honouring `as:`. |
| Build 270 (unreleased after v0.4.0) | 2026-12-22 | Passes 4 and 11 count the piped value of `x \|> f(a)` as an argument; pass 4 resolves `__MODULE__.f(...)`. |
| Build 268 (unreleased after v0.4.0) | 2026-12-22 | Pass 4 records local captures `&name/N` (`:capture_ref`) and links each shorter arity of a function with default arguments to its full arity. |
| Build 267 (unreleased after v0.4.0) | 2026-12-22 | Passes 4, 10 and 11 attribute the calls of a guarded `def`/`defp` clause to that function; they were credited to a `when/2` that is no vertex and dropped. |
| Build 264 (unreleased after v0.4.0) | 2026-12-21 | Findings carry the tool's `file`; `source_digest_at_run` is its MD5 at ingest; `tool_version` comes from the project's `mix.lock` for every tool. |
| Build 258 (unreleased after v0.4.0) | 2026-12-18 | Credo findings resolve to functions through `Enrichment.FunctionIndex` (Section 7). |
| Build 257 (unreleased after v0.4.0) | 2026-12-18 | Monitor interface: version and build in the page header (Section 16). |
| Build 256 (unreleased after v0.4.0) | 2026-12-18 | External-tool findings in the monitor (module details, status panel); `Enrichment.Reader.ingests/1` and `fetch_for_module_and_functions/2`; ingest time and counts per check in the Writer's sentinel (Sections 7, 16). |
| Build 255 (unreleased after v0.4.0) | 2026-12-18 | Coverage enrichment source (ExCoveralls JSON, per-function findings); fifteen code-tier modules in the digest (Sections 4, 7). |
| Build 254 (unreleased after v0.4.0) | 2026-12-18 | Sobelow enrichment source and `Enrichment.FunctionIndex`; fourteen code-tier modules in the digest (Sections 4, 7). |
| Build 253 (unreleased after v0.4.0) | 2026-12-18 | Dead-code detection counts calls in inline `~H` templates, `as:` aliases, calls through imports (`Knowledge.ModuleImports`, explicit and `use`-injected), function plugs, `__using__` and `__before_compile__`; `.heex` templates bound by the `embed_templates` folder convention; twelve code-tier modules in the digest (Sections 4, 8, 18). |
| Build 252 (unreleased after v0.4.0) | 2026-12-18 | Warm restore also restores the cached embedding vectors (Section 4, WarmRestore). |
| Build 251 (unreleased after v0.4.0) | 2026-12-18 | Index freshness: an expired report is answered while a new check runs in the background, requests without a report share one check, and the live re-index poller's check updates the report (Section 6, Index Freshness). |
| Build 249 / v0.4.0 | 2026-12-17 | Monitor graph page: a chosen project is shown at once with a loading message and read in the background, a stale read is dropped, and graph-ready notices refresh the project list (Section 16). |
| Builds 244–248 (v0.4.0) | 2026-12-17 | Local-chat subsystem removed: `inference/`, `provider/`, `tools/`, `prompt/`, `structured_output`, the CLI client, their boot children (Tier 3 gone; four tiers), the command, approval and transaction endpoints and the deprecation section of Section 18. Code search, template and test references moved to `Context.SearchCode` and `Knowledge.*`. `Monitor.Telemetry` records HTTP events only (248). Counts: 82 REST endpoints, 76 skills, 75 MCP tools, 7 sub-routers (Sections 1, 2, 3, 10, 12, 13, 18). |
| Build 243 / v0.3.17 | 2026-12-17 | A burst needs two capture samples above the baseline to produce a profile; the monitor's `profiles_count` counts the saved profiles (Section 6). |
| Build 242 (unreleased after v0.3.16) | 2026-12-17 | The runtime page shows the running observation's samples and the finished observations; observation samples report reductions per second (Section 16). |
| Build 240 (unreleased after v0.3.16) | 2026-12-17 | Burst detection waits for six idle samples before it can detect a burst, and a capture ends after 240 samples, then learns its baseline again (Section 6). |
| Build 239 (unreleased after v0.3.16) | 2026-12-17 | Burst detection compares reductions per second, read from the pulse's new `beam.reductions` total; before, the pulse had no reductions and no burst was ever detected (Section 6). |
| Build 238 / v0.3.16 | 2026-12-16 | Static pages `/api/monitor` and `/api/monitor/graph` removed; Section 16 describes the request events and the monitor interface; endpoint counts 91 REST, 81 skills, 80 MCP tools (Sections 1, 2, 10, 12, 16). |
| Build 237 (unreleased after v0.3.15) | 2026-12-16 | Monitor interface: storage page `/ui/storage` (`StorageLive`, `Monitor.Storage`) (Section 16). |
| Build 236 (unreleased after v0.3.15) | 2026-12-16 | Monitor interface: runtime page `/ui/runtime` (`RuntimeLive`): worker health, burst profiles, connection and observation (Section 16). |
| Build 235 (unreleased after v0.3.15) | 2026-12-16 | Monitor interface: supervision tree panel (`Monitor.Panels.supervision/1`) (Section 16). |
| Build 234 (unreleased after v0.3.15) | 2026-12-16 | Scan history per project (`Context.ScanLog`, `Indexer.scan_history/1`), shown in the monitor interface's status panel (Sections 6, 16). |
| Build 233 (unreleased after v0.3.15) | 2026-12-16 | Monitor interface: graph filters by edge kind, minimum fan-in and fan-out, and node cap (Section 16). |
| Build 232 (unreleased after v0.3.15) | 2026-12-16 | Monitor interface: configuration page `/ui/config` (`ConfigLive`); `Config.JsonText` and `Config.Form` edit a file's values in place in its text (Sections 5, 16). |
| Build 230 (unreleased after v0.3.15) | 2026-12-16 | Local configuration overrides (`GIULIA_CONFIG_DIR`, `Config.Files`) and their editing and live application (`Config.Editor`; `Knowledge.Store.recompute_metrics/0`, `Context.LiveReindex.reload/1`) (Section 5). |
| Build 229 (unreleased after v0.3.15) | 2026-12-16 | Monitor interface: request feed on its own page (`/ui/requests`, `RequestsLive`) with a header menu; status read in the background with recovery on a missed notice; `Knowledge.Store.metrics_current?/1` (Section 16). |
| Build 227 (unreleased after v0.3.15) | 2026-12-16 | Graph-ready notice after a rebuild sent once the metric cache is filled; monitor interface waits up to 60 s for the worker and recovers a page opened before the scan (Section 16). |
| Build 224 (unreleased after v0.3.15) | 2026-12-16 | Monitor interface: a click on a module spreads its neighbours and dims the rest (Section 16). |
| Build 223 (unreleased after v0.3.15) | 2026-12-16 | Monitor interface (`/ui`, Phoenix LiveView) on the monitor node: `MonitorWeb.Endpoint` replaces the monitor's plain Bandit endpoint and passes the REST API through (Sections 2, 3, 16). |
| Build 222 (unreleased after v0.3.15) | 2026-12-16 | `Phoenix.PubSub` (`Giulia.PubSub`) in Tier 1 (Section 3). Graph-ready and monitor-event notices across worker and monitor (`Monitor.Notices`), and the panel data of the monitor interface (`Monitor.Panels`) (Section 16). |
| Build 221 (unreleased after v0.3.15) | 2026-12-15 | Toolchain alignment: the project's declared Elixir/OTP versions compared with the daemon's, in the index status and the `undefined_calls` notes (Section 6). |
| Build 219 (unreleased after v0.3.15) | 2026-12-15 | Compile lock records its owner (node name and boot token): a node restarted mid-compile takes over its own lock at once (Section 6, Scan Lifecycle). The consistency guard applies only to ready projects, so status and other non-gated endpoints answer during a scan (Section 6, Consistent Answers). |
| Build 214 (unreleased after v0.3.15) | 2026-12-15 | Live re-indexing: `Context.LiveReindex` polls active projects and requests a refresh once their changed files stop changing (Section 3 Tier 1, Section 5, Section 6 Index Freshness); `priv/config/live_reindex.json`. |
| Build 213 (unreleased after v0.3.15) | 2026-12-15 | Refresh: a non-forced scan of an indexed project re-indexes the changed files in the background and writes the result in one change of the index generation; the project keeps answering (Section 6, Scan Lifecycle and Index Freshness). |
| Build 212 (unreleased after v0.3.15) | 2026-12-15 | Index generation and the consistency guard: answers that read a project's index come from one consistent index (Section 6, Consistent Answers; Section 12); metric caches carry the version of their graph (Section 4). |
| Build 211 (unreleased after v0.3.15) | 2026-12-15 | The monitor runs no L3 processes and sends no snapshot notices (Sections 3 and 4); MCP starts only with a non-empty `GIULIA_MCP_KEY`, and the compose file no longer sets one. |
| Build 210 / v0.3.15 | 2026-12-15 | A file's fingerprint (modification time, content hash, new read time) is taken from the bytes parsed; freshness applies the racily-clean rule; files found deleted leave L1, L2 and the graph on any scan (Sections 4 and 6). L2 schema 11. |
| Build 209 (unreleased after v0.3.14) | 2026-12-15 | The xref compile leaves the analysed project's `mix.lock` as it found it; worker and monitor take turns compiling the same project (Section 6). |
| Build 208 (unreleased after v0.3.14) | 2026-12-15 | `GET /api/discovery/docs` and the `discovery_docs` MCP tool serve the client documentation (`SKILL.md`, `REPORT_RULES.md`) embedded at compile time by `Intelligence.BundledDocs`, with SHA-256 hashes for drift checks. Counts: 93 endpoints, 83 skills, 80 MCP tools, discovery router 5 routes. |
| Build 206 (unreleased after v0.3.14) | 2026-12-14 | Audit against the code. Corrected: endpoint count (92), MCP tool count (79 of 82 skills), knowledge router (31 routes) and core routes (11), builder pass count (12), configuration files (7, adding `enrichment_sources.json` and `otp_checks.json`; `test` is a scan root), L1 metric caches live in ETS, per-role L2 cache folders, Loader staleness (modification time, then content hash), L2 compatibility rule (schema change or downgrade only), Tier 1 children (`EtsKeeper`, `Context.Freshness`), knowledge module table (`Otp`, `Supervision`, `DeadCodeClassifier`, `Facade`), verifier test count, the test-scanning statements in Section 18. Added: Scan Lifecycle and Index Freshness (Section 6); WarmRestore loads ASTs before reporting a project ready, passes changed files to its scan and leaves a running scan alone; a project dropped by a code-digest change is rebuilt on its first request; monitor BOOT waits on its own project and proceeds on `failed`/`empty`; undefined calls: compiled-route freshness by compile start time, dependency modules read from source, dependency-macro arguments unverified; freshness header and MCP `_meta`. |
| Build 191 / v0.3.14 | 2026-12-14 | MCP library 2.2; xref compile outcome in the index status; per-project, per-node deps and build folders for the xref compile; deterministic Merkle leaf hashes. |
| Builds 179–187 / v0.3.12–v0.3.13 | 2026-12-11 | `call_sites` matches local and imported calls; `module_details` names behaviours and implementers; `Persistence.Store` returns `{:error, _}` when a cache directory cannot be created; dead code covers functions with arguments. |
| Build 178 / v0.3.11 | 2026-12-07 | `Knowledge.CallSites` (`GET /api/knowledge/call_sites`): call sites of any remote function with argument resolution. |
| Build 176 / v0.3.10 | 2026-12-07 | `Knowledge.UndefinedCalls` added to the knowledge module table (`GET /api/knowledge/undefined_calls`). Builder passes 4, 10 and 11 resolve names through `AST.LexicalScope` (`as:` aliases, per-module scope, imports with `only:`/`except:`). Target projects compile with `MIX_ENV=test`. |
| Build 164 / v0.3.8 | 2026-06-09 | Plug-collaudo bug-fix round (3 fixes). Conventions attribution: extracted `Context.LineResolver` (line→function→module) shared by the conventions analyzer and the Credo correlator, fixing multi-module files that mis-attributed every finding to the file's first module. Enrichment `payload_path`: project-relative paths (`tmp/credo.json`) now resolve against the project dir, matching the documented contract. `dead_code` cache: invalidated on enrichment ingest via a telemetry handler (`[:giulia, :enrichment, :ingest]` → `Knowledge.Store`) — a direct call would close a 139-module dependency cycle. Report Stage 7 existence check switched from a shape test to the positive `tools_ingested != []` signal (aligned with Section 10). |
| Build 163 / v0.3.8 | 2026-06-08 | New **Edge / Facade layer** subsection (Section 13) + request-flow diagram updated: the MCP-thin-proxy refactor introduced `Daemon.Edge` (shared resolution + scan-readiness) and per-domain `Knowledge.Facade` / `Search.Facade` (coercion, defaults, response shape) so REST and MCP route through one contract instead of re-implementing it. Closed REST/MCP divergences (MCP gained scan-readiness + embedding-availability signals; `search/semantic` converged on one canonical shape + total `count`; `schema_version` single-sourced). Build 162: `@skill` params migrated to structured maps (discovery/MCP-inputSchema metadata). |
| Build 161 / v0.3.8 | 2026-04-29 | Configuration surface table grew to 5 entries (`dispatch_invariants.json`, `relevance.json` added). Section 5 split: `External Tool Enrichment`, `Knowledge Graph`, `Intelligence Layer`, `MCP Layer`, and `Runtime Layer` promoted from H3 to H2. New `Configuration Surface` H2 (lifted from a Section 4 subsection with brief design-philosophy framing). New `Known Blind Spots` H2 listing what the AST passes structurally cannot see and the residual taxonomy. Consolidator framing corrected: doc now acknowledges it was a skeleton until v0.3.7. The 3 non-MCP-compatible endpoints named inline. **Inference / local-chat subsystem (TIER 3, OODA-loop pipeline, `POST /api/command`, write-tools, LLM provider tree) marked deprecated** — canonical LLM integration is now external clients calling Giulia over MCP / REST. Removal scheduled for v0.4.0. |
| Build 160 / v0.3.7 | 2026-04-29 | Doc baseline alongside the 2026-04-29 trio (orchestration lift, self-scan SIGSEGV fix, verifier parity). |

