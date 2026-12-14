defmodule Giulia.Knowledge.UndefinedCalls do
  @moduledoc """
  Undefined-call detection: calls whose target function does not exist.

  Every call into the project is classified:

    * **resolved** — a definition with that name and arity is in scope;
    * **undefined** — no definition matches and nothing in scope could
      define one: a finding, with the reason (`no function named f`,
      `f defined with arity 1, called with 2`, `M.f/1 is private`);
    * **unverified** — no definition matches, but something in scope can
      define functions that source analysis does not enumerate (a `use`,
      an import of a module outside the project without a literal `only:`,
      `@before_compile`, a definition with a computed name). Every such
      cause is recorded.

  Calls into modules outside the project (stdlib, dependencies) are out of
  scope and not counted.

  Unverified calls are grouped by cause, each with `calls` (calls the
  cause could explain) and `only_cause` (calls nothing else could
  explain). A call with several causes counts in each of its groups, so
  the group counts can add up to more than `calls_unverified`.

  This module implements the source route: names are resolved from the
  AST, with `Kernel` and `Kernel.SpecialForms` imported implicitly, `use`
  and `@before_compile` expanded
  (`Giulia.Knowledge.UndefinedCalls.Expansions`), imports of Elixir
  and OTP modules checked against their exports, and dependency modules
  read from the project's dependency source
  (`Giulia.Knowledge.UndefinedCalls.Dependencies`) for what their `use`
  injects and what an import of them brings. A call inside the arguments
  of a dependency macro is never a finding: the macro may take its
  arguments as syntax (`gen all x <- ...`, query DSLs), so such a call is
  unverified with cause `dependency_macro_argument`. Export lists and
  expansions come from the daemon's own Elixir and OTP versions, which may
  differ from the analysed project's. A module whose `use` expansion
  failed is listed as incomplete (`skipped`, reason
  `use_expansion_failed`).
  """

  alias Giulia.AST.LexicalScope
  alias Giulia.Knowledge.UndefinedCalls.Compiled
  alias Giulia.Knowledge.UndefinedCalls.Dependencies
  alias Giulia.Knowledge.UndefinedCalls.Expansions
  alias Giulia.Knowledge.UndefinedCalls.Scope
  alias Giulia.Knowledge.UndefinedCalls.Using
  alias Giulia.Knowledge.UndefinedCalls.Walker

  @kernel (Kernel.__info__(:functions) ++ Kernel.__info__(:macros)) |> MapSet.new()

  @type finding :: %{
          path: String.t(),
          line: non_neg_integer(),
          call: String.t(),
          reason: String.t(),
          text: String.t(),
          route: String.t()
        }

  @type report :: %{
          calls_checked: non_neg_integer(),
          calls_unverified: non_neg_integer(),
          findings: [finding()],
          unverified: [map()],
          modules_skipped: non_neg_integer(),
          skipped: [map()],
          routes: %{compiled: [String.t()], source: [String.t()]},
          notes: [String.t()]
        }

  @doc """
  Check an indexed project: every file in its index, the compiled route
  over its `.beam` directory (`Giulia.Knowledge.Builder.beam_directory/1`)
  when there is one, the source route for the rest. The report also
  carries `compile_coverage` (`Giulia.Context.ScanConfig.compile_coverage/1`):
  files under paths only `MIX_ENV=dev` compiles have no BEAMs and are
  checked from source.
  """
  @spec check_project(String.t(), keyword()) :: map()
  def check_project(project_path, opts \\ []) do
    {sources, unreadable} =
      project_path
      |> Giulia.Context.Store.all_asts()
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(fn path -> {path, File.read(path)} end)
      |> Enum.split_with(&match?({_path, {:ok, _}}, &1))

    compiled =
      case Giulia.Knowledge.Builder.beam_directory(project_path) do
        nil -> {:error, "no compiled .beam directory for #{project_path}"}
        ebin -> Compiled.check(ebin, Giulia.Context.Indexer.compiled_since(project_path))
      end

    opts =
      opts
      |> Keyword.put(:compiled, compiled)
      |> Keyword.put_new(:deps_root, Dependencies.root(project_path))

    report =
      sources
      |> Enum.map(fn {path, {:ok, source}} -> {path, source} end)
      |> check_sources(opts)

    unreadable_entry =
      for {path, {:error, reason}} <- unreadable,
          do: %{reason: "unreadable: #{reason}", count: 1, sample: [path]}

    %{
      report
      | modules_skipped: report.modules_skipped + length(unreadable),
        skipped: report.skipped ++ unreadable_entry
    }
    |> Map.put(:compile_coverage, Giulia.Context.ScanConfig.compile_coverage(project_path))
  end

  @doc """
  Check a set of source files, given as `{path, source}`. Every file is
  parsed in its own task, so no process holds all the trees at once.

  Options: `:max_concurrency` (default: schedulers online), `:timeout`
  per file in ms (default 60 000), `:expansion_timeout` per Elixir/OTP
  `use` expansion in ms (default 5 000), `:expand_stdlib` the function
  expanding an Elixir/OTP `use` (default `Using.expand_stdlib/3`), and
  `:compiled`, the result of `Giulia.Knowledge.UndefinedCalls.Compiled.check/1`
  (default: none), and `:deps_root`, the dependency folder that
  dependency modules are read from (`Dependencies.root/1`; default: none,
  so a `use` or `import` of a dependency stays a gap).

  With a compiled result, a file whose modules are all compiled and fresh
  takes the compiled route: the compiler has resolved every call in it, so
  each in-scope call is resolved unless xref reports it undefined. Every
  other file takes the source route. `routes` lists the files of each. A
  compiled result `{:error, reason}` sends every file to the source route
  and is noted.
  """
  @spec check_sources([{String.t(), String.t()}], keyword()) :: report()
  def check_sources(sources, opts \\ []) do
    concurrency = Keyword.get(opts, :max_concurrency, System.schedulers_online())

    results =
      sources
      |> Task.async_stream(&analyze_file/1,
        max_concurrency: concurrency,
        timeout: Keyword.get(opts, :timeout, 60_000),
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Enum.map(fn
        {:ok, result} ->
          result

        {:exit, {{path, _source}, reason}} ->
          {:error, path, "analysis failed: #{inspect(reason)}"}
      end)

    {files, failures} = Enum.split_with(results, &match?({:ok, _}, &1))
    files = Enum.map(files, fn {:ok, file} -> file end)

    expander = Keyword.get(opts, :expand_stdlib, &Using.expand_stdlib/3)

    ctx =
      context(
        files,
        expander,
        Keyword.get(opts, :expansion_timeout, 5_000),
        Keyword.get(opts, :deps_root)
      )

    compiled = compiled_route(Keyword.get(opts, :compiled))

    {compiled_files, source_files} =
      Enum.split_with(files, &MapSet.member?(compiled.sources, &1.path))

    source_verdicts =
      Enum.flat_map(source_files, fn file ->
        by_id = Map.new(file.calls, &{&1.id, &1})

        for call <- file.calls do
          verdict =
            call
            |> classify(file, ctx)
            |> within_dependency_macro(call, file, by_id, ctx)

          {file, call, verdict}
        end
      end)

    compiled_verdicts =
      Enum.flat_map(compiled_files, &compiled_verdicts(&1, ctx, compiled.findings))

    (source_verdicts ++ compiled_verdicts)
    |> Enum.reject(fn {_file, _call, verdict} -> verdict == :out_of_scope end)
    |> build_report(failures, ctx.project, %{
      compiled: Enum.map(compiled_files, & &1.path),
      source: Enum.map(source_files, & &1.path),
      compiled_modules: Enum.flat_map(compiled_files, &Map.keys(&1.definitions)),
      note: compiled.note
    })
  end

  defp compiled_route({:ok, result}) do
    %{
      sources: result.sources,
      findings: Enum.group_by(result.findings, & &1.path),
      note: nil
    }
  end

  defp compiled_route({:error, reason}) do
    %{
      sources: MapSet.new(),
      findings: %{},
      note: "Compiled route unavailable (#{reason}); every file was checked from source."
    }
  end

  defp compiled_route(nil), do: %{sources: MapSet.new(), findings: %{}, note: nil}

  # A compiled file: the compiler resolved every call; xref names the
  # undefined ones. Each xref finding is matched to its source call by
  # line, name and arity; a finding with no visible source call (a call
  # generated by a macro) is reported on its own.
  defp compiled_verdicts(file, ctx, findings_by_path) do
    findings = Map.get(findings_by_path, file.path, [])
    by_site = Map.new(findings, &{{&1.line, &1.name, &1.arity}, &1})

    verdicts =
      Enum.map(file.calls, fn call ->
        case {classify(call, file, ctx), Map.get(by_site, {call.line, call.name, call.arity})} do
          {:out_of_scope, nil} -> {file, call, :out_of_scope}
          {_verdict, nil} -> {file, call, :resolved}
          {_verdict, finding} -> {file, call, {:undefined, finding.reason}}
        end
      end)

    matched =
      for {_f, call, {:undefined, _}} <- verdicts,
          into: MapSet.new(),
          do: {call.line, call.name, call.arity}

    unmatched =
      for finding <- findings,
          not MapSet.member?(matched, {finding.line, finding.name, finding.arity}) do
        call = %{
          kind: :compiled,
          label: finding.call,
          line: finding.line,
          name: finding.name,
          arity: finding.arity
        }

        {file, call, {:undefined, finding.reason}}
      end

    verdicts ++ unmatched
  end

  # Project-wide tables: definitions (after `use`/`@before_compile`
  # expansion), the definitions of dependency modules read from source,
  # the expansions themselves, and the exports of every trusted
  # non-project module that is imported anywhere.
  defp context(files, expander, expansion_timeout, deps_root) do
    facts = Enum.reduce(files, %{}, fn file, acc -> merge_facts(acc, file.facts) end)
    use_opts = Enum.reduce(files, %{}, fn file, acc -> Map.merge(file.use_opts, acc) end)

    scope_uses =
      Enum.flat_map(files, fn file ->
        Enum.flat_map(file.scopes, fn {_id, scope} -> scope.uses end)
      end)

    scope_imports =
      Enum.flat_map(files, fn file ->
        Enum.flat_map(file.scopes, fn {_id, scope} -> Enum.map(scope.imports, & &1.module) end)
      end)

    project_hooks = for {_m, f} <- facts, hook <- f.before_compile, do: hook

    deps =
      (scope_uses ++
         scope_imports ++ project_hooks ++ Enum.flat_map(facts, fn {_m, f} -> f.uses end))
      |> Enum.uniq()
      |> Enum.reject(&(Map.has_key?(facts, &1) or String.starts_with?(&1, "__MODULE__")))
      |> Dependencies.load(deps_root, &analyze_dependency_file/1)

    # A project module shadows a dependency module of the same name.
    all_facts = Map.merge(deps.facts, facts)

    roots = scope_uses ++ Enum.flat_map(all_facts, fn {_m, f} -> f.uses end)
    hooks = for {_m, f} <- all_facts, hook <- f.before_compile, do: {:before_compile, hook}

    expansions =
      Expansions.build(roots ++ hooks, all_facts, use_opts, expander, expansion_timeout)

    project =
      files
      |> Enum.reduce(%{}, fn file, acc -> Scope.merge(acc, file.definitions) end)
      |> Expansions.apply_to_definitions(facts, expansions)

    dependencies =
      deps.definitions
      |> Map.drop(Map.keys(project))
      |> Expansions.apply_to_definitions(Map.drop(deps.facts, Map.keys(facts)), expansions)

    exports =
      for name <- Enum.uniq(scope_imports ++ Expansions.imported_modules(expansions)),
          not Map.has_key?(project, name),
          not Map.has_key?(dependencies, name),
          not String.starts_with?(name, "__MODULE__"),
          into: %{},
          do: {name, export_set(name)}

    %{
      project: project,
      dependencies: dependencies,
      dependency_macros: Map.drop(deps.macros, Map.keys(project)),
      expansions: expansions,
      exports: exports
    }
  end

  defp export_set(name) do
    case Using.exports(name) do
      {:ok, exports} -> exports
      :not_trusted -> :not_trusted
    end
  end

  defp merge_facts(acc, facts) do
    Map.merge(acc, facts, fn _module, a, b ->
      Map.merge(a, b, fn
        _key, x, y when is_list(x) -> Enum.uniq(x ++ y)
        _key, x, y when is_boolean(x) -> x or y
      end)
    end)
  end

  defp analyze_file({path, source}) do
    case Sourceror.parse_string(source) do
      {:ok, ast} ->
        walked = Walker.walk(ast)
        lines = source |> String.split(["\r\n", "\n"]) |> List.to_tuple()

        {:ok,
         %{
           path: path,
           calls: walked.calls,
           scopes: walked.scopes,
           definitions: Scope.definitions(ast, walked.modules),
           facts: walked.modules,
           use_opts: walked.use_opts,
           text: Map.new(walked.calls, &{&1.line, line_text(lines, &1.line)})
         }}

      {:error, _} ->
        {:error, path, "parse_error"}
    end
  end

  # A dependency file also yields its public macros, default arities
  # included: calls in their arguments cannot be checked from source.
  defp analyze_dependency_file({_path, source} = input) do
    with {:ok, file} <- analyze_file(input),
         {:ok, ast} <- Sourceror.parse_string(source) do
      {:ok, Map.put(file, :macros, macro_signatures(ast))}
    end
  end

  defp macro_signatures(ast) do
    {functions, _gaps} = Giulia.AST.Extraction.extract_definitions(ast)

    for %{type: :defmacro} = f <- functions,
        arity <- Map.get(f, :min_arity, f.arity)..f.arity//1,
        reduce: %{} do
      acc ->
        Map.update(acc, f.module, MapSet.new([{f.name, arity}]), &MapSet.put(&1, {f.name, arity}))
    end
  end

  defp line_text(lines, line) when line > 0 and line <= tuple_size(lines),
    do: String.trim(elem(lines, line - 1))

  defp line_text(_lines, _line), do: ""

  # ----------------------------------------------------------------------------
  # Classification
  # ----------------------------------------------------------------------------

  defp classify(%{kind: :remote, target: target} = call, _file, ctx) do
    case Map.fetch(ctx.project, target) do
      {:ok, entry} -> remote_verdict(entry, call)
      :error -> :out_of_scope
    end
  end

  defp classify(%{kind: :local} = call, file, ctx) do
    scope = Map.fetch!(file.scopes, call.scope)
    entry = Map.get(ctx.project, call.module, %{defs: %{}, gaps: []})
    signature = {call.name, call.arity}

    cond do
      kernel_admits?(scope.imports, call.name, call.arity) -> :resolved
      Map.has_key?(entry.defs, signature) -> :resolved
      true -> local_unresolved(call, scope, entry, ctx)
    end
  end

  defp remote_verdict(entry, call) do
    case Map.get(entry.defs, {call.name, call.arity}) do
      :public ->
        :resolved

      :private ->
        {:undefined, "#{call_label(call)} is private"}

      nil when entry.gaps != [] ->
        {:unverified, entry.gaps}

      nil ->
        {:undefined, missing_reason(call, entry.defs)}
    end
  end

  defp local_unresolved(call, scope, entry, ctx) do
    from_uses = Expansions.lexical(ctx.expansions, scope.uses, call.module)

    imported =
      Enum.filter(scope.imports ++ from_uses.imports, fn spec ->
        spec.module != "Kernel" and LexicalScope.import_admits?(spec, call.name, call.arity)
      end)

    if Enum.any?(imported, &import_resolves?(&1, call, ctx)) do
      :resolved
    else
      causes =
        Enum.flat_map(imported, &import_causes(&1, ctx)) ++ from_uses.gaps ++ entry.gaps

      case Enum.uniq(causes) do
        [] ->
          defs =
            Enum.reduce(imported, entry.defs, fn spec, acc ->
              case module_entry(ctx, spec.module) do
                {:ok, imported_entry} -> Map.merge(acc, imported_entry.defs)
                :error -> acc
              end
            end)

          {:undefined, missing_reason(call, defs)}

        causes ->
          {:unverified, causes}
      end
    end
  end

  defp import_resolves?(spec, call, ctx) do
    case {module_entry(ctx, spec.module), Map.get(ctx.exports, spec.module)} do
      {{:ok, entry}, _} -> Map.get(entry.defs, {call.name, call.arity}) == :public
      {:error, %MapSet{} = exports} -> MapSet.member?(exports, {call.name, call.arity})
      # The compiler rejects a literal `only:` naming a function that does not exist.
      {:error, _not_trusted} -> is_list(spec.only)
    end
  end

  # A trusted module's exports are complete: an import of it explains
  # nothing it does not export.
  defp import_causes(spec, ctx) do
    case {module_entry(ctx, spec.module), Map.get(ctx.exports, spec.module)} do
      {{:ok, entry}, _} -> entry.gaps
      {:error, %MapSet{}} -> []
      {:error, _not_trusted} -> [%{cause: "import", subject: spec.module}]
    end
  end

  # A finding inside the arguments of a dependency macro (at any depth) is
  # unverified: the macro may treat its arguments as syntax, not calls.
  defp within_dependency_macro({:undefined, _reason} = verdict, call, file, by_id, ctx) do
    case dependency_macro_ancestor(Map.get(by_id, call.parent), file, by_id, ctx) do
      nil -> verdict
      label -> {:unverified, [%{cause: "dependency_macro_argument", subject: label}]}
    end
  end

  defp within_dependency_macro(verdict, _call, _file, _by_id, _ctx), do: verdict

  defp dependency_macro_ancestor(nil, _file, _by_id, _ctx), do: nil

  defp dependency_macro_ancestor(call, file, by_id, ctx) do
    dependency_macro(call, file, ctx) ||
      dependency_macro_ancestor(Map.get(by_id, call.parent), file, by_id, ctx)
  end

  defp dependency_macro(%{kind: :remote, target: target, name: name, arity: arity}, _file, ctx) do
    if macro?(ctx, target, name, arity), do: "#{target}.#{name}/#{arity}"
  end

  # A local call is a dependency macro when the module does not define it
  # and an import in its scope that admits it names a dependency macro.
  defp dependency_macro(%{kind: :local} = call, file, ctx) do
    scope = Map.fetch!(file.scopes, call.scope)
    entry = Map.get(ctx.project, call.module, %{defs: %{}})

    unless Map.has_key?(entry.defs, {call.name, call.arity}) do
      from_uses = Expansions.lexical(ctx.expansions, scope.uses, call.module)

      Enum.find_value(scope.imports ++ from_uses.imports, fn spec ->
        if LexicalScope.import_admits?(spec, call.name, call.arity) and
             macro?(ctx, spec.module, call.name, call.arity),
           do: "#{spec.module}.#{call.name}/#{call.arity}"
      end)
    end
  end

  defp macro?(ctx, module, name, arity) do
    case Map.fetch(ctx.dependency_macros, module) do
      {:ok, macros} -> MapSet.member?(macros, {name, arity})
      :error -> false
    end
  end

  # An imported module's definitions: the project's, else a dependency's
  # read from source. Calls *into* dependencies stay out of scope; only
  # imports consult them.
  defp module_entry(ctx, module) do
    case Map.fetch(ctx.project, module) do
      {:ok, entry} -> {:ok, entry}
      :error -> Map.fetch(ctx.dependencies, module)
    end
  end

  defp kernel_admits?(imports, name, arity) do
    MapSet.member?(@kernel, {name, arity}) and
      case Enum.find(imports, &(&1.module == "Kernel")) do
        nil -> true
        spec -> LexicalScope.import_admits?(spec, name, arity)
      end
  end

  defp missing_reason(call, defs) do
    arities = for {{name, arity}, _} <- defs, name == call.name, do: arity

    case Enum.sort(arities) do
      [] ->
        "no function named #{call.name}"

      list ->
        "#{call.name} defined with arity #{Enum.join(list, ", ")}, called with #{call.arity}"
    end
  end

  defp call_label(%{kind: :remote, target: target, name: name, arity: arity}),
    do: "#{target}.#{name}/#{arity}"

  defp call_label(%{kind: :compiled, label: label}), do: label

  defp call_label(%{name: name, arity: arity}), do: "#{name}/#{arity}"

  # ----------------------------------------------------------------------------
  # Report
  # ----------------------------------------------------------------------------

  defp build_report(classified, failures, project, routes) do
    compiled_paths = MapSet.new(routes.compiled)

    findings =
      for {file, call, {:undefined, reason}} <- classified do
        %{
          path: file.path,
          line: call.line,
          call: call_label(call),
          reason: reason,
          text: Map.get(file.text, call.line, ""),
          route: if(MapSet.member?(compiled_paths, file.path), do: "compiled", else: "source")
        }
      end

    unverified = for {file, call, {:unverified, causes}} <- classified, do: {file, call, causes}

    # A failed expansion matters only where the source route was used.
    compiled_modules = MapSet.new(routes.compiled_modules)

    incomplete =
      for {module, entry} <- project,
          not MapSet.member?(compiled_modules, module),
          Enum.any?(entry.gaps, &(&1.cause == "use_expansion_failed")),
          do: module

    skipped = group_skipped(failures) ++ incomplete_entry(incomplete)

    %{
      calls_checked: length(classified),
      calls_unverified: length(unverified),
      findings: Enum.sort_by(findings, &{&1.path, &1.line}),
      unverified: group_unverified(unverified),
      modules_skipped: length(failures) + length(incomplete),
      skipped: skipped,
      routes: %{compiled: Enum.sort(routes.compiled), source: Enum.sort(routes.source)},
      notes: notes(findings, unverified, incomplete) ++ List.wrap(routes.note)
    }
  end

  # Modules a failed `use` expansion left incomplete: their calls are
  # unverified with the failure as cause, and they are listed here.
  defp incomplete_entry([]), do: []

  defp incomplete_entry(modules) do
    sorted = Enum.sort(modules)
    [%{reason: "use_expansion_failed", count: length(sorted), sample: Enum.take(sorted, 5)}]
  end

  defp group_unverified(unverified) do
    unverified
    |> Enum.flat_map(fn {file, call, causes} ->
      Enum.map(causes, &{cause_label(&1), file, call, length(causes) == 1})
    end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {reason, entries} ->
      {_reason, file, call, _only} = hd(entries)

      %{
        reason: reason,
        calls: length(entries),
        only_cause: Enum.count(entries, &elem(&1, 3)),
        example: %{
          path: file.path,
          line: call.line,
          call: call_label(call),
          text: Map.get(file.text, call.line, "")
        }
      }
    end)
    |> Enum.sort_by(&{-&1.calls, &1.reason})
  end

  defp cause_label(%{cause: cause, subject: subject}), do: "#{cause} #{subject}"

  defp group_skipped([]), do: []

  defp group_skipped(failures) do
    failures
    |> Enum.group_by(fn {:error, _path, reason} -> reason end, fn {:error, path, _} -> path end)
    |> Enum.map(fn {reason, paths} ->
      %{reason: reason, count: length(paths), sample: Enum.take(Enum.sort(paths), 5)}
    end)
  end

  defp notes(findings, unverified, incomplete) do
    overlap =
      "A call with several causes counts in each of its unverified groups; " <>
        "group counts can add up to more than calls_unverified."

    not_clean =
      if findings == [] and unverified != [] do
        [
          "No undefined calls were found, but #{length(unverified)} calls could not be " <>
            "verified: the result is not clean."
        ]
      else
        []
      end

    failed =
      if incomplete == [] do
        []
      else
        [
          "#{length(incomplete)} modules are incomplete: a `use` expansion failed " <>
            "(see skipped, reason use_expansion_failed)."
        ]
      end

    [overlap | not_clean] ++ failed
  end
end
