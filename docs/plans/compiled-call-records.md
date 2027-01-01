# Calls from the compiler: one record set for the graph, impact and dead code

**Status:** ended at build 320 without a decision on steps 2 to 4. The comparison and
its endpoint are removed. The tracer, the reader and the stored records stay, which
differs from "The end of step 1" below: since build 312 `dependency_audit` reads from
them which modules use a package. The rest of this document is as it was written.

**Baseline:** build 299.

## Summary

The graph builder and the dead-code detector each read source text with their
own resolver, and every framework idiom needs a rule in one or both. The
compiler already resolves aliases, imports, macros, templates and default
arguments. The proposal stores what the compiler resolved as *call records*, one
set per source file, and builds the graph from them. `pre_impact_check` and
`dead_code` then read the same graph.

| Project | Functions | Dead, build 299 | No use found, this design |
|---|---|---|---|
| AlexClaw | 3,423 | 24 | 23, plus 2 unused private functions the compiler removes |
| Private project A | 508 | 11 | 13 |
| tomato (no rule was ever written for it) | 666 | 12 | 14 |

Private project A is a private Phoenix application; only counts are given for it.

The totals are close because the present rules were tuned until they were. The
content differs: 3 false reports go away on AlexClaw, 1 function is recognised
as named in a deployment file, and 9 unused functions that name-based matching
hides today appear (5, 2 and 2). A further 67 functions on AlexClaw and 7 on
tomato are called only by tests; today they are not reported at all.

About 3,350 lines and most of two configuration files become removable, against
seven named conventions that remain.

## 1. One source of calls

Each project is compiled already (`MIX_ENV=test`, one build folder per project).
Two readers run on that compile and write one record format:

| Reader | Provides |
|---|---|
| Compiled modules (abstract code in the `.beam` file) | calls, captures, literals, behaviours, callbacks |
| Compile tracer | macro calls, and calls made while compiling (module bodies) |

A record is `{kind, caller, target, file, line, env}`, where `kind` is `calls`,
`referenced` or `callback`. The builder turns records into edges.
`pre_impact_check` reads those edges; `dead_code` reports a function with no
incoming edge. There is no second collector.

Both readers are needed. Calls in the two agree almost entirely (14, 2 and 1
edges are seen only in compiled modules; 1, 3 and 0 only by the tracer), but
without the tracer 2, 2 and 3 used functions lose their only evidence: macros
such as `__using__/1`, and functions called only from a module body.

**Rules for reading calls**

- A function with default arguments is one function. The shorter arities the
  compiler generates are folded into it, so a caller of `f/1` is a caller of
  `f/2`, and the generated wrapper is not itself a caller. Counting the wrapper
  would hide 20, 1 and 3 functions.
- A function that calls only itself is not used.
- Phoenix's renamed originals (`"input (overridable 1)"`) are folded into the
  function they come from.
- A call from generated code (`__routes__/0`, plug pipelines) belongs to the
  module, not to a function that does not exist in the source.

**Effect on function-to-function call edges**

| Project | Today | New | Added | Lost |
|---|---|---|---|---|
| AlexClaw | 4,311 | 4,466 | 159 | 4 |
| Private project A | 677 | 716 | 51 | 12 |
| tomato | 876 | 921 | 48 | 3 |

Most added edges (147, 28, 43) are calls through a default argument, which today
stop at the wrapper. The rest are mainly calls in `.heex` templates, which
`pre_impact_check` cannot see today. The lost edges come from compiled modules
alone. The tracer and the conventions of section 4 restore all but one in
private project A and one in tomato. The latter is `verified_routes/0` calling
`static_paths/0` inside a `quote`; the former has the same cause. That call runs in the module that uses the quote, so its edge moves
there.

This comparison covers call edges only. Module-level edges (dependencies,
references, behaviour, protocol and router edges) were not compared.

**What stays on source text:** the list of functions with their positions, types
and documentation; test files, since `.exs` files leave no compiled module; and
the fallback of section 6. One source reader serves both test files and the
fallback, writing the same record format. The candidate is the reader of
`undefined_calls`, which already handles lexical scope and `use`. It must
reproduce the edges of Pass 4 before Pass 4 is removed; this is not measured yet.

`undefined_calls` and `CallSites` also resolve calls. They can move to the
records last; their removal is not counted in section 8.

