# Roadmap — Trustworthy Answers About Elixir Code

**Date:** 2026-12-14
**Status:** item 1 done (builds 202–204); item 2 parked (see its
measurement); item 3 part 1 done (build 205). Items 1–4 are ordered by how
many answers each affects; item 5 (the monitor interface) is independent
of them.

## Goal

The daemon answers structural, dependency and runtime questions about an
Elixir codebase. An answer is worth acting on only if it has four
properties:

| Property | Meaning |
|---|---|
| Correct | What it reports is true of the code. |
| Complete | Nothing is left out silently. |
| Current | It describes the code as it is now, not as it was at the last scan. |
| Honest about limits | Where the analysis cannot see, the answer says so, with the cause, instead of returning a confident zero. |

Recent work concentrated on the last property for the index itself: a
project is reported ready only once its graph is published, a failed xref
compile is reported in the index status, and a project whose cached graph
was dropped is rebuilt instead of being reported as never scanned. This
roadmap covers what remains, in order of how many answers each item
affects.

## Current state (verified 2026-12-14)

**Built and in use:**

- AST index: modules, functions, specs, types, structs, callbacks,
  definition gaps (`def unquote`, computed records and exception fields).
- Knowledge graph from source plus xref over BEAMs compiled with
  `MIX_ENV=test`. Unqualified calls resolve through project imports
  (`only:`/`except:`); `alias`/`require ... as:` resolve under the chosen
  name.
- Metrics: heatmap, change risk, god modules, dead code, coupling, cycles.
- `GET /api/knowledge/undefined_calls`: every call is classified resolved,
  undefined or unverified, with the cause of each unverified group. Two
  routes: xref over fresh BEAMs, and lexical-scope resolution from the AST
  with `use`/`@before_compile` expansion for project and Elixir/OTP
  modules.
- Runtime: BEAM introspection, OTP risks, supervision tree, burst profiles
  fused with the static graph.
- Semantic search; Credo and Dialyzer findings; the same answers over REST
  and MCP.

**Measured on Giulia's own source** (`undefined_calls`, build 200):
25,365 calls checked, 1 finding (a deliberately bare router fixture), 238
unverified. All 238 come from dependencies that source analysis does not
expand:

| Cause | Calls |
|---|---|
| `use Plug.Router` | 115 |
| `use ExUnitProperties` | 94 |
| `import Plug.Conn` / `import Plug.Test` | 29 (shared) |

The same pattern applies, larger, to projects built on Phoenix, Ecto or
Absinthe, where most code sits inside a dependency's `use`.

## Items

### 1. Dependency exports and `use` expansion

**Problem.** Calls made through a dependency's `use` or `import` are
unverified on the source route, and the graph does not connect them.
These are the largest remaining blind spot, and they sit exactly where
framework code lives (routers, schemas, tests).

**Direction.**

- Export lists from the dependencies' compiled BEAMs under the project's
  own build folder (`targets/<hash>-test-<role>/lib/<dep>/ebin`), read with
  `:beam_lib` chunks: no dependency code is loaded or run. This settles
  `import Dep` without `only:`.
- `use Dep` read from the dependency's source `__using__` quote bodies, the
  same way project modules are already read, without executing the
  dependency's macros. Where a body cannot be read statically (a
  statement-level `unquote`, generated names), the call stays unverified
  with that cause.
- The versions are the project's own, from its lock file and build
  folder, not the daemon's.

**Done when.** On Giulia, the `use Plug.Router`, `use ExUnitProperties`
and `import Plug.*` groups are resolved or reduced to calls with a stated
static cause; on one Phoenix project, the unverified count falls by a
measured share, reported before and after.

### 2. Graph answers that state their own gaps

**Problem.** The graph adds an edge only when the target vertex exists.
`dependents`, `impact`, `dead_code` and `call_sites` answer from the edges
that resolved; calls that did not resolve are reported only by
`undefined_calls`, never next to the answer they affect.

**Direction.** Graph answers that depend on call edges carry the count of
calls in the same scope that could not be resolved, with their causes, in
the shape `undefined_calls` already uses — for example, "14 dependents;
3 unverified calls in scope could also target this module". Dead-code
candidates in a module with unverified callers are marked as such rather
than reported as unused.

**Depends on** item 1: until dependency calls resolve, the counts are too
large to be useful next to an answer.

**Done when.** Every graph endpoint that is built on call edges either
carries the unresolved count or documents why it cannot be affected; the
REST/MCP parity test covers the new field.

