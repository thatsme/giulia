# Giulia Roadmap

Current status and planned evolution. Implemented items are kept for
reference; active items are ordered by priority.

## Goal

Giulia answers structural, dependency and runtime questions about an Elixir
codebase. An answer is worth acting on only if it has four properties:

| Property | Meaning |
|---|---|
| Correct | What it reports is true of the code. |
| Complete | Nothing is left out silently. |
| Current | It describes the code as it is now, not as it was at the last scan. |
| Honest about limits | Where the analysis cannot see, the answer says so, with the cause, instead of returning a confident zero. |

---

## Implemented (kept for reference)

| Feature | Build | Notes |
|---------|-------|--------|
| Cross-reference index | 94 | Property Graph tracks module and function call edges |
| Discovery engine | 98 | Self-describing `@skill` routes (83 today) |
| Semantic search | 100 | Bumblebee embeddings, Nx.dot cosine similarity |
| Incremental indexing | 102 | Changed files detected by modification time, then content hash; only those are re-parsed |
| CubDB persistence (L2) | 104 | Warm starts, Merkle tree verification |
| Dual-container architecture | 131 | Worker + monitor via distributed Erlang |
| ArcadeDB (L3) | 137 | Graph snapshots per build, consolidation queries |
| MCP server | 155 | 80 tools + 5 resource templates, bearer auth, generated from `@skill` annotations |
| OTP process-architecture analysis | 2026-07 | Builder Pass 12 (supervision topology), `GET /api/knowledge/supervision`, `GET /api/knowledge/otp_risks` |
| Undefined-call detection | 172–176 | `GET /api/knowledge/undefined_calls`: compiled route (xref) and source route (lexical scope, `use`/`@before_compile` expansion) |
| Compiled-route freshness | 202 | A source touched but unchanged stays on the compiled route once a compile has run after the touch |
| Dependency modules read from source | 204 | `use`/`import` of a dependency resolved from the project's own dependency source; calls inside a dependency macro's arguments are unverified, never findings. On Giulia, unverified calls fell from 238 to 31 |
| Index freshness | 206 | Answers say when the index is behind the files: `freshness` in the index status, `x-giulia-index-stale` header (REST), `_meta` (MCP) |
| Single-implementer behaviours | 215 | `GET /api/knowledge/integrity?include_single_impl=true`: implementer count per project behaviour, behaviours with exactly one implementer |
| Unused arity variants | 216 | `GET /api/knowledge/dead_code?group_by=mfa`: functions defined at several arities where only some are used, each arity judged on its own (default arguments honoured). `exclude_tests` was dropped: functions referenced only from tests are already `test_only` |
| Facade detection | 217 | `GET /api/knowledge/god_modules?include_facades=true`: pass-through modules with `delegates_to` and `delegation_depth` (thresholds in `scoring.json`) |
| Isolated complexity | 220 | `GET /api/knowledge/heatmap?risk_type=isolated_complexity`: modules with own complexity ≥ 10 and fan-in ≤ 1 (thresholds in `scoring.json`) |
| Toolchain alignment | 221 | The project's declared Elixir/OTP versions (`mix.exs`, `.tool-versions`, `mise.toml`) compared with the daemon's: `toolchain` in the index status, a note in `undefined_calls` on mismatch |
| Live re-indexing | 210–214 | Race-free change detection (210); answers from one consistent index (212); background refresh of an indexed project, no 409 (213); projects in use refreshed once their files stop changing (214) |

---

## Active Roadmap

### 3. Graph Answers That State Their Own Gaps (parked)

**Problem.** The graph adds an edge only when the target vertex exists, and
calls that do not resolve are reported only by `undefined_calls`, never next to
the answer they affect.

**Why parked.** The graph builder and `undefined_calls` are separate resolvers:
`dependents`, `dependencies`, `impact` and `centrality` read module-level edges
from several passes (imports, aliases, `use`, xref on compiled code), and
`dead_code` uses its own name-based call collector with exemptions, so there is
no single list of calls the graph failed to resolve. After build 204 the
unverified calls left are 31 on Giulia (all inside StreamData's
`gen all`/`check all`), 0 on a Phoenix application and 0 on Plug. The remaining
candidates — a `dead_code` flag for candidates that match an unverified call by
name and arity, and a project-level completeness note — would change nothing on
these projects.

**Revisit** on a project with heavy dependency macro use (Phoenix route bodies,
Ecto query DSLs).