## 2. Callbacks

For each project module, the behaviours are read from its compiled file. The
callbacks of each behaviour are read from the behaviour's own compiled file,
whether it belongs to the project, a dependency, Elixir or OTP. Files are read as
data and never loaded into the daemon. A callback the module defines gets a
`callback` edge from the behaviour.

| | AlexClaw | Private project A | tomato |
|---|---|---|---|
| Behaviours found | 23 | 12 | 13 |
| Behaviours whose callbacks could not be read | 0 | 0 | 0 |
| Functions matched | 421 | 44 | 25 |
| Of these, with no other evidence | 409 | 44 | 25 |

**Test case.** `InfiniteDate.encode/1` and `decode/1` are reported dead today,
because their behaviour is not in the hand-written list. Both are derived as
callbacks, with no entry for the library.

**`dispatch_invariants.json`**

| Key | Outcome |
|---|---|
| `known_behaviour_callbacks` (24 behaviours) | Removed |
| `implicit_functions` (18 entries) | Removed. OTP callbacks are derived; `start_link/1` comes from child specs (section 3); `child_spec/1`, plug `init/1` and `call/2`, `changeset/2` and `main/1` become the conventions of section 4; `changeset/1`, `name/0`, `description/0` and `parameters/0` match by name alone and get no replacement |
| `router_verbs` | Removed with its two users |
| `project_markers` | Stays; it concerns project detection |

A behaviour whose compiled file is missing is listed in the answer, and the
functions of its implementers are unverified rather than dead.

**Limit.** A callback edge proves that the behaviour can call the function, not
that anything starts the module. An unused `GenServer` shows as a module nothing
refers to, not as dead functions.

## 3. Literals: the `referenced` edge

A project function named in data is not a call, and gets its own edge kind.
`pre_impact_check` lists these separately: renaming the function breaks them,
but nothing proves they run.

| Literal | Edge |
|---|---|
| `{Mod, :fun, args}`, or `Mod, :fun, args` as consecutive arguments | To `fun` with the arity of `args`. If that arity does not exist, to every arity of `fun`, since many callers prepend arguments |
| `{Mod, :fun}` in generated code | To every arity of `fun` (see "Results of step 1") |
| `Mod` alone | To the module only; proves no function |

The arity fallback is needed for a body reader configured as
`{CachingBodyReader, :read_body, []}` and called with two arguments.

| Evidence only from this rule | AlexClaw | Private project A | tomato |
|---|---|---|---|
| Three elements | 37 | 1 | 4 |
| Two elements | 12 | 8 | 3 |

**Test on `__routes__/0`.** The function does not contain
`{Controller, :action}`. It returns maps with the controller under `plug` and the
action under `plug_opts`. Two consequences:

- Controller actions are still found, because the generated `__match_route__`
  function holds `{Controller, :action}`. All 8 actions of private project A whose only
  evidence is this rule, and all 3 of tomato, are found this way.
- Verb and path exist only in `__routes__/0`. Router edges that carry them must
  read its maps by key, which is knowledge of Phoenix (section 4).

LiveView modules, layouts (`{Layouts, :app}`) and `on_mount` hooks do appear in
`__routes__/0` as ordinary literals and captures.

**Limit.** The two-element rule can match data that is not a dispatch.
`SkillAPI.http_get/3` and `http_post/3` on AlexClaw are referenced only by a list
of names to search for. The answer therefore says "referenced", not "called".

## 4. Conventions that remain

These follow a rule the framework applies at run time. No compiled file states
the result.

| # | Convention | Source of the fact | Functions with no other evidence |
|---|---|---|---|
| 1 | `use Mod, :name` runs `Mod.name/0` through `apply/3` | `use` lines, for modules whose `__using__` applies its argument | Private project A 4, tomato 4 |
| 2 | A module given to a supervisor has `child_spec/1` called | `Mod` or `{Mod, arg}` in compiled code, including the module itself | AlexClaw 10 |
| 3 | `render(conn, :name)` calls `name/1` of the controller's view | compiled call and the view module | Private project A 5, tomato 1 |
| 4 | `render_errors` calls `render/2` of the configured modules | `config/*.exs`, which is not compiled into modules | 1, 2 and 2 |
| 5 | `:logger.add_handler(id, Mod, _)` makes `Mod` a handler | compiled call; the callbacks are read from OTP's `logger_handler`, not listed | AlexClaw 3 |
| 6 | A plug without `@behaviour Plug` has `init/1` called | the module's `call/2` is used as a plug | AlexClaw 2, only when compiled for test |
| 7 | Router edges carry verb and path | keys of the `__routes__/0` maps | labels only |

