# Changelog

All notable changes to Giulia that affect observable behavior, API contracts,
analysis output correctness, or cached-data compatibility. Internal refactors
and test-only changes are not listed here — see the git log for those.

## [Unreleased]

### Added — functions with the same code (build 320)

`GET /api/knowledge/code_copies` (MCP `knowledge_code_copies`) lists the functions of a
project, `def` and `defp`, whose code is equal but for names and layout. Groups are exact,
say whether they are in product code, tests or both, and are ordered by copies times size.
`code_copies.min_size` in `relevance.json` sets the smallest function listed.
`/api/knowledge/duplicates`, which compares names, docs and specs, is as before.

The fingerprints are recorded when a file is parsed, so the cache of each project is
rebuilt once: the first request for a project after the update gets 409 and starts a full
scan.

### Removed — the temporary graph comparison (build 320)

`GET /api/index/call_records/comparison` is gone, at the build set as its limit in build
301. The call records themselves stay: `dependency_audit` reads them.

### Fixed — call sites, supervised children and callers in tests (build 319)

`call_sites` missed calls whose result is read by a field (`Mod.fun(x).field`), calls on a
module attribute that holds a module (`@m.fun()`), and calls in the guards, patterns and
default values of a function head. It counted typespecs as calls, and for `Mod.*` also the
operators and syntax inside `Mod`. The answer has a new field, `not_scanned`: the source
files Git tracks that are not in the index, per folder.

`supervision` showed a supervisor as childless, with no mark, when its child specs were built
by a function of the module. Such functions are now followed, with `Enum.map(list, &helper/1)`,
`Enum.concat/2`, `[child | list]`, `Mod.child_spec(args)` and aliases. A child list with an
entry that cannot be read has `children_unresolved: true`, beside the children that were read.

`pre_impact_check` lists the test blocks that call the function in `test_callers`, with a
warning and an `Update tests` phase; a function that only tests call was reported as having no
caller. `affected_callers` and the risk score are as before.

### Added — pause a project (build 318)

*Pause* on `/ui/projects`, or `POST /api/projects/sources/:name/pause`, frees the space
of a project from GitHub and keeps it in the list: its clone, index, compiled files and
dependencies are deleted, and it is not updated. *Resume* (`.../resume`) clones and
scans it again. Removing a project with its files now deletes its compiled files and
dependencies too; before, they stayed in the `giulia_build` volume.

### Added — save and load the list of projects (build 318)

`/ui/projects` saves the list of projects from GitHub to a file and loads one, after
showing what it would add. `GET /api/projects/sources/save` and
`POST /api/projects/sources/load` (`?dry_run=true`) do the same. A listed project is
never changed by a load, and an entry that cannot be added does not stop the others.
The file has the names of the access tokens, never a token: a project whose token is
not stored is added, and starts when the token is. The page names the missing tokens.

A project added without a branch shows the name of the one it follows, `main (default)`
instead of `default`; `/api/projects/sources` has it as `followed_branch`.

### Fixed — callers in tests, and captures (build 317)

`function_edges` of `GET /api/knowledge/impact` left out calls made in `test`, `property`,
`setup` and `setup_all` blocks, so a function that only tests call seemed to have no
caller. Each block is now listed, under the name ExUnit gives it. `call_sites` now finds
captures (`&Mod.fun/n`, `&fun/n`), with `form: "capture"`; `&Mod.fun/n` was counted as a
call of `Mod.fun/0`. Dead code, coupling, `pre_impact_check` and the module graph are as
before. Graphs have more vertices and edges, and take longer to build.

### Fixed — `defmodule` lines in `used_by` (build 316)

A line was taken to name a reference when it had the name as a part of another word:
`defmodule MyApp.Routers.Users do` was given for `Plug.Router`. The name must now be a
whole word, and the line where a module starts is never given. The records are version
5: the next scan compiles each project in full once.

### Fixed — places and freshness in `used_by` (build 315)

`used_by` gives a line only when it contains the reference or what brings it in, else
`null` with `note: "generated code"`. Before, code from macros and templates could have
line 0, the `defmodule` line, or a line after the end of the file. References inside a
template that the compiler names have its file and line in `templates`. An edited, new
or deleted template and an edited `@external_resource` file are now in `stale_files`,
and nothing found is then `unknown`. A module that refers to a package only by a struct
in a type is now reported. `lines` is `null`, no longer empty, for a behaviour that is
an Erlang module. The records are version 4: the next scan compiles each project in
full once.

### Added — known vulnerabilities at a glance (build 314)

The architect brief has `vulnerabilities`, the dependency audit in one line, and the
monitor's `/ui/projects` page shows that line for every project the worker knows, also
where it does not manage projects. An audit that could not be made reads `unknown` with
the reason, and one that left dependencies out says `partial`: neither is shown as
zero.

### Fixed — lines of generated code in the call records (build 313)

Code from a macro with `quote location: :keep`, such as `use Plug.Router`, was recorded
with line numbers of the file that defines the macro. `used_by` could name lines that
the source file does not have. It now names the line that brings the code in. The
records are version 3: the next scan compiles each project in full once.

### Added — who uses a vulnerable dependency, and what brings it in (build 312)

Each advisory of the dependency audit has `used_by`, the modules that refer to the
package with file and lines, and `required_by`, the path from each direct dependency
that leads to it. Both say `unknown`, with the reason, when the compile, the lock file
or a dependency list does not allow an answer. For a project that does not compile the
reason has the error and the Elixir version the project asks for, when the daemon runs
another one. The stored call records have a new
version: the next compile of each project compiles its own files in full once, and
`used_by` is `unknown` until then.

### Added — known vulnerabilities of a project's dependencies (build 311)