---

### 5. Monitor Interface on Phoenix LiveView

**Status.** Phase 1 implemented (build 223): `/ui` on the monitor node.
Since then: the request feed on its own page, `/ui/requests` (build 229),
and panel L, `/ui/config` (builds 230–232): local overrides of the
configuration files, edited as a form or as JSON, checked, saved and
applied without a restart. Phase 2 implemented (builds 233–237): graph
filters by edge kind, minimum fan-in and fan-out and a node cap; scan
history; the supervision tree; `/ui/runtime` (worker health, burst
profiles, connection and observation); `/ui/storage` (cache checks and
compaction). The static pages `/api/monitor` and `/api/monitor/graph`
were removed in build 238.

**Problem.** The monitor's interface is two hand-written static pages,
`priv/static/monitor.html` and `priv/static/graph.html`, served by the Plug
router and fed by the SSE stream (`GET /api/monitor/stream`) and REST calls.
The graph view loads Cytoscape.js from a CDN, fetches the whole project
topology (`GET /api/knowledge/topology`; for Giulia about 3,460 vertices, of
which 432 are modules and about 3,000 functions, and 4,490 edges) and renders
it at once; expansion filters what the browser already holds. Every new view adds hand-written JavaScript to one page, which does not
scale to the panels the monitor is meant to show: runtime pulse, burst
profiles, supervision tree, graph metrics, scan and compile status, unresolved
calls.

**Panel inventory (agreed).**

| Id | Panel | Content | Source | Refresh |
|---|---|---|---|---|
| A | Project status | Scan state, freshness, compile outcome, toolchain mismatches, cache status, Merkle root, graph counts | `GET /api/index/status`, `GET /api/knowledge/stats` | On a graph-ready notice; freshness periodic |
| B | Event feed | Request events filtered by project, category and excluded endpoints (filters applied on the server); response body on selection | `Monitor.Store` | Live |
| C | Scan history | Scans, refreshes and warm restores with durations and outcomes | `Indexer.scan_history/1` | With the status |
| D | Graph canvas | Focus module and its neighbours, expanded on click | `Knowledge.Store` | On click; on a graph-ready notice |
| E | Module details | Heatmap score and zone, change risk, fan-in/out, complexity, callbacks, unresolved calls, runtime hot spots | `module_details`, `heatmap`, `change_risk`, `undefined_calls`, `hot_spots` | On selection |
| F | Analysis lists | Cycles, god modules and facades, dead code, unprotected hubs, OTP risks, single-implementer behaviours, isolated complexity, orphan specs, duplicates; each row can focus the graph on its module | The matching `GET /api/knowledge/*` analyses | On opening; on a graph-ready notice |
| G | Supervision tree | Static supervision topology | `GET /api/knowledge/supervision` | On a graph-ready notice |
| H | Runtime | Pulse, top processes, alerts, trend | `Runtime.Collector`, `GET /api/runtime/*` | Periodic |
| I | Burst profiles | Profile list and detail | `GET /api/runtime/profiles`, `GET /api/runtime/profile/:id` | On a runtime burst |
| J | Connection and observation | Monitor-to-worker connection; observation start and stop | `GET /api/runtime/monitor/status`, `/api/monitor/observe/*` | Live |
| K | Storage | Verify and compact; L1↔L2↔L3 verification | `POST /api/index/verify`, `POST /api/index/compact`, `verify_l2`, `verify_l3` | On demand |
| L | Configuration | View and edit the `priv/config/*.json` files, then reload them | Config loaders | On save |

The OODA and LLM event categories and the think stream of the current page are
not carried over: they belong to the deprecated local-chat subsystem.

**Graph filters (panel D).**

1. Node kind: modules only by default; a module's functions only when that
   module is opened.
2. Entry point: a focus module and its neighbours to depth k (default 1,
   at most 3). The whole topology is never sent.
3. Namespace grouping: modules collapsed by name prefix to a chosen depth,
   expanded on click.
4. Exclusions: modules outside the project (behaviours from Elixir, OTP or
   dependencies, such as `GenServer`, that the topology holds because
   project modules implement them), left out by default; and modules under
   project-relative path prefixes, `test/` (test and fixture modules) by
   default, other prefixes (such as the deprecated subsystem's
   `lib/giulia/inference/`) entered by the viewer.
5. Edge kinds, as the topology labels them: `calls`, `depends_on`,
   `implements`, `references`.