Three more exist in the present configuration but have no case in the three
projects. They can be kept only with a test that shows the need:

- ExMachina: `build(:user)` calls `user_factory/0`.
- Ecto: `cast_assoc` and `cast_embed` call `changeset/2` of the related schema.
- Escripts: `main/1` of the `main_module` in `mix.exs`.

The `@dead_code_ignore` attribute stays. Not needed as conventions: layout tuples, mount hooks,
`body_reader`, module attributes, function plugs, protocol implementations,
`embed_templates`, template aliases and `live_dashboard metrics:` (section 5).

## 5. Environments

A function is reported only when no compiled environment holds evidence for it.

| Comparison | Result |
|---|---|
| AlexClaw, test and dev | dev adds evidence for 2: `init/1` of two plugs, run at compile time in test |
| Private project A, test and dev | dev adds evidence for 1 |
| Private project A, test and prod | prod adds none |
| tomato, test and dev | dev adds none |

- **test and dev** are both compiled. Test is first and answers alone until dev
  is ready.
- **prod** is not compiled. A function without compiled evidence that the source
  reader finds called in project code is reported as
  "called in code not compiled for test or dev", never as dead. On the three
  projects no function falls in this group.
- Records carry their environment, so a function that exists only in test
  (AlexClaw has `TokenManager.seed_token/2` and `clear_token/0`) is labelled.

### Cost of compiling test and dev

One run per case, one project at a time, in a container limited to 2.5 GB.

| | AlexClaw | Private project A | tomato |
|---|---|---|---|
| First compile of dependencies, test / dev | 68.5 / 84.8 s | 24.9 / 25.4 s | 15.3 / 13.9 s |
| First compile of the project, test / dev | 5.5 / 6.0 s | 2.3 / 2.3 s | 3.1 / 2.4 s |
| Full compile without tracer, test / dev | 6.2 / 6.7 s | 2.3 / 2.3 s | 2.9 / 2.5 s |
| Full compile with tracer, test / dev | 6.3 / 6.2 s | 2.5 / 2.4 s | 2.5 / 2.9 s |
| Nothing changed, test / dev | 1.5 / 0.8 s | 1.0 / 1.1 s | 0.8 / 1.0 s |
| Build folder, test / dev | 47 / 44 MB | 24 / 23 MB | 18 / 16 MB |
| Dependency sources, shared by both | 36 MB | 25 MB | 21 MB |

Dev therefore doubles the first scan and the build folder. A refresh runs
`mix deps.get` and `mix compile` per environment, which adds about 2 s when little
has changed. Alternating the two environments does not recompile dependencies. The
dependency sources are not duplicated.

- The two compiles run one after the other, under the lock that already serialises
  compiles of one project.
- Test runs first and its graph is published. Dev runs afterwards, so no answer
  waits for it; its records then produce one more graph.
- A refresh runs both, since a file can matter to only one of them.

**When one of the two fails.** Each environment has its own build folder and its
own records. With a `config/dev.exs` that raises, the dev compile of tomato failed
and the test compile was unaffected.

| Test | Dev | Graph and dead code |
|---|---|---|
| ok | ok | Union of both |
| ok | failed | Test, plus the dev records of files unchanged since the last good dev compile. `environments` lists `test`; `environments_failed` lists `dev` |
| failed | ok | The mirror case. Dev becomes the basis |
| failed | failed | Section 6: last records for unchanged files, source reader for changed ones |

While an environment is missing, a function with no evidence is reported as
"no use found in test; dev not compiled" and is not counted as dead. A failure in
one environment can therefore hide a finding, but never create one.

## 6. Stale and failed compiles

Records are stored per source file with the file's content hash, environment and
compile time, in a folder of their own beside the compiled modules. They live and
die with that build. The compiled modules themselves are never read when a question
is asked. This matters: after a syntax error in one file, Mix had already deleted
that file's compiled module (100 modules before, 99 after).

