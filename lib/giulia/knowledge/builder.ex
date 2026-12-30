defmodule Giulia.Knowledge.Builder do
  @moduledoc """
  Knowledge Graph Construction — Pure Functions.

  Builds a directed graph from AST data (modules, functions, imports, structs,
  callbacks). Runs 5 passes: vertices, dependency edges, xref call edges,
  AST-based function-call edges, and edge promotion (MFA→module + defdelegate).

  This module is intentionally stateless — it takes AST data and returns a
  `Graph.t()`. The Store GenServer spawns graph construction in a Task so the
  mailbox stays responsive to queries while the CPU does heavy AST traversal.
  """

  require Logger

  alias Giulia.AST.{Delegate, LexicalScope, Pipe, SourceTree}
  alias Giulia.Knowledge.TemplateReferences

  @doc """
  Build a complete knowledge graph from AST data.

  Takes `%{file_path => ast_data_map}` as produced by `Context.Store.all_asts/1`.
  Returns a `Graph.t()` with vertices (modules, functions, structs, behaviours)
  and edges (depends_on, calls, implements).
  """
  @spec build_graph(%{String.t() => map()}) :: Graph.t()
  def build_graph(ast_data) do
    # Read and parsed once: the passes walk the same files.
    ast_data
    |> SourceTree.attach()
    |> run_passes()
  end

  defp run_passes(ast_data) do
    graph = Graph.new(type: :directed)

    # Collect all module names for cross-referencing
    all_modules =
      ast_data
      |> Enum.flat_map(fn {_path, data} ->
        Enum.map(data[:modules] || [], & &1.name)
      end)
      |> MapSet.new()

    # Pass 1: Add vertices
    graph =
      Enum.reduce(ast_data, graph, fn {_path, data}, g ->
        g
        |> add_module_vertices(data)
        |> add_function_vertices(data)
        |> add_struct_vertices(data)
        |> add_behaviour_vertices(data)
      end)

    # Pass 2: Add edges
    graph =
      Enum.reduce(ast_data, graph, fn {_path, data}, g ->
        g
        |> add_dependency_edges(data, all_modules)
        |> add_implements_edges(data, all_modules)
      end)

    # Pass 3: Add xref call edges (if target project has compiled BEAM files)
    project_root = infer_project_root(ast_data)
    graph = add_xref_edges(graph, project_root)

    # Pass 4: Function-level call edges (AST-based)
    # Walks each function body to find calls to other project functions,
    # creating MFA→MFA edges like "Mod.foo/2" → "Other.bar/1"
    graph = add_function_call_edges(graph, ast_data, all_modules)

    # Pass 5: Promote function-level edges to module-level edges
    # Collapses MFA→MFA :calls edges into Module→Module :calls edges,
    # catching fully-qualified calls that bypass alias/import.
    # defdelegate targets are added first, as :depends_on: a delegate also
    # has a function edge, and promotion skips a pair that already has a
    # module edge. L3 persists :depends_on but not promoted :calls.
    graph =
      graph
      |> add_defdelegate_edges(ast_data, all_modules)
      |> promote_function_edges_to_module(all_modules)

    # Pass 6: Module-reference edges — catches modules passed as atom args to
    # framework macros (Phoenix router `get("/x", Controller, :action)`, Plug
    # `plug(Auth)`, supervision `children = [Endpoint]`, struct literals
    # `%Foo{}`). These aren't call-shaped, so passes 3-5 miss them.
    # Labeled `:references` (distinct from `:depends_on`/`:calls`) so
    # queries can filter it out for pure architectural views.
    graph = add_reference_edges(graph, ast_data, all_modules)

    # Pass 7: Protocol-dispatch edges — synthesizes {:calls, :protocol_impl}
    # edges from a protocol module to each function in its `defimpl` modules.
    # `Jason.encode(%MyApp.Struct{})` would otherwise look like a dead-end
    # to the static call graph because the dispatcher is compile-time
    # generated. This pass produces the edge the static call graph couldn't
    # see, so downstream detectors (dead_code, change_risk, etc.) treat
    # impl functions as live. See `feedback_dispatch_edge_synthesis.md`
    # for the architectural commitment this implements.
    graph = add_protocol_dispatch_edges(graph, ast_data)

    # Pass 8: Behaviour-dispatch edges — synthesizes
    # {:calls, :behaviour_impl} edges from an external-framework behaviour
    # module (GenServer, Mix.Task, Ecto.Type, Phoenix.LiveView, etc.) to
    # each callback function in each implementer. Reuses the static known-
    # behaviours map in `Knowledge.Behaviours` as the source of truth for
    # callback signatures; only emits edges for callbacks the implementer
    # actually defines.
    graph = add_behaviour_dispatch_edges(graph, ast_data)

    # Pass 9: Phoenix router-dispatch edges — parses route DSL calls
    # (`get "/path", Controller, :action`, `resources "/path", Controller`,
    # etc.) and synthesizes `{:calls, :router_dispatch}` edges from the
    # router module to each controller action. Controller actions are
    # runtime-dispatched by the Phoenix.Router; without this pass they
    # appear as dead-end vertices in the static call graph. Action arity
    # is assumed 2 (the Phoenix convention: `def action(conn, params)`).
    graph = add_router_dispatch_edges(graph, ast_data)

    # Pass 10: Function-reference edges — synthesizes edges from any
    # literal function-reference shape that the static call graph would
    # otherwise miss. Universal across Elixir/OTP — four forms covered:
    #
    #   - `{Mod, :fn, [args]}` MFA tuples (`:telemetry_poller` measurements,
    #     `Polling.build`, supervisor child specs as 3-tuples).
    #   - `&Mod.fn/N` function captures passed to higher-order callees
    #     (`Enum.map(&Mod.fn/1)`, telemetry handlers, hooks).
    #   - `apply(Mod, :fn, [args])` and `Kernel.apply(...)` runtime apply
    #     with literal module + function (release tasks, dynamic dispatch).
    #   - **Generic 3-arg call carrying MFA-shape args** —
    #     `Task.start_link(__MODULE__, :init, [])`, `Task.async(Mod, :run,
    #     [arg])`, `Process.spawn_link(Mod, :go, [])`, etc. Catches
    #     library APIs that accept (module, function, args) without going
    #     through `apply/3`. Filter requires arg1 to be `__MODULE__` or
    #     `__aliases__` so common 3-arg calls like `Map.put(map, :k, v)`
    #     don't over-match.
    #
    # Each form must have a static module reference, an atom-literal
    # function name, and a determinable arity (literal arg list for
    # MFA/apply/MFA-arg, integer literal for capture). Any form with a
    # variable arg list or computed module name is skipped — static
    # analysis cannot reach a definite vertex without false positives.
    # Edges are labeled `{:calls, :mfa_ref | :capture_ref | :apply_ref |
    # :mfa_arg_ref | :logger_handler}` so downstream queries can filter by mechanism.
    graph = add_function_reference_edges(graph, ast_data)

    # Pass 11: Use-injected import edges. Universal across Elixir.
    #
    # `defmacro __using__(_) do quote do: import M end end` is the standard
    # idiom for letting consumers import a module's macros without typing
    # `import M` themselves. After `use M`, unqualified calls in the
    # consumer that match M's public functions/macros resolve at compile
    # time to `M.<name>/<arity>` — but the static AST shows only `name(...)`
    # in the consumer's body, so the call graph attributes it to the
    # consumer's module and the imported function looks dead.
    #
    # Detection (two-pass over ast_data):
    #   1. For every project module M with `defmacro __using__/1`, scan
    #      its `quote do ... end` body for top-level `import N` directives
    #      (literal alias or `__MODULE__`). Record `M => [N, ...]` in a
    #      use-injection map.
    #   2. For each module, accumulate the union of injected imports of
    #      every `use M` in its lexical scope (module-level `use` in the
    #      module itself or an enclosing module, declared before it).
    #      Walk each function body for unqualified calls; for each such
    #      call, if any effective import N defines `<name>/<arity>` as a
    #      function vertex, emit edge `caller_mfa --{:calls,
    #      :use_import_ref}--> N.<name>/<arity>`.
    #
    # Conservative: only literal alias references are followed (no
    # alias-table resolution inside the `quote` body, no conditional
    # imports). False negatives over false positives.
    use_injections = build_use_injection_map(ast_data)
    graph = add_use_import_edges(graph, ast_data, use_injections)

    # Pass 12: Supervision topology. Parses `Supervisor.start_link/2`,
    # `Supervisor.init/2` and `DynamicSupervisor.start_link/1,2` into
    # `{:supervises, %{restart, order, strategy, conditional}}` edges.
    #
    # Supervision identity is not module identity: the root supervisor is
    # usually a registered name with no `defmodule` at all, several children
    # are external modules the earlier passes filter out, and two
    # `{DynamicSupervisor, name: X}` declarations share one module. Every
    # endpoint is therefore keyed `name_option || module`.
    #
    # This pass only ever *adds*. It never re-labels an existing vertex:
    # several call sites filter on exact equality
    # (`Graph.vertex_labels(g, v) == [:module]` in `Topology.stats/1`,
    # `Topology.blast_radius/3` and `Insights`), so a second label would
    # silently remove the vertex from those results.
    #
    # Mechanism, verified rather than assumed: `Graph.add_vertex/3` on an
    # EXISTING vertex is a no-op — it cannot corrupt labels, and it also cannot
    # add one. Only `Graph.label_vertex/3` accumulates, and this pass never
    # calls it.
    #
    # The consequence is why the `/supervision` endpoint does NOT read the
    # graph: a supervisor whose key collides with a vertex an earlier pass
    # already minted keeps that pass's labels and is invisible to any
    # label-based query. Graph edges are for graph-shaped consumers; the tree
    # comes from `Supervision.tree_from_declarations/1`.
    #
    # Pass 13: Route-body and plug edges. `Plug.Router` compiles
    # `get "/x" do ... end` into a generated function, so the calls in a route
    # body belong to no function of the source. The router module is their
    # caller, as in Pass 9, with the label `{:calls, :route_body}`.
    # `plug :name` calls name/2, and `plug Mod` or a route with `to: Mod`
    # calls Mod.init/1 and Mod.call/2, from generated code too: the caller is
    # the module, `{:calls, :function_plug}` or `{:calls, :module_plug}`.
    # A plug named in `pipe_through` is the same call. A mount hook
    # (`on_mount Mod`, `live_session :x, on_mount: Mod`) calls
    # Mod.on_mount/4, `{:calls, :on_mount}`, and
    # `live_dashboard "/x", metrics: Mod` calls Mod.metrics/0,
    # `{:calls, :live_dashboard}`. `plug Plug.Parsers, body_reader:
    # {Mod, :read, args}` calls Mod.read(conn, opts, ...args),
    # `{:calls, :body_reader}`.
    #
    # Pass 14: Injected-def edges. A `def` in the quote of a project's
    # `__using__` is compiled into each module that uses it and is no function
    # of the source there: the using module is the caller of what it calls,
    # with the label `{:calls, :injected_def}`.
    #
    # Pass 15: Template-render edges. `render(conn, :show)` in a controller
    # calls show/1 of the view module named after it, `{:calls, :view_render}`.
    #
    # Pass 16: Test-block edges. ExUnit compiles `test "x" do ... end` to a
    # function that the source does not define. It is a vertex with the label
    # `:test`, not `:function`, and `{:calls, :test_block}` edges: what counts
    # functions, dead code and coupling does not see it.
    graph
    |> add_supervision_edges(ast_data)
    |> add_plug_edges(ast_data, all_modules, use_injections)
    |> add_injected_def_edges(ast_data, all_modules, use_injections)
    |> add_render_edges(ast_data)
    |> add_test_block_edges(ast_data, all_modules, use_injections)
  end

  # ============================================================================
  # Pass 1: Vertices
  # ============================================================================

  defp add_module_vertices(graph, data) do
    modules = data[:modules] || []

    Enum.reduce(modules, graph, fn mod, g ->
      Graph.add_vertex(g, mod.name, :module)
    end)
  end

  defp add_function_vertices(graph, data) do
    functions = data[:functions] || []

    # Each function carries its own enclosing module name in
    # `func.module` (populated by the traversal-based extractor).
    # Fall back to the file's first module for AST data that predates
    # the :module field (tests that build function_info maps by hand,
    # cached CubDB entries written before the traversal refactor).
    # Functions with no resolvable owner are skipped — a function
    # without a module can't produce a qualified vertex.
    fallback_module =
      case data[:modules] do
        [%{name: name} | _] -> name
        _ -> nil
      end

    Enum.reduce(functions, graph, fn func, g ->
      module_name = Map.get(func, :module) || fallback_module

      cond do
        module_name in [nil, "Unknown"] ->
          g

        true ->
          # Default args emit a vertex per arity from min_arity..arity.
          min_arity = Map.get(func, :min_arity, func.arity)

          Enum.reduce(min_arity..func.arity, g, fn arity, g_acc ->
            vertex_id = "#{module_name}.#{func.name}/#{arity}"
            Graph.add_vertex(g_acc, vertex_id, :function)
          end)
      end
    end)
  end

  defp add_struct_vertices(graph, data) do
    structs = data[:structs] || []

    Enum.reduce(structs, graph, fn struct_info, g ->
      Graph.add_vertex(g, struct_info.module, :struct)
    end)
  end

  defp add_behaviour_vertices(graph, data) do
    callbacks = data[:callbacks] || []
    modules = data[:modules] || []

    if callbacks != [] do
      case modules do
        [first | _] ->
          Graph.add_vertex(graph, first.name, :behaviour)

        _ ->
          graph
      end
    else
      graph
    end
  end

  # ============================================================================
  # Pass 2: Dependency & Implementation Edges
  # ============================================================================

  defp add_dependency_edges(graph, data, all_modules) do
    modules = data[:modules] || []
    imports = data[:imports] || []

    case modules do
      [source_mod | _] ->
        # ALL import types (import, alias, use, require) indicate a dependency
        Enum.reduce(imports, graph, fn imp, g ->
          # Only add edges to modules that exist in our project
          if MapSet.member?(all_modules, imp.module) and imp.module != source_mod.name do
            Graph.add_edge(g, source_mod.name, imp.module, label: :depends_on)
          else
            g
          end
        end)

      _ ->
        graph
    end
  end

  defp add_implements_edges(graph, data, all_modules) do
    modules = data[:modules] || []
    imports = data[:imports] || []

    case modules do
      [source_mod | _] ->
        # @behaviour / use directives indicate implementation
        behaviour_imports =
          Enum.filter(imports, fn imp ->
            imp.type in [:use, :require, :behaviour] and MapSet.member?(all_modules, imp.module)
          end)

        Enum.reduce(behaviour_imports, graph, fn imp, g ->
          if imp.module != source_mod.name do
            Graph.add_edge(g, source_mod.name, imp.module, label: :implements)
          else
            g
          end
        end)

      _ ->
        graph
    end
  end

  # ============================================================================
  # Pass 3: xref Call Edges
  # ============================================================================

  defp add_xref_edges(graph, nil) do
    Logger.debug("No project root found, skipping xref call edges")
    graph
  end

  defp add_xref_edges(graph, project_root) do
    beam_dir = beam_directory(project_root)

    if beam_dir do
      Logger.info("Found BEAM files at #{beam_dir}, running xref analysis")
      run_xref_analysis(graph, beam_dir)
    else
      Logger.debug("No BEAM directory found for #{project_root}, skipping xref call edges")
      graph
    end
  end

  @doc """
  The compiled `ebin` directory of the project at `project_root`, or `nil`.
  Prefers the running Mix build on a self-scan, then the daemon's
  per-project build (`Giulia.Context.Indexer.giulia_build_path/1`), then
  the project's own `_build/{dev,prod,test}`.
  """
  @spec beam_directory(String.t()) :: String.t() | nil
  def beam_directory(project_root) do
    app_name = infer_app_name(project_root)
    giulia_build = Giulia.Context.Indexer.giulia_build_path(project_root)

    # On self-scan (running BEAM was launched from `project_root`), the
    # outer mix process has already compiled the source — use its
    # build path. The Indexer skips its sub-mix compile in this case
    # to avoid recursive Mix on the same tree (SIGSEGV on ARM64 / OrbStack
    # with concurrent EXLA).
    outer_mix_build =
      if Giulia.Context.Indexer.self_scan?(project_root) do
        try do
          Path.join([Mix.Project.build_path(), "lib", app_name, "ebin"])
        rescue
          _ -> nil
        end
      end

    candidates =
      [outer_mix_build]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++([
        # Giulia-managed compilation output (per-project, isolated)
        Path.join([giulia_build, "lib", app_name, "ebin"]),
        # Standard mix build (dev)
        Path.join([project_root, "_build", "dev", "lib", app_name, "ebin"]),
        # Standard mix build (prod)
        Path.join([project_root, "_build", "prod", "lib", app_name, "ebin"]),
        # Standard mix build (test)
        Path.join([project_root, "_build", "test", "lib", app_name, "ebin"])
      ])

    Enum.find(candidates, &File.dir?/1)
  end

  # Infer the project root from AST file paths (common prefix of all source
  # files). Relative paths with no folder in common (`lib/a.ex`, `test/b.exs`)
  # have no root: nil, and the xref pass is skipped.
  defp infer_project_root(ast_data) do
    paths = Map.keys(ast_data)

    case paths do
      [] ->
        nil

      [single] ->
        single |> Path.dirname() |> strip_lib_suffix()

      _ ->
        paths
        |> Enum.map(&Path.split/1)
        |> Enum.reduce(fn parts, acc ->
          Enum.zip(acc, parts)
          |> Enum.take_while(fn {a, b} -> a == b end)
          |> Enum.map(&elem(&1, 0))
        end)
        |> join_common_prefix()
    end
  end

  defp join_common_prefix([]), do: nil
  defp join_common_prefix(parts), do: parts |> Path.join() |> strip_lib_suffix()

  defp strip_lib_suffix(path) do
    if String.ends_with?(path, "/lib") or String.ends_with?(path, "\\lib") do
      Path.dirname(path)
    else
      path
    end
  end

  # Infer app name from mix.exs or directory name
  defp infer_app_name(project_root) do
    mix_path = Path.join(project_root, "mix.exs")

    case File.read(mix_path) do
      {:ok, content} ->
        case Regex.run(~r/app:\s*:(\w+)/, content) do
          [_, name] -> name
          _ -> Path.basename(project_root)
        end

      _ ->
        Path.basename(project_root)
    end
  end

  defp run_xref_analysis(graph, beam_dir) do
    try do
      # Dynamic calls to :xref to avoid compile warnings
      # (xref is in the Erlang 'tools' app, may not be available at compile time)
      xref_mod = :xref

      {:ok, xref} = apply(xref_mod, :start, [:giulia_xref, [{:xref_mode, :modules}]])

      apply(xref_mod, :add_directory, [xref, String.to_charlist(beam_dir)])

      case apply(xref_mod, :q, [xref, ~c"ME"]) do
        {:ok, calls} ->
          Logger.info("xref found #{length(calls)} module-level call edges")
          graph = add_module_call_edges(graph, calls)
          apply(xref_mod, :stop, [xref])
          graph

        {:error, _xref_mod, reason} ->
          Logger.warning("xref query failed: #{inspect(reason)}")
          apply(xref_mod, :stop, [xref])
          graph
      end
    rescue
      e ->
        Logger.debug("xref analysis failed: #{Exception.message(e)}")
        graph
    catch
      _, reason ->
        Logger.debug("xref analysis error: #{inspect(reason)}")
        graph
    end
  end

  # Add module-level call edges from xref results
  # xref ME query returns [{CallerMod, CalleeMod}]
  defp add_module_call_edges(graph, calls) when is_list(calls) do
    Enum.reduce(calls, graph, fn {caller_mod, callee_mod}, g ->
      caller = String.replace_leading(Atom.to_string(caller_mod), "Elixir.", "")
      callee = String.replace_leading(Atom.to_string(callee_mod), "Elixir.", "")

      if Graph.has_vertex?(g, caller) and Graph.has_vertex?(g, callee) and caller != callee do
        Graph.add_edge(g, caller, callee, label: {:calls, :xref})
      else
        g
      end
    end)
  end

  defp add_module_call_edges(graph, _), do: graph

  # ============================================================================
  # Pass 4: Function-Level Call Edges (AST-based)
  # ============================================================================

  defp add_function_call_edges(graph, ast_data, all_modules) do
    {graph, unparsed} =
      Enum.reduce(ast_data, {graph, 0}, fn {path, data}, {g, unparsed} ->
        case SourceTree.tree(path, data) do
          {:ok, ast} ->
            {func_call_map, file_unparsed} = file_call_map(ast, data, all_modules)

            calls =
              Map.merge(default_arity_calls(data), func_call_map, fn _, a, b ->
                Map.merge(a, b)
              end)

            {add_call_edges(g, calls), unparsed + file_unparsed}

          _ ->
            {g, unparsed}
        end
      end)

    log_unparsed_template_expressions(unparsed, ast_data)
    graph
  end

  defp file_call_map(ast, data, all_modules) do
    reduce_defs_with_scope(ast, first_module_name(data), {%{}, 0}, fn {acc, unparsed}, d ->
      scope = LexicalScope.with_body_directives(d.scope, d.body)
      calls = extract_calls_from_body(d.body, d.module, scope, all_modules)
      {templates, template_unparsed} = template_calls(d.body, d.module, scope, all_modules)
      calls = Map.merge(templates, calls)
      {merge_calls(acc, "#{d.module}.#{d.name}/#{d.arity}", calls), unparsed + template_unparsed}
    end)
  end

  # Calls in a template expression that does not parse have no edge. The
  # count is logged per build, so a project where the template scanner cuts
  # expressions badly is visible.
  defp log_unparsed_template_expressions(0, _ast_data), do: :ok

  defp log_unparsed_template_expressions(count, ast_data) do
    Logger.info(
      "#{count} ~H template expression(s) did not parse in " <>
        "#{infer_project_root(ast_data) || "an unknown project"}; calls in them have no edge"
    )
  end

  # `def f(a, b \\ 1)` also defines f/1, which the compiler implements as a
  # call to f/2. Each shorter arity gets a :local edge to the full one, so
  # paths through f/1 reach the calls of f/2's body. The defaults may sit on
  # a bodyless head, which the def walk skips, so they come from the
  # extracted `min_arity`.
  defp default_arity_calls(data) do
    fallback = first_module_name(data)

    Enum.reduce(data[:functions] || [], %{}, fn func, acc ->
      min_arity = Map.get(func, :min_arity, func.arity)
      module = Map.get(func, :module) || fallback
      full = "#{module}.#{func.name}/#{func.arity}"

      Enum.reduce(min_arity..(func.arity - 1)//1, acc, fn arity, a ->
        merge_calls(a, "#{module}.#{func.name}/#{arity}", %{full => :local})
      end)
    end)
  end

  # Add edges for all discovered caller→callee relationships.
  # Each edge is labeled {:calls, via} where via ∈ :direct | :alias_resolved
  # | :erlang_atom | :local | :import | :capture_ref, recording how the target
  # resolved at extraction time. Used by the stratified sample-identity check in L3.
  defp add_call_edges(graph, func_call_map) do
    Enum.reduce(func_call_map, graph, fn {caller_mfa, call_targets}, g ->
      if Graph.has_vertex?(g, caller_mfa) do
        Enum.reduce(call_targets, g, fn {target_mfa, via}, g2 ->
          if target_mfa != caller_mfa and Graph.has_vertex?(g2, target_mfa) do
            Graph.add_edge(g2, caller_mfa, target_mfa, label: {:calls, via})
          else
            g2
          end
        end)
      else
        g
      end
    end)
  end

  # ----------------------------------------------------------------------------
  # Lexical scope walk (Passes 4, 10, 11, 13, 14)
  # ----------------------------------------------------------------------------

  # Visits every def/defp with the alias/import/use scope in effect for it.
  # Each def is attributed to its enclosing `defmodule` (not the file's first
  # module). As in Elixir, a directive at module level — outside function
  # bodies and `quote` blocks — applies to the rest of that module and to
  # modules nested after it, and a nested module is an alias from there on.
  # `fun.(acc, %{module, name, arity, body, scope})`
  # folds over the defs; `scope` is `%{module, aliases, imports, uses}`.
  defp reduce_defs_with_scope(ast, fallback_module, acc, fun),
    do: reduce_with_scope(ast, fallback_module, acc, &def_visits/3, fun)

  # The same walk over the nodes `visits` picks: `visits.(node, scope,
  # module_level?)` returns the `{name, arity, body}` visits of a node;
  # `module_level?` is false in function bodies and `quote` blocks.
  defp reduce_with_scope(ast, fallback_module, acc, visits, fun) do
    root = LexicalScope.new()

    {_ast, {acc, _frames, _fn_depth, _quote_depth}} =
      Macro.traverse(
        ast,
        {acc, [root], 0, 0},
        fn node, state -> scope_pre(node, state, fallback_module, visits, fun) end,
        &scope_post/2
      )

    acc
  end

  defp scope_pre({:quote, _, _} = node, {acc, frames, fn_depth, quote_depth}, _, _, _),
    do: {node, {acc, frames, fn_depth, quote_depth + 1}}

  defp scope_pre(node, {acc, frames, fn_depth, quote_depth}, fallback, visits, fun) do
    [frame | rest] = frames

    case def_module_local_name(node) do
      {:ok, local_name} ->
        name = if frame.module, do: "#{frame.module}.#{local_name}", else: local_name
        outer = LexicalScope.alias_nested_module(node, frame)
        {node, {acc, [%{outer | module: name}, outer | rest], fn_depth, quote_depth}}

      :skip ->
        acc =
          node
          |> visits.(frame, fn_depth == 0 and quote_depth == 0)
          |> Enum.reduce(acc, fn {func_name, arity, body}, a ->
            fun.(a, %{
              module: frame.module || fallback,
              name: func_name,
              arity: arity,
              body: body,
              scope: frame
            })
          end)

        cond do
          function_body_node?(node) ->
            {node, {acc, frames, fn_depth + 1, quote_depth}}

          fn_depth == 0 and quote_depth == 0 and LexicalScope.directive?(node) ->
            {node, {acc, [LexicalScope.apply_directive(node, frame) | rest], fn_depth, quote_depth}}

          true ->
            {node, {acc, frames, fn_depth, quote_depth}}
        end
    end
  end

  defp scope_post({:quote, _, _} = node, {acc, frames, fn_depth, quote_depth}),
    do: {node, {acc, frames, fn_depth, max(quote_depth - 1, 0)}}

  defp scope_post(node, {acc, frames, fn_depth, quote_depth} = state) do
    cond do
      match?({:ok, _}, def_module_local_name(node)) ->
        case frames do
          [_, _ | _] -> {node, {acc, tl(frames), fn_depth, quote_depth}}
          _ -> {node, state}
        end

      function_body_node?(node) ->
        {node, {acc, frames, max(fn_depth - 1, 0), quote_depth}}

      true ->
        {node, state}
    end
  end

  defp def_visits(node, _scope, _module_level?), do: def_visits(node)

  defp function_body_node?({def_type, _, [_head, _body]})
       when def_type in [:def, :defp, :defmacro, :defmacrop],
       do: true

  defp function_body_node?(_), do: false

  defp first_module_name(data) do
    case data[:modules] do
      [%{name: name} | _] -> name
      _ -> "Unknown"
    end
  end

  # Narrow helpers for the module-stack traversal. Kept separate from
  # `Giulia.AST.Extraction.module_node_info/1` because we only need the
  # local name here — not body, line, or impl_for.
  defp def_module_local_name({:defmodule, _, [{:__aliases__, _, parts} | _]})
       when is_list(parts) do
    {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}
  end

  defp def_module_local_name({:defmodule, _, [atom | _]}) when is_atom(atom) do
    {:ok, Atom.to_string(atom)}
  end

  defp def_module_local_name({:defprotocol, _, [{:__aliases__, _, parts} | _]})
       when is_list(parts) do
    {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}
  end

  defp def_module_local_name(
         {:defimpl, _, [{:__aliases__, _, proto_parts}, [{for_key, type_ast}] | _]}
       )
       when is_list(proto_parts) do
    if for_key == :for or match?({:__block__, _, [:for]}, for_key) do
      proto = proto_parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")

      case builder_type_ast_parts(type_ast) do
        {:ok, type_name} -> {:ok, "#{proto}.#{type_name}"}
        :skip -> :skip
      end
    else
      :skip
    end
  end

  defp def_module_local_name(_), do: :skip

  defp builder_type_ast_parts({:__aliases__, _, parts}) when is_list(parts),
    do: {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}

  defp builder_type_ast_parts({:__block__, _, [{:__aliases__, _, parts}]}) when is_list(parts),
    do: {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}

  defp builder_type_ast_parts(atom) when is_atom(atom), do: {:ok, Atom.to_string(atom)}

  defp builder_type_ast_parts({:__block__, _, [atom]}) when is_atom(atom),
    do: {:ok, Atom.to_string(atom)}

  defp builder_type_ast_parts(_), do: :skip

  defp join_module_name([], local), do: local
  defp join_module_name([top | _], local), do: "#{top}.#{local}"

  # The code a definition node runs, as `{name, arity, ast}` visits: its body
  # for the full arity, then each default-argument value for the arities that
  # evaluate it. For f(a \\ x(), b, c \\ y()) the compiler's f/1 evaluates
  # x() and y() and f/2 only y(): the i-th default is evaluated by the arities
  # from the shortest up to shortest + i, never by the full arity. Defaults may
  # sit on a bodyless head, which has no body visit.
  defp def_visits(node) do
    body =
      case def_node_signature(node) do
        {:ok, name, arity, body} -> [{name, arity, body}]
        :skip -> []
      end

    body ++ default_visits(node)
  end

  defp default_visits({kind, _, [head | _]}) when kind in [:def, :defp, :defdelegate] do
    case unguarded_head(head) do
      {name, _, args} when is_atom(name) and is_list(args) ->
        defaults = for {:\\, _, [_pattern, default]} <- args, do: default
        shortest = length(args) - length(defaults)

        for {default, i} <- Enum.with_index(defaults),
            arity <- shortest..(shortest + i),
            do: {name, arity, default}

      _ ->
        []
    end
  end

  defp default_visits(_node), do: []

  defp unguarded_head({:when, _, [head | _]}), do: head
  defp unguarded_head(head), do: head

  # Returns {:ok, func_name, arity, body} for def/defp nodes, :skip otherwise.
  # Handles `def foo(args), do: body` and `def foo(args) when guard, do: body`.
  # The guarded shape comes first: its head `{:when, _, [call, guard]}` also
  # matches the plain clause, which would name the def `when/2`.
  defp def_node_signature(
         {def_type, _meta, [{:when, _, [{func_name, _fn_meta, args} | _guards]}, body]}
       )
       when def_type in [:def, :defp] and is_atom(func_name) do
    arity = if is_list(args), do: length(args), else: 0
    {:ok, func_name, arity, body}
  end

  defp def_node_signature({def_type, _meta, [{func_name, _fn_meta, args}, body]})
       when def_type in [:def, :defp] and is_atom(func_name) do
    arity = if is_list(args), do: length(args), else: 0
    {:ok, func_name, arity, body}
  end

  # `defdelegate f(args), to: M, as: :g` is f/n with a body that calls M.g/n.
  # The call gets the bare arguments: default values belong to the head.
  defp def_node_signature({:defdelegate, _, _} = node) do
    case Delegate.call(node) do
      {:ok, name, {target, meta, args}} ->
        args = Enum.map(args, &strip_default/1)
        {:ok, name, length(args), {target, meta, args}}

      :skip ->
        :skip
    end
  end

  defp def_node_signature(_), do: :skip

  defp strip_default({:\\, _, [arg, _default]}), do: arg
  defp strip_default(arg), do: arg

  # Mirror of `Metrics.safe_part_to_string/1`. Kept private here so
  # Builder can stand alone — the alternative is a `use` / shared
  # module, which feels heavier than duplicating three clauses.
  defp safe_part_to_string(part) when is_atom(part), do: Atom.to_string(part)
  defp safe_part_to_string({:__MODULE__, _, _}), do: "__MODULE__"
  defp safe_part_to_string({atom, _, _}) when is_atom(atom), do: Atom.to_string(atom)
  defp safe_part_to_string(other), do: inspect(other)

  # First-writer-wins merge of per-caller call-target maps.
  defp merge_calls(acc, caller_mfa, new_calls) do
    Map.update(acc, caller_mfa, new_calls, fn existing ->
      Map.merge(existing, new_calls, fn _k, v, _v -> v end)
    end)
  end

  # Walk a function body AST and collect all call targets.
  # Returns %{target_mfa => via} where via ∈ :direct | :alias_resolved
  # | :erlang_atom | :local | :import | :capture_ref. First-writer-wins if the same target
  # appears through multiple paths. An unqualified call is a candidate both
  # locally and in every project module the scope imports (honouring
  # only:/except:); only candidates that exist as vertices become edges.
  defp extract_calls_from_body(body, caller_module, scope, all_modules) do
    {_body, calls} =
      Macro.prewalk(body, %{}, fn
        # `value |> f(a)` calls f/2: count the piped value as the first
        # argument of the call on the right before walking it.
        {:|>, meta, [left, right]}, acc ->
          {{:|>, meta, [left, Pipe.piped_call(right)]}, acc}

        # Remote call on the enclosing module: __MODULE__.func(args).
        {{:., _, [{:__MODULE__, _, ctx}, func_name]}, _meta, args} = node, acc
        when is_atom(ctx) and is_atom(func_name) and is_list(args) ->
          {node, Map.put_new(acc, "#{caller_module}.#{func_name}/#{length(args)}", :direct)}

        # Remote call: Module.func(args) — resolve aliases, including
        # multi-segment forms. `alias MyApp.Ingestion` lets a caller
        # write `Ingestion.Request.build(conn)`; parts come through as
        # [:Ingestion, :Request] and the single-segment alias_map lookup
        # on the joined "Ingestion.Request" misses. Instead, resolve
        # the FIRST segment through the alias map and prepend to the rest.
        {{:., _, [{:__aliases__, _meta, parts}, func_name]}, _call_meta, args} = node, acc
        when is_atom(func_name) and is_list(args) ->
          target = "#{func_name}/#{length(args)}"
          {node, put_remote(acc, parts, target, caller_module, scope, all_modules)}

        {kind, _, [raised | _]} = node, acc when kind in [:raise, :reraise] ->
          {node, put_raised(acc, raised, caller_module, scope, all_modules)}

        # Remote call with atom module: :erlang.func(args)
        {{:., _, [mod_atom, func_name]}, _meta, args} = node, acc
        when is_atom(mod_atom) and is_atom(func_name) and is_list(args) ->
          mod = String.replace_leading(Atom.to_string(mod_atom), "Elixir.", "")

          if MapSet.member?(all_modules, mod) do
            target_mfa = "#{mod}.#{func_name}/#{length(args)}"
            {node, Map.put_new(acc, target_mfa, :erlang_atom)}
          else
            {node, acc}
          end

        # Local or imported capture: &func/N names func/N without calling it.
        {:&, _, [{:/, _, [{local_name, _, ctx}, arity_term]}]} = node, acc
        when is_atom(local_name) and is_atom(ctx) ->
          case resolve_arity_int(arity_term) do
            {:ok, arity} ->
              via = :capture_ref
              acc =
                put_unqualified(acc, local_name, arity, caller_module, scope, all_modules, via)

              {node, acc}

            :skip ->
              {node, acc}
          end

        # Local call: func(args) — same module
        {local_name, _meta, args} = node, acc
        when is_atom(local_name) and is_list(args) and
               local_name not in [
                 :def,
                 :defp,
                 :defmodule,
                 :defmacro,
                 :defmacrop,
                 :if,
                 :unless,
                 :case,
                 :cond,
                 :with,
                 :for,
                 :fn,
                 :quote,
                 :unquote,
                 :import,
                 :alias,
                 :use,
                 :require,
                 :raise,
                 :reraise,
                 :throw,
                 :try,
                 :receive,
                 :send,
                 :spawn,
                 :spawn_link,
                 :super,
                 :__block__,
                 :__aliases__,
                 :@,
                 :&,
                 :|>,
                 :=,
                 :==,
                 :!=,
                 :<,
                 :>,
                 :<=,
                 :>=,
                 :and,
                 :or,
                 :not,
                 :in,
                 :when,
                 :{},
                 :%{},
                 :<<>>,
                 :sigil_r,
                 :sigil_s,
                 :sigil_c,
                 :sigil_w
               ] ->
          arity = length(args)
          {node, put_unqualified(acc, local_name, arity, caller_module, scope, all_modules, nil)}

        node, acc ->
          {node, acc}
      end)

    calls
  end

  # Inline ~H templates hold their calls in a string. A component
  # (`<.name>`, `<Mod.name>`) is called with the assigns, so it is name/1,
  # resolved like a call; each `{expr}` is parsed and walked as code.
  # Returns the calls and how many expressions did not parse.
  defp template_calls(body, caller_module, scope, all_modules) do
    {_body, sources} =
      Macro.prewalk(body, [], fn node, acc ->
        case TemplateReferences.inline_source(node) do
          {:ok, source} -> {node, [source | acc]}
          :none -> {node, acc}
        end
      end)

    Enum.reduce(sources, {%{}, 0}, fn source, {acc, unparsed} ->
      %{components: components, expressions: expressions} =
        TemplateReferences.template_parts(source)

      acc =
        Enum.reduce(components, acc, &component_call(&2, &1, caller_module, scope, all_modules))

      Enum.reduce(
        expressions,
        {acc, unparsed},
        &expression_calls(&2, &1, caller_module, scope, all_modules)
      )
    end)
  end

  # An expression the template scanner cut badly does not parse: it is
  # counted, and names nothing.
  defp expression_calls({acc, unparsed}, expression, caller_module, scope, all_modules) do
    case Code.string_to_quoted(expression) do
      {:ok, ast} ->
        calls = extract_calls_from_body(ast, caller_module, scope, all_modules)
        {Map.merge(calls, acc), unparsed}

      {:error, _} ->
        {acc, unparsed + 1}
    end
  end

  defp component_call(acc, {nil, name}, caller_module, scope, all_modules),
    do: put_unqualified(acc, name, 1, caller_module, scope, all_modules, nil)

  defp component_call(acc, {written, name}, _caller_module, scope, all_modules) do
    module = LexicalScope.resolve_alias_prefix(written, scope.aliases)
    via = if module == written, do: :direct, else: :alias_resolved

    if MapSet.member?(all_modules, module),
      do: Map.put_new(acc, "#{module}.#{name}/1", via),
      else: acc
  end

  # `raise Mod`, `raise Mod, args` and `reraise Mod, ...` call
  # Mod.exception/1. A message, a variable or a struct calls nothing.
  defp put_raised(acc, {:__aliases__, _, parts}, caller_module, scope, all_modules),
    do: put_remote(acc, parts, "exception/1", caller_module, scope, all_modules)

  defp put_raised(acc, {:__MODULE__, _, ctx}, caller_module, _scope, _all_modules)
       when is_atom(ctx),
       do: Map.put_new(acc, "#{caller_module}.exception/1", :direct)

  defp put_raised(acc, _raised, _caller_module, _scope, _all_modules), do: acc

  # A call to `target` ("name/arity") of the module written as `parts`.
  defp put_remote(acc, parts, target, caller_module, scope, all_modules) do
    raw_mod = resolve_module_parts(parts, caller_module)
    mod = LexicalScope.resolve_alias_prefix(raw_mod, scope.aliases)
    via = if mod == raw_mod, do: :direct, else: :alias_resolved

    if MapSet.member?(all_modules, mod),
      do: Map.put_new(acc, "#{mod}.#{target}", via),
      else: acc
  end

  # An unqualified name/arity is a candidate in the caller's module and in
  # every project module the scope imports. `via` labels both candidates;
  # nil labels them :local and :import, as for a plain call.
  defp put_unqualified(acc, name, arity, caller_module, scope, all_modules, via) do
    acc = Map.put_new(acc, "#{caller_module}.#{name}/#{arity}", via || :local)

    Enum.reduce(scope.imports, acc, fn spec, a ->
      if spec.module != caller_module and MapSet.member?(all_modules, spec.module) and
           LexicalScope.import_admits?(spec, name, arity) do
        Map.put_new(a, "#{spec.module}.#{name}/#{arity}", via || :import)
      else
        a
      end
    end)
  end

  # ============================================================================
  # Pass 5: Promote Function Edges + Defdelegate Detection
  # ============================================================================

  # Collapse MFA→MFA :calls edges into Module→Module :calls edges.
  # If "A.foo/1" → "B.bar/2" exists, ensure A → B exists at module level.
  defp promote_function_edges_to_module(graph, all_modules) do
    module_set = all_modules

    graph
    |> Graph.edges()
    |> Enum.filter(fn edge -> match?({:calls, _}, edge.label) end)
    |> Enum.reduce(graph, fn edge, g ->
      caller_mod = extract_module_from_mfa(edge.v1)
      callee_mod = extract_module_from_mfa(edge.v2)

      if caller_mod && callee_mod &&
           caller_mod != callee_mod &&
           MapSet.member?(module_set, caller_mod) &&
           MapSet.member?(module_set, callee_mod) &&
           Graph.has_vertex?(g, caller_mod) &&
           Graph.has_vertex?(g, callee_mod) &&
           not has_module_edge?(g, caller_mod, callee_mod) do
        Graph.add_edge(g, caller_mod, callee_mod, label: {:calls, :promoted})
      else
        g
      end
    end)
  end

  # Extract module name from MFA string like "Giulia.Role.role/0" → "Giulia.Role".
  # The function-name class includes `?` and `!` so predicate/bang functions
  # (e.g. `valid?/1`, `update!/2`) promote to module-level edges.
  defp extract_module_from_mfa(mfa) when is_binary(mfa) do
    case Regex.run(~r/^(.+)\.[\w!?]+\/\d+$/, mfa) do
      [_, mod] -> mod
      _ -> nil
    end
  end

  defp extract_module_from_mfa(_), do: nil

  # Check if a module-level edge already exists (any label)
  defp has_module_edge?(graph, source, target) do
    graph
    |> Graph.edges(source, target)
    |> Enum.any?()
  end

  # Detect defdelegate targets and add module-level :depends_on edges.
  # defdelegate dispatches to a target module — this is a hard dependency.
  defp add_defdelegate_edges(graph, ast_data, all_modules) do
    Enum.reduce(ast_data, graph, fn {path, data}, g ->
      modules = data[:modules] || []

      case modules do
        [source_mod | _] ->
          case SourceTree.tree(path, data) do
            {:ok, ast} ->
              targets = extract_defdelegate_targets(ast, all_modules)

              Enum.reduce(targets, g, fn target_mod, g2 ->
                if target_mod != source_mod.name and
                     not has_module_edge?(g2, source_mod.name, target_mod) do
                  Graph.add_edge(g2, source_mod.name, target_mod, label: :depends_on)
                else
                  g2
                end
              end)

            _ ->
              g
          end

        _ ->
          g
      end
    end)
  end

  # Walk every file's AST and add `:references` edges for any __aliases__
  # atom pointing at another project module that isn't already linked via
  # :depends_on / :implements / :calls. Catches framework wiring that
  # passes modules as atoms to macros (router verbs, plug, supervisor
  # children), struct literals `%Foo{}`, and typespec references.
  defp add_reference_edges(graph, ast_data, all_modules) do
    Enum.reduce(ast_data, graph, fn {path, data}, g ->
      modules = data[:modules] || []

      case modules do
        [source_mod | _] ->
          source_name = source_mod.name

          case SourceTree.tree(path, data) do
            {:ok, ast} ->
              refs = extract_module_references(ast, source_name, all_modules)

              Enum.reduce(refs, g, fn target, g2 ->
                if target != source_name and
                     Graph.has_vertex?(g2, target) and
                     not has_module_edge?(g2, source_name, target) do
                  Graph.add_edge(g2, source_name, target, label: :references)
                else
                  g2
                end
              end)

            _ ->
              g
          end

        _ ->
          g
      end
    end)
  end

  # Collect the set of project-module names reachable as __aliases__ atoms
  # anywhere in the AST.
  defp extract_module_references(ast, caller_module, all_modules) do
    prefixes = caller_namespace_prefixes(caller_module)

    {_ast, refs} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:__aliases__, _meta, parts} = node, set when is_list(parts) ->
          case resolve_with_fallback(parts, caller_module, prefixes, all_modules) do
            {:ok, mod} -> {node, MapSet.put(set, mod)}
            :not_found -> {node, set}
          end

        node, set ->
          {node, set}
      end)

    refs
  end

  # Resolve __aliases__ parts to a project module. If the direct name isn't
  # in all_modules, try prepending the caller's parent namespaces (deepest
  # first). Handles Phoenix `scope "/", App do ...Controller end`, Ecto
  # `has_many :posts, Post`, and any other same-app short-form references.
  # Exposed @doc false for the resolver-contract property suite
  # (test/giulia/knowledge/resolver_contracts_test.exs) — same test-harness
  # precedent as Topology.fuzzy_score/2. Not part of the public API.
  @doc false
  @spec resolve_with_fallback(list(), String.t(), [String.t()], MapSet.t(String.t())) ::
          {:ok, String.t()} | :not_found
  def resolve_with_fallback(parts, caller_module, prefixes, all_modules) do
    direct = resolve_module_parts(parts, caller_module)

    cond do
      MapSet.member?(all_modules, direct) ->
        {:ok, direct}

      loadable_runtime_module?(direct) ->
        # The bare alias names a module loadable in the analyzer's own
        # runtime (Elixir/OTP stdlib or a Giulia dep) — e.g. `Application`,
        # `Version`, `Registry`. The stdlib reading wins: the prefix
        # fallback below would misresolve it to a project module.
        # Concretely, `Application.get_env/2` inside any `MyApp.*` module
        # used to fabricate a `MyApp.X -> MyApp.Application` :references
        # edge, closing a fake supervision cycle in every analyzed project.
        :not_found

      true ->
        Enum.find_value(prefixes, :not_found, fn prefix ->
          candidate = "#{prefix}.#{direct}"
          if MapSet.member?(all_modules, candidate), do: {:ok, candidate}, else: nil
        end)
    end
  end

  # True when `name` ("Application", "Ecto.Query") is a loadable module in
  # the current runtime. `String.to_existing_atom` — never `to_atom`, since
  # unbounded analyzed-project names must not mint atoms: if the atom does
  # not exist, no loaded code has ever referenced such a module, which is
  # already the answer. Same pattern as `Daemon.Helpers.safe_to_node_atom/1`.
  # @doc false: exposed for the resolver-contract property suite (the
  # no-atom-minting contract can only bind here — the pipeline path
  # re-parses with Sourceror, whose tokenizer legitimately mints atoms).
  @doc false
  @spec loadable_runtime_module?(String.t()) :: boolean()
  def loadable_runtime_module?(name) do
    module =
      try do
        String.to_existing_atom("Elixir." <> name)
      rescue
        ArgumentError -> nil
      end

    module != nil and Code.ensure_loaded?(module)
  end

  # Parent-namespace prefixes of a module, deepest first.
  # "MyAppWeb.Router" → ["MyAppWeb"]
  # "MyApp.Web.Api.Router" → ["MyApp.Web.Api", "MyApp.Web", "MyApp"]
  # "MyApp" → []
  # @doc false: exposed for the resolver-contract property suite — the
  # contracts must feed resolve_with_fallback/4 the SAME prefixes
  # production computes, not a test-local reimplementation that could drift.
  @doc false
  @spec caller_namespace_prefixes(String.t()) :: [String.t()]
  def caller_namespace_prefixes(caller_module) do
    parts = String.split(caller_module, ".")

    case length(parts) do
      n when n <= 1 -> []
      n -> for i <- (n - 1)..1//-1, do: parts |> Enum.take(i) |> Enum.join(".")
    end
  end

  # Walk AST to find defdelegate ... to: Module targets
  defp extract_defdelegate_targets(ast, all_modules) do
    {_ast, targets} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:defdelegate, _meta, [_call, opts]} = node, set when is_list(opts) ->
          case defdelegate_target(opts) do
            {:ok, mod} ->
              if MapSet.member?(all_modules, mod) do
                {node, MapSet.put(set, mod)}
              else
                {node, set}
              end

            :error ->
              {node, set}
          end

        node, set ->
          {node, set}
      end)

    targets
  end

  # The `to:` option of a defdelegate, tolerant of both keyword shapes:
  # plain `[to: Mod]` (Code.string_to_quoted) and Sourceror's key-wrapped
  # `[{{:__block__, _, [:to]}, Mod}]`, single- or multi-pair (`as:` etc.).
  # Normalize the KEY first, then match — fixing only the wrapped shape
  # would break the plain path, the mirror image of the original bug
  # (the old clause matched only plain single-pair `[to: ...]` and never
  # fired on Sourceror output, silently degrading defdelegate deps to
  # Pass-6 :references on uncompiled projects).
  defp defdelegate_target(opts) do
    Enum.find_value(opts, :error, fn
      {key, {:__aliases__, _, parts}} ->
        if unwrap_keyword_key(key) == :to do
          {:ok, Enum.map_join(parts, ".", &safe_part_to_string/1)}
        end

      _other ->
        nil
    end)
  end

  defp unwrap_keyword_key({:__block__, _meta, [key]}) when is_atom(key), do: key
  defp unwrap_keyword_key(key) when is_atom(key), do: key
  defp unwrap_keyword_key(_other), do: nil

  # Resolve __MODULE__ AST tuples in alias parts to the enclosing module name.
  # Sourceror represents `__MODULE__.Foo` as [{:__MODULE__, meta, nil}, :Foo].
  defp resolve_module_parts(parts, caller_module) do
    parts
    |> Enum.map(fn
      {:__MODULE__, _meta, _} -> caller_module
      {:__ENV__, _meta, _} -> "__ENV__"
      {:__DIR__, _meta, _} -> "__DIR__"
      {:__CALLER__, _meta, _} -> "__CALLER__"
      atom when is_atom(atom) -> Atom.to_string(atom)
      {atom, _, _} when is_atom(atom) -> Atom.to_string(atom)
      other -> inspect(other)
    end)
    |> then(fn resolved ->
      # If __MODULE__ was first, it already contains dots (e.g. "Giulia.Core.Foo"),
      # so we join carefully to avoid "Giulia.Core.Foo.Bar" becoming malformed.
      case resolved do
        [mod_string | rest] when is_binary(mod_string) and rest != [] ->
          mod_string <> "." <> Enum.join(rest, ".")

        [mod_string] when is_binary(mod_string) ->
          mod_string

        _ ->
          Enum.join(resolved, ".")
      end
    end)
  end

  # ============================================================================
  # Pass 7: Protocol-dispatch edges
  # ============================================================================

  # For each module declaring `impl_for: ProtoName`, add an edge from
  # `ProtoName` to every function vertex belonging to the impl module,
  # labeled `{:calls, :protocol_impl}`. This makes protocol-dispatched
  # functions reachable in graph traversal — dead_code, change_risk,
  # unprotected_hubs and friends all benefit without per-detector filter
  # logic (Option B in `feedback_dispatch_edge_synthesis.md`).
  #
  # Only emits edges when the protocol vertex already exists in the
  # graph. A project implementing `Jason.Encoder` without Jason in its
  # dependency scope would otherwise spawn orphan vertices.
  defp add_protocol_dispatch_edges(graph, ast_data) do
    impls =
      ast_data
      |> Enum.flat_map(fn {_path, data} ->
        Enum.filter(data[:modules] || [], fn m ->
          is_binary(Map.get(m, :impl_for)) and is_binary(Map.get(m, :name))
        end)
      end)

    Enum.reduce(impls, graph, fn impl_mod, g ->
      proto = impl_mod.impl_for
      impl_name = impl_mod.name

      g = ensure_protocol_vertex(g, proto)

      impl_name
      |> function_vertices_of(g)
      |> Enum.reduce(g, fn fn_vertex, g2 ->
        if Graph.has_vertex?(g2, proto) and
             not has_dispatch_edge?(g2, proto, fn_vertex) do
          Graph.add_edge(g2, proto, fn_vertex, label: {:calls, :protocol_impl})
        else
          g2
        end
      end)
    end)
  end

  # A defimpl without a corresponding defprotocol in scope still deserves
  # the dispatch edge — synthesize a module vertex so the edge has a
  # valid endpoint. This is a synthetic vertex, not an extraction claim.
  defp ensure_protocol_vertex(graph, proto_name) do
    if Graph.has_vertex?(graph, proto_name) do
      graph
    else
      Graph.add_vertex(graph, proto_name, :module)
    end
  end

  defp function_vertices_of(module_name, graph) do
    prefix = module_name <> "."

    graph
    |> Graph.vertices()
    |> Enum.filter(fn v ->
      is_binary(v) and String.starts_with?(v, prefix) and
        :function in Graph.vertex_labels(graph, v)
    end)
  end

  defp has_dispatch_edge?(graph, from, to) do
    graph
    |> Graph.out_edges(from)
    |> Enum.any?(fn edge ->
      edge.v2 == to and match?({:calls, :protocol_impl}, edge.label)
    end)
  end

  # ============================================================================
  # Pass 8: Behaviour-dispatch edges
  # ============================================================================

  # Iterate each module's `imports` for `use X` / `@behaviour X` where X
  # is a known framework behaviour. For each declared callback whose
  # `{name, arity}` matches a function the module defines, emit an
  # edge from the behaviour module to the implementer function. Same
  # architectural role as Pass 7 (`add_protocol_dispatch_edges`) — makes
  # runtime-dispatched callbacks reachable in graph traversal so
  # downstream analyses don't need their own behaviour-awareness logic.
  defp add_behaviour_dispatch_edges(graph, ast_data) do
    Enum.reduce(ast_data, graph, fn {_path, data}, g ->
      modules = data[:modules] || []
      imports = data[:imports] || []
      functions = data[:functions] || []

      declared = Giulia.Knowledge.Behaviours.declared_known_behaviours(imports)

      if declared == [] do
        g
      else
        # "First module wins" is acceptable here: mixed-module-in-one-file
        # is rare for behaviour implementations (GenServers, Phoenix
        # LiveViews, Ecto types all conventionally live one-per-file).
        # If observed later, lift this to a module-stack traversal.
        primary_module =
          case modules do
            [%{name: name} | _] -> name
            _ -> nil
          end

        if primary_module do
          Enum.reduce(declared, g, fn behaviour_name, g2 ->
            g2 = ensure_behaviour_vertex(g2, behaviour_name)
            add_edges_for_declared_behaviour(g2, behaviour_name, primary_module, functions)
          end)
        else
          g
        end
      end
    end)
  end

  defp ensure_behaviour_vertex(graph, behaviour_name) do
    if Graph.has_vertex?(graph, behaviour_name) do
      graph
    else
      Graph.add_vertex(graph, behaviour_name, :module)
    end
  end

  defp add_edges_for_declared_behaviour(graph, behaviour_name, module_name, functions) do
    defined = MapSet.new(functions, fn f -> {to_string(f.name), f.arity} end)

    behaviour_name
    |> Giulia.Knowledge.Behaviours.callbacks_for()
    |> Enum.reduce(graph, fn {cb_name, cb_arity}, g ->
      key = {to_string(cb_name), cb_arity}

      if MapSet.member?(defined, key) do
        impl_vertex = "#{module_name}.#{cb_name}/#{cb_arity}"

        if Graph.has_vertex?(g, impl_vertex) and
             not has_behaviour_dispatch_edge?(g, behaviour_name, impl_vertex) do
          Graph.add_edge(g, behaviour_name, impl_vertex, label: {:calls, :behaviour_impl})
        else
          g
        end
      else
        g
      end
    end)
  end

  defp has_behaviour_dispatch_edge?(graph, from, to) do
    graph
    |> Graph.out_edges(from)
    |> Enum.any?(fn edge ->
      edge.v2 == to and match?({:calls, :behaviour_impl}, edge.label)
    end)
  end

  # ============================================================================
  # Pass 9: Phoenix router dispatch edges
  # ============================================================================

  # Standard actions `resources/2,3` generates if no `:only`/`:except` opt.
  # Arity 2 (Phoenix controller convention: `def action(conn, params)`).
  @resources_default_actions [:index, :show, :new, :create, :edit, :update, :delete]

  # Walk every file. If it contains router DSL calls, treat the file's
  # first module as the router and synthesize edges from it to each
  # declared controller action. Files with no route calls are a no-op.
  # Detection-by-content (vs detection-via-`use Phoenix.Router`) avoids
  # the common case where a project declares its router via a
  # `use MyAppWeb, :router` shortcut that expands to `use Phoenix.Router`
  # through a project-internal `__using__/1` macro — those expansions
  # aren't visible to the static extractor.
  defp add_router_dispatch_edges(graph, ast_data) do
    Enum.reduce(ast_data, graph, fn {path, data}, g ->
      router_module =
        case data[:modules] do
          [%{name: name} | _] -> name
          _ -> nil
        end

      if router_module do
        alias_map =
          (data[:imports] || [])
          |> Enum.filter(fn imp -> imp.type == :alias end)
          |> Map.new(fn imp ->
            short = imp.module |> String.split(".") |> List.last()
            {short, imp.module}
          end)

        case SourceTree.tree(path, data) do
          {:ok, ast} ->
            routes = extract_router_routes(ast, alias_map)

            if routes == [] do
              g
            else
              add_route_edges(g, router_module, routes)
            end

          _ ->
            g
        end
      else
        g
      end
    end)
  end

  # Returns a list of `{controller_module, action_atom, arity}` tuples.
  # Walks with `Macro.traverse/4` to maintain a scope stack so short
  # controller names inside `scope "/path", Namespace do ... end` blocks
  # resolve through the enclosing namespace (Phoenix's router DSL prepends
  # the scope namespace to short-form controller references).
  defp extract_router_routes(ast, alias_map) do
    {_ast, {routes, _stack}} =
      Macro.traverse(
        ast,
        {[], []},
        fn node, {acc, stack} = state ->
          case scope_namespace(node) do
            {:ok, ns} ->
              {node, {acc, [ns | stack]}}

            :skip ->
              case route_call(node, alias_map, List.first(stack)) do
                {:ok, new_routes} -> {node, {new_routes ++ acc, stack}}
                :skip -> {node, state}
              end
          end
        end,
        fn node, {acc, stack} ->
          case scope_namespace(node) do
            {:ok, _} ->
              case stack do
                [_ | rest] -> {node, {acc, rest}}
                [] -> {node, {acc, []}}
              end

            :skip ->
              {node, {acc, stack}}
          end
        end
      )

    routes
  end

  # Recognize Phoenix router `scope/2,3,4` calls and extract the namespace
  # they introduce for short-form controller references inside. Returns
  # `{:ok, namespace_binary}` when a namespace applies, or `:skip`
  # (including for scopes that add no namespace, like `scope "/flags" do`).
  defp scope_namespace({:scope, _meta, args}) when is_list(args) do
    case namespace_from_scope_args(args) do
      nil -> {:ok, nil}
      ns -> {:ok, ns}
    end
  end

  defp scope_namespace(_), do: :skip

  # `scope path, Namespace, do: body` or
  # `scope path, Namespace, opts, do: body` → Namespace wins.
  # `scope path, opts, do: body` or `scope opts, do: body` → check opts[:alias].
  defp namespace_from_scope_args(args) do
    aliased_args =
      Enum.find(args, fn
        {:__aliases__, _, _} -> true
        _ -> false
      end)

    cond do
      aliased_args != nil ->
        {:__aliases__, _, parts} = aliased_args
        join_parts(parts)

      true ->
        # Look for an :alias opt in any keyword-list arg.
        args
        |> Enum.find_value(fn
          opts when is_list(opts) ->
            case Keyword.get(opts, :alias) do
              {:__aliases__, _, parts} -> join_parts(parts)
              atom when is_atom(atom) and not is_nil(atom) -> Atom.to_string(atom)
              _ -> nil
            end

          _ ->
            nil
        end)
    end
  end

  # Standard HTTP-verb route: `get "/path", ControllerAlias, :action [, opts]`
  defp route_call(
         {verb, _meta, [_path, {:__aliases__, _, parts}, action | _rest]},
         alias_map,
         current_scope_ns
       )
       when is_atom(verb) and is_atom(action) do
    if Giulia.Config.DispatchInvariants.router_verb?(verb) do
      controller = resolve_controller(parts, alias_map, current_scope_ns)
      {:ok, [{controller, to_string(action), 2}]}
    else
      :skip
    end
  end

  # Same shape but action wrapped in Sourceror's :__block__.
  defp route_call(
         {verb, _meta, [_path, {:__aliases__, _, parts}, {:__block__, _, [action]} | _rest]},
         alias_map,
         current_scope_ns
       )
       when is_atom(verb) and is_atom(action) do
    if Giulia.Config.DispatchInvariants.router_verb?(verb) do
      controller = resolve_controller(parts, alias_map, current_scope_ns)
      {:ok, [{controller, to_string(action), 2}]}
    else
      :skip
    end
  end

  # `resources "/path", ControllerAlias` → 7 RESTful actions.
  defp route_call(
         {:resources, _meta, [_path, {:__aliases__, _, parts}]},
         alias_map,
         current_scope_ns
       ) do
    controller = resolve_controller(parts, alias_map, current_scope_ns)
    {:ok, Enum.map(@resources_default_actions, fn a -> {controller, to_string(a), 2} end)}
  end

  # `resources "/path", ControllerAlias, opts` → filter by :only/:except.
  defp route_call(
         {:resources, _meta, [_path, {:__aliases__, _, parts}, opts]},
         alias_map,
         current_scope_ns
       )
       when is_list(opts) do
    controller = resolve_controller(parts, alias_map, current_scope_ns)
    actions = resources_actions_from_opts(opts)
    {:ok, Enum.map(actions, fn a -> {controller, to_string(a), 2} end)}
  end

  # `forward "/path", Plug [, opts]` → the plug's init/1 and call/2.
  defp route_call(
         {:forward, _meta, [_path, {:__aliases__, _, parts} | _opts]},
         alias_map,
         current_scope_ns
       ) do
    plug = resolve_controller(parts, alias_map, current_scope_ns)
    {:ok, [{plug, "init", 1}, {plug, "call", 2}]}
  end

  defp route_call(_node, _alias_map, _scope_ns), do: :skip

  # Controller-name resolution for router DSL:
  # 1. Join the alias parts into a dotted name (e.g. "AuthController").
  # 2. If a scope namespace is active, prepend it ("MyAppWeb.AuthController").
  # 3. Fall through to the file-level alias map (multi-segment-aware).
  defp resolve_controller(parts, alias_map, current_scope_ns) do
    raw = join_parts(parts)

    with_scope =
      if current_scope_ns in [nil, ""] do
        raw
      else
        "#{current_scope_ns}.#{raw}"
      end

    LexicalScope.resolve_alias_prefix(with_scope, alias_map)
  end

  defp resources_actions_from_opts(opts) do
    cond do
      Keyword.has_key?(opts, :only) ->
        only = Keyword.get(opts, :only, [])
        if is_list(only), do: only, else: @resources_default_actions

      Keyword.has_key?(opts, :except) ->
        except = Keyword.get(opts, :except, [])

        if is_list(except),
          do: @resources_default_actions -- except,
          else: @resources_default_actions

      true ->
        @resources_default_actions
    end
  end

  defp join_parts(parts) do
    parts
    |> Enum.map(&safe_part_to_string/1)
    |> Enum.join(".")
  end

  defp add_route_edges(graph, router_module, routes) do
    graph = ensure_router_vertex(graph, router_module)

    Enum.reduce(routes, graph, fn {controller, action_name, arity}, g ->
      impl_vertex = "#{controller}.#{action_name}/#{arity}"

      if Graph.has_vertex?(g, impl_vertex) and
           not has_router_dispatch_edge?(g, router_module, impl_vertex) do
        Graph.add_edge(g, router_module, impl_vertex, label: {:calls, :router_dispatch})
      else
        g
      end
    end)
  end

  defp ensure_router_vertex(graph, router_name) do
    if Graph.has_vertex?(graph, router_name) do
      graph
    else
      Graph.add_vertex(graph, router_name, :module)
    end
  end

  defp has_router_dispatch_edge?(graph, from, to) do
    graph
    |> Graph.out_edges(from)
    |> Enum.any?(fn edge ->
      edge.v2 == to and match?({:calls, :router_dispatch}, edge.label)
    end)
  end

  # ============================================================================
  # Pass 10: Function-reference edges
  # ============================================================================

  @logger_callbacks ~w(log/2 adding_handler/1 removing_handler/1 changing_config/3 filter_config/1)

  defp add_function_reference_edges(graph, ast_data) do
    Enum.reduce(ast_data, graph, fn {path, data}, g ->
      case SourceTree.tree(path, data) do
        {:ok, ast} -> extract_references_per_function(g, ast, first_module_name(data))
        _ -> g
      end
    end)
  end

  # Every `def`/`defp` body is scanned for the three reference forms (MFA
  # tuple, capture, apply), resolving aliases through the def's lexical
  # scope. References accumulate as `caller_mfa => %{target_mfa => label}`.
  defp extract_references_per_function(graph, ast, fallback_caller) do
    ref_map =
      reduce_defs_with_scope(ast, fallback_caller, %{}, fn acc, d ->
        aliases = LexicalScope.with_body_directives(d.scope, d.body).aliases
        refs = extract_references_from_body(d.body, d.module, aliases)
        merge_refs(acc, "#{d.module}.#{d.name}/#{d.arity}", refs)
      end)

    Enum.reduce(ref_map, graph, fn {caller_mfa, refs}, g ->
      if Graph.has_vertex?(g, caller_mfa) do
        Enum.reduce(refs, g, fn {target_mfa, label}, g2 ->
          if target_mfa != caller_mfa and Graph.has_vertex?(g2, target_mfa) and
               not has_label_edge?(g2, caller_mfa, target_mfa, label) do
            Graph.add_edge(g2, caller_mfa, target_mfa, label: label)
          else
            g2
          end
        end)
      else
        g
      end
    end)
  end

  # Walk a function body and collect every literal MFA / capture / apply
  # reference; a logger handler names several targets.
  # Returns a map of `target_mfa => edge_label`. First-writer
  # wins on duplicates (multiple references to the same target collapse).
  defp extract_references_from_body(body, caller_module, alias_map) do
    {_body, refs} =
      Macro.prewalk(body, %{}, fn node, acc ->
        case classify_reference(node, caller_module, alias_map) do
          {:ok, target, label} ->
            {node, target |> List.wrap() |> Enum.reduce(acc, &Map.put_new(&2, &1, label))}

          :skip ->
            {node, acc}
        end
      end)

    refs
  end

  # MFA tuple literal: `{Mod, :fn, [args]}`. Sourceror represents 3-tuples
  # as `{:{}, meta, [a, b, c]}`.
  defp classify_reference(
         {:{}, _, [mod_term, fn_atom, args_term]},
         caller_module,
         alias_map
       ) do
    build_reference(mod_term, fn_atom, args_term, caller_module, alias_map, :mfa_ref)
  end

  # Function capture: `&Mod.fn/N`.
  defp classify_reference(
         {:&, _, [{:/, _, [{{:., _, [mod_term, fn_atom]}, _, []}, arity_term]}]},
         caller_module,
         alias_map
       )
       when is_atom(fn_atom) do
    case {resolve_module_term(mod_term, caller_module, alias_map), resolve_arity_int(arity_term)} do
      {{:ok, mod}, {:ok, arity}} ->
        target = "#{mod}.#{Atom.to_string(fn_atom)}/#{arity}"
        {:ok, target, {:calls, :capture_ref}}

      _ ->
        :skip
    end
  end

  # Bare `apply(Mod, :fn, [args])`.
  defp classify_reference(
         {:apply, _, [mod_term, fn_atom, args_term]},
         caller_module,
         alias_map
       ) do
    build_reference(mod_term, fn_atom, args_term, caller_module, alias_map, :apply_ref)
  end

  # Fully-qualified `Kernel.apply(Mod, :fn, [args])`.
  defp classify_reference(
         {{:., _, [{:__aliases__, _, [:Kernel]}, :apply]}, _, [mod_term, fn_atom, args_term]},
         caller_module,
         alias_map
       ) do
    build_reference(mod_term, fn_atom, args_term, caller_module, alias_map, :apply_ref)
  end

  # `:logger.add_handler(id, Mod, config)`: Erlang's logger calls the handler
  # callbacks of Mod.
  defp classify_reference(
         {{:., _, [{:__block__, _, [:logger]}, :add_handler]}, _, [_id, mod_term, _config]},
         caller_module,
         alias_map
       ) do
    with {:ok, mod} <- resolve_module_term(mod_term, caller_module, alias_map) do
      {:ok, Enum.map(@logger_callbacks, &"#{mod}.#{&1}"), {:calls, :logger_handler}}
    end
  end

  # Generic 3-arg call carrying MFA-shape positional arguments. Catches the
  # MFA-form invocation through ANY library function whose signature accepts
  # `(module, function, args)` — `Task.start_link/3`, `Task.async/3`,
  # `Process.spawn_link/3`, supervisor child specs, and any callback-based
  # API where the user passes the trio explicitly. The arg-shape filter
  # (static module + atom literal + list literal) is the same conservative
  # filter the apply/3 detector uses; arg1 must be `__MODULE__` or
  # `__aliases__` (NOT a bare variable, NOT an atom literal — those would
  # over-match common 3-arg calls like `Map.put(map, :key, value)`).
  # Universal — no library allowlist; the AST shape alone is the signal.
  defp classify_reference(
         {_call_head, _meta, [mod_term, fn_atom, args_term]},
         caller_module,
         alias_map
       )
       when is_tuple(mod_term) and is_tuple(args_term) do
    case mod_term do
      {head, _, _} when head in [:__MODULE__, :__aliases__] ->
        build_reference(mod_term, fn_atom, args_term, caller_module, alias_map, :mfa_arg_ref)

      _ ->
        :skip
    end
  end

  defp classify_reference(_, _, _), do: :skip

  defp build_reference(mod_term, fn_atom, args_term, caller_module, alias_map, kind) do
    with {:ok, mod} <- resolve_module_term(mod_term, caller_module, alias_map),
         {:ok, fn_name} <- resolve_function_atom(fn_atom),
         {:ok, arity} <- resolve_args_arity(args_term) do
      target = "#{mod}.#{fn_name}/#{arity}"
      {:ok, target, {:calls, kind}}
    else
      _ -> :skip
    end
  end

  defp resolve_module_term({:__MODULE__, _, _}, current_module, _alias_map) do
    {:ok, current_module}
  end

  defp resolve_module_term({:__aliases__, _, parts}, _current, alias_map) when is_list(parts) do
    raw = parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")
    {:ok, LexicalScope.resolve_alias_prefix(raw, alias_map)}
  end

  defp resolve_module_term(atom, _current, _alias_map)
       when is_atom(atom) and atom not in [nil, true, false] do
    {:ok, Atom.to_string(atom)}
  end

  defp resolve_module_term(_, _, _), do: :skip

  defp resolve_function_atom(atom)
       when is_atom(atom) and atom not in [nil, true, false],
       do: {:ok, Atom.to_string(atom)}

  defp resolve_function_atom({:__block__, _, [atom]})
       when is_atom(atom) and atom not in [nil, true, false],
       do: {:ok, Atom.to_string(atom)}

  defp resolve_function_atom(_), do: :skip

  defp resolve_args_arity(list) when is_list(list), do: {:ok, length(list)}
  defp resolve_args_arity({:__block__, _, [list]}) when is_list(list), do: {:ok, length(list)}
  defp resolve_args_arity(_), do: :skip

  defp resolve_arity_int(n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp resolve_arity_int({:__block__, _, [n]}) when is_integer(n) and n >= 0, do: {:ok, n}
  defp resolve_arity_int(_), do: :skip

  defp merge_refs(acc, caller_mfa, refs) do
    Map.update(acc, caller_mfa, refs, fn existing ->
      Map.merge(existing, refs, fn _k, v, _v -> v end)
    end)
  end

  defp has_label_edge?(graph, from, to, label) do
    graph
    |> Graph.out_edges(from)
    |> Enum.any?(fn edge -> edge.v2 == to and edge.label == label end)
  end

  # ============================================================================
  # Pass 11: Use-injected import edges
  # ============================================================================

  # `use_injections` holds what each module's `defmacro __using__/1` body
  # imports and uses, credited to the module that defines it.
  defp add_use_import_edges(graph, ast_data, use_injections) do
    if modules_injecting(use_injections, &match?({:import, _}, &1)) == [] do
      graph
    else
      # For each def, the effective extra imports are the injections of
      # every `use X` in its module's lexical scope; walk the body for
      # unqualified calls that resolve through them.
      Enum.reduce(ast_data, graph, fn {path, data}, g ->
        with true <- Enum.any?(data[:imports] || [], &(&1.type == :use)),
             {:ok, ast} <- SourceTree.tree(path, data) do
          emit_use_import_edges(g, ast, first_module_name(data), use_injections)
        else
          _ -> g
        end
      end)
    end
  end

  # Walk every project module's `defmacro __using__/1` body for `import N`
  # and `use N` directives and for the functions it defines. Returns
  # `%{using_module => [{:import | :use, N} | {:def, definition}, ...]}`.
  defp build_use_injection_map(ast_data) do
    Enum.reduce(ast_data, %{}, fn {path, data}, acc ->
      case SourceTree.tree(path, data) do
        {:ok, ast} ->
          ast
          |> scan_using_directives(first_module_name(data))
          |> merge_injections(injected_defs(ast, data))
          |> merge_injections(acc)

        _ ->
          acc
      end
    end)
  end

  defp merge_injections(a, b), do: Map.merge(a, b, fn _k, x, y -> Enum.uniq(x ++ y) end)

  # The `def`s in the quotes of `__using__`, with the scope of the module
  # that has the macro: that is where the names in a quote resolve.
  defp injected_defs(ast, data) do
    if Enum.any?(data[:functions] || [], &(&1.name == :__using__)) do
      reduce_with_scope(ast, first_module_name(data), %{}, &using_visits/3, fn acc, d ->
        Map.update(acc, d.module, [{:def, d}], &[{:def, d} | &1])
      end)
    else
      %{}
    end
  end

  # The directives of the quote are part of each body, so they apply to it.
  defp using_visits({:defmacro, _, [{:__using__, _, _}, body]}, _scope, _module_level?) do
    for quoted <- collect_nodes(body, &match?({:quote, _, _}, &1)),
        directives = collect_nodes(quoted, &LexicalScope.directive?/1),
        definition <- collect_nodes(quoted, &function_body_node?/1),
        {name, arity, def_body} <- def_visits(definition),
        do: {name, arity, {:__block__, [], directives ++ [def_body]}}
  end

  defp using_visits(_node, _scope, _module_level?), do: []

  defp collect_nodes(ast, fun) do
    {_ast, nodes} =
      Macro.prewalk(ast, [], fn node, acc ->
        if fun.(node), do: {node, [node | acc]}, else: {node, acc}
      end)

    Enum.reverse(nodes)
  end

  defp modules_injecting(use_injections, fun),
    do: for({module, directives} <- use_injections, Enum.any?(directives, fun), do: module)

  # What the modules in `uses` inject with directive `kind`.
  defp injected(use_injections, uses, kind) do
    Enum.uniq(for used <- uses, {^kind, name} <- Map.get(use_injections, used, []), do: name)
  end

  # Extract import and use directives nested inside `defmacro __using__(_) do quote
  # do ... end end`, keyed by the enclosing module. Only literal aliases and
  # `__MODULE__` are resolved; anything more elaborate (alias-table lookup,
  # conditional imports, nested quotes) is skipped — false negatives over
  # false positives.
  defp scan_using_directives(ast, fallback_module) do
    {_ast, {found, _stack}} =
      Macro.traverse(
        ast,
        {%{}, []},
        fn node, {found, stack} ->
          case {def_module_local_name(node), node} do
            {{:ok, local_name}, _} ->
              {node, {found, [join_module_name(stack, local_name) | stack]}}

            {:skip, {:defmacro, _, [{:__using__, _, _args}, body]}} ->
              module = List.first(stack) || fallback_module
              directives = collect_directives_in_using_body(body, module)
              {node, {Map.update(found, module, directives, &(&1 ++ directives)), stack}}

            _ ->
              {node, {found, stack}}
          end
        end,
        fn node, {found, stack} = state ->
          case {def_module_local_name(node), stack} do
            {{:ok, _}, [_ | rest]} -> {node, {found, rest}}
            _ -> {node, state}
          end
        end
      )

    found
    |> Enum.map(fn {module, directives} -> {module, Enum.uniq(directives)} end)
    |> Enum.reject(fn {_module, directives} -> directives == [] end)
    |> Map.new()
  end

  defp collect_directives_in_using_body(body, current_module) do
    {_body, directives} =
      Macro.prewalk(body, [], fn
        {kind, _, [mod_term | _opts]} = node, acc when kind in [:import, :use] ->
          case import_alias_name(mod_term, current_module) do
            {:ok, name} -> {node, [{kind, name} | acc]}
            :skip -> {node, acc}
          end

        other, acc ->
          {other, acc}
      end)

    directives
  end

  defp import_alias_name({:__MODULE__, _, _}, current_module), do: {:ok, current_module}

  defp import_alias_name({:__aliases__, _, parts}, _current) when is_list(parts) do
    {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}
  end

  defp import_alias_name(_, _), do: :skip

  defp emit_use_import_edges(graph, ast, fallback_caller, use_injections) do
    edge_acc =
      reduce_defs_with_scope(ast, fallback_caller, [], fn edges, d ->
        extra_imports = injected(use_injections, d.scope.uses, :import)

        if extra_imports == [] do
          edges
        else
          caller_mfa = "#{d.module}.#{d.name}/#{d.arity}"
          collect_unqualified_call_edges(d.body, caller_mfa, extra_imports, graph) ++ edges
        end
      end)

    Enum.reduce(edge_acc, graph, fn {from, to, label}, g ->
      if from != to and Graph.has_vertex?(g, from) and Graph.has_vertex?(g, to) and
           not has_label_edge?(g, from, to, label) do
        Graph.add_edge(g, from, to, label: label)
      else
        g
      end
    end)
  end

  # Walk a function body for unqualified call sites and resolve them
  # against the file's effective use-injected imports. Each successful
  # resolution emits one edge tuple `{caller_mfa, target_mfa, label}`.
  defp collect_unqualified_call_edges(body, caller_mfa, extra_imports, graph) do
    {_body, edges} =
      Macro.prewalk(body, [], fn
        {:|>, meta, [left, right]}, acc ->
          {{:|>, meta, [left, Pipe.piped_call(right)]}, acc}

        node, acc ->
          case unqualified_call_signature(node) do
            {:ok, name, arity} ->
              new =
                Enum.flat_map(extra_imports, fn imported_mod ->
                  target = "#{imported_mod}.#{name}/#{arity}"

                  if Graph.has_vertex?(graph, target) do
                    [{caller_mfa, target, {:calls, :use_import_ref}}]
                  else
                    []
                  end
                end)

              {node, new ++ acc}

            :skip ->
              {node, acc}
          end
      end)

    edges
  end

  # An unqualified call is `{atom_name, _, args}` where args is a list and
  # the head atom is not a control-flow keyword we'd want to ignore. The
  # narrow set of "looks like a regular call" matches the shape with
  # is_atom + is_list, then filters out a small denylist of node heads
  # that would otherwise trigger false matches (do/quote/etc).
  @reserved_call_heads [
    :__aliases__,
    :__block__,
    :__MODULE__,
    :__ENV__,
    :__CALLER__,
    :__DIR__,
    :__FILE__,
    :__LINE__,
    :do,
    :else,
    :catch,
    :rescue,
    :after,
    :->,
    :"::",
    :when,
    :|,
    :|>,
    :=,
    :alias,
    :import,
    :require,
    :use
  ]
  defp unqualified_call_signature({name, _meta, args})
       when is_atom(name) and is_list(args) and name not in @reserved_call_heads do
    {:ok, Atom.to_string(name), length(args)}
  end

  defp unqualified_call_signature(_), do: :skip

  # ============================================================================
  # Pass 12: Supervision Topology
  # ============================================================================

  defp add_supervision_edges(graph, ast_data) do
    declarations = Giulia.Knowledge.Supervision.extract(ast_data)
    supervisor_keys = MapSet.new(declarations, & &1.key)

    graph =
      Enum.reduce(declarations, graph, fn decl, g ->
        # No attempt to encode `children_unresolved` on the vertex. A key that
        # collides with a vertex an earlier pass already minted cannot be
        # labelled (see `ensure_supervision_vertex/3`), so the flag would
        # survive for some supervisors and vanish for others — worse than not
        # carrying it, because its absence would read as a resolved child list.
        # The endpoint reads declarations instead; see
        # `Supervision.tree_from_declarations/1`.
        ensure_supervision_vertex(g, decl.key, :supervisor)
      end)

    Enum.reduce(declarations, graph, fn decl, g ->
      Enum.reduce(decl.children, g, fn child, g_acc ->
        label = if MapSet.member?(supervisor_keys, child.key), do: :supervisor, else: :process

        g_acc
        |> ensure_supervision_vertex(child.key, label)
        |> Graph.add_edge(decl.key, child.key,
          label:
            {:supervises,
             %{
               restart: child.restart,
               order: child.order,
               strategy: decl.strategy,
               conditional: child.conditional
             }}
        )
      end)
    end)
  end

  defp ensure_supervision_vertex(graph, key, label) do
    if Graph.has_vertex?(graph, key) do
      graph
    else
      Graph.add_vertex(graph, key, label)
    end
  end

  # ============================================================================
  # Pass 13: Route-body and plug edges
  # ============================================================================

  @route_macros [:get, :post, :put, :patch, :delete, :head, :options, :match, :forward]

  @named_calls [:function_plug, :module_plug, :on_mount, :live_dashboard, :body_reader]

  @plug_line ~r/^\s*(?:plug|pipe_through|on_mount|live_session|live_dashboard)[ (]/m

  defp add_plug_edges(graph, ast_data, all_modules, use_injections) do
    providers = ["Plug.Router" | modules_injecting(use_injections, &(&1 == {:use, "Plug.Router"}))]
    names = MapSet.new(providers, &last_segment/1)

    Enum.reduce(ast_data, graph, fn {path, data}, g ->
      directives = data[:imports] || []

      with true <- Enum.any?(directives, &(&1.type == :use)),
           {:ok, source} <- SourceTree.source(path, data),
           true <- may_use?(directives, names) or source =~ @plug_line,
           {:ok, ast} <- SourceTree.tree(path, data) do
        calls = plug_calls(ast, first_module_name(data), g, all_modules, use_injections)
        Graph.add_edges(g, calls)
      else
        _ -> g
      end
    end)
  end

  # Whether a file can `use` a module whose last segment is in `names`, so
  # that only those files, and files matching `@plug_line`, are walked. The extracted
  # names are as written: an `alias ..., as: W` of such a module admits `use W`.
  defp may_use?(directives, names) do
    renamed = for %{as: as, module: module} <- directives, last_segment(module) in names, do: as

    Enum.any?(directives, fn d ->
      d.type == :use and (last_segment(d.module) in names or d.module in renamed)
    end)
  end

  defp last_segment(module), do: module |> String.split(".") |> List.last()

  # An edge from the module to each function a route body calls or references,
  # and to the functions a plug, a mount hook or a dashboard calls. Names
  # resolve as in a function body in Passes 4, 10 and 11.
  defp plug_calls(ast, fallback_module, graph, all_modules, use_injections) do
    visits = &plug_visits(&1, &2, &3, use_injections)

    ast
    |> reduce_with_scope(fallback_module, [], visits, fn acc, d ->
      targets = body_targets(d, d.module, graph, all_modules, use_injections)
      via = if d.name in @named_calls, do: d.name, else: :route_body

      Enum.map(targets, &{d.module, &1, label: {:calls, via}}) ++ acc
    end)
    |> Enum.uniq()
    |> Enum.filter(fn {module, target, _label} ->
      Graph.has_vertex?(graph, module) and Graph.has_vertex?(graph, target)
    end)
  end

  # The functions the body of `d` calls or references, when it is compiled
  # into `module`.
  defp body_targets(d, module, graph, all_modules, use_injections) do
    scope = LexicalScope.with_body_directives(d.scope, d.body)
    calls = extract_calls_from_body(d.body, module, scope, all_modules)
    refs = extract_references_from_body(d.body, module, scope.aliases)
    imports = injected(use_injections, scope.uses, :import)
    imported = collect_unqualified_call_edges(d.body, module, imports, graph)

    Map.keys(calls) ++ Map.keys(refs) ++ Enum.map(imported, &elem(&1, 1))
  end

  # A plug is visited as the calls it makes: name(conn, opts), or
  # Mod.init(opts) and Mod.call(conn, opts), and the `body_reader:` it is given.
  defp plug_visits({:plug, _, [plug | options]}, _scope, true, _use_injections),
    do: plug_call(plug) ++ body_reader_call(options)

  # `pipe_through` names pipelines and plugs, one or a list. A pipeline is no
  # function of the source, so it gets no edge.
  defp plug_visits({:pipe_through, _, [plugs]}, _scope, true, _use_injections),
    do: plugs |> literal_list() |> Enum.flat_map(&plug_call/1)

  # Mount hooks: `on_mount Mod` in a LiveView, `live_session :x, on_mount: Mod`
  # in a router.
  defp plug_visits({:on_mount, _, [hook]}, _scope, true, _use_injections), do: mount_calls(hook)

  defp plug_visits({:live_session, _, [_name, options | _]}, _scope, true, _use_injections),
    do: options |> option(:on_mount) |> mount_calls()

  defp plug_visits({:live_dashboard, _, [_path, options]}, _scope, true, _use_injections),
    do: options |> option(:metrics) |> metrics_call()

  # A route has a body, or names a plug: `get "/x", to: Mod`.
  defp plug_visits({name, _, [_ | _] = args}, scope, _module_level?, use_injections)
       when name in @route_macros do
    options = List.last(args)

    cond do
      not plug_router?(scope.uses, use_injections) -> []
      do_block?(options) -> [{name, length(args), options}]
      true -> options |> option(:to) |> plug_call()
    end
  end

  defp plug_visits(_node, _scope, _module_level?, _use_injections), do: []

  defp plug_call({:when, _, [plug, _guard]}), do: plug_call(plug)
  defp plug_call({:__block__, _, [name]}) when is_atom(name), do: plug_call(name)

  defp plug_call(nil), do: []

  defp plug_call(name) when is_atom(name),
    do: [{:function_plug, 2, {name, [], [:conn, :opts]}}]

  defp plug_call({:__aliases__, _, _} = module) do
    init = {{:., [], [module, :init]}, [], [:opts]}
    call = {{:., [], [module, :call]}, [], [:conn, :opts]}
    [{:module_plug, 2, {:__block__, [], [init, call]}}]
  end

  defp plug_call(_other), do: []

  # `body_reader: {Mod, :name, args}` is called as Mod.name(conn, opts, ...args).
  defp body_reader_call(options) do
    reader =
      options |> Enum.flat_map(&literal_list/1) |> List.flatten() |> option(:body_reader)

    case reader do
      {:{}, _, [module, {:__block__, _, [name]}, {:__block__, _, [args]}]}
      when is_atom(name) and is_list(args) ->
        call = {{:., [], [module, name]}, [], [:conn, :opts | args]}
        [{:body_reader, length(args) + 2, call}]

      _ ->
        []
    end
  end

  # A hook is `Mod` or `{Mod, arg}`, called as Mod.on_mount(arg, params,
  # session, socket).
  defp mount_calls(hooks) do
    for hook <- literal_list(hooks), module = hook_module(hook) do
      {:on_mount, 4, {{:., [], [module, :on_mount]}, [], [:arg, :params, :session, :socket]}}
    end
  end

  defp hook_module({:__block__, _, [{module, _arg}]}), do: hook_module(module)
  defp hook_module({name, _, _} = module) when name in [:__aliases__, :__MODULE__], do: module
  defp hook_module(_other), do: nil

  # The metrics of a dashboard are `Mod`, for Mod.metrics(), or `{Mod, :name}`.
  defp metrics_call({:__block__, _, [{module, {:__block__, _, [name]}}]}) when is_atom(name),
    do: [{:live_dashboard, 0, {{:., [], [module, name]}, [], []}}]

  defp metrics_call({name, _, _} = module) when name in [:__aliases__, :__MODULE__],
    do: [{:live_dashboard, 0, {{:., [], [module, :metrics]}, [], []}}]

  defp metrics_call(_other), do: []

  # The elements of a literal that is one element or a list of them.
  defp literal_list({:__block__, _, [elements]}) when is_list(elements), do: elements
  defp literal_list(element), do: [element]

  defp do_block?(options), do: option(options, :do) != nil

  # The value of a literal keyword option, whose key Sourceror wraps.
  defp option(options, key) when is_list(options) do
    Enum.find_value(options, fn
      {^key, value} -> value
      {{:__block__, _, [^key]}, value} -> value
      _other -> nil
    end)
  end

  defp option(_options, _key), do: nil

  # A module is a router through `use Plug.Router`, or through a project
  # module whose `__using__` has it.
  defp plug_router?(uses, use_injections),
    do: "Plug.Router" in uses or "Plug.Router" in injected(use_injections, uses, :use)

  # ============================================================================
  # Pass 14: Injected-def edges
  # ============================================================================

  defp add_injected_def_edges(graph, ast_data, all_modules, use_injections) do
    templates = Enum.filter(Map.keys(use_injections), &(defs_of(&1, use_injections) != []))
    names = MapSet.new(templates, &last_segment/1)

    Enum.reduce(ast_data, graph, fn {path, data}, g ->
      with true <- may_use?(data[:imports] || [], names),
           {:ok, ast} <- SourceTree.tree(path, data) do
        calls = injected_calls(ast, first_module_name(data), g, all_modules, use_injections)
        Graph.add_edges(g, calls)
      else
        _ -> g
      end
    end)
  end

  # A function the module defines itself replaces the injected one.
  defp injected_calls(ast, fallback_module, graph, all_modules, use_injections) do
    ast
    |> reduce_with_scope(fallback_module, [], &use_visits/3, fn acc, %{module: module} = use ->
      calls =
        for d <- defs_of(use.body, use_injections),
            not Graph.has_vertex?(graph, "#{module}.#{d.name}/#{d.arity}"),
            target <- body_targets(d, module, graph, all_modules, use_injections),
            Graph.has_vertex?(graph, target),
            do: {module, target, label: {:calls, :injected_def}}

      calls ++ acc
    end)
    |> Enum.uniq()
  end

  # `use Mod [, opts]` at module level is visited with the name of Mod as body.
  defp use_visits({:use, _, [_ | _] = args} = node, scope, true) do
    used = LexicalScope.apply_directive(node, %{scope | uses: []}).uses
    Enum.map(used, &{:use, length(args), &1})
  end

  defp use_visits(_node, _scope, _module_level?), do: []

  # The functions `use module` defines, through the templates it uses too.
  defp defs_of(module, use_injections, seen \\ []) do
    if module in seen do
      []
    else
      own = for {:def, d} <- Map.get(use_injections, module, []), do: d
      nested = injected(use_injections, [module], :use)
      own ++ Enum.flat_map(nested, &defs_of(&1, use_injections, [module | seen]))
    end
  end

  # ============================================================================
  # Pass 15: Template-render edges
  # ============================================================================

  # The view modules Phoenix derives from a controller's name, one per format.
  @view_suffixes ["HTML", "JSON"]

  # `render(conn, :show)` in `UserController` calls `UserHTML.show/1` or
  # `UserJSON.show/1`, by the format of the request: an edge to each that the
  # source defines. A view set with `put_view` is not followed.
  defp add_render_edges(graph, ast_data) do
    Enum.reduce(ast_data, graph, fn {path, data}, g ->
      with true <- Enum.any?(data[:modules] || [], &String.ends_with?(&1.name, "Controller")),
           {:ok, ast} <- SourceTree.tree(path, data) do
        Graph.add_edges(g, render_calls(ast, first_module_name(data), g))
      else
        _ -> g
      end
    end)
  end

  defp render_calls(ast, fallback_module, graph) do
    ast
    |> reduce_defs_with_scope(fallback_module, [], fn acc, d ->
      caller = "#{d.module}.#{d.name}/#{d.arity}"

      calls =
        for view <- view_modules(d.module, graph),
            template <- rendered_templates(d.body),
            target = "#{view}.#{template}/1",
            Graph.has_vertex?(graph, target),
            do: {caller, target, label: {:calls, :view_render}}

      calls ++ acc
    end)
    |> Enum.uniq()
  end

  # None for a module that is no controller, or whose `render` is its own.
  defp view_modules(module, graph) do
    own_render? = Enum.any?(2..3, &Graph.has_vertex?(graph, "#{module}.render/#{&1}"))

    if String.ends_with?(module, "Controller") and not own_render?,
      do: Enum.map(@view_suffixes, &(String.replace_suffix(module, "Controller", "") <> &1)),
      else: []
  end

  # The templates named as atoms: `render(conn, :show)`, `render(conn, :show,
  # assigns)`, `conn |> render(:show)`.
  defp rendered_templates(body) do
    {_body, templates} =
      Macro.prewalk(body, [], fn
        {:|>, meta, [left, right]}, acc ->
          {{:|>, meta, [left, Pipe.piped_call(right)]}, acc}

        {:render, _, [_conn, {:__block__, _, [name]} | rest]} = node, acc
        when is_atom(name) and not is_nil(name) and length(rest) < 2 ->
          {node, [name | acc]}

        node, acc ->
          {node, acc}
      end)

    templates
  end

  # ============================================================================
  # Pass 16: Test-block edges
  # ============================================================================

  @test_blocks [:test, :property, :setup, :setup_all]
  @test_line ~r/^\s*(?:test|property|setup|setup_all)[ (]/m

  defp add_test_block_edges(graph, ast_data, all_modules, use_injections) do
    Enum.reduce(ast_data, graph, fn {path, data}, g ->
      with {:ok, source} <- SourceTree.source(path, data),
           true <- source =~ @test_line,
           {:ok, ast} <- SourceTree.tree(path, data) do
        ast
        |> name_test_blocks()
        |> reduce_with_scope(first_module_name(data), g, &test_visits/3, fn acc, d ->
          targets = test_targets(d, graph, all_modules, use_injections)
          add_test_block(acc, "#{d.module}.#{d.name}/#{d.arity}", targets)
        end)
      else
        _ -> g
      end
    end)
  end

  defp add_test_block(graph, _block, []), do: graph

  defp add_test_block(graph, block, targets) do
    edges = Enum.map(targets, &{block, &1, label: {:calls, :test_block}})
    graph |> Graph.add_vertex(block, :test) |> Graph.add_edges(edges)
  end

  defp test_targets(d, graph, all_modules, use_injections) do
    scope = LexicalScope.with_body_directives(d.scope, d.body)
    {templates, _unparsed} = template_calls(d.body, d.module, scope, all_modules)

    (Map.keys(templates) ++ body_targets(d, d.module, graph, all_modules, use_injections))
    |> Enum.uniq()
    |> Enum.filter(&Graph.has_vertex?(graph, &1))
  end

  # Each block becomes `{:test, meta, [name, %{body: body}]}` with the name
  # ExUnit gives its function. The walk does not enter a map, so an alias
  # inside one block does not reach the next.
  defp name_test_blocks(ast) do
    Macro.prewalk(ast, fn
      {:describe, meta, [name, body]} ->
        prefix = if text = literal_text(name), do: text <> " ", else: ""
        {:describe, meta, [name, Macro.prewalk(body, &name_test_block(&1, prefix))]}

      node ->
        name_test_block(node, "")
    end)
  end

  defp name_test_block({kind, meta, [_ | _] = args} = node, prefix) when kind in @test_blocks do
    body = List.last(args)

    if do_block?(body) do
      text = if kind in [:test, :property], do: literal_text(hd(args))
      name = if text, do: "#{kind} #{prefix}#{text}", else: "#{kind} at line #{meta[:line]}"
      {:test, meta, [name, %{body: without_modules(body)}]}
    else
      node
    end
  end

  defp name_test_block(node, _prefix), do: node

  # A module defined in a test has its own functions, visited by Pass 4.
  defp without_modules(body) do
    Macro.prewalk(body, fn
      {:defmodule, _, _} -> nil
      node -> node
    end)
  end

  defp literal_text({:__block__, _, [text]}) when is_binary(text), do: text
  defp literal_text(_name), do: nil

  defp test_visits({:test, _, [name, %{body: body}]}, _scope, true), do: [{name, 1, body}]
  defp test_visits(_node, _scope, _module_level?), do: []
end