6. One analysis overlay at a time: heatmap zone, cycles, god modules and
   facades, single implementer, isolated complexity, unprotected hubs, runtime
   hot spots.
7. Minimum fan-in and fan-out.
8. A cap on the nodes sent per push; above it, the view reports how many were
   left out.

**Direction.**

1. **Data from the worker's store.** The LiveView reads the worker's
   `Knowledge.Store` (and the other stores behind the panels) over the Erlang
   distribution connection the monitor already holds. The monitor does not
   index the projects it displays; there is one index per project.
2. **Phoenix LiveView in the monitor container only.** The worker does not
   start an interface and does not need the dependency set.
3. **The graph canvas as a client hook.** The element is `phx-update="ignore"`
   with a `phx-hook`; Cytoscape.js (or sigma.js, if WebGL is needed for large
   graphs) owns it. Cytoscape.js is vendored and served with the Phoenix and
   LiveView browser scripts; there is no asset build and no CDN.
   - The view opens on a focus module and its neighbours to a chosen depth,
     sent with `push_event`, not on the whole topology.
   - A node click sends `pushEvent("expand", %{id, depth})`; the LiveView reads
     the neighbours from `Knowledge.Store` and pushes only nodes and edges the
     browser does not have yet. The layout keeps existing nodes in place.
   - Per viewer, the server keeps only the set of node ids sent; the graph
     stays in ETS.
4. **Everything around the canvas as plain LiveView.** Node details (heatmap
   score, change risk, callbacks, unresolved calls, runtime hot spots), filters
   and status panels are server-rendered assigns.
5. **Live updates pushed by the server.** On a graph-ready notice after a scan,
   or a runtime burst, the LiveView pushes the difference: nodes and edges
   added or removed, hot spots recoloured.
6. **Configuration saved to the files.** An edit in panel L is written to the
   `priv/config/*.json` file and the loaders on the worker reload it into
   `:persistent_term`. Six of the eight files are part of the code digest:
   the panel states that an edit to one of them invalidates cached graphs and
   metrics. `relevance.json` and `live_reindex.json` are not.

**Lighter alternative (not chosen).** Keep the static pages and add an
expansion endpoint (`neighbours?module=…&depth=…`) for click-to-expand. This
gives incremental expansion without Phoenix, but panels, details and live
updates stay hand-written JavaScript.

**Phases.**

1. Panels A, B, D, E and F; graph filters 1–4 and 6. Implemented (build 223).
2. Panels C, G, H, I, J and K; graph filters 5, 7 and 8. (Panel L
   implemented, builds 230–232; filters 5, 7 and 8, build 233; panel C,
   build 234; panel G, build 235; panels H, I and J, build 236; panel K,
   build 237.)

**Done when.** The graph view opens on a focus module, expands on click
without reloading, and updates after a rescan without a page reload; the
existing monitor views are reproduced before the static pages are removed.

---

### 6. ETS Store Optimization

**Priority:** Low
**Trigger:** When an indexed codebase exceeds ~500 modules or query latency
becomes noticeable (Giulia itself is at about 400 modules and 390 files)

Split the single `:set` table into specialized tables for O(1) lookups:

```elixir
:giulia_modules     # {:module, "Giulia.Foo"} => metadata
:giulia_functions   # {:function, "Giulia.Foo", :init, 1} => metadata (bag)
:giulia_specs       # {:spec, "Giulia.Foo", :init, 1} => spec string
:giulia_file_index  # {:file, "lib/foo.ex"} => [{:module, ...}, {:function, ...}] (bag)
```

Migration: dual-write during transition, migrate query functions one by one.

---

### 7. Multi-Language Support via Tree-sitter Sidecar

**Priority:** Low
**Status:** Idea

Sourceror handles Elixir natively. For Python/TypeScript/Go analysis,
add tree-sitter as an optional sidecar (separate container or NIF).
The Property Graph schema is language-agnostic — only the parser changes.

---

## Dropped

| Item | Reason |
|---|---|
| Owl TUI for streaming inference responses | Part of the deprecated local-chat subsystem, removed in v0.4.0 |
| Constitution enforcement in the inference REFLECT step | Part of the deprecated local-chat subsystem, removed in v0.4.0 |

## Out of Scope

- Type inference beyond specs and ingested Dialyzer findings.
- Analysis of dependency internals beyond their exported API and `__using__`
  bodies.