Measured on tomato, one run each:

| Case | Time | Files traced |
|---|---|---|
| Forced compile without tracer | 2.4 s | – |
| Forced compile with tracer | 2.6 s | all |
| Nothing changed | 0.6 s | 0 |
| One file changed | 0.7 s | 1 |

The tracer therefore runs on every compile and replaces only the records of the
files Mix recompiled. After a successful compile, a source file with no record for
its present content forces one full compile. That covers a project that was built
before records existed, because an up-to-date build traces nothing.
Reading all compiled modules takes 0.15 to 0.7 s.

| State of a file | Records used | Shown as |
|---|---|---|
| Hash equals the last successful compile | compiled | `compiled` |
| Changed, compile running | the last ones | `stale`, with their compile time |
| Changed, compile failed | source reader, this file only | `source` |
| Compiled without debug information | source reader, this file only | `source` |
| Project never compiled | source reader, all files | `source` |

Every answer built on the graph carries one block:

```json
"evidence": {
  "basis": "mixed",
  "compile": "failed",
  "compiled_at": "2026-01-15T09:12:00Z",
  "environments": ["test", "dev"],
  "environments_failed": [],
  "files_from_source": 3,
  "unread_behaviours": []
}
```

`basis` is `compiled`, `mixed` or `source`. In `dead_code`, a function defined in
a file read from source gets the category `unverified`. With basis `source`, all
entries are `unverified`: calls read from source leave 600, 87 and 60 functions
without evidence, and nothing derives their callbacks. A list that size must not
look like a finding.

## 7. "Named in file:line"

Tracked files that are not Elixir source are searched for the module and the
function together, `Release.migrate` or `AlexClaw.Release.migrate`. A module's
last segment is accepted only if one project module has it.

| Unproven functions named in configuration or scripts | AlexClaw | Private project A | tomato |
|---|---|---|---|
| Module and function | 3 | 0 | 0 |
| Function name alone | 9 | 5 | 6 |

The three are correct: `Release.migrate/0` (`docker-compose.yml:42`,
`docker-compose_swarm.yml:37`), `Release.seed_examples/0` (`entrypoint.sh:35`) and
`Release.reset_second_factor/0` (`scripts/reset-2fa.sh:29`), which tests also call. A bare name would hide 17 other functions.

- **Scripts, compose files, configuration, CI:** the function leaves the dead
  list and is shown as "named in", with file and line.
- **Documentation**, including `@doc` and `@moduledoc`: the function stays in the
  list and the mention is shown. This covers `Scenarios.run/2`, documented as an
  operator command, and the `SkillAPI` functions documented for plugins.

This replaces the two release-script patterns, which only recognised `eval` in
`.sh` files.

## 8. What is removed

`builder.ex` (2,570 lines):

| Pass | Lines | Replaced by |
|---|---|---|
| 3. xref call edges | 165 | records |
| 4. Function calls from source | 547 | records; the shared source reader for the fallback |
| 5. `defdelegate` part only | 34 | records |
| 9. Router dispatch | 272 | literals, convention 7 |
| 10. Function references | 202 | literals, captures |
| 11. Imports injected by `use` | 239 | records |
| 13. Route bodies and plugs | 182 | records, literals, convention 5 |
| 14. Injected definitions | 54 | records |
| 15. Template render | 66 | convention 3 |
| **Total** | **1,761** | |

Passes 7 and 8 (protocols and behaviours, 155 lines) are rewritten on compiled
facts. Passes 1, 2, 6 and 12 and the rest of 5 stay.

| Other code | Lines |
|---|---|
| `metrics.ex`: call collector, router actions, template names | 608 |
| `metrics.ex`: arity-range matching | 31 |
| `template_references.ex` | 331 |
| `module_imports.ex` | 150 |
| `dispatch_patterns.ex` | 406 |
| `dispatch_patterns.json` | 71 |
| **Total** | **1,597** |

Together 3,358 lines. The exemptions inside `dead_code_with_asts/3` (232 lines)
also shrink to a graph query. `behaviours.ex` (362) and
`macro_map.ex` (125) stay, since `preflight` and the integrity check use them;
their callback data comes from section 2.

### New code

