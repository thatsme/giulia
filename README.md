# Giulia

> **Build 308** · v0.4.0 and later unreleased builds (see `[Unreleased]` in [CHANGELOG.md](CHANGELOG.md)) · 2026-12-24 · **Status**: pre-1.0 — APIs may break between minor releases until v1.0.

![Giulia monitor interface: page menu, project status with the recent scans opened, dependency graph with edge-kind and fan-in/fan-out filters, and module details with the index details opened](docs/screenshot/new_monitor_04.png)

> **Giulia is the eyes, not the brain.** It analyzes your codebase and serves structured data over REST and MCP. Your LLM client — anything that speaks REST or MCP — is the reasoner. Giulia never calls an LLM and never edits your source. It acts on its own in one case, only when enabled: the GitHub clones it manages, which it creates, updates, resets to the pushed commit and scans on a schedule. In every other project folder it writes only its own cache (`.giulia/cache/`); the `mix deps.get` of its xref compile can rewrite `mix.lock`, and the lock is put back as it was once the compile is done.

Giulia is a persistent, local-first code intelligence daemon built in Elixir/OTP. It runs as a long-lived background process with multi-project awareness, providing AST-level code intelligence, a Property Graph, runtime BEAM introspection, and semantic search -- via both a REST API and native MCP (Model Context Protocol) integration.

## Who is this for?

Solo Elixir developers and consultants working on real-world Phoenix / OTP codebases who want their AI assistant to keep context across sessions instead of cold-starting every time. **Single-user, single-host** today — no team auth, no multi-user model beyond the MCP bearer token. If you're driving an MCP- or REST-capable assistant against a 50k+ LOC Elixir project, this is for you.

## Why Giulia Exists

AI coding assistants restart from zero every session. They lose context, re-index files, and grep for everything on every interaction. Giulia solves this by running as a long-lived daemon on the BEAM VM:

- **Warm state**: AST indexes, Property Graphs, and embeddings stay in ETS between sessions.
- **Multi-project**: Switch terminals and projects instantly -- each gets its own isolated context.
- **No cold starts**: CubDB persistence restores full state on restart without re-scanning.
- **Deep analysis**: Dependency graphs, blast radius, coupling metrics, and dead code detection -- precomputed and cached, not computed on every query.

## What It Does

### Projects From GitHub

