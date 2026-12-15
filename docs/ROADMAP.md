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

---

## Active Roadmap

### 1. Knowledge Endpoint Extensions

Extend existing endpoints with optional parameters to surface deeper metrics.
No new routes needed — these are filters/views on data already computed. The
parameters below are proposals; none exists yet.

#### `/api/knowledge/integrity` — add `single_impl` detection

**Current:** Returns behaviour/implementer consistency (fractures).
**Extension:** Add `implementer_count` to each behaviour entry. When called with
`?include_single_impl=true`, flag behaviours with exactly one implementing module.

Single-implementation interfaces are a code smell — the abstraction exists but only
one module uses it, meaning the interface adds indirection without actual polymorphism.

```
GET /api/knowledge/integrity?path=...&include_single_impl=true

{
  "status": "consistent",
  "fractures": [],
  "single_impl": [
    {"behaviour": "MyApp.Cache", "implementer": "MyApp.Cache.ETS", "callbacks": 3}
  ]
}
```

#### `/api/knowledge/dead_code` — add `unused_generalization` filter

**Current:** Returns functions defined but never called (static analysis).
**Extension:** Add `?group_by=mfa` to group arity variants together, and
`?exclude_tests=true` to ignore callsites from test files.

Unused generalizations are function arity variants (e.g., `foo/1`, `foo/2`, `foo/3`)
where only one variant has real callers — the others exist "just in case."

```
GET /api/knowledge/dead_code?path=...&group_by=mfa&exclude_tests=true

{
  "count": 3,
  "dead": [...],
  "unused_variants": [
    {"module": "Foo", "function": "bar", "arities": [1, 2, 3], "called_arities": [2]}
  ]
}
```

#### `/api/knowledge/god_modules` — add `facades` detection

**Current:** Returns modules ranked by combined complexity + centrality + function count.
**Extension:** Add `?include_facades=true` to flag shallow passthrough modules —
modules with zero private functions, high fan-out, and near-zero complexity.

Facades are not always bad (they simplify the public API), but a chain of facades
delegating to facades is unnecessary indirection. The `delegation_depth` field helps
identify when a request passes through 3+ modules before reaching real logic.

```
GET /api/knowledge/god_modules?path=...&include_facades=true

{
  "count": 20,
  "modules": [...],
  "facades": [
    {
      "module": "Giulia.Knowledge.Analyzer",
      "public_functions": 33,
      "private_functions": 0,
      "fan_out": 4,
      "complexity": 2,
      "delegates_to": ["Topology", "Metrics", "Behaviours", "Insights"]
    }
  ]
}
```

#### `/api/knowledge/heatmap` — add `isolated_complexity` risk type

**Current:** Returns per-module health scores (0-100) with red/yellow/green zones,
factoring centrality, complexity, test coverage, and coupling.
**Extension:** Add `?risk_type=isolated_complexity` to filter for modules with
high cyclomatic complexity but low fan-in (few callers).

These modules are complex but not depended upon — potential candidates for
simplification or removal. The inverse (high fan-in, low complexity) would be
a healthy utility module.

```
GET /api/knowledge/heatmap?path=...&risk_type=isolated_complexity

{
  "modules": [
    {
      "module": "Giulia.Client.Renderer",
      "complexity": 66,
      "centrality": 2,
      "fan_in": 2,
      "risk": "high complexity, low dependency — simplify or inline"
    }
  ]
}
```

---

### 2. Live Re-indexing

**Problem.** The index changes only when a project is scanned. Since build 206
every answer says when the index is behind the files, but bringing it up to
date still takes `POST /api/index/scan`.

**Direction.** Trigger the incremental scan (`Indexer.scan/2` with
`:stale_files`) from the freshness check. File events from the host do not
reach the container on every platform, so the trigger has to poll. The cost to
weigh: a scan puts the project in `scanning`/`building` (answering 409) until
its graph is rebuilt — 20–60 s on a few hundred files — so re-indexing after
every edit would make a project being edited unavailable most of the time.

**Done when.** An edit is reflected within a stated delay without a manual
scan, and without the project spending most of an editing session in 409.

---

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

### 4. Elixir/OTP Version Alignment

**Problem.** Elixir/OTP export lists and `use` expansions come from the
daemon's Elixir and OTP versions, which may differ from the analysed project's
(documented in `docs/API.md` under `undefined_calls`).

**Direction.** Record the project's Elixir and OTP requirements in the index
status, and flag answers when they differ from the daemon's by a minor version
or more. Exact per-version export tables are out of scope.

---

### 5. Monitor Interface on Phoenix LiveView

**Problem.** The monitor's interface is two hand-written static pages,
`priv/static/monitor.html` and `priv/static/graph.html`, served by the Plug
router and fed by the SSE stream (`GET /api/monitor/stream`) and REST calls.
The graph view loads Cytoscape.js from a CDN, fetches the whole project
topology (`GET /api/knowledge/topology`, about 3,200 vertices and 4,100 edges
for Giulia) and renders it at once; expansion filters what the browser already
holds. Every new view adds hand-written JavaScript to one page, which does not
scale to the panels the monitor is meant to show: runtime pulse, burst
profiles, supervision tree, graph metrics, scan and compile status, unresolved
calls.

**Direction.**

1. **Panel inventory first.** List the panels, the data source of each (store
   function or endpoint) and its refresh model (on demand, on a graph-ready
   notice, on a runtime burst, periodic). The technology choice follows from
   this list, not the other way round.
2. **Phoenix LiveView in the monitor container only.** The worker does not
   start an interface and does not need the dependency set.
3. **The graph canvas as a client hook.** The element is `phx-update="ignore"`
   with a `phx-hook`; Cytoscape.js (or sigma.js, if WebGL is needed for large
   graphs) owns it and is bundled by the asset step instead of loaded from a
   CDN.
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

**Lighter alternative.** Keep the static pages and add an expansion endpoint
(`neighbours?module=…&depth=…`) for click-to-expand. This gives incremental
expansion without Phoenix, but panels, details and live updates stay
hand-written JavaScript.

**Done when.** The panel inventory is agreed; the graph view opens on a focus
module, expands on click without reloading, and updates after a rescan without
a page reload; the existing monitor views are reproduced before the static
pages are removed.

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