An estimate, scaled from the prototype (about 170 dense lines for the readers and
rules) to documented, formatted code.

| New part | Lines |
|---|---|
| Compile tracer | 70 |
| Reader of compiled modules: calls, literals, default arguments, generated names | 300 |
| Record storage, freshness, forced compile, failure handling | 220 |
| Second environment | 80 |
| Behaviour callbacks | 100 |
| Edges from records, protocol and router edges, module level | 220 |
| Conventions 1 to 6 | 180 |
| "Named in" search | 110 |
| Source reader: adapting the one of `undefined_calls` to records and `.exs` | 120 |
| `evidence` block and dead-code query | 130 |
| **Total** | **1,530** |

| | Lines |
|---|---|
| Removed | 3,358 |
| New, estimated range | 1,200 to 1,900 |
| **Net reduction** | **1,450 to 2,150** |

Tests are not counted on either side. The comparison of step 1 (about 300 lines)
is temporary and not counted. The larger gain is in kind: seven conventions and no
callback list, against two resolvers and nine passes.

## Measurements: with and without each rule

Functions without evidence, as each rule is added in this order. `(−n)` is what
that rule alone removes at its place in the order.

| Rule | AlexClaw | Private project A | tomato |
|---|---|---|---|
| Functions in the project | 3,423 | 508 | 666 |
| Calls | 575 (−2,848) | 80 (−428) | 63 (−603) |
| Compile-time calls and macros | 573 (−2) | 78 (−2) | 60 (−3) |
| Derived callbacks | 160 (−413) | 34 (−44) | 35 (−25) |
| `{Mod, :fun, args}` | 123 (−37) | 33 (−1) | 31 (−4) |
| `{Mod, :fun}` | 111 (−12) | 25 (−8) | 28 (−3) |
| Convention 1, `use Mod, :name` | 111 (0) | 21 (−4) | 24 (−4) |
| Convention 2, `child_spec/1` | 101 (−10) | 21 (0) | 24 (0) |
| Convention 3, controller `render` | 101 (0) | 16 (−5) | 23 (−1) |
| Convention 4, `render_errors` | 100 (−1) | 14 (−2) | 21 (−2) |
| Convention 5, logger handler | 97 (−3) | 14 (0) | 21 (0) |
| Convention 6, plug `init/1` | 95 (−2) | 14 (0) | 21 (0) |
| Convention 7, router labels | 95 (0) | 14 (0) | 21 (0) |
| Dev build | 95 (0) | 13 (−1) | 21 (0) |
| Named in scripts and configuration | 92 (−3) | 13 (0) | 21 (0) |
| Called only by tests | 25 (−67) | 13 (0) | 14 (−7) |
| **No use found** | **25** | **13** | **14** |

Two of the 25 on AlexClaw are private functions the compiler removes.

- **Convention 6 and the dev build overlap.** Without convention 6 the dev build
  finds the same 2 functions on AlexClaw. With both environments compiled the
  convention has no case left in these projects, so it is the first candidate for
  removal.
- **Convention 7** adds labels to edges and proves no function.

Functions that lose their only evidence when one rule is taken away:

| Rule removed | AlexClaw | Private project A | tomato |
|---|---|---|---|
| Compile-time calls and macros | 2 | 2 | 3 |
| Derived callbacks | 409 | 44 | 25 |
| `{Mod, :fun, args}` | 37 | 1 | 4 |
| `{Mod, :fun}` | 12 | 8 | 3 |

**Test-only matching** uses today's source reader for `.exs` files, which partly
matches by name. The 67 and 7 are therefore an estimate.

### The 25 AlexClaw functions

The live report at build 298 listed 25; build 299 removed `panel/1`.