Give Giulia the address of a GitHub repository, **public or private**, and it clones the repository, scans it and builds its graph. It then checks the branch for new commits every 5 minutes and **updates the graph automatically**: what is pushed is in the answers a few minutes later, with no scan to start by hand. Private repositories are read with a stored access token that is never shown again. Projects are added, updated and removed on a page of the monitor or through the API. Off until enabled: see [Quick Start](#quick-start).

![Projects page: a public and a private repository, both up to date, and the stored tokens by name](docs/screenshot/projects_monitor_01.png)

### Static Analysis (L1 -- ETS + libgraph)

Sub-millisecond queries over the full project graph. Modules, functions, dependencies, centrality, impact maps, coupling heatmaps, complexity scores. All built from Sourceror AST parsing with parallel file scanning.

### Runtime Introspection

Connect to any running BEAM node via distributed Erlang. Inspect memory, top processes, hot modules, and fuse runtime data with static analysis for performance profiling. Worker and monitor containers operate as a two-node cluster.

### Persistent Intelligence

- **CubDB warm starts (L2)**: AST entries, property graph, metric caches, and embeddings survive restarts. Files changed since they were cached (modification time, then content hash) are re-scanned incrementally; a Merkle tree over the cache backs integrity verification.
- **ArcadeDB (L3)**: Multi-model graph database holding a snapshot of the graph per daemon build, pruned to a retention window.

### External Tool Enrichment

Giulia ingests output from existing Elixir tools — **Credo, Dialyzer, Sobelow and test coverage (ExCoveralls) ship today**; ExDoc shares the same scaffolding — and attaches each finding to the corresponding function or module vertex in the knowledge graph. `pre_impact_check` and `dead_code` then surface "47 callers, blast radius wide, AND this function has 2 outstanding type warnings" instead of either signal in isolation. Pluggable behaviour (`Giulia.Enrichment.Source`) + JSON registry (`priv/config/enrichment_sources.json`) with per-tool severity maps — adding a new tool is one parser module + one JSON entry. Tool findings live in their own CubDB keyspace and are preserved across source rescans (CI cadence is decoupled from extractor cadence).

## Quick Start

### Prerequisites

- Docker Desktop with Compose v2 plugin (`docker compose`, not `docker-compose`)
- Git
- ~7 GB RAM available for containers (worker 4 GB + monitor 2 GB + ArcadeDB ~512 MB). Actual peak depends on codebase size — a 50 k-LOC project comfortably fits; larger codebases may push the worker limit and warrant raising it in `docker-compose.yml`.

### How projects reach Giulia

Giulia reads projects from one folder, `/projects` inside its containers. There are
two ways to fill it. GitHub clones are the way to start; local folders, the original
way, stay supported for compatibility with existing installations:

| | GitHub clones (recommended) | Local folders |
|---|---|---|
| Where the code comes from | Giulia clones each repository itself | A folder of the host, mounted into the containers |
| What is analysed | The newest commit pushed to the chosen branch | The files on disk, uncommitted edits included |
| Kept up to date | Every 5 minutes, or with *Update now* | On request, and automatically for projects in use |
| Private repositories | Read with a stored access token | Not applicable |
| Suits | A server, or trying Giulia on a repository | One developer who wants answers about work not pushed yet |

**In both cases a project is named by its path, not by its GitHub address.** This is
for compatibility: every endpoint, MCP tool and existing client identifies a project by
`path`, and keeps working unchanged with a clone. The address is given once, when the
project is added:

```
https://github.com/example/app  --added as "app"-->  /projects/app
                                                      ?path=/projects/app
```

A clone belongs to Giulia: it lives where Giulia runs, has no link to a working copy on
a developer's machine, and local changes in it are discarded by the next update. Work
that is not pushed is not in the answers.

### Build and Start

> **Not for everyone: adding a repository runs its code, and Giulia has no login.**
> Analysing a project compiles it, inside the worker container. Add only trusted
> repositories, and keep both ports limited to trusted machines; the compose file
> publishes them on `127.0.0.1` only. For an installation that clones nothing, see
> [Local Folders](#local-folders-compatibility).

```bash
git clone https://github.com/thatsme/giulia.git
cd giulia

# An empty folder for the clones, beside this checkout
mkdir ../giulia-projects
```

Create a file named `.env` in the checkout with these two lines:

```
GIULIA_PROJECTS_PATH=../giulia-projects
GIULIA_MANAGED_PROJECTS=true
```

```bash
# Build the image, start worker (port 4000) + monitor (port 4001)
docker compose build
docker compose up -d

# Verify
curl http://localhost:4000/health
```

### Add a Project

On the projects page, `http://localhost:4001/ui/projects`: enter the repository address
and a folder name. Or with the API:

```bash
curl -X PUT http://localhost:4000/api/projects/sources/app \
  -H "Content-Type: application/json" \
  -d '{"url": "https://github.com/example/app"}'

# "state" goes from cloning to scanning to up_to_date
curl http://localhost:4000/api/projects/sources

# Get the architect brief (full project awareness in one call)
curl "http://localhost:4000/api/brief/architect?path=/projects/app"
```

A private repository needs an access token, stored by name on the same page and chosen
for the project. See
[Managed projects](docs/INSTALLATION.md#managed-projects) for tokens and their limits.

Clients that send the path of their own working copy, such as `/home/me/code/app`, work
too: set `GIULIA_HOST_PROJECTS_PATH=/home/me/code` and it is translated to
`/projects/app`. The folder name must then be the same, letter case included. The
answers still describe the clone.

### Local Folders (compatibility)

To analyse working copies on the same machine, uncommitted edits included, leave
`GIULIA_MANAGED_PROJECTS` unset and mount their parent folder:

```bash
# GIULIA_PROJECTS_PATH is the host folder mounted at /projects (default: the
# parent of this checkout). GIULIA_HOST_PROJECTS_PATH is the same folder as
# clients write it, so host paths in requests are translated to /projects.
GIULIA_PROJECTS_PATH="$(dirname "$(pwd)")" GIULIA_HOST_PROJECTS_PATH="$(dirname "$(pwd)")" docker compose up -d

# Scan a project (host path, translated to the container path, or /projects/<name>)
curl -X POST http://localhost:4000/api/index/scan \
  -H "Content-Type: application/json" \
  -d '{"path":"/path/to/your/project"}'
```

If a scan answers 422 "Path does not exist or is not a directory", the host-to-container translation is wrong — see [docs/INSTALLATION.md](docs/INSTALLATION.md) for `GIULIA_PROJECTS_PATH` and `GIULIA_HOST_PROJECTS_PATH`.

### Wire to your LLM client (MCP)

Add Giulia as an MCP server in your client config (`.mcp.json`):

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

Set `GIULIA_MCP_KEY` in your env / compose before starting; the MCP server only loads if it's set. Once wired, your LLM client sees 75 tools — the API's endpoints become tool calls without HTTP plumbing.

## Architecture

```
LLM client / scripts
         |
         | HTTP (REST) or MCP
         v
+------------------+     +-------------------+
| giulia-worker    |     | giulia-monitor    |
| :4000            |<--->| :4001             |
| Static analysis  |  ^  | Runtime profiling |
| Scans, graphs,   |  |  | Burst detection   |
| embeddings       |  |  | Performance data  |
| MCP server       |  |  | Monitor UI (/ui)  |
+------------------+  |  +-------------------+
  |          |        |
  v          v        | Distributed Erlang
+------+  +-------+  |
| ETS  |  | CubDB |  +---> External BEAM apps
| (L1) |  | (L2,  |
|      |  |  warm |
|      |  |  start|
+------+  +-------+
              |
              v
         +-----------+
         | ArcadeDB  |
         | (L3)      |
         | :2480     |
         | History,  |
         | per build |
         +-----------+
```

## Documentation

| Document | Description |
|---|---|
| [docs/INSTALLATION.md](docs/INSTALLATION.md) | Prerequisites, setup, configuration, troubleshooting |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | System design, OTP supervision tree, data flow, scan lifecycle, 12 graph-builder passes |
| [docs/CONFIGURATION.md](docs/CONFIGURATION.md) | Per-variable reference for `priv/config/*.json` (scoring and enrichment caps, dispatch patterns, scan roots, OTP checks) and the cache-invalidation contract |
| [docs/API.md](docs/API.md) | REST API and MCP reference (86 endpoints across 9 categories) |
| [docs/REPORT_RULES.md](docs/REPORT_RULES.md) | Standard report-generation procedure for AI agents and humans |
| [docs/TESTING.md](docs/TESTING.md) | Test environment setup, running tests, conventions |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Development workflow, build counter rules, PR process |
| [docs/CODING_CONVENTIONS.md](docs/CODING_CONVENTIONS.md) | Code style, patterns, naming conventions |
| [SECURITY.md](SECURITY.md) | Path sandboxing, input validation, threat model |

## Visual Dashboards

### Monitor interface (`http://localhost:4001/ui`)

A Phoenix LiveView interface served by the monitor container. It reads the
worker's index over Erlang distribution and updates itself after every scan,
without a page reload. A header menu switches between six pages, keeping
the selected project.

**Graph page** (`/ui?project=/projects/<name>&focus=<Module>`):
- **Project status**: index state, last scan, cache and Merkle root, freshness, compile outcome, toolchain match, graph counts, and the recent scans, refreshes and warm restores with their duration and outcome.
- **Graph**: opens on a focus module (by default the most connected one) and its neighbours to a chosen depth (0–3), never the whole topology. A click on a module spreads its neighbours around it and dims the rest; a double-click adds its neighbours to the graph. Test modules and modules outside the project (behaviours such as `GenServer`) are left out unless asked for, any path prefix can be excluded, modules can be grouped by namespace, and the drawn graph can be filtered by edge kind (`calls`, `depends_on`, `implements`, `references`), minimum fan-in and fan-out, and a cap on the modules drawn (300 by default, the highest heatmap scores first), with a note of how many are left out.
- **Module**: the selected module's heatmap zone and score, change risk, unresolved calls, runtime hot spots and index details.
- **Analysis**: one analysis at a time (dependency cycles, god modules, facades, dead code, unprotected hubs, OTP process risks, behaviours with one implementer, isolated complexity, orphan specs, duplicate logic, unresolved calls), each explained in one line; its modules are listed and highlighted in the graph.
- **Supervision tree**: the project's supervisors and their children in start order, with strategy, restart types, dynamic supervisors, conditional children and child lists built at run time; a module in it focuses the graph.

Every panel folds to its title on a click of the title.

**Requests page** (`/ui/requests`): the worker's REST calls as they happen, filtered to the selected project and by path prefixes to hide, with each response body on demand.

![Requests page: the worker's REST calls for the selected project, with status and duration](docs/screenshot/requests_monitor_01.png)

**Runtime page** (`/ui/runtime`): the worker's pulse, alerts, a trend of memory, processes and run queue, and its top processes by reductions, memory or message queue; the burst profiles the monitor records when the worker's activity spikes (peak usage, hot modules); the monitor's connection phase, and an observation of another BEAM node started and stopped from the page, showing that node's latest sample, trend and hottest processes while it runs, and the finished observations with their profiles. Refreshed every 5 seconds.

![Runtime page: worker pulse, alerts, trends and top processes, a recorded burst profile with its peak and hottest modules, connection and observation](docs/screenshot/runtime_burst_monitor_01.png)

![Runtime page observing another BEAM node: its latest sample, trend and hottest processes, with a growing message queue](docs/screenshot/observation_monitor_01.png)

![A finished observation opened on its profile: peak usage, notes and hottest modules of the observed node](docs/screenshot/observation_details_monitor_01.png)

**Storage page** (`/ui/storage`): for the selected project, on demand, the L2 cache check (Merkle tree), L1 against L2, L1 against L3 (ArcadeDB), and the compaction of the L2 cache (confirmed first, optionally pruning old ArcadeDB builds), each with its verdict and full report.

![Storage page: L2 cache check, L1 against L2 and L3, and L2 compaction](docs/screenshot/storage_monitor_01.png)

**Projects page** (`/ui/projects`): the GitHub repositories the worker clones, updates and scans itself, with their state; add, update now and remove, and the access tokens for private repositories. Off unless `GIULIA_MANAGED_PROJECTS=true` (see [docs/INSTALLATION.md](docs/INSTALLATION.md#managed-projects)).

**Config page** (`/ui/config`): the `priv/config/*.json` files, each marked as the shipped default or a local version, with what a change affects. A file is edited as a form built from it (groups with their descriptions, one field per value, lists one item per line) or as JSON text. *Validate* checks the edit against the shape of the shipped default and the file's own loader; *Save locally* writes it to the override folder (`config.local/` by default) and applies it on both containers without a restart: metrics are recomputed in the background where they depend on the file, and for the files that shape the index the page offers to rescan projects. A form save changes only the text of the edited values, so the local file differs from the default by those values alone. *Back to default* removes the local version.

![Config page: the configuration files with what a change affects, and scoring.json edited as a form](docs/screenshot/config_scoring_monitor_01.png)

## Self-Analysis Demo

Giulia can analyze herself. The report below was generated by pointing Giulia's API endpoints at her own codebase — the same analysis available for any Elixir project.

**[Giulia Self-Analysis — Build 146 snapshot, PDF](giulia_reports/Giulia_REPORT_2026032411.pdf)** *(early April 2026; regenerate against current HEAD for an up-to-date view — the README header build / version above is the current code, not the report.)*

Highlights from the Build 146 snapshot:
- 143 modules, 1,471 functions, 1,614 graph vertices, 1,964 dependency edges
- 729 specs covering 79.9% of public functions, 0 dead code, 0 orphan specs
- 0 circular dependency cycles, 0 behaviour fractures
- Context.Store.Query has a 49-module blast radius (34% of codebase within 2 hops)
- 0 unprotected hubs — all high-fan-in modules have adequate spec coverage
- Runtime: 120 MB memory, 545 processes, 0 scheduler pressure

## Project Status

### Status

- **Version**: v0.4.0; later builds are listed under `[Unreleased]` in [CHANGELOG.md](CHANGELOG.md), and `GET /health` reports the running build
- **Stability**: pre-1.0 — API contracts may break between minor releases until v1.0.
- **Tests**: an ExUnit suite of unit, adversarial and integration tests, StreamData properties, and golden fixtures that freeze extraction output; the summary line of a test run gives the current counts ([docs/TESTING.md](docs/TESTING.md)).

### Capabilities

- **Projects**: public and private GitHub repositories cloned, scanned and followed automatically, or local folders of the host
- **API**: 86 endpoints across 9 categories (core, discovery, index, knowledge, intelligence, runtime, search, monitor, projects)
- **MCP**: native server exposing 75 tools + 5 resource templates, bearer-token auth
- **Storage**: three-tier (ETS L1 + CubDB L2 + ArcadeDB L3) with startup warm-restore from L2 so `/api/projects` stays populated across `docker compose restart`. L2 cache auto-invalidates on code-tier or config-file edits via the CodeDigest envelope.
- **Containers**: dual-container (worker + monitor)
- **Visualization**: monitor interface (Phoenix LiveView on the monitor container: graph, requests, runtime, storage, projects, configuration editing)

### Design commitments

- **Graph synthesis**: 14 builder passes from AST to graph. Passes 7-11 synthesize edges for runtime-dispatched call sites the static walker can't resolve directly (defprotocol/defimpl, behaviour callbacks, Phoenix router actions, MFA tuples, `&` captures, `apply/3`, `Task.start_link(M, F, A)` form, and unqualified calls resolved through `use M`-injected imports); pass 12 adds the supervision topology; pass 13 credits the calls in `Plug.Router` route bodies, and those made by `plug`, to the module; pass 14 does the same for functions that a project `__using__` injects. Universal mechanisms — no project-specific allowlists.
- **Cross-store invariants**: the L1↔L2 and L1↔L3 verifiers behind `GET /api/knowledge/verify_l2` and `verify_l3` run in the test suite, with drift-detection tests that tamper L2/L3 state and assert the verifier catches the mismatch.
- **Dead-code categorization**: every `dead_code` entry classified (`genuine | test_only | library_public_api | uncategorized`) so consumers see actionable vs irreducible residuals at a glance.
- **External tool enrichment**: pluggable ingestion of Credo, Dialyzer (47-warning catalogue covered), Sobelow and ExCoveralls output attached to graph vertices and surfaced inline in `pre_impact_check` and `dead_code`. Decoupled from source-extraction lifecycle.

### Configuration surface

Tunable behaviour lives in JSON (no recompile). The files in `priv/config/` are the shipped defaults; a file of the same name in the override folder (`GIULIA_CONFIG_DIR`, mounted from `config.local/` by `docker-compose.yml`, ignored by git) takes the default's place. Overrides are edited and applied live from the monitor's Config page, or by hand followed by a daemon restart. Edits to every file except `relevance.json` and `live_reindex.json` invalidate the cached graph and metrics through the CodeDigest envelope, which covers the file in use; `relevance.json` applies at read time and `live_reindex.json` only times refreshes (see [docs/CONFIGURATION.md](docs/CONFIGURATION.md)).

- [`priv/config/scoring.json`](priv/config/scoring.json) — heatmap and change_risk scoring constants ([form view](docs/screenshot/config_scoring_monitor_01.png))
- [`priv/config/dispatch_patterns.json`](priv/config/dispatch_patterns.json) — runtime-dispatch patterns the AST walker can't see ([form view](docs/screenshot/config_dispatch_patterns_monitor_01.png))
- [`priv/config/scan_defaults.json`](priv/config/scan_defaults.json) — source roots, enrichment payload roots, ArcadeDB history retention ([form view](docs/screenshot/config_scan_defaults_monitor_01.png))
- [`priv/config/enrichment_sources.json`](priv/config/enrichment_sources.json) — enrichment source registry + per-tool severity maps ([form view](docs/screenshot/config_enrichment_sources_monitor_01.png))
- [`priv/config/dispatch_invariants.json`](priv/config/dispatch_invariants.json) — project-root markers, OTP/framework implicit functions, known-behaviour callback signatures, Phoenix HTTP verbs *(v0.3.8+)* ([form view](docs/screenshot/config_dispatch_invariants_monitor_01.png))
- [`priv/config/relevance.json`](priv/config/relevance.json) — bucket boundaries for `?relevance=high|medium|all` on `dead_code` / `conventions` / `duplicates` *(v0.3.8+)* ([form view](docs/screenshot/config_relevance_monitor_01.png))
- [`priv/config/otp_checks.json`](priv/config/otp_checks.json) — patterns and thresholds of the OTP process-architecture checks (`otp_risks`) ([form view](docs/screenshot/config_otp_checks_monitor_01.png))
- [`priv/config/live_reindex.json`](priv/config/live_reindex.json) — when projects in use are refreshed after their files change ([form view](docs/screenshot/config_live_reindex_monitor_01.png))

## License

Copyright 2026 Alessio Battistutta

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE) for details.