`GET /api/knowledge/dependency_audit` (MCP: `knowledge_dependency_audit`) matches the
Hex packages in `mix.lock` against the advisories. A confirmed match is `vulnerable`.
`clean` is given only with data checked within 48 hours, and `coverage: partial`
says when Git, path or private dependencies were skipped; otherwise the status is
`unknown`, with the reasons. The answer shows the last failed refresh, and
`POST /api/advisories/accept` puts one refused dump in use by its ETag, which every
audit then shows. See
[API.md](docs/API.md#get-apiknowledgedependency_audit).

### Added — a local copy of the Hex vulnerability advisories (build 310)

The worker downloads the OSV dump of the Hex ecosystem (about 1.5 MB) and asks for
a newer one every six hours; no project data is sent. It is kept in `advisories/`
in the data folder with the time of the last successful check. A dump that cannot
be read, or that has lost more than a fifth of its records, is refused and the
present one stays.

## [0.5.0 – Build 309] — 2026-12-24 — Projects cloned from GitHub, public or private, and followed automatically; test coverage and Sobelow findings; a more accurate call graph and dead-code list

### Security — unknown host names are refused (build 308)

The monitor interface (`/ui` and its live connection) and the endpoints under
`/api/projects/sources` and `/api/projects/credentials` answer **403** to a request
whose `Host` is neither `localhost`, an IP address, nor a name in the new
`GIULIA_ALLOWED_HOSTS`. Before, a web page using DNS rebinding could pass the
`Origin` check and change configuration or add a repository. An installation opened
by a host name has to list it; one opened by address or `localhost` needs no change.

### Added — private repositories, read with stored tokens (build 307)

Access tokens are stored by name on the projects page or through
`/api/projects/credentials`, and a project source names the one to use
(`credential`). A stored token is never returned or shown, and Git receives it
outside its command line and configuration. A repository that cannot be read has
the new state `access_refused` (before: `failed`); replacing a token tries its
projects again at once. The request feed records neither the query string nor the
answer of a request to `/api/projects/credentials`. See
[API.md](docs/API.md#access-tokens) and
[INSTALLATION.md](docs/INSTALLATION.md#private-repositories).

### Added — a page for the projects cloned from GitHub (build 306)

`/ui/projects` on the monitor lists the project sources with their state and adds,
updates and removes them, by the same rules as `/api/projects/sources`. Without
`GIULIA_MANAGED_PROJECTS=true` on the worker it says so and offers no action.

### Added — projects cloned and kept up to date from GitHub (build 305)

With `GIULIA_MANAGED_PROJECTS=true` the worker clones the public GitHub
repositories listed through `/api/projects/sources`, updates them every 5 minutes
and scans them when their commit changes. The feature is off by default, and then
no Git command runs. Only clones made by the daemon are ever updated or deleted; a
folder that already exists cannot be added. See
[INSTALLATION.md](docs/INSTALLATION.md#managed-projects) and
[API.md](docs/API.md#project-sources).

### Fixed — a request for a missing project no longer creates its folder (build 305)

Asking for the index status of a path that does not exist created that folder, with
an empty cache inside it. The cache is now opened only in a project folder that
exists.

### Fixed — compiles of different projects no longer break each other (build 304)

`mix deps.get` clears the build marks of the dependencies it fetches in every
folder beside its build folder. The build folders of all analysed projects were
side by side, so fetching for one project could make another project's running
compile fail with "the dependency build is outdated". Each project now has a
parent folder of its own under `/tmp/giulia_build/targets`. Every project is
compiled in full once after the update; the former folders
(`<hash>-test-<role>`) are not used any more and are not deleted.

### Changed — the graph comparison reports what it cannot decide (build 303)

In `GET /api/index/call_records/comparison`:

- a start function named only by the `child_spec/1` its own module generates is
  counted under `not_started`, "nothing found that starts this module". It counts
  as used when other code starts the module or gives it to a supervisor;
- a function whose name occurs only as an atom is counted under `not_determined`,
  with file and line when `names=true`. It is neither dead nor explained;
- a macro explains an added edge only when the compiler recorded a macro call on
  the line of that edge's call;
- `callback_check` lists the callback edges the loaded modules do not confirm.

### Changed — the graph comparison no longer explains an inferred edge by itself (build 302)

In `GET /api/index/call_records/comparison`, an added edge derived from a literal,
a behaviour or a convention, with no resolved call behind it, is counted as
`inferred` instead of explained, and `kept_by_inferred` counts the functions only
such edges keep out of the dead-code list. A function whose name occurs only as an
atom is `unexplained`; one a script, compose or CI file names is counted under
`named_in`. The dev environment is compared by default; `dev=false` leaves it out,
and `environments_missing` says so.

### Added — a temporary endpoint compares today's graph with the compiler's (build 301)

`GET /api/index/call_records/comparison` compares a project's graph and dead-code
list with those its call records give, and assigns every difference to a rule that
follows from a specification, or to `unexplained`. It returns counts only unless
`names=true`. No answer of another
endpoint changes. It is removed by build 320 at the latest.

### Added — the compile of a project also stores what the compiler resolved (build 300)

The daemon's compile of an analysed project runs with a tracer and stores the
calls, literals and behaviours of each source file beside the build
(`call_records/` in the project's build folder). No answer uses them yet; see
`docs/plans/compiled-call-records.md`. The first compile of a project after the
update recompiles that project's own files once, without its dependencies.

### Fixed — functions a template names through an alias are in use (build 299)

With `alias MyAppWeb.Config.Panel` in a LiveView, `<Panel.show>` or
`{Panel.title(@x)}` in its `.heex` file calls the function, but only names
written in full were recognised and the function was reported as dead code.
Names now resolve through the aliases of the module the template belongs to,
including those a `use MyAppWeb, :html` injects (`<Layouts.app>`).

### Fixed — the body reader of a plug is in use (build 298)

`plug Plug.Parsers, body_reader: {MyAppWeb.BodyReader, :read_body, []}` calls
`read_body/2`: Plug puts the connection and the options before the listed
arguments. The function was reported as dead code and `pre_impact_check` found
no caller. The module with the `plug` now has an edge to it.

### Fixed — callbacks of a logger handler are in use (build 297)

`:logger.add_handler(id, MyApp.Handler, config)` makes Erlang's logger call
`log/2`, `adding_handler/1` and the other handler callbacks of the module, but
they were reported as dead code and `pre_impact_check` found no caller. The
function that adds the handler now has an edge to those the module defines.
Handlers added in `config/*.exs` are not read.

### Fixed — functions run by a release script are in use (build 296)

`bin/my_app eval "MyApp.Release.migrate()"` in an `entrypoint.sh` runs the
function, but it was reported as dead code: only scripts in `rel/overlays/`
were read, and only the form without quotes and parentheses was recognised.
Scripts in the project root are read too, and both forms count. A call with
arguments is not recognised.

### Fixed — the metrics function of a live dashboard is in use (build 295)

`live_dashboard "/dashboard", metrics: MyAppWeb.Telemetry` in a router calls
`MyAppWeb.Telemetry.metrics/0`, and `metrics: {Mod, :name}` calls `Mod.name/0`,
but the function was reported as dead code and `pre_impact_check` found no
caller. The router now has an edge to it.

### Fixed — templates a controller renders are in use (build 294)

`render(conn, :show)` in `UserController` calls `UserHTML.show/1`, or
`UserJSON.show/1` for JSON, but nothing linked the two: the template function
was reported as dead code and `pre_impact_check` found no caller. The function
with the `render` now has an edge to the view modules named after its
controller. Views set with `put_view` are not followed.

### Fixed — plugs in `pipe_through` and mount hooks are in use (build 293)

A function plug named only in a router's `pipe_through`, such as an imported
`require_authenticated_user`, and the `on_mount/4` named by a `live_session`
or a LiveView, were reported as dead code, and `pre_impact_check` found no
caller for them. The graph now has an edge from the module that names them,
and dead-code detection reads it.

### Fixed — saved results are dropped whenever the code behind them changes (build 292)

The saved graph and metrics of a project are discarded after an update when
the code digest changes. The digest covered 15 modules, but the graph and the
metrics are computed with 17 more: name resolution, supervision trees,
complexity, test references, scoring and others. An update that changed only
one of those kept serving the results of the previous version until the
project was rebuilt for another reason. All of them are now in the digest,
and a test derives the list from the compiled code, so a module added later
cannot be left out unnoticed.

### Changed — the metrics read and parse each file once (build 291)

Heatmap, change risk, god modules, dead code and coupling, computed after
every graph build, each read and parsed the source files again, some of them
several times. They now share one read and parse, as the graph build does.
On a project of 362 files they went from 28.1 to 6.0 seconds, with identical
results and no more memory at the peak.

### Changed — the graph build reads and parses each file once (build 290)

Most of the builder's passes read and parsed every source file again. The
files are now read and parsed once, in parallel and without attaching
comments, and all passes share the result, so they also see the same version
of a file edited during a scan. On a project of 362 files the graph build
went from 20.9 to 6.1 seconds, with an identical graph; it holds the parsed
files in memory while it runs (about 240 MB more at its peak there).

### Fixed — complexity left out a function's own `rescue` section (build 289)

The `rescue`, `catch`, `else` and `after` sections of a function written
without `try` were not scored. Such a function now scores the same as one
with the `try` written out: 1 for the `try`, and its body and sections one
level deeper. No score falls. The cache schema version is now 13, so the
first scan of each project after the update re-parses all its files.
Module-level complexity (heatmap, change risk, god modules) is unchanged.

### Removed — ArcadeDB trend analyses that never ran (build 288)

Complexity drift, coupling drift and hotspot detection over the ArcadeDB
history were documented as part of the Consolidator, but nothing called them,
and the history keeps one row per module, so there were no past scores to
compare. The analyses, their queries and the `Insight` vertex type are
removed; an existing database keeps its empty `Insight` type. Pruning of old
builds and its `arcade_history_builds` setting (minimum 3) are unchanged.

### Fixed — functions injected by `use` had no call edges (build 287)

A `def` in the quote of a project's `defmacro __using__` is compiled into
every module that uses it, and what it calls had no caller. The using module
is now the caller, with the edge label `{:calls, :injected_def}`. Names
resolve as in the compiled code: aliases and imports of the template, local
calls in the using module. A function the module defines itself replaces the
injected one, and templates that use other templates are followed. Functions
defined by `__before_compile__` are not read.
On `lib/` the compiler comparison has no known gaps left.

### Fixed — plugs named in routes had no call edge (build 286)

`get "/x", to: MyPlug` and `forward "/x", to: MyPlug` in a `Plug.Router`, and
`forward "/x", MyPlug` in a Phoenix router, call the plug's `init/1` and
`call/2`. The router is now their caller, labelled `{:calls, :module_plug}`
(`:function_plug` for `to: :name`) in a `Plug.Router` and
`{:calls, :router_dispatch}` in a Phoenix router, where the plug's name
resolves in its `scope`. A router used as a target has generated functions
only and gets no edge.

### Fixed — cognitive complexity was too low (build 285)

The complexity of a function (`/api/index/complexity`, `/api/index/functions`,
the ArcadeDB snapshots) missed two things:

- **Nested blocks.** Control flow inside the block of an `if`, `unless`,
  `case`, `for` or `receive` was not counted: a `case` in an `if` scored 1
  instead of 3.
- **Clauses.** Only the first clause of a function counted, and functions of
  the same name and arity in two modules of one file shared a score. A
  function's score is now the sum over its clauses, per module.

Scores rise and are not comparable with those of earlier builds. Cached ASTs
hold the old scores, so the cache schema version is now 12: the first scan of
each project after the update re-parses all its files. Module-level complexity
(heatmap, change risk, god modules) uses another measure and is unchanged.

### Fixed — ArcadeDB snapshots stored 0 for every metric (build 284)

`Module` and `Function` rows in ArcadeDB had `complexity_score`,
`function_count`, `dep_in`, `dep_out` and `complexity` set to 0 for every
project. `Store.Reader` looked for functions inside the module entries of the
index, where the parser does not put them, and the snapshot did not pass the
metrics to the database at all. Snapshots now store the values of the index,
the same as `GET /api/index/complexity` answers.
`all_modules/1` and `all_functions/1` also read the index once per call
instead of once per module or function.

### Fixed — `plug Mod` had no call edge (build 283)

`plug MyApp.Auth` calls `MyApp.Auth.init/1` and `MyApp.Auth.call/2` from
generated code. The module with the `plug` is now the caller of both, with
the edge label `{:calls, :module_plug}`, so `pre_impact_check` reports the
routers and pipelines that use a plug. Aliases, options, `when` guards and
`pipeline` blocks are covered. A plug whose `init/1` and `call/2` are
themselves generated, such as a Phoenix router, has no function in the graph
to point at and gets no edge.

### Fixed — `plug :name` had no call edge (build 282)

`plug :name` calls `name/2` from code that Plug or Phoenix generates, so the
function looked uncalled to impact maps and `pre_impact_check`. The module
with the `plug` is now its caller, with the edge label
`{:calls, :function_plug}`. The name resolves in the module, in project
modules it imports and in imports that a project `__using__` injects;
options, `when` guards and `pipeline` blocks are covered.

### Fixed — `raise Mod` and calls to nested modules had no call edge; the compiler comparison runs by default (build 281)

`raise Mod`, `raise Mod, args` and `reraise Mod, ...` call
`Mod.exception/1`, but the graph had no edge for it when `Mod` is a project
exception. They now get a call edge from the raising function.

`defmodule Inner` inside `Outer` lets `Outer` write `Inner.f(x)`. The graph
did not know that alias, so such calls, captures and `raise`s had no edge
unless they spelled out the full name. They now resolve as the compiler
does, also for dotted names and from later nested modules.

The test that compares the call graph with the compiled code now runs with
the default suite. Functions that a library's macros generate are recognised
by the macro context recorded in the `.beam` debug info and are counted, not
compared. The remaining differences on `lib/` are listed one by one: a
child-spec MFA tuple, and calls the graph does not have yet: those of the
`call/2` that `SkillRouter`'s `__using__` defines in seven routers.

### Fixed — calls in Plug route bodies were missing (build 280)

`Plug.Router` compiles `get "/x" do ... end` into a generated function, so
the calls in a route body belonged to no function of the graph and had no
edge. A function used only by routes looked uncalled to impact maps, call
paths and `pre_impact_check`. The router module is now their caller, with
the edge label `{:calls, :route_body}`. A module is a router through
`use Plug.Router`, directly or through a project module whose `__using__`
has it. On Giulia's own `lib/` this adds 135 edges from 8 routers, the same
calls as in the compiled code. L3 stores function-to-function calls only,
so these edges are not written there.

### Fixed — functions counted as module dependencies (build 279)

A router points to its actions and a behaviour to its callbacks, and each of
those functions counted as a dependency of the module. `GenServer` led the
hub list of any project with many servers, and a Phoenix router's fan-out
grew with its routes. Hubs in `stats`, `out_degree` in `centrality`,
`fan_out` in `fan_in_out` and `change_risk`, `dependencies`, and `dep_out`
in L3 now count modules only, so `change_risk` scores of routers go down.

### Fixed — pre_impact_check ignored callers that are modules (build 278)

Dispatch edges have a module as the caller: a Phoenix router and its
controller action, a behaviour and its callback, a protocol and its
implementation. `pre_impact_check` kept function callers only, so renaming
or removing a controller action reported 0 callers and risk "low". These
callers are now in `affected_callers`, with `function`, `arity` and `line`
null and `file` the module's file. A behaviour outside the project, such as
`GenServer`, is reported with `file` null and is in no migration phase.

### Fixed — two more walkers counted piped calls one argument short (build 277)

`blocking_init` follows `init/1` into its same-module helpers, but read
`arg |> load()` as `load/0`, so a blocking call inside `load/1` was not
reported. `TestReferences.referenced_functions/1`, which dead-code
detection uses to mark functions reached only from tests, recorded
`x |> Mod.fun(b)` as `Mod.fun/1` instead of `Mod.fun/2`. Both now count
the piped value as the first argument, through `Giulia.AST.Pipe.piped_call/1`.

### Fixed — delegate module edges were no longer written to L3 (build 276)

Since build 272 a delegate has a function edge to its target, and Pass 5
promoted it to a module-level `{:calls, :promoted}` edge before the
defdelegate pass could add `:depends_on`. L3 persists `:depends_on` and
`:implements` only, so a facade whose sole link to a module was a fully
qualified `defdelegate` lost that module edge in ArcadeDB. The defdelegate
pass now runs before promotion, and the module edge is `:depends_on` again.

### Changed — template expressions that do not parse are counted (build 275)

The template scanner extracts `{expr}` text approximately; an expression it
cuts badly does not parse, and the calls in it get no edge. Each graph build
now logs how many `~H` template expressions did not parse, per project,
when there are any.

### Fixed — calls in ~H templates were missing from the graph (build 274)

A LiveView's `render/1` and every function component call the functions
their `~H` template names, but the template is a string to the parser, so
none of those calls had an edge. Function-level call edges now include a
template's components (`<.header>`, `<Widgets.badge>`, each `name/1`,
resolved through the module's aliases and imports) and the calls in its
`{expr}` interpolations, with their arity. The template reader is the one
dead-code detection already used (`TemplateReferences.template_parts/1`,
with `TemplateReferences.inline_source/1` now shared). On Giulia's own
`lib/` this adds 112 function-level call edges.

### Fixed — calls in default-argument values were missing (build 273)

`def report(path, daemon \\ daemon())` calls `daemon/0` whenever
`report/1` is called, but the builder walked function bodies only, so the
call had no edge. A call, capture or reference in a default value is now
credited to the arities that evaluate it, as the compiler does: for
`f(a \\ x(), b, c \\ y())`, `f/1` calls `x/0` and `y/0` and `f/2` only
`y/0`; the full arity calls neither. Defaults on a bodyless head and on a
`defdelegate` head count the same way.

### Fixed — delegates had no call edge (build 272)

`defdelegate fetch(key), to: Store, as: :get` produced a `fetch/1` vertex
with no edge to `Store.get/1`, so every path through a facade stopped at the
facade: impact maps, call paths and `pre_impact_check` on the target missed
its callers through delegates. Each delegate now has a `:direct` or
`:alias_resolved` edge to its target, honouring `as:`; a delegate with
default arguments reaches it from every arity. The call a delegate compiles
to is built by `Giulia.AST.Delegate.call/1`, which dead-code detection now
shares. On Giulia's own `lib/` this adds 85 function-level call edges.

### Fixed — piped calls had the wrong arity in the call graph (build 270)

`x |> helper()` was looked up as `helper/0`, `x |> Mod.f(y)` as `Mod.f/1`,
and `x |> helper` not at all: the builder counted the arguments written on
the right of `|>` and left out the piped value. Most of these calls were
dropped because no function had the lower arity. Where one did, the edge
pointed to the wrong function: `x |> put([])` with `put/1` and `put/2`
both defined reached `put/1`, and default arguments make that lower arity
more common. Function-level call edges and use-injected import edges now
count the piped value as the first argument, the rule `dead_code` and
`call_sites` already followed; the helper is shared as
`Giulia.AST.Pipe.piped_call/1`. `__MODULE__.f(x)` now reaches `f/1` of the
enclosing module, nested modules included.

On Giulia's own `lib/` this adds 197 function-level call edges and
removes 2 false ones.

### Fixed — local captures and default arguments broke call paths (build 268)

A local capture (`Enum.map(xs, &helper/1)`) produced no edge: only
`&Mod.fun/N` was recorded. It now gets a `{:calls, :capture_ref}` edge to
`helper/1` in the caller's module, or in a project module the caller
imports.

`def export(pdf, compress? \\ true)` defines `export/1` and `export/2`, and
the graph had a vertex for both, but the body's calls belonged to
`export/2` only and nothing linked the two. A path through a caller of
`export/1` stopped there. Each shorter arity now has a `{:calls, :local}`
edge to the full arity, as the compiler implements it, whether the defaults
sit on a clause or on a bodyless head.

### Fixed — calls from guarded functions were missing from the graph (build 267)

The knowledge graph builder read the head of a guarded clause
(`defp check(x) when is_integer(x)`) as a function named `when` with two
arguments. Every call, function reference and use-injected import call in
the body of a guarded clause was credited to `Mod.when/2`, which is no
vertex, and dropped. Impact maps, call paths, `pre_impact_check`, dead code,
coupling and hub degrees all missed these calls. Guarded clauses now count
as the function they define.

### Fixed — unexpected messages crashed nine servers (build 265)

A GenServer that defines any `handle_info/2` clause replaces the catch-all
`use GenServer` injects. `Context.Freshness`, `Context.Indexer`,
`Context.LiveReindex`, `Core.ContextManager`, `Core.ProjectContext`,
`EtsKeeper`, `Persistence.WarmRestore`, `Persistence.Writer` and
`Storage.Arcade.Consolidator` defined clauses only for the messages they
expect, so a stray one (a task reply after its monitor was dropped, for
example) crashed the server and lost its state. Each now logs an unexpected
message as a warning and keeps running.

### Fixed — empty provenance on enrichment findings (build 264)

`provenance.source_digest_at_run` was `null` on every finding: the writer
hashes the finding's file, and no source put the file on its findings.
Credo, Dialyzer, Sobelow and coverage findings now carry `file` (as the
tool reported it), and the digest is the MD5 of that file at ingest.
`provenance.tool_version` was read from the `mix.lock` in the daemon's
working directory, and only for Credo; it is now the version of the tool's
package (`credo`, `dialyxir`, `sobelow`, `excoveralls`) in the analysed
project's `mix.lock`, and `"unknown"` when the lock does not list it.

### Fixed — dead code from before an ingest kept in the L2 cache (build 263)

An enrichment ingest dropped the cached `dead_code` result (which embeds
findings) from memory only. The L2 cache kept the version from before the
ingest: `GET /api/knowledge/verify_l2?check=metrics` reported `dead_code`
as mismatched once it was recomputed, and a warm restore brought back the
old findings. The ingest now writes the metrics cache to L2 without
`dead_code` as well.

### Fixed — struct users missed and misattributed (build 262)

`GET /api/knowledge/struct_lifecycle` read only `%Alias{}` and credited
every match to the first module of its file. `%__MODULE__{}` and
`%__MODULE__.Sub{}` were not counted, so a struct built only inside its
own module showed no users, and a struct written in a file's second module
was credited to the first. Each `%...{}` is now credited to its enclosing
module. Struct extraction had the same flaw for nested modules: a
`defstruct` in `defmodule Line` inside `Shop.Order` was recorded as
`Line`, and a `defstruct` after a nested module was credited to the
nested one. It is now `Shop.Order.Line`, and the outer module's struct
stays the outer module's.

### Fixed — dead code reported framework and library callbacks (build 261)

Three kinds of function reached without a call in the project's source
were listed as dead:

- **Callbacks of a behaviour Giulia does not know.** The extractor now
  marks a definition that follows `@impl true` or `@impl Mod` with
  `impl: true` (also in `GET /api/index/functions`), and `dead_code` skips
  it. The compiler checks that such a function is a callback, so this
  holds for behaviours of any dependency; on Giulia it removes the MCP
  server's `init/2` and `handle_resource_read/2`.
- **Phoenix error modules.** A new `phoenix_render_errors` pattern in
  `dispatch_patterns.json` reads the modules an endpoint names in
  `render_errors` in `config/*.exs` and exempts their `render/2`.
- **Phoenix layouts named as tuples.** A new `phoenix_layout_tuples`
  pattern exempts `name/1` of every `{Module, :name}` after
  `put_root_layout`, `put_layout` or `layout:`. Module names are read as
  written; an aliased name does not resolve.

`text_match` patterns accept a fixed `function` name in place of a
function capture group.

### Fixed — test credit by a file name other source files share (build 260)

`has_test` falls back to test file names when no test file references a
module. Its last strategy, a `bar_*test.exs` file anywhere under `test/`,
credited every source file named `bar.ex`: `Daemon.Routers.Monitor`,
`Runtime` and `Search` were marked tested by the tests of
`Runtime.Monitor` and of LiveView pages. That strategy now applies only
when one file under `lib/` has the name; the mirror, variant and subfolder
strategies are unchanged. `REPORT_RULES.md` now describes `has_test` as it
is computed (test references first, then file names), not as a file
existence check.

### Fixed — no enrichment ingest into a project that is not indexed (build 259)

After a daemon restart a project is rebuilt from its cache on its first
request. An ingest that arrived first was parsed against an empty index
and attached every finding to a module. `POST /api/index/enrichment` and
the MCP `index_enrichment` tool now answer like the read endpoints while
the project is not ready: 409 with `state` `scan_in_progress` (a scan or
rebuild is running, and a cached project not in memory starts its
rebuild) or `not_indexed` (the project was never scanned), and a hint.
Input errors are still reported as 422 first. A project that was never
scanned can no longer receive findings before its first scan.

### Fixed — Credo findings attached to their function (build 258)

Credo findings were all stored at module scope: Credo reports file paths
relative to the project, and the line index the Credo parser used only
held absolute paths, so neither the line lookup nor the fallback by the
function named in Credo's `scope` matched. The parser now resolves
locations with the index Sobelow and coverage use, which matches relative
paths. A finding outside every function still falls back to the function
its `scope` names, then to the module. Credo output ingested before this
build stays at module scope until it is ingested again.

### Added — version and build in the monitor header (build 257)

Every monitor page shows the daemon's version and build at the right of
its header, e.g. `v0.4.0 (build 257)`.

### Added — external-tool findings in the monitor and the index status (build 256)

- The module panel of the graph page (`/ui`) lists the findings of Credo,
  Dialyzer, Sobelow and the coverage report on the module and its
  functions: severity, tool, check, function, line and message, errors
  first, with a count per severity. It says when nothing was ingested for
  the project, or when the ingested tools found nothing on the module.
- The project status panel lists the tools ingested, with their findings
  and the time of the last ingest.
- `GET /api/index/status` (and MCP `index_status`) carries `enrichments`:
  per ingested tool, `run_at`, `findings` and `by_check`. Ingests made by
  an earlier build are listed without time and counts until the tool is
  ingested again.
- `GET /api/intelligence/enrichments` (and the MCP tool) takes
  `include_functions=true` with `module`: the findings on the module and
  on its own functions together.

### Added — test coverage per function as an enrichment source (build 255)

`POST /api/index/enrichment` accepts `"tool": "coverage"` with an
ExCoveralls JSON report (`mix coveralls.json`, `cover/excoveralls.json`).
For each indexed function of a reported file, the executable lines of the
function are counted, and a finding is attached when not all of them ran
in the tests: `uncovered` (warning) when none did, `partially_covered`
(info) otherwise, with `covered_lines` and `relevant_lines`. A function's
lines run from its first line to the line before the next function (the
index records no end lines). Fully covered functions and files absent
from the report give no finding. In `pre_impact_check` the callers that no
test runs are flagged; in `dead_code` a function never run by the tests
carries the finding.

### Added — Sobelow security findings as an enrichment source (build 254)

`POST /api/index/enrichment` (and the MCP `index_enrichment` tool) accepts
`"tool": "sobelow"` with the output of `mix sobelow --format json`. Each
finding keeps its check (`Misc.BinToTerm`, `SQL.Query`, `XSS.Raw`, ...)
and its variable or pipeline in the message; the confidence group sets the
severity (high → error, medium → warning, low → info, in
`priv/config/enrichment_sources.json`). A finding is attached to the
function whose lines contain it, otherwise to the file's module (a
configuration file, a finding without a line). The findings appear with
the Credo and Dialyzer ones in `pre_impact_check`, `dead_code` and
`GET /api/intelligence/enrichments`. The code digest changes, so cached
metrics are recomputed once.

### Fixed — dead code reported functions that are used (build 253)

`GET /api/knowledge/dead_code` (and the MCP tool) reported as dead
functions reached in ways its call collector did not read:

- calls inside inline HEEx templates (`~H`): the components (`<.name>`,
  `<Alias.name>`) and the helpers called in expressions, including
  expressions with nested braces (`:for={{k, v} <- items()}`);
- calls through an alias with `as:` (`alias A.Store, as: KStore`);
- calls to an imported function, from code or from a `.heex` template:
  explicit `import` lines, and the imports a project module injects with
  `use` (`use MyAppWeb, :html` importing `CoreComponents`, a test case
  template importing its helpers);
- `.heex` templates loaded with `embed_templates "<dir>/*"`, bound to the
  module in `<dir>.ex`;
- function plugs (`plug :name`), `__using__/1` of a `use`d module and
  `__before_compile__/1` of an `@before_compile` module.

On this repository the report went from 125 to 54 functions (mostly
LiveView components and template helpers); on a Phoenix application from
47 to 43. No function was added to either report. Imports injected by
`use` are taken from every `quote` of the used module, whatever the `use`
option: a function can be missed from the report, not wrongly added. The
code digest changes, so cached metrics are recomputed once.

### Fixed — semantic search was empty after a restart (build 252)

The embedding vectors are kept in each project's persistent cache, but the
warm restore at startup brought back the graph, the metrics and the ASTs
and not the vectors. A project with no changed files gets no scan after the
restore, so nothing computed them again: `search/semantic`, `duplicates`
and `style_oracle` answered empty until a forced scan. The restore now
loads the cached vectors as well.

### Fixed — requests waited for the index freshness check (build 251)

Every answer about an indexed project carries its freshness report (the
`x-giulia-index-stale` header, `freshness` in the index status, the MCP
`_meta`), and the report was cached for 15 seconds: the first request
after that walked the project's folders and stat'ed every file before
answering. On a folder shared from a Windows host into the container this
took 5–13 s for about 330 files (28 s under load), so reads such as
`GET /api/index/modules` took that long every 15 seconds. An expired
report is now answered at once while a new check runs in the background;
requests for a project with no report for its current index wait for a
single shared check; and the live re-index poller's own check, which
walks the same files, updates the report. The report can lag the files by
one check; `checked_at` says when it ran.

### Fixed — a relative project path started a scan of the daemon's own folder (build 250)

A request whose project path was relative, such as a Windows path
(`D:/...`) reaching the Linux container untranslated, was looked up by
walking up its folders for a `GIULIA.md`. The walk ended at `.`, the
daemon's working directory, and started a project context, and a full
scan, of that folder. The graph build of that scan then failed on file
paths with no folder in common. A relative path is now answered as a
folder without a project (`needs_init`), and a graph built from such
file paths skips the compiled-code pass instead of failing.

## [0.4.0 – Build 249] — 2026-12-17 — Local-chat subsystem removed: command, approval and transaction endpoints, LLM providers and the CLI client; no chat history written into analysed projects; project switching in the monitor shows its progress

### Fixed — switching project in the monitor gave no feedback

Choosing another project on the graph page (`/ui`) read its status,
modules and graph before drawing anything: with a busy worker the page
showed nothing for tens of seconds, and a second choice made meanwhile
was redrawn back to the old project, so it had to be made two or three
times. The project is now shown at once, the previous graph cleared,
"Loading the graph of …" and "Reading…" shown, and the reads run in the
background. What leaves the canvas empty (loading, a scan in progress,
metrics being prepared, an error) is written in the middle of the
canvas, not as a line above it; a result that arrives after another project or a focus was
chosen is dropped. The project list is read again on every graph-ready
notice, so a project scanned while the page is open appears without a
reload. The page's script and style sheet are linked with the build
number (`/ui/assets/app.js?v=249`), so after an upgrade the browser
fetches the new ones instead of keeping the previous build's copies,
which left the canvas empty until a forced reload.

### Removed — the local-chat subsystem (breaking)

The self-hosted assistant deprecated since v0.3.8 is gone: Giulia's own
language-model loop, its providers (LM Studio, Anthropic, Groq, Gemini,
Ollama), the code-editing tools it called, and the command-line client
that drove it. Giulia calls no language model and never edits the
analysed source.

- REST: `POST /api/command`, `POST /api/command/stream`,
  `GET /api/agent/last_trace`, `GET /api/approvals`, `/api/approval/*`
  and `/api/transaction/*` answer 404. The daemon now has 82 REST
  endpoints (76 skills, 6 core routes).
- MCP: the `approval_*` and `transaction_*` tools are gone; 75 tools
  remain. Every other REST endpoint and MCP tool answers as before.
- The `giulia` command-line client (escript and the `giulia_client`
  Burrito release) is removed. REST and MCP are the interfaces.
- The environment variables `LM_STUDIO_URL`, `LM_STUDIO_MODEL`,
  `GIULIA_LM_STUDIO_URL`, `ANTHROPIC_API_KEY`, `GROQ_API_KEY`,
  `GEMINI_API_KEY`, `GIULIA_CLIENT_MODE` and `GIULIA_DAEMON_MODE` are no
  longer read. Started outside a container, the application now always
  starts the daemon (standalone role) instead of an empty client tree.
- The request event stream and history (`/api/monitor/stream`,
  `/api/monitor/history`) carry HTTP request events only; the inference,
  LLM and tool events no longer exist.
- Dependencies `burrito` and `exqlite` are dropped.

### Fixed — a project context wrote a chat-history database into the project

Starting a project context (on `/api/init`, `/api/ping` or the architect
brief of a project with a `GIULIA.md`) opened a SQLite database at
`.giulia/history/chat.db` inside the analysed project, and `/api/init`
created a `.giulia/history/` folder. Neither happens any more: in a
project folder Giulia writes only `.giulia/cache/` (and `GIULIA.md` on
`/api/init`). Existing `.giulia/history/` folders are left as they are.

Cache compatibility: the code digest changes, so every project's cache is
re-indexed once on its first load.

## [0.3.17 – Build 243] — 2026-12-17 — Burst profiles recorded and the observed node shown on the runtime page; observation and burst-detection fixes

### Added — the observed node on the runtime page

The Connection and observation panel of `/ui/runtime` shows, while an
observation runs, the observed node's latest sample (memory, processes,
run queue, reductions per second, ETS tables), a trend of the last 20
samples and its hottest processes with their message queues; and lists
the finished observations the worker holds, each opening its profile
(peak, notes, hottest modules). Before, the panel showed only the number
of samples sent.

### Fixed — observation samples reported reductions wrongly

The `reductions_per_sec` metric of the samples an observation sends to the
worker (`POST /api/runtime/ingest`) was always 0, and since build 239 the
node's total reductions. It is now the reductions per second since the
previous sample (0 for the first).

### Fixed — the monitor never recorded a burst profile

The monitor's collector detects a burst on the worker from its reductions,
but the runtime pulse did not report reductions: every sample read 0, no
burst was ever detected, and the Runtime page's burst profiles stayed
empty. `GET /api/runtime/pulse` (and the MCP pulse tool) now reports
`beam.reductions`, the node's total since it started. The collector
compares reductions per second rather than per sample, so its 500 ms
capture samples are measured against the same baseline as its 5 s idle
samples; per sample, a capture would have ended after three samples
however long the activity lasted.

Two more rules keep a capture from never ending (build 240). No burst is
detected until the baseline has six idle samples (30 s): a worker still
starting set a baseline far below its idle level, so the first activity
opened a capture that never fell back under it. A capture also ends after
240 samples (2 minutes) whatever the activity, saves its profile and
learns the baseline again.

A spike that falls back to the baseline with fewer than two capture
samples above it no longer produces a profile (build 243): a short
periodic job on the worker, seen in one idle sample, was saved as a
4-sample profile every few minutes. The monitor's status
(`profiles_count`, shown on the runtime page) now counts the saved
profiles; it counted those recorded since the monitor started, so it read
0 after a restart while the saved profiles were listed.

## [0.3.16 – Build 238] — 2026-12-16 — Monitor interface at /ui with configuration editing; static monitor pages removed; live re-indexing; facade detection and unused arity variants; scan and compile fixes

### Removed — the static Logic Monitor and Graph Explorer pages

`GET /api/monitor` and `GET /api/monitor/graph`, and their pages
`priv/static/monitor.html` and `priv/static/graph.html`, are removed: the
monitor interface at `/ui` on the monitor node covers their views. The
request event stream and history (`GET /api/monitor/stream`,
`GET /api/monitor/history`) and the observation endpoints
(`/api/monitor/observe/*`) are unchanged. The daemon now has 91 REST
endpoints and 81 skills; the MCP tools are still 80 (neither page was one).

### Added — runtime and storage pages in the monitor interface

`/ui/runtime` shows the worker's pulse (memory, processes, run queue, ETS,
uptime, warnings), the alerts the monitor's collector raises, a trend of
memory, processes and run queue over the last 20 samples and the top
processes by reductions, memory or message queue, refreshed every 5 s; the
burst profiles the monitor records (peak usage, hot modules, bottleneck
notes); the monitor's phase, and an observation of another BEAM node,
started (node, optional cookie, interval) and stopped from the page.

`/ui/storage` runs, for one project ready on the worker and on demand, the
L2 cache check, L1 against L2, L1 against L3 and the L2 compaction
(optionally pruning old ArcadeDB builds; confirmed in the browser first),
each with its verdict and full report, as the matching endpoints answer.

### Added — supervision tree in the monitor interface

The graph page has a Supervision tree panel: the project's supervisors and
their children in start order, with each supervisor's strategy, restart
types other than `permanent`, dynamic supervisors, conditional children and
child lists that are built at run time. It is read once per graph, in the
background, and a project module in the tree focuses the graph.

### Added — scan history

The Indexer records the newest 20 scans, refreshes and warm restores of
each project: kind (`scan`, `forced scan`, `refresh`, `warm restore`), start
time, duration, outcome (`ok`, `empty`, `unchanged`, `failed` with its
reason) and files indexed. The history is held in memory and starts empty
when the daemon starts. The status panel of the monitor interface shows the
latest entry and, unfolded, the full list.

### Added — graph filters in the monitor interface

The graph page filters the modules it has loaded by edge kind (`calls`,
`depends_on`, `implements`, `references`, and any other kind the loaded edges
carry), by minimum fan-in and fan-out, and by a cap on the modules drawn
(300 by default; the highest heatmap scores are kept). The focus module and
the selected module are always drawn. The page states how many loaded
modules the filters and the cap leave out. Changing a filter reads nothing
new from the worker; only the difference is sent to the browser.

### Added — configuration edited from the monitor interface, as local overrides

The files in `priv/config/` stay the shipped defaults. A file of the same
name in the override folder takes the default's place: `GIULIA_CONFIG_DIR`,
which `docker-compose.yml` sets and mounts from
`${GIULIA_CONFIG_OVERRIDES:-./config.local}` (git-ignored) in both
containers. The code digest covers the file in use, so an override also
invalidates stale caches at the next restart.

`/ui/config` on the monitor lists the files with the version in use and
edits one, as a form built from the file or as JSON text. An edit is
checked before it is saved: it must have the shape of the shipped default
(every key present, values of the same type) and pass the file's own
loader, as at startup; `scoring.json` takes no key the default does not
have. The form changes only the text of the edited values, so a saved file
keeps its layout and differs from the default by those values alone.
Saving applies the change at once on the worker and the monitor, without a
restart: `relevance.json` and `otp_checks.json` from the next request;
`scoring.json` and `dispatch_patterns.json` recompute every project's
metrics in the background (open graph pages update when done);
`live_reindex.json` takes effect on the poller; `dispatch_invariants.json`
and `scan_defaults.json` shape the index, so the page offers to rescan
projects (in full). *Back to default* removes the local version.

### Added — monitor interface at `/ui` (phase 1)

The monitor node (port 4001) serves a Phoenix LiveView page at `/ui` that
shows one project of the worker: index status, a dependency graph, module
details and analysis lists. The worker's request feed has its own page,
`/ui/requests`; a header menu switches between the two, keeping the
project. The graph opens on a
focus module and its neighbours to a chosen depth (0–3) instead of the whole
topology; a double-click adds a module's neighbours, modules under excluded
path prefixes (`test/` by default) and modules outside the project (such as
the `GenServer` behaviour) are left out unless asked for, and modules can be
grouped by name prefix. A click on a module spreads its neighbours around it and dims
the rest of the graph, as the Graph Explorer does; a second click, or a click
on the background, puts them back. Selecting a module shows its heatmap and change-risk entries,
unresolved calls and runtime hot spots. One analysis at a time (cycles, god
modules, facades, dead code, unprotected hubs, OTP risks, single-implementer
behaviours, isolated complexity, orphan specs, duplicates, unresolved calls)
lists its modules and highlights them in the graph. After a scan of the
project the page updates without a reload, sending the browser only what
changed. The page reads the worker over Erlang distribution; the monitor does
not index the projects it shows. `?project=` and `?focus=` select the project
and the focus module. Each panel folds to its title on a click of the title.
Each analysis has a plain name and a one-line explanation. A module chosen
from an analysis list or the focus field is also shown in the module details.
A project being scanned is shown as such (the graph appears when the scan
completes, also on a page opened before it), and a completed scan is shown
with its time; while the scanned project's metrics are still being
computed, the page says so. The status is refreshed in the background, so a
busy worker does not hold the page.

The monitor's `/api/...` routes and the existing `/api/monitor` and
`/api/monitor/graph` pages are unchanged; the worker serves no interface.
New dependencies: `phoenix`, `phoenix_live_view`, `phoenix_html`,
`phoenix_pubsub`. No asset build: Cytoscape.js is vendored.

### Added — the project's Elixir and OTP versions compared with the daemon's

`GET /api/index/status` (and the MCP `index_status` tool) for a project
includes `toolchain`: the Elixir requirement in its `mix.exs`, the Elixir and
OTP versions pinned in `.tool-versions` or `mise.toml`, the daemon's own
versions, and the mismatches: the daemon's Elixir does not satisfy the
requirement, a pinned Elixir differs in major or minor version, or a pinned
OTP release differs. `GET /api/knowledge/undefined_calls`, whose Elixir/OTP
export lists and `use` expansions come from the daemon, says so in `notes`
when there is a mismatch. The files are read as text, never executed.

### Added — isolated complexity in the heatmap

`GET /api/knowledge/heatmap?risk_type=isolated_complexity` (and the MCP
`knowledge_heatmap` tool with `risk_type`) returns the modules with high
complexity and low fan-in: a complexity of their own functions of at least 10
and at most one module depending on them (thresholds in `scoring.json` under
`heatmap.isolated_complexity`), with the thresholds used. Each module's own
complexity is used, not the heatmap's file-level figure, which every module of
a file shares. Modules in test files are left out. An unknown `risk_type`
answers 400. Without the parameter the response is unchanged.

### Fixed — a container restarted mid-compile blocked that project's compiles for an hour

Worker and monitor take turns compiling a project through a lock directory on
the shared build volume. A container restarted while it held the lock (a
`docker compose up -d` during a scan) left the lock behind, and both
containers then waited an hour before treating it as abandoned, with the
project answering 409 meanwhile. The lock now records its holder (node name
and a token drawn once per boot): a restarted node that finds its own earlier
run's lock takes it over at once. A lock held by the other node still waits
for it, with the hour as the fallback for a node that never returns.

### Fixed — requests during a scan answered "index changed during the request"

Since build 212, a successful answer for a project whose index generation
changed while it was computed is held back and the request run again. During
a scan the generation stays changed for the whole scan, so every request that
still answers during a scan (`GET /api/index/status`, which clients poll to
follow the scan, runtime and discovery requests naming the project) ended in
409 "the index of … changed during the request" after about six seconds. The
guard now applies only while the project is ready: during a scan, the
endpoints that need the index answer their own 409 "scan in progress" and the
others answer normally. A refresh keeps the project ready, so its write is
still guarded.

### Added — facade detection in god modules

`GET /api/knowledge/god_modules?include_facades=true` (and the MCP
`knowledge_god_modules` tool with `include_facades`) adds `facades`: shallow
pass-through modules with no private functions, at least 3 module
dependencies, a total function complexity of at most 5, and at least 75% of
their public functions being delegations (a `defdelegate`, or a body that is
a single call to a function of another module); thresholds in `scoring.json`
under `god_modules.facades`. Each lists `delegation_ratio`, `delegates_to` and
`delegation_depth`, the facades on the longest facade -> facade chain starting
at it. Without the parameter the response is unchanged.

### Added — unused arity variants in dead code

`GET /api/knowledge/dead_code?group_by=mfa` (and the MCP `knowledge_dead_code`
tool with `group_by`) adds `unused_variants`: functions defined at several
arities where some arities are used and others are not. Dead-code detection
counts a function as called when it is called at any arity, since a definition
with default arguments accepts several, so these never appeared as dead. Each
arity is now judged on its own: a call reaches an arity when it falls within
that definition's default-argument range; callbacks, router actions, dispatch
patterns and references count as uses, as in dead-code detection. A call
written with `|>` now counts the piped value as its first argument; it used to
be recorded one argument short, which dead-code detection's any-arity rule had
hidden. Without the parameter the response is unchanged.

### Added — behaviours with a single implementer

`GET /api/knowledge/integrity?include_single_impl=true` (and the MCP
`knowledge_integrity` tool with `include_single_impl`) adds `behaviours`, each
project behaviour with its `implementer_count` and `callbacks`, and
`single_impl`, the behaviours exactly one module implements: abstractions
without polymorphism. Only the project's own behaviours (modules declaring
`@callback`) are listed. Without the parameter the response is unchanged.

### Added — live re-indexing

Projects in use are now brought up to date without a manual scan. A project
named by a REST request or MCP tool call within the last 30 minutes is
checked every 5 seconds; once its changed, added or deleted files have stayed
the same (same modification times and sizes) for two consecutive checks, it
is refreshed in the background, as `POST /api/index/scan` does: the project
keeps answering from its previous index meanwhile. A save burst, a checkout or
a formatter run is one refresh, and files that did not change since their last
refresh (one that fails to parse, for example) are not refreshed again until
they change. On a project of about 400 files an edit reaches the index about
30 seconds after the last save. Settings in the new
`priv/config/live_reindex.json` (`enabled`, `poll_seconds`, `quiet_polls`,
`active_minutes`); it is not part of the code digest, so editing it drops no
cache.

### Changed — re-indexing an indexed project no longer takes it offline

`POST /api/index/scan` without `force` for a project that is already indexed
now refreshes it instead of rescanning it: the files changed, added or
deleted since they were indexed are re-parsed, the project is compiled and
its graph built in the background, and the new index replaces the old one in
one step. Until then every endpoint keeps answering from the previous index
instead of answering 409 for 20–60 seconds. The response reports
`"status": "refreshing"` (`"scanning"` for a forced scan or a project not
indexed yet, which behave as before). While a refresh runs, REST responses
carry `x-giulia-index-refreshing: true`, the MCP freshness `_meta` carries
`refreshing: true`, and `GET /api/index/status` shows `refreshing`; the
outcome of the last refresh is in `last_refresh`. A refresh that fails keeps
the previous index; one that dies while writing its result leaves the project
`failed` and starts a full scan. The changed files handed over by the restore
at startup are refreshed the same way, so a project restored from its cache
answers while they are re-indexed.

### Fixed — MCP `index_scan` ignored `force`

The `index_scan` tool declared a `force` parameter but always ran a non-forced
scan. It now honours `force` as `POST /api/index/scan` does.

### Fixed — an answer could mix the old index and the new one

A request reads a project's index through many separate lookups. A scan
that started while the request ran (a forced scan clears the index first)
could make one answer combine parts of the old index and parts of the new
one, or come from a half-cleared index. Each project now has an index
generation that changes when a scan starts and when it ends. A successful
answer that reads a project's index is sent only if the generation did not
change while it was computed; otherwise the request runs again, up to three
times, then answers 409 ("the index of … changed during the request",
retry). This applies to every `GET` and to `POST` `briefing/preflight`,
`plan/validate` and `knowledge/pre_impact_check`, over REST and MCP alike.
Requests that change state, such as `POST /api/index/scan`, are never run
twice.

### Fixed — metrics served from the previous graph after a scan

After a scan published its graph, the cached metrics (`heatmap`,
`change_risk`, `god_modules`, `dead_code`, `coupling`) of the previous
graph kept being served for several seconds, until the new ones were
computed. A cached metric now carries the version of the graph it was
computed from and is served only while that graph is the current one;
until the new metrics are warmed, they are computed on request.

### Changed — MCP is off until a key is set

`docker-compose.yml` set a fixed default for `GIULIA_MCP_KEY`, so every
installation from the stock compose file had `/mcp` enabled with a token
published in the repository. The compose file now passes the variable
through with no default: MCP stays off (and `/mcp` answers 401) until a
key is set, for example in `.env`. An empty `GIULIA_MCP_KEY` no longer
starts the MCP server. An installation that relied on the old default
sets a key of its own and updates its MCP client configuration.

### Fixed — monitor logged "ArcadeDB unreachable" every five minutes

The monitor container started the ArcadeDB snapshot indexer and
consolidator like the worker, but the compose file gives only the worker
an `ARCADEDB_URL`, so every reconcile pass failed with
`ArcadeDB unreachable: :nxdomain`. The cross-build history belongs to
the worker, which analyses the projects: the monitor no longer starts
either process or sends snapshot notices, so two nodes never write and
prune the same project's history.

## [0.3.15 – Build 210] — 2026-12-15 — Race-free change detection and index freshness; mix.lock left untouched; client documentation served by the daemon; scan, monitor and report-rules fixes

### Fixed — the index could claim to be current while holding an old version of a file

Three races between editing and scanning, and one missing cleanup:

- A file's content hash was taken from a second read after the parse. A
  save between the two stored the old AST with the new file's hash, and
  the file was then reported up to date, with no stale flag, until it was
  edited again. Each file is now stat'ed, read once, and parsed and hashed
  from the same bytes.
- The modification time was taken after the read, so it could belong to a
  newer version than the content. It is now taken before the read.
- An unchanged modification time was taken as proof that a file was
  unchanged. File times have one-second resolution, so an edit in the same
  second as the read went unnoticed. The read time is now recorded, and a
  file modified within two seconds of its read is compared by content.
- A scan without `force` never removed a deleted file: its AST stayed in
  memory and in the cache, its modules in the graph, and the index status
  kept reporting it as deleted. Files found missing are now removed.

Cache compatibility: the L2 schema version is now 11, so every project's
cache is re-indexed once on its first load.

### Fixed — the xref compile could change an analysed project's mix.lock

The compile that gives the daemon a project's BEAM files runs
`mix deps.get` in the project folder, and `deps.get` rewrites `mix.lock`
when a dependency is not locked yet or when the daemon's Hex writes the
entries differently from the project's. The daemon then left a modified
(or new) `mix.lock` in the project. The lock is now put back as it was,
or removed if the compile created it, once the compile is done. A lock
changed during the compile by something else (a `mix deps.get` on the
host) is left alone. Worker and monitor no longer compile the same
project at the same time; the second waits for the first.

### Added — client documentation served by the daemon

A client's local copy of `SKILL.md` or `REPORT_RULES.md` can be missing or
older than the running daemon, with nothing to say so. Both documents are
now embedded at compile time and served by the daemon, so the text always
matches the build that serves it.

- `GET /api/discovery/docs` lists the documents (`skill`,
  `report_rules`) with their SHA-256, size and build.
- `GET /api/discovery/docs?name=<doc>` returns one document's text.
  With `&sha256=<hash of the local copy>` the answer says `current`
  true or false, and includes the text only when the copy is stale.
- MCP tool `discovery_docs`, same parameters and answers.

### Fixed — first architect brief, ping or init rescanned an indexed project

The first request that starts a project's context (`GET /api/brief/architect`
reading the constitution, `POST /api/ping`, `POST /api/init`) started a full
scan of the project, even when it was already indexed and ready: the project
was recompiled, its graph rebuilt, and scan-gated endpoints answered 409 for up
to a minute. A context now scans only a project that is not indexed yet, or
whose last scan ended `empty` or `failed`.

### Fixed — report rules endpoints

- `GET /api/intelligence/report_rules` always answered 404: it looked for the
  file in `priv/` and in the build folder, where it never is. It now returns
  the rules.
- `GET /api/discovery/report_rules` and both MCP tools read the rules from a
  hard-coded `/projects/Giulia` path, so they had no content unless Giulia's
  own checkout was mounted there. The daemon now embeds its own
  `docs/REPORT_RULES.md` at build time (the Docker image copies the file);
  a project's own `docs/REPORT_RULES.md` still takes precedence.
- `GET /api/discovery/report_rules` declares its optional `path` parameter,
  so the MCP tool accepts it too.

### Fixed — plan validation crashed on a text plan

`POST /api/plan/validate` (and the MCP tool) crashed with HTTP 500 when `plan`
was text rather than a map — the form the documentation used to show. It now
answers 400 with a message saying `plan` must be a map of `modules_touched`
and `actions`.

### Fixed — full scan fails on a file starting with a remote call

A full scan logs the structure of the first file it finds, usually
`mix.exs`. When that file began with a top-level remote call, such as
`Code.require_file("…")` before `defmodule`, or consisted of an
anonymous function call, the log step raised and the whole scan ended
with the project `failed` and nothing indexed. The file is now
described and the scan continues.

### Fixed — overlapping scans of one project

A scan request for a project whose scan was still running started a
second scan alongside the first; a forced request did the same. Both
ran the whole post-scan work (compile, graph build, embeddings), and the
first one's results could land after the second's. On the monitor
container this happened at every start: its boot scan and the restore
from the persistent cache each requested a scan of the same project.
The restore also reported the project `idle` while the boot scan was
still running, so the status, and the monitor's own boot sequence,
treated an unfinished project as ready.

A project now has at most one scan at a time. A scan request, forced or
not, for a project that is `scanning` or `building` is ignored and
logged; `POST /api/index/scan` answers `"status": "scanning"` as before.
A restore from the cache no longer changes the status of a project
whose scan is running.

### Fixed — project reported ready before its graph was built

After a scan, the project's status moved from `building` to `idle`
right after the compile step, while the knowledge graph was still being
built in the background. For up to tens of seconds, graph-backed
endpoints answered from the previous graph, or from none, for a project
reported ready, and a restart in that window lost the new graph, since
it had not been persisted yet. `idle` now means the graph is built,
stored and persisted; metric caches and embeddings are still filled in
afterwards and are computed on demand until then. A graph build that
fails now leaves the project `failed` with the reason; it used to leave
an empty graph behind a project reported `idle`.

### Fixed — monitor boot waits on another project's status

The monitor container ends its boot phase once the project it watches
is ready. It read the status of the most recently active project
instead, so another project reported `idle` let it move on while its
own project was still being scanned or built. It now reads the status
of the project it watches.

### Fixed — monitor never connects when its project scan fails

The monitor's boot phase ended only when its project became `idle`. A
scan that ended `failed` (including a failed graph build) or `empty`
kept the monitor in its boot phase for good: it never connected to the
worker and took no runtime profiles. It now logs a warning with the
outcome and connects anyway; profiles taken without a knowledge graph
carry no static data for the modules involved.

### Fixed — AST cache checked twice at startup

At startup, the restore from the persistent cache checks every file of
each project against its cached AST. When files had changed, it started
a scan, and that scan checked the whole cache again before re-indexing
the same changed files; on a project of a few hundred files this added
about ten seconds to every start. On the monitor container, the
monitor's own boot scan and the restore also checked the same project's
cache at the same time. The restore now hands its list of changed files
to the scan, which re-indexes them without a second check, and leaves a
project whose scan is already running to that scan.
`Giulia.Context.Indexer.scan/2` takes the list as the `:stale_files`
option.

### Removed — diagnostic logging in the scan

A scan logged four to six `info` lines for every file it parsed
(`ANALYZE:`, `extract_modules found`, `extract_functions found`,
`EXTRACT:`), a structure dump of the first file of every full scan, and
an `=== ETS DEBUG ===` block after every scan: some 2,000 lines for a
scan of a few hundred files. These are gone; per-file warnings and
errors (`EXTRACT FAILED`, parse errors) are still logged. The
diagnostic functions behind the two dumps, `Giulia.AST.Analysis.debug_file/1`
(with its `Giulia.AST.Processor` delegate) and
`Giulia.Context.Store.debug_inspect/1`, are removed.

### Fixed — 15 Dialyzer checks took the default severity

The Dialyzer `severity_map` in `priv/config/enrichment_sources.json`
keyed 15 of its 47 entries on a long form of the check name
(`call_to_missing_function`, `pattern_match_covered`,
`improper_list_construction`, …), while dialyxir emits the short name
(`call_to_missing`, `pattern_match_cov`, `improper_list_constr`, …).
Those entries never matched, and the findings took `default_severity`
(`warning`) instead of their configured severity; 12 of them were meant
to be `error`. All 47 keys now match the names dialyxir emits.
`improper_list_constr` is mapped to `warning` rather than `error`: in
library code an improper list is usually deliberate iodata.

A check name that has no `severity_map` entry is now logged as a
warning, once per tool and name, instead of falling back to
`default_severity` without a trace.

### Fixed — projects lost after a daemon update until scanned by hand

Cached graphs and metrics are tagged with a digest of the code and
configuration that produce them. When an update changed that code, the
restore at startup dropped every project's cached graph, as intended,
but did nothing else: the projects were reported as never scanned, and
every endpoint that needs an index answered 409 until each one was
scanned by hand. The first request for such a project now starts a
non-forced scan of it, which restores its cached ASTs and rebuilds the
graph; the request gets the usual 409 "scan in progress" response, and
the project is ready about a minute later. Only projects that are
actually requested are rebuilt, and only a path this node holds a cache
for on disk is scanned this way. A project whose last scan failed is not
retried automatically.

### Added — answers say when the index is behind the files

The index changes only when a project is scanned, so between an edit and
the next scan every answer describes the old code, with nothing to say
so. The daemon now compares a project's index with its files on disk:
files whose content changed since they were indexed (a file only touched
is not counted), files added and files deleted. The comparison is cached
per project for 15 seconds and dropped when a scan completes.

- `GET /api/index/status` (and the MCP `index_status` tool) include the
  report as `freshness`.
- Every REST response for an indexed project whose files differ from the
  index carries `x-giulia-index-stale: <count>`; the body is unchanged.
- Every MCP tool result for such a project carries the report in `_meta`
  under `giulia/index_freshness`; the content is unchanged.

The index is not refreshed automatically: `POST /api/index/scan` brings
it up to date.

### Fixed — project reported ready at startup before its index was loaded

At startup, the restore from the persistent cache reported a project
ready as soon as its graph was restored, and only then loaded the cached
ASTs into memory. In between, AST-backed endpoints (`/api/index/modules`,
`module_details`, callbacks) answered from an empty index for a project
reported ready. The ASTs are now loaded before the project is reported
ready.

### Changed — undefined calls: dependencies read from their source

On the source route of `GET /api/knowledge/undefined_calls` (test files,
and files without a fresh `.beam`), every call made through a `use` or an
`import` of a dependency was unverified, since only project and
Elixir/OTP modules were expanded. Dependency modules are now read from
the project's dependency folder (the one the xref compile fetches into,
else the project's own `deps/`), so the versions are the project's. Only
the files defining the modules in question are parsed; their `__using__`
and `__before_compile__` quote bodies, imports and public functions and
macros are read the way a project module's are. Dependency code is never
loaded or run. A dependency whose source is not found, or whose
`__using__` cannot be read statically, stays a `use`/`import` cause as
before.

A call inside the arguments of a dependency macro is never a finding: a
macro may take its arguments as syntax rather than code (StreamData's
`gen all x <- ...`, query DSLs). Such a call is unverified with the new
cause `dependency_macro_argument M.f/n`. Calls inside Elixir/OTP and
project macros are classified as before.

Each call recorded by the source walker now carries an `id` and the `id`
of the nearest call it is an argument of.

### Fixed — touched files checked from source although compiled

`GET /api/knowledge/undefined_calls` checks a file on the compiled route
only when its `.beam` is fresh, and judged freshness by modification time
alone: a source newer than its `.beam` was stale. Mix decides what to
recompile by content, so a file touched without being changed (a git
checkout or pull, a branch switch, a copy) keeps its older `.beam`, and
the file was checked from source from then on, with every call made
through a dependency's `use` or `import` reported unverified, until its
content changed. A source is now also fresh when it was last modified
before the start of the project's last successful compile, which compared
its content. Without a successful compile since the daemon started, the
rule is unchanged.

### Fixed — telemetry performance notice at every start

The monitor's two telemetry handlers were attached as local function
captures, so every start logged telemetry's notice that a local function
handler costs a performance penalty, and each event paid it. They are now
attached as remote captures.

### Changed — report rules: structural dependency cycles are P2

`docs/REPORT_RULES.md` ranked every dependency cycle P0. Cycles are now
classified first. A cycle whose modules are all defined in one file
(typically a struct and the exception beside it), or a two-module cycle
between a behaviour and the module that dispatches to its
implementations, is structural: it is listed with its classification
and ranked P2. Every other dependency cycle stays P0.

### Fixed — index status documentation

The `GET /api/index/status` reference showed the scan state under a
`state` key; the response carries it under `status`. The reference and
the endpoint's discovery notes now list all five values (`scanning`,
`building`, `idle`, `empty`, `failed`) and what each means.