| Function | Result |
|---|---|
| `panel/1` | Called (from a template) |
| `InfiniteDate.day_to_elixir/1` | Called |
| `InfiniteDate.encode/1` | Derived callback |
| `InfiniteDate.decode/1` | Derived callback |
| `Release.migrate/0` | Named in `docker-compose.yml:42`, `docker-compose_swarm.yml:37` |
| `PromptParser.valid_plan_step?/1` | Unused: private, removed by the compiler |
| `RSSCollector.escape_markdown/1` | Unused: private, removed by the compiler |
| `Scenarios.run/2` | No use; documented in its `@moduledoc` as an operator command |
| `Scenarios.names/0` | No use |
| `SkillAPI.send_message/3` | No use in the project; documented for plugins (`skill-api.md:115`) |
| `SkillAPI.send_html/3` | Same (`skill-api.md:118`) |
| `SkillAPI.skill_outcomes/3` | Same (`skill-api.md:180`) |
| `SkillAPI.skill_outcome_stats/2` | Same (`skill-api.md:183`) |
| `SkillAPI.send_telegram_html/3` | No use; appears in a comment of the skill template |
| `Challenge.lifetime_seconds/0` | No use |
| `Challenge.take_for_session/1` | No use |
| `CommandParser.query_flag?/2` | No use |
| `Reasoning.steps_for_iteration/2` | No use |
| `Reasoning.Loop.status/1` | No use |
| `Release.rollback/2` | No use; an operator function by convention |
| `Migrator.migrate_feeds/0` | No use |
| `CodeGenerator.gather_knowledge/2` | No use; only its own default-argument wrapper calls it |
| `Coder.handle/2` | No use; same |
| `TelegramNotify.format_for_telegram/1` | No use |
| `Upgrade.Legacy03.ciphertext?/1` | No use |

Two called, two callbacks, one named, two proven unused, 18 without any use.

### Unused functions hidden today

| Project | Function |
|---|---|
| AlexClaw | `AdminPassword.iterations/0`, `Secret.kinds/0`, `ApiMap.path/0`, `LLM.Client.setting_api_key/1`, `Reasoning.list_sessions_by_status/1` (calls only itself) |
| Private project A | 2 functions |
| tomato | `Incus.Cleanup.project/0`, `CoreComponents.input/1` (calls only itself) |

A text search of each project found no use of these.

## Criteria for removing the old passes

Fixed before step 1 measures anything. A change to this section after the first
measurement must state the result that prompted it.

### What is compared

Today's graph and the graph built from records, for every edge kind, functions and
modules separately, and the two dead-code lists. The projects are AlexClaw, private
project A, tomato, the daemon's own source, one umbrella project, and projects
chosen by someone else, for which only counts are reported.

### What counts as explained

Each difference is assigned to a rule by code, not by hand. A rule is valid only if:

1. it cites a specification: the documentation of Elixir, Erlang/OTP or the
   framework that defines the behaviour;
2. it names no project, and no module or path of a project;
3. it has a test on an invented example.

The rules known before measuring:

| Rule | Specification |
|---|---|
| A shorter arity stands for the function with default arguments | `Kernel.def/2`, default arguments |
| An unused private function has no compiled form | compiler, "function is unused" |
| A `quote` body runs in the module that receives it | `Kernel.SpecialForms.quote/2` |
| Record accessors are macros and leave no call | `Record.defrecord/3` |
| Calls in templates belong to the function the template compiles to | `Phoenix.Component.embed_templates/2`, `sigil_H/2` |
| A call written only in documentation or a comment is no call | none needed |
| Conventions 1 to 7 | section 4 |

A difference no rule covers is *unexplained*.

### To pass

| # | Criterion | Threshold |
|---|---|---|
| 1 | Edges of today's graph missing from the new one, unexplained | 0 on every project |
| 2 | Edges only in the new graph: (a) with a resolved call behind them, unexplained; (b) inferred from a literal, a behaviour or a convention alone | (a) 0 on every project; (b) `callback`: every edge checked by code (the behaviour is declared, the callback exists in it, the module defines it), 0 exceptions; every other rule: all functions only it keeps in use checked by hand if there are 60 or fewer, otherwise 60 chosen at random, 0 wrong |
| 3 | Functions newly reported dead whose name occurs elsewhere in the project's source, unexplained | 0 on every project. A function whose name occurs only as an atom is *not determined*, with file and line: neither dead nor explained |
| 4 | Functions no longer reported dead without a record that names the evidence | 0 on every project |
| 5 | Records after a series of single-file compiles equal those of one full compile | identical |
| 6 | Compiled project modules that could not be read | 0, except modules built without debug information |
| 7 | Source reader against Pass 4, for test files and the fallback: edges missing, unexplained | 0 on every project |
| 8 | Compile time with the tracer, median of 3 full compiles | at most 1.25 times without it |