**Parked (measured after item 1).** The graph builder and
`undefined_calls` are separate resolvers: `dependents`, `dependencies`,
`impact` and `centrality` read module-level edges from several passes
(imports, aliases, `use`, xref on compiled code), and `dead_code` uses its
own name-based call collector with exemptions, so there is no single list
of calls the graph failed to resolve. After item 1, the unverified calls
left are 31 on Giulia (all inside StreamData's `gen all`/`check all`), 0
on ansible-ex and 0 on plug, and `undefined_calls` takes about 3 s on
Giulia. The two remaining candidates (a `dead_code` flag for candidates
that match an unverified call by name and arity, and a project-level
completeness note) would change nothing on these projects. Revisit on a
project with heavy dependency macro use (Phoenix routes, Ecto queries).

### 3. Freshness without manual scans

**Problem.** A changed file is picked up only by the next scan or daemon
restart (`lib/giulia/core/project_context.ex:462` notes the missing file
watcher). Between edits and the next scan, every answer describes the old
code, and nothing in the response says so.

**Direction.** Two parts, separable:

- Staleness in every answer: the index already records content hashes;
  a response can carry the number of indexed files whose content changed
  since the scan, at the cost of a stat pass.
- Optional live re-indexing on file events, reusing the incremental scan
  (`Indexer.scan/2` with `:stale_files`). The `file_system` package is
  already present as a transitive dependency; it would become a direct
  one. Container file events on mounted host folders are unreliable on
  some platforms, so polling is the fallback to evaluate.

**Done when.** A response for a project edited since its scan says so; if
live re-indexing is adopted, an edit is reflected within a stated delay.

**Part 1 done (build 205).** `Giulia.Context.Freshness` compares the
index with the files on disk per file: the modification time and content
hash recorded when the file was indexed decide `changed`, so a touched
file is not reported; the scan's own file discovery decides `added` and
`deleted`. Measured on the host-mounted folder: walking Giulia's 392
files and checking their modification times takes about 250 ms, so the
result is cached per project for 15 seconds and dropped when a scan
completes. It is reported in `GET /api/index/status` (`freshness`), in an
`x-giulia-index-stale` header on REST responses and in `_meta` on MCP
tool results. File events from the host do not reach the container on
this setup, so live re-indexing (part 2) would have to poll; an automatic
incremental scan puts the project in `scanning`/`building` (409) until
its graph is rebuilt, 20–60 s on Giulia, after every edit, so it is left
out for now.

### 4. Version alignment

**Problem.** Elixir/OTP export lists and `use` expansions come from the
daemon's Elixir and OTP versions, which may differ from the analysed
project's (documented in `docs/API.md` under `undefined_calls`).

**Direction.** Record the project's Elixir and OTP requirements in the
index status, and flag answers when they differ from the daemon's by a
minor version or more. Exact per-version export tables are out of scope.

### 5. Monitor interface on Phoenix LiveView

**Problem.** The monitor's interface is two hand-written static pages,
`priv/static/monitor.html` and `priv/static/graph.html`, served by the
Plug router and fed by the SSE stream (`GET /api/monitor/stream`) and REST
calls. The graph view loads Cytoscape.js from a CDN, fetches the whole
project topology (`GET /api/knowledge/topology`, about 3,200 vertices and
4,100 edges for Giulia) and renders it at once; expansion filters what the
browser already holds. Every new view adds hand-written JavaScript to one
page, which does not scale to the panels the monitor is meant to show:
runtime pulse, burst profiles, supervision tree, graph metrics, scan and
compile status, unresolved calls.

**Direction.**

1. **Panel inventory first.** List the panels, the data source of each
   (store function or endpoint) and its refresh model (on demand, on a
   graph-ready notice, on a runtime burst, periodic). The technology
   choice follows from this list, not the other way round.
2. **Phoenix LiveView in the monitor container only.** The worker does not
   start an interface and does not need the dependency set.
3. **The graph canvas as a client hook.** The element is
   `phx-update="ignore"` with a `phx-hook`; Cytoscape.js (or sigma.js, if
   WebGL is needed for large graphs) owns it and is bundled by the asset
   step instead of loaded from a CDN.
   - The view opens on a focus module and its neighbours to a chosen
     depth, sent with `push_event`, not on the whole topology.
   - A node click sends `pushEvent("expand", %{id, depth})`; the LiveView
     reads the neighbours from `Knowledge.Store` and pushes only nodes and
     edges the browser does not have yet. The layout keeps existing nodes
     in place.
   - Per viewer, the server keeps only the set of node ids sent; the graph
     stays in ETS.
4. **Everything around the canvas as plain LiveView.** Node details
   (heatmap score, change risk, callbacks, unresolved calls, runtime hot
   spots), filters and status panels are server-rendered assigns.
5. **Live updates pushed by the server.** On a graph-ready notice after a
   scan, or a runtime burst, the LiveView pushes the difference: nodes and
   edges added or removed, hot spots recoloured.

**Lighter alternative.** Keep the static pages and add an expansion
endpoint (`neighbours?module=…&depth=…`) for click-to-expand. This gives
incremental expansion without Phoenix, but panels, details and live
updates stay hand-written JavaScript.

**Done when.** The panel inventory is agreed; the graph view opens on a
focus module, expands on click without reloading, and updates after a
rescan without a page reload; the existing monitor views are reproduced
before the static pages are removed.

## Open questions

- In the build 200 run, the nine routers under `lib/giulia/daemon/routers/`
  were checked on the source route although they are compiled. The route
  is chosen per file by BEAM freshness and debug information; why these
  files fall back is not yet known.
- Whether answers from item 2 should change existing response shapes or
  add a separate field only; adding is backwards compatible, changing is
  not.

## Out of scope

- Type inference beyond specs and ingested Dialyzer findings.
- Analysis of dependency internals beyond their exported API and
  `__using__` bodies.