## [0.3.14 – Build 191] — 2026-12-14 — MCP library 2.2; xref compile outcome in the index status; warm restore, Merkle root and compile-folder fixes

### Changed — MCP protocol versions

The MCP server library `anubis_mcp` moved from 1.0 to 2.2. The `/mcp`
endpoint supports MCP spec versions 2025-03-26, 2025-06-18, 2025-11-25
and 2026-07-28 (2026-07-28 requests carry the `_meta` protocol fields
that version requires). Clients on 2025-03-26, 2025-06-18 or 2025-11-25
see the same tools, resource templates and tool results as before.

**Spec version 2024-11-05 is no longer offered.** An `initialize`
request for 2024-11-05 succeeds, and the server answers with protocol
version 2025-11-25 instead, as MCP version negotiation provides. A
client that continues the session on that version can list and call
tools as before. A request whose `MCP-Protocol-Version` header names a
version the server does not support, 2024-11-05 included, is refused
with HTTP 400 and JSON-RPC error -32022, "Unsupported protocol version".
Clients written for 2024-11-05 do not send that header, which spec
version 2025-06-18 introduced. The error's `data.supported` field lists
only 2026-07-28, although 2025-03-26, 2025-06-18 and 2025-11-25 are
accepted.

Each tool's `inputSchema` now carries a `"$schema"` key naming the JSON
Schema 2020-12 dialect. The properties and required fields are unchanged.