Criterion 2 was changed at build 302. Its first form counted an added edge as
explained when the rule that derived it was on the list, so an inferred edge
explained itself and the criterion could not fail for it. The result that showed
this: 0 unexplained added edges on all four projects, while 338 of 439 on AlexClaw,
78 of 144 on private project A, 59 of 81 on tomato and 94 of 110 in the daemon's
source had no resolved call behind them.

The check of (b) was fixed at build 303. The decision on the functions checked by
hand is made by a person other than the author of the rules.

Criteria 1 to 6 and 8 allow the passes of section 8 to be replaced. Pass 4 also
needs criterion 7. An unexplained difference in a project known by counts only
blocks the removal until an invented example reproduces it.

### To abandon

Any one of these ends the approach, and step 1 is removed:

1. **A real use that cannot be derived.** A call or literal present in the source,
   compiled in test or dev, that neither reader sees and no framework documents.
2. **Conventions keep growing.** More than 3 conventions are needed beyond the seven
   and the three of section 4, or one can only be stated by naming a project. That
   would be the present design again, under another name.
3. **It does not generalise.** After two rounds of corrections, a project known by
   counts only still shows unexplained missing edges.
4. **Records drift.** Criterion 5 fails and the cause lies in what Mix recompiles,
   so that only a full compile on every change would be correct.
5. **Projects do not compile.** More than 1 in 5 of the projects compared cannot be
   compiled by the daemon in test. The source fallback would then be the normal
   case.
6. **It is not smaller.** The new code, without tests and the comparison, passes
   1,900 lines.

## The end of step 1

Step 1 runs two systems side by side, and has two possible ends:

- **The criteria pass:** steps 2 and 3 replace the old passes. A pass and its
  replacement are never both in use for an answer. The comparison is removed with
  the last replaced pass.
- **The approach is abandoned, or neither has happened by build 320:** the tracer,
  the readers, the stored records, the comparison and its endpoint are removed.

Build 320 is a limit in code: a test fails from that build on while the comparison
exists. The new code of step 1 sits in one folder, `lib/giulia/compiled/`, with one
call from the indexer and one endpoint, so removing it is one commit. Records are
written beside the build, so no cache format changes.

During step 1 no answer reads a record. The compile with the tracer must not change
the outcome either: if it fails, the project is compiled once more without the
tracer, and only that result counts, as today.

## Results of step 1

Measured at build 303, all four projects compiled for test and dev.

| | AlexClaw | Private project A | tomato | Daemon |
|---|---|---|---|---|
| Edges into functions, today / records | 4,681 / 5,118 | 725 / 868 | 959 / 1,039 | 3,445 / 3,555 |
| Missing, unexplained | 0 | 0 | 0 | 0 |
| Added with a resolved call / of these unexplained | 101 / 1 | 66 / 0 | 22 / 0 | 16 / 0 |
| Added, inferred only | 337 | 78 | 59 | 94 |
| Callback edges checked by code / exceptions | 436 / 0 | 44 / 0 | 32 / 0 | 112 / 0 |
| Module pairs, today / records | 925 / 932 | 176 / 222 | 221 / 248 | 589 / 588 |
| Missing or added, unexplained | 0 | 0 | 0 | 0 |
| Added, inferred only | 30 | 3 | 12 | 4 |
| Reported dead, today / records | 30 / 30 | 12 / 12 | 12 / 13 | 5 / 8 |
| Newly reported, unexplained | 1 | 0 | 1 | 1 |
| No longer reported, without evidence | 0 | 0 | 0 | 0 |
| Nothing found that starts the module | 1 | 0 | 0 | 0 |
| Not determined | 2 | 2 | 1 | 1 |
| Named in a script or compose file only | 2 | 0 | 0 | 0 |
| Called only in files that are not compiled | 100 | 0 | 26 | 59 |
| Unreadable modules | 0 | 0 | 0 | 0 |

Functions that would be reported dead without the inferred edges, per rule. Two
names mean that both rules, and no other, lead to the function:

