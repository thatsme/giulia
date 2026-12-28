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
| MCP server | 155 | 75 tools + 5 resource templates, bearer auth, generated from `@skill` annotations |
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

### 8. Dependency Vulnerabilities (mix_audit)

**Priority:** High

**Problem.** Giulia does not say whether a project uses a dependency version
with a known vulnerability, nor which modules call that dependency.

**Approach.** The worker runs the audit itself, with mix_audit installed in the
image as an escript: analysed projects need no change and no report is uploaded.
It runs after a scan when `mix.lock` changed, and on a timer, because advisories
change while the code does not. Each vulnerable package is linked to the project
modules that call it.

**Limits of mix_audit 2.1.5 the implementation has to cover.** It reads
`mix.lock` only, so a project that does not compile can be audited. It answers
`"pass": true` with exit code 0 in cases where nothing was checked:

- no `mix.lock` in the project;
- no advisory database and no network to fetch it.

With a database present and no network it uses the old copy and says so only on
standard error. Dependencies that do not come from Hex (Git, path) are skipped
silently. The answer therefore states what was checked: the lock file, the
number of packages checked and skipped, and the date of the advisory database.
An audit that could not run is reported as unknown, never as clean.

**Where the result appears.**

- A REST endpoint and the MCP tool generated from it: the full result for a
  project, with vulnerable packages, severity, first patched versions and the
  modules that call them.
- The monitor's `/ui/projects` page: a count per project, or "unknown" when the
  audit could not run.
- The architect brief: one line with the same count.

All projects share one copy of the advisory database in the worker, updated on a
timer. The API has no login, so whoever reaches the port can read the
vulnerabilities of a private project, as with the rest of its analysis.

**To decide before implementation:**

- How a finding attaches to a package. Enrichment findings attach today to a
  project module or function only.
- What the answer says when no project call to the package is found: a package
  used only through another dependency is still vulnerable.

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