The REST API is not affected.

### Fixed — AST-backed endpoints empty after a restart

On boot, a project restored from the persistent cache had its graph and
metrics back but not its parsed source files. Until the next scan,
`GET /api/index/modules` returned 0 modules, `module_details` answered
"not found in index", and `stats` reported 0 behaviours, while the
project's status showed it as ready. The restore now also loads the
cached parse results for every file whose content is unchanged. When
any file has changed or been added since the cache was written, or the
cache cannot be used, a normal scan starts instead; until it finishes,
those endpoints answer "scan in progress" (HTTP 409), as during any
other scan. The restore runs in the background and takes a few seconds
on a project of about 400 files, because it compares each file with the
cache.

### Fixed — `merkle_root` differs for identical source

`merkle_root` (in `GET /api/index/status` and `POST /api/index/verify`)
could differ between two daemons indexing the same files, such as the
worker and the monitor, and could change across a restart of one daemon
with no file changed. Each file's hash depended on the order in which
the running VM had first seen the names used inside the parsed data, not
only on the data. The hash now depends only on the parsed data, so the
same files give the same root on every daemon running the same OTP major
release. Cached-data compatibility: the cache schema version is bumped,
so the first start after the upgrade rescans each project once.

### Added — xref compile outcome in the index status

Each scan compiles the project with `mix compile` so that xref can add
call edges to the graph. When that compile failed, the failure was only
logged: the graph was built with xref call edges from whatever BEAM
files an earlier compile had left, and nothing in the API showed it. A
dependency whose requirement in `mix.exs` was raised past the version
compiled earlier is one way this happens: Mix stops with "Unchecked
dependencies" on every following scan.