| Rule | AlexClaw | Private project A | tomato | Daemon |
|---|---|---|---|---|
| `callback` | 373 | 42 | 30 | 99 |
| `started` | 28 | 1 | 3 | 18 |
| `mf` and `route` | 10 | 8 | 3 | 0 |
| `child_spec` | 10 | 0 | 0 | 1 |
| `mfa` | 7 | 0 | 0 | 1 |
| `use_atom` | 0 | 4 | 4 | 0 |
| `view_render` | 0 | 5 | 1 | 0 |
| `render_errors` | 1 | 1 | 1 | 1 |
| `callback` and `route` | 1 | 0 | 0 | 2 |
| `logger_handler` | 3 | 0 | 0 | 0 |
| `mfa_prepended` | 1 | 0 | 0 | 0 |
| `mf` | 0 | 1 | 0 | 0 |
| `layout` and `mf` | 0 | 0 | 0 | 1 |
| Total | 434 | 62 | 42 | 123 |

- **Criteria 1, 4 and 6** hold on these four projects.
- **Criterion 2 (a) does not hold on AlexClaw.** One call, in code that
  `use Nostrum.Consumer` generates, has the line of the macro's own file, because
  the macro quotes with `location: :keep`. No macro call is recorded on that line.
- **Criterion 2 (b)** holds for `callback`. No other rule has more than 60
  functions, so all 117 are to be checked by hand; that is open.
- **Criterion 3 does not hold yet.** Read by hand, the three functions are unused,
  but no rule explains them.
- **Criterion 5** holds in a test on an invented project, not yet on a real one.
- **Not measured:** an umbrella project, projects known by counts only, criterion 7,
  and criterion 8 as a median of three.

**Rules were added after measuring.** The rules in the table above were fixed first;
those the comparison also uses, listed by its `rules` field, were written after a
result showed the need. They describe the four projects by construction. Only
projects not used so far can show that they generalise.

**An environment left out can hide a use.** Compared for test only, private project A
had a function used by a dev route alone. It was reported dead, and explained by the
rule that its name occurs only as an atom. That rule is removed: such functions are
not determined. Dev is compared by default, and a result without it says so.

**Compiles of several projects can disturb each other, with or without the tracer.**
`mix deps.get` deletes the build marker of every dependency it fetches in all
folders beside its own build folder (`Mix.Dep.Fetcher`). The daemon keeps the builds
of all projects beside each other, so a fetch for one project during the compile of
another makes that compile fail with "the dependency build is outdated". Two
invented projects reproduce it with the tracer and without, and it does not occur
when their build folders have different parents. Compiled alone, from an empty build
folder, the daemon's source compiles with the tracer in test and in dev.

**Changes to the design, with the result that prompted each:**

| Change | Prompted by |
|---|---|
| `{Mod, :fun}` gives an edge only in code a framework generated | In written code the pair was a storage key or a list of names; in generated code it is the only evidence of a dashboard's metrics |
| Types and specifications are read from the compiled file | Modules named only in a type had no record |
| `Plug.Router.forward/2` is a convention | 2 missing edges in the daemon's own source |
| A layout (`put_layout/2`, `layout:`) is a convention | Follows from the first change |
| A generated `child_spec/1` is no evidence for the function it starts; the code that starts the module is | 58 start functions of three projects had no other evidence than their own module |
| The source reader must also cover `.ex` files outside the compile paths | Plugin files on AlexClaw call functions nothing else uses |

Two conventions are therefore added to the ten of section 4; the limit is three.

## Limits

- `apply(mod, fun, args)` with values known only at run time leaves no trace.
- A public function used only by another repository, or typed in a console, has no
  evidence. The answer says "no use found in this project".
- Umbrella projects have one compiled folder per application. The present lookup
  expects one application and must be extended; not measured.
- The daemon's scan of its own project uses a different build and needs the same
  treatment as other projects. The comparison was run on it outside the daemon.
- A project that does not compile gets a source-based graph and no dead-code
  findings.

## Order of work

1. **Record and compare.** Store records on each compile (test). No answer changes
   and nothing is deleted. An endpoint returns the comparison: counts only by
   default, so that it can be run on a private project and shared; names on request.
   Only the comparison compiles dev, unless told not to; a scan does not.
2. **Graph.** Build edges from records, add the `evidence` block and the shared
   source reader, remove the builder passes.
3. **Dead code.** Read it from the graph; remove the collector, the template
   reader, the patterns and the callback list.
4. **Dev environment and "named in".**

The criteria above decide whether steps 2 and 3 go ahead.
