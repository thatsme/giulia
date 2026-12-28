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
| Discovery engine | 98 | Self-describing `@skill` routes (76 today) |
| Semantic search | 100 | Bumblebee embeddings, Nx.dot cosine similarity |
| Incremental indexing | 102 | Changed files detected by modification time, then content hash; only those are re-parsed |
| CubDB persistence (L2) | 104 | Warm starts, Merkle tree verification |
| Dual-container architecture | 131 | Worker + monitor via distributed Erlang |
| ArcadeDB (L3) | 137 | Graph snapshots per build, pruned to a retention window |
| MCP server | 155 | 76 tools + 5 resource templates, bearer auth, generated from `@skill` annotations |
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
| Monitor interface | 222–243 | Phoenix LiveView at `/ui` on the monitor node: graph page (status with scan history, graph around a focus module with filters, module details, analyses, supervision tree), requests, runtime (worker health, burst profiles, observation of another node), storage checks and compaction, configuration edited as local overrides. Replaced the static pages `/api/monitor` and `/api/monitor/graph` (removed in 238) |
| Non-blocking index freshness | 251 | An expired freshness report is answered while a new check runs in the background; requests without a report share one check; the live re-index poller's walk updates the report |
| Embeddings restored at startup | 252 | Warm restore loads the cached embedding vectors, so semantic search, `duplicates` and `style_oracle` answer after a restart without a scan |
| Dead-code accuracy for Phoenix code | 253 | Calls in inline `~H` templates, `as:` aliases, calls through imports (explicit and injected by `use`), `embed_templates` folders, function plugs, `__using__` and `__before_compile__`. On Giulia 125 → 54 reported functions, on a Phoenix application 47 → 43, none added |
| Sobelow enrichment | 254 | `mix sobelow --format json` findings attached to functions (severity from confidence) |
| Coverage enrichment | 255 | ExCoveralls JSON: `uncovered` and `partially_covered` findings per function, with line counts |

---

## Active Roadmap

### 8. Dependency Vulnerabilities

**Priority:** High
**Status:** In progress. `GET /api/knowledge/dependency_audit` answers which locked
packages are vulnerable, which modules use them and what brings them in (builds 310 to
312; ARCHITECTURE.md, Dependency Advisories).

**Problem.** The result of the audit is seen only by asking for it, project by
project.

**Source.** The OSV dump of the Hex ecosystem, matched by the daemon itself.
mix_audit 2.1.5 was tried and dropped: it reads a smaller set of advisories,
evaluates `mix.lock`, and answers "pass" when there is no lock file or no advisory
database.

**Remaining.**

- A count per project on the monitor's `/ui/projects` page, and one line in the
  architect brief.

---

### 9. Compiler Warnings

**Priority:** Medium

**Problem.** Giulia compiles each project for its cross-reference data, but the
warnings of that compile are not available as findings.

**Approach.** Collect the warnings and attach them to modules and functions as an
enrichment source, with no report to produce or upload.

**To decide before implementation:**

- How to keep the set complete when a compile covers only the changed files.
- How to mark warnings that come from the compile environment: the compile uses
  the daemon's Elixir version (see `toolchain` in the index status) and
  `MIX_ENV=test`.

---

### 10. MonitorLiveTest Fails Intermittently

**Priority:** Medium

**Problem.** `test/giulia/monitor_web/monitor_live_test.exs`, run alone with seeds 1
to 20 while other containers were busy, failed for 13 of the 20 seeds, one to three
tests each time and not always the same ones. The full suite with seed 0 had 3 of
these failures in one run and 2 in another. The failures examined are
`assert_receive` calls that wait 100 ms (the ExUnit default) for `graph:patch`.

**Open question.** Is the graph late, or never sent (for example, broadcast before the
page subscribes)? A graph that is never sent would also leave the page empty in use.
The item is not closed by a longer timeout before this is answered.

---

### 11. The Freshness Report Has No Maximum Age

**Priority:** Medium

**Problem.** `Context.Freshness` caches its comparison of the index with the files on
disk. A report older than 15 seconds is still answered while a new check runs in the
background. After a pause, the first answer can therefore come from a report of any
age. This affects the REST header `x-giulia-index-stale`, `giulia/index_freshness` in
MCP results, and `freshness` in `GET /api/index/status`. The live re-index poller
hides it for projects in use. `used_by` in the dependency audit does not read this
report.

**To decide.** Wait for a new check above a maximum age (5 to 13 seconds for about 330
files on a folder shared from a Windows host), or state the age of the report in the
answer.

---

### 12. Projects That Need a Newer Elixir Than the Image

**Priority:** Medium

**Problem.** Projects are compiled with the daemon's Elixir, 1.19.7. One that needs a
newer version can fail to compile: Plausible Analytics pins 1.20.5, and with 1.19.7 its
files wait for each other until the compile stops. The index status names the versions
(`toolchain`) and the failure (`compile`). The scan goes on without compiled code.

**What is lost.**

| Endpoint | Without a compile |
|---|---|
| `knowledge/dependency_audit` | `used_by` is `unknown`, reason `compile_failed` |
| `knowledge/undefined_calls` | Every call is resolved from source, as for files without a fresh `.beam` file |
| `index/call_records/comparison` | 404, no records |
| The answers that read the graph: `stats`, `dependents`, `dependencies`, `centrality`, `impact`, `path`, `logic_flow`, `cycles`, `fan_in_out`, `god_modules`, `change_risk`, `heatmap`, `unprotected_hubs`, `topology`, `audit` and `pre_impact_check` under `knowledge/`, the architect brief, preflight and plan validation | The `calls:xref` edges are missing: calls that only compiled code shows, such as those a macro of a dependency generates. The edges read from source remain |

After an earlier successful compile, its `.beam` files and records stay in use and can
be older than the source.

**What an upgrade to 1.20.5 takes.** Tried on build 312 with Elixir 1.20.5 and OTP 28,
the OTP release of the present image:

- All dependencies and Giulia compile. The compile of Giulia gives 11 warnings:
  five for an unused `require Logger`, five for clauses that are never used and one
  for a type named like a built-in one.
- The tests under `test/giulia/` for `ast`, `knowledge`, `compiled`, `advisories` and
  `context` pass. The rest of the suite was not run.
- To change: the base image (`elixir:1.20-otp-28-slim` exists), `.tool-versions`, and
  the warnings. The build volumes and the build of every analysed project are made
  again.
- Projects that pin 1.19 are then the ones with a mismatch: the image has one Elixir
  version for all projects.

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

## Dropped

| Item | Reason |
|---|---|
| Owl TUI for streaming inference responses | Part of the local-chat subsystem, removed in v0.4.0 |
| Constitution enforcement in the inference REFLECT step | Part of the local-chat subsystem, removed in v0.4.0 |

## Out of Scope

- Languages other than Elixir.
- Type inference beyond specs and ingested Dialyzer findings.
- Analysis of dependency internals beyond their exported API and `__using__`
  bodies.