`GET /api/index/status` (MCP `index_status`) now carries `compile`, the
outcome of the project's last xref compile since the daemon started:
`status` is `ok`, `failed`, `skipped` (no `mix.exs`, or the daemon's own
source tree) or `not_run`, with `exit_code`, the last 500 characters of
the compiler `output` on failure (where Mix prints the error), and `at`. On `failed` the graph keeps
the earlier xref call edges, which may not match the current source.
The field is new; existing fields are unchanged.

### Fixed — scanned projects share dependency and build folders

The compile each scan runs for xref used one dependency folder for every
scanned project, and that folder was also the daemon's own. Projects
that lock different versions of the same dependency overwrote each
other's copies, so each scan refetched and recompiled them, and a
`mix deps.get` for one project could change the daemon's dependencies.
`mix deps.get` also ran without the project's build folder, so what it
fetched was never marked for recompiling there. In the two-container
setup, the worker and the monitor compiled each project into the same
build folder, often at the same moment, and one of the two compiles
could fail.

Each project now gets its own dependency folder, and the worker and the
monitor each get their own dependency and build folders per project.
`mix deps.get` and `mix compile` both run with the project's folders.
The first scan of each project after the upgrade fetches and compiles
its dependencies once more, on each container. Disk use grows
accordingly. The shared build folders of earlier versions,
`/tmp/giulia_build/targets/<hash>-test`, are no longer used.

## [0.3.13 – Build 187] — 2026-12-11 — Dead-code detection covers functions with arguments; search and ArcadeDB fixes

### Changed — dead-code output

`GET /api/knowledge/dead_code` (MCP `knowledge_dead_code`) reports far
more functions than before. The call collector counted a function's own
definition head and `@spec` as calls to it, so every function with
arguments looked used and only zero-arity functions could be reported.
Definition heads and typespec bodies (`@spec`, `@callback`,
`@macrocallback`, `@type`, `@typep`, `@opaque`) are no longer counted;
guards and default-argument values still are. Two call forms the head
had been masking are now recognised: a `defdelegate` records a call to
its target (under the `as:` name when given), and a local capture
`&name/arity` records a local call. `start_link/1` joins the implicit
functions exempted from dead code, since the default `child_spec/1`
calls it. On this repository the report moved from 17 functions (all
zero-arity) to 131. Earlier dead-code figures, and any report scores
built on them, undercounted unused functions.

### Changed — Docker hostnames and node names

The compose services use dotted hostnames, `giulia-worker.local` and
`giulia-monitor.local`, so the long-name Erlang nodes (`--name`) are
valid and the monitor can connect to the worker. Node names are now
`worker@giulia-worker.local` and `monitor@giulia-monitor.local`, and the
default `GIULIA_CONNECT_NODE` is `worker@giulia-worker.local`. Anything
that addresses the old `worker@giulia-worker` name must be updated.
Remote applications started with `--name app@<ip>` are unaffected.

### Changed — ArcadeDB

ArcadeDB 26.12.1 is the tested version (was 26.4.2). It answers 409
when a database or property already exists; the client treats that, as
it did 400 and 500, as already present. Older servers keep working.

### Fixed

  - `search_code` (REST `GET /api/search`, MCP `search_code`) never ran
    regular expressions in its default case-insensitive mode: an invalid
    compile option made every pattern fall back to a literal substring
    search. Patterns are now compiled as regexes.
  - A caller-supplied regex that backtracks catastrophically could pin a
    scheduler indefinitely. Matching is bounded by PCRE match limits; a
    pattern that hits them returns `{:error, :pattern_too_expensive}`
    (HTTP 400; an explanatory MCP error).
  - A failure in the post-scan pipeline was logged and the project was
    then reported `idle`, as if the build had succeeded. The project now
    moves to `failed` with the reason.
  - `GET /api/knowledge/verify_l2` failed the metrics check when the L1
    metrics cache was cold (empty after a restart) while L2 held the last
    persisted metrics. An empty L1 now reports `incomplete`, as the graph
    and AST checks already did, and no longer fails the overall result.

## [0.3.12 – Build 182] — 2026-12-11 — Behaviours in module details; persistence fixes; OTP 28

### Added

  - `GET /api/index/module_details` (MCP `index_module_details`) names a
    module's behaviours and a behaviour's implementers. `Behaviours:` lists
    the module's `@behaviour` declarations, external ones included (short
    names resolved through the file's `alias` entries); `Implementers:`, on
    a behaviour module, lists the project modules that declare
    `@behaviour` for it. Only `@behaviour` counts — `use` does not. Imports
    are recorded per file, so a file's `@behaviour` lines belong to its
    first module.

### Changed — schema_version

`Giulia.Persistence.Store.@schema_version` bumped from **8 to 9**.
`@behaviour X` is now recorded in a file's imports as `type: :behaviour`;
it was `type: :use`, indistinguishable from `use X`. Graph `:implements`
edges and analysis output are unchanged. Cached ASTs from v8 carry the old
type and are invalidated on next load: each project cold-rescans once.

### Changed — runtime and dependencies

  - Docker base image `elixir:1.19-otp-28-slim` (OTP 28.5, Elixir 1.19.7,
    Debian 13); was OTP 27. `.tool-versions` matches. The first start
    after upgrading recompiles all dependencies.
  - Security updates: bandit 1.15, plug 1.20, mint 1.11, db_connection
    2.10, ecto 3.15, decimal 3.2. `mix deps` reports no vulnerable
    packages.
  - Embeddings stack: nx/exla 1.1 (XLA 0.11, built with clang), axon 0.9,
    bumblebee 0.8. Semantic search results are unchanged.
  - Other updates: sourceror 1.13, libgraph 0.17, req 0.7.5, exqlite 0.44,
    owl 0.13.1, burrito 1.6. Analysis output is unchanged.

### Fixed

  - `GET /api/knowledge/verify_l2` returned HTTP 500 on any project with
    an OTP supervision tree: supervision edge labels became map keys that
    could not be encoded as JSON. Labels are now collapsed to their tag.
  - A forced scan of a project with a populated cache failed: clearing
    its cache deleted keys one at a time, one disk sync each (83 s for
    ~1,100 keys on a Docker Desktop bind mount), past the 30 s call
    timeout. The keys are now deleted in one transaction (10 ms).
  - A scan task that died left the project in `scanning` until the
    daemon restarted, and every scan-gated endpoint answered 409. The
    project now moves to `failed` and can be rescanned.
  - A project cache stopping during a write-behind flush crashed the
    writer process, dropping every other project's pending writes. The
    failure is now contained to that project and logged.

  - The CubDB lifecycle process (`Persistence.Store`) crashed when a
    project's cache directory could not be created (for example, a regular
    file in its place). Every open project cache is linked to that process,
    so all of them went down with it. Opening now returns
    `{:error, reason}`; the process and the other caches stay up, and the
    caller falls back to a cold scan.

  - `GET /api/knowledge/call_sites` returned 0 for a project function called
    without its module (a local call, private functions included, or a call
    to an imported function), with no indication that anything was missed.
    Unqualified calls now match `Mod.fun` when they are inside `Mod` or
    `Mod` is imported in their scope, piped calls included; each site
    carries `form` (`remote`, `local` or `imported`). An empty result
    carries a note naming the call forms that are not seen.

## [0.3.11 – Build 178] — 2026-12-07 — Undefined calls and call sites

### Added

  - `GET /api/knowledge/call_sites` (MCP `knowledge_call_sites`): every call
    site of a remote function — project, dependency, Elixir or OTP — matching
    `mfa` patterns (`:ranch.*`, `GenServer.call/2`), in any formatting
    (piped, split across lines, through aliases), with one argument
    resolved through literals, aliases, `__MODULE__`, module attributes and
    block-local variables, or reported unresolved with a reason and counted.

  - `GET /api/knowledge/undefined_calls` (MCP `knowledge_undefined_calls`):
    calls whose target function does not exist — not defined, defined
    with another arity, or private — in project code. Files with a fresh
    `.beam` are checked with `:xref`; other files (`*_test.exs`, paths only
    `MIX_ENV=dev` compiles) from source, through each call's lexical scope,
    with `use` and `@before_compile` expanded (project `__using__` quote
    bodies, `ExUnit.CaseTemplate` `using` blocks, Elixir/OTP modules in the
    daemon). Calls that something in scope could define but source analysis
    cannot see are reported as unverified, grouped by cause; a failed
    expansion marks the module incomplete. The response lists each file's
    route and the project's compile coverage.

### Changed

  - Call and function-reference edges resolve names through the lexical
    scope of each function instead of one alias table per file.
    `alias ..., as:` and `require ..., as:` now resolve under the chosen
    name (previously the last segment of the aliased module was used). A
    directive at module level applies to the rest of that module and to
    modules nested after it, but no longer to sibling modules in the same
    file; a directive inside a function body applies to that function only.
  - Unqualified calls resolve through `import` of project modules,
    honouring `only:` and `except:`, as new `{:calls, :import}` edges
    (previously they were assumed local and dropped when no local function
    matched). Module-level edges are promoted from them as from other
    function call edges.
  - Use-injected import edges (`{:calls, :use_import_ref}`) credit a
    `defmacro __using__` to the module that defines it and apply a `use`
    only to the module whose scope contains it; previously both were
    attributed to the first module of the file.

  - Target projects are compiled with `MIX_ENV=test` instead of
    `MIX_ENV=dev`, into a separate build directory, so modules under
    test-only `elixirc_paths` (typically `test/support`) have BEAMs and
    take part in xref module edges. `GET /api/index/status?path=` reports
    `compile_coverage`: paths that the `:dev` clause of `elixirc_paths`
    compiles and the `:test` clause leaves out are listed in
    `missing_paths`, with `complete: false`.
  - Import entries keep their options: `only:`/`except:` for `import`
    (as `"name/arity"` lists, or `"functions"`/`"macros"`/`"sigils"`),
    `as:` for `alias` and `require`, and the option expression for `use`.
    A non-literal option is recorded as `"unresolved"`. Imports of Erlang
    modules (`import :math`) are now recorded.

### Fixed

  - `defrecord`/`defrecordp` (bare or `Record.`-qualified) and
    `defexception` defined functions that were not indexed. Records now
    yield `name/0..2` and exceptions `exception/1` (plus `message/1` when a
    `:message` field exists). These entries carry `generated` in function
    listings and are never reported as dead code or as missing a `@spec`.
  - `def unquote(name), do: ...` was indexed as a function named
    `unquote/1`, and `def unquote(name)(args)` was skipped without trace.
    Both are now recorded as definition gaps (`definition_gaps` in the
    file's index entry: `computed_def`, `computed_record`,
    `computed_exception_fields`) and never as functions.

  - The daemon no longer blocks while a project is scanned from its warm
    cache: the staleness check and cache restores run in the scan task,
    so status requests answer immediately instead of timing out.
  - Heatmap and unprotected-hubs computation read each module's complexity
    from the index instead of re-parsing its file, and look up test files
    in one walk of `test/` instead of up to three directory scans per
    module.

Cached index data from earlier builds is re-extracted on first start.

## [0.3.10 – Build 169] — 2026-12-07 — Behaviour, supervision and module-detail correctness

### Fixed

  - `@callback` declarations with a `when` clause
    (`@callback f(x) :: x when x: term()`) were not extracted. They are now,
    so module details list them and `/api/knowledge/integrity` checks
    implementers against them.
  - Callbacks were attributed to the first module of their file. Each
    callback now belongs to the module that declares it, including nested
    modules and files that define several modules.
  - `/api/knowledge/stats` always reported `type_counts.behaviours: 0`. It now
    counts the project modules that declare `@callback`.
  - `/api/knowledge/impact` `function_edges` for module `M` included the
    functions of child modules (`M.Child.f/1`), listed as `Child.f/1`. Only
    `M`'s own functions are listed now.
  - Modules defined with an atom name (`defmodule :codec do`) were not indexed,
    and `@behaviour :supervisor` was not recorded. Both are now. An atom module
    is named by the atom (`codec`), or by the Elixir module for
    `:"Elixir.Foo"`, and is not prefixed by an enclosing module.
  - `/api/index/module_details` cut moduledocs at 200 characters. The full
    moduledoc is returned now; `@moduledoc false` modules have no moduledoc
    section.

### Added

  - `/api/knowledge/integrity` reports `behaviours_checked` and
    `implementers_checked`. A `consistent` status with both at 0 means no
    behaviour was checked.
  - `/api/knowledge/supervision` reads supervisors written against the Erlang
    behaviour: in modules declaring `@behaviour :supervisor` or
    `use Supervisor`, the `{:ok, {flags, child_specs}}` returned by `init/1`
    becomes a declaration. Map and `{strategy, intensity, period}` flags, and
    map and six-element tuple child specs, are recognised. A child list that
    cannot be resolved statically is flagged `children_unresolved`.

Cached project data from earlier builds is re-extracted on the first scan
after upgrading, because the build number changed.

## [0.3.9 – Build 168] — 2026-12-04 — Test files indexed; text-search file pattern and result limit

### `test/` added to the default scan roots

`source_roots` in `priv/config/scan_defaults.json` now includes `test`, so
every `.ex` / `.exs` file under a project's `test/` directory is indexed,
`*_test.exs` files included. `test/support` and `test/test_helper.exs`
stay listed; overlapping roots are de-duplicated by file path, so no file
is indexed twice.

Observable effects:

  - Modules defined in test files are graph vertices. A module referenced
    from inside `test`, `describe` or `setup` blocks has the referencing
    test module among its dependents (module-level reference edge).
    Function-level call edges are still produced only from `def` / `defp`
    bodies, so calls made directly inside test blocks have no
    function-to-function edge.
  - Graph-wide analyses (dead code, heatmap, conventions, god modules,
    change risk, coupling, cycles, stats) now include test modules.
    Responses carry no dedicated test flag; the module's file path, where
    returned, identifies it.
  - Existing project caches pick up the new files as new entries on the
    next scan. `POST /api/index/scan` with `force: true` rebuilds from
    scratch.

### `GET /api/search`: `file_pattern` and `max_results`

  - The REST route and the `search_text` MCP tool forward `file_pattern`
    and `max_results` to the search. Defaults are unchanged (`*.ex`, 20),
    so test files (`.exs`) are only searched when `file_pattern` asks for
    them.
  - Fixed: brace patterns such as `*.{ex,exs}` matched no file — the
    single-extension form was matched first and produced the extension
    `.{ex,exs}`. Brace lists are now expanded to one extension per entry.

### Known issue

After a daemon restart, a project restored from the warm cache can return no
text-search matches, even for patterns present in its files, until it is
rescanned with `POST /api/index/scan` and `force: true`.

## [0.3.8 – Build 161] — 2026-04-29 — Config-driven dispatch invariants + relevance filter on noisy endpoints

Two slices, both user-visible.

### `?relevance=high|medium|all` on `dead_code`, `conventions`, `duplicates`

A single shared parameter that lets clients trade noise for signal on
the three highest-volume listing endpoints. Invariant: missing or
unrecognised value → `all` (current default — fully backwards compatible).

  - `/api/knowledge/dead_code?relevance=high` → only `:genuine` entries.
    `medium` → `:genuine + :uncategorized` (matches existing `actionable`
    rollup).
  - `/api/knowledge/conventions?relevance=high` → only `severity: "error"`
    violations. `medium` → error + warning. Filter applies to `by_file`
    grouping and recomputes `total_violations` + `by_severity` +
    `by_category` so the response shape stays consistent with the
    unfiltered call.
  - `/api/knowledge/duplicates?relevance=high` → tightens the cosine
    threshold to **0.95** (very-likely true duplicates). `medium` → 0.90.
    A user-supplied `?threshold=` HIGHER than the bucket wins (relevance
    can only tighten, never loosen).

Same `relevance` arg available on the equivalent MCP tools
(`knowledge_dead_code`, `knowledge_conventions`, `knowledge_duplicates`).
Bucket boundaries live in `priv/config/relevance.json` and are tunable
without recompile — same persistence pattern as `ScoringConfig` /
`DispatchPatterns` / `DispatchInvariants` / `ScanConfig`.

Closes a long-standing LLM-context-pollution complaint: agents asking
for `dead_code` against a large project no longer have to manually
filter `library_public_api` / `test_only` rollups out of the response
before reasoning about it.

### Config-driven dispatch invariants (closes 2f)

Four module attributes that previously hardcoded dispatch-time data
in `.ex` source moved to `priv/config/dispatch_invariants.json`:

  - `@project_markers` (Indexer)
  - `@implicit_functions` (Metrics — OTP/framework callbacks exempted from dead_code)
  - `@known_behaviour_callbacks` (Behaviours — 24 stdlib/ecosystem behaviour signatures)
  - `@router_verbs` (Builder + Metrics — Phoenix HTTP verbs; previously DUPLICATED across two modules)

All four read through `Giulia.Config.DispatchInvariants` (persistent_term
cache, mirrors `ScoringConfig` shape). The `@router_verbs`-in-guard
sites refactored to runtime check (`is_atom(verb) and is_atom(action)`
guard + `router_verb?/1` body call) so the convention "JSON edit +
daemon restart, no recompile" applies uniformly.

### Hermetic test compose

Independent of the two slices above, `docker-compose.test.yml` was
audited for precondition violations against prod state and corrected:

  - Top-level `name: giulia-test` → its own compose project + own
    default network. No more shared `giulia_default` with prod.
  - Volumes renamed `giulia_deps` → `giulia_test_deps`,
    `giulia_models` → `giulia_test_models`. The four-volume layout is
    now mechanically incapable of touching prod state
    (`giulia_data`, `giulia_build`, `giulia_deps`, `giulia_models`).
  - `down -v` on the test compose can no longer wipe prod caches.

Test ritual collapsed from 4 steps (pre-flight, stop prod, run, teardown)
to 3 (pre-flight, run, teardown). Prod stays up during tests.

### Deprecated

The early-v0.x local-chat inference subsystem is **deprecated as of v0.3.8**
and will be removed in v0.4.0. Giulia's canonical role is the read-only
data surface (REST + MCP); the LLM lives in the client (Claude Code,
Claude Desktop, anything that speaks REST or MCP). The internal
Observe-Orient-Decide-Act loop, LLM-provider tree, and write-tool
dispatch were appropriate for early-v0.x's local-chat mode but no
longer the product.

The deprecation set (still loads, still responds — backwards compatible
for any user who wired a workflow against the legacy endpoints):

- `lib/giulia/inference/` — 32 modules (`Inference.Pool`,
  `Inference.Approval`, `Inference.Events`, `Inference.Trace`,
  `Inference.Supervisor`, `Inference.ContextBuilder`,
  `Inference.ToolDispatch`, `Inference.Transaction`,
  `Inference.Escalation`, `Inference.RenameMFA`,
  `Inference.BulkReplace`, `Inference.Verification`, …)
- `lib/giulia/provider/` — 6 LLM provider modules
  (Anthropic, Gemini, Groq, LM Studio, Ollama, Router)
- HTTP endpoints `POST /api/command`, `POST /api/command/stream`,
  `/api/approval/*`, `/api/transaction/*`
- MCP tools under `approval_*` and `transaction_*` prefixes
- Write-tools `lib/giulia/tools/{patch_function,bulk_replace,rename_mfa}.ex`
- Compose env vars `LM_STUDIO_URL`, `ANTHROPIC_API_KEY`,
  `GROQ_API_KEY`, `GEMINI_API_KEY`

Documentation aligned: README.md repositioned ("Giulia is the eyes,
not the brain"); ARCHITECTURE.md TIER 3 marked deprecated, OODA-loop
references removed, Section 18 (Known Blind Spots) gains a deprecated-
subsystem note, Section 10 (MCP Layer) opens with the canonical
external-client integration model.

## [0.3.7 – Build 160] — 2026-04-29 — Protocol-shim discipline, self-scan SIGSEGV fix, verifier parity

Three independent slices in one release. Each closes a class of
silent-correctness or operational issue surfaced by the v0.3.x
architectural cleanup.

### MCP dispatch split + orchestration lift (commits `02bd92f` + corrective lift)

`Giulia.MCP.Server` collapsed from 1061 → 118 lines. Tool dispatch is
now table-driven via `Giulia.MCP.ToolSchema.handler_for/1` — tool
name maps to `{Module, function}` in the matching
`Giulia.MCP.Dispatch.<Category>` module via prefix routing, with
`String.to_existing_atom/1` + `function_exported?/3` guards. The 12
per-prefix `handle_tool_call` heads and 71 per-category
`defp dispatch_*` clauses are gone, replaced by a single head.

**Crucially**, the dispatch modules are NOT a place for orchestration.
Every multi-step composite now lives in the business-logic layer, and
both HTTP routers and MCP dispatchers reduce to a SINGLE call:

  - `Giulia.Knowledge.Store.audit/1` (was 4-sub-call composite duplicated in router + dispatch)
  - `Giulia.Knowledge.Store.integrity_report/1` (was triplicated; `format_fracture` was missing the `{name, arity}` → `"name/arity"` step on the MCP path — clients got tuples, HTTP got strings)
  - `Giulia.Knowledge.Store.topology_view/1` (was DIVERGENT — HTTP used rolled-up edges from v0.3.5, MCP used flat: same operation, different output)
  - `Giulia.Knowledge.Store.format_fracture/1` (single source of truth)
  - `Giulia.Persistence.Store.verify_cache/1` (Merkle/CubDB cascade)
  - `Giulia.Persistence.Verifier.verify_l2/2` (composite over graph/ast/metrics)
  - `Giulia.Context.Indexer.status_with_cache/1`
  - `Giulia.Context.Store.Query.functions_by_complexity/2`
  - `Giulia.Enrichment.Ingest.run_with_validation/3`

Closes the MCP "tools/list ↔ tools/call" gap from v0.3.x: 4 declared
tools that silently 404'd via MCP are now wired through to the same
business-logic functions: `index_enrichment`, `intelligence_enrichments`,
`knowledge_verify_l2`, `knowledge_verify_l3`. Test invariant
`Giulia.MCP.ToolSchema.unhandled_tools()` must return `[]` — pinned
by `tool_schema_handler_test.exs`.

Two preexisting bugs surfaced and fixed by the new dispatch tests:
`Dispatch.Runtime.connect` (case clauses matched a tuple shape that
`Daemon.Helpers.safe_to_node_atom/1` never returns — every MCP
runtime_connect call crashed with CaseClauseError) and
`Dispatch.Runtime.profile_latest` (atom mismatch
`:no_profiles` vs the actual `:not_found` returned by Monitor).

### Self-scan SIGSEGV fix (commit `350da83`)

`Indexer.scan/1` triggered `mix deps.get` + `mix compile` subprocesses
via `ensure_compiled/1` to give the project an isolated build path
for xref analysis. When the project being scanned was the same source
tree the running BEAM was launched from (e.g., `mix test` running on
the Giulia codebase scanning `/projects/Giulia`), the inner Mix shared
`mix.lock`, `deps/`, and `.fetch` markers with the outer Mix process.
Under ARM64 / OrbStack this SIGSEGV'd the BEAM (exit 139) every time,
right after xref completed. Integration tests had been failing
silently at boot for weeks.

  - `Giulia.Context.Indexer.self_scan?/1` detects when
    `Path.expand(project_path) == Path.expand(File.cwd!())`. On true,
    `ensure_compiled/1` logs and returns `:ok` without spawning sub-mix.
  - `Giulia.Knowledge.Builder.find_beam_directory/1` falls back to
    `Mix.Project.build_path/0` for self-scans so xref reads the outer
    Mix's already-compiled BEAMs.
  - `Builder.giulia_build_path/1` (private duplicate) deleted; both
    modules now share `Indexer.giulia_build_path/1`.

**Prod unaffected**: prod runs the daemon binary (not `mix test`), so
`cwd != project_path` and the normal sub-mix path stays.

Verified: 52/52 integration tests pass (was 0 — process died at boot).

### verify_l2 + verify_l3 cross-store parity (commit `1b5d78c`)

Both verifier endpoints reported `overall: fail` on a clean,
fresh-scanned project — useless as CI signal. Two independent root
causes, both fixed:

**verify_l3 — count_parity always reported `l3_exceeds_l1`.**
`Storage.Arcade.Verifier.count_l3_calls/1` summed CALLS edges across
ALL build_ids; L1 only ever holds the CURRENT build's edges. Comparing
cumulative L3 vs current L1 was structurally guaranteed to mismatch.
`count_l3_calls/1` now scopes to the most-recent build_id (two queries:
`max(build_id)` then count — nested SELECT was unstable on large CALLS
tables, timing out under load).

**L3 history accumulation — exposed by the fix above.**
`Client.delete_edges_for_build/3` is build-id-scoped (purges duplicates
of the same snapshot, not history). `Storage.Arcade.Consolidator` was
a Build-137 skeleton that ran a 30-min timer and did nothing. Replaced
with real pruning:

  - `Giulia.Storage.Arcade.Client.delete_edges_older_than/3` — new
    low-level, mirrors `delete_edges_for_build/3` with `< keep_from`.
  - `Giulia.Storage.Arcade.Consolidator.prune_old_builds/2` — keeps
    the most-recent N builds of CALLS + DEPENDS_ON edges per project;
    deletes the rest.
  - `Consolidator.run_consolidation/1` now actually prunes (was a no-op).
  - `Giulia.Context.ScanConfig.arcade_history_builds/0` reads
    `arcade_history_builds` from `priv/config/scan_defaults.json`
    (default `10`, clamped to ≥3 because drift / coupling / hotspot
    detectors require ≥3 builds of history).
  - `POST /api/index/compact?include=arcade` triggers immediate
    prune for a single project on demand.

**verify_l2 — 80 files missing in L2 on cold-rescan.**
`Persistence.Writer.clear_project/1` was an async cast that spawned a
Task to delete CubDB keys. `do_scan/1` calls `clear_asts/1` (which
casts `clear_project`) then immediately starts streaming `persist_ast`
casts for each scanned file. The async clear iterator overlapped with
the freshly-persisted entries and deleted them too — observed as 30-80
files missing in L2 right after `scan_complete`.

  - `clear_project/1` is now a synchronous `GenServer.call`. The CubDB
    iteration runs inside the writer's `handle_call`, so subsequent
    `persist_ast` casts in the writer's mailbox are guaranteed to land
    AFTER clear completes.
  - `Giulia.Persistence.Writer.flush_now/1` — synchronous per-project
    flush of the 100ms-debounce pending map. Called by
    `Indexer.run_post_scan_pipeline/1` before downstream stages read
    L2 (verifiers, debug tooling). Closes the second-order race.

### Verified end-to-end on `/projects/giulia` after fresh rescan

```
verify_l2.check=all  -> overall: pass
  graph: pass, ast: pass (L1=180=L2=180), metrics: pass
verify_l3            -> overall: pass
  count_parity: match (L1=L3=1863)
  sample_identity: pass across all 7 buckets
```

Both verifier endpoints are now actual CI signals — they go red only
on real cross-store divergence, not on the structural artifacts that
were drowning the signal before. Wiring `verify_l2` / `verify_l3`
into a hard CI gate is now viable (was previously gated on this slice).

### New API surface

  - `POST /api/index/compact?include=arcade` — opt-in body param to
    also prune stale build_id rows from ArcadeDB. Without `include`,
    behavior is unchanged (CubDB compaction only).

### New config field

  - `priv/config/scan_defaults.json` gains `arcade_history_builds`
    (default `10`, clamped ≥3). Tunes the Consolidator's retention
    window. `$schema_version` bumped from 3 to 4.

### Test coverage

  - `test/giulia/mcp/dispatch/helpers_test.exs` — 18 adversarial cases
    on argument-coercion helpers shared across all dispatch modules.
  - `test/giulia/mcp/dispatch/required_params_test.exs` — 60 required-
    parameter accountability cases across 9 dispatch modules.
  - `test/giulia/mcp/tool_schema_handler_test.exs` — 17 handler-routing
    + atom-leak resolver tests, including the
    `assert [] = ToolSchema.unhandled_tools()` invariant.
  - `test/giulia/knowledge/store_format_fracture_test.exs` — pins the
    canonical `{name, arity}` → `"name/arity"` shape.
  - `test/giulia/context/indexer_self_scan_test.exs` — 5 cases on
    `self_scan?/1` predicate.
  - `test/giulia/storage/arcade/consolidator_prune_test.exs` — input
    contracts on retention pruning.
  - `test/giulia/persistence/writer_flush_now_test.exs` — flush_now
    contract.

870 tests / 10 properties / 0 failures across the touched subsystems
(`mcp/`, `knowledge/`, `context/`, `persistence/`, `storage/`,
`daemon/`).

### Migration

  - L2 caches auto-invalidate via `CodeDigest` envelope mechanism.
  - All MCP tool names / shapes unchanged. Clients calling
    `index_enrichment`, `intelligence_enrichments`,
    `knowledge_verify_l2`, `knowledge_verify_l3` via MCP for the first
    time may have been previously hitting the unknown-tool catch-all;
    they now succeed with the documented HTTP-equivalent shapes.
  - `POST /api/index/compact` callers without the `include` param see
    no change.
  - The `arcade_history_builds` config field is optional; missing it
    defaults to 10.

## [0.3.6 – Build 159] — 2026-04-27 — Multi-defimpl Phase 2: function fan-out across all sibling impls

`defimpl X, for: [T1, T2, T3]` previously emitted N module entries
(Phase 1, v0.3.0) but did not duplicate the protocol-impl function
set across each sibling — only the first sibling was attributed in
`function_info`. Phase 2 ensures each sibling impl module's function
set is fully populated for graph parity, so dependents queries
(`Knowledge.Store.dependents/2`, `find_unprotected_hubs/1`,
`pre_impact_check`) return identical results regardless of which
sibling is queried.

## [0.3.5 – Build 159] — 2026-04-27 — Topology rolls up Pass 7-11 edges; Graph Explorer isolates panel

`/api/knowledge/topology` previously used `all_dependencies/1` which
filters to module↔module edges only. Pass 7-11 (protocol_impl,
behaviour_impl, router_dispatch, mfa_ref, capture_ref, apply_ref,
use_import_ref) all emit module→function or function→function edges,
so module-level visualizations dropped them silently — defimpls of
project protocols, controller actions, MFA-tuple-dispatched modules,
and macro-injected import targets all rendered as isolated nodes even
though `dead_code` correctly counted them as live.

New `Giulia.Knowledge.Store.all_dependencies_with_rollup/1` walks
every edge in the graph and projects function endpoints to their
parent module via vertex labels. Self-loops introduced by intra-module
rollup (e.g., a defimpl whose body recurses into its own protocol via
its own helper) are dropped; function endpoints that don't map to any
project module are skipped. The topology endpoint switched to the
rollup variant.

`graph.html`: isolated nodes are pulled off the canvas into a
right-side sidebar split into "External boundaries" (complexity == 0:
GenServer, etc.) and "Truly isolated" categories so the main canvas
stays readable on large graphs.

## [0.3.4 – Build 159] — 2026-04-27 — Warm-restored projects bypass the not_indexed 409 gate

Projects warm-restored from L2 CubDB on daemon startup were
previously gated as `:not_indexed` by `Helpers.scan_state/1` despite
having a complete graph in L1 ETS — every scan-dependent endpoint
returned 409 Conflict until the user manually triggered a rescan. The
gate's intent was "block reads against an empty index," but it
predated `Persistence.WarmRestore` which populates a real graph
without going through `:scan_complete`.

`Giulia.Context.Indexer.register_warm_restored/2` is now invoked by
`WarmRestore` after restoring the L1 graph from L2. It registers the
project with `status: :idle`, `last_scan: nil`, `file_count: <known>`
so `scan_state/1` correctly classifies it as `:ready`. Scan-dependent
endpoints (`/api/knowledge/*`, `/api/index/complexity`, etc.) serve
warm-restored projects immediately on daemon restart.

## [0.3.3 – Build 159] — 2026-04-27 — Indexer post-scan pipeline non-blocking; new `:building` state

Reliability fix. `Indexer.handle_cast({:scan_complete, ...})` previously
ran the post-scan pipeline (`mix compile` + `Knowledge.Store.rebuild` +
`SemanticIndex.embed_project`) inside the GenServer process. While that
work ran (10-30+ seconds on a Phoenix app or on Giulia's self-scan),
the Indexer mailbox was blocked. Any `Indexer.status/1` `GenServer.call`
queued behind it and hit the default 5s timeout — caller crashed,
Plug router emitted 500, eventually docker healthcheck restarted the
container.

Surfaced specifically when scanning Giulia itself (170 files of meta-
AST work — heavier than typical project code; previous Plausible /
AlexClaw scans completed within 5s and never tripped the timeout).

### Fix

`handle_cast({:scan_complete, project_path}, ...)` now:
1. Computes `stats` (fast, in-process)
2. Sets the project state to `:building` (new status atom)
3. Spawns a `Task.Supervisor.start_child(Giulia.TaskSupervisor, ...)` running
   `run_post_scan_pipeline/1` — the heavy compile + rebuild + embed work
4. Returns `{:noreply, new_state}` immediately

The task casts back `{:scan_complete_done, project_path}` when the
pipeline finishes; that callback flips the status to `:idle`. Errors
inside `run_post_scan_pipeline/1` are caught with `rescue` and logged
but never crash the Indexer.

The status check helper (`Giulia.Daemon.Helpers.scan_state/1`) now
recognizes `:building` as a `:pending` state — knowledge endpoints
return 409 Conflict with a hint pointing at status polling, same UX
as `:scanning`.

### Verified

- Concurrent stress: 5 parallel `Indexer.status/1` polls during an
  active force-rescan of Giulia all return instantly with
  `{"status":"building","file_count":170}`. Previously these queued
  in the mailbox and timed out at 5s.
- Container survives the stress test (no docker restart).
- 1063 unit tests + 13 properties pass; 0 regressions.

### Type spec change

New atom `:building` added to `Giulia.Context.Indexer.scan_status` type
union. Consumers reading the status field via the typed API should
handle this state. The `scan_state/1` helper already does.



Patch release. Two fixes that together produce the cleanest dead-code
state across canonical codebases since the project began.

### Fixed — TestReferences alias resolution (roadmap item 2h)

`Giulia.Tools.TestReferences.referenced_functions/1` now resolves
`alias` directives before recording MFA strings. Previously, a test
using `alias AlexClawTest.Skills.EchoSkill` followed by
`EchoSkill.config_help()` recorded `"EchoSkill.config_help/0"` — a
short form the dead-code classifier's `:test_only` predicate could
never match against the real `"AlexClawTest.Skills.EchoSkill.config_help/0"`.
Mirror's the alias-resolution pattern from
`Giulia.Knowledge.Metrics.collect_all_calls/1` (single-segment +
multi-alias `alias Mod.{A, B}` + `alias Mod, as: Other`; Sourceror
keyword-key wrapping handled).

### Fixed — TemplateReferences scoped to project source roots

`Giulia.Tools.TemplateReferences.scan/1` now scopes its `*.heex` /
`*.eex` walk to the project's source roots (returned by
`Giulia.Context.ScanConfig.absolute_roots/1` — typically `lib/` plus
`test/support/` plus whatever `mix.exs` `elixirc_paths/1` adds).
Previously it walked everything under `project_path/**`, including
`deps/` (third-party templates from `phoenix_live_dashboard`,
`phoenix` codegen, etc.) and `_build/`, whose qualified function
references coincidentally over-exempted local modules.

### Empirical impact on canonical codebases

| Codebase | v0.3.1 dead | v0.3.2 dead | Notes |
|---|---|---|---|
| AlexClaw | 6 | **0** | All 6 `EchoSkill.*` test-only entries now correctly resolved |
| Plausible | 10 | **3** | 7 alias-blind entries resolved; remaining 3 = canonical residual (2 true positives + 1 SiteEncrypt accept-as-residual) |

This is the cleanest residual state we've measured. The 3 remaining
on Plausible are documented in the roadmap as known-and-accepted —
not bugs.



Patch release that completes the deferred slice-a from v0.3.0. The
`:template_pending` category was a placeholder for "we know this might
be template-callable but we never wrote the parser." Slice-a builds the
parser (`Giulia.Tools.TemplateReferences`), so template-referenced
functions are now exempted from the dead-code list at detection time
rather than reaching the classifier.

### Changed — observable analysis output

- **`/api/knowledge/dead_code` no longer emits `:template_pending`.**
  The category is removed from the type union. Functions called from
  `*.heex` / `*.eex` templates are exempted from the response entirely
  (matching Pass 7-11's exemption pattern). Consumers reading
  `summary.by_category` will see the field gone; if you were depending
  on its presence, switch to checking `Map.get(summary.by_category, :template_pending, 0)`.
- **Plausible empirical delta**: the 3 `PlausibleWeb.{EmailView,LayoutView,SiteView}.plausible_url/0`
  entries that v0.3.0 mis-classified as `:template_pending` are now
  correctly exempted (they're called as `{plausible_url()}` from
  `templates/layout/base_email.html.heex` etc., resolved through the
  conventional `templates/<view>/...` → `<App>Web.<View>View` mapping).

### Added — `Giulia.Tools.TemplateReferences`

New scanner that walks `*.heex` and `*.eex` files and extracts function
references in three syntactic surfaces:

- HEEx curly interpolation: `{Module.Sub.fn(args)}`
- Old EEx interpolation: `<%= Module.Sub.fn(args) %>` and `<% expr %>`
- HEEx component invocation: `<Module.Sub.fn args />` (qualified) and
  `<.local_fn args />` (local)

Returns `%{qualified: MapSet, local_per_file: %{path => MapSet}}`. The
local-per-file map is then resolved to a target module via Phoenix
path conventions:

1. Strip `.heex`/`.eex`/`.html` from the template path; if the resulting
   `.ex` sibling exists in the project's module index, use that module
   (LiveView / Component / colocated templates).
2. `lib/<app>_web/templates/<view>/<file>.html.heex` → `<App>Web.<View>View`
   (older Phoenix layout).

`Metrics.dead_code_with_asts/3` consumes both signals as additional
exemption sets alongside `protocol_impl_modules`, `router_actions`,
`reference_targets`, etc.

### Known limitation surfaced (not introduced) — TestReferences alias-blindness

The cold-rescan triggered by this slice exposed a pre-existing
limitation in `Giulia.Tools.TestReferences.referenced_functions/1`: it
collects qualified `Mod.fn/N` strings from `*_test.exs` but does not
resolve `alias` directives. A test using
`alias AlexClawTest.Skills.EchoSkill` then `EchoSkill.config_help()`
records `"EchoSkill.config_help/0"`, not the fully-qualified form, so
the classifier's `:test_only` predicate misses the match. Filed as
roadmap item 2h. Fix mirrors the resolve_alias pattern from
`metrics.ex` `collect_all_calls/1`.



The minor bump (v0.2.x → v0.3.0) is justified by new public API surface:
two new endpoints, additive fields on three existing endpoints, a new
plugin behaviour, and a new persistence keyspace. Everything is
backward-compatible — old consumers reading existing fields keep working.

### Added — dead-code categorization

`/api/knowledge/dead_code` entries now carry a `:category` field and the
response gains a `:summary` map. Categorization turns the irreducible
residual into honest signal: most entries on real codebases aren't bugs,
they're library public API, test-only entry points, or template-only
references blocked on the deferred `.heex` slice.

```
%{
  dead: [
    %{module, name, arity, type, file, line,
      category: :genuine | :test_only | :library_public_api |
                :template_pending | :uncategorized}
  ],
  count, total,
  summary: %{
    by_category: %{...counts...},
    irreducible: integer,   # test_only + library_public_api + template_pending
    actionable:  integer    # genuine + uncategorized
  }
}
```

Precedence: `:test_only` > `:library_public_api` > `:template_pending` >
`:genuine`. Empirical results on canonical codebases:

| Codebase | Dead | After categorization |
|---|---|---|
| AlexClaw | 1 | 1 genuine |
| Plug | 1 | 1 library_public_api |
| Bandit (post-Pass-10-ext) | 2 | 2 library_public_api |

Driven by reused infrastructure: `Giulia.Tools.TestReferences.referenced_functions/1`
(extends slice-E2's module-level walker to function-level), and a new
`Giulia.Context.ScanConfig.application_mod?/1` reading `mix.exs`
`application/0` for the library/app distinction.

### Added — external tool enrichment ingestion

Pluggable behaviour `Giulia.Enrichment.Source` plus a JSON-driven
registry (`priv/config/enrichment_sources.json`). **Two sources ship:
Credo and Dialyzer.** Adding Sobelow / ExDoc / Coverage is one parser
module + one JSON line.

**New endpoints:**

- `POST /api/index/enrichment` — ingest tool output. Body:
  `{tool, project, payload_path}`. The daemon dispatches to the
  registered source module via the registry, parses, and persists
  findings in a separate CubDB keyspace. Validates `payload_path`
  against an allowlist (`scan_defaults.json :enrichment_payload_roots`)
  to prevent the endpoint from becoming an arbitrary-file-read
  primitive. Returns `{tool, ingested, targets, replaced}`.

- `GET /api/intelligence/enrichments?path=X&mfa=Y` (or `&module=Y`) —
  uncapped drill-down for explicit per-vertex queries. Returns
  `{findings: %{tool => [findings]}, target}`. Distinguishes `%{}`
  (never ingested for project) from `%{credo: []}` (ingested, no
  findings on this target) via a sentinel marker — different signals
  for consumer agents.

**Two consumer endpoints surface findings inline:**

- `pre_impact_check` — `affected_callers[*].enrichments` carries per-
  caller findings so refactor decisions consider type warnings + style
  issues alongside blast radius.
- `dead_code` — entries gain `:enrichments` so type-warning + dead-code
  residual surface together.

Both apply caps (`priv/config/scoring.json :enrichments`): errors
uncapped, top-3 warnings per entry, drop info, per-response cap of 30
deduplicated by `{check, severity}`. Caps are defensive defaults —
on real codebases (Plausible: 98 Credo findings on 3867 functions)
they rarely fire. Capping logic is shared across consumers via
`Giulia.Enrichment.Consumer`.

**Replace-on-ingest semantics, decoupled lifecycle.**
`Giulia.Enrichment.Writer.replace_for/3` deletes prior findings for
`{tool, project}` and writes the new set inside `CubDB.transaction/2`
so concurrent reads never see half-deleted state. Enrichment keys
under `{:enrichment, tool, project, target}` are **preserved by
`Persistence.Writer.clear_project/1`** — tool ingest cadence (CI on
every PR) is decoupled from source rescan cadence (daemon scans on
its own schedule).

**Provenance per finding:** `tool_version`, `run_at`, per-file
`source_digest_at_run`. Consumers can compare against the current
file digest to flag stale findings on changed files.

**Severity is config-driven.** Each registered source carries a
`severity_map` in `enrichment_sources.json`. Credo: 5 entries
(`"warning" => "error"` covers Credo's misleadingly-named real-bug
category). Dialyzer: 47 entries covering dialyxir's full warning
catalogue. Tunable without recompile.

**Telemetry from day one:** `[:giulia, :enrichment, :ingest]`,
`[:giulia, :enrichment, :parse_error]`, `[:giulia, :enrichment, :read]`.

### Known limitation — function line-range precision

Per-function line ranges are derived as `next_function.line - 1`
after stable per-file sort. This loses precision against multi-clause
definitions, `defmacro` bodies with `quote do`, multi-arity
definitions interleaved with other functions, and `@doc` heredoc gaps.
Empirical impact: most Credo findings on Plausible currently resolve
to module-scope rather than function-scope. The three-path
arity-resolution waterfall in each parser surfaces this honestly via
`scope: :module` and a `:resolution_ambiguous` flag rather than
guessing wrong arity. Roadmap item 2g — capture true `:line_end`
during AST extraction — predicted to sharpen attribution.

### Also since v0.2.2 — what shipped incrementally to users

Listed compactly; see git log for full detail.

- **Dispatch-edge synthesis (Pass 7-11)** — protocol_impl, behaviour_impl,
  router_dispatch, mfa_ref / capture_ref / apply_ref / mfa_arg_ref,
  use_import_ref. Net effect across canonical codebases: −97 false-
  positive `dead_code` reports.
- **Reference-based test detection (slice E2)** — replaces filename-
  matching `has_test`; 38 modules correctly reclassified yellow→green
  on Plausible.
- **Config externalization** — `scoring.json`, `dispatch_patterns.json`,
  `scan_defaults.json`, `enrichment_sources.json`, all auto-invalidated
  via `CodeDigest` envelope (commit `b1efd08`).
- **MCP server (Build 155)** — 71 tools auto-generated from `@skill`
  annotations on sub-routers. Bearer-auth gated by `GIULIA_MCP_KEY`.
- **OTP cleanup tier 1 + 2** — supervised SSE inference, ContextManager
  `:exit` handling, state-recovery invariant, ETS heir, reconcile paths.
- **Correctness invariants** — `verify_l2`, `verify_l3` endpoints with
  stratified sample-identity checks; 15 mix-test drift detectors.
- **Filter-accountability tests** — 11 distinct silent-over-match bugs
  caught across `Indexer.ignored?`, `ToolSchema.mcp_compatible?`,
  `Conventions.check_try_rescue_flow_control`, `Topology.fuzzy_score`.
- **Force-rescan + path validation** — `?force=true` on
  `/api/index/scan`; 422 on missing/invalid paths or missing project
  marker.
- **Multi-type defimpl** — `defimpl X, for: [T1, T2, T3]` now extracts
  as N proper impl modules instead of `Unknown`.

### Migration

- L2 caches auto-invalidate via `CodeDigest`. First daemon restart on
  v0.3.0 rebuilds graph + metrics from existing ASTs (cheap; AST cache
  unaffected).
- All field additions are backward-compatible. Consumers reading
  existing keys (`dead`, `count`, `total`, `affected_callers`, etc.)
  continue to work without changes.

## [0.2.2 – Build 155+] — 2026-04-23 — Graph-completeness correctness fix

### Changed — observable analysis output (BREAKING for cached results)

**Three AST walkers had the same "first-module-wins" bug for files with
multiple top-level `defmodule` blocks, plus a parallel single-segment-
only alias-resolution bug. All three are now fixed.** The bug silently
under-counted static call edges on any codebase with (a) multiple
top-level `defmodule` declarations per file, or (b) aliased module
references spanning more than one segment (e.g. `alias Plausible.
Ingestion` + `Ingestion.Request.build(...)`).

- `Giulia.AST.Extraction.extract_modules/1` + `extract_functions/1`
  (commit `7792107`) — module-stack traversal via `Macro.traverse/4`;
  nested `defmodule` names fully qualified; `function_info` gains
  `:module` so sibling nested modules don't collapse by `{name, arity}`.
- `Giulia.Knowledge.Metrics.collect_all_calls/1` (commit `6da8764`) —
  same module-stack fix for the detector-side AST walk that feeds
  `dead_code`; `resolve_alias/2` for multi-segment alias references.
- `Giulia.Knowledge.Builder.add_function_call_edges/3` (commit
  `9d5cb1e`) — same fixes for the graph-side AST walk that produces
  the edges every analysis reads.

**Quantified impact on analytics-master** (Plausible Community Edition,
466 files in lib/):

| Measurement | Before (v7) | After (v8) | Δ |
|---|---|---|---|
| Graph edges | 5,670 | 6,000 | **+330 (+5.8%)** |
| Graph vertices | 3,886 | 3,891 | +5 |
| Graph components | 1,401 | 1,225 | **−176** |
| `dead_code` count | 103 | 37 | **−66** |

**Operationally significant:** The 176 components that merged indicate
the missing edges were **bridge edges connecting previously-isolated
small subgraphs to the main graph**. Headline findings (top
`change_risk` rankings, heatmap red zones, 234-module SCC size,
`fan_in_out` top-6) are UNCHANGED on analytics-master — the bug
shape was specifically in peripheral-to-core edges, not hub-to-hub.
However:

- **`pre_impact_check` results for modules with aliased call patterns
  were under-counted.** If anyone used pre_impact_check in an
  automated refactor-safety loop on such modules before this fix,
  those decisions were made on incomplete data.
- **Tail rankings in `change_risk`, `coupling`, `unprotected_hubs`,
  `fan_in_out` shifted.** Low-rank entries may have reordered; at
  least one top-8 coupling pair changed in the analytics-master
  data (`Plausible.Teams → Repo` dropped out of top 8, replaced by
  `Plausible.Teams → Plausible.Teams.Team`).
- **`dead_code` produced ~2-3× the correct number of false
  positives** on projects with multi-defmodule-per-file patterns.
  Reports that listed dead functions in modules with many
  top-level defmodules in one file (e.g. `Plausible.HTTPClient`)
  should be regenerated.

### Changed — schema_version

`Giulia.Persistence.Store.@schema_version` bumped from **7 to 8**.
CubDB caches from v7 are known-incomplete and will be invalidated on
next daemon load; projects will cold-rescan. AST-entry key shapes are
unchanged, but graph binaries are — so the version bump forces a
fresh graph build from the corrected extractor pass.

**Anyone running Giulia in automation or CI:** expect the first scan
after upgrading to take the normal cold-start duration (proportional
to `file_count`) rather than the usual warm-restore millisecond path.

### Added — index-time edge synthesis for runtime dispatch

`Giulia.AST.Extraction.module_node_info/1`'s `defimpl` clause captures
the protocol name as `module_info.impl_for`, and
`Builder.add_protocol_dispatch_edges/2` (Pass 7) synthesizes
`{:calls, :protocol_impl}` edges from the protocol module to each
function in each impl module. Makes `defimpl`-dispatched functions
reachable in graph traversal for every downstream analysis without
per-detector filter logic.

See `docs/feedback_dispatch_edge_synthesis.md` in the project's
`.claude/` memory for the architectural commitment this implements:
runtime-dispatch semantics live in the indexer, not in detectors.
Next slices to land: `@behaviour`, Phoenix router, Ecto custom types,
Mix tasks (each a separate, measurable step with predicted vs actual
`dead_code` drop on analytics-master).

### Added — path validation at scan/init endpoints

`POST /api/init` and `POST /api/index/scan` now return 422 for missing
paths, non-directory paths, or directories without a project marker
(`mix.exs`, `GIULIA.md`, `package.json`, `Cargo.toml`, `go.mod`). Prior
behavior silently returned 200 "scanning" and the indexer then
refused the cast out-of-band — a caller couldn't tell the difference
between "scan in progress" and "scan silently rejected." (commit
`f9c4863`.)

### Added — startup warm-restore from L2

New `Giulia.Persistence.WarmRestore` GenServer walks `/projects/*` (and
`GIULIA_PROJECTS_PATH` if set) on boot and restores the L1 ETS graph
+ metrics from CubDB for every project with a valid schema_version
match. Fixes the empty-dropdown-after-restart bug and makes
`GET /api/projects` correct immediately after `docker compose restart`
without a rescan. (commit `e8c3fa3`.)
